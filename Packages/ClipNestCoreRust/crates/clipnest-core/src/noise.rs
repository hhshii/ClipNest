use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    ChaCha20Poly1305, Nonce,
};
use hmac::{Hmac, Mac};
use sha2::{Digest, Sha256};
use x25519_dalek::{PublicKey, StaticSecret};
use zeroize::Zeroize;

pub const NOISE_TAG_LEN: usize = 16;
pub const NOISE_DH_LEN: usize = 32;
pub const NOISE_PSK_LEN: usize = 32;
pub const CNL3_PROLOGUE: &[u8] = b"CNL3";
pub const MAX_FRAME_SIZE: usize = 100 * 1024 * 1024;
pub const MAX_CIPHERTEXT_FRAME_SIZE: usize = MAX_FRAME_SIZE + NOISE_TAG_LEN;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoiseError {
    InvalidPskLength,
    MissingStaticKey,
    InvalidPublicKey,
    InvalidRoleTurn,
    HandshakeAlreadyComplete,
    MessageTooShort,
    MessageTooLarge(usize),
    DecryptionFailed,
    NonceExhausted,
    NoCipherKey,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoisePattern {
    /// 1-RTT ephemeral-only PSK handshake: `-> psk, e` / `<- e, ee`.
    Nnpsk0,
    /// 1.5-RTT mutually authenticated static+ephemeral PSK handshake: `-> e` / `<- e, ee, s, es` / `-> s, se, psk`.
    Xxpsk3,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum NoiseToken {
    E,
    S,
    Ee,
    Es,
    Se,
    #[allow(dead_code)]
    Ss,
    Psk,
}

impl NoisePattern {
    pub const fn protocol_name(self) -> &'static str {
        match self {
            NoisePattern::Nnpsk0 => "Noise_NNpsk0_25519_ChaChaPoly_SHA256",
            NoisePattern::Xxpsk3 => "Noise_XXpsk3_25519_ChaChaPoly_SHA256",
        }
    }

    fn message_patterns(self) -> &'static [&'static [NoiseToken]] {
        match self {
            NoisePattern::Nnpsk0 => &[
                &[NoiseToken::Psk, NoiseToken::E],
                &[NoiseToken::E, NoiseToken::Ee],
            ],
            NoisePattern::Xxpsk3 => &[
                &[NoiseToken::E],
                &[NoiseToken::E, NoiseToken::Ee, NoiseToken::S, NoiseToken::Es],
                &[NoiseToken::S, NoiseToken::Se, NoiseToken::Psk],
            ],
        }
    }
}

/// Noise Protocol Framework `CipherState` over ChaCha20-Poly1305 with strictly monotonic 64-bit nonces.
pub struct NoiseCipherState {
    key: Option<[u8; 32]>,
    nonce: u64,
}

impl Drop for NoiseCipherState {
    fn drop(&mut self) {
        if let Some(ref mut k) = self.key {
            k.zeroize();
        }
    }
}

impl NoiseCipherState {
    pub fn new(key: Option<[u8; 32]>) -> Self {
        Self { key, nonce: 0 }
    }

    #[inline]
    pub fn has_key(&self) -> bool {
        self.key.is_some()
    }

    #[inline]
    pub fn current_nonce(&self) -> u64 {
        self.nonce
    }

    pub fn initialize_key(&mut self, new_key: Option<[u8; 32]>) {
        if let Some(ref mut old) = self.key {
            old.zeroize();
        }
        self.key = new_key;
        self.nonce = 0;
    }

