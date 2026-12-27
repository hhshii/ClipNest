package lan

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	ServiceType       = "_clipnest._tcp"
	MDNSDomain        = "local."
	ServiceFullName   = "_clipnest._tcp.local."
	TXTRoomTagKey     = "r"
	MDNSMulticastIPv4 = "224.0.0.251:5353"

	dnsTypeA   uint16 = 1
	dnsTypePTR uint16 = 12
	dnsTypeTXT uint16 = 16
	dnsTypeSRV uint16 = 33
	dnsClassIN uint16 = 1
)

func ServiceName(deviceID string) string {
	t := strings.TrimSpace(deviceID)
	if len(t) > 8 {
		t = t[:8]
	}
	if t == "" {
		t = "device"
	}
	return "clipnest-" + t
}

type Peer struct {
	InstanceName, Host, RoomTag string
	Port, V2Port                uint16
	Addrs                       []net.IP
	SeenAt                      time.Time
}

func BuildMDNSQuery(serviceFQDN string) []byte {
	if serviceFQDN == "" {
		serviceFQDN = ServiceFullName
	}
	buf := make([]byte, 12, 64)
	binary.BigEndian.PutUint16(buf[4:6], 1)
	buf = appendDNSName(buf, serviceFQDN)
	return binary.BigEndian.AppendUint16(binary.BigEndian.AppendUint16(buf, dnsTypePTR), dnsClassIN)
}

func BuildMDNSAnnouncement(instanceName, host string, port uint16, roomTag string, ipv4s []net.IP, ttlSeconds uint32) []byte {
	if ttlSeconds == 0 {
		ttlSeconds = 120
	}
	instanceFQDN := ensureDot(instanceName + "." + ServiceFullName)
	hostFQDN := ensureDot(host)
	if !strings.HasSuffix(strings.ToLower(hostFQDN), ".local.") {
		hostFQDN = strings.TrimSuffix(hostFQDN, ".") + ".local."
	}
	var validIPv4 []net.IP
	for _, ip := range ipv4s {
		if v4 := ip.To4(); v4 != nil && !v4.IsLoopback() {
			validIPv4 = append(validIPv4, v4)
		}
	}
	buf := make([]byte, 12, 256)
	binary.BigEndian.PutUint16(buf[2:4], 0x8400)
	binary.BigEndian.PutUint16(buf[6:8], uint16(3+len(validIPv4)))
	buf = appendRR(buf, ServiceFullName, dnsTypePTR, dnsClassIN, ttlSeconds, appendDNSName(nil, instanceFQDN))
	srvData := make([]byte, 6, 6+len(hostFQDN)+2)
	binary.BigEndian.PutUint16(srvData[4:6], port)
	buf = appendRR(buf, instanceFQDN, dnsTypeSRV, dnsClassIN|0x8000, ttlSeconds, appendDNSName(srvData, hostFQDN))
	var txtData []byte
	for _, entry := range [2]string{TXTRoomTagKey + "=" + strings.ToLower(strings.TrimSpace(roomTag)), "v=2"} {
		if len(entry) <= 255 {
			txtData = append(append(txtData, byte(len(entry))), entry...)
		}
	}
	buf = appendRR(buf, instanceFQDN, dnsTypeTXT, dnsClassIN|0x8000, ttlSeconds, txtData)
	for _, ip4 := range validIPv4 {
		buf = appendRR(buf, hostFQDN, dnsTypeA, dnsClassIN|0x8000, ttlSeconds, ip4)
	}
	return buf
}

