import { useCallback, useEffect, useRef, useState } from "react";
import { useApp } from "../lib/appContext.tsx";

interface RaceTrack {
  id: string;
  nameZh: string;
  nameEn: string;
  targetMs: number;
  maxMs: number;
  barClass: string;
  badgeClass: string;
  phaseRunningZh: string;
  phaseRunningEn: string;
  phaseDoneZh: string;
  phaseDoneEn: string;
}

const MAX_MS = 2800;
const RACE_DURATION_MS = 6400;
const TIME_CURVE_EXPONENT = 1.55;
const AUTO_PLAY_DELAY_MS = 160;

const TRACKS: RaceTrack[] = [
  {
    id: "lan",
    nameZh: "剪存 · LAN 局域网直连（Bonjour）",
    nameEn: "ClipNest · Bonjour LAN Direct",
    targetMs: 18,
    maxMs: MAX_MS,
    barClass: "bg-[var(--mint)]",
    badgeClass: "bg-[var(--mint-soft)] text-[var(--mint)]",
    phaseRunningZh: "复制瞬间局域网直推…",
    phaseRunningEn: "Pushing over local Wi-Fi…",
    phaseDoneZh: "18 ms 落库 · 粘贴零等待",
    phaseDoneEn: "18 ms cached · Instant paste",
  },
  {
    id: "relay",
    nameZh: "剪存 · 5G 零知识加密中继（Cloudflare DO）",
    nameEn: "ClipNest · 5G E2EE Relay (Cloudflare DO)",
    targetMs: 118,
    maxMs: MAX_MS,
    barClass: "bg-[var(--action)]",
    badgeClass: "bg-[var(--soft)] text-[var(--action)]",
    phaseRunningZh: "AES-256-GCM 密文直达边缘节点…",
    phaseRunningEn: "Routing AES-256-GCM via Edge…",
    phaseDoneZh: "118 ms 到达 · 跨网同样跟手",
    phaseDoneEn: "118 ms delivered · Smooth on 5G",
  },
  {
    id: "handoff",
    nameZh: "传统通用剪贴板（Apple Handoff）",
    nameEn: "Standard Universal Clipboard (Handoff)",
    targetMs: MAX_MS,
    maxMs: MAX_MS,
    barClass: "bg-[var(--ink-tertiary)]/55",
    badgeClass: "bg-[var(--bg-surface-muted)] text-[var(--ink-secondary)]",
    phaseRunningZh: "粘贴时蓝牙发现 → AWDL 握手转圈中…",
    phaseRunningEn: "Bluetooth discovery → AWDL handshake spinner…",
    phaseDoneZh: "2,800 ms（常遇超时或粘贴空白）",
    phaseDoneEn: "2,800 ms (frequent timeouts)",
  },
];

