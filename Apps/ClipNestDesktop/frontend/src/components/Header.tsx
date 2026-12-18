import type { AppStateDTO } from "../types";
import { CheckIcon, ClipboardIcon, CloseIcon, CopyIcon, RefreshIcon, SettingsIcon } from "./Icons";

interface HeaderProps {
  state: AppStateDTO;
  showingSettings: boolean;
  copiedFingerprint: boolean;
  pulling: boolean;
  onToggleSettings: () => void;
  onToggleMonitoring: () => void;
  onPullRecent: () => void;
  onToggleChannel: (channel: "lan" | "relay") => void;
  onCopyFingerprint: () => void;
}

export function Header({
  state,
  showingSettings,
  copiedFingerprint,
  pulling,
  onToggleSettings,
  onToggleMonitoring,
  onPullRecent,
  onToggleChannel,
  onCopyFingerprint,
}: HeaderProps) {
  const { channels, settings, roomFingerprint } = state;

  const lanState = !channels.lanEnabled
    ? "off"
    : channels.lanConnected
      ? "connected"
      : "waiting";

  const relayState = !channels.relayEnabled
    ? "off"
    : channels.relayConnected
      ? "connected"
      : "waiting";

  return (
    <header className="header">
      <div className="header-top">
        <div className="brand">
          <div className="brand-mark">
            <ClipboardIcon size={14} />
          </div>
          <span className="brand-title">
            {showingSettings ? "同步设置" : "剪存 ClipNest"}
          </span>
        </div>

        <div className="header-actions">
          {!showingSettings && (
            <>
              <button
                type="button"
                className="icon-btn"
                onClick={onPullRecent}
                disabled={pulling || !channels.relayEnabled || !channels.relayURLValid}
                title={
                  !channels.relayEnabled || !channels.relayURLValid
                    ? "开启并配置 Relay 后可手动拉取"
                    : "从 Relay 拉取最近剪贴板记录"
                }
                aria-label="拉取最近剪贴板记录"
              >
                <RefreshIcon size={13} className={pulling ? "spin" : undefined} />
              </button>
              <button
                type="button"
                className={`icon-btn ${settings.monitoringPaused ? "active" : ""}`}
                onClick={onToggleMonitoring}
                title={settings.monitoringPaused ? "恢复剪贴板监听" : "暂停剪贴板监听"}
              >
                {settings.monitoringPaused ? "恢复" : "暂停"}
              </button>
            </>
          )}
          <button
            type="button"
            className={`icon-btn ${showingSettings ? "active" : ""}`}
            onClick={onToggleSettings}
            title={showingSettings ? "返回剪贴板列表" : "同步设置"}
            aria-label={showingSettings ? "返回剪贴板列表" : "同步设置"}
          >
            {showingSettings ? <CloseIcon size={15} /> : <SettingsIcon size={15} />}
          </button>
        </div>
      </div>

      <div className="header-pills-row">
        <div className="channel-pills">
          <button
            type="button"
            className={`channel-pill ${lanState}`}
            onClick={() => onToggleChannel("lan")}
            title={`局域网直连（${channels.lanDetail}）· 点击切换`}
          >
            <span className="status-dot" />
            <span>LAN</span>
          </button>

          <button
            type="button"
            className={`channel-pill ${relayState}`}
            onClick={() => onToggleChannel("relay")}
            title={`加密中继（${channels.relayDetail}）· 点击切换`}
          >
            <span className="status-dot" />
            <span>Relay</span>
          </button>
        </div>

        <button
          type="button"
          className="room-badge"
          onClick={onCopyFingerprint}
          title="点击复制房间指纹"
        >
          <span>房间 {roomFingerprint || "--------"}</span>
          {copiedFingerprint ? <CheckIcon size={11} /> : <CopyIcon size={11} />}
        </button>
      </div>
    </header>
  );
}
