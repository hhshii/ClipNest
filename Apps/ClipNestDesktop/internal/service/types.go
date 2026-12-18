package service

// ClipItemDTO is the JSON shape exposed to the MyGo web frontend.
type ClipItemDTO struct {
	ID               string `json:"id"`
	Kind             string `json:"kind"`
	Text             string `json:"text,omitempty"`
	DisplayPreview   string `json:"displayPreview"`
	ThumbnailDataURL string `json:"thumbnailDataUrl,omitempty"`
	MediaFileName    string `json:"mediaFileName,omitempty"`
	MediaMimeType    string `json:"mediaMimeType,omitempty"`
	MediaByteSize    int    `json:"mediaByteSize,omitempty"`
	FormattedSize    string `json:"formattedSize,omitempty"`
	HasLocalMedia    bool   `json:"hasLocalMedia"`
	OriginDeviceID   string `json:"originDeviceID"`
	OriginDeviceName string `json:"originDeviceName"`
	IsPinned         bool   `json:"isPinned"`
	CreatedAt        string `json:"createdAt"`
	UpdatedAt        string `json:"updatedAt"`
	ExpiresAt        string `json:"expiresAt,omitempty"`
}

// DeviceSummaryDTO describes a known origin device in clipboard history.
type DeviceSummaryDTO struct {
	DeviceID   string `json:"deviceID"`
	DeviceName string `json:"deviceName"`
	ItemCount  int    `json:"itemCount"`
	LastSeenAt string `json:"lastSeenAt"`
	IsLocal    bool   `json:"isLocal"`
}

// ChannelStatusDTO reflects live LAN and Relay toggle + connection state.
type ChannelStatusDTO struct {
	LANEnabled     bool   `json:"lanEnabled"`
	LANConnected   bool   `json:"lanConnected"`
	LANDetail      string `json:"lanDetail"`
	RelayEnabled   bool   `json:"relayEnabled"`
	RelayConnected bool   `json:"relayConnected"`
	RelayURLValid  bool   `json:"relayURLValid"`
	RelayDetail    string `json:"relayDetail"`
}

// SettingsDTO mirrors persisted preferences and runtime defaults.
type SettingsDTO struct {
	LANEnabled       bool   `json:"lanEnabled"`
	RelayEnabled     bool   `json:"relayEnabled"`
	RelayURL         string `json:"relayURL"`
	DefaultRelayURL  string `json:"defaultRelayURL"`
	StartOnLogin     bool   `json:"startOnLogin"`
	MonitoringPaused bool   `json:"monitoringPaused"`
	DeviceID         string `json:"deviceID"`
	DeviceName       string `json:"deviceName"`
	Platform         string `json:"platform"`
}

// AppStateDTO is the full snapshot pushed to the web UI via GetState and
// the "clipnest:state" event.
type AppStateDTO struct {
	Items                 []ClipItemDTO      `json:"items"`
	Devices               []DeviceSummaryDTO `json:"devices"`
	Channels              ChannelStatusDTO   `json:"channels"`
	Settings              SettingsDTO      `json:"settings"`
	RoomFingerprint       string           `json:"roomFingerprint"`
	StatusText            string           `json:"statusText"`
	KeyMismatchWarning    bool             `json:"keyMismatchWarning"`
	ActiveChannelsSummary string           `json:"activeChannelsSummary"`
}

// ActionResultDTO wraps mutations invoked by the frontend.
type ActionResultDTO struct {
	OK      bool        `json:"ok"`
	Message string      `json:"message,omitempty"`
	State   AppStateDTO `json:"state"`
}
