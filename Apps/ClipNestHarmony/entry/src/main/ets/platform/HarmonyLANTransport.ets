import { mdns } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { LANSessionCredentials } from '../core/E2EECrypto';
import { concatBytes, utf8Decode, utf8Encode } from '../core/Encoding';
import { LANFrameCodec } from '../core/LANFrameCodec';
import { BONJOUR_SERVICE_TYPE } from '../core/SyncSettings';
import { SyncEnvelope } from '../core/SyncEnvelope';
import { SyncChannelKind, SyncTransport } from '../core/SyncCoordinator';

export const LAN_TLS_PSK_IDENTITY: string = 'clipnest-lan-v1';

export interface DiscoveredLANPeer {
  serviceName: string;
  host: string;
  port: number;
  roomTag: string;
}

/**
 * Optional native TLS-PSK socket adapter (e.g. N-API OpenSSL wrapper implementing
 * TLS 1.2 `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` with identity `clipnest-lan-v1`).
 *
 * HarmonyOS `@kit.NetworkKit` `TLSSocket` currently exposes X.509 certificate TLS only
 * and does not support TLS-PSK cipher suites. ClipNest NEVER falls back to unauthenticated
 * plaintext TCP on LAN; without a TLS-PSK adapter, discovery stays active while real-time
 * delivery transparently routes over the E2EE Relay channel.
 */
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

interface ActivePeerSession {
  peerKey: string;
  conn: LANTLSPSKConnection;
  receiveBuffer: Uint8Array;
}

/**
 * HarmonyOS NEXT LAN mDNS discovery & authenticated TLS-PSK transport (`@kit.NetworkKit` `mdns`).
 *
 * - Discovers `_clipnest._tcp` services matching TXT record `r=<lanRoomTag>` (6-byte HKDF hex tag).
 * - Advertises `_clipnest._tcp` with `r=<lanRoomTag>` when a TLS-PSK listener port is bound.
 * - Never downgrades to plaintext TCP when TLS 1.2 PSK is unavailable.
 */
export class HarmonyLANTransport implements SyncTransport {
  readonly channel: SyncChannelKind = 'lan';

  private readonly context: common.Context;
  private readonly deviceID: string;
  private readonly credentials: LANSessionCredentials;
  private readonly tlsPskAdapter?: LANTLSPSKAdapter;

  private discoveryService?: mdns.DiscoveryService;
  private localServiceInfo?: mdns.LocalServiceInfo;
  private readonly discoveredPeers: Map<string, DiscoveredLANPeer> = new Map<
    string,
    DiscoveredLANPeer
  >();
  private readonly activeSessions: Map<string, ActivePeerSession> = new Map<
    string,
    ActivePeerSession
  >();
  private running: boolean = false;

  private onEnvelope?: (envelope: SyncEnvelope) => void;
  private onAvailabilityChange?: (connected: boolean) => void;

  constructor(
    context: common.Context,
    deviceID: string,
    credentials: LANSessionCredentials,
    tlsPskAdapter?: LANTLSPSKAdapter
  ) {
    this.context = context;
    this.deviceID = deviceID;
    this.credentials = credentials;
    this.tlsPskAdapter = tlsPskAdapter;
  }

  setOnEnvelope(handler?: (envelope: SyncEnvelope) => void): void {
    this.onEnvelope = handler;
  }

  setOnAvailabilityChange(handler?: (connected: boolean) => void): void {
    this.onAvailabilityChange = handler;
  }

  getDiscoveredPeerCount(): number {
    return this.discoveredPeers.size;
  }

  async isAvailable(): Promise<boolean> {
    return this.running && this.activeSessions.size > 0;
  }

  private get localServiceName(): string {
    return `clipnest-${this.deviceID.slice(0, 8)}`;
  }

  async start(): Promise<void> {
    if (this.running) {
      return;
    }
    this.running = true;

    // Bind TLS-PSK listener & advertise mDNS service only when TLS-PSK adapter is present.
    if (this.tlsPskAdapter) {
      try {
        const listenPort = await this.tlsPskAdapter.listen(
          LAN_TLS_PSK_IDENTITY,
          this.credentials.preSharedKey,
          (conn: LANTLSPSKConnection) => {
            this.attachSession(`inbound:${Date.now()}-${Math.random()}`, conn);
          }
        );
        if (listenPort > 0) {
          const localService: mdns.LocalServiceInfo = {
            serviceType: BONJOUR_SERVICE_TYPE,
            serviceName: this.localServiceName,
            port: listenPort,
            host: { address: '0.0.0.0', port: listenPort, family: 1 },
            serviceAttribute: [
              {
                key: 'r',
                value: Array.from(utf8Encode(this.credentials.roomTag)),
              },
            ],
          };
          this.localServiceInfo = localService;
          await mdns.addLocalService(this.context, localService);
        }
      } catch {
        // mDNS advertisement or listener failed; continue discovery without crashing
      }
    }

    const discovery = mdns.createDiscoveryService(this.context, BONJOUR_SERVICE_TYPE);
    this.discoveryService = discovery;
    discovery.on('serviceFound', (info: mdns.LocalServiceInfo) => {
      void this.handleDiscoveredService(info);
    });
    discovery.on('serviceLost', (info: mdns.LocalServiceInfo) => {
      const peerKey = `service:${info.serviceName}`;
      this.discoveredPeers.delete(peerKey);
      this.disconnectSession(peerKey);
    });
    discovery.startSearchingMDNS();
  }

