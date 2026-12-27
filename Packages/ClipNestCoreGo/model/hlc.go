package model

import (
	"cmp"
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"
)

type (
	HLCTimestamp struct {
		PhysicalMs int64
		Counter    uint16
		DeviceID   string
	}
	HybridLogicalClock struct {
		DeviceID       string
		LastPhysicalMs int64
		Counter        uint16
	}
)

func ParseHLCTimestamp(raw string) (HLCTimestamp, bool) {
	msPart, rest, ok1 := strings.Cut(raw, "-")
	cntPart, devPart, ok2 := strings.Cut(rest, "-")
	ms, err1 := strconv.ParseInt(msPart, 10, 64)
	cnt, err2 := strconv.ParseUint(cntPart, 16, 16)
	if !ok1 || !ok2 || devPart == "" || err1 != nil || err2 != nil || ms < 0 {
		return HLCTimestamp{}, false
	}
	return HLCTimestamp{ms, uint16(cnt), devPart}, true
}

func (t HLCTimestamp) String() string {
	return fmt.Sprintf("%013d-%04x-%s", max(t.PhysicalMs, 0), t.Counter, t.DeviceID)
}

func CompareHLCTimestamps(lhs, rhs string) int {
	a, okA := ParseHLCTimestamp(lhs)
	b, okB := ParseHLCTimestamp(rhs)
	if okA && okB {
		return cmp.Or(cmp.Compare(a.PhysicalMs, b.PhysicalMs), cmp.Compare(a.Counter, b.Counter), cmp.Compare(a.DeviceID, b.DeviceID))
	}
	return cmp.Compare(lhs, rhs)
}

func NewHybridLogicalClock(deviceID string) HybridLogicalClock {
	return HybridLogicalClock{DeviceID: cmp.Or(strings.TrimSpace(deviceID), "unknown")}
}

func (c *HybridLogicalClock) Tick(now time.Time) string {
	if ms := max(now.UTC().UnixMilli(), 0); ms > c.LastPhysicalMs {
		c.LastPhysicalMs, c.Counter = ms, 0
	} else {
		c.bump(c.LastPhysicalMs, c.Counter)
	}
	return c.format()
}

func (c *HybridLogicalClock) Receive(remoteRaw string, now time.Time) string {
	remote, ok := ParseHLCTimestamp(remoteRaw)
	if !ok {
		return c.Tick(now)
	}
	ms := max(now.UTC().UnixMilli(), 0)
	switch maxP := max(ms, c.LastPhysicalMs, remote.PhysicalMs); {
	case maxP == c.LastPhysicalMs && maxP == remote.PhysicalMs:
		c.bump(maxP, max(c.Counter, remote.Counter))
	case maxP == c.LastPhysicalMs:
		c.bump(maxP, c.Counter)
	case maxP == remote.PhysicalMs:
		c.bump(maxP, remote.Counter)
	default:
		c.LastPhysicalMs, c.Counter = ms, 0
	}
	return c.format()
}

func (c *HybridLogicalClock) bump(ms int64, base uint16) {
	if base < math.MaxUint16 {
		c.LastPhysicalMs, c.Counter = ms, base+1
		return
	}
	c.LastPhysicalMs, c.Counter = ms+1, 0
}

func (c *HybridLogicalClock) format() string {
	c.DeviceID = cmp.Or(c.DeviceID, "unknown")
	return HLCTimestamp{c.LastPhysicalMs, c.Counter, c.DeviceID}.String()
}
