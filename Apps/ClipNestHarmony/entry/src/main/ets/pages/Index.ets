import { ClipItem } from '../core/ClipItem';
import { ClipDeviceSummary } from '../core/ClipStore';
import { ChannelPill } from '../components/ChannelPill';
import { ClipItemCard } from '../components/ClipItemCard';
import { SettingsSheet } from '../components/SettingsSheet';
import { APP_STORAGE_VM_KEY } from '../entryability/EntryAbility';
import {
  ClipFilterCategory, ClipNestViewModel, createInitialViewState, ViewStateSnapshot,
} from '../viewmodel/ClipNestViewModel';

interface CategoryChipDef { id: ClipFilterCategory; label: string; }

const CATEGORY_CHIPS: CategoryChipDef[] = [
  { id: 'all', label: '全部' }, { id: 'pinned', label: '置顶' },
  { id: 'text', label: '文本' }, { id: 'link', label: '链接' }, { id: 'media', label: '媒体' },
];

@Entry
@Component
struct Index {
  private viewModel?: ClipNestViewModel;
  private unsubscribe?: () => void;
  @State snap: ViewStateSnapshot = createInitialViewState('harmony-ui');
  @State showingSettings: boolean = false;

  aboutToAppear(): void {
    const vm = AppStorage.get<ClipNestViewModel>(APP_STORAGE_VM_KEY);
    if (!vm) return;
    this.viewModel = vm;
    this.unsubscribe = vm.subscribe((next: ViewStateSnapshot) => { this.snap = next; });
    void vm.startIfNeeded();
  }

  aboutToDisappear(): void {
    if (this.unsubscribe) { this.unsubscribe(); this.unsubscribe = undefined; }
  }

  private statusSummaryText(): string {
    const lan = this.snap.lanState;
    const relay = this.snap.relayState;
    if (lan === 'connected' && relay === 'connected') return 'LAN + Relay 双通道实时加密';
    if (lan === 'connected') return '局域网直连已就绪';
    if (relay === 'connected') return '加密中继已连接';
    return lan === 'off' && relay === 'off' ? '所有同步通道已关闭' : '正在发现局域网设备或连接中继...';
  }

  @Builder
  filterChip(label: string, active: boolean, activeBg: string, size: number, padX: number, padY: number, onTap: () => void) {
    Text(label).fontSize(size).fontWeight(active ? FontWeight.Bold : FontWeight.Medium)
      .fontColor(active ? '#FFFFFF' : '#334155').padding({ left: padX, right: padX, top: padY, bottom: padY })
      .backgroundColor(active ? activeBg : '#FFFFFF').borderRadius(999).onClick(() => onTap())
  }

