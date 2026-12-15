import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { useApp } from "../lib/appContext.tsx";
import { BrandMark } from "./BrandMark.tsx";

type SourceId = "mac-pro" | "mac-studio" | "iphone";
type StrategyId = "lan" | "relay" | "icloud";
type TargetId = "dst-iphone" | "dst-ipad" | "dst-mac";
type Tone = "mint" | "cobalt" | "amber" | "crimson";

interface RouteLeg {
  source: SourceId;
  strategy: StrategyId;
  targets: TargetId[];
  tone: Tone;
  latencyLabel: string;
  packetCount?: number;
}

interface Scenario {
  id: string;
  tabZh: string;
  tabEn: string;
  badgeZh: string;
  badgeEn: string;
  titleZh: string;
  titleEn: string;
  descZh: string;
  descEn: string;
  origin: SourceId;
  originActionZh: string;
  originActionEn: string;
  payloadKind: "code" | "url" | "video" | "secret" | "color";
  payloadText: string;
  payloadMetaZh: string;
  payloadMetaEn: string;
  cipherPreview: string;
  swatch?: string;
  blocked?: boolean;
  blockReasonZh?: string;
  blockReasonEn?: string;
  protocolLabel: string;
  legs: RouteLeg[];
  targetReceipts: Partial<Record<TargetId, { zh: string; en: string; ms: string; tone: Tone }>>;
}

const SCENARIO_DURATION_MS = 4600;

const TONE_HEX: Record<Tone, { light: string; dark: string; glow: string }> = {
  mint: { light: "#0e9f6e", dark: "#34d399", glow: "rgba(14, 159, 110, 0.35)" },
  cobalt: { light: "#185adb", dark: "#4da3ff", glow: "rgba(24, 90, 219, 0.38)" },
  amber: { light: "#d97706", dark: "#fbbf24", glow: "rgba(217, 119, 6, 0.35)" },
  crimson: { light: "#dc2626", dark: "#f87171", glow: "rgba(220, 38, 38, 0.35)" },
};

function getToneColor(tone: Tone, isDark: boolean): string {
  return isDark ? TONE_HEX[tone].dark : TONE_HEX[tone].light;
}

