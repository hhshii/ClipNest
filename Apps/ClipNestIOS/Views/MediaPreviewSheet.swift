import AVFoundation
import AVKit
import ClipNestCore
import SwiftUI
import UIKit

@MainActor
final class ThumbnailFrameRegistry {
    static let shared = ThumbnailFrameRegistry()
    private var frames: [UUID: CGRect] = [:]
    private init() {}
    func record(_ frame: CGRect, for id: UUID) { if frame.width > 1, frame.height > 1 { frames[id] = frame } }
    func frame(for id: UUID) -> CGRect? { frames[id] }
}

private struct HeroConfig {
    let itemID: UUID, fileURL: URL, placeholderImage: UIImage?, sizeText: String?, fallbackSourceFrame: CGRect?, reduceMotion: Bool
}

private extension CGRect {
    func isNearlyEqual(to other: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(origin.x - other.origin.x) <= tolerance && abs(origin.y - other.origin.y) <= tolerance
            && abs(size.width - other.size.width) <= tolerance && abs(size.height - other.size.height) <= tolerance
    }
}

private func normalizedSpringVelocity(gestureVelocity: CGPoint, from current: CGPoint, to target: CGPoint, clamp limit: CGFloat = 6) -> CGVector {
    let dx = target.x - current.x, dy = target.y - current.y
    return CGVector(dx: abs(dx) > 1 ? min(max(gestureVelocity.x / dx, -limit), limit) : 0,
                    dy: abs(dy) > 1 ? min(max(gestureVelocity.y / dy, -limit), limit) : 0)
}

private func shouldDismissFromPan(translation: CGPoint, velocity: CGPoint) -> Bool {
    guard !((translation.y > 0 && velocity.y < -280) || (translation.y < 0 && velocity.y > 280)) else { return false }
    return abs(translation.y) > 85 || abs(velocity.y) > 650 || abs(translation.y + velocity.y * 0.16) > 135
}

@MainActor
private func stopAnimator(_ anim: UIViewPropertyAnimator?, capturing view: UIView, alpha: Bool = true, transform: Bool = false) {
    if anim?.isRunning == true, let pres = view.layer.presentation() {
        let (a, t) = (pres.opacity, pres.affineTransform())
        anim?.stopAnimation(true)
        if alpha { view.alpha = CGFloat(a) }
        if transform { view.transform = t }
    } else { anim?.stopAnimation(true) }
}

@MainActor
private func springAnimator(duration: TimeInterval, damping: CGFloat, velocity: CGVector = .zero, animations: @escaping () -> Void) -> UIViewPropertyAnimator {
    let anim = UIViewPropertyAnimator(duration: duration, timingParameters: UISpringTimingParameters(dampingRatio: damping, initialVelocity: velocity))
    anim.addAnimations(animations); return anim
}

/// True 120Hz ProMotion X-style media preview overlay for both photos and videos.
struct MediaPreviewOverlay: View {
    let target: MediaPreviewTarget, placeholderThumbnail: UIImage?
    let onCopyImage: () -> Void, onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedImage = false
    @State private var copyTrigger = 0
    @State private var showChrome = false
    @State private var hideStatusBar = false
    @State private var dismissSignal = 0

    var body: some View {
        ZStack {
            XMediaHeroRepresentable(
                isVideo: target.item.kind == .video,
                config: HeroConfig(itemID: target.item.id, fileURL: target.fileURL, placeholderImage: placeholderThumbnail,
                                   sizeText: target.item.formattedMediaSize, fallbackSourceFrame: target.sourceFrame, reduceMotion: reduceMotion),
                dismissSignal: dismissSignal, onChromeStateChanged: handleChromeStateChange, onFinishedDismiss: onDismiss
            ).ignoresSafeArea()

            VStack {
                topChromeBar
                    .opacity(showChrome ? 1 : 0).offset(y: showChrome || reduceMotion ? 0 : -14)
                    .scaleEffect(showChrome || reduceMotion ? 1 : 0.94, anchor: .top).allowsHitTesting(showChrome)
                Spacer()
            }
        }
        .statusBarHidden(hideStatusBar)
        .accessibilityElement(children: .contain).accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { dismissSignal += 1 }
        .sensoryFeedback(.success, trigger: copyTrigger)
        .task(id: copyTrigger) {
            guard copyTrigger > 0 else { return }
            try? await Task.sleep(for: .seconds(1.4))
            if !Task.isCancelled { withAnimation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion)) { copiedImage = false } }
        }
    }

    private func handleChromeStateChange(visible: Bool, immersiveTap: Bool) {
        let anim = ClipMotion.adaptive(visible ? ClipMotion.tactile : ClipMotion.gentle, reduceMotion: reduceMotion)
        if showChrome != visible { withAnimation(anim) { showChrome = visible } }
        if immersiveTap { withAnimation(anim) { hideStatusBar = !visible } }
        else if visible && hideStatusBar { withAnimation(anim) { hideStatusBar = false } }
    }

    private var topChromeBar: some View {
        HStack(spacing: 10) {
            Button { dismissSignal += 1 } label: { chromeCircleIcon("xmark") }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90)).accessibilityLabel("关闭预览")
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if target.item.kind == .image {
                    Button {
                        onCopyImage(); copyTrigger += 1
                        withAnimation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)) { copiedImage = true }
                    } label: {
                        chromeCircleIcon(copiedImage ? "checkmark" : "doc.on.doc", tint: copiedImage ? .green : .white,
                                         bg: copiedImage ? Color.green.opacity(0.24) : Color.black.opacity(0.55),
                                         border: copiedImage ? Color.green.opacity(0.55) : Color.white.opacity(0.16),
                                         borderWidth: copiedImage ? 1.0 : 0.75, replaceSymbol: true)
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90))
                    .clipAnim(ClipMotion.micro, reduceMotion, value: copiedImage)
                    .accessibilityLabel(copiedImage ? "已拷贝" : "拷贝图片")
                }
                ShareLink(item: target, preview: SharePreview(target.fileURL.lastPathComponent)) { chromeCircleIcon("square.and.arrow.up") }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90)).accessibilityLabel("分享媒体")
            }
        }
        .padding(.horizontal, 16).padding(.top, 8)
    }

    private func chromeCircleIcon(_ name: String, tint: Color = .white, bg: Color = .black.opacity(0.55),
                                  border: Color = .white.opacity(0.16), borderWidth: CGFloat = 0.75, replaceSymbol: Bool = false) -> some View {
        Image(systemName: name).font(.body.weight(.semibold)).foregroundStyle(tint)
            .clipSymbolReplace(replaceSymbol ? reduceMotion : true)
            .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget)
            .background(bg, in: Circle()).overlay { Circle().strokeBorder(border, lineWidth: borderWidth) }.contentShape(Circle())
    }
}

