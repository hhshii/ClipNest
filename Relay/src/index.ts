/// <reference types="@cloudflare/workers-types" />

export interface Env { CLIP_ROOM: DurableObjectNamespace; CLIP_BLOBS?: R2Bucket; RELAY_APP_TOKEN?: string }
type CachedEnvelope = { receivedAt: number; senderDeviceID: string; payload: ArrayBuffer | string };
type MemoryBlobRecord = { generation: string; data: Uint8Array; expiresAt: number; createdAt: number };
type BlobMetaRow = {
  blob_id: string; generation: string; total_bytes: number; chunk_count: number;
  storage_kind: string; r2_key: string | null; expires_at: number;
};
type RecentQueryOptions = { since?: number; limit?: number };

export const MAX_RECENT_ENVELOPES = 20;
export const ENVELOPE_TTL_MS = 10 * 60 * 1000;
export const MAX_PAYLOAD_BYTES = 1536 * 1024;
export const MAX_SQLITE_BLOB_BYTES = 16 * 1024 * 1024;
export const MAX_R2_BLOB_BYTES = 50 * 1024 * 1024;
export const MAX_BLOB_BYTES = MAX_SQLITE_BLOB_BYTES;
export const MAX_ROOM_BLOB_BYTES = 32 * 1024 * 1024;
export const MAX_ROOM_BLOBS = 8;
export const BLOB_TTL_MS = 60 * 60 * 1000;
export const BLOB_CHUNK_BYTES = 512 * 1024;
export const MAX_SOCKETS_PER_ROOM = 12;
export const RATE_WINDOW_MS = 60 * 1000;
export const MAX_PUBLISH_PER_MIN = 120;
export const MAX_APP_PING_PER_MIN = 120;
export const MAX_READ_PER_MIN = 120;
export const MAX_WS_CONNECT_PER_MIN = 30;
export const BLOB_RATE_WINDOW_MS = 10 * 60 * 1000;
export const MAX_BLOB_PUT_PER_10MIN = 24;
export const ORPHAN_STAGING_TTL_MS = 5 * 60 * 1000;
export const ROOM_AUTH_HEADER = "x-clipnest-room-auth";
export const APP_TOKEN_HEADER = "x-clipnest-app-token";

const ROOM_RE = /^[a-f0-9]{48}$/i, DEVICE_RE = /^[a-zA-Z0-9._-]{1,128}$/, BLOB_ID_RE = /^[a-f0-9-]{8,64}$/i, AUTH_RE = /^[a-f0-9]{64}$/i;
const PING_FRAME = '{"type":"ping"}', PONG_FRAME = '{"type":"pong"}', CLEANUP_RETRY_MS = 60_000;
const enc = new TextEncoder(), dec = new TextDecoder(), strictDec = new TextDecoder("utf-8", { fatal: true, ignoreBOM: false });
const RECENT_PREFIX = enc.encode('{"ok":true,"envelopes":['), RECENT_COMMA = enc.encode(","), RECENT_SUFFIX = enc.encode("]}");

const jsonErr = (code: string, status: number, extra?: Record<string, unknown>, headers?: HeadersInit) =>
  Response.json({ type: "error", code, ...extra }, { status, headers });
const textErr = (msg: string, status: number) => new Response(msg, { status });
const octetRes = (body: BodyInit, size: number) =>
  new Response(body, { status: 200, headers: { "Content-Type": "application/octet-stream", "Content-Length": String(size), "Cache-Control": "no-store" } });

function parseIntParam(raw: string | null, clamp = false): number | undefined {
  const t = raw?.trim();
  if (!t || !(clamp ? /^-?\d+$/ : /^\d+$/).test(t)) return undefined;
  const n = Number(t);
  if (clamp) return Number.isFinite(n) ? Math.min(MAX_RECENT_ENVELOPES, Math.max(1, Math.trunc(n))) : undefined;
  return Number.isSafeInteger(n) && n >= 0 ? n : undefined;
}

const parseRecentOptions = (url: URL, allowReplay: boolean): RecentQueryOptions => ({
  since: parseIntParam(url.searchParams.get("since")),
  limit: (allowReplay ? parseIntParam(url.searchParams.get("replay_limit"), true) : undefined) ?? parseIntParam(url.searchParams.get("limit"), true),
});

export function exceedsPayloadLimit(data: ArrayBuffer | string): boolean {
  if (typeof data !== "string") return data.byteLength > MAX_PAYLOAD_BYTES;
  if (data.length > MAX_PAYLOAD_BYTES) return true;
  return data.length * 3 > MAX_PAYLOAD_BYTES && enc.encode(data).byteLength > MAX_PAYLOAD_BYTES;
}

function isPingFrame(data: ArrayBuffer | string): boolean {
  if ((typeof data === "string" ? data.length : data.byteLength) > 256) return false;
  const t = (typeof data === "string" ? data : dec.decode(data)).trim();
  if (!t.startsWith("{") || !t.endsWith("}")) return false;
  try {
    const p: unknown = JSON.parse(t);
    return typeof p === "object" && p !== null && !Array.isArray(p) && (p as { type?: unknown }).type === "ping";
  } catch { return false; }
}

