import ClipNestCore
import SwiftUI
import UIKit

/// Zero-invalidation store of token chip rects inside the `"bigbang-board"` coordinate space.
@MainActor
private final class BigBangTokenFrameStore {
    private(set) var activeMode: BigBangDisplayMode
    var frames: [Int: CGRect] = [:]

    init(initialMode: BigBangDisplayMode) {
        self.activeMode = initialMode
    }

    func reset(for mode: BigBangDisplayMode) {
        activeMode = mode
        frames.removeAll(keepingCapacity: true)
    }

    func record(_ rect: CGRect, for index: Int, mode: BigBangDisplayMode) {
        guard mode == activeMode, rect.width > 0, rect.height > 0 else { return }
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

    @Namespace private var modePillNamespace

    private static let maxRenderedTokens = 800

    @State private var displayMode: BigBangDisplayMode
    @State private var tokens: [TextToken] = []
    @State private var isTokenListTruncated = false
    @State private var selectedIndices: Set<Int> = []
    @State private var copiedState = false
    @State private var selectionHapticTick = 0
    @State private var copyHapticTick = 0

    // Swipe-to-select state
    @State private var frameStore: BigBangTokenFrameStore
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
        let (initialTokens, truncated) = Self.buildTokens(for: raw, mode: initialMode)
        _displayMode = State(initialValue: initialMode)
        _tokens = State(initialValue: initialTokens)
        _isTokenListTruncated = State(initialValue: truncated)
        _frameStore = State(initialValue: BigBangTokenFrameStore(initialMode: initialMode))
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
        let previewText = assembledSelection

        return NavigationStack {
            VStack(spacing: 0) {
                selectionPreviewStage(previewText: previewText)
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
                bottomActionBar(previewText: previewText)
            }
        }
        .interactiveDismissDisabled(isCurrentlyDragging || !selectedIndices.isEmpty)
        .sensoryFeedback(.selection, trigger: selectionHapticTick)
        .sensoryFeedback(.success, trigger: copyHapticTick)
    }

    // MARK: - Top Mode Switcher

