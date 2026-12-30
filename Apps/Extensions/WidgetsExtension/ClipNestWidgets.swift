import AppIntents
import ClipNestCore
import SwiftUI
import WidgetKit

private struct ClipWidgetEntry: TimelineEntry {
    let date: Date
    let items: [ClipItem]

    var visibleItems: [ClipItem] {
        let now = max(date, Date())
        return items.filter { $0.canUseContent(at: now) }.sorted { ClipItem.copiedEarlier($1, $0) }
    }
}

private struct ClipWidgetProvider: TimelineProvider {
    private static let store = SQLiteClipStore()

    func placeholder(in context: Context) -> ClipWidgetEntry {
        let now = Date()
        guard context.family != .accessoryRectangular else { return ClipWidgetEntry(date: now, items: []) }
        return ClipWidgetEntry(date: now, items: [
            ClipItem(kind: .url, text: "https://developer.apple.com/design", originDeviceID: "preview", originDeviceName: "MacBook Pro", createdAt: now.addingTimeInterval(-60)),
            ClipItem(kind: .text, text: "在 Mac 复制内容后，点右上角刷新即可免打开 App 同步", originDeviceID: "preview", originDeviceName: "MacBook Pro", createdAt: now.addingTimeInterval(-420)),
            ClipItem(kind: .color, text: "#2563EB", originDeviceID: "preview", originDeviceName: "iPad Pro", createdAt: now.addingTimeInterval(-1200)),
        ])
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (ClipWidgetEntry) -> Void) {
        if context.isPreview { completion(placeholder(in: context)); return }
        Task {
            let items = (try? await Self.store.newestItems(limit: 8)) ?? []
            completion(ClipWidgetEntry(date: Date(), items: items))
        }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<ClipWidgetEntry>) -> Void) {
        if context.family == .accessoryRectangular {
            completion(Timeline(entries: [ClipWidgetEntry(date: Date(), items: [])], policy: .never))
            return
        }
        Task {
            let items = (try? await Self.store.newestItems(limit: 20)) ?? []
            let now = Date()
            let dates = [now] + Set(items.compactMap(\.expiresAt).filter { $0 > now }).sorted()
            var entries: [ClipWidgetEntry] = []
            for date in dates {
                let visible = Array(items.filter { $0.canUseContent(at: date) }.sorted { ClipItem.copiedEarlier($1, $0) }.prefix(8))
                if entries.last?.items.map(\.id) != visible.map(\.id) {
                    entries.append(ClipWidgetEntry(date: date, items: visible))
                }
            }
            completion(Timeline(entries: entries.isEmpty ? [ClipWidgetEntry(date: now, items: [])] : entries, policy: .after(now.addingTimeInterval(900))))
        }
    }
}

