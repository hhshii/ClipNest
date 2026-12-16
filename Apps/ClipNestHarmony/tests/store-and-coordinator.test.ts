import { describe, expect, test } from 'bun:test';
import {
  bytesEqual,
  ClipItem,
  createClipItem,
  E2EECrypto,
  hexToBytes,
  InMemoryClipStore,
  InMemoryKeyProvider,
  InMemoryMediaStorage,
  RelayBlobTransport,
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
    _deviceID: string,
    _roomAuthToken: string
  ): Promise<SyncEnvelope[]> {
    return this.published.filter((env) => env.roomID === roomID);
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
});