  async stop(): Promise<void> {
    this.running = false;

    if (this.discoveryService) {
      try {
        this.discoveryService.stopSearchingMDNS();
      } catch {
        // Ignore stop errors
      }
      this.discoveryService = undefined;
    }

    if (this.localServiceInfo) {
      try {
        await mdns.removeLocalService(this.context, this.localServiceInfo);
      } catch {
        // Ignore unregister errors
      }
      this.localServiceInfo = undefined;
    }

    const keys = Array.from(this.activeSessions.keys());
    for (let i = 0; i < keys.length; i++) {
      this.disconnectSession(keys[i]);
    }
    this.discoveredPeers.clear();

    if (this.tlsPskAdapter) {
      await this.tlsPskAdapter.stopListening().catch(() => {});
    }
    this.notifyAvailability();
  }

  async send(envelope: SyncEnvelope): Promise<void> {
    if (
      this.activeSessions.size === 0 ||
      envelope.roomID.toLowerCase() !== this.credentials.roomID.toLowerCase()
    ) {
      throw new Error('No TLS-PSK authenticated LAN peers connected');
    }
    const framed = LANFrameCodec.encode(envelope);
    let delivered = 0;
    const entries = Array.from(this.activeSessions.values());
    for (let i = 0; i < entries.length; i++) {
      const entry = entries[i];
      try {
        await entry.conn.send(framed);
        delivered += 1;
      } catch {
        this.disconnectSession(entry.peerKey);
      }
    }
    if (delivered === 0) {
      throw new Error('Failed to deliver LAN frame to any authenticated peer');
    }
  }

  private async handleDiscoveredService(info: mdns.LocalServiceInfo): Promise<void> {
    if (!this.running || info.serviceName === this.localServiceName) {
      return;
    }
    try {
      const resolved = await mdns.resolveLocalService(this.context, info);
      if (!this.matchesRoomTag(resolved.serviceAttribute)) {
        return;
      }
      const host = resolved.host?.address;
      const port = resolved.port ?? resolved.host?.port ?? 0;
      if (!host || port <= 0) {
        return;
      }
      const peerKey = `service:${resolved.serviceName}`;
      this.discoveredPeers.set(peerKey, {
        serviceName: resolved.serviceName,
        host,
        port,
        roomTag: this.credentials.roomTag,
      });

      // Only dial when a TLS 1.2 PSK adapter is configured; never fall back to plaintext TCP.
      if (!this.tlsPskAdapter || this.activeSessions.has(peerKey)) {
        return;
      }
      const conn = await this.tlsPskAdapter.connect(
        host,
        port,
        LAN_TLS_PSK_IDENTITY,
        this.credentials.preSharedKey
      );
      this.attachSession(peerKey, conn);
    } catch {
      // Peer went away or TLS-PSK handshake failed
    }
  }

  private attachSession(peerKey: string, conn: LANTLSPSKConnection): void {
    const session: ActivePeerSession = {
      peerKey,
      conn,
      receiveBuffer: new Uint8Array(0),
    };
    this.activeSessions.set(peerKey, session);

    conn.setOnData((chunk: Uint8Array) => {
      session.receiveBuffer = concatBytes([session.receiveBuffer, chunk]);
      try {
        const extracted = LANFrameCodec.extractFrames(session.receiveBuffer);
        session.receiveBuffer = extracted.remaining;
        for (let i = 0; i < extracted.envelopes.length; i++) {
          const env = extracted.envelopes[i];
          if (env.roomID.toLowerCase() === this.credentials.roomID.toLowerCase() && this.onEnvelope) {
            this.onEnvelope(env);
          }
        }
      } catch {
        this.disconnectSession(peerKey);
      }
    });

    conn.setOnClose(() => {
      this.disconnectSession(peerKey);
    });

    this.notifyAvailability();
  }

  private matchesRoomTag(attrs?: mdns.ServiceAttribute[]): boolean {
    if (!attrs) {
      return false;
    }
    for (let i = 0; i < attrs.length; i++) {
      const attr = attrs[i];
      if (attr.key === 'r' && attr.value) {
        const tag = utf8Decode(new Uint8Array(attr.value)).trim().toLowerCase();
        if (tag === this.credentials.roomTag.toLowerCase()) {
          return true;
        }
      }
    }
    return false;
  }

  private disconnectSession(peerKey: string): void {
    const existing = this.activeSessions.get(peerKey);
    if (!existing) {
      return;
    }
    this.activeSessions.delete(peerKey);
    existing.conn.close().catch(() => {});
    this.notifyAvailability();
  }

  private notifyAvailability(): void {
    if (this.onAvailabilityChange) {
      this.onAvailabilityChange(this.running && this.activeSessions.size > 0);
    }
  }
}