const SCENARIOS: Scenario[] = [
  {
    id: "lan-mesh",
    tabZh: "LAN 局域网秒传",
    tabEn: "LAN Direct",
    badgeZh: "策略 01 · 同网直连",
    badgeEn: "Strategy 01 · Local Mesh",
    titleZh: "同 Wi-Fi 下 Bonjour 点对点直推，18ms 同步所有设备",
    titleEn: "Bonjour peer-to-peer over Wi-Fi delivers to every device in 18ms",
    descZh: "流量完全不出局域网，自动发现同网 Mac / iPhone / iPad，按下 ⌘C 瞬间写回对端剪贴板。",
    descEn:
      "Zero external traffic. Auto-discovers local devices and warms pasteboards the instant you press ⌘C.",
    origin: "mac-pro",
    originActionZh: "⌘C 自动捕获",
    originActionEn: "⌘C Captured",
    payloadKind: "code",
    payloadText: "swift test --package-path Packages/ClipNestCore",
    payloadMetaZh: "代码片段 · 47 B",
    payloadMetaEn: "Code · 47 B",
    cipherPreview: "AES-GCM · 9fA2c81e…kQ8v==",
    protocolLabel: "_clipnest._tcp · TLS 1.3 · 18 ms",
    legs: [
      {
        source: "mac-pro",
        strategy: "lan",
        targets: ["dst-iphone", "dst-ipad", "dst-mac"],
        tone: "mint",
        latencyLabel: "18 ms",
        packetCount: 1,
      },
    ],
    targetReceipts: {
      "dst-iphone": { zh: "已写入剪贴板", en: "Pasteboard ready", ms: "18 ms", tone: "mint" },
      "dst-ipad": { zh: "已写入剪贴板", en: "Pasteboard ready", ms: "19 ms", tone: "mint" },
      "dst-mac": { zh: "直接 ⌘V 粘贴", en: "Ready for ⌘V", ms: "14 ms", tone: "mint" },
    },
  },
  {
    id: "hybrid-fanout",
    tabZh: "多端双路并发",
    tabEn: "Hybrid Fan-Out",
    badgeZh: "策略 02 · 混合网络并发",
    badgeEn: "Strategy 02 · Dual-Path Fan-Out",
    titleZh: "局域网电脑走 LAN，外出 5G 手机同步走加密中继",
    titleEn: "Local Macs take LAN while 5G iPhone receives via E2EE Relay simultaneously",
    descZh:
      "SyncCoordinator 并行向 LAN 与 Cloudflare DO 扇出密文，每条自带 UUID 幂等去重，哪条先到谁生效。",
    descEn:
      "SyncCoordinator fans out in parallel across LAN and Cloudflare DO with UUID deduplication.",
    origin: "mac-pro",
    originActionZh: "⌘C 复制链接",
    originActionEn: "⌘C Link Copied",
    payloadKind: "url",
    payloadText: "https://github.com/hhshii/clip-nest",
    payloadMetaZh: "URL · 追踪参数净化",
    payloadMetaEn: "URL · Clean link",
    cipherPreview: "UUID dedup · 7bE1f09a…mR2p==",
    protocolLabel: "LAN (16 ms) + CF Relay (112 ms) · UUID Dedup",
    legs: [
      {
        source: "mac-pro",
        strategy: "lan",
        targets: ["dst-ipad", "dst-mac"],
        tone: "mint",
        latencyLabel: "16 ms",
        packetCount: 1,
      },
      {
        source: "mac-pro",
        strategy: "relay",
        targets: ["dst-iphone"],
        tone: "cobalt",
        latencyLabel: "112 ms",
        packetCount: 1,
      },
    ],
    targetReceipts: {
      "dst-iphone": { zh: "5G 中继秒达", en: "5G Relay hit", ms: "112 ms", tone: "cobalt" },
      "dst-ipad": { zh: "局域网直达", en: "LAN direct", ms: "16 ms", tone: "mint" },
      "dst-mac": { zh: "双机同步完成", en: "Mac synced", ms: "14 ms", tone: "mint" },
    },
  },
  {
    id: "media-blob",
    tabZh: "大图视频分片",
    tabEn: "Encrypted Media",
    badgeZh: "策略 03 · 媒体分片加密",
    badgeEn: "Strategy 03 · Chunked Blob E2EE",
    titleZh: "手机发 18MB 视频：缩略图秒达，密文块 1 小时自动销毁",
    titleEn: "18MB video from iPhone: instant thumbnail + encrypted chunks auto-expiring in 1h",
    descZh:
      "超过 2 MB 的图片/视频自动在端侧 AES-256-GCM 加密后分片存入 DO SQLite，WebSocket 仅发轻量指针。",
    descEn:
      "Media over 2 MB is sealed on-device and streamed to SQLite DO blobs while WS delivers a lightweight pointer.",
    origin: "iphone",
    originActionZh: "分享菜单 / 相册发视频",
    originActionEn: "Share Sheet / Photos",
    payloadKind: "video",
    payloadText: "product_demo_4k.mov · 18.4 MB",
    payloadMetaZh: "视频分片 · 缩略图优先",
    payloadMetaEn: "Video chunks · Thumb first",
    cipherPreview: "PUT /blob/8c4e… · 1h TTL",
    protocolLabel: "HTTPS Blob Chunks · AES-256-GCM · 1h Auto-Expire",
    legs: [
      {
        source: "iphone",
        strategy: "relay",
        targets: ["dst-mac", "dst-ipad"],
        tone: "cobalt",
        latencyLabel: "96 ms 缩略图",
        packetCount: 3,
      },
    ],
    targetReceipts: {
      "dst-ipad": { zh: "已解密可预览", en: "Decrypted ready", ms: "Blob ✓", tone: "cobalt" },
      "dst-mac": { zh: "自动落盘可用", en: "Saved to Mac", ms: "Blob ✓", tone: "cobalt" },
    },
  },
  {
    id: "privacy-shield",
    tabZh: "密码自动拦截",
    tabEn: "Password Shield",
    badgeZh: "策略 04 · 敏感凭据隔离",
    badgeEn: "Strategy 04 · Pasteboard Hygiene",
    titleZh: "识别 1Password / 系统隐藏标记，密码在路由入口直接拦截",
    titleEn: "Detects 1Password & ConcealedType markers and blocks sync before leaving Mac",
    descZh:
      "监听层读取 NSPasteboard 敏感类型标记，一旦命中密码管理器凭据，不落库、不进局域网、不触碰中继。",
    descEn: "Inspects NSPasteboard metadata markers locally—secrets never hit disk, LAN, or Relay.",
    origin: "mac-studio",
    originActionZh: "1Password 复制密码",
    originActionEn: "1Password Copy",
    payloadKind: "secret",
    payloadText: "•••••••••••••• (ConcealedType)",
    payloadMetaZh: "org.nspasteboard.ConcealedType",
    payloadMetaEn: "org.nspasteboard.ConcealedType",
    cipherPreview: "BLOCKED LOCALLY · 0 bytes sent",
    blocked: true,
    blockReasonZh: "已本地拦截 · 0 字节离机",
    blockReasonEn: "Blocked locally · 0 B sent",
    protocolLabel: "NSPasteboard Filter · Zero Network Egress",
    legs: [
      {
        source: "mac-studio",
        strategy: "lan",
        targets: [],
        tone: "crimson",
        latencyLabel: "已拦截",
        packetCount: 1,
      },
    ],
    targetReceipts: {},
  },
  {
    id: "offline-archive",
    tabZh: "离线补发与归档",
    tabEn: "Hot Cache + iCloud",
    badgeZh: "策略 05 · 唤醒补发 + 云归档",
    badgeEn: "Strategy 05 · Catch-up + Archive",
    titleZh: "设备休眠也不丢记录：Relay 热缓存补发 + iCloud 持久收藏",
    titleEn: "Never miss a clip while asleep: Relay hot cache catch-up + iCloud archive",
    descZh:
      "iPhone 亮屏点桌面小组件立即拉取近 20 条加密热缓存，置顶色值同步归档至个人私有 CloudKit 数据库。",
    descEn:
      "Waking iPhone pulls the last 20 encrypted envelopes via widget while pinned items archive to private CloudKit.",
    origin: "mac-pro",
    originActionZh: "⌘C 并置顶收藏",
    originActionEn: "⌘C & Pinned",
    payloadKind: "color",
    payloadText: "#185ADB",
    payloadMetaZh: "Optical Cobalt · 置顶收藏",
    payloadMetaEn: "Optical Cobalt · Pinned",
    cipherPreview: "Hot Cache (20) + CKRecord",
    swatch: "#185ADB",
    protocolLabel: "Relay /recent (10m) + CloudKit Private DB",
    legs: [
      {
        source: "mac-pro",
        strategy: "relay",
        targets: ["dst-iphone"],
        tone: "cobalt",
        latencyLabel: "小组件拉取",
        packetCount: 1,
      },
      {
        source: "mac-pro",
        strategy: "icloud",
        targets: ["dst-ipad", "dst-mac"],
        tone: "amber",
        latencyLabel: "CloudKit",
        packetCount: 1,
      },
    ],
    targetReceipts: {
      "dst-iphone": { zh: "小组件一键拉取", en: "Widget pulled", ms: "108 ms", tone: "cobalt" },
      "dst-ipad": { zh: "收藏历史已归档", en: "Archived", ms: "iCloud ✓", tone: "amber" },
      "dst-mac": { zh: "历史库已同步", en: "History synced", ms: "iCloud ✓", tone: "amber" },
    },
  },
];

const SOURCE_NODES: {
  id: SourceId;
  nameZh: string;
  nameEn: string;
  subZh: string;
  subEn: string;
  icon: "laptop" | "desktop" | "phone";
}[] = [
  {
    id: "mac-pro",
    nameZh: "MacBook Pro",
    nameEn: "MacBook Pro",
    subZh: "macOS · ⌘C 自动监听",
    subEn: "macOS · Auto-watch",
    icon: "laptop",
  },
  {
    id: "mac-studio",
    nameZh: "Mac Studio",
    nameEn: "Mac Studio",
    subZh: "macOS · 双电脑协同",
    subEn: "macOS · Multi-Mac",
    icon: "desktop",
  },
  {
    id: "iphone",
    nameZh: "iPhone",
    nameEn: "iPhone",
    subZh: "小组件 · 分享 · 键盘",
    subEn: "Widget · Share · Keyboard",
    icon: "phone",
  },
];

const STRATEGY_NODES: {
  id: StrategyId;
  nameZh: string;
  nameEn: string;
  subZh: string;
  subEn: string;
  tone: Tone;
}[] = [
  {
    id: "lan",
    nameZh: "LAN 局域网直连",
    nameEn: "LAN Direct",
    subZh: "Bonjour + TLS · 10–50ms",
    subEn: "Bonjour + TLS · 10–50ms",
    tone: "mint",
  },
  {
    id: "relay",
    nameZh: "CF 零知识中继",
    nameEn: "CF E2EE Relay",
    subZh: "Workers + DO · AES-GCM",
    subEn: "Workers + DO · AES-GCM",
    tone: "cobalt",
  },
  {
    id: "icloud",
    nameZh: "iCloud 私有归档",
    nameEn: "iCloud Archive",
    subZh: "CloudKit · 收藏与恢复",
    subEn: "CloudKit · Persistence",
    tone: "amber",
  },
];

