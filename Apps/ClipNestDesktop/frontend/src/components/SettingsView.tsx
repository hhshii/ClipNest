import { type ReactNode, useEffect, useState } from "react";
import type { AppStateDTO } from "../types";
import { BoltIcon, CloudIcon, CopyIcon, KeyIcon, WifiIcon } from "./Icons";

interface SettingsViewProps {
  state: AppStateDTO;
  onToggleChannel: (channel: "lan" | "relay", enabled: boolean) => void;
  onApplyRelayURL: (url: string) => void; onResetRelayURL: () => void;
  onApplyPassphrase: (passphrase: string) => Promise<boolean>; onCopySyncKey: () => void;
  onImportSyncKey: (manualKey?: string) => Promise<boolean>; onCopyFingerprint: () => void;
  onSetStartOnLogin: (enabled: boolean) => void; onSetMonitoringPaused: (paused: boolean) => void; onDone: () => void;
}

function validateRelayInput(raw: string): boolean {
  try {
    const u = new URL(raw.trim()), s = u.protocol.toLowerCase(), h = u.hostname.toLowerCase();
    if (!h || u.username || u.password) return false;
    return s === "wss:" || s === "https:" || ((s === "ws:" || s === "http:") && (h === "localhost" || h === "::1" || h === "[::1]" || /^127\.\d+\.\d+\.\d+$/.test(h)));
  } catch { return false; }
}

const Switch = ({ checked, label, onChange }: { checked: boolean; label: string; onChange: (next: boolean) => void }) => (
  <button type="button" role="switch" aria-checked={checked} aria-label={label} className={`switch ${checked ? "on" : ""}`} onClick={() => onChange(!checked)} />
);
const SettingRow = ({ icon, tone = "", title, badge, desc, trailing }: { icon?: ReactNode; tone?: string; title: string; badge?: string; desc: string; trailing?: ReactNode; }) => (
  <div className="setting-row">
    {icon && <div className={`setting-icon ${tone}`}>{icon}</div>}
    <div className="setting-info">
      <div className="setting-title-row"><span className="setting-title">{title}</span>{badge && <span className={`badge ${tone}`}>{badge}</span>}</div>
      <div className="setting-desc">{desc}</div>
    </div>
    {trailing}
  </div>
);

