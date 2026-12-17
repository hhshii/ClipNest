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
	// ServiceType matches Swift AppGroupConfig.bonjourServiceType.
	ServiceType = "_clipnest._tcp"
	// MDNSDomain is the local multicast DNS domain.
	MDNSDomain = "local."
	// ServiceFullName is the FQDN queried/advertised over mDNS.
	ServiceFullName = "_clipnest._tcp.local."
	// TXTRoomTagKey matches Swift LANTransport NWTXTRecord(["r": credentials.roomTag]).
	TXTRoomTagKey = "r"
	// MDNSMulticastIPv4 is the standard RFC 6762 IPv4 mDNS multicast address.
	MDNSMulticastIPv4 = "224.0.0.251:5353"

	dnsTypeA   uint16 = 1
	dnsTypePTR uint16 = 12
	dnsTypeTXT uint16 = 16
	dnsTypeSRV uint16 = 33
	dnsClassIN uint16 = 1
)

// ServiceName returns the ClipNest Bonjour instance name ("clipnest-<first 8 chars of deviceID>").
func ServiceName(deviceID string) string {
	trimmed := strings.TrimSpace(deviceID)
	if len(trimmed) > 8 {
		trimmed = trimmed[:8]
	}
	if trimmed == "" {
		trimmed = "device"
	}
	return "clipnest-" + trimmed
}

// Peer represents a LAN peer discovered via mDNS `_clipnest._tcp`.
type Peer struct {
	InstanceName string
	Host         string
	Port         uint16
	V2Port       uint16
	RoomTag      string
	Addrs        []net.IP
	SeenAt       time.Time
}

// BuildMDNSQuery constructs an RFC 6762 PTR query packet for `_clipnest._tcp.local.`.
func BuildMDNSQuery(serviceFQDN string) []byte {
	if serviceFQDN == "" {
		serviceFQDN = ServiceFullName
	}
	buf := make([]byte, 12, 64)
	// Header: ID=0, Flags=0 (standard query), QDCOUNT=1
	binary.BigEndian.PutUint16(buf[4:6], 1)
	buf = appendDNSName(buf, serviceFQDN)
	buf = binary.BigEndian.AppendUint16(buf, dnsTypePTR)
	buf = binary.BigEndian.AppendUint16(buf, dnsClassIN)
	return buf
}

// BuildMDNSAnnouncement constructs an unsolicited RFC 6762 mDNS response advertising
// `_clipnest._tcp.local.` with PTR, SRV, TXT (`r=<roomTag>`), and optional A records.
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

	anCount := uint16(3 + len(validIPv4))
	buf := make([]byte, 12, 256)
	// Header: ID=0, Flags=0x8400 (QR=1, AA=1), ANCOUNT=anCount
	binary.BigEndian.PutUint16(buf[2:4], 0x8400)
	binary.BigEndian.PutUint16(buf[6:8], anCount)

	// 1. PTR: _clipnest._tcp.local. -> <instance>.<service>
	ptrData := appendDNSName(nil, instanceFQDN)
	buf = appendRR(buf, ServiceFullName, dnsTypePTR, dnsClassIN, ttlSeconds, ptrData)

	// 2. SRV: <instance>.<service> -> priority=0, weight=0, port, target=hostFQDN
	srvData := make([]byte, 0, 6+len(hostFQDN)+2)
	srvData = binary.BigEndian.AppendUint16(srvData, 0)
	srvData = binary.BigEndian.AppendUint16(srvData, 0)
	srvData = binary.BigEndian.AppendUint16(srvData, port)
	srvData = appendDNSName(srvData, hostFQDN)
	buf = appendRR(buf, instanceFQDN, dnsTypeSRV, dnsClassIN|0x8000, ttlSeconds, srvData)

	// 3. TXT: <instance>.<service> -> "r=<roomTag>", "v=2"
	txtEntries := []string{
		TXTRoomTagKey + "=" + strings.ToLower(strings.TrimSpace(roomTag)),
		"v=2",
	}
	txtData := make([]byte, 0, 32)
	for _, entry := range txtEntries {
		if len(entry) <= 255 {
			txtData = append(txtData, byte(len(entry)))
			txtData = append(txtData, []byte(entry)...)
		}
	}
	buf = appendRR(buf, instanceFQDN, dnsTypeTXT, dnsClassIN|0x8000, ttlSeconds, txtData)

	// 4. A records for local IPv4 addresses
	for _, ip4 := range validIPv4 {
		buf = appendRR(buf, hostFQDN, dnsTypeA, dnsClassIN|0x8000, ttlSeconds, ip4)
	}

	return buf
}