    private var modeControlBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(availableModes) { mode in
                        let isSelected = displayMode == mode
                        Button {
                            switchDisplayMode(to: mode)
                        } label: {
                            Text(mode.title)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .white : .secondary)
                                .animation(
                                    ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                                    value: isSelected
                                )
                                .padding(.horizontal, 13)
                                .padding(.vertical, 7)
                                .background {
                                    if isSelected {
                                        modePillBackground
                                    }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.94))
                    }
                }
                .padding(3)
                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(
                            Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.07),
                            lineWidth: 0.75
                        )
                }
                .animation(
                    ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
                    value: displayMode
                )
            }

            if contentOverflowsViewport {
                Button {
                    withAnimation(ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion)) {
                        isSwipeLockEnabled.toggle()
                    }
                    selectionHapticTick += 1
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isSwipeLockEnabled ? "hand.draw.fill" : "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                            .contentTransition(.symbolEffect(.replace.downUp))
                            .symbolEffectsRemoved(reduceMotion)
                        Text(isSwipeLockEnabled ? "划词" : "滚动")
                            .font(.caption.weight(.semibold))
                            .contentTransition(.interpolate)
                    }
                    .foregroundStyle(isSwipeLockEnabled ? Color.accentColor : .secondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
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
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.93))
                .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.84))
                .accessibilityLabel(isSwipeLockEnabled ? "当前为划词模式，轻点切换滚动浏览" : "当前为滚动模式，轻点切换划词")
            }
        }
        .animation(
            ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion),
            value: contentOverflowsViewport
        )
        .animation(
            ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion),
            value: isSwipeLockEnabled
        )
    }

    @ViewBuilder
    private var modePillBackground: some View {
        let capsule = Capsule()
            .fill(Color.accentColor)
            .shadow(
                color: Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.24),
                radius: 6,
                x: 0,
                y: 2
            )
        if reduceMotion {
            capsule
                .transition(.opacity)
        } else {
            capsule
                .matchedGeometryEffect(id: "bigbang-mode-pill", in: modePillNamespace)
        }
    }

    private func switchDisplayMode(to newMode: BigBangDisplayMode) {
        guard newMode != displayMode else { return }
        let (nextTokens, truncated) = Self.buildTokens(for: sourceText, mode: newMode)
        frameStore.reset(for: newMode)
        dragAnchorIndex = nil
        dragLastIndex = nil
        dragInitialSelection = []
        withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
            displayMode = newMode
            selectedIndices.removeAll()
            tokens = nextTokens
            isTokenListTruncated = truncated
        }
        selectionHapticTick += 1
    }

    // MARK: - Fixed-Height Top Selection Preview Stage (Zero Layout Shift on Lower Token Cloud!)

    private func selectionPreviewStage(previewText: String) -> some View {
        let hasSelection = !previewText.isEmpty
        let accentHighlight: Color = copiedState ? .green : Color.accentColor

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: copiedState ? "checkmark.circle.fill" : (hasSelection ? "text.badge.checkmark" : "hand.draw"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle((hasSelection || copiedState) ? accentHighlight : .secondary)
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .symbolEffectsRemoved(reduceMotion)

                Group {
                    if copiedState {
                        Text("已复制到剪贴板并触发同步")
                            .foregroundStyle(.green)
                            .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.96, anchor: .leading))
                    } else if hasSelection {
                        Text("已选 \(previewText.count) 字（\(selectedIndices.count) 块）")
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText())
                            .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.96, anchor: .leading))
                    } else {
                        Text(isDirectSwipeActive ? "轻点或手指滑动下方词块连选" : "上下滑动浏览，轻点词块或切回划词模式")
                            .foregroundStyle(.secondary)
                            .id(isDirectSwipeActive)
                            .transition(.opacity)
                    }
                }
                .font(.caption.weight(.medium))
                .lineLimit(1)

                Spacer(minLength: 4)

                if hasSelection && !copiedState {
                    Button {
                        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                            selectedIndices.removeAll()
                        }
                        selectionHapticTick += 1
                    } label: {
                        Text("清除")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.92))
                    .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.78))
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
                                .transition(.opacity)
                        } else {
                            Text("选中结果会实时显示在这里，多行时可在此区域内独立滚动，不会顶动下方词块。")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .transition(.opacity)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id("preview-bottom")
                    }
                }
                .onChange(of: previewText) { _, newText in
                    guard !newText.isEmpty else { return }
                    if reduceMotion {
                        proxy.scrollTo("preview-bottom", anchor: .bottom)
                    } else {
                        withAnimation(.easeOut(duration: 0.14)) {
                            proxy.scrollTo("preview-bottom", anchor: .bottom)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(height: 112, alignment: .topLeading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(.secondarySystemGroupedBackground))
                RoundedRectangle(cornerRadius: 16)
                    .fill(
                        accentHighlight.opacity(
                            copiedState
                                ? (colorScheme == .dark ? 0.14 : 0.08)
                                : (hasSelection ? (colorScheme == .dark ? 0.08 : 0.04) : 0)
                        )
                    )
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(
                    (hasSelection || copiedState)
                        ? accentHighlight.opacity(copiedState ? 0.48 : 0.34)
                        : Color.primary.opacity(0.07),
                    lineWidth: (hasSelection || copiedState) ? 1.1 : 0.75
                )
        }
        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: hasSelection)
        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: copiedState)
        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: previewText.count)
        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: selectedIndices.count)
        .animation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion), value: isDirectSwipeActive)
    }

    // MARK: - Token Cloud with 120Hz Swipe Selection

    private var tokenScrollArea: some View {
        ScrollView {
            ZStack(alignment: .topLeading) {
                tokenCloudContent
                    .id(displayMode)
                    .transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.965, anchor: .top))
            }
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 24)
            .coordinateSpace(name: "bigbang-board")
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                if abs(contentHeight - newHeight) > 0.5 {
                    contentHeight = newHeight
                }
            }
            .contentShape(Rectangle())
            .gesture(swipeSelectionGesture, isEnabled: isDirectSwipeActive)
        }
        .scrollDisabled(isDirectSwipeActive)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.height
        } action: { newHeight in
            if abs(viewportHeight - newHeight) > 0.5 {
                viewportHeight = newHeight
            }
        }
    }

    private var tokenCloudContent: some View {
        let mode = displayMode
        return VStack(alignment: .leading, spacing: 0) {
            if mode == .line {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(tokens) { token in
                        makeTokenChip(token, mode: mode, isFullWidth: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                BigBangFlowLayout(horizontalSpacing: 7, verticalSpacing: 8) {
                    ForEach(tokens) { token in
                        makeTokenChip(token, mode: mode, isFullWidth: false)
                            .layoutValue(key: BigBangLineBreakKey.self, value: token.hasLineBreakAfter)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if isTokenListTruncated {
                Text("文本较长，仅展示前 \(tokens.count) 个词块；点击底部「复制全文」仍可复制完整内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 10)
            }
        }
    }

    private func makeTokenChip(_ token: TextToken, mode: BigBangDisplayMode, isFullWidth: Bool) -> some View {
        let isSelected = selectedIndices.contains(token.id)
        let isActiveFingerTarget = dragLastIndex == token.id && isCurrentlyDragging

        return BigBangTokenChip(
            token: token,
            displayMode: mode,
            isSelected: isSelected,
            isActiveFingerTarget: isActiveFingerTarget,
            copiedState: copiedState,
            isFullWidth: isFullWidth,
            isCodeItem: isCodeItem,
            reduceMotion: reduceMotion,
            colorScheme: colorScheme,
            onFrameChange: { rect in
                frameStore.record(rect, for: token.id, mode: mode)
            },
            onTap: {
                toggleSingleToken(token.id)
            }
        )
        .equatable()
        .zIndex(isActiveFingerTarget ? 2 : (isSelected ? 1 : 0))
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
                withAnimation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)) {
                    dragAnchorIndex = nil
                    dragLastIndex = nil
                }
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
        guard next != selectedIndices else { return }
        withAnimation(ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion)) {
            selectedIndices = next
        }
    }

    private func toggleSingleToken(_ id: Int) {
        withAnimation(ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion)) {
            if selectedIndices.contains(id) {
                selectedIndices.remove(id)
            } else {
                selectedIndices.insert(id)
            }
        }
        selectionHapticTick += 1
    }

    // MARK: - Bottom Liquid Glass Action Bar

    private func bottomActionBar(previewText: String) -> some View {
        let previewCount = previewText.count
        let hasSelection = !selectedIndices.isEmpty
        let allSelected = !tokens.isEmpty && selectedIndices.count == tokens.count

        return HStack(spacing: 10) {
            Button {
                withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
                    if allSelected {
                        selectedIndices.removeAll()
                    } else {
                        selectedIndices = Set(tokens.map(\.id))
                    }
                }
                selectionHapticTick += 1
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "checklist")
                        .font(.caption.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .symbolEffectsRemoved(reduceMotion)
                    Text(allSelected ? "全不选" : "全选")
                        .font(.subheadline.weight(.semibold))
                        .contentTransition(.interpolate)
                }
                .foregroundStyle(allSelected ? Color.accentColor : .primary)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(
                    allSelected ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemFill),
                    in: Capsule()
                )
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.95))
            .disabled(copiedState)
            .opacity(copiedState ? 0.55 : 1)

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
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.95))
                .disabled(copiedState)
                .opacity(copiedState ? 0.55 : 1)
            }

            Button {
                if hasSelection {
                    triggerCopy(previewText, isFullCopy: previewText == sourceText)
                } else {
                    triggerCopy(sourceText, isFullCopy: true)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedState ? "checkmark" : (hasSelection ? "doc.on.doc.fill" : "doc.on.doc"))
                        .font(.subheadline.weight(.semibold))
                        .contentTransition(.symbolEffect(.replace.downUp))
                        .symbolEffectsRemoved(reduceMotion)
                    Text(copiedState ? "已复制并同步" : (hasSelection ? "复制选中" : "复制全文"))
                        .font(.subheadline.weight(.semibold))
                        .contentTransition(.interpolate)
                        .lineLimit(1)
                    if hasSelection && !copiedState {
                        Text("\(previewCount)字")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(.white.opacity(0.22), in: Capsule())
                            .contentTransition(.numericText())
                            .transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.78))
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background(copiedState ? Color.green : Color.accentColor, in: Capsule())
                .shadow(
                    color: (copiedState ? Color.green : Color.accentColor).opacity(0.26),
                    radius: 8,
                    x: 0,
                    y: 3
                )
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.965))
            .disabled(copiedState)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider().opacity(0.5)
        }
        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: hasSelection)
        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: allSelected)
        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: copiedState)
        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: previewCount)
    }

    private func triggerCopy(_ text: String, isFullCopy: Bool) {
        guard !copiedState else { return }
        onCopyText(text, isFullCopy)
        copyHapticTick += 1
        withAnimation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion)) {
            copiedState = true
        }
        Task {
            try? await Task.sleep(for: .milliseconds(440))
            guard !Task.isCancelled else { return }
            dismiss()
        }
    }

    private static func buildTokens(for text: String, mode: BigBangDisplayMode) -> ([TextToken], Bool) {
        let allTokens: [TextToken]
        switch mode {
        case .urlStructure:
            allTokens = TextTokenizer.tokenize(text, mode: .smart, preferURLBreakdown: true)
        case .smartWord:
            allTokens = TextTokenizer.tokenize(text, mode: .smart, preferURLBreakdown: false)
        case .character:
            allTokens = TextTokenizer.tokenize(text, mode: .character, preferURLBreakdown: false)
        case .line:
            allTokens = TextTokenizer.tokenize(text, mode: .line, preferURLBreakdown: false)
        }
        if allTokens.count > maxRenderedTokens {
            return (Array(allTokens.prefix(maxRenderedTokens)), true)
        }
        return (allTokens, false)
    }
}