const sha256Bytes = async (v: string) => new Uint8Array(await crypto.subtle.digest("SHA-256", enc.encode(v)));

export async function deriveExpectedRoomID(authToken: string): Promise<string> {
  const bytes = (await sha256Bytes(authToken.trim().toLowerCase())).subarray(0, 24);
  let out = "";
  for (let i = 0; i < bytes.length; i++) out += bytes[i].toString(16).padStart(2, "0");
  return out;
}

function timingSafeEqualBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.byteLength !== b.byteLength) return false;
  const subtle = crypto.subtle as SubtleCrypto & { timingSafeEqual?: (x: BufferSource, y: BufferSource) => boolean };
  if (typeof subtle.timingSafeEqual === "function") return subtle.timingSafeEqual(a, b);
  let diff = 0;
  for (let i = 0; i < a.byteLength; i++) diff |= a[i] ^ b[i];
  return diff === 0;
}

async function verifyStatelessRoomAuth(request: Request, roomID: string): Promise<boolean> {
  const token = request.headers.get(ROOM_AUTH_HEADER)?.trim().toLowerCase();
  if (!token || !AUTH_RE.test(token)) return false;
  return timingSafeEqualBytes(enc.encode(await deriveExpectedRoomID(token)), enc.encode(roomID.toLowerCase()));
}

function parseBlobPath(pathname: string): { room: string; blobID: string } | null {
  const segs = pathname.split("/").filter(Boolean);
  return segs.length === 3 && segs[0] === "blob"
    ? { room: segs[1].trim().toLowerCase(), blobID: segs[2].trim().toLowerCase() }
    : null;
}

async function readBodyWithLimit(request: Request, maxBytes: number): Promise<{ ok: true; data: ArrayBuffer } | { ok: false; status: number }> {
  const declared = Number(request.headers.get("content-length") ?? NaN);
  if (Number.isFinite(declared) && declared > maxBytes) return { ok: false, status: 413 };
  if (!request.body) return { ok: false, status: 400 };
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value?.byteLength) continue;
      if ((total += value.byteLength) > maxBytes) { await reader.cancel().catch(() => {}); return { ok: false, status: 413 }; }
      chunks.push(value);
    }
  } catch { return { ok: false, status: 499 }; }
  if (total === 0) return { ok: false, status: 400 };
  if (chunks.length === 1 && chunks[0].byteOffset === 0 && chunks[0].byteLength === chunks[0].buffer.byteLength) {
    return { ok: true, data: chunks[0].buffer as ArrayBuffer };
  }
  const combined = new Uint8Array(total);
  let offset = 0;
  for (const c of chunks) { combined.set(c, offset); offset += c.byteLength; }
  return { ok: true, data: combined.buffer };
}

async function routeWorker(request: Request, env: Env, url: URL, ctx?: ExecutionContext): Promise<Response> {
  const { pathname } = url;
  if (pathname === "/health") {
    return request.method !== "GET" ? textErr("Method Not Allowed", 405) : Response.json({
      ok: true, service: "clipnest-relay", hibernation: true, authMode: "stateless-sha256",
      storageMode: env.CLIP_BLOBS ? "r2" : "sqlite-stream",
      maxPayloadBytes: MAX_PAYLOAD_BYTES, maxBlobBytes: env.CLIP_BLOBS ? MAX_R2_BLOB_BYTES : MAX_SQLITE_BLOB_BYTES,
    });
  }
  if (env.RELAY_APP_TOKEN) {
    const [ha, hb] = await Promise.all([sha256Bytes(request.headers.get(APP_TOKEN_HEADER) ?? ""), sha256Bytes(env.RELAY_APP_TOKEN)]);
    if (!timingSafeEqualBytes(ha, hb)) return jsonErr("unauthorized_app", 401);
  }

  let room: string;
  if (pathname === "/ws" || pathname === "/publish" || pathname === "/recent") {
    if (request.method !== (pathname === "/publish" ? "POST" : "GET")) return textErr("Method Not Allowed", 405);
    room = url.searchParams.get("room")?.trim().toLowerCase() ?? "";
    if (!ROOM_RE.test(room) || !DEVICE_RE.test(url.searchParams.get("device")?.trim() ?? "")) {
      return textErr("Missing or invalid room/device parameter", 400);
    }
  } else if (pathname.startsWith("/blob/")) {
    const parsed = parseBlobPath(pathname);
    if (!parsed) return textErr("Invalid blob path", 400);
    if (!ROOM_RE.test(parsed.room) || !BLOB_ID_RE.test(parsed.blobID)) return textErr("Invalid room or blob identifier", 400);
    if (request.method !== "PUT" && request.method !== "GET") return textErr("Method Not Allowed", 405);
    room = parsed.room;
  } else {
    return textErr("Not Found", 404);
  }

  if (!(await verifyStatelessRoomAuth(request, room))) return jsonErr("invalid_room_auth", 401);
  const ns = (ctx as unknown as { exports?: { ClipRoom?: DurableObjectNamespace } } | undefined)?.exports?.ClipRoom ?? env.CLIP_ROOM;
  return ns.get(ns.idFromName(room)).fetch(request);
}

