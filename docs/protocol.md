# ClipNest Cross-Platform Wire & E2EE Protocol Specification

Version: `1`  
Reference Implementation: `Packages/ClipNestCore` (Swift 6)  
Cross-Platform Implementations: `Packages/ClipNestCoreGo` (Go), `Apps/ClipNestAndroid` (Kotlin), `Apps/ClipNestHarmony` (ArkTS/TypeScript)  
Test Vectors: [`docs/test-vectors.json`](./test-vectors.json) (verified by `ProtocolVectorTests.swift`)

---

## 1. Cryptographic Primitives & Key Hierarchy

Every ClipNest device group (room) shares a single 256-bit (32-byte) **Master Key** (`masterKey`). The Master Key is either randomly generated (and exported/imported as standard Base64 or via Apple iCloud Keychain) or deterministically derived from a user passphrase.

### 1.1 Passphrase Derivation (PBKDF2-HMAC-SHA256)

When deriving a Master Key from a user-supplied passphrase:

| Parameter | Value |
| :--- | :--- |
| Input normalization | Trim leading/trailing Unicode whitespace & newlines (`UTF-8` encoded) |
| Minimum passphrase length | `8` characters (enforced by `applyPassphrase`) |
| Algorithm | `PBKDF2-HMAC-SHA256` |
| Salt | `"clipnest.passphrase.pbkdf2.salt.v2"` (UTF-8, 34 bytes) |
| Iterations | `600,000` |
| Derived key length | `32` bytes (256 bits) |

Manual sync key sharing uses the clipboard format:
```text
clipnest-key:<standard-base64(32-byte masterKey)>
```
Clients MUST NOT store or sync clipboard items whose trimmed text starts with `clipnest-key:`, `clipnest-pair://`, or `clipnest-kdf2:` (case-insensitive).

### 1.1.1 Salted Passphrase Derivation v2 (Argon2id, RFC 9106)

For newly created passphrase-based rooms, ClipNest defines **KDF v2** using **Argon2id** (RFC 9106, version `0x13`) with a unique per-room 16-byte CSPRNG salt, while keeping v1 PBKDF2-HMAC-SHA256 intact for existing rooms:

| Parameter | Value |
| :--- | :--- |
| Input normalization | Trim leading/trailing Unicode whitespace & newlines (`UTF-8` encoded) |
| Minimum passphrase length | `8` characters (enforced by `applyPassphraseV2`) |
| Algorithm | `Argon2id` (RFC 9106, `v = 0x13`, `y = 2`) |
| Memory cost (`m`) | `65,536 KiB` (64 MiB) |
| Iterations (`t`) | `3` |
| Parallelism (`p`) | `1` |
| Salt | `16` cryptographically random bytes per room |
| Derived key length (`T`) | `32` bytes (256 bits) |

When sharing a KDF v2 passphrase room across devices, the 16-byte salt is encoded as a compact token:
```text
clipnest-kdf2:<unpadded-base64url(16-byte salt)>
```
Clients MUST exclude `clipnest-kdf2:` strings from clipboard history and sync (`isExcludedSecretText`).

### 1.1.2 High-Entropy QR Pairing URI v2 (`clipnest-pair://v2`)

To pair devices without low-entropy passphrases or iCloud Keychain, ClipNest defines a high-entropy QR pairing URI carrying a 256-bit random Master Key and optional room metadata:

```text
clipnest-pair://v2?k=<base64url-masterKey>[&r=<percent-encoded-relayURL>][&n=<percent-encoded-deviceName>]
```

- **`k`** (required): Exact 32-byte Master Key encoded with unpadded Base64url (RFC 4648 §5, 43 characters; `+`, `/`, and `=` MUST be rejected).
- **`r`** (optional): Percent-encoded Relay endpoint URL (max 512 chars), strictly validated against §3.1 (`RelayEndpoint.validate`).
- **`n`** (optional): Percent-encoded human-readable originating device name (1..128 chars, no ASCII control characters).
- **`t`** (optional on decode): Unix epoch timestamp in seconds (`issuedAt`).
- **Validation**: Decoders MUST reject URIs exceeding `2,048` UTF-8 bytes, unknown schemes/versions, userinfo/port/path/fragment components, duplicate or unknown query keys, non-32-byte keys, or unsafe Relay URLs.
- **Clipboard Exclusion**: Clients MUST treat `clipnest-pair://` (case-insensitive) as an excluded secret in `isExcludedSecretText(_:)` so pairing URIs are never persisted or synced.

