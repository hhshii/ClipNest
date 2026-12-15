import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import worker, {
  BLOB_TTL_MS,
  ClipRoom,
  ENVELOPE_TTL_MS,
  MAX_BLOB_BYTES,
  MAX_PAYLOAD_BYTES,
  MAX_RECENT_ENVELOPES,
  exceedsPayloadLimit,
  type Env,
} from "./index";

type EventHandler = (event: { data?: unknown; code?: number; reason?: string }) => void;

class MockWebSocket {
  public accepted = false;
  public closed = false;
  public closeCode: number | undefined;
  public closeReason: string | undefined;
  public readonly received: Array<string | ArrayBuffer> = [];
  public failNextSend = false;

  private peer: MockWebSocket | null = null;
  private readonly listeners = new Map<string, Set<EventHandler>>();

  link(peer: MockWebSocket): void {
    this.peer = peer;
  }

  accept(): void {
    this.accepted = true;
  }

  addEventListener(type: string, listener: EventHandler): void {
    let set = this.listeners.get(type);
    if (!set) {
      set = new Set();
      this.listeners.set(type, set);
    }
    set.add(listener);
  }

  removeEventListener(type: string, listener: EventHandler): void {
    this.listeners.get(type)?.delete(listener);
  }

  send(data: string | ArrayBuffer): void {
    if (this.closed) {
      throw new Error("WebSocket is closed");
    }
    if (this.failNextSend) {
      this.failNextSend = false;
      throw new Error("Simulated send failure");
    }
    if (!this.peer || this.peer.closed) {
      throw new Error("Peer WebSocket is closed");
    }
    this.peer.received.push(data);
    this.peer.dispatch("message", { data });
  }

  close(code = 1000, reason = ""): void {
    if (this.closed) return;
    this.closed = true;
    this.closeCode = code;
    this.closeReason = reason;
    if (this.peer && !this.peer.closed) {
      this.peer.closed = true;
      this.peer.closeCode = code;
      this.peer.closeReason = reason;
      this.peer.dispatch("close", { code, reason });
    }
  }

  private dispatch(type: string, event: { data?: unknown; code?: number; reason?: string }): void {
    const handlers = this.listeners.get(type);
    if (!handlers) return;
    for (const handler of [...handlers]) {
      handler(event);
    }
  }
}

class MockWebSocketPair {
  0: MockWebSocket;
  1: MockWebSocket;

  constructor() {
    const client = new MockWebSocket();
    const server = new MockWebSocket();
    client.link(server);
    server.link(client);
    this[0] = client;
    this[1] = server;
  }
}

type UpgradeResponse = Response & { webSocket: MockWebSocket };

const VALID_ROOM = "0123456789abcdef0123456789abcdef0123456789abcdef";

function createTestEnv(): { env: Env; rooms: Map<string, ClipRoom> } {
  const rooms = new Map<string, ClipRoom>();
  const namespace = {
    idFromName(name: string): DurableObjectId {
      return {
        name,
        toString: () => name,
        equals: (other: DurableObjectId) => other.toString() === name,
      } as DurableObjectId;
    },
    get(id: DurableObjectId): DurableObjectStub {
      const key = id.toString();
      let room = rooms.get(key);
      if (!room) {
        room = new ClipRoom({} as DurableObjectState);
        rooms.set(key, room);
      }
      return {
        fetch: (input: RequestInfo | URL, init?: RequestInit) => {
          const req = input instanceof Request ? input : new Request(input, init);
          return room.fetch(req);
        },
      } as unknown as DurableObjectStub;
    },
  } as unknown as DurableObjectNamespace;

  return { env: { CLIP_ROOM: namespace }, rooms };
}

