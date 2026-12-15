/// <reference types="@cloudflare/workers-types" />

export interface Env {
  CLIP_ROOM: DurableObjectNamespace;
}

interface CachedEnvelope {
  receivedAt: number;
  senderDeviceID: string;
  payload: ArrayBuffer | string;
}

interface MemoryBlobRecord {
  data: Uint8Array;
  expiresAt: number;
}

export const MAX_RECENT_ENVELOPES = 20;
export const ENVELOPE_TTL_MS = 10 * 60 * 1000; // 10 minutes in-memory hot cache (ciphertext only)
export const MAX_PAYLOAD_BYTES = 5 * 1024 * 1024; // 5 MiB per WebSocket / publish frame
export const MAX_BLOB_BYTES = 50 * 1024 * 1024; // 50 MiB per encrypted media blob (video/large photo)
export const BLOB_TTL_MS = 60 * 60 * 1000; // 1 hour auto-expiry for encrypted media blobs
export const BLOB_CHUNK_BYTES = 512 * 1024; // 512 KiB SQLite chunk size

const ROOM_PATTERN = /^[a-f0-9]{16,64}$/i;
const DEVICE_PATTERN = /^[a-zA-Z0-9._-]{1,128}$/;
const BLOB_ID_PATTERN = /^[a-f0-9-]{8,64}$/i;
const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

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

function getClipRoom(env: Env, ctx?: ExecutionContext): DurableObjectNamespace {
  const fromExports = (ctx as unknown as { exports?: { ClipRoom?: DurableObjectNamespace } } | undefined)
    ?.exports?.ClipRoom;
  return fromExports ?? env.CLIP_ROOM;
}

export default {
  async fetch(request: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    const clipRoom = getClipRoom(env, ctx);

    if (url.pathname === "/health") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      return Response.json({ ok: true, service: "clipnest-relay" });
    }

    if (url.pathname === "/ws") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      const room = url.searchParams.get("room")?.trim().toLowerCase();
      const device = url.searchParams.get("device")?.trim();
      if (!room || !ROOM_PATTERN.test(room) || !device || !DEVICE_PATTERN.test(device)) {
        return new Response("Missing or invalid room/device parameter", { status: 400 });
      }
      const id = clipRoom.idFromName(room);
      const stub = clipRoom.get(id);
      return stub.fetch(request);
    }

    if (url.pathname === "/publish") {
      if (request.method !== "POST") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      const room = url.searchParams.get("room")?.trim().toLowerCase();
      const device = url.searchParams.get("device")?.trim();
      if (!room || !ROOM_PATTERN.test(room) || !device || !DEVICE_PATTERN.test(device)) {
        return new Response("Missing or invalid room/device parameter", { status: 400 });
      }
      const id = clipRoom.idFromName(room);
      const stub = clipRoom.get(id);
      return stub.fetch(request);
    }

    if (url.pathname === "/recent") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      const room = url.searchParams.get("room")?.trim().toLowerCase();
      const device = url.searchParams.get("device")?.trim();
      if (!room || !ROOM_PATTERN.test(room) || !device || !DEVICE_PATTERN.test(device)) {
        return new Response("Missing or invalid room/device parameter", { status: 400 });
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
      const id = clipRoom.idFromName(room);
      const stub = clipRoom.get(id);
      return stub.fetch(request);
    }

    return new Response("Not Found", { status: 404 });
  },
};

/**
 * Durable Object acting as a zero-knowledge encrypted clipboard room.
 * - Broadcasts opaque E2EE SyncEnvelope frames over WebSocket & HTTP /publish.
 * - Stores chunked E2EE media blobs (videos & large photos up to 50 MiB) in DO SQLite with 1h TTL.
 * No keys or plaintext ever touch the server.
 */
export class ClipRoom implements DurableObject {
  private readonly sockets = new Map<WebSocket, string>();
  private recent: CachedEnvelope[] = [];
  private readonly memoryBlobs = new Map<string, MemoryBlobRecord>();
  private sqlInitialized = false;

