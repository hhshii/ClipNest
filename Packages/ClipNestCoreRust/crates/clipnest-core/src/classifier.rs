/// Content kind matching Swift `ClipContentKind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClipContentKind { Text, Url, Color }

impl ClipContentKind {
    #[inline]
    pub const fn as_str(self) -> &'static str {
        match self { Self::Text => "text", Self::Url => "url", Self::Color => "color" }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassificationResult {
    pub kind: ClipContentKind,
    pub cleaned_text: String,
    pub tags: Vec<&'static str>,
}

const TRACKING_PARAM_EXACT: [&[u8]; 10] = [
    b"fbclid", b"gclid", b"spm", b"vd_source", b"share_source",
    b"share_medium", b"share_plat", b"share_from", b"from_spmid", b"xsec_source",
];

/// Zero-allocation classification bitmask:
/// bits 0..1 = kind (0 text, 1 url, 2 color); 0x04 url, 0x08 color, 0x10 code, 0x20 email.
#[inline]
pub fn classify_text_bitmask(text: &str) -> u32 {
    let trimmed = text.trim();
    let b = trimmed.as_bytes();
    let is_url = is_standalone_url(trimmed);
    let mut mask: u32 = if is_url { 1 | 0x04 } else if is_hex_color(b) { 2 | 0x08 } else { 0 };
    if (4..=8).contains(&b.len()) && b.iter().all(u8::is_ascii_digit) { mask |= 0x10; }
    let (has_email, has_http_url) = scan_email_and_url(b, !is_url);
    if has_email { mask |= 0x20; }
    if !is_url && has_http_url { mask |= 0x04; }
    mask
}

/// Zero-regex content classifier matching `ContentClassifier.swift`.
pub fn classify_text(text: &str) -> ClassificationResult {
    let trimmed = text.trim();
    let mask = classify_text_bitmask(trimmed);
    let kind = match mask & 3 { 1 => ClipContentKind::Url, 2 => ClipContentKind::Color, _ => ClipContentKind::Text };
    let mut tags = Vec::with_capacity(4);
    if kind == ClipContentKind::Url { tags.push("url"); }
    else if kind == ClipContentKind::Color { tags.push("color"); }
    if mask & 0x10 != 0 { tags.push("code"); }
    if mask & 0x20 != 0 { tags.push("email"); }
    if kind != ClipContentKind::Url && mask & 0x04 != 0 { tags.push("url"); }
    let cleaned_text = if kind == ClipContentKind::Url { clean_tracking_parameters(trimmed) } else { trimmed.to_owned() };
    ClassificationResult { kind, cleaned_text, tags }
}

/// Match decoded parameter names, preserving the original values and fragment.
pub fn clean_tracking_parameters(url_str: &str) -> String {
    let trimmed = url_str.trim();
    if strip_http_scheme(trimmed.as_bytes()).is_none() { return trimmed.to_owned(); }
    let (resource, fragment) = trimmed.split_at(trimmed.find('#').unwrap_or(trimmed.len()));
    let Some((base, query)) = resource.split_once('?') else { return trimmed.to_owned(); };
    let is_tracked = |p: &str| is_tracking_param(p.split_once('=').map_or(p, |(key, _)| key));
    if query.is_empty() || !query.split('&').any(is_tracked) { return trimmed.to_owned(); }

    let mut out = String::with_capacity(trimmed.len());
    out.push_str(base);
    let mut first = true;
    for part in query.split('&').filter(|p| !is_tracked(p)) {
        out.push(if first { first = false; '?' } else { '&' });
        out.push_str(part);
    }
    out.push_str(fragment);
    out
}

#[inline]
fn is_tracking_param(raw: &str) -> bool {
    let mut decoded = Vec::new();
    let name = if raw.contains('%') {
        let mut bytes = raw.bytes();
        while let Some(byte) = bytes.next() {
            if byte == b'%' {
                let mut hex = || bytes.next().and_then(|b| (b as char).to_digit(16));
                let (Some(high), Some(low)) = (hex(), hex()) else { return false };
                decoded.push((high * 16 + low) as u8);
            } else {
                decoded.push(byte);
            }
        }
        decoded.as_slice()
    } else {
        raw.as_bytes()
    };
    (name.len() >= 4 && name[..4].eq_ignore_ascii_case(b"utm_"))
        || TRACKING_PARAM_EXACT.iter().any(|&exact| name.eq_ignore_ascii_case(exact))
}

#[inline]
fn strip_http_scheme(bytes: &[u8]) -> Option<&[u8]> {
    let rest = bytes.get(..4).filter(|p| p.eq_ignore_ascii_case(b"http")).map(|_| &bytes[4..])?;
    rest.strip_prefix(b"://").or_else(|| rest.strip_prefix(b"s://")).or_else(|| rest.strip_prefix(b"S://"))
}

fn is_standalone_url(text: &str) -> bool {
    let Some(rest) = strip_http_scheme(text.as_bytes()) else { return false; };
    if rest.is_empty() || text.chars().any(char::is_whitespace) { return false; }
    let auth = &rest[..rest.iter().position(|&b| matches!(b, b'/' | b'?' | b'#')).unwrap_or(rest.len())];
    let host_port = auth.iter().rposition(|&b| b == b'@').map_or(auth, |at| &auth[at + 1..]);
    !host_port.is_empty() && host_port[0] != b':'
}

#[inline]
fn is_hex_color(b: &[u8]) -> bool {
    matches!(b.len(), 4 | 7 | 9) && b[0] == b'#' && b[1..].iter().all(u8::is_ascii_hexdigit)
}

#[inline]
fn matches_email_at(bytes: &[u8], at: usize) -> bool {
    let is_local = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'%' | b'+' | b'-');
    let is_dom = |b: u8| b.is_ascii_alphanumeric() || b == b'.' || b == b'-';
    if at == 0 || !is_local(bytes[at - 1]) { return false; }
    let dom = &bytes[at + 1..];
    let end = dom.iter().position(|&b| !is_dom(b)).unwrap_or(dom.len());
    end >= 4 && dom[1..end].windows(3).any(|w| w[0] == b'.' && w[1].is_ascii_alphabetic() && w[2].is_ascii_alphabetic())
}

fn scan_email_and_url(bytes: &[u8], scan_url: bool) -> (bool, bool) {
    let (mut has_email, mut has_url) = (false, false);
    for (i, &b) in bytes.iter().enumerate() {
        if !has_email && b == b'@' && matches_email_at(bytes, i) {
            has_email = true;
            if !scan_url || has_url { break; }
        } else if scan_url && !has_url && b == b'h' {
            let rest = &bytes[i..];
            if let Some(after) = rest.strip_prefix(b"https://").or_else(|| rest.strip_prefix(b"http://")) {
                if after.first().is_some_and(|&c| !matches!(c, b' ' | b'\t' | b'\n' | b'\r')) {
                    has_url = true;
                    if has_email { break; }
                }
            }
        }
    }
    (has_email, has_url)
}