export function LatencyRace() {
  const { lang } = useApp();
  const isZh = lang === "zh";

  const [elapsedMs, setElapsedMs] = useState(0);
  const [running, setRunning] = useState(false);
  const containerRef = useRef<HTMLDivElement | null>(null);
  const rafRef = useRef<number | null>(null);
  const startDelayRef = useRef<number | null>(null);
  const hasTriggeredInViewRef = useRef(false);

  const clearScheduled = useCallback(() => {
    if (startDelayRef.current !== null) {
      window.clearTimeout(startDelayRef.current);
      startDelayRef.current = null;
    }
    if (rafRef.current !== null) {
      cancelAnimationFrame(rafRef.current);
      rafRef.current = null;
    }
  }, []);

  const startRace = useCallback(() => {
    clearScheduled();

    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) {
      setElapsedMs(MAX_MS);
      setRunning(false);
      return;
    }

    setRunning(true);
    setElapsedMs(0);
    const start = performance.now();

    const tick = (now: number) => {
      const progress = Math.min(1, (now - start) / RACE_DURATION_MS);
      const simulatedMs =
        progress >= 1 ? MAX_MS : Math.round(MAX_MS * Math.pow(progress, TIME_CURVE_EXPONENT));

      setElapsedMs(simulatedMs);

      if (progress < 1) {
        rafRef.current = requestAnimationFrame(tick);
      } else {
        setRunning(false);
        rafRef.current = null;
      }
    };

    rafRef.current = requestAnimationFrame(tick);
  }, [clearScheduled]);

  useEffect(() => {
    const node = containerRef.current;
    if (!node) return;

    if (
      window.matchMedia("(prefers-reduced-motion: reduce)").matches ||
      typeof IntersectionObserver === "undefined"
    ) {
      setElapsedMs(MAX_MS);
      setRunning(false);
      return;
    }

    const observer = new IntersectionObserver(
      (entries) => {
        const entry = entries[0];
        if (!entry) return;

        if (entry.intersectionRatio >= 0.3) {
          if (!hasTriggeredInViewRef.current) {
            hasTriggeredInViewRef.current = true;
            clearScheduled();
            startDelayRef.current = window.setTimeout(() => {
              startDelayRef.current = null;
              startRace();
            }, AUTO_PLAY_DELAY_MS);
          }
        } else if (!entry.isIntersecting) {
          hasTriggeredInViewRef.current = false;
          clearScheduled();
          setRunning(false);
          setElapsedMs(0);
        }
      },
      { threshold: [0, 0.3] },
    );

    observer.observe(node);

    return () => {
      observer.disconnect();
      clearScheduled();
    };
  }, [clearScheduled, startRace]);

  return (
    <div ref={containerRef} className="surface-card rounded-[26px] sm:rounded-[30px] p-5 sm:p-8">
      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div className="max-w-xl">
          <p className="m-0 font-code text-[12px] font-semibold uppercase tracking-[0.08em] text-[var(--action)]">
            {isZh ? "PUSH-FIRST VS PULL-ON-PASTE" : "PUSH-FIRST VS PULL-ON-PASTE"}
          </p>
          <h2 className="mt-2 text-[22px] sm:text-[30px] font-bold tracking-[-0.025em] text-[var(--ink)]">
            {isZh ? "为什么剪存粘贴时从不转圈？" : "Why ClipNest never shows a paste spinner."}
          </h2>
          <p className="mt-2 mb-0 text-[14px] sm:text-[15px] leading-[1.65] text-[var(--ink-secondary)]">
            {isZh
              ? "Handoff 等你按下粘贴才临时握手拉取；剪存在你复制的瞬间就把密文推送并预缓存到对端。"
              : "Handoff waits until you paste to discover and fetch over Bluetooth/AWDL. ClipNest pushes encrypted frames the instant you copy."}
          </p>
        </div>

        <button
          type="button"
          onClick={startRace}
          className="pressable inline-flex h-10 shrink-0 items-center justify-center gap-2 rounded-full bg-[var(--ink)] px-4.5 text-[13px] font-semibold text-[var(--bg-canvas)] hover:opacity-90 cursor-pointer"
        >
          <svg width="13" height="13" viewBox="0 0 24 24" fill="currentColor" aria-hidden="true">
            <polygon points="6 4 20 12 6 20 6 4" />
          </svg>
          <span>
            {running
              ? isZh
                ? "正在测速对比…"
                : "Running race…"
              : isZh
                ? "重放 ⌘C → 粘贴 耗时对比"
                : "Replay Copy → Paste Race"}
          </span>
        </button>
      </div>

      <div className="mt-7 space-y-5">
        {TRACKS.map((track) => {
          const current = Math.min(elapsedMs, track.targetMs);
          const done = elapsedMs >= track.targetMs;
          const idle = !running && elapsedMs === 0;
          // Visual width emphasizes real speed difference while keeping fast bars clearly readable
          const visualMaxPct = track.id === "lan" ? 14 : track.id === "relay" ? 28 : 100;
          const progressRatio = track.targetMs > 0 ? current / track.targetMs : 1;
          const barWidth =
            current === 0 ? 0 : Math.max(done ? visualMaxPct : 1.5, visualMaxPct * progressRatio);

          return (
            <div key={track.id}>
              <div className="flex flex-wrap items-center justify-between gap-2 text-[13px] sm:text-[14px]">
                <span className="font-semibold text-[var(--ink)]">
                  {isZh ? track.nameZh : track.nameEn}
                </span>
                <div className="flex items-center gap-2">
                  <span className="inline-flex items-center gap-1.5 text-[12px] text-[var(--ink-secondary)]">
                    {track.id === "handoff" && running && !done ? (
                      <svg
                        className="h-3 w-3 shrink-0 motion-safe:animate-spin text-[var(--ink-tertiary)]"
                        viewBox="0 0 24 24"
                        fill="none"
                        aria-hidden="true"
                      >
                        <circle
                          className="opacity-25"
                          cx="12"
                          cy="12"
                          r="10"
                          stroke="currentColor"
                          strokeWidth="3"
                        />
                        <path
                          className="opacity-85"
                          fill="currentColor"
                          d="M4 12a8 8 0 018-8V1C5.925 1 1 5.925 1 12h3z"
                        />
                      </svg>
                    ) : null}
                    {idle
                      ? isZh
                        ? "准备对比…"
                        : "Ready…"
                      : done
                        ? isZh
                          ? track.phaseDoneZh
                          : track.phaseDoneEn
                        : isZh
                          ? track.phaseRunningZh
                          : track.phaseRunningEn}
                  </span>
                  <span
                    className={`rounded-full px-2.5 py-0.5 font-code text-[11.5px] font-bold ${track.badgeClass}`}
                  >
                    {current.toLocaleString()} ms
                  </span>
                </div>
              </div>

              <div className="mt-2 h-2.5 w-full overflow-hidden rounded-full bg-[var(--bg-surface-muted)]">
                <div
                  className={`h-full rounded-full ${track.barClass}`}
                  style={{
                    width: `${barWidth}%`,
                    transition: running ? "none" : "width 280ms var(--ease-out)",
                  }}
                />
              </div>
            </div>
          );
        })}
      </div>
    </div>
  );
}
