import type { ActionResultDTO, AppStateDTO, ClipItemDTO } from "../types";

interface MyGoBridge {
  call: <T = unknown>(method: string, ...args: unknown[]) => Promise<T>;
  on: <T = unknown>(event: string, listener: (payload: T) => void) => () => void;
  platform?: string;
}

declare global {
  interface Window {
    mygo?: MyGoBridge;
  }
}

export function isMyGoEnv(): boolean {
  return typeof window !== "undefined" && typeof window.mygo?.call === "function";
}

async function callGo<T>(method: string, ...args: unknown[]): Promise<T> {
  if (!window.mygo?.call) {
    throw new Error(`MyGo runtime unavailable for ${method}`);
  }
  return window.mygo.call<T>(method, ...args);
}

export function onStateUpdate(listener: (state: AppStateDTO) => void): () => void {
  if (typeof window !== "undefined" && typeof window.mygo?.on === "function") {
    return window.mygo.on<AppStateDTO>("clipnest:state", listener);
  }
  return () => {};
}

// Mock state used ONLY when previewing the web frontend standalone in a browser
// outside MyGo (e.g., `bun run dev` or headless browser preview).
let mockState: AppStateDTO = {
  roomFingerprint: "914CE359",
  statusText: "同步就绪：LAN · Relay",
  keyMismatchWarning: false,
  activeChannelsSummary: "LAN · Relay",
  channels: {
    lanEnabled: true,
    lanConnected: false,
    lanDetail: "等待同网设备",
    relayEnabled: true,
    relayConnected: true,
    relayURLValid: true,
    relayDetail: "已连接加密中继",
  },
  settings: {
    lanEnabled: true,
    relayEnabled: true,
    relayURL: "wss://relay.example.test",
    defaultRelayURL: "",
    startOnLogin: false,
    monitoringPaused: false,
    deviceID: "win-1",
    deviceName: "Windows 11 PC",
    platform: "windows",
  },
  devices: [
    {
      deviceID: "mac-1",
      deviceName: "MacBook Pro",
      itemCount: 2,
      lastSeenAt: new Date(Date.now() - 2 * 60_000).toISOString(),
      isLocal: false,
    },
    {
      deviceID: "win-1",
      deviceName: "Windows 11 PC",
      itemCount: 1,
      lastSeenAt: new Date(Date.now() - 7 * 60_000).toISOString(),
      isLocal: true,
    },
    {
      deviceID: "iphone-1",
      deviceName: "iPhone 16 Pro",
      itemCount: 1,
      lastSeenAt: new Date(Date.now() - 18 * 60_000).toISOString(),
      isLocal: false,
    },
  ],
  items: [
    {
      id: "demo-1",
      kind: "url",
      text: "https://github.com/hhshii/ClipNest",
      displayPreview: "https://github.com/hhshii/ClipNest",
      hasLocalMedia: false,
      originDeviceID: "mac-1",
      originDeviceName: "MacBook Pro",
      isPinned: true,
      createdAt: new Date(Date.now() - 2 * 60_000).toISOString(),
      updatedAt: new Date(Date.now() - 2 * 60_000).toISOString(),
    },
    {
      id: "demo-2",
      kind: "color",
      text: "#3B76F6",
      displayPreview: "#3B76F6",
      hasLocalMedia: false,
      originDeviceID: "win-1",
      originDeviceName: "Windows 11 PC",
      isPinned: false,
      createdAt: new Date(Date.now() - 7 * 60_000).toISOString(),
      updatedAt: new Date(Date.now() - 7 * 60_000).toISOString(),
    },
    {
      id: "demo-3",
      kind: "text",
      text: "剪存 ClipNest 跨平台端到端加密同步已就绪，支持 Windows / macOS / iOS / Android。",
      displayPreview:
        "剪存 ClipNest 跨平台端到端加密同步已就绪，支持 Windows / macOS / iOS / Android。",
      hasLocalMedia: false,
      originDeviceID: "iphone-1",
      originDeviceName: "iPhone 16 Pro",
      isPinned: false,
      createdAt: new Date(Date.now() - 18 * 60_000).toISOString(),
      updatedAt: new Date(Date.now() - 18 * 60_000).toISOString(),
    },
    {
      id: "demo-4",
      kind: "video",
      mediaFileName: "screen-demo.mp4",
      mediaMimeType: "video/mp4",
      mediaByteSize: 4_820_000,
      formattedSize: "4.6 MB",
      displayPreview: "[screen-demo.mp4 · 4.6 MB]",
      hasLocalMedia: true,
      originDeviceID: "mac-1",
      originDeviceName: "MacBook Pro",
      isPinned: false,
      createdAt: new Date(Date.now() - 42 * 60_000).toISOString(),
      updatedAt: new Date(Date.now() - 42 * 60_000).toISOString(),
    },
  ],
};

function recomputeMockSummary() {
  const parts: string[] = [];
  if (mockState.channels.lanEnabled) parts.push("LAN");
  if (mockState.channels.relayEnabled && mockState.channels.relayURLValid) parts.push("Relay");
  mockState.activeChannelsSummary = parts.length ? parts.join(" · ") : "仅本地模式";
}

