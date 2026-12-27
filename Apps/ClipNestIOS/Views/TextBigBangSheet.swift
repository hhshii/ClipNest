import ClipNestCore
import SwiftUI
import UIKit

@MainActor
private final class BigBangTokenFrameStore {
    private(set) var activeMode: BigBangDisplayMode
    var frames: [Int: CGRect] = [:]
    init(initialMode: BigBangDisplayMode) { self.activeMode = initialMode }
    func reset(for mode: BigBangDisplayMode) { activeMode = mode; frames.removeAll(keepingCapacity: true) }
    func record(_ rect: CGRect, for index: Int, mode: BigBangDisplayMode) { if mode == activeMode, rect.width > 0, rect.height > 0 { frames[index] = rect } }

    func tokenIndex(at point: CGPoint) -> Int? {
        for (index, rect) in frames where rect.insetBy(dx: -4, dy: -5).contains(point) { return index }
        var bestIndex: Int?, bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, rect) in frames where point.y >= rect.minY - 12 && point.y <= rect.maxY + 12 {
            let dist = hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
            if dist < 18 && dist < bestDistance { bestDistance = dist; bestIndex = index }
        }
        return bestIndex
    }
}

private enum BigBangDisplayMode: String, Identifiable, Sendable {
    case urlStructure, smartWord, character, line
    var id: String { rawValue }
    var title: String { switch self { case .urlStructure: "链接拆解"; case .smartWord: "智能分词"; case .character: "按字"; case .line: "按行" } }
}

/// Smartisan-inspired Big Bang (大爆炸) tokenization & 120Hz swipe-to-select sheet.
struct TextBigBangSheet: View {
    let onCopyText: (_ text: String, _ isFullCopy: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var modePillNamespace

    private static let maxRenderedTokens = 800
    @State private var displayMode: BigBangDisplayMode
    @State private var tokens: [TextToken] = []
    @State private var isTokenListTruncated = false
    @State private var isLoading = true
    @State private var selectedIndices: Set<Int> = []
    @State private var copiedState = false
    @State private var selectionHapticTick = 0
    @State private var copyHapticTick = 0
    @State private var frameStore: BigBangTokenFrameStore
    @State private var dragAnchorIndex: Int?
    @State private var dragLastIndex: Int?
    @State private var dragInitialSelection: Set<Int> = []
    @State private var dragPaintSelect = true
    @State private var isSwipeLockEnabled = true
    @State private var viewportHeight: CGFloat = 0
    @State private var contentHeight: CGFloat = 0

    private let sourceText: String, isURLItem: Bool, isCodeItem: Bool, supportsLineMode: Bool, cleanableURLText: String?

    init(item: ClipItem, onCopyText: @escaping (_ text: String, _ isFullCopy: Bool) -> Void) {
        self.onCopyText = onCopyText
        let raw = item.text ?? item.displayPreview
        self.sourceText = raw
        let isURL = item.kind == .url || TextTokenizer.isSingleURL(raw)
        self.isURLItem = isURL; self.isCodeItem = ClipTileMetaCache.meta(for: item).isCodeTile
        self.supportsLineMode = TextTokenizer.supportsLineMode(for: raw)
        let cleaned = isURL ? ContentClassifier.cleanTrackingParameters(from: raw) : raw
        self.cleanableURLText = cleaned != raw ? cleaned : nil
        let initialMode: BigBangDisplayMode = isURL ? .urlStructure : .smartWord
        _displayMode = State(initialValue: initialMode)
        _frameStore = State(initialValue: BigBangTokenFrameStore(initialMode: initialMode))
    }

    private var availableModes: [BigBangDisplayMode] { (isURLItem ? [.urlStructure] : []) + [.smartWord, .character] + (supportsLineMode ? [.line] : []) }
    private var tokenizerMode: TextTokenizationMode { switch displayMode { case .urlStructure, .smartWord: .smart; case .character: .character; case .line: .line } }
    private var assembledSelection: String { TextTokenizer.assemble(tokens: tokens, selectedIndices: selectedIndices, originalText: sourceText, mode: tokenizerMode) }
    private var contentOverflowsViewport: Bool { viewportHeight > 0 && contentHeight > viewportHeight + 12 }
    private var isDirectSwipeActive: Bool { !contentOverflowsViewport || isSwipeLockEnabled }
    private var isCurrentlyDragging: Bool { dragAnchorIndex != nil }
    private var snappy: Animation { ClipMotion.adaptive(ClipMotion.snappy, reduceMotion: reduceMotion) }
    private var tactile: Animation { ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion) }