### 1.2 Domain-Separated Key Derivation (HKDF-SHA256)

All subkeys and room credentials are derived from the 32-byte `masterKey` using RFC 5869 `HKDF-SHA256(IKM = masterKey, salt, info, L)`:

| Purpose | Output Name | Salt (UTF-8) | Info (UTF-8) | Length | Encoding |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `SyncEnvelope` AEAD key | `encKey` | `clipnest.e2ee.salt.v1` | `clipnest.aesgcm.v1` | 32 bytes | Raw bytes |
| Media blob AEAD key | `blobKey` | `clipnest.blob.salt.v1` | `clipnest.blob.aes256gcm` | 32 bytes | Raw bytes |
| Relay authentication header | `roomAuthToken` | `clipnest.room.auth.salt.v1` | `clipnest.room.auth` | 32 bytes | 64-char lowercase hex |
| mDNS/Bonjour discovery tag | `lanRoomTag` | `clipnest.lan.tag.salt.v1` | `clipnest.lan.tag` | 6 bytes | 12-char lowercase hex |
| LAN TLS 1.2 PSK secret | `lanPSK` | `clipnest.lan.tls-psk.salt.v1` | `clipnest.lan.tls-psk.v1` | 32 bytes | Raw bytes |

### 1.3 Self-Verifying `roomID` and `roomFingerprint`

- **`roomID`**: Compute `SHA-256` over the **UTF-8 bytes of the 64-character lowercase hex string** `roomAuthToken` (NOT the raw 32 bytes), take the first `24` bytes of the digest, and encode as 48 lowercase hex characters:
  ```text
  roomID = hex(SHA256(UTF8(roomAuthToken))[0..24])   // 48 lowercase hex chars
  ```
  The Relay server statelessly verifies room authorization on every request by checking `hex(SHA256(UTF8(lowercase(X-ClipNest-Room-Auth)))[0..24]) == lowercase(roomID)` in constant time.
- **`roomFingerprint`**: Human-readable 8-character uppercase prefix of `roomID`:
  ```text
  roomFingerprint = UPPERCASE(roomID[0..8])
  ```

### 1.4 Authenticated Encryption (AES-256-GCM Combined Format)

Both `SyncEnvelope` payloads and encrypted media blobs use **AES-256-GCM** in Apple CryptoKit's **combined representation**:

```text
+------------------+----------------------------+------------------+
|  Nonce (12 B)    |    Ciphertext (N bytes)    |   GCM Tag (16 B) |
+------------------+----------------------------+------------------+
```

- Total length is `12 + N + 16 = N + 28` bytes.
- Nonces MUST be freshly generated using a CSPRNG (96 bits / 12 bytes) per encryption operation.
- **Envelope encryption (`Seal` / `Open`)**:
  - Key: `encKey` (32 bytes)
  - Plaintext: UTF-8 JSON encoding of `ClipItem` (ISO-8601 dates)
  - AAD: none (empty byte slice)
- **Media blob encryption (`SealBlob` / `OpenBlob`)**:
  - Key: `blobKey` (32 bytes)
  - Plaintext: raw media binary bytes
  - AAD (optional when called standalone; REQUIRED on Relay uploads/downloads):
    ```text
    UTF8("clipnest.blob:" + lowercase(roomID) + ":" + lowercase(blobID))
    ```
    This cryptographically binds each encrypted blob to its exact `(roomID, blobID)` pair, preventing cross-room or cross-item blob substitution.

---

## 2. Data Models & JSON Wire Encoding

All timestamps use **RFC 3339 / ISO-8601 UTC format** (`YYYY-MM-DDTHH:MM:SSZ`, whole seconds on encode; decoders SHOULD accept fractional seconds as well). Binary fields (`Data` / `[]byte`) are encoded as **standard Base64** (RFC 4648 with `=` padding). UUIDs use standard hyphenated RFC 4122 strings (Swift encodes uppercase; decoders MUST match UUIDs case-insensitively).

### 2.1 `ClipItem`

