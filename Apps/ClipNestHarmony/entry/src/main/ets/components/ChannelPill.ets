import { ChannelState } from '../core/SyncCoordinator';

/**
 * Clickable 3-state channel toggle pill for LAN and Relay:
 * - `connected`: Green dot + soft emerald pill
 * - `waiting`: Amber dot + soft amber pill
 * - `off`: Gray dot + muted neutral pill
 */
@Component
export struct ChannelPill {
  @Prop label: string = 'LAN';
  @Prop state: ChannelState = 'off';
  onToggle: () => void = () => {};

  private dotColor(): string {
    if (this.state === 'connected') {
      return '#16A34A';
    }
    if (this.state === 'waiting') {
      return '#D97706';
    }
    return '#9CA3AF';
  }

  private pillBgColor(): string {
    if (this.state === 'connected') {
      return '#E8F7EE';
    }
    if (this.state === 'waiting') {
      return '#FEF3C7';
    }
    return '#ECEEF2';
  }

  private labelColor(): string {
    if (this.state === 'connected') {
      return '#166534';
    }
    if (this.state === 'waiting') {
      return '#92400E';
    }
    return '#6B7280';
  }

  private stateText(): string {
    if (this.state === 'connected') {
      return '已连';
    }
    if (this.state === 'waiting') {
      return '等待';
    }
    return '已关';
  }

  build() {
    Row({ space: 6 }) {
      Circle()
        .width(8)
        .height(8)
        .fill(this.dotColor())

      Text(`${this.label} · ${this.stateText()}`)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.labelColor())
    }
    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
    .backgroundColor(this.pillBgColor())
    .borderRadius(999)
    .onClick(() => {
      this.onToggle();
    })
  }
}