private final class BottomScrimGradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    override init(frame: CGRect) {
        super.init(frame: frame); isUserInteractionEnabled = false
        let gl = layer as! CAGradientLayer
        gl.colors = [UIColor.clear.cgColor, UIColor.black.withAlphaComponent(0.48).cgColor]
        gl.startPoint = CGPoint(x: 0.5, y: 0); gl.endPoint = CGPoint(x: 0.5, y: 1)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

private final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    override init(frame: CGRect) {
        super.init(frame: frame); backgroundColor = .clear; isUserInteractionEnabled = false; playerLayer.videoGravity = .resizeAspectFill
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

private final class TactileControlButton: UIButton {
    private let iconView = UIImageView()
    private var pressAnimator: UIViewPropertyAnimator?
    override init(frame: CGRect) {
        super.init(frame: frame); iconView.tintColor = .white; iconView.contentMode = .center; iconView.isUserInteractionEnabled = false; addSubview(iconView)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() { super.layoutSubviews(); iconView.frame = bounds }
    func setSymbol(_ name: String, pointSize: CGFloat = 16, weight: UIImage.SymbolWeight = .semibold, animated: Bool, reduceMotion: Bool) {
        guard let img = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)) else { return }
        if animated && !reduceMotion { iconView.setSymbolImage(img, contentTransition: .replace.downUp) } else { iconView.image = img }
    }
    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted else { return }
            stopAnimator(pressAnimator, capturing: self, alpha: true, transform: true)
            let rm = UIAccessibility.isReduceMotionEnabled
            let anim = UIViewPropertyAnimator(duration: rm ? 0.12 : 0.20, dampingRatio: 0.80) {
                self.transform = (self.isHighlighted && !rm) ? CGAffineTransform(scaleX: 0.86, y: 0.86) : .identity
                self.alpha = self.isHighlighted ? 0.78 : 1.0
            }
            pressAnimator = anim; anim.startAnimation()
        }
    }
}

// MARK: - Unified 120Hz Hero Base Controller

private struct XMediaHeroRepresentable: UIViewControllerRepresentable {
    let isVideo: Bool, config: HeroConfig, dismissSignal: Int
    let onChromeStateChanged: (Bool, Bool) -> Void, onFinishedDismiss: () -> Void
    func makeUIViewController(context: Context) -> XMediaHeroViewController {
        isVideo ? XVideoHeroViewController(config: config, onChromeStateChanged: onChromeStateChanged, onFinishedDismiss: onFinishedDismiss)
            : XPhotoHeroViewController(config: config, onChromeStateChanged: onChromeStateChanged, onFinishedDismiss: onFinishedDismiss)
    }
    func updateUIViewController(_ vc: XMediaHeroViewController, context: Context) {
        vc.onChromeStateChanged = onChromeStateChanged; vc.onFinishedDismiss = onFinishedDismiss; vc.handleDismissSignal(dismissSignal)
    }
    static func dismantleUIViewController(_ vc: XMediaHeroViewController, coordinator: ()) { vc.tearDown() }
}

@MainActor
private class XMediaHeroViewController: UIViewController, UIGestureRecognizerDelegate {
    static let scrimHeight: CGFloat = 34, badgeInset: CGFloat = 7
    static let hiddenBadgeTransform = CGAffineTransform(translationX: 0, y: 7).scaledBy(x: 0.88, y: 0.88)

    let config: HeroConfig
    var onChromeStateChanged: (Bool, Bool) -> Void, onFinishedDismiss: () -> Void
    let backdropView = UIView(), clipContainer = UIView(), thumbnailImageView = UIImageView()
    let bottomScrimView = BottomScrimGradientView(), sizeBadgeAnchor = UIView()
    private var sizeBadgeHost: UIHostingController<MediaSizeBadge>?, sizeBadgePill = UIView(), badgeSize: CGSize = .zero

    var hasPreparedStartState = false, hasStartedOpenAnimation = false, needsPostOpenFrameSync = false
    var lastLaidOutBoundsSize: CGSize = .zero, isDismissing = false, isDraggingToDismiss = false, isChromeVisible = true
    private var lastDismissSignal = 0, dragStartCornerRadius: CGFloat = 0, dragStartBorderWidth: CGFloat = 0, dragStartBackdropAlpha: CGFloat = 1
    var activeAnimator: UIViewPropertyAnimator?, badgeAnimator: UIViewPropertyAnimator?, mediaRevealAnimator: UIViewPropertyAnimator?