export default {
  async fetch(request: Request, env: Env, ctx?: ExecutionContext): Promise<Response> {
    const url = new URL(request.url);
    const res = await routeWorker(request, env, url, ctx);
    if (request.method === "GET" && res.headers.get("Cache-Control") !== "no-store" && (url.pathname === "/recent" || url.pathname.startsWith("/blob/"))) {
      const headers = new Headers(res.headers);
      headers.set("Cache-Control", "no-store");
      return new Response(res.body, { status: res.status, statusText: res.statusText, headers });
    }
    return res;
  },
};

/** Zero-knowledge, Hibernation-enabled encrypted clipboard room Durable Object. */
export class ClipRoom implements DurableObject {
  private readonly fallbackSockets = new Map<WebSocket, string>();
  private recentMemory: CachedEnvelope[] = [];
  private readonly memoryBlobs = new Map<string, MemoryBlobRecord>();
  private readonly memoryRateLimits = new Map<string, { windowStart: number; count: number }>();
  private readonly activeSqliteUploads = new Set<string>();
  private alarmUpdate = Promise.resolve();
  private sqlInitialized = false;

  constructor(private readonly state: DurableObjectState, private readonly env?: Env) {
    if (typeof state?.setWebSocketAutoResponse === "function" && typeof WebSocketRequestResponsePair !== "undefined") {
      state.setWebSocketAutoResponse(new WebSocketRequestResponsePair(PING_FRAME, PONG_FRAME));
    }
  }

  private supportsHibernation = () => typeof this.state?.acceptWebSocket === "function" && typeof this.state?.getWebSockets === "function";

  private socketDeviceID(ws: WebSocket): string {
    const att = (typeof ws.deserializeAttachment === "function" ? ws.deserializeAttachment() : null) as { deviceID?: string } | null;
    const tags = typeof this.state?.getTags === "function" ? this.state.getTags(ws) : [];
    return att?.deviceID ?? tags[0] ?? this.fallbackSockets.get(ws) ?? "";
  }

  private getActiveSockets(): Array<{ socket: WebSocket; deviceID: string }> {
    return this.supportsHibernation()
      ? this.state.getWebSockets().map((socket) => ({ socket, deviceID: this.socketDeviceID(socket) }))
      : Array.from(this.fallbackSockets.entries(), ([socket, deviceID]) => ({ socket, deviceID }));
  }

  private dropSocket(ws: WebSocket, code?: number, reason = ""): void {
    this.fallbackSockets.delete(ws);
    if (code !== undefined) try { ws.close(code, reason); } catch {}
  }

  private trySend(ws: WebSocket, data: string | ArrayBuffer): boolean {
    try { ws.send(data); return true; } catch { this.fallbackSockets.delete(ws); return false; }
  }

  private consumeRateLimit(bucket: string, windowMs: number, maxAllowed: number): boolean {
    const now = Date.now(), sql = this.getSql();
    if (!sql) {
      const e = this.memoryRateLimits.get(bucket);
      if (!e || now - e.windowStart >= windowMs) { this.memoryRateLimits.set(bucket, { windowStart: now, count: 1 }); return true; }
      if (e.count >= maxAllowed) return false;
      e.count += 1;
      return true;
    }
    const row = sql.exec<{ window_start: number; count: number }>(`SELECT window_start, count FROM rate_limits WHERE bucket = ?`, bucket).toArray()[0];
    if (!row || now - row.window_start >= windowMs) {
      sql.exec(`INSERT OR REPLACE INTO rate_limits (bucket, window_start, count) VALUES (?, ?, 1)`, bucket, now);
      return true;
    }
    if (row.count >= maxAllowed) return false;
    sql.exec(`UPDATE rate_limits SET count = count + 1 WHERE bucket = ?`, bucket);
    return true;
  }

