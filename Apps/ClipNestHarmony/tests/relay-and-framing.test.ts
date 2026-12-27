import { describe, expect, test } from 'bun:test';
import {
  CNL2_HELLO_BYTES,
  finishCNL2ClientHandshake,
  makeCNL2ClientHello,
  processCNL2ClientHello,
} from '../entry/src/main/ets/core/LANv2Protocol';
import {
  allowsRelayRedirect,
  classifyText,
  cleanTrackingParameters,
  concatBytes,
  createSyncEnvelope,
  DEFAULT_RELAY_URL,
  LANFrameCodec,
  LANFrameCodecError,
  makeBlobURL,
  makeHTTPBaseURL,
  makePublishURL,
  makeRecentURL,
  makeWebSocketURL,
  parseIncomingRelayFrame,
  reconnectDelayMs,
  serializeSyncEnvelopeJSON,
  utf8Encode,
  validateRelayBaseURL,
} from '../entry/src/main/ets/core';

describe('RelayEndpoint validation & URL builders', () => {
  test('accepts wss:// and https:// for public hosts', () => {
    expect(DEFAULT_RELAY_URL).toBe('');
    expect(validateRelayBaseURL('wss://relay.example.test')).toBe('wss://relay.example.test');
    expect(validateRelayBaseURL('  HTTPS://Relay.Example.COM:8443/custom  ')).toBe(
      'https://relay.example.com:8443/custom'
    );
  });

  test('allows ws:// and http:// ONLY for strict loopback hosts', () => {
    expect(validateRelayBaseURL('ws://localhost:8787')).toBe('ws://localhost:8787');
    expect(validateRelayBaseURL('http://127.0.0.1:8787')).toBe('http://127.0.0.1:8787');
    expect(validateRelayBaseURL('http://127.255.0.1:8080')).toBe('http://127.255.0.1:8080');
    expect(validateRelayBaseURL('ws://[::1]:8787')).toBe('ws://[::1]:8787');

    // Non-loopback cleartext must be rejected
    expect(validateRelayBaseURL('ws://relay.example.test')).toBeUndefined();
    expect(validateRelayBaseURL('http://192.168.1.10:8787')).toBeUndefined();
    expect(validateRelayBaseURL('http://10.0.0.1:8787')).toBeUndefined();

    // Strict decimal octet checks (no leading zeros, no >255)
    expect(validateRelayBaseURL('http://127.0.0.01:8787')).toBeUndefined();
    expect(validateRelayBaseURL('http://127.0.0.256:8787')).toBeUndefined();
  });

  test('rejects userinfo, unknown schemes, empty host, invalid ports', () => {
    expect(validateRelayBaseURL('wss://user:pass@relay.example.com')).toBeUndefined();
    expect(validateRelayBaseURL('ftp://relay.example.com')).toBeUndefined();
    expect(validateRelayBaseURL('wss://')).toBeUndefined();
    expect(validateRelayBaseURL('wss://relay.example.com:99999')).toBeUndefined();
    expect(validateRelayBaseURL('not-a-url')).toBeUndefined();
  });

  test('builds WebSocket, HTTP, /publish, /recent, and /blob URLs accurately', () => {
    expect(makeWebSocketURL('https://relay.example.com', 'room-abc', 'dev-1')).toBe(
      'wss://relay.example.com/ws?room=room-abc&device=dev-1'
    );
    expect(makeWebSocketURL('http://127.0.0.1:8787', 'room-abc', 'dev-1')).toBe(
      'ws://127.0.0.1:8787/ws?room=room-abc&device=dev-1'
    );
    expect(makeHTTPBaseURL('wss://relay.example.test')).toBe(
      'https://relay.example.test'
    );
    expect(makePublishURL('wss://relay.example.test', 'r1', 'd1')).toBe(
      'https://relay.example.test/publish?room=r1&device=d1'
    );
    expect(makeRecentURL('wss://relay.example.test', 'r1', 'd1')).toBe(
      'https://relay.example.test/recent?room=r1&device=d1'
    );
    expect(makeRecentURL('wss://relay.example.test', 'r1', 'd1', 1700000000000, 8)).toBe(
      'https://relay.example.test/recent?room=r1&device=d1&since=1700000000000&limit=8'
    );
    expect(makeWebSocketURL('https://relay.example.com', 'room-abc', 'dev-1', 1700000000000, 5)).toBe(
      'wss://relay.example.com/ws?room=room-abc&device=dev-1&since=1700000000000&replay_limit=5'
    );
    expect(makeBlobURL('wss://relay.example.test', 'r1', 'blob-99')).toBe(
      'https://relay.example.test/blob/r1/blob-99'
    );
  });

  test('allowsRelayRedirect prevents cross-host, downgrade, or port-switch redirects', () => {
    expect(
      allowsRelayRedirect('https://relay.example.com/publish', 'https://relay.example.com:443/v2')
    ).toBe(true);
    expect(
      allowsRelayRedirect('https://relay.example.com/publish', 'https://evil.example.com/publish')
    ).toBe(false);
    expect(
      allowsRelayRedirect('https://localhost/publish', 'http://localhost/publish')
    ).toBe(false);
    expect(
      allowsRelayRedirect('https://relay.example.com:8443/publish', 'https://relay.example.com/publish')
    ).toBe(false);
  });

  test('reconnectDelayMs uses capped exponential backoff and parses incoming frames', () => {
    expect(reconnectDelayMs(0, 1000, 30000)).toBe(1000);
    expect(reconnectDelayMs(1, 1000, 30000)).toBe(2000);
    expect(reconnectDelayMs(4, 1000, 30000)).toBe(16000);
    expect(reconnectDelayMs(5, 1000, 30000)).toBe(30000);
    expect(reconnectDelayMs(99, 1000, 30000)).toBe(30000);

    expect(parseIncomingRelayFrame('{"type":"pong"}').kind).toBe('pong');
    expect(parseIncomingRelayFrame('{"type":"hello"}').kind).toBe('ignored');
    expect(parseIncomingRelayFrame('not-json').kind).toBe('ignored');

    const env = createSyncEnvelope({
      roomID: 'room-1',
      senderDeviceID: 'dev-a',
      ciphertext: utf8Encode('cipher'),
    });
    const parsed = parseIncomingRelayFrame(serializeSyncEnvelopeJSON(env));
    expect(parsed.kind).toBe('envelope');
    expect(parsed.envelope?.messageID).toBe(env.messageID);
  });
});

