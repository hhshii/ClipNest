/// <reference types="@cloudflare/workers-types" />

export interface Env {
  CLIP_ROOM: DurableObjectNamespace;
  CLIP_BLOBS?: R2Bucket;
  RELAY_APP_TOKEN?: string;
}

interface CachedEnvelope {
  receivedAt: number;
  senderDeviceID: string;
  payload: ArrayBuffer | string;
}

interface MemoryBlobRecord {
  generation: string;
  data: Uint8Array;
  expiresAt: number;
  createdAt: number;
}

interface SocketAttachment {
  deviceID: string;
}

interface RecentQueryOptions {
  since?: number;
  limit?: number;
}

export const MAX_RECENT_ENVELOPES = 20;
export const ENVELOPE_TTL_MS = 10 * 60 * 1000; // 10 minutes hot cache (ciphertext only)
export const MAX_PAYLOAD_BYTES = 1536 * 1024; // 1.5 MiB (safely below DO SQLite 2 MB row cap)
export const MAX_SQLITE_BLOB_BYTES = 16 * 1024 * 1024; // 16 MiB safe streaming cap in DO SQLite
export const MAX_R2_BLOB_BYTES = 50 * 1024 * 1024; // 50 MiB streaming cap when R2 is bound
export const MAX_BLOB_BYTES = MAX_SQLITE_BLOB_BYTES;
export const MAX_ROOM_BLOB_BYTES = 32 * 1024 * 1024; // 32 MiB per-room SQLite blob quota
export const MAX_ROOM_BLOBS = 8; // Max concurrent media blobs retained per room
export const BLOB_TTL_MS = 60 * 60 * 1000; // 1 hour auto-expiry for encrypted media blobs
export const BLOB_CHUNK_BYTES = 512 * 1024; // 512 KiB streaming SQLite chunk size
export const MAX_SOCKETS_PER_ROOM = 12; // Max concurrent devices per room
export const RATE_WINDOW_MS = 60 * 1000; // 1 minute fixed window (persisted across hibernation)
export const MAX_PUBLISH_PER_MIN = 120;
export const MAX_APP_PING_PER_MIN = 120;
export const MAX_READ_PER_MIN = 120;
export const MAX_WS_CONNECT_PER_MIN = 30;
export const BLOB_RATE_WINDOW_MS = 10 * 60 * 1000; // 10 minutes window
export const MAX_BLOB_PUT_PER_10MIN = 24;
export const ORPHAN_STAGING_TTL_MS = 5 * 60 * 1000; // Purge abandoned chunk uploads after 5 minutes

export const ROOM_AUTH_HEADER = "x-clipnest-room-auth";
export const APP_TOKEN_HEADER = "x-clipnest-app-token";

const ROOM_PATTERN = /^[a-f0-9]{48}$/i;
const DEVICE_PATTERN = /^[a-zA-Z0-9._-]{1,128}$/;
const BLOB_ID_PATTERN = /^[a-f0-9-]{8,64}$/i;
const AUTH_TOKEN_PATTERN = /^[a-f0-9]{64}$/i;
const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();
const strictTextDecoder = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });
const PING_FRAME = '{"type":"ping"}';
const PONG_FRAME = '{"type":"pong"}';
const CLEANUP_RETRY_MS = 60_000;

function parseOptionalEpochMs(raw: string | null): number | undefined {
  if (raw === null) return undefined;
  const trimmed = raw.trim();
  if (!/^\d+$/.test(trimmed)) return undefined;
  const parsed = Number(trimmed);
  if (!Number.isSafeInteger(parsed) || parsed < 0) return undefined;
  return parsed;
}

function parseOptionalLimit(raw: string | null): number | undefined {
  if (raw === null) return undefined;
  const trimmed = raw.trim();
  if (!/^-?\d+$/.test(trimmed)) return undefined;
  const parsed = Number(trimmed);
  if (!Number.isFinite(parsed)) return undefined;
  return Math.min(MAX_RECENT_ENVELOPES, Math.max(1, Math.trunc(parsed)));
}

function parseRecentQueryOptions(url: URL, allowReplayLimit: boolean): RecentQueryOptions {
  const since = parseOptionalEpochMs(url.searchParams.get("since"));
  const limit = allowReplayLimit
    ? (parseOptionalLimit(url.searchParams.get("replay_limit")) ??
      parseOptionalLimit(url.searchParams.get("limit")))
    : parseOptionalLimit(url.searchParams.get("limit"));
  return { since, limit };
}

function getByteLength(data: ArrayBuffer | string): number {
  if (typeof data !== "string") {
    return data.byteLength;
  }
  if (data.length > MAX_PAYLOAD_BYTES) {
    return data.length;
  }
  if (data.length * 3 <= MAX_PAYLOAD_BYTES) {
    return data.length;
  }
  return textEncoder.encode(data).byteLength;
}

export function exceedsPayloadLimit(data: ArrayBuffer | string): boolean {
  return getByteLength(data) > MAX_PAYLOAD_BYTES;
}

function isPingFrame(data: ArrayBuffer | string): boolean {
  let raw: string;
  if (typeof data === "string") {
    if (data.length > 256) return false;
    raw = data;
  } else {
    if (data.byteLength > 256) return false;
    raw = textDecoder.decode(data);
  }

  const trimmed = raw.trim();
  if (!trimmed.startsWith("{") || !trimmed.endsWith("}")) {
    return false;
  }

  try {
    const parsed: unknown = JSON.parse(trimmed);
    return (
      typeof parsed === "object" &&
      parsed !== null &&
      !Array.isArray(parsed) &&
      (parsed as { type?: unknown }).type === "ping"
    );
  } catch {
    return false;
  }
}

async function sha256Bytes(value: string): Promise<Uint8Array> {
  const digest = await crypto.subtle.digest("SHA-256", textEncoder.encode(value));
  return new Uint8Array(digest);
}