  constructor(private readonly state: DurableObjectState) {}

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);

    if (url.pathname.startsWith("/blob/")) {
      const segments = url.pathname.split("/").filter(Boolean);
      const blobID = segments[2]?.trim().toLowerCase() ?? "";
      if (!BLOB_ID_PATTERN.test(blobID)) {
        return new Response("Invalid blob identifier", { status: 400 });
      }
      if (request.method === "PUT") {
        return this.handlePutBlob(blobID, request);
      }
      if (request.method === "GET") {
        return this.handleGetBlob(blobID);
      }
      return new Response("Method Not Allowed", { status: 405 });
    }

    if (url.pathname === "/publish") {
      if (request.method !== "POST") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      const deviceID = url.searchParams.get("device")?.trim();
      if (!deviceID) {
        return new Response("Missing device parameter", { status: 400 });
      }
      const body = await request.arrayBuffer();
      if (body.byteLength === 0) {
        return new Response("Empty payload", { status: 400 });
      }
      if (body.byteLength > MAX_PAYLOAD_BYTES) {
        return Response.json(
          { type: "error", code: "payload_too_large", maxBytes: MAX_PAYLOAD_BYTES },
          { status: 413 }
        );
      }
      const delivered = this.cacheAndBroadcast(body, deviceID);
      return Response.json({ ok: true, delivered });
    }

    if (url.pathname === "/recent") {
      if (request.method !== "GET") {
        return new Response("Method Not Allowed", { status: 405 });
      }
      const deviceID = url.searchParams.get("device")?.trim();
      if (!deviceID) {
        return new Response("Missing device parameter", { status: 400 });
      }
      this.pruneRecent();
      const envelopes = this.recent
        .filter((item) => item.senderDeviceID !== deviceID)
        .map((item) => {
          const text =
            typeof item.payload === "string"
              ? item.payload
              : textDecoder.decode(new Uint8Array(item.payload));
          try {
            return JSON.parse(text);
          } catch {
            return null;
          }
        })
        .filter((v) => v !== null);
      return Response.json({ ok: true, envelopes });
    }

    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("Expected WebSocket upgrade", { status: 426 });
    }

    const deviceID = url.searchParams.get("device")?.trim();
    if (!deviceID) {
      return new Response("Missing device parameter", { status: 400 });
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);

    server.accept();
    this.sockets.set(server, deviceID);

    // Replay recent hot-cached ciphertext frames to newly connected devices (e.g., iOS wake-up).
    this.pruneRecent();
    for (const item of this.recent) {
      if (item.senderDeviceID === deviceID) continue;
      try {
        server.send(item.payload);
      } catch {
        this.sockets.delete(server);
        break;
      }
    }

    server.addEventListener("message", (event) => {
      const data = event.data;
      if (typeof data !== "string" && !(data instanceof ArrayBuffer)) {
        return;
      }

      if (getByteLength(data) > MAX_PAYLOAD_BYTES) {
        try {
          server.send(
            JSON.stringify({
              type: "error",
              code: "payload_too_large",
              maxBytes: MAX_PAYLOAD_BYTES,
              message: `Payload exceeds maximum allowed size of ${MAX_PAYLOAD_BYTES} bytes`,
            })
          );
        } catch {
          // Ignore send failures while tearing down oversized client frame.
        }
        try {
          server.close(1009, "Payload too large");
        } catch {
          // Ignore close failures.
        }
        this.sockets.delete(server);
        return;
      }

      if (isPingFrame(data)) {
        try {
          server.send(JSON.stringify({ type: "pong" }));
        } catch {
          this.sockets.delete(server);
        }
        return;
      }

      this.cacheAndBroadcast(data, deviceID, server);
    });

    const cleanup = () => {
      this.sockets.delete(server);
    };
    server.addEventListener("close", cleanup);
    server.addEventListener("error", cleanup);

    return new Response(null, { status: 101, webSocket: client });
  }

  private cacheAndBroadcast(
    data: ArrayBuffer | string,
    senderDeviceID: string,
    excludeSocket?: WebSocket
  ): number {
    this.pruneRecent();
    this.recent.push({ receivedAt: Date.now(), senderDeviceID, payload: data });
    if (this.recent.length > MAX_RECENT_ENVELOPES) {
      this.recent.splice(0, this.recent.length - MAX_RECENT_ENVELOPES);
    }

    let delivered = 0;
    for (const [peer, peerDeviceID] of this.sockets.entries()) {
      if (peer === excludeSocket || peerDeviceID === senderDeviceID) continue;
      try {
        peer.send(data);
        delivered += 1;
      } catch {
        this.sockets.delete(peer);
      }
    }
    return delivered;
  }

  private async handlePutBlob(blobID: string, request: Request): Promise<Response> {
    const contentLengthHeader = request.headers.get("content-length");
    if (contentLengthHeader) {
      const declared = Number(contentLengthHeader);
      if (Number.isFinite(declared) && declared > MAX_BLOB_BYTES) {
        return Response.json(
          { type: "error", code: "blob_too_large", maxBytes: MAX_BLOB_BYTES },
          { status: 413 }
        );
      }
    }

    const buffer = await request.arrayBuffer();
    if (buffer.byteLength === 0) {
      return new Response("Empty blob", { status: 400 });
    }
    if (buffer.byteLength > MAX_BLOB_BYTES) {
      return Response.json(
        { type: "error", code: "blob_too_large", maxBytes: MAX_BLOB_BYTES },
        { status: 413 }
      );
    }

    const bytes = new Uint8Array(buffer);
    const expiresAt = Date.now() + BLOB_TTL_MS;
    this.saveBlob(blobID, bytes, expiresAt);
    return Response.json({ ok: true, blobID, bytes: bytes.byteLength, expiresAt });
  }

  private async handleGetBlob(blobID: string): Promise<Response> {
    const bytes = this.loadBlob(blobID);
    if (!bytes) {
      return new Response("Blob not found or expired", { status: 404 });
    }
    return new Response(bytes, {
      status: 200,
      headers: {
        "Content-Type": "application/octet-stream",
        "Cache-Control": "private, max-age=300",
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
        CREATE TABLE IF NOT EXISTS blob_meta (
          blob_id TEXT PRIMARY KEY,
          total_bytes INTEGER NOT NULL,
          chunk_count INTEGER NOT NULL,
          expires_at INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS blob_chunks (
          blob_id TEXT NOT NULL,
          chunk_index INTEGER NOT NULL,
          data BLOB NOT NULL,
          PRIMARY KEY (blob_id, chunk_index)
        );
      `);
      this.sqlInitialized = true;
    }
    return storage.sql;
  }

  private pruneExpiredBlobs(now: number): void {
    const sql = this.getSql();
    if (sql) {
      sql.exec(`DELETE FROM blob_chunks WHERE blob_id IN (SELECT blob_id FROM blob_meta WHERE expires_at <= ?)`, now);
      sql.exec(`DELETE FROM blob_meta WHERE expires_at <= ?`, now);
      return;
    }
    for (const [id, record] of this.memoryBlobs.entries()) {
      if (record.expiresAt <= now) {
        this.memoryBlobs.delete(id);
      }
    }
  }

  private saveBlob(blobID: string, bytes: Uint8Array, expiresAt: number): void {
    const now = Date.now();
    this.pruneExpiredBlobs(now);

    const sql = this.getSql();
    if (!sql) {
      this.memoryBlobs.set(blobID, { data: bytes, expiresAt });
      return;
    }

    sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ?`, blobID);
    sql.exec(`DELETE FROM blob_meta WHERE blob_id = ?`, blobID);

    const chunkCount = Math.ceil(bytes.byteLength / BLOB_CHUNK_BYTES);
    for (let i = 0; i < chunkCount; i++) {
      const start = i * BLOB_CHUNK_BYTES;
      const end = Math.min(start + BLOB_CHUNK_BYTES, bytes.byteLength);
      const slice = bytes.slice(start, end);
      sql.exec(
        `INSERT INTO blob_chunks (blob_id, chunk_index, data) VALUES (?, ?, ?)`,
        blobID,
        i,
        slice
      );
    }
    sql.exec(
      `INSERT INTO blob_meta (blob_id, total_bytes, chunk_count, expires_at) VALUES (?, ?, ?, ?)`,
      blobID,
      bytes.byteLength,
      chunkCount,
      expiresAt
    );
  }

  private loadBlob(blobID: string): Uint8Array | null {
    const now = Date.now();
    this.pruneExpiredBlobs(now);

    const sql = this.getSql();
    if (!sql) {
      const record = this.memoryBlobs.get(blobID);
      if (!record || record.expiresAt <= now) {
        this.memoryBlobs.delete(blobID);
        return null;
      }
      return record.data;
    }

    const metaRows = sql
      .exec(`SELECT total_bytes, chunk_count, expires_at FROM blob_meta WHERE blob_id = ?`, blobID)
      .toArray();
    if (metaRows.length === 0) {
      return null;
    }
    const meta = metaRows[0] as { total_bytes: number; chunk_count: number; expires_at: number };
    if (meta.expires_at <= now) {
      this.pruneExpiredBlobs(now);
      return null;
    }

    const chunkRows = sql
      .exec(`SELECT data FROM blob_chunks WHERE blob_id = ? ORDER BY chunk_index ASC`, blobID)
      .toArray();
    if (chunkRows.length !== meta.chunk_count) {
      return null;
    }

    const combined = new Uint8Array(meta.total_bytes);
    let offset = 0;
    for (const row of chunkRows) {
      const raw = (row as { data: ArrayBuffer | Uint8Array }).data;
      const chunk = raw instanceof Uint8Array ? raw : new Uint8Array(raw);
      combined.set(chunk, offset);
      offset += chunk.byteLength;
    }
    return combined;
  }

  private pruneRecent(): void {
    const cutoff = Date.now() - ENVELOPE_TTL_MS;
    this.recent = this.recent.filter((item) => item.receivedAt >= cutoff);
  }
}
