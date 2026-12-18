import ClipNestCore
import SwiftUI
import UIKit

/// Compact, memory-conscious clipboard picker rendered inside the iOS Custom Keyboard Extension.
struct KeyboardClipListView: View {
    enum CategoryFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case pinned = "置顶"
        case text = "文本"
        case url = "链接"
        case image = "图片"
        case color = "颜色"

        var id: String { rawValue }

        var symbolName: String {
            switch self {
            case .all: return "square.grid.2x2"
            case .pinned: return "pin.fill"
            case .text: return "text.alignleft"
            case .url: return "link"
            case .image: return "photo"
            case .color: return "paintpalette"
            }
        }
    }

    enum QuickSearchTag: String, CaseIterable, Identifiable {
        case code = "验证码"
        case email = "邮箱"
        case ocr = "识图"
        case recent = "今天"

        var id: String { rawValue }
    }

    @Bindable var session: KeyboardSessionModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var selectedCategory: CategoryFilter = .all
    @State private var showQuickSearchBar = false
    @State private var activeSearchTag: QuickSearchTag?
    @State private var selectedDeviceID: String?
    @State private var backspaceRepeatTask: Task<Void, Never>?

    private let columns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
    ]

    private var remoteDevices: [ClipDeviceSummary] {
        session.knownDevices.filter { $0.deviceID != session.localDeviceID }
    }

    private var hasMultipleDevices: Bool {
        session.knownDevices.count > 1
    }

    private var hasActiveQuickFilter: Bool {
        activeSearchTag != nil || selectedDeviceID != nil
    }

    private var filteredItems: [ClipItem] {
        session.items.filter { item in
            if let selectedDeviceID, item.originDeviceID != selectedDeviceID {
                return false
            }

            switch selectedCategory {
            case .all:
                break
            case .pinned:
                guard item.isPinned else { return false }
            case .text:
                guard item.kind == .text else { return false }
            case .url:
                guard item.kind == .url else { return false }
            case .image:
                guard item.kind == .image else { return false }
            case .color:
                guard item.kind == .color else { return false }
            }

            if let activeSearchTag {
                switch activeSearchTag {
                case .code:
                    guard item.tags.contains("code") else { return false }
                case .email:
                    guard item.tags.contains("email") else { return false }
                case .ocr:
                    let hasOCRText = item.kind == .image
                        && !(item.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    guard hasOCRText || item.tags.contains("ocr") else { return false }
                case .recent:
                    guard Calendar.current.isDateInToday(item.createdAt) else { return false }
                }
            }
            return true
        }
    }

    var body: some View {
        VStack(spacing: 6) {
            topFilterBar

            if showQuickSearchBar {
                quickSearchStrip
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if !session.hasFullAccess {
                openAccessHintStrip
            }

            clipGridArea
                .overlay(alignment: .top) {
                    if let banner = session.banner {
                        bannerView(banner)
                            .padding(.top, 4)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }

            bottomQuickActionBar
        }
        .padding(.horizontal, 8)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .snappy(duration: 0.22), value: showQuickSearchBar)
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .snappy(duration: 0.22), value: session.banner?.id)
        .onDisappear {
            backspaceRepeatTask?.cancel()
            backspaceRepeatTask = nil
        }
    }

    // MARK: - Top Filter & Sync Bar

    private var topFilterBar: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.15) : .snappy(duration: 0.2)) {
                    showQuickSearchBar.toggle()
                    if !showQuickSearchBar {
                        activeSearchTag = nil
                        selectedDeviceID = nil
                    }
                }
            } label: {
                Image(systemName: hasActiveQuickFilter ? "line.3.horizontal.decrease.circle.fill" : "magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(showQuickSearchBar || hasActiveQuickFilter ? Color.white : .primary)
                    .frame(width: 28, height: 28)
                    .background(
                        showQuickSearchBar || hasActiveQuickFilter
                            ? Color.accentColor
                            : pillFillColor,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("快捷筛选")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(CategoryFilter.allCases) { category in
                        let isSelected = selectedCategory == category
                        Button {
                            selectedCategory = category
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: category.symbolName)
                                    .font(.caption2.weight(.semibold))
                                Text(category.rawValue)
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(isSelected ? Color.white : .primary)
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(isSelected ? Color.accentColor : pillFillColor, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if session.hasFullAccess {
                Button {
                    session.syncCurrentPasteboard()
                } label: {
                    HStack(spacing: 4) {
                        if session.isSyncingPasteboard {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.caption2.weight(.semibold))
                        }
                        Text("同步当前剪贴板")
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9)
                    .frame(height: 28)
                    .background(Color.accentColor.opacity(colorScheme == .dark ? 0.20 : 0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(session.isSyncingPasteboard)
            }
        }
    }

    private var quickSearchStrip: some View {
        HStack(spacing: 6) {
            Text("快筛")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if hasMultipleDevices {
                        ForEach(remoteDevices) { device in
                            let isSelected = selectedDeviceID == device.deviceID
                            let label = device.deviceName.isEmpty ? "其他设备" : device.deviceName
                            Button {
                                selectedDeviceID = isSelected ? nil : device.deviceID
                            } label: {
                                HStack(spacing: 3.5) {
                                    Image(systemName: KeyboardDeviceFormatting.symbol(for: label))
                                        .font(.system(size: 9, weight: .semibold))
                                    Text(label)
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(isSelected ? Color.white : Color.accentColor)
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(
                                    isSelected
                                        ? Color.accentColor
                                        : Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.11),
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                        }

                        let localSelected = selectedDeviceID == session.localDeviceID
                        Button {
                            selectedDeviceID = localSelected ? nil : session.localDeviceID
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: KeyboardDeviceFormatting.symbol(for: UIDevice.current.name))
                                    .font(.system(size: 9, weight: .semibold))
                                Text("本机")
                                    .font(.caption2.weight(.medium))
                            }
                            .foregroundStyle(localSelected ? Color.white : .primary)
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background(
                                localSelected ? Color.accentColor : pillFillColor,
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(QuickSearchTag.allCases) { tag in
                        let isSelected = activeSearchTag == tag
                        Button {
                            activeSearchTag = isSelected ? nil : tag
                        } label: {
                            Text(tag.rawValue)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(isSelected ? Color.white : .primary)
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background(
                                    isSelected ? Color.accentColor : pillFillColor,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if hasActiveQuickFilter {
                Button("清除") {
                    activeSearchTag = nil
                    selectedDeviceID = nil
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 2)
    }

    private var openAccessHintStrip: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
            Text("开启「允许完全访问」即可同步当前剪贴板并复制图片")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Clip Grid

    private var clipGridArea: some View {
        Group {
            if session.isLoading && session.items.isEmpty {
                ProgressView("正在读取剪存…")
                    .font(.caption)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredItems.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                    Text(selectedCategory == .all && !hasActiveQuickFilter ? "暂无剪贴板记录" : "当前筛选下暂无记录")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVGrid(columns: columns, spacing: 8) {
                        ForEach(filteredItems) { item in
                            KeyboardClipCard(
                                item: item,
                                isLocalOrigin: item.originDeviceID == session.localDeviceID,
                                cardFill: cardFillColor,
                                borderColor: cardBorderColor,
                                onTap: { session.handlePrimaryTap(on: item) },
                                onCopyPasteboard: { session.copyItemToPasteboard(item) }
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Bottom Quick Action Bar

    private var bottomQuickActionBar: some View {
        HStack(spacing: 6) {
            if session.needsInputModeSwitchKey {
                keyActionButton(
                    systemImage: "globe",
                    accessibilityLabel: "切换输入法",
                    width: 42
                ) {
                    session.switchKeyboard()
                }
            }

            Button {
                session.insertSpace()
            } label: {
                Text("空格")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(keyFillColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(cardBorderColor, lineWidth: 0.5)
                    }
            }
            .buttonStyle(.plain)

            Button {
                session.insertReturn()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "return")
                        .font(.caption.weight(.semibold))
                    Text("换行")
                        .font(.footnote.weight(.medium))
                }
                .foregroundStyle(.primary)
                .frame(width: 68, height: 36)
                .background(keySecondaryFillColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(cardBorderColor, lineWidth: 0.5)
                }
            }
            .buttonStyle(.plain)

            backspaceButton

            keyActionButton(
                systemImage: "keyboard.chevron.compact.down",
                accessibilityLabel: "收起键盘",
                width: 40
            ) {
                session.dismissKeyboard()
            }
        }
    }

    private var backspaceButton: some View {
        Image(systemName: "delete.left")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .frame(width: 46, height: 36)
            .background(keySecondaryFillColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(cardBorderColor, lineWidth: 0.5)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                session.deleteBackward()
            }
            .onLongPressGesture(minimumDuration: 0.35, pressing: { isPressing in
                if isPressing {
                    startBackspaceRepeat()
                } else {
                    stopBackspaceRepeat()
                }
            }, perform: {})
            .accessibilityLabel("退格")
            .accessibilityAddTraits(.isButton)
    }

    private func startBackspaceRepeat() {
        backspaceRepeatTask?.cancel()
        backspaceRepeatTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(360))
            while !Task.isCancelled {
                session.deleteBackward()
                try? await Task.sleep(for: .milliseconds(75))
            }
        }
    }

    private func stopBackspaceRepeat() {
        backspaceRepeatTask?.cancel()
        backspaceRepeatTask = nil
    }

    private func keyActionButton(
        systemImage: String,
        accessibilityLabel: String,
        width: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: width, height: 36)
                .background(keySecondaryFillColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(cardBorderColor, lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    private func bannerView(_ banner: KeyboardSessionModel.BannerState) -> some View {
        let tint: Color = switch banner.tone {
        case .success: .green
        case .info: .accentColor
        case .warning: .orange
        }
        return HStack(spacing: 6) {
            Image(systemName: banner.symbolName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(tint)
            Text(banner.message)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(tint.opacity(0.35), lineWidth: 0.75)
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .allowsHitTesting(false)
    }

    // MARK: - Adaptive Surface Colors

    private var pillFillColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.06)
    }

    private var cardFillColor: Color {
        colorScheme == .dark ? Color(white: 0.22, opacity: 0.92) : Color.white.opacity(0.95)
    }

    private var cardBorderColor: Color {
        colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    private var keyFillColor: Color {
        colorScheme == .dark ? Color(white: 0.34, opacity: 0.95) : Color.white.opacity(0.96)
    }

    private var keySecondaryFillColor: Color {
        colorScheme == .dark ? Color(white: 0.24, opacity: 0.92) : Color(white: 0.82, opacity: 0.85)
    }
}

// MARK: - Device Symbol Helper

private enum KeyboardDeviceFormatting {
    static func symbol(for deviceName: String) -> String {
        let lower = deviceName.lowercased()
        if lower.contains("ipad") { return "ipad" }
        if lower.contains("iphone") { return "iphone" }
        if lower.contains("macbook") { return "laptopcomputer" }
        if lower.contains("mac") || lower.contains("imac") { return "desktopcomputer" }
        return "laptopcomputer.and.iphone"
    }
}

// MARK: - Compact Clip Card

private struct KeyboardClipCard: View {
    let item: ClipItem
    let isLocalOrigin: Bool
    let cardFill: Color
    let borderColor: Color
    let onTap: () -> Void
    let onCopyPasteboard: () -> Void

    private var hasUsableText: Bool {
        !(item.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var originLabel: String {
        if isLocalOrigin { return "本机" }
        return item.originDeviceName.isEmpty ? "其他设备" : item.originDeviceName
    }

    private var originSymbol: String {
        KeyboardDeviceFormatting.symbol(for: item.originDeviceName)
    }

    private var urlHost: String? {
        guard item.kind == .url,
              let raw = item.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              let host = URL(string: raw)?.host,
              !host.isEmpty else {
            return nil
        }
        return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    leadingBadge

                    Spacer(minLength: 2)

                    if item.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.orange)
                    }

                    if item.kind == .image && hasUsableText {
                        Text("OCR")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.teal.opacity(0.14), in: Capsule())
                    }

                    Button(action: onCopyPasteboard) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("复制到系统剪贴板")
                }

                contentPreview
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, minHeight: 68, maxHeight: 74, alignment: .topLeading)
            .background(cardFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.6)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var leadingBadge: some View {
        HStack(spacing: 4) {
            if item.kind == .color, let hex = item.text, let color = parseHexColor(hex) {
                Circle()
                    .fill(color)
                    .overlay {
                        Circle().strokeBorder(.primary.opacity(0.2), lineWidth: 0.5)
                    }
                    .frame(width: 11, height: 11)
            } else {
                Image(systemName: kindSymbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(kindTint)
            }

            Image(systemName: originSymbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(isLocalOrigin ? Color.secondary : Color.accentColor)

            Text(originLabel)
                .font(.caption2.weight(.medium))
                .foregroundStyle(isLocalOrigin ? Color.secondary : Color.accentColor.opacity(0.9))
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var contentPreview: some View {
        if item.kind == .image, let thumbData = item.thumbnailData, let uiImage = UIImage(data: thumbData) {
            HStack(spacing: 6) {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text(hasUsableText ? item.previewSnippet(maxLength: 70) : (item.formattedMediaSize ?? "轻点复制图片"))
                    .font(.caption)
                    .foregroundStyle(hasUsableText ? .primary : .secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        } else if item.kind == .url, let host = urlHost {
            VStack(alignment: .leading, spacing: 1) {
                Text(host)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(item.previewSnippet(maxLength: 70))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } else {
            Text(item.previewSnippet(maxLength: 90))
                .font(item.kind == .color ? .caption.monospaced() : .caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
    }

    private var kindSymbol: String {
        switch item.kind {
        case .text: return "text.alignleft"
        case .url: return "link"
        case .image: return "photo"
        case .video: return "video"
        case .color: return "paintpalette"
        case .file: return "doc"
        }
    }

    private var kindTint: Color {
        switch item.kind {
        case .text: return .indigo
        case .url: return .blue
        case .image: return .teal
        case .video: return .purple
        case .color: return .pink
        case .file: return .orange
        }
    }

    private func parseHexColor(_ raw: String) -> Color? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6 || cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }
        if cleaned.count == 6 {
            return Color(
                .sRGB,
                red: Double((value >> 16) & 0xFF) / 255.0,
                green: Double((value >> 8) & 0xFF) / 255.0,
                blue: Double(value & 0xFF) / 255.0,
                opacity: 1.0
            )
        }
        return Color(
            .sRGB,
            red: Double((value >> 24) & 0xFF) / 255.0,
            green: Double((value >> 16) & 0xFF) / 255.0,
            blue: Double((value >> 8) & 0xFF) / 255.0,
            opacity: Double(value & 0xFF) / 255.0
        )
    }
}
