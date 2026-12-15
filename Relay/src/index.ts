/// <reference types="@cloudflare/workers-types" />

export interface Env {
  CLIP_ROOM: DurableObjectNamespace;
}

interface CachedEnvelope {
  receivedAt: number;
  payload: ArrayBuffer | string;
}

const MAX_RECENT_ENVELOPES = 20;
const ENVELOPE_TTL_MS = 10 * 60 * 1000; // 10 minutes in-memory hot cache only (ciphertext only)

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return Response.json({ ok: true, service: "clipnest-relay" });
    }

    if (url.pathname === "/ws") {
      const room = url.searchParams.get("room")?.trim();
      const device = url.searchParams.get("device")?.trim();
      if (!room || !/^[a-f0-9]{16,64}$/i.test(room) || !device) {
        return new Response("Missing or invalid room/device parameter", { status: 400 });
      }
      const id = env.CLIP_ROOM.idFromName(room);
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
    if (request.headers.get("Upgrade") !== "websocket") {
      return new Response("Expected WebSocket upgrade", { status: 426 });
    }

    const url = new URL(request.url);
    const deviceID = url.searchParams.get("device") ?? "unknown";

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);

    server.accept();
    this.sockets.set(server, deviceID);

    // Replay recent hot-cached ciphertext frames to newly connected devices (e.g., iOS wake-up).
    this.pruneRecent();
    for (const item of this.recent) {
      server.send(item.payload);
    }

    server.addEventListener("message", (event) => {
      const data = event.data;
      if (typeof data !== "string" && !(data instanceof ArrayBuffer)) {
        return;
      }

      this.pruneRecent();
      this.recent.push({ receivedAt: Date.now(), payload: data });
      if (this.recent.length > MAX_RECENT_ENVELOPES) {
        this.recent.shift();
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

  private pruneRecent(): void {
    const cutoff = Date.now() - ENVELOPE_TTL_MS;
    this.recent = this.recent.filter((item) => item.receivedAt >= cutoff);
  }
}