// MARK: - Equatable 120Hz Token Chip

/// Isolated, `Equatable`-diffed token chip so continuous 120Hz drag-sweep across
/// hundreds of tokens only re-evaluates the 1–2 chips whose selection/finger state changed.
private struct BigBangTokenChip: View, Equatable {
    let token: TextToken
    let displayMode: BigBangDisplayMode
    let isSelected: Bool
    let isActiveFingerTarget: Bool
    let copiedState: Bool
    let isFullWidth: Bool
    let isCodeItem: Bool
    let reduceMotion: Bool
    let colorScheme: ColorScheme
    let onFrameChange: (CGRect) -> Void
    let onTap: () -> Void

    nonisolated static func == (lhs: BigBangTokenChip, rhs: BigBangTokenChip) -> Bool {
        lhs.token == rhs.token
            && lhs.displayMode == rhs.displayMode
            && lhs.isSelected == rhs.isSelected
            && lhs.isActiveFingerTarget == rhs.isActiveFingerTarget
            && lhs.copiedState == rhs.copiedState
            && lhs.isFullWidth == rhs.isFullWidth
            && lhs.isCodeItem == rhs.isCodeItem
            && lhs.reduceMotion == rhs.reduceMotion
            && lhs.colorScheme == rhs.colorScheme
    }