    var body: some View {
        let previewText = assembledSelection
        NavigationStack {
            VStack(spacing: 0) {
                selectionPreviewStage(previewText: previewText).padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 10)
                modeControlBar.padding(.horizontal, 16).padding(.bottom, 10)
                if isLoading { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) } else { tokenScrollArea }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(isURLItem ? "链接拆解" : "分词选取").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark").font(.subheadline.weight(.semibold)) }.accessibilityLabel("关闭")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomActionBar(previewText: previewText) }
        }
        .task(id: displayMode) {
            let mode = displayMode
            let result = await Self.buildTokens(for: sourceText, mode: tokenizerMode, splitURL: mode == .urlStructure, limit: Self.maxRenderedTokens)
            guard !Task.isCancelled, mode == displayMode else { return }
            tokens = Array(result.prefix(Self.maxRenderedTokens)); isTokenListTruncated = result.count > Self.maxRenderedTokens; isLoading = false
        }
        .task(id: copiedState) {
            guard copiedState else { return }
            try? await Task.sleep(for: .milliseconds(440))
            if !Task.isCancelled { dismiss() }
        }
        .interactiveDismissDisabled(isCurrentlyDragging || !selectedIndices.isEmpty)
        .sensoryFeedback(.selection, trigger: selectionHapticTick)
        .sensoryFeedback(.success, trigger: copyHapticTick)
    }

    private var modeControlBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(availableModes) { mode in
                        let isSelected = displayMode == mode
                        Button { switchDisplayMode(to: mode) } label: {
                            Text(mode.title).font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .white : .secondary).clipAnim(ClipMotion.gentle, reduceMotion, value: isSelected)
                                .padding(.horizontal, 13).padding(.vertical, 7).background { if isSelected { modePillBackground } }.contentShape(Capsule())
                        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.94))
                    }
                }
                .padding(3).background(Color(.secondarySystemGroupedBackground), in: Capsule())
                .overlay { Capsule().strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.11 : 0.07), lineWidth: 0.75) }
                .clipAnim(ClipMotion.fluid, reduceMotion, value: displayMode)
            }

            if contentOverflowsViewport {
                Button { withAnimation(tactile) { isSwipeLockEnabled.toggle() }; selectionHapticTick += 1 } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isSwipeLockEnabled ? "hand.draw.fill" : "arrow.up.arrow.down").font(.caption.weight(.semibold)).clipSymbolReplace(reduceMotion)
                        Text(isSwipeLockEnabled ? "划词" : "滚动").font(.caption.weight(.semibold)).contentTransition(.interpolate)
                    }
                    .foregroundStyle(isSwipeLockEnabled ? Color.accentColor : .secondary).padding(.horizontal, 11).padding(.vertical, 8)
                    .background(isSwipeLockEnabled ? Color.accentColor.opacity(0.14) : Color(.secondarySystemGroupedBackground), in: Capsule())
                    .overlay { Capsule().strokeBorder(isSwipeLockEnabled ? Color.accentColor.opacity(0.32) : Color.primary.opacity(0.08), lineWidth: 0.75) }
                }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.93)).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.84))
                    .accessibilityLabel(isSwipeLockEnabled ? "当前为划词模式，轻点切换滚动浏览" : "当前为滚动模式，轻点切换划词")
            }
        }
        .clipAnim(ClipMotion.fluid, reduceMotion, value: contentOverflowsViewport)
        .clipAnim(ClipMotion.tactile, reduceMotion, value: isSwipeLockEnabled)
    }

    @ViewBuilder
    private var modePillBackground: some View {
        let capsule = Capsule().fill(Color.accentColor).shadow(color: Color.accentColor.opacity(colorScheme == .dark ? 0.34 : 0.24), radius: 6, x: 0, y: 2)
        if reduceMotion { capsule.transition(.opacity) } else { capsule.matchedGeometryEffect(id: "bigbang-mode-pill", in: modePillNamespace) }
    }

    private func switchDisplayMode(to newMode: BigBangDisplayMode) {
        guard newMode != displayMode else { return }
        frameStore.reset(for: newMode); dragAnchorIndex = nil; dragLastIndex = nil; dragInitialSelection = []
        withAnimation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion)) {
            displayMode = newMode; selectedIndices.removeAll(); tokens = []; isLoading = true
        }
        selectionHapticTick += 1
    }

    private func selectionPreviewStage(previewText: String) -> some View {
        let hasSelection = !previewText.isEmpty, accent: Color = copiedState ? .green : .accentColor
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: copiedState ? "checkmark.circle.fill" : (hasSelection ? "text.badge.checkmark" : "hand.draw"))
                    .font(.caption.weight(.semibold)).foregroundStyle((hasSelection || copiedState) ? accent : .secondary).clipSymbolReplace(reduceMotion)
                Group {
                    if copiedState {
                        Text("已复制到剪贴板并触发同步").foregroundStyle(.green).transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.96, anchor: .leading))
                    } else if hasSelection {
                        Text("已选 \(previewText.count) 字（\(selectedIndices.count) 块）").monospacedDigit().foregroundStyle(.primary)
                            .contentTransition(.numericText()).transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.96, anchor: .leading))
                    } else {
                        Text(isDirectSwipeActive ? "轻点或手指滑动下方词块连选" : "上下滑动浏览，轻点词块或切回划词模式")
                            .foregroundStyle(.secondary).id(isDirectSwipeActive).transition(.opacity)
                    }
                }.font(.caption.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                if hasSelection && !copiedState {
                    Button { withAnimation(snappy) { selectedIndices.removeAll() }; selectionHapticTick += 1 } label: {
                        Text("清除").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 9).padding(.vertical, 3.5).background(Color(.tertiarySystemFill), in: Capsule())
                    }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.92)).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.78))
                }
            }

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        if hasSelection {
                            Text(previewText).font(isURLItem || isCodeItem ? .footnote.monospaced() : .subheadline)
                                .foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).transition(.opacity)
                        } else {
                            Text("选中结果会实时显示在这里，多行时可在此区域内独立滚动，不会顶动下方词块。")
                                .font(.caption).foregroundStyle(.tertiary).frame(maxWidth: .infinity, alignment: .leading).transition(.opacity)
                        }
                        Color.clear.frame(height: 1).id("preview-bottom")
                    }
                }
                .onChange(of: previewText) { _, newText in
                    guard !newText.isEmpty else { return }
                    if reduceMotion { proxy.scrollTo("preview-bottom", anchor: .bottom) }
                    else { withAnimation(.easeOut(duration: 0.14)) { proxy.scrollTo("preview-bottom", anchor: .bottom) } }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11).frame(height: 112, alignment: .topLeading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemGroupedBackground))
                RoundedRectangle(cornerRadius: 16).fill(accent.opacity(copiedState ? (colorScheme == .dark ? 0.14 : 0.08) : (hasSelection ? (colorScheme == .dark ? 0.08 : 0.04) : 0)))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16).strokeBorder((hasSelection || copiedState) ? accent.opacity(copiedState ? 0.48 : 0.34) : Color.primary.opacity(0.07),
                                                            lineWidth: (hasSelection || copiedState) ? 1.1 : 0.75)
        }
        .clipAnim(ClipMotion.snappy, reduceMotion, value: hasSelection).clipAnim(ClipMotion.snappy, reduceMotion, value: copiedState)
        .clipAnim(ClipMotion.micro, reduceMotion, value: previewText.count).clipAnim(ClipMotion.micro, reduceMotion, value: selectedIndices.count)
        .clipAnim(ClipMotion.gentle, reduceMotion, value: isDirectSwipeActive)
    }

    private var tokenScrollArea: some View {
        ScrollView {
            ZStack(alignment: .topLeading) {
                tokenCloudContent.id(displayMode).transition(ClipTransition.softScale(reduceMotion: reduceMotion, scale: 0.965, anchor: .top))
            }
            .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 24)
            .coordinateSpace(name: "bigbang-board")
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if abs(contentHeight - $0) > 0.5 { contentHeight = $0 } }
            .contentShape(Rectangle())
            .gesture(swipeSelectionGesture, isEnabled: isDirectSwipeActive)
        }
        .scrollDisabled(isDirectSwipeActive)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if abs(viewportHeight - $0) > 0.5 { viewportHeight = $0 } }
    }

    private var tokenCloudContent: some View {
        let mode = displayMode
        return VStack(alignment: .leading, spacing: 0) {
            if mode == .line {
                VStack(alignment: .leading, spacing: 8) { ForEach(tokens) { makeTokenChip($0, mode: mode, isFullWidth: true) } }.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                BigBangFlowLayout(horizontalSpacing: 7, verticalSpacing: 8) {
                    ForEach(tokens) { makeTokenChip($0, mode: mode, isFullWidth: false).layoutValue(key: BigBangLineBreakKey.self, value: $0.hasLineBreakAfter) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if isTokenListTruncated {
                Text("文本较长，仅展示前 \(tokens.count) 个词块。清除选择后可复制全文。").font(.caption).foregroundStyle(.secondary).padding(.top, 10)
            }
        }
    }

    private func makeTokenChip(_ token: TextToken, mode: BigBangDisplayMode, isFullWidth: Bool) -> some View {
        let isSelected = selectedIndices.contains(token.id), isActive = dragLastIndex == token.id && isCurrentlyDragging
        return BigBangTokenChip(
            token: token, displayMode: mode, isSelected: isSelected, isActiveFingerTarget: isActive,
            copiedState: copiedState, isFullWidth: isFullWidth, isCodeItem: isCodeItem, reduceMotion: reduceMotion, colorScheme: colorScheme,
            onFrameChange: { frameStore.record($0, for: token.id, mode: mode) },
            onTap: {
                guard displayMode == mode else { return }
                withAnimation(tactile) { if selectedIndices.contains(token.id) { selectedIndices.remove(token.id) } else { selectedIndices.insert(token.id) } }
                selectionHapticTick += 1
            }
        ).equatable().zIndex(isActive ? 2 : (isSelected ? 1 : 0))
    }

    private var swipeSelectionGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("bigbang-board"))
            .onChanged { value in
                if dragAnchorIndex == nil {
                    guard let start = frameStore.tokenIndex(at: value.startLocation) ?? frameStore.tokenIndex(at: value.location) else { return }
                    dragAnchorIndex = start; dragLastIndex = start; dragInitialSelection = selectedIndices; dragPaintSelect = !selectedIndices.contains(start)
                    applyDragRange(from: start, to: start); selectionHapticTick += 1; return
                }
                guard let anchor = dragAnchorIndex, let hit = frameStore.tokenIndex(at: value.location), hit != dragLastIndex else { return }
                dragLastIndex = hit; applyDragRange(from: anchor, to: hit); selectionHapticTick += 1
            }
            .onEnded { _ in
                withAnimation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)) { dragAnchorIndex = nil; dragLastIndex = nil }
                dragInitialSelection = []
            }
    }

    private func applyDragRange(from anchor: Int, to current: Int) {
        var next = dragInitialSelection
        for idx in min(anchor, current)...max(anchor, current) { if dragPaintSelect { next.insert(idx) } else { next.remove(idx) } }
        if next != selectedIndices { withAnimation(tactile) { selectedIndices = next } }
    }

    private func bottomActionBar(previewText: String) -> some View {
        let count = previewText.count, hasSelection = !selectedIndices.isEmpty
        let allSelected = !tokens.isEmpty && selectedIndices.count == tokens.count
        return HStack(spacing: 10) {
            Button { withAnimation(snappy) { selectedIndices = allSelected ? [] : Set(tokens.indices) }; selectionHapticTick += 1 } label: {
                HStack(spacing: 5) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "checklist").font(.caption.weight(.semibold)).clipSymbolReplace(reduceMotion)
                    Text(allSelected ? "全不选" : (isTokenListTruncated ? "选本页" : "全选")).font(.subheadline.weight(.semibold)).contentTransition(.interpolate)
                }.foregroundStyle(allSelected ? Color.accentColor : .primary).padding(.horizontal, 14).frame(height: 44)
                    .background(allSelected ? Color.accentColor.opacity(0.14) : Color(.tertiarySystemFill), in: Capsule())
            }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.95)).disabled(copiedState).opacity(copiedState ? 0.55 : 1)

            if let cleanableURLText {
                Button { triggerCopy(cleanableURLText, isFullCopy: false) } label: {
                    HStack(spacing: 4) { Image(systemName: "sparkles").font(.caption.weight(.semibold)); Text("去追踪").font(.subheadline.weight(.semibold)) }
                        .foregroundStyle(Color.accentColor).padding(.horizontal, 13).frame(height: 44).background(Color.accentColor.opacity(0.14), in: Capsule())
                }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.95)).disabled(copiedState).opacity(copiedState ? 0.55 : 1)
            }

            Button { triggerCopy(hasSelection ? previewText : sourceText, isFullCopy: !hasSelection || previewText == sourceText) } label: {
                HStack(spacing: 6) {
                    Image(systemName: copiedState ? "checkmark" : (hasSelection ? "doc.on.doc.fill" : "doc.on.doc")).font(.subheadline.weight(.semibold)).clipSymbolReplace(reduceMotion)
                    Text(copiedState ? "已复制并同步" : (hasSelection ? "复制选中" : "复制全文")).font(.subheadline.weight(.semibold)).contentTransition(.interpolate).lineLimit(1)
                    if hasSelection && !copiedState {
                        Text("\(count)字").font(.caption2.weight(.bold).monospacedDigit())
                            .padding(.horizontal, 6.5).padding(.vertical, 2.5).background(.white.opacity(0.22), in: Capsule())
                            .contentTransition(.numericText()).transition(ClipTransition.pop(reduceMotion: reduceMotion, scale: 0.78))
                    }
                }
                .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 44)
                .background(copiedState ? Color.green : Color.accentColor, in: Capsule())
                .shadow(color: (copiedState ? Color.green : Color.accentColor).opacity(0.26), radius: 8, x: 0, y: 3)
            }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.965)).disabled(copiedState)
        }
        .padding(.horizontal, 16).padding(.vertical, 10).background(.ultraThinMaterial).overlay(alignment: .top) { Divider().opacity(0.5) }
        .clipAnim(ClipMotion.snappy, reduceMotion, value: hasSelection).clipAnim(ClipMotion.snappy, reduceMotion, value: allSelected)
        .clipAnim(ClipMotion.snappy, reduceMotion, value: copiedState).clipAnim(ClipMotion.micro, reduceMotion, value: count)
    }

    private func triggerCopy(_ text: String, isFullCopy: Bool) {
        guard !copiedState else { return }
        onCopyText(text, isFullCopy); copyHapticTick += 1; withAnimation(snappy) { copiedState = true }
    }

    @concurrent
    private static func buildTokens(for text: String, mode: TextTokenizationMode, splitURL: Bool, limit: Int) async -> [TextToken] {
        TextTokenizer.tokenize(text, mode: mode, preferURLBreakdown: splitURL, limit: limit + 1)
    }
}