    init(config: HeroConfig, onChromeStateChanged: @escaping (Bool, Bool) -> Void, onFinishedDismiss: @escaping () -> Void) {
        self.config = config; self.onChromeStateChanged = onChromeStateChanged; self.onFinishedDismiss = onFinishedDismiss
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    var resolvedThumbnailBorderColor: CGColor { UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(0.08).cgColor }
    var mediaDisplaySize: CGSize? { nil }
    var primaryMediaView: UIView { thumbnailImageView }
    var isPrimaryMediaReady: Bool { false }
    var canHandlePan: Bool { !isDismissing }
    var canBeginPan: Bool { canHandlePan }
    var canRepositionOnBoundsChange: Bool { true }
    func attachClipContainer(to rootView: UIView) { rootView.addSubview(clipContainer) }
    func setupSubclassViews() {}
    func layoutSubclassChildren(in bounds: CGRect) {}
    func prepareSubclassStartState(hasOrigin: Bool) {}
    func addSubclassOpenBadgeAnimations() {}
    func didStartOpenAnimation(hasOrigin: Bool) {}
    func applyChromeVisibility(_ visible: Bool, immersiveTap: Bool) { onChromeStateChanged(visible, immersiveTap) }
    func captureSubclassInFlightBadges() {}
    func willBeginDismiss() {}
    func addSubclassDismissOriginAnimations() {}
    func addSubclassSnapBackAnimations() {}
    func handleDoubleTapGesture(_ gesture: UITapGestureRecognizer) {}
    func shouldReceiveTouch(_ touch: UITouch) -> Bool { true }
    func tearDown() {}

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        backdropView.backgroundColor = .black; backdropView.alpha = 0
        backdropView.frame = view.bounds; backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]; view.addSubview(backdropView)
        clipContainer.clipsToBounds = true; clipContainer.layer.cornerCurve = .continuous
        clipContainer.layer.borderColor = resolvedThumbnailBorderColor; clipContainer.backgroundColor = .clear
        attachClipContainer(to: view)
        thumbnailImageView.contentMode = .scaleAspectFill; thumbnailImageView.clipsToBounds = true
        thumbnailImageView.image = config.placeholderImage; clipContainer.addSubview(thumbnailImageView)
        setupSubclassViews(); setupThumbnailSizeOverlay()

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        doubleTap.numberOfTapsRequired = 2; singleTap.numberOfTapsRequired = 1; singleTap.require(toFail: doubleTap)
        for g in [pan, doubleTap, singleTap] { g.delegate = self; view.addGestureRecognizer(g) }
    }

    private func setupThumbnailSizeOverlay() {
        guard let sizeText = config.sizeText, !sizeText.isEmpty else { bottomScrimView.isHidden = true; sizeBadgeAnchor.isHidden = true; return }
        clipContainer.addSubview(bottomScrimView)
        sizeBadgeAnchor.backgroundColor = .clear; sizeBadgeAnchor.isUserInteractionEnabled = false; clipContainer.addSubview(sizeBadgeAnchor)
        let host = UIHostingController(rootView: MediaSizeBadge(sizeText: sizeText))
        host.safeAreaRegions = []; host.view.backgroundColor = .clear; host.view.isUserInteractionEnabled = false
        addChild(host); sizeBadgeAnchor.addSubview(host.view); host.didMove(toParent: self)
        sizeBadgeHost = host; sizeBadgePill = host.view; updateHostedBadgeSize()
    }

    private func updateHostedBadgeSize() {
        guard let host = sizeBadgeHost else { return }
        let exact = host.sizeThatFits(in: CGSize(width: 240, height: 60))
        guard exact.width > 0, exact.height > 0 else { return }
        badgeSize = exact
        let saved = sizeBadgePill.transform
        sizeBadgePill.transform = .identity; sizeBadgePill.frame = CGRect(origin: .zero, size: exact); sizeBadgePill.transform = saved
    }

    func layoutClipContainerChildren() {
        let b = clipContainer.bounds; thumbnailImageView.frame = b; layoutSubclassChildren(in: b)
        if !bottomScrimView.isHidden {
            bottomScrimView.frame = CGRect(x: 0, y: b.height - Self.scrimHeight, width: b.width, height: Self.scrimHeight)
            sizeBadgeAnchor.frame = CGRect(x: Self.badgeInset, y: b.height - Self.badgeInset - badgeSize.height, width: badgeSize.width, height: badgeSize.height)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if !hasPreparedStartState { prepareStartStateAndScheduleOpenIfReady(); return }
        guard view.bounds.size != lastLaidOutBoundsSize else { return }
        lastLaidOutBoundsSize = view.bounds.size
        if hasStartedOpenAnimation, activeAnimator?.isRunning != true, !isDismissing, !isDraggingToDismiss, canRepositionOnBoundsChange {
            clipContainer.frame = fittedFullRect(for: mediaDisplaySize); layoutClipContainerChildren()
        }
    }

    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); prepareStartStateAndScheduleOpenIfReady() }

    func handleDismissSignal(_ signal: Int) {
        guard signal != lastDismissSignal else { return }
        lastDismissSignal = signal; performReturnToOriginDismiss(initialVelocity: .zero)
    }

    private func runActive(_ anim: UIViewPropertyAnimator, completion: ((UIViewAnimatingPosition) -> Void)? = nil) {
        if let completion { anim.addCompletion(completion) }
        activeAnimator = anim; anim.startAnimation()
    }

    private func prepareStartStateAndScheduleOpenIfReady() {
        guard !hasPreparedStartState, view.bounds.width > 0, view.bounds.height > 0, view.window != nil else { return }
        hasPreparedStartState = true; lastLaidOutBoundsSize = view.bounds.size; updateHostedBadgeSize()
        let originRect = config.reduceMotion ? nil : localOriginRect()
        if let originRect {
            clipContainer.frame = originRect; layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = 12; clipContainer.layer.borderWidth = 0.5
            clipContainer.layer.borderColor = resolvedThumbnailBorderColor; clipContainer.alpha = 1
            backdropView.alpha = 0; bottomScrimView.alpha = 1; sizeBadgePill.alpha = 1; sizeBadgePill.transform = .identity
        } else {
            clipContainer.frame = fittedFullRect(for: mediaDisplaySize); layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = 0; clipContainer.layer.borderWidth = 0; clipContainer.alpha = 0
            clipContainer.transform = config.reduceMotion ? .identity : CGAffineTransform(scaleX: 0.94, y: 0.94)
            backdropView.alpha = 0; bottomScrimView.alpha = 0; sizeBadgePill.alpha = 0; sizeBadgePill.transform = Self.hiddenBadgeTransform
        }
        prepareSubclassStartState(hasOrigin: originRect != nil)
        DispatchQueue.main.async { [weak self] in self?.runOpenAnimation() }
    }

    private func runOpenAnimation() {
        guard !isDismissing, !hasStartedOpenAnimation else { return }
        hasStartedOpenAnimation = true
        let hasOrigin = !config.reduceMotion && localOriginRect() != nil, fullRect = fittedFullRect(for: mediaDisplaySize)
        if hasOrigin {
            runActive(springAnimator(duration: 0.36, damping: 0.86) {
                self.clipContainer.frame = fullRect; self.layoutClipContainerChildren()
                self.clipContainer.layer.cornerRadius = 0; self.clipContainer.layer.borderWidth = 0; self.backdropView.alpha = 1
            }) { [weak self] pos in if pos == .end { self?.syncFittedFrameIfNeededAfterOpen() } }
            let bAnim = UIViewPropertyAnimator(duration: 0.16, curve: .easeOut) {
                self.addSubclassOpenBadgeAnimations()
                self.bottomScrimView.alpha = 0; self.sizeBadgePill.alpha = 0; self.sizeBadgePill.transform = Self.hiddenBadgeTransform
            }
            badgeAnimator = bAnim; bAnim.startAnimation()
        } else {
            let openBody = {
                self.clipContainer.alpha = 1; self.backdropView.alpha = 1
                if !self.config.reduceMotion { self.clipContainer.transform = .identity }
                if self.isPrimaryMediaReady { self.primaryMediaView.alpha = 1 }
            }
            let anim = config.reduceMotion ? UIViewPropertyAnimator(duration: 0.20, curve: .easeOut, animations: openBody)
                : springAnimator(duration: 0.32, damping: 0.88, animations: openBody)
            runActive(anim) { [weak self] pos in if pos == .end { self?.syncFittedFrameIfNeededAfterOpen() } }
        }
        didStartOpenAnimation(hasOrigin: hasOrigin); applyChromeVisibility(true, immersiveTap: false)
    }

    func handleAsyncDisplaySizeUpdated(_ newSize: CGSize) {
        guard hasStartedOpenAnimation else { return }
        if activeAnimator?.isRunning == true { needsPostOpenFrameSync = true }
        else if !isDraggingToDismiss, canRepositionOnBoundsChange { animateAspectFitAdjustment(to: fittedFullRect(for: newSize)) }
    }

    private func syncFittedFrameIfNeededAfterOpen() {
        guard needsPostOpenFrameSync else { return }
        needsPostOpenFrameSync = false
        if !isDismissing, !isDraggingToDismiss, canRepositionOnBoundsChange, let size = mediaDisplaySize {
            animateAspectFitAdjustment(to: fittedFullRect(for: size))
        }
    }

    func animateAspectFitAdjustment(to targetRect: CGRect) {
        guard !clipContainer.frame.isNearlyEqual(to: targetRect, tolerance: 0.5) else { return }
        if config.reduceMotion { clipContainer.frame = targetRect; layoutClipContainerChildren(); return }
        runActive(springAnimator(duration: 0.24, damping: 0.90) { self.clipContainer.frame = targetRect; self.layoutClipContainerChildren() })
    }

    func animatePrimaryMediaAlpha(to alpha: CGFloat, duration: TimeInterval, curve: UIView.AnimationCurve) {
        let target = primaryMediaView
        stopAnimator(mediaRevealAnimator, capturing: target)
        let anim = UIViewPropertyAnimator(duration: duration, curve: curve) { target.alpha = alpha }
        mediaRevealAnimator = anim; anim.startAnimation()
    }

    func captureInFlightPresentationIfNeeded() {
        if activeAnimator?.isRunning == true, let pres = clipContainer.layer.presentation() {
            let (f, cr, bw, a) = (pres.frame, pres.cornerRadius, pres.borderWidth, pres.opacity)
            let bAlpha = backdropView.layer.presentation()?.opacity ?? Float(backdropView.alpha)
            activeAnimator?.stopAnimation(true)
            clipContainer.transform = .identity; clipContainer.frame = f; layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = cr; clipContainer.layer.borderWidth = bw; clipContainer.alpha = CGFloat(a)
            backdropView.alpha = CGFloat(bAlpha)
        } else { activeAnimator?.stopAnimation(true) }
        if badgeAnimator?.isRunning == true {
            let scrim = bottomScrimView.layer.presentation()?.opacity ?? Float(bottomScrimView.alpha)
            let pillA = sizeBadgePill.layer.presentation()?.opacity ?? Float(sizeBadgePill.alpha)
            let pillT = sizeBadgePill.layer.presentation()?.affineTransform() ?? sizeBadgePill.transform
            captureSubclassInFlightBadges(); badgeAnimator?.stopAnimation(true)
            bottomScrimView.alpha = CGFloat(scrim); sizeBadgePill.alpha = CGFloat(pillA); sizeBadgePill.transform = pillT
        } else { badgeAnimator?.stopAnimation(true) }
        stopAnimator(mediaRevealAnimator, capturing: primaryMediaView)
    }

    func normalizeContainerTransformToFrame() {
        guard clipContainer.transform != .identity else { return }
        let scale = max(0.1, hypot(clipContainer.transform.a, clipContainer.transform.b)), frame = clipContainer.frame
        clipContainer.transform = .identity; clipContainer.frame = frame; layoutClipContainerChildren()
        clipContainer.layer.cornerRadius *= scale
    }

    func performReturnToOriginDismiss(initialVelocity: CGPoint) {
        guard !isDismissing else { return }
        isDismissing = true; isDraggingToDismiss = false
        willBeginDismiss(); captureInFlightPresentationIfNeeded(); applyChromeVisibility(false, immersiveTap: false); normalizeContainerTransformToFrame()
        let finish: (UIViewAnimatingPosition) -> Void = { [weak self] _ in self?.tearDown(); self?.onFinishedDismiss() }
        if let originRect = localOriginRect(), !config.reduceMotion {
            clipContainer.layer.borderColor = resolvedThumbnailBorderColor
            let vel = normalizedSpringVelocity(gestureVelocity: initialVelocity, from: clipContainer.center, to: CGPoint(x: originRect.midX, y: originRect.midY))
            runActive(springAnimator(duration: 0.30, damping: 0.90, velocity: vel) {
                self.clipContainer.frame = originRect; self.layoutClipContainerChildren()
                self.clipContainer.layer.cornerRadius = 12; self.clipContainer.layer.borderWidth = 0.5
                self.backdropView.alpha = 0; self.bottomScrimView.alpha = 0; self.sizeBadgePill.alpha = 0
                if self.config.placeholderImage != nil { self.primaryMediaView.alpha = 0 }
                self.addSubclassDismissOriginAnimations()
            }, completion: finish)
        } else {
            runActive(UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) {
                self.clipContainer.alpha = 0; self.backdropView.alpha = 0
                if !self.config.reduceMotion { self.clipContainer.transform = CGAffineTransform(scaleX: 0.94, y: 0.94) }
            }, completion: finish)
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard canHandlePan else { return }
        let translation = gesture.translation(in: view), velocity = gesture.velocity(in: view)
        switch gesture.state {
        case .began:
            captureInFlightPresentationIfNeeded()
            dragStartCornerRadius = clipContainer.layer.cornerRadius; dragStartBorderWidth = clipContainer.layer.borderWidth
            dragStartBackdropAlpha = backdropView.alpha; isDraggingToDismiss = true; applyChromeVisibility(false, immersiveTap: false)
        case .changed:
            let d = abs(translation.y), p = min(1.0, d / 320.0), cp = min(1.0, d / 180.0), bp = min(1.0, d / 140.0)
            let scale: CGFloat = config.reduceMotion ? 1.0 : max(0.84, 1.0 - p * 0.16)
            clipContainer.transform = CGAffineTransform(translationX: translation.x * 0.45, y: translation.y).scaledBy(x: scale, y: scale)
            clipContainer.layer.cornerRadius = dragStartCornerRadius + (20 - dragStartCornerRadius) * cp
            clipContainer.layer.borderWidth = dragStartBorderWidth + (0.65 - dragStartBorderWidth) * bp
            clipContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.14 * bp).cgColor
            backdropView.alpha = max(0, dragStartBackdropAlpha * (1.0 - p * 1.15))
        case .ended, .cancelled:
            let visualVel = CGPoint(x: velocity.x * 0.45, y: velocity.y)
            if shouldDismissFromPan(translation: translation, velocity: velocity) {
                performReturnToOriginDismiss(initialVelocity: visualVel)
            } else {
                isDraggingToDismiss = false; needsPostOpenFrameSync = false; normalizeContainerTransformToFrame()
                let fullRect = fittedFullRect(for: mediaDisplaySize)
                let vel = normalizedSpringVelocity(gestureVelocity: visualVel, from: clipContainer.center, to: CGPoint(x: fullRect.midX, y: fullRect.midY))
                let body = {
                    self.clipContainer.frame = fullRect; self.layoutClipContainerChildren()
                    self.clipContainer.alpha = 1; self.clipContainer.layer.cornerRadius = 0; self.clipContainer.layer.borderWidth = 0
                    self.backdropView.alpha = 1; self.bottomScrimView.alpha = 0; self.sizeBadgePill.alpha = 0
                    self.sizeBadgePill.transform = Self.hiddenBadgeTransform
                    if self.isPrimaryMediaReady { self.primaryMediaView.alpha = 1 }
                    self.addSubclassSnapBackAnimations()
                }
                let anim = config.reduceMotion ? UIViewPropertyAnimator(duration: 0.20, curve: .easeOut, animations: body)
                    : springAnimator(duration: 0.32, damping: 0.84, velocity: vel, animations: body)
                runActive(anim) { [weak self] pos in
                    if let self, pos == .end, !self.isDismissing, !self.isDraggingToDismiss { self.applyChromeVisibility(self.isChromeVisible, immersiveTap: false) }
                }
            }
        default: break
        }
    }

    @objc private func handleSingleTap() {
        if !isDismissing, !isDraggingToDismiss { isChromeVisible.toggle(); applyChromeVisibility(isChromeVisible, immersiveTap: true) }
    }
    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        if !isDismissing, !isDraggingToDismiss { handleDoubleTapGesture(gesture) }
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool { shouldReceiveTouch(touch) }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard canBeginPan else { return false }
        let v = pan.velocity(in: view); return abs(v.y) > abs(v.x) * 0.7
    }
    func localOriginRect() -> CGRect? {
        guard let globalRect = ThumbnailFrameRegistry.shared.frame(for: config.itemID) ?? config.fallbackSourceFrame,
              globalRect.width > 1, globalRect.height > 1 else { return nil }
        return view.window.map { view.convert(globalRect, from: $0) } ?? globalRect
    }
    func fittedFullRect(for mediaSize: CGSize?) -> CGRect {
        let b = view.bounds
        guard let s = mediaSize, s.width > 0, s.height > 0, b.width > 0, b.height > 0 else { return b }
        let scale = min(b.width / s.width, b.height / s.height), w = s.width * scale, h = s.height * scale
        return CGRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
    }
}