function bytesToHex(bytes: Uint8Array): string {
  return Array.from(bytes)
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

/**
 * Derives the expected 48-char self-verifying `roomID` from a 64-char hex `roomAuthToken`.
 */
export async function deriveExpectedRoomID(authToken: string): Promise<string> {
  const digest = await sha256Bytes(authToken.trim().toLowerCase());
  return bytesToHex(digest.subarray(0, 24));
}

function timingSafeEqualFixedBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.byteLength !== b.byteLength) {
    return false;
  }
  const subtle = crypto.subtle as SubtleCrypto & {
    timingSafeEqual?: (x: BufferSource, y: BufferSource) => boolean;
  };
  if (typeof subtle.timingSafeEqual === "function") {
    return subtle.timingSafeEqual(a, b);
  }
  let diff = 0;
  for (let i = 0; i < a.byteLength; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

async function timingSafeEqualHashedStrings(a: string, b: string): Promise<boolean> {
  const [ha, hb] = await Promise.all([sha256Bytes(a), sha256Bytes(b)]);
  return timingSafeEqualFixedBytes(ha, hb);
}

function extractRoomAuthHeader(request: Request): string | null {
  const headerToken = request.headers.get(ROOM_AUTH_HEADER)?.trim().toLowerCase();
  if (headerToken && AUTH_TOKEN_PATTERN.test(headerToken)) {
    return headerToken;
  }
  return null;
}

/**
 * Stateless cryptographic room proof checked at the Worker edge BEFORE instantiating any Durable Object:
 * `SHA256(X-ClipNest-Room-Auth)[0..<24 bytes hex] == roomID`.
 */
async function verifyStatelessRoomAuth(request: Request, roomID: string): Promise<boolean> {
  const token = extractRoomAuthHeader(request);
  if (!token) {
    return false;
  }
  const expectedRoom = await deriveExpectedRoomID(token);
  return timingSafeEqualFixedBytes(
    textEncoder.encode(expectedRoom),
    textEncoder.encode(roomID.toLowerCase()),
  );
}

async function readBodyWithLimit(
  request: Request,
  maxBytes: number,
): Promise<{ ok: true; data: ArrayBuffer } | { ok: false; status: number }> {
  const contentLengthHeader = request.headers.get("content-length");
  if (contentLengthHeader) {
    const declared = Number(contentLengthHeader);
    if (Number.isFinite(declared) && declared > maxBytes) {
      return { ok: false, status: 413 };
    }
  }
  if (!request.body) {
    return { ok: false, status: 400 };
  }
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false, status: 413 };
      }
      chunks.push(value);
    }
  } catch {
    return { ok: false, status: 499 };
  }
  if (total === 0) {
    return { ok: false, status: 400 };
  }
  const combined = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return { ok: true, data: combined.buffer };
}

function getClipRoom(env: Env, ctx?: ExecutionContext): DurableObjectNamespace {
  const fromExports = (ctx as unknown as { exports?: { ClipRoom?: DurableObjectNamespace } } | undefined)
    ?.exports?.ClipRoom;
  return fromExports ?? env.CLIP_ROOM;
}

const relay = {
  async fetch(request: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    const clipRoom = getClipRoom(env, ctx);

    if (url.pathname === "/health") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      return Response.json({
        ok: true,
        service: "clipnest-relay",
        hibernation: true,
        authMode: "stateless-sha256",
        storageMode: env.CLIP_BLOBS ? "r2" : "sqlite-stream",
        maxPayloadBytes: MAX_PAYLOAD_BYTES,
        maxBlobBytes: env.CLIP_BLOBS ? MAX_R2_BLOB_BYTES : MAX_SQLITE_BLOB_BYTES,
      });
    }

    // Optional worker-level anti-abuse gate for private/self-hosted deployments.
    if (env.RELAY_APP_TOKEN && env.RELAY_APP_TOKEN.length > 0) {
      const provided = request.headers.get(APP_TOKEN_HEADER) ?? "";
      if (!(await timingSafeEqualHashedStrings(provided, env.RELAY_APP_TOKEN))) {
        return Response.json({ type: "error", code: "unauthorized_app" }, { status: 401 });
      }
    }

    if (url.pathname === "/ws" || url.pathname === "/publish" || url.pathname === "/recent") {
      const expectedMethod = url.pathname === "/publish" ? "POST" : "GET";
      if (request.method !== expectedMethod) {
        return new Response("Method Not Allowed", { status: 405 });
      }
      const room = url.searchParams.get("room")?.trim().toLowerCase();
      const device = url.searchParams.get("device")?.trim();
      if (!room || !ROOM_PATTERN.test(room) || !device || !DEVICE_PATTERN.test(device)) {
        return new Response("Missing or invalid room/device parameter", { status: 400 });
      }
      if (!(await verifyStatelessRoomAuth(request, room))) {
        return Response.json({ type: "error", code: "invalid_room_auth" }, { status: 401 });
      }
      const id = clipRoom.idFromName(room);
      const stub = clipRoom.get(id);
      return stub.fetch(request);
    }

    if (url.pathname.startsWith("/blob/")) {
      const segments = url.pathname.split("/").filter(Boolean);
      // Expected: ["blob", "<room>", "<blobID>"]
      if (segments.length !== 3) {
        return new Response("Invalid blob path", { status: 400 });
      }
      const room = segments[1].trim().toLowerCase();
      const blobID = segments[2].trim().toLowerCase();
      if (!ROOM_PATTERN.test(room) || !BLOB_ID_PATTERN.test(blobID)) {
        return new Response("Invalid room or blob identifier", { status: 400 });
      }
      if (request.method !== "PUT" && request.method !== "GET") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      if (!(await verifyStatelessRoomAuth(request, room))) {
        return Response.json({ type: "error", code: "invalid_room_auth" }, { status: 401 });
      }
      const id = clipRoom.idFromName(room);
      const stub = clipRoom.get(id);
      return stub.fetch(request);
    }

    return new Response("Not Found", { status: 404 });
  },
};

export default {
  async fetch(request: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
    const response = await relay.fetch(request, env, ctx);
    if (request.method === "GET" && response.headers.get("Cache-Control") !== "no-store") {
      const { pathname } = new URL(request.url);
      if (pathname === "/recent" || pathname.startsWith("/blob/")) {
        const headers = new Headers(response.headers);
        headers.set("Cache-Control", "no-store");
        return new Response(response.body, {
          status: response.status,
          statusText: response.statusText,
          headers,
        });
      }
    }
    return response;
  },
};

/**
 * Durable Object acting as a zero-knowledge, Hibernation-enabled encrypted clipboard room.
 * - Uses WebSocket Hibernation API + auto-response for ping/pong ($0 idle duration billing).
 * - Enforces stateless SHA-256 room auth (no TOFU capture), hibernation-persistent SQLite rate limits.
 * - Stages immutable blob generations with fixed 512 KiB streaming buffers (O(512 KiB) peak RAM).
 * - Schedules DO `alarm()` to purge expired envelopes, expired blobs, orphan chunks, and failed R2 deletes.
 * No encryption keys or plaintext ever touch the server.
 */