const TARGET_NODES: {
  id: TargetId;
  nameZh: string;
  nameEn: string;
  subZh: string;
  subEn: string;
  icon: "phone" | "tablet" | "laptop";
}[] = [
  {
    id: "dst-iphone",
    nameZh: "iPhone",
    nameEn: "iPhone",
    subZh: "主 App · 自定义键盘 · 小组件",
    subEn: "App · Keyboard · Widget",
    icon: "phone",
  },
  {
    id: "dst-ipad",
    nameZh: "iPad Pro",
    nameEn: "iPad Pro",
    subZh: "后台预热 · 快捷粘贴",
    subEn: "Pre-warmed · Instant paste",
    icon: "tablet",
  },
  {
    id: "dst-mac",
    nameZh: "另一台 Mac",
    nameEn: "Second Mac",
    subZh: "自动写回 · 直接 ⌘V",
    subEn: "Auto-written · Press ⌘V",
    icon: "laptop",
  },
];

interface Point {
  x: number;
  y: number;
}

interface PortMap {
  width: number;
  height: number;
  ports: Record<string, Point>;
}

function cubicPoint(p0: Point, p1: Point, p2: Point, p3: Point, t: number): Point {
  const u = 1 - t;
  const tt = t * t;
  const uu = u * u;
  const uuu = uu * u;
  const ttt = tt * t;
  return {
    x: uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x,
    y: uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y,
  };
}

function cubicAngleDeg(p0: Point, p1: Point, p2: Point, p3: Point, t: number): number {
  const u = 1 - t;
  const dx = 3 * u * u * (p1.x - p0.x) + 6 * u * t * (p2.x - p1.x) + 3 * t * t * (p3.x - p2.x);
  const dy = 3 * u * u * (p1.y - p0.y) + 6 * u * t * (p2.y - p1.y) + 3 * t * t * (p3.y - p2.y);
  return (Math.atan2(dy, dx) * 180) / Math.PI;
}

function makeBezier(
  from: Point,
  to: Point,
): {
  d: string;
  p0: Point;
  p1: Point;
  p2: Point;
  p3: Point;
} {
  const dx = Math.max(40, (to.x - from.x) * 0.52);
  const p1 = { x: from.x + dx, y: from.y };
  const p2 = { x: to.x - dx, y: to.y };
  return {
    d: `M ${from.x.toFixed(1)} ${from.y.toFixed(1)} C ${p1.x.toFixed(1)} ${p1.y.toFixed(1)}, ${p2.x.toFixed(1)} ${p2.y.toFixed(1)}, ${to.x.toFixed(1)} ${to.y.toFixed(1)}`,
    p0: from,
    p1,
    p2,
    p3: to,
  };
}

function easeInOutCubic(t: number): number {
  return t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
}

function DeviceGlyph({
  kind,
  active,
}: {
  kind: "laptop" | "desktop" | "phone" | "tablet";
  active: boolean;
}) {
  const cls = active ? "text-[var(--ink)]" : "text-[var(--ink-secondary)]";
  if (kind === "phone") {
    return (
      <svg
        width="16"
        height="16"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.9"
        strokeLinecap="round"
        strokeLinejoin="round"
        className={cls}
        aria-hidden="true"
      >
        <rect x="6" y="2" width="12" height="20" rx="3" />
        <line x1="12" y1="18" x2="12.01" y2="18" />
      </svg>
    );
  }
  if (kind === "tablet") {
    return (
      <svg
        width="16"
        height="16"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.9"
        strokeLinecap="round"
        strokeLinejoin="round"
        className={cls}
        aria-hidden="true"
      >
        <rect x="4" y="3" width="16" height="18" rx="2.5" />
        <line x1="12" y1="17.5" x2="12.01" y2="17.5" />
      </svg>
    );
  }
  if (kind === "desktop") {
    return (
      <svg
        width="16"
        height="16"
        viewBox="0 0 24 24"
        fill="none"
        stroke="currentColor"
        strokeWidth="1.9"
        strokeLinecap="round"
        strokeLinejoin="round"
        className={cls}
        aria-hidden="true"
      >
        <rect x="3" y="4" width="18" height="12" rx="2" />
        <path d="M8 20h8M12 16v4" />
      </svg>
    );
  }
  return (
    <svg
      width="16"
      height="16"
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth="1.9"
      strokeLinecap="round"
      strokeLinejoin="round"
      className={cls}
      aria-hidden="true"
    >
      <rect x="4" y="5" width="16" height="11" rx="2" />
      <path d="M2 19h20" />
    </svg>
  );
}

function StrategyGlyph({ id, color }: { id: StrategyId; color: string }) {
  if (id === "lan") {
    return (
      <svg
        width="15"
        height="15"
        viewBox="0 0 24 24"
        fill="none"
        stroke={color}
        strokeWidth="2.1"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        <path d="M5 12.55a11 11 0 0 1 14.08 0" />
        <path d="M8.53 16.11a6 6 0 0 1 6.95 0" />
        <line x1="12" y1="20" x2="12.01" y2="20" />
      </svg>
    );
  }
  if (id === "relay") {
    return (
      <svg
        width="15"
        height="15"
        viewBox="0 0 24 24"
        fill="none"
        stroke={color}
        strokeWidth="2.1"
        strokeLinecap="round"
        strokeLinejoin="round"
        aria-hidden="true"
      >
        <rect width="14" height="10" x="5" y="11" rx="2" />
        <path d="M8 11V7a4 4 0 0 1 8 0v4" />
      </svg>
    );
  }
  return (
    <svg
      width="15"
      height="15"
      viewBox="0 0 24 24"
      fill="none"
      stroke={color}
      strokeWidth="2.1"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <path d="M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9Z" />
    </svg>
  );
}

