import type { ActionResultDTO, AppStateDTO, ClipItemDTO } from "../types";

interface MyGoBridge {
  call: <T = unknown>(method: string, ...args: unknown[]) => Promise<T>;
  on: <T = unknown>(event: string, listener: (payload: T) => void) => () => void;
}
declare global { interface Window { mygo?: MyGoBridge; } }

export const isMyGoEnv = () => typeof window !== "undefined" && typeof window.mygo?.call === "function";
export const onStateUpdate = (fn: (s: AppStateDTO) => void) =>
  typeof window !== "undefined" && typeof window.mygo?.on === "function" ? window.mygo.on<AppStateDTO>("clipnest:state", fn) : () => {};

const ago = (m: number) => new Date(Date.now() - m * 60_000).toISOString();
const mock: AppStateDTO = {
  roomFingerprint: "914CE359", statusText: "同步就绪：LAN · Relay", keyMismatchWarning: false, activeChannelsSummary: "LAN · Relay",
  channels: { lanEnabled: true, lanConnected: false, lanDetail: "等待同网设备", relayEnabled: true, relayConnected: true, relayURLValid: true, relayDetail: "已连接加密中继" },
  settings: { lanEnabled: true, relayEnabled: true, relayURL: "wss://relay.example.test", defaultRelayURL: "", startOnLogin: false, monitoringPaused: false, deviceID: "win-1", deviceName: "Windows 11 PC", platform: "windows" },
  devices: [
    { deviceID: "mac-1", deviceName: "MacBook Pro", itemCount: 2, lastSeenAt: ago(2), isLocal: false },
    { deviceID: "win-1", deviceName: "Windows 11 PC", itemCount: 1, lastSeenAt: ago(7), isLocal: true },
    { deviceID: "iphone-1", deviceName: "iPhone 16 Pro", itemCount: 1, lastSeenAt: ago(18), isLocal: false },
  ],
  items: [
    { id: "demo-1", kind: "url", text: "https://github.com/hhshii/ClipNest", displayPreview: "https://github.com/hhshii/ClipNest", hasLocalMedia: false, originDeviceID: "mac-1", originDeviceName: "MacBook Pro", isPinned: true, createdAt: ago(2), updatedAt: ago(2) },
    { id: "demo-2", kind: "color", text: "#3B76F6", displayPreview: "#3B76F6", hasLocalMedia: false, originDeviceID: "win-1", originDeviceName: "Windows 11 PC", isPinned: false, createdAt: ago(7), updatedAt: ago(7) },
    { id: "demo-3", kind: "text", text: "剪存 ClipNest 跨平台端到端加密同步已就绪，支持 Windows / macOS / iOS / Android。", displayPreview: "剪存 ClipNest 跨平台端到端加密同步已就绪，支持 Windows / macOS / iOS / Android。", hasLocalMedia: false, originDeviceID: "iphone-1", originDeviceName: "iPhone 16 Pro", isPinned: false, createdAt: ago(18), updatedAt: ago(18) },
    { id: "demo-4", kind: "video", mediaFileName: "screen-demo.mp4", mediaMimeType: "video/mp4", mediaByteSize: 4_820_000, formattedSize: "4.6 MB", displayPreview: "[screen-demo.mp4 · 4.6 MB]", hasLocalMedia: true, originDeviceID: "mac-1", originDeviceName: "MacBook Pro", isPinned: false, createdAt: ago(42), updatedAt: ago(42) },
  ],
};

const syncSummary = () => {
  mock.activeChannelsSummary = [mock.channels.lanEnabled && "LAN", mock.channels.relayEnabled && mock.channels.relayURLValid && "Relay"].filter(Boolean).join(" · ") || "仅本地模式";
};
const rpc = <T,>(method: string, args: unknown[], fallback: () => T): Promise<T> =>
  isMyGoEnv() ? window.mygo!.call<T>(`ClipNest.${method}`, ...args) : Promise.resolve(fallback());
const reply = (msg?: string, ok = true): ActionResultDTO => {
  if (msg) mock.statusText = msg;
  return { ok, message: msg, state: structuredClone(mock) };
};

