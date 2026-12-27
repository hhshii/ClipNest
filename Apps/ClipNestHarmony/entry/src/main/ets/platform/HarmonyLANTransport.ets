import { mdns } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { LANSessionCredentials } from '../core/E2EECrypto';
import { concatBytes, utf8Decode, utf8Encode } from '../core/Encoding';
import { LANFrameCodec } from '../core/LANFrameCodec';
import { SyncChannelKind, SyncTransport } from '../core/SyncCoordinator';
import { SyncEnvelope } from '../core/SyncEnvelope';
import { BONJOUR_SERVICE_TYPE } from '../core/SyncSettings';

export const LAN_TLS_PSK_IDENTITY = 'clipnest-lan-v1';

export interface DiscoveredLANPeer { serviceName: string; host: string; port: number; roomTag: string; }
export interface LANTLSPSKConnection {
  send(data: Uint8Array): Promise<void>;
  close(): Promise<void>;
  setOnData(handler: (chunk: Uint8Array) => void): void;
  setOnClose(handler: () => void): void;
}
export interface LANTLSPSKAdapter {
  listen(pskIdentity: string, psk: Uint8Array, onInbound: (conn: LANTLSPSKConnection) => void): Promise<number>;
  connect(host: string, port: number, pskIdentity: string, psk: Uint8Array): Promise<LANTLSPSKConnection>;
  stopListening(): Promise<void>;
}
interface ActivePeerSession { peerKey: string; conn: LANTLSPSKConnection; receiveBuffer: Uint8Array; }

/** HarmonyOS NEXT mDNS (`_clipnest._tcp`, TXT `r=<lanRoomTag>`) & TLS-PSK transport (never plaintext TCP). */
export class HarmonyLANTransport implements SyncTransport {
  readonly channel: SyncChannelKind = 'lan';
  private readonly context: common.Context;
  private readonly deviceID: string;
  private readonly credentials: LANSessionCredentials;
  private readonly tlsPskAdapter?: LANTLSPSKAdapter;
  private readonly discoveredPeers = new Map<string, DiscoveredLANPeer>();
  private readonly activeSessions = new Map<string, ActivePeerSession>();
  private discoveryService?: mdns.DiscoveryService;
  private localServiceInfo?: mdns.LocalServiceInfo;
  private running = false;
  private onEnvelope?: (envelope: SyncEnvelope) => void;
  private onAvailabilityChange?: (connected: boolean) => void;

  constructor(context: common.Context, deviceID: string, credentials: LANSessionCredentials, tlsPskAdapter?: LANTLSPSKAdapter) {
    this.context = context; this.deviceID = deviceID;
    this.credentials = credentials; this.tlsPskAdapter = tlsPskAdapter;
  }

  setOnEnvelope(handler?: (envelope: SyncEnvelope) => void): void { this.onEnvelope = handler; }
  setOnAvailabilityChange(handler?: (connected: boolean) => void): void { this.onAvailabilityChange = handler; }
  getDiscoveredPeerCount(): number { return this.discoveredPeers.size; }
  async isAvailable(): Promise<boolean> { return this.running && this.activeSessions.size > 0; }
  private get localServiceName(): string { return `clipnest-${this.deviceID.slice(0, 8)}`; }

  async start(): Promise<void> {
    if (this.running) return;
    this.running = true;
    if (this.tlsPskAdapter) {
      try {
        const port = await this.tlsPskAdapter.listen(
          LAN_TLS_PSK_IDENTITY, this.credentials.preSharedKey,
          (conn) => this.attachSession(`inbound:${Date.now()}-${Math.random()}`, conn)
        );
        if (port > 0) {
          this.localServiceInfo = {
            serviceType: BONJOUR_SERVICE_TYPE, serviceName: this.localServiceName, port,
            host: { address: '0.0.0.0', port, family: 1 },
            serviceAttribute: [{ key: 'r', value: Array.from(utf8Encode(this.credentials.roomTag)) }],
          };
          await mdns.addLocalService(this.context, this.localServiceInfo);
        }
      } catch { /* continue discovery even if advertisement fails */ }
    }
    const discovery = mdns.createDiscoveryService(this.context, BONJOUR_SERVICE_TYPE);
    this.discoveryService = discovery;
    discovery.on('serviceFound', (info: mdns.LocalServiceInfo) => { void this.handleDiscoveredService(info); });
    discovery.on('serviceLost', (info: mdns.LocalServiceInfo) => {
      const peerKey = `service:${info.serviceName}`;
      this.discoveredPeers.delete(peerKey);
      this.disconnectSession(peerKey);
    });
    discovery.startSearchingMDNS();
  }