  private checkRateLimit(bucket: string, windowMs: number, maxAllowed: number, retryAfter = 30): Response | null {
    return this.consumeRateLimit(bucket, windowMs, maxAllowed) ? null
      : jsonErr("rate_limited", 429, { retryAfterSeconds: retryAfter }, { "Retry-After": String(retryAfter) });
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const blobPath = url.pathname.startsWith("/blob/") ? parseBlobPath(url.pathname) : null;
    const room = blobPath ? blobPath.room : (url.searchParams.get("room")?.trim().toLowerCase() ?? "");
    if (!ROOM_RE.test(room) || !(await verifyStatelessRoomAuth(request, room))) return jsonErr("invalid_room_auth", 401);

    if (url.pathname.startsWith("/blob/")) {
      const blobID = blobPath?.blobID ?? "";
      if (!BLOB_ID_RE.test(blobID)) return textErr("Invalid blob identifier", 400);
      if (request.method === "PUT") return this.checkRateLimit("blob_put", BLOB_RATE_WINDOW_MS, MAX_BLOB_PUT_PER_10MIN, 60) ?? this.handlePutBlob(room, blobID, request);
      if (request.method === "GET") return this.checkRateLimit("read", RATE_WINDOW_MS, MAX_READ_PER_MIN) ?? this.handleGetBlob(blobID);
      return textErr("Method Not Allowed", 405);
    }

    const deviceID = url.searchParams.get("device")?.trim();
    const guard = (method: string | null, bucket: string, max: number) =>
      (method && request.method !== method ? textErr("Method Not Allowed", 405) : null)
      ?? this.checkRateLimit(bucket, RATE_WINDOW_MS, max)
      ?? (!deviceID ? textErr("Missing device parameter", 400) : null);

    if (url.pathname === "/publish") {
      const err = guard("POST", "publish", MAX_PUBLISH_PER_MIN);
      if (err) return err;
      const body = await readBodyWithLimit(request, MAX_PAYLOAD_BYTES);
      if (!body.ok) return body.status === 413 ? jsonErr("payload_too_large", 413, { maxBytes: MAX_PAYLOAD_BYTES }) : textErr("Invalid payload", body.status);
      return Response.json({ ok: true, delivered: await this.cacheAndBroadcast(body.data, deviceID!) });
    }
    if (url.pathname === "/recent") {
      return guard("GET", "read", MAX_READ_PER_MIN) ?? this.handleRecent(deviceID!, parseRecentOptions(url, false));
    }
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") return textErr("Expected WebSocket upgrade", 426);
    const err = guard(null, "ws_connect", MAX_WS_CONNECT_PER_MIN);
    if (err) return err;

    let others = 0;
    for (const { socket, deviceID: existingID } of this.getActiveSockets()) {
      if (existingID === deviceID) this.dropSocket(socket, 1000, "Replaced by newer connection");
      else others += 1;
    }
    if (others >= MAX_SOCKETS_PER_ROOM) return jsonErr("room_full", 429, { maxDevices: MAX_SOCKETS_PER_ROOM });

    const [client, server] = Object.values(new WebSocketPair());
    if (this.supportsHibernation()) {
      this.state.acceptWebSocket(server, [deviceID!]);
      server.serializeAttachment?.({ deviceID });
    } else {
      server.accept();
      this.fallbackSockets.set(server, deviceID!);
      server.addEventListener("message", ({ data }) => {
        if (typeof data === "string" || data instanceof ArrayBuffer) void this.handleWebSocketFrame(server, deviceID!, data);
      });
      const cleanup = () => this.fallbackSockets.delete(server);
      server.addEventListener("close", cleanup);
      server.addEventListener("error", cleanup);
    }
    for (const { is_binary, payload } of this.loadRecentFrames(deviceID!, parseRecentOptions(url, true))) {
      if (!this.trySend(server, is_binary || typeof payload === "string" ? payload : dec.decode(payload))) break;
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer): Promise<void> { const d = this.socketDeviceID(ws); if (d) await this.handleWebSocketFrame(ws, d, msg); }
  async webSocketClose(ws: WebSocket): Promise<void> { this.dropSocket(ws, 1000, "Closed"); }
  async webSocketError(ws: WebSocket): Promise<void> { this.dropSocket(ws, 1011, "Error"); }

  async alarm(): Promise<void> {
    const now = Date.now();
    this.pruneRecentEnvelopes(now);
    this.pruneOrphanStagingChunks(now);
    await this.pruneExpiredBlobs(now);
    await this.drainPendingR2Deletes(Date.now());
    await this.scheduleNextAlarm();
  }

  private async handleWebSocketFrame(ws: WebSocket, deviceID: string, data: string | ArrayBuffer): Promise<void> {
    if (exceedsPayloadLimit(data)) {
      this.trySend(ws, JSON.stringify({ type: "error", code: "payload_too_large", maxBytes: MAX_PAYLOAD_BYTES, message: `Payload exceeds maximum allowed size of ${MAX_PAYLOAD_BYTES} bytes` }));
      return this.dropSocket(ws, 1009, "Payload too large");
    }
    if (data === PING_FRAME || isPingFrame(data)) {
      if (data === PING_FRAME || this.consumeRateLimit("ping", RATE_WINDOW_MS, MAX_APP_PING_PER_MIN)) this.trySend(ws, PONG_FRAME);
      return;
    }
    if (!this.consumeRateLimit("publish", RATE_WINDOW_MS, MAX_PUBLISH_PER_MIN)) {
      this.trySend(ws, JSON.stringify({ type: "error", code: "rate_limited", message: "Too many clipboard sync frames; slow down briefly." }));
      return;
    }
    await this.cacheAndBroadcast(data, deviceID, ws);
  }

  private async cacheAndBroadcast(data: ArrayBuffer | string, senderDeviceID: string, exclude?: WebSocket): Promise<number> {
    const now = Date.now();
    this.saveRecentEnvelope({ receivedAt: now, senderDeviceID, payload: data }, now);
    await this.scheduleAlarmAt(now + ENVELOPE_TTL_MS);
    let delivered = 0;
    for (const { socket: peer, deviceID } of this.getActiveSockets()) {
      if (peer !== exclude && deviceID !== senderDeviceID && this.trySend(peer, data)) delivered += 1;
    }
    return delivered;
  }

  private async handlePutBlob(room: string, blobID: string, request: Request): Promise<Response> {
    const bucket = this.env?.CLIP_BLOBS, maxBytes = bucket ? MAX_R2_BLOB_BYTES : MAX_SQLITE_BLOB_BYTES;
    const declared = Number(request.headers.get("content-length") ?? NaN);
    if (Number.isFinite(declared) && declared > maxBytes) return jsonErr("blob_too_large", 413, { maxBytes });

    const now = Date.now(), expiresAt = now + BLOB_TTL_MS, generation = crypto.randomUUID();
    await this.pruneExpiredBlobs(now);
    const finish = async (bytes: number) => {
      await this.enforceRoomBlobQuota(now);
      await this.scheduleNextAlarm();
      return Response.json({ ok: true, blobID, generation, bytes, expiresAt });
    };

    if (bucket && request.body) {
      if (!Number.isFinite(declared) || declared <= 0) return jsonErr("content_length_required", 411);
      const r2Key = `blobs/${room}/${blobID}/${generation}`, aborter = new AbortController();
      let fixed: FixedLengthStream | undefined, putPromise: Promise<R2Object | null> | undefined;
      try {
        fixed = new FixedLengthStream(declared);
        putPromise = bucket.put(r2Key, fixed.readable, {
          httpMetadata: { contentType: "application/octet-stream" }, customMetadata: { expiresAt: String(expiresAt) },
        });
        await Promise.all([request.body.pipeTo(fixed.writable, { signal: aborter.signal }), putPromise]);
      } catch (error) {
        aborter.abort(error);
        if (fixed && !fixed.readable.locked) void fixed.readable.cancel(error).catch(() => {});
        await putPromise?.catch(() => {});
        await this.deleteR2KeyOrQueue(r2Key);
        return textErr("Failed to store blob", 400);
      }
      await this.commitBlobMeta(blobID, generation, declared, 0, "r2", r2Key, now, expiresAt);
      return finish(declared);
    }

    const sql = this.getSql();
    if (sql && request.body) {
      const staged = await this.stageSqliteBlob(sql, blobID, generation, request.body, maxBytes);
      if ("response" in staged) return staged.response;
      await this.commitBlobMeta(blobID, generation, staged.totalBytes, staged.chunkCount, "sqlite", null, now, expiresAt);
      return finish(staged.totalBytes);
    }

    const body = await readBodyWithLimit(request, maxBytes);
    if (!body.ok) return body.status === 413 ? jsonErr("blob_too_large", 413, { maxBytes }) : textErr("Empty blob", body.status);
    this.memoryBlobs.set(blobID, { generation, data: new Uint8Array(body.data), createdAt: now, expiresAt });
    return finish(body.data.byteLength);
  }

  private async stageSqliteBlob(
    sql: SqlStorage, blobID: string, generation: string, body: ReadableStream<Uint8Array>, maxBytes: number,
  ): Promise<{ totalBytes: number; chunkCount: number } | { response: Response }> {
    const reader = body.getReader(), buf = new Uint8Array(BLOB_CHUNK_BYTES);
    let fill = 0, chunkIdx = 0, totalBytes = 0, stagedAt = 0;
    const clear = () => sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ? AND generation = ?`, blobID, generation);
    const flush = async (size: number) => {
      if (chunkIdx === 0) { stagedAt = Date.now(); await this.scheduleAlarmAt(stagedAt + ORPHAN_STAGING_TTL_MS); }
      sql.exec(`INSERT INTO blob_chunks (blob_id, generation, chunk_index, created_at, data) VALUES (?, ?, ?, ?, ?)`, blobID, generation, chunkIdx++, stagedAt, buf.subarray(0, size));
    };

    this.activeSqliteUploads.add(generation);
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (done) break;
        if (!value?.byteLength) continue;
        if ((totalBytes += value.byteLength) > maxBytes) {
          await reader.cancel().catch(() => {}); clear();
          return { response: jsonErr("blob_too_large", 413, { maxBytes }) };
        }
        for (let off = 0; off < value.byteLength;) {
          const take = Math.min(BLOB_CHUNK_BYTES - fill, value.byteLength - off);
          buf.set(value.subarray(off, off + take), fill);
          fill += take; off += take;
          if (fill === BLOB_CHUNK_BYTES) { await flush(BLOB_CHUNK_BYTES); fill = 0; }
        }
      }
      if (totalBytes === 0) return { response: textErr("Empty blob", 400) };
      if (fill > 0) await flush(fill);
      return { totalBytes, chunkCount: chunkIdx };
    } catch { clear(); return { response: textErr("Upload interrupted", 499) }; }
    finally { this.activeSqliteUploads.delete(generation); }
  }

  private async handleGetBlob(blobID: string): Promise<Response> {
    const now = Date.now();
    await this.pruneExpiredBlobs(now);
    const sql = this.getSql();
    if (!sql) {
      const rec = this.memoryBlobs.get(blobID);
      if (!rec || rec.expiresAt <= now) { this.memoryBlobs.delete(blobID); return textErr("Blob not found or expired", 404); }
      return octetRes(rec.data, rec.data.byteLength);
    }
    const meta = sql.exec<BlobMetaRow>(`SELECT blob_id, generation, total_bytes, chunk_count, storage_kind, r2_key, expires_at FROM blob_meta WHERE blob_id = ?`, blobID).toArray()[0];
    if (!meta || meta.expires_at <= now) {
      if (meta) await this.pruneExpiredBlobs(now);
      return textErr("Blob not found or expired", 404);
    }
    if (meta.storage_kind === "r2" && meta.r2_key && this.env?.CLIP_BLOBS) {
      const obj = await this.env.CLIP_BLOBS.get(meta.r2_key);
      return obj?.body ? octetRes(obj.body, obj.size) : textErr("Blob not found or expired", 404);
    }
    let nextChunk = 0;
    return octetRes(new ReadableStream<Uint8Array>({
      pull(controller) {
        if (nextChunk >= meta.chunk_count) return controller.close();
        const row = sql.exec<{ data: ArrayBuffer }>(`SELECT data FROM blob_chunks WHERE blob_id = ? AND generation = ? AND chunk_index = ?`, blobID, meta.generation, nextChunk++).toArray()[0];
        if (!row) return controller.error(new Error("Missing blob chunk"));
        controller.enqueue(row.data instanceof Uint8Array ? row.data : new Uint8Array(row.data));
      },
    }), meta.total_bytes);
  }

  private getSql(): SqlStorage | null {
    const sql = (this.state?.storage as { sql?: SqlStorage } | undefined)?.sql;
    if (!sql) return null;
    if (!this.sqlInitialized) {
      sql.exec(`
        CREATE TABLE IF NOT EXISTS rate_limits (bucket TEXT PRIMARY KEY, window_start INTEGER NOT NULL, count INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS recent_envelopes (seq INTEGER PRIMARY KEY AUTOINCREMENT, received_at INTEGER NOT NULL, sender_device_id TEXT NOT NULL, is_binary INTEGER NOT NULL, payload BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS blob_meta (blob_id TEXT PRIMARY KEY, generation TEXT NOT NULL DEFAULT 'legacy', total_bytes INTEGER NOT NULL, chunk_count INTEGER NOT NULL, storage_kind TEXT NOT NULL DEFAULT 'sqlite', r2_key TEXT, created_at INTEGER NOT NULL DEFAULT 0, expires_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS pending_r2_deletes (r2_key TEXT PRIMARY KEY, created_at INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS idx_recent_received ON recent_envelopes (received_at);
        CREATE INDEX IF NOT EXISTS idx_blob_meta_exp ON blob_meta (expires_at);
      `);
      const chunkCols = sql.exec<{ name: string }>(`PRAGMA table_info(blob_chunks)`).toArray();
      if (chunkCols.length > 0 && !chunkCols.some((c) => c.name === "generation")) {
        sql.exec(`DROP TABLE blob_chunks`);
        sql.exec(`DELETE FROM blob_meta WHERE storage_kind = 'sqlite'`);
      }
      sql.exec(`
        CREATE TABLE IF NOT EXISTS blob_chunks (blob_id TEXT NOT NULL, generation TEXT NOT NULL, chunk_index INTEGER NOT NULL, created_at INTEGER NOT NULL DEFAULT 0, data BLOB NOT NULL, PRIMARY KEY (blob_id, generation, chunk_index));
        CREATE INDEX IF NOT EXISTS idx_blob_chunks_created ON blob_chunks (created_at);
      `);
      const metaCols = new Set(sql.exec<{ name: string }>(`PRAGMA table_info(blob_meta)`).toArray().map((c) => c.name));
      for (const [col, def] of [["generation", "TEXT NOT NULL DEFAULT 'legacy'"], ["storage_kind", "TEXT NOT NULL DEFAULT 'sqlite'"], ["r2_key", "TEXT"], ["created_at", "INTEGER NOT NULL DEFAULT 0"]] as const) {
        if (!metaCols.has(col)) sql.exec(`ALTER TABLE blob_meta ADD COLUMN ${col} ${def}`);
      }
      this.sqlInitialized = true;
    }
    return sql;
  }

  private async deleteBlobGen(sql: SqlStorage, blobID: string, gen: string, kind: string, r2Key: string | null, deleteMeta: boolean): Promise<void> {
    if (kind === "r2" && r2Key) await this.deleteR2KeyOrQueue(r2Key);
    sql.exec(`DELETE FROM blob_chunks WHERE blob_id = ? AND generation = ?`, blobID, gen);
    if (deleteMeta) sql.exec(`DELETE FROM blob_meta WHERE blob_id = ? AND generation = ?`, blobID, gen);
  }

  private async commitBlobMeta(
    blobID: string, generation: string, totalBytes: number, chunkCount: number,
    storageKind: "sqlite" | "r2", r2Key: string | null, createdAt: number, expiresAt: number,
  ): Promise<void> {
    const sql = this.getSql();
    if (!sql) return;
    const prevRows = sql.exec<Pick<BlobMetaRow, "generation" | "storage_kind" | "r2_key">>(`SELECT generation, storage_kind, r2_key FROM blob_meta WHERE blob_id = ?`, blobID).toArray();
    sql.exec(`INSERT OR REPLACE INTO blob_meta (blob_id, generation, total_bytes, chunk_count, storage_kind, r2_key, created_at, expires_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      blobID, generation, totalBytes, chunkCount, storageKind, r2Key, createdAt, expiresAt);
    for (const p of prevRows) if (p.generation !== generation) await this.deleteBlobGen(sql, blobID, p.generation, p.storage_kind, p.r2_key, false);
  }

  private async deleteR2KeyOrQueue(r2Key: string): Promise<void> {
    if (!this.env?.CLIP_BLOBS) return;
    try { await this.env.CLIP_BLOBS.delete(r2Key); }
    catch {
      const failedAt = Date.now();
      await this.scheduleAlarmAt(failedAt + CLEANUP_RETRY_MS);
      this.getSql()?.exec(`INSERT OR IGNORE INTO pending_r2_deletes (r2_key, created_at) VALUES (?, ?)`, r2Key, failedAt);
    }
  }

  private async drainPendingR2Deletes(now: number): Promise<void> {
    const sql = this.env?.CLIP_BLOBS ? this.getSql() : null;
    if (!sql) return;
    for (const { r2_key } of sql.exec<{ r2_key: string }>(`SELECT r2_key FROM pending_r2_deletes WHERE created_at <= ? ORDER BY created_at LIMIT 20`, now - CLEANUP_RETRY_MS).toArray()) {
      try { await this.env!.CLIP_BLOBS!.delete(r2_key); sql.exec(`DELETE FROM pending_r2_deletes WHERE r2_key = ?`, r2_key); }
      catch { sql.exec(`UPDATE pending_r2_deletes SET created_at = ? WHERE r2_key = ?`, Date.now(), r2_key); }
    }
  }

  private pruneOrphanStagingChunks(now: number): void {
    const sql = this.getSql();
    if (!sql) return;
    const active = [...this.activeSqliteUploads];
    const excl = active.length ? `AND generation NOT IN (${active.map(() => "?").join(", ")})` : "";
    sql.exec(`DELETE FROM blob_chunks WHERE created_at <= ? ${excl} AND NOT EXISTS (SELECT 1 FROM blob_meta WHERE blob_meta.blob_id = blob_chunks.blob_id AND blob_meta.generation = blob_chunks.generation)`,
      now - ORPHAN_STAGING_TTL_MS, ...active);
  }

  private saveRecentEnvelope(item: CachedEnvelope, now: number): void {
    this.pruneRecentEnvelopes(now);
    const sql = this.getSql();
    if (!sql) {
      this.recentMemory.push(item);
      if (this.recentMemory.length > MAX_RECENT_ENVELOPES) this.recentMemory.splice(0, this.recentMemory.length - MAX_RECENT_ENVELOPES);
      return;
    }
    const isBinary = typeof item.payload === "string" ? 0 : 1;
    sql.exec(`INSERT INTO recent_envelopes (received_at, sender_device_id, is_binary, payload) VALUES (?, ?, ?, ?)`,
      item.receivedAt, item.senderDeviceID, isBinary, typeof item.payload === "string" ? enc.encode(item.payload) : new Uint8Array(item.payload));
    sql.exec(`DELETE FROM recent_envelopes WHERE seq NOT IN (SELECT seq FROM recent_envelopes ORDER BY seq DESC LIMIT ?)`, MAX_RECENT_ENVELOPES);
  }

  private handleRecent(deviceID: string, options?: RecentQueryOptions): Response {
    const frames = this.loadRecentFrames(deviceID, options);
    return new Response(new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(RECENT_PREFIX);
        let first = true;
        for (const { payload } of frames) {
          let encoded: string;
          try {
            const parsed: unknown = JSON.parse(typeof payload === "string" ? payload : strictDec.decode(payload));
            if (parsed === null) continue;
            encoded = JSON.stringify(parsed);
          } catch { continue; }
          if (!first) controller.enqueue(RECENT_COMMA);
          controller.enqueue(enc.encode(encoded));
          first = false;
        }
        controller.enqueue(RECENT_SUFFIX);
        controller.close();
      },
    }), { headers: { "Content-Type": "application/json", "Cache-Control": "no-store" } });
  }

  private *loadRecentFrames(deviceID: string, options?: RecentQueryOptions): Generator<{ is_binary: number; payload: ArrayBuffer | string }> {
    this.pruneRecentEnvelopes(Date.now());
    const { since, limit } = options ?? {}, sql = this.getSql();
    if (!sql) {
      let rows = this.recentMemory.filter((e) => e.senderDeviceID !== deviceID && (since === undefined || e.receivedAt > since));
      if (limit !== undefined && rows.length > limit) rows = rows.slice(rows.length - limit);
      for (const e of rows) yield { is_binary: typeof e.payload === "string" ? 0 : 1, payload: e.payload };
      return;
    }
    const where = since === undefined ? "sender_device_id <> ?" : "sender_device_id <> ? AND received_at > ?";
    const args: Array<string | number> = since === undefined ? [deviceID] : [deviceID, since];
    const query = limit === undefined
      ? `SELECT is_binary, payload FROM recent_envelopes WHERE ${where} ORDER BY seq ASC`
      : `SELECT is_binary, payload FROM (SELECT seq, is_binary, payload FROM recent_envelopes WHERE ${where} ORDER BY seq DESC LIMIT ?) ORDER BY seq ASC`;
    if (limit !== undefined) args.push(limit);
    yield* sql.exec<{ is_binary: number; payload: ArrayBuffer }>(query, ...args);
  }

  private pruneRecentEnvelopes(now: number): void {
    const cutoff = now - ENVELOPE_TTL_MS, sql = this.getSql();
    if (!sql) this.recentMemory = this.recentMemory.filter((i) => i.receivedAt > cutoff);
    else sql.exec(`DELETE FROM recent_envelopes WHERE received_at <= ?`, cutoff);
  }

  private async pruneExpiredBlobs(now: number): Promise<void> {
    const sql = this.getSql();
    if (!sql) { for (const [id, r] of this.memoryBlobs) if (r.expiresAt <= now) this.memoryBlobs.delete(id); return; }
    for (const r of sql.exec<Pick<BlobMetaRow, "blob_id" | "generation" | "storage_kind" | "r2_key">>(`SELECT blob_id, generation, storage_kind, r2_key FROM blob_meta WHERE expires_at <= ?`, now).toArray()) {
      await this.deleteBlobGen(sql, r.blob_id, r.generation, r.storage_kind, r.r2_key, true);
    }
  }

  private async enforceRoomBlobQuota(now: number): Promise<void> {
    const sql = this.getSql();
    const items = sql
      ? sql.exec<Pick<BlobMetaRow, "blob_id" | "generation" | "total_bytes" | "storage_kind" | "r2_key">>(`SELECT blob_id, generation, total_bytes, storage_kind, r2_key FROM blob_meta WHERE expires_at > ? ORDER BY created_at ASC`, now)
          .toArray().map((r) => ({ size: r.total_bytes, drop: () => this.deleteBlobGen(sql, r.blob_id, r.generation, r.storage_kind, r.r2_key, true) }))
      : [...this.memoryBlobs.entries()].sort((a, b) => a[1].createdAt - b[1].createdAt)
          .map(([id, r]) => ({ size: r.data.byteLength, drop: async () => { this.memoryBlobs.delete(id); } }));
    const quota = sql && this.env?.CLIP_BLOBS ? MAX_R2_BLOB_BYTES * 2 : MAX_ROOM_BLOB_BYTES;
    let totalBytes = items.reduce((s, x) => s + x.size, 0), count = items.length;
    for (const item of items) {
      if (count <= MAX_ROOM_BLOBS && totalBytes <= quota) break;
      await item.drop();
      totalBytes -= item.size; count -= 1;
    }
  }

  private scheduleAlarmAt(deadline: number): Promise<void> {
    const storage = this.state?.storage;
    if (typeof storage?.setAlarm !== "function") return Promise.resolve();
    const update = this.alarmUpdate.then(async () => {
      const current = await storage.getAlarm();
      if (current === null || deadline < current) await storage.setAlarm(deadline);
    });
    this.alarmUpdate = update.catch(() => {});
    return update;
  }

  private async scheduleNextAlarm(): Promise<void> {
    if (typeof this.state?.storage?.setAlarm !== "function") return;
    const now = Date.now(), sql = this.getSql();
    let nextExpiry = Infinity;
    if (sql) {
      const mins = sql.exec<{ min_ts: number | null; min_exp: number | null; min_r2: number | null }>(
        `SELECT (SELECT MIN(received_at) FROM recent_envelopes) AS min_ts, (SELECT MIN(expires_at) FROM blob_meta) AS min_exp, (SELECT MIN(created_at) FROM pending_r2_deletes) AS min_r2`,
      ).one();
      if (mins.min_ts !== null) nextExpiry = Math.min(nextExpiry, mins.min_ts + ENVELOPE_TTL_MS);
      if (mins.min_exp !== null) nextExpiry = Math.min(nextExpiry, mins.min_exp);
      if (this.env?.CLIP_BLOBS && mins.min_r2 !== null) nextExpiry = Math.min(nextExpiry, mins.min_r2 + CLEANUP_RETRY_MS);
      for (const s of sql.exec<{ generation: string; oldest: number }>(
        `SELECT generation, MIN(created_at) AS oldest FROM blob_chunks WHERE NOT EXISTS (SELECT 1 FROM blob_meta WHERE blob_meta.blob_id = blob_chunks.blob_id AND blob_meta.generation = blob_chunks.generation) GROUP BY generation`,
      )) {
        const exp = s.oldest + ORPHAN_STAGING_TTL_MS;
        nextExpiry = Math.min(nextExpiry, exp <= now && this.activeSqliteUploads.has(s.generation) ? now + CLEANUP_RETRY_MS : exp);
      }
    } else {
      for (const e of this.recentMemory) nextExpiry = Math.min(nextExpiry, e.receivedAt + ENVELOPE_TTL_MS);
      for (const r of this.memoryBlobs.values()) nextExpiry = Math.min(nextExpiry, r.expiresAt);
    }
    if (Number.isFinite(nextExpiry)) await this.scheduleAlarmAt(nextExpiry);
  }
}
