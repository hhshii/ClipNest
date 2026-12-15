import { afterAll, afterEach, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import worker, {
  APP_TOKEN_HEADER,
  BLOB_TTL_MS,
  ClipRoom,
  ENVELOPE_TTL_MS,
  MAX_BLOB_BYTES,
  MAX_PAYLOAD_BYTES,
  MAX_PUBLISH_PER_MIN,
  MAX_RECENT_ENVELOPES,
  MAX_ROOM_BLOBS,
  MAX_SOCKETS_PER_ROOM,
  ROOM_AUTH_HEADER,
  deriveExpectedRoomID,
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
  private attachment: unknown = null;
  private readonly listeners = new Map<string, Set<EventHandler>>();

  link(peer: MockWebSocket): void {
    this.peer = peer;
  }

  accept(): void {
    this.accepted = true;
  }

  serializeAttachment(value: unknown): void {
    this.attachment = value;
  }

  deserializeAttachment(): unknown {
    return this.attachment;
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

const VALID_AUTH = "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90";
const WRONG_AUTH = "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff";
let VALID_ROOM = "";

interface MockRoomHarness {
  room: ClipRoom;
  scheduledAlarms: number[];
}

function createTestEnv(options?: { hibernation?: boolean; appToken?: string }): {
  env: Env;
  rooms: Map<string, MockRoomHarness>;
} {
  const rooms = new Map<string, MockRoomHarness>();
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
      let harness = rooms.get(key);
      if (!harness) {
        const scheduledAlarms: number[] = [];
        const hibernated = new Map<MockWebSocket, string[]>();
        const mockState: Record<string, unknown> = {
          storage: {
            setAlarm: async (ts: number) => {
              scheduledAlarms.push(ts);
            },
          },
        };
        if (options?.hibernation) {
          mockState.acceptWebSocket = (ws: MockWebSocket, tags: string[] = []) => {
            ws.accept();
            hibernated.set(ws, tags);
            ws.addEventListener("message", (ev) => {
              if (typeof ev.data === "string" || ev.data instanceof ArrayBuffer) {
                void harness!.room.webSocketMessage(ws as unknown as WebSocket, ev.data);
              }
            });
            ws.addEventListener("close", () => {
              hibernated.delete(ws);
              void harness!.room.webSocketClose(ws as unknown as WebSocket);
            });
          };
          mockState.getWebSockets = () =>
            Array.from(hibernated.keys()).filter((ws) => !ws.closed);
          mockState.getTags = (ws: MockWebSocket) => hibernated.get(ws) ?? [];
        }
        const room = new ClipRoom(mockState as unknown as DurableObjectState);
        harness = { room, scheduledAlarms };
        rooms.set(key, harness);
      }
      return {
        fetch: (input: RequestInfo | URL, init?: RequestInit) => {
          const req = input instanceof Request ? input : new Request(input, init);
          return harness!.room.fetch(req);
        },
      } as unknown as DurableObjectStub;
    },
  } as unknown as DurableObjectNamespace;

  const env: Env = {
    CLIP_ROOM: namespace,
    ...(options?.appToken ? { RELAY_APP_TOKEN: options.appToken } : {}),
  };
  return { env, rooms };
}

async function connectDevice(
  env: Env,
  device: string,
  room: string = VALID_ROOM,
  auth: string = VALID_AUTH,
): Promise<{ response: UpgradeResponse; socket: MockWebSocket }> {
  const req = new Request(
    `https://relay.clipnest.test/ws?room=${encodeURIComponent(room)}&device=${encodeURIComponent(device)}`,
    {
      method: "GET",
      headers: {
        Upgrade: "websocket",
        [ROOM_AUTH_HEADER]: auth,
      },
    },
  );
  const res = (await worker.fetch(req, env)) as UpgradeResponse;
  expect(res.status).toBe(101);
  expect(res.webSocket).toBeInstanceOf(MockWebSocket);
  res.webSocket.accept();
  return { response: res, socket: res.webSocket };
}

async function flushMicrotasks(): Promise<void> {
  await Promise.resolve();
  await Promise.resolve();
  await Promise.resolve();
}

describe("clipnest-relay worker & ClipRoom", () => {
  const originalWebSocketPair = (globalThis as Record<string, unknown>).WebSocketPair;
  const originalResponse = globalThis.Response;

  beforeAll(async () => {
    VALID_ROOM = await deriveExpectedRoomID(VALID_AUTH);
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

  describe("HTTP endpoints, parameter validation & stateless room auth", () => {
    it("returns 200 JSON with capabilities for GET /health", async () => {
      const { env } = createTestEnv();
      const res = await worker.fetch(new Request("https://relay.clipnest.test/health"), env);

      expect(res.status).toBe(200);
      expect(await res.json()).toEqual({
        ok: true,
        service: "clipnest-relay",
        hibernation: true,
        authMode: "stateless-sha256",
        storageMode: "sqlite-stream",
        maxPayloadBytes: MAX_PAYLOAD_BYTES,
        maxBlobBytes: MAX_BLOB_BYTES,
      });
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
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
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
        "https://relay.clipnest.test/ws?room=zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz&device=mac-1",
        `https://relay.clipnest.test/ws?room=${"a".repeat(65)}&device=mac-1`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=%20%20%20`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=bad%20device`,
        `https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=${"d".repeat(129)}`,
      ];

      for (const url of invalidUrls) {
        const res = await worker.fetch(
          new Request(url, { headers: { Upgrade: "websocket", [ROOM_AUTH_HEADER]: VALID_AUTH } }),
          env,
        );
        expect(res.status, `expected 400 for ${url}`).toBe(400);
      }
    });

    it("verifies stateless SHA-256 room auth at Worker edge without creating DOs on forged rooms", async () => {
      const { env, rooms } = createTestEnv();

      // Missing header -> 401 and zero DOs instantiated.
      const missingRes = await worker.fetch(
        new Request(`https://relay.clipnest.test/recent?room=${VALID_ROOM}&device=mac-1`),
        env,
      );
      expect(missingRes.status).toBe(401);
      expect(rooms.size).toBe(0);

      // Query-string auth is NOT accepted (header-only prevents URL log leakage).
      const queryOnly = await worker.fetch(
        new Request(`https://relay.clipnest.test/recent?room=${VALID_ROOM}&device=mac-1&auth=${VALID_AUTH}`),
        env,
      );
      expect(queryOnly.status).toBe(401);
      expect(rooms.size).toBe(0);

      // Forged / mismatched auth token on unclaimed room -> 401, cannot TOFU-capture room!
      const forgedWs = await worker.fetch(
        new Request(`https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=evil`, {
          headers: { Upgrade: "websocket", [ROOM_AUTH_HEADER]: WRONG_AUTH },
        }),
        env,
      );
      expect(forgedWs.status).toBe(401);
      expect(rooms.size).toBe(0);

      // Legitimate owner still succeeds after attempted capture.
      await connectDevice(env, "mac-1", VALID_ROOM, VALID_AUTH);
      expect(rooms.size).toBe(1);
    });

    it("enforces optional RELAY_APP_TOKEN when configured", async () => {
      const { env } = createTestEnv({ appToken: "secret-app-gate" });

      const unauth = await worker.fetch(
        new Request(`https://relay.clipnest.test/recent?room=${VALID_ROOM}&device=mac-1`, {
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
        }),
        env,
      );
      expect(unauth.status).toBe(401);

      const auth = await worker.fetch(
        new Request(`https://relay.clipnest.test/recent?room=${VALID_ROOM}&device=mac-1`, {
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH, [APP_TOKEN_HEADER]: "secret-app-gate" },
        }),
        env,
      );
      expect(auth.status).toBe(200);
    });

    it("rejects /ws without WebSocket Upgrade header with 426", async () => {
      const { env } = createTestEnv();
      const res = await worker.fetch(
        new Request(`https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=mac-1`, {
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
        }),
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
      await flushMicrotasks();
      expect(b.received).toEqual(['{"ciphertext":"abc"}']);
    });
  });

  describe("multi-device broadcast & WebSocket Hibernation", () => {
    it("broadcasts binary and text ciphertext across Hibernation sockets without echo", async () => {
      const { env } = createTestEnv({ hibernation: true });
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");
      const { socket: deviceC } = await connectDevice(env, "ipad-1");

      const binaryEnvelope = new Uint8Array([1, 2, 3, 4, 255]).buffer;
      deviceA.send(binaryEnvelope);
      await flushMicrotasks();

      const textEnvelope = JSON.stringify({
        version: 1,
        messageID: "550e8400-e29b-41d4-a716-446655440000",
        roomID: VALID_ROOM,
        senderDeviceID: "mac-1",
        ciphertext: "Y2lwaGVydGV4dA==",
      });
      deviceA.send(textEnvelope);
      await flushMicrotasks();

      expect(deviceA.received).toHaveLength(0);
      for (const peer of [deviceB, deviceC]) {
        expect(peer.received).toHaveLength(2);
        expect(peer.received[0]).toBeInstanceOf(ArrayBuffer);
        expect(new Uint8Array(peer.received[0] as ArrayBuffer)).toEqual(
          new Uint8Array([1, 2, 3, 4, 255]),
        );
        expect(peer.received[1]).toBe(textEnvelope);
      }
    });

    it("replaces stale sockets for the same deviceID and caps distinct sockets at MAX_SOCKETS_PER_ROOM", async () => {
      const { env } = createTestEnv({ hibernation: true });
      const { socket: firstMac } = await connectDevice(env, "mac-1");
      const { socket: secondMac } = await connectDevice(env, "mac-1");
      expect(firstMac.closed).toBe(true);
      expect(secondMac.closed).toBe(false);

      for (let i = 2; i <= MAX_SOCKETS_PER_ROOM; i++) {
        await connectDevice(env, `device-${i}`);
      }

      const overflowRes = await worker.fetch(
        new Request(`https://relay.clipnest.test/ws?room=${VALID_ROOM}&device=overflow-device`, {
          headers: { Upgrade: "websocket", [ROOM_AUTH_HEADER]: VALID_AUTH },
        }),
        env,
      );
      expect(overflowRes.status).toBe(429);
    });

    it("removes disconnected peers cleanly and continues broadcasting to remaining peers", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");
      const { socket: deviceC } = await connectDevice(env, "ipad-1");

      deviceB.close(1000, "going away");
      deviceA.send('{"ciphertext":"after-close"}');
      await flushMicrotasks();

      expect(deviceB.received).toHaveLength(0);
      expect(deviceC.received).toEqual(['{"ciphertext":"after-close"}']);
    });
  });

  describe("hot-cache replay, TTL pruning & alarm() cleanup", () => {
    it("replays recent cached frames to a late-connecting device and skips self-originated frames", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");

      const frame1 = new Uint8Array([10, 20, 30]).buffer;
      const frame2 = '{"ciphertext":"second-frame"}';
      deviceA.send(frame1);
      deviceA.send(frame2);
      await flushMicrotasks();

      const { socket: deviceC } = await connectDevice(env, "iphone-1");
      expect(deviceC.received).toHaveLength(2);
      expect(new Uint8Array(deviceC.received[0] as ArrayBuffer)).toEqual(
        new Uint8Array([10, 20, 30]),
      );
      expect(deviceC.received[1]).toBe(frame2);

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
      await flushMicrotasks();

      const { socket: deviceC } = await connectDevice(env, "iphone-1");
      expect(deviceC.received).toHaveLength(MAX_RECENT_ENVELOPES);
      expect(deviceC.received[0]).toBe('{"seq":6}');
      expect(deviceC.received[MAX_RECENT_ENVELOPES - 1]).toBe(`{"seq":${totalSent}}`);
    });

    it("schedules DO alarm() and purges expired frames & blobs automatically", async () => {
      const { env, rooms } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");

      deviceA.send('{"ciphertext":"old-frame"}');
      await flushMicrotasks();

      const harness = rooms.get(VALID_ROOM)!;
      expect(harness.scheduledAlarms.length).toBeGreaterThan(0);

      vi.advanceTimersByTime(ENVELOPE_TTL_MS + 1000);
      await harness.room.alarm();

      const { socket: deviceC } = await connectDevice(env, "iphone-1");
      expect(deviceC.received).toHaveLength(0);
    });
  });

  describe("JSON keepalive ping/pong & payload size validation", () => {
    it("replies with pong to text and binary ping without broadcasting or caching", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");

      deviceA.send('{"type":"ping"}');
      const pingBytes = new TextEncoder().encode('  { "type" : "ping" }  ');
      const pingBuffer = new ArrayBuffer(pingBytes.byteLength);
      new Uint8Array(pingBuffer).set(pingBytes);
      deviceA.send(pingBuffer);
      await flushMicrotasks();

      expect(deviceA.received).toEqual(['{"type":"pong"}', '{"type":"pong"}']);
      expect(deviceB.received).toHaveLength(0);
    });

    it("rejects oversized binary & multi-byte UTF-8 payloads (> 1.5 MiB)", async () => {
      const { env } = createTestEnv();
      const { socket: deviceA } = await connectDevice(env, "mac-1");
      const { socket: deviceB } = await connectDevice(env, "iphone-1");

      const oversizedBinary = new Uint8Array(MAX_PAYLOAD_BYTES + 1).buffer;
      deviceA.send(oversizedBinary);
      await flushMicrotasks();

      expect(deviceA.received).toHaveLength(1);
      expect(JSON.parse(deviceA.received[0] as string).code).toBe("payload_too_large");
      expect(deviceA.closed).toBe(true);
      expect(deviceA.closeCode).toBe(1009);
      expect(deviceB.received).toHaveLength(0);

      const oversizedUtf8 = "中".repeat(600_000);
      expect(exceedsPayloadLimit(oversizedUtf8)).toBe(true);
    });
  });

  describe("encrypted media blob storage (/blob), quotas & rate limiting", () => {
    it("uploads, downloads, and expires encrypted media blobs via PUT/GET /blob/:room/:blobID", async () => {
      const { env } = createTestEnv();
      const blobID = "12345678-1234-1234-1234-123456789abc";
      const payload = new Uint8Array(700 * 1024);
      for (let i = 0; i < payload.length; i++) payload[i] = i & 0xff;

      const putRes = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "PUT",
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
          body: payload,
        }),
        env,
      );
      expect(putRes.status).toBe(200);
      const putJson = (await putRes.json()) as { ok: boolean; bytes: number };
      expect(putJson.ok).toBe(true);
      expect(putJson.bytes).toBe(payload.byteLength);

      const getRes = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "GET",
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
        }),
        env,
      );
      expect(getRes.status).toBe(200);
      const downloaded = new Uint8Array(await getRes.arrayBuffer());
      expect(downloaded.byteLength).toBe(payload.byteLength);
      expect(downloaded[0]).toBe(payload[0]);
      expect(downloaded[downloaded.length - 1]).toBe(payload[downloaded.length - 1]);

      vi.advanceTimersByTime(BLOB_TTL_MS + 1000);
      const expiredRes = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "GET",
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
        }),
        env,
      );
      expect(expiredRes.status).toBe(404);
    });

    it("enforces per-room blob count quota by evicting the oldest blob", async () => {
      const { env } = createTestEnv();
      for (let i = 0; i <= MAX_ROOM_BLOBS; i++) {
        vi.advanceTimersByTime(1000);
        const blobID = `00000000-0000-0000-0000-00000000000${i}`;
        const res = await worker.fetch(
          new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
            method: "PUT",
            headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
            body: new Uint8Array([i, i + 1]),
          }),
          env,
        );
        expect(res.status).toBe(200);
      }

      const oldestRes = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/00000000-0000-0000-0000-000000000000`, {
          method: "GET",
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
        }),
        env,
      );
      expect(oldestRes.status).toBe(404);

      const newestRes = await worker.fetch(
        new Request(
          `https://relay.example/blob/${VALID_ROOM}/00000000-0000-0000-0000-00000000000${MAX_ROOM_BLOBS}`,
          {
            method: "GET",
            headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
          },
        ),
        env,
      );
      expect(newestRes.status).toBe(200);
    });

    it("rejects blobs exceeding MAX_BLOB_BYTES with 413", async () => {
      const { env } = createTestEnv();
      const blobID = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee";
      const res = await worker.fetch(
        new Request(`https://relay.example/blob/${VALID_ROOM}/${blobID}`, {
          method: "PUT",
          headers: {
            "content-length": String(MAX_BLOB_BYTES + 1),
            [ROOM_AUTH_HEADER]: VALID_AUTH,
          },
          body: new Uint8Array(16),
        }),
        env,
      );
      expect(res.status).toBe(413);
    });

    it("rate-limits /publish requests above MAX_PUBLISH_PER_MIN with 429", async () => {
      const { env } = createTestEnv();
      const body = JSON.stringify({ envelope: "spam" });
      for (let i = 0; i < MAX_PUBLISH_PER_MIN; i++) {
        const res = await worker.fetch(
          new Request(`https://relay.example/publish?room=${VALID_ROOM}&device=mac-1`, {
            method: "POST",
            headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
            body,
          }),
          env,
        );
        expect(res.status).toBe(200);
      }

      const limited = await worker.fetch(
        new Request(`https://relay.example/publish?room=${VALID_ROOM}&device=mac-1`, {
          method: "POST",
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
          body,
        }),
        env,
      );
      expect(limited.status).toBe(429);
    });

    it("broadcasts HTTP POST /publish frames to connected peers and caches for /recent", async () => {
      const { env } = createTestEnv();
      const { socket: mac } = await connectDevice(env, "mac-1");

      const frame = new TextEncoder().encode(JSON.stringify({ envelope: "encrypted-video-pointer" }));
      const publishRes = await worker.fetch(
        new Request(`https://relay.example/publish?room=${VALID_ROOM}&device=share-ext-1`, {
          method: "POST",
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
          body: frame,
        }),
        env,
      );
      expect(publishRes.status).toBe(200);
      expect(mac.received).toHaveLength(1);

      const recentForIpad = await worker.fetch(
        new Request(`https://relay.example/recent?room=${VALID_ROOM}&device=ipad-1`, {
          headers: { [ROOM_AUTH_HEADER]: VALID_AUTH },
        }),
        env,
      );
      expect(recentForIpad.status).toBe(200);
      const recentJson = (await recentForIpad.json()) as {
        ok: boolean;
        envelopes: Array<{ envelope: string }>;
      };
      expect(recentJson.ok).toBe(true);
      expect(recentJson.envelopes).toHaveLength(1);
      expect(recentJson.envelopes[0].envelope).toBe("encrypted-video-pointer");
    });
  });
});