  async stop(): Promise<void> {
    this.running = false;
    try { this.discoveryService?.stopSearchingMDNS(); } catch { /* ignore */ }
    this.discoveryService = undefined;
    if (this.localServiceInfo) {
      try { await mdns.removeLocalService(this.context, this.localServiceInfo); } catch { /* ignore */ }
      this.localServiceInfo = undefined;
    }
    for (const key of Array.from(this.activeSessions.keys())) this.disconnectSession(key);
    this.discoveredPeers.clear();
    await this.tlsPskAdapter?.stopListening().catch(() => {});
    this.notifyAvailability();
  }

  async send(envelope: SyncEnvelope): Promise<void> {
    if (this.activeSessions.size === 0 || envelope.roomID.toLowerCase() !== this.credentials.roomID.toLowerCase()) {
      throw new Error('No TLS-PSK authenticated LAN peers connected');
    }
    const framed = LANFrameCodec.encode(envelope);
    let delivered = 0;
    for (const entry of Array.from(this.activeSessions.values())) {
      try { await entry.conn.send(framed); delivered += 1; } catch { this.disconnectSession(entry.peerKey); }
    }
    if (delivered === 0) throw new Error('Failed to deliver LAN frame to any authenticated peer');
  }

  private async handleDiscoveredService(info: mdns.LocalServiceInfo): Promise<void> {
    if (!this.running || info.serviceName === this.localServiceName) return;
    try {
      const resolved = await mdns.resolveLocalService(this.context, info);
      const expectedTag = this.credentials.roomTag.toLowerCase();
      const matched = resolved.serviceAttribute?.some(
        (a) => a.key === 'r' && !!a.value && utf8Decode(new Uint8Array(a.value)).trim().toLowerCase() === expectedTag
      );
      const host = resolved.host?.address, port = resolved.port ?? resolved.host?.port ?? 0;
      if (!matched || !host || port <= 0) return;
      const peerKey = `service:${resolved.serviceName}`;
      this.discoveredPeers.set(peerKey, { serviceName: resolved.serviceName, host, port, roomTag: this.credentials.roomTag });
      if (!this.tlsPskAdapter || this.activeSessions.has(peerKey)) return;
      this.attachSession(peerKey, await this.tlsPskAdapter.connect(host, port, LAN_TLS_PSK_IDENTITY, this.credentials.preSharedKey));
    } catch { /* peer vanished or TLS-PSK handshake failed */ }
  }

  private attachSession(peerKey: string, conn: LANTLSPSKConnection): void {
    const session: ActivePeerSession = { peerKey, conn, receiveBuffer: new Uint8Array(0) };
    this.activeSessions.set(peerKey, session);
    const expectedRoom = this.credentials.roomID.toLowerCase();
    conn.setOnData((chunk: Uint8Array) => {
      session.receiveBuffer = concatBytes([session.receiveBuffer, chunk]);
      try {
        const extracted = LANFrameCodec.extractFrames(session.receiveBuffer);
        session.receiveBuffer = extracted.remaining;
        for (const env of extracted.envelopes) {
          if (env.roomID.toLowerCase() === expectedRoom && this.onEnvelope) this.onEnvelope(env);
        }
      } catch { this.disconnectSession(peerKey); }
    });
    conn.setOnClose(() => this.disconnectSession(peerKey));
    this.notifyAvailability();
  }

  private disconnectSession(peerKey: string): void {
    const existing = this.activeSessions.get(peerKey);
    if (!existing) return;
    this.activeSessions.delete(peerKey);
    existing.conn.close().catch(() => {});
    this.notifyAvailability();
  }

  private notifyAvailability(): void {
    if (this.onAvailabilityChange) this.onAvailabilityChange(this.running && this.activeSessions.size > 0);
  }
}
