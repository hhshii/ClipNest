import { ClipContentKind, ClipItem, displayPreview, formatMediaSize } from '../core/ClipItem';

interface KindBadge { label: string; color: string; }

const KIND_BADGES: Record<ClipContentKind, KindBadge> = {
  url: { label: '链接', color: '#2563EB' }, color: { label: '色值', color: '#7C3AED' },
  image: { label: '图片', color: '#059669' }, video: { label: '视频', color: '#DC2626' },
  file: { label: '文件', color: '#D97706' }, text: { label: '文本', color: '#475569' },
};

/** ArkUI card rendering any ClipNest item kind with metadata, preview, and quick actions. */
@Component
export struct ClipItemCard {
  @Require @Prop item: ClipItem;
  @Prop localMediaUri: string = '';
  onCopy: () => void = () => {};
  onCleanCopyUrl: () => void = () => {};
  onTogglePin: () => void = () => {};
  onDelete: () => void = () => {};

  private relativeTime(): string {
    const sec = Math.max(0, Math.floor((Date.now() - this.item.createdAt.getTime()) / 1000));
    if (sec < 60) return '刚刚';
    const mins = Math.floor(sec / 60);
    if (mins < 60) return `${mins} 分钟前`;
    const hours = Math.floor(mins / 60);
    return hours < 24 ? `${hours} 小时前` : `${Math.floor(hours / 24)} 天前`;
  }

  @Builder
  actionBtn(label: string, fg: string, bg: string, onTap: () => void) {
    Button(label).type(ButtonType.Capsule).fontSize(12).height(28).fontColor(fg).backgroundColor(bg).onClick(() => onTap())
  }

  @Builder
  mediaBox(label: string, fg: string, bg: string, size: number) {
    Column() { Text(label).fontSize(12).fontWeight(FontWeight.Bold).fontColor(fg) }
      .width(size).height(size).borderRadius(10).backgroundColor(bg)
      .justifyContent(FlexAlign.Center).alignItems(HorizontalAlign.Center)
  }

  build() {
    Column({ space: 8 }) {
      Row({ space: 8 }) {
        Text(KIND_BADGES[this.item.kind].label)
          .fontSize(11).fontWeight(FontWeight.Medium).fontColor('#FFFFFF')
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .backgroundColor(KIND_BADGES[this.item.kind].color).borderRadius(6)
        if (this.item.isPinned) {
          Text('置顶').fontSize(11).fontWeight(FontWeight.Medium).fontColor('#B45309')
            .padding({ left: 6, right: 6, top: 2, bottom: 2 }).backgroundColor('#FEF3C7').borderRadius(6)
        }
        Text(this.item.originDeviceName).fontSize(12).fontColor('#64748B').maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        Text(this.relativeTime()).fontSize(11).fontColor('#94A3B8')
      }
      .width('100%')

      if (this.item.kind === 'color' && this.item.text) {
        Row({ space: 10 }) {
          Rect().width(34).height(34).radius(8).fill(this.item.text.trim()).stroke('#E2E8F0').strokeWidth(1)
          Text(this.item.text.trim().toUpperCase()).fontSize(16).fontWeight(FontWeight.Medium).fontFamily('monospace').fontColor('#0F172A')
        }
        .width('100%').alignItems(VerticalAlign.Center)
      } else if (this.item.kind === 'image') {
        Row({ space: 12 }) {
          if (this.localMediaUri.length > 0) {
            Image(this.localMediaUri).width(64).height(64).borderRadius(10).objectFit(ImageFit.Cover).backgroundColor('#F1F5F9')
          } else {
            this.mediaBox('IMG', '#059669', '#ECFDF5', 64)
          }
          Column({ space: 4 }) {
            Text(this.item.mediaFileName ?? '加密图片').fontSize(15).fontWeight(FontWeight.Medium)
              .fontColor('#0F172A').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(`${formatMediaSize(this.item.mediaByteSize) ?? ''} · ${this.localMediaUri.length > 0 ? '轻点复制' : '云端加密块待下载'}`)
              .fontSize(12).fontColor('#64748B')
          }
          .alignItems(HorizontalAlign.Start).layoutWeight(1)
        }
        .width('100%')
      } else if (this.item.kind === 'video' || this.item.kind === 'file') {
        Row({ space: 10 }) {
          this.mediaBox(this.item.kind === 'video' ? '▶' : 'DOC',
            this.item.kind === 'video' ? '#DC2626' : '#D97706',
            this.item.kind === 'video' ? '#FEF2F2' : '#FFFBEB', 44)
          Column({ space: 3 }) {
            Text(this.item.mediaFileName ?? displayPreview(this.item)).fontSize(14).fontWeight(FontWeight.Medium)
              .fontColor('#0F172A').maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(`${this.item.mediaMimeType ?? 'binary'} · ${formatMediaSize(this.item.mediaByteSize) ?? '未知大小'}`)
              .fontSize(12).fontColor('#64748B')
          }
          .alignItems(HorizontalAlign.Start).layoutWeight(1)
        }
        .width('100%')
      } else {
        Text(displayPreview(this.item)).fontSize(15).lineHeight(22)
          .fontColor(this.item.kind === 'url' ? '#1D4ED8' : '#0F172A')
          .maxLines(4).textOverflow({ overflow: TextOverflow.Ellipsis }).width('100%')
      }

      Row({ space: 10 }) {
        if (this.item.kind === 'url') this.actionBtn('去追踪复制', '#1D4ED8', '#EFF6FF', () => this.onCleanCopyUrl())
        Blank()
        this.actionBtn(this.item.isPinned ? '取消置顶' : '置顶', '#B45309', '#FFFBEB', () => this.onTogglePin())
        this.actionBtn('删除', '#DC2626', '#FEF2F2', () => this.onDelete())
      }
      .width('100%')
    }
    .width('100%').padding(14).backgroundColor('#FFFFFF').borderRadius(16)
    .shadow({ radius: 8, color: '#0F172A10', offsetX: 0, offsetY: 2 })
    .onClick(() => this.onCopy())
  }
}