describe('LANFrameCodec streaming framing', () => {
  test('encodes, streams across partial chunks, and extracts multiple frames', () => {
    const env1 = createSyncEnvelope({
      roomID: 'room-1',
      senderDeviceID: 'dev-1',
      ciphertext: utf8Encode('payload-one'),
    });
    const env2 = createSyncEnvelope({
      roomID: 'room-1',
      senderDeviceID: 'dev-2',
      ciphertext: utf8Encode('payload-two'),
    });

    const f1 = LANFrameCodec.encode(env1);
    const f2 = LANFrameCodec.encode(env2);
    const combined = concatBytes([f1, f2]);

    // Feed first 10 bytes (incomplete)
    let state = LANFrameCodec.extractFrames(combined.subarray(0, 10));
    expect(state.envelopes.length).toBe(0);
    expect(state.remaining.length).toBe(10);

    // Feed up to middle of frame 2
    state = LANFrameCodec.extractFrames(
      concatBytes([state.remaining, combined.subarray(10, f1.length + 7)])
    );
    expect(state.envelopes.length).toBe(1);
    expect(state.envelopes[0].messageID).toBe(env1.messageID);
    expect(state.remaining.length).toBe(7);

    // Feed remainder
    state = LANFrameCodec.extractFrames(
      concatBytes([state.remaining, combined.subarray(f1.length + 7)])
    );
    expect(state.envelopes.length).toBe(1);
    expect(state.envelopes[0].messageID).toBe(env2.messageID);
    expect(state.remaining.length).toBe(0);
  });

  test('rejects empty, oversized, and invalid frames', () => {
    expect(() => LANFrameCodec.encodePayload(new Uint8Array(0))).toThrow(LANFrameCodecError);
    expect(() => LANFrameCodec.encodePayload(new Uint8Array(100), 50)).toThrow(LANFrameCodecError);
    expect(() => LANFrameCodec.decodeHeader(new Uint8Array([0, 0, 0, 0]))).toThrow(LANFrameCodecError);
    expect(() => LANFrameCodec.decodePayload(utf8Encode('not-json'))).toThrow(LANFrameCodecError);
  });
});

