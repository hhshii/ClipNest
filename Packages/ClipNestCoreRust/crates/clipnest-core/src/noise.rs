use chacha20poly1305::{aead::{Aead, KeyInit, Payload}, ChaCha20Poly1305, Nonce};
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
    InvalidPskLength, MissingStaticKey, InvalidPublicKey, InvalidRoleTurn,
    HandshakeAlreadyComplete, MessageTooShort, MessageTooLarge(usize),
    DecryptionFailed, NonceExhausted, NoCipherKey,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoisePattern { Nnpsk0, Xxpsk3 }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum NoiseToken { E, S, Ee, Es, Se, #[allow(dead_code)] Ss, Psk }

impl NoisePattern {
    pub const fn protocol_name(self) -> &'static str {
        match self {
            Self::Nnpsk0 => "Noise_NNpsk0_25519_ChaChaPoly_SHA256",
            Self::Xxpsk3 => "Noise_XXpsk3_25519_ChaChaPoly_SHA256",
        }
    }
    fn message_patterns(self) -> &'static [&'static [NoiseToken]] {
        use NoiseToken::*;
        match self {
            Self::Nnpsk0 => &[&[Psk, E], &[E, Ee]],
            Self::Xxpsk3 => &[&[E], &[E, Ee, S, Es], &[S, Se, Psk]],
        }
    }
}

/// Noise `CipherState` over ChaCha20-Poly1305 with strictly monotonic 64-bit nonces.
pub struct NoiseCipherState {
    key: Option<[u8; 32]>,
    nonce: u64,
}

impl Drop for NoiseCipherState {
    fn drop(&mut self) { if let Some(ref mut k) = self.key { k.zeroize(); } }
}

impl NoiseCipherState {
    pub fn new(key: Option<[u8; 32]>) -> Self { Self { key, nonce: 0 } }
    #[inline] pub fn has_key(&self) -> bool { self.key.is_some() }
    #[inline] pub fn current_nonce(&self) -> u64 { self.nonce }
    pub fn initialize_key(&mut self, new_key: Option<[u8; 32]>) {
        if let Some(ref mut old) = self.key { old.zeroize(); }
        self.key = new_key;
        self.nonce = 0;
    }

    #[inline]
    fn make_nonce(n: u64) -> [u8; 12] {
        let mut out = [0u8; 12];
        out[4..12].copy_from_slice(&n.to_le_bytes());
        out
    }

    fn aead_step(&mut self, ad: &[u8], data: &[u8], encrypt: bool) -> Result<Vec<u8>, NoiseError> {
        let Some(ref key) = self.key else { return Ok(data.to_vec()); };
        if self.nonce == u64::MAX { return Err(NoiseError::NonceExhausted); }
        if !encrypt && data.len() < NOISE_TAG_LEN { return Err(NoiseError::DecryptionFailed); }
        let cipher = ChaCha20Poly1305::new(key.into());
        let nonce = Self::make_nonce(self.nonce);
        let payload = Payload { msg: data, aad: ad };
        let res = if encrypt { cipher.encrypt(Nonce::from_slice(&nonce), payload) } else { cipher.decrypt(Nonce::from_slice(&nonce), payload) };
        let out = res.map_err(|_| NoiseError::DecryptionFailed)?;
        self.nonce += 1;
        Ok(out)
    }

    pub fn encrypt_with_ad(&mut self, ad: &[u8], plaintext: &[u8]) -> Result<Vec<u8>, NoiseError> { self.aead_step(ad, plaintext, true) }
    pub fn decrypt_with_ad(&mut self, ad: &[u8], ciphertext: &[u8]) -> Result<Vec<u8>, NoiseError> { self.aead_step(ad, ciphertext, false) }

