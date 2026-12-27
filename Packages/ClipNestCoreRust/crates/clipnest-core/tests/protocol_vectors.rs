use base64::{engine::general_purpose::STANDARD, Engine as _};
use clipnest_core::{
    classifier::{classify_text, clean_tracking_parameters, ClipContentKind},
    crypto::{
        aes_gcm_open, aes_gcm_seal, argon2id_v2_bytes, argon2id_v2_full, blob_aad,
        compute_content_hash, decode_kdf2_salt_token, derive_master_key_v1, derive_master_key_v2,
        derive_subkeys, encode_kdf2_salt_token, hex_decode, hex_encode_lower,
        is_excluded_secret_text, qr_pairing_decode, qr_pairing_encode, CryptoError,
        QRPairingPayload, ARGON2_ITERATIONS, ARGON2_MEMORY_KIB, ARGON2_PARALLELISM,
    },
    hlc::{HlcTimestamp, HybridLogicalClock},
    noise::{NoiseError, NoiseHandshakeState, NoisePattern, CNL3_PROLOGUE},
};
use serde_json::Value;
use std::cmp::Ordering;
use std::path::PathBuf;

fn load_test_vectors() -> Value {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let path = manifest_dir.join("../../../../docs/test-vectors.json");
    let raw = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("failed to read {}: {}", path.display(), e));
    serde_json::from_str(&raw).expect("valid test-vectors.json")
}

#[test]
fn verify_all_protocol_test_vectors() {
    let v = load_test_vectors();

    // 1. KDF v1 (PBKDF2-HMAC-SHA256, 600,000 iterations) + HKDF subkeys + roomID + fingerprint
    let kdf = &v["kdf"];
    let passphrase = kdf["passphrase"].as_str().unwrap();
    let master_key = derive_master_key_v1(passphrase).expect("pbkdf2 v1");
    assert_eq!(hex_encode_lower(&master_key), kdf["masterKeyHex"].as_str().unwrap());
    assert_eq!(STANDARD.encode(master_key), kdf["masterKeyBase64"].as_str().unwrap());

    let subkeys = derive_subkeys(&master_key);
    assert_eq!(hex_encode_lower(&subkeys.enc_key), kdf["encKeyHex"].as_str().unwrap());
    assert_eq!(hex_encode_lower(&subkeys.blob_key), kdf["blobKeyHex"].as_str().unwrap());
    assert_eq!(hex_encode_lower(&subkeys.lan_psk), kdf["lanPSKHex"].as_str().unwrap());
    assert_eq!(subkeys.lan_room_tag, kdf["lanRoomTag"].as_str().unwrap());
    assert_eq!(subkeys.room_auth_token, kdf["roomAuthToken"].as_str().unwrap());
    assert_eq!(subkeys.room_id, kdf["roomID"].as_str().unwrap());
    assert_eq!(subkeys.room_fingerprint, kdf["roomFingerprint"].as_str().unwrap());

    // 2. Text ClipItem hash + SyncEnvelope AES-256-GCM seal/open
    let text_item = &v["textClipItem"];
    let text_hash = compute_content_hash(
        text_item["kind"].as_str().unwrap(),
        text_item["text"].as_str(),
        None,
    );
    assert_eq!(text_hash, text_item["contentHash"].as_str().unwrap());

    let canonical_json = text_item["canonicalJSON"].as_str().unwrap();
    let env = &text_item["envelope"];
    let env_nonce_vec = hex_decode(env["nonceHex"].as_str().unwrap()).unwrap();
    let env_nonce: [u8; 12] = env_nonce_vec.try_into().unwrap();
    let sealed_env = aes_gcm_seal(&subkeys.enc_key, Some(&env_nonce), canonical_json.as_bytes(), b"")
        .expect("seal envelope");
    assert_eq!(
        STANDARD.encode(&sealed_env),
        env["ciphertextBase64"].as_str().unwrap()
    );
    let opened_env = aes_gcm_open(&subkeys.enc_key, &sealed_env, b"").expect("open envelope");
    assert_eq!(opened_env, canonical_json.as_bytes());

    // 3. Media Blob AAD, contentHash, AES-256-GCM seal/open
    let blob = &v["mediaBlob"];
    let aad = blob_aad(&subkeys.room_id, blob["blobID"].as_str().unwrap());
    assert_eq!(std::str::from_utf8(&aad).unwrap(), blob["aadUTF8"].as_str().unwrap());

    let blob_pt = STANDARD
        .decode(blob["plaintextBase64"].as_str().unwrap())
        .unwrap();
    let blob_hash = compute_content_hash(blob["kind"].as_str().unwrap(), None, Some(&blob_pt));
    assert_eq!(blob_hash, blob["contentHash"].as_str().unwrap());

    let blob_nonce_vec = hex_decode(blob["nonceHex"].as_str().unwrap()).unwrap();
    let blob_nonce: [u8; 12] = blob_nonce_vec.try_into().unwrap();
    let sealed_blob =
        aes_gcm_seal(&subkeys.blob_key, Some(&blob_nonce), &blob_pt, &aad).expect("seal blob");
    assert_eq!(
        STANDARD.encode(&sealed_blob),
        blob["ciphertextBase64"].as_str().unwrap()
    );
    let opened_blob = aes_gcm_open(&subkeys.blob_key, &sealed_blob, &aad).expect("open blob");
    assert_eq!(opened_blob, blob_pt);
    // Tampered AAD must fail
    assert!(aes_gcm_open(&subkeys.blob_key, &sealed_blob, b"wrong-aad").is_err());

    // 4. Secret exclusion
    for allowed in v["secretExclusion"]["allowed"].as_array().unwrap() {
        let s = allowed.as_str().unwrap();
        assert!(!is_excluded_secret_text(s), "should allow: {:?}", s);
    }
    for excluded in v["secretExclusion"]["excluded"].as_array().unwrap() {
        let s = excluded.as_str().unwrap();
        assert!(is_excluded_secret_text(s), "should exclude: {:?}", s);
    }
    assert!(is_excluded_secret_text("clipnest-pair://v2?k=abc"));
    assert!(is_excluded_secret_text("  CLIPNEST-KDF2:abcdef1234567890  \n"));
}