export class ClipRoom implements DurableObject {
  private readonly fallbackSockets = new Map<WebSocket, string>();
  private recentMemory: CachedEnvelope[] = [];
  private readonly memoryBlobs = new Map<string, MemoryBlobRecord>();
  private readonly memoryRateLimits = new Map<string, { windowStart: number; count: number }>();
  private readonly activeSqliteUploads = new Set<string>();
  private alarmUpdate = Promise.resolve();
  private sqlInitialized = false;

  constructor(
    private readonly state: DurableObjectState,
    private readonly env?: Env,
  ) {
    if (
      typeof state?.setWebSocketAutoResponse === "function" &&
      typeof WebSocketRequestResponsePair !== "undefined"
    ) {
      state.setWebSocketAutoResponse(
        new WebSocketRequestResponsePair(PING_FRAME, PONG_FRAME),
      );
    }
  }

  private supportsHibernation(): boolean {
    return (
      typeof this.state?.acceptWebSocket === "function" &&
      typeof this.state?.getWebSockets === "function"
    );
  }

  private getActiveSockets(): Array<{ socket: WebSocket; deviceID: string }> {
    if (this.supportsHibernation()) {
      return this.state.getWebSockets().map((ws) => {
        const attachment = (
          typeof ws.deserializeAttachment === "function" ? ws.deserializeAttachment() : null
        ) as SocketAttachment | null;
        const tags =
          typeof this.state.getTags === "function" ? this.state.getTags(ws) : [];
        const deviceID = attachment?.deviceID ?? tags[0] ?? "";
        return { socket: ws, deviceID };
      });
    }
    return Array.from(this.fallbackSockets.entries()).map(([socket, deviceID]) => ({
      socket,
      deviceID,
    }));
  }

  /**
   * Fixed-window rate limiter persisted in DO SQLite so counters survive Hibernation.
   */
  private consumeRateLimit(bucket: string, windowMs: number, maxAllowed: number): boolean {
    const now = Date.now();
    const sql = this.getSql();
    if (!sql) {
      const entry = this.memoryRateLimits.get(bucket);
      if (!entry || now - entry.windowStart >= windowMs) {
        this.memoryRateLimits.set(bucket, { windowStart: now, count: 1 });
        return true;
      }
      if (entry.count >= maxAllowed) {
        return false;
      }
      entry.count += 1;
      return true;
    }

    const rows = sql
      .exec(`SELECT window_start, count FROM rate_limits WHERE bucket = ?`, bucket)
      .toArray();
    if (rows.length === 0) {
      sql.exec(
        `INSERT INTO rate_limits (bucket, window_start, count) VALUES (?, ?, 1)`,
        bucket,
        now,
      );
      return true;
    }
    const row = rows[0] as { window_start: number; count: number };
    if (now - row.window_start >= windowMs) {
      sql.exec(
        `UPDATE rate_limits SET window_start = ?, count = 1 WHERE bucket = ?`,
        now,
        bucket,
      );
      return true;
    }
    if (row.count >= maxAllowed) {
      return false;
    }
    sql.exec(`UPDATE rate_limits SET count = count + 1 WHERE bucket = ?`, bucket);
    return true;
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);

    // Defense in depth: re-verify stateless room auth inside the DO as well.
    let room = url.searchParams.get("room")?.trim().toLowerCase() ?? "";
    if (url.pathname.startsWith("/blob/")) {
      const segments = url.pathname.split("/").filter(Boolean);
      room = segments[1]?.trim().toLowerCase() ?? "";
    }
    if (!ROOM_PATTERN.test(room) || !(await verifyStatelessRoomAuth(request, room))) {
      return Response.json({ type: "error", code: "invalid_room_auth" }, { status: 401 });
    }

    if (url.pathname.startsWith("/blob/")) {
      const segments = url.pathname.split("/").filter(Boolean);
      const blobID = segments[2]?.trim().toLowerCase() ?? "";
      if (!BLOB_ID_PATTERN.test(blobID)) {
        return new Response("Invalid blob identifier", { status: 400 });
      }
      if (request.method === "PUT") {
        if (!this.consumeRateLimit("blob_put", BLOB_RATE_WINDOW_MS, MAX_BLOB_PUT_PER_10MIN)) {
          return Response.json(
            { type: "error", code: "rate_limited", retryAfterSeconds: 60 },
            { status: 429, headers: { "Retry-After": "60" } },
          );
        }
        return this.handlePutBlob(room, blobID, request);
      }
      if (request.method === "GET") {
        if (!this.consumeRateLimit("read", RATE_WINDOW_MS, MAX_READ_PER_MIN)) {
          return Response.json(
            { type: "error", code: "rate_limited", retryAfterSeconds: 30 },
            { status: 429, headers: { "Retry-After": "30" } },
          );
        }
        return this.handleGetBlob(blobID);
      }
      return new Response("Method Not Allowed", { status: 405 });
    }

    if (url.pathname === "/publish") {
      if (request.method !== "POST") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      if (!this.consumeRateLimit("publish", RATE_WINDOW_MS, MAX_PUBLISH_PER_MIN)) {
        return Response.json(
          { type: "error", code: "rate_limited", retryAfterSeconds: 30 },
          { status: 429, headers: { "Retry-After": "30" } },
        );
      }
      const deviceID = url.searchParams.get("device")?.trim();
      if (!deviceID) {
        return new Response("Missing device parameter", { status: 400 });
      }
      const bodyResult = await readBodyWithLimit(request, MAX_PAYLOAD_BYTES);
      if (!bodyResult.ok) {
        if (bodyResult.status === 413) {
          return Response.json(
            { type: "error", code: "payload_too_large", maxBytes: MAX_PAYLOAD_BYTES },
            { status: 413 },
          );
        }
        return new Response("Invalid payload", { status: bodyResult.status });
      }
      const delivered = await this.cacheAndBroadcast(bodyResult.data, deviceID);
      return Response.json({ ok: true, delivered });
    }

