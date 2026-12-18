import { ClipItem } from '../core/ClipItem';
import { ClipDeviceSummary } from '../core/ClipStore';
import { ChannelState } from '../core/SyncCoordinator';
import { createDefaultPreferences, HarmonySyncPreferences } from '../core/SyncSettings';
import { ChannelPill } from '../components/ChannelPill';
import { ClipItemCard } from '../components/ClipItemCard';
import { SettingsSheet } from '../components/SettingsSheet';
import { APP_STORAGE_VM_KEY } from '../entryability/EntryAbility';
import {
  ClipFilterCategory,
  ClipNestViewModel,
  ViewStateSnapshot,
} from '../viewmodel/ClipNestViewModel';

interface CategoryChipDef {
  id: ClipFilterCategory;
  label: string;
}

const CATEGORY_CHIPS: CategoryChipDef[] = [
  { id: 'all', label: '全部' },
  { id: 'pinned', label: '置顶' },
  { id: 'text', label: '文本' },
  { id: 'link', label: '链接' },
  { id: 'media', label: '媒体' },
];

@Entry
@Component
struct Index {
  private viewModel?: ClipNestViewModel;
  private unsubscribe?: () => void;

  @State filteredItems: ClipItem[] = [];
  @State devices: ClipDeviceSummary[] = [];
  @State selectedDeviceID: string = '';
  @State selectedCategory: ClipFilterCategory = 'all';
  @State searchQuery: string = '';
  @State roomFingerprint: string = '--------';
  @State lanState: ChannelState = 'waiting';
  @State relayState: ChannelState = 'waiting';
  @State preferences: HarmonySyncPreferences = createDefaultPreferences('harmony-ui');
  @State keyMismatchWarning: boolean = false;
  @State isPulling: boolean = false;
  @State isUploadingMedia: boolean = false;
  @State toastMessage: string = '';
  @State showingSettings: boolean = false;

  aboutToAppear(): void {
    const vm = AppStorage.get<ClipNestViewModel>(APP_STORAGE_VM_KEY);
    if (vm) {
      this.viewModel = vm;
      this.unsubscribe = vm.subscribe((snap: ViewStateSnapshot) => {
        this.filteredItems = snap.filteredItems;
        this.devices = snap.devices;
        this.selectedDeviceID = snap.selectedDeviceID;
        this.selectedCategory = snap.selectedCategory;
        this.searchQuery = snap.searchQuery;
        this.roomFingerprint = snap.roomFingerprint;
        this.lanState = snap.lanState;
        this.relayState = snap.relayState;
        this.preferences = snap.preferences;
        this.keyMismatchWarning = snap.keyMismatchWarning;
        this.isPulling = snap.isPulling;
        this.isUploadingMedia = snap.isUploadingMedia;
        this.toastMessage = snap.toastMessage;
      });
      void vm.startIfNeeded();
    }
  }

  aboutToDisappear(): void {
    if (this.unsubscribe) {
      this.unsubscribe();
      this.unsubscribe = undefined;
    }
  }

  private statusSummaryText(): string {
    if (this.lanState === 'connected' && this.relayState === 'connected') {
      return 'LAN + Relay 双通道实时加密';
    }
    if (this.lanState === 'connected') {
      return '局域网直连已就绪';
    }
    if (this.relayState === 'connected') {
      return '加密中继已连接';
    }
    if (this.lanState === 'off' && this.relayState === 'off') {
      return '所有同步通道已关闭';
    }
    return '正在发现局域网设备或连接中继...';
  }

