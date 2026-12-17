use argon2::{Algorithm, Argon2, AssociatedData, Params, ParamsBuilder, Version};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use hkdf::Hkdf;
use ring::aead::{Aad, LessSafeKey, Nonce as RingNonce, UnboundKey, AES_256_GCM};
use ring::digest as ring_digest;
use ring::pbkdf2 as ring_pbkdf2;
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::num::NonZeroU32;
use zeroize::Zeroize;

pub const MINIMUM_PASSPHRASE_LENGTH: usize = 8;
pub const PBKDF2_V1_SALT: &[u8] = b"clipnest.passphrase.pbkdf2.salt.v2";
pub const PBKDF2_V1_ITERATIONS: u32 = 600_000;

pub const ARGON2_MEMORY_KIB: u32 = 65_536;
pub const ARGON2_ITERATIONS: u32 = 3;
pub const ARGON2_PARALLELISM: u32 = 1;
pub const KDF2_SALT_BYTE_COUNT: usize = 16;

pub const SYNC_KEY_PREFIX: &str = "clipnest-key:";
pub const PAIRING_URI_PREFIX: &str = "clipnest-pair://";
pub const KDF2_SALT_PREFIX: &str = "clipnest-kdf2:";

const HKDF_ENC_SALT: &[u8] = b"clipnest.e2ee.salt.v1";
const HKDF_ENC_INFO: &[u8] = b"clipnest.aesgcm.v1";

const HKDF_BLOB_SALT: &[u8] = b"clipnest.blob.salt.v1";
const HKDF_BLOB_INFO: &[u8] = b"clipnest.blob.aes256gcm";

const HKDF_AUTH_SALT: &[u8] = b"clipnest.room.auth.salt.v1";
const HKDF_AUTH_INFO: &[u8] = b"clipnest.room.auth";

const HKDF_LAN_TAG_SALT: &[u8] = b"clipnest.lan.tag.salt.v1";
const HKDF_LAN_TAG_INFO: &[u8] = b"clipnest.lan.tag";

const HKDF_LAN_PSK_SALT: &[u8] = b"clipnest.lan.tls-psk.salt.v1";
const HKDF_LAN_PSK_INFO: &[u8] = b"clipnest.lan.tls-psk.v1";