    pub fn encrypt_with_ad(&mut self, ad: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        let Some(key) = self.key else {
            return Ok(plaintext.to_vec());
        };
        if self.nonce == u64::MAX {
            return Err(NoiseError::NonceExhausted);
        }
        let n = self.nonce;
        let cipher = ChaCha20Poly1305::new((&key).into());
        let nonce = Self::make_nonce(n);
        let out = cipher
            .encrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: plaintext,
                    aad: ad,
                },
            )
            .map_err(|_| NoiseError::DecryptionFailed)?;
        self.nonce += 1;
        Ok(out)
    }

    /// Decrypts with AD. Does NOT increment `nonce` on authentication failure.
    pub fn decrypt_with_ad(&mut self, ad: &[u8], ciphertext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        let Some(key) = self.key else {
            return Ok(ciphertext.to_vec());
        };
        if self.nonce == u64::MAX {
            return Err(NoiseError::NonceExhausted);
        }
        if ciphertext.len() < NOISE_TAG_LEN {
            return Err(NoiseError::DecryptionFailed);
        }
        let cipher = ChaCha20Poly1305::new((&key).into());
        let nonce = Self::make_nonce(self.nonce);
        let pt = cipher
            .decrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: ciphertext,
                    aad: ad,
                },
            )
            .map_err(|_| NoiseError::DecryptionFailed)?;
        self.nonce += 1;
        Ok(pt)
    }

    /// `Rekey()` per Noise spec §4.2: `ENCRYPT(k, 2^64 - 1, zerolen, zeros32)[0..32]`.
    pub fn rekey(&mut self) -> Result<(), NoiseError> {
        let Some(key) = self.key else {
            return Err(NoiseError::NoCipherKey);
        };
        let cipher = ChaCha20Poly1305::new((&key).into());
        let nonce = Self::make_nonce(u64::MAX);
        let zeros = [0u8; 32];
        let sealed = cipher
            .encrypt(
                Nonce::from_slice(&nonce),
                Payload {
                    msg: &zeros,
                    aad: b"",
                },
            )
            .map_err(|_| NoiseError::DecryptionFailed)?;
        let mut next_key = [0u8; 32];
        next_key.copy_from_slice(&sealed[..32]);
        self.key = Some(next_key);
        Ok(())
    }

    #[inline]
    fn make_nonce(n: u64) -> [u8; 12] {
        let mut out = [0u8; 12];
        out[4..12].copy_from_slice(&n.to_le_bytes());
        out
    }
}

/// Noise Protocol Framework `SymmetricState`.
pub struct NoiseSymmetricState {
    pub cipher_state: NoiseCipherState,
    pub chaining_key: [u8; 32],
    pub handshake_hash: [u8; 32],
}

impl Drop for NoiseSymmetricState {
    fn drop(&mut self) {
        self.chaining_key.zeroize();
    }
}

impl NoiseSymmetricState {
    pub fn new(protocol_name: &str) -> Self {
        let name_bytes = protocol_name.as_bytes();
        let mut initial_h = [0u8; 32];
        if name_bytes.len() <= 32 {
            initial_h[..name_bytes.len()].copy_from_slice(name_bytes);
        } else {
            let digest = Sha256::digest(name_bytes);
            initial_h.copy_from_slice(&digest);
        }
        Self {
            cipher_state: NoiseCipherState::new(None),
            chaining_key: initial_h,
            handshake_hash: initial_h,
        }
    }

    pub fn mix_key(&mut self, ikm: &[u8]) {
        let (ck, temp_k) = Self::hkdf2(&self.chaining_key, ikm);
        self.chaining_key = ck;
        self.cipher_state.initialize_key(Some(temp_k));
    }

    pub fn mix_hash(&mut self, data: &[u8]) {
        let mut hasher = Sha256::new();
        hasher.update(self.handshake_hash);
        hasher.update(data);
        let digest = hasher.finalize();
        self.handshake_hash.copy_from_slice(&digest);
    }

    pub fn mix_key_and_hash(&mut self, ikm: &[u8]) {
        let (ck, temp_h, temp_k) = Self::hkdf3(&self.chaining_key, ikm);
        self.chaining_key = ck;
        self.mix_hash(&temp_h);
        self.cipher_state.initialize_key(Some(temp_k));
    }

    pub fn encrypt_and_hash(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        let ct = self
            .cipher_state
            .encrypt_with_ad(&self.handshake_hash, plaintext)?;
        self.mix_hash(&ct);
        Ok(ct)
    }

    pub fn decrypt_and_hash(&mut self, ciphertext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        let pt = self
            .cipher_state
            .decrypt_with_ad(&self.handshake_hash, ciphertext)?;
        self.mix_hash(ciphertext);
        Ok(pt)
    }

    pub fn split(&self) -> (NoiseCipherState, NoiseCipherState) {
        let (k1, k2) = Self::hkdf2(&self.chaining_key, b"");
        (
            NoiseCipherState::new(Some(k1)),
            NoiseCipherState::new(Some(k2)),
        )
    }

