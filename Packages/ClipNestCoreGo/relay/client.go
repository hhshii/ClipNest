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

const DefaultPullRecentLimit = 8

type (
	HTTPError struct {
		StatusCode int
		Body       string
	}
	FetchRecentOptions struct {
		Since *time.Time
		Limit int
	}
	Client struct {
		httpBaseURL   *url.URL
		roomAuthToken string
		httpClient    *http.Client
	}
)

func (e *HTTPError) Error() string {
	if e.Body != "" {
		return fmt.Sprintf("clipnest/relay: HTTP %d: %s", e.StatusCode, e.Body)
	}
	return fmt.Sprintf("clipnest/relay: HTTP %d", e.StatusCode)
}

func NewClient(relayBaseURL, roomAuthToken string, httpClient *http.Client) (*Client, error) {
	parsed, err := ParseBaseURL(relayBaseURL)
	if err != nil {
		return nil, err
	}
	return NewClientFromURL(parsed, roomAuthToken, httpClient)
}

func NewClientFromURL(relayBaseURL *url.URL, roomAuthToken string, httpClient *http.Client) (*Client, error) {
	httpBase, err := HTTPBaseURL(relayBaseURL)
	if err != nil {
		return nil, err
	}
	if httpClient == nil {
		httpClient = NewSafeHTTPClient(120 * time.Second)
	}
	return &Client{httpBaseURL: httpBase, roomAuthToken: strings.TrimSpace(roomAuthToken), httpClient: httpClient}, nil
}

func (c *Client) HTTPBase() *url.URL { cp := *c.httpBaseURL; return &cp }

func (c *Client) endpoint(path string, q url.Values) string {
	u := c.HTTPBase()
	u.Path = path
	if q != nil {
		u.RawQuery = q.Encode()
	}
	return u.String()
}

func (c *Client) doRequest(ctx context.Context, method, rawURL, contentType string, body []byte, overrideToken string, timeout time.Duration, readBody bool) ([]byte, error) {
	reqCtx, cancel := ctx, func() {}
	if _, ok := ctx.Deadline(); !ok {
		reqCtx, cancel = context.WithTimeout(ctx, timeout)
	}
	defer cancel()
	var br io.Reader
	if body != nil {
		br = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(reqCtx, method, rawURL, br)
	if err != nil {
		return nil, err
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	if body != nil {
		req.ContentLength = int64(len(body))
	}
	if token := strings.TrimSpace(overrideToken); token != "" {
		req.Header.Set(RoomAuthHeader, token)
	} else if c.roomAuthToken != "" {
		req.Header.Set(RoomAuthHeader, c.roomAuthToken)
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		snippet, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return nil, &HTTPError{resp.StatusCode, strings.TrimSpace(string(snippet))}
	}
	if !readBody {
		_, _ = io.Copy(io.Discard, resp.Body)
		return nil, nil
	}
	return io.ReadAll(resp.Body)
}

func (c *Client) PublishEnvelope(ctx context.Context, env model.SyncEnvelope, overrideToken string) error {
	body, err := json.Marshal(env)
	if err != nil {
		return err
	}
	u := c.endpoint("/publish", url.Values{"room": {env.RoomID}, "device": {env.SenderDeviceID}})
	_, err = c.doRequest(ctx, http.MethodPost, u, "application/json", body, overrideToken, 30*time.Second, false)
	return err
}

func (c *Client) FetchRecent(ctx context.Context, roomID, deviceID, overrideToken string) ([]model.SyncEnvelope, error) {
	return c.FetchRecentWithOptions(ctx, roomID, deviceID, overrideToken, FetchRecentOptions{})
}

func (c *Client) FetchRecentWithOptions(ctx context.Context, roomID, deviceID, overrideToken string, opts FetchRecentOptions) ([]model.SyncEnvelope, error) {
	q := url.Values{"room": {strings.TrimSpace(roomID)}, "device": {strings.TrimSpace(deviceID)}}
	if opts.Since != nil && !opts.Since.IsZero() {
		q.Set("since", strconv.FormatInt(opts.Since.UTC().UnixMilli(), 10))
	}
	if opts.Limit > 0 {
		q.Set("limit", strconv.Itoa(opts.Limit))
	}
	raw, err := c.doRequest(ctx, http.MethodGet, c.endpoint("/recent", q), "", nil, overrideToken, 15*time.Second, true)
	if err != nil {
		return nil, err
	}
	var decoded struct {
		Envelopes []model.SyncEnvelope `json:"envelopes"`
	}
	if err := json.Unmarshal(raw, &decoded); err != nil {
		return nil, err
	}
	if decoded.Envelopes == nil {
		return []model.SyncEnvelope{}, nil
	}
	return decoded.Envelopes, nil
}

func (c *Client) blobURL(roomID, blobID string) string {
	return c.endpoint("/blob/"+url.PathEscape(strings.TrimSpace(roomID))+"/"+url.PathEscape(strings.TrimSpace(blobID)), nil)
}

func (c *Client) UploadBlob(ctx context.Context, roomID, blobID string, ciphertext []byte, overrideToken string) error {
	_, err := c.doRequest(ctx, http.MethodPut, c.blobURL(roomID, blobID), "application/octet-stream", ciphertext, overrideToken, 120*time.Second, false)
	return err
}

func (c *Client) DownloadBlob(ctx context.Context, roomID, blobID, overrideToken string) ([]byte, error) {
	return c.doRequest(ctx, http.MethodGet, c.blobURL(roomID, blobID), "", nil, overrideToken, 120*time.Second, true)
}
