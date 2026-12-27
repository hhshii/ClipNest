package relay

import (
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const RoomAuthHeader = "X-ClipNest-Room-Auth"

var ErrInvalidEndpoint = errors.New("clipnest/relay: invalid or insecure relay endpoint")

func ParseBaseURL(raw string) (*url.URL, error) {
	if t := strings.TrimSpace(raw); t != "" {
		if u, err := url.Parse(t); err == nil {
			return validateURL(u)
		}
	}
	return nil, ErrInvalidEndpoint
}

func validateURL(u *url.URL) (*url.URL, error) {
	if u == nil || u.User != nil {
		return nil, ErrInvalidEndpoint
	}
	scheme, host := strings.ToLower(u.Scheme), strings.ToLower(u.Hostname())
	if host == "" {
		return nil, ErrInvalidEndpoint
	}
	if port := u.Port(); port != "" {
		if n, err := strconv.Atoi(port); err != nil || n < 1 || n > 65535 {
			return nil, ErrInvalidEndpoint
		}
	}
	switch scheme {
	case "wss", "https":
	case "ws", "http":
		if host != "localhost" && host != "::1" && host != "[::1]" {
			if addr, err := netip.ParseAddr(host); err != nil || !addr.Is4() || addr.As4()[0] != 127 {
				return nil, ErrInvalidEndpoint
			}
		}
	default:
		return nil, ErrInvalidEndpoint
	}
	cloned := *u
	cloned.Scheme = scheme
	return &cloned, nil
}

func normalizeBase(baseURL *url.URL, ws bool) (*url.URL, error) {
	v, err := validateURL(baseURL)
	if err != nil {
		return nil, err
	}
	secure := v.Scheme == "wss" || v.Scheme == "https"
	switch {
	case ws && secure:
		v.Scheme = "wss"
	case ws:
		v.Scheme = "ws"
	case secure:
		v.Scheme = "https"
	default:
		v.Scheme = "http"
	}
	v.Path, v.RawPath, v.RawQuery, v.Fragment = "", "", "", ""
	return v, nil
}

func HTTPBaseURL(baseURL *url.URL) (*url.URL, error) { return normalizeBase(baseURL, false) }
func WebSocketURL(baseURL *url.URL, roomID, deviceID string) (*url.URL, error) {
	return WebSocketURLWithOptions(baseURL, roomID, deviceID, nil, 0)
}

func WebSocketURLWithOptions(baseURL *url.URL, roomID, deviceID string, since *time.Time, replayLimit int) (*url.URL, error) {
	room, dev := strings.TrimSpace(roomID), strings.TrimSpace(deviceID)
	if room == "" || dev == "" {
		return nil, ErrInvalidEndpoint
	}
	v, err := normalizeBase(baseURL, true)
	if err != nil {
		return nil, err
	}
	v.Path = "/ws"
	q := url.Values{"room": {room}, "device": {dev}}
	if since != nil && !since.IsZero() {
		q.Set("since", strconv.FormatInt(since.UTC().UnixMilli(), 10))
	}
	if replayLimit > 0 {
		q.Set("replay_limit", strconv.Itoa(replayLimit))
	}
	v.RawQuery = q.Encode()
	return v, nil
}

func AllowsRedirect(original, redirected *url.URL) bool {
	orig, err1 := validateURL(original)
	redir, err2 := validateURL(redirected)
	origSec := err1 == nil && (orig.Scheme == "https" || orig.Scheme == "wss")
	redirSec := err2 == nil && (redir.Scheme == "https" || redir.Scheme == "wss")
	if err1 != nil || err2 != nil || !strings.EqualFold(orig.Hostname(), redir.Hostname()) || origSec != redirSec {
		return false
	}
	defPort := 80
	if origSec {
		defPort = 443
	}
	portOf := func(u *url.URL) int {
		if n, err := strconv.Atoi(u.Port()); err == nil && u.Port() != "" {
			return n
		}
		return defPort
	}
	return portOf(orig) == portOf(redir)
}

func NewSafeHTTPClient(timeout time.Duration) *http.Client {
	return &http.Client{
		Timeout: timeout,
		Transport: &http.Transport{
			Proxy: http.ProxyFromEnvironment, ForceAttemptHTTP2: true, MaxIdleConns: 16,
			DialContext:           (&net.Dialer{Timeout: 15 * time.Second, KeepAlive: 30 * time.Second}).DialContext,
			IdleConnTimeout:       60 * time.Second,
			TLSHandshakeTimeout:   10 * time.Second,
			ExpectContinueTimeout: 1 * time.Second,
		},
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) == 0 || len(via) >= 10 || !AllowsRedirect(via[0].URL, req.URL) {
				return http.ErrUseLastResponse
			}
			if token := via[0].Header.Get(RoomAuthHeader); token != "" && req.Header.Get(RoomAuthHeader) == "" {
				req.Header.Set(RoomAuthHeader, token)
			}
			return nil
		},
	}
}