    fn hmac_sha256(key: &[u8; 32], data: &[u8]) -> [u8; 32] {
        let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(key).expect("HMAC accepts any key");
        mac.update(data);
        let mut out = [0u8; 32];
        out.copy_from_slice(&mac.finalize().into_bytes());
        out
    }

    fn hkdf2(ck: &[u8; 32], ikm: &[u8]) -> ([u8; 32], [u8; 32]) {
        let temp_key = Self::hmac_sha256(ck, ikm);
        let out1 = Self::hmac_sha256(&temp_key, &[0x01]);
        let mut in2 = [0u8; 33];
        in2[..32].copy_from_slice(&out1);
        in2[32] = 0x02;
        let out2 = Self::hmac_sha256(&temp_key, &in2);
        (out1, out2)
    }

    fn hkdf3(ck: &[u8; 32], ikm: &[u8]) -> ([u8; 32], [u8; 32], [u8; 32]) {
        let temp_key = Self::hmac_sha256(ck, ikm);
        let out1 = Self::hmac_sha256(&temp_key, &[0x01]);
        let mut in2 = [0u8; 33];
        in2[..32].copy_from_slice(&out1);
        in2[32] = 0x02;
        let out2 = Self::hmac_sha256(&temp_key, &in2);
        let mut in3 = [0u8; 33];
        in3[..32].copy_from_slice(&out2);
        in3[32] = 0x03;
        let out3 = Self::hmac_sha256(&temp_key, &in3);
        (out1, out2, out3)
    }
}

/// Completed Noise transport session (`CNL3`).
pub struct NoiseTransportSession {
    pub pattern: NoisePattern,
    pub is_initiator: bool,
    pub handshake_hash: [u8; 32],
    pub remote_static_public_key: Option<[u8; 32]>,
    send_cipher: NoiseCipherState,
    recv_cipher: NoiseCipherState,
}

impl NoiseTransportSession {
    pub fn encrypt_message(&mut self, plaintext: &[u8], ad: &[u8]) -> Result<Vec<u8>, NoiseError> {
        self.send_cipher.encrypt_with_ad(ad, plaintext)
    }

    pub fn decrypt_message(&mut self, ciphertext: &[u8], ad: &[u8]) -> Result<Vec<u8>, NoiseError> {
        self.recv_cipher.decrypt_with_ad(ad, ciphertext)
    }

    pub fn seal_framed_record(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        if plaintext.is_empty() || plaintext.len() > MAX_FRAME_SIZE {
            return Err(NoiseError::MessageTooLarge(plaintext.len()));
        }
        let body = self.encrypt_message(plaintext, b"")?;
        let mut frame = Vec::with_capacity(4 + body.len());
        frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
        frame.extend_from_slice(&body);
        Ok(frame)
    }

    pub fn open_record_body(&mut self, body: &[u8]) -> Result<Vec<u8>, NoiseError> {
        if body.len() <= NOISE_TAG_LEN || body.len() > MAX_CIPHERTEXT_FRAME_SIZE {
            return Err(NoiseError::MessageTooLarge(body.len()));
        }
        self.decrypt_message(body, b"")
    }

    pub fn rekey_send(&mut self) -> Result<(), NoiseError> {
        self.send_cipher.rekey()
    }

    pub fn rekey_recv(&mut self) -> Result<(), NoiseError> {
        self.recv_cipher.rekey()
    }
}

/// Noise Protocol Framework `HandshakeState` for `Noise_NNpsk0` and `Noise_XXpsk3` (`CNL3`).
pub struct NoiseHandshakeState {
    pub pattern: NoisePattern,
    pub is_initiator: bool,
    symmetric: NoiseSymmetricState,
    local_static: Option<StaticSecret>,
    local_ephemeral: Option<StaticSecret>,
    preset_ephemeral: Option<StaticSecret>,
    remote_static: Option<PublicKey>,
    remote_ephemeral: Option<PublicKey>,
    psk: [u8; 32],
    message_index: usize,
    message_patterns: &'static [&'static [NoiseToken]],
}

impl Drop for NoiseHandshakeState {
    fn drop(&mut self) {
        self.psk.zeroize();
    }
}

impl NoiseHandshakeState {
    pub fn generate_keypair() -> (StaticSecret, PublicKey) {
        let mut bytes = [0u8; 32];
        getrandom::getrandom(&mut bytes).expect("OS CSPRNG failure");
        let secret = StaticSecret::from(bytes);
        bytes.zeroize();
        let public = PublicKey::from(&secret);
        (secret, public)
    }

