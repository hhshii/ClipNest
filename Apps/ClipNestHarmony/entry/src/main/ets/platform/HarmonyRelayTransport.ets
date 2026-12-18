import { http, webSocket } from '@kit.NetworkKit';
import {
  makeBlobURL,
  makePublishURL,
  makeRecentURL,
  makeWebSocketURL,
  parseIncomingRelayFrame,
  reconnectDelayMs,
  RELAY_PING_FRAME_TEXT,
  RELAY_ROOM_AUTH_HEADER,
} from '../core/RelayEndpoint';
import {
  deserializeSyncEnvelopeJSON,
  serializeSyncEnvelopeJSON,
  SyncEnvelope,
} from '../core/SyncEnvelope';
import {
  RelayBlobTransport,
  RelayFetchOptions,
  SyncChannelKind,
  SyncTransport,
} from '../core/SyncCoordinator';

interface RecentEnvelopesResponse {
  ok?: boolean;
  envelopes?: object[];
}

/**
 * HarmonyOS NEXT WebSocket Relay transport backed by `@kit.NetworkKit` (`webSocket`).
 * Connects to `/ws?room=...&device=...` with `X-ClipNest-Room-Auth`, runs 25s ping/pong
 * keepalive, and auto-reconnects with exponential backoff (1s -> 30s).
 */
export class HarmonyRelayTransport implements SyncTransport {
  readonly channel: SyncChannelKind = 'relay';

  private readonly baseURL: string;
  private readonly roomID: string;
  private readonly deviceID: string;
  private readonly roomAuthToken: string;
  private readonly pingIntervalMs: number;

  private ws?: webSocket.WebSocket;
  private running: boolean = false;
  private connected: boolean = false;
  private reconnectAttempt: number = 0;
  private unansweredPings: number = 0;
  private pingTimerId: number = -1;
  private reconnectTimerId: number = -1;
  private lastEnvelopeSeenMs?: number;

  private onEnvelope?: (envelope: SyncEnvelope) => void;
  private onAvailabilityChange?: (connected: boolean) => void;

  constructor(
    baseURL: string,
    roomID: string,
    deviceID: string,
    roomAuthToken: string,
    pingIntervalMs: number = 25_000
  ) {
    this.baseURL = baseURL;
    this.roomID = roomID;
    this.deviceID = deviceID;
    this.roomAuthToken = roomAuthToken;
    this.pingIntervalMs = pingIntervalMs;
  }

  setOnEnvelope(handler?: (envelope: SyncEnvelope) => void): void {
    this.onEnvelope = handler;
  }

  setOnAvailabilityChange(handler?: (connected: boolean) => void): void {
    this.onAvailabilityChange = handler;
  }

  async isAvailable(): Promise<boolean> {
    return this.connected && this.ws !== undefined;
  }

  async start(): Promise<void> {
    if (this.running) {
      return;
    }
    this.running = true;
    this.reconnectAttempt = 0;
    await this.openSocket();
  }

  async stop(): Promise<void> {
    this.running = false;
    this.clearTimers();
    this.setConnected(false);
    const active = this.ws;
    this.ws = undefined;
    if (active) {
      try {
        await active.close({ code: 1001, reason: 'stopped' });
      } catch {
        // Ignore close error
      }
    }
  }

  async send(envelope: SyncEnvelope): Promise<void> {
    if (!this.connected || !this.ws) {
      throw new Error('Relay WebSocket is not connected');
    }
    const json = serializeSyncEnvelopeJSON(envelope);
    try {
      await this.ws.send(json);
      this.reconnectAttempt = 0;
    } catch (err) {
      this.handleDisconnect();
      throw err instanceof Error ? err : new Error('Relay send failed');
    }
  }

