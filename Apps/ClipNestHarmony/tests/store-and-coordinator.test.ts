import { describe, expect, test } from 'bun:test';
import {
  bytesEqual,
  ClipItem,
  computeClipHash,
  createClipItem,
  E2EECrypto,
  EchoSuppressionCache,
  hexToBytes,
  InMemoryClipStore,
  InMemoryKeyProvider,
  InMemoryMediaStorage,
  ReceiveSource,
  RelayBlobTransport,
  RelayFetchOptions,
  SyncChannelKind,
  SyncCoordinator,
  SyncDiagnosticEvent,
  SyncEnvelope,
  SyncTransport,
  WebCryptoEngine,
} from '../entry/src/main/ets/core';

class MockTransport implements SyncTransport {
  readonly channel: SyncChannelKind;
  started: boolean = false;
  available: boolean = false;
  sent: SyncEnvelope[] = [];
  private onEnvelope?: (envelope: SyncEnvelope) => void;
  private onAvailability?: (connected: boolean) => void;
  peer?: MockTransport;

  constructor(channel: SyncChannelKind, availableOnStart: boolean = true) {
    this.channel = channel;
    this.available = availableOnStart;
  }

  setOnEnvelope(handler?: (envelope: SyncEnvelope) => void): void {
    this.onEnvelope = handler;
  }

  setOnAvailabilityChange(handler?: (connected: boolean) => void): void {
    this.onAvailability = handler;
  }

  async start(): Promise<void> {
    this.started = true;
    this.onAvailability?.(this.available);
  }

  async stop(): Promise<void> {
    this.started = false;
    this.onAvailability?.(false);
  }

  async isAvailable(): Promise<boolean> {
    return this.started && this.available;
  }

  async send(envelope: SyncEnvelope): Promise<void> {
    if (!(await this.isAvailable())) {
      throw new Error(`${this.channel} not available`);
    }
    this.sent.push(envelope);
    if (this.peer && this.peer.started && this.peer.onEnvelope) {
      this.peer.onEnvelope(envelope);
    }
  }
}

class MockRelayBlobServer implements RelayBlobTransport {
  readonly blobs = new Map<string, Uint8Array>();
  readonly published: SyncEnvelope[] = [];
  readonly fetchCalls: Array<{ roomID: string; deviceID: string; options?: RelayFetchOptions }> = [];

  async uploadEncryptedBlob(
    ciphertext: Uint8Array,
    roomID: string,
    blobID: string,
    _roomAuthToken: string
  ): Promise<void> {
    this.blobs.set(`${roomID}:${blobID}`, ciphertext.slice());
  }

  async downloadEncryptedBlob(
    roomID: string,
    blobID: string,
    _roomAuthToken: string
  ): Promise<Uint8Array> {
    const data = this.blobs.get(`${roomID}:${blobID}`);
    if (!data) {
      throw new Error('HTTP 404');
    }
    return data.slice();
  }

  async publishEnvelope(envelope: SyncEnvelope, _roomAuthToken: string): Promise<void> {
    this.published.push(envelope);
  }

  async fetchRecentEnvelopes(
    roomID: string,
    deviceID: string,
    _roomAuthToken: string,
    options?: RelayFetchOptions
  ): Promise<SyncEnvelope[]> {
    this.fetchCalls.push({ roomID, deviceID, options });
    let matching = this.published.filter(
      (env) =>
        env.roomID === roomID &&
        env.senderDeviceID !== deviceID &&
        (options?.since === undefined || env.sentAt.getTime() > options.since)
    );
    if (options?.limit !== undefined && matching.length > options.limit) {
      matching = matching.slice(matching.length - options.limit);
    }
    return matching;
  }
}

const TEST_MASTER_KEY_HEX = 'd4b1db4faa25f3be3979a03d888fbb420d0bce5ef688e7b470e83f401bb84c40';

