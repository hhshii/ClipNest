/// Content kind matching Swift `ClipContentKind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ClipContentKind {
    Text,
    Url,
    Color,
}

impl ClipContentKind {
    #[inline]
    pub const fn as_str(self) -> &'static str {
        match self {
            ClipContentKind::Text => "text",
            ClipContentKind::Url => "url",
            ClipContentKind::Color => "color",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClassificationResult {
    pub kind: ClipContentKind,
    pub cleaned_text: String,
    pub tags: Vec<&'static str>,
}

const TRACKING_PARAM_EXACT: [&[u8]; 10] = [
    b"fbclid",
    b"gclid",
    b"spm",
    b"vd_source",
    b"share_source",
    b"share_medium",
    b"share_plat",
    b"share_from",
    b"from_spmid",
    b"xsec_source",
];

/// Zero-allocation fast classification bitmask:
/// - bits 0..1: kind (`0 = text`, `1 = url`, `2 = color`)
/// - bit 2 (`0x04`): tag `"url"`
/// - bit 3 (`0x08`): tag `"color"`
/// - bit 4 (`0x10`): tag `"code"`
/// - bit 5 (`0x20`): tag `"email"`
#[inline]
pub fn classify_text_bitmask(text: &str) -> u32 {
    let trimmed = text.trim();
    let bytes = trimmed.as_bytes();
    let mut mask: u32 = 0;
    let is_url = is_standalone_url(trimmed);
    if is_url {
        mask |= 1 | 0x04;
    } else if is_hex_color(bytes) {
        mask |= 2 | 0x08;
    }
    if is_verification_code(bytes) {
        mask |= 0x10;
    }
    let need_url_scan = !is_url;
    let (has_email, has_http_url) = scan_email_and_url(bytes, need_url_scan);
    if has_email {
        mask |= 0x20;
    }
    if need_url_scan && has_http_url {
        mask |= 0x04;
    }
    mask
}

/// Ultra-fast zero-regex content classifier matching `ContentClassifier.swift`.
pub fn classify_text(text: &str) -> ClassificationResult {
    let trimmed = text.trim();
    let bytes = trimmed.as_bytes();
    let mut tags: Vec<&'static str> = Vec::with_capacity(4);
    let mut kind = ClipContentKind::Text;

    if is_standalone_url(trimmed) {
        kind = ClipContentKind::Url;
        tags.push("url");
    } else if is_hex_color(bytes) {
        kind = ClipContentKind::Color;
        tags.push("color");
    }

    if is_verification_code(bytes) {
        tags.push("code");
    }

    // Single-pass scan for email and embedded HTTP(S) URL (when not already tagged "url").
    let need_url_scan = kind != ClipContentKind::Url;
    let (has_email, has_http_url) = scan_email_and_url(bytes, need_url_scan);
    if has_email {
        tags.push("email");
    }
    if need_url_scan && has_http_url {
        tags.push("url");
    }

    let cleaned_text = if kind == ClipContentKind::Url {
        clean_tracking_parameters(trimmed)
    } else {
        trimmed.to_owned()
    };

    ClassificationResult {
        kind,
        cleaned_text,
        tags,
    }
}

/// Removes common analytics/share tracking query parameters from HTTP(S) URLs.
pub fn clean_tracking_parameters(url_str: &str) -> String {
    let trimmed = url_str.trim();
    let bytes = trimmed.as_bytes();
    if !has_http_prefix(bytes) {
        return trimmed.to_owned();
    }
    let Some(q_pos) = bytes.iter().position(|&b| b == b'?') else {
        return trimmed.to_owned();
    };

    let base = &trimmed[..q_pos];
    let after_q = &trimmed[q_pos + 1..];
    let (query, fragment) = match after_q.find('#') {
        Some(f_pos) => (&after_q[..f_pos], Some(&after_q[f_pos..])),
        None => (after_q, None),
    };

    if query.is_empty() {
        return trimmed.to_owned();
    }

    let mut kept: Vec<&str> = Vec::new();
    let mut stripped_any = false;
    for part in query.split('&') {
        let name = match part.find('=') {
            Some(eq) => &part[..eq],
            None => part,
        };
        if is_tracking_param(name.as_bytes()) {
            stripped_any = true;
        } else {
            kept.push(part);
        }
    }

    if !stripped_any {
        return trimmed.to_owned();
    }

    let mut out = String::with_capacity(trimmed.len());
    out.push_str(base);
    if !kept.is_empty() {
        out.push('?');
        for (i, part) in kept.iter().enumerate() {
            if i > 0 {
                out.push('&');
            }
            out.push_str(part);
        }
    }
    if let Some(frag) = fragment {
        out.push_str(frag);
    }
    out
}

#[inline]
fn is_tracking_param(name: &[u8]) -> bool {
    if name.len() >= 4 && name[..4].eq_ignore_ascii_case(b"utm_") {
        return true;
    }
    TRACKING_PARAM_EXACT
        .iter()
        .any(|&exact| name.eq_ignore_ascii_case(exact))
}

#[inline]
fn has_http_prefix(bytes: &[u8]) -> bool {
    if bytes.len() < 8 {
        return false;
    }
    if (bytes[0] | 0x20) != b'h'
        || (bytes[1] | 0x20) != b't'
        || (bytes[2] | 0x20) != b't'
        || (bytes[3] | 0x20) != b'p'
    {
        return false;
    }
    let mut i = 4;
    if (bytes[i] | 0x20) == b's' {
        i += 1;
        if i + 3 > bytes.len() {
            return false;
        }
    }
    bytes[i] == b':' && bytes[i + 1] == b'/' && bytes[i + 2] == b'/'
}

fn is_standalone_url(text: &str) -> bool {
    let bytes = text.as_bytes();
    if !has_http_prefix(bytes) {
        return false;
    }
    if text.chars().any(char::is_whitespace) {
        return false;
    }
    let after_scheme = if (bytes[4] | 0x20) == b's' {
        &bytes[8..]
    } else {
        &bytes[7..]
    };
    if after_scheme.is_empty() {
        return false;
    }
    // Must have a non-empty host before '/', '?', or '#'
    let auth_end = after_scheme
        .iter()
        .position(|&b| b == b'/' || b == b'?' || b == b'#')
        .unwrap_or(after_scheme.len());
    let authority = &after_scheme[..auth_end];
    if authority.is_empty() {
        return false;
    }
    // Strip optional userinfo
    let host_port = match authority.iter().rposition(|&b| b == b'@') {
        Some(at) => &authority[at + 1..],
        None => authority,
    };
    !host_port.is_empty() && host_port[0] != b':'
}

#[inline]
fn is_hex_color(bytes: &[u8]) -> bool {
    let len = bytes.len();
    if len != 4 && len != 7 && len != 9 {
        return false;
    }
    if bytes[0] != b'#' {
        return false;
    }
    bytes[1..].iter().all(|b| b.is_ascii_hexdigit())
}

#[inline]
fn is_verification_code(bytes: &[u8]) -> bool {
    let len = bytes.len();
    if !(4..=8).contains(&len) {
        return false;
    }
    bytes.iter().all(|b| b.is_ascii_digit())
}

#[inline]
fn is_email_local_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'%' | b'+' | b'-')
}