    /// `Rekey()` per Noise §4.2: `ENCRYPT(k, 2^64 - 1, "", 0^32)[0..32]` (preserves `nonce`).
    pub fn rekey(&mut self) -> Result<(), NoiseError> {
        let Some(ref mut key) = self.key else { return Err(NoiseError::NoCipherKey); };
        let nonce = Self::make_nonce(u64::MAX);
        let mut sealed = ChaCha20Poly1305::new((&*key).into())
            .encrypt(Nonce::from_slice(&nonce), Payload { msg: &[0u8; 32], aad: b"" })
            .map_err(|_| NoiseError::DecryptionFailed)?;
        key.copy_from_slice(&sealed[..32]);
        sealed.zeroize();
        Ok(())
    }
}

/// Noise `SymmetricState`.
pub struct NoiseSymmetricState {
    pub cipher_state: NoiseCipherState,
    pub chaining_key: [u8; 32],
    pub handshake_hash: [u8; 32],
}

impl Drop for NoiseSymmetricState {
    fn drop(&mut self) { self.chaining_key.zeroize(); }
}

impl NoiseSymmetricState {
    pub fn new(protocol_name: &str) -> Self {
        let name = protocol_name.as_bytes();
        let mut h = [0u8; 32];
        if name.len() <= 32 { h[..name.len()].copy_from_slice(name); }
        else { h.copy_from_slice(&Sha256::digest(name)); }
        Self { cipher_state: NoiseCipherState::new(None), chaining_key: h, handshake_hash: h }
    }

    pub fn mix_key(&mut self, ikm: &[u8]) {
        let [ck, temp_k] = Self::hkdf(&self.chaining_key, ikm);
        self.chaining_key = ck;
        self.cipher_state.initialize_key(Some(temp_k));
    }

    pub fn mix_hash(&mut self, data: &[u8]) {
        let mut hasher = Sha256::new();
        hasher.update(self.handshake_hash);
        hasher.update(data);
        self.handshake_hash.copy_from_slice(&hasher.finalize());
    }

    pub fn mix_key_and_hash(&mut self, ikm: &[u8]) {
        let [ck, mut temp_h, temp_k] = Self::hkdf(&self.chaining_key, ikm);
        self.chaining_key = ck;
        self.mix_hash(&temp_h);
        temp_h.zeroize();
        self.cipher_state.initialize_key(Some(temp_k));
    }

    pub fn encrypt_and_hash(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        let ct = self.cipher_state.encrypt_with_ad(&self.handshake_hash, plaintext)?;
        self.mix_hash(&ct);
        Ok(ct)
    }

    pub fn decrypt_and_hash(&mut self, ciphertext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        let pt = self.cipher_state.decrypt_with_ad(&self.handshake_hash, ciphertext)?;
        self.mix_hash(ciphertext);
        Ok(pt)
    }

    pub fn split(&self) -> (NoiseCipherState, NoiseCipherState) {
        let [k1, k2] = Self::hkdf(&self.chaining_key, b"");
        (NoiseCipherState::new(Some(k1)), NoiseCipherState::new(Some(k2)))
    }

    fn hmac_sha256(key: &[u8; 32], parts: &[&[u8]]) -> [u8; 32] {
        let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(key).expect("HMAC accepts any key");
        for part in parts { mac.update(part); }
        mac.finalize().into_bytes().into()
    }

