use argon2::{Algorithm, Argon2, AssociatedData, ParamsBuilder, Version};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use hkdf::Hkdf;
use ring::aead::{Aad, LessSafeKey, Nonce as RingNonce, UnboundKey, AES_256_GCM};
use ring::{digest as ring_digest, pbkdf2 as ring_pbkdf2};
use sha2::Sha256;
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
pub const QR_PAIRING_SCHEME: &str = "clipnest-pair";
pub const QR_PAIRING_VERSION_HOST: &str = "v2";
pub const QR_MAX_URI_LENGTH: usize = 2048;
pub const QR_MAX_RELAY_URL_LENGTH: usize = 512;
pub const QR_MAX_DEVICE_NAME_LENGTH: usize = 128;

const SECRET_PREFIXES: [&[u8]; 3] = [SYNC_KEY_PREFIX.as_bytes(), PAIRING_URI_PREFIX.as_bytes(), KDF2_SALT_PREFIX.as_bytes()];
const HKDF_ENC: (&[u8], &[u8]) = (b"clipnest.e2ee.salt.v1", b"clipnest.aesgcm.v1");
const HKDF_BLOB: (&[u8], &[u8]) = (b"clipnest.blob.salt.v1", b"clipnest.blob.aes256gcm");
const HKDF_AUTH: (&[u8], &[u8]) = (b"clipnest.room.auth.salt.v1", b"clipnest.room.auth");
const HKDF_LAN_TAG: (&[u8], &[u8]) = (b"clipnest.lan.tag.salt.v1", b"clipnest.lan.tag");
const HKDF_LAN_PSK: (&[u8], &[u8]) = (b"clipnest.lan.tls-psk.salt.v1", b"clipnest.lan.tls-psk.v1");
const HEX_LOWER: &[u8; 16] = b"0123456789abcdef";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CryptoError {
    InvalidMasterKey, InvalidSalt, InvalidParameters, EncryptionFailed, DecryptionFailed,
    UriTooLong(usize), InvalidUri, InvalidScheme, UnsupportedVersion, MissingMasterKey,
    InvalidRelayUrl, InvalidDeviceName, DuplicateParameter(String), UnexpectedParameter(String), InvalidTimestamp,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DerivedSubkeys {
    pub enc_key: [u8; 32], pub blob_key: [u8; 32], pub lan_psk: [u8; 32],
    pub room_auth_token: String, pub room_id: String, pub lan_room_tag: String, pub room_fingerprint: String,
}
impl Drop for DerivedSubkeys {
    fn drop(&mut self) { self.enc_key.zeroize(); self.blob_key.zeroize(); self.lan_psk.zeroize(); }
}

/// Stack-allocated subkey representation for zero-allocation FFI.
pub struct DerivedSubkeysRaw {
    pub enc_key: [u8; 32], pub blob_key: [u8; 32], pub lan_psk: [u8; 32],
    pub room_auth_hex: [u8; 64], pub room_id_hex: [u8; 48], pub lan_tag_hex: [u8; 12], pub fingerprint: [u8; 8],
}
impl Drop for DerivedSubkeysRaw {
    fn drop(&mut self) { self.enc_key.zeroize(); self.blob_key.zeroize(); self.lan_psk.zeroize(); self.room_auth_hex.zeroize(); }
}

#[derive(Debug, Clone, PartialEq)]
pub struct QRPairingPayload {
    pub version: u32, pub master_key: [u8; 32],
    pub relay_url: Option<String>, pub device_name: Option<String>, pub issued_at: Option<f64>,
}

fn random_bytes<const N: usize>() -> Result<[u8; N], CryptoError> {
    let mut out = [0u8; N];
    getrandom::getrandom(&mut out).map_err(|_| CryptoError::EncryptionFailed)?;
    Ok(out)
}

#[inline]
pub fn hex_encode_lower_into(bytes: &[u8], out: &mut [u8]) {
    debug_assert_eq!(out.len(), bytes.len() * 2);
    for (i, &b) in bytes.iter().enumerate() {
        out[i * 2] = HEX_LOWER[(b >> 4) as usize];
        out[i * 2 + 1] = HEX_LOWER[(b & 0x0f) as usize];
    }
}

#[inline]
fn hex_array<const N: usize>(bytes: &[u8]) -> [u8; N] {
    let mut out = [0u8; N];
    hex_encode_lower_into(bytes, &mut out);
    out
}

pub fn hex_encode_lower(bytes: &[u8]) -> String {
    let mut out = vec![0u8; bytes.len() * 2];
    hex_encode_lower_into(bytes, &mut out);
    unsafe { String::from_utf8_unchecked(out) }
}

pub fn hex_decode(hex: &str) -> Option<Vec<u8>> {
    let b = hex.as_bytes();
    (b.len() % 2 == 0).then(|| b.chunks_exact(2).map(|c| Some((hex_nibble(c[0])? << 4) | hex_nibble(c[1])?)).collect())?
}

#[inline]
fn hex_nibble(b: u8) -> Option<u8> {
    match b { b'0'..=b'9' => Some(b - b'0'), b'a'..=b'f' => Some(b - b'a' + 10), b'A'..=b'F' => Some(b - b'A' + 10), _ => None }
}

pub fn pbkdf2_v1_bytes(password: &[u8], iterations: u32) -> Result<[u8; 32], CryptoError> {
    let iters = NonZeroU32::new(iterations).ok_or(CryptoError::InvalidParameters)?;
    if password.is_empty() { return Err(CryptoError::InvalidParameters); }
    let mut out = [0u8; 32];
    ring_pbkdf2::derive(ring_pbkdf2::PBKDF2_HMAC_SHA256, iters, PBKDF2_V1_SALT, password, &mut out);
    Ok(out)
}

pub fn derive_master_key_v1(passphrase: &str) -> Result<[u8; 32], CryptoError> {
    let norm = passphrase.trim();
    if norm.is_empty() { return Err(CryptoError::InvalidMasterKey); }
    pbkdf2_v1_bytes(norm.as_bytes(), PBKDF2_V1_ITERATIONS)
}

pub fn argon2id_v2_bytes(password: &[u8], salt: &[u8], m_kib: u32, t_cost: u32, p_lanes: u32) -> Result<[u8; 32], CryptoError> {
    argon2id_v2_full(password, salt, &[], &[], m_kib, t_cost, p_lanes)
}

/// Full RFC 9106 Argon2id with optional secret key `K` and associated data `X`.
pub fn argon2id_v2_full(
    password: &[u8], salt: &[u8], secret: &[u8], associated_data: &[u8], m_kib: u32, t_cost: u32, p_lanes: u32,
) -> Result<[u8; 32], CryptoError> {
    if salt.len() < 8 { return Err(CryptoError::InvalidSalt); }
    let mut builder = ParamsBuilder::new();
    builder.m_cost(m_kib).t_cost(t_cost).p_cost(p_lanes).output_len(32);
    if !associated_data.is_empty() {
        builder.data(AssociatedData::new(associated_data).map_err(|_| CryptoError::InvalidParameters)?);
    }
    let params = builder.build().map_err(|_| CryptoError::InvalidParameters)?;
    let argon2 = if secret.is_empty() {
        Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
    } else {
        Argon2::new_with_secret(secret, Algorithm::Argon2id, Version::V0x13, params).map_err(|_| CryptoError::InvalidParameters)?
    };
    let mut out = [0u8; 32];
    argon2.hash_password_into(password, salt, &mut out).map_err(|_| CryptoError::EncryptionFailed)?;
    Ok(out)
}

pub fn derive_master_key_v2(
    passphrase: &str, salt: Option<&[u8]>, m_kib: u32, t_cost: u32, p_lanes: u32,
) -> Result<([u8; 32], [u8; KDF2_SALT_BYTE_COUNT]), CryptoError> {
    let norm = passphrase.trim();
    if norm.is_empty() { return Err(CryptoError::InvalidMasterKey); }
    let resolved_salt: [u8; KDF2_SALT_BYTE_COUNT] = match salt {
        Some(s) => s.try_into().map_err(|_| CryptoError::InvalidSalt)?,
        None => random_bytes()?,
    };
    Ok((argon2id_v2_bytes(norm.as_bytes(), &resolved_salt, m_kib, t_cost, p_lanes)?, resolved_salt))
}

pub fn encode_kdf2_salt_token(salt: &[u8]) -> Result<String, CryptoError> {
    if salt.len() != KDF2_SALT_BYTE_COUNT { return Err(CryptoError::InvalidSalt); }
    Ok(format!("{KDF2_SALT_PREFIX}{}", URL_SAFE_NO_PAD.encode(salt)))
}

pub fn decode_kdf2_salt_token(token: &str) -> Result<[u8; KDF2_SALT_BYTE_COUNT], CryptoError> {
    let (t, p) = (token.trim(), KDF2_SALT_PREFIX.len());
    if t.len() <= p || !t.as_bytes()[..p].eq_ignore_ascii_case(KDF2_SALT_PREFIX.as_bytes()) { return Err(CryptoError::InvalidSalt); }
    base64url_decode_strict(&t[p..]).ok_or(CryptoError::InvalidSalt)?.try_into().map_err(|_| CryptoError::InvalidSalt)
}

#[inline]
fn hkdf_derive<const N: usize>(master: &[u8; 32], (salt, info): (&[u8], &[u8])) -> [u8; N] {
    let mut out = [0u8; N];
    Hkdf::<Sha256>::new(Some(salt), master).expand(info, &mut out).expect("valid HKDF length");
    out
}

pub fn derive_subkeys_raw(master_key: &[u8; 32]) -> DerivedSubkeysRaw {
    let (enc_key, blob_key, lan_psk) = (hkdf_derive(master_key, HKDF_ENC), hkdf_derive(master_key, HKDF_BLOB), hkdf_derive(master_key, HKDF_LAN_PSK));
    let mut auth_bytes = hkdf_derive::<32>(master_key, HKDF_AUTH);
    let room_auth_hex = hex_array::<64>(&auth_bytes);
    auth_bytes.zeroize();
    let digest = ring_digest::digest(&ring_digest::SHA256, &room_auth_hex);
    let room_id_hex = hex_array::<48>(&digest.as_ref()[..24]);
    let lan_tag_hex = hex_array::<12>(&hkdf_derive::<6>(master_key, HKDF_LAN_TAG));
    let fingerprint = std::array::from_fn(|i| room_id_hex[i].to_ascii_uppercase());
    DerivedSubkeysRaw { enc_key, blob_key, lan_psk, room_auth_hex, room_id_hex, lan_tag_hex, fingerprint }
}

pub fn derive_subkeys(master_key: &[u8; 32]) -> DerivedSubkeys {
    let raw = derive_subkeys_raw(master_key);
    let ascii = |b: &[u8]| unsafe { std::str::from_utf8_unchecked(b) }.to_owned();
    DerivedSubkeys {
        enc_key: raw.enc_key, blob_key: raw.blob_key, lan_psk: raw.lan_psk,
        room_auth_token: ascii(&raw.room_auth_hex), room_id: ascii(&raw.room_id_hex),
        lan_room_tag: ascii(&raw.lan_tag_hex), room_fingerprint: ascii(&raw.fingerprint),
    }
}

#[inline]
fn aead_key(key: &[u8; 32], err: CryptoError) -> Result<LessSafeKey, CryptoError> {
    UnboundKey::new(&AES_256_GCM, key).map(LessSafeKey::new).map_err(|_| err)
}

/// AES-256-GCM seal (`12B nonce || ciphertext || 16B tag`).
pub fn aes_gcm_seal(key: &[u8; 32], nonce: Option<&[u8; 12]>, plaintext: &[u8], aad: &[u8]) -> Result<Vec<u8>, CryptoError> {
    let nonce_bytes = match nonce { Some(&n) => n, None => random_bytes()? };
    let mut combined = Vec::with_capacity(12 + plaintext.len() + 16);
    combined.extend_from_slice(&nonce_bytes);
    combined.extend_from_slice(plaintext);
    let tag = aead_key(key, CryptoError::EncryptionFailed)?
        .seal_in_place_separate_tag(RingNonce::assume_unique_for_key(nonce_bytes), Aad::from(aad), &mut combined[12..])
        .map_err(|_| CryptoError::EncryptionFailed)?;
    combined.extend_from_slice(tag.as_ref());
    Ok(combined)
}

/// AES-256-GCM open (`12B nonce || ciphertext || 16B tag`).
pub fn aes_gcm_open(key: &[u8; 32], combined: &[u8], aad: &[u8]) -> Result<Vec<u8>, CryptoError> {
    if combined.len() < 28 { return Err(CryptoError::DecryptionFailed); }
    let nonce: [u8; 12] = combined[..12].try_into().unwrap();
    let mut buf = combined[12..].to_vec();
    let pt_len = aead_key(key, CryptoError::DecryptionFailed)?
        .open_in_place(RingNonce::assume_unique_for_key(nonce), Aad::from(aad), &mut buf)
        .map_err(|_| CryptoError::DecryptionFailed)?.len();
    buf.truncate(pt_len);
    Ok(buf)
}

pub fn blob_aad(room_id: &str, blob_id: &str) -> Vec<u8> {
    format!("clipnest.blob:{}:{}", room_id.to_ascii_lowercase(), blob_id.to_ascii_lowercase()).into_bytes()
}

pub fn compute_content_hash_raw(kind: &[u8], text: Option<&[u8]>, payload: Option<&[u8]>) -> [u8; 64] {
    let mut ctx = ring_digest::Context::new(&ring_digest::SHA256);
    ctx.update(kind);
    if let Some(t) = text { ctx.update(t); }
    if let Some(p) = payload { ctx.update(p); }
    hex_array(ctx.finish().as_ref())
}

pub fn compute_content_hash(kind: &str, text: Option<&str>, payload: Option<&[u8]>) -> String {
    let hex = compute_content_hash_raw(kind.as_bytes(), text.map(str::as_bytes), payload);
    unsafe { String::from_utf8_unchecked(hex.to_vec()) }
}

#[inline]
fn has_secret_prefix(trimmed: &[u8]) -> bool {
    SECRET_PREFIXES.iter().any(|p| trimmed.len() >= p.len() && trimmed[..p.len()].eq_ignore_ascii_case(p))
}

pub fn is_excluded_secret_text(text: &str) -> bool { has_secret_prefix(text.trim().as_bytes()) }
pub fn is_excluded_secret_bytes(bytes: &[u8]) -> bool {
    std::str::from_utf8(bytes).map_or_else(|_| has_secret_prefix(bytes.trim_ascii_start()), is_excluded_secret_text)
}

pub fn base64url_encode(data: &[u8]) -> String { URL_SAFE_NO_PAD.encode(data) }
pub fn base64url_decode_strict(s: &str) -> Option<Vec<u8>> {
    if s.is_empty() || s.len() % 4 == 1 || !s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') { return None; }
    URL_SAFE_NO_PAD.decode(s.as_bytes()).ok()
}

pub fn validate_relay_endpoint(text: &str) -> bool {
    let t = text.trim();
    if t.is_empty() || t.bytes().any(|b| b <= 0x20 || b == 0x7F) { return false; }
    let Some((scheme, rest)) = t.split_once("://") else { return false; };
    let auth = &rest[..rest.find(['/', '?', '#']).unwrap_or(rest.len())];
    if auth.is_empty() || auth.contains('@') { return false; }
    let valid_port = |p: &str| !p.is_empty() && p.parse::<u16>().is_ok();
    let host = if auth.starts_with('[') {
        let Some(close) = auth.find(']') else { return false; };
        let after = &auth[close + 1..];
        if !after.is_empty() && !after.strip_prefix(':').is_some_and(valid_port) { return false; }
        &auth[..=close]
    } else if let Some((h, port)) = auth.rsplit_once(':') {
        if !valid_port(port) { return false; }
        h
    } else {
        auth
    };
    !host.is_empty() && (
        scheme.eq_ignore_ascii_case("wss") || scheme.eq_ignore_ascii_case("https")
        || ((scheme.eq_ignore_ascii_case("ws") || scheme.eq_ignore_ascii_case("http")) && is_loopback_host(host))
    )
}

fn is_loopback_host(host: &str) -> bool {
    if host.eq_ignore_ascii_case("localhost") || host == "[::1]" || host == "::1" { return true; }
    let ok = |p: &str| p.bytes().all(|b| b.is_ascii_digit()) && (p.len() == 1 || !p.starts_with('0')) && p.parse::<u8>().is_ok();
    let mut parts = host.split('.');
    parts.next() == Some("127") && (0..3).all(|_| parts.next().is_some_and(ok)) && parts.next().is_none()
}

fn validate_qr_relay(raw: &str) -> Result<&str, CryptoError> {
    let t = raw.trim();
    if t.is_empty() || t.chars().count() > QR_MAX_RELAY_URL_LENGTH || !validate_relay_endpoint(t) { Err(CryptoError::InvalidRelayUrl) } else { Ok(t) }
}

fn validate_qr_device_name(raw: &str) -> Result<&str, CryptoError> {
    let t = raw.trim();
    let n = t.chars().count();
    if n == 0 || n > QR_MAX_DEVICE_NAME_LENGTH || t.chars().any(|c| (c as u32) < 0x20 || (c as u32) == 0x7F) { Err(CryptoError::InvalidDeviceName) } else { Ok(t) }
}

fn percent_encode_query_value(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for &b in value.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_' | b'~' | b':' | b'/' | b'?' | b'!' | b'$' | b'\'' | b'(' | b')' | b'*' | b',' | b';' | b'@') {
            out.push(b as char);
        } else {
            out.extend(['%', HEX_LOWER[(b >> 4) as usize].to_ascii_uppercase() as char, HEX_LOWER[(b & 0x0f) as usize].to_ascii_uppercase() as char]);
        }
    }
    out
}