    pub fn new(
        pattern: NoisePattern,
        initiator: bool,
        psk: &[u8],
        local_static: Option<StaticSecret>,
        prologue: &[u8],
        ephemeral_key: Option<StaticSecret>,
    ) -> Result<Self, NoiseError> {
        if psk.len() != NOISE_PSK_LEN {
            return Err(NoiseError::InvalidPskLength);
        }
        if pattern == NoisePattern::Xxpsk3 && local_static.is_none() {
            return Err(NoiseError::MissingStaticKey);
        }
        let mut psk_arr = [0u8; 32];
        psk_arr.copy_from_slice(psk);

        let mut symmetric = NoiseSymmetricState::new(pattern.protocol_name());
        symmetric.mix_hash(prologue);

        Ok(Self {
            pattern,
            is_initiator: initiator,
            symmetric,
            local_static,
            local_ephemeral: None,
            preset_ephemeral: ephemeral_key,
            remote_static: None,
            remote_ephemeral: None,
            psk: psk_arr,
            message_index: 0,
            message_patterns: pattern.message_patterns(),
        })
    }

    #[inline]
    pub fn is_complete(&self) -> bool {
        self.message_index >= self.message_patterns.len()
    }

    #[inline]
    pub fn is_my_turn_to_write(&self) -> bool {
        if self.is_complete() {
            return false;
        }
        let initiator_turn = self.message_index % 2 == 0;
        self.is_initiator == initiator_turn
    }

