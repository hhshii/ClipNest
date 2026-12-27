import { DEFAULT_RELAY_URL, validateRelayBaseURL } from './RelayEndpoint';

export const HARMONY_BUNDLE_NAME = 'app.fawen.clipnest';
export const BONJOUR_SERVICE_TYPE = '_clipnest._tcp';

export interface HarmonySyncPreferences {
  lanEnabled: boolean;
  relayEnabled: boolean;
  relayURL: string;
  autoWriteRemoteToPasteboard: boolean;
  deviceID: string;
  deviceName: string;
}

export function createDefaultPreferences(deviceID: string, deviceName: string = 'HarmonyOS 设备'): HarmonySyncPreferences {
  return {
    lanEnabled: true,
    relayEnabled: DEFAULT_RELAY_URL.trim().length > 0,
    relayURL: DEFAULT_RELAY_URL,
    autoWriteRemoteToPasteboard: true,
    deviceID,
    deviceName,
  };
}

export const normalizedRelayURL = (prefs: HarmonySyncPreferences): string | undefined => validateRelayBaseURL(prefs.relayURL);

export function clonePreferences(p: HarmonySyncPreferences): HarmonySyncPreferences {
  return {
    lanEnabled: p.lanEnabled, relayEnabled: p.relayEnabled, relayURL: p.relayURL,
    autoWriteRemoteToPasteboard: p.autoWriteRemoteToPasteboard, deviceID: p.deviceID, deviceName: p.deviceName,
  };
}