| JSON Key | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `id` | `string` (UUID) | Yes | Globally unique item ID used for multi-channel idempotent deduplication |
| `kind` | `string` | Yes | One of `"text"`, `"url"`, `"image"`, `"video"`, `"color"`, `"file"` |
| `text` | `string` | Optional | Text, URL, color hex string, or caption |
| `payloadData` | `string` (Base64) | Optional | Inline binary payload (used over LAN or small Relay items ≤ 384 KiB) |
| `thumbnailData` | `string` (Base64) | Optional | Optional compact preview thumbnail bytes |
| `mediaFileName` | `string` | Optional | Logical display filename (e.g. `"photo.jpg"`) |
| `mediaMimeType` | `string` | Optional | MIME type (e.g. `"image/jpeg"`, `"video/mp4"`) |
| `mediaByteSize` | `integer` | Optional | Unencrypted media byte size |
| `remoteBlobID` | `string` | Optional | Lowercase UUID blob identifier on Relay (`/blob/:room/:blobID`) when media is offloaded |
| `localMediaFileName` | `string` | Optional | Local-only filename inside `Media/` directory. **MUST be stripped (`nil`/omitted) before sending and ignored on receipt** to prevent local path injection. |
| `contentHash` | `string` | Yes | 64-char lowercase hex SHA-256 digest (see §2.2) |
| `originDeviceID` | `string` | Yes | Originating device identifier (loop prevention) |
| `originDeviceName` | `string` | Yes | Human-readable originating device name |
| `isPinned` | `boolean` | Yes | Whether item is pinned |
| `tags` | `string[]` | Yes | Classification/user tags (e.g. `["url"]`, `["code"]`, `["image"]`). Always serialized as a JSON array (`[]` when empty). |
| `createdAt` | `string` (ISO-8601) | Yes | Creation timestamp |
| `updatedAt` | `string` (ISO-8601) | Yes | Last-modified timestamp (LWW conflict resolution) |
| `hlcTimestamp` | `string` | Optional | Hybrid logical clock for edits, including pin changes and deletion |
| `copyTimestamp` | `string` | Optional | Last copy gesture in `13-digit-milliseconds-4-digit-hex-counter-deviceID` order. The device suffix identifies the copier, while the original author stays on the row. Older items fall back to `createdAt` and `originDeviceID`. |
| `expiresAt` | `string` (ISO-8601) | Optional | Optional auto-expiry timestamp; items with `expiresAt <= now` MUST NOT be stored, synced, or displayed |

### 2.2 `ClipItem.computeHash`

```text
contentHash = hex(SHA256(UTF8(kind) || UTF8(text if present) || payloadData if present))
```

- Concatenation has no delimiters: feed `UTF8(kind)`, then if `text != nil` feed `UTF8(text)`, then if `payloadData != nil` feed raw `payloadData` bytes.
- When media is detached to disk or a remote blob, `contentHash` is computed over `(kind, text, rawMediaBytes)` and verified against downloaded bytes before persisting (`matchesMediaHash`).

### 2.3 `SyncEnvelope`

| JSON Key | Type | Required | Description |
| :--- | :--- | :--- | :--- |
| `version` | `integer` | Yes | Protocol version; currently `1`. Unknown versions MUST be rejected. |
| `messageID` | `string` (UUID) | Yes | Unique transmission envelope UUID |
| `roomID` | `string` | Yes | 48-char lowercase hex room identifier |
| `senderDeviceID` | `string` | Yes | Sending device identifier (`^[a-zA-Z0-9._-]{1,128}$`) |
| `sentAt` | `string` (ISO-8601) | Yes | Transmission timestamp |
| `isBackfill` | `boolean` | Optional | Marks a history response or metadata update |
| `lanOperation` | `string` | Optional | Authenticated LAN request, payload or receipt, described in §4.5 |
| `replyTo` | `string` (UUID) | Optional | The LAN request's `messageID` |
| `requestsOnly` | `boolean` | Optional | A short-lived caller requests replies on this connection and opts out of history broadcasts |
| `ciphertext` | `string` (Base64) | Yes | Base64 of AES-256-GCM combined box (`12B nonce \|\| ct \|\| 16B tag`) encrypting the UTF-8 JSON `ClipItem` |

---

## 3. Relay Transport Protocol

