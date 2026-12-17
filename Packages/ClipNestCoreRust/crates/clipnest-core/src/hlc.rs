use std::cmp::Ordering;
use std::fmt;

/// Lexicographically sortable Hybrid Logical Clock timestamp matching `HybridLogicalClock.swift`.
/// Format: `<13-digit-ms>-<4-hex-counter>-<deviceID>`
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HlcTimestamp {
    pub physical_ms: i64,
    pub counter: u16,
    pub device_id: String,
}

impl HlcTimestamp {
    pub fn new(physical_ms: i64, counter: u16, device_id: impl Into<String>) -> Self {
        Self {
            physical_ms: physical_ms.max(0),
            counter,
            device_id: device_id.into(),
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        let first_dash = raw.find('-')?;
        let after_first = first_dash + 1;
        if after_first >= raw.len() {
            return None;
        }
        let rel_second_dash = raw[after_first..].find('-')?;
        let second_dash = after_first + rel_second_dash;

        let ms_slice = &raw[..first_dash];
        let counter_slice = &raw[after_first..second_dash];
        let device_slice = &raw[second_dash + 1..];

        if ms_slice.is_empty() || counter_slice.is_empty() || device_slice.is_empty() {
            return None;
        }

        let physical_ms = ms_slice.parse::<i64>().ok()?;
        if physical_ms < 0 {
            return None;
        }
        let counter = u16::from_str_radix(counter_slice, 16).ok()?;

        Some(Self {
            physical_ms,
            counter,
            device_id: device_slice.to_owned(),
        })
    }

    pub fn raw_value(&self) -> String {
        format!(
            "{:013}-{:04x}-{}",
            self.physical_ms.max(0),
            self.counter,
            self.device_id
        )
    }
}

impl fmt::Display for HlcTimestamp {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{:013}-{:04x}-{}",
            self.physical_ms.max(0),
            self.counter,
            self.device_id
        )
    }
}

impl Ord for HlcTimestamp {
    fn cmp(&self, other: &Self) -> Ordering {
        self.physical_ms
            .cmp(&other.physical_ms)
            .then_with(|| self.counter.cmp(&other.counter))
            .then_with(|| self.device_id.cmp(&other.device_id))
    }
}

impl PartialOrd for HlcTimestamp {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

/// Deterministic Hybrid Logical Clock (Kulkarni et al. 2014) matching `HybridLogicalClock.swift`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HybridLogicalClock {
    pub device_id: String,
    last_physical_ms: i64,
    counter: u16,
}

impl HybridLogicalClock {
    pub fn new(device_id: impl Into<String>, last_physical_ms: i64, counter: u16) -> Self {
        let id = device_id.into();
        Self {
            device_id: if id.is_empty() {
                "unknown".to_owned()
            } else {
                id
            },
            last_physical_ms: last_physical_ms.max(0),
            counter,
        }
    }

    #[inline]
    pub fn last_physical_ms(&self) -> i64 {
        self.last_physical_ms
    }

    #[inline]
    pub fn counter(&self) -> u16 {
        self.counter
    }

    /// Generates a strictly newer local HLC timestamp.
    pub fn tick(&mut self, now_ms: i64) -> String {
        let physical_ms = now_ms.max(0);
        if physical_ms > self.last_physical_ms {
            self.last_physical_ms = physical_ms;
            self.counter = 0;
        } else if self.counter < u16::MAX {
            self.counter += 1;
        } else {
            self.last_physical_ms += 1;
            self.counter = 0;
        }
        HlcTimestamp::new(self.last_physical_ms, self.counter, self.device_id.clone()).raw_value()
    }

    /// Advances the local clock upon receiving a remote HLC timestamp and returns the new local HLC.
    pub fn receive(&mut self, remote_raw: &str, now_ms: i64) -> String {
        let Some(remote) = HlcTimestamp::parse(remote_raw) else {
            return self.tick(now_ms);
        };
        let physical_ms = now_ms.max(0);
        let max_physical = physical_ms.max(self.last_physical_ms.max(remote.physical_ms));

        if max_physical == self.last_physical_ms && max_physical == remote.physical_ms {
            let next_base = self.counter.max(remote.counter);
            if next_base < u16::MAX {
                self.counter = next_base + 1;
            } else {
                self.last_physical_ms = max_physical + 1;
                self.counter = 0;
            }
        } else if max_physical == self.last_physical_ms {
            if self.counter < u16::MAX {
                self.counter += 1;
            } else {
                self.last_physical_ms = max_physical + 1;
                self.counter = 0;
            }
        } else if max_physical == remote.physical_ms {
            self.last_physical_ms = max_physical;
            if remote.counter < u16::MAX {
                self.counter = remote.counter + 1;
            } else {
                self.last_physical_ms = max_physical + 1;
                self.counter = 0;
            }
        } else {
            self.last_physical_ms = physical_ms;
            self.counter = 0;
        }

        HlcTimestamp::new(self.last_physical_ms, self.counter, self.device_id.clone()).raw_value()
    }

    /// Compares two HLC timestamp strings using structured HLC order (with lexicographical fallback).
    pub fn compare(lhs: &str, rhs: &str) -> Ordering {
        if let (Some(parsed_lhs), Some(parsed_rhs)) =
            (HlcTimestamp::parse(lhs), HlcTimestamp::parse(rhs))
        {
            return parsed_lhs.cmp(&parsed_rhs);
        }
        lhs.cmp(rhs)
    }

    pub fn make_timestamp(physical_ms: i64, counter: u16, device_id: &str) -> String {
        HlcTimestamp::new(
            physical_ms.max(0),
            counter,
            if device_id.is_empty() {
                "unknown"
            } else {
                device_id
            },
        )
        .raw_value()
    }
}
