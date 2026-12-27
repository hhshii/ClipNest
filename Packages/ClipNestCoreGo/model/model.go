package model

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
)

type (
	ClipContentKind string
	SyncChannelKind string
)

const (
	KindText               ClipContentKind = "text"
	KindURL                ClipContentKind = "url"
	KindImage              ClipContentKind = "image"
	KindVideo              ClipContentKind = "video"
	KindColor              ClipContentKind = "color"
	KindFile               ClipContentKind = "file"
	ChannelLAN             SyncChannelKind = "lan"
	ChannelRelay           SyncChannelKind = "relay"
	ChannelCloudKit        SyncChannelKind = "cloudKit"
	SyncKeyPrefix                          = "clipnest-key:"
	PairingURIPrefix                       = "clipnest-pair://"
	KDF2SaltPrefix                         = "clipnest-kdf2:"
	DefaultRelayURL                        = ""
	DefaultMaxHistoryCount                 = 500
	CurrentEnvelopeVersion                 = 1
)

func DefaultRelayURLFromEnv() string { return strings.TrimSpace(os.Getenv("CLIPNEST_DEFAULT_RELAY_URL")) }
func SHA256Hex(data []byte) string   { s := sha256.Sum256(data); return hex.EncodeToString(s[:]) }

func If[T any](cond bool, a, b T) T {
	if cond {
		return a
	}
	return b
}

func ClonePtr[T any](p *T) *T {
	if p == nil {
		return nil
	}
	v := *p
	return &v
}

func Deref[T any](p *T) (zero T) {
	if p != nil {
		return *p
	}
	return zero
}

func PtrIf[T comparable](v T) *T {
	var zero T
	return If(v == zero, (*T)(nil), &v)
}

func NewUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic("clipnest/model: crypto/rand failed: " + err.Error())
	}
	b[6], b[8] = (b[6]&0x0f)|0x40, (b[8]&0x3f)|0x80
	return fmt.Sprintf("%08X-%04X-%04X-%04X-%012X", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

func MonotonicUpdatedAt(prev, now time.Time) time.Time {
	next, minNext := now.UTC(), prev.Add(time.Millisecond)
	return If(minNext.After(next), minNext, next)
}

func SameFileStat(a, b os.FileInfo) bool {
	return a != nil && b != nil && a.Size() == b.Size() && a.ModTime().Equal(b.ModTime()) && os.SameFile(a, b)
}

func WriteFileAtomic(path string, data []byte, perm os.FileMode) (err error) {
	dir := filepath.Dir(path)
	if err = os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".clipnest-tmp-*")
	if err != nil {
		return err
	}
	tmpPath, closed := tmp.Name(), false
	defer func() {
		if !closed {
			_ = tmp.Close()
		}
		if err != nil {
			_ = os.Remove(tmpPath)
		}
	}()
	if err = tmp.Chmod(perm); err == nil {
		_, err = tmp.Write(data)
	}
	if err == nil {
		err = tmp.Sync()
	}
	if err == nil {
		closed = true
		err = tmp.Close()
	}
	if err == nil {
		err = os.Rename(tmpPath, path)
	}
	return err
}

// TTLSet is a bounded thread-safe set of keys with per-entry expiration.
type TTLSet struct {
	mu      sync.Mutex
	entries map[string]time.Time
}

func (s *TTLSet) pruneLocked(now time.Time) {
	for k, t := range s.entries {
		if !t.After(now) {
			delete(s.entries, k)
		}
	}
}

func (s *TTLSet) Add(keys []string, ttl time.Duration, maxEntries int) {
	if len(keys) == 0 {
		return
	}
	now := time.Now()
	exp := now.Add(ttl)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.entries == nil {
		s.entries = map[string]time.Time{}
	}
	s.pruneLocked(now)
	for _, k := range keys {
		if _, ok := s.entries[k]; !ok && maxEntries > 0 && len(s.entries) >= maxEntries {
			var oldK string
			var oldT time.Time
			for ek, et := range s.entries {
				if oldK == "" || et.Before(oldT) {
					oldK, oldT = ek, et
				}
			}
			delete(s.entries, oldK)
		}
		s.entries[k] = exp
	}
}

// Empty lets callers skip expensive payload hashing before the first remote capture.
func (s *TTLSet) Empty() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.entries) == 0
}

func (s *TTLSet) Contains(keys []string) bool {
	if len(keys) == 0 {
		return false
	}
	now := time.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	return slices.ContainsFunc(keys, func(k string) bool { return s.entries[k].After(now) })
}

type Timestamp struct{ time.Time }

func NewTimestamp(t time.Time) Timestamp { return Timestamp{Time: t.UTC().Truncate(time.Second)} }
func NowTimestamp() Timestamp            { return NewTimestamp(time.Now()) }
func (ts Timestamp) MarshalJSON() ([]byte, error) {
	return json.Marshal(ts.Time.UTC().Truncate(time.Second).Format(time.RFC3339))
}
func (ts *Timestamp) UnmarshalJSON(data []byte) error {
	var raw string
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	parsed, err := time.Parse(time.RFC3339Nano, raw)
	ts.Time = parsed.UTC()
	return err
}

