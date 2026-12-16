import { BrandMark } from "../components/BrandMark.tsx";
import { LatencyRace } from "../components/LatencyRace.tsx";
import { SiteLayout } from "../components/SiteLayout.tsx";
import { SpatialBridgeHero } from "../components/SpatialBridgeHero.tsx";
import { SITE_CONFIG, useApp } from "../lib/appContext.tsx";

export function HomePage() {
  const { lang } = useApp();
  const isZh = lang === "zh";

  const transportTiers = isZh
    ? [
        {
          tier: "01",
          name: "LAN 局域网直连",
          tech: "mDNS + TLS",
          latency: "10–50 ms",
          desc: "同 Wi-Fi 下设备点对点秒传文本与大文件，零流量不出内网，随时独立开关。",
          badgeClass: "bg-[var(--mint-soft)] text-[var(--mint)]",
        },
        {
          tier: "02",
          name: "Cloudflare 零知识中继",
          tech: "Workers + Durable Objects",
          latency: "100–300 ms",
          desc: "Mac / iOS / Windows / Android / 鸿蒙全端跨网 5G 实时接力，支持自托管中继，密文热缓存 10 分钟自动过期。",
          badgeClass: "bg-[var(--soft)] text-[var(--action)]",
        },
        {
          tier: "03",
          name: "iCloud 实时与私有归档",
          tech: "iCloud KVS + CloudKit",
          latency: "实时 + 归档",
          desc: "苹果生态端到端加密 iCloud KVS 实时同步与 CloudKit 长期历史/媒体归档，支持自定义自动清理策略与中继地址自动同步。",
          badgeClass: "bg-[var(--amber-soft)] text-[var(--amber)]",
        },
      ]
    : [
        {
          tier: "01",
          name: "LAN Direct",
          tech: "mDNS + TLS",
          latency: "10–50 ms",
          desc: "Peer-to-peer over local Wi-Fi for text and large media. Zero external traffic, toggleable anytime.",
          badgeClass: "bg-[var(--mint-soft)] text-[var(--mint)]",
        },
        {
          tier: "02",
          name: "Zero-Knowledge Relay",
          tech: "Cloudflare Workers + DO",
          latency: "100–300 ms",
          desc: "Real-time across macOS, iOS, Windows, Android & HarmonyOS over 5G/VPN via your self-hosted relay. Encrypted cache expires in 10 min.",
          badgeClass: "bg-[var(--soft)] text-[var(--action)]",
        },
        {
          tier: "03",
          name: "iCloud Realtime & Archive",
          tech: "iCloud KVS + CloudKit",
          latency: "Realtime + Archive",
          desc: "Optional Apple-ecosystem E2EE iCloud KVS realtime sync, CloudKit archive/media, configurable auto-cleanup & Relay URL sync.",
          badgeClass: "bg-[var(--amber-soft)] text-[var(--amber)]",
        },
      ];

  const pasteboardFilters = isZh
    ? [
        { name: "1Password 密码项", type: "com.agilebits.onepassword", blocked: true },
        {
          name: "系统隐藏凭据（macOS / Win）",
          type: "ConcealedType / ExcludeHistory",
          blocked: true,
        },
        { name: "同步密钥防泄露", type: "clipnest-key: 前缀自动拦截", blocked: true },
        { name: "日常文本 / 链接 / 图文视频", type: "AES-256-GCM 加密同步", blocked: false },
      ]
    : [
        { name: "1Password Secrets", type: "com.agilebits.onepassword", blocked: true },
        { name: "Concealed (macOS / Win)", type: "ConcealedType / ExcludeHistory", blocked: true },
        { name: "Sync Key Guard", type: "clipnest-key: auto-excluded", blocked: true },
        { name: "Text, URLs & Media", type: "Sealed with AES-256-GCM", blocked: false },
      ];

  const surfaces = isZh
    ? [
        {
          title: "macOS 菜单栏常驻",
          tag: "Swift 6",
          desc: "⌘C → ⌘V 后台监听、原生开机自启、顶部 LAN / Relay / iCloud 三通道胶囊与一键全通道拉取（Pull-All）。",
        },
        {
          title: "iOS & iPadOS 原生",
          tag: "Liquid Glass",
          desc: "Hero 最新卡片、大爆炸分词、iPad 分栏视图、系统分享扩展、交互小组件、控制中心与免弹窗 PasteButton。",
        },
        {
          title: "Windows 轻量托盘",
          tag: "MyGo · 零 CGO",
          desc: "原生 Win32 剪贴板事件监听、DPAPI 密钥保护与 LAN / Relay 双通道即时开关。",
        },
        {
          title: "Android 原生客户端",
          tag: "Kotlin · Compose",
          desc: "通知栏快捷磁贴、Share Sheet 图文视频分享、Keystore 加密与后台同步。",
        },
        {
          title: "鸿蒙 HarmonyOS NEXT",
          tag: "ArkTS · ArkUI",
          desc: "官方 PasteButton 安全控件免受限权限一键读取，AssetStore 硬件级托管密钥。",
        },
        {
          title: "统一零知识协议核心",
          tag: "Swift · Go · KT · TS",
          desc: "共享跨语言测试向量，PBKDF2 60 万次 + HKDF + AES-256-GCM 全端逐字节互通。",
        },
      ]
    : [
        {
          title: "macOS Menu Bar",
          tag: "Swift 6",
          desc: "Background ⌘C → ⌘V watcher, native launch-at-login, instant LAN/Relay/iCloud toggle pills & Pull-All.",
        },
        {
          title: "iOS & iPadOS Native",
          tag: "Liquid Glass",
          desc: "Hero Latest Card, Big Bang text splitting, iPad split view, Share Extension, Widgets, Control Center & PasteButton.",
        },
        {
          title: "Windows Tray App",
          tag: "MyGo · Zero CGO",
          desc: "Native Win32 clipboard listener, DPAPI key protection & instant LAN/Relay toggles.",
        },
        {
          title: "Android Native App",
          tag: "Kotlin · Compose",
          desc: "Quick Settings Tile, Share Sheet media capture, Keystore vault & background sync.",
        },
        {
          title: "HarmonyOS NEXT",
          tag: "ArkTS · ArkUI",
          desc: "Official PasteButton security control for frictionless capture + AssetStore keys.",
        },
        {
          title: "Unified E2EE Protocol",
          tag: "Swift · Go · KT · TS",
          desc: "Shared cross-language vectors: PBKDF2 600k + HKDF + AES-256-GCM byte-for-byte.",
        },
      ];

  return (
    <SiteLayout active="home">
      {/* Centered Architectural Hero + Full-Width Dual-Device Workbench */}
      <section className="desk-grid relative overflow-hidden pt-10 pb-14 sm:pt-16 sm:pb-20">
        <div
          aria-hidden="true"
          className="pointer-events-none absolute inset-x-0 top-0 -z-10 h-[560px] opacity-65 dark:opacity-40"
          style={{
            background:
              "radial-gradient(58% 48% at 50% 0%, rgba(0, 114, 245, 0.1) 0%, rgba(80, 227, 194, 0.05) 45%, transparent 100%)",
          }}
        />

        <div className="mx-auto max-w-6xl px-4 sm:px-8">
          {/* Editorial Centerpiece Header */}
          <div className="mx-auto max-w-3xl text-center">
            <div className="hero-pill inline-flex max-w-full items-center gap-2 rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-surface)] px-3.5 py-1.5 text-[12px] font-medium text-[var(--ink-secondary)] shadow-2xs">
              <span className="h-2 w-2 rounded-full bg-[var(--mint)]" />
              <span className="truncate">
                {isZh
                  ? "macOS · iOS · Windows · Android · 鸿蒙 · 全端开源 · 默认端到端加密"
                  : "macOS · iOS · Windows · Android · HarmonyOS · Open Source · E2EE"}
              </span>
            </div>

            <h1 className="hero-lead mt-5 text-[34px] font-semibold leading-[1.08] tracking-[-0.04em] text-[var(--ink)] sm:mt-6 sm:text-[50px] lg:text-[60px] lg:leading-[1.04]">
              {isZh ? (
                <>
                  把你所有设备的剪贴板，
                  <br />
                  <span className="text-[var(--ink-secondary)]">缝成同一块无缝玻璃。</span>
                </>
              ) : (
                <>
                  Every device’s clipboard,
                  <br />
                  <span className="text-[var(--ink-secondary)]">
                    fused into one instant surface.
                  </span>
                </>
              )}
            </h1>

            <p className="hero-support-1 mx-auto mt-4 max-w-2xl text-[15.5px] leading-[1.7] text-[var(--ink-secondary)] sm:mt-5 sm:text-[18px]">
              {isZh
                ? "剪存（ClipNest）打通 macOS、iOS/iPadOS、Windows、Android 与鸿蒙 HarmonyOS NEXT。复制即推送、默认 AES-256-GCM 端到端加密，局域网 10–50ms 秒传图文视频，跨网 5G 可由自托管开源 Cloudflare 中继接力，三种连接方式随时自由开关。"
                : "ClipNest bridges macOS, iOS/iPadOS, Windows, Android, and HarmonyOS NEXT under one open-source AES-256-GCM protocol. Push-first 10–50ms LAN sync, self-hosted 5G Cloudflare Relay, and optional Apple iCloud KVS/CloudKit sync—with instant per-channel toggles."}
            </p>

            {/* Primary CTAs */}
            <div className="hero-support-2 mt-7 flex flex-col items-center justify-center gap-3 sm:mt-8 sm:flex-row">
              <a
                href={SITE_CONFIG.appStoreReady ? SITE_CONFIG.appStoreUrl : SITE_CONFIG.githubUrl}
                target="_blank"
                rel="noreferrer"
                className="pressable inline-flex min-h-[50px] w-full sm:w-auto items-center justify-center gap-2.5 rounded-full bg-[var(--ink)] px-6 text-[14.5px] font-semibold text-[var(--bg-canvas)] shadow-sm hover:opacity-90 no-underline"
              >
                <svg
                  width="18"
                  height="18"
                  viewBox="0 0 24 24"
                  fill="currentColor"
                  aria-hidden="true"
                >
                  <path d="M18.71 19.5c-.83 1.24-1.71 2.45-3.05 2.47-1.34.03-1.77-.79-3.29-.79-1.53 0-2 .77-3.27.82-1.31.05-2.3-1.32-3.14-2.53C4.25 17 2.94 12.45 4.7 9.39c.87-1.52 2.43-2.48 4.12-2.51 1.28-.02 2.5.87 3.29.87.78 0 2.26-1.07 3.81-.91.65.03 2.47.26 3.64 1.98-.09.06-2.17 1.28-2.15 3.81.03 3.02 2.65 4.03 2.68 4.04-.03.07-.42 1.44-1.38 2.83M15.97 6.33c.64-.78 1.08-1.86.96-2.94-.93.04-2.06.62-2.72 1.4-.58.68-1.1 1.78-.96 2.84 1.04.08 2.08-.52 2.72-1.3z" />
                </svg>
                <span>
                  {SITE_CONFIG.appStoreReady
                    ? isZh
                      ? "在 App Store 获取剪存"
                      : "Get ClipNest on App Store"
                    : isZh
                      ? "前往 GitHub 获取源码与构建"
                      : "Explore Source & Build on GitHub"}
                </span>
              </a>

              <a
                href="/support/"
                className="pressable inline-flex min-h-[50px] w-full sm:w-auto items-center justify-center gap-2 rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-surface)] px-6 text-[14.5px] font-semibold text-[var(--ink)] hover:border-[var(--action)] no-underline"
              >
                <span>{isZh ? "三分钟配置与自托管指南" : "3-Min Setup & Self-Host"}</span>
                <svg
                  width="15"
                  height="15"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="2.2"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                  aria-hidden="true"
                >
                  <path d="M5 12h14M12 5l7 7-7 7" />
                </svg>
              </a>
            </div>
          </div>

          {/* Interactive Dual-Device Spatial Workbench */}
          <div className="hero-workbench mt-10 sm:mt-12">
            <SpatialBridgeHero />
          </div>
        </div>
      </section>

      {/* Interactive Copy -> Paste Latency Race */}
      <section className="py-10 sm:py-16">
        <div className="mx-auto max-w-6xl px-4 sm:px-8">
          <LatencyRace />
        </div>
      </section>

      {/* Asymmetric 12-Column Precision Bento Grid */}
      <section className="py-10 sm:py-16">
        <div className="mx-auto max-w-6xl px-4 sm:px-8">
          <div className="max-w-2xl">
            <p className="m-0 font-code text-[12px] font-semibold uppercase tracking-[0.08em] text-[var(--action)]">
              {isZh ? "ARCHITECTURE & CRAFT" : "ARCHITECTURE & CRAFT"}
            </p>
            <h2 className="mt-2 text-[26px] font-bold tracking-[-0.03em] text-[var(--ink)] sm:text-[38px]">
              {isZh
                ? "三层路由、数学级隐私、全系统原生态"
                : "Three transports. Zero-knowledge. Native everywhere."}
            </h2>
          </div>

          <div className="mt-8 sm:mt-10 grid gap-4 sm:gap-5 lg:grid-cols-12">
            {/* Bento A (7 cols): Three-Tier Transport Waterfall */}
            <article className="surface-card card-interactive rounded-[26px] p-5 sm:p-7 lg:col-span-7 flex flex-col justify-between">
              <div>
                <div className="font-code text-[11.5px] font-semibold uppercase tracking-[0.06em] text-[var(--action)]">
                  {isZh ? "智能多通道路由" : "ADAPTIVE 3-TIER ROUTING"}
                </div>
                <h3 className="mt-2 text-[21px] sm:text-[23px] font-bold tracking-[-0.02em] text-[var(--ink)]">
                  {isZh
                    ? "同一张网走局域网，出门 5G 自动切中继"
                    : "LAN at your desk. Encrypted Relay on the move."}
                </h3>
                <p className="mt-2 text-[14.5px] leading-[1.65] text-[var(--ink-secondary)]">
                  {isZh
                    ? "所有条目自带全局 UUID 幂等去重，哪条通道先送达就立即生效，彻底消除重复写回与回环。"
                    : "Every clip carries a global UUID for idempotent deduplication—whichever transport arrives first wins, with strict loop prevention."}
                </p>
              </div>

              <div className="mt-6 space-y-2.5">
                {transportTiers.map((t) => (
                  <div
                    key={t.tier}
                    className="flex flex-col gap-2 rounded-2xl border border-[var(--hairline)] bg-[var(--bg-canvas)] p-3.5 sm:flex-row sm:items-center sm:justify-between"
                  >
                    <div className="flex items-start gap-3 min-w-0">
                      <span className="inline-flex h-7 w-7 shrink-0 items-center justify-center rounded-lg bg-[var(--bg-surface)] border border-[var(--hairline)] font-code text-[11px] font-bold text-[var(--ink)]">
                        {t.tier}
                      </span>
                      <div className="min-w-0">
                        <div className="flex flex-wrap items-center gap-2">
                          <span className="text-[14px] font-bold text-[var(--ink)]">{t.name}</span>
                          <span className="font-code text-[11px] text-[var(--ink-tertiary)]">
                            {t.tech}
                          </span>
                        </div>
                        <p className="mt-0.5 mb-0 text-[12.5px] leading-relaxed text-[var(--ink-secondary)]">
                          {t.desc}
                        </p>
                      </div>
                    </div>
                    <span
                      className={`shrink-0 self-start sm:self-center rounded-full px-2.5 py-0.5 font-code text-[11px] font-bold ${t.badgeClass}`}
                    >
                      {t.latency}
                    </span>
                  </div>
                ))}
              </div>
            </article>

            {/* Bento B (5 cols): Password Manager Shield */}
            <article className="surface-card card-interactive rounded-[26px] p-5 sm:p-7 lg:col-span-5 flex flex-col justify-between">
              <div>
                <div className="font-code text-[11.5px] font-semibold uppercase tracking-[0.06em] text-[var(--mint)]">
                  {isZh ? "敏感剪贴板防护" : "PASTEBOARD HYGIENE"}
                </div>
                <h3 className="mt-2 text-[21px] sm:text-[23px] font-bold tracking-[-0.02em] text-[var(--ink)]">
                  {isZh
                    ? "密码管理器内容，绝不落库也不同步"
                    : "Passwords stay off the wire automatically."}
                </h3>
                <p className="mt-2 text-[14.5px] leading-[1.65] text-[var(--ink-secondary)]">
                  {isZh
                    ? "macOS 与 Windows 端均实时识别系统敏感剪贴板标记，自动跳过密码管理器凭据及 clipnest-key 同步密钥。"
                    : "macOS and Windows listeners inspect OS pasteboard flags and automatically skip concealed credentials and sync keys."}
                </p>
              </div>

              <div className="mt-6 space-y-2">
                {pasteboardFilters.map((row) => (
                  <div
                    key={row.type}
                    className="flex items-center justify-between gap-2 rounded-xl border border-[var(--hairline)] bg-[var(--bg-canvas)] px-3 py-2.5"
                  >
                    <div className="min-w-0">
                      <div className="text-[13px] font-semibold text-[var(--ink)] truncate">
                        {row.name}
                      </div>
                      <div className="font-code text-[10.5px] text-[var(--ink-tertiary)] truncate">
                        {row.type}
                      </div>
                    </div>
                    <span
                      className={`shrink-0 rounded-full px-2.5 py-0.5 text-[10.5px] font-semibold ${
                        row.blocked
                          ? "bg-[var(--bg-surface-muted)] text-[var(--ink-secondary)]"
                          : "bg-[var(--mint-soft)] text-[var(--mint)]"
                      }`}
                    >
                      {row.blocked ? (isZh ? "已跳过" : "Skipped") : isZh ? "安全同步" : "Synced"}
                    </span>
                  </div>
                ))}
              </div>
            </article>

            {/* Bento C (5 cols): HKDF + AES-256-GCM Key Architecture */}
            <article className="surface-card card-interactive rounded-[26px] p-5 sm:p-7 lg:col-span-5 flex flex-col justify-between">
              <div>
                <div className="font-code text-[11.5px] font-semibold uppercase tracking-[0.06em] text-[var(--action)]">
                  {isZh ? "默认端到端加密" : "ZERO-KNOWLEDGE CRYPTO"}
                </div>
                <h3 className="mt-2 text-[21px] sm:text-[23px] font-bold tracking-[-0.02em] text-[var(--ink)]">
                  {isZh
                    ? "免扫码自动共享密钥，中继永远看不见明文"
                    : "Zero QR pairing. Mathematically blind relay."}
                </h3>
                <p className="mt-2 text-[14.5px] leading-[1.65] text-[var(--ink-secondary)]">
                  {isZh
                    ? "苹果设备通过 iCloud Keychain 免扫码自动同步密钥；Windows / Android / 鸿蒙只需输入同一口令（PBKDF2 60 万次派生）或粘贴密钥即可立即入房互通。"
                    : "Apple devices share keys automatically via iCloud Keychain; Windows, Android & HarmonyOS join instantly via a shared passphrase (PBKDF2 600k) or sync key."}
                </p>
              </div>

              {/* Clean Key Derivation Flow Box */}
              <div className="mt-6 rounded-2xl border border-[var(--hairline)] bg-[var(--bg-canvas)] p-4">
                <div className="flex items-center justify-between rounded-xl bg-[var(--bg-surface)] px-3 py-2 border border-[var(--hairline)]">
                  <span className="text-[12px] font-semibold text-[var(--ink)]">
                    {isZh
                      ? "Keychain / DPAPI / 口令派生主密钥"
                      : "Keychain / DPAPI / Passphrase Master Key"}
                  </span>
                  <span className="font-code text-[11px] font-bold text-[var(--action)]">
                    256-bit
                  </span>
                </div>

                <div className="my-2 flex justify-center font-code text-[11px] text-[var(--ink-tertiary)]">
                  ↓ HKDF-SHA256
                </div>

                <div className="grid grid-cols-2 gap-2">
                  <div className="rounded-xl bg-[var(--soft)] p-2.5">
                    <div className="font-code text-[11px] font-bold text-[var(--action)]">
                      encKey
                    </div>
                    <div className="mt-0.5 text-[11px] text-[var(--ink-secondary)]">
                      {isZh ? "AES-256-GCM 端侧加解密" : "On-device AES-GCM"}
                    </div>
                  </div>
                  <div className="rounded-xl bg-[var(--mint-soft)] p-2.5">
                    <div className="font-code text-[11px] font-bold text-[var(--mint)]">roomID</div>
                    <div className="mt-0.5 text-[11px] text-[var(--ink-secondary)]">
                      {isZh ? "匿名哈希路由分组" : "Anonymous DO room"}
                    </div>
                  </div>
                </div>
              </div>
            </article>

            {/* Bento D (7 cols): Full Cross-Platform Native Matrix */}
            <article className="surface-card card-interactive rounded-[26px] p-5 sm:p-7 lg:col-span-7 flex flex-col justify-between">
              <div>
                <div className="font-code text-[11.5px] font-semibold uppercase tracking-[0.06em] text-[var(--action)]">
                  {isZh ? "全平台原生客户端矩阵" : "ALL-PLATFORM NATIVE MATRIX"}
                </div>
                <h3 className="mt-2 text-[21px] sm:text-[23px] font-bold tracking-[-0.02em] text-[var(--ink)]">
                  {isZh
                    ? "苹果、Windows、Android 与鸿蒙，各用最趁手的原生体验"
                    : "macOS, iOS, Windows, Android & HarmonyOS—native everywhere."}
                </h3>
              </div>

              <div className="mt-6 grid gap-2.5 sm:grid-cols-2">
                {surfaces.map((s) => (
                  <div
                    key={s.title}
                    className="rounded-2xl border border-[var(--hairline)] bg-[var(--bg-canvas)] p-3.5"
                  >
                    <div className="flex items-center justify-between gap-2">
                      <span className="text-[13.5px] font-bold text-[var(--ink)]">{s.title}</span>
                      <span className="rounded-full bg-[var(--bg-surface)] border border-[var(--hairline)] px-2 py-0.5 font-code text-[10px] font-semibold text-[var(--action)]">
                        {s.tag}
                      </span>
                    </div>
                    <p className="mt-1.5 mb-0 text-[12.5px] leading-[1.55] text-[var(--ink-secondary)]">
                      {s.desc}
                    </p>
                  </div>
                ))}
              </div>
            </article>

            {/* Bento E (Full 12 cols): Vercel Polarity-Flipped Obsidian Dark Band — Rich Media + Self-Hostable Relay */}
            <article className="lg:col-span-12 rounded-[28px] border border-black/10 dark:border-white/12 bg-[#0a0a0a] p-6 sm:p-9 text-[#ededed] shadow-[0_24px_60px_-28px_rgba(0,0,0,0.55)]">
              <div className="grid gap-8 lg:grid-cols-[1.15fr_0.85fr] lg:items-center">
                <div>
                  <div className="inline-flex items-center gap-2 rounded-full border border-white/10 bg-white/[0.06] px-3 py-1 font-code text-[11px] font-medium text-[#a1a1a1]">
                    <span className="h-1.5 w-1.5 rounded-full bg-[#52aeff]" />
                    <span>CLOUDFLARE WORKERS + DURABLE OBJECTS</span>
                  </div>
                  <h3 className="mt-4 text-[24px] sm:text-[32px] font-semibold tracking-[-0.035em] text-[#ededed]">
                    {isZh
                      ? "图文视频全类型秒传，中继开源可 1 分钟自托管。"
                      : "Full media support. Self-host your own relay in 60 seconds."}
                  </h3>
                  <p className="mt-3 text-[14.5px] sm:text-[15.5px] leading-[1.7] text-[#a1a1a1]">
                    {isZh
                      ? "除了文本、链接与色值，剪存还支持图片与视频（MP4 / MOV / M4V）的端到端分片加密传输。中继媒体密文单文件上限为 SQLite 16 MiB 或 R2 50 MiB，1 小时后过期。正式版不内置默认中继地址，开源中继代码位于仓库 Relay/ 目录，可快速部署到你自己的 Cloudflare 账号。"
                      : "Beyond text, URLs, and color swatches, ClipNest encrypts and streams images and videos (MP4/MOV/M4V) in chunks. The relay limits each encrypted media file to 16 MiB with SQLite or 50 MiB with R2 and expires it after 1 hour. Release builds ship with no embedded default relay URL—deploy Relay/ to your own Cloudflare account in under a minute."}
                  </p>

                  <div className="mt-6 flex flex-wrap gap-2.5">
                    <a
                      href="/privacy/"
                      className="pressable inline-flex h-10 items-center rounded-full bg-[#ededed] hover:bg-white px-5 text-[13.5px] font-medium text-[#0a0a0a] no-underline"
                    >
                      {isZh ? "阅读完整隐私与加密白皮书" : "Read Privacy & Security Details"}
                    </a>
                    <a
                      href="/terms/"
                      className="pressable inline-flex h-10 items-center rounded-full border border-white/15 hover:border-white/30 px-5 text-[13.5px] font-medium text-[#ededed] no-underline"
                    >
                      {isZh ? "使用条款" : "Terms of Use"}
                    </a>
                  </div>
                </div>

                {/* Spec + Self-host Terminal Card */}
                <div className="space-y-3">
                  <div className="grid grid-cols-2 gap-2.5">
                    {[
                      {
                        k: isZh ? "SQLite 媒体密文上限" : "SQLite Encrypted Media Limit",
                        v: "16 MiB",
                      },
                      { k: isZh ? "R2 媒体密文上限" : "R2 Encrypted Media Limit", v: "50 MiB" },
                      {
                        k: isZh ? "离线热缓存" : "Hot Cache",
                        v: isZh ? "20 条 / 10m" : "20 / 10 min",
                      },
                      {
                        k: isZh ? "媒体块销毁" : "Blob TTL",
                        v: isZh ? "1 小时自动过期" : "1h Auto-Expire",
                      },
                    ].map((spec) => (
                      <div
                        key={spec.k}
                        className="rounded-2xl border border-white/10 bg-[#111111] p-3.5"
                      >
                        <div className="text-[11.5px] text-[#888888]">{spec.k}</div>
                        <div className="mt-1 font-code text-[15px] font-semibold text-[#ededed]">
                          {spec.v}
                        </div>
                      </div>
                    ))}
                  </div>

                  <div className="rounded-2xl border border-white/10 bg-[#000000] p-4">
                    <div className="flex items-center justify-between text-[11px] text-[#888888]">
                      <span className="font-code">Relay/ · Self-Host</span>
                      <span className="font-code text-[#50e3c2]">Zero Plaintext</span>
                    </div>
                    <pre className="mt-2 mb-0 overflow-x-auto font-code text-[12px] leading-[1.6] text-[#ededed]">
                      {`cd Relay && cf deploy
# -> wss://clipnest-relay.<you>.workers.dev`}
                    </pre>
                  </div>
                </div>
              </div>
            </article>
          </div>
        </div>
      </section>

      {/* Final Minimalist Download CTA */}
      <section id="download" className="pt-6 pb-4">
        <div className="mx-auto max-w-6xl px-4 sm:px-8">
          <div className="desk-grid surface-card rounded-[28px] sm:rounded-[34px] px-5 py-10 text-center sm:px-12 sm:py-14">
            <div className="mx-auto flex justify-center">
              <BrandMark size={64} className="rounded-[16px] shadow-md" />
            </div>
            <h2 className="mt-5 text-[24px] font-bold tracking-[-0.03em] text-[var(--ink)] sm:text-[38px]">
              {isZh
                ? "按下 ⌘C 的下一刻，另一台设备已经就绪。"
                : "The moment you press ⌘C, it’s already there."}
            </h2>
            <p className="mx-auto mt-3 max-w-xl text-[14.5px] sm:text-[15.5px] leading-[1.68] text-[var(--ink-secondary)]">
              {isZh
                ? `支持 ${SITE_CONFIG.minMacOS}+、${SITE_CONFIG.minIOS}+、${SITE_CONFIG.minWindows}、${SITE_CONFIG.minAndroid} 与 ${SITE_CONFIG.minHarmony}。开源透明，零账号、零广告 SDK，欢迎试用或自托管私人加密中继。`
                : `Supports ${SITE_CONFIG.minMacOS}+, ${SITE_CONFIG.minIOS}+, ${SITE_CONFIG.minWindows}, ${SITE_CONFIG.minAndroid}, and ${SITE_CONFIG.minHarmony}. Open source, zero accounts, zero ad SDKs.`}
            </p>

            <div className="mt-7 flex flex-col sm:flex-row items-center justify-center gap-3">
              <a
                href={SITE_CONFIG.appStoreReady ? SITE_CONFIG.appStoreUrl : SITE_CONFIG.githubUrl}
                target="_blank"
                rel="noreferrer"
                className="pressable inline-flex min-h-[48px] w-full sm:w-auto items-center justify-center rounded-full bg-[var(--ink)] hover:opacity-90 px-7 text-[14.5px] font-semibold text-[var(--bg-canvas)] no-underline"
              >
                {SITE_CONFIG.appStoreReady
                  ? isZh
                    ? "在 App Store 获取剪存"
                    : "Get ClipNest on App Store"
                  : isZh
                    ? "在 GitHub 查看项目"
                    : "View Project on GitHub"}
              </a>
              <a
                href="/support/"
                className="pressable inline-flex min-h-[48px] w-full sm:w-auto items-center justify-center rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-surface)] px-7 text-[14.5px] font-semibold text-[var(--ink)] hover:border-[var(--action)] no-underline"
              >
                {isZh ? "查看配置指南与 FAQ" : "Setup Guide & FAQ"}
              </a>
            </div>
          </div>
        </div>
      </section>
    </SiteLayout>
  );
}