describe('InMemoryClipStore deduplication, expiry, secret filter & sorting', () => {
  test('rejects secrets and expired items, deduplicates hashes & sorts pinned first', async () => {
    const store = new InMemoryClipStore([], 10);
    const baseTime = new Date('2026-04-01T12:00:00Z');

    // Secret text rejected
    const secret = createClipItem({
      kind: 'text',
      text: 'clipnest-key:1LHbT6ol8745eaA9iI+7Qg0Lzl72iOe0cOg/QBu4TEA=',
      originDeviceID: 'dev-1',
      originDeviceName: 'Harmony',
      createdAt: baseTime,
    });
    expect((await store.upsert(secret, baseTime)).kind).toBe('ignoredDuplicate');
    expect((await store.list(undefined, undefined, false, baseTime)).length).toBe(0);

    // Expired item rejected
    const expired = createClipItem({
      kind: 'text',
      text: 'temp OTP 123456',
      originDeviceID: 'dev-1',
      originDeviceName: 'Harmony',
      createdAt: baseTime,
      expiresAt: new Date(baseTime.getTime() - 1000),
    });
    expect((await store.upsert(expired, baseTime)).kind).toBe('ignoredDuplicate');

    // Insert first item
    const first = createClipItem({
      kind: 'text',
      text: 'Hello World',
      originDeviceID: 'dev-1',
      originDeviceName: 'Mate 70 Pro',
      createdAt: baseTime,
    });
    expect((await store.upsert(first, baseTime)).kind).toBe('inserted');

    // Duplicate contentHash against latest ignored
    const dup = createClipItem({
      kind: 'text',
      text: 'Hello World',
      originDeviceID: 'dev-2',
      originDeviceName: 'MacBook Pro',
      createdAt: new Date(baseTime.getTime() + 10_000),
    });
    expect((await store.upsert(dup, baseTime)).kind).toBe('ignoredDuplicate');

    // Insert second item and pin first item -> pinned comes first even if older
    const second = createClipItem({
      kind: 'url',
      text: 'https://clipnest.app',
      tags: ['url'],
      originDeviceID: 'dev-2',
      originDeviceName: 'MacBook Pro',
      createdAt: new Date(baseTime.getTime() + 20_000),
    });
    expect((await store.upsert(second, baseTime)).kind).toBe('inserted');
    await store.togglePin(first.id, baseTime);

    const listed = await store.list(undefined, undefined, false, baseTime);
    expect(listed.map((it) => it.id)).toEqual([first.id, second.id]);

    // Search matches text, tags, and device name
    expect((await store.list(undefined, 'macbook', false, baseTime)).length).toBe(1);
    expect((await store.list(undefined, 'url', false, baseTime)).length).toBe(1);

    // Snapshot round-trip
    const snapshot = store.exportSnapshotJSON();
    const restored = new InMemoryClipStore();
    restored.importSnapshotJSON(snapshot);
    expect((await restored.list(undefined, undefined, false, baseTime)).map((it) => it.id)).toEqual([
      first.id,
      second.id,
    ]);
  });

  test('overlapping saves finish in order, preserve old pins and search media filenames', async () => {
    const store = new InMemoryClipStore([], 1);
    const saved: number[] = [];
    store.setMutationHook(async (snapshot) => {
      if (snapshot.length === 1) await Bun.sleep(10);
      saved.push(snapshot.length);
    });
    const old = createClipItem({
      kind: 'text', text: 'old', originDeviceID: 'a', originDeviceName: 'A',
      isPinned: true, createdAt: new Date('2026-01-01T00:00:00Z'),
    });
    const recent = createClipItem({
      kind: 'image', mediaFileName: 'Diagram.png', originDeviceID: 'b', originDeviceName: 'B',
      createdAt: new Date('2026-01-02T00:00:00Z'),
    });
    await Promise.all([store.upsert(old), store.upsert(recent)]);
    expect(saved).toEqual([1, 2]);
    expect((await store.list(undefined, 'gram.png')).map((item) => item.id)).toEqual([recent.id]);
    expect((await store.latestActiveItem())?.id).toBe(recent.id);
    await store.togglePin(old.id);
    expect((await store.list()).map((item) => item.id)).toEqual([recent.id]);
  });

  test('dedups cross-device within 30s preserving earliest creator, preserves origin on UUID update, and lists/filters devices', async () => {
    const store = new InMemoryClipStore([], 50);
    const t0 = new Date('2026-04-01T12:00:00Z');
    const tPlus5s = new Date(t0.getTime() + 5_000);
    const tPlus10s = new Date(t0.getTime() + 10_000);
    const tPlus15s = new Date(t0.getTime() + 15_000);
    const tPlus45s = new Date(t0.getTime() + 45_000);

    // 1. Out-of-order arrival: later echo from dev-b arrives first, then middle item, then earlier creator dev-a within 30s
    const echoFromB = createClipItem({
      kind: 'text',
      text: 'Shared text',
      originDeviceID: 'dev-b',
      originDeviceName: 'Phone B',
      createdAt: tPlus10s,
    });
    expect((await store.upsert(echoFromB, tPlus15s)).kind).toBe('inserted');

    const intervening = createClipItem({
      kind: 'text',
      text: 'Another clip',
      originDeviceID: 'dev-c',
      originDeviceName: 'iPad C',
      createdAt: tPlus15s,
    });
    expect((await store.upsert(intervening, tPlus15s)).kind).toBe('inserted');

    // Earlier creator dev-a arrives within 30s window -> deduplicated, adopts dev-a as canonical creator!
    const creatorFromA = createClipItem({
      kind: 'text',
      text: 'Shared text',
      originDeviceID: 'dev-a',
      originDeviceName: 'Mac A',
      createdAt: t0,
    });
    const dedupOutcome = await store.upsert(creatorFromA, tPlus15s);
    expect(dedupOutcome.kind).toBe('updated');
    expect(dedupOutcome.item.id).toBe(creatorFromA.id);
    expect(dedupOutcome.item.originDeviceID).toBe('dev-a');
    expect(dedupOutcome.item.originDeviceName).toBe('Mac A');
    expect(dedupOutcome.item.createdAt.getTime()).toBe(t0.getTime());

    // Equal createdAt tie-breaks by smaller originDeviceID
    const tieHigh = createClipItem({
      kind: 'text',
      text: 'Tie test',
      originDeviceID: 'dev-z',
      originDeviceName: 'Device Z',
      createdAt: tPlus5s,
    });
    expect((await store.upsert(tieHigh, tPlus15s)).kind).toBe('inserted');
    const tieLow = createClipItem({
      kind: 'text',
      text: 'Tie test',
      originDeviceID: 'dev-a',
      originDeviceName: 'Mac A',
      createdAt: tPlus5s,
    });
    const tieOutcome = await store.upsert(tieLow, tPlus15s);
    expect(tieOutcome.kind).toBe('updated');
    expect(tieOutcome.item.id).toBe(tieLow.id);
    expect(tieOutcome.item.originDeviceID).toBe('dev-a');

    // Same-UUID update preserves original non-empty originDeviceID / originDeviceName
    const updatedIntervening = createClipItem({
      id: intervening.id,
      kind: 'text',
      text: 'Another clip',
      originDeviceID: 'dev-hijack',
      originDeviceName: 'Hijacker',
      isPinned: true,
      createdAt: intervening.createdAt,
      updatedAt: tPlus45s,
    });
    const updateOutcome = await store.upsert(updatedIntervening, tPlus45s);
    expect(updateOutcome.kind).toBe('updated');
    expect(updateOutcome.item.originDeviceID).toBe('dev-c');
    expect(updateOutcome.item.originDeviceName).toBe('iPad C');
    expect(updateOutcome.item.isPinned).toBe(true);

    // listDevices() summarizes counts and lastSeenAt
    const devices = await store.listDevices(tPlus45s);
    expect(devices.length).toBe(2);
    expect(devices[0].deviceID).toBe('dev-c');
    expect(devices[0].itemCount).toBe(1);
    expect(devices[1].deviceID).toBe('dev-a');
    expect(devices[1].itemCount).toBe(2);

    // list(..., originDeviceID) filters cleanly
    const onlyA = await store.list(undefined, undefined, false, tPlus45s, 'dev-a');
    expect(onlyA.length).toBe(2);
    expect(onlyA.every((it) => it.originDeviceID === 'dev-a')).toBe(true);
  });
});