#[test]
fn verify_argon2id_rfc9106_and_kdf2() {
    // Official RFC 9106 Section 5.3 Argon2id test vector:
    // password = [0x01; 32], salt = [0x02; 16], secret = [0x03; 8], ad = [0x04; 12]
    // m = 32 KiB, t = 3, p = 4, T = 32
    let pass = [0x01u8; 32];
    let salt = [0x02u8; 16];
    let secret = [0x03u8; 8];
    let ad = [0x04u8; 12];
    let derived_rfc =
        argon2id_v2_full(&pass, &salt, &secret, &ad, 32, 3, 4).expect("argon2id rfc 9106 vector");
    assert_eq!(
        hex_encode_lower(&derived_rfc),
        "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659"
    );

    // Without secret/AD (direct FFI path)
    let derived_plain = argon2id_v2_bytes(&pass, &salt, 32, 3, 4).expect("argon2id plain");
    assert_eq!(
        hex_encode_lower(&derived_plain),
        "03aab965c12001c9d7d0d2de33192c0494b684bb148196d73c1df1acaf6d0c2e"
    );

    // ClipNest default KDF v2 params (m=65536 KiB, t=3, p=1)
    let salt16 = [0x42u8; 16];
    let (key_a, returned_salt) = derive_master_key_v2(
        "  clipnest-test-passphrase-2026  ",
        Some(&salt16),
        ARGON2_MEMORY_KIB,
        ARGON2_ITERATIONS,
        ARGON2_PARALLELISM,
    )
    .expect("kdf v2");
    assert_eq!(returned_salt, salt16);
    let (key_b, _) = derive_master_key_v2(
        "clipnest-test-passphrase-2026",
        Some(&salt16),
        ARGON2_MEMORY_KIB,
        ARGON2_ITERATIONS,
        ARGON2_PARALLELISM,
    )
    .expect("kdf v2 deterministic");
    assert_eq!(key_a, key_b);

    // Salt token encode/decode
    let token = encode_kdf2_salt_token(&salt16).unwrap();
    assert!(token.starts_with("clipnest-kdf2:"));
    assert!(is_excluded_secret_text(&token));
    assert_eq!(decode_kdf2_salt_token(&token).unwrap(), salt16);
}

