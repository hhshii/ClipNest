import { ClipItem, displayPreview, formatMediaSize } from '../core/ClipItem';

/**
 * Polished ArkUI card rendering any ClipNest item kind:
 * text, URL (with clean-tracking copy), color chip, image thumbnail, video/file badge,
 * pin status, origin device metadata, and tap-to-copy.
 */
@Component
export struct ClipItemCard {
  @Require @Prop item: ClipItem;
  @Prop localMediaUri: string = '';
  onCopy: () => void = () => {};
  onCleanCopyUrl: () => void = () => {};
  onTogglePin: () => void = () => {};
  onDelete: () => void = () => {};

  private kindBadgeLabel(): string {
    switch (this.item.kind) {
      case 'url':
        return '链接';
      case 'color':
        return '色值';
      case 'image':
        return '图片';
      case 'video':
        return '视频';
      case 'file':
        return '文件';
      default:
        return '文本';
    }
  }

  private kindBadgeColor(): string {
    switch (this.item.kind) {
      case 'url':
        return '#2563EB';
      case 'color':
        return '#7C3AED';
      case 'image':
        return '#059669';
      case 'video':
        return '#DC2626';
      case 'file':
        return '#D97706';
      default:
        return '#475569';
    }
  }

  private relativeTime(): string {
    const diffSec = Math.max(0, Math.floor((Date.now() - this.item.createdAt.getTime()) / 1000));
    if (diffSec < 60) {
      return '刚刚';
    }
    const mins = Math.floor(diffSec / 60);
    if (mins < 60) {
      return `${mins} 分钟前`;
    }
    const hours = Math.floor(mins / 60);
    if (hours < 24) {
      return `${hours} 小时前`;
    }
    const days = Math.floor(hours / 24);
    return `${days} 天前`;
  }

  build() {
    Column({ space: 8 }) {
      // Top metadata row: kind badge, pin indicator, device name, relative time
      Row({ space: 8 }) {
        Text(this.kindBadgeLabel())
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .backgroundColor(this.kindBadgeColor())
          .borderRadius(6)

        if (this.item.isPinned) {
          Text('置顶')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor('#B45309')
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor('#FEF3C7')
            .borderRadius(6)
        }

        Text(this.item.originDeviceName)
          .fontSize(12)
          .fontColor('#64748B')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)

        Text(this.relativeTime())
          .fontSize(11)
          .fontColor('#94A3B8')
      }
      .width('100%')

      // Content body by kind
      if (this.item.kind === 'color' && this.item.text) {
        Row({ space: 10 }) {
          Rect()
            .width(34)
            .height(34)
            .radius(8)
            .fill(this.item.text.trim())
            .stroke('#E2E8F0')
            .strokeWidth(1)

          Text(this.item.text.trim().toUpperCase())
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontFamily('monospace')
            .fontColor('#0F172A')
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      } else if (this.item.kind === 'image') {
        Row({ space: 12 }) {
          if (this.localMediaUri.length > 0) {
            Image(this.localMediaUri)
              .width(64)
              .height(64)
              .borderRadius(10)
              .objectFit(ImageFit.Cover)
              .backgroundColor('#F1F5F9')
          } else {
            Column() {
              Text('IMG')
                .fontSize(12)
                .fontWeight(FontWeight.Bold)
                .fontColor('#059669')
            }
            .width(64)
            .height(64)
            .borderRadius(10)
            .backgroundColor('#ECFDF5')
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
          }

          Column({ space: 4 }) {
            Text(this.item.mediaFileName ?? '加密图片')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor('#0F172A')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(
              this.localMediaUri.length > 0
                ? `${formatMediaSize(this.item.mediaByteSize) ?? ''} · 轻点复制`
                : `${formatMediaSize(this.item.mediaByteSize) ?? ''} · 云端加密块待下载`
            )
              .fontSize(12)
              .fontColor('#64748B')
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .width('100%')
      } else if (this.item.kind === 'video' || this.item.kind === 'file') {
        Row({ space: 10 }) {
          Column() {
            Text(this.item.kind === 'video' ? '▶' : 'DOC')
              .fontSize(13)
              .fontWeight(FontWeight.Bold)
              .fontColor(this.item.kind === 'video' ? '#DC2626' : '#D97706')
          }
          .width(44)
          .height(44)
          .borderRadius(10)
          .backgroundColor(this.item.kind === 'video' ? '#FEF2F2' : '#FFFBEB')
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)

          Column({ space: 3 }) {
            Text(this.item.mediaFileName ?? displayPreview(this.item))
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor('#0F172A')
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(
              `${this.item.mediaMimeType ?? 'binary'} · ${formatMediaSize(this.item.mediaByteSize) ?? '未知大小'}`
            )
              .fontSize(12)
              .fontColor('#64748B')
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
        }
        .width('100%')
      } else {
        Text(displayPreview(this.item))
          .fontSize(15)
          .lineHeight(22)
          .fontColor(this.item.kind === 'url' ? '#1D4ED8' : '#0F172A')
          .maxLines(4)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }

      // Action strip
      Row({ space: 10 }) {
        if (this.item.kind === 'url') {
          Button('去追踪复制')
            .type(ButtonType.Capsule)
            .fontSize(12)
            .height(28)
            .fontColor('#1D4ED8')
            .backgroundColor('#EFF6FF')
            .onClick(() => {
              this.onCleanCopyUrl();
            })
        }

        Blank()

        Button(this.item.isPinned ? '取消置顶' : '置顶')
          .type(ButtonType.Capsule)
          .fontSize(12)
          .height(28)
          .fontColor('#B45309')
          .backgroundColor('#FFFBEB')
          .onClick(() => {
            this.onTogglePin();
          })

        Button('删除')
          .type(ButtonType.Capsule)
          .fontSize(12)
          .height(28)
          .fontColor('#DC2626')
          .backgroundColor('#FEF2F2')
          .onClick(() => {
            this.onDelete();
          })
      }
      .width('100%')
    }
    .width('100%')
    .padding(14)
    .backgroundColor('#FFFFFF')
    .borderRadius(16)
    .shadow({ radius: 8, color: '#0F172A10', offsetX: 0, offsetY: 2 })
    .onClick(() => {
      this.onCopy();
    })
  }
}