private struct BigBangTokenChip: View, Equatable {
    let token: TextToken, displayMode: BigBangDisplayMode, isSelected: Bool, isActiveFingerTarget: Bool
    let copiedState: Bool, isFullWidth: Bool, isCodeItem: Bool, reduceMotion: Bool, colorScheme: ColorScheme
    let onFrameChange: (CGRect) -> Void, onTap: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.token == rhs.token && lhs.displayMode == rhs.displayMode && lhs.isSelected == rhs.isSelected
            && lhs.isActiveFingerTarget == rhs.isActiveFingerTarget && lhs.copiedState == rhs.copiedState
            && lhs.isFullWidth == rhs.isFullWidth && lhs.isCodeItem == rhs.isCodeItem
            && lhs.reduceMotion == rhs.reduceMotion && lhs.colorScheme == rhs.colorScheme
    }

    private var tokenStyle: (role: String?, accent: Color?, darkOp: Double, lightOp: Double, borderOp: Double) {
        let isURLMode = displayMode == .urlStructure
        switch token.kind {
        case .urlHost: return (isURLMode ? "域名" : nil, .blue, 0.18, 0.10, 0.28)
        case .urlQueryKey: return (isURLMode ? "参数" : nil, .indigo, 0.18, 0.09, 0.26)
        case .urlQueryValue: return (isURLMode ? "值" : nil, .teal, 0.18, 0.09, 0.26)
        case .urlFragment: return (isURLMode ? "锚点" : nil, .orange, 0.16, 0.09, 0.26)
        case .entity: return (nil, .accentColor, 0.14, 0.08, 0.24)
        default: return (nil, nil, 0, 0, 0)
        }
    }

    var body: some View {
        let s = tokenStyle, dark = colorScheme == .dark, radius: CGFloat = isFullWidth ? 13 : 10, highlight: Color = copiedState ? .green : .accentColor
        let scale: CGFloat = reduceMotion ? 1.0 : (isActiveFingerTarget ? (isFullWidth ? 1.025 : 1.07) : (isSelected ? (isFullWidth ? 1.008 : 1.015) : 1.0))
        let bg: Color = isSelected ? highlight : (s.accent.map { $0.opacity(dark ? s.darkOp : s.lightOp) }
            ?? Color(token.kind == .punctuation || token.kind == .urlScheme ? .tertiarySystemGroupedBackground : .secondarySystemGroupedBackground))
        let border: Color = isSelected ? highlight.opacity(0.62) : (s.accent.map { $0.opacity(s.borderOp) } ?? Color.primary.opacity(dark ? 0.10 : 0.07))

        HStack(spacing: 5) {
            if let role = s.role { Text(role).font(.caption2.weight(.bold)).foregroundStyle(isSelected ? .white.opacity(0.85) : (s.accent ?? .secondary)) }
            Text(token.text).font(chipFont)
                .foregroundStyle(isSelected ? .white : (token.kind == .punctuation || token.kind == .urlScheme ? .secondary : .primary))
                .lineLimit(isFullWidth ? 3 : 1).multilineTextAlignment(.leading)
        }
        .frame(maxWidth: isFullWidth ? .infinity : nil, alignment: .leading)
        .padding(.horizontal, isFullWidth ? 13 : (token.kind == .punctuation ? 7.5 : (token.kind == .character ? 9.5 : 11)))
        .padding(.vertical, isFullWidth ? 10 : (token.kind == .character ? 7.5 : 7)).frame(minHeight: 34)
        .background { RoundedRectangle(cornerRadius: radius).fill(bg) }
        .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(border, lineWidth: isSelected ? 1.1 : 0.75) }
        .shadow(color: isSelected ? highlight.opacity(dark ? 0.30 : 0.22) : .clear,
                radius: isActiveFingerTarget ? 8 : (isSelected ? 5 : 0), x: 0, y: isActiveFingerTarget ? 3 : (isSelected ? 2 : 0))
        .scaleEffect(scale)
        .clipAnim(ClipMotion.tactile, reduceMotion, value: isSelected)
        .clipAnim(ClipMotion.micro, reduceMotion, value: isActiveFingerTarget)
        .clipAnim(ClipMotion.snappy, reduceMotion, value: copiedState)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("bigbang-board")) } action: { onFrameChange($0) }
        .onTapGesture(perform: onTap)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    private var chipFont: Font {
        switch token.kind {
        case .urlScheme, .urlHost, .urlPath, .urlQueryKey, .urlQueryValue, .urlFragment, .entity: .subheadline.monospaced().weight(.medium)
        case .line: isCodeItem ? .footnote.monospaced() : .subheadline
        case .punctuation: .subheadline.weight(.medium)
        case .character: isCodeItem ? .body.monospaced().weight(.medium) : .body.weight(.medium)
        case .word: isCodeItem ? .subheadline.monospaced() : .subheadline.weight(.medium)
        }
    }
}