    pub fn write_message(
        &mut self,
        payload: &[u8],
    ) -> Result<(Vec<u8>, Option<NoiseTransportSession>), NoiseError> {
        if self.is_complete() {
            return Err(NoiseError::HandshakeAlreadyComplete);
        }
        if !self.is_my_turn_to_write() {
            return Err(NoiseError::InvalidRoleTurn);
        }

        let mut message = Vec::new();
        let tokens = self.message_patterns[self.message_index];

        for &token in tokens {
            match token {
                NoiseToken::E => {
                    let ephemeral = match self.preset_ephemeral.take() {
                        Some(preset) => preset,
                        None => Self::generate_keypair().0,
                    };
                    let pub_bytes = PublicKey::from(&ephemeral).to_bytes();
                    self.local_ephemeral = Some(ephemeral);
                    message.extend_from_slice(&pub_bytes);
                    self.symmetric.mix_hash(&pub_bytes);
                    // Noise spec §9.2: in PSK handshakes, every `e` token also calls MixKey(e.public_key).
                    self.symmetric.mix_key(&pub_bytes);
                }
                NoiseToken::S => {
                    let local_s = self
                        .local_static
                        .as_ref()
                        .ok_or(NoiseError::MissingStaticKey)?;
                    let pub_bytes = PublicKey::from(local_s).to_bytes();
                    let enc = self.symmetric.encrypt_and_hash(&pub_bytes)?;
                    message.extend_from_slice(&enc);
                }
                NoiseToken::Ee => {
                    let e = self
                        .local_ephemeral
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let re = self
                        .remote_ephemeral
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let shared = Self::dh(e, re)?;
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Es => {
                    let shared = if self.is_initiator {
                        let e = self
                            .local_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let rs = self
                            .remote_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(e, rs)?
                    } else {
                        let s = self
                            .local_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let re = self
                            .remote_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(s, re)?
                    };
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Se => {
                    let shared = if self.is_initiator {
                        let s = self
                            .local_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let re = self
                            .remote_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(s, re)?
                    } else {
                        let e = self
                            .local_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let rs = self
                            .remote_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(e, rs)?
                    };
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Ss => {
                    let s = self
                        .local_static
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let rs = self
                        .remote_static
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let shared = Self::dh(s, rs)?;
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Psk => {
                    self.symmetric.mix_key_and_hash(&self.psk);
                }
            }
        }

        let enc_payload = self.symmetric.encrypt_and_hash(payload)?;
        message.extend_from_slice(&enc_payload);
        self.message_index += 1;

        let session = if self.is_complete() {
            Some(self.make_transport_session())
        } else {
            None
        };
        Ok((message, session))
    }

    pub fn read_message(
        &mut self,
        message: &[u8],
    ) -> Result<(Vec<u8>, Option<NoiseTransportSession>), NoiseError> {
        if self.is_complete() {
            return Err(NoiseError::HandshakeAlreadyComplete);
        }
        if self.is_my_turn_to_write() {
            return Err(NoiseError::InvalidRoleTurn);
        }

        let mut cursor = 0usize;
        let tokens = self.message_patterns[self.message_index];

        for &token in tokens {
            match token {
                NoiseToken::E => {
                    if message.len() - cursor < NOISE_DH_LEN {
                        return Err(NoiseError::MessageTooShort);
                    }
                    let mut pub_bytes = [0u8; 32];
                    pub_bytes.copy_from_slice(&message[cursor..cursor + NOISE_DH_LEN]);
                    cursor += NOISE_DH_LEN;
                    self.remote_ephemeral = Some(PublicKey::from(pub_bytes));
                    self.symmetric.mix_hash(&pub_bytes);
                    // Noise spec §9.2: in PSK handshakes, every `e` token also calls MixKey(e.public_key).
                    self.symmetric.mix_key(&pub_bytes);
                }
                NoiseToken::S => {
                    let chunk_len = NOISE_DH_LEN
                        + if self.symmetric.cipher_state.has_key() {
                            NOISE_TAG_LEN
                        } else {
                            0
                        };
                    if message.len() - cursor < chunk_len {
                        return Err(NoiseError::MessageTooShort);
                    }
                    let enc_static = &message[cursor..cursor + chunk_len];
                    cursor += chunk_len;
                    let static_bytes = self.symmetric.decrypt_and_hash(enc_static)?;
                    if static_bytes.len() != NOISE_DH_LEN {
                        return Err(NoiseError::InvalidPublicKey);
                    }
                    let mut arr = [0u8; 32];
                    arr.copy_from_slice(&static_bytes);
                    self.remote_static = Some(PublicKey::from(arr));
                }
                NoiseToken::Ee => {
                    let e = self
                        .local_ephemeral
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let re = self
                        .remote_ephemeral
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let shared = Self::dh(e, re)?;
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Es => {
                    let shared = if self.is_initiator {
                        let e = self
                            .local_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let rs = self
                            .remote_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(e, rs)?
                    } else {
                        let s = self
                            .local_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let re = self
                            .remote_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(s, re)?
                    };
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Se => {
                    let shared = if self.is_initiator {
                        let s = self
                            .local_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let re = self
                            .remote_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(s, re)?
                    } else {
                        let e = self
                            .local_ephemeral
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        let rs = self
                            .remote_static
                            .as_ref()
                            .ok_or(NoiseError::InvalidRoleTurn)?;
                        Self::dh(e, rs)?
                    };
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Ss => {
                    let s = self
                        .local_static
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let rs = self
                        .remote_static
                        .as_ref()
                        .ok_or(NoiseError::InvalidRoleTurn)?;
                    let shared = Self::dh(s, rs)?;
                    self.symmetric.mix_key(&shared);
                }
                NoiseToken::Psk => {
                    self.symmetric.mix_key_and_hash(&self.psk);
                }
            }
        }

        let remaining = &message[cursor..];
        let payload = self.symmetric.decrypt_and_hash(remaining)?;
        self.message_index += 1;

        let session = if self.is_complete() {
            Some(self.make_transport_session())
        } else {
            None
        };
        Ok((payload, session))
    }

    fn dh(secret: &StaticSecret, public: &PublicKey) -> Result<[u8; 32], NoiseError> {
        let shared = secret.diffie_hellman(public);
        if !shared.was_contributory() {
            return Err(NoiseError::InvalidPublicKey);
        }
        Ok(shared.to_bytes())
    }

    fn make_transport_session(&self) -> NoiseTransportSession {
        let (c1, c2) = self.symmetric.split();
        let (send_cipher, recv_cipher) = if self.is_initiator {
            (c1, c2)
        } else {
            (c2, c1)
        };
        NoiseTransportSession {
            pattern: self.pattern,
            is_initiator: self.is_initiator,
            handshake_hash: self.symmetric.handshake_hash,
            remote_static_public_key: self.remote_static.map(|pk| pk.to_bytes()),
            send_cipher,
            recv_cipher,
        }
    }
}