  @Builder
  settingsSheetBuilder() {
    SettingsSheet({
      preferences: this.snap.preferences, lanState: this.snap.lanState,
      relayState: this.snap.relayState, roomFingerprint: this.snap.roomFingerprint,
      onToggleLan: (v: boolean) => { void this.viewModel?.setLanEnabled(v); },
      onToggleRelay: (v: boolean) => { void this.viewModel?.setRelayEnabled(v); },
      onToggleAutoWrite: (v: boolean) => { void this.viewModel?.setAutoWriteRemote(v); },
      onSaveRelayUrl: (url: string) => { void this.viewModel?.updateRelayURL(url); },
      onResetRelayUrl: () => { void this.viewModel?.resetDefaultRelayURL(); },
      onCopyFingerprint: () => { void this.viewModel?.copyRoomFingerprint(); },
      onApplyPassphrase: (p: string) => { void this.viewModel?.applyPassphrase(p); },
      onCopySyncKey: () => { void this.viewModel?.copySyncKey(); },
      onPasteImportSyncKey: () => { void this.viewModel?.importSyncKeyFromPasteboard(); },
      onClose: () => { this.showingSettings = false; },
    })
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        Column({ space: 10 }) {
          Row() {
            Text('剪存').fontSize(26).fontWeight(FontWeight.Bold).fontColor('#0F172A')
            Text('ClipNest').fontSize(13).fontColor('#64748B').margin({ left: 8, top: 6 })
            Blank()
            Row({ space: 4 }) {
              Text('房间').fontSize(11).fontColor('#64748B')
              Text(this.snap.roomFingerprint).fontSize(12).fontFamily('monospace').fontWeight(FontWeight.Bold).fontColor('#2563EB')
            }.padding({ left: 10, right: 10, top: 6, bottom: 6 }).backgroundColor('#EFF6FF')
            .borderRadius(999).margin({ right: 8 }).onClick(() => { void this.viewModel?.copyRoomFingerprint(); })
            Button('设置').type(ButtonType.Capsule).height(32).fontSize(13).fontColor('#0F172A').backgroundColor('#E2E8F0')
              .onClick(() => { this.showingSettings = true; })
          }.width('100%').alignItems(VerticalAlign.Center)

          Row({ space: 8 }) {
            ChannelPill({ label: 'LAN', state: this.snap.lanState, onToggle: () => { void this.viewModel?.toggleLanEnabled(); } })
            ChannelPill({ label: 'Relay', state: this.snap.relayState, onToggle: () => { void this.viewModel?.toggleRelayEnabled(); } })
            Blank()
            Text(`${this.snap.filteredItems.length} 条`).fontSize(12).fontColor('#94A3B8')
          }.width('100%').alignItems(VerticalAlign.Center)

          Row() {
            Text(this.statusSummaryText()).fontSize(12).fontColor('#475569').layoutWeight(1)
            if (this.snap.isPulling || this.snap.isUploadingMedia) LoadingProgress().width(16).height(16).color('#2563EB')
          }.width('100%').padding({ left: 12, right: 12, top: 7, bottom: 7 }).backgroundColor('#FFFFFF').borderRadius(10)
        }.padding({ left: 16, right: 16, top: 14, bottom: 8 }).width('100%')

        if (this.snap.keyMismatchWarning) {
          Row({ space: 8 }) {
            Text('检测到其他设备密钥不一致，点此统一口令或导入密钥').fontSize(13).fontColor('#B45309').layoutWeight(1)
            Text('去配对 ›').fontSize(13).fontWeight(FontWeight.Medium).fontColor('#B45309')
          }.width('100%').padding({ left: 14, right: 14, top: 10, bottom: 10 })
          .margin({ left: 16, right: 16, bottom: 8 }).backgroundColor('#FEF3C7').borderRadius(12)
          .onClick(() => { this.showingSettings = true; })
        }

        Column({ space: 8 }) {
          Search({ value: this.snap.searchQuery, placeholder: '搜索内容、域名或设备' })
            .height(38).backgroundColor('#FFFFFF').borderRadius(12)
            .onChange((value: string) => this.viewModel?.setSearchQuery(value))
          Scroll() {
            Row({ space: 8 }) {
              ForEach(CATEGORY_CHIPS, (chip: CategoryChipDef) => {
                this.filterChip(chip.label, this.snap.selectedCategory === chip.id, '#2563EB', 13, 14, 6,
                  () => this.viewModel?.setCategory(chip.id))
              }, (chip: CategoryChipDef) => chip.id)
            }
          }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')

          if (this.snap.devices.length > 1) {
            Scroll() {
              Row({ space: 8 }) {
                this.filterChip('全部设备', this.snap.selectedDeviceID.length === 0, '#0F172A', 12, 12, 5,
                  () => this.viewModel?.setSelectedDeviceID(''))
                ForEach(this.snap.devices, (dev: ClipDeviceSummary) => {
                  this.filterChip(
                    `${dev.deviceID === this.snap.preferences.deviceID ? '本机' : dev.deviceName} (${dev.itemCount})`,
                    this.snap.selectedDeviceID === dev.deviceID, '#0F172A', 12, 12, 5,
                    () => this.viewModel?.setSelectedDeviceID(this.snap.selectedDeviceID === dev.deviceID ? '' : dev.deviceID)
                  )
                }, (dev: ClipDeviceSummary) => `${dev.deviceID}_${dev.itemCount}`)
              }
            }.scrollable(ScrollDirection.Horizontal).scrollBar(BarState.Off).width('100%')
          }
        }.padding({ left: 16, right: 16, bottom: 8 }).width('100%')

        Refresh({ refreshing: this.snap.isPulling }) {
          if (this.snap.filteredItems.length === 0) {
            Column({ space: 10 }) {
              Text('暂无剪贴板记录').fontSize(17).fontWeight(FontWeight.Medium).fontColor('#334155')
              Text('点击下方「粘贴」安全按钮即可一键免权限同步系统剪贴板，或点击「发媒体」发送图片与视频。')
                .fontSize(13).lineHeight(20).textAlign(TextAlign.Center).fontColor('#64748B').padding({ left: 28, right: 28 })
            }.width('100%').height('100%').justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
          } else {
            List({ space: 10 }) {
              ForEach(this.snap.filteredItems, (item: ClipItem) => {
                ListItem() {
                  ClipItemCard({
                    item, localMediaUri: this.viewModel?.mediaFilePath(item) ?? '',
                    onCopy: () => { void this.viewModel?.copyItem(item, false); },
                    onCleanCopyUrl: () => { void this.viewModel?.copyItem(item, true); },
                    onTogglePin: () => { void this.viewModel?.togglePin(item); },
                    onDelete: () => { void this.viewModel?.deleteItem(item); },
                  })
                }
              }, (item: ClipItem) => `${item.id}_${item.updatedAt.getTime()}_${item.isPinned}`)
            }.width('100%').height('100%').padding({ left: 16, right: 16, top: 4, bottom: 110 }).scrollBar(BarState.Auto)
          }
        }.layoutWeight(1).onRefreshing(() => { void this.viewModel?.pullLatestFromRelay(false); })
      }.width('100%').height('100%').backgroundColor('#F5F7FA')

