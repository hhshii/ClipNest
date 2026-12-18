import { useCallback, useEffect, useState } from "react";
import { ClipList } from "./components/ClipList";
import { Header } from "./components/Header";
import { AlertIcon } from "./components/Icons";
import { SettingsView } from "./components/SettingsView";
import { ClipNestAPI, onStateUpdate } from "./lib/mygo";
import type { AppStateDTO } from "./types";

export function App() {
  const [state, setState] = useState<AppStateDTO | null>(null);
  const [showingSettings, setShowingSettings] = useState(() => {
    if (typeof window === "undefined") return false;
    return new URLSearchParams(window.location.search).get("view") === "settings";
  });
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [copiedFingerprint, setCopiedFingerprint] = useState(false);
  const [pulling, setPulling] = useState(false);

  useEffect(() => {
    let active = true;
    ClipNestAPI.getState()
      .then((initial) => {
        if (active) setState(initial);
      })
      .catch((err) => {
        console.error("Failed to load initial ClipNest state:", err);
      });

    const off = onStateUpdate((next) => {
      if (active) setState(next);
    });

    return () => {
      active = false;
      off();
    };
  }, []);

  const handleToggleChannel = useCallback(
    async (channel: "lan" | "relay", explicit?: boolean) => {
      if (!state) return;
      const next =
        explicit ??
        (channel === "lan" ? !state.channels.lanEnabled : !state.channels.relayEnabled);
      const res = await ClipNestAPI.toggleChannel(channel, next);
      setState(res.state);
    },
    [state],
  );

  const handleCopyFingerprint = useCallback(async () => {
    const res = await ClipNestAPI.copyRoomFingerprint();
    setState(res.state);
    setCopiedFingerprint(true);
    window.setTimeout(() => setCopiedFingerprint(false), 1600);
  }, []);

  const handleCopyItem = useCallback(async (id: string) => {
    const res = await ClipNestAPI.copyItem(id);
    setState(res.state);
    setCopiedId(id);
    window.setTimeout(() => {
      setCopiedId((cur) => (cur === id ? null : cur));
    }, 1400);
  }, []);

  const handlePullRecent = useCallback(async () => {
    if (pulling) return;
    setPulling(true);
    try {
      const res = await ClipNestAPI.pullRecent();
      setState(res.state);
    } finally {
      setPulling(false);
    }
  }, [pulling]);

  if (!state) {
    return (
      <div className="app-shell">
        <div className="empty-state">
          <p>正在启动剪存 ClipNest…</p>
        </div>
      </div>
    );
  }

  return (
    <div className="app-shell">
      <Header
        state={state}
        showingSettings={showingSettings}
        copiedFingerprint={copiedFingerprint}
        pulling={pulling}
        onToggleSettings={() => setShowingSettings((v) => !v)}
        onToggleMonitoring={async () => {
          const res = await ClipNestAPI.setMonitoringPaused(!state.settings.monitoringPaused);
          setState(res.state);
        }}
        onPullRecent={() => void handlePullRecent()}
        onToggleChannel={(ch) => void handleToggleChannel(ch)}
        onCopyFingerprint={() => void handleCopyFingerprint()}
      />

      <div className={`status-bar ${state.keyMismatchWarning ? "warning" : ""}`}>
        {state.keyMismatchWarning && <AlertIcon size={13} />}
        <span className="status-text" title={state.statusText}>
          {state.statusText}
        </span>
      </div>

      {showingSettings ? (
        <SettingsView
          state={state}
          onToggleChannel={(ch, enabled) => void handleToggleChannel(ch, enabled)}
          onApplyRelayURL={async (url) => {
            const res = await ClipNestAPI.setRelayURL(url);
            setState(res.state);
          }}
          onResetRelayURL={async () => {
            const res = await ClipNestAPI.resetRelayURL();
            setState(res.state);
          }}
          onApplyPassphrase={async (pass) => {
            const res = await ClipNestAPI.applyPassphrase(pass);
            setState(res.state);
            return res.ok;
          }}
          onCopySyncKey={async () => {
            const res = await ClipNestAPI.copySyncKey();
            setState(res.state);
          }}
          onImportSyncKey={async (manualKey) => {
            const res = await ClipNestAPI.importSyncKey(manualKey);
            setState(res.state);
            return res.ok;
          }}
          onCopyFingerprint={() => void handleCopyFingerprint()}
          onSetStartOnLogin={async (enabled) => {
            const res = await ClipNestAPI.setStartOnLogin(enabled);
            setState(res.state);
          }}
          onSetMonitoringPaused={async (paused) => {
            const res = await ClipNestAPI.setMonitoringPaused(paused);
            setState(res.state);
          }}
          onDone={() => setShowingSettings(false)}
        />
      ) : (
        <ClipList
          items={state.items}
          devices={state.devices ?? []}
          localDeviceId={state.settings.deviceID}
          copiedId={copiedId}
          onCopy={(id) => void handleCopyItem(id)}
          onTogglePin={async (id) => {
            const res = await ClipNestAPI.togglePin(id);
            setState(res.state);
          }}
          onDelete={async (id) => {
            const res = await ClipNestAPI.deleteItem(id);
            setState(res.state);
          }}
          onReveal={async (id) => {
            const res = await ClipNestAPI.revealItem(id);
            setState(res.state);
          }}
          onOpenURL={(url) => void ClipNestAPI.openURL(url)}
        />
      )}

      <footer className="footer">
        <span>{state.activeChannelsSummary}</span>
        <button
          type="button"
          className="footer-btn"
          onClick={() => void ClipNestAPI.quitApp()}
        >
          退出剪存
        </button>
      </footer>
    </div>
  );
}

export default App;
