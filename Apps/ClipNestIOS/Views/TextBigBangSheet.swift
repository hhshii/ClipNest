import ClipNestCore
import SwiftUI
import UIKit

/// Zero-invalidation store of token chip rects inside the `"bigbang-board"` coordinate space.
@MainActor
private final class BigBangTokenFrameStore {
    var frames: [Int: CGRect] = [:]

    func clear() {
        frames.removeAll(keepingCapacity: true)
    }

    func record(_ rect: CGRect, for index: Int) {
        guard rect.width > 0, rect.height > 0 else { return }
        frames[index] = rect
    }

    /// Finds the token under `point` with forgiving hit slop so continuous finger sliding
    /// across chip gaps feels seamless.
    func tokenIndex(at point: CGPoint) -> Int? {
        for (index, rect) in frames {
            if rect.insetBy(dx: -4, dy: -5).contains(point) {
                return index
            }
        }
        // Fallback: closest chip on the same horizontal band within 18pt
        var bestIndex: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, rect) in frames {
            guard point.y >= rect.minY - 12 && point.y <= rect.maxY + 12 else { continue }
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let dist = hypot(dx, dy)
            if dist < 18 && dist < bestDistance {
                bestDistance = dist
                bestIndex = index
            }
        }
        return bestIndex
    }
}

private enum BigBangDisplayMode: String, Identifiable, Equatable {
    case urlStructure
    case smartWord
    case character
    case line

    var id: String { rawValue }

    var title: String {
        switch self {
        case .urlStructure: return "链接拆解"
        case .smartWord: return "智能分词"
        case .character: return "按字"
        case .line: return "按行"
        }
    }
}

/// Smartisan-inspired Big Bang (大爆炸) tokenization & swipe-to-select sheet for text, URLs, and code.
struct TextBigBangSheet: View {
    let item: ClipItem
    let onCopyText: (_ text: String, _ isFullCopy: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var displayMode: BigBangDisplayMode
    @State private var tokens: [TextToken] = []
    @State private var selectedIndices: Set<Int> = []
    @State private var copiedState = false
    @State private var selectionHapticTick = 0
    @State private var copyHapticTick = 0

    // Swipe-to-select state
    @State private var frameStore = BigBangTokenFrameStore()
    @State private var dragAnchorIndex: Int?
    @State private var dragLastIndex: Int?
    @State private var dragInitialSelection: Set<Int> = []
    @State private var dragPaintSelect = true
    @State private var isSwipeLockEnabled = true
    @State private var viewportHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0

    private let sourceText: String
    private let isURLItem: Bool
    private let isCodeItem: Bool
    private let supportsLineMode: Bool
    private let cleanableURLText: String?

    init(
        item: ClipItem,
        onCopyText: @escaping (_ text: String, _ isFullCopy: Bool) -> Void
    ) {
        self.item = item
        self.onCopyText = onCopyText

        let raw = item.text ?? item.displayPreview
        self.sourceText = raw
        let isURL = item.kind == .url || TextTokenizer.isSingleURL(raw)
        self.isURLItem = isURL
        self.isCodeItem = ClipTileMetaCache.meta(for: item).isCodeTile
        self.supportsLineMode = TextTokenizer.supportsLineMode(for: raw)
        if isURL {
            let cleaned = ContentClassifier.cleanTrackingParameters(from: raw)
            self.cleanableURLText = (cleaned != raw) ? cleaned : nil
        } else {
            self.cleanableURLText = nil
        }

        let initialMode: BigBangDisplayMode = isURL ? .urlStructure : .smartWord
        _displayMode = State(initialValue: initialMode)
        _tokens = State(initialValue: Self.buildTokens(for: raw, mode: initialMode))
    }

    private var availableModes: [BigBangDisplayMode] {
        var modes: [BigBangDisplayMode] = []
        if isURLItem {
            modes.append(.urlStructure)
        }
        modes.append(.smartWord)
        modes.append(.character)
        if supportsLineMode {
            modes.append(.line)
        }
        return modes
    }

    private var tokenizerMode: TextTokenizationMode {
        switch displayMode {
        case .urlStructure, .smartWord: return .smart
        case .character: return .character
        case .line: return .line
        }
    }

    private var assembledSelection: String {
        TextTokenizer.assemble(
            tokens: tokens,
            selectedIndices: selectedIndices,
            originalText: sourceText,
            mode: tokenizerMode
        )
    }

    private var contentOverflowsViewport: Bool {
        viewportHeight > 0 && contentHeight > viewportHeight + 12
    }

    private var isDirectSwipeActive: Bool {
        !contentOverflowsViewport || isSwipeLockEnabled
    }

    private var isCurrentlyDragging: Bool {
        dragAnchorIndex != nil
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                selectionPreviewStage
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 10)

                modeControlBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)