    var body: some View {
        let isPunct = token.kind == .punctuation
        let isChar = token.kind == .character
        let kindTag = urlRoleLabel(for: token.kind)

        let horizontalPad: CGFloat = isFullWidth ? 13 : (isPunct ? 7.5 : (isChar ? 9.5 : 11))
        let verticalPad: CGFloat = isFullWidth ? 10 : (isChar ? 7.5 : 7)
        let cornerRadius: CGFloat = isFullWidth ? 13 : 10
        let activeScale: CGFloat = isFullWidth ? 1.025 : 1.07
        let selectedScale: CGFloat = isFullWidth ? 1.008 : 1.015
        let chipScale: CGFloat = reduceMotion
            ? 1.0
            : (isActiveFingerTarget ? activeScale : (isSelected ? selectedScale : 1.0))
        let highlightColor: Color = copiedState ? .green : Color.accentColor

        HStack(spacing: 5) {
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
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(chipBackground(for: token.kind, isSelected: isSelected))
        }
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius)
                .strokeBorder(
                    chipBorder(for: token.kind, isSelected: isSelected),
                    lineWidth: isSelected ? 1.1 : 0.75
                )
        }
        .shadow(
            color: isSelected
                ? highlightColor.opacity(colorScheme == .dark ? 0.30 : 0.22)
                : .clear,
            radius: isActiveFingerTarget ? 8 : (isSelected ? 5 : 0),
            x: 0,
            y: isActiveFingerTarget ? 3 : (isSelected ? 2 : 0)
        )
        .scaleEffect(chipScale)
        .animation(ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion), value: isSelected)
        .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: isActiveFingerTarget)
        .animation(ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion), value: copiedState)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("bigbang-board"))
        } action: { rect in
            onFrameChange(rect)
        }
        .onTapGesture(perform: onTap)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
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
            return (copiedState ? Color.green : Color.accentColor).opacity(0.62)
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
