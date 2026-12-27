import { useCallback, useEffect, useRef, useState } from "react";
import { ClipList } from "./components/ClipList";
import { Header } from "./components/Header";
import { AlertIcon } from "./components/Icons";
import { SettingsView } from "./components/SettingsView";
import { ClipNestAPI, onStateUpdate } from "./lib/mygo";
import type { ActionResultDTO, AppStateDTO } from "./types";

function useTransient<T>(initial: T, ms: number) {
  const [val, setVal] = useState<T>(initial);
  const timer = useRef(0);
  useEffect(() => () => clearTimeout(timer.current), []);
  const flash = useCallback((next: T) => {
    setVal(next);
    clearTimeout(timer.current);
    timer.current = window.setTimeout(() => setVal((c) => (c === next ? initial : c)), ms);
  }, [initial, ms]);
  return [val, flash] as const;
}

export function App() {
  const [state, setState] = useState<AppStateDTO | null>(null);
  const [showingSettings, setShowingSettings] = useState(() =>
    typeof window !== "undefined" && new URLSearchParams(window.location.search).get("view") === "settings",
  );
  const [copiedId, flashCopiedId] = useTransient<string | null>(null, 1400);
  const [copiedFingerprint, flashFingerprint] = useTransient(false, 1600);
  const [pulling, setPulling] = useState(false);
  const stateRef = useRef(state);
  stateRef.current = state;

  useEffect(() => {
    let active = true;
    ClipNestAPI.getState().then((s) => active && setState(s)).catch((err) => console.error("Failed to load initial ClipNest state:", err));
    const off = onStateUpdate((s) => active && setState(s));
    return () => { active = false; off(); };
  }, []);

  const run = useCallback(async (call: Promise<ActionResultDTO>) => {
    const res = await call;
    setState(res.state);
    return res.ok;
  }, []);

  const toggleChannel = useCallback((ch: "lan" | "relay", explicit?: boolean) => {
    const cur = stateRef.current;
    if (cur) void run(ClipNestAPI.toggleChannel(ch, explicit ?? (ch === "lan" ? !cur.channels.lanEnabled : !cur.channels.relayEnabled)));
  }, [run]);
  const copyFingerprint = useCallback(async () => { await run(ClipNestAPI.copyRoomFingerprint()); flashFingerprint(true); }, [run, flashFingerprint]);
  const copyItem = useCallback(async (id: string) => { await run(ClipNestAPI.copyItem(id)); flashCopiedId(id); }, [run, flashCopiedId]);
  const pullRecent = useCallback(async () => {
    if (pulling) return;
    setPulling(true);
    try { await run(ClipNestAPI.pullRecent()); } finally { setPulling(false); }
  }, [pulling, run]);
  const toggleMonitoring = useCallback(() => { if (stateRef.current) void run(ClipNestAPI.setMonitoringPaused(!stateRef.current.settings.monitoringPaused)); }, [run]);
  const togglePin = useCallback((id: string) => void run(ClipNestAPI.togglePin(id)), [run]);
  const deleteItem = useCallback((id: string) => void run(ClipNestAPI.deleteItem(id)), [run]);
  const revealItem = useCallback((id: string) => void run(ClipNestAPI.revealItem(id)), [run]);
  const openURL = useCallback((url: string) => void ClipNestAPI.openURL(url), []);

  if (!state) return <div className="app-shell"><div className="empty-state"><p>正在启动剪存 ClipNest…</p></div></div>;

  return (
    <div className="app-shell">
      <Header state={state} showingSettings={showingSettings} copiedFingerprint={copiedFingerprint} pulling={pulling}
        onToggleSettings={() => setShowingSettings((v) => !v)} onToggleMonitoring={toggleMonitoring}
        onPullRecent={() => void pullRecent()} onToggleChannel={toggleChannel} onCopyFingerprint={() => void copyFingerprint()} />
      <div className={`status-bar ${state.keyMismatchWarning ? "warning" : ""}`}>
        {state.keyMismatchWarning && <AlertIcon size={13} />}
        <span className="status-text" title={state.statusText}>{state.statusText}</span>
      </div>
      {showingSettings ? (
        <SettingsView state={state} onToggleChannel={toggleChannel}
          onApplyRelayURL={(u) => void run(ClipNestAPI.setRelayURL(u))} onResetRelayURL={() => void run(ClipNestAPI.resetRelayURL())}
          onApplyPassphrase={(p) => run(ClipNestAPI.applyPassphrase(p))} onCopySyncKey={() => void run(ClipNestAPI.copySyncKey())}
          onImportSyncKey={(k) => run(ClipNestAPI.importSyncKey(k))} onCopyFingerprint={() => void copyFingerprint()}
          onSetStartOnLogin={(on) => void run(ClipNestAPI.setStartOnLogin(on))} onSetMonitoringPaused={(p) => void run(ClipNestAPI.setMonitoringPaused(p))}
          onDone={() => setShowingSettings(false)} />
      ) : (
        <ClipList items={state.items} devices={state.devices ?? []} localDeviceId={state.settings.deviceID} copiedId={copiedId}
          onCopy={(id) => void copyItem(id)} onTogglePin={togglePin} onDelete={deleteItem} onReveal={revealItem} onOpenURL={openURL} />
      )}
      <footer className="footer">
        <span>{state.activeChannelsSummary}</span>
        <button type="button" className="footer-btn" onClick={() => void ClipNestAPI.quitApp()}>退出剪存</button>
      </footer>
    </div>
  );
}
export default App;
