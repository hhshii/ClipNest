import { E2EECrypto } from '../core/E2EECrypto';
import { DEFAULT_RELAY_URL, RELAY_URL_PLACEHOLDER, validateRelayBaseURL } from '../core/RelayEndpoint';
import { ChannelState } from '../core/SyncCoordinator';
import { HarmonySyncPreferences } from '../core/SyncSettings';
import { ChannelPill } from './ChannelPill';

/**
 * HarmonyOS NEXT Sync Settings sheet (`bindSheet`):
 * - Independent instant LAN / Relay toggles (noting iCloud is Apple-only)
 * - Auto-write remote clips to system pasteboard toggle
 * - Relay URL input + live validation + optional reset default
 * - Room Fingerprint tap-to-copy
 * - Passphrase input (min 8 chars)
 * - Copy sync key (`clipnest-key:...`) + HarmonyOS `PasteButton` import sync key
 */
@Component
export struct SettingsSheet {
  @Require @Prop preferences: HarmonySyncPreferences;
  @Prop lanState: ChannelState = 'off';
  @Prop relayState: ChannelState = 'off';
  @Prop roomFingerprint: string = '--------';

  @State relayUrlDraft: string = DEFAULT_RELAY_URL;
  @State passphraseDraft: string = '';
  @State inlineFeedback: string = '';

  onToggleLan: (enabled: boolean) => void = () => {};
  onToggleRelay: (enabled: boolean) => void = () => {};
  onToggleAutoWrite: (enabled: boolean) => void = () => {};
  onSaveRelayUrl: (url: string) => void = () => {};
  onResetRelayUrl: () => void = () => {};
  onCopyFingerprint: () => void = () => {};
  onApplyPassphrase: (passphrase: string) => void = () => {};
  onCopySyncKey: () => void = () => {};
  onPasteImportSyncKey: () => void = () => {};
  onClose: () => void = () => {};

  aboutToAppear(): void {
    this.relayUrlDraft = this.preferences.relayURL;
  }

  private isRelayUrlValid(): boolean {
    return validateRelayBaseURL(this.relayUrlDraft) !== undefined;
  }

  private isPassphraseValid(): boolean {
    return this.passphraseDraft.trim().length >= E2EECrypto.MINIMUM_PASSPHRASE_LENGTH;
  }

