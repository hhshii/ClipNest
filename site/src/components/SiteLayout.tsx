import { useEffect, useState, type ReactNode } from "react";
import { SITE_CONFIG, useApp } from "../lib/appContext.tsx";
import { BrandMark } from "./BrandMark.tsx";

export type ActivePage = "home" | "privacy" | "support" | "terms";

interface SiteLayoutProps {
  active: ActivePage;
  children: ReactNode;
}

export function SiteLayout({ active, children }: SiteLayoutProps) {
  const { lang, toggleLang, theme, toggleTheme } = useApp();
  const isZh = lang === "zh";
  const [mobileMenuOpen, setMobileMenuOpen] = useState(false);

  const navItems: Array<{ key: ActivePage; href: string; label: string }> = [
    { key: "home", href: "/", label: isZh ? "产品概览" : "Overview" },
    { key: "support", href: "/support/", label: isZh ? "配置与支持" : "Support" },
    { key: "privacy", href: "/privacy/", label: isZh ? "隐私与加密" : "Privacy" },
    { key: "terms", href: "/terms/", label: isZh ? "使用条款" : "Terms" },
  ];

  useEffect(() => {
    if (!mobileMenuOpen) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") setMobileMenuOpen(false);
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [mobileMenuOpen]);

  return (
    <div className="min-h-dvh flex flex-col overflow-x-clip">
      <header className="sticky top-0 z-40 glass-bar">
        <div className="mx-auto flex h-14 sm:h-16 max-w-6xl items-center justify-between gap-3 px-4 sm:px-8">
          <a
            href="/"
            className="flex shrink-0 items-center gap-2.5 text-[var(--ink)] no-underline group"
            aria-label="ClipNest Home"
          >
            <BrandMark
              size={30}
              className="sm:h-8 sm:w-8 rounded-[9px] shadow-sm transition-transform duration-200 group-hover:scale-[1.04]"
            />
            <span className="flex items-baseline gap-1.5">
              <span className="text-[16px] sm:text-[17px] font-bold tracking-[-0.025em]">
                {isZh ? SITE_CONFIG.appNameZh : SITE_CONFIG.appName}
              </span>
              {isZh && (
                <span className="hidden xs:inline font-code text-[11px] font-medium text-[var(--ink-tertiary)]">
                  ClipNest
                </span>
              )}
            </span>
          </a>

          {/* Desktop Centered Capsule Navigation */}
          <nav
            className="hidden md:flex items-center gap-0.5 rounded-full border border-[var(--hairline)] bg-[var(--bg-surface)]/85 p-1 shadow-2xs"
            aria-label="Primary"
          >
            {navItems.map((item) => {
              const isCurrent = active === item.key;
              return (
                <a
                  key={item.key}
                  href={item.href}
                  aria-current={isCurrent ? "page" : undefined}
                  className={`rounded-full px-3.5 py-1 text-[13.5px] font-medium whitespace-nowrap transition-colors no-underline ${
                    isCurrent
                      ? "bg-[var(--ink)] text-[var(--bg-canvas)] shadow-2xs"
                      : "text-[var(--ink-secondary)] hover:text-[var(--ink)]"
                  }`}
                >
                  {item.label}
                </a>
              );
            })}
          </nav>

          {/* Controls + Mobile Menu Button */}
          <div className="flex shrink-0 items-center gap-1.5">
            <a
              href={SITE_CONFIG.githubUrl}
              target="_blank"
              rel="noreferrer"
              className="pressable hidden sm:inline-flex h-8 items-center gap-1.5 rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-surface)] px-3 text-[12px] font-medium text-[var(--ink)] hover:border-[var(--action)] no-underline"
              aria-label="GitHub Repository"
            >
              <svg
                width="14"
                height="14"
                viewBox="0 0 24 24"
                fill="currentColor"
                aria-hidden="true"
              >
                <path d="M12 2C6.477 2 2 6.484 2 12.017c0 4.425 2.865 8.18 6.839 9.504.5.092.682-.217.682-.483 0-.237-.008-.868-.013-1.703-2.782.605-3.369-1.343-3.369-1.343-.454-1.158-1.11-1.466-1.11-1.466-.908-.62.069-.608.069-.608 1.003.07 1.53 1.032 1.53 1.032.892 1.53 2.341 1.088 2.91.832.092-.647.35-1.088.636-1.338-2.22-.253-4.555-1.113-4.555-4.951 0-1.093.39-1.988 1.029-2.688-.103-.253-.446-1.272.098-2.65 0 0 .84-.27 2.75 1.026A9.564 9.564 0 0 1 12 6.844a9.59 9.59 0 0 1 2.504.337c1.909-1.296 2.747-1.027 2.747-1.027.546 1.379.202 2.398.1 2.651.64.7 1.028 1.595 1.028 2.688 0 3.848-2.339 4.695-4.566 4.943.359.309.678.92.678 1.855 0 1.338-.012 2.419-.012 2.747 0 .268.18.58.688.482A10.02 10.02 0 0 0 22 12.017C22 6.484 17.522 2 12 2Z" />
              </svg>
              <span>GitHub</span>
            </a>

            <button
              type="button"
              onClick={toggleLang}
              className="pressable inline-flex h-8 items-center rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-surface)] px-2.5 text-[12px] font-medium text-[var(--ink)] hover:border-[var(--action)] cursor-pointer"
              aria-label={isZh ? "Switch to English" : "切换到简体中文"}
            >
              {isZh ? "EN" : "中文"}
            </button>

            <button
              type="button"
              onClick={toggleTheme}
              className="pressable inline-flex h-8 w-8 items-center justify-center rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-surface)] text-[var(--ink)] hover:border-[var(--action)] cursor-pointer"
              aria-label={
                theme === "dark"
                  ? isZh
                    ? "切换到浅色模式"
                    : "Switch to light mode"
                  : isZh
                    ? "切换到深色模式"
                    : "Switch to dark mode"
              }
            >
              {theme === "dark" ? (
                <svg
                  width="15"
                  height="15"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="2"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                >
                  <circle cx="12" cy="12" r="4" />
                  <path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41" />
                </svg>
              ) : (
                <svg
                  width="15"
                  height="15"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="2"
                  strokeLinecap="round"
                  strokeLinejoin="round"
                >
                  <path d="M12 3a6 6 0 0 0 9 9 9 9 0 1 1-9-9Z" />
                </svg>
              )}
            </button>

            <button
              type="button"
              onClick={() => setMobileMenuOpen((v) => !v)}
              aria-expanded={mobileMenuOpen}
              aria-controls="mobile-nav"
              aria-label={
                mobileMenuOpen
                  ? isZh
                    ? "关闭导航菜单"
                    : "Close navigation menu"
                  : isZh
                    ? "打开导航菜单"
                    : "Open navigation menu"
              }
              className="pressable md:hidden inline-flex h-8 w-8 items-center justify-center rounded-full border border-[var(--hairline-strong)] bg-[var(--bg-surface)] text-[var(--ink)] hover:border-[var(--action)] cursor-pointer"
            >
              {mobileMenuOpen ? (
                <svg
                  width="16"
                  height="16"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="2.2"
                  strokeLinecap="round"
                >
                  <path d="M18 6 6 18M6 6l12 12" />
                </svg>
              ) : (
                <svg
                  width="16"
                  height="16"
                  viewBox="0 0 24 24"
                  fill="none"
                  stroke="currentColor"
                  strokeWidth="2.2"
                  strokeLinecap="round"
                >
                  <path d="M4 7h16M4 12h16M4 17h16" />
                </svg>
              )}
            </button>
          </div>
        </div>

        {/* Mobile Dropdown Navigation */}
        {mobileMenuOpen && (
          <nav
            id="mobile-nav"
            aria-label="Mobile"
            className="mobile-drawer md:hidden border-t border-[var(--hairline)] bg-[var(--bg-surface)]/95 px-4 py-3"
          >
            <div className="flex flex-col gap-1">
              {navItems.map((item) => {
                const isCurrent = active === item.key;
                return (
                  <a
                    key={item.key}
                    href={item.href}
                    onClick={() => setMobileMenuOpen(false)}
                    aria-current={isCurrent ? "page" : undefined}
                    className={`flex min-h-[44px] items-center justify-between rounded-xl px-3.5 text-[15px] font-medium no-underline transition-colors ${
                      isCurrent
                        ? "bg-[var(--soft)] text-[var(--action)] font-semibold"
                        : "text-[var(--ink)] hover:bg-[var(--bg-canvas)]"
                    }`}
                  >
                    <span>{item.label}</span>
                    {isCurrent && (
                      <span
                        className="h-1.5 w-1.5 rounded-full bg-[var(--action)]"
                        aria-hidden="true"
                      />
                    )}
                  </a>
                );
              })}
            </div>
          </nav>
        )}
      </header>

      <main className="flex-1 min-w-0">{children}</main>

      <footer className="safe-footer mt-16 sm:mt-24 border-t border-[var(--hairline)] bg-[var(--bg-surface)]/65">
        <div className="mx-auto max-w-6xl px-4 pt-8 sm:px-8 sm:pt-12">
          <div className="flex flex-col gap-6 sm:flex-row sm:items-center sm:justify-between">
            <div className="flex items-center gap-3 min-w-0">
              <BrandMark size={30} className="shrink-0 rounded-[8px]" />
              <div className="min-w-0">
                <div className="flex items-center gap-2">
                  <span className="text-[15px] font-bold text-[var(--ink)]">
                    {isZh
                      ? `${SITE_CONFIG.appNameZh}（${SITE_CONFIG.appName}）`
                      : SITE_CONFIG.appName}
                  </span>
                  <span className="inline-flex items-center gap-1 rounded-full bg-[var(--mint-soft)] px-2 py-0.5 font-code text-[10px] font-semibold text-[var(--mint)]">
                    <span className="h-1.5 w-1.5 rounded-full bg-current" />
                    E2EE
                  </span>
                </div>
                <div className="mt-0.5 text-[12px] text-[var(--ink-secondary)]">
                  {isZh
                    ? `${SITE_CONFIG.minMacOS}+ · ${SITE_CONFIG.minIOS}+ · Windows 10+ · Android 8+ · 鸿蒙 NEXT · 三层互补加密同步`
                    : `${SITE_CONFIG.minMacOS}+ · iOS/iPadOS 18+ · Windows 10+ · Android 8+ · ${SITE_CONFIG.minHarmony} · Three-Tier E2EE Sync`}
                </div>
              </div>
            </div>

            <div className="flex flex-wrap items-center gap-x-5 gap-y-2.5 text-[13px] text-[var(--ink-secondary)]">
              <a href="/" className="hover:text-[var(--ink)] transition-colors no-underline">
                {isZh ? "首页" : "Home"}
              </a>
              <a
                href="/support/"
                className="hover:text-[var(--ink)] transition-colors no-underline"
              >
                {isZh ? "帮助与支持" : "Support"}
              </a>
              <a
                href="/privacy/"
                className="hover:text-[var(--ink)] transition-colors no-underline"
              >
                {isZh ? "隐私政策" : "Privacy Policy"}
              </a>
              <a href="/terms/" className="hover:text-[var(--ink)] transition-colors no-underline">
                {isZh ? "使用条款" : "Terms of Use"}
              </a>
              <a
                href={SITE_CONFIG.githubUrl}
                target="_blank"
                rel="noreferrer"
                className="hover:text-[var(--ink)] transition-colors no-underline"
              >
                GitHub
              </a>
            </div>
          </div>

          <div className="mt-7 flex flex-col gap-2 border-t border-[var(--hairline)] pt-5 text-[12px] text-[var(--ink-secondary)] sm:mt-8 sm:flex-row sm:items-center sm:justify-between sm:pt-6">
            <p className="m-0">
              © {new Date().getFullYear()} {SITE_CONFIG.developerName}.{" "}
              {isZh ? "保留所有权利。" : "All rights reserved."}
            </p>
            <p className="m-0">
              {isZh
                ? "Apple、Mac、iPhone、iCloud 和 Handoff 是 Apple Inc. 的商标。"
                : "Apple, Mac, iPhone, iCloud, and Handoff are trademarks of Apple Inc."}
            </p>
          </div>
        </div>
      </footer>
    </div>
  );
}