  @Builder
  settingsSheetBuilder() {
    SettingsSheet({
      preferences: this.preferences,
      lanState: this.lanState,
      relayState: this.relayState,
      roomFingerprint: this.roomFingerprint,
      onToggleLan: (enabled: boolean) => {
        void this.viewModel?.setLanEnabled(enabled);
      },
      onToggleRelay: (enabled: boolean) => {
        void this.viewModel?.setRelayEnabled(enabled);
      },
      onToggleAutoWrite: (enabled: boolean) => {
        void this.viewModel?.setAutoWriteRemote(enabled);
      },
      onSaveRelayUrl: (url: string) => {
        void this.viewModel?.updateRelayURL(url);
      },
      onResetRelayUrl: () => {
        void this.viewModel?.resetDefaultRelayURL();
      },
      onCopyFingerprint: () => {
        void this.viewModel?.copyRoomFingerprint();
      },
      onApplyPassphrase: (phrase: string) => {
        void this.viewModel?.applyPassphrase(phrase);
      },
      onCopySyncKey: () => {
        void this.viewModel?.copySyncKey();
      },
      onPasteImportSyncKey: () => {
        void this.viewModel?.importSyncKeyFromPasteboard();
      },
      onClose: () => {
        this.showingSettings = false;
      },
    })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        // Header: App title, settings button, clickable LAN/Relay 3-state pills, Room Fingerprint
        Column({ space: 10 }) {
          Row() {
            Text('剪存')
              .fontSize(26)
              .fontWeight(FontWeight.Bold)
              .fontColor('#0F172A')

            Text('ClipNest')
              .fontSize(13)
              .fontColor('#64748B')
              .margin({ left: 8, top: 6 })

            Blank()

            // Tap-to-copy Room Fingerprint badge
            Row({ space: 4 }) {
              Text('房间')
                .fontSize(11)
                .fontColor('#64748B')
              Text(this.roomFingerprint)
                .fontSize(12)
                .fontFamily('monospace')
                .fontWeight(FontWeight.Bold)
                .fontColor('#2563EB')
            }
            .padding({ left: 10, right: 10, top: 6, bottom: 6 })
            .backgroundColor('#EFF6FF')
            .borderRadius(999)
            .margin({ right: 8 })
            .onClick(() => {
              void this.viewModel?.copyRoomFingerprint();
            })

            Button('设置')
              .type(ButtonType.Capsule)
              .height(32)
              .fontSize(13)
              .fontColor('#0F172A')
              .backgroundColor('#E2E8F0')
              .onClick(() => {
                this.showingSettings = true;
              })
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          // Clickable instant LAN & Relay toggle pills (3 states: green / amber / gray)
          Row({ space: 8 }) {
            ChannelPill({
              label: 'LAN',
              state: this.lanState,
              onToggle: () => {
                void this.viewModel?.toggleLanEnabled();
              },
            })

            ChannelPill({
              label: 'Relay',
              state: this.relayState,
              onToggle: () => {
                void this.viewModel?.toggleRelayEnabled();
              },
            })

            Blank()

            Text(`${this.filteredItems.length} 条`)
              .fontSize(12)
              .fontColor('#94A3B8')
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)

          // Live status bar
          Row() {
            Text(this.statusSummaryText())
              .fontSize(12)
              .fontColor('#475569')
              .layoutWeight(1)

            if (this.isPulling || this.isUploadingMedia) {
              LoadingProgress()
                .width(16)
                .height(16)
                .color('#2563EB')
            }
          }
          .width('100%')
          .padding({ left: 12, right: 12, top: 7, bottom: 7 })
          .backgroundColor('#FFFFFF')
          .borderRadius(10)
        }
        .padding({ left: 16, right: 16, top: 14, bottom: 8 })
        .width('100%')

        // Key mismatch warning banner
        if (this.keyMismatchWarning) {
          Row({ space: 8 }) {
            Text('检测到其他设备密钥不一致，点此统一口令或导入密钥')
              .fontSize(13)
              .fontColor('#B45309')
              .layoutWeight(1)
            Text('去配对 ›')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor('#B45309')
          }
          .width('100%')
          .padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .margin({ left: 16, right: 16, bottom: 8 })
          .backgroundColor('#FEF3C7')
          .borderRadius(12)
          .onClick(() => {
            this.showingSettings = true;
          })
        }

        // Search input + Category filter chips
        Column({ space: 8 }) {
          Search({ value: this.searchQuery, placeholder: '搜索内容、域名或设备' })
            .height(38)
            .backgroundColor('#FFFFFF')
            .borderRadius(12)
            .onChange((value: string) => {
              this.viewModel?.setSearchQuery(value);
            })

          Scroll() {
            Row({ space: 8 }) {
              ForEach(CATEGORY_CHIPS, (chip: CategoryChipDef) => {
                Text(chip.label)
                  .fontSize(13)
                  .fontWeight(
                    this.selectedCategory === chip.id ? FontWeight.Bold : FontWeight.Medium
                  )
                  .fontColor(this.selectedCategory === chip.id ? '#FFFFFF' : '#334155')
                  .padding({ left: 14, right: 14, top: 6, bottom: 6 })
                  .backgroundColor(this.selectedCategory === chip.id ? '#2563EB' : '#FFFFFF')
                  .borderRadius(999)
                  .onClick(() => {
                    this.viewModel?.setCategory(chip.id);
                  })
              }, (chip: CategoryChipDef) => chip.id)
            }
          }
          .scrollable(ScrollDirection.Horizontal)
          .scrollBar(BarState.Off)
          .width('100%')

          if (this.devices.length > 1) {
            Scroll() {
              Row({ space: 8 }) {
                Text('全部设备')
                  .fontSize(12)
                  .fontWeight(
                    this.selectedDeviceID.length === 0 ? FontWeight.Bold : FontWeight.Medium
                  )
                  .fontColor(this.selectedDeviceID.length === 0 ? '#FFFFFF' : '#475569')
                  .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                  .backgroundColor(this.selectedDeviceID.length === 0 ? '#0F172A' : '#FFFFFF')
                  .borderRadius(999)
                  .onClick(() => {
                    this.viewModel?.setSelectedDeviceID('');
                  })

                ForEach(this.devices, (dev: ClipDeviceSummary) => {
                  Text(
                    `${dev.deviceID === this.preferences.deviceID ? '本机' : dev.deviceName} (${dev.itemCount})`
                  )
                    .fontSize(12)
                    .fontWeight(
                      this.selectedDeviceID === dev.deviceID ? FontWeight.Bold : FontWeight.Medium
                    )
                    .fontColor(this.selectedDeviceID === dev.deviceID ? '#FFFFFF' : '#475569')
                    .padding({ left: 12, right: 12, top: 5, bottom: 5 })
                    .backgroundColor(
                      this.selectedDeviceID === dev.deviceID ? '#0F172A' : '#FFFFFF'
                    )
                    .borderRadius(999)
                    .onClick(() => {
                      this.viewModel?.setSelectedDeviceID(
                        this.selectedDeviceID === dev.deviceID ? '' : dev.deviceID
                      );
                    })
                }, (dev: ClipDeviceSummary) => `${dev.deviceID}_${dev.itemCount}`)
              }
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
          }
        }
        .padding({ left: 16, right: 16, bottom: 8 })
        .width('100%')

        // History list with pull-to-refresh
        Refresh({ refreshing: this.isPulling }) {
          if (this.filteredItems.length === 0) {
            Column({ space: 10 }) {
              Text('暂无剪贴板记录')
                .fontSize(17)
                .fontWeight(FontWeight.Medium)
                .fontColor('#334155')
              Text('点击下方「粘贴」安全按钮即可一键免权限同步系统剪贴板，或点击「发媒体」发送图片与视频。')
                .fontSize(13)
                .lineHeight(20)
                .textAlign(TextAlign.Center)
                .fontColor('#64748B')
                .padding({ left: 28, right: 28 })
            }
            .width('100%')
            .height('100%')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          } else {
            List({ space: 10 }) {
              ForEach(this.filteredItems, (item: ClipItem) => {
                ListItem() {
                  ClipItemCard({
                    item: item,
                    localMediaUri: this.viewModel?.mediaFilePath(item) ?? '',
                    onCopy: () => {
                      void this.viewModel?.copyItem(item, false);
                    },
                    onCleanCopyUrl: () => {
                      void this.viewModel?.copyItem(item, true);
                    },
                    onTogglePin: () => {
                      void this.viewModel?.togglePin(item);
                    },
                    onDelete: () => {
                      void this.viewModel?.deleteItem(item);
                    },
                  })
                }
              }, (item: ClipItem) => `${item.id}_${item.updatedAt.getTime()}_${item.isPinned}`)
            }
            .width('100%')
            .height('100%')
            .padding({ left: 16, right: 16, top: 4, bottom: 110 })
            .scrollBar(BarState.Auto)
          }
        }
        .layoutWeight(1)
        .onRefreshing(() => {
          void this.viewModel?.pullLatestFromRelay(false);
        })
      }
      .width('100%')
      .height('100%')
      .backgroundColor('#F5F7FA')

      // Floating bottom bar with official HarmonyOS PasteButton Security Component + Media Picker + Pull
      Column({ space: 8 }) {
        if (this.toastMessage.length > 0) {
          Text(this.toastMessage)
            .fontSize(13)
            .fontColor('#FFFFFF')
            .padding({ left: 14, right: 14, top: 8, bottom: 8 })
            .backgroundColor('#0F172AE0')
            .borderRadius(999)
        }

        Row({ space: 10 }) {
          // Official HarmonyOS NEXT PasteButton Security Component:
          // Grants 1-tap system pasteboard read WITHOUT needing restricted READ_PASTEBOARD permission!
          PasteButton({
            icon: PasteIconStyle.LINES,
            text: PasteDescription.PASTE,
            buttonType: ButtonType.Capsule,
          })
            .height(44)
            .fontSize(15)
            .backgroundColor('#2563EB')
            .fontColor('#FFFFFF')
            .layoutWeight(1)
            .onClick((_event: ClickEvent, result: PasteButtonOnClickResult) => {
              if (result === PasteButtonOnClickResult.SUCCESS) {
                void this.viewModel?.syncFromSystemPasteboard();
              }
            })

          Button('发媒体')
            .type(ButtonType.Capsule)
            .height(44)
            .fontSize(14)
            .fontColor('#0F172A')
            .backgroundColor('#FFFFFF')
            .border({ width: 1, color: '#E2E8F0' })
            .onClick(() => {
              void this.viewModel?.pickAndSendMedia();
            })

          Button('拉取')
            .type(ButtonType.Capsule)
            .height(44)
            .fontSize(14)
            .fontColor('#2563EB')
            .backgroundColor('#EFF6FF')
            .onClick(() => {
              void this.viewModel?.pullLatestFromRelay(false);
            })
        }
        .width('92%')
        .padding({ left: 12, right: 12, top: 10, bottom: 10 })
        .backgroundColor('#FFFFFFF2')
        .borderRadius(999)
        .shadow({ radius: 16, color: '#0F172A22', offsetX: 0, offsetY: 4 })
      }
      .margin({ bottom: 18 })
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .bindSheet($$this.showingSettings, this.settingsSheetBuilder(), {
      height: SheetSize.LARGE,
      dragBar: true,
      backgroundColor: '#F5F7FA',
      onDisappear: () => {
        this.showingSettings = false;
      },
    })
  }
}
