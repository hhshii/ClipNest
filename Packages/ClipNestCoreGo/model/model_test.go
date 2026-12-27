package model

import (
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestClipItemJSONMatchesSwiftISO8601AndNonNullTags(t *testing.T) {
	text := "Hello"
	item := ClipItem{
		ID:               "A1B2C3D4-E5F6-4789-ABCD-EF0123456789",
		Kind:             KindText,
		Text:             &text,
		ContentHash:      ComputeHash(KindText, &text, nil),
		OriginDeviceID:   "win-1",
		OriginDeviceName: "Windows",
		IsPinned:         false,
		Tags:             nil, // must serialize as [] not null
		CreatedAt:        Timestamp{Time: time.Date(2026, 4, 1, 12, 34, 56, 789000000, time.FixedZone("CST", 8*3600))},
		UpdatedAt:        Timestamp{Time: time.Date(2026, 4, 1, 12, 34, 56, 123000000, time.UTC)},
	}

	raw, err := json.Marshal(item)
	if err != nil {
		t.Fatalf("Marshal: %v", err)
	}
	s := string(raw)
	if !strings.Contains(s, `"tags":[]`) {
		t.Fatalf("expected empty JSON array for tags, got %s", s)
	}
	if !strings.Contains(s, `"createdAt":"2026-04-01T04:34:56Z"`) {
		t.Fatalf("expected whole-second UTC ISO-8601 createdAt, got %s", s)
	}
	if !strings.Contains(s, `"updatedAt":"2026-04-01T12:34:56Z"`) {
		t.Fatalf("expected whole-second UTC ISO-8601 updatedAt, got %s", s)
	}

	var decoded ClipItem
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("Unmarshal: %v", err)
	}
	if decoded.Tags == nil || len(decoded.Tags) != 0 {
		t.Fatalf("expected non-nil empty Tags, got %#v", decoded.Tags)
	}
}

func TestClassifyAndCleanURL(t *testing.T) {
	res := ClassifyText("https://example.com/post?id=7&utm_source=x&spm=123")
	if res.Kind != KindURL || len(res.Tags) != 1 || res.Tags[0] != "url" {
		t.Fatalf("unexpected URL classification: %+v", res)
	}
	cleaned := CleanTrackingParameters("https://example.com/post?id=7&utm_source=x&spm=123")
	if cleaned != "https://example.com/post?id=7" {
		t.Fatalf("unexpected cleaned URL: %s", cleaned)
	}

	signed := "HTTPS://example.org/p?sig=a%2Bb%3D&&tag=1&tag=2#frag?spm=1"
	dirty := strings.Replace(signed, "?sig", "?%75tm_source=x&sig", 1)
	if CleanTrackingParameters(dirty) != signed || CleanTrackingParameters(signed) != signed {
		t.Fatal("tracking cleanup changed the signed URL")
	}

	colorRes := ClassifyText("#FF6B35")
	if colorRes.Kind != KindColor {
		t.Fatalf("expected color kind, got %+v", colorRes)
	}

	otpRes := ClassifyText("482910")
	if otpRes.Kind != KindText || len(otpRes.Tags) != 1 || otpRes.Tags[0] != "code" {
		t.Fatalf("expected code tag, got %+v", otpRes)
	}
}