Relay endpoint: user-configured self-hosted Cloudflare Workers URL (e.g. `wss://your-relay.workers.dev`; no built-in Relay URL is embedded in distributed builds).  
Inline media offload threshold: **`384 KiB` (`393,216` bytes)** — binary media larger than 384 KiB is encrypted with `blobKey` + `blobAAD` and uploaded via `PUT /blob/:room/:blobID`, with `payloadData` omitted and `remoteBlobID` set in the `ClipItem`.

### 3.1 Endpoint & Redirect Security Rules

Clients MUST strictly validate configured Relay URLs before attaching `X-ClipNest-Room-Auth`:

- **Allowed schemes**:
  - `wss://` and `https://` for any non-empty host.
  - `ws://` and `http://` ONLY for loopback hosts: `localhost`, `::1`, `[::1]`, or strict dotted-quad IPv4 in `127.0.0.0/8` (e.g. `127.0.0.1`..`127.255.255.255`, no shorthand like `127.1`).
- **Forbidden**: embedded userinfo (`user@host`, `:pass@host`), empty hosts, non-loopback plaintext `http://`/`ws://`.
- **Redirect policy**: Clients MUST refuse HTTP redirects that change scheme security class (`https`/`wss` vs `http`/`ws`), host (case-insensitive), or effective port (default `443` for TLS, `80` for loopback plaintext), or introduce userinfo.

### 3.2 Authentication Header

All authenticated Relay endpoints require:
```http
X-ClipNest-Room-Auth: <64-char lowercase hex roomAuthToken>
```
Optional private/self-hosted deployment header: `X-ClipNest-App-Token`.

### 3.3 WebSocket Realtime Stream: `GET /ws`

- **URL**: `wss://<host>/ws?room=<roomID>&device=<deviceID>` (scheme normalized `https -> wss`, `http -> ws`)
- **Header**: `X-ClipNest-Room-Auth: <roomAuthToken>`
- **Sending**: Send UTF-8 JSON `SyncEnvelope` as a binary or text WebSocket message (Swift sends binary `.data`; Relay accepts both text and binary up to `1.5 MiB`).
- **Receiving**:
  - `{"type":"pong"}` → keepalive response (do NOT emit as an envelope).
  - `{"type":"error","code":...}` → control/error frame (ignored by envelope parser).
  - Valid JSON `SyncEnvelope` → decrypt & process.
  - On connect, Relay replays up to 20 hot-cached recent envelopes from the last 10 minutes (excluding `senderDeviceID == device`).
- **Keepalive**: Send text frame `{"type":"ping"}` every `25s`. Relay responds with `{"type":"pong"}` (using Cloudflare Durable Object Hibernation auto-response). If 2 consecutive pings go unanswered, close and reconnect.
- **Reconnect backoff**: Exponential backoff `min(initial * 2^min(attempt, 16), maxDelay)` with defaults `initial = 1s`, `maxDelay = 30s`; reset `attempt = 0` upon successful send, envelope receipt, or pong receipt.

### 3.4 HTTP Endpoints

Base URL scheme is normalized `wss -> https`, `ws -> http`, with path/query/fragment cleared.

1. **`POST /publish?room=<roomID>&device=<deviceID>`**
   - Headers: `Content-Type: application/json`, `X-ClipNest-Room-Auth: <roomAuthToken>`
   - Body: UTF-8 JSON `SyncEnvelope` (max `1.5 MiB`)
   - Response `200 OK`: `{"ok": true, "delivered": <int>}`
   - Used by short-lived clients/extensions or as fallback when WebSocket send fails.

2. **`GET /recent?room=<roomID>&device=<deviceID>`**
   - Headers: `X-ClipNest-Room-Auth: <roomAuthToken>`
   - Response `200 OK` (`Cache-Control: no-store`):
     ```json
     { "ok": true, "envelopes": [ { ...SyncEnvelope... } ] }
     ```
   - Excludes envelopes sent by `device`.

3. **`PUT /blob/<roomID>/<blobID>`**
   - `blobID` format: `^[a-f0-9-]{8,64}$` (typically lowercase `ClipItem.id`).
   - Headers: `Content-Type: application/octet-stream`, `X-ClipNest-Room-Auth: <roomAuthToken>`
   - Body: AES-256-GCM combined ciphertext encrypted with `blobKey` and AAD `clipnest.blob:<roomID>:<blobID>` (max `16 MiB` DO SQLite / `50 MiB` R2; 1 hour TTL).
   - Response `200 OK`: `{"ok": true, "blobID": "...", "generation": "...", "bytes": <int>, "expiresAt": <ms>}`