private struct ClipNestWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: ClipWidgetEntry

    var body: some View {
        switch family {
        case .systemMedium: listWidgetView(maxItems: 3, compact: false)
        case .systemLarge: listWidgetView(maxItems: 7, compact: false)
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Label("剪存", systemImage: "doc.on.clipboard").font(.caption2.weight(.semibold)).widgetAccentable()
                Text(entry.visibleItems.first?.displayPreview ?? "轻点刷新剪贴板").font(.caption2).lineLimit(2).privacySensitive()
            }
            .containerBackground(.clear, for: .widget)
        default: listWidgetView(maxItems: 2, compact: true)
        }
    }

    private func listWidgetView(maxItems: Int, compact: Bool) -> some View {
        let items = Array(entry.visibleItems.prefix(maxItems))
        let accented = renderingMode == .accented
        return VStack(alignment: .leading, spacing: compact ? 8 : 9) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "doc.on.clipboard").font(.caption.weight(.semibold))
                    Text("剪存").font(compact ? .caption.bold() : .subheadline.bold())
                }
                .foregroundStyle(.tint).widgetAccentable()

                Spacer(minLength: 4)

                Button(intent: PullLatestClipIntent()) {
                    if compact {
                        Image(systemName: "arrow.clockwise").font(.caption.weight(.semibold)).frame(width: 26, height: 26)
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise").font(.caption2.weight(.semibold))
                            Text("刷新").font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 9).frame(height: 26)
                    }
                }
                .buttonStyle(.plain).foregroundStyle(.primary)
                .background(accented ? AnyShapeStyle(.primary.opacity(0.12)) : AnyShapeStyle(Color(.tertiarySystemFill)), in: Capsule())
                .accessibilityLabel("刷新最近剪贴板")

                Button(intent: SaveClipboardIntent()) {
                    Image(systemName: "arrow.up").font(.caption.weight(.bold)).frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .foregroundStyle(accented ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
                .background(accented ? AnyShapeStyle(.primary.opacity(0.18)) : AnyShapeStyle(Color.accentColor), in: Circle())
                .widgetAccentable()
                .accessibilityLabel("上传本机剪贴板")
            }

            if items.isEmpty {
                Spacer(minLength: 0)
                Text(compact ? "暂无记录\n点右上角刷新" : "暂无记录，点右上角「刷新」免打开 App 拉取最新剪贴板。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 6) {
                    ForEach(items) { item in
                        Button(intent: CopyClipByIDIntent(itemID: item.id)) {
                            HStack(spacing: 7) {
                                itemLeadingGlyph(for: item)
                                Text(itemPreviewText(for: item))
                                    .font(compact ? .caption : .footnote).fontWeight(.medium).lineLimit(1).foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                if !compact {
                                    Text(item.originDeviceName).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
                                }
                            }
                            .padding(.horizontal, compact ? 9 : 11).frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(accented ? AnyShapeStyle(.primary.opacity(0.08)) : AnyShapeStyle(Color(.secondarySystemFill)), in: RoundedRectangle(cornerRadius: 11))
                        }
                        .buttonStyle(.plain).privacySensitive()
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder
    private func itemLeadingGlyph(for item: ClipItem) -> some View {
        if item.kind == .color, let hex = item.text, let c = HexColor(hexString: hex) {
            Circle().fill(Color(.sRGB, red: c.red, green: c.green, blue: c.blue, opacity: c.alpha))
                .overlay { Circle().strokeBorder(.primary.opacity(0.18), lineWidth: 0.75) }.frame(width: 12, height: 12)
        } else {
            Image(systemName: iconName(for: item)).font(.caption2.weight(.semibold))
                .foregroundStyle(item.isPinned ? .orange : .secondary).widgetAccentable(item.isPinned).frame(width: 13)
        }
    }

    private func itemPreviewText(for item: ClipItem) -> String {
        if item.kind == .url, let raw = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           let host = URL(string: raw)?.host, !host.isEmpty {
            return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        }
        return item.displayPreview
    }

    private func iconName(for item: ClipItem) -> String {
        if item.isPinned { return "pin.fill" }
        switch item.kind {
        case .url: return "link"
        case .image: return "photo"
        case .video: return "video"
        case .color: return "paintpalette"
        default: return "text.alignleft"
        }
    }
}

struct ClipNestQuickSyncWidget: Widget {
    let kind: String = "ClipNestQuickSyncWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ClipWidgetProvider()) { ClipNestWidgetEntryView(entry: $0) }
            .configurationDisplayName("剪存快捷列表")
            .description("免打开 App 刷新并一键复制最近剪贴板，点右上角上传按钮推送本机内容。")
            .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular])
    }
}

private struct HandoffStatusProvider: ControlValueProvider {
    let previewValue = HandoffControlStatus.ready
    func currentValue() async throws -> HandoffControlStatus { .current }
}

struct SmartHandoffControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: SmartHandoffIntent.controlKind, provider: HandoffStatusProvider()) { status in
            ControlWidgetButton("智能接力", action: SmartHandoffIntent()) { active in
                Image(systemName: status.symbol)
                if active { Text("正在接力…") }
                else if status != .ready { Text(status.title) }
            }
        }
        .displayName("智能接力")
        .description("一键与 Mac 互传文字、链接和图片。先在「设置」中允许剪存从其他 App 粘贴。")
    }
}

struct PushClipboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.fawen.clipnest.control.push") {
            ControlWidgetButton(action: SmartHandoffIntent(direction: .send)) { Label("发到 Mac", systemImage: "arrow.up") }
        }
        .displayName("发到 Mac")
        .description("将当前剪贴板加密同步到 Mac 或 iPad。需要允许剪存从其他 App 粘贴。")
    }
}

struct PullClipboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.fawen.clipnest.control.pull") {
            ControlWidgetButton(action: SmartHandoffIntent(direction: .pull)) { Label("从 Mac 取回", systemImage: "arrow.down") }
        }
        .displayName("从 Mac 取回")
        .description("将对方当前的文字、链接或图片拷贝到本机剪贴板。")
    }
}

@main
struct ClipNestWidgetBundle: WidgetBundle {
    var body: some Widget {
        ClipNestQuickSyncWidget()
        SmartHandoffControl()
        PushClipboardControl()
        PullClipboardControl()
    }
}
