package model

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
	"unicode"
)

// ClipContentKind matches Swift ClipNestCore.ClipContentKind raw values.
type ClipContentKind string

const (
	KindText  ClipContentKind = "text"
	KindURL   ClipContentKind = "url"
	KindImage ClipContentKind = "image"
	KindVideo ClipContentKind = "video"
	KindColor ClipContentKind = "color"
	KindFile  ClipContentKind = "file"
)

// SyncChannelKind matches Swift ClipNestCore.SyncChannelKind raw values.
type SyncChannelKind string

const (
	ChannelLAN      SyncChannelKind = "lan"
	ChannelRelay    SyncChannelKind = "relay"
	ChannelCloudKit SyncChannelKind = "cloudKit"
)

const (
	// SyncKeyPrefix is the clipboard prefix used for manual E2EE key export.
	// Items starting with this prefix (case-insensitive) are never stored or synced.
	SyncKeyPrefix    = "clipnest-key:"
	PairingURIPrefix = "clipnest-pair://"
	KDF2SaltPrefix   = "clipnest-kdf2:"

	// DefaultRelayURL is empty in distributed builds; local developers may inject
	// CLIPNEST_DEFAULT_RELAY_URL via environment variables (see DefaultRelayURLFromEnv).
	DefaultRelayURL = ""

	// DefaultMaxHistoryCount matches Swift SyncSettings.defaultMaxHistoryCount.
	DefaultMaxHistoryCount = 500
)

// DefaultRelayURLFromEnv returns the optional local Relay URL from CLIPNEST_DEFAULT_RELAY_URL.
func DefaultRelayURLFromEnv() string {
	return strings.TrimSpace(os.Getenv("CLIPNEST_DEFAULT_RELAY_URL"))
}

// NewUUID generates a random RFC 4122 version 4 UUID string in uppercase
// (matching Swift Foundation UUID().uuidString).
func NewUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic("clipnest/model: crypto/rand failed: " + err.Error())
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return strings.ToUpper(fmt.Sprintf("%08x-%04x-%04x-%04x-%012x",
		b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]))
}

// Timestamp wraps time.Time to serialize in Swift-compatible whole-second UTC
// ISO-8601 format ("2006-01-02T15:04:05Z") while accepting RFC3339 and
// RFC3339Nano on decode.
type Timestamp struct {
	time.Time
}

// NewTimestamp returns a Timestamp normalized to UTC whole seconds.
func NewTimestamp(t time.Time) Timestamp {
	return Timestamp{Time: t.UTC().Truncate(time.Second)}
}

// NowTimestamp returns the current UTC time truncated to whole seconds.
func NowTimestamp() Timestamp {
	return NewTimestamp(time.Now())
}

// MarshalJSON formats the timestamp as whole-second UTC RFC3339 so Apple's
// JSONDecoder(.iso8601) decodes it without fractional-second errors.
func (ts Timestamp) MarshalJSON() ([]byte, error) {
	return json.Marshal(ts.Time.UTC().Truncate(time.Second).Format(time.RFC3339))
}

// UnmarshalJSON parses RFC3339 or RFC3339Nano timestamps.
func (ts *Timestamp) UnmarshalJSON(data []byte) error {
	var raw string
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	parsed, err := time.Parse(time.RFC3339Nano, raw)
	if err != nil {
		parsed, err = time.Parse(time.RFC3339, raw)
		if err != nil {
			return err
		}
	}
	ts.Time = parsed.UTC()
	return nil
}