func ParseMDNSPacket(pkt []byte, now time.Time) ([]Peer, error) {
	if len(pkt) < 12 {
		return nil, errors.New("clipnest/lan: truncated mDNS header")
	}
	qdCount := int(binary.BigEndian.Uint16(pkt[4:6]))
	totalRRs := int(binary.BigEndian.Uint16(pkt[6:8])) + int(binary.BigEndian.Uint16(pkt[8:10])) + int(binary.BigEndian.Uint16(pkt[10:12]))
	off := 12
	for range qdCount {
		_, next, err := readDNSName(pkt, off, 0)
		if err != nil || next+4 > len(pkt) {
			return nil, errors.New("clipnest/lan: malformed mDNS question")
		}
		off = next + 4
	}
	type srvInfo struct {
		host string
		port uint16
	}
	candidates, srvs, txts, addrs := map[string]string{}, map[string]srvInfo{}, map[string]map[string]string{}, map[string][]net.IP{}
	suffix := "." + ServiceFullName
	for i := 0; i < totalRRs && off < len(pkt); i++ {
		name, next, err := readDNSName(pkt, off, 0)
		if err != nil || next+10 > len(pkt) {
			break
		}
		rrType, rdLen := binary.BigEndian.Uint16(pkt[next:next+2]), int(binary.BigEndian.Uint16(pkt[next+8:next+10]))
		start, end := next+10, next+10+rdLen
		if end > len(pkt) {
			break
		}
		off = end
		lower := strings.ToLower(name)
		switch rrType {
		case dnsTypePTR:
			if lower == ServiceFullName {
				if target, _, err := readDNSName(pkt, start, 0); err == nil {
					candidates[strings.ToLower(target)] = target
				}
			}
		case dnsTypeSRV:
			if rdLen >= 6 {
				if target, _, err := readDNSName(pkt, start+6, 0); err == nil {
					srvs[lower] = srvInfo{target, binary.BigEndian.Uint16(pkt[start+4 : start+6])}
					if strings.HasSuffix(lower, suffix) && candidates[lower] == "" {
						candidates[lower] = name
					}
				}
			}
		case dnsTypeTXT:
			txts[lower] = parseTXTRecord(pkt[start:end])
			if strings.HasSuffix(lower, suffix) && candidates[lower] == "" {
				candidates[lower] = name
			}
		case dnsTypeA:
			if rdLen == 4 {
				addrs[lower] = append(addrs[lower], append(net.IP(nil), pkt[start:end]...))
			}
		}
	}
	peers := make([]Peer, 0, len(candidates))
	for lower, orig := range candidates {
		if !strings.HasSuffix(lower, suffix) {
			continue
		}
		srv, txt := srvs[lower], txts[lower]
		var v2Port uint16
		if strings.TrimSpace(txt["v"]) == "2" && srv.port > 0 {
			v2Port = srv.port
		} else if parsed, err := strconv.Atoi(strings.TrimSpace(txt["x"])); err == nil && parsed > 0 && parsed <= 65535 {
			v2Port = uint16(parsed)
		}
		var peerAddrs []net.IP
		if srv.host != "" {
			peerAddrs = append([]net.IP(nil), addrs[strings.ToLower(srv.host)]...)
		}
		peers = append(peers, Peer{
			InstanceName: orig[:len(orig)-len(suffix)], Host: srv.host, Port: srv.port, V2Port: v2Port,
			RoomTag: strings.ToLower(txt[TXTRoomTagKey]), Addrs: peerAddrs, SeenAt: now,
		})
	}
	return peers, nil
}

type MDNSDiscovery struct {
	LocalInstance, RoomTag, HostName string
	AdvertisePort                    uint16
	OnPeer                           func(Peer)

	mu     sync.RWMutex
	peers  map[string]Peer
	cancel context.CancelFunc
	doneCh chan struct{}
	conn   *net.UDPConn
}

func NewMDNSDiscovery(deviceID, roomTag string, advertisePort uint16, onPeer func(Peer)) *MDNSDiscovery {
	return &MDNSDiscovery{
		LocalInstance: ServiceName(deviceID), RoomTag: strings.ToLower(strings.TrimSpace(roomTag)),
		AdvertisePort: advertisePort, HostName: "clipnest.local.", OnPeer: onPeer, peers: map[string]Peer{},
	}
}

func (d *MDNSDiscovery) Start(ctx context.Context) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.cancel != nil {
		return nil
	}
	groupAddr, err := net.ResolveUDPAddr("udp4", MDNSMulticastIPv4)
	if err != nil {
		return err
	}
	conn, err := net.ListenMulticastUDP("udp4", nil, groupAddr)
	if err != nil {
		return fmt.Errorf("clipnest/lan: listen multicast mDNS: %w", err)
	}
	runCtx, cancel := context.WithCancel(ctx)
	d.conn, d.cancel, d.doneCh = conn, cancel, make(chan struct{})
	go d.loop(runCtx, conn, groupAddr, d.doneCh)
	return nil
}

func (d *MDNSDiscovery) Stop() {
	d.mu.Lock()
	cancel, conn, doneCh := d.cancel, d.conn, d.doneCh
	d.cancel, d.conn, d.doneCh = nil, nil, nil
	d.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if conn != nil {
		_ = conn.Close()
	}
	if doneCh != nil {
		<-doneCh
	}
}

func (d *MDNSDiscovery) Peers() []Peer {
	d.mu.RLock()
	defer d.mu.RUnlock()
	out := make([]Peer, 0, len(d.peers))
	for _, p := range d.peers {
		out = append(out, p)
	}
	return out
}