  private async openSocket(): Promise<void> {
    if (!this.running) {
      return;
    }
    const wsURL = makeWebSocketURL(
      this.baseURL,
      this.roomID,
      this.deviceID,
      this.lastEnvelopeSeenMs,
      5
    );
    const socket = webSocket.createWebSocket();
    this.ws = socket;

    socket.on('open', () => {
      if (this.ws !== socket || !this.running) {
        return;
      }
      this.reconnectAttempt = 0;
      this.unansweredPings = 0;
      this.setConnected(true);
      this.startPingLoop();
    });

    socket.on('message', (_err, value: string | ArrayBuffer) => {
      if (this.ws !== socket || !this.running) {
        return;
      }
      this.unansweredPings = 0;
      const frame =
        typeof value === 'string'
          ? parseIncomingRelayFrame(value)
          : parseIncomingRelayFrame(new Uint8Array(value));
      if (frame.kind === 'pong') {
        this.reconnectAttempt = 0;
      } else if (frame.kind === 'envelope' && frame.envelope && this.onEnvelope) {
        this.reconnectAttempt = 0;
        const sentMs = Math.min(frame.envelope.sentAt.getTime(), Date.now());
        if (this.lastEnvelopeSeenMs === undefined || sentMs > this.lastEnvelopeSeenMs) {
          this.lastEnvelopeSeenMs = sentMs;
        }
        this.onEnvelope(frame.envelope);
      }
    });

    socket.on('close', () => {
      if (this.ws === socket) {
        this.handleDisconnect();
      }
    });

    socket.on('error', () => {
      if (this.ws === socket) {
        this.handleDisconnect();
      }
    });

    const headers: Record<string, string> = {};
    if (this.roomAuthToken.trim().length > 0) {
      headers[RELAY_ROOM_AUTH_HEADER] = this.roomAuthToken.trim();
    }

    try {
      await socket.connect(wsURL, { header: headers });
    } catch {
      this.handleDisconnect();
    }
  }

  private startPingLoop(): void {
    if (this.pingTimerId >= 0) {
      clearInterval(this.pingTimerId);
    }
    this.pingTimerId = setInterval(() => {
      if (!this.running || !this.connected || !this.ws) {
        return;
      }
      if (this.unansweredPings >= 2) {
        this.handleDisconnect();
        return;
      }
      this.unansweredPings += 1;
      this.ws.send(RELAY_PING_FRAME_TEXT).catch(() => {
        this.handleDisconnect();
      });
    }, this.pingIntervalMs);
  }

  private handleDisconnect(): void {
    this.clearTimers();
    const active = this.ws;
    this.ws = undefined;
    this.setConnected(false);
    if (active) {
      active.close({ code: 1006, reason: 'reconnect' }).catch(() => {});
    }
    if (!this.running) {
      return;
    }
    const delay = reconnectDelayMs(this.reconnectAttempt, 1000, 30_000);
    this.reconnectAttempt += 1;
    this.reconnectTimerId = setTimeout(() => {
      this.reconnectTimerId = -1;
      void this.openSocket();
    }, delay);
  }

  private clearTimers(): void {
    if (this.pingTimerId >= 0) {
      clearInterval(this.pingTimerId);
      this.pingTimerId = -1;
    }
    if (this.reconnectTimerId >= 0) {
      clearTimeout(this.reconnectTimerId);
      this.reconnectTimerId = -1;
    }
  }

  private setConnected(value: boolean): void {
    if (this.connected !== value) {
      this.connected = value;
      if (this.onAvailabilityChange) {
        this.onAvailabilityChange(value);
      }
    }
  }
}

/**
 * HarmonyOS NEXT HTTP client for Relay endpoints:
 * - `PUT /blob/:room/:blobID` (upload encrypted media > 384 KiB)
 * - `GET /blob/:room/:blobID` (download encrypted media)
 * - `POST /publish` (fallback / share-extension publish)
 * - `GET /recent` (hot-cache envelope pull)
 */
export class HarmonyRelayBlobClient implements RelayBlobTransport {
  private readonly baseURL: string;

  constructor(baseURL: string) {
    this.baseURL = baseURL;
  }