#[test]
fn verify_qr_pairing_v2_roundtrip_and_validation() {
    let key = [0xABu8; 32];
    let payload = QRPairingPayload {
        version: 2,
        master_key: key,
        relay_url: Some("wss://relay.example.com".to_owned()),
        device_name: Some("MacBook Pro 剪存".to_owned()),
        issued_at: None,
    };
    let uri = qr_pairing_encode(&payload).expect("encode qr uri");
    assert!(uri.starts_with("clipnest-pair://v2?k="));
    assert!(is_excluded_secret_text(&uri));

    let decoded = qr_pairing_decode(&uri).expect("decode qr uri");
    assert_eq!(decoded.version, 2);
    assert_eq!(decoded.master_key, key);
    assert_eq!(decoded.relay_url.as_deref(), Some("wss://relay.example.com"));
    assert_eq!(decoded.device_name.as_deref(), Some("MacBook Pro 剪存"));

    // Rejections
    assert_eq!(
        qr_pairing_decode("https://v2?k=abc"),
        Err(CryptoError::InvalidScheme)
    );
    assert_eq!(
        qr_pairing_decode("clipnest-pair://v1?k=abc"),
        Err(CryptoError::UnsupportedVersion)
    );
    assert_eq!(
        qr_pairing_decode(&format!("{}&r=http://evil.com", uri.split('&').next().unwrap())),
        Err(CryptoError::InvalidRelayUrl)
    );
    assert_eq!(
        qr_pairing_decode(&format!("{}&x=1", uri)),
        Err(CryptoError::UnexpectedParameter("x".to_owned()))
    );
    assert_eq!(
        qr_pairing_decode(&format!("{}&k=dup", uri)),
        Err(CryptoError::DuplicateParameter("k".to_owned()))
    );
    // Loopback http allowed
    let loopback = QRPairingPayload {
        version: 2,
        master_key: key,
        relay_url: Some("http://127.0.0.1:8787".to_owned()),
        device_name: None,
        issued_at: None,
    };
    let loopback_uri = qr_pairing_encode(&loopback).expect("loopback ok");
    assert_eq!(
        qr_pairing_decode(&loopback_uri).unwrap().relay_url.as_deref(),
        Some("http://127.0.0.1:8787")
    );
}

#[test]
fn verify_content_classifier() {
    let url = classify_text("  https://example.com/p?id=1&utm_source=twitter&fbclid=xyz#sec  ");
    assert_eq!(url.kind, ClipContentKind::Url);
    assert_eq!(url.tags, vec!["url"]);
    assert_eq!(url.cleaned_text, "https://example.com/p?id=1#sec");
    let fragment_only = "https://example.com/#/view?utm_source=keep";
    assert_eq!(clean_tracking_parameters(fragment_only), fragment_only);
    assert_eq!(
        clean_tracking_parameters("https://example.com/?q=a%2Bb&%75tm_term=ad#x?utm_id=1"),
        "https://example.com/?q=a%2Bb#x?utm_id=1"
    );

    assert_eq!(
        clean_tracking_parameters("https://example.com/?utm_medium=social&spm=123"),
        "https://example.com/"
    );

    let color3 = classify_text("#f0a");
    assert_eq!(color3.kind, ClipContentKind::Color);
    assert_eq!(color3.tags, vec!["color"]);

    let color6 = classify_text("#1A2B3C");
    assert_eq!(color6.kind, ClipContentKind::Color);
    assert_eq!(color6.tags, vec!["color"]);

    let color8 = classify_text("#1A2B3CFF");
    assert_eq!(color8.kind, ClipContentKind::Color);
    assert_eq!(color8.tags, vec!["color"]);

    let otp = classify_text("  849201 \n");
    assert_eq!(otp.kind, ClipContentKind::Text);
    assert_eq!(otp.tags, vec!["code"]);

    let email_and_url = classify_text("Contact ops@clipnest.app or visit https://clipnest.app/docs");
    assert_eq!(email_and_url.kind, ClipContentKind::Text);
    assert_eq!(email_and_url.tags, vec!["email", "url"]);
}