describe('EchoSuppressionCache kind-agnostic multi-entry TTL', () => {
  test('matches URL/color/CRLF text without deleting on first read and expires after TTL', () => {
    const cache = new EchoSuppressionCache(30_000, 4);
    const urlText = 'https://clipnest.app/test';
    const urlHash = computeClipHash('url', urlText);

    cache.recordText(urlText, undefined, 1_000);
    // Matches by URL contentHash AND by normalized text across CRLF variants, multiple times!
    expect(cache.hasHash(urlHash, 2_000)).toBe(true);
    expect(cache.hasHash(urlHash, 3_000)).toBe(true);
    expect(cache.hasText(urlText, 4_000)).toBe(true);

    cache.recordText('line1\r\nline2', undefined, 5_000);
    expect(cache.hasText('line1\nline2', 6_000)).toBe(true);

    // Expires after 30s TTL
    expect(cache.hasText(urlText, 31_000)).toBe(false);
    expect(cache.hasHash(urlHash, 31_000)).toBe(false);
  });
});

describe('SyncCoordinator E2EE routing, channel toggles & large media blobs', () => {
  const engine = new WebCryptoEngine();

  function makeCrypto(masterKeyHex: string = TEST_MASTER_KEY_HEX): E2EECrypto {
    return new E2EECrypto(new InMemoryKeyProvider(hexToBytes(masterKeyHex), engine), engine);
  }

  test('independent LAN & Relay toggles reflect 3-state status (connected / waiting / off)', async () => {
    const lan = new MockTransport('lan', false); // enabled, waiting for peers
    const relay = new MockTransport('relay', true); // enabled, connected
    const coordinator = new SyncCoordinator({
      deviceID: 'harmony-a',
      deviceName: 'Mate 70',
      store: new InMemoryClipStore(),
      crypto: makeCrypto(),
      lanTransport: lan,
      relayTransport: relay,
      lanEnabled: true,
      relayEnabled: true,
    });

    await coordinator.start();
    let status = await coordinator.runtimeStatus();
    expect(status.lanState).toBe('waiting');
    expect(status.relayState).toBe('connected');

    // Toggle Relay off independently -> LAN stays waiting, Relay becomes off
    status = await coordinator.setRelayEnabled(false);
    expect(status.lanState).toBe('waiting');
    expect(status.relayState).toBe('off');
    expect(relay.started).toBe(false);

    // Toggle LAN off -> both off
    status = await coordinator.setLanEnabled(false);
    expect(status.lanState).toBe('off');
    expect(status.relayState).toBe('off');
    expect(lan.started).toBe(false);

    // Re-enable Relay -> connected again
    status = await coordinator.setRelayEnabled(true);
    expect(status.relayState).toBe('connected');
    expect(relay.started).toBe(true);
    await coordinator.stop();
  });

  test('delivers E2EE text between two devices, deduplicates dual-channel arrival, and ignores self-echo', async () => {
    const lanA = new MockTransport('lan', true);
    const lanB = new MockTransport('lan', true);
    lanA.peer = lanB;
    lanB.peer = lanA;

    const relayA = new MockTransport('relay', true);
    const relayB = new MockTransport('relay', true);
    relayA.peer = relayB;
    relayB.peer = relayA;

    const receivedOnB: ClipItem[] = [];
    const storeA = new InMemoryClipStore();
    const storeB = new InMemoryClipStore();

    const coordA = new SyncCoordinator({
      deviceID: 'harmony-a',
      deviceName: 'Mate 70 Pro',
      store: storeA,
      crypto: makeCrypto(),
      lanTransport: lanA,
      relayTransport: relayA,
    });
    const coordB = new SyncCoordinator({
      deviceID: 'mac-b',
      deviceName: 'MacBook Pro',
      store: storeB,
      crypto: makeCrypto(),
      lanTransport: lanB,
      relayTransport: relayB,
      onRemoteItemReceived: (item) => {
        receivedOnB.push(item);
      },
    });

    await coordA.start();
    await coordB.start();

    const report = await coordA.captureLocalText('Cross-platform E2EE 剪存测试!');
    expect(report.realtimeChannelsUsed.sort()).toEqual(['lan', 'relay']);

    // Allow async incoming handlers triggered by mock transports to settle
    await new Promise((resolve) => setTimeout(resolve, 25));

    // Delivered over both LAN and Relay, but deduplicated to exactly 1 item on B!
    expect(receivedOnB.length).toBe(1);
    expect(receivedOnB[0].text).toBe('Cross-platform E2EE 剪存测试!');
    expect((await storeB.list()).length).toBe(1);

    // Self-echo back into A must be ignored
    const echoResult = await coordA.handleIncoming(relayA.sent[0], 'relay');
    expect(echoResult).toBeUndefined();

    const image = new Uint8Array([1, 2, 3, 4]);
    const mediaReport = await coordA.captureLocalMedia('image', image, 'image/jpeg');
    expect(mediaReport.realtimeChannelsUsed.sort()).toEqual(['lan', 'relay']);
    expect(lanA.sent[1]).toEqual(relayA.sent[1]);
    expect((await makeCrypto().open(lanA.sent[1])).payloadData).toEqual(image);

    await coordA.stop();
    await coordB.stop();
  });

  test('offloads > 384 KiB media to encrypted Relay blob with AAD and verifies SHA-256 on download', async () => {
    const blobServer = new MockRelayBlobServer();
    const mediaA = new InMemoryMediaStorage();
    const mediaB = new InMemoryMediaStorage();
    const storeA = new InMemoryClipStore();
    const storeB = new InMemoryClipStore();
    const diagnosticsB: SyncDiagnosticEvent[] = [];

    const coordA = new SyncCoordinator({
      deviceID: 'harmony-a',
      deviceName: 'Mate 70 Pro',
      store: storeA,
      mediaStore: mediaA,
      crypto: makeCrypto(),
      blobClient: blobServer,
      lanEnabled: false,
      relayEnabled: true,
    });
    const coordB = new SyncCoordinator({
      deviceID: 'mac-b',
      deviceName: 'MacBook Pro',
      store: storeB,
      mediaStore: mediaB,
      crypto: makeCrypto(),
      blobClient: blobServer,
      lanEnabled: false,
      relayEnabled: true,
      onDiagnosticEvent: (ev) => {
        diagnosticsB.push(ev);
      },
    });

    await coordA.start();
    await coordB.start();

    // 400 KiB synthetic image (> 384 KiB inline threshold)
    const largeImage = new Uint8Array(400 * 1024);
    for (let i = 0; i < largeImage.length; i++) {
      largeImage[i] = (i * 31 + 7) & 0xff;
    }

    const report = await coordA.captureLocalMedia(
      'image',
      largeImage,
      'image/png',
      'large-photo.png',
      undefined,
      ['image']
    );
    expect(report.realtimeChannelsUsed).toEqual(['relay']);
    expect(blobServer.blobs.size).toBe(1);
    expect(blobServer.published.length).toBe(1);

    // Pull recent envelopes on device B -> decrypts pointer + downloads encrypted blob + verifies hash
    const pulled = await coordB.pullRecentFromRelay();
    expect(pulled.length).toBe(1);

    const itemsOnB = await storeB.list();
    expect(itemsOnB.length).toBe(1);
    expect(itemsOnB[0].localMediaFileName).toBeDefined();
    expect(diagnosticsB.some((e) => e.kind === 'mediaReady')).toBe(true);

    const downloadedBytes = await mediaB.read(itemsOnB[0].localMediaFileName!);
    expect(downloadedBytes).toBeDefined();
    expect(bytesEqual(downloadedBytes!, largeImage)).toBe(true);

    await coordA.stop();
    await coordB.stop();
  });

  test('emits decryptionFailed diagnostic on key mismatch and silently ignores wrong room', async () => {
    const cryptoA = makeCrypto(TEST_MASTER_KEY_HEX);
    const cryptoOther = makeCrypto('0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef');

    const diagnostics: SyncDiagnosticEvent[] = [];
    const coordReceiver = new SyncCoordinator({
      deviceID: 'harmony-r',
      deviceName: 'Harmony',
      store: new InMemoryClipStore(),
      crypto: cryptoA,
      onDiagnosticEvent: (ev) => {
        diagnostics.push(ev);
      },
    });
    await coordReceiver.start();

    // 1. Different roomID -> silently ignored (no decryptionFailed warning)
    const wrongRoomItem = createClipItem({
      kind: 'text',
      text: 'stranger',
      originDeviceID: 'stranger-1',
      originDeviceName: 'Stranger',
    });
    const wrongRoomEnv = await cryptoOther.seal(wrongRoomItem, 'stranger-1');
    expect(await coordReceiver.handleIncoming(wrongRoomEnv, 'lan')).toBeUndefined();
    expect(diagnostics.length).toBe(0);

    // 2. Same roomID but tampered ciphertext -> emits decryptionFailed diagnostic
    const validItem = createClipItem({
      kind: 'text',
      text: 'bad key test',
      originDeviceID: 'peer-2',
      originDeviceName: 'Peer',
    });
    const badCipherEnv = await cryptoA.seal(validItem, 'peer-2');
    badCipherEnv.ciphertext[badCipherEnv.ciphertext.length - 1] ^= 0xff;
    expect(await coordReceiver.handleIncoming(badCipherEnv, 'relay')).toBeUndefined();
    expect(diagnostics.length).toBe(1);
    expect(diagnostics[0].kind).toBe('decryptionFailed');
    expect(diagnostics[0].channel).toBe('relay');

    await coordReceiver.stop();
  });

  test('rejects remote blob with mismatched contentHash and attaches LAN media after Relay pointer', async () => {
    const crypto = makeCrypto();
    const blobServer = new MockRelayBlobServer();
    const mediaB = new InMemoryMediaStorage();
    const storeB = new InMemoryClipStore();
    const diagnosticsB: SyncDiagnosticEvent[] = [];

    const coordB = new SyncCoordinator({
      deviceID: 'harmony-b',
      deviceName: 'Mate 70 Pro',
      store: storeB,
      mediaStore: mediaB,
      crypto,
      blobClient: blobServer,
      onDiagnosticEvent: (ev) => {
        diagnosticsB.push(ev);
      },
    });
    await coordB.start();

    const realImage = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4, 5, 6]);
    const wrongImage = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 9, 9, 9, 9, 9, 9]);
    const itemID = '12345678-1234-4123-8123-123456789abc';
    const blobID = itemID.toLowerCase();
    const creds = await crypto.sessionCredentials();

    // Upload encrypted wrong bytes under valid blob AAD
    const aad = E2EECrypto.blobAAD(creds.roomID, blobID);
    const badBlobCipher = await crypto.sealBlob(wrongImage, aad);
    await blobServer.uploadEncryptedBlob(badBlobCipher, creds.roomID, blobID, creds.roomAuthToken);

    // 1. Relay pointer arrives with realImage's hash -> blob download fails hash verification
    const relayPointerItem = createClipItem({
      id: itemID,
      kind: 'image',
      mediaFileName: 'photo.png',
      mediaMimeType: 'image/png',
      mediaByteSize: realImage.length,
      remoteBlobID: blobID,
      contentHash: createClipItem({
        kind: 'image',
        payloadData: realImage,
        originDeviceID: 'mac-a',
        originDeviceName: 'Mac',
      }).contentHash,
      originDeviceID: 'mac-a',
      originDeviceName: 'Mac',
    });
    const relayEnv = await crypto.seal(relayPointerItem, 'mac-a');
    const savedFromRelay = await coordB.handleIncoming(relayEnv, 'relay');
    expect(savedFromRelay).toBeDefined();
    expect(diagnosticsB.some((e) => e.kind === 'mediaTransferFailed')).toBe(true);
    expect((await storeB.list())[0].localMediaFileName).toBeUndefined();

    // 2. LAN arrives second with full realImage payload -> attaches local media without duplicating!
    const lanFullItem = createClipItem({
      id: itemID,
      kind: 'image',
      payloadData: realImage,
      mediaFileName: 'photo.png',
      mediaMimeType: 'image/png',
      originDeviceID: 'mac-a',
      originDeviceName: 'Mac',
      createdAt: relayPointerItem.createdAt,
      updatedAt: relayPointerItem.updatedAt,
    });
    const lanEnv = await crypto.seal(lanFullItem, 'mac-a');
    const attached = await coordB.handleIncoming(lanEnv, 'lan');
    expect(attached).toBeDefined();
    expect(attached?.localMediaFileName).toBeDefined();
    expect(diagnosticsB.some((e) => e.kind === 'mediaReady')).toBe(true);
    expect((await storeB.list()).length).toBe(1);
    const savedBytes = await mediaB.read(attached!.localMediaFileName!);
    expect(bytesEqual(savedBytes!, realImage)).toBe(true);

    await coordB.stop();
  });

  test('batches pullRecentFromRelay with limit=8 & since cursor, fires callback once as backfill, guards echo & clock skew', async () => {
    const crypto = makeCrypto();
    const blobServer = new MockRelayBlobServer();
    const storeB = new InMemoryClipStore();
    const relayB = new MockTransport('relay', true);

    const callbacks: Array<{ item: ClipItem; channel: SyncChannelKind; source?: ReceiveSource }> = [];
    const coordB = new SyncCoordinator({
      deviceID: 'harmony-b',
      deviceName: 'Mate 70 Pro',
      store: storeB,
      crypto,
      relayTransport: relayB,
      blobClient: blobServer,
      lanEnabled: false,
      relayEnabled: true,
      onRemoteItemReceived: (item, channel, source) => {
        callbacks.push({ item, channel, source });
      },
    });
    await coordB.start();

    const nowMs = Date.now();
    // Publish 10 envelopes from mac-a (including one with far-future clock skew!)
    for (let i = 1; i <= 10; i++) {
      const createdAt =
        i === 10 ? new Date(nowMs + 60 * 60 * 1000) : new Date(nowMs - (10 - i) * 1000);
      const item = createClipItem({
        kind: 'text',
        text: `Batch item #${i}`,
        originDeviceID: 'mac-a',
        originDeviceName: 'MacBook Pro',
        createdAt,
      });
      const env = await crypto.seal(item, 'mac-a');
      env.sentAt = new Date(nowMs - (10 - i) * 1000);
      await blobServer.publishEnvelope(env, '');
    }

    // 1. First pull requests limit=8 and no since cursor
    const pulled = await coordB.pullRecentFromRelay();
    expect(blobServer.fetchCalls.length).toBe(1);
    expect(blobServer.fetchCalls[0].options?.limit).toBe(8);
    expect(blobServer.fetchCalls[0].options?.since).toBeUndefined();
    expect(pulled.length).toBe(8);

    // Callback fired AT MOST ONCE for the single newest item (#10) with source='backfill'
    expect(callbacks.length).toBe(1);
    expect(callbacks[0].item.text).toBe('Batch item #10');
    expect(callbacks[0].source).toBe('backfill');

    // Clock-skew guard clamped #10's createdAt to <= now + 5000ms
    expect(callbacks[0].item.createdAt.getTime()).toBeLessThanOrEqual(Date.now() + 5_500);

    // 2. Echo suppression: capturing remote-accepted item locally must NOT insert or broadcast!
    const echoReport = await coordB.captureLocalText('Batch item #10');
    expect(echoReport.realtimeChannelsUsed.length).toBe(0);
    expect(relayB.sent.length).toBe(0);
    const storedItem10 = (await storeB.list()).find((it) => it.text === 'Batch item #10');
    expect(storedItem10?.originDeviceID).toBe('mac-a');

    // 3. Explicit suppressLocalEcho on local history copy prevents re-capture & broadcast
    const localItem = createClipItem({
      kind: 'url',
      text: 'https://example.com/original',
      originDeviceID: 'mac-a',
      originDeviceName: 'MacBook Pro',
    });
    coordB.suppressLocalEcho(localItem);
    const suppressedUrl = await coordB.captureLocalText('https://example.com/original');
    expect(suppressedUrl.realtimeChannelsUsed.length).toBe(0);
    expect(relayB.sent.length).toBe(0);

    // 4. Subsequent pull sends since cursor + limit=8
    await coordB.pullRecentFromRelay();
    expect(blobServer.fetchCalls.length).toBe(2);
    expect(blobServer.fetchCalls[1].options?.since).toBeDefined();
    expect(blobServer.fetchCalls[1].options?.limit).toBe(8);

    // 5. Real-time handleIncoming passes source='realtime'
    const realtimeItem = createClipItem({
      kind: 'text',
      text: 'Live realtime clip',
      originDeviceID: 'mac-a',
      originDeviceName: 'MacBook Pro',
    });
    const realtimeEnv = await crypto.seal(realtimeItem, 'mac-a');
    await coordB.handleIncoming(realtimeEnv, 'relay');
    expect(callbacks.length).toBe(2);
    expect(callbacks[1].item.text).toBe('Live realtime clip');
    expect(callbacks[1].source).toBe('realtime');

    await coordB.stop();
  });
});
