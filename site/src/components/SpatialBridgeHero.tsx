import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { useApp } from "../lib/appContext.tsx";
import { BrandMark } from "./BrandMark.tsx";

type SourceId = "mac-pro" | "windows-pc" | "iphone";
type StrategyId = "lan" | "relay" | "icloud";
type TargetId = "dst-apple" | "dst-android" | "dst-harmony";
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
  origin: SourceId;
  originActionZh: string;
  originActionEn: string;
  blocked?: boolean;
  blockReasonZh?: string;
  blockReasonEn?: string;
  legs: RouteLeg[];
  targetReceipts: Partial<Record<TargetId, { zh: string; en: string; ms: string; tone: Tone }>>;
}

const SCENARIO_DURATION_MS = 4600;

/* Vercel DESIGN.md semantic status accents */
const TONE_HEX: Record<Tone, { light: string; dark: string; glowLight: string; glowDark: string }> =
  {
    mint: {
      light: "#067a6e",
      dark: "#50e3c2",
      glowLight: "rgba(6, 122, 110, 0.24)",
      glowDark: "rgba(80, 227, 194, 0.28)",
    },
    cobalt: {
      light: "#0072f5",
      dark: "#52aeff",
      glowLight: "rgba(0, 114, 245, 0.26)",
      glowDark: "rgba(82, 174, 255, 0.3)",
    },
    amber: {
      light: "#ab570a",
      dark: "#f5a623",
      glowLight: "rgba(171, 87, 10, 0.24)",
      glowDark: "rgba(245, 166, 35, 0.28)",
    },
    crimson: {
      light: "#e5484d",
      dark: "#ff6166",
      glowLight: "rgba(229, 72, 77, 0.24)",
      glowDark: "rgba(255, 97, 102, 0.28)",
    },
  };

function getToneColor(tone: Tone, isDark: boolean): string {
  return isDark ? TONE_HEX[tone].dark : TONE_HEX[tone].light;
}

function getToneGlow(tone: Tone, isDark: boolean): string {
  return isDark ? TONE_HEX[tone].glowDark : TONE_HEX[tone].glowLight;
}

