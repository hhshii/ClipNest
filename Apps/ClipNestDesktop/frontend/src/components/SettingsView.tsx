import { useEffect, useState } from "react";
import type { AppStateDTO } from "../types";
import { BoltIcon, CloudIcon, CopyIcon, KeyIcon, WifiIcon } from "./Icons";

interface SettingsViewProps {
  state: AppStateDTO;
  onToggleChannel: (channel: "lan" | "relay", enabled: boolean) => void;
  onApplyRelayURL: (url: string) => void;
  onResetRelayURL: () => void;
  onApplyPassphrase: (passphrase: string) => Promise<boolean>;
  onCopySyncKey: () => void;
  onImportSyncKey: (manualKey?: string) => Promise<boolean>;
  onCopyFingerprint: () => void;
  onSetStartOnLogin: (enabled: boolean) => void;
  onSetMonitoringPaused: (paused: boolean) => void;
  onDone: () => void;
}

function validateRelayInput(raw: string): boolean {
  const trimmed = raw.trim();
  if (!trimmed) return false;
  try {
    const parsed = new URL(trimmed);
    const scheme = parsed.protocol.toLowerCase();
    const host = parsed.hostname.toLowerCase();
    if (!host || parsed.username || parsed.password) return false;
    if (scheme === "wss:" || scheme === "https:") return true;
    if (scheme === "ws:" || scheme === "http:") {
      return host === "localhost" || host === "::1" || host === "[::1]" || /^127\.\d+\.\d+\.\d+$/.test(host);
    }
    return false;
  } catch {
    return false;
  }
}