private struct BigBangLineBreakKey: LayoutValueKey { static let defaultValue = false }

private struct BigBangFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 7, verticalSpacing: CGFloat = 8
    struct Cache { var size: CGSize = .zero, frames: [CGRect] = [] }
    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? .infinity
        var origin = CGPoint.zero, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        cache.frames.removeAll(keepingCapacity: true)
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
            if origin.x > 0 && origin.x + size.width > width { origin.x = 0; origin.y += rowHeight + verticalSpacing; rowHeight = 0 }
            cache.frames.append(CGRect(origin: origin, size: size))
            usedWidth = max(usedWidth, origin.x + size.width); rowHeight = max(rowHeight, size.height); origin.x += size.width + horizontalSpacing
            if subview[BigBangLineBreakKey.self] { origin.x = 0; origin.y += rowHeight + verticalSpacing; rowHeight = 0 }
        }
        cache.size = CGSize(width: width.isFinite ? width : usedWidth, height: origin.y + rowHeight)
        return cache.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if cache.size.width != bounds.width || cache.frames.count != subviews.count {
            _ = sizeThatFits(proposal: ProposedViewSize(width: bounds.width, height: nil), subviews: subviews, cache: &cache)
        }
        for (subview, frame) in zip(subviews, cache.frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: ProposedViewSize(width: min(frame.width, bounds.width), height: frame.height))
        }
    }
}