type (
	ClipItem struct {
		ID                 string          `json:"id"`
		Kind               ClipContentKind `json:"kind"`
		Text               *string         `json:"text,omitempty"`
		PayloadData        []byte          `json:"payloadData,omitempty"`
		ThumbnailData      []byte          `json:"thumbnailData,omitempty"`
		MediaFileName      *string         `json:"mediaFileName,omitempty"`
		MediaMimeType      *string         `json:"mediaMimeType,omitempty"`
		MediaByteSize      *int            `json:"mediaByteSize,omitempty"`
		RemoteBlobID       *string         `json:"remoteBlobID,omitempty"`
		LocalMediaFileName *string         `json:"localMediaFileName,omitempty"`
		ContentHash        string          `json:"contentHash"`
		OriginDeviceID     string          `json:"originDeviceID"`
		OriginDeviceName   string          `json:"originDeviceName"`
		IsPinned           bool            `json:"isPinned"`
		Tags               []string        `json:"tags"`
		CreatedAt          Timestamp       `json:"createdAt"`
		UpdatedAt          Timestamp       `json:"updatedAt"`
		ExpiresAt          *Timestamp      `json:"expiresAt,omitempty"`
		DeletedAt          *Timestamp      `json:"deletedAt,omitempty"`
		HLCTimestamp       *string         `json:"hlcTimestamp,omitempty"`
	}
	SyncEnvelope struct {
		Version        int       `json:"version"`
		MessageID      string    `json:"messageID"`
		RoomID         string    `json:"roomID"`
		SenderDeviceID string    `json:"senderDeviceID"`
		SentAt         Timestamp `json:"sentAt"`
		Ciphertext     []byte    `json:"ciphertext"`
		IsBackfill     bool      `json:"isBackfill,omitempty"`
	}
	SyncPreferences struct {
		IsLANEnabled          bool   `json:"isLANEnabled"`
		IsRelayEnabled        bool   `json:"isRelayEnabled"`
		IsCloudKitEnabled     bool   `json:"isCloudKitEnabled"`
		RelayBaseURLString    string `json:"relayBaseURLString,omitempty"`
		AutoCleanTrackingURLs bool   `json:"autoCleanTrackingURLs"`
		MaxHistoryCount       int    `json:"maxHistoryCount"`
	}
	ClassificationResult struct {
		Kind ClipContentKind
		Tags []string
	}
)

func (c ClipItem) IsDeleted() bool { return c.DeletedAt != nil }
func (c ClipItem) HasBinaryMedia() bool {
	return c.Kind == KindImage || c.Kind == KindVideo || c.Kind == KindFile
}
func (c ClipItem) CanUseContent(now time.Time) bool {
	return (c.ExpiresAt == nil || c.ExpiresAt.Time.After(now)) && (c.Text == nil || !IsExcludedSecretText(*c.Text))
}
func (c ClipItem) MatchesMediaHash(data []byte) bool {
	return strings.EqualFold(ComputeHash(c.Kind, c.Text, data), c.ContentHash) ||
		(c.Kind == KindImage && c.Text != nil && strings.EqualFold(ComputeHash(c.Kind, nil, data), c.ContentHash))
}
func (c ClipItem) MarshalJSON() ([]byte, error) {
	type alias ClipItem
	cp := alias(c)
	cp.Tags = If(cp.Tags == nil, []string{}, cp.Tags)
	return json.Marshal(cp)
}
func (c *ClipItem) UnmarshalJSON(data []byte) error {
	type alias ClipItem
	var d alias
	if err := json.Unmarshal(data, &d); err != nil {
		return err
	}
	d.Tags = If(d.Tags == nil, []string{}, d.Tags)
	*c = ClipItem(d)
	return nil
}

func NewClipItem(kind ClipContentKind, text *string, payloadData []byte, originDeviceID, originDeviceName string) ClipItem {
	now, n := NowTimestamp(), len(payloadData)
	return ClipItem{
		ID: NewUUID(), Kind: kind, Text: text, PayloadData: payloadData, MediaByteSize: If(payloadData != nil, &n, (*int)(nil)),
		ContentHash: ComputeHash(kind, text, payloadData), OriginDeviceID: originDeviceID, OriginDeviceName: originDeviceName,
		Tags: []string{}, CreatedAt: now, UpdatedAt: now,
	}
}

func ComputeHash(kind ClipContentKind, text *string, payloadData []byte) string {
	h := sha256.New()
	h.Write([]byte(kind))
	if text != nil {
		h.Write([]byte(*text))
	}
	h.Write(payloadData)
	return hex.EncodeToString(h.Sum(nil))
}