export function SettingsView({
  state: { channels, settings, roomFingerprint }, onToggleChannel, onApplyRelayURL, onResetRelayURL,
  onApplyPassphrase, onCopySyncKey, onImportSyncKey, onCopyFingerprint, onSetStartOnLogin, onSetMonitoringPaused, onDone,
}: SettingsViewProps) {
  const [relayInput, setRelayInput] = useState(settings.relayURL);
  const [passphrase, setPassphrase] = useState("");
  const [passphraseBusy, setPassphraseBusy] = useState(false);
  const [manualKeyOpen, setManualKeyOpen] = useState(false);
  const [manualKeyInput, setManualKeyInput] = useState("");
  useEffect(() => setRelayInput(settings.relayURL), [settings.relayURL]);

  const trimmedRelay = relayInput.trim(), relayValid = validateRelayInput(trimmedRelay);
  const hasUnsavedRelay = trimmedRelay !== settings.relayURL.trim(), hasDefaultRelay = Boolean(settings.defaultRelayURL.trim());
  const passphraseLen = passphrase.trim().length, passphraseValid = passphraseLen >= 8;
  const lanBadge = !channels.lanEnabled ? { label: "已关闭", tone: "" } : channels.lanConnected ? { label: "已连接", tone: "green" } : { label: "等待设备", tone: "amber" };
  const relayBadge = !channels.relayEnabled ? { label: "已关闭", tone: "" } : !channels.relayURLValid ? { label: "地址无效", tone: "amber" } : channels.relayConnected ? { label: "已连接", tone: "green" } : { label: "连接中", tone: "amber" };

  const submitPassphrase = async () => {
    if (!passphraseValid || passphraseBusy) return;
    setPassphraseBusy(true);
    try { if (await onApplyPassphrase(passphrase)) setPassphrase(""); } finally { setPassphraseBusy(false); }
  };
  const submitManualKey = async () => {
    if (manualKeyInput.trim() && await onImportSyncKey(manualKeyInput.trim())) { setManualKeyInput(""); setManualKeyOpen(false); }
  };

  return (
    <div className="settings-scroll">
      <div className="section-header"><span className="section-title">同步连接方式</span><span className="section-hint">开关立即生效</span></div>
      <div className="card">
        <SettingRow icon={<WifiIcon size={15} />} tone={lanBadge.tone} title="局域网直连 (LAN)" badge={lanBadge.label}
          desc="同 Wi-Fi mDNS 发现，端到端加密直传" trailing={<Switch checked={channels.lanEnabled} label="切换局域网直连" onChange={(v) => onToggleChannel("lan", v)} />} />
      </div>
      <div className="card">
        <SettingRow icon={<BoltIcon size={15} />} tone={relayBadge.tone} title="加密中继 (Relay)" badge={relayBadge.label}
          desc="跨网络 / 5G 零知识端到端加密实时转发" trailing={<Switch checked={channels.relayEnabled} label="切换加密中继" onChange={(v) => onToggleChannel("relay", v)} />} />
        <div className="relay-input-group" style={{ opacity: channels.relayEnabled ? 1 : 0.65 }}>
          <div className="input-row">
            <input type="url" className={`text-input ${!relayValid ? "invalid" : ""}`} value={relayInput} onChange={(e) => setRelayInput(e.target.value)}
              onKeyDown={(e) => { if (e.key === "Enter" && hasUnsavedRelay && relayValid) onApplyRelayURL(trimmedRelay); }}
              placeholder={settings.defaultRelayURL || "wss://your-relay.workers.dev"} aria-label="Relay 服务器地址" />
            <button type="button" className="btn" disabled={!hasUnsavedRelay || !relayValid} onClick={() => onApplyRelayURL(trimmedRelay)}>应用</button>
            {hasDefaultRelay && trimmedRelay !== settings.defaultRelayURL && (
              <button type="button" className="btn ghost" onClick={() => { setRelayInput(settings.defaultRelayURL); onResetRelayURL(); }} title="恢复默认中继服务器地址">默认</button>
            )}
          </div>
          {!relayValid && <div className="validation-msg">请输入有效的 wss:// 或 https:// 中继地址（明文仅限本机回环）。</div>}
        </div>
      </div>
      <div className="card muted"><SettingRow icon={<CloudIcon size={15} />} title="iCloud 云端同步" badge="仅 Apple 平台" desc="CloudKit 仅限 macOS / iOS；跨平台请使用加密中继 (Relay) 或 LAN。" /></div>

      <div className="section-header mt-2">
        <span className="section-title">多设备端到端加密配对</span>
        <button type="button" className="btn ghost" onClick={onCopyFingerprint}><CopyIcon size={11} /> 房间 {roomFingerprint}</button>
      </div>
      <div className="card">
        <div className="setting-desc" style={{ marginTop: 0 }}>在所有设备输入相同口令或导入同步密钥，确保「房间指纹」一致即可安全同步文字、图片与视频。</div>
        <div className="input-row">
          <input type="password" className="text-input" value={passphrase} onChange={(e) => setPassphrase(e.target.value)}
            onKeyDown={(e) => { if (e.key === "Enter") void submitPassphrase(); }} placeholder="输入自定义同步口令（至少 8 位）" aria-label="自定义同步口令" />
          <button type="button" className="btn primary" disabled={!passphraseValid || passphraseBusy} onClick={() => void submitPassphrase()}>{passphraseBusy ? "派生中…" : "应用口令"}</button>
        </div>
        {passphrase.length > 0 && !passphraseValid
          ? <div className="validation-msg">口令长度至少需要 8 个字符（当前 {passphraseLen} 位）。</div>
          : <div className="helper-note">采用 PBKDF2-HMAC-SHA256（600,000 次迭代）本地派生 256 位主密钥，服务器永不接触明文。</div>}
        <div className="button-grid">
          <button type="button" className="btn" onClick={onCopySyncKey}><KeyIcon size={13} /> 复制同步密钥</button>
          <button type="button" className="btn" onClick={() => void onImportSyncKey()}>粘贴导入密钥</button>
        </div>
        {manualKeyOpen ? (
          <div className="input-row">
            <input type="password" className="text-input" value={manualKeyInput} onChange={(e) => setManualKeyInput(e.target.value)} placeholder="clipnest-key:..." />
            <button type="button" className="btn primary" onClick={() => void submitManualKey()}>导入</button>
          </div>
        ) : <button type="button" className="btn ghost" style={{ alignSelf: "flex-start" }} onClick={() => setManualKeyOpen(true)}>手动输入 clipnest-key: 密钥…</button>}
      </div>

      <div className="section-header mt-2"><span className="section-title">桌面偏好</span><span className="section-hint">{settings.deviceName}</span></div>
      <div className="card">
        <SettingRow title="开机自动启动" desc="登录系统后自动静默驻留托盘" trailing={<Switch checked={settings.startOnLogin} label="开机自动启动" onChange={onSetStartOnLogin} />} />
        <div className="divider" />
        <SettingRow title="暂停剪贴板监听" desc="临时停止自动捕获本机复制的内容" trailing={<Switch checked={settings.monitoringPaused} label="暂停剪贴板监听" onChange={onSetMonitoringPaused} />} />
      </div>
      <div className="settings-done-row"><button type="button" className="btn primary" onClick={onDone}>完成</button></div>
    </div>
  );
}