// MARK: - Photo Subclass

@MainActor
private final class XPhotoHeroViewController: XMediaHeroViewController, UIScrollViewDelegate {
    private let scrollView = UIScrollView(), highResImageView = UIImageView()
    private var activeImage: UIImage?, hasLoadedHighRes = false
    nonisolated(unsafe) private var loadTask: Task<Void, Never>?

    deinit { loadTask?.cancel() }
    override var mediaDisplaySize: CGSize? { activeImage?.size }
    override var primaryMediaView: UIView { highResImageView }
    override var isPrimaryMediaReady: Bool { hasLoadedHighRes }
    override var canHandlePan: Bool { !isDismissing && scrollView.zoomScale <= 1.02 }
    override var canRepositionOnBoundsChange: Bool { scrollView.zoomScale <= 1.01 }

    override func attachClipContainer(to rootView: UIView) {
        scrollView.frame = rootView.bounds; scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.backgroundColor = .clear; scrollView.delegate = self; scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0; scrollView.bouncesZoom = true; scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsHorizontalScrollIndicator = false; scrollView.showsVerticalScrollIndicator = false
        rootView.addSubview(scrollView); scrollView.addSubview(clipContainer)
    }

    override func setupSubclassViews() {
        activeImage = config.placeholderImage; thumbnailImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        highResImageView.contentMode = .scaleAspectFill; highResImageView.clipsToBounds = true
        highResImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]; highResImageView.alpha = 0
        clipContainer.addSubview(highResImageView)
        let url = config.fileURL
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else { return }
            let img = ClipImageEncoding.thumbnail(from: url, maxPixelSize: 2048).map(UIImage.init(cgImage:)) ?? UIImage(contentsOfFile: url.path)
            guard let prepared = img?.preparingForDisplay() ?? img, !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isDismissing else { return }
                self.activeImage = prepared; self.hasLoadedHighRes = true; self.highResImageView.image = prepared
                if self.config.placeholderImage == nil { self.thumbnailImageView.image = prepared; self.highResImageView.alpha = 1 }
                else if self.hasStartedOpenAnimation { self.animatePrimaryMediaAlpha(to: 1, duration: 0.22, curve: .easeInOut) }
                self.handleAsyncDisplaySizeUpdated(prepared.size)
            }
        }
    }

    override func layoutSubclassChildren(in bounds: CGRect) { highResImageView.frame = bounds }
    override func viewDidLayoutSubviews() { scrollView.contentSize = view.bounds.size; super.viewDidLayoutSubviews() }
    override func prepareSubclassStartState(hasOrigin: Bool) { highResImageView.alpha = hasOrigin ? ((config.placeholderImage == nil && hasLoadedHighRes) ? 1 : 0) : (hasLoadedHighRes ? 1 : 0) }
    override func didStartOpenAnimation(hasOrigin: Bool) { if hasOrigin && hasLoadedHighRes { animatePrimaryMediaAlpha(to: 1, duration: 0.24, curve: .easeInOut) } }
    override func tearDown() { loadTask?.cancel(); loadTask = nil }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { clipContainer }

    override func normalizeContainerTransformToFrame() {
        guard scrollView.zoomScale > 1.01 else { super.normalizeContainerTransformToFrame(); return }
        let visual = clipContainer.convert(clipContainer.bounds, to: view)
        scrollView.setZoomScale(1.0, animated: false); scrollView.contentOffset = .zero
        clipContainer.transform = .identity; clipContainer.frame = visual; layoutClipContainerChildren()
    }

    override func handleDoubleTapGesture(_ gesture: UITapGestureRecognizer) {
        guard activeAnimator?.isRunning != true else { return }
        if scrollView.zoomScale > 1.05 { scrollView.setZoomScale(1.0, animated: true); return }
        let p = gesture.location(in: clipContainer), w = scrollView.bounds.width / 2.4, h = scrollView.bounds.height / 2.4
        scrollView.zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let s = scrollView.bounds.size; var f = clipContainer.frame
        f.origin.x = f.size.width < s.width ? (s.width - f.size.width) / 2 : 0
        f.origin.y = f.size.height < s.height ? (s.height - f.size.height) / 2 : 0
        clipContainer.frame = f
    }
}

