import { describe, expect, test } from 'bun:test';
import {
  base64ToBytes,
  bytesToBase64,
  bytesToHex,
  computeClipHash,
  createClipItem,
  deserializeSyncEnvelopeJSON,
  E2EECrypto,
  E2EEError,
  hexToBytes,
  InMemoryKeyProvider,
  isExcludedSecretText,
  LANFrameCodec,
  parseIso8601Date,
  serializeClipItemJSON,
  serializeSyncEnvelopeJSON,
  utf8Decode,
  WebCryptoEngine,
} from '../entry/src/main/ets/core';

/**
 * Exact Swift-verified test vectors from `docs/test-vectors.json`
 * (commit `5eafad50a803ab551df96a6aae1455ba35c70f73`, board message #10).
 */
const VECTORS = {
  kdf: {
    passphrase: 'clipnest-test-passphrase-2026',
    pbkdf2Iterations: 600000,
    pbkdf2Salt: 'clipnest.passphrase.pbkdf2.salt.v2',
    masterKeyHex: 'd4b1db4faa25f3be3979a03d888fbb420d0bce5ef688e7b470e83f401bb84c40',
    masterKeyBase64: '1LHbT6ol8745eaA9iI+7Qg0Lzl72iOe0cOg/QBu4TEA=',
    encKeyHex: 'fbda47d6950a5135060a21ddb5a22adfaabf92c20c6501abc92e5bec7771207a',
    blobKeyHex: 'fc2a284f5e310c9c450d06738293633df44d88f9b1554189687db035737cd2cc',
    roomAuthToken: 'acaa56c603c20619b06037676ae9cebe91eaccd562d3ec3596cf885f91e218c5',
    roomID: '914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c',
    roomFingerprint: '914CE359',
    lanRoomTag: '2681ba461ae0',
    lanPSKHex: '9425d253b44a575aef2b0fe3f2c835ee716899c9bab052c51616b0ad57c2fde7',
  },
  textClipItem: {
    id: 'A1B2C3D4-E5F6-4789-ABCD-EF0123456789',
    kind: 'text' as const,
    text: 'Hello ClipNest 剪存 2026!',
    contentHash: '24b617fa42b6a6023bec7c8850a7e084695bd8886c3cf310e4e32f8f9e1bab04',
    originDeviceID: 'device-mac-test-01',
    originDeviceName: 'MacBook Pro',
    isPinned: true,
    tags: ['greeting', 'test'],
    createdAt: '2026-04-01T12:34:56Z',
    updatedAt: '2026-04-01T12:35:00Z',
    canonicalJSON:
      '{"contentHash":"24b617fa42b6a6023bec7c8850a7e084695bd8886c3cf310e4e32f8f9e1bab04","createdAt":"2026-04-01T12:34:56Z","id":"A1B2C3D4-E5F6-4789-ABCD-EF0123456789","isPinned":true,"kind":"text","originDeviceID":"device-mac-test-01","originDeviceName":"MacBook Pro","tags":["greeting","test"],"text":"Hello ClipNest 剪存 2026!","updatedAt":"2026-04-01T12:35:00Z"}',
    envelope: {
      version: 1,
      messageID: '11112222-3333-4444-5555-666677778888',
      roomID: '914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c',
      senderDeviceID: 'device-mac-test-01',
      sentAt: '2026-04-01T12:35:01Z',
      nonceHex: '000102030405060708090a0b',
      ciphertextBase64:
        'AAECAwQFBgcICQoLescOTprfOkTDqP9dIhauyWHkSPVx2TclKZCA1VSFEtIhSBymte92cSigaYVLV12XPuHGFotCNviIgysAC36A6d4vy2hSx7jgZljJXdc0ZSdXuSUpov2MZuLdQPDw7FGI0iUWVy4eL2XkGF2kE5F9VBGVHgyZIAKFbr9gkeJWujjnAi7cLJwbq2qPZc3JTg46MVymox4nXYtElfcdbQVMJF6TkJ8s65OSutBP7x7AOpk8Ltfad8DwSmUKg4L/YVeY8MQoZZv2Q+8yF6VinXW5ucRC2tZoEOJZpomSReb052uA4cjLeuoiOrBeq425huHy4pG9UIzWtnB8J9c2weJr4QVb5vEhYiuNYvzIEWdo7/ZzUDHZ3/GhsGviki45TEH42xz/cvsIFaeMMEjRFLoUexZfgt74lmc8MmvsPV7CD+fXKlHl9nB91HmF2LQ2TQQKt6JKt3R4k0AaNRVeqKWsFufRJsUJUW7NKGTwnptUCF33mgLvqsWa7DA=',
      canonicalJSON:
        '{"ciphertext":"AAECAwQFBgcICQoLescOTprfOkTDqP9dIhauyWHkSPVx2TclKZCA1VSFEtIhSBymte92cSigaYVLV12XPuHGFotCNviIgysAC36A6d4vy2hSx7jgZljJXdc0ZSdXuSUpov2MZuLdQPDw7FGI0iUWVy4eL2XkGF2kE5F9VBGVHgyZIAKFbr9gkeJWujjnAi7cLJwbq2qPZc3JTg46MVymox4nXYtElfcdbQVMJF6TkJ8s65OSutBP7x7AOpk8Ltfad8DwSmUKg4L/YVeY8MQoZZv2Q+8yF6VinXW5ucRC2tZoEOJZpomSReb052uA4cjLeuoiOrBeq425huHy4pG9UIzWtnB8J9c2weJr4QVb5vEhYiuNYvzIEWdo7/ZzUDHZ3/GhsGviki45TEH42xz/cvsIFaeMMEjRFLoUexZfgt74lmc8MmvsPV7CD+fXKlHl9nB91HmF2LQ2TQQKt6JKt3R4k0AaNRVeqKWsFufRJsUJUW7NKGTwnptUCF33mgLvqsWa7DA=","messageID":"11112222-3333-4444-5555-666677778888","roomID":"914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c","senderDeviceID":"device-mac-test-01","sentAt":"2026-04-01T12:35:01Z","version":1}',
      lanFrameBase64:
        'AAAC2nsiY2lwaGVydGV4dCI6IkFBRUNBd1FGQmdjSUNRb0xlc2NPVHByZk9rVERxUDlkSWhhdXlXSGtTUFZ4MlRjbEtaQ0ExVlNGRXRJaFNCeW10ZTkyY1NpZ2FZVkxWMTJYUHVIR0ZvdENOdmlJZ3lzQUMzNkE2ZDR2eTJoU3g3amdabGpKWGRjMFpTZFh1U1Vwb3YyTVp1TGRRUER3N0ZHSTBpVVdWeTRlTDJYa0dGMmtFNUY5VkJHVkhneVpJQUtGYnI5Z2tlSld1ampuQWk3Y0xKd2JxMnFQWmMzSlRnNDZNVnltb3g0blhZdEVsZmNkYlFWTUpGNlRrSjhzNjVPU3V0QlA3eDdBT3BrOEx0ZmFkOER3U21VS2c0TC9ZVmVZOE1Rb1padjJRKzh5RjZWaW5YVzV1Y1JDMnRab0VPSlpwb21TUmViMDUydUE0Y2pMZXVvaU9yQmVxNDI1aHVIeTRwRzlVSXpXdG5COEo5YzJ3ZUpyNFFWYjV2RWhZaXVOWXZ6SUVXZG83L1p6VURIWjMvR2hzR3Zpa2k0NVRFSDQyeHovY3ZzSUZhZU1NRWpSRkxvVWV4WmZndDc0bG1jOE1tdnNQVjdDRCtmWEtsSGw5bkI5MUhtRjJMUTJUUVFLdDZKS3QzUjRrMEFhTlJWZXFLV3NGdWZSSnNVSlVXN05LR1R3bnB0VUNGMzNtZ0x2cXNXYTdEQT0iLCJtZXNzYWdlSUQiOiIxMTExMjIyMi0zMzMzLTQ0NDQtNTU1NS02NjY2Nzc3Nzg4ODgiLCJyb29tSUQiOiI5MTRjZTM1OTllYTc4ZmM2ODQxYjZhNDEzZTA3MjQxZmM3OWRlMDgwZmFkZDRiM2MiLCJzZW5kZXJEZXZpY2VJRCI6ImRldmljZS1tYWMtdGVzdC0wMSIsInNlbnRBdCI6IjIwMjYtMDQtMDFUMTI6MzU6MDFaIiwidmVyc2lvbiI6MX0=',
    },
  },
  mediaBlob: {
    blobID: '99998888-7777-4666-8555-444433332222',
    kind: 'image' as const,
    plaintextBase64: 'iVBORw0KGgoAAQIDBAUGBxAgMEBQYHCA3q2+78r+ur4=',
    contentHash: '4a127be6ea1161ac3db05323387d1c6bcf434de61fb75ee2eb4c924df5a0cfff',
    aadUTF8:
      'clipnest.blob:914ce3599ea78fc6841b6a413e07241fc79de080fadd4b3c:99998888-7777-4666-8555-444433332222',
    nonceHex: '101112131415161718191a1b',
    ciphertextBase64:
      'EBESExQVFhcYGRobp8KD9BRO24ODXaQdxuifUiD6JJcxN81thqCXIcwwICiZDOGaexc358r5b1bRuKs0',
  },
  secretExclusion: {
    allowed: ['Hello clipnest-key: inside text', 'clipnest-key', 'normal clipboard text'],
    excluded: ['clipnest-key:abc123', '  CLIPNEST-KEY:XYZ==\n', '\tClIpNeSt-KeY:test'],
  },
};