  build() {
    Column() {
      // Sheet header
      Row() {
        Text('同步设置')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor('#0F172A')
        Blank()
        Button('完成')
          .type(ButtonType.Capsule)
          .height(32)
          .fontSize(14)
          .fontColor('#FFFFFF')
          .backgroundColor('#2563EB')
          .onClick(() => {
            this.onClose();
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 18, bottom: 12 })

      Scroll() {
        Column({ space: 16 }) {
          // 1. Live channel status + room fingerprint
          Column({ space: 12 }) {
            Text('实时通道状态')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#64748B')
              .width('100%')

            Row({ space: 10 }) {
              ChannelPill({
                label: 'LAN',
                state: this.lanState,
                onToggle: () => {
                  this.onToggleLan(!this.preferences.lanEnabled);
                },
              })
              ChannelPill({
                label: 'Relay',
                state: this.relayState,
                onToggle: () => {
                  this.onToggleRelay(!this.preferences.relayEnabled);
                },
              })
            }
            .width('100%')

            Row() {
              Column({ space: 2 }) {
                Text('房间指纹')
                  .fontSize(15)
                  .fontColor('#0F172A')
                Text('所有设备房间指纹一致即可加密互通')
                  .fontSize(12)
                  .fontColor('#64748B')
              }
              .alignItems(HorizontalAlign.Start)

              Blank()

              Row({ space: 6 }) {
                Text(this.roomFingerprint)
                  .fontSize(15)
                  .fontFamily('monospace')
                  .fontWeight(FontWeight.Bold)
                  .fontColor('#2563EB')
                Text('复制')
                  .fontSize(12)
                  .fontColor('#2563EB')
              }
              .padding({ left: 10, right: 10, top: 6, bottom: 6 })
              .backgroundColor('#EFF6FF')
              .borderRadius(10)
              .onClick(() => {
                this.onCopyFingerprint();
                this.inlineFeedback = `已复制房间指纹 ${this.roomFingerprint}`;
              })
            }
            .width('100%')
          }
          .padding(16)
          .backgroundColor('#FFFFFF')
          .borderRadius(16)

          // 2. Independent instant channel toggles + HarmonyOS clipboard behavior
          Column({ space: 14 }) {
            Text('同步通道与剪贴板行为')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#64748B')
              .width('100%')

            Row() {
              Column({ space: 2 }) {
                Text('局域网直连 (LAN)')
                  .fontSize(15)
                  .fontColor('#0F172A')
                Text('同 Wi-Fi 下 mDNS 自动发现，大视频高速直传')
                  .fontSize(12)
                  .fontColor('#64748B')
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.preferences.lanEnabled })
                .selectedColor('#16A34A')
                .onChange((isOn: boolean) => {
                  this.onToggleLan(isOn);
                })
            }
            .width('100%')

            Divider().color('#F1F5F9')

            Row() {
              Column({ space: 2 }) {
                Text('加密中继 (Relay)')
                  .fontSize(15)
                  .fontColor('#0F172A')
                Text('跨网络实时同步，大媒体自动分块加密中转')
                  .fontSize(12)
                  .fontColor('#64748B')
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.preferences.relayEnabled })
                .selectedColor('#16A34A')
                .onChange((isOn: boolean) => {
                  this.onToggleRelay(isOn);
                })
            }
            .width('100%')

            Divider().color('#F1F5F9')

            Row() {
              Column({ space: 2 }) {
                Text('收到远程内容自动写入剪贴板')
                  .fontSize(15)
                  .fontColor('#0F172A')
                Text('其他设备发来的文本与图片直接进入本机剪贴板')
                  .fontSize(12)
                  .fontColor('#64748B')
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)

              Toggle({ type: ToggleType.Switch, isOn: this.preferences.autoWriteRemoteToPasteboard })
                .selectedColor('#2563EB')
                .onChange((isOn: boolean) => {
                  this.onToggleAutoWrite(isOn);
                })
            }
            .width('100%')

            Text('注：iCloud (CloudKit) 归档通道仅限 Apple 生态设备；鸿蒙端通过 LAN + Relay 与 macOS / iOS / Windows / Android 100% 端到端加密互通。')
              .fontSize(12)
              .lineHeight(18)
              .fontColor('#64748B')
              .padding(10)
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .width('100%')
          }
          .padding(16)
          .backgroundColor('#FFFFFF')
          .borderRadius(16)

          // 3. Relay URL configuration
          Column({ space: 10 }) {
            Text('中继服务器地址')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#64748B')
              .width('100%')

            TextInput({
              placeholder: RELAY_URL_PLACEHOLDER,
              text: this.relayUrlDraft,
            })
              .type(InputType.Normal)
              .fontSize(14)
              .backgroundColor('#F8FAFC')
              .borderRadius(10)
              .height(42)
              .onChange((value: string) => {
                this.relayUrlDraft = value;
              })

            if (!this.isRelayUrlValid()) {
              Text('请输入有效的 wss:// 或 https:// 地址（明文 ws:// / http:// 仅允许本机回环地址）')
                .fontSize(12)
                .fontColor('#D97706')
                .width('100%')
            }

            Row({ space: 10 }) {
              Button('保存中继地址')
                .type(ButtonType.Capsule)
                .height(34)
                .fontSize(13)
                .backgroundColor(this.isRelayUrlValid() ? '#2563EB' : '#CBD5E1')
                .enabled(this.isRelayUrlValid())
                .onClick(() => {
                  this.onSaveRelayUrl(this.relayUrlDraft);
                  this.inlineFeedback = '已保存并应用新的中继地址';
                })

              if (DEFAULT_RELAY_URL.length > 0) {
                Button('恢复默认')
                  .type(ButtonType.Capsule)
                  .height(34)
                  .fontSize(13)
                  .fontColor('#475569')
                  .backgroundColor('#F1F5F9')
                  .onClick(() => {
                    this.relayUrlDraft = DEFAULT_RELAY_URL;
                    this.onResetRelayUrl();
                    this.inlineFeedback = '已恢复默认中继地址';
                  })
              }
            }
            .width('100%')
          }
          .padding(16)
          .backgroundColor('#FFFFFF')
          .borderRadius(16)

          // 4. Multi-device E2EE pairing (passphrase + sync key + PasteButton import)
          Column({ space: 12 }) {
            Text('多设备端到端加密配对')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#64748B')
              .width('100%')

            Row({ space: 8 }) {
              TextInput({
                placeholder: '输入同步口令（至少 8 位）',
                text: this.passphraseDraft,
              })
                .type(InputType.Password)
                .fontSize(14)
                .backgroundColor('#F8FAFC')
                .borderRadius(10)
                .height(42)
                .layoutWeight(1)
                .onChange((value: string) => {
                  this.passphraseDraft = value;
                })

              Button('应用')
                .type(ButtonType.Capsule)
                .height(40)
                .fontSize(14)
                .backgroundColor(this.isPassphraseValid() ? '#2563EB' : '#CBD5E1')
                .enabled(this.isPassphraseValid())
                .onClick(() => {
                  const phrase = this.passphraseDraft.trim();
                  this.onApplyPassphrase(phrase);
                  this.passphraseDraft = '';
                  this.inlineFeedback = '正在使用 PBKDF2-SHA256 派生并更新房间密钥';
                })
            }
            .width('100%')

            Divider().color('#F1F5F9')

            Row({ space: 10 }) {
              Button('复制同步密钥')
                .type(ButtonType.Capsule)
                .height(38)
                .fontSize(13)
                .fontColor('#0F172A')
                .backgroundColor('#F1F5F9')
                .layoutWeight(1)
                .onClick(() => {
                  this.onCopySyncKey();
                  this.inlineFeedback = '已复制 clipnest-key:... 到剪贴板';
                })

              // Official HarmonyOS NEXT Security Component: reads clipboard with zero permission prompts!
              PasteButton({
                icon: PasteIconStyle.LINES,
                text: PasteDescription.PASTE,
                buttonType: ButtonType.Capsule,
              })
                .height(38)
                .fontSize(13)
                .backgroundColor('#2563EB')
                .fontColor('#FFFFFF')
                .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
                  if (result === PasteButtonOnClickResult.SUCCESS) {
                    this.onPasteImportSyncKey();
                    this.inlineFeedback = '已从剪贴板尝试导入同步密钥';
                  }
                })
            }
            .width('100%')

            if (this.inlineFeedback.length > 0) {
              Text(this.inlineFeedback)
                .fontSize(12)
                .fontColor('#16A34A')
                .width('100%')
            }

            Text('使用 PBKDF2-HMAC-SHA256 (600,000 次迭代) + HKDF-SHA256 + AES-256-GCM 端到端加密。一端复制同步密钥后，点击「粘贴」安全控件即可免权限弹窗一键导入。')
              .fontSize(12)
              .lineHeight(18)
              .fontColor('#64748B')
              .width('100%')
          }
          .padding(16)
          .backgroundColor('#FFFFFF')
          .borderRadius(16)
        }
        .padding({ left: 16, right: 16, bottom: 32 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F5F7FA')
  }
}