describe('ContentClassifier & URL tracking parameter cleaner', () => {
  test('classifies URLs, hex colors, OTP codes, and emails', () => {
    expect(classifyText('https://clipnest.app/download?utm_source=x')).toEqual({
      kind: 'url',
      tags: ['url'],
    });
    expect(classifyText('#2563EB')).toEqual({ kind: 'color', tags: ['color'] });
    expect(classifyText('x'.repeat(16384) + ' @someone').tags).toEqual([]);
    expect(classifyText('x'.repeat(16384) + '@example.org').tags).toEqual(['email']);
    expect(classifyText('#0fa')).toEqual({ kind: 'color', tags: ['color'] });
    expect(classifyText('482910')).toEqual({ kind: 'text', tags: ['code'] });
    expect(classifyText('Reach out at hello@clipnest.app')).toEqual({
      kind: 'text',
      tags: ['email'],
    });
  });

  test('cleans analytics and share tracking query parameters while preserving real params', () => {
    const signed = 'https://example.org/?sig=a%2Bb%3D&&tag=1&tag=2#frag?spm=1';
    expect(cleanTrackingParameters(signed)).toBe(signed);
    expect(cleanTrackingParameters(signed.replace('?sig', '?%75tm_source=x&sig'))).toBe(signed);
    const dirty =
      'https://www.bilibili.com/video/BV1xx?p=2&utm_source=share&vd_source=abc123&spm_id=ok&spm=1.2#t=10';
    expect(cleanTrackingParameters(dirty)).toBe(
      'https://www.bilibili.com/video/BV1xx?p=2&spm_id=ok#t=10'
    );
    expect(cleanTrackingParameters('https://example.com/?fbclid=1&gclid=2')).toBe(
      'https://example.com/'
    );
  });

  test('CNL2 cross-platform handshake authenticates PSK, rejects wrong PSK, and encrypts framed records', async () => {
    const psk = new Uint8Array(32).fill(0x42);
    const badPsk = new Uint8Array(32).fill(0x99);

    const clientHello = await makeCNL2ClientHello(psk);
    expect(clientHello.wireMessage.length).toBe(CNL2_HELLO_BYTES);

    await expect(processCNL2ClientHello(clientHello.wireMessage, badPsk)).rejects.toThrow();

    const serverRes = await processCNL2ClientHello(clientHello.wireMessage, psk);
    const clientSess = await finishCNL2ClientHandshake(clientHello, serverRes.serverHelloWire, psk);

    const plain = new TextEncoder().encode('Hello CNL2 from HarmonyOS!');
    const framed = await clientSess.sealFramedRecord(plain);
    const decrypted = await serverRes.session.openRecordBody(framed.subarray(4));
    expect(new TextDecoder().decode(decrypted)).toBe('Hello CNL2 from HarmonyOS!');

    const tampered = new Uint8Array(framed.subarray(4));
    tampered[0] ^= 0xff;
    await expect(serverRes.session.openRecordBody(tampered)).rejects.toThrow();
  });
});