export function SettingsView({
  state,
  onToggleChannel,
  onApplyRelayURL,
  onResetRelayURL,
  onApplyPassphrase,
  onCopySyncKey,
  onImportSyncKey,
  onCopyFingerprint,
  onSetStartOnLogin,
  onSetMonitoringPaused,
  onDone,
}: SettingsViewProps) {
  const { channels, settings, roomFingerprint } = state;

  const [relayInput, setRelayInput] = useState(settings.relayURL);
  const [passphrase, setPassphrase] = useState("");
  const [passphraseBusy, setPassphraseBusy] = useState(false);
  const [manualKeyOpen, setManualKeyOpen] = useState(false);
  const [manualKeyInput, setManualKeyInput] = useState("");

  useEffect(() => {
    setRelayInput(settings.relayURL);
  }, [settings.relayURL]);

  const trimmedRelay = relayInput.trim();
  const relayValid = validateRelayInput(trimmedRelay);
  const hasUnsavedRelay = trimmedRelay !== settings.relayURL.trim();
  const hasDefaultRelay = settings.defaultRelayURL.trim().length > 0;
  const isDefaultRelay = trimmedRelay === settings.defaultRelayURL;
  const passphraseLen = passphrase.trim().length;
  const passphraseValid = passphraseLen >= 8;

  const lanBadge = !channels.lanEnabled
    ? { label: "已关闭", tone: "" }
    : channels.lanConnected
      ? { label: "已连接", tone: "green" }
      : { label: "等待设备", tone: "amber" };

  const relayBadge = !channels.relayEnabled
    ? { label: "已关闭", tone: "" }
    : !channels.relayURLValid
      ? { label: "地址无效", tone: "amber" }
      : channels.relayConnected
        ? { label: "已连接", tone: "green" }
        : { label: "连接中", tone: "amber" };

  const handlePassphraseSubmit = async () => {
    if (!passphraseValid || passphraseBusy) return;
    setPassphraseBusy(true);
    try {
      const ok = await onApplyPassphrase(passphrase);
      if (ok) setPassphrase("");
    } finally {
      setPassphraseBusy(false);
    }
  };

  const handleManualImport = async () => {
    if (!manualKeyInput.trim()) return;
    const ok = await onImportSyncKey(manualKeyInput.trim());
    if (ok) {
      setManualKeyInput("");
      setManualKeyOpen(false);
    }
  };

  return (
    <div className="settings-scroll">
      <div className="section-header">
        <span className="section-title">同步连接方式</span>
        <span className="section-hint">开关立即生效</span>
      </div>

      {/* LAN card */}
      <div className="card">
        <div className="setting-row">
          <div className={`setting-icon ${lanBadge.tone}`}>
            <WifiIcon size={15} />
          </div>
          <div className="setting-info">
            <div className="setting-title-row">
              <span className="setting-title">局域网直连 (LAN)</span>
              <span className={`badge ${lanBadge.tone}`}>{lanBadge.label}</span>
            </div>
            <div className="setting-desc">同 Wi-Fi mDNS 发现，端到端加密直传</div>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={channels.lanEnabled}
            aria-label="切换局域网直连"
            className={`switch ${channels.lanEnabled ? "on" : ""}`}
            onClick={() => onToggleChannel("lan", !channels.lanEnabled)}
          />
        </div>
      </div>

      {/* Relay card */}
      <div className="card">
        <div className="setting-row">
          <div className={`setting-icon ${relayBadge.tone}`}>
            <BoltIcon size={15} />
          </div>
          <div className="setting-info">
            <div className="setting-title-row">
              <span className="setting-title">加密中继 (Relay)</span>
              <span className={`badge ${relayBadge.tone}`}>{relayBadge.label}</span>
            </div>
            <div className="setting-desc">跨网络 / 5G 零知识端到端加密实时转发</div>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={channels.relayEnabled}
            aria-label="切换加密中继"
            className={`switch ${channels.relayEnabled ? "on" : ""}`}
            onClick={() => onToggleChannel("relay", !channels.relayEnabled)}
          />
        </div>

        <div style={{ opacity: channels.relayEnabled ? 1 : 0.65, display: "flex", flexDirection: "column", gap: 6 }}>
          <div className="input-row">
            <input
              type="url"
              className={`text-input ${!relayValid ? "invalid" : ""}`}
              value={relayInput}
              onChange={(e) => setRelayInput(e.target.value)}
              onKeyDown={(e) => {
                if (e.key === "Enter" && hasUnsavedRelay && relayValid) {
                  onApplyRelayURL(trimmedRelay);
                }
              }}
              placeholder={settings.defaultRelayURL || "wss://your-relay.workers.dev"}
              aria-label="Relay 服务器地址"
            />
            <button
              type="button"
              className="btn"
              disabled={!hasUnsavedRelay || !relayValid}
              onClick={() => onApplyRelayURL(trimmedRelay)}
            >
              应用
            </button>
            {hasDefaultRelay && !isDefaultRelay && (
              <button
                type="button"
                className="btn ghost"
                onClick={() => {
                  setRelayInput(settings.defaultRelayURL);
                  onResetRelayURL();
                }}
                title="恢复默认中继服务器地址"
              >
                默认
              </button>
            )}
          </div>

          {!relayValid && (
            <div className="validation-msg">
              请输入有效的 wss:// 或 https:// 中继地址（明文仅限本机回环）。
            </div>
          )}
        </div>
      </div>

      {/* Apple-only iCloud note */}
      <div className="card muted">
        <div className="setting-row">
          <div className="setting-icon">
            <CloudIcon size={15} />
          </div>
          <div className="setting-info">
            <div className="setting-title-row">
              <span className="setting-title">iCloud 云端同步</span>
              <span className="badge">仅 Apple 平台</span>
            </div>
            <div className="setting-desc">
              CloudKit 仅限 macOS / iOS；跨平台请使用加密中继 (Relay) 或 LAN。
            </div>
          </div>
        </div>
      </div>

      {/* Multi-device E2EE Pairing */}
      <div className="section-header" style={{ marginTop: 2 }}>
        <span className="section-title">多设备端到端加密配对</span>
        <button type="button" className="btn ghost" onClick={onCopyFingerprint}>
          <CopyIcon size={11} /> 房间 {roomFingerprint}
        </button>
      </div>

      <div className="card">
        <div className="setting-desc" style={{ marginTop: 0 }}>
          在所有设备输入相同口令或导入同步密钥，确保「房间指纹」一致即可安全同步文字、图片与视频。
        </div>

        <div className="input-row">
          <input
            type="password"
            className="text-input"
            value={passphrase}
            onChange={(e) => setPassphrase(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === "Enter") void handlePassphraseSubmit();
            }}
            placeholder="输入自定义同步口令（至少 8 位）"
            aria-label="自定义同步口令"
          />
          <button
            type="button"
            className="btn primary"
            disabled={!passphraseValid || passphraseBusy}
            onClick={() => void handlePassphraseSubmit()}
          >
            {passphraseBusy ? "派生中…" : "应用口令"}
          </button>
        </div>

        {passphrase.length > 0 && !passphraseValid ? (
          <div className="validation-msg">
            口令长度至少需要 8 个字符（当前 {passphraseLen} 位）。
          </div>
        ) : (
          <div className="helper-note">
            采用 PBKDF2-HMAC-SHA256（600,000 次迭代）本地派生 256 位主密钥，服务器永不接触明文。
          </div>
        )}

        <div className="button-grid">
          <button type="button" className="btn" onClick={onCopySyncKey}>
            <KeyIcon size={13} /> 复制同步密钥
          </button>
          <button
            type="button"
            className="btn"
            onClick={() => void onImportSyncKey()}
          >
            粘贴导入密钥
          </button>
        </div>

        {manualKeyOpen ? (
          <div className="input-row">
            <input
              type="password"
              className="text-input"
              value={manualKeyInput}
              onChange={(e) => setManualKeyInput(e.target.value)}
              placeholder="clipnest-key:..."
            />
            <button type="button" className="btn primary" onClick={() => void handleManualImport()}>
              导入
            </button>
          </div>
        ) : (
          <button
            type="button"
            className="btn ghost"
            style={{ alignSelf: "flex-start" }}
            onClick={() => setManualKeyOpen(true)}
          >
            手动输入 clipnest-key: 密钥…
          </button>
        )}
      </div>

      {/* Desktop behavior */}
      <div className="section-header" style={{ marginTop: 2 }}>
        <span className="section-title">桌面偏好</span>
        <span className="section-hint">{settings.deviceName}</span>
      </div>

      <div className="card">
        <div className="setting-row">
          <div className="setting-info">
            <div className="setting-title">开机自动启动</div>
            <div className="setting-desc">登录系统后自动静默驻留托盘</div>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={settings.startOnLogin}
            aria-label="开机自动启动"
            className={`switch ${settings.startOnLogin ? "on" : ""}`}
            onClick={() => onSetStartOnLogin(!settings.startOnLogin)}
          />
        </div>

        <div style={{ height: 1, background: "var(--border)" }} />

        <div className="setting-row">
          <div className="setting-info">
            <div className="setting-title">暂停剪贴板监听</div>
            <div className="setting-desc">临时停止自动捕获本机复制的内容</div>
          </div>
          <button
            type="button"
            role="switch"
            aria-checked={settings.monitoringPaused}
            aria-label="暂停剪贴板监听"
            className={`switch ${settings.monitoringPaused ? "on" : ""}`}
            onClick={() => onSetMonitoringPaused(!settings.monitoringPaused)}
          />
        </div>
      </div>

      <div style={{ display: "flex", justifyContent: "flex-end", paddingTop: 2 }}>
        <button type="button" className="btn primary" onClick={onDone}>
          完成
        </button>
      </div>
    </div>
  );
}
