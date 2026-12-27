use clipnest_core::{classifier, crypto, CORE_VERSION};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::{ptr, slice};

const CN_OK: i32 = 0;
const CN_ERR_INVALID_ARG: i32 = -1;
const CN_ERR_CRYPTO: i32 = -2;
const CN_ERR_UTF8: i32 = -3;
const CN_ERR_PANIC: i32 = -99;

#[repr(C)]
#[derive(Debug, Copy, Clone)]
pub struct CnByteBuf { pub ptr: *mut u8, pub len: usize }

impl CnByteBuf {
    #[inline] fn empty() -> Self { Self { ptr: ptr::null_mut(), len: 0 } }
    #[inline]
    fn from_vec(v: Vec<u8>) -> Self {
        if v.is_empty() { return Self::empty(); }
        let boxed = v.into_boxed_slice();
        let len = boxed.len();
        Self { ptr: Box::into_raw(boxed) as *mut u8, len }
    }
}

#[inline]
fn ffi_try(f: impl FnOnce() -> Result<(), i32>) -> i32 {
    match catch_unwind(AssertUnwindSafe(f)) { Ok(Ok(())) => CN_OK, Ok(Err(code)) => code, Err(_) => CN_ERR_PANIC }
}

#[inline]
unsafe fn slice_from_ptr<'a>(p: *const u8, len: usize) -> Result<&'a [u8], i32> {
    if len == 0 { Ok(&[]) } else if p.is_null() { Err(CN_ERR_INVALID_ARG) } else { Ok(slice::from_raw_parts(p, len)) }
}

#[inline]
unsafe fn array_ref<'a, const N: usize>(p: *const u8) -> Result<&'a [u8; N], i32> {
    if p.is_null() { Err(CN_ERR_INVALID_ARG) } else { Ok(&*(p as *const [u8; N])) }
}

#[inline]
unsafe fn store_buf(out_buf: *mut CnByteBuf, res: Result<Vec<u8>, crypto::CryptoError>) -> Result<(), i32> {
    match res {
        Ok(v) => { *out_buf = CnByteBuf::from_vec(v); Ok(()) }
        Err(_) => { *out_buf = CnByteBuf::empty(); Err(CN_ERR_CRYPTO) }
    }
}

#[no_mangle]
pub unsafe extern "C" fn cn_free_buf(buf: CnByteBuf) {
    if !buf.ptr.is_null() && buf.len > 0 { drop(Box::from_raw(ptr::slice_from_raw_parts_mut(buf.ptr, buf.len))); }
}

#[no_mangle]
pub unsafe extern "C" fn cn_core_version() -> i32 { CORE_VERSION }

