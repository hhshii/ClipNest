/**
 * Lexicographically sortable Hybrid Logical Clock (HLC) matching
 * Swift `ClipNestCore.HybridLogicalClock`: `<13-digit-ms>-<4-hex-counter>-<deviceID>`.
 */
export interface HLCTimestamp {
  physicalMs: number;
  counter: number;
  deviceID: string;
}

const MAX_HLC_COUNTER = 0xffff;

export function parseHLCTimestamp(rawValue: string): HLCTimestamp | undefined {
  const firstDash = rawValue.indexOf('-');
  if (firstDash <= 0 || firstDash + 1 >= rawValue.length) {
    return undefined;
  }
  const secondDash = rawValue.indexOf('-', firstDash + 1);
  if (secondDash <= firstDash + 1 || secondDash + 1 >= rawValue.length) {
    return undefined;
  }
  const msPart = rawValue.slice(0, firstDash);
  const counterPart = rawValue.slice(firstDash + 1, secondDash);
  const devicePart = rawValue.slice(secondDash + 1);
  if (devicePart.length === 0 || !/^\d+$/.test(msPart) || !/^[0-9a-fA-F]+$/.test(counterPart)) {
    return undefined;
  }
  const physicalMs = Number.parseInt(msPart, 10);
  const counter = Number.parseInt(counterPart, 16);
  if (
    !Number.isFinite(physicalMs) ||
    physicalMs < 0 ||
    !Number.isFinite(counter) ||
    counter < 0 ||
    counter > MAX_HLC_COUNTER
  ) {
    return undefined;
  }
  return { physicalMs, counter, deviceID: devicePart };
}

export function formatHLCTimestamp(ts: HLCTimestamp): string {
  const ms = Math.max(0, Math.floor(ts.physicalMs)).toString(10).padStart(13, '0');
  const cnt = (ts.counter & MAX_HLC_COUNTER).toString(16).padStart(4, '0');
  return `${ms}-${cnt}-${ts.deviceID}`;
}

export function compareHLCTimestamps(lhs: string, rhs: string): number {
  const a = parseHLCTimestamp(lhs);
  const b = parseHLCTimestamp(rhs);
  if (a && b) {
    if (a.physicalMs !== b.physicalMs) {
      return a.physicalMs < b.physicalMs ? -1 : 1;
    }
    if (a.counter !== b.counter) {
      return a.counter < b.counter ? -1 : 1;
    }
    if (a.deviceID !== b.deviceID) {
      return a.deviceID < b.deviceID ? -1 : 1;
    }
    return 0;
  }
  if (lhs < rhs) {
    return -1;
  }
  if (lhs > rhs) {
    return 1;
  }
  return 0;
}

export class HybridLogicalClock {
  private readonly deviceID: string;
  private lastPhysicalMs: number = 0;
  private counter: number = 0;

  constructor(deviceID: string) {
    this.deviceID = deviceID.trim().length > 0 ? deviceID : 'unknown';
  }

  tick(now: Date = new Date()): string {
    const physicalMs = Math.max(0, Math.floor(now.getTime()));
    if (physicalMs > this.lastPhysicalMs) {
      this.lastPhysicalMs = physicalMs;
      this.counter = 0;
    } else if (this.counter < MAX_HLC_COUNTER) {
      this.counter += 1;
    } else {
      this.lastPhysicalMs += 1;
      this.counter = 0;
    }
    return formatHLCTimestamp({
      physicalMs: this.lastPhysicalMs,
      counter: this.counter,
      deviceID: this.deviceID,
    });
  }

  receive(remoteRaw: string, now: Date = new Date()): string {
    const remote = parseHLCTimestamp(remoteRaw);
    if (!remote) {
      return this.tick(now);
    }
    const physicalMs = Math.max(0, Math.floor(now.getTime()));
    const maxPhysical = Math.max(physicalMs, this.lastPhysicalMs, remote.physicalMs);

    if (maxPhysical === this.lastPhysicalMs && maxPhysical === remote.physicalMs) {
      const nextBase = Math.max(this.counter, remote.counter);
      if (nextBase < MAX_HLC_COUNTER) {
        this.counter = nextBase + 1;
      } else {
        this.lastPhysicalMs = maxPhysical + 1;
        this.counter = 0;
      }
    } else if (maxPhysical === this.lastPhysicalMs) {
      if (this.counter < MAX_HLC_COUNTER) {
        this.counter += 1;
      } else {
        this.lastPhysicalMs = maxPhysical + 1;
        this.counter = 0;
      }
    } else if (maxPhysical === remote.physicalMs) {
      this.lastPhysicalMs = maxPhysical;
      if (remote.counter < MAX_HLC_COUNTER) {
        this.counter = remote.counter + 1;
      } else {
        this.lastPhysicalMs = maxPhysical + 1;
        this.counter = 0;
      }
    } else {
      this.lastPhysicalMs = physicalMs;
      this.counter = 0;
    }

    return formatHLCTimestamp({
      physicalMs: this.lastPhysicalMs,
      counter: this.counter,
      deviceID: this.deviceID,
    });
  }
}