#[test]
fn verify_noise_nnpsk0_and_xxpsk3_handshakes() {
    let psk = [0x5Au8; 32];

    // 1. Noise_NNpsk0 (1-RTT)
    let mut init = NoiseHandshakeState::new(
        NoisePattern::Nnpsk0,
        true,
        &psk,
        None,
        CNL3_PROLOGUE,
        None,
    )
    .unwrap();
    let mut resp = NoiseHandshakeState::new(
        NoisePattern::Nnpsk0,
        false,
        &psk,
        None,
        CNL3_PROLOGUE,
        None,
    )
    .unwrap();

    let (msg1, s1) = init.write_message(b"hello-nn").unwrap();
    assert!(s1.is_none());
    let (p1, s2) = resp.read_message(&msg1).unwrap();
    assert_eq!(p1, b"hello-nn");
    assert!(s2.is_none());

    let (msg2, resp_sess) = resp.write_message(b"ack-nn").unwrap();
    let mut resp_sess = resp_sess.expect("responder session");
    let (p2, init_sess) = init.read_message(&msg2).unwrap();
    assert_eq!(p2, b"ack-nn");
    let mut init_sess = init_sess.expect("initiator session");

    assert_eq!(init_sess.handshake_hash, resp_sess.handshake_hash);

    // Bidirectional transport + framed records + rekey
    let frame = init_sess.seal_framed_record(b"clip-payload-1").unwrap();
    let body_len = u32::from_be_bytes(frame[..4].try_into().unwrap()) as usize;
    assert_eq!(body_len, frame.len() - 4);
    assert_eq!(resp_sess.open_record_body(&frame[4..]).unwrap(), b"clip-payload-1");

    // Failed decrypt must NOT advance recv nonce
    let mut bad = init_sess.encrypt_message(b"good", b"").unwrap();
    let orig = bad.clone();
    bad[0] ^= 0xFF;
    assert_eq!(resp_sess.decrypt_message(&bad, b""), Err(NoiseError::DecryptionFailed));
    assert_eq!(resp_sess.decrypt_message(&orig, b"").unwrap(), b"good");

    init_sess.rekey_send().unwrap();
    resp_sess.rekey_recv().unwrap();
    let post_rekey = init_sess.encrypt_message(b"after-rekey", b"ad").unwrap();
    assert_eq!(resp_sess.decrypt_message(&post_rekey, b"ad").unwrap(), b"after-rekey");

    // 2. Noise_XXpsk3 (1.5-RTT)
    let (init_s, init_pub) = NoiseHandshakeState::generate_keypair();
    let (resp_s, resp_pub) = NoiseHandshakeState::generate_keypair();
    let mut init_xx = NoiseHandshakeState::new(
        NoisePattern::Xxpsk3,
        true,
        &psk,
        Some(init_s),
        CNL3_PROLOGUE,
        None,
    )
    .unwrap();
    let mut resp_xx = NoiseHandshakeState::new(
        NoisePattern::Xxpsk3,
        false,
        &psk,
        Some(resp_s),
        CNL3_PROLOGUE,
        None,
    )
    .unwrap();

    let (m1, _) = init_xx.write_message(b"m1").unwrap();
    assert_eq!(resp_xx.read_message(&m1).unwrap().0, b"m1");
    let (m2, _) = resp_xx.write_message(b"m2").unwrap();
    assert_eq!(init_xx.read_message(&m2).unwrap().0, b"m2");
    let (m3, init_xx_sess) = init_xx.write_message(b"m3").unwrap();
    let (p3, resp_xx_sess) = resp_xx.read_message(&m3).unwrap();
    assert_eq!(p3, b"m3");

    let mut init_xx_sess = init_xx_sess.unwrap();
    let mut resp_xx_sess = resp_xx_sess.unwrap();
    assert_eq!(init_xx_sess.handshake_hash, resp_xx_sess.handshake_hash);
    assert_eq!(init_xx_sess.remote_static_public_key, Some(resp_pub.to_bytes()));
    assert_eq!(resp_xx_sess.remote_static_public_key, Some(init_pub.to_bytes()));

    let ct = resp_xx_sess.encrypt_message(b"from-responder", b"").unwrap();
    assert_eq!(init_xx_sess.decrypt_message(&ct, b"").unwrap(), b"from-responder");
}

#[test]
fn verify_hlc() {
    let ts = HlcTimestamp::new(1_712_000_000_000, 0x002a, "dev-mac");
    assert_eq!(ts.raw_value(), "1712000000000-002a-dev-mac");
    assert_eq!(HlcTimestamp::parse("1712000000000-002a-dev-mac"), Some(ts));

    let mut clock_a = HybridLogicalClock::new("dev-a", 0, 0);
    let t1 = clock_a.tick(1000);
    let t2 = clock_a.tick(1000);
    assert_eq!(HybridLogicalClock::compare(&t1, &t2), Ordering::Less);
    assert_eq!(t1, "0000000001000-0000-dev-a");
    assert_eq!(t2, "0000000001000-0001-dev-a");

    let mut clock_b = HybridLogicalClock::new("dev-b", 0, 0);
    let t3 = clock_b.receive(&t2, 900); // wall clock behind remote
    assert_eq!(t3, "0000000001000-0002-dev-b");
    assert_eq!(HybridLogicalClock::compare(&t2, &t3), Ordering::Less);
}