func (d *MDNSDiscovery) ProcessPacket(pkt []byte, now time.Time) []Peer {
	found, err := ParseMDNSPacket(pkt, now)
	if err != nil {
		return nil
	}
	var matched []Peer
	d.mu.Lock()
	cb := d.OnPeer
	for _, peer := range found {
		if strings.EqualFold(peer.InstanceName, d.LocalInstance) || (d.RoomTag != "" && !strings.EqualFold(peer.RoomTag, d.RoomTag)) {
			continue
		}
		d.peers[strings.ToLower(peer.InstanceName)] = peer
		matched = append(matched, peer)
	}
	d.mu.Unlock()
	if cb != nil {
		for _, peer := range matched {
			cb(peer)
		}
	}
	return matched
}

func (d *MDNSDiscovery) loop(ctx context.Context, conn *net.UDPConn, groupAddr *net.UDPAddr, doneCh chan struct{}) {
	defer close(doneCh)
	loopCtx, loopCancel := context.WithCancel(ctx)
	defer loopCancel()
	stopClose := context.AfterFunc(loopCtx, func() { _ = conn.Close() })
	defer stopClose()

	announce := func() {
		_, _ = conn.WriteToUDP(BuildMDNSQuery(ServiceFullName), groupAddr)
		if d.AdvertisePort > 0 && d.RoomTag != "" {
			_, _ = conn.WriteToUDP(BuildMDNSAnnouncement(d.LocalInstance, d.HostName, d.AdvertisePort, d.RoomTag, localNonLoopbackIPv4s(), 120), groupAddr)
		}
	}
	announce()
	go func() {
		ticker := time.NewTicker(15 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-loopCtx.Done():
				return
			case <-ticker.C:
				announce()
			}
		}
	}()
	for buf := make([]byte, 4096); ; {
		n, _, err := conn.ReadFromUDP(buf)
		if err != nil {
			return
		}
		d.ProcessPacket(buf[:n], time.Now().UTC())
	}
}

func appendRR(buf []byte, name string, rrType, rrClass uint16, ttl uint32, rdata []byte) []byte {
	buf = binary.BigEndian.AppendUint16(binary.BigEndian.AppendUint16(appendDNSName(buf, name), rrType), rrClass)
	buf = binary.BigEndian.AppendUint16(binary.BigEndian.AppendUint32(buf, ttl), uint16(len(rdata)))
	return append(buf, rdata...)
}

func appendDNSName(buf []byte, fqdn string) []byte {
	if trimmed := strings.TrimSuffix(fqdn, "."); trimmed != "" {
		for _, label := range strings.Split(trimmed, ".") {
			if len(label) > 0 && len(label) <= 63 {
				buf = append(append(buf, byte(len(label))), label...)
			}
		}
	}
	return append(buf, 0)
}

func readDNSName(pkt []byte, offset, depth int) (string, int, error) {
	if depth > 16 || offset < 0 || offset >= len(pkt) {
		return "", 0, errors.New("invalid DNS name pointer")
	}
	var labels []string
	for cur := offset; cur < len(pkt); {
		n := int(pkt[cur])
		if n == 0 {
			return joinDNSLabels(labels), cur + 1, nil
		}
		if n&0xC0 == 0xC0 {
			if cur+1 >= len(pkt) {
				return "", 0, errors.New("truncated DNS compression pointer")
			}
			target, _, err := readDNSName(pkt, int(binary.BigEndian.Uint16(pkt[cur:cur+2])&0x3FFF), depth+1)
			if err != nil {
				return "", 0, err
			}
			if target = strings.TrimSuffix(target, "."); target != "" {
				labels = append(labels, target)
			}
			return joinDNSLabels(labels), cur + 2, nil
		}
		if cur+1+n > len(pkt) {
			return "", 0, errors.New("truncated DNS label")
		}
		labels, cur = append(labels, string(pkt[cur+1:cur+1+n])), cur+1+n
	}
	return "", 0, errors.New("truncated DNS name")
}

func joinDNSLabels(labels []string) string {
	if len(labels) == 0 {
		return "."
	}
	return strings.Join(labels, ".") + "."
}

func parseTXTRecord(rdata []byte) map[string]string {
	out := map[string]string{}
	for off := 0; off < len(rdata); {
		n := int(rdata[off])
		if off++; n == 0 || off+n > len(rdata) {
			break
		}
		k, v, _ := strings.Cut(string(rdata[off:off+n]), "=")
		out[strings.ToLower(k)] = v
		off += n
	}
	return out
}

func ensureDot(s string) string { return strings.TrimSuffix(s, ".") + "." }

func localNonLoopbackIPv4s() []net.IP {
	addrs, _ := net.InterfaceAddrs()
	var out []net.IP
	for _, a := range addrs {
		if ipNet, ok := a.(*net.IPNet); ok {
			if v4 := ipNet.IP.To4(); v4 != nil && !v4.IsLoopback() && !v4.IsLinkLocalUnicast() {
				out = append(out, v4)
			}
		}
	}
	return out
}