func IsExcludedSecretText(text string) bool {
	t := strings.TrimSpace(text)
	return slices.ContainsFunc([]string{SyncKeyPrefix, PairingURIPrefix, KDF2SaltPrefix}, func(p string) bool {
		return len(t) >= len(p) && strings.EqualFold(t[:len(p)], p)
	})
}

func (c ClipItem) Clone() ClipItem {
	out := c
	out.Text, out.MediaFileName, out.MediaMimeType = ClonePtr(c.Text), ClonePtr(c.MediaFileName), ClonePtr(c.MediaMimeType)
	out.MediaByteSize, out.RemoteBlobID, out.LocalMediaFileName = ClonePtr(c.MediaByteSize), ClonePtr(c.RemoteBlobID), ClonePtr(c.LocalMediaFileName)
	out.ExpiresAt, out.DeletedAt, out.HLCTimestamp = ClonePtr(c.ExpiresAt), ClonePtr(c.DeletedAt), ClonePtr(c.HLCTimestamp)
	out.PayloadData, out.ThumbnailData, out.Tags = bytes.Clone(c.PayloadData), bytes.Clone(c.ThumbnailData), slices.Clone(c.Tags)
	out.Tags = If(out.Tags == nil, []string{}, out.Tags)
	return out
}

func DefaultSyncPreferences() SyncPreferences {
	r := DefaultRelayURLFromEnv()
	return SyncPreferences{IsLANEnabled: true, IsRelayEnabled: r != "", RelayBaseURLString: r, AutoCleanTrackingURLs: true, MaxHistoryCount: DefaultMaxHistoryCount}
}
func (p SyncPreferences) Normalized() SyncPreferences {
	p.RelayBaseURLString, p.MaxHistoryCount = strings.TrimSpace(p.RelayBaseURLString), If(p.MaxHistoryCount < 1, DefaultMaxHistoryCount, p.MaxHistoryCount)
	return p
}
func (p SyncPreferences) IsChannelEnabled(ch SyncChannelKind) bool {
	return (ch == ChannelLAN && p.IsLANEnabled) || (ch == ChannelRelay && p.IsRelayEnabled) || (ch == ChannelCloudKit && p.IsCloudKitEnabled)
}

var (
	codePattern        = regexp.MustCompile(`^\d{4,8}$`)
	emailPattern       = regexp.MustCompile(`[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`)
	urlSubstrPat       = regexp.MustCompile(`https?://\S+`)
	hexColorPat        = regexp.MustCompile(`^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}|[0-9A-Fa-f]{3})$`)
	trackingParamExact = map[string]struct{}{
		"fbclid": {}, "gclid": {}, "spm": {}, "vd_source": {}, "share_source": {},
		"share_medium": {}, "share_plat": {}, "share_from": {}, "from_spmid": {}, "xsec_source": {},
	}
)

func ClassifyText(text string) ClassificationResult {
	t, tags, kind := strings.TrimSpace(text), []string{}, KindText
	if isStandaloneURL(t) {
		kind, tags = KindURL, append(tags, "url")
	} else if hexColorPat.MatchString(t) {
		kind, tags = KindColor, append(tags, "color")
	}
	if codePattern.MatchString(t) {
		tags = append(tags, "code")
	}
	if strings.ContainsRune(t, '@') && emailPattern.MatchString(t) {
		tags = append(tags, "email")
	}
	if urlSubstrPat.MatchString(t) && !slices.Contains(tags, "url") {
		tags = append(tags, "url")
	}
	return ClassificationResult{kind, tags}
}

func CleanTrackingParameters(rawURL string) string {
	t := strings.TrimSpace(rawURL)
	if !isStandaloneURL(t) {
		return t
	}
	resource, fragment, hasFrag := strings.Cut(t, "#")
	base, query, hasQuery := strings.Cut(resource, "?")
	if !hasQuery || query == "" {
		return t
	}
	parts := strings.Split(query, "&")
	kept := slices.DeleteFunc(slices.Clone(parts), func(part string) bool {
		key, _, _ := strings.Cut(part, "=")
		if decoded, err := url.QueryUnescape(key); err == nil {
			key = decoded
		}
		lower := strings.ToLower(key)
		_, drop := trackingParamExact[lower]
		return drop || strings.HasPrefix(lower, "utm_")
	})
	if len(kept) == len(parts) {
		return t
	}
	if rem := strings.Join(kept, "&"); rem != "" {
		base += "?" + rem
	}
	return base + If(hasFrag, "#"+fragment, "")
}

func isStandaloneURL(s string) bool {
	if s == "" || strings.IndexFunc(s, unicode.IsSpace) >= 0 {
		return false
	}
	u, err := url.Parse(s)
	return err == nil && u.Host != "" && (strings.EqualFold(u.Scheme, "http") || strings.EqualFold(u.Scheme, "https"))
}
