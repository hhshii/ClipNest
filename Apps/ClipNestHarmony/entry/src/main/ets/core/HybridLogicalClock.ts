/** Lexicographically sortable Hybrid Logical Clock: `<13-digit-ms>-<4-hex-counter>-<deviceID>`. */
export interface HLCTimestamp {
  physicalMs: number;
  counter: number;
  deviceID: string;
}

const MAX_HLC_COUNTER = 0xffff;

export function parseHLCTimestamp(rawValue: string): HLCTimestamp | undefined {
  const m = /^(\d+)-([0-9a-fA-F]+)-(.+)$/.exec(rawValue);
  if (!m) return undefined;
  const physicalMs = Number.parseInt(m[1], 10);
  const counter = Number.parseInt(m[2], 16);
  if (!Number.isFinite(physicalMs) || physicalMs < 0 || !Number.isFinite(counter) || counter < 0 || counter > MAX_HLC_COUNTER) {
    return undefined;
  }
  return { physicalMs, counter, deviceID: m[3] };
}

export function formatHLCTimestamp(ts: HLCTimestamp): string {
  return `${Math.max(0, Math.floor(ts.physicalMs)).toString(10).padStart(13, '0')}-${(ts.counter & MAX_HLC_COUNTER).toString(16).padStart(4, '0')}-${ts.deviceID}`;
}

export function compareHLCTimestamps(lhs: string, rhs: string): number {
  const a = parseHLCTimestamp(lhs);
  const b = parseHLCTimestamp(rhs);
  if (a && b) {
    if (a.physicalMs !== b.physicalMs) return a.physicalMs < b.physicalMs ? -1 : 1;
    if (a.counter !== b.counter) return a.counter < b.counter ? -1 : 1;
    return a.deviceID < b.deviceID ? -1 : a.deviceID > b.deviceID ? 1 : 0;
  }
  return lhs < rhs ? -1 : lhs > rhs ? 1 : 0;
}

export class HybridLogicalClock {
  private readonly deviceID: string;
  private lastPhysicalMs = 0;
  private counter = 0;

  constructor(deviceID: string) {
    this.deviceID = deviceID.trim().length > 0 ? deviceID : 'unknown';
  }

  tick(now: Date = new Date()): string {
    const physicalMs = Math.max(0, Math.floor(now.getTime()));
    if (physicalMs > this.lastPhysicalMs) {
      this.lastPhysicalMs = physicalMs;
      this.counter = 0;
    } else {
      this.bump(this.lastPhysicalMs, this.counter);
    }
    return formatHLCTimestamp({ physicalMs: this.lastPhysicalMs, counter: this.counter, deviceID: this.deviceID });
  }

  receive(remoteRaw: string, now: Date = new Date()): string {
    const remote = parseHLCTimestamp(remoteRaw);
    if (!remote) return this.tick(now);
    const physicalMs = Math.max(0, Math.floor(now.getTime()));
    const maxPhys = Math.max(physicalMs, this.lastPhysicalMs, remote.physicalMs);
    if (maxPhys === this.lastPhysicalMs && maxPhys === remote.physicalMs) {
      this.bump(maxPhys, Math.max(this.counter, remote.counter));
    } else if (maxPhys === this.lastPhysicalMs) {
      this.bump(maxPhys, this.counter);
    } else if (maxPhys === remote.physicalMs) {
      this.bump(maxPhys, remote.counter);
    } else {
      this.lastPhysicalMs = physicalMs;
      this.counter = 0;
    }
    return formatHLCTimestamp({ physicalMs: this.lastPhysicalMs, counter: this.counter, deviceID: this.deviceID });
  }

  private bump(baseMs: number, baseCounter: number): void {
    if (baseCounter < MAX_HLC_COUNTER) {
      this.lastPhysicalMs = baseMs;
      this.counter = baseCounter + 1;
    } else {
      this.lastPhysicalMs = baseMs + 1;
      this.counter = 0;
    }
  }
}
