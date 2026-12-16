import { SiteLayout } from "../components/SiteLayout.tsx";
import { SITE_CONFIG, useApp } from "../lib/appContext.tsx";

export function TermsPage() {
  const { lang } = useApp();
  const isZh = lang === "zh";

  const clauses = isZh
    ? [
        {
          title: "1. 服务说明",
          body: "剪存（ClipNest）是一款运行于 macOS 与 iOS 的跨设备剪贴板同步与历史管理工具，支持局域网直连、可选端到端加密中继与可选 iCloud 私有数据库同步。使用本应用即表示您同意本使用条款及隐私政策。",
        },
        {
          title: "2. 端到端加密与密钥保管责任",
          body: "ClipNest 默认采用端到端加密，主密钥存放在您的 iCloud Keychain 中或由您输入的自定义口令在本地派生。开发者无法访问、重置或找回您的加密密钥或口令。请妥善保管您的 Apple 账户及自定义口令，切勿与他人共享敏感口令。",
        },
        {
          title: "3. 加密中继与临时密文缓存",
          body: "当您启用中继通道时，系统会按匿名房间标识转发端侧加密后的密文，并为每个房间持久化存储最近最多 20 条密文及相关路由元数据，10 分钟过期。媒体密文单文件上限为 SQLite 16 MiB 或 R2 50 MiB，1 小时过期。这些数据仅用于短时跨端接力，不作为长期网盘或备份服务。您也可以随时切换至您自行部署的 Cloudflare Workers 中继。",
        },
        {
          title: "4. 系统平台与网络环境依赖",
          body: "局域网 Bonjour 自动发现、iCloud Keychain、CloudKit、自定义键盘、交互小组件及 App Intents 依赖于 Apple macOS / iOS 系统机制与本地网络策略（如公司 Wi-Fi 隔离、防火墙或系统后台调度）。在受限网络或后台挂起状态下，同步可能切换至中继或在唤醒时补发。",
        },
        {
          title: "5. 合规使用与责任限制",
          body: "ClipNest 按「现状」（AS IS）提供。请勿将公共或默认中继用于超出个人跨设备剪贴板同步用途的滥用或违法内容传输。在适用法律允许的最大范围内，开发者不对因网络中断、密文缓存过期、第三方服务故障或设备系统限制导致的数据丢失或间接损失承担责任。",
        },
        {
          title: "6. 条款更新与联系方式",
          body: `我们可能随应用迭代更新本条款，最新版本将在本页面发布。如有疑问，请联系 ${SITE_CONFIG.supportEmail} 或访问 GitHub 仓库反馈。`,
        },
      ]
    : [
        {
          title: "1. Scope of Service",
          body: "ClipNest is a cross-device clipboard sync and history utility for macOS and iOS supporting local LAN direct transfer, an optional end-to-end encrypted relay, and optional private iCloud archival. By using ClipNest, you agree to these Terms of Use and our Privacy Policy.",
        },
        {
          title: "2. End-to-End Encryption & Key Responsibility",
          body: "ClipNest encrypts synced items on-device using a key stored in your iCloud Keychain or derived locally from your custom passphrase. The developer cannot view, reset, or recover your keys or passphrase. Keep your Apple Account and custom passphrases secure.",
        },
        {
          title: "3. Encrypted Relay & Temporary Retention",
          body: "When Relay sync is enabled, the relay routes device-encrypted ciphertext by anonymous room identifier and persists up to 20 recent encrypted frames and their routing metadata per room for 10 minutes. Encrypted media blobs are limited to 16 MiB each with SQLite or 50 MiB with R2 and expire after 1 hour. This temporary storage is strictly for transient cross-device handoff. You may deploy and use your own self-hosted Cloudflare Workers relay at any time.",
        },
        {
          title: "4. Platform & Network Dependencies",
          body: "Bonjour LAN discovery, iCloud Keychain, CloudKit, Custom Keyboard, Interactive Widgets, and App Intents rely on Apple macOS/iOS APIs and local network policies (such as AP isolation or firewalls). In restricted networks or iOS background states, sync may route through Relay or catch up when woken.",
        },
        {
          title: "5. Acceptable Use & Limitation of Liability",
          body: 'ClipNest is provided "AS IS" without warranty of any kind. Do not abuse default relay endpoints for non-clipboard bulk hosting or unlawful transfers. To the maximum extent permitted by law, the developer is not liable for indirect or incidental damages caused by network outages, expired temporary caches, or OS background limits.',
        },
        {
          title: "6. Updates & Contact",
          body: `We may update these Terms as ClipNest evolves, with the latest version published on this page. For inquiries, contact ${SITE_CONFIG.supportEmail} or open an issue on GitHub.`,
        },
      ];

  return (
    <SiteLayout active="terms">
      <div className="mx-auto max-w-3xl px-4 pt-9 pb-14 sm:px-8 sm:pt-16 sm:pb-16">
        <div className="inline-flex items-center gap-2 rounded-full bg-[var(--soft)] px-3.5 py-1 text-[12px] font-semibold text-[var(--action)]">
          <span>{isZh ? "使用条款 · Legal" : "Terms of Use · Legal"}</span>
        </div>

        <h1 className="mt-4 text-[28px] font-bold tracking-[-0.03em] text-[var(--ink)] sm:text-[42px]">
          {isZh ? "剪存（ClipNest）使用条款" : "ClipNest Terms of Use"}
        </h1>

        <p className="mt-3 text-[14px] text-[var(--ink-secondary)]">
          {isZh
            ? `生效日期：${SITE_CONFIG.effectiveDateZh}`
            : `Effective Date: ${SITE_CONFIG.effectiveDateEn}`}
        </p>

        <div className="mt-10 space-y-8">
          {clauses.map((clause) => (
            <section
              key={clause.title}
              className="border-b border-[var(--hairline)] pb-8 last:border-b-0"
            >
              <h2 className="text-[19px] font-bold tracking-[-0.015em] text-[var(--ink)]">
                {clause.title}
              </h2>
              <p className="mt-3 m-0 text-[15px] leading-[1.75] text-[var(--ink-secondary)]">
                {clause.body}
              </p>
            </section>
          ))}
        </div>
      </div>
    </SiteLayout>
  );
}
