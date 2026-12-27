import { http, webSocket } from '@kit.NetworkKit';
import { toArrayBuffer } from '../core/Encoding';
import {
  makeBlobURL, makePublishURL, makeRecentURL, makeWebSocketURL, parseIncomingRelayFrame,
  reconnectDelayMs, RELAY_PING_FRAME_TEXT, RELAY_ROOM_AUTH_HEADER,
} from '../core/RelayEndpoint';
import { RelayBlobTransport, RelayFetchOptions, SyncChannelKind, SyncTransport } from '../core/SyncCoordinator';
import { parseRawSyncEnvelope, RawSyncEnvelopeJSON, serializeSyncEnvelopeJSON, SyncEnvelope } from '../core/SyncEnvelope';

interface RecentEnvelopesResponse { ok?: boolean; envelopes?: RawSyncEnvelopeJSON[]; }

/** HarmonyOS NEXT WebSocket Relay transport with 25s keepalive and exponential reconnect backoff. */
export class HarmonyRelayTransport implements SyncTransport {
  readonly channel: SyncChannelKind = 'relay';
  private readonly baseURL: string;
  private readonly roomID: string;
  private readonly deviceID: string;
  private readonly roomAuthToken: string;
  private readonly pingIntervalMs: number;
  private ws?: webSocket.WebSocket;
  private running = false;
  private connected = false;
  private reconnectAttempt = 0;
  private unansweredPings = 0;
  private pingTimerId = -1;
  private reconnectTimerId = -1;
  private lastEnvelopeSeenMs?: number;
  private onEnvelope?: (envelope: SyncEnvelope) => void;
  private onAvailabilityChange?: (connected: boolean) => void;

  constructor(baseURL: string, roomID: string, deviceID: string, roomAuthToken: string, pingIntervalMs = 25_000) {
    this.baseURL = baseURL; this.roomID = roomID; this.deviceID = deviceID;
    this.roomAuthToken = roomAuthToken; this.pingIntervalMs = pingIntervalMs;
  }

  setOnEnvelope(handler?: (envelope: SyncEnvelope) => void): void { this.onEnvelope = handler; }
  setOnAvailabilityChange(handler?: (connected: boolean) => void): void { this.onAvailabilityChange = handler; }
  async isAvailable(): Promise<boolean> { return this.connected && this.ws !== undefined; }

  async start(): Promise<void> {
    if (this.running) return;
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
    try { await active?.close({ code: 1001, reason: 'stopped' }); } catch { /* ignore */ }
  }

  async send(envelope: SyncEnvelope): Promise<void> {
    if (!this.connected || !this.ws) throw new Error('Relay WebSocket is not connected');
    try { await this.ws.send(serializeSyncEnvelopeJSON(envelope)); this.reconnectAttempt = 0; }
    catch (err) { this.handleDisconnect(); throw err instanceof Error ? err : new Error('Relay send failed'); }
  }

  private async openSocket(): Promise<void> {
    if (!this.running) return;
    const wsURL = makeWebSocketURL(this.baseURL, this.roomID, this.deviceID, this.lastEnvelopeSeenMs, 5);
    const socket = webSocket.createWebSocket();
    this.ws = socket;
    const onDrop = (): void => { if (this.ws === socket) this.handleDisconnect(); };

    socket.on('open', () => {
      if (this.ws !== socket || !this.running) return;
      this.reconnectAttempt = 0; this.unansweredPings = 0; this.setConnected(true); this.startPingLoop();
    });
    socket.on('message', (_err, value: string | ArrayBuffer) => {
      if (this.ws !== socket || !this.running) return;
      this.unansweredPings = 0;
      const frame = parseIncomingRelayFrame(typeof value === 'string' ? value : new Uint8Array(value));
      if (frame.kind === 'pong') this.reconnectAttempt = 0;
      else if (frame.kind === 'envelope' && frame.envelope && this.onEnvelope) {
        this.reconnectAttempt = 0;
        const sentMs = Math.min(frame.envelope.sentAt.getTime(), Date.now());
        if (this.lastEnvelopeSeenMs === undefined || sentMs > this.lastEnvelopeSeenMs) this.lastEnvelopeSeenMs = sentMs;
        this.onEnvelope(frame.envelope);
      }
    });
    socket.on('close', onDrop);
    socket.on('error', onDrop);
    try { await socket.connect(wsURL, { header: buildAuthHeaders(this.roomAuthToken) }); } catch { onDrop(); }
  }

  private startPingLoop(): void {
    if (this.pingTimerId >= 0) clearInterval(this.pingTimerId);
    this.pingTimerId = setInterval(() => {
      if (!this.running || !this.connected || !this.ws) return;
      if (this.unansweredPings >= 2) { this.handleDisconnect(); return; }
      this.unansweredPings += 1;
      this.ws.send(RELAY_PING_FRAME_TEXT).catch(() => this.handleDisconnect());
    }, this.pingIntervalMs);
  }

