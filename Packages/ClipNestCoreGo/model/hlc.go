package model

import (
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"
)

// HLCTimestamp represents a lexicographically sortable Hybrid Logical Clock timestamp:
// `<13-digit-zero-padded-ms>-<4-hex-lower-counter>-<deviceID>`
// matching Swift `ClipNestCore.HLCTimestamp`.
type HLCTimestamp struct {
	PhysicalMs int64
	Counter    uint16
	DeviceID   string
}

// ParseHLCTimestamp parses a serialized HLC string.
func ParseHLCTimestamp(raw string) (HLCTimestamp, bool) {
	firstDash := strings.IndexByte(raw, '-')
	if firstDash <= 0 || firstDash+1 >= len(raw) {
		return HLCTimestamp{}, false
	}
	rest := raw[firstDash+1:]
	secondDash := strings.IndexByte(rest, '-')
	if secondDash <= 0 || secondDash+1 >= len(rest) {
		return HLCTimestamp{}, false
	}
	msPart := raw[:firstDash]
	counterPart := rest[:secondDash]
	devicePart := rest[secondDash+1:]
	if devicePart == "" {
		return HLCTimestamp{}, false
	}
	ms, err := strconv.ParseInt(msPart, 10, 64)
	if err != nil || ms < 0 {
		return HLCTimestamp{}, false
	}
	counterU64, err := strconv.ParseUint(counterPart, 16, 16)
	if err != nil {
		return HLCTimestamp{}, false
	}
	return HLCTimestamp{
		PhysicalMs: ms,
		Counter:    uint16(counterU64),
		DeviceID:   devicePart,
	}, true
}

// String formats the HLC timestamp in canonical `<13-digit-ms>-<4-hex-counter>-<deviceID>` form.
func (t HLCTimestamp) String() string {
	ms := t.PhysicalMs
	if ms < 0 {
		ms = 0
	}
	return fmt.Sprintf("%013d-%04x-%s", ms, t.Counter, t.DeviceID)
}

// CompareHLCTimestamps compares two serialized HLC strings using structured HLC order
// with lexicographical fallback, returning -1, 0, or +1.
func CompareHLCTimestamps(lhs, rhs string) int {
	a, okA := ParseHLCTimestamp(lhs)
	b, okB := ParseHLCTimestamp(rhs)
	if okA && okB {
		if a.PhysicalMs < b.PhysicalMs {
			return -1
		}
		if a.PhysicalMs > b.PhysicalMs {
			return 1
		}
		if a.Counter < b.Counter {
			return -1
		}
		if a.Counter > b.Counter {
			return 1
		}
		if a.DeviceID < b.DeviceID {
			return -1
		}
		if a.DeviceID > b.DeviceID {
			return 1
		}
		return 0
	}
	if lhs < rhs {
		return -1
	}
	if lhs > rhs {
		return 1
	}
	return 0
}

// HybridLogicalClock generates strictly monotonic, lexicographically sortable HLC timestamps.
type HybridLogicalClock struct {
	DeviceID       string
	LastPhysicalMs int64
	Counter        uint16
}

// NewHybridLogicalClock constructs a HybridLogicalClock for deviceID.
func NewHybridLogicalClock(deviceID string) HybridLogicalClock {
	if strings.TrimSpace(deviceID) == "" {
		deviceID = "unknown"
	}
	return HybridLogicalClock{DeviceID: deviceID}
}

// Tick produces a strictly newer local HLC timestamp.
func (c *HybridLogicalClock) Tick(now time.Time) string {
	if c.DeviceID == "" {
		c.DeviceID = "unknown"
	}
	physicalMs := timeToHLCMillis(now)
	if physicalMs > c.LastPhysicalMs {
		c.LastPhysicalMs = physicalMs
		c.Counter = 0
	} else if c.Counter < math.MaxUint16 {
		c.Counter++
	} else {
		c.LastPhysicalMs++
		c.Counter = 0
	}
	return HLCTimestamp{
		PhysicalMs: c.LastPhysicalMs,
		Counter:    c.Counter,
		DeviceID:   c.DeviceID,
	}.String()
}

// Receive merges a remote HLC timestamp into the local clock and returns the updated local HLC.
func (c *HybridLogicalClock) Receive(remoteRaw string, now time.Time) string {
	remote, ok := ParseHLCTimestamp(remoteRaw)
	if !ok {
		return c.Tick(now)
	}
	if c.DeviceID == "" {
		c.DeviceID = "unknown"
	}
	physicalMs := timeToHLCMillis(now)
	maxPhysical := physicalMs
	if c.LastPhysicalMs > maxPhysical {
		maxPhysical = c.LastPhysicalMs
	}
	if remote.PhysicalMs > maxPhysical {
		maxPhysical = remote.PhysicalMs
	}

	if maxPhysical == c.LastPhysicalMs && maxPhysical == remote.PhysicalMs {
		nextBase := c.Counter
		if remote.Counter > nextBase {
			nextBase = remote.Counter
		}
		if nextBase < math.MaxUint16 {
			c.Counter = nextBase + 1
		} else {
			c.LastPhysicalMs = maxPhysical + 1
			c.Counter = 0
		}
	} else if maxPhysical == c.LastPhysicalMs {
		if c.Counter < math.MaxUint16 {
			c.Counter++
		} else {
			c.LastPhysicalMs = maxPhysical + 1
			c.Counter = 0
		}
	} else if maxPhysical == remote.PhysicalMs {
		c.LastPhysicalMs = maxPhysical
		if remote.Counter < math.MaxUint16 {
			c.Counter = remote.Counter + 1
		} else {
			c.LastPhysicalMs = maxPhysical + 1
			c.Counter = 0
		}
	} else {
		c.LastPhysicalMs = physicalMs
		c.Counter = 0
	}

	return HLCTimestamp{
		PhysicalMs: c.LastPhysicalMs,
		Counter:    c.Counter,
		DeviceID:   c.DeviceID,
	}.String()
}

func timeToHLCMillis(t time.Time) int64 {
	ms := t.UTC().UnixMilli()
	if ms < 0 {
		return 0
	}
	return ms
}