4. **`GET /blob/<roomID>/<blobID>`**
   - Headers: `X-ClipNest-Room-Auth: <roomAuthToken>`
   - Response `200 OK` (`Content-Type: application/octet-stream`, `Cache-Control: no-store`): raw AES-256-GCM combined ciphertext.

5. **`GET /health`**
   - Unauthenticated health/capability probe returning JSON `{ ok, service, hibernation, authMode, storageMode, maxPayloadBytes, maxBlobBytes }`.

---

## 4. LAN Direct Transport Protocol

### 4.1 mDNS / Bonjour Service Discovery

- **Service Type**: `_clipnest._tcp` (domain `local.`)
- **Instance Name**: `clipnest-<first 8 chars of deviceID>`
- **TXT Records**:
  - `r=<lanRoomTag>` (required; 12-char lowercase hex derived via HKDF; never leaks `roomID`).
  - `v=2` (advertised by cross-platform peers such as Android, Windows/Go, and HarmonyOS whose primary SRV port speaks `CNL2` directly).
  - `x=<v2Port>` (advertised by Apple peers whose primary SRV port speaks legacy TLS 1.2 PSK for backward compatibility while `<v2Port>` speaks `CNL2` for cross-platform peers).
  - `h=1` identifies a temporary return path advertised by a running shortcut if the first outbound connection is slow. The service name adds `-action-<nonce>`. The listener closes with the action.
- Peers MUST ignore their own instance name and only initiate connections to peers whose TXT key `r` (case-insensitive) equals their own `lanRoomTag`.

### 4.2 Cross-Platform Transport Security: `CNL2` (LAN v2)

To enable native, zero-dependency, mutually authenticated, forward-secret LAN transfers across **macOS, iOS, Android (API 26+), Windows/Linux (Go stdlib), and HarmonyOS**, ClipNest defines the **`CNL2`** protocol on top of TCP (`TCP_NODELAY` enabled, 5-second handshake timeout):

1. **Primitives** (natively available on all 5 platforms):
   - Ephemeral **ECDH P-256** (`secp256r1`), public key encoded as 65-byte uncompressed SEC1 (`0x04 || X(32B) || Y(32B)`).
   - **HMAC-SHA256** keyed by the 32-byte `lanPSK`.
   - **HKDF-SHA256** (RFC 5869) and **AES-256-GCM** (12-byte nonce, 16-byte tag).
2. **1-RTT Mutually Authenticated Handshake** (both messages fixed 134 bytes):
   - **Client → Server (`ClientHello`)**:
     - `magic` (`"CNL2"`, 4 B) || `version` (`0x02`, 1 B) || `clientPub` (65 B) || `clientNonce` (32 B) || `clientAuth` (32 B)
     - `clientAuth = HMAC-SHA256(lanPSK, "clipnest.lan.v2.c2s" || clientPub || clientNonce)`
     - Server verifies `clientAuth` in constant time before performing ECDH; strangers are dropped immediately.
   - **Server → Client (`ServerHello`)**:
     - `transcript = "CNL2" || 0x02 || clientPub || clientNonce || serverPub || serverNonce`
     - `serverAuth = HMAC-SHA256(lanPSK, "clipnest.lan.v2.s2c" || transcript)`
     - Wire: `"CNL2"` (4 B) || `0x02` (1 B) || `serverPub` (65 B) || `serverNonce` (32 B) || `serverAuth` (32 B)
     - Client verifies `serverAuth` in constant time.
3. **Session Key Schedule (Forward Secret)**:
   - `sharedSecret = ECDH-P256(localPriv, peerPub)` (32 B big-endian X-coordinate)
   - `ikm = sharedSecret || lanPSK` (64 B), `salt = SHA-256(transcript)` (32 B)
   - `c2sKey = HKDF-SHA256(ikm, salt, "clipnest.lan.v2.key.c2s", 32)`
   - `s2cKey = HKDF-SHA256(ikm, salt, "clipnest.lan.v2.key.s2c", 32)`
   - `c2sIV  = HKDF-SHA256(ikm, salt, "clipnest.lan.v2.iv.c2s", 4)`
   - `s2cIV  = HKDF-SHA256(ikm, salt, "clipnest.lan.v2.iv.s2c", 4)`
