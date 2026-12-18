export type ClipKind = "text" | "url" | "image" | "video" | "color" | "file";

export interface ClipItemDTO {
  id: string;
  kind: ClipKind;
  text?: string;
  displayPreview: string;
  thumbnailDataUrl?: string;
  mediaFileName?: string;
  mediaMimeType?: string;
  mediaByteSize?: number;
  formattedSize?: string;
  hasLocalMedia: boolean;
  originDeviceID: string;
  originDeviceName: string;
  isPinned: boolean;
  createdAt: string;
  updatedAt: string;
  expiresAt?: string;
}

export interface DeviceSummaryDTO {
  deviceID: string;
  deviceName: string;
  itemCount: number;
  lastSeenAt: string;
  isLocal: boolean;
}

export interface ChannelStatusDTO {
  lanEnabled: boolean;
  lanConnected: boolean;
  lanDetail: string;
  relayEnabled: boolean;
  relayConnected: boolean;
  relayURLValid: boolean;
  relayDetail: string;
}

export interface SettingsDTO {
  lanEnabled: boolean;
  relayEnabled: boolean;
  relayURL: string;
  defaultRelayURL: string;
  startOnLogin: boolean;
  monitoringPaused: boolean;
  deviceID: string;
  deviceName: string;
  platform: string;
}

export interface AppStateDTO {
  items: ClipItemDTO[];
  devices: DeviceSummaryDTO[];
  channels: ChannelStatusDTO;
  settings: SettingsDTO;
  roomFingerprint: string;
  statusText: string;
  keyMismatchWarning: boolean;
  activeChannelsSummary: string;
}

export interface ActionResultDTO {
  ok: boolean;
  message?: string;
  state: AppStateDTO;
}