// MARK: - Video Subclass

@MainActor
private final class XVideoHeroViewController: XMediaHeroViewController {
    private static let hiddenControlsTransform = CGAffineTransform(translationX: 0, y: 18).scaledBy(x: 0.95, y: 0.95)

    private let playerLayerView = PlayerLayerHostView(), listPlayBadgeView = UIView()
    private let loadingPill = UIView(), loadingSpinner = UIActivityIndicatorView(style: .medium)
    private let controlsBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
    private let playPauseButton = TactileControlButton(frame: .zero), muteButton = TactileControlButton(frame: .zero)
    private let elapsedLabel = UILabel(), scrubberSlider = UISlider(), durationLabel = UILabel()

    private var player: AVPlayer?, videoDisplaySize: CGSize?, videoDurationSeconds: Double = 0
    private var isVideoReady = false, isPlaying = false, hasUserControlledPlayback = false
    private var isMuted = false, isScrubbing = false, wasPlayingBeforeScrub = false, isSeekInFlight = false, pendingSeekSeconds: Double?
    private var controlsAnimator: UIViewPropertyAnimator?, timeObserverToken: Any?
    private var readyObservation: NSKeyValueObservation?, timeControlObservation: NSKeyValueObservation?
    nonisolated(unsafe) private var didPlayToEndObserver: NSObjectProtocol?, metadataTask: Task<Void, Never>?, delayedSpinnerTask: Task<Void, Never>?