export const ClipNestAPI = {
  async getState(): Promise<AppStateDTO> {
    if (isMyGoEnv()) return callGo<AppStateDTO>("ClipNest.GetState");
    return structuredClone(mockState);
  },

  async getItems(query: string, pinnedOnly: boolean, originDeviceID: string): Promise<ClipItemDTO[]> {
    if (isMyGoEnv()) {
      return callGo<ClipItemDTO[]>("ClipNest.GetItems", query, pinnedOnly, originDeviceID);
    }
    const q = query.trim().toLowerCase();
    return structuredClone(
      mockState.items.filter((it) => {
        if (pinnedOnly && !it.isPinned) return false;
        if (originDeviceID && it.originDeviceID !== originDeviceID) return false;
        if (q && !it.displayPreview.toLowerCase().includes(q) && !it.originDeviceName.toLowerCase().includes(q)) {
          return false;
        }
        return true;
      }),
    );
  },

  async pullRecent(): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.PullRecent");
    mockState.statusText = "已是最新，暂无新的远程剪贴板记录";
    return { ok: true, message: mockState.statusText, state: structuredClone(mockState) };
  },

  async toggleChannel(channel: "lan" | "relay", enabled: boolean): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.SetChannelEnabled", channel, enabled);
    if (channel === "lan") {
      mockState.settings.lanEnabled = enabled;
      mockState.channels.lanEnabled = enabled;
      mockState.channels.lanDetail = enabled ? "等待同网设备" : "已关闭";
    } else {
      mockState.settings.relayEnabled = enabled;
      mockState.channels.relayEnabled = enabled;
      mockState.channels.relayConnected = enabled && mockState.channels.relayURLValid;
      mockState.channels.relayDetail = enabled ? "已连接加密中继" : "已关闭";
    }
    recomputeMockSummary();
    mockState.statusText = `${enabled ? "已开启" : "已关闭"} ${channel.toUpperCase()} · ${mockState.activeChannelsSummary}`;
    return { ok: true, state: structuredClone(mockState) };
  },

  async setRelayURL(url: string): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.SetRelayURL", url);
    const trimmed = url.trim();
    const valid = /^(wss|https):\/\/[^\s/]+/i.test(trimmed) || /^(ws|http):\/\/(localhost|127\.\d+\.\d+\.\d+|\[::1\])/i.test(trimmed);
    mockState.settings.relayURL = trimmed;
    mockState.channels.relayURLValid = valid;
    mockState.channels.relayConnected = valid && mockState.settings.relayEnabled;
    recomputeMockSummary();
    mockState.statusText = valid ? "已更新 Relay 地址并重连" : "Relay 地址须使用 wss:// 或 https://";
    return { ok: valid, message: mockState.statusText, state: structuredClone(mockState) };
  },

  async resetRelayURL(): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.ResetRelayURL");
    return this.setRelayURL(mockState.settings.defaultRelayURL);
  },

  async applyPassphrase(passphrase: string): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.ApplyPassphrase", passphrase);
    if (passphrase.trim().length < 8) {
      return { ok: false, message: "口令长度至少 8 个字符", state: structuredClone(mockState) };
    }
    mockState.statusText = "已通过 PBKDF2-SHA256 派生新密钥并切换房间";
    return { ok: true, message: mockState.statusText, state: structuredClone(mockState) };
  },

  async copySyncKey(): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.CopySyncKey");
    mockState.statusText = "同步密钥已私密复制（2 分钟内有效）";
    return { ok: true, message: mockState.statusText, state: structuredClone(mockState) };
  },

  async importSyncKey(rawKey?: string): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.ImportSyncKey", rawKey ?? "");
    mockState.statusText = "已从剪贴板导入同步密钥";
    return { ok: true, message: mockState.statusText, state: structuredClone(mockState) };
  },

  async copyRoomFingerprint(): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.CopyRoomFingerprint");
    mockState.statusText = `已复制房间指纹：${mockState.roomFingerprint}`;
    return { ok: true, message: mockState.statusText, state: structuredClone(mockState) };
  },

  async copyItem(id: string): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.CopyItem", id);
    mockState.statusText = "已写回系统剪贴板，可直接 Ctrl+V 粘贴";
    return { ok: true, state: structuredClone(mockState) };
  },

  async togglePin(id: string): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.TogglePin", id);
    mockState.items = mockState.items.map((it) =>
      it.id === id ? { ...it, isPinned: !it.isPinned } : it,
    );
    return { ok: true, state: structuredClone(mockState) };
  },

  async deleteItem(id: string): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.DeleteItem", id);
    mockState.items = mockState.items.filter((it) => it.id !== id);
    return { ok: true, state: structuredClone(mockState) };
  },

  async revealItem(id: string): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.RevealItem", id);
    mockState.statusText = "已在文件管理器中定位媒体文件";
    return { ok: true, state: structuredClone(mockState) };
  },

  async openURL(url: string): Promise<void> {
    if (isMyGoEnv()) {
      await callGo("ClipNest.OpenURL", url);
      return;
    }
    window.open(url, "_blank", "noopener,noreferrer");
  },

  async setMonitoringPaused(paused: boolean): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.SetMonitoringPaused", paused);
    mockState.settings.monitoringPaused = paused;
    mockState.statusText = paused ? "已暂停剪贴板监听" : `监听已恢复 · ${mockState.activeChannelsSummary}`;
    return { ok: true, state: structuredClone(mockState) };
  },

  async setStartOnLogin(enabled: boolean): Promise<ActionResultDTO> {
    if (isMyGoEnv()) return callGo<ActionResultDTO>("ClipNest.SetStartOnLogin", enabled);
    mockState.settings.startOnLogin = enabled;
    mockState.statusText = enabled ? "已开启开机自动启动" : "已关闭开机自动启动";
    return { ok: true, state: structuredClone(mockState) };
  },

  async quitApp(): Promise<void> {
    if (isMyGoEnv()) {
      await callGo("ClipNest.Quit");
    }
  },
};