  async uploadEncryptedBlob(
    ciphertext: Uint8Array,
    roomID: string,
    blobID: string,
    roomAuthToken: string
  ): Promise<void> {
    const url = makeBlobURL(this.baseURL, roomID, blobID);
    const client = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'Content-Type': 'application/octet-stream',
      };
      if (roomAuthToken.trim().length > 0) {
        headers[RELAY_ROOM_AUTH_HEADER] = roomAuthToken.trim();
      }
      const res = await client.request(url, {
        method: http.RequestMethod.PUT,
        header: headers,
        extraData: ciphertext.buffer.slice(
          ciphertext.byteOffset,
          ciphertext.byteOffset + ciphertext.byteLength
        ),
        connectTimeout: 30_000,
        readTimeout: 120_000,
      });
      if (res.responseCode < 200 || res.responseCode >= 300) {
        if (res.responseCode === 413) {
          throw new Error('媒体超过公网中继单文件上限，同 Wi-Fi 下可走局域网直传');
        }
        if (res.responseCode === 429) {
          throw new Error('同步过于频繁，请稍后再试');
        }
        throw new Error(`HTTP ${res.responseCode}`);
      }
    } finally {
      client.destroy();
    }
  }

  async downloadEncryptedBlob(
    roomID: string,
    blobID: string,
    roomAuthToken: string
  ): Promise<Uint8Array> {
    const url = makeBlobURL(this.baseURL, roomID, blobID);
    const client = http.createHttp();
    try {
      const headers: Record<string, string> = {};
      if (roomAuthToken.trim().length > 0) {
        headers[RELAY_ROOM_AUTH_HEADER] = roomAuthToken.trim();
      }
      const res = await client.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        connectTimeout: 30_000,
        readTimeout: 120_000,
      });
      if (res.responseCode < 200 || res.responseCode >= 300) {
        throw new Error(`HTTP ${res.responseCode}`);
      }
      return new Uint8Array(res.result as ArrayBuffer);
    } finally {
      client.destroy();
    }
  }

  async publishEnvelope(envelope: SyncEnvelope, roomAuthToken: string): Promise<void> {
    const url = makePublishURL(this.baseURL, envelope.roomID, envelope.senderDeviceID);
    const client = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'Content-Type': 'application/json',
      };
      if (roomAuthToken.trim().length > 0) {
        headers[RELAY_ROOM_AUTH_HEADER] = roomAuthToken.trim();
      }
      const res = await client.request(url, {
        method: http.RequestMethod.POST,
        header: headers,
        extraData: serializeSyncEnvelopeJSON(envelope),
        connectTimeout: 15_000,
        readTimeout: 30_000,
      });
      if (res.responseCode < 200 || res.responseCode >= 300) {
        throw new Error(`HTTP ${res.responseCode}`);
      }
    } finally {
      client.destroy();
    }
  }

  async fetchRecentEnvelopes(
    roomID: string,
    deviceID: string,
    roomAuthToken: string,
    options?: RelayFetchOptions
  ): Promise<SyncEnvelope[]> {
    const url = makeRecentURL(
      this.baseURL,
      roomID,
      deviceID,
      options?.since,
      options?.limit
    );
    const client = http.createHttp();
    try {
      const headers: Record<string, string> = {};
      if (roomAuthToken.trim().length > 0) {
        headers[RELAY_ROOM_AUTH_HEADER] = roomAuthToken.trim();
      }
      const res = await client.request(url, {
        method: http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 10_000,
        readTimeout: 15_000,
      });
      if (res.responseCode < 200 || res.responseCode >= 300) {
        throw new Error(`HTTP ${res.responseCode}`);
      }
      const parsed = JSON.parse(res.result as string) as RecentEnvelopesResponse;
      if (!parsed.envelopes || !Array.isArray(parsed.envelopes)) {
        return [];
      }
      const result: SyncEnvelope[] = [];
      for (let i = 0; i < parsed.envelopes.length; i++) {
        try {
          result.push(deserializeSyncEnvelopeJSON(JSON.stringify(parsed.envelopes[i])));
        } catch {
          // Skip malformed item
        }
      }
      return result;
    } finally {
      client.destroy();
    }
  }
}