const SCENARIOS: Scenario[] = [
  {
    id: "lan-mesh",
    origin: "mac-pro",
    originActionZh: "⌘C 自动捕获",
    originActionEn: "⌘C Captured",
    legs: [
      {
        source: "mac-pro",
        strategy: "lan",
        targets: ["dst-apple", "dst-android", "dst-harmony"],
        tone: "mint",
        latencyLabel: "18 ms",
        packetCount: 1,
      },
    ],
    targetReceipts: {
      "dst-apple": { zh: "已写入剪贴板", en: "Pasteboard ready", ms: "18 ms", tone: "mint" },
      "dst-android": { zh: "局域网直达", en: "LAN direct", ms: "21 ms", tone: "mint" },
      "dst-harmony": { zh: "PasteButton 就绪", en: "PasteButton ready", ms: "22 ms", tone: "mint" },
    },
  },
  {
    id: "hybrid-fanout",
    origin: "windows-pc",
    originActionZh: "Ctrl+C 复制链接",
    originActionEn: "Ctrl+C Link",
    legs: [
      {
        source: "windows-pc",
        strategy: "lan",
        targets: ["dst-apple"],
        tone: "mint",
        latencyLabel: "16 ms",
        packetCount: 1,
      },
      {
        source: "windows-pc",
        strategy: "relay",
        targets: ["dst-android", "dst-harmony"],
        tone: "cobalt",
        latencyLabel: "112 ms",
        packetCount: 1,
      },
    ],
    targetReceipts: {
      "dst-apple": { zh: "Mac / iPhone 秒达", en: "Apple synced", ms: "16 ms", tone: "mint" },
      "dst-android": { zh: "5G 中继秒达", en: "5G Relay hit", ms: "112 ms", tone: "cobalt" },
      "dst-harmony": { zh: "跨网密文送达", en: "Relay delivered", ms: "118 ms", tone: "cobalt" },
    },
  },
  {
    id: "media-blob",
    origin: "iphone",
    originActionZh: "分享菜单发视频",
    originActionEn: "Share Video",
    legs: [
      {
        source: "iphone",
        strategy: "relay",
        targets: ["dst-android", "dst-harmony"],
        tone: "cobalt",
        latencyLabel: "96 ms 缩略图",
        packetCount: 3,
      },
    ],
    targetReceipts: {
      "dst-android": { zh: "已解密可预览", en: "Decrypted ready", ms: "Blob ✓", tone: "cobalt" },
      "dst-harmony": { zh: "已解密入库", en: "Decrypted saved", ms: "Blob ✓", tone: "cobalt" },
    },
  },
  {
    id: "privacy-shield",
    origin: "windows-pc",
    originActionZh: "1Password 密码",
    originActionEn: "1Password Copy",
    blocked: true,
    blockReasonZh: "已本地拦截 · 0 字节离机",
    blockReasonEn: "Blocked locally · 0 B sent",
    legs: [
      {
        source: "windows-pc",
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
    origin: "mac-pro",
    originActionZh: "⌘C 置顶收藏",
    originActionEn: "⌘C & Pinned",
    legs: [
      {
        source: "mac-pro",
        strategy: "relay",
        targets: ["dst-android", "dst-harmony"],
        tone: "cobalt",
        latencyLabel: "跨端实时推",
        packetCount: 1,
      },
      {
        source: "mac-pro",
        strategy: "icloud",
        targets: ["dst-apple"],
        tone: "amber",
        latencyLabel: "CloudKit",
        packetCount: 1,
      },
    ],
    targetReceipts: {
      "dst-apple": { zh: "iCloud 历史归档", en: "iCloud archived", ms: "iCloud ✓", tone: "amber" },
      "dst-android": { zh: "磁贴一键拉取", en: "Tile synced", ms: "108 ms", tone: "cobalt" },
      "dst-harmony": { zh: "鸿蒙端已同步", en: "Harmony synced", ms: "115 ms", tone: "cobalt" },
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
    id: "windows-pc",
    nameZh: "Windows PC",
    nameEn: "Windows PC",
    subZh: "MyGo · Ctrl+C 托盘监听",
    subEn: "MyGo · Tray listener",
    icon: "desktop",
  },
  {
    id: "iphone",
    nameZh: "iPhone",
    nameEn: "iPhone",
    subZh: "小组件 · 分享 · 控制中心",
    subEn: "Widget · Share · Control Center",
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
    subZh: "mDNS + TLS · 10–50ms",
    subEn: "mDNS + TLS · 10–50ms",
    tone: "mint",
  },
  {
    id: "relay",
    nameZh: "CF 零知识中继",
    nameEn: "CF E2EE Relay",
    subZh: "Workers + DO · 全端通用",
    subEn: "Workers + DO · All OS",
    tone: "cobalt",
  },
  {
    id: "icloud",
    nameZh: "iCloud 实时与归档",
    nameEn: "iCloud KVS & Archive",
    subZh: "KVS 实时 + CloudKit 归档",
    subEn: "KVS Realtime + CloudKit",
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
    id: "dst-apple",
    nameZh: "iPhone / iPad",
    nameEn: "iPhone / iPad",
    subZh: "大爆炸分词 · 小组件 · iCloud",
    subEn: "Big Bang · Widget · iCloud",
    icon: "tablet",
  },
  {
    id: "dst-android",
    nameZh: "Android",
    nameEn: "Android",
    subZh: "快捷磁贴 · 分享 · 后台服务",
    subEn: "Quick Tile · Share · Service",
    icon: "phone",
  },
  {
    id: "dst-harmony",
    nameZh: "HarmonyOS NEXT",
    nameEn: "HarmonyOS NEXT",
    subZh: "PasteButton 安全控件 · 原生",
    subEn: "PasteButton · Native ArkUI",
    icon: "phone",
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
  const [animatedPhase, setAnimatedPhase] = useState(0);
  const [reducedMotion, setReducedMotion] = useState(false);
  const phase = reducedMotion ? 0.92 : animatedPhase;

  const heroRef = useRef<HTMLDivElement | null>(null);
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

  useEffect(() => {
    const hero = heroRef.current;
    if (reducedMotion || !hero) return;

    let isInViewport = false;
    let rafId: number | null = null;
    let lastNow: number | null = null;

    const stopAnimation = () => {
      if (rafId !== null) cancelAnimationFrame(rafId);
      rafId = null;
      lastNow = null;
    };

    const tick = (now: number) => {
      rafId = null;
      if (!isInViewport || document.hidden) {
        stopAnimation();
        return;
      }

      if (lastNow !== null) elapsedRef.current += Math.min(64, now - lastNow);
      lastNow = now;

      if (elapsedRef.current >= SCENARIO_DURATION_MS) {
        elapsedRef.current = elapsedRef.current % SCENARIO_DURATION_MS;
        setScenarioIdx((prev) => (prev + 1) % SCENARIOS.length);
      }
      setAnimatedPhase(elapsedRef.current / SCENARIO_DURATION_MS);
      rafId = requestAnimationFrame(tick);
    };

    const syncAnimation = () => {
      if (!isInViewport || document.hidden) {
        stopAnimation();
      } else if (rafId === null) {
        rafId = requestAnimationFrame(tick);
      }
    };

    const observer = new IntersectionObserver((entries) => {
      const entry = entries.at(-1);
      if (!entry) return;
      isInViewport = entry.isIntersecting;
      syncAnimation();
    });
    observer.observe(hero);
    document.addEventListener("visibilitychange", syncAnimation);
    return () => {
      isInViewport = false;
      observer.disconnect();
      document.removeEventListener("visibilitychange", syncAnimation);
      stopAnimation();
    };
  }, [reducedMotion]);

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
  const toneGlow = (tone: Tone) => getToneGlow(tone, isDark);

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
    <div ref={heroRef} className="relative">
      {/* DESKTOP 3-COLUMN ROUTING TOPOLOGY STAGE (blended seamlessly into page background) */}
      <div
        ref={stageRef}
        className="relative hidden lg:grid grid-cols-[268px_1fr_268px] items-center gap-10 xl:gap-14 py-2 min-h-[344px]"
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
                stroke={isDark ? "rgba(255,255,255,0.09)" : "rgba(0,0,0,0.09)"}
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
                  strokeOpacity={isDark ? 0.2 : 0.14}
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
                  fill={isDark ? "#140a0b" : "#fff5f5"}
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
          <div className="px-1 font-code text-[10.5px] font-medium uppercase tracking-[0.08em] text-[var(--ink-tertiary)]">
            {isZh ? "发起端 · ORIGIN" : "ORIGIN DEVICES"}
          </div>
          {SOURCE_NODES.map((node) => {
            const isActive = scenario.origin === node.id;
            return (
              <div
                key={node.id}
                className="relative rounded-2xl border px-3.5 py-3 transition-all duration-300"
                style={{
                  backgroundColor: "var(--bg-surface)",
                  borderColor: isActive ? primaryHex : "var(--hairline)",
                  boxShadow: isActive
                    ? `0 12px 30px -16px ${toneGlow(primaryTone)}`
                    : "var(--shadow-card)",
                  opacity: isActive ? 1 : 0.58,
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
                      <span className="text-[13px] font-semibold text-[var(--ink)] truncate">
                        {isZh ? node.nameZh : node.nameEn}
                      </span>
                      {isActive && (
                        <span
                          className="shrink-0 rounded-full px-2 py-0.5 font-code text-[9.5px] font-semibold"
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
                    backgroundColor: isActive ? primaryHex : "var(--bg-canvas)",
                    borderColor: isActive ? primaryHex : "var(--hairline-strong)",
                  }}
                />
              </div>
            );
          })}
        </div>

        {/* COLUMN 2: Central ClipNest E2EE Strategy Router */}
        <div className="relative z-10 mx-auto w-full max-w-[280px] rounded-[20px] border border-[var(--hairline-strong)] bg-[var(--bg-surface)]/95 p-3.5 shadow-[var(--shadow-card)] backdrop-blur-sm">
          <div className="mb-3 flex items-center justify-between gap-2 px-1">
            <div className="flex items-center gap-2">
              <BrandMark size={20} variant="mark" />
              <span className="text-[12px] font-semibold tracking-[-0.01em] text-[var(--ink)]">
                {isZh ? "剪存策略路由" : "ClipNest Router"}
              </span>
            </div>
            <span className="rounded-full bg-[var(--bg-surface-muted)] border border-[var(--hairline)] px-2 py-0.5 font-code text-[9.5px] font-medium text-[var(--ink-secondary)]">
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
                    backgroundColor: isUsed
                      ? isDark
                        ? "var(--bg-surface-muted)"
                        : "var(--bg-canvas)"
                      : "transparent",
                    borderColor: isLit ? hex : isUsed ? `${hex}66` : "var(--hairline)",
                    boxShadow: isLit ? `0 8px 22px -12px ${toneGlow(st.tone)}` : "none",
                    opacity: isUsed ? 1 : 0.52,
                  }}
                >
                  {/* Left-edge input port */}
                  <span
                    ref={registerPort(`mid-${st.id}-in`)}
                    className="absolute -left-[5px] top-1/2 h-2.5 w-2.5 -translate-y-1/2 rounded-full border-2 transition-colors duration-300"
                    style={{
                      backgroundColor: isLit ? hex : "var(--bg-canvas)",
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
                        <span className="text-[12.5px] font-semibold text-[var(--ink)] truncate">
                          {isZh ? st.nameZh : st.nameEn}
                        </span>
                        {isUsed && leg && (
                          <span
                            className="shrink-0 rounded-full px-1.5 py-0.5 font-code text-[9.5px] font-semibold"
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
                      backgroundColor: isLit ? hex : "var(--bg-canvas)",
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
              backgroundColor: shieldTripped ? `${toneColor("crimson")}14` : "var(--bg-canvas)",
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
            <span className="font-semibold">{shieldTripped ? "STOP" : "OK"}</span>
          </div>
        </div>

        {/* COLUMN 3: Destination Devices */}
        <div className="relative z-10 flex flex-col gap-3.5">
          <div className="px-1 font-code text-[10.5px] font-medium uppercase tracking-[0.08em] text-[var(--ink-tertiary)]">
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
                  backgroundColor: "var(--bg-surface)",
                  borderColor: isHit
                    ? receiptHex
                    : isTargeted
                      ? `${receiptHex}55`
                      : "var(--hairline)",
                  boxShadow:
                    isHit && receipt
                      ? `0 12px 30px -16px ${toneGlow(receipt.tone)}`
                      : "var(--shadow-card)",
                  opacity: isTargeted ? 1 : 0.45,
                }}
              >
                {/* Left-edge receiver port */}
                <span
                  ref={registerPort(`dst-${node.id}`)}
                  className="absolute -left-[5px] top-1/2 h-2.5 w-2.5 -translate-y-1/2 rounded-full border-2 transition-colors duration-300"
                  style={{
                    backgroundColor: isHit ? receiptHex : "var(--bg-canvas)",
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
                      <span className="text-[13px] font-semibold text-[var(--ink)] truncate">
                        {isZh ? node.nameZh : node.nameEn}
                      </span>
                      {receipt && (
                        <span
                          className="shrink-0 rounded-full px-2 py-0.5 font-code text-[9.5px] font-semibold transition-opacity duration-200"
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
      <div className="flex flex-col gap-3 lg:hidden">
        {/* Origin */}
        {(() => {
          const srcNode = SOURCE_NODES.find((n) => n.id === scenario.origin) ?? SOURCE_NODES[0];
          return (
            <div
              className="rounded-2xl border bg-[var(--bg-surface)] p-3.5 shadow-[var(--shadow-card)]"
              style={{ borderColor: primaryHex }}
            >
              <div className="flex items-center justify-between gap-2">
                <div className="flex items-center gap-2">
                  <DeviceGlyph kind={srcNode.icon} active />
                  <span className="text-[13px] font-semibold text-[var(--ink)]">
                    {isZh ? srcNode.nameZh : srcNode.nameEn}
                  </span>
                </div>
                <span
                  className="rounded-full px-2 py-0.5 font-code text-[10px] font-semibold"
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
        <div className="rounded-2xl border border-[var(--hairline-strong)] bg-[var(--bg-surface)] p-3 shadow-[var(--shadow-card)]">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2">
              <BrandMark size={18} variant="mark" />
              <span className="text-[12px] font-semibold text-[var(--ink)]">
                {isZh ? "剪存策略路由" : "ClipNest Router"}
              </span>
            </div>
            {scenario.blocked ? (
              <span
                className="rounded-full px-2.5 py-0.5 font-code text-[10.5px] font-semibold"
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
                    className="rounded-2xl border bg-[var(--bg-surface)] p-3 shadow-[var(--shadow-card)]"
                    style={{ borderColor: arrived ? hex : "var(--hairline)" }}
                  >
                    <div className="flex items-center justify-between gap-1.5">
                      <span className="text-[12.5px] font-semibold text-[var(--ink)]">
                        {isZh ? node.nameZh : node.nameEn}
                      </span>
                      {receipt && (
                        <span
                          className="rounded-full px-2 py-0.5 font-code text-[10px] font-semibold"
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
    </div>
  );
}