    if (url.pathname === "/recent") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      if (!this.consumeRateLimit("read", RATE_WINDOW_MS, MAX_READ_PER_MIN)) {
        return Response.json(
          { type: "error", code: "rate_limited", retryAfterSeconds: 30 },
          { status: 429, headers: { "Retry-After": "30" } },
        );
      }
      const deviceID = url.searchParams.get("device")?.trim();
      if (!deviceID) {
        return new Response("Missing device parameter", { status: 400 });
      }
      return this.handleRecent(deviceID, parseRecentQueryOptions(url, false));
    }

    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("Expected WebSocket upgrade", { status: 426 });
    }

    if (!this.consumeRateLimit("ws_connect", RATE_WINDOW_MS, MAX_WS_CONNECT_PER_MIN)) {
      return Response.json(
        { type: "error", code: "rate_limited", retryAfterSeconds: 30 },
        { status: 429, headers: { "Retry-After": "30" } },
      );
    }

    const deviceID = url.searchParams.get("device")?.trim();
    if (!deviceID) {
      return new Response("Missing device parameter", { status: 400 });
    }

    // Replace any stale connection for the same deviceID and enforce max sockets per room.
    const existingSockets = this.getActiveSockets();
    let otherSocketCount = 0;
    for (const entry of existingSockets) {
      if (entry.deviceID === deviceID) {
        try {
          entry.socket.close(1000, "Replaced by newer connection");
        } catch {
          // Ignore close errors on stale sockets.
        }
        this.fallbackSockets.delete(entry.socket);
      } else {
        otherSocketCount += 1;
      }
    }
    if (otherSocketCount >= MAX_SOCKETS_PER_ROOM) {
      return Response.json(
        { type: "error", code: "room_full", maxDevices: MAX_SOCKETS_PER_ROOM },
        { status: 429 },
      );
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);

    if (this.supportsHibernation()) {
      this.state.acceptWebSocket(server, [deviceID]);
      if (typeof server.serializeAttachment === "function") {
        server.serializeAttachment({ deviceID } satisfies SocketAttachment);
      }
    } else {
      server.accept();
      this.fallbackSockets.set(server, deviceID);
      server.addEventListener("message", (event) => {
        const data = event.data;
        if (typeof data !== "string" && !(data instanceof ArrayBuffer)) {
          return;
        }
        void this.handleWebSocketFrame(server, deviceID, data);
      });
      const cleanup = () => {
        this.fallbackSockets.delete(server);
      };
      server.addEventListener("close", cleanup);
      server.addEventListener("error", cleanup);
    }

    // Replay recent hot-cached ciphertext frames to newly connected devices (e.g., iOS wake-up).
    const replayOptions = parseRecentQueryOptions(url, true);
    for (const { is_binary: isBinary, payload } of this.loadRecentFrames(deviceID, replayOptions)) {
      try {
        server.send(isBinary || typeof payload === "string" ? payload : textDecoder.decode(payload));
      } catch {
        this.fallbackSockets.delete(server);
        break;
      }
    }

    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer): Promise<void> {
    const attachment = (
      typeof ws.deserializeAttachment === "function" ? ws.deserializeAttachment() : null
    ) as SocketAttachment | null;
    const tags = typeof this.state?.getTags === "function" ? this.state.getTags(ws) : [];
    const deviceID = attachment?.deviceID ?? tags[0] ?? this.fallbackSockets.get(ws) ?? "";
    if (!deviceID) return;
    await this.handleWebSocketFrame(ws, deviceID, message);
  }

  async webSocketClose(ws: WebSocket): Promise<void> {
    this.fallbackSockets.delete(ws);
    try {
      ws.close(1000, "Closed");
    } catch {
      // Already closed.
    }
  }

  async webSocketError(ws: WebSocket): Promise<void> {
    this.fallbackSockets.delete(ws);
    try {
      ws.close(1011, "Error");
    } catch {
      // Already closed.
    }
  }

  /**
   * Durable Object alarm: purges expired envelopes, expired blobs, orphan staging chunks,
   * and retries any deferred R2 deletions even when rooms go idle.
   */
  async alarm(): Promise<void> {
    const now = Date.now();
    this.pruneRecentEnvelopes(now);
    this.pruneOrphanStagingChunks(now);
    await this.pruneExpiredBlobs(now);
    await this.drainPendingR2Deletes(Date.now());
    await this.scheduleNextAlarm();
  }

  private async handleWebSocketFrame(
    server: WebSocket,
    deviceID: string,
    data: string | ArrayBuffer,
  ): Promise<void> {
    if (getByteLength(data) > MAX_PAYLOAD_BYTES) {
      try {
        server.send(
          JSON.stringify({
            type: "error",
            code: "payload_too_large",
            maxBytes: MAX_PAYLOAD_BYTES,
            message: `Payload exceeds maximum allowed size of ${MAX_PAYLOAD_BYTES} bytes`,
          }),
        );
      } catch {
        // Ignore send failures while tearing down oversized client frame.
      }
      try {
        server.close(1009, "Payload too large");
      } catch {
        // Ignore close failures.
      }
      this.fallbackSockets.delete(server);
      return;
    }

    if (data === PING_FRAME || isPingFrame(data)) {
      if (data !== PING_FRAME && !this.consumeRateLimit("ping", RATE_WINDOW_MS, MAX_APP_PING_PER_MIN)) {
        return;
      }
      try {
        server.send(PONG_FRAME);
      } catch {
        this.fallbackSockets.delete(server);
      }
      return;
    }

    if (!this.consumeRateLimit("publish", RATE_WINDOW_MS, MAX_PUBLISH_PER_MIN)) {
      try {
        server.send(
          JSON.stringify({
            type: "error",
            code: "rate_limited",
            message: "Too many clipboard sync frames; slow down briefly.",
          }),
        );
      } catch {
        this.fallbackSockets.delete(server);
      }
      return;
    }

    await this.cacheAndBroadcast(data, deviceID, server);
  }

  private async cacheAndBroadcast(
    data: ArrayBuffer | string,
    senderDeviceID: string,
    excludeSocket?: WebSocket,
  ): Promise<number> {
    const now = Date.now();
    this.saveRecentEnvelope({ receivedAt: now, senderDeviceID, payload: data }, now);
    await this.scheduleAlarmAt(now + ENVELOPE_TTL_MS);

    let delivered = 0;
    for (const { socket: peer, deviceID: peerDeviceID } of this.getActiveSockets()) {
      if (peer === excludeSocket || peerDeviceID === senderDeviceID) continue;
      try {
        peer.send(data);
        delivered += 1;
      } catch {
        this.fallbackSockets.delete(peer);
      }
    }
    return delivered;
  }

  private maxAllowedBlobBytes(): number {
    return this.env?.CLIP_BLOBS ? MAX_R2_BLOB_BYTES : MAX_SQLITE_BLOB_BYTES;
  }

  private async handlePutBlob(room: string, blobID: string, request: Request): Promise<Response> {
    const maxBytes = this.maxAllowedBlobBytes();
    const contentLengthHeader = request.headers.get("content-length");
    const declaredLength = contentLengthHeader ? Number(contentLengthHeader) : NaN;
    if (Number.isFinite(declaredLength) && declaredLength > maxBytes) {
      return Response.json({ type: "error", code: "blob_too_large", maxBytes }, { status: 413 });
    }

    const now = Date.now();
    await this.pruneExpiredBlobs(now);
    const expiresAt = now + BLOB_TTL_MS;
    const generation = crypto.randomUUID();

    // Path 1: Zero-RAM fixed-length streaming into Cloudflare R2 with generation-scoped keys.
    const bucket = this.env?.CLIP_BLOBS;
    if (bucket && request.body) {
      if (!Number.isFinite(declaredLength) || declaredLength <= 0) {
        return Response.json(
          { type: "error", code: "content_length_required" },
          { status: 411 },
        );
      }
      const r2Key = `blobs/${room}/${blobID}/${generation}`;
      const aborter = new AbortController();
      let fixed: FixedLengthStream | undefined;
      let putPromise: Promise<R2Object | null> | undefined;
      try {
        fixed = new FixedLengthStream(declaredLength);
        putPromise = bucket.put(r2Key, fixed.readable, {
          httpMetadata: { contentType: "application/octet-stream" },
          customMetadata: { expiresAt: String(expiresAt) },
        });
        const pumpPromise = request.body.pipeTo(fixed.writable, { signal: aborter.signal });
        await Promise.all([pumpPromise, putPromise]);
      } catch (error) {
        aborter.abort(error);
        if (fixed && !fixed.readable.locked) {
          void fixed.readable.cancel(error).catch(() => {});
        }
        await putPromise?.catch(() => {});
        await this.deleteR2KeyOrQueue(r2Key);
        return new Response("Failed to store blob", { status: 400 });
      }
      await this.commitBlobMeta(blobID, generation, declaredLength, 0, "r2", r2Key, now, expiresAt);
      await this.enforceRoomBlobQuota(now);
      await this.scheduleNextAlarm();
      return Response.json({ ok: true, blobID, generation, bytes: declaredLength, expiresAt });
    }

    // Path 2: Streaming chunked write into DO SQLite using a fixed 512 KiB buffer and immutable generation.
    const sql = this.getSql();
    if (sql && request.body) {
      const reader = request.body.getReader();
      const buffer = new Uint8Array(BLOB_CHUNK_BYTES);
      let fillOffset = 0;
      let chunkIndex = 0;
      let totalBytes = 0;
      let stagedAt = 0;

      const armStagingAlarm = () => {
        stagedAt = Date.now();
        return this.scheduleAlarmAt(stagedAt + ORPHAN_STAGING_TTL_MS);
      };
      const writeChunk = (size: number) => {
        sql.exec(
          `INSERT INTO blob_chunks (blob_id, generation, chunk_index, created_at, data) VALUES (?, ?, ?, ?, ?)`,
          blobID,
          generation,
          chunkIndex,
          stagedAt,
          buffer.subarray(0, size),
        );
        chunkIndex += 1;
      };

      this.activeSqliteUploads.add(generation);
      try {
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          if (!value || value.byteLength === 0) continue;

          totalBytes += value.byteLength;
          if (totalBytes > maxBytes) {
            await reader.cancel().catch(() => {});
            sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ? AND generation = ?`, blobID, generation);
            return Response.json({ type: "error", code: "blob_too_large", maxBytes }, { status: 413 });
          }

          let readOffset = 0;
          while (readOffset < value.byteLength) {
            const space = BLOB_CHUNK_BYTES - fillOffset;
            const take = Math.min(space, value.byteLength - readOffset);
            buffer.set(value.subarray(readOffset, readOffset + take), fillOffset);
            fillOffset += take;
            readOffset += take;

            if (fillOffset === BLOB_CHUNK_BYTES) {
              if (chunkIndex === 0) await armStagingAlarm();
              writeChunk(BLOB_CHUNK_BYTES);
              fillOffset = 0;
            }
          }
        }
        if (totalBytes === 0) {
          return new Response("Empty blob", { status: 400 });
        }
        if (fillOffset > 0) {
          if (chunkIndex === 0) await armStagingAlarm();
          writeChunk(fillOffset);
        }
      } catch {
        sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ? AND generation = ?`, blobID, generation);
        return new Response("Upload interrupted", { status: 499 });
      } finally {
        this.activeSqliteUploads.delete(generation);
      }

      await this.commitBlobMeta(blobID, generation, totalBytes, chunkIndex, "sqlite", null, now, expiresAt);
      await this.enforceRoomBlobQuota(now);
      await this.scheduleNextAlarm();
      return Response.json({ ok: true, blobID, generation, bytes: totalBytes, expiresAt });
    }

    // Path 3: In-memory fallback (unit tests without SQLite storage).
    const bodyResult = await readBodyWithLimit(request, maxBytes);
    if (!bodyResult.ok) {
      if (bodyResult.status === 413) {
        return Response.json({ type: "error", code: "blob_too_large", maxBytes }, { status: 413 });
      }
      return new Response("Empty blob", { status: bodyResult.status });
    }
    this.memoryBlobs.set(blobID, {
      generation,
      data: new Uint8Array(bodyResult.data),
      createdAt: now,
      expiresAt,
    });
    await this.enforceRoomBlobQuota(now);
    await this.scheduleNextAlarm();
    return Response.json({ ok: true, blobID, generation, bytes: bodyResult.data.byteLength, expiresAt });
  }

  private async handleGetBlob(blobID: string): Promise<Response> {
    const now = Date.now();
    await this.pruneExpiredBlobs(now);

    const sql = this.getSql();
    if (!sql) {
      const record = this.memoryBlobs.get(blobID);
      if (!record || record.expiresAt <= now) {
        this.memoryBlobs.delete(blobID);
        return new Response("Blob not found or expired", { status: 404 });
      }
      return new Response(record.data, {
        status: 200,
        headers: {
          "Content-Type": "application/octet-stream",
          "Content-Length": String(record.data.byteLength),
          "Cache-Control": "no-store",
        },
      });
    }

    const metaRows = sql
      .exec(
        `SELECT generation, total_bytes, chunk_count, storage_kind, r2_key, expires_at FROM blob_meta WHERE blob_id = ?`,
        blobID,
      )
      .toArray();
    if (metaRows.length === 0) {
      return new Response("Blob not found or expired", { status: 404 });
    }
    const meta = metaRows[0] as {
      generation: string;
      total_bytes: number;
      chunk_count: number;
      storage_kind: string;
      r2_key: string | null;
      expires_at: number;
    };
    if (meta.expires_at <= now) {
      await this.pruneExpiredBlobs(now);
      return new Response("Blob not found or expired", { status: 404 });
    }

    if (meta.storage_kind === "r2" && meta.r2_key && this.env?.CLIP_BLOBS) {
      const object = await this.env.CLIP_BLOBS.get(meta.r2_key);
      if (!object || !object.body) {
        return new Response("Blob not found or expired", { status: 404 });
      }
      return new Response(object.body, {
        status: 200,
        headers: {
          "Content-Type": "application/octet-stream",
          "Content-Length": String(object.size),
          "Cache-Control": "no-store",
        },
      });
    }

    // Stream SQLite chunks for this immutable generation one 512 KiB chunk at a time.
    let nextChunk = 0;
    const totalChunks = meta.chunk_count;
    const generation = meta.generation;
    const stream = new ReadableStream<Uint8Array>({
      pull(controller) {
        if (nextChunk >= totalChunks) {
          controller.close();
          return;
        }
        const rows = sql
          .exec(
            `SELECT data FROM blob_chunks WHERE blob_id = ? AND generation = ? AND chunk_index = ?`,
            blobID,
            generation,
            nextChunk,
          )
          .toArray();
        if (rows.length === 0) {
          controller.error(new Error("Missing blob chunk"));
          return;
        }
        const raw = (rows[0] as { data: ArrayBuffer | Uint8Array }).data;
        const chunk = raw instanceof Uint8Array ? raw : new Uint8Array(raw);
        controller.enqueue(chunk);
        nextChunk += 1;
      },
    });

    return new Response(stream, {
      status: 200,
      headers: {
        "Content-Type": "application/octet-stream",
        "Content-Length": String(meta.total_bytes),
        "Cache-Control": "no-store",
      },
    });
  }

  private getSql(): SqlStorage | null {
    const storage = this.state?.storage as { sql?: SqlStorage } | undefined;
    if (!storage?.sql) {
      return null;
    }
    if (!this.sqlInitialized) {
      storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS rate_limits (
          bucket TEXT PRIMARY KEY,
          window_start INTEGER NOT NULL,
          count INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS recent_envelopes (
          seq INTEGER PRIMARY KEY AUTOINCREMENT,
          received_at INTEGER NOT NULL,
          sender_device_id TEXT NOT NULL,
          is_binary INTEGER NOT NULL,
          payload BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS blob_meta (
          blob_id TEXT PRIMARY KEY,
          generation TEXT NOT NULL DEFAULT 'legacy',
          total_bytes INTEGER NOT NULL,
          chunk_count INTEGER NOT NULL,
          storage_kind TEXT NOT NULL DEFAULT 'sqlite',
          r2_key TEXT,
          created_at INTEGER NOT NULL DEFAULT 0,
          expires_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS pending_r2_deletes (
          r2_key TEXT PRIMARY KEY,
          created_at INTEGER NOT NULL
        );
      `);
      // Migrate legacy blob_chunks table (which lacked generation PK) cleanly on existing DOs.
      const chunkCols = storage.sql.exec(`PRAGMA table_info(blob_chunks)`).toArray() as Array<{ name?: string }>;
      if (chunkCols.length > 0 && !chunkCols.some((c) => c.name === "generation")) {
        storage.sql.exec(`DROP TABLE blob_chunks`);
        storage.sql.exec(`DELETE FROM blob_meta WHERE storage_kind = 'sqlite'`);
      }
      storage.sql.exec(`
        CREATE TABLE IF NOT EXISTS blob_chunks (
          blob_id TEXT NOT NULL,
          generation TEXT NOT NULL,
          chunk_index INTEGER NOT NULL,
          created_at INTEGER NOT NULL DEFAULT 0,
          data BLOB NOT NULL,
          PRIMARY KEY (blob_id, generation, chunk_index)
        );
      `);
      this.ensureColumn(storage.sql, "blob_meta", "generation", "TEXT NOT NULL DEFAULT 'legacy'");
      this.ensureColumn(storage.sql, "blob_meta", "storage_kind", "TEXT NOT NULL DEFAULT 'sqlite'");
      this.ensureColumn(storage.sql, "blob_meta", "r2_key", "TEXT");
      this.ensureColumn(storage.sql, "blob_meta", "created_at", "INTEGER NOT NULL DEFAULT 0");
      this.sqlInitialized = true;
    }
    return storage.sql;
  }

  private ensureColumn(sql: SqlStorage, table: string, column: string, definition: string): void {
    const cols = sql.exec(`PRAGMA table_info(${table})`).toArray() as Array<{ name?: string }>;
    if (!cols.some((c) => c.name === column)) {
      sql.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${definition}`);
    }
  }

  private async commitBlobMeta(
    blobID: string,
    generation: string,
    totalBytes: number,
    chunkCount: number,
    storageKind: "sqlite" | "r2",
    r2Key: string | null,
    createdAt: number,
    expiresAt: number,
  ): Promise<void> {
    const sql = this.getSql();
    if (!sql) return;

    const prevRows = sql
      .exec(`SELECT generation, storage_kind, r2_key FROM blob_meta WHERE blob_id = ?`, blobID)
      .toArray() as Array<{ generation: string; storage_kind: string; r2_key: string | null }>;

    sql.exec(
      `INSERT OR REPLACE INTO blob_meta (blob_id, generation, total_bytes, chunk_count, storage_kind, r2_key, created_at, expires_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      blobID,
      generation,
      totalBytes,
      chunkCount,
      storageKind,
      r2Key,
      createdAt,
      expiresAt,
    );

    // Clean up superseded generation only AFTER the new generation is committed.
    for (const prev of prevRows) {
      if (prev.generation !== generation) {
        if (prev.storage_kind === "r2" && prev.r2_key) {
          await this.deleteR2KeyOrQueue(prev.r2_key);
        }
        sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ? AND generation = ?`, blobID, prev.generation);
      }
    }
  }

  private async deleteR2KeyOrQueue(r2Key: string): Promise<void> {
    if (!this.env?.CLIP_BLOBS) return;
    try {
      await this.env.CLIP_BLOBS.delete(r2Key);
    } catch {
      const sql = this.getSql();
      const failedAt = Date.now();
      await this.scheduleAlarmAt(failedAt + CLEANUP_RETRY_MS);
      sql?.exec(
        `INSERT OR IGNORE INTO pending_r2_deletes (r2_key, created_at) VALUES (?, ?)`,
        r2Key,
        failedAt,
      );
    }
  }

  private async drainPendingR2Deletes(now: number): Promise<void> {
    if (!this.env?.CLIP_BLOBS) return;
    const sql = this.getSql();
    if (!sql) return;
    const rows = sql.exec<{ r2_key: string }>(
      `SELECT r2_key FROM pending_r2_deletes WHERE created_at <= ? ORDER BY created_at LIMIT 20`,
      now - CLEANUP_RETRY_MS,
    ).toArray();
    for (const row of rows) {
      try {
        await this.env.CLIP_BLOBS.delete(row.r2_key);
        sql.exec(`DELETE FROM pending_r2_deletes WHERE r2_key = ?`, row.r2_key);
      } catch {
        sql.exec(
          `UPDATE pending_r2_deletes SET created_at = ? WHERE r2_key = ?`,
          Date.now(),
          row.r2_key,
        );
      }
    }
  }

  private pruneOrphanStagingChunks(now: number): void {
    const sql = this.getSql();
    if (!sql) return;
    const cutoff = now - ORPHAN_STAGING_TTL_MS;
    const activeUploads = [...this.activeSqliteUploads];
    const excludeActive = activeUploads.length === 0
      ? ""
      : `AND generation NOT IN (${activeUploads.map(() => "?").join(", ")})`;
    sql.exec(
      `DELETE FROM blob_chunks
       WHERE created_at <= ?
         ${excludeActive}
         AND NOT EXISTS (
           SELECT 1 FROM blob_meta
           WHERE blob_meta.blob_id = blob_chunks.blob_id
             AND blob_meta.generation = blob_chunks.generation
         )`,
      cutoff,
      ...activeUploads,
    );
  }

  private saveRecentEnvelope(item: CachedEnvelope, now: number): void {
    this.pruneRecentEnvelopes(now);
    const sql = this.getSql();
    if (!sql) {
      this.recentMemory.push(item);
      if (this.recentMemory.length > MAX_RECENT_ENVELOPES) {
        this.recentMemory.splice(0, this.recentMemory.length - MAX_RECENT_ENVELOPES);
      }
      return;
    }

    const isBinary = typeof item.payload === "string" ? 0 : 1;
    const payloadBytes =
      typeof item.payload === "string"
        ? textEncoder.encode(item.payload)
        : new Uint8Array(item.payload);
    sql.exec(
      `INSERT INTO recent_envelopes (received_at, sender_device_id, is_binary, payload) VALUES (?, ?, ?, ?)`,
      item.receivedAt,
      item.senderDeviceID,
      isBinary,
      payloadBytes,
    );
    sql.exec(
      `DELETE FROM recent_envelopes WHERE seq NOT IN (
        SELECT seq FROM recent_envelopes ORDER BY seq DESC LIMIT ?
      )`,
      MAX_RECENT_ENVELOPES,
    );
  }

  private handleRecent(deviceID: string, options?: RecentQueryOptions): Response {
    const frames = this.loadRecentFrames(deviceID, options);
    const stream = new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(textEncoder.encode('{"ok":true,"envelopes":['));
        const separator = textEncoder.encode(",");
        let hasEnvelope = false;
        for (const { payload } of frames) {
          let encoded: string;
          try {
            const parsed: unknown = JSON.parse(
              typeof payload === "string" ? payload : strictTextDecoder.decode(payload),
            );
            if (parsed === null) continue;
            encoded = JSON.stringify(parsed);
          } catch {
            continue;
          }
          if (hasEnvelope) controller.enqueue(separator);
          controller.enqueue(textEncoder.encode(encoded));
          hasEnvelope = true;
        }
        controller.enqueue(textEncoder.encode("]}"));
        controller.close();
      },
    });
    return new Response(stream, {
      headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
    });
  }

  private *loadRecentFrames(
    deviceID: string,
    options?: RecentQueryOptions,
  ): Generator<{
    is_binary: number;
    payload: ArrayBuffer | string;
  }> {
    this.pruneRecentEnvelopes(Date.now());
    const since = options?.since;
    const limit = options?.limit;
    const sql = this.getSql();
    if (!sql) {
      let matching = this.recentMemory.filter(
        (envelope) =>
          envelope.senderDeviceID !== deviceID &&
          (since === undefined || envelope.receivedAt > since),
      );
      if (limit !== undefined && matching.length > limit) {
        matching = matching.slice(matching.length - limit);
      }
      for (const envelope of matching) {
        yield {
          is_binary: typeof envelope.payload === "string" ? 0 : 1,
          payload: envelope.payload,
        };
      }
      return;
    }
    if (since === undefined && limit === undefined) {
      yield* sql.exec<{ is_binary: number; payload: ArrayBuffer }>(
        `SELECT is_binary, payload FROM recent_envelopes WHERE sender_device_id <> ? ORDER BY seq ASC`,
        deviceID,
      );
      return;
    }
    if (since !== undefined && limit === undefined) {
      yield* sql.exec<{ is_binary: number; payload: ArrayBuffer }>(
        `SELECT is_binary, payload FROM recent_envelopes WHERE sender_device_id <> ? AND received_at > ? ORDER BY seq ASC`,
        deviceID,
        since,
      );
      return;
    }
    if (since === undefined) {
      yield* sql.exec<{ is_binary: number; payload: ArrayBuffer }>(
        `SELECT is_binary, payload FROM (SELECT seq, is_binary, payload FROM recent_envelopes WHERE sender_device_id <> ? ORDER BY seq DESC LIMIT ?) ORDER BY seq ASC`,
        deviceID,
        limit!,
      );
      return;
    }
    yield* sql.exec<{ is_binary: number; payload: ArrayBuffer }>(
      `SELECT is_binary, payload FROM (SELECT seq, is_binary, payload FROM recent_envelopes WHERE sender_device_id <> ? AND received_at > ? ORDER BY seq DESC LIMIT ?) ORDER BY seq ASC`,
      deviceID,
      since,
      limit!,
    );
  }

  private pruneRecentEnvelopes(now: number): void {
    const cutoff = now - ENVELOPE_TTL_MS;
    const sql = this.getSql();
    if (!sql) {
      this.recentMemory = this.recentMemory.filter((item) => item.receivedAt > cutoff);
      return;
    }
    sql.exec(`DELETE FROM recent_envelopes WHERE received_at <= ?`, cutoff);
  }

  private async pruneExpiredBlobs(now: number): Promise<void> {
    const sql = this.getSql();
    if (sql) {
      const expired = sql
        .exec(
          `SELECT blob_id, generation, storage_kind, r2_key FROM blob_meta WHERE expires_at <= ?`,
          now,
        )
        .toArray() as Array<{
        blob_id: string;
        generation: string;
        storage_kind: string;
        r2_key: string | null;
      }>;
      for (const row of expired) {
        if (row.storage_kind === "r2" && row.r2_key) {
          await this.deleteR2KeyOrQueue(row.r2_key);
        }
        sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ? AND generation = ?`, row.blob_id, row.generation);
        sql.exec(`DELETE FROM blob_meta WHERE blob_id = ? AND generation = ?`, row.blob_id, row.generation);
      }
      return;
    }
    for (const [id, record] of this.memoryBlobs.entries()) {
      if (record.expiresAt <= now) {
        this.memoryBlobs.delete(id);
      }
    }
  }

  private async enforceRoomBlobQuota(now: number): Promise<void> {
    const sql = this.getSql();
    if (sql) {
      const rows = sql
        .exec(
          `SELECT blob_id, generation, total_bytes, storage_kind, r2_key FROM blob_meta WHERE expires_at > ? ORDER BY created_at ASC`,
          now,
        )
        .toArray() as Array<{
        blob_id: string;
        generation: string;
        total_bytes: number;
        storage_kind: string;
        r2_key: string | null;
      }>;

      let totalBytes = rows.reduce((sum, r) => sum + r.total_bytes, 0);
      let count = rows.length;
      const quotaBytes = this.env?.CLIP_BLOBS ? MAX_R2_BLOB_BYTES * 2 : MAX_ROOM_BLOB_BYTES;

      for (const row of rows) {
        if (count <= MAX_ROOM_BLOBS && totalBytes <= quotaBytes) {
          break;
        }
        if (row.storage_kind === "r2" && row.r2_key) {
          await this.deleteR2KeyOrQueue(row.r2_key);
        }
        sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ? AND generation = ?`, row.blob_id, row.generation);
        sql.exec(`DELETE FROM blob_meta WHERE blob_id = ? AND generation = ?`, row.blob_id, row.generation);
        totalBytes -= row.total_bytes;
        count -= 1;
      }
      return;
    }

    const sorted = Array.from(this.memoryBlobs.entries()).sort((a, b) => a[1].createdAt - b[1].createdAt);
    let totalBytes = sorted.reduce((sum, [, rec]) => sum + rec.data.byteLength, 0);
    let count = sorted.length;
    for (const [id, rec] of sorted) {
      if (count <= MAX_ROOM_BLOBS && totalBytes <= MAX_ROOM_BLOB_BYTES) {
        break;
      }
      this.memoryBlobs.delete(id);
      totalBytes -= rec.data.byteLength;
      count -= 1;
    }
  }

  private scheduleAlarmAt(deadline: number): Promise<void> {
    const storage = this.state?.storage;
    if (typeof storage?.setAlarm !== "function") {
      return Promise.resolve();
    }
    const update = this.alarmUpdate.then(async () => {
      const current = await storage.getAlarm();
      if (current === null || deadline < current) {
        await storage.setAlarm(deadline);
      }
    });
    this.alarmUpdate = update.catch(() => {});
    return update;
  }

  private async scheduleNextAlarm(): Promise<void> {
    if (typeof this.state?.storage?.setAlarm !== "function") {
      return;
    }
    const now = Date.now();
    let nextExpiry = Infinity;
    const sql = this.getSql();
    if (sql) {
      const envRow = sql
        .exec(`SELECT MIN(received_at) AS min_ts FROM recent_envelopes`)
        .toArray()[0] as { min_ts: number | null } | undefined;
      if (envRow?.min_ts != null) {
        nextExpiry = envRow.min_ts + ENVELOPE_TTL_MS;
      }
      const blobRow = sql
        .exec(`SELECT MIN(expires_at) AS min_exp FROM blob_meta`)
        .toArray()[0] as { min_exp: number | null } | undefined;
      if (blobRow?.min_exp != null) {
        nextExpiry = Math.min(nextExpiry, blobRow.min_exp);
      }
      const staging = sql.exec<{ generation: string; oldest: number }>(
        `SELECT generation, MIN(created_at) AS oldest FROM blob_chunks
         WHERE NOT EXISTS (
           SELECT 1 FROM blob_meta
           WHERE blob_meta.blob_id = blob_chunks.blob_id
             AND blob_meta.generation = blob_chunks.generation
         )
         GROUP BY generation`,
      );
      for (const staged of staging) {
        const expiry = staged.oldest + ORPHAN_STAGING_TTL_MS;
        const deadline = expiry <= now && this.activeSqliteUploads.has(staged.generation)
          ? now + CLEANUP_RETRY_MS
          : expiry;
        nextExpiry = Math.min(nextExpiry, deadline);
      }
      if (this.env?.CLIP_BLOBS) {
        const pending = sql.exec<{ oldest: number | null }>(
          `SELECT MIN(created_at) AS oldest FROM pending_r2_deletes`,
        ).one();
        if (pending.oldest !== null) {
          nextExpiry = Math.min(nextExpiry, pending.oldest + CLEANUP_RETRY_MS);
        }
      }
    } else {
      for (const envelope of this.recentMemory) {
        nextExpiry = Math.min(nextExpiry, envelope.receivedAt + ENVELOPE_TTL_MS);
      }
      for (const record of this.memoryBlobs.values()) {
        nextExpiry = Math.min(nextExpiry, record.expiresAt);
      }
    }

    if (Number.isFinite(nextExpiry)) {
      await this.scheduleAlarmAt(nextExpiry);
    }
  }
}