fn percent_decode_query_value(encoded: &str) -> Option<String> {
    let b = encoded.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' {
            out.push((hex_nibble(*b.get(i + 1)?)? << 4) | hex_nibble(*b.get(i + 2)?)?);
            i += 3;
        } else { out.push(b[i]); i += 1; }
    }
    String::from_utf8(out).ok()
}

pub fn qr_pairing_encode(payload: &QRPairingPayload) -> Result<String, CryptoError> {
    if payload.version != 2 { return Err(CryptoError::UnsupportedVersion); }
    let mut uri = format!("{QR_PAIRING_SCHEME}://{QR_PAIRING_VERSION_HOST}?k={}", base64url_encode(&payload.master_key));
    if let Some(ref r) = payload.relay_url { uri.push_str("&r="); uri.push_str(&percent_encode_query_value(validate_qr_relay(r)?)); }
    if let Some(ref n) = payload.device_name { uri.push_str("&n="); uri.push_str(&percent_encode_query_value(validate_qr_device_name(n)?)); }
    if uri.len() > QR_MAX_URI_LENGTH { return Err(CryptoError::UriTooLong(uri.len())); }
    Ok(uri)
}

pub fn qr_pairing_decode(uri_str: &str) -> Result<QRPairingPayload, CryptoError> {
    let t = uri_str.trim();
    if t.is_empty() || t.contains('#') { return Err(CryptoError::InvalidUri); }
    if t.len() > QR_MAX_URI_LENGTH { return Err(CryptoError::UriTooLong(t.len())); }
    let (scheme, rest) = t.split_once("://").ok_or(CryptoError::InvalidUri)?;
    if !scheme.eq_ignore_ascii_case(QR_PAIRING_SCHEME) { return Err(CryptoError::InvalidScheme); }
    let (hp, query) = rest.split_once('?').map_or((rest, None), |(a, b)| (a, Some(b)));
    if hp.contains(['@', ':']) { return Err(CryptoError::InvalidUri); }
    let (host, path) = hp.split_once('/').unwrap_or((hp, ""));
    if !path.is_empty() { return Err(CryptoError::InvalidUri); }
    if !host.eq_ignore_ascii_case(QR_PAIRING_VERSION_HOST) { return Err(CryptoError::UnsupportedVersion); }
    let query = query.filter(|q| !q.is_empty()).ok_or(CryptoError::MissingMasterKey)?;

    let (mut key_str, mut relay_url, mut device_name, mut issued_at) = (None, None, None, None);
    for pair in query.split('&') {
        if pair.is_empty() { return Err(CryptoError::InvalidUri); }
        let (raw_name, raw_val) = pair.split_once('=').map_or((pair, None), |(k, v)| (k, Some(v)));
        let name = percent_decode_query_value(raw_name).ok_or(CryptoError::InvalidUri)?;
        let dec = |err: CryptoError| raw_val.ok_or_else(|| err.clone()).and_then(|r| percent_decode_query_value(r).ok_or(err));
        match name.as_str() {
            "k" => {
                if key_str.is_some() { return Err(CryptoError::DuplicateParameter(name)); }
                let val = percent_decode_query_value(raw_val.ok_or(CryptoError::MissingMasterKey)?).ok_or(CryptoError::InvalidMasterKey)?;
                if val.is_empty() { return Err(CryptoError::MissingMasterKey); }
                key_str = Some(val);
            }
            "r" => {
                if relay_url.is_some() { return Err(CryptoError::DuplicateParameter(name)); }
                relay_url = Some(validate_qr_relay(&dec(CryptoError::InvalidRelayUrl)?)?.to_owned());
            }
            "n" => {
                if device_name.is_some() { return Err(CryptoError::DuplicateParameter(name)); }
                device_name = Some(validate_qr_device_name(&dec(CryptoError::InvalidDeviceName)?)?.to_owned());
            }
            "t" => {
                if issued_at.is_some() { return Err(CryptoError::DuplicateParameter(name)); }
                let epoch: f64 = dec(CryptoError::InvalidTimestamp)?.parse().map_err(|_| CryptoError::InvalidTimestamp)?;
                if !epoch.is_finite() || epoch < 0.0 { return Err(CryptoError::InvalidTimestamp); }
                issued_at = Some(epoch);
            }
            _ => return Err(CryptoError::UnexpectedParameter(name)),
        }
    }
    let master_key: [u8; 32] = base64url_decode_strict(&key_str.ok_or(CryptoError::MissingMasterKey)?)
        .ok_or(CryptoError::InvalidMasterKey)?.try_into().map_err(|_| CryptoError::InvalidMasterKey)?;
    Ok(QRPairingPayload { version: 2, master_key, relay_url, device_name, issued_at })
}
