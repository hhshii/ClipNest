import { ChannelState } from '../core/SyncCoordinator';

interface PillStyle { dot: string; bg: string; fg: string; text: string; }

const PILL_STYLES: Record<ChannelState, PillStyle> = {
  connected: { dot: '#16A34A', bg: '#E8F7EE', fg: '#166534', text: '已连' },
  waiting: { dot: '#D97706', bg: '#FEF3C7', fg: '#92400E', text: '等待' },
  off: { dot: '#9CA3AF', bg: '#ECEEF2', fg: '#6B7280', text: '已关' },
};

/** Clickable 3-state channel toggle pill for LAN and Relay (`connected` / `waiting` / `off`). */
@Component
export struct ChannelPill {
  @Prop label: string = 'LAN';
  @Prop state: ChannelState = 'off';
  onToggle: () => void = () => {};

  build() {
    Row({ space: 6 }) {
      Circle().width(8).height(8).fill(PILL_STYLES[this.state].dot)
      Text(`${this.label} · ${PILL_STYLES[this.state].text}`)
        .fontSize(12).fontWeight(FontWeight.Medium).fontColor(PILL_STYLES[this.state].fg)
    }
    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
    .backgroundColor(PILL_STYLES[this.state].bg).borderRadius(999)
    .onClick(() => this.onToggle())
  }
}
