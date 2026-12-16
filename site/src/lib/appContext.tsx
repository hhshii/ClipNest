import { createContext, useContext, useEffect, useRef, useState, type ReactNode } from "react";

export type Lang = "zh" | "en";
export type Theme = "light" | "dark";

export const SITE_CONFIG = {
  appName: "ClipNest",
  appNameZh: "剪存",
  bundleId: "app.fawen.clipnest",
  version: "0.1.0",
  minMacOS: "macOS 15",
  minIOS: "iOS 18",
  minWindows: "Windows 10/11",
  minAndroid: "Android 8.0+",
  minHarmony: "HarmonyOS NEXT",
  // Replace with your live App Store URL once the listing is published
  appStoreUrl: "https://apps.apple.com",
  appStoreReady: false,
  githubUrl: "https://github.com/hhshii/clip-nest",
  issuesUrl: "https://github.com/hhshii/clip-nest/issues",
  supportEmail: "sngfw123@gmail.com",
  developerName: "Fawen",
  effectiveDateZh: "2026 年 12 月 16 日",
  effectiveDateEn: "December 16, 2026",
} as const;

interface AppContextValue {
  lang: Lang;
  setLang: (lang: Lang) => void;
  toggleLang: () => void;
  theme: Theme;
  toggleTheme: () => void;
}

const AppContext = createContext<AppContextValue | null>(null);

function readPreference(key: string): string | null {
  try {
    return window.localStorage.getItem(key);
  } catch {
    return null;
  }
}

function writePreference(key: string, value: string): void {
  try {
    window.localStorage.setItem(key, value);
  } catch {
    return;
  }
}

function detectInitialLang(): Lang {
  if (typeof window === "undefined") return "zh";
  const params = new URLSearchParams(window.location.search);
  const queryLang = params.get("lang");
  if (queryLang === "en" || queryLang === "zh") return queryLang;
  const saved = readPreference("clipnest-lang");
  if (saved === "en" || saved === "zh") return saved;
  const nav = window.navigator.language.toLowerCase();
  return nav.startsWith("zh") ? "zh" : "en";
}

function detectInitialTheme(): Theme {
  if (typeof window === "undefined") return "light";
  return document.documentElement.classList.contains("dark") ? "dark" : "light";
}

export function AppProvider({ children }: { children: ReactNode }) {
  const [lang, setLangState] = useState<Lang>(detectInitialLang);
  const [theme, setTheme] = useState<Theme>(detectInitialTheme);
  const hasThemeOverride = useRef(false);

  const setLang = (next: Lang) => {
    setLangState(next);
    writePreference("clipnest-lang", next);
  };

  const toggleLang = () => setLang(lang === "zh" ? "en" : "zh");

  const toggleTheme = () => {
    const next = theme === "dark" ? "light" : "dark";
    hasThemeOverride.current = true;
    setTheme(next);
    writePreference("clipnest-theme", next);
  };

  useEffect(() => {
    document.documentElement.lang = lang === "zh" ? "zh-Hans" : "en";
  }, [lang]);

  useEffect(() => {
    document.documentElement.classList.toggle("dark", theme === "dark");
    const color = theme === "dark" ? "#000000" : "#FAFAFA";
    let meta = document.querySelector<HTMLMetaElement>('meta[name="theme-color"]:not([media])');
    if (!meta) {
      meta = document.createElement("meta");
      meta.name = "theme-color";
      document.head.appendChild(meta);
    }
    meta.content = color;
  }, [theme]);

  useEffect(() => {
    const media = window.matchMedia("(prefers-color-scheme: dark)");
    const onChange = (event: MediaQueryListEvent) => {
      const saved = readPreference("clipnest-theme");
      if (!hasThemeOverride.current && saved !== "dark" && saved !== "light") {
        setTheme(event.matches ? "dark" : "light");
      }
    };
    media.addEventListener("change", onChange);
    return () => media.removeEventListener("change", onChange);
  }, []);

  return (
    <AppContext.Provider value={{ lang, setLang, toggleLang, theme, toggleTheme }}>
      {children}
    </AppContext.Provider>
  );
}

export function useApp() {
  const ctx = useContext(AppContext);
  if (!ctx) throw new Error("useApp must be used inside AppProvider");
  return ctx;
}