// ClipItem matches Swift ClipNestCore.ClipItem byte-for-byte on the wire.
type ClipItem struct {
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

// IsDeleted reports whether this ClipItem is a deletion tombstone.
func (c ClipItem) IsDeleted() bool {
	return c.DeletedAt != nil
}

// MarshalJSON ensures Tags is never encoded as JSON null (Swift expects a JSON array).
func (c ClipItem) MarshalJSON() ([]byte, error) {
	type alias ClipItem
	copyItem := alias(c)
	if copyItem.Tags == nil {
		copyItem.Tags = []string{}
	}
	return json.Marshal(copyItem)
}

// UnmarshalJSON normalizes nil Tags to an empty slice.
func (c *ClipItem) UnmarshalJSON(data []byte) error {
	type alias ClipItem
	var decoded alias
	if err := json.Unmarshal(data, &decoded); err != nil {
		return err
	}
	if decoded.Tags == nil {
		decoded.Tags = []string{}
	}
	*c = ClipItem(decoded)
	return nil
}

// NewClipItem constructs a ClipItem with defaults matching Swift ClipItem.init.
func NewClipItem(kind ClipContentKind, text *string, payloadData []byte, originDeviceID, originDeviceName string) ClipItem {
	now := NowTimestamp()
	var byteSize *int
	if payloadData != nil {
		n := len(payloadData)
		byteSize = &n
	}
	return ClipItem{
		ID:               NewUUID(),
		Kind:             kind,
		Text:             text,
		PayloadData:      payloadData,
		MediaByteSize:    byteSize,
		ContentHash:      ComputeHash(kind, text, payloadData),
		OriginDeviceID:   originDeviceID,
		OriginDeviceName: originDeviceName,
		IsPinned:         false,
		Tags:             []string{},
		CreatedAt:        now,
		UpdatedAt:        now,
	}
}

// ComputeHash computes SHA256(UTF8(kind) || UTF8(text if non-nil) || payloadData if non-nil)
// formatted as 64 lowercase hex characters, matching Swift ClipItem.computeHash.
func ComputeHash(kind ClipContentKind, text *string, payloadData []byte) string {
	h := sha256.New()
	h.Write([]byte(kind))
	if text != nil {
		h.Write([]byte(*text))
	}
	if payloadData != nil {
		h.Write(payloadData)
	}
	return hex.EncodeToString(h.Sum(nil))
}

// IsExcludedSecretText returns true if trimmed text begins with any ClipNest secret prefix (case-insensitive).
func IsExcludedSecretText(text string) bool {
	trimmed := strings.TrimSpace(text)
	for _, prefix := range []string{SyncKeyPrefix, PairingURIPrefix, KDF2SaltPrefix} {
		if len(trimmed) >= len(prefix) && strings.EqualFold(trimmed[:len(prefix)], prefix) {
			return true
		}
	}
	return false
}

// CanUseContent reports whether the item is not expired and does not contain excluded secret text.
func (c ClipItem) CanUseContent(now time.Time) bool {
	if c.ExpiresAt != nil && !c.ExpiresAt.Time.After(now) {
		return false
	}
	if c.Text != nil && IsExcludedSecretText(*c.Text) {
		return false
	}
	return true
}

// HasBinaryMedia reports whether this item represents binary media (image, video, or file).
func (c ClipItem) HasBinaryMedia() bool {
	return c.Kind == KindImage || c.Kind == KindVideo || c.Kind == KindFile
}

// MatchesMediaHash checks whether raw media bytes match the item's authenticated ContentHash,
// including the Build 18 async-OCR fallback where image items carry OCR text while contentHash
// was computed over `(kind, nil, rawBytes)`.
func (c ClipItem) MatchesMediaHash(data []byte) bool {
	if strings.EqualFold(ComputeHash(c.Kind, c.Text, data), c.ContentHash) {
		return true
	}
	return c.Kind == KindImage && c.Text != nil && strings.EqualFold(ComputeHash(c.Kind, nil, data), c.ContentHash)
}

// Clone returns a deep copy of the ClipItem so callers cannot mutate stored slices/pointers.
func (c ClipItem) Clone() ClipItem {
	out := c
	if c.Text != nil {
		v := *c.Text
		out.Text = &v
	}
	if c.PayloadData != nil {
		out.PayloadData = append([]byte(nil), c.PayloadData...)
	}
	if c.ThumbnailData != nil {
		out.ThumbnailData = append([]byte(nil), c.ThumbnailData...)
	}
	if c.MediaFileName != nil {
		v := *c.MediaFileName
		out.MediaFileName = &v
	}
	if c.MediaMimeType != nil {
		v := *c.MediaMimeType
		out.MediaMimeType = &v
	}
	if c.MediaByteSize != nil {
		v := *c.MediaByteSize
		out.MediaByteSize = &v
	}
	if c.RemoteBlobID != nil {
		v := *c.RemoteBlobID
		out.RemoteBlobID = &v
	}
	if c.LocalMediaFileName != nil {
		v := *c.LocalMediaFileName
		out.LocalMediaFileName = &v
	}
	if c.Tags != nil {
		out.Tags = append([]string(nil), c.Tags...)
	} else {
		out.Tags = []string{}
	}
	if c.ExpiresAt != nil {
		v := *c.ExpiresAt
		out.ExpiresAt = &v
	}
	if c.DeletedAt != nil {
		v := *c.DeletedAt
		out.DeletedAt = &v
	}
	if c.HLCTimestamp != nil {
		v := *c.HLCTimestamp
		out.HLCTimestamp = &v
	}
	return out
}

// CurrentEnvelopeVersion matches Swift SyncEnvelope.currentVersion.
const CurrentEnvelopeVersion = 1

// SyncEnvelope matches Swift ClipNestCore.SyncEnvelope byte-for-byte on the wire.
type SyncEnvelope struct {
	Version        int       `json:"version"`
	MessageID      string    `json:"messageID"`
	RoomID         string    `json:"roomID"`
	SenderDeviceID string    `json:"senderDeviceID"`
	SentAt         Timestamp `json:"sentAt"`
	Ciphertext     []byte    `json:"ciphertext"`
	IsBackfill     bool      `json:"isBackfill,omitempty"`
}

// SyncPreferences stores user-configurable sync channel toggles and settings.
// JSON keys match Swift ClipNestCore.SyncSettings for cross-platform consistency.
type SyncPreferences struct {
	IsLANEnabled          bool   `json:"isLANEnabled"`
	IsRelayEnabled        bool   `json:"isRelayEnabled"`
	IsCloudKitEnabled     bool   `json:"isCloudKitEnabled"`
	RelayBaseURLString    string `json:"relayBaseURLString,omitempty"`
	AutoCleanTrackingURLs bool   `json:"autoCleanTrackingURLs"`
	MaxHistoryCount       int    `json:"maxHistoryCount"`
}

// DefaultSyncPreferences returns default cross-platform desktop preferences
// (LAN enabled; Relay enabled only when CLIPNEST_DEFAULT_RELAY_URL is provided; CloudKit Apple-only disabled).
func DefaultSyncPreferences() SyncPreferences {
	defaultRelay := DefaultRelayURLFromEnv()
	return SyncPreferences{
		IsLANEnabled:          true,
		IsRelayEnabled:        defaultRelay != "",
		IsCloudKitEnabled:     false,
		RelayBaseURLString:    defaultRelay,
		AutoCleanTrackingURLs: true,
		MaxHistoryCount:       DefaultMaxHistoryCount,
	}
}

// Normalized returns a sanitized copy of SyncPreferences.
func (p SyncPreferences) Normalized() SyncPreferences {
	out := p
	out.RelayBaseURLString = strings.TrimSpace(out.RelayBaseURLString)
	if out.MaxHistoryCount < 1 {
		out.MaxHistoryCount = DefaultMaxHistoryCount
	}
	return out
}

// IsChannelEnabled reports whether the given channel is enabled.
func (p SyncPreferences) IsChannelEnabled(ch SyncChannelKind) bool {
	switch ch {
	case ChannelLAN:
		return p.IsLANEnabled
	case ChannelRelay:
		return p.IsRelayEnabled
	case ChannelCloudKit:
		return p.IsCloudKitEnabled
	default:
		return false
	}
}

// ClassificationResult matches Swift ContentClassifier.ClassificationResult.
type ClassificationResult struct {
	Kind ClipContentKind
	Tags []string
}

var (
	codePattern  = regexp.MustCompile(`^\d{4,8}$`)
	emailPattern = regexp.MustCompile(`[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\.[A-Za-z]{2,}`)
	urlSubstrPat = regexp.MustCompile(`https?://\S+`)
	hexColorPat  = regexp.MustCompile(`^#([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8}|[0-9A-Fa-f]{3})$`)

	trackingParamExact = map[string]struct{}{
		"fbclid":       {},
		"gclid":        {},
		"spm":          {},
		"vd_source":    {},
		"share_source": {},
		"share_medium": {},
		"share_plat":   {},
		"share_from":   {},
		"from_spmid":   {},
		"xsec_source":  {},
	}
)

// ClassifyText classifies clipboard text into kind and tags matching Swift ContentClassifier.classify.
func ClassifyText(text string) ClassificationResult {
	trimmed := strings.TrimSpace(text)
	tags := []string{}
	kind := KindText

	if isStandaloneURL(trimmed) {
		kind = KindURL
		tags = append(tags, "url")
	} else if hexColorPat.MatchString(trimmed) {
		kind = KindColor
		tags = append(tags, "color")
	}

	if codePattern.MatchString(trimmed) {
		tags = append(tags, "code")
	}
	if strings.ContainsRune(trimmed, '@') && emailPattern.MatchString(trimmed) {
		tags = append(tags, "email")
	}
	if urlSubstrPat.MatchString(trimmed) && !containsTag(tags, "url") {
		tags = append(tags, "url")
	}

	return ClassificationResult{Kind: kind, Tags: tags}
}

// CleanTrackingParameters strips common analytics/share query parameters from http/https URLs.
func CleanTrackingParameters(rawURL string) string {
	trimmed := strings.TrimSpace(rawURL)
	parsed, err := url.Parse(trimmed)
	if err != nil {
		return trimmed
	}
	scheme := strings.ToLower(parsed.Scheme)
	if scheme != "http" && scheme != "https" {
		return trimmed
	}
	if parsed.RawQuery == "" {
		return trimmed
	}

	parts := strings.Split(parsed.RawQuery, "&")
	kept := make([]string, 0, len(parts))
	for _, part := range parts {
		if part == "" {
			continue
		}
		key := part
		if idx := strings.IndexByte(part, '='); idx >= 0 {
			key = part[:idx]
		}
		decodedKey, err := url.QueryUnescape(key)
		if err == nil {
			key = decodedKey
		}
		lower := strings.ToLower(key)
		if strings.HasPrefix(lower, "utm_") {
			continue
		}
		if _, drop := trackingParamExact[lower]; drop {
			continue
		}
		kept = append(kept, part)
	}
	parsed.RawQuery = strings.Join(kept, "&")
	return parsed.String()
}

func isStandaloneURL(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if unicode.IsSpace(r) {
			return false
		}
	}
	parsed, err := url.Parse(s)
	if err != nil {
		return false
	}
	scheme := strings.ToLower(parsed.Scheme)
	return (scheme == "http" || scheme == "https") && parsed.Host != ""
}

func containsTag(tags []string, target string) bool {
	for _, t := range tags {
		if t == target {
			return true
		}
	}
	return false
}
