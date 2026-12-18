package relay

import (
	"errors"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	// RoomAuthHeader is the HTTP header carrying the 64-char hex roomAuthToken.
	RoomAuthHeader = "X-ClipNest-Room-Auth"
)

var (
	ErrInvalidEndpoint = errors.New("clipnest/relay: invalid or insecure relay endpoint")
)

// ParseBaseURL validates a user-supplied Relay base URL matching Swift RelayEndpoint.
// Allowed: https:// and wss:// for any non-empty host; http:// and ws:// ONLY for loopback
// (localhost, ::1, or strict dotted-quad 127.x.y.z). Rejects userinfo and empty hosts.
func ParseBaseURL(raw string) (*url.URL, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil, ErrInvalidEndpoint
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return nil, ErrInvalidEndpoint
	}
	return validateURL(u)
}

func validateURL(u *url.URL) (*url.URL, error) {
	if u == nil || u.User != nil {
		return nil, ErrInvalidEndpoint
	}
	scheme := strings.ToLower(u.Scheme)
	host := strings.ToLower(u.Hostname())
	if host == "" {
		return nil, ErrInvalidEndpoint
	}
	// Reject explicit empty port or non-numeric port
	if port := u.Port(); port != "" {
		n, err := strconv.Atoi(port)
		if err != nil || n < 1 || n > 65535 {
			return nil, ErrInvalidEndpoint
		}
	}
	switch scheme {
	case "wss", "https":
		// allowed for any valid host
	case "ws", "http":
		if !isLoopbackHost(host) {
			return nil, ErrInvalidEndpoint
		}
	default:
		return nil, ErrInvalidEndpoint
	}
	cloned := *u
	cloned.Scheme = scheme
	return &cloned, nil
}

func isLoopbackHost(host string) bool {
	if host == "localhost" || host == "::1" || host == "[::1]" {
		return true
	}
	// Require strict canonical dotted-quad 127.x.y.z (rejects shorthand like "127.1" or "127.01.0.1").
	octets := strings.Split(host, ".")
	if len(octets) != 4 || octets[0] != "127" {
		return false
	}
	for _, octet := range octets {
		n, err := strconv.Atoi(octet)
		if err != nil || n < 0 || n > 255 || strconv.Itoa(n) != octet {
			return false
		}
	}
	return true
}

// HTTPBaseURL normalizes a validated Relay URL to its HTTP/HTTPS root (clearing path/query/fragment).
func HTTPBaseURL(baseURL *url.URL) (*url.URL, error) {
	v, err := validateURL(baseURL)
	if err != nil {
		return nil, err
	}
	switch v.Scheme {
	case "wss", "https":
		v.Scheme = "https"
	case "ws", "http":
		v.Scheme = "http"
	default:
		return nil, ErrInvalidEndpoint
	}
	v.Path = ""
	v.RawPath = ""
	v.RawQuery = ""
	v.Fragment = ""
	return v, nil
}

// WebSocketURL constructs the validated `/ws?room=...&device=...` URL for RelayTransport.
func WebSocketURL(baseURL *url.URL, roomID, deviceID string) (*url.URL, error) {
	return WebSocketURLWithOptions(baseURL, roomID, deviceID, nil, 0)
}

// WebSocketURLWithOptions constructs the validated `/ws` URL with optional `since` (epoch ms)
// and `replay_limit` query parameters for bounded reconnect replay.
func WebSocketURLWithOptions(baseURL *url.URL, roomID, deviceID string, since *time.Time, replayLimit int) (*url.URL, error) {
	trimmedRoom := strings.TrimSpace(roomID)
	trimmedDevice := strings.TrimSpace(deviceID)
	if trimmedRoom == "" || trimmedDevice == "" {
		return nil, ErrInvalidEndpoint
	}
	v, err := validateURL(baseURL)
	if err != nil {
		return nil, err
	}
	switch v.Scheme {
	case "wss", "https":
		v.Scheme = "wss"
	case "ws", "http":
		v.Scheme = "ws"
	default:
		return nil, ErrInvalidEndpoint
	}
	v.Path = "/ws"
	v.RawPath = ""
	v.Fragment = ""
	q := url.Values{}
	q.Set("room", trimmedRoom)
	q.Set("device", trimmedDevice)
	if since != nil && !since.IsZero() {
		q.Set("since", strconv.FormatInt(since.UTC().UnixMilli(), 10))
	}
	if replayLimit > 0 {
		q.Set("replay_limit", strconv.Itoa(replayLimit))
	}
	v.RawQuery = q.Encode()
	return v, nil
}

// AllowsRedirect enforces the same-origin, same-security-class redirect policy
// matching Swift RelayEndpoint.allowsRedirect.
func AllowsRedirect(original, redirected *url.URL) bool {
	orig, err := validateURL(original)
	if err != nil {
		return false
	}
	redir, err := validateURL(redirected)
	if err != nil {
		return false
	}
	if !strings.EqualFold(orig.Hostname(), redir.Hostname()) {
		return false
	}
	origSecure := orig.Scheme == "https" || orig.Scheme == "wss"
	redirSecure := redir.Scheme == "https" || redir.Scheme == "wss"
	if origSecure != redirSecure {
		return false
	}
	defaultPort := 80
	if origSecure {
		defaultPort = 443
	}
	return effectivePort(orig, defaultPort) == effectivePort(redir, defaultPort)
}

func effectivePort(u *url.URL, defaultPort int) int {
	if p := u.Port(); p != "" {
		if n, err := strconv.Atoi(p); err == nil {
			return n
		}
	}
	return defaultPort
}

// NewSafeHTTPClient returns an http.Client that refuses cross-origin or security-downgrading redirects
// so X-ClipNest-Room-Auth is never leaked to an untrusted origin.
func NewSafeHTTPClient(timeout time.Duration) *http.Client {
	transport := &http.Transport{
		Proxy: http.ProxyFromEnvironment,
		DialContext: (&net.Dialer{
			Timeout:   15 * time.Second,
			KeepAlive: 30 * time.Second,
		}).DialContext,
		ForceAttemptHTTP2:     true,
		MaxIdleConns:          16,
		IdleConnTimeout:       60 * time.Second,
		TLSHandshakeTimeout:   10 * time.Second,
		ExpectContinueTimeout: 1 * time.Second,
	}
	return &http.Client{
		Transport: transport,
		Timeout:   timeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) == 0 || len(via) >= 10 {
				return http.ErrUseLastResponse
			}
			orig := via[0].URL
			if !AllowsRedirect(orig, req.URL) {
				return http.ErrUseLastResponse
			}
			// Preserve room auth header across validated same-origin redirect
			if token := via[0].Header.Get(RoomAuthHeader); token != "" && req.Header.Get(RoomAuthHeader) == "" {
				req.Header.Set(RoomAuthHeader, token)
			}
			return nil
		},
	}
}