// ParseMDNSPacket extracts discovered `_clipnest._tcp` peers from a raw mDNS UDP packet.
func ParseMDNSPacket(pkt []byte, now time.Time) ([]Peer, error) {
	if len(pkt) < 12 {
		return nil, errors.New("clipnest/lan: truncated mDNS header")
	}
	qdCount := int(binary.BigEndian.Uint16(pkt[4:6]))
	anCount := int(binary.BigEndian.Uint16(pkt[6:8]))
	nsCount := int(binary.BigEndian.Uint16(pkt[8:10]))
	arCount := int(binary.BigEndian.Uint16(pkt[10:12]))

	off := 12
	for i := 0; i < qdCount; i++ {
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
	ptrs := map[string]struct{}{}
	srvs := map[string]srvInfo{}
	txts := map[string]map[string]string{}
	addrs := map[string][]net.IP{}

	totalRRs := anCount + nsCount + arCount
	for i := 0; i < totalRRs && off < len(pkt); i++ {
		name, next, err := readDNSName(pkt, off, 0)
		if err != nil || next+10 > len(pkt) {
			break
		}
		rrType := binary.BigEndian.Uint16(pkt[next : next+2])
		rdLen := int(binary.BigEndian.Uint16(pkt[next+8 : next+10]))
		rdataStart := next + 10
		rdataEnd := rdataStart + rdLen
		if rdataEnd > len(pkt) {
			break
		}
		off = rdataEnd

		lowerName := strings.ToLower(name)
		switch rrType {
		case dnsTypePTR:
			if lowerName == ServiceFullName {
				target, _, err := readDNSName(pkt, rdataStart, 0)
				if err == nil {
					ptrs[target] = struct{}{}
				}
			}
		case dnsTypeSRV:
			if rdLen >= 6 {
				port := binary.BigEndian.Uint16(pkt[rdataStart+4 : rdataStart+6])
				target, _, err := readDNSName(pkt, rdataStart+6, 0)
				if err == nil {
					srvs[lowerName] = srvInfo{host: target, port: port}
				}
			}
		case dnsTypeTXT:
			txts[lowerName] = parseTXTRecord(pkt[rdataStart:rdataEnd])
		case dnsTypeA:
			if rdLen == 4 {
				ip := make(net.IP, 4)
				copy(ip, pkt[rdataStart:rdataEnd])
				addrs[lowerName] = append(addrs[lowerName], ip)
			}
		}
	}

	// Collect candidate instance FQDNs from PTR, SRV, and TXT entries under _clipnest._tcp.local.
	candidates := map[string]string{} // lower -> original
	suffix := "." + ServiceFullName
	for fqdn := range ptrs {
		candidates[strings.ToLower(fqdn)] = fqdn
	}
	for lower := range srvs {
		if strings.HasSuffix(lower, suffix) {
			if _, ok := candidates[lower]; !ok {
				candidates[lower] = lower
			}
		}
	}
	for lower := range txts {
		if strings.HasSuffix(lower, suffix) {
			if _, ok := candidates[lower]; !ok {
				candidates[lower] = lower
			}
		}
	}

	peers := make([]Peer, 0, len(candidates))
	for lower, orig := range candidates {
		if !strings.HasSuffix(lower, suffix) {
			continue
		}
		instance := orig[:len(orig)-len(suffix)]
		srv := srvs[lower]
		txt := txts[lower]
		var v2Port uint16
		if strings.TrimSpace(txt["v"]) == "2" && srv.port > 0 {
			v2Port = srv.port
		} else if rawX := strings.TrimSpace(txt["x"]); rawX != "" {
			if parsed, err := strconv.Atoi(rawX); err == nil && parsed > 0 && parsed <= 65535 {
				v2Port = uint16(parsed)
			}
		}
		peer := Peer{
			InstanceName: instance,
			Host:         srv.host,
			Port:         srv.port,
			V2Port:       v2Port,
			RoomTag:      strings.ToLower(txt[TXTRoomTagKey]),
			SeenAt:       now,
		}
		if srv.host != "" {
			peer.Addrs = append([]net.IP(nil), addrs[strings.ToLower(srv.host)]...)
		}
		peers = append(peers, peer)
	}
	return peers, nil
}

// MDNSDiscovery browses and optionally advertises `_clipnest._tcp.local.` over IPv4 multicast UDP.
type MDNSDiscovery struct {
	LocalInstance string
	RoomTag       string
	AdvertisePort uint16
	HostName      string
	OnPeer        func(Peer)

	mu     sync.RWMutex
	peers  map[string]Peer
	cancel context.CancelFunc
	doneCh chan struct{}
	conn   *net.UDPConn
}

// NewMDNSDiscovery constructs an mDNS discovery helper for `_clipnest._tcp`.
func NewMDNSDiscovery(deviceID, roomTag string, advertisePort uint16, onPeer func(Peer)) *MDNSDiscovery {
	host, err := localMDNSHost()
	if err != nil {
		host = "clipnest.local."
	}
	return &MDNSDiscovery{
		LocalInstance: ServiceName(deviceID),
		RoomTag:       strings.ToLower(strings.TrimSpace(roomTag)),
		AdvertisePort: advertisePort,
		HostName:      host,
		OnPeer:        onPeer,
		peers:         make(map[string]Peer),
	}
}

// Start joins IPv4 mDNS multicast (224.0.0.251:5353), queries `_clipnest._tcp.local.`,
// and advertises the local instance if AdvertisePort > 0.
func (d *MDNSDiscovery) Start(ctx context.Context) error {
	d.mu.Lock()
	if d.cancel != nil {
		d.mu.Unlock()
		return nil
	}
	groupAddr, err := net.ResolveUDPAddr("udp4", MDNSMulticastIPv4)
	if err != nil {
		d.mu.Unlock()
		return err
	}
	conn, err := net.ListenMulticastUDP("udp4", nil, groupAddr)
	if err != nil {
		d.mu.Unlock()
		return fmt.Errorf("clipnest/lan: listen multicast mDNS: %w", err)
	}
	runCtx, cancel := context.WithCancel(ctx)
	d.conn = conn
	d.cancel = cancel
	d.doneCh = make(chan struct{})
	doneCh := d.doneCh
	d.mu.Unlock()

	go d.loop(runCtx, conn, groupAddr, doneCh)
	return nil
}

// Stop terminates mDNS browsing and closes the multicast socket.
func (d *MDNSDiscovery) Stop() {
	d.mu.Lock()
	cancel := d.cancel
	conn := d.conn
	doneCh := d.doneCh
	d.cancel = nil
	d.conn = nil
	d.doneCh = nil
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

// Peers returns a snapshot of discovered peers matching this room's `r=<lanRoomTag>`.
func (d *MDNSDiscovery) Peers() []Peer {
	d.mu.RLock()
	defer d.mu.RUnlock()
	out := make([]Peer, 0, len(d.peers))
	for _, p := range d.peers {
		out = append(out, p)
	}
	return out
}

// ProcessPacket feeds an mDNS packet into the discovery peer table (exported for unit tests).
func (d *MDNSDiscovery) ProcessPacket(pkt []byte, now time.Time) []Peer {
	found, err := ParseMDNSPacket(pkt, now)
	if err != nil {
		return nil
	}
	var matched []Peer
	for _, peer := range found {
		if strings.EqualFold(peer.InstanceName, d.LocalInstance) {
			continue
		}
		if d.RoomTag != "" && !strings.EqualFold(peer.RoomTag, d.RoomTag) {
			continue
		}
		d.mu.Lock()
		d.peers[strings.ToLower(peer.InstanceName)] = peer
		cb := d.OnPeer
		d.mu.Unlock()
		matched = append(matched, peer)
		if cb != nil {
			cb(peer)
		}
	}
	return matched
}

func (d *MDNSDiscovery) loop(ctx context.Context, conn *net.UDPConn, groupAddr *net.UDPAddr, doneCh chan struct{}) {
	defer close(doneCh)

	sendQueryAndAnnounce := func() {
		_, _ = conn.WriteToUDP(BuildMDNSQuery(ServiceFullName), groupAddr)
		if d.AdvertisePort > 0 && d.RoomTag != "" {
			pkt := BuildMDNSAnnouncement(d.LocalInstance, d.HostName, d.AdvertisePort, d.RoomTag, localNonLoopbackIPv4s(), 120)
			_, _ = conn.WriteToUDP(pkt, groupAddr)
		}
	}

	sendQueryAndAnnounce()

	stopTick := make(chan struct{})
	go func() {
		ticker := time.NewTicker(15 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				_ = conn.Close()
				return
			case <-stopTick:
				return
			case <-ticker.C:
				sendQueryAndAnnounce()
			}
		}
	}()

	buf := make([]byte, 4096)
	for {
		n, _, err := conn.ReadFromUDP(buf)
		if err != nil {
			break
		}
		d.ProcessPacket(buf[:n], time.Now().UTC())
	}
	close(stopTick)
}

func appendRR(buf []byte, name string, rrType, rrClass uint16, ttl uint32, rdata []byte) []byte {
	buf = appendDNSName(buf, name)
	buf = binary.BigEndian.AppendUint16(buf, rrType)
	buf = binary.BigEndian.AppendUint16(buf, rrClass)
	buf = binary.BigEndian.AppendUint32(buf, ttl)
	buf = binary.BigEndian.AppendUint16(buf, uint16(len(rdata)))
	buf = append(buf, rdata...)
	return buf
}

func appendDNSName(buf []byte, fqdn string) []byte {
	trimmed := strings.TrimSuffix(fqdn, ".")
	if trimmed != "" {
		for _, label := range strings.Split(trimmed, ".") {
			if len(label) == 0 || len(label) > 63 {
				continue
			}
			buf = append(buf, byte(len(label)))
			buf = append(buf, []byte(label)...)
		}
	}
	return append(buf, 0)
}

func readDNSName(pkt []byte, offset int, depth int) (string, int, error) {
	if depth > 16 || offset < 0 || offset >= len(pkt) {
		return "", 0, errors.New("invalid DNS name pointer")
	}
	var labels []string
	cur := offset
	jumped := false
	nextAfter := offset

	for {
		if cur >= len(pkt) {
			return "", 0, errors.New("truncated DNS name")
		}
		length := int(pkt[cur])
		if length == 0 {
			if !jumped {
				nextAfter = cur + 1
			}
			break
		}
		if length&0xC0 == 0xC0 {
			if cur+1 >= len(pkt) {
				return "", 0, errors.New("truncated DNS compression pointer")
			}
			ptr := int(binary.BigEndian.Uint16(pkt[cur:cur+2]) & 0x3FFF)
			if !jumped {
				nextAfter = cur + 2
				jumped = true
			}
			target, _, err := readDNSName(pkt, ptr, depth+1)
			if err != nil {
				return "", 0, err
			}
			if target != "" {
				labels = append(labels, strings.TrimSuffix(target, "."))
			}
			break
		}
		cur++
		if cur+length > len(pkt) {
			return "", 0, errors.New("truncated DNS label")
		}
		labels = append(labels, string(pkt[cur:cur+length]))
		cur += length
		if !jumped {
			nextAfter = cur
		}
	}

	if len(labels) == 0 {
		return ".", nextAfter, nil
	}
	return strings.Join(labels, ".") + ".", nextAfter, nil
}

func parseTXTRecord(rdata []byte) map[string]string {
	out := make(map[string]string)
	off := 0
	for off < len(rdata) {
		n := int(rdata[off])
		off++
		if n == 0 || off+n > len(rdata) {
			break
		}
		kv := string(rdata[off : off+n])
		off += n
		if idx := strings.IndexByte(kv, '='); idx >= 0 {
			out[strings.ToLower(kv[:idx])] = kv[idx+1:]
		} else {
			out[strings.ToLower(kv)] = ""
		}
	}
	return out
}

func ensureDot(s string) string {
	if strings.HasSuffix(s, ".") {
		return s
	}
	return s + "."
}

func localMDNSHost() (string, error) {
	// Keep pure-Go stdlib compatible on all platforms.
	ifaces, err := net.Interfaces()
	if err != nil || len(ifaces) == 0 {
		return "clipnest.local.", err
	}
	return "clipnest.local.", nil
}

func localNonLoopbackIPv4s() []net.IP {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil
	}
	var out []net.IP
	for _, a := range addrs {
		ipNet, ok := a.(*net.IPNet)
		if !ok {
			continue
		}
		v4 := ipNet.IP.To4()
		if v4 != nil && !v4.IsLoopback() && !v4.IsLinkLocalUnicast() {
			out = append(out, v4)
		}
	}
	return out
}