#[inline]
fn is_email_domain_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b == b'.' || b == b'-'
}

/// Matches `[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\.[A-Za-z]{2,}` at `@` index `at`.
#[inline]
fn matches_email_at(bytes: &[u8], at: usize) -> bool {
    if at == 0 || !is_email_local_char(bytes[at - 1]) {
        return false;
    }
    let mut i = at + 1;
    let domain_start = i;
    // Scan maximal [A-Za-z0-9.-]+ run
    while i < bytes.len() && is_email_domain_char(bytes[i]) {
        i += 1;
    }
    let domain_end = i;
    if domain_end - domain_start < 4 {
        // Need at least 1 char + '.' + 2 alpha chars
        return false;
    }
    // Check if there exists a '.' at p > domain_start followed by >= 2 ASCII letters
    let mut p = domain_start + 1;
    while p + 2 < domain_end {
        if bytes[p] == b'.'
            && bytes[p + 1].is_ascii_alphabetic()
            && bytes[p + 2].is_ascii_alphabetic()
        {
            return true;
        }
        p += 1;
    }
    false
}

/// Single-pass byte scanner for email and embedded `https?://\S+`.
fn scan_email_and_url(bytes: &[u8], scan_url: bool) -> (bool, bool) {
    let mut has_email = false;
    let mut has_url = false;
    let len = bytes.len();
    let mut i = 0;

    while i < len {
        let b = bytes[i];
        if !has_email && b == b'@' {
            if matches_email_at(bytes, i) {
                has_email = true;
                if !scan_url || has_url {
                    break;
                }
            }
        } else if scan_url && !has_url && b == b'h' && i + 8 <= len {
            if bytes[i + 1] == b't' && bytes[i + 2] == b't' && bytes[i + 3] == b'p' {
                let mut p = i + 4;
                if p < len && bytes[p] == b's' {
                    p += 1;
                }
                if p + 3 < len
                    && bytes[p] == b':'
                    && bytes[p + 1] == b'/'
                    && bytes[p + 2] == b'/'
                {
                    let after = bytes[p + 3];
                    if !matches!(after, b' ' | b'\t' | b'\n' | b'\r') {
                        has_url = true;
                        if has_email {
                            break;
                        }
                    }
                }
            }
        }
        i += 1;
    }

    (has_email, has_url)
}