async function connectDevice(
  env: Env,
  device: string,
  room: string = VALID_ROOM,
): Promise<{ response: UpgradeResponse; socket: MockWebSocket }> {
  const req = new Request(
    `https://relay.clipnest.test/ws?room=${encodeURIComponent(room)}&device=${encodeURIComponent(device)}`,
    {
      method: "GET",
      headers: { Upgrade: "websocket" },
    },
  );
  const res = (await worker.fetch(req, env)) as UpgradeResponse;
  expect(res.status).toBe(101);
  expect(res.webSocket).toBeInstanceOf(MockWebSocket);
  res.webSocket.accept();
  return { response: res, socket: res.webSocket };
}

describe("clipnest-relay worker & ClipRoom", () => {
  const originalWebSocketPair = (globalThis as Record<string, unknown>).WebSocketPair;
  const originalResponse = globalThis.Response;

  beforeAll(() => {
    (globalThis as Record<string, unknown>).WebSocketPair = MockWebSocketPair;

    const PatchedResponse = class extends originalResponse {
      constructor(
        body?: BodyInit | null,
        init?: ResponseInit & { webSocket?: MockWebSocket },
      ) {
        if (init?.status === 101 && init.webSocket) {
          const fake = Object.create(originalResponse.prototype) as UpgradeResponse;
          Object.defineProperties(fake, {
            status: { value: 101, enumerable: true },
            ok: { value: false, enumerable: true },
            headers: { value: new Headers(init.headers), enumerable: true },
            webSocket: { value: init.webSocket, enumerable: true },
          });
          return fake;
        }
        super(body, init);
      }
    };

    (globalThis as Record<string, unknown>).Response = PatchedResponse;
  });

  afterAll(() => {
    (globalThis as Record<string, unknown>).WebSocketPair = originalWebSocketPair;
    (globalThis as Record<string, unknown>).Response = originalResponse;
  });

  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date("2026-01-01T00:00:00.000Z"));
  });

  afterEach(() => {
    vi.useRealTimers();
  });

  describe("HTTP endpoints & parameter validation", () => {
    it("returns 200 JSON for GET /health", async () => {
      const { env } = createTestEnv();
      const res = await worker.fetch(new Request("https://relay.clipnest.test/health"), env);

      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({ ok: true, service: "clipnest-relay" });
    });

    it("returns 405 for non-GET /health and /ws, and 404 for unknown paths", async () => {
      const { env } = createTestEnv();

      const postHealth = await worker.fetch(
        new Request("https://relay.clipnest.test/health", { method: "POST" }),
        env,
      );
      expect(postHealth.status).toBe(405);

      const postWs = await worker.fetch(
        new Request(`https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=mac-1`, {
          method: "POST",
        }),
        env,
      );
      expect(postWs.status).toBe(405);

      const notFound = await worker.fetch(new Request("https://relay.clipnest.test/unknown"), env);
      expect(notFound.status).toBe(404);
    });

    it("rejects missing or invalid room/device query parameters with 400", async () => {
      const { env } = createTestEnv();
      const invalidUrls = [
        "https://relay.clipnest.test/ws",
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}`,
        "https://relay.clipnest.test/ws?device=mac-1",
        "https://relay.clipnest.test/ws?room=short&device=mac-1",
        "https://relay.clipnest.test/ws?room=zzzzzzzzzzzzzzzz&device=mac-1",
        `https://relay.clipnest.test/ws?room=${"a".repeat(65)}&device=mac-1`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=%20%20%20`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=bad%20device`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=${"d".repeat(129)}`,
      ];

      for (const url of invalidUrls) {
        const res = await worker.fetch(
          new Request(url, { headers: { Upgrade: "websocket" } }),
          env,
        );
        expect(res.status, `expected 400 for ${url}`).toBe(400);
      }
    });

    it("rejects /ws without WebSocket Upgrade header with 426", async () => {
      const { env } = createTestEnv();
      const res = await worker.fetch(
        new Request(`https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=mac-1`),
        env,
      );
      expect(res.status).toBe(426);
    });

    it("routes case-insensitive hex room IDs to the same Durable Object room", async () => {
      const { env, rooms } = createTestEnv();
      const { socket: a } = await connectDevice(env, "mac-1", VALID_ROOM.toUpperCase());
      const { socket: b } = await connectDevice(env, "iphone-1", VALID_ROOM.toLowerCase());

      expect(rooms.size).toBe(1);
      a.send('{"ciphertext":"abc"}');
      expect(b.received).toEqual(['{"ciphertext":"abc"}']);
    });
  });

  describe("multi-device broadcast", () => {
    it("broadcasts binary and text ciphertext from Device A to Device B without echoing to A", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");
      const { socket: deviceC } = await connectDevice(env, "ipad-1");

      const binaryEnvelope = new Uint8Array([1, 2, 3, 4, 255]).buffer;
      deviceA.send(binaryEnvelope);

      const textEnvelope = JSON.stringify({
        version: 1,
        messageID: "550e8400-e29b-41d4-a716-446655440000",
        roomID: VALID_ROOM,
        senderDeviceID: "mac-1",
        ciphertext: "Y2lwaGVydGV4dA==",
      });
      deviceA.send(textEnvelope);

      // Sender receives no echo.
      expect(deviceA.received).toHaveLength(0);

      // Both peers receive both frames in order.
      for (const peer of [deviceB, deviceC]) {
        expect(peer.received).toHaveLength(2);
        expect(peer.received[0]).toBeInstanceOf(ArrayBuffer);
        expect(new Uint8Array(peer.received[0] as ArrayBuffer)).toEqual(
          new Uint8Array([1, 2, 3, 4, 255]),
        );
        expect(peer.received[1]).toBe(textEnvelope);
      }
    });

    it("removes disconnected peers cleanly and continues broadcasting to remaining peers", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");
      const { socket: deviceC } = await connectDevice(env, "ipad-1");

      deviceB.close(1000, "going away");
      deviceA.send('{"ciphertext":"after-close"}');

      expect(deviceB.received).toHaveLength(0);
      expect(deviceC.received).toEqual(['{"ciphertext":"after-close"}']);
    });
  });

  describe("hot-cache replay & TTL pruning", () => {
    it("replays recent cached frames to a late-connecting device and skips self-originated frames", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");

      const frame1 = new Uint8Array([10, 20, 30]).buffer;
      const frame2 = '{"ciphertext":"second-frame"}';
      deviceA.send(frame1);
      deviceA.send(frame2);

      // Device C connects later (e.g. iOS waking up) and receives cached frames.
      const { socket: deviceC } = await connectDevice(env, "iphone-1");
      expect(deviceC.received).toHaveLength(2);
      expect(new Uint8Array(deviceC.received[0] as ArrayBuffer)).toEqual(
        new Uint8Array([10, 20, 30]),
      );
      expect(deviceC.received[1]).toBe(frame2);

      // Device A reconnecting does not receive its own cached frames echoed back.
      deviceA.close();
      const { socket: deviceAReconnected } = await connectDevice(env, "mac-1");
      expect(deviceAReconnected.received).toHaveLength(0);
    });

    it("caps the hot cache to MAX_RECENT_ENVELOPES (20) most recent items", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");

      const totalSent = MAX_RECENT_ENVELOPES + 5;
      for (let i = 1; i <= totalSent; i++) {
        deviceA.send(`{"seq":${i}}`);
      }

      const { socket: deviceC } = await connectDevice(env, "iphone-1");
      expect(deviceC.received).toHaveLength(MAX_RECENT_ENVELOPES);
      expect(deviceC.received[0]).toBe('{"seq":6}');
      expect(deviceC.received[MAX_RECENT_ENVELOPES - 1]).toBe(`{"seq":${totalSent}}`);
    });

    it("prunes expired frames (> 10-minute TTL) so they are not replayed", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");

      deviceA.send('{"ciphertext":"old-frame"}');

      // Advance 9 minutes: still fresh.
      vi.advanceTimersByTime(ENVELOPE_TTL_MS - 60_000);
      deviceA.send('{"ciphertext":"fresh-frame"}');

      // Advance another 2 minutes: old-frame is now 11 minutes old (expired), fresh-frame is 2 minutes old.
      vi.advanceTimersByTime(2 * 60_000);

      const { socket: deviceC } = await connectDevice(env, "iphone-1");
      expect(deviceC.received).toEqual(['{"ciphertext":"fresh-frame"}']);

      // Advance past TTL for fresh-frame too.
      vi.advanceTimersByTime(ENVELOPE_TTL_MS);

      const { socket: deviceD } = await connectDevice(env, "ipad-1");
      expect(deviceD.received).toHaveLength(0);
    });
  });

  describe("JSON keepalive ping/pong", () => {
    it("replies with pong to text and binary ping without broadcasting or caching", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");

      deviceA.send('{"type":"ping"}');
      const pingBytes = new TextEncoder().encode('  { "type" : "ping" }  ');
      const pingBuffer = new ArrayBuffer(pingBytes.byteLength);
      new Uint8Array(pingBuffer).set(pingBytes);
      deviceA.send(pingBuffer);

      expect(deviceA.received).toEqual(['{"type":"pong"}', '{"type":"pong"}']);
      expect(deviceB.received).toHaveLength(0);

      // Late-connecting device should not receive any ping/pong frames from hot cache.
      const { socket: deviceC } = await connectDevice(env, "ipad-1");
      expect(deviceC.received).toHaveLength(0);
    });
  });

  describe("payload size validation (5 MiB limit)", () => {
    it("rejects oversized binary payloads (> 5 MiB) cleanly without broadcasting or caching", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");

      const oversizedBinary = new Uint8Array(MAX_PAYLOAD_BYTES + 1).buffer;
      deviceA.send(oversizedBinary);

      expect(deviceA.received).toHaveLength(1);
      expect(JSON.parse(deviceA.received[0] as string)).toEqual({
        type: "error",
        code: "payload_too_large",
        message: `Payload exceeds maximum allowed size of ${MAX_PAYLOAD_BYTES} bytes`,
        maxBytes: MAX_PAYLOAD_BYTES,
      });
      expect(deviceA.closed).toBe(true);
      expect(deviceA.closeCode).toBe(1009);
      expect(deviceB.received).toHaveLength(0);

      const { socket: deviceC } = await connectDevice(env, "ipad-1");
      expect(deviceC.received).toHaveLength(0);
    });

    it("rejects oversized ASCII and multi-byte UTF-8 string payloads (> 5 MiB)", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");

      // Oversized ASCII string (> 5 MiB) fast-path check.
      const oversizedAscii = "a".repeat(MAX_PAYLOAD_BYTES + 1);
      expect(exceedsPayloadLimit(oversizedAscii)).toBe(true);
      deviceA.send(oversizedAscii);
      expect(deviceA.received).toHaveLength(1);
      expect(JSON.parse(deviceA.received[0] as string).code).toBe("payload_too_large");
      expect(deviceA.closed).toBe(true);
      expect(deviceA.closeCode).toBe(1009);
      expect(deviceB.received).toHaveLength(0);

      // Multi-byte UTF-8: each '中' is 1 UTF-16 code unit but 3 UTF-8 bytes.
      // 2,000,000 chars -> length < 5 MiB, but UTF-8 size = 6,000,000 bytes > 5 MiB.
      const { socket: deviceA2 } = await connectDevice(env, "mac-2");
      const oversizedUtf8 = "中".repeat(2_000_000);
      expect(oversizedUtf8.length).toBeLessThan(MAX_PAYLOAD_BYTES);
      expect(exceedsPayloadLimit(oversizedUtf8)).toBe(true);

      deviceA2.send(oversizedUtf8);
      expect(deviceA2.received).toHaveLength(1);
      expect(JSON.parse(deviceA2.received[0] as string).code).toBe("payload_too_large");
      expect(deviceA2.closed).toBe(true);
      expect(deviceA2.closeCode).toBe(1009);
      expect(deviceB.received).toHaveLength(0);
    });

    it("accepts payloads exactly at the 5 MiB boundary", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");

      const exactLimit = new Uint8Array(MAX_PAYLOAD_BYTES).buffer;
      deviceA.send(exactLimit);

      expect(deviceA.closed).toBe(false);
      expect(deviceA.received).toHaveLength(0);
      expect(deviceB.received).toHaveLength(1);
      expect((deviceB.received[0] as ArrayBuffer).byteLength).toBe(MAX_PAYLOAD_BYTES);
    });
  });

  describe("encrypted media blob storage (/blob) & HTTP /publish", () => {
    it("uploads, downloads, and expires encrypted media blobs via PUT/GET /blob/:room/:blobID", async () => {
      const { env } = createTestEnv();
      const blobID = "12345678-1234-1234-1234-123456789abc";
      const payload = new Uint8Array(700 * 1024);
      for (let i = 0; i < payload.length; i++) payload[i] = i & 0xff;

      const putRes = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "PUT",
          body: payload,
        }),
        env
      );
      expect(putRes.status).toBe(200);
      const putJson = (await putRes.json()) as { ok: boolean; bytes: number };
      expect(putJson.ok).toBe(true);
      expect(putJson.bytes).toBe(payload.byteLength);

      const getRes = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "GET",
        }),
        env
      );
      expect(getRes.status).toBe(200);
      const downloaded = new Uint8Array(await getRes.arrayBuffer());
      expect(downloaded.byteLength).toBe(payload.byteLength);
      expect(downloaded[0]).toBe(payload[0]);
      expect(downloaded[downloaded.length - 1]).toBe(payload[payload.length - 1]);

      // Advance past BLOB_TTL_MS -> blob expires and returns 404.
      vi.advanceTimersByTime(BLOB_TTL_MS + 1000);
      const expiredRes = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "GET",
        }),
        env
      );
      expect(expiredRes.status).toBe(404);
    });

    it("rejects blobs exceeding MAX_BLOB_BYTES with 413", async () => {
      const { env } = createTestEnv();
      const blobID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
      const res = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "PUT",
          headers: { "content-length": String(MAX_BLOB_BYTES + 1) },
          body: new Uint8Array(16),
        }),
        env
      );
      expect(res.status).toBe(413);
    });

    it("broadcasts HTTP POST /publish frames to connected peers and caches for late joiners", async () => {
      const { env } = createTestEnv();
      const { socket: mac } = await connectDevice(env, "mac-1");

      const frame = new TextEncoder().encode(JSON.stringify({ envelope: "encrypted-video-pointer" }));
      const publishRes = await worker.fetch(
        new Request(`https://relay.example/publish?room=${VALID_ROOM}&device=share-ext-1`, {
          method: "POST",
          body: frame,
        }),
        env
      );
      expect(publishRes.status).toBe(200);
      expect(mac.received).toHaveLength(1);

      const { socket: ipad } = await connectDevice(env, "ipad-1");
      expect(ipad.received).toHaveLength(1);

      // GET /recent returns cached envelopes for another device and skips sender's own frames.
      const recentForIpad = await worker.fetch(
        new Request(`https://relay.example/recent?room=${VALID_ROOM}&device=ipad-1`),
        env
      );
      expect(recentForIpad.status).toBe(200);
      const recentJson = (await recentForIpad.json()) as { ok: boolean; envelopes: Array<{ envelope: string }> };
      expect(recentJson.ok).toBe(true);
      expect(recentJson.envelopes).toHaveLength(1);
      expect(recentJson.envelopes[0].envelope).toBe("encrypted-video-pointer");

      const recentForSender = await worker.fetch(
        new Request(`https://relay.example/recent?room=${VALID_ROOM}&device=share-ext-1`),
        env
      );
      const senderJson = (await recentForSender.json()) as { ok: boolean; envelopes: unknown[] };
      expect(senderJson.envelopes).toHaveLength(0);
    });
  });
});