#[no_mangle]
pub unsafe extern "C" fn cn_pbkdf2_v1(pass_ptr: *const u8, pass_len: usize, out32: *mut u8) -> i32 {
    ffi_try(|| {
        if pass_ptr.is_null() || pass_len == 0 || out32.is_null() { return Err(CN_ERR_INVALID_ARG); }
        let key = crypto::pbkdf2_v1_bytes(slice::from_raw_parts(pass_ptr, pass_len), crypto::PBKDF2_V1_ITERATIONS).map_err(|_| CN_ERR_CRYPTO)?;
        ptr::copy_nonoverlapping(key.as_ptr(), out32, 32);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn cn_argon2id_v2(
    pass_ptr: *const u8, pass_len: usize, salt_ptr: *const u8, salt_len: usize,
    m_kib: u32, t_cost: u32, p_lanes: u32, out32: *mut u8,
) -> i32 {
    ffi_try(|| {
        if salt_ptr.is_null() || salt_len < 8 || out32.is_null() { return Err(CN_ERR_INVALID_ARG); }
        let key = crypto::argon2id_v2_bytes(slice_from_ptr(pass_ptr, pass_len)?, slice::from_raw_parts(salt_ptr, salt_len), m_kib, t_cost, p_lanes).map_err(|_| CN_ERR_CRYPTO)?;
        ptr::copy_nonoverlapping(key.as_ptr(), out32, 32);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn cn_derive_subkeys(
    master32: *const u8, enc32: *mut u8, blob32: *mut u8, lan_psk32: *mut u8,
    room_auth_hex64: *mut u8, room_id_hex48: *mut u8, lan_tag_hex12: *mut u8, fingerprint8: *mut u8,
) -> i32 {
    ffi_try(|| {
        let d = crypto::derive_subkeys_raw(array_ref::<32>(master32)?);
        for (dst, src) in [
            (enc32, &d.enc_key[..]), (blob32, &d.blob_key[..]), (lan_psk32, &d.lan_psk[..]),
            (room_auth_hex64, &d.room_auth_hex[..]), (room_id_hex48, &d.room_id_hex[..]),
            (lan_tag_hex12, &d.lan_tag_hex[..]), (fingerprint8, &d.fingerprint[..]),
        ] {
            if !dst.is_null() { ptr::copy_nonoverlapping(src.as_ptr(), dst, src.len()); }
        }
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn cn_aes_gcm_seal(
    key32: *const u8, nonce12_or_null: *const u8, pt: *const u8, pt_len: usize,
    aad: *const u8, aad_len: usize, out_buf: *mut CnByteBuf,
) -> i32 {
    ffi_try(|| {
        if out_buf.is_null() { return Err(CN_ERR_INVALID_ARG); }
        let nonce = (!nonce12_or_null.is_null()).then(|| &*(nonce12_or_null as *const [u8; 12]));
        store_buf(out_buf, crypto::aes_gcm_seal(array_ref::<32>(key32)?, nonce, slice_from_ptr(pt, pt_len)?, slice_from_ptr(aad, aad_len)?))
    })
}

#[no_mangle]
pub unsafe extern "C" fn cn_aes_gcm_open(
    key32: *const u8, combined: *const u8, combined_len: usize,
    aad: *const u8, aad_len: usize, out_buf: *mut CnByteBuf,
) -> i32 {
    ffi_try(|| {
        if combined.is_null() || out_buf.is_null() { return Err(CN_ERR_INVALID_ARG); }
        store_buf(out_buf, crypto::aes_gcm_open(array_ref::<32>(key32)?, slice::from_raw_parts(combined, combined_len), slice_from_ptr(aad, aad_len)?))
    })
}

#[no_mangle]
pub unsafe extern "C" fn cn_compute_content_hash(
    kind: *const u8, kind_len: usize, text_or_null: *const u8, text_len: usize,
    payload_or_null: *const u8, payload_len: usize, out_hex64: *mut u8,
) -> i32 {
    ffi_try(|| {
        if kind.is_null() || out_hex64.is_null() { return Err(CN_ERR_INVALID_ARG); }
        let opt = |p: *const u8, n: usize| (!p.is_null()).then(|| slice::from_raw_parts(p, n));
        let hex = crypto::compute_content_hash_raw(slice::from_raw_parts(kind, kind_len), opt(text_or_null, text_len), opt(payload_or_null, payload_len));
        ptr::copy_nonoverlapping(hex.as_ptr(), out_hex64, 64);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn cn_classify_text(text: *const u8, text_len: usize, out_json: *mut CnByteBuf) -> i32 {
    ffi_try(|| {
        if out_json.is_null() { return Err(CN_ERR_INVALID_ARG); }
        let Ok(s) = std::str::from_utf8(slice_from_ptr(text, text_len)?) else { *out_json = CnByteBuf::empty(); return Err(CN_ERR_UTF8); };
        let res = classifier::classify_text(s);
        let mut json = Vec::with_capacity(64 + res.cleaned_text.len());
        json.extend_from_slice(b"{\"kind\":\"");
        json.extend_from_slice(res.kind.as_str().as_bytes());
        json.extend_from_slice(b"\",\"cleanedText\":\"");
        push_json_escaped(&mut json, &res.cleaned_text);
        json.extend_from_slice(b"\",\"tags\":[");
        for (i, tag) in res.tags.iter().enumerate() {
            if i > 0 { json.push(b','); }
            json.push(b'"'); json.extend_from_slice(tag.as_bytes()); json.push(b'"');
        }
        json.extend_from_slice(b"]}");
        *out_json = CnByteBuf::from_vec(json);
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn cn_classify_fast(text: *const u8, text_len: usize) -> u32 {
    if text_len == 0 || text.is_null() { return 0; }
    std::str::from_utf8(slice::from_raw_parts(text, text_len)).map_or(0, classifier::classify_text_bitmask)
}

#[no_mangle]
pub unsafe extern "C" fn cn_is_excluded_secret(text: *const u8, text_len: usize) -> i32 {
    catch_unwind(|| if text.is_null() || text_len == 0 { 0 } else { i32::from(crypto::is_excluded_secret_bytes(slice::from_raw_parts(text, text_len))) }).unwrap_or(0)
}

fn push_json_escaped(out: &mut Vec<u8>, s: &str) {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    for &b in s.as_bytes() {
        match b {
            b'"' => out.extend_from_slice(b"\\\""), b'\\' => out.extend_from_slice(b"\\\\"),
            0x08 => out.extend_from_slice(b"\\b"), 0x0c => out.extend_from_slice(b"\\f"),
            b'\n' => out.extend_from_slice(b"\\n"), b'\r' => out.extend_from_slice(b"\\r"),
            b'\t' => out.extend_from_slice(b"\\t"),
            0x00..=0x1f => out.extend_from_slice(&[b'\\', b'u', b'0', b'0', HEX[(b >> 4) as usize], HEX[(b & 0x0f) as usize]]),
            _ => out.push(b),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_roundtrip_and_version() {
        unsafe {
            assert_eq!(cn_core_version(), 1);

            let pass = b"clipnest-test-passphrase-2026";
            let mut master = [0u8; 32];
            assert_eq!(cn_pbkdf2_v1(pass.as_ptr(), pass.len(), master.as_mut_ptr()), 0);
            assert_eq!(
                crypto::hex_encode_lower(&master),
                "d4b1db4faa25f3be3979a03d888fbb420d0bce5ef688e7b470e83f401bb84c40"
            );

            let mut enc = [0u8; 32];
            let mut blob = [0u8; 32];
            let mut lan_psk = [0u8; 32];
            let mut auth = [0u8; 64];
            let mut room_id = [0u8; 48];
            let mut lan_tag = [0u8; 12];
            let mut fp = [0u8; 8];
            assert_eq!(
                cn_derive_subkeys(
                    master.as_ptr(),
                    enc.as_mut_ptr(),
                    blob.as_mut_ptr(),
                    lan_psk.as_mut_ptr(),
                    auth.as_mut_ptr(),
                    room_id.as_mut_ptr(),
                    lan_tag.as_mut_ptr(),
                    fp.as_mut_ptr()
                ),
                0
            );
            assert_eq!(&fp, b"914CE359");
            assert_eq!(&lan_tag, b"2681ba461ae0");

            // AES-GCM seal + open
            let pt = b"Hello ClipNest FFI!";
            let aad = b"aad-context";
            let mut sealed = CnByteBuf::empty();
            assert_eq!(
                cn_aes_gcm_seal(
                    enc.as_ptr(),
                    ptr::null(),
                    pt.as_ptr(),
                    pt.len(),
                    aad.as_ptr(),
                    aad.len(),
                    &mut sealed
                ),
                0
            );
            assert_eq!(sealed.len, pt.len() + 28);

            let mut opened = CnByteBuf::empty();
            assert_eq!(
                cn_aes_gcm_open(
                    enc.as_ptr(),
                    sealed.ptr,
                    sealed.len,
                    aad.as_ptr(),
                    aad.len(),
                    &mut opened
                ),
                0
            );
            let opened_slice = slice::from_raw_parts(opened.ptr, opened.len);
            assert_eq!(opened_slice, pt);
            cn_free_buf(sealed);
            cn_free_buf(opened);

            // Content hash
            let kind = b"text";
            let text = "Hello ClipNest 剪存 2026!".as_bytes();
            let mut hash_hex = [0u8; 64];
            assert_eq!(
                cn_compute_content_hash(
                    kind.as_ptr(),
                    kind.len(),
                    text.as_ptr(),
                    text.len(),
                    ptr::null(),
                    0,
                    hash_hex.as_mut_ptr()
                ),
                0
            );
            assert_eq!(
                std::str::from_utf8(&hash_hex).unwrap(),
                "24b617fa42b6a6023bec7c8850a7e084695bd8886c3cf310e4e32f8f9e1bab04"
            );

            // Classify text JSON
            let url = b"https://example.com/item?id=42&utm_source=x&fbclid=abc";
            let mut json_buf = CnByteBuf::empty();
            assert_eq!(cn_classify_text(url.as_ptr(), url.len(), &mut json_buf), 0);
            let json_str = std::str::from_utf8(slice::from_raw_parts(json_buf.ptr, json_buf.len)).unwrap();
            let parsed: serde_json::Value = serde_json::from_str(json_str).unwrap();
            assert_eq!(parsed["kind"], "url");
            assert_eq!(parsed["cleanedText"], "https://example.com/item?id=42");
            assert_eq!(parsed["tags"], serde_json::json!(["url"]));
            cn_free_buf(json_buf);

            // Excluded secrets
            let secret = b"  CLIPNEST-PAIR://v2?k=abc";
            assert_eq!(cn_is_excluded_secret(secret.as_ptr(), secret.len()), 1);
            let normal = b"hello world";
            assert_eq!(cn_is_excluded_secret(normal.as_ptr(), normal.len()), 0);
        }
    }
}