4. **Encrypted Record Framing**:
   - Each direction maintains a strictly monotonic `uint64` sequence number `seq` starting at `0`.
   - `nonce (12 B) = directionIV (4 B) || bigEndian64(seq) (8 B)`
   - `aad (12 B)   = bigEndian64(seq) (8 B) || bigEndian32(len(plaintext)) (4 B)`
   - Wire: `bigEndian32(len(ciphertext) + 16) (4 B) || AES-256-GCM(key, nonce, plaintext, aad)` where `plaintext` is the UTF-8 JSON `SyncEnvelope`.

### 4.2.1 Noise-Aligned Transport Security: `CNL3` (`Noise_NNpsk0` / `Noise_XXpsk3`)

For hardened, specification-aligned LAN transport with minimal attack surface and formal Noise security properties, ClipNest defines **`CNL3`** (`Packages/ClipNestCore/Sources/ClipNestCore/Sync/NoiseHandshake.swift`) strictly following the **Noise Protocol Framework (Revision 34)** while keeping `CNL2` untouched for backward compatibility:

- **Cipher Suite**: `25519` (`Curve25519` X25519 DH) + `ChaChaPoly` (ChaCha20-Poly1305 with 12-byte nonce `0x00000000 || LE64(n)` and 16-byte tag) + `SHA256`.
- **Prologue**: `"CNL3"` (UTF-8, mixed into rolling transcript hash `h` via `MixHash`).
- **Pre-Shared Key (`psk`)**: 32-byte `lanPSK` derived via HKDF-SHA256 (§1.2).
- **Supported Handshake Patterns**:
  1. **`Noise_NNpsk0_25519_ChaChaPoly_SHA256`** (1-RTT, ephemeral-only + PSK):
     - `-> psk, e` (`MixKeyAndHash(psk)`, `MixHash(e_pub)`, `MixKey(e_pub)`, `EncryptAndHash(payload)`)
     - `<- e, ee` (`MixHash(e_pub)`, `MixKey(e_pub)`, `MixKey(DH(e, re))`, `EncryptAndHash(payload)`)
  2. **`Noise_XXpsk3_25519_ChaChaPoly_SHA256`** (1.5-RTT, mutual static Curve25519 identity + PSK):
     - `-> e`
     - `<- e, ee, s, es`
     - `-> s, se, psk`
- **Transport Phase (`Split()`)**:
  - Derives independent directional `CipherState`s `(c1: initiator → responder, c2: responder → initiator)` via Noise HKDF-SHA256.
  - Each `CipherState` enforces strictly monotonic 64-bit nonces (`0 ..< 2^64 - 1`, reserving `2^64 - 1` for Noise `Rekey()`), and MUST NOT advance the receive nonce on authentication failure.
  - Framed transport records use `bigEndian32(len(ciphertext) + 16) || ciphertext || tag`.

### 4.3 Legacy Apple Transport Security (TLS 1.2 PSK)

For backward compatibility with existing Apple-only clients, Apple's `LANTransport` (`Packages/ClipNestCore/Sources/ClipNestCore/Sync/LANTLS.swift`) continues to listen on its primary port with:

- **Protocol version**: TLS 1.2 ONLY (`min = TLSv1.2`, `max = TLSv1.2`)
- **Cipher suite**: `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (`0xCCAC`)
- **PSK Identity**: `"clipnest-lan-v1"` (UTF-8)
- **PSK Secret**: 32-byte `lanPSK` derived via HKDF-SHA256
- **Options**: tickets disabled, resumption disabled, false start disabled, renegotiation disabled
- **Limits**: max 16 total connections, max 8 pending unauthenticated connections, 5-second handshake timeout

- **Fail-Closed Rule**: Clients MUST **never** fall back to unauthenticated plaintext TCP on LAN.

### 4.4 Length-Prefixed Binary Framing (TLS 1.2 PSK Streams)

Over an authenticated LAN stream, each `SyncEnvelope` is framed as:

```text
+---------------------------+----------------------------------------+
|  Length (4 B, big-endian) |   UTF-8 JSON SyncEnvelope (Length B)   |
+---------------------------+----------------------------------------+
```

- `Length == 0` is invalid (`emptyFrame`).
- Safety caps:
  - Swift `LANFrameCodec.maxFrameSize`: `100 MiB` (`104,857,600` bytes).
  - Go `lan.DefaultMaxFrameSize`: `20 MiB` (`20,971,520` bytes), configurable via codec options.
- Receivers MUST verify `envelope.roomID` (case-insensitive) equals the local `roomID` and drop the connection on malformed headers, oversized frames, invalid JSON, or mismatched room IDs.

### 4.5 Apple clipboard handoff

These operations run only over authenticated LAN connections. Each reply returns on the requesting connection with a matching `replyTo`. The iPhone app and the extension can share a device identifier and still have distinct connections.

- `latest` has empty ciphertext. The Mac checks the current pasteboard generation and looks up that exact copy event. It returns one encrypted `latestItem` with `isBackfill` set, or `empty` when the current content is unavailable, protected, or at/below the optional `newerThanCopy` threshold. An explicit empty reply ends the lookup. An explicit pull omits the threshold.
- `push` carries an encrypted item. `received` acknowledges storage. `copied` acknowledges a successful local pasteboard write of the same copy event. A completed socket send alone establishes only transport delivery.
- `empty`, `received` and `copied` carry empty ciphertext. A legacy empty-ciphertext request without an operation still asks for recent history. New clients also accept recent legacy history replies during a pending shortcut request.
- The Bonjour TXT flag `os=mac` lets the transient client prefer available Macs. A temporary return service uses `h=1`. A connection marked `requestsOnly` accepts direct replies and is excluded from general broadcasts.
- Native controls check the pasteboard generation before writing. The Shortcuts action returns content only when a retrieval succeeds. Shortcuts performs the final local copy. A subsequent invocation checks its clipboard input against the offered value, so an interrupted paste can be retried.

#### 4.5.1 Image transfer

Apple peers advertise support for image parts with the Bonjour TXT field `m=1` or `lanMedia=supported` on an authenticated request or reply. A sender uses the original inline format for peers without this capability. For negotiated handoff requests and replies, images over 256 KiB and up to 25 MiB can travel as consecutive `mediaPart` envelopes followed by the encrypted clip metadata.

Each part carries the final message ID, the same optional `replyTo` and the starting byte offset in `mediaOffset`. The receiver accepts contiguous 256 KiB parts with a possibly shorter final part. The existing blob encryption authenticates each part with the blob ID `lan-image-v1:<lowercase message UUID>:<decimal offset>` and the room ID. At most three transfers may be pending for up to twelve seconds each.

The final `push` or `latestItem` carries `lanMedia=attached`. Its encrypted clip supplies the original byte count and content hash. The receiver validates both before storing or presenting the image. A change to the Mac clipboard during a requested transfer causes an `empty` reply instead of the final clip.

---

## 5. Sync Routing, Deduplication & Safety Invariants

1. **Self-Echo Suppression**: Reject envelopes sent by the local device. A row originally created here can return with a newer edit or an explicit copy by a paired peer.
2. **Foreign Room Filtering**: Drop any incoming envelope whose `roomID` does not match local `roomID` (case-insensitive) silently before attempting decryption.
3. **Secret & Expiry Filtering**: Reject outgoing and incoming items where `isExcludedSecretText(text)` is true or `expiresAt <= now`.
4. **Local Media Path Injection Guard**: Strip `localMediaFileName` before sealing and upon receiving any remote item; validate local filenames to disallow `/`, `\`, `.`, `..`, and any path escaping `Media/`.
5. **Media Integrity**: Verify `computeHash(kind, text, rawBytes) == item.contentHash` before writing inline or Relay-downloaded media to disk.
6. **Idempotent Deduplication**:
   - Apple clients merge the edit clock and the copy clock independently for the same content. An inline payload can complete a matching Relay blob pointer and cancel its pending download.
   - Within the 30-second duplicate window, identical content shares one canonical row. In the sequence A, B, A, the second copy of A advances the row's copy clock. Replays, OCR and pin changes retain the gesture order.
7. **Ordering & Retention**: On Apple clients, history lists place pins first and sort by latest copy within each group. Handoff selects by copy order across all groups. Pruning removes expired items and trims unpinned items beyond `maxUnpinnedItems` (default `200`).
