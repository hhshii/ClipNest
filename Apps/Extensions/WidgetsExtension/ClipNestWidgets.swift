import AppIntents
import ClipNestCore
import SwiftUI
import WidgetKit

// MARK: - Timeline Provider & Entry

private struct ClipWidgetEntry: TimelineEntry {
    let date: Date
    let items: [ClipItem]

    var visibleItems: [ClipItem] {
        let now = max(date, Date())
        return items.filter { $0.canUseContent(at: now) }
    }
}

private struct ClipWidgetProvider: TimelineProvider {
    private static let store = FileClipStore()

    func placeholder(in context: Context) -> ClipWidgetEntry {
        if context.family == .accessoryRectangular {
            return ClipWidgetEntry(date: Date(), items: [])
        }
        return ClipWidgetEntry(
            date: Date(),
            items: [
                ClipItem(
                    kind: .text,
                    text: "在 Mac 复制内容后，点一下即可秒拉到本机粘贴",
                    originDeviceID: "preview",
                    originDeviceName: "MacBook Pro"
                ),
            ]
        )
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (ClipWidgetEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : ClipWidgetEntry(date: Date(), items: []))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<ClipWidgetEntry>) -> Void) {
        if context.family == .accessoryRectangular {
            completion(Timeline(entries: [ClipWidgetEntry(date: Date(), items: [])], policy: .never))
            return
        }
        Task {
            let items = (try? await Self.store.list()) ?? []
            let now = Date()
            let nextRefresh = now.addingTimeInterval(900)
            let expirations = Set(items.compactMap(\.expiresAt).filter { $0 > now })
            var entries: [ClipWidgetEntry] = []
            for date in [now] + expirations.sorted() {
                let visible = Array(items.lazy.filter { $0.canUseContent(at: date) }.prefix(6))
                if entries.last?.items.map(\.id) != visible.map(\.id) {
                    entries.append(ClipWidgetEntry(date: date, items: visible))
                }
            }
            completion(Timeline(entries: entries, policy: .after(nextRefresh)))
        }
    }
}

// MARK: - Home Screen & Lock Screen Interactive Widget

private struct ClipNestWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.widgetRenderingMode) private var renderingMode
    let entry: ClipWidgetEntry

    var body: some View {
        switch family {
        case .systemSmall:
            smallView
        case .systemMedium:
            mediumOrLargeView(maxItems: 3)
        case .systemLarge:
            mediumOrLargeView(maxItems: 6)
        case .accessoryRectangular:
            accessoryRectangularView
        default:
            smallView
        }
    }

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("剪存", systemImage: "doc.on.clipboard")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .widgetAccentable()
                Spacer()
            }

            if let latest = entry.visibleItems.first {
                Text(latest.displayPreview)
                    .font(.caption2)
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .privacySensitive()
            } else {
                Text("快捷双向同步")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Button(intent: SaveClipboardIntent()) {
                    VStack(spacing: 3) {
                        Image(systemName: "arrow.up")
                            .font(.subheadline.weight(.semibold))
                        Text("推送")
                            .font(.caption2.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.roundedRectangle(radius: 12))
                .tint(.blue)
                .widgetAccentable()

                Button(intent: PullLatestClipIntent()) {
                    VStack(spacing: 3) {
                        Image(systemName: "arrow.down")
                            .font(.subheadline.weight(.semibold))
                        Text("拉取")
                            .font(.caption2.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 12))
                .tint(.teal)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private func mediumOrLargeView(maxItems: Int) -> some View {
        let items = entry.visibleItems.prefix(maxItems)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("剪存", systemImage: "doc.on.clipboard")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                    .widgetAccentable()

                Spacer()

                Button(intent: SaveClipboardIntent()) {
                    Label("推到电脑", systemImage: "arrow.up")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.mini)
                .tint(.blue)
                .widgetAccentable()

                Button(intent: PullLatestClipIntent()) {
                    Label("拉取最新", systemImage: "arrow.down")
                        .font(.caption2.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.mini)
                .tint(.teal)
            }

            if items.isEmpty {
                Spacer()
                Text("暂无记录，点右上角按钮即可免打开 App 双向同步。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer()
            } else {
                VStack(spacing: 5) {
                    ForEach(items) { item in
                        Button(intent: CopyClipByIDIntent(itemID: item.id)) {
                            HStack(spacing: 6) {
                                Image(systemName: iconName(for: item))
                                    .font(.caption2)
                                    .foregroundStyle(item.isPinned ? .orange : .secondary)
                                    .widgetAccentable(item.isPinned)
                                Text(item.displayPreview)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 4)
                                Text(item.originDeviceName)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(rowBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .privacySensitive()
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    private var rowBackground: AnyShapeStyle {
        if renderingMode == .accented {
            return AnyShapeStyle(.primary.opacity(0.08))
        }
        return AnyShapeStyle(Color(.secondarySystemFill))
    }

    private var accessoryRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("剪存", systemImage: "doc.on.clipboard")
                .font(.caption2.weight(.semibold))
                .widgetAccentable()
            Text("轻点同步剪贴板")
                .font(.caption2)
                .lineLimit(2)
        }
        .containerBackground(.clear, for: .widget)
    }

    private func iconName(for item: ClipItem) -> String {
        if item.isPinned { return "pin.fill" }
        switch item.kind {
        case .url: return "link"
        case .image: return "photo"
        case .video: return "video"
        case .color: return "paintpalette"
        default: return "doc.on.clipboard"
        }
    }
}

struct ClipNestQuickSyncWidget: Widget {
    let kind: String = "ClipNestQuickSyncWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ClipWidgetProvider()) { entry in
            ClipNestWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("剪存快捷同步")
        .description("免打开 App 一键推送/拉取剪贴板，点选最近历史直接复制。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular])
    }
}

// MARK: - iOS 18+ Control Center Controls

struct PushClipboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.fawen.clipnest.control.push") {
            ControlWidgetButton(action: SaveClipboardIntent()) {
                Label("推送剪贴板", systemImage: "arrow.up.doc.on.clipboard")
            }
        }
        .displayName("推送剪贴板到电脑")
        .description("将当前系统剪贴板加密同步到 Mac / iPad。")
    }
}

struct PullClipboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.fawen.clipnest.control.pull") {
            ControlWidgetButton(action: PullLatestClipIntent()) {
                Label("拉取电脑剪贴板", systemImage: "arrow.down.doc.on.clipboard")
            }
        }
        .displayName("拉取电脑最新剪贴板")
        .description("立即拉取其他设备最新复制的内容并写入本机剪贴板。")
    }
}

@main
struct ClipNestWidgetBundle: WidgetBundle {
    var body: some Widget {
        ClipNestQuickSyncWidget()
        PushClipboardControl()
        PullClipboardControl()
    }
}