export const ClipNestAPI = {
  getState: () => rpc("GetState", [], () => structuredClone(mock)),
  getItems: (q: string, pinned: boolean, dev: string) =>
    rpc<ClipItemDTO[]>("GetItems", [q, pinned, dev], () => structuredClone(mock.items.filter((it) =>
      (!pinned || it.isPinned) && (!dev || it.originDeviceID === dev) &&
      (!q.trim() || it.displayPreview.toLowerCase().includes(q.trim().toLowerCase()) || it.originDeviceName.toLowerCase().includes(q.trim().toLowerCase())),
    ))),
  pullRecent: () => rpc("PullRecent", [], () => reply("已是最新，暂无新的远程剪贴板记录")),
  toggleChannel: (ch: "lan" | "relay", on: boolean) => rpc("SetChannelEnabled", [ch, on], () => {
    if (ch === "lan") { mock.settings.lanEnabled = mock.channels.lanEnabled = on; mock.channels.lanDetail = on ? "等待同网设备" : "已关闭"; }
    else { mock.settings.relayEnabled = mock.channels.relayEnabled = on; mock.channels.relayConnected = on && mock.channels.relayURLValid; mock.channels.relayDetail = on ? "已连接加密中继" : "已关闭"; }
    syncSummary();
    return reply(`${on ? "已开启" : "已关闭"} ${ch.toUpperCase()} · ${mock.activeChannelsSummary}`);
  }),
  setRelayURL: (url: string) => rpc("SetRelayURL", [url], () => {
    const t = url.trim(), ok = /^(wss|https):\/\/[^\s/]+/i.test(t) || /^(ws|http):\/\/(localhost|127\.\d+\.\d+\.\d+|\[::1\])/i.test(t);
    mock.settings.relayURL = t; mock.channels.relayURLValid = ok; mock.channels.relayConnected = ok && mock.settings.relayEnabled;
    syncSummary();
    return reply(ok ? "已更新 Relay 地址并重连" : "Relay 地址须使用 wss:// 或 https://", ok);
  }),
  resetRelayURL: () => isMyGoEnv() ? window.mygo!.call<ActionResultDTO>("ClipNest.ResetRelayURL") : ClipNestAPI.setRelayURL(mock.settings.defaultRelayURL),
  applyPassphrase: (p: string) => rpc("ApplyPassphrase", [p], () => p.trim().length < 8 ? { ok: false, message: "口令长度至少 8 个字符", state: structuredClone(mock) } : reply("已通过 PBKDF2-SHA256 派生新密钥并切换房间")),
  copySyncKey: () => rpc("CopySyncKey", [], () => reply("同步密钥已私密复制（2 分钟内有效）")),
  importSyncKey: (k?: string) => rpc("ImportSyncKey", [k ?? ""], () => reply("已从剪贴板导入同步密钥")),
  copyRoomFingerprint: () => rpc("CopyRoomFingerprint", [], () => reply(`已复制房间指纹：${mock.roomFingerprint}`)),
  copyItem: (id: string) => rpc("CopyItem", [id], () => reply("已写回系统剪贴板，可直接 Ctrl+V 粘贴")),
  togglePin: (id: string) => rpc("TogglePin", [id], () => { mock.items = mock.items.map((it) => (it.id === id ? { ...it, isPinned: !it.isPinned } : it)); return reply(); }),
  deleteItem: (id: string) => rpc("DeleteItem", [id], () => { mock.items = mock.items.filter((it) => it.id !== id); return reply(); }),
  revealItem: (id: string) => rpc("RevealItem", [id], () => reply("已在文件管理器中定位媒体文件")),
  openURL: (url: string) => rpc<void>("OpenURL", [url], () => { window.open(url, "_blank", "noopener,noreferrer"); }),
  setMonitoringPaused: (p: boolean) => rpc("SetMonitoringPaused", [p], () => { mock.settings.monitoringPaused = p; return reply(p ? "已暂停剪贴板监听" : `监听已恢复 · ${mock.activeChannelsSummary}`); }),
  setStartOnLogin: (on: boolean) => rpc("SetStartOnLogin", [on], () => { mock.settings.startOnLogin = on; return reply(on ? "已开启开机自动启动" : "已关闭开机自动启动"); }),
  quitApp: () => rpc<void>("Quit", [], () => {}),
};