pub const QR_PAIRING_SCHEME: &str = "clipnest-pair";
pub const QR_PAIRING_VERSION_HOST: &str = "v2";
pub const QR_MAX_URI_LENGTH: usize = 2048;
pub const QR_MAX_RELAY_URL_LENGTH: usize = 512;
pub const QR_MAX_DEVICE_NAME_LENGTH: usize = 128;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CryptoError {
    InvalidMasterKey,
    InvalidSalt,
    InvalidParameters,
    EncryptionFailed,
    DecryptionFailed,
    UriTooLong(usize),
    InvalidUri,
    InvalidScheme,
    UnsupportedVersion,
    MissingMasterKey,
    InvalidRelayUrl,
    InvalidDeviceName,
    DuplicateParameter(String),
    UnexpectedParameter(String),
    InvalidTimestamp,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DerivedSubkeys {
    pub enc_key: [u8; 32],
    pub blob_key: [u8; 32],
    pub lan_psk: [u8; 32],
    pub room_auth_token: String,
    pub room_id: String,
    pub lan_room_tag: String,
    pub room_fingerprint: String,
}

impl Drop for DerivedSubkeys {
    fn drop(&mut self) {
        self.enc_key.zeroize();
        self.blob_key.zeroize();
        self.lan_psk.zeroize();
    }
}

/// Stack-allocated subkey representation for zero-allocation FFI.
pub struct DerivedSubkeysRaw {
    pub enc_key: [u8; 32],
    pub blob_key: [u8; 32],
    pub lan_psk: [u8; 32],
    pub room_auth_hex: [u8; 64],
    pub room_id_hex: [u8; 48],
    pub lan_tag_hex: [u8; 12],
    pub fingerprint: [u8; 8],
}

impl Drop for DerivedSubkeysRaw {
    fn drop(&mut self) {
        self.enc_key.zeroize();
        self.blob_key.zeroize();
        self.lan_psk.zeroize();
        self.room_auth_hex.zeroize();
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct QRPairingPayload {
    pub version: u32,
    pub master_key: [u8; 32],
    pub relay_url: Option<String>,
    pub device_name: Option<String>,
    pub issued_at: Option<f64>,
}

const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

#[inline]
pub fn hex_encode_lower_into(bytes: &[u8], out: &mut [u8]) {
    debug_assert_eq!(out.len(), bytes.len() * 2);
    for (i, &b) in bytes.iter().enumerate() {
        out[i * 2] = HEX_LOWER[(b >> 4) as usize];
        out[i * 2 + 1] = HEX_LOWER[(b & 0x0f) as usize];
    }
}

pub fn hex_encode_lower(bytes: &[u8]) -> String {
    let mut out = vec![0u8; bytes.len() * 2];
    hex_encode_lower_into(bytes, &mut out);
    // SAFETY: HEX_LOWER only contains ASCII hex characters.
    unsafe { String::from_utf8_unchecked(out) }
}

pub fn hex_decode(hex: &str) -> Option<Vec<u8>> {
    let bytes = hex.as_bytes();
    if bytes.len() % 2 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let mut i = 0;
    while i < bytes.len() {
        let hi = hex_nibble(bytes[i])?;
        let lo = hex_nibble(bytes[i + 1])?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Some(out)
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

/// PBKDF2-HMAC-SHA256 v1 directly on raw password bytes (hardware-accelerated via BoringSSL/`ring`).
pub fn pbkdf2_v1_bytes(password: &[u8], iterations: u32) -> Result<[u8; 32], CryptoError> {
    let Some(iters) = NonZeroU32::new(iterations) else {
        return Err(CryptoError::InvalidParameters);
    };
    if password.is_empty() {
        return Err(CryptoError::InvalidParameters);
    }
    let mut out = [0u8; 32];
    ring_pbkdf2::derive(
        ring_pbkdf2::PBKDF2_HMAC_SHA256,
        iters,
        PBKDF2_V1_SALT,
        password,
        &mut out,
    );
    Ok(out)
}

/// Derives a 256-bit master key from a passphrase using PBKDF2-HMAC-SHA256 v1 (600,000 iterations).
pub fn derive_master_key_v1(passphrase: &str) -> Result<[u8; 32], CryptoError> {
    let normalized = passphrase.trim();
    if normalized.is_empty() {
        return Err(CryptoError::InvalidMasterKey);
    }
    pbkdf2_v1_bytes(normalized.as_bytes(), PBKDF2_V1_ITERATIONS)
}

/// Argon2id v2 (RFC 9106, v0x13) directly on raw password & salt bytes.
pub fn argon2id_v2_bytes(
    password: &[u8],
    salt: &[u8],
    m_kib: u32,
    t_cost: u32,
    p_lanes: u32,
) -> Result<[u8; 32], CryptoError> {
    if salt.len() < 8 {
        return Err(CryptoError::InvalidSalt);
    }
    let params = Params::new(m_kib, t_cost, p_lanes, Some(32))
        .map_err(|_| CryptoError::InvalidParameters)?;
    let argon2 = Argon2::new(Algorithm::Argon2id, Version::V0x13, params);
    let mut out = [0u8; 32];
    argon2
        .hash_password_into(password, salt, &mut out)
        .map_err(|_| CryptoError::EncryptionFailed)?;
    Ok(out)
}

/// Full RFC 9106 Argon2id with optional secret key `K` and associated data `X`.
pub fn argon2id_v2_full(
    password: &[u8],
    salt: &[u8],
    secret: &[u8],
    associated_data: &[u8],
    m_kib: u32,
    t_cost: u32,
    p_lanes: u32,
) -> Result<[u8; 32], CryptoError> {
    if salt.len() < 8 {
        return Err(CryptoError::InvalidSalt);
    }
    let mut builder = ParamsBuilder::new();
    builder.m_cost(m_kib).t_cost(t_cost).p_cost(p_lanes).output_len(32);
    if !associated_data.is_empty() {
        let ad = AssociatedData::new(associated_data).map_err(|_| CryptoError::InvalidParameters)?;
        builder.data(ad);
    }
    let params = builder.build().map_err(|_| CryptoError::InvalidParameters)?;
    let argon2 = if secret.is_empty() {
        Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
    } else {
        Argon2::new_with_secret(secret, Algorithm::Argon2id, Version::V0x13, params)
            .map_err(|_| CryptoError::InvalidParameters)?
    };
    let mut out = [0u8; 32];
    argon2
        .hash_password_into(password, salt, &mut out)
        .map_err(|_| CryptoError::EncryptionFailed)?;
    Ok(out)
}

/// Derives a 256-bit master key using Argon2id v2 (default: m=65536 KiB, t=3, p=1).
pub fn derive_master_key_v2(
    passphrase: &str,
    salt: Option<&[u8]>,
    m_kib: u32,
    t_cost: u32,
    p_lanes: u32,
) -> Result<([u8; 32], [u8; KDF2_SALT_BYTE_COUNT]), CryptoError> {
    let normalized = passphrase.trim();
    if normalized.is_empty() {
        return Err(CryptoError::InvalidMasterKey);
    }
    let mut resolved_salt = [0u8; KDF2_SALT_BYTE_COUNT];
    match salt {
        Some(s) => {
            if s.len() != KDF2_SALT_BYTE_COUNT {
                return Err(CryptoError::InvalidSalt);
            }
            resolved_salt.copy_from_slice(s);
        }
        None => {
            getrandom::getrandom(&mut resolved_salt).map_err(|_| CryptoError::EncryptionFailed)?;
        }
    }
    let key = argon2id_v2_bytes(normalized.as_bytes(), &resolved_salt, m_kib, t_cost, p_lanes)?;
    Ok((key, resolved_salt))
}

pub fn encode_kdf2_salt_token(salt: &[u8]) -> Result<String, CryptoError> {
    if salt.len() != KDF2_SALT_BYTE_COUNT {
        return Err(CryptoError::InvalidSalt);
    }
    Ok(format!("{}{}", KDF2_SALT_PREFIX, URL_SAFE_NO_PAD.encode(salt)))
}

pub fn decode_kdf2_salt_token(token: &str) -> Result<[u8; KDF2_SALT_BYTE_COUNT], CryptoError> {
    let trimmed = token.trim();
    if trimmed.len() <= KDF2_SALT_PREFIX.len()
        || !trimmed.as_bytes()[..KDF2_SALT_PREFIX.len()]
            .eq_ignore_ascii_case(KDF2_SALT_PREFIX.as_bytes())
    {
        return Err(CryptoError::InvalidSalt);
    }
    let encoded = &trimmed[KDF2_SALT_PREFIX.len()..];
    let decoded = base64url_decode_strict(encoded).ok_or(CryptoError::InvalidSalt)?;
    if decoded.len() != KDF2_SALT_BYTE_COUNT {
        return Err(CryptoError::InvalidSalt);
    }
    let mut out = [0u8; KDF2_SALT_BYTE_COUNT];
    out.copy_from_slice(&decoded);
    Ok(out)
}

#[inline]
fn hkdf_expand_into(master_key: &[u8; 32], salt: &[u8], info: &[u8], out: &mut [u8]) {
    let hk = Hkdf::<Sha256>::new(Some(salt), master_key);
    hk.expand(info, out)
        .expect("HKDF output length <= 255 * 32");
}

/// Derives all 5 domain-separated subkeys + `roomID` + `roomFingerprint` into fixed-size stack buffers.
pub fn derive_subkeys_raw(master_key: &[u8; 32]) -> DerivedSubkeysRaw {
    let mut enc_key = [0u8; 32];
    let mut blob_key = [0u8; 32];
    let mut lan_psk = [0u8; 32];
    let mut auth_bytes = [0u8; 32];
    let mut lan_tag_bytes = [0u8; 6];

    hkdf_expand_into(master_key, HKDF_ENC_SALT, HKDF_ENC_INFO, &mut enc_key);
    hkdf_expand_into(master_key, HKDF_BLOB_SALT, HKDF_BLOB_INFO, &mut blob_key);
    hkdf_expand_into(master_key, HKDF_AUTH_SALT, HKDF_AUTH_INFO, &mut auth_bytes);
    hkdf_expand_into(
        master_key,
        HKDF_LAN_TAG_SALT,
        HKDF_LAN_TAG_INFO,
        &mut lan_tag_bytes,
    );
    hkdf_expand_into(master_key, HKDF_LAN_PSK_SALT, HKDF_LAN_PSK_INFO, &mut lan_psk);

    let mut room_auth_hex = [0u8; 64];
    hex_encode_lower_into(&auth_bytes, &mut room_auth_hex);
    auth_bytes.zeroize();

    // roomID = hex(SHA256(UTF8(roomAuthToken))[0..24])
    let digest = Sha256::digest(&room_auth_hex);
    let mut room_id_hex = [0u8; 48];
    hex_encode_lower_into(&digest[..24], &mut room_id_hex);

    let mut lan_tag_hex = [0u8; 12];
    hex_encode_lower_into(&lan_tag_bytes, &mut lan_tag_hex);

    let mut fingerprint = [0u8; 8];
    for i in 0..8 {
        fingerprint[i] = room_id_hex[i].to_ascii_uppercase();
    }

    DerivedSubkeysRaw {
        enc_key,
        blob_key,
        lan_psk,
        room_auth_hex,
        room_id_hex,
        lan_tag_hex,
        fingerprint,
    }
}

/// Derives all 5 domain-separated subkeys + `roomID` + `roomFingerprint`.
pub fn derive_subkeys(master_key: &[u8; 32]) -> DerivedSubkeys {
    let raw = derive_subkeys_raw(master_key);
    // SAFETY: hex arrays are strictly ASCII.
    let room_auth_token = unsafe { std::str::from_utf8_unchecked(&raw.room_auth_hex) }.to_owned();
    let room_id = unsafe { std::str::from_utf8_unchecked(&raw.room_id_hex) }.to_owned();
    let lan_room_tag = unsafe { std::str::from_utf8_unchecked(&raw.lan_tag_hex) }.to_owned();
    let room_fingerprint = unsafe { std::str::from_utf8_unchecked(&raw.fingerprint) }.to_owned();

    DerivedSubkeys {
        enc_key: raw.enc_key,
        blob_key: raw.blob_key,
        lan_psk: raw.lan_psk,
        room_auth_token,
        room_id,
        lan_room_tag,
        room_fingerprint,
    }
}

/// Encrypts `plaintext` with AES-256-GCM in combined format: `12B nonce || ciphertext || 16B tag`.
/// Uses BoringSSL/`ring` ARMv8 AES-CE + PMULL hardware acceleration with single-allocation in-place seal.
pub fn aes_gcm_seal(
    key: &[u8; 32],
    nonce: Option<&[u8; 12]>,
    plaintext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let mut nonce_bytes = [0u8; 12];
    match nonce {
        Some(n) => nonce_bytes.copy_from_slice(n),
        None => {
            getrandom::getrandom(&mut nonce_bytes).map_err(|_| CryptoError::EncryptionFailed)?;
        }
    }

    let unbound = UnboundKey::new(&AES_256_GCM, key).map_err(|_| CryptoError::EncryptionFailed)?;
    let less_safe = LessSafeKey::new(unbound);

    let mut combined = Vec::with_capacity(12 + plaintext.len() + 16);
    combined.extend_from_slice(&nonce_bytes);
    combined.extend_from_slice(plaintext);

    let tag = less_safe
        .seal_in_place_separate_tag(
            RingNonce::assume_unique_for_key(nonce_bytes),
            Aad::from(aad),
            &mut combined[12..],
        )
        .map_err(|_| CryptoError::EncryptionFailed)?;
    combined.extend_from_slice(tag.as_ref());
    Ok(combined)
}

/// Decrypts AES-256-GCM combined format (`12B nonce || ciphertext || 16B tag`).
/// Uses BoringSSL/`ring` ARMv8 AES-CE + PMULL hardware acceleration.
pub fn aes_gcm_open(
    key: &[u8; 32],
    combined: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if combined.len() < 28 {
        return Err(CryptoError::DecryptionFailed);
    }
    let mut nonce_bytes = [0u8; 12];
    nonce_bytes.copy_from_slice(&combined[..12]);
    let unbound = UnboundKey::new(&AES_256_GCM, key).map_err(|_| CryptoError::DecryptionFailed)?;
    let less_safe = LessSafeKey::new(unbound);

    let mut buf = combined[12..].to_vec();
    let pt_len = less_safe
        .open_in_place(
            RingNonce::assume_unique_for_key(nonce_bytes),
            Aad::from(aad),
            &mut buf,
        )
        .map_err(|_| CryptoError::DecryptionFailed)?
        .len();
    buf.truncate(pt_len);
    Ok(buf)
}

pub fn blob_aad(room_id: &str, blob_id: &str) -> Vec<u8> {
    format!(
        "clipnest.blob:{}:{}",
        room_id.to_ascii_lowercase(),
        blob_id.to_ascii_lowercase()
    )
    .into_bytes()
}

/// Computes `SHA256(kind || text? || payload?)` into a 64-byte lowercase hex ASCII buffer.
/// Uses BoringSSL/`ring` ARMv8 SHA2-CE hardware acceleration.
pub fn compute_content_hash_raw(
    kind: &[u8],
    text: Option<&[u8]>,
    payload: Option<&[u8]>,
) -> [u8; 64] {
    let mut ctx = ring_digest::Context::new(&ring_digest::SHA256);
    ctx.update(kind);
    if let Some(t) = text {
        ctx.update(t);
    }
    if let Some(p) = payload {
        ctx.update(p);
    }
    let digest = ctx.finish();
    let mut out = [0u8; 64];
    hex_encode_lower_into(digest.as_ref(), &mut out);
    out
}

/// Computes `SHA256(UTF8(kind) || UTF8(text)? || payload?)` as 64 lowercase hex characters.
pub fn compute_content_hash(kind: &str, text: Option<&str>, payload: Option<&[u8]>) -> String {
    let hex = compute_content_hash_raw(kind.as_bytes(), text.map(str::as_bytes), payload);
    // SAFETY: hex is strictly ASCII.
    unsafe { String::from_utf8_unchecked(hex.to_vec()) }
}

/// Returns true if trimmed text starts with `clipnest-key:`, `clipnest-pair://`, or `clipnest-kdf2:` (case-insensitive).
pub fn is_excluded_secret_text(text: &str) -> bool {
    let trimmed = text.trim().as_bytes();
    const PREFIXES: [&[u8]; 3] = [
        SYNC_KEY_PREFIX.as_bytes(),
        PAIRING_URI_PREFIX.as_bytes(),
        KDF2_SALT_PREFIX.as_bytes(),
    ];
    PREFIXES.iter().any(|prefix| {
        trimmed.len() >= prefix.len() && trimmed[..prefix.len()].eq_ignore_ascii_case(prefix)
    })
}

pub fn is_excluded_secret_bytes(bytes: &[u8]) -> bool {
    match std::str::from_utf8(bytes) {
        Ok(s) => is_excluded_secret_text(s),
        Err(_) => {
            // Fallback ASCII whitespace trim for non-UTF-8 inputs
            let start = bytes
                .iter()
                .position(|&b| !b.is_ascii_whitespace())
                .unwrap_or(bytes.len());
            let trimmed = &bytes[start..];
            const PREFIXES: [&[u8]; 3] = [
                SYNC_KEY_PREFIX.as_bytes(),
                PAIRING_URI_PREFIX.as_bytes(),
                KDF2_SALT_PREFIX.as_bytes(),
            ];
            PREFIXES.iter().any(|prefix| {
                trimmed.len() >= prefix.len()
                    && trimmed[..prefix.len()].eq_ignore_ascii_case(prefix)
            })
        }
    }
}

// MARK: - Base64url (RFC 4648 §5, unpadded, strict)

pub fn base64url_encode(data: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(data)
}

pub fn base64url_decode_strict(s: &str) -> Option<Vec<u8>> {
    if s.is_empty() {
        return None;
    }
    for &b in s.as_bytes() {
        let valid = b.is_ascii_alphanumeric() || b == b'-' || b == b'_';
        if !valid {
            return None;
        }
    }
    if s.len() % 4 == 1 {
        return None;
    }
    URL_SAFE_NO_PAD.decode(s.as_bytes()).ok()
}

// MARK: - Relay Endpoint Validation (§3.1)

pub fn validate_relay_endpoint(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return false;
    }
    // Reject ASCII control chars or whitespace inside URL
    if trimmed
        .bytes()
        .any(|b| b <= 0x20 || b == 0x7F)
    {
        return false;
    }

    let Some(scheme_end) = trimmed.find("://") else {
        return false;
    };
    let scheme = &trimmed[..scheme_end];
    let rest = &trimmed[scheme_end + 3..];
    if rest.is_empty() {
        return false;
    }

    // Authority is up to first '/', '?', or '#'
    let auth_end = rest
        .find(|c| c == '/' || c == '?' || c == '#')
        .unwrap_or(rest.len());
    let authority = &rest[..auth_end];
    if authority.is_empty() || authority.contains('@') {
        return false;
    }

    // Extract host (handling IPv6 bracketed form and optional :port)
    let host = if authority.starts_with('[') {
        let Some(close_bracket) = authority.find(']') else {
            return false;
        };
        let after = &authority[close_bracket + 1..];
        if !after.is_empty() {
            if !after.starts_with(':') {
                return false;
            }
            let port_str = &after[1..];
            if port_str.is_empty() || port_str.parse::<u16>().is_err() {
                return false;
            }
        }
        &authority[..=close_bracket]
    } else if let Some(colon) = authority.rfind(':') {
        let port_str = &authority[colon + 1..];
        if port_str.is_empty() || port_str.parse::<u16>().is_err() {
            return false;
        }
        &authority[..colon]
    } else {
        authority
    };

    if host.is_empty() {
        return false;
    }

    if scheme.eq_ignore_ascii_case("wss") || scheme.eq_ignore_ascii_case("https") {
        true
    } else if scheme.eq_ignore_ascii_case("ws") || scheme.eq_ignore_ascii_case("http") {
        is_loopback_host(host)
    } else {
        false
    }
}

fn is_loopback_host(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") || host == "[::1]" || host == "::1" {
        return true;
    }
    let mut parts = host.split('.');
    let Some(first) = parts.next() else {
        return false;
    };
    if first != "127" {
        return false;
    }
    let mut count = 1;
    for part in parts {
        count += 1;
        if count > 4 {
            return false;
        }
        let Ok(val) = part.parse::<u8>() else {
            return false;
        };
        if val.to_string() != part {
            return false;
        }
    }
    count == 4
}

// MARK: - QR Pairing Codec v2

fn is_valid_device_name(name: &str) -> bool {
    let char_count = name.chars().count();
    if char_count == 0 || char_count > QR_MAX_DEVICE_NAME_LENGTH {
        return false;
    }
    !name.chars().any(|c| (c as u32) < 0x20 || (c as u32) == 0x7F)
}

fn percent_encode_query_value(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for &b in value.as_bytes() {
        let allowed = b.is_ascii_alphanumeric()
            || matches!(
                b,
                b'-' | b'.' | b'_' | b'~' | b':' | b'/' | b'?' | b'!' | b'$' | b'\'' | b'(' | b')' | b'*' | b',' | b';' | b'@'
            );
        if allowed {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX_LOWER[(b >> 4) as usize].to_ascii_uppercase() as char);
            out.push(HEX_LOWER[(b & 0x0f) as usize].to_ascii_uppercase() as char);
        }
    }
    out
}

fn percent_decode_query_value(encoded: &str) -> Option<String> {
    let bytes = encoded.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return None;
            }
            let hi = hex_nibble(bytes[i + 1])?;
            let lo = hex_nibble(bytes[i + 2])?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

pub fn qr_pairing_encode(payload: &QRPairingPayload) -> Result<String, CryptoError> {
    if payload.version != 2 {
        return Err(CryptoError::UnsupportedVersion);
    }

    let encoded_key = base64url_encode(&payload.master_key);
    let mut query_parts = Vec::with_capacity(3);
    query_parts.push(format!("k={}", encoded_key));

    if let Some(ref raw_relay) = payload.relay_url {
        let trimmed = raw_relay.trim();
        if trimmed.is_empty()
            || trimmed.chars().count() > QR_MAX_RELAY_URL_LENGTH
            || !validate_relay_endpoint(trimmed)
        {
            return Err(CryptoError::InvalidRelayUrl);
        }
        query_parts.push(format!("r={}", percent_encode_query_value(trimmed)));
    }

    if let Some(ref raw_name) = payload.device_name {
        let trimmed = raw_name.trim();
        if !is_valid_device_name(trimmed) {
            return Err(CryptoError::InvalidDeviceName);
        }
        query_parts.push(format!("n={}", percent_encode_query_value(trimmed)));
    }

    let uri = format!(
        "{}://{}?{}",
        QR_PAIRING_SCHEME,
        QR_PAIRING_VERSION_HOST,
        query_parts.join("&")
    );
    if uri.len() > QR_MAX_URI_LENGTH {
        return Err(CryptoError::UriTooLong(uri.len()));
    }
    Ok(uri)
}

pub fn qr_pairing_decode(uri_str: &str) -> Result<QRPairingPayload, CryptoError> {
    let trimmed = uri_str.trim();
    if trimmed.is_empty() {
        return Err(CryptoError::InvalidUri);
    }
    if trimmed.len() > QR_MAX_URI_LENGTH {
        return Err(CryptoError::UriTooLong(trimmed.len()));
    }
    if trimmed.contains('#') {
        return Err(CryptoError::InvalidUri);
    }

    let Some(scheme_end) = trimmed.find("://") else {
        return Err(CryptoError::InvalidUri);
    };
    let scheme = &trimmed[..scheme_end];
    if !scheme.eq_ignore_ascii_case(QR_PAIRING_SCHEME) {
        return Err(CryptoError::InvalidScheme);
    }

    let rest = &trimmed[scheme_end + 3..];
    let (host_and_path, query) = match rest.find('?') {
        Some(q_pos) => (&rest[..q_pos], Some(&rest[q_pos + 1..])),
        None => (rest, None),
    };

    // Reject userinfo or port in host_and_path
    if host_and_path.contains('@') || host_and_path.contains(':') {
        return Err(CryptoError::InvalidUri);
    }

    let (host, path) = match host_and_path.find('/') {
        Some(p_pos) => (&host_and_path[..p_pos], &host_and_path[p_pos..]),
        None => (host_and_path, ""),
    };

    if !path.is_empty() && path != "/" {
        return Err(CryptoError::InvalidUri);
    }
    if !host.eq_ignore_ascii_case(QR_PAIRING_VERSION_HOST) {
        return Err(CryptoError::UnsupportedVersion);
    }

    let query = match query {
        Some(q) if !q.is_empty() => q,
        _ => return Err(CryptoError::MissingMasterKey),
    };

    let mut seen_keys = HashSet::new();
    let mut key_string: Option<String> = None;
    let mut relay_url: Option<String> = None;
    let mut device_name: Option<String> = None;
    let mut issued_at: Option<f64> = None;

    for pair in query.split('&') {
        if pair.is_empty() {
            return Err(CryptoError::InvalidUri);
        }
        let (raw_name, raw_val) = match pair.find('=') {
            Some(eq) => (&pair[..eq], Some(&pair[eq + 1..])),
            None => (pair, None),
        };
        let name = percent_decode_query_value(raw_name).ok_or(CryptoError::InvalidUri)?;
        if !seen_keys.insert(name.clone()) {
            return Err(CryptoError::DuplicateParameter(name));
        }

        match name.as_str() {
            "k" => {
                let raw = raw_val.ok_or(CryptoError::MissingMasterKey)?;
                let val = percent_decode_query_value(raw).ok_or(CryptoError::InvalidMasterKey)?;
                if val.is_empty() {
                    return Err(CryptoError::MissingMasterKey);
                }
                key_string = Some(val);
            }
            "r" => {
                let raw = raw_val.ok_or(CryptoError::InvalidRelayUrl)?;
                let val = percent_decode_query_value(raw).ok_or(CryptoError::InvalidRelayUrl)?;
                let trimmed_relay = val.trim();
                if trimmed_relay.is_empty()
                    || trimmed_relay.chars().count() > QR_MAX_RELAY_URL_LENGTH
                    || !validate_relay_endpoint(trimmed_relay)
                {
                    return Err(CryptoError::InvalidRelayUrl);
                }
                relay_url = Some(trimmed_relay.to_owned());
            }
            "n" => {
                let raw = raw_val.ok_or(CryptoError::InvalidDeviceName)?;
                let val = percent_decode_query_value(raw).ok_or(CryptoError::InvalidDeviceName)?;
                let trimmed_name = val.trim();
                if !is_valid_device_name(trimmed_name) {
                    return Err(CryptoError::InvalidDeviceName);
                }
                device_name = Some(trimmed_name.to_owned());
            }
            "t" => {
                let raw = raw_val.ok_or(CryptoError::InvalidTimestamp)?;
                let val = percent_decode_query_value(raw).ok_or(CryptoError::InvalidTimestamp)?;
                let epoch: f64 = val.parse().map_err(|_| CryptoError::InvalidTimestamp)?;
                if !epoch.is_finite() || epoch < 0.0 {
                    return Err(CryptoError::InvalidTimestamp);
                }
                issued_at = Some(epoch);
            }
            _ => return Err(CryptoError::UnexpectedParameter(name)),
        }
    }

    let encoded_key = key_string.ok_or(CryptoError::MissingMasterKey)?;
    let key_bytes = base64url_decode_strict(&encoded_key).ok_or(CryptoError::InvalidMasterKey)?;
    if key_bytes.len() != 32 {
        return Err(CryptoError::InvalidMasterKey);
    }
    let mut master_key = [0u8; 32];
    master_key.copy_from_slice(&key_bytes);

    Ok(QRPairingPayload {
        version: 2,
        master_key,
        relay_url,
        device_name,
        issued_at,
    })
}
