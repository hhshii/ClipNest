use std::cmp::Ordering;
use std::fmt;

/// Lexicographically sortable HLC timestamp (`<13-digit-ms>-<4-hex-counter>-<deviceID>`).
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HlcTimestamp {
    pub physical_ms: i64,
    pub counter: u16,
    pub device_id: String,
}

fn parse_parts(raw: &str) -> Option<(i64, u16, &str)> {
    let (ms_s, rest) = raw.split_once('-')?;
    let (cnt_s, dev) = rest.split_once('-')?;
    if ms_s.is_empty() || cnt_s.is_empty() || dev.is_empty() { return None; }
    Some((ms_s.parse::<i64>().ok().filter(|&v| v >= 0)?, u16::from_str_radix(cnt_s, 16).ok()?, dev))
}

impl HlcTimestamp {
    pub fn new(physical_ms: i64, counter: u16, device_id: impl Into<String>) -> Self {
        Self { physical_ms: physical_ms.max(0), counter, device_id: device_id.into() }
    }
    pub fn parse(raw: &str) -> Option<Self> {
        parse_parts(raw).map(|(physical_ms, counter, dev)| Self { physical_ms, counter, device_id: dev.to_owned() })
    }
    pub fn raw_value(&self) -> String { self.to_string() }
}

impl fmt::Display for HlcTimestamp {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:013}-{:04x}-{}", self.physical_ms.max(0), self.counter, self.device_id)
    }
}

impl Ord for HlcTimestamp {
    fn cmp(&self, other: &Self) -> Ordering {
        (self.physical_ms, self.counter, self.device_id.as_str())
            .cmp(&(other.physical_ms, other.counter, other.device_id.as_str()))
    }
}

impl PartialOrd for HlcTimestamp {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> { Some(self.cmp(other)) }
}

/// Deterministic Hybrid Logical Clock (Kulkarni et al. 2014).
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
            device_id: if id.is_empty() { "unknown".to_owned() } else { id },
            last_physical_ms: last_physical_ms.max(0),
            counter,
        }
    }

    #[inline] pub fn last_physical_ms(&self) -> i64 { self.last_physical_ms }
    #[inline] pub fn counter(&self) -> u16 { self.counter }

    fn advance(&mut self, max_p: i64, base: Option<u16>) -> String {
        match base {
            Some(c) if c < u16::MAX => { self.last_physical_ms = max_p; self.counter = c + 1; }
            Some(_) => { self.last_physical_ms = max_p + 1; self.counter = 0; }
            None => { self.last_physical_ms = max_p; self.counter = 0; }
        }
        Self::make_timestamp(self.last_physical_ms, self.counter, &self.device_id)
    }

    pub fn tick(&mut self, now_ms: i64) -> String {
        let p = now_ms.max(0);
        if p > self.last_physical_ms { self.advance(p, None) } else { self.advance(self.last_physical_ms, Some(self.counter)) }
    }

    pub fn receive(&mut self, remote_raw: &str, now_ms: i64) -> String {
        let Some((r_ms, r_cnt, _)) = parse_parts(remote_raw) else { return self.tick(now_ms); };
        let max_p = now_ms.max(0).max(self.last_physical_ms).max(r_ms);
        let base = match (max_p == self.last_physical_ms, max_p == r_ms) {
            (true, true) => Some(self.counter.max(r_cnt)),
            (true, false) => Some(self.counter),
            (false, true) => Some(r_cnt),
            (false, false) => None,
        };
        self.advance(max_p, base)
    }

    pub fn compare(lhs: &str, rhs: &str) -> Ordering {
        match (parse_parts(lhs), parse_parts(rhs)) { (Some(a), Some(b)) => a.cmp(&b), _ => lhs.cmp(rhs) }
    }

    pub fn make_timestamp(physical_ms: i64, counter: u16, device_id: &str) -> String {
        format!("{:013}-{:04x}-{}", physical_ms.max(0), counter, if device_id.is_empty() { "unknown" } else { device_id })
    }
}
