/// <reference types="@cloudflare/workers-types" />

export interface Env {
  CLIP_ROOM: DurableObjectNamespace;
}

interface CachedEnvelope {
  receivedAt: number;
  senderDeviceID: string;
  payload: ArrayBuffer | string;
}

export const MAX_RECENT_ENVELOPES = 20;
export const ENVELOPE_TTL_MS = 10 * 60 * 1000; // 10 minutes in-memory hot cache only (ciphertext only)
export const MAX_PAYLOAD_BYTES = 5 * 1024 * 1024; // 5 MiB max per WebSocket frame

const MAX_CONTROL_FRAME_BYTES = 1024;
const WS_CLOSE_MESSAGE_TOO_BIG = 1009;
const ROOM_ID_PATTERN = /^[a-f0-9]{16,64}$/i;
const DEVICE_ID_PATTERN = /^[a-zA-Z0-9._:-]{1,128}$/;

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

export function exceedsPayloadLimit(
  data: string | ArrayBuffer,
  maxBytes: number = MAX_PAYLOAD_BYTES,
): boolean {
  if (data instanceof ArrayBuffer) {
    return data.byteLength > maxBytes;
  }
  // Every UTF-16 code unit encodes to at least 1 and at most 3 UTF-8 bytes
  // (surrogate pairs encode 2 code units to 4 bytes), so fast-path both bounds
  // without allocating a huge Uint8Array for oversized strings.
  if (data.length > maxBytes) {
    return true;
  }
  if (data.length * 3 <= maxBytes) {
    return false;
  }
  return textEncoder.encode(data).byteLength > maxBytes;
}

function isPingMessage(data: string | ArrayBuffer): boolean {
  if (exceedsPayloadLimit(data, MAX_CONTROL_FRAME_BYTES)) {
    return false;
  }
  const text = typeof data === "string" ? data : textDecoder.decode(data);
  const trimmed = text.trim();
  if (!trimmed.startsWith("{") || !trimmed.endsWith("}")) {
    return false;
  }
  try {
    const parsed: unknown = JSON.parse(trimmed);
    return (
      typeof parsed === "object" &&
      parsed !== null &&
      !Array.isArray(parsed) &&
      (parsed as Record<string, unknown>).type === "ping"
    );
  } catch {
    return false;
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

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
      const room = url.searchParams.get("room")?.trim();
      const device = url.searchParams.get("device")?.trim();
      if (!room || !ROOM_ID_PATTERN.test(room) || !device || !DEVICE_ID_PATTERN.test(device)) {
        return new Response("Missing or invalid room/device parameter", { status: 400 });
      }
      const id = env.CLIP_ROOM.idFromName(room.toLowerCase());
      const stub = env.CLIP_ROOM.get(id);
      return stub.fetch(request);
    }

    return new Response("Not Found", { status: 404 });
  },
};

/**
 * Durable Object acting as a zero-knowledge encrypted clipboard room.
 * Only opaque E2EE SyncEnvelope frames pass through; no keys or plaintext ever touch the server.
 */
export class ClipRoom implements DurableObject {
  private readonly sockets = new Map<WebSocket, string>();
  private recent: CachedEnvelope[] = [];

  constructor(private readonly state: DurableObjectState) {}

  async fetch(request: Request): Promise<Response> {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return new Response("Expected WebSocket upgrade", { status: 426 });
    }

    const url = new URL(request.url);
    const deviceID = url.searchParams.get("device")?.trim();
    if (!deviceID || !DEVICE_ID_PATTERN.test(deviceID)) {
      return new Response("Missing or invalid device parameter", { status: 400 });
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

      // Reject oversized payloads (> 5 MiB) cleanly so DO memory cannot be exhausted.
      if (exceedsPayloadLimit(data, MAX_PAYLOAD_BYTES)) {
        try {
          server.send(
            JSON.stringify({
              type: "error",
              code: "payload_too_large",
              message: `Payload exceeds maximum allowed size of ${MAX_PAYLOAD_BYTES} bytes`,
              maxBytes: MAX_PAYLOAD_BYTES,
            }),
          );
        } catch {
          // Ignore send failure if peer is already disconnected.
        }
        this.sockets.delete(server);
        try {
          server.close(WS_CLOSE_MESSAGE_TOO_BIG, "Payload too large");
        } catch {
          // Ignore close failure if socket is already closed.
        }
        return;
      }

      // Handle JSON keepalive ping without caching or broadcasting.
      if (isPingMessage(data)) {
        try {
          server.send(JSON.stringify({ type: "pong" }));
        } catch {
          this.sockets.delete(server);
        }
        return;
      }

      const now = Date.now();
      this.pruneRecent(now);
      this.recent.push({ receivedAt: now, senderDeviceID: deviceID, payload: data });
      if (this.recent.length > MAX_RECENT_ENVELOPES) {
        this.recent.splice(0, this.recent.length - MAX_RECENT_ENVELOPES);
      }

      for (const [peer, peerDeviceID] of this.sockets.entries()) {
        if (peer === server || peerDeviceID === deviceID) continue;
        try {
          peer.send(data);
        } catch {
          this.sockets.delete(peer);
        }
      }
    });

    const cleanup = () => {
      this.sockets.delete(server);
    };
    server.addEventListener("close", cleanup);
    server.addEventListener("error", cleanup);

    return new Response(null, { status: 101, webSocket: client });
  }

  private pruneRecent(now: number = Date.now()): void {
    const cutoff = now - ENVELOPE_TTL_MS;
    this.recent = this.recent.filter((item) => item.receivedAt > cutoff);
  }
}