describe('Swift ClipNestCore Test Vector Compatibility (board #10)', () => {
  const engine = new WebCryptoEngine();

  test('concurrent first loads share a key and callers get independent buffers', async () => {
    const provider = new InMemoryKeyProvider(undefined, new WebCryptoEngine());
    const [first, second] = await Promise.all([provider.loadOrCreateMasterKey(), provider.loadOrCreateMasterKey()]);
    expect(first).toEqual(second);
    first.fill(0);
    expect(await provider.loadOrCreateMasterKey()).toEqual(second);
  });

  test('PBKDF2-HMAC-SHA256 (600,000 iterations) derives exact masterKey', async () => {
    const masterKey = await E2EECrypto.deriveMasterKeyData(VECTORS.kdf.passphrase, engine);
    expect(bytesToHex(masterKey)).toBe(VECTORS.kdf.masterKeyHex);
    expect(bytesToBase64(masterKey)).toBe(VECTORS.kdf.masterKeyBase64);
  });

  test('HKDF-SHA256 derives exact encKey, blobKey, roomAuthToken, roomID, roomFingerprint, lanRoomTag, lanPSK', async () => {
    const keyProvider = new InMemoryKeyProvider(hexToBytes(VECTORS.kdf.masterKeyHex), engine);
    const crypto = new E2EECrypto(keyProvider, engine);

    expect(bytesToHex(await crypto.deriveEncryptionKey())).toBe(VECTORS.kdf.encKeyHex);
    expect(bytesToHex(await crypto.deriveBlobKey())).toBe(VECTORS.kdf.blobKeyHex);
    expect(await crypto.deriveRoomAuthToken()).toBe(VECTORS.kdf.roomAuthToken);
    expect(await crypto.deriveRoomID()).toBe(VECTORS.kdf.roomID);
    expect(await crypto.roomFingerprint()).toBe(VECTORS.kdf.roomFingerprint);
    expect(await crypto.lanRoomTag()).toBe(VECTORS.kdf.lanRoomTag);
    expect(bytesToHex(await crypto.deriveLANPreSharedKey())).toBe(VECTORS.kdf.lanPSKHex);

    const transportCreds = await crypto.transportCredentials();
    expect(transportCreds.roomID).toBe(VECTORS.kdf.roomID);
    expect(transportCreds.roomAuthToken).toBe(VECTORS.kdf.roomAuthToken);
    expect(transportCreds.lan.roomTag).toBe(VECTORS.kdf.lanRoomTag);
    expect(bytesToHex(transportCreds.lan.preSharedKey)).toBe(VECTORS.kdf.lanPSKHex);
  });

  test('textClipItem computeHash, canonicalJSON, deterministic AES-GCM seal, open, and LAN frame match byte-for-byte', async () => {
    const keyProvider = new InMemoryKeyProvider(hexToBytes(VECTORS.kdf.masterKeyHex), engine);
    const crypto = new E2EECrypto(keyProvider, engine);

    const hash = computeClipHash(VECTORS.textClipItem.kind, VECTORS.textClipItem.text);
    expect(hash).toBe(VECTORS.textClipItem.contentHash);

    const item = createClipItem({
      id: VECTORS.textClipItem.id,
      kind: VECTORS.textClipItem.kind,
      text: VECTORS.textClipItem.text,
      originDeviceID: VECTORS.textClipItem.originDeviceID,
      originDeviceName: VECTORS.textClipItem.originDeviceName,
      isPinned: VECTORS.textClipItem.isPinned,
      tags: VECTORS.textClipItem.tags,
      createdAt: parseIso8601Date(VECTORS.textClipItem.createdAt),
      updatedAt: parseIso8601Date(VECTORS.textClipItem.updatedAt),
    });

    expect(item.contentHash).toBe(VECTORS.textClipItem.contentHash);
    expect(serializeClipItemJSON(item)).toBe(VECTORS.textClipItem.canonicalJSON);

    // Deterministic seal with vector nonce, messageID, sentAt
    const envelope = await crypto.seal(item, VECTORS.textClipItem.originDeviceID, {
      nonce: hexToBytes(VECTORS.textClipItem.envelope.nonceHex),
      messageID: VECTORS.textClipItem.envelope.messageID,
      sentAt: parseIso8601Date(VECTORS.textClipItem.envelope.sentAt),
    });

    expect(envelope.roomID).toBe(VECTORS.textClipItem.envelope.roomID);
    expect(bytesToBase64(envelope.ciphertext)).toBe(VECTORS.textClipItem.envelope.ciphertextBase64);
    expect(serializeSyncEnvelopeJSON(envelope)).toBe(VECTORS.textClipItem.envelope.canonicalJSON);

    // LAN 4-byte length-prefixed frame exact match
    const lanFrame = LANFrameCodec.encode(envelope);
    expect(bytesToBase64(lanFrame)).toBe(VECTORS.textClipItem.envelope.lanFrameBase64);

    // Open Swift-produced envelope JSON & decrypt back into identical ClipItem
    const decodedEnvelope = deserializeSyncEnvelopeJSON(VECTORS.textClipItem.envelope.canonicalJSON);
    const opened = await crypto.open(decodedEnvelope);
    expect(opened.id).toBe(VECTORS.textClipItem.id);
    expect(opened.kind).toBe('text');
    expect(opened.text).toBe(VECTORS.textClipItem.text);
    expect(opened.contentHash).toBe(VECTORS.textClipItem.contentHash);
    expect(opened.originDeviceID).toBe(VECTORS.textClipItem.originDeviceID);
    expect(opened.originDeviceName).toBe(VECTORS.textClipItem.originDeviceName);
    expect(opened.isPinned).toBe(true);
    expect(opened.tags).toEqual(VECTORS.textClipItem.tags);
    expect(opened.createdAt.toISOString()).toBe('2026-04-01T12:34:56.000Z');
    expect(opened.updatedAt.toISOString()).toBe('2026-04-01T12:35:00.000Z');
  });

  test('mediaBlob contentHash, AAD, deterministic sealBlob, openBlob, and tamper rejection match byte-for-byte', async () => {
    const keyProvider = new InMemoryKeyProvider(hexToBytes(VECTORS.kdf.masterKeyHex), engine);
    const crypto = new E2EECrypto(keyProvider, engine);

    const plaintext = base64ToBytes(VECTORS.mediaBlob.plaintextBase64);
    const hash = computeClipHash(VECTORS.mediaBlob.kind, undefined, plaintext);
    expect(hash).toBe(VECTORS.mediaBlob.contentHash);

    const aad = E2EECrypto.blobAAD(VECTORS.kdf.roomID.toUpperCase(), VECTORS.mediaBlob.blobID.toUpperCase());
    expect(utf8Decode(aad)).toBe(VECTORS.mediaBlob.aadUTF8);

    const sealed = await crypto.sealBlob(plaintext, aad, hexToBytes(VECTORS.mediaBlob.nonceHex));
    expect(bytesToBase64(sealed)).toBe(VECTORS.mediaBlob.ciphertextBase64);

    // Open Swift-generated ciphertext with AAD
    const opened = await crypto.openBlob(base64ToBytes(VECTORS.mediaBlob.ciphertextBase64), aad);
    expect(bytesToBase64(opened)).toBe(VECTORS.mediaBlob.plaintextBase64);

    // Wrong AAD (substituted blobID) MUST fail authentication
    const wrongAAD = E2EECrypto.blobAAD(VECTORS.kdf.roomID, '00000000-0000-4000-8000-000000000000');
    await expect(crypto.openBlob(sealed, wrongAAD)).rejects.toThrow(E2EEError);

    // Tampered ciphertext byte MUST fail authentication
    const tampered = sealed.slice();
    tampered[tampered.length - 1] ^= 0x01;
    await expect(crypto.openBlob(tampered, aad)).rejects.toThrow(E2EEError);
  });

  test('secretExclusion matches all allowed and excluded vectors', () => {
    for (const allowed of VECTORS.secretExclusion.allowed) {
      expect(isExcludedSecretText(allowed)).toBe(false);
    }
    for (const excluded of VECTORS.secretExclusion.excluded) {
      expect(isExcludedSecretText(excluded)).toBe(true);
    }
  });

  test('sync key import/export & passphrase minimum length validation', async () => {
    const providerA = new InMemoryKeyProvider(hexToBytes(VECTORS.kdf.masterKeyHex), engine);
    const cryptoA = new E2EECrypto(providerA, engine);

    const exportedSyncKey = await cryptoA.exportSyncKey();
    expect(exportedSyncKey).toBe(`clipnest-key:${VECTORS.kdf.masterKeyBase64}`);
    expect(isExcludedSecretText(exportedSyncKey)).toBe(true);

    const providerB = new InMemoryKeyProvider(undefined, engine);
    const cryptoB = new E2EECrypto(providerB, engine);
    await cryptoB.importMasterKeyBase64(exportedSyncKey);
    expect(await cryptoB.roomFingerprint()).toBe(VECTORS.kdf.roomFingerprint);

    // Passphrase shorter than 8 chars must throw passphraseTooShort
    let caught: unknown;
    try {
      await cryptoB.applyPassphrase('short7!');
    } catch (err) {
      caught = err;
    }
    expect(caught).toBeInstanceOf(E2EEError);
    expect((caught as E2EEError).code).toBe('passphraseTooShort');

    // Unsupported envelope version must throw unsupportedEnvelopeVersion
    const badVersion = deserializeSyncEnvelopeJSON(VECTORS.textClipItem.envelope.canonicalJSON);
    badVersion.version = 99;
    let verErr: unknown;
    try {
      await cryptoA.open(badVersion);
    } catch (err) {
      verErr = err;
    }
    expect(verErr).toBeInstanceOf(E2EEError);
    expect((verErr as E2EEError).code).toBe('unsupportedEnvelopeVersion');
  });
});