    fn hkdf<const N: usize>(ck: &[u8; 32], ikm: &[u8]) -> [[u8; 32]; N] {
        let mut prk = Self::hmac_sha256(ck, &[ikm]);
        let mut out = [[0u8; 32]; N];
        for i in 0..N {
            let prev: &[u8] = if i == 0 { &[] } else { &out[i - 1] };
            out[i] = Self::hmac_sha256(&prk, &[prev, &[(i + 1) as u8]]);
        }
        prk.zeroize();
        out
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
    pub fn encrypt_message(&mut self, pt: &[u8], ad: &[u8]) -> Result<Vec<u8>, NoiseError> { self.send_cipher.encrypt_with_ad(ad, pt) }
    pub fn decrypt_message(&mut self, ct: &[u8], ad: &[u8]) -> Result<Vec<u8>, NoiseError> { self.recv_cipher.decrypt_with_ad(ad, ct) }
    pub fn rekey_send(&mut self) -> Result<(), NoiseError> { self.send_cipher.rekey() }
    pub fn rekey_recv(&mut self) -> Result<(), NoiseError> { self.recv_cipher.rekey() }

    pub fn seal_framed_record(&mut self, plaintext: &[u8]) -> Result<Vec<u8>, NoiseError> {
        if plaintext.is_empty() || plaintext.len() > MAX_FRAME_SIZE { return Err(NoiseError::MessageTooLarge(plaintext.len())); }
        let body = self.encrypt_message(plaintext, b"")?;
        let mut frame = Vec::with_capacity(4 + body.len());
        frame.extend_from_slice(&(body.len() as u32).to_be_bytes());
        frame.extend_from_slice(&body);
        Ok(frame)
    }

    pub fn open_record_body(&mut self, body: &[u8]) -> Result<Vec<u8>, NoiseError> {
        if body.len() <= NOISE_TAG_LEN || body.len() > MAX_CIPHERTEXT_FRAME_SIZE { return Err(NoiseError::MessageTooLarge(body.len())); }
        self.decrypt_message(body, b"")
    }
}

/// Noise `HandshakeState` for `Noise_NNpsk0` and `Noise_XXpsk3` (`CNL3`).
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
    fn drop(&mut self) { self.psk.zeroize(); }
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
        pattern: NoisePattern, initiator: bool, psk: &[u8],
        local_static: Option<StaticSecret>, prologue: &[u8], ephemeral_key: Option<StaticSecret>,
    ) -> Result<Self, NoiseError> {
        let psk: [u8; 32] = psk.try_into().map_err(|_| NoiseError::InvalidPskLength)?;
        if pattern == NoisePattern::Xxpsk3 && local_static.is_none() { return Err(NoiseError::MissingStaticKey); }
        let mut symmetric = NoiseSymmetricState::new(pattern.protocol_name());
        symmetric.mix_hash(prologue);
        Ok(Self {
            pattern, is_initiator: initiator, symmetric, local_static,
            local_ephemeral: None, preset_ephemeral: ephemeral_key,
            remote_static: None, remote_ephemeral: None, psk,
            message_index: 0, message_patterns: pattern.message_patterns(),
        })
    }

    #[inline] pub fn is_complete(&self) -> bool { self.message_index >= self.message_patterns.len() }
    #[inline] pub fn is_my_turn_to_write(&self) -> bool { !self.is_complete() && (self.is_initiator == (self.message_index % 2 == 0)) }

    fn check_turn(&self, want_write: bool) -> Result<(), NoiseError> {
        if self.is_complete() { Err(NoiseError::HandshakeAlreadyComplete) }
        else if self.is_my_turn_to_write() != want_write { Err(NoiseError::InvalidRoleTurn) }
        else { Ok(()) }
    }

    fn mix_ephemeral(&mut self, pub_bytes: &[u8; 32]) {
        self.symmetric.mix_hash(pub_bytes);
        self.symmetric.mix_key(pub_bytes); // Noise §9.2 PSK rule
    }

    fn apply_dh_or_psk(&mut self, token: NoiseToken) -> Result<(), NoiseError> {
        if token == NoiseToken::Psk { self.symmetric.mix_key_and_hash(&self.psk); return Ok(()); }
        let (sec, pubk) = match (token, self.is_initiator) {
            (NoiseToken::Ee, _) => (&self.local_ephemeral, &self.remote_ephemeral),
            (NoiseToken::Es, true) | (NoiseToken::Se, false) => (&self.local_ephemeral, &self.remote_static),
            (NoiseToken::Se, true) | (NoiseToken::Es, false) => (&self.local_static, &self.remote_ephemeral),
            (NoiseToken::Ss, _) => (&self.local_static, &self.remote_static),
            _ => unreachable!(),
        };
        let shared = sec.as_ref().ok_or(NoiseError::InvalidRoleTurn)?
            .diffie_hellman(pubk.as_ref().ok_or(NoiseError::InvalidRoleTurn)?);
        if !shared.was_contributory() { return Err(NoiseError::InvalidPublicKey); }
        let mut bytes = shared.to_bytes();
        self.symmetric.mix_key(&bytes);
        bytes.zeroize();
        Ok(())
    }

    fn finish_step(&mut self, out: Vec<u8>) -> (Vec<u8>, Option<NoiseTransportSession>) {
        self.message_index += 1;
        let session = self.is_complete().then(|| {
            let (c1, c2) = self.symmetric.split();
            let (send_cipher, recv_cipher) = if self.is_initiator { (c1, c2) } else { (c2, c1) };
            NoiseTransportSession {
                pattern: self.pattern, is_initiator: self.is_initiator,
                handshake_hash: self.symmetric.handshake_hash,
                remote_static_public_key: self.remote_static.map(|pk| pk.to_bytes()),
                send_cipher, recv_cipher,
            }
        });
        (out, session)
    }

    pub fn write_message(&mut self, payload: &[u8]) -> Result<(Vec<u8>, Option<NoiseTransportSession>), NoiseError> {
        self.check_turn(true)?;
        let mut msg = Vec::with_capacity(payload.len() + 128);
        for &token in self.message_patterns[self.message_index] {
            match token {
                NoiseToken::E => {
                    let eph = self.preset_ephemeral.take().unwrap_or_else(|| Self::generate_keypair().0);
                    let pub_bytes = PublicKey::from(&eph).to_bytes();
                    self.local_ephemeral = Some(eph);
                    msg.extend_from_slice(&pub_bytes);
                    self.mix_ephemeral(&pub_bytes);
                }
                NoiseToken::S => {
                    let s = self.local_static.as_ref().ok_or(NoiseError::MissingStaticKey)?;
                    msg.extend_from_slice(&self.symmetric.encrypt_and_hash(&PublicKey::from(s).to_bytes())?);
                }
                _ => self.apply_dh_or_psk(token)?,
            }
        }
        msg.extend_from_slice(&self.symmetric.encrypt_and_hash(payload)?);
        Ok(self.finish_step(msg))
    }

    pub fn read_message(&mut self, message: &[u8]) -> Result<(Vec<u8>, Option<NoiseTransportSession>), NoiseError> {
        self.check_turn(false)?;
        let mut rest = message;
        for &token in self.message_patterns[self.message_index] {
            match token {
                NoiseToken::E => {
                    let (raw, tail) = rest.split_at_checked(NOISE_DH_LEN).ok_or(NoiseError::MessageTooShort)?;
                    rest = tail;
                    let pub_bytes: [u8; 32] = raw.try_into().unwrap();
                    self.remote_ephemeral = Some(PublicKey::from(pub_bytes));
                    self.mix_ephemeral(&pub_bytes);
                }
                NoiseToken::S => {
                    let len = NOISE_DH_LEN + usize::from(self.symmetric.cipher_state.has_key()) * NOISE_TAG_LEN;
                    let (enc, tail) = rest.split_at_checked(len).ok_or(NoiseError::MessageTooShort)?;
                    rest = tail;
                    let arr: [u8; 32] = self.symmetric.decrypt_and_hash(enc)?.try_into().map_err(|_| NoiseError::InvalidPublicKey)?;
                    self.remote_static = Some(PublicKey::from(arr));
                }
                _ => self.apply_dh_or_psk(token)?,
            }
        }
        let payload = self.symmetric.decrypt_and_hash(rest)?;
        Ok(self.finish_step(payload))
    }
}
