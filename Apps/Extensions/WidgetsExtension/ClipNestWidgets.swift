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
        return items
            .filter { $0.canUseContent(at: now) }
            .sorted { $0.createdAt > $1.createdAt }
    }
}

private struct ClipWidgetProvider: TimelineProvider {
    private static let store = SQLiteClipStore()

    func placeholder(in context: Context) -> ClipWidgetEntry {
        if context.family == .accessoryRectangular {
            return ClipWidgetEntry(date: Date(), items: [])
        }
        let now = Date()
        return ClipWidgetEntry(
            date: now,
            items: [
                ClipItem(
                    kind: .url,
                    text: "https://developer.apple.com/design",
                    originDeviceID: "preview",
                    originDeviceName: "MacBook Pro",
                    createdAt: now.addingTimeInterval(-60)
                ),
                ClipItem(
                    kind: .text,
                    text: "在 Mac 复制内容后，点右上角刷新即可免打开 App 同步",
                    originDeviceID: "preview",
                    originDeviceName: "MacBook Pro",
                    createdAt: now.addingTimeInterval(-420)
                ),
                ClipItem(
                    kind: .color,
                    text: "#2563EB",
                    originDeviceID: "preview",
                    originDeviceName: "iPad Pro",
                    createdAt: now.addingTimeInterval(-1200)
                ),
            ]
        )
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (ClipWidgetEntry) -> Void) {
        if context.isPreview {
            completion(placeholder(in: context))
            return
        }
        Task {
            let items = (try? await Self.store.list(limit: 8, query: nil, pinnedOnly: false)) ?? []
            completion(ClipWidgetEntry(date: Date(), items: items))
        }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<ClipWidgetEntry>) -> Void) {
        if context.family == .accessoryRectangular {
            completion(Timeline(entries: [ClipWidgetEntry(date: Date(), items: [])], policy: .never))
            return
        }
        Task {
            let items = (try? await Self.store.list(limit: 20, query: nil, pinnedOnly: false)) ?? []
            let now = Date()
            let nextRefresh = now.addingTimeInterval(900)
            let expirations = Set(items.compactMap(\.expiresAt).filter { $0 > now })
            var entries: [ClipWidgetEntry] = []
            for date in [now] + expirations.sorted() {
                let visible = Array(
                    items
                        .filter { $0.canUseContent(at: date) }
                        .sorted { $0.createdAt > $1.createdAt }
                        .prefix(8)
                )
                if entries.last?.items.map(\.id) != visible.map(\.id) {
                    entries.append(ClipWidgetEntry(date: date, items: visible))
                }
            }
            if entries.isEmpty {
                entries = [ClipWidgetEntry(date: now, items: [])]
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
            listWidgetView(maxItems: 2, compactHeader: true)
        case .systemMedium:
            listWidgetView(maxItems: 3, compactHeader: false)
        case .systemLarge:
            listWidgetView(maxItems: 7, compactHeader: false)
        case .accessoryRectangular:
            accessoryRectangularView
        default:
            listWidgetView(maxItems: 2, compactHeader: true)
        }
    }

    private func listWidgetView(maxItems: Int, compactHeader: Bool) -> some View {
        let items = Array(entry.visibleItems.prefix(maxItems))
        return VStack(alignment: .leading, spacing: compactHeader ? 8 : 9) {
            // Top bar: Brand title + Background Refresh + Upload (opens app)
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.caption.weight(.semibold))
                    Text("剪存")
                        .font(compactHeader ? .caption.bold() : .subheadline.bold())
                }
                .foregroundStyle(.tint)
                .widgetAccentable()

                Spacer(minLength: 4)

                // Background Refresh (never opens the main app)
                Button(intent: PullLatestClipIntent()) {
                    if compactHeader {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .frame(width: 26, height: 26)
                    } else {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                            Text("刷新")
                                .font(.caption2.weight(.semibold))
                        }
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .background(actionPillBackground, in: Capsule())
                .accessibilityLabel("刷新最近剪贴板")

                // Upload current phone clipboard (opens app to read pasteboard)
                Button(intent: SaveClipboardIntent()) {
                    Image(systemName: "arrow.up")
                        .font(.caption.weight(.bold))
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .foregroundStyle(renderingMode == .accented ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
                .background(uploadButtonBackground, in: Circle())
                .widgetAccentable()
                .accessibilityLabel("上传本机剪贴板")
            }

            // Primary body: Recent clips list (1-tap silent copy without opening app)
            if items.isEmpty {
                Spacer(minLength: 0)
                Text(compactHeader ? "暂无记录\n点右上角刷新" : "暂无记录，点右上角「刷新」免打开 App 拉取最新剪贴板。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: compactHeader ? 6 : 6) {
                    ForEach(items) { item in
                        Button(intent: CopyClipByIDIntent(itemID: item.id)) {
                            HStack(spacing: 7) {
                                itemLeadingGlyph(for: item)

                                Text(itemPreviewText(for: item))
                                    .font(compactHeader ? .caption : .footnote)
                                    .fontWeight(.medium)
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)

                                Spacer(minLength: 4)

                                if !compactHeader {
                                    Text(item.originDeviceName)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(.horizontal, compactHeader ? 9 : 11)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(rowBackground, in: RoundedRectangle(cornerRadius: 11))
                        }
                        .buttonStyle(.plain)
                        .privacySensitive()
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
    }

    @ViewBuilder
    private func itemLeadingGlyph(for item: ClipItem) -> some View {
        if item.kind == .color, let hex = item.text, let color = widgetColor(from: hex) {
            Circle()
                .fill(color)
                .overlay {
                    Circle()
                        .strokeBorder(.primary.opacity(0.18), lineWidth: 0.75)
                }
                .frame(width: 12, height: 12)
        } else {
            Image(systemName: iconName(for: item))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(item.isPinned ? .orange : .secondary)
                .widgetAccentable(item.isPinned)
                .frame(width: 13)
        }
    }

    private func itemPreviewText(for item: ClipItem) -> String {
        if item.kind == .url,
           let raw = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
           let host = URL(string: raw)?.host,
           !host.isEmpty {
            return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        }
        return item.displayPreview
    }

    private var rowBackground: AnyShapeStyle {
        if renderingMode == .accented {
            return AnyShapeStyle(.primary.opacity(0.08))
        }
        return AnyShapeStyle(Color(.secondarySystemFill))
    }

    private var actionPillBackground: AnyShapeStyle {
        if renderingMode == .accented {
            return AnyShapeStyle(.primary.opacity(0.12))
        }
        return AnyShapeStyle(Color(.tertiarySystemFill))
    }

    private var uploadButtonBackground: AnyShapeStyle {
        if renderingMode == .accented {
            return AnyShapeStyle(.primary.opacity(0.18))
        }
        return AnyShapeStyle(Color.accentColor)
    }

    private var accessoryRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("剪存", systemImage: "doc.on.clipboard")
                .font(.caption2.weight(.semibold))
                .widgetAccentable()
            Text(entry.visibleItems.first?.displayPreview ?? "轻点刷新剪贴板")
                .font(.caption2)
                .lineLimit(2)
                .privacySensitive()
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
        default: return "text.alignleft"
        }
    }

    private func widgetColor(from hexString: String) -> Color? {
        let cleaned = hexString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        return Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0,
            opacity: 1.0
        )
    }
}

struct ClipNestQuickSyncWidget: Widget {
    let kind: String = "ClipNestQuickSyncWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ClipWidgetProvider()) { entry in
            ClipNestWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("剪存快捷列表")
        .description("免打开 App 刷新并一键复制最近剪贴板，点右上角上传按钮推送本机内容。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular])
    }
}

// MARK: - iOS 18+ Control Center Controls

struct PushClipboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.fawen.clipnest.control.push") {
            ControlWidgetButton(action: SaveClipboardIntent()) {
                Label("上传剪贴板", systemImage: "arrow.up")
            }
        }
        .displayName("上传剪贴板到电脑")
        .description("打开剪存并将当前系统剪贴板加密同步到 Mac / iPad。")
    }
}

struct PullClipboardControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.fawen.clipnest.control.pull") {
            ControlWidgetButton(action: PullLatestClipIntent()) {
                Label("刷新剪贴板", systemImage: "arrow.clockwise")
            }
        }
        .displayName("免打开刷新最新剪贴板")
        .description("后台静默拉取其他设备最新复制的内容并写入本机剪贴板。")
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