export function SpatialBridgeHero() {
  const { lang, theme } = useApp();
  const isZh = lang === "zh";
  const isDark = theme === "dark";

  const [scenarioIdx, setScenarioIdx] = useState(0);
  const [paused, setPaused] = useState(false);
  const [phase, setPhase] = useState(0); // 0 -> 1 inside current scenario
  const [reducedMotion, setReducedMotion] = useState(false);

  const stageRef = useRef<HTMLDivElement | null>(null);
  const portElementsRef = useRef<Record<string, HTMLSpanElement | null>>({});
  const elapsedRef = useRef(0);
  const [portMap, setPortMap] = useState<PortMap>({ width: 0, height: 0, ports: {} });

  const scenario = SCENARIOS[scenarioIdx];

  useEffect(() => {
    const mq = window.matchMedia("(prefers-reduced-motion: reduce)");
    setReducedMotion(mq.matches);
    const handler = (e: MediaQueryListEvent) => setReducedMotion(e.matches);
    mq.addEventListener("change", handler);
    return () => mq.removeEventListener("change", handler);
  }, []);

  // Measure exact port positions for pixel-accurate Bézier curves at every viewport width
  const measurePorts = useCallback(() => {
    const stage = stageRef.current;
    if (!stage) return;
    const stageRect = stage.getBoundingClientRect();
    if (stageRect.width < 10 || stageRect.height < 10) return;

    const nextPorts: Record<string, Point> = {};
    for (const [key, el] of Object.entries(portElementsRef.current)) {
      if (!el) continue;
      const r = el.getBoundingClientRect();
      nextPorts[key] = {
        x: r.left - stageRect.left + r.width / 2,
        y: r.top - stageRect.top + r.height / 2,
      };
    }
    setPortMap({ width: stageRect.width, height: stageRect.height, ports: nextPorts });
  }, []);

  useLayoutEffect(() => {
    measurePorts();
    const stage = stageRef.current;
    if (!stage) return;
    const ro = new ResizeObserver(() => measurePorts());
    ro.observe(stage);
    window.addEventListener("resize", measurePorts);
    return () => {
      ro.disconnect();
      window.removeEventListener("resize", measurePorts);
    };
  }, [measurePorts, lang]);

  // Autonomous choreography clock (cycles smoothly across all 5 scenarios)
  useEffect(() => {
    if (reducedMotion) {
      setPhase(0.92);
      return;
    }
    if (paused) return;

    let rafId = 0;
    let lastNow = performance.now();

    const tick = (now: number) => {
      const dt = Math.min(64, now - lastNow);
      lastNow = now;
      elapsedRef.current += dt;

      if (elapsedRef.current >= SCENARIO_DURATION_MS) {
        elapsedRef.current = elapsedRef.current % SCENARIO_DURATION_MS;
        setScenarioIdx((prev) => (prev + 1) % SCENARIOS.length);
      }
      setPhase(elapsedRef.current / SCENARIO_DURATION_MS);
      rafId = requestAnimationFrame(tick);
    };

    rafId = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(rafId);
  }, [paused, reducedMotion]);

  const selectScenario = (idx: number) => {
    setScenarioIdx(idx);
    if (reducedMotion || paused) {
      elapsedRef.current = SCENARIO_DURATION_MS * 0.88;
      setPhase(0.88);
    } else {
      elapsedRef.current = 0;
      setPhase(0);
    }
  };

  const registerPort = (key: string) => (el: HTMLSpanElement | null) => {
    portElementsRef.current[key] = el;
  };

  // Phase windows inside each 4.6s scenario cycle
  const inBoundProgress = Math.min(1, Math.max(0, (phase - 0.04) / 0.34));
  const midActive = phase >= 0.32 && phase <= 0.88;
  const outBoundProgress = Math.min(1, Math.max(0, (phase - 0.44) / 0.36));
  const arrived = !scenario.blocked && phase >= 0.76;
  const shieldTripped = Boolean(scenario.blocked && phase >= 0.36);

  const activeStrategies = useMemo(() => new Set(scenario.legs.map((l) => l.strategy)), [scenario]);
  const activeTargets = useMemo(() => {
    const s = new Set<TargetId>();
    for (const leg of scenario.legs) {
      for (const t of leg.targets) s.add(t);
    }
    return s;
  }, [scenario]);

  const toneColor = (tone: Tone) => getToneColor(tone, isDark);

  // Static subtle mesh background curves (all source -> strategy & strategy -> target)
  const passiveCurves = useMemo(() => {
    const curves: { key: string; d: string }[] = [];
    for (const src of SOURCE_NODES) {
      const pFrom = portMap.ports[`src-${src.id}`];
      if (!pFrom) continue;
      for (const mid of STRATEGY_NODES) {
        const pTo = portMap.ports[`mid-${mid.id}-in`];
        if (!pTo) continue;
        curves.push({ key: `bg-in-${src.id}-${mid.id}`, d: makeBezier(pFrom, pTo).d });
      }
    }
    for (const mid of STRATEGY_NODES) {
      const pFrom = portMap.ports[`mid-${mid.id}-out`];
      if (!pFrom) continue;
      for (const dst of TARGET_NODES) {
        const pTo = portMap.ports[`dst-${dst.id}`];
        if (!pTo) continue;
        curves.push({ key: `bg-out-${mid.id}-${dst.id}`, d: makeBezier(pFrom, pTo).d });
      }
    }
    return curves;
  }, [portMap]);

  // Active illuminated curves + live flying packets along exact Bézier paths
  const activeVisuals = useMemo(() => {
    const paths: { key: string; d: string; color: string; dashed?: boolean }[] = [];
    const packets: {
      key: string;
      x: number;
      y: number;
      angle: number;
      color: string;
      opacity: number;
    }[] = [];
    let blockPoint: Point | null = null;

    for (const leg of scenario.legs) {
      const color = getToneColor(leg.tone, isDark);
      const pSrc = portMap.ports[`src-${leg.source}`];
      const pMidIn = portMap.ports[`mid-${leg.strategy}-in`];
      const pMidOut = portMap.ports[`mid-${leg.strategy}-out`];

      if (pSrc && pMidIn) {
        const bez = makeBezier(pSrc, pMidIn);
        paths.push({
          key: `act-in-${leg.source}-${leg.strategy}`,
          d: bez.d,
          color,
          dashed: scenario.blocked,
        });

        if (scenario.blocked) {
          // Packet stops mid-way at the Privacy Shield Gate (t = 0.68)
          const rawT = Math.min(0.68, easeInOutCubic(inBoundProgress) * 0.72);
          const pt = cubicPoint(bez.p0, bez.p1, bez.p2, bez.p3, rawT);
          const angle = cubicAngleDeg(bez.p0, bez.p1, bez.p2, bez.p3, rawT);
          blockPoint = cubicPoint(bez.p0, bez.p1, bez.p2, bez.p3, 0.68);
          if (!reducedMotion && phase > 0.04 && phase < 0.78) {
            packets.push({
              key: `pkt-block-${leg.source}`,
              x: pt.x,
              y: pt.y,
              angle,
              color,
              opacity: phase > 0.42 ? Math.max(0, 1 - (phase - 0.42) * 3) : 1,
            });
          }
        } else if (!reducedMotion) {
          const count = leg.packetCount ?? 1;
          for (let i = 0; i < count; i += 1) {
            const shifted = (phase - 0.04 - i * 0.09) / 0.34;
            if (shifted > 0 && shifted < 1) {
              const t = easeInOutCubic(shifted);
              const pt = cubicPoint(bez.p0, bez.p1, bez.p2, bez.p3, t);
              const angle = cubicAngleDeg(bez.p0, bez.p1, bez.p2, bez.p3, t);
              packets.push({
                key: `pkt-in-${leg.source}-${leg.strategy}-${i}`,
                x: pt.x,
                y: pt.y,
                angle,
                color,
                opacity:
                  shifted < 0.12 ? shifted / 0.12 : shifted > 0.88 ? (1 - shifted) / 0.12 : 1,
              });
            }
          }
        }
      }

      if (pMidOut && !scenario.blocked) {
        for (const target of leg.targets) {
          const pDst = portMap.ports[`dst-${target}`];
          if (!pDst) continue;
          const bez = makeBezier(pMidOut, pDst);
          paths.push({
            key: `act-out-${leg.strategy}-${target}`,
            d: bez.d,
            color,
          });

          if (!reducedMotion) {
            const count = leg.packetCount ?? 1;
            for (let i = 0; i < count; i += 1) {
              const shifted = (phase - 0.42 - i * 0.09) / 0.36;
              if (shifted > 0 && shifted < 1) {
                const t = easeInOutCubic(shifted);
                const pt = cubicPoint(bez.p0, bez.p1, bez.p2, bez.p3, t);
                const angle = cubicAngleDeg(bez.p0, bez.p1, bez.p2, bez.p3, t);
                packets.push({
                  key: `pkt-out-${leg.strategy}-${target}-${i}`,
                  x: pt.x,
                  y: pt.y,
                  angle,
                  color,
                  opacity:
                    shifted < 0.12 ? shifted / 0.12 : shifted > 0.88 ? (1 - shifted) / 0.12 : 1,
                });
              }
            }
          }
        }
      }
    }

    return { paths, packets, blockPoint };
  }, [scenario, portMap, phase, inBoundProgress, reducedMotion, isDark]);

  const primaryTone = scenario.legs[0]?.tone ?? "cobalt";
  const primaryHex = toneColor(primaryTone);

  return (
    <div className="workbench-shell relative overflow-hidden rounded-[28px] sm:rounded-[34px] p-4 sm:p-6">
      {/* Top Scenario Choreography Bar */}
      <div className="flex flex-wrap items-center justify-between gap-3 border-b border-[var(--hairline)] pb-3.5 sm:pb-4">
        <div className="flex flex-wrap items-center gap-1.5">
          {SCENARIOS.map((item, idx) => {
            const active = idx === scenarioIdx;
            const itemHex = toneColor(item.legs[0]?.tone ?? "cobalt");
            return (
              <button
                key={item.id}
                type="button"
                onClick={() => selectScenario(idx)}
                className={`pressable relative overflow-hidden inline-flex items-center gap-1.5 rounded-full border px-3 py-1.5 text-[11.5px] sm:text-[12px] cursor-pointer ${
                  active
                    ? "border-[var(--hairline-strong)] bg-[var(--ink)] text-[var(--bg-canvas)] font-semibold"
                    : "border-[var(--hairline)] bg-[var(--bg-canvas)] text-[var(--ink-secondary)] hover:text-[var(--ink)] font-medium"
                }`}
              >
                <span
                  className="h-1.5 w-1.5 shrink-0 rounded-full"
                  style={{ backgroundColor: itemHex }}
                />
                <span>{isZh ? item.tabZh : item.tabEn}</span>
                {active && !reducedMotion && (
                  <span
                    aria-hidden="true"
                    className="pointer-events-none absolute bottom-0 left-0 h-[2px] opacity-80"
                    style={{
                      width: `${Math.round(phase * 100)}%`,
                      backgroundColor: itemHex,
                    }}
                  />
                )}
              </button>
            );
          })}
        </div>

        <div className="flex items-center gap-2">
          <span className="hidden xl:inline rounded-full bg-[var(--bg-surface-muted)] px-2.5 py-1 font-code text-[11px] text-[var(--ink-secondary)]">
            {scenario.protocolLabel}
          </span>
          <button
            type="button"
            onClick={() => setPaused((p) => !p)}
            aria-label={
              paused
                ? isZh
                  ? "继续演示"
                  : "Resume animation"
                : isZh
                  ? "暂停演示"
                  : "Pause animation"
            }
            className="pressable inline-flex h-8 items-center gap-1.5 rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-canvas)] px-3 text-[11.5px] font-medium text-[var(--ink-secondary)] hover:text-[var(--ink)] cursor-pointer"
          >
            {paused ? (
              <svg
                width="11"
                height="11"
                viewBox="0 0 24 24"
                fill="currentColor"
                aria-hidden="true"
              >
                <polygon points="6 4 20 12 6 20 6 4" />
              </svg>
            ) : (
              <svg
                width="11"
                height="11"
                viewBox="0 0 24 24"
                fill="currentColor"
                aria-hidden="true"
              >
                <rect x="6" y="4" width="4" height="16" rx="1" />
                <rect x="14" y="4" width="4" height="16" rx="1" />
              </svg>
            )}
            <span>{paused ? (isZh ? "继续" : "Play") : isZh ? "演示中" : "Live"}</span>
          </button>
        </div>
      </div>

      {/* Live Payload Telemetry Strip */}
      <div className="mt-4 flex flex-col gap-2.5 rounded-2xl border border-[var(--hairline)] bg-[var(--bg-canvas)]/90 px-3.5 py-3 sm:flex-row sm:items-center sm:justify-between">
        <div className="flex items-center gap-2.5 min-w-0">
          {scenario.swatch ? (
            <span
              className="h-7 w-7 shrink-0 rounded-lg ring-1 ring-black/15"
              style={{ backgroundColor: scenario.swatch }}
              aria-hidden="true"
            />
          ) : (
            <span
              className="inline-flex h-7 shrink-0 items-center justify-center rounded-lg px-2 font-code text-[10.5px] font-bold"
              style={{
                backgroundColor: `${primaryHex}1c`,
                color: primaryHex,
              }}
            >
              {scenario.payloadKind === "code"
                ? "⌘C"
                : scenario.payloadKind === "url"
                  ? "URL"
                  : scenario.payloadKind === "video"
                    ? "MOV"
                    : "KEY"}
            </span>
          )}
          <div className="min-w-0">
            <div className="flex items-center gap-2 min-w-0">
              <span className="font-code text-[12.5px] font-semibold text-[var(--ink)] truncate">
                {scenario.payloadText}
              </span>
              <span className="hidden sm:inline shrink-0 text-[11px] text-[var(--ink-tertiary)]">
                · {isZh ? scenario.payloadMetaZh : scenario.payloadMetaEn}
              </span>
            </div>
            <div className="mt-0.5 text-[11.5px] text-[var(--ink-secondary)] truncate">
              {isZh ? scenario.titleZh : scenario.titleEn}
            </div>
          </div>
        </div>

        <span
          className="shrink-0 self-start sm:self-center inline-flex items-center gap-1.5 rounded-full border px-2.5 py-1 font-code text-[10.5px] font-semibold"
          style={{
            borderColor: `${primaryHex}40`,
            backgroundColor: `${primaryHex}14`,
            color: primaryHex,
          }}
        >
          <span className="h-1.5 w-1.5 rounded-full" style={{ backgroundColor: primaryHex }} />
          {scenario.cipherPreview}
        </span>
      </div>

      {/* DESKTOP MAGPIE-STYLE 3-COLUMN ROUTING TOPOLOGY STAGE */}
      <div
        ref={stageRef}
        className="relative mt-5 hidden lg:grid grid-cols-[248px_1fr_256px] items-center gap-14 py-2 min-h-[344px]"
      >
        {/* Dynamic Pixel-Exact SVG Routing Mesh + Glowing Packets */}
        {portMap.width > 0 && portMap.height > 0 && (
          <svg
            width={portMap.width}
            height={portMap.height}
            viewBox={`0 0 ${portMap.width} ${portMap.height}`}
            className="pointer-events-none absolute inset-0 overflow-visible"
            aria-hidden="true"
          >
            <defs>
              <filter id="clipnest-pkt-glow" x="-80%" y="-80%" width="260%" height="260%">
                <feGaussianBlur stdDeviation="4" result="blur" />
                <feMerge>
                  <feMergeNode in="blur" />
                  <feMergeNode in="SourceGraphic" />
                </feMerge>
              </filter>
            </defs>

            {/* Passive background topology wires */}
            {passiveCurves.map((c) => (
              <path
                key={c.key}
                d={c.d}
                fill="none"
                stroke={isDark ? "rgba(242,244,248,0.08)" : "rgba(17,19,26,0.085)"}
                strokeWidth="1.35"
              />
            ))}

            {/* Active illuminated strategy routes */}
            {activeVisuals.paths.map((p) => (
              <g key={p.key}>
                <path
                  d={p.d}
                  fill="none"
                  stroke={p.color}
                  strokeOpacity={isDark ? 0.22 : 0.16}
                  strokeWidth="6"
                  strokeLinecap="round"
                />
                <path
                  d={p.d}
                  fill="none"
                  stroke={p.color}
                  strokeWidth="2.1"
                  strokeLinecap="round"
                  strokeDasharray={p.dashed ? "5 6" : "8 7"}
                  className={reducedMotion ? undefined : "router-wire-flow"}
                />
              </g>
            ))}

            {/* Flying glowing optical packets */}
            {activeVisuals.packets.map((pkt) => (
              <g
                key={pkt.key}
                transform={`translate(${pkt.x.toFixed(1)}, ${pkt.y.toFixed(1)}) rotate(${pkt.angle.toFixed(1)})`}
                opacity={pkt.opacity}
              >
                <rect
                  x="-11"
                  y="-3.5"
                  width="22"
                  height="7"
                  rx="3.5"
                  fill={pkt.color}
                  filter="url(#clipnest-pkt-glow)"
                />
                <rect
                  x="-6"
                  y="-1.7"
                  width="12"
                  height="3.4"
                  rx="1.7"
                  fill="#ffffff"
                  opacity="0.92"
                />
              </g>
            ))}

            {/* Privacy Shield Interception Gate Marker */}
            {scenario.blocked && activeVisuals.blockPoint && (
              <g
                transform={`translate(${activeVisuals.blockPoint.x.toFixed(1)}, ${activeVisuals.blockPoint.y.toFixed(1)})`}
                opacity={shieldTripped ? 1 : 0.45}
              >
                {shieldTripped && !reducedMotion && (
                  <circle
                    r="20"
                    fill="none"
                    stroke={toneColor("crimson")}
                    strokeWidth="1.5"
                    opacity="0.35"
                    className="router-pulse-ring"
                  />
                )}
                <circle
                  r="14"
                  fill={isDark ? "#1a1114" : "#fff5f5"}
                  stroke={toneColor("crimson")}
                  strokeWidth="2"
                />
                <path
                  d="M -4 -4 L 4 4 M 4 -4 L -4 4"
                  stroke={toneColor("crimson")}
                  strokeWidth="2.2"
                  strokeLinecap="round"
                />
              </g>
            )}
          </svg>
        )}

        {/* COLUMN 1: Source Devices */}
        <div className="relative z-10 flex flex-col gap-3.5">
          <div className="px-1 font-code text-[10.5px] font-semibold uppercase tracking-[0.08em] text-[var(--ink-tertiary)]">
            {isZh ? "发起端 · ORIGIN" : "ORIGIN DEVICES"}
          </div>
          {SOURCE_NODES.map((node) => {
            const isActive = scenario.origin === node.id;
            return (
              <div
                key={node.id}
                className="relative rounded-2xl border px-3.5 py-3 transition-all duration-300"
                style={{
                  backgroundColor: isActive ? "var(--bg-surface)" : "var(--bg-canvas)",
                  borderColor: isActive ? primaryHex : "var(--hairline)",
                  boxShadow: isActive ? `0 12px 30px -16px ${TONE_HEX[primaryTone].glow}` : "none",
                  opacity: isActive ? 1 : 0.62,
                }}
              >
                <div className="flex items-center gap-2.5">
                  <span
                    className="inline-flex h-8 w-8 shrink-0 items-center justify-center rounded-xl border"
                    style={{
                      borderColor: isActive ? `${primaryHex}45` : "var(--hairline)",
                      backgroundColor: isActive ? `${primaryHex}14` : "var(--bg-surface-muted)",
                    }}
                  >
                    <DeviceGlyph kind={node.icon} active={isActive} />
                  </span>
                  <div className="min-w-0 flex-1">
                    <div className="flex items-center justify-between gap-1.5">
                      <span className="text-[13px] font-bold text-[var(--ink)] truncate">
                        {isZh ? node.nameZh : node.nameEn}
                      </span>
                      {isActive && (
                        <span
                          className="shrink-0 rounded-full px-2 py-0.5 font-code text-[9.5px] font-bold"
                          style={{
                            backgroundColor: `${primaryHex}1c`,
                            color: primaryHex,
                          }}
                        >
                          {isZh ? scenario.originActionZh : scenario.originActionEn}
                        </span>
                      )}
                    </div>
                    <div className="mt-0.5 text-[11px] text-[var(--ink-secondary)] truncate">
                      {isZh ? node.subZh : node.subEn}
                    </div>
                  </div>
                </div>

                {/* Right-edge optical connector port */}
                <span
                  ref={registerPort(`src-${node.id}`)}
                  className="absolute -right-[5px] top-1/2 h-2.5 w-2.5 -translate-y-1/2 rounded-full border-2 transition-colors duration-300"
                  style={{
                    backgroundColor: isActive ? primaryHex : "var(--bg-surface)",
                    borderColor: isActive ? primaryHex : "var(--hairline-strong)",
                  }}
                />
              </div>
            );
          })}
        </div>

        {/* COLUMN 2: Central ClipNest E2EE Strategy Router */}
        <div className="relative z-10 mx-auto w-full max-w-[280px] rounded-[24px] border border-[var(--hairline-strong)] bg-[var(--bg-canvas)]/95 p-3.5 shadow-sm">
          <div className="mb-3 flex items-center justify-between gap-2 px-1">
            <div className="flex items-center gap-2">
              <BrandMark size={20} variant="mark" />
              <span className="text-[12px] font-bold tracking-[-0.01em] text-[var(--ink)]">
                {isZh ? "剪存策略路由" : "ClipNest Router"}
              </span>
            </div>
            <span className="rounded-full bg-[var(--bg-surface)] border border-[var(--hairline)] px-2 py-0.5 font-code text-[9.5px] font-semibold text-[var(--ink-secondary)]">
              E2EE
            </span>
          </div>

          <div className="flex flex-col gap-2.5">
            {STRATEGY_NODES.map((st) => {
              const isUsed = !scenario.blocked && activeStrategies.has(st.id);
              const isLit = isUsed && (midActive || reducedMotion);
              const hex = toneColor(st.tone);
              const leg = scenario.legs.find((l) => l.strategy === st.id);

              return (
                <div
                  key={st.id}
                  className="relative rounded-xl border px-3 py-2.5 transition-all duration-300"
                  style={{
                    backgroundColor: isUsed ? "var(--bg-surface)" : "transparent",
                    borderColor: isLit ? hex : isUsed ? `${hex}66` : "var(--hairline)",
                    boxShadow: isLit ? `0 8px 22px -12px ${TONE_HEX[st.tone].glow}` : "none",
                    opacity: isUsed ? 1 : 0.55,
                  }}
                >
                  {/* Left-edge input port */}
                  <span
                    ref={registerPort(`mid-${st.id}-in`)}
                    className="absolute -left-[5px] top-1/2 h-2.5 w-2.5 -translate-y-1/2 rounded-full border-2 transition-colors duration-300"
                    style={{
                      backgroundColor: isLit ? hex : "var(--bg-surface)",
                      borderColor: isUsed ? hex : "var(--hairline-strong)",
                    }}
                  />

                  <div className="flex items-center gap-2.5">
                    <span
                      className="inline-flex h-7 w-7 shrink-0 items-center justify-center rounded-lg"
                      style={{
                        backgroundColor: `${hex}16`,
                      }}
                    >
                      <StrategyGlyph id={st.id} color={hex} />
                    </span>
                    <div className="min-w-0 flex-1">
                      <div className="flex items-center justify-between gap-1">
                        <span className="text-[12.5px] font-bold text-[var(--ink)] truncate">
                          {isZh ? st.nameZh : st.nameEn}
                        </span>
                        {isUsed && leg && (
                          <span
                            className="shrink-0 rounded-full px-1.5 py-0.5 font-code text-[9.5px] font-bold"
                            style={{
                              backgroundColor: `${hex}1c`,
                              color: hex,
                            }}
                          >
                            {leg.latencyLabel}
                          </span>
                        )}
                      </div>
                      <div className="font-code text-[10px] text-[var(--ink-secondary)] truncate">
                        {isZh ? st.subZh : st.subEn}
                      </div>
                    </div>
                  </div>

                  {/* Right-edge output port */}
                  <span
                    ref={registerPort(`mid-${st.id}-out`)}
                    className="absolute -right-[5px] top-1/2 h-2.5 w-2.5 -translate-y-1/2 rounded-full border-2 transition-colors duration-300"
                    style={{
                      backgroundColor: isLit ? hex : "var(--bg-surface)",
                      borderColor: isUsed ? hex : "var(--hairline-strong)",
                    }}
                  />
                </div>
              );
            })}
          </div>

          {/* Privacy Shield Footer Status inside Central Router */}
          <div
            className="mt-3 flex items-center justify-between gap-2 rounded-xl border px-2.5 py-1.5 font-code text-[10px] transition-colors duration-300"
            style={{
              borderColor: shieldTripped ? `${toneColor("crimson")}66` : "var(--hairline)",
              backgroundColor: shieldTripped ? `${toneColor("crimson")}14` : "var(--bg-surface)",
              color: shieldTripped ? toneColor("crimson") : "var(--ink-secondary)",
            }}
          >
            <span>
              {shieldTripped
                ? isZh
                  ? scenario.blockReasonZh
                  : scenario.blockReasonEn
                : isZh
                  ? "UUID 幂等去重 · 零明文中继"
                  : "UUID Dedup · Zero Plaintext"}
            </span>
            <span className="font-bold">{shieldTripped ? "STOP" : "OK"}</span>
          </div>
        </div>

        {/* COLUMN 3: Destination Devices */}
        <div className="relative z-10 flex flex-col gap-3.5">
          <div className="px-1 font-code text-[10.5px] font-semibold uppercase tracking-[0.08em] text-[var(--ink-tertiary)]">
            {isZh ? "接收端 · TARGETS" : "TARGET SURFACES"}
          </div>
          {TARGET_NODES.map((node) => {
            const receipt = scenario.targetReceipts[node.id];
            const isTargeted = activeTargets.has(node.id);
            const isHit = isTargeted && (arrived || reducedMotion);
            const receiptHex = receipt ? toneColor(receipt.tone) : primaryHex;

            return (
              <div
                key={node.id}
                className="relative rounded-2xl border px-3.5 py-3 transition-all duration-300"
                style={{
                  backgroundColor: isHit ? "var(--bg-surface)" : "var(--bg-canvas)",
                  borderColor: isHit
                    ? receiptHex
                    : isTargeted
                      ? `${receiptHex}55`
                      : "var(--hairline)",
                  boxShadow:
                    isHit && receipt ? `0 12px 30px -16px ${TONE_HEX[receipt.tone].glow}` : "none",
                  opacity: isTargeted ? 1 : 0.45,
                }}
              >
                {/* Left-edge receiver port */}
                <span
                  ref={registerPort(`dst-${node.id}`)}
                  className="absolute -left-[5px] top-1/2 h-2.5 w-2.5 -translate-y-1/2 rounded-full border-2 transition-colors duration-300"
                  style={{
                    backgroundColor: isHit ? receiptHex : "var(--bg-surface)",
                    borderColor: isTargeted ? receiptHex : "var(--hairline-strong)",
                  }}
                />

                <div className="flex items-center gap-2.5">
                  <span
                    className="inline-flex h-8 w-8 shrink-0 items-center justify-center rounded-xl border"
                    style={{
                      borderColor: isHit ? `${receiptHex}45` : "var(--hairline)",
                      backgroundColor: isHit ? `${receiptHex}16` : "var(--bg-surface-muted)",
                    }}
                  >
                    <DeviceGlyph kind={node.icon} active={isHit} />
                  </span>

                  <div className="min-w-0 flex-1">
                    <div className="flex items-center justify-between gap-1.5">
                      <span className="text-[13px] font-bold text-[var(--ink)] truncate">
                        {isZh ? node.nameZh : node.nameEn}
                      </span>
                      {receipt && (
                        <span
                          className="shrink-0 rounded-full px-2 py-0.5 font-code text-[9.5px] font-bold transition-opacity duration-200"
                          style={{
                            backgroundColor: `${receiptHex}1c`,
                            color: receiptHex,
                            opacity: isHit ? 1 : 0.4,
                          }}
                        >
                          {isHit ? `✓ ${receipt.ms}` : "…"}
                        </span>
                      )}
                    </div>
                    <div className="mt-0.5 text-[11px] text-[var(--ink-secondary)] truncate">
                      {isHit && receipt
                        ? isZh
                          ? receipt.zh
                          : receipt.en
                        : isZh
                          ? node.subZh
                          : node.subEn}
                    </div>
                  </div>
                </div>
              </div>
            );
          })}
        </div>
      </div>

      {/* MOBILE / TABLET VERTICAL ANIMATED ROUTING PIPELINE (< lg) */}
      <div className="mt-4 flex flex-col gap-3 lg:hidden">
        {/* Origin */}
        {(() => {
          const srcNode = SOURCE_NODES.find((n) => n.id === scenario.origin) ?? SOURCE_NODES[0];
          return (
            <div
              className="rounded-2xl border bg-[var(--bg-canvas)] p-3.5"
              style={{ borderColor: primaryHex }}
            >
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <DeviceGlyph kind={srcNode.icon} active />
                  <span className="text-[13px] font-bold text-[var(--ink)]">
                    {isZh ? srcNode.nameZh : srcNode.nameEn}
                  </span>
                </div>
                <span
                  className="rounded-full px-2 py-0.5 font-code text-[10px] font-bold"
                  style={{ backgroundColor: `${primaryHex}1c`, color: primaryHex }}
                >
                  {isZh ? scenario.originActionZh : scenario.originActionEn}
                </span>
              </div>
            </div>
          );
        })()}

        {/* Vertical Optical Flow Connector */}
        <div className="flex items-center justify-center py-0.5" aria-hidden="true">
          <div
            className="relative h-7 w-[2px] rounded-full"
            style={{ backgroundColor: `${primaryHex}40` }}
          >
            {!reducedMotion && (
              <span
                className="absolute left-1/2 -translate-x-1/2 h-3 w-1.5 rounded-full"
                style={{
                  backgroundColor: primaryHex,
                  top: `${Math.round(inBoundProgress * 65)}%`,
                }}
              />
            )}
          </div>
        </div>

        {/* Active Strategy Pill(s) */}
        <div className="rounded-2xl border border-[var(--hairline-strong)] bg-[var(--bg-canvas)] p-3">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2">
              <BrandMark size={18} variant="mark" />
              <span className="text-[12px] font-bold text-[var(--ink)]">
                {isZh ? "剪存策略路由" : "ClipNest Router"}
              </span>
            </div>
            {scenario.blocked ? (
              <span
                className="rounded-full px-2.5 py-0.5 font-code text-[10.5px] font-bold"
                style={{
                  backgroundColor: `${toneColor("crimson")}18`,
                  color: toneColor("crimson"),
                }}
              >
                {isZh ? scenario.blockReasonZh : scenario.blockReasonEn}
              </span>
            ) : (
              <div className="flex flex-wrap gap-1.5">
                {scenario.legs.map((leg) => {
                  const st = STRATEGY_NODES.find((s) => s.id === leg.strategy)!;
                  const hex = toneColor(leg.tone);
                  return (
                    <span
                      key={leg.strategy}
                      className="inline-flex items-center gap-1 rounded-full px-2.5 py-0.5 font-code text-[10.5px] font-semibold"
                      style={{ backgroundColor: `${hex}1a`, color: hex }}
                    >
                      {isZh ? st.nameZh : st.nameEn} · {leg.latencyLabel}
                    </span>
                  );
                })}
              </div>
            )}
          </div>
        </div>

        {/* Destinations (hidden when blocked by privacy shield) */}
        {!scenario.blocked && (
          <>
            <div className="flex items-center justify-center py-0.5" aria-hidden="true">
              <div
                className="relative h-7 w-[2px] rounded-full"
                style={{ backgroundColor: `${primaryHex}40` }}
              >
                {!reducedMotion && (
                  <span
                    className="absolute left-1/2 -translate-x-1/2 h-3 w-1.5 rounded-full"
                    style={{
                      backgroundColor: primaryHex,
                      top: `${Math.round(outBoundProgress * 65)}%`,
                    }}
                  />
                )}
              </div>
            </div>

            <div className="grid grid-cols-1 sm:grid-cols-3 gap-2">
              {TARGET_NODES.filter((n) => activeTargets.has(n.id)).map((node) => {
                const receipt = scenario.targetReceipts[node.id];
                const hex = receipt ? toneColor(receipt.tone) : primaryHex;
                return (
                  <div
                    key={node.id}
                    className="rounded-2xl border bg-[var(--bg-canvas)] p-3"
                    style={{ borderColor: arrived ? hex : "var(--hairline)" }}
                  >
                    <div className="flex items-center justify-between gap-1.5">
                      <span className="text-[12.5px] font-bold text-[var(--ink)]">
                        {isZh ? node.nameZh : node.nameEn}
                      </span>
                      {receipt && (
                        <span
                          className="rounded-full px-2 py-0.5 font-code text-[10px] font-bold"
                          style={{ backgroundColor: `${hex}1a`, color: hex }}
                        >
                          ✓ {receipt.ms}
                        </span>
                      )}
                    </div>
                    {receipt && (
                      <div className="mt-1 text-[11px] text-[var(--ink-secondary)]">
                        {isZh ? receipt.zh : receipt.en}
                      </div>
                    )}
                  </div>
                );
              })}
            </div>
          </>
        )}
      </div>

      {/* Bottom Narrative Explanation Footer */}
      <div className="mt-4 flex flex-wrap items-center justify-between gap-2 border-t border-[var(--hairline)] pt-3 text-[12px] text-[var(--ink-secondary)]">
        <span className="flex items-center gap-2 min-w-0">
          <span className="h-2 w-2 shrink-0 rounded-full" style={{ backgroundColor: primaryHex }} />
          <span className="font-semibold text-[var(--ink)] shrink-0">
            {isZh ? scenario.badgeZh : scenario.badgeEn}
          </span>
          <span className="hidden sm:inline text-[var(--ink-tertiary)]">·</span>
          <span className="truncate">{isZh ? scenario.descZh : scenario.descEn}</span>
        </span>
        <span className="shrink-0 font-code text-[11px] text-[var(--ink-tertiary)]">
          {scenarioIdx + 1} / {SCENARIOS.length}
        </span>
      </div>
    </div>
  );
}
