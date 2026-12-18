package relay

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/hhshii/ClipNest/Packages/ClipNestCoreGo/model"
)

// HTTPError is returned when the Relay returns a non-2xx HTTP status code.
type HTTPError struct {
	StatusCode int
	Body       string
}

func (e *HTTPError) Error() string {
	if e.Body != "" {
		return fmt.Sprintf("clipnest/relay: HTTP %d: %s", e.StatusCode, e.Body)
	}
	return fmt.Sprintf("clipnest/relay: HTTP %d", e.StatusCode)
}

// Client handles HTTP Relay operations: POST /publish, GET /recent, and PUT/GET /blob/:room/:blobID.
type Client struct {
	httpBaseURL   *url.URL
	roomAuthToken string
	httpClient    *http.Client
}

// NewClient constructs a validated Relay HTTP client.
// If httpClient is nil, a safe client with same-origin redirect enforcement is created.
func NewClient(relayBaseURL string, roomAuthToken string, httpClient *http.Client) (*Client, error) {
	parsed, err := ParseBaseURL(relayBaseURL)
	if err != nil {
		return nil, err
	}
	return NewClientFromURL(parsed, roomAuthToken, httpClient)
}

// NewClientFromURL constructs a validated Relay HTTP client from an existing *url.URL.
func NewClientFromURL(relayBaseURL *url.URL, roomAuthToken string, httpClient *http.Client) (*Client, error) {
	httpBase, err := HTTPBaseURL(relayBaseURL)
	if err != nil {
		return nil, err
	}
	if httpClient == nil {
		httpClient = NewSafeHTTPClient(120 * time.Second)
	}
	return &Client{
		httpBaseURL:   httpBase,
		roomAuthToken: strings.TrimSpace(roomAuthToken),
		httpClient:    httpClient,
	}, nil
}

// HTTPBase returns a copy of the normalized HTTP/HTTPS base URL.
func (c *Client) HTTPBase() *url.URL {
	cp := *c.httpBaseURL
	return &cp
}

func (c *Client) applyAuth(req *http.Request, overrideToken string) {
	token := strings.TrimSpace(overrideToken)
	if token == "" {
		token = c.roomAuthToken
	}
	if token != "" {
		req.Header.Set(RoomAuthHeader, token)
	}
}

// PublishEnvelope sends an encrypted SyncEnvelope via HTTP POST /publish?room=...&device=...
func (c *Client) PublishEnvelope(ctx context.Context, envelope model.SyncEnvelope, overrideToken string) error {
	endpoint := c.HTTPBase()
	endpoint.Path = "/publish"
	q := url.Values{}
	q.Set("room", envelope.RoomID)
	q.Set("device", envelope.SenderDeviceID)
	endpoint.RawQuery = q.Encode()

	body, err := json.Marshal(envelope)
	if err != nil {
		return err
	}

	reqCtx, cancel := withDefaultTimeout(ctx, 30*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, endpoint.String(), bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	req.ContentLength = int64(len(body))
	c.applyAuth(req, overrideToken)

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return readHTTPError(resp)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	return nil
}

// DefaultPullRecentLimit is the default cap for GET /recent pull requests.
const DefaultPullRecentLimit = 8

// FetchRecentOptions configures optional cursor and cap query parameters for GET /recent.
type FetchRecentOptions struct {
	Since *time.Time
	Limit int
}

// FetchRecent retrieves hot-cached recent encrypted envelopes via HTTP GET /recent?room=...&device=...
func (c *Client) FetchRecent(ctx context.Context, roomID, deviceID string, overrideToken string) ([]model.SyncEnvelope, error) {
	return c.FetchRecentWithOptions(ctx, roomID, deviceID, overrideToken, FetchRecentOptions{})
}

// FetchRecentWithOptions retrieves hot-cached recent encrypted envelopes with optional `since` (ms) and `limit`.
func (c *Client) FetchRecentWithOptions(
	ctx context.Context,
	roomID, deviceID string,
	overrideToken string,
	opts FetchRecentOptions,
) ([]model.SyncEnvelope, error) {
	endpoint := c.HTTPBase()
	endpoint.Path = "/recent"
	q := url.Values{}
	q.Set("room", strings.TrimSpace(roomID))
	q.Set("device", strings.TrimSpace(deviceID))
	if opts.Since != nil && !opts.Since.IsZero() {
		q.Set("since", strconv.FormatInt(opts.Since.UTC().UnixMilli(), 10))
	}
	if opts.Limit > 0 {
		q.Set("limit", strconv.Itoa(opts.Limit))
	}
	endpoint.RawQuery = q.Encode()

	reqCtx, cancel := withDefaultTimeout(ctx, 15*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, endpoint.String(), nil)
	if err != nil {
		return nil, err
	}
	c.applyAuth(req, overrideToken)

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, readHTTPError(resp)
	}

	var decoded struct {
		OK        bool                 `json:"ok"`
		Envelopes []model.SyncEnvelope `json:"envelopes"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&decoded); err != nil {
		return nil, err
	}
	if decoded.Envelopes == nil {
		return []model.SyncEnvelope{}, nil
	}
	return decoded.Envelopes, nil
}

// UploadBlob uploads an encrypted media blob via PUT /blob/:room/:blobID.
func (c *Client) UploadBlob(ctx context.Context, roomID, blobID string, ciphertext []byte, overrideToken string) error {
	endpoint := c.blobEndpoint(roomID, blobID)
	reqCtx, cancel := withDefaultTimeout(ctx, 120*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodPut, endpoint.String(), bytes.NewReader(ciphertext))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/octet-stream")
	req.ContentLength = int64(len(ciphertext))
	c.applyAuth(req, overrideToken)

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return readHTTPError(resp)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	return nil
}

// DownloadBlob downloads an encrypted media blob via GET /blob/:room/:blobID.
func (c *Client) DownloadBlob(ctx context.Context, roomID, blobID string, overrideToken string) ([]byte, error) {
	endpoint := c.blobEndpoint(roomID, blobID)
	reqCtx, cancel := withDefaultTimeout(ctx, 120*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, endpoint.String(), nil)
	if err != nil {
		return nil, err
	}
	c.applyAuth(req, overrideToken)

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, readHTTPError(resp)
	}
	return io.ReadAll(resp.Body)
}

func (c *Client) blobEndpoint(roomID, blobID string) *url.URL {
	endpoint := c.HTTPBase()
	endpoint.Path = "/blob/" + url.PathEscape(strings.TrimSpace(roomID)) + "/" + url.PathEscape(strings.TrimSpace(blobID))
	return endpoint
}

func withDefaultTimeout(ctx context.Context, d time.Duration) (context.Context, context.CancelFunc) {
	if _, hasDeadline := ctx.Deadline(); hasDeadline {
		return ctx, func() {}
	}
	return context.WithTimeout(ctx, d)
}

func readHTTPError(resp *http.Response) error {
	snippet, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
	return &HTTPError{
		StatusCode: resp.StatusCode,
		Body:       strings.TrimSpace(string(snippet)),
	}
}
