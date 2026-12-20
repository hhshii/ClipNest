import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import {
  base64ToBytes,
  ClipContentKind,
  compareHLCTimestamps,
  computeClipHash,
  createClipItem,
  E2EECrypto,
  hexToBytes,
  HybridLogicalClock,
  InMemoryClipStore,
  InMemoryKeyProvider,
  isDeletedClipItem,
  isExcludedSecretText,
  matchesMediaHash,
  SyncCoordinator,
  WebCryptoEngine,
} from '../entry/src/main/ets/core';

interface SyncConsistencyVectors {
  version: number;
  hashVectors: Array<{
    name: string;
    kind: ClipContentKind;
    text?: string;
    payloadBase64?: string;
    expectedContentHash: string;
  }>;
  mediaHashMatchVectors: Array<{
    name: string;
    kind: ClipContentKind;
    text?: string;
    contentHash: string;
    payloadBase64: string;
    expectedMatch: boolean;
  }>;
  secretExclusionVectors: {
    excluded: string[];
    allowed: string[];
  };
  hlcOrderVectors: Array<{
    name: string;
    lhs: string;
    rhs: string;
    expectedSign: number;
  }>;
  convergenceScenarios: Array<{
    name: string;
    description: string;
    events: Record<
      string,
      {
        id: string;
        kind: ClipContentKind;
        text?: string;
        contentHash: string;
        originDeviceID: string;
        originDeviceName: string;
        isPinned: boolean;
        tags: string[];
        remoteBlobID?: string;
        createdOffsetSec: number;
        updatedOffsetSec: number;
        deletedOffsetSec?: number;
        hlcTimestamp?: string;
      }
    >;
    permutations: string[][];
    expectedActive: Array<{
      id: string;
      originDeviceID: string;
      originDeviceName: string;
      isPinned: boolean;
      tags: string[];
      remoteBlobID?: string;
      createdOffsetSec: number;
    }>;
    expectedDeletedIDs?: string[];
  }>;
}

const VECTORS_PATH = resolve(import.meta.dir, '../../../docs/sync-consistency-vectors.json');
const VECTORS = JSON.parse(readFileSync(VECTORS_PATH, 'utf8')) as SyncConsistencyVectors;