    deinit {
        metadataTask?.cancel(); delayedSpinnerTask?.cancel()
        if let o = didPlayToEndObserver { NotificationCenter.default.removeObserver(o) }
    }

    override var mediaDisplaySize: CGSize? { videoDisplaySize }
    override var primaryMediaView: UIView { playerLayerView }
    override var isPrimaryMediaReady: Bool { isVideoReady }
    override var canBeginPan: Bool { !isDismissing && !isScrubbing }

    override func setupSubclassViews() {
        videoDisplaySize = config.placeholderImage?.size
        clipContainer.backgroundColor = config.placeholderImage == nil ? .black : .clear
        playerLayerView.alpha = 0; clipContainer.addSubview(playerLayerView)
        loadingPill.backgroundColor = UIColor.black.withAlphaComponent(0.54); loadingPill.layer.cornerRadius = 22
        loadingPill.isUserInteractionEnabled = false; loadingPill.alpha = 0; loadingSpinner.color = .white; loadingSpinner.hidesWhenStopped = false
        loadingPill.addSubview(loadingSpinner); clipContainer.addSubview(loadingPill)

        listPlayBadgeView.backgroundColor = UIColor.black.withAlphaComponent(0.58); listPlayBadgeView.layer.cornerRadius = 18
        listPlayBadgeView.isUserInteractionEnabled = false
        let icon = UIImageView(image: UIImage(systemName: "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)))
        icon.tintColor = .white; icon.contentMode = .center; icon.frame = CGRect(x: 1, y: 0, width: 36, height: 36)
        listPlayBadgeView.addSubview(icon); clipContainer.addSubview(listPlayBadgeView)

        setupControlsBar(); configurePlayerAndLoadMetadata()
    }

    override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); player?.pause() }