      Column({ space: 8 }) {
        if (this.snap.toastMessage.length > 0) {
          Text(this.snap.toastMessage).fontSize(13).fontColor('#FFFFFF')
            .padding({ left: 14, right: 14, top: 8, bottom: 8 }).backgroundColor('#0F172AE0').borderRadius(999)
        }
        Row({ space: 10 }) {
          PasteButton({ icon: PasteIconStyle.LINES, text: PasteDescription.PASTE, buttonType: ButtonType.Capsule })
            .height(44).fontSize(15).backgroundColor('#2563EB').fontColor('#FFFFFF').layoutWeight(1)
            .onClick((_e: ClickEvent, result: PasteButtonOnClickResult) => {
              if (result === PasteButtonOnClickResult.SUCCESS) void this.viewModel?.syncFromSystemPasteboard();
            })
          Button('发媒体').type(ButtonType.Capsule).height(44).fontSize(14).fontColor('#0F172A')
            .backgroundColor('#FFFFFF').border({ width: 1, color: '#E2E8F0' })
            .onClick(() => { void this.viewModel?.pickAndSendMedia(); })
          Button('拉取').type(ButtonType.Capsule).height(44).fontSize(14).fontColor('#2563EB').backgroundColor('#EFF6FF')
            .onClick(() => { void this.viewModel?.pullLatestFromRelay(false); })
        }.width('92%').padding({ left: 12, right: 12, top: 10, bottom: 10 })
        .backgroundColor('#FFFFFFF2').borderRadius(999).shadow({ radius: 16, color: '#0F172A22', offsetX: 0, offsetY: 4 })
      }.margin({ bottom: 18 }).alignItems(HorizontalAlign.Center)
    }.width('100%').height('100%')
    .bindSheet($$this.showingSettings, this.settingsSheetBuilder(), {
      height: SheetSize.LARGE, dragBar: true, backgroundColor: '#F5F7FA',
      onDisappear: () => { this.showingSettings = false; },
    })
  }
}