describe('Cross-Platform Sync Consistency Vectors (HarmonyOS)', () => {
  test('contentHash, OCR media hash fallback, secret exclusions, and HLC order match shared vectors', () => {
    expect(VECTORS.version).toBe(1);

    for (const hv of VECTORS.hashVectors) {
      const payload = hv.payloadBase64 ? base64ToBytes(hv.payloadBase64) : undefined;
      expect(computeClipHash(hv.kind, hv.text, payload)).toBe(hv.expectedContentHash);
    }

    for (const mv of VECTORS.mediaHashMatchVectors) {
      const payload = base64ToBytes(mv.payloadBase64);
      const item = createClipItem({
        kind: mv.kind,
        text: mv.text,
        contentHash: mv.contentHash,
        originDeviceID: 'dev-a',
        originDeviceName: 'Mac',
      });
      expect(matchesMediaHash(item, payload)).toBe(mv.expectedMatch);
    }

    for (const text of VECTORS.secretExclusionVectors.excluded) {
      expect(isExcludedSecretText(text)).toBe(true);
    }
    for (const text of VECTORS.secretExclusionVectors.allowed) {
      expect(isExcludedSecretText(text)).toBe(false);
    }

    for (const hv of VECTORS.hlcOrderVectors) {
      expect(compareHLCTimestamps(hv.lhs, hv.rhs)).toBe(hv.expectedSign);
    }
  });

  test('all convergence scenarios converge identically under every permutation', async () => {
    const baseMs = Math.floor(Date.now() / 1000) * 1000 - 600_000;
    const now = new Date(baseMs + 600_000);

    for (const sc of VECTORS.convergenceScenarios) {
      for (const perm of sc.permutations) {
        const store = new InMemoryClipStore([], 200);
        for (const key of perm) {
          const ev = sc.events[key];
          const item = createClipItem({
            id: ev.id,
            kind: ev.kind,
            text: ev.text,
            remoteBlobID: ev.remoteBlobID,
            contentHash: ev.contentHash,
            originDeviceID: ev.originDeviceID,
            originDeviceName: ev.originDeviceName,
            isPinned: ev.isPinned,
            tags: ev.tags,
            createdAt: new Date(baseMs + ev.createdOffsetSec * 1000),
            updatedAt: new Date(baseMs + ev.updatedOffsetSec * 1000),
            deletedAt:
              ev.deletedOffsetSec !== undefined
                ? new Date(baseMs + ev.deletedOffsetSec * 1000)
                : undefined,
            hlcTimestamp: ev.hlcTimestamp,
          });
          await store.upsert(item, now);
        }

        const actual = await store.list(undefined, undefined, false, now);
        expect(actual.length).toBe(sc.expectedActive.length);

        for (let i = 0; i < sc.expectedActive.length; i++) {
          const exp = sc.expectedActive[i];
          const got = actual[i];
          expect(got.id.toLowerCase()).toBe(exp.id.toLowerCase());
          expect(got.originDeviceID).toBe(exp.originDeviceID);
          expect(got.originDeviceName).toBe(exp.originDeviceName);
          expect(got.isPinned).toBe(exp.isPinned);
          expect(got.tags).toEqual(exp.tags);
          expect(got.remoteBlobID).toBe(exp.remoteBlobID);
          expect(got.createdAt.getTime()).toBe(baseMs + exp.createdOffsetSec * 1000);
        }

        for (const delID of sc.expectedDeletedIDs ?? []) {
          expect(await store.item(delID, false, now)).toBeUndefined();
          const tomb = await store.item(delID, true, now);
          expect(tomb).toBeDefined();
          expect(isDeletedClipItem(tomb!)).toBe(true);
        }
      }
    }
  });

  test('coordinator applies remote tombstone for own item and prevents stale resurrection', async () => {
    const engine = new WebCryptoEngine();
    const keyBytes = hexToBytes('d4b1db4faa25f3be3979a03d888fbb420d0bce5ef688e7b470e83f401bb84c40');
    const cryptoA = new E2EECrypto(new InMemoryKeyProvider(keyBytes, engine), engine);
    const cryptoB = new E2EECrypto(new InMemoryKeyProvider(keyBytes, engine), engine);

    const storeA = new InMemoryClipStore();
    const coordA = new SyncCoordinator({
      deviceID: 'harmony-a',
      deviceName: 'Mate 70',
      store: storeA,
      crypto: cryptoA,
    });
    await coordA.start();

    const report = await coordA.captureLocalText('Delete me from Mac');
    expect((await storeA.list()).length).toBe(1);

    const now = new Date();
    const later = new Date(now.getTime() + 2_000);
    const tombstone = createClipItem({
      id: report.item.id,
      kind: 'text',
      contentHash: report.item.contentHash,
      originDeviceID: report.item.originDeviceID,
      originDeviceName: report.item.originDeviceName,
      isPinned: false,
      tags: [],
      createdAt: report.item.createdAt,
      updatedAt: later,
      deletedAt: later,
      hlcTimestamp: new HybridLogicalClock('mac-b').tick(later),
    });
    const tombEnv = await cryptoB.seal(tombstone, 'mac-b');
    const handled = await coordA.handleIncoming(tombEnv, 'relay');
    expect(handled).toBeDefined();
    expect(isDeletedClipItem(handled!)).toBe(true);
    expect((await storeA.list()).length).toBe(0);

    // Stale replay of original must NOT resurrect the deleted item
    const staleEnv = await cryptoB.seal(report.item, 'mac-b');
    expect(await coordA.handleIncoming(staleEnv, 'lan')).toBeUndefined();
    expect((await storeA.list()).length).toBe(0);

    await coordA.stop();
  });

  test('coordinator togglePinAndSync converges back to origin device and preserves local media', async () => {
    const engine = new WebCryptoEngine();
    const keyBytes = hexToBytes('d4b1db4faa25f3be3979a03d888fbb420d0bce5ef688e7b470e83f401bb84c40');
    const cryptoA = new E2EECrypto(new InMemoryKeyProvider(keyBytes, engine), engine);
    const cryptoB = new E2EECrypto(new InMemoryKeyProvider(keyBytes, engine), engine);

    const storeA = new InMemoryClipStore();
    const storeB = new InMemoryClipStore();
    const sentFromA: Array<import('../entry/src/main/ets/core').SyncEnvelope> = [];
    const sentFromB: Array<import('../entry/src/main/ets/core').SyncEnvelope> = [];

    const makeMock = (out: Array<import('../entry/src/main/ets/core').SyncEnvelope>) => ({
      channel: 'lan' as const,
      async start() {},
      async stop() {},
      async isAvailable() {
        return true;
      },
      async send(env: import('../entry/src/main/ets/core').SyncEnvelope) {
        out.push(env);
      },
      setOnEnvelope() {},
    });

    const coordA = new SyncCoordinator({
      deviceID: 'harmony-a',
      deviceName: 'Mate 70',
      store: storeA,
      crypto: cryptoA,
      lanTransport: makeMock(sentFromA),
    });
    const coordB = new SyncCoordinator({
      deviceID: 'mac-b',
      deviceName: 'Mac B',
      store: storeB,
      crypto: cryptoB,
      lanTransport: makeMock(sentFromB),
    });
    await coordA.start();
    await coordB.start();

    const imgBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);
    const cap = await coordA.captureLocalMedia('image', imgBytes, 'image/png', 'pic.png');
    const localMediaA = cap.item.localMediaFileName;
    expect(localMediaA).toBeDefined();
    expect(sentFromA.length).toBe(1);

    await coordB.handleIncoming(sentFromA[0], 'lan');

    // Device B pins A's image
    const pinnedB = await coordB.togglePinAndSync(cap.item.id);
    expect(pinnedB?.isPinned).toBe(true);
    const pinEnv = sentFromB[sentFromB.length - 1];
    expect(pinEnv.isBackfill).toBe(true);

    const appliedPinA = await coordA.handleIncoming(pinEnv, 'lan');
    expect(appliedPinA?.isPinned).toBe(true);
    expect(appliedPinA?.originDeviceID).toBe('harmony-a');
    expect(appliedPinA?.localMediaFileName).toBe(localMediaA);

    // Device B unpins in the same second -> HLC advances -> A converges unpinned
    const unpinnedB = await coordB.togglePinAndSync(cap.item.id);
    expect(unpinnedB?.isPinned).toBe(false);
    const unpinEnv = sentFromB[sentFromB.length - 1];
    const appliedUnpinA = await coordA.handleIncoming(unpinEnv, 'lan');
    expect(appliedUnpinA?.isPinned).toBe(false);
    expect(appliedUnpinA?.localMediaFileName).toBe(localMediaA);

    await coordA.stop();
    await coordB.stop();
  });
});