    override func layoutSubclassChildren(in bounds: CGRect) {
        playerLayerView.frame = bounds
        loadingPill.bounds = CGRect(x: 0, y: 0, width: 44, height: 44); loadingPill.center = CGPoint(x: bounds.midX, y: bounds.midY); loadingSpinner.center = CGPoint(x: 22, y: 22)
        listPlayBadgeView.bounds = CGRect(x: 0, y: 0, width: 36, height: 36); listPlayBadgeView.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func prepareSubclassStartState(hasOrigin: Bool) {
        listPlayBadgeView.alpha = hasOrigin ? 1 : 0; listPlayBadgeView.transform = .identity
        playerLayerView.alpha = hasOrigin ? 0 : (isVideoReady ? 1 : 0)
    }
    override func addSubclassOpenBadgeAnimations() { listPlayBadgeView.alpha = 0; listPlayBadgeView.transform = CGAffineTransform(scaleX: 0.65, y: 0.65) }
    override func didStartOpenAnimation(hasOrigin: Bool) {
        if isVideoReady { animatePrimaryMediaAlpha(to: 1, duration: 0.20, curve: .easeOut) }
        if !hasUserControlledPlayback { player?.play() }
    }

    override func applyChromeVisibility(_ visible: Bool, immersiveTap: Bool) {
        super.applyChromeVisibility(visible, immersiveTap: immersiveTap)
        stopAnimator(controlsAnimator, capturing: controlsBar, alpha: true, transform: true)
        controlsBar.isUserInteractionEnabled = visible
        let duration: TimeInterval = visible ? (config.reduceMotion ? 0.16 : 0.28) : (config.reduceMotion ? 0.14 : 0.18)
        let anim: UIViewPropertyAnimator = (config.reduceMotion || !visible)
            ? UIViewPropertyAnimator(duration: duration, curve: .easeOut) {
                self.controlsBar.alpha = visible ? 1 : 0
                self.controlsBar.transform = (visible || self.config.reduceMotion) ? .identity : Self.hiddenControlsTransform
            }
            : springAnimator(duration: duration, damping: 0.86) { self.controlsBar.alpha = 1; self.controlsBar.transform = .identity }
        controlsAnimator = anim; anim.startAnimation()
    }

    override func captureSubclassInFlightBadges() { listPlayBadgeView.alpha = CGFloat(listPlayBadgeView.layer.presentation()?.opacity ?? Float(listPlayBadgeView.alpha)) }
    override func willBeginDismiss() { player?.pause(); delayedSpinnerTask?.cancel() }
    override func addSubclassDismissOriginAnimations() { loadingPill.alpha = 0; listPlayBadgeView.alpha = 0 }
    override func addSubclassSnapBackAnimations() { listPlayBadgeView.alpha = 0 }
    override func handleDoubleTapGesture(_ gesture: UITapGestureRecognizer) { togglePlayPause() }
    override func shouldReceiveTouch(_ touch: UITouch) -> Bool {
        controlsBar.alpha <= 0.01 || !controlsBar.bounds.insetBy(dx: -8, dy: -8).contains(touch.location(in: controlsBar))
    }

    override func tearDown() {
        metadataTask?.cancel(); metadataTask = nil; delayedSpinnerTask?.cancel(); delayedSpinnerTask = nil
        if let t = timeObserverToken { player?.removeTimeObserver(t); timeObserverToken = nil }
        readyObservation?.invalidate(); readyObservation = nil; timeControlObservation?.invalidate(); timeControlObservation = nil
        if let o = didPlayToEndObserver { NotificationCenter.default.removeObserver(o); didPlayToEndObserver = nil }
        playerLayerView.playerLayer.player = nil
        if let player {
            player.pause(); self.player = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func setupControlsBar() {
        controlsBar.translatesAutoresizingMaskIntoConstraints = false; controlsBar.clipsToBounds = true
        controlsBar.layer.cornerRadius = 24; controlsBar.layer.cornerCurve = .continuous
        controlsBar.layer.borderWidth = 0.75; controlsBar.layer.borderColor = UIColor.white.withAlphaComponent(0.16).cgColor
        controlsBar.alpha = 0; controlsBar.transform = config.reduceMotion ? .identity : Self.hiddenControlsTransform
        controlsBar.isUserInteractionEnabled = false; view.addSubview(controlsBar)

        playPauseButton.setSymbol("pause.fill", animated: false, reduceMotion: config.reduceMotion)
        playPauseButton.addTarget(self, action: #selector(togglePlayPause), for: .touchUpInside); playPauseButton.accessibilityLabel = "暂停"
        muteButton.setSymbol("speaker.wave.2.fill", animated: false, reduceMotion: config.reduceMotion)
        muteButton.addTarget(self, action: #selector(toggleMute), for: .touchUpInside); muteButton.accessibilityLabel = "静音"
        for (label, alpha) in [(elapsedLabel, 0.88), (durationLabel, 0.68)] {
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium); label.textColor = UIColor.white.withAlphaComponent(alpha)
            label.text = "0:00"; label.setContentHuggingPriority(.required, for: .horizontal); label.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        scrubberSlider.accessibilityLabel = "播放进度"; scrubberSlider.minimumValue = 0; scrubberSlider.maximumValue = 1; scrubberSlider.value = 0
        scrubberSlider.isContinuous = true; scrubberSlider.minimumTrackTintColor = .white; scrubberSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        scrubberSlider.setThumbImage(Self.makeScrubberThumb(12), for: .normal); scrubberSlider.setThumbImage(Self.makeScrubberThumb(16), for: .highlighted)
        scrubberSlider.addTarget(self, action: #selector(scrubberTouchDown), for: .touchDown)
        scrubberSlider.addTarget(self, action: #selector(scrubberValueChanged), for: .valueChanged)
        scrubberSlider.addTarget(self, action: #selector(scrubberTouchUp), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        let stack = UIStackView(arrangedSubviews: [playPauseButton, elapsedLabel, scrubberSlider, durationLabel, muteButton])
        stack.axis = .horizontal; stack.alignment = .center; stack.spacing = 8; stack.translatesAutoresizingMaskIntoConstraints = false
        controlsBar.contentView.addSubview(stack)

        let preferredWidth = controlsBar.widthAnchor.constraint(equalTo: view.safeAreaLayoutGuide.widthAnchor, constant: -32)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            controlsBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            controlsBar.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            controlsBar.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            controlsBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),
            controlsBar.heightAnchor.constraint(equalToConstant: 52), controlsBar.widthAnchor.constraint(lessThanOrEqualToConstant: 520), preferredWidth,
            playPauseButton.widthAnchor.constraint(equalToConstant: 40), playPauseButton.heightAnchor.constraint(equalToConstant: 40),
            muteButton.widthAnchor.constraint(equalToConstant: 40), muteButton.heightAnchor.constraint(equalToConstant: 40),
            stack.leadingAnchor.constraint(equalTo: controlsBar.contentView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: controlsBar.contentView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: controlsBar.contentView.topAnchor), stack.bottomAnchor.constraint(equalTo: controlsBar.contentView.bottomAnchor),
        ])
    }

    private static func makeScrubberThumb(_ d: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: d, height: d)).image { UIColor.white.setFill(); $0.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: d, height: d)) }
    }

    private func configurePlayerAndLoadMetadata() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        let asset = AVURLAsset(url: config.fileURL), item = AVPlayerItem(asset: asset), player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause; self.player = player; playerLayerView.playerLayer.player = player

        readyObservation = playerLayerView.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, ch in
            if ch.newValue == true { Task { @MainActor [weak self] in self?.handleVideoReady() } }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, ch in
            let playing = (ch.newValue ?? .paused) != .paused
            Task { @MainActor [weak self] in self?.updatePlayPauseAppearance(playing: playing) }
        }
        didPlayToEndObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePlayPauseAppearance(playing: false)
                if self.videoDurationSeconds > 0 { self.scrubberSlider.value = Float(self.videoDurationSeconds); self.elapsedLabel.text = Self.formatTime(self.videoDurationSeconds) }
            }
        }
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing, !self.isDismissing, time.seconds.isFinite else { return }
                let clamped = max(0, min(time.seconds, max(self.videoDurationSeconds, time.seconds)))
                if self.videoDurationSeconds > 0 { self.scrubberSlider.value = Float(clamped) }
                self.elapsedLabel.text = Self.formatTime(clamped)
            }
        }
        delayedSpinnerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isVideoReady, !self.isDismissing else { return }
                self.loadingSpinner.startAnimating()
                UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) { self.loadingPill.alpha = 1 }.startAnimation()
            }
        }
        metadataTask = Task { [weak self] in
            guard let duration = try? await asset.load(.duration), let tracks = try? await asset.loadTracks(withMediaType: .video) else { return }
            var oriented: CGSize?
            if let track = tracks.first, let nat = try? await track.load(.naturalSize), let tx = try? await track.load(.preferredTransform) {
                let t = nat.applying(tx)
                if abs(t.width) > 0, abs(t.height) > 0 { oriented = CGSize(width: abs(t.width), height: abs(t.height)) }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isDismissing else { return }
                if duration.seconds.isFinite && duration.seconds > 0 {
                    self.videoDurationSeconds = duration.seconds; self.scrubberSlider.maximumValue = Float(duration.seconds)
                    self.durationLabel.text = Self.formatTime(duration.seconds)
                }
                if let oriented { self.videoDisplaySize = oriented; self.handleAsyncDisplaySizeUpdated(oriented) }
            }
        }
    }

    private func handleVideoReady() {
        guard !isVideoReady else { return }
        isVideoReady = true; delayedSpinnerTask?.cancel(); loadingSpinner.stopAnimating()
        if loadingPill.alpha > 0 { UIViewPropertyAnimator(duration: 0.16, curve: .easeOut) { self.loadingPill.alpha = 0 }.startAnimation() }
        if !isDismissing && hasStartedOpenAnimation { animatePrimaryMediaAlpha(to: 1, duration: 0.20, curve: .easeOut) }
    }

    @objc private func togglePlayPause() {
        guard let player else { return }
        hasUserControlledPlayback = true
        if isPlaying { player.pause() } else {
            if videoDurationSeconds > 0, player.currentTime().seconds >= max(0, videoDurationSeconds - 0.12) {
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            player.play()
        }
    }

    @objc private func toggleMute() {
        guard let player else { return }
        isMuted.toggle(); player.isMuted = isMuted
        muteButton.setSymbol(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", animated: true, reduceMotion: config.reduceMotion)
        muteButton.accessibilityLabel = isMuted ? "取消静音" : "静音"
    }

    private func updatePlayPauseAppearance(playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        playPauseButton.setSymbol(playing ? "pause.fill" : "play.fill", animated: true, reduceMotion: config.reduceMotion)
        playPauseButton.accessibilityLabel = playing ? "暂停" : "播放"
    }

    @objc private func scrubberTouchDown() { hasUserControlledPlayback = true; isScrubbing = true; wasPlayingBeforeScrub = isPlaying; player?.pause() }
    @objc private func scrubberValueChanged() { let s = Double(scrubberSlider.value); elapsedLabel.text = Self.formatTime(s); scheduleSmoothSeek(to: s, exact: false) }
    @objc private func scrubberTouchUp() {
        let s = Double(scrubberSlider.value); elapsedLabel.text = Self.formatTime(s); isScrubbing = false
        let resume = wasPlayingBeforeScrub
        scheduleSmoothSeek(to: s, exact: true) { [weak self] in if let self, resume, !self.isDismissing { self.player?.play() } }
    }

    private func scheduleSmoothSeek(to seconds: Double, exact: Bool, completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard let player else { completion?(); return }
        if isSeekInFlight && !exact { pendingSeekSeconds = seconds; return }
        isSeekInFlight = true; pendingSeekSeconds = nil
        let tol = exact ? CMTime.zero : CMTime(seconds: 0.04, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeekInFlight = false
                if let q = self.pendingSeekSeconds, self.isScrubbing { self.scheduleSmoothSeek(to: q, exact: false) } else { completion?() }
            }
        }
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down)), h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