  private handleDisconnect(): void {
    this.clearTimers();
    const active = this.ws;
    this.ws = undefined;
    this.setConnected(false);
    active?.close({ code: 1006, reason: 'reconnect' }).catch(() => {});
    if (!this.running) return;
    const delay = reconnectDelayMs(this.reconnectAttempt++, 1000, 30_000);
    this.reconnectTimerId = setTimeout(() => { this.reconnectTimerId = -1; void this.openSocket(); }, delay);
  }

  private clearTimers(): void {
    if (this.pingTimerId >= 0) { clearInterval(this.pingTimerId); this.pingTimerId = -1; }
    if (this.reconnectTimerId >= 0) { clearTimeout(this.reconnectTimerId); this.reconnectTimerId = -1; }
  }

  private setConnected(value: boolean): void {
    if (this.connected !== value) {
      this.connected = value;
      if (this.onAvailabilityChange) this.onAvailabilityChange(value);
    }
  }
}

/** HarmonyOS NEXT HTTP client for Relay `/blob`, `/publish`, and `/recent` endpoints. */
export class HarmonyRelayBlobClient implements RelayBlobTransport {
  private readonly baseURL: string;
  constructor(baseURL: string) { this.baseURL = baseURL; }

  async uploadEncryptedBlob(ciphertext: Uint8Array, roomID: string, blobID: string, token: string): Promise<void> {
    await this.req(http.RequestMethod.PUT, makeBlobURL(this.baseURL, roomID, blobID), token,
      'application/octet-stream', toArrayBuffer(ciphertext), undefined, 30_000, 120_000, true);
  }

  async downloadEncryptedBlob(roomID: string, blobID: string, token: string): Promise<Uint8Array> {
    const res = await this.req(http.RequestMethod.GET, makeBlobURL(this.baseURL, roomID, blobID), token,
      undefined, undefined, http.HttpDataType.ARRAY_BUFFER, 30_000, 120_000);
    return new Uint8Array(res.result as ArrayBuffer);
  }

  async publishEnvelope(envelope: SyncEnvelope, token: string): Promise<void> {
    await this.req(http.RequestMethod.POST, makePublishURL(this.baseURL, envelope.roomID, envelope.senderDeviceID), token,
      'application/json', serializeSyncEnvelopeJSON(envelope), undefined, 15_000, 30_000);
  }

  async fetchRecentEnvelopes(roomID: string, deviceID: string, token: string, opts?: RelayFetchOptions): Promise<SyncEnvelope[]> {
    const res = await this.req(http.RequestMethod.GET, makeRecentURL(this.baseURL, roomID, deviceID, opts?.since, opts?.limit),
      token, undefined, undefined, http.HttpDataType.STRING, 10_000, 15_000);
    const parsed = JSON.parse(res.result as string) as RecentEnvelopesResponse;
    if (!Array.isArray(parsed.envelopes)) return [];
    const out: SyncEnvelope[] = [];
    for (const raw of parsed.envelopes) { try { out.push(parseRawSyncEnvelope(raw)); } catch { /* skip */ } }
    return out;
  }

  private async req(
    method: http.RequestMethod, url: string, token: string, contentType?: string, extraData?: string | ArrayBuffer,
    expectDataType?: http.HttpDataType, connectTimeout = 15_000, readTimeout = 30_000, uploadErrors = false
  ): Promise<http.HttpResponse> {
    const client = http.createHttp();
    try {
      const options: http.HttpRequestOptions = { method, header: buildAuthHeaders(token, contentType), connectTimeout, readTimeout };
      if (extraData !== undefined) options.extraData = extraData;
      if (expectDataType !== undefined) options.expectDataType = expectDataType;
      const res = await client.request(url, options);
      if (res.responseCode < 200 || res.responseCode >= 300) {
        if (uploadErrors && res.responseCode === 413) throw new Error('媒体超过公网中继单文件上限，同 Wi-Fi 下可走局域网直传');
        if (uploadErrors && res.responseCode === 429) throw new Error('同步过于频繁，请稍后再试');
        throw new Error(`HTTP ${res.responseCode}`);
      }
      return res;
    } finally { client.destroy(); }
  }
}

function buildAuthHeaders(roomAuthToken: string, contentType?: string): Record<string, string> {
  const headers: Record<string, string> = {};
  if (contentType) headers['Content-Type'] = contentType;
  const trimmed = roomAuthToken.trim();
  if (trimmed) headers[RELAY_ROOM_AUTH_HEADER] = trimmed;
  return headers;
}