                tokenScrollArea
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(isURLItem ? "链接拆解" : "分词选取")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("关闭")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                bottomActionBar
            }
        }
        .interactiveDismissDisabled(isCurrentlyDragging || !selectedIndices.isEmpty)
        .sensoryFeedback(.selection, trigger: selectionHapticTick)
        .sensoryFeedback(.success, trigger: copyHapticTick)
        .onChange(of: displayMode) { _, newMode in
            frameStore.clear()
            selectedIndices.removeAll()
            dragAnchorIndex = nil
            dragLastIndex = nil
            tokens = Self.buildTokens(for: sourceText, mode: newMode)
            selectionHapticTick += 1
        }
    }

    // MARK: - Top Mode Switcher

    private var modeControlBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(availableModes) { mode in
                        let isSelected = displayMode == mode
                        Button {
                            withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                                displayMode = mode
                            }
                        } label: {
                            Text(mode.title)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .white : .secondary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background {
                                    if isSelected {
                                        Capsule().fill(Color.accentColor)
                                    } else {
                                        Capsule().fill(Color(.secondarySystemGroupedBackground))
                                    }
                                }
                                .overlay {
                                    if !isSelected {
                                        Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if contentOverflowsViewport {
                Button {
                    withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                        isSwipeLockEnabled.toggle()
                    }
                    selectionHapticTick += 1
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isSwipeLockEnabled ? "hand.draw.fill" : "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                        Text(isSwipeLockEnabled ? "划词" : "滚动")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(isSwipeLockEnabled ? Color.accentColor : .secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        isSwipeLockEnabled
                            ? Color.accentColor.opacity(0.14)
                            : Color(.secondarySystemGroupedBackground),
                        in: Capsule()
                    )
                    .overlay {
                        Capsule().strokeBorder(
                            isSwipeLockEnabled ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08),
                            lineWidth: 0.75
                        )
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isSwipeLockEnabled ? "当前为划词模式，轻点切换滚动浏览" : "当前为滚动模式，轻点切换划词")
            }
        }
    }

    // MARK: - Fixed-Height Top Selection Preview Stage (Zero Layout Shift on Lower Token Cloud!)

    private var selectionPreviewStage: some View {
        let previewText = assembledSelection
        let hasSelection = !previewText.isEmpty

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: hasSelection ? "text.badge.checkmark" : "hand.draw")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(hasSelection ? Color.accentColor : .secondary)

                Text(
                    hasSelection
                        ? "已选 \(previewText.count) 字（\(selectedIndices.count) 块）"
                        : (isDirectSwipeActive ? "轻点或手指滑动下方词块连选" : "上下滑动浏览，轻点词块或切回划词模式")
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(hasSelection ? .primary : .secondary)
                .lineLimit(1)

                Spacer(minLength: 4)

                if hasSelection {
                    Button {
                        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                            selectedIndices.removeAll()
                        }
                        selectionHapticTick += 1
                    } label: {
                        Text("清除")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            // Fixed-height internal scroll container so multi-line selections NEVER push
            // the mode bar or token cloud downward during finger swiping!
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        if hasSelection {
                            Text(previewText)
                                .font(isURLItem || isCodeItem ? .footnote.monospaced() : .subheadline)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        } else {
                            Text("选中结果会实时显示在这里，多行时可在此区域内独立滚动，不会顶动下方词块。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("preview-bottom")
                    }
                }
                .onChange(of: previewText) { _, newText in
                    guard !newText.isEmpty else { return }
                    proxy.scrollTo("preview-bottom", anchor: .bottom)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(height: 112, alignment: .topLeading)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(
                    hasSelection ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.07),
                    lineWidth: hasSelection ? 1 : 0.75
                )
        }
        .animation(.easeOut(duration: 0.14), value: hasSelection)
    }

    // MARK: - Token Cloud with 120Hz Swipe Selection

    private var tokenScrollArea: some View {
        ScrollView {
            tokenCloudContent
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
                .coordinateSpace(name: "bigbang-board")
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    contentHeight = newHeight
                }
                .contentShape(Rectangle())
                .gesture(swipeSelectionGesture, isEnabled: isDirectSwipeActive)
        }
        .scrollDisabled(isDirectSwipeActive)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            viewportHeight = newHeight
        }
    }

    @ViewBuilder
    private var tokenCloudContent: some View {
        if displayMode == .line {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(tokens) { token in
                    tokenChip(token, isFullWidth: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            BigBangFlowLayout(horizontalSpacing: 7, verticalSpacing: 8) {
                ForEach(tokens) { token in
                    tokenChip(token, isFullWidth: false)
                        .layoutValue(key: BigBangLineBreakKey.self, value: token.hasLineBreakAfter)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func tokenChip(_ token: TextToken, isFullWidth: Bool) -> some View {
        let isSelected = selectedIndices.contains(token.id)
        let isActiveFingerTarget = dragLastIndex == token.id && isCurrentlyDragging
        let isPunct = token.kind == .punctuation
        let isChar = token.kind == .character
        let kindTag = urlRoleLabel(for: token.kind)

        let horizontalPad: CGFloat = isFullWidth ? 13 : (isPunct ? 7.5 : (isChar ? 9.5 : 11))
        let verticalPad: CGFloat = isFullWidth ? 10 : (isChar ? 7.5 : 7)

        return HStack(spacing: 5) {
            if let kindTag {
                Text(kindTag)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(isSelected ? .white.opacity(0.85) : urlKindAccent(for: token.kind))
            }

            Text(token.text)
                .font(chipFont(for: token.kind))
                .foregroundStyle(chipForeground(for: token.kind, isSelected: isSelected))
                .lineLimit(isFullWidth ? 3 : 1)
                .multilineTextAlignment(.leading)
        }
        .frame(maxWidth: isFullWidth ? .infinity : nil, alignment: .leading)
        .padding(.horizontal, horizontalPad)
        .padding(.vertical, verticalPad)
        .frame(minHeight: 34)
        .background {
            RoundedRectangle(cornerRadius: isFullWidth ? 13 : 10)
                .fill(chipBackground(for: token.kind, isSelected: isSelected))
        }
        .overlay {
            RoundedRectangle(cornerRadius: isFullWidth ? 13 : 10)
                .strokeBorder(chipBorder(for: token.kind, isSelected: isSelected), lineWidth: isSelected ? 1 : 0.75)
        }
        .scaleEffect(isActiveFingerTarget && !reduceMotion ? 1.05 : 1.0)
        .animation(.easeOut(duration: 0.10), value: isSelected)
        .animation(.easeOut(duration: 0.08), value: isActiveFingerTarget)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("bigbang-board"))
        } action: { rect in
            frameStore.record(rect, for: token.id)
        }
        .onTapGesture {
            toggleSingleToken(token.id)
        }
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    // MARK: - Swipe & Tap Mechanics

    private var swipeSelectionGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("bigbang-board"))
            .onChanged { value in
                if dragAnchorIndex == nil {
                    guard let startIdx = frameStore.tokenIndex(at: value.startLocation)
                        ?? frameStore.tokenIndex(at: value.location) else {
                        return
                    }
                    dragAnchorIndex = startIdx
                    dragLastIndex = startIdx
                    dragInitialSelection = selectedIndices
                    dragPaintSelect = !selectedIndices.contains(startIdx)
                    applyDragRange(from: startIdx, to: startIdx)
                    selectionHapticTick += 1
                    return
                }

                guard let anchor = dragAnchorIndex,
                      let hitIdx = frameStore.tokenIndex(at: value.location),
                      hitIdx != dragLastIndex else {
                    return
                }
                dragLastIndex = hitIdx
                applyDragRange(from: anchor, to: hitIdx)
                selectionHapticTick += 1
            }
            .onEnded { _ in
                dragAnchorIndex = nil
                dragLastIndex = nil
                dragInitialSelection = []
            }
    }

    private func applyDragRange(from anchor: Int, to current: Int) {
        let lower = min(anchor, current)
        let upper = max(anchor, current)
        var next = dragInitialSelection
        if dragPaintSelect {
            for idx in lower...upper {
                next.insert(idx)
            }
        } else {
            for idx in lower...upper {
                next.remove(idx)
            }
        }
        selectedIndices = next
    }

    private func toggleSingleToken(_ id: Int) {
        if selectedIndices.contains(id) {
            selectedIndices.remove(id)
        } else {
            selectedIndices.insert(id)
        }
        selectionHapticTick += 1
    }

    // MARK: - Bottom Liquid Glass Action Bar

    private var bottomActionBar: some View {
        let hasSelection = !selectedIndices.isEmpty
        let allSelected = !tokens.isEmpty && selectedIndices.count == tokens.count

        return HStack(spacing: 10) {
            Button {
                if allSelected {
                    selectedIndices.removeAll()
                } else {
                    selectedIndices = Set(tokens.indices)
                }
                selectionHapticTick += 1
            } label: {
                Text(allSelected ? "全不选" : "全选")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(Color(.tertiarySystemFill), in: Capsule())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.96))

            if let cleanableURLText {
                Button {
                    triggerCopy(cleanableURLText, isFullCopy: false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.caption.weight(.semibold))
                        Text("去追踪")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 13)
                    .frame(height: 44)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.96))
            }

            Button {
                if hasSelection {
                    let result = assembledSelection
                    triggerCopy(result, isFullCopy: result == sourceText)
                } else {
                    triggerCopy(sourceText, isFullCopy: true)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedState ? "checkmark" : "doc.on.doc.fill")
                        .font(.subheadline.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .symbolEffectsRemoved(reduceMotion)
                    Text(copiedState ? "已复制并同步" : (hasSelection ? "复制选中" : "复制全文"))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(copiedState ? Color.green : Color.accentColor, in: Capsule())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.97))
            .disabled(copiedState)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider().opacity(0.5)
        }
    }

    private func triggerCopy(_ text: String, isFullCopy: Bool) {
        guard !copiedState else { return }
        onCopyText(text, isFullCopy)
        copyHapticTick += 1
        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
            copiedState = true
        }
        Task {
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }

    // MARK: - Token Visual Styling Helpers

    private func chipFont(for kind: TextTokenKind) -> Font {
        switch kind {
        case .urlScheme, .urlHost, .urlPath, .urlQueryKey, .urlQueryValue, .urlFragment, .entity:
            return .subheadline.monospaced().weight(.medium)
        case .line:
            return isCodeItem ? .footnote.monospaced() : .subheadline
        case .punctuation:
            return .subheadline.weight(.medium)
        case .character:
            return isCodeItem ? .body.monospaced().weight(.medium) : .body.weight(.medium)
        case .word:
            return isCodeItem ? .subheadline.monospaced() : .subheadline.weight(.medium)
        }
    }

    private func chipForeground(for kind: TextTokenKind, isSelected: Bool) -> Color {
        if isSelected { return .white }
        switch kind {
        case .punctuation, .urlScheme:
            return .secondary
        default:
            return .primary
        }
    }

    private func chipBackground(for kind: TextTokenKind, isSelected: Bool) -> Color {
        if isSelected {
            return copiedState ? .green : Color.accentColor
        }
        switch kind {
        case .urlHost:
            return Color.blue.opacity(colorScheme == .dark ? 0.18 : 0.10)
        case .urlQueryKey:
            return Color.indigo.opacity(colorScheme == .dark ? 0.18 : 0.09)
        case .urlQueryValue:
            return Color.teal.opacity(colorScheme == .dark ? 0.18 : 0.09)
        case .urlFragment:
            return Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.09)
        case .entity:
            return Color.accentColor.opacity(colorScheme == .dark ? 0.14 : 0.08)
        case .punctuation, .urlScheme:
            return Color(.tertiarySystemGroupedBackground)
        default:
            return Color(.secondarySystemGroupedBackground)
        }
    }

    private func chipBorder(for kind: TextTokenKind, isSelected: Bool) -> Color {
        if isSelected {
            return (copiedState ? Color.green : Color.accentColor).opacity(0.6)
        }
        switch kind {
        case .urlHost:
            return Color.blue.opacity(0.28)
        case .urlQueryKey:
            return Color.indigo.opacity(0.26)
        case .urlQueryValue:
            return Color.teal.opacity(0.26)
        case .urlFragment:
            return Color.orange.opacity(0.26)
        case .entity:
            return Color.accentColor.opacity(0.24)
        default:
            return Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07)
        }
    }

    private func urlRoleLabel(for kind: TextTokenKind) -> String? {
        guard displayMode == .urlStructure else { return nil }
        switch kind {
        case .urlHost: return "域名"
        case .urlQueryKey: return "参数"
        case .urlQueryValue: return "值"
        case .urlFragment: return "锚点"
        default: return nil
        }
    }

    private func urlKindAccent(for kind: TextTokenKind) -> Color {
        switch kind {
        case .urlHost: return .blue
        case .urlQueryKey: return .indigo
        case .urlQueryValue: return .teal
        case .urlFragment: return .orange
        default: return .secondary
        }
    }

    private static func buildTokens(for text: String, mode: BigBangDisplayMode) -> [TextToken] {
        switch mode {
        case .urlStructure:
            return TextTokenizer.tokenize(text, mode: .smart, preferURLBreakdown: true)
        case .smartWord:
            return TextTokenizer.tokenize(text, mode: .smart, preferURLBreakdown: false)
        case .character:
            return TextTokenizer.tokenize(text, mode: .character, preferURLBreakdown: false)
        case .line:
            return TextTokenizer.tokenize(text, mode: .line, preferURLBreakdown: false)
        }
    }
}

// MARK: - Native SwiftUI FlowLayout (Zero GeometryReader Overhead)

private struct BigBangLineBreakKey: LayoutValueKey {
    static let defaultValue = false
}

private struct BigBangFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 7
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            maxUsedWidth = max(maxUsedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing

            if subview[BigBangLineBreakKey.self] {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
        }

        return CGSize(
            width: maxWidth.isFinite ? maxWidth : maxUsedWidth,
            height: y + rowHeight
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
            if x > bounds.minX && (x - bounds.minX) + size.width > maxWidth {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }

            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: min(size.width, maxWidth), height: size.height)
            )
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing

            if subview[BigBangLineBreakKey.self] {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
        }
    }
}
