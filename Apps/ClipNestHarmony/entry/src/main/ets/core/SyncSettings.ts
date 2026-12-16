import { DEFAULT_RELAY_URL, validateRelayBaseURL } from './RelayEndpoint';

export const HARMONY_BUNDLE_NAME: string = 'app.fawen.clipnest';
export const BONJOUR_SERVICE_TYPE: string = '_clipnest._tcp';

export interface HarmonySyncPreferences {
  lanEnabled: boolean;
  relayEnabled: boolean;
  relayURL: string;
  autoWriteRemoteToPasteboard: boolean;
  deviceID: string;
  deviceName: string;
}

export function createDefaultPreferences(
  deviceID: string,
  deviceName: string = 'HarmonyOS 设备'
): HarmonySyncPreferences {
  return {
    lanEnabled: true,
    relayEnabled: DEFAULT_RELAY_URL.trim().length > 0,
    relayURL: DEFAULT_RELAY_URL,
    autoWriteRemoteToPasteboard: true,
    deviceID,
    deviceName,
  };
}

export function normalizedRelayURL(prefs: HarmonySyncPreferences): string | undefined {
  return validateRelayBaseURL(prefs.relayURL);
}

export function clonePreferences(prefs: HarmonySyncPreferences): HarmonySyncPreferences {
  return {
    lanEnabled: prefs.lanEnabled,
    relayEnabled: prefs.relayEnabled,
    relayURL: prefs.relayURL,
    autoWriteRemoteToPasteboard: prefs.autoWriteRemoteToPasteboard,
    deviceID: prefs.deviceID,
    deviceName: prefs.deviceName,
  };
}
