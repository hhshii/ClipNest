import AVFoundation
import AVKit
import ClipNestCore
import ImageIO
import SwiftUI
import UIKit

/// Zero-invalidation main-actor registry of live thumbnail frames in window coordinates.
/// Updating this during scrolling causes ZERO SwiftUI view updates, while guaranteeing
/// that opening (from expand icon, video tap, or context menu) and returning to origin ALWAYS know
/// the exact live Bento thumbnail rect.
@MainActor
final class ThumbnailFrameRegistry {
    static let shared = ThumbnailFrameRegistry()
    private var frames: [UUID: CGRect] = [:]

    private init() {}

    func record(_ frame: CGRect, for id: UUID) {
        guard frame.width > 1, frame.height > 1 else { return }
        frames[id] = frame
    }

    func frame(for id: UUID) -> CGRect? {
        frames[id]
    }
}

private extension CGRect {
    func isNearlyEqual(to other: CGRect, tolerance: CGFloat = 0.5) -> Bool {
        abs(origin.x - other.origin.x) <= tolerance
            && abs(origin.y - other.origin.y) <= tolerance
            && abs(size.width - other.size.width) <= tolerance
            && abs(size.height - other.size.height) <= tolerance
    }
}

private func normalizedSpringVelocity(
    gestureVelocity: CGPoint,
    from currentCenter: CGPoint,
    to targetCenter: CGPoint,
    clamp limit: CGFloat = 6
) -> CGVector {
    let dx = targetCenter.x - currentCenter.x
    let dy = targetCenter.y - currentCenter.y
    let vx = abs(dx) > 1 ? min(max(gestureVelocity.x / dx, -limit), limit) : 0
    let vy = abs(dy) > 1 ? min(max(gestureVelocity.y / dy, -limit), limit) : 0
    return CGVector(dx: vx, dy: vy)
}

private func shouldDismissFromPan(translation: CGPoint, velocity: CGPoint) -> Bool {
    let movingTowardCancel = (translation.y > 0 && velocity.y < -280)
        || (translation.y < 0 && velocity.y > 280)
    guard !movingTowardCancel else { return false }
    let projectedY = translation.y + velocity.y * 0.16
    return abs(translation.y) > 85 || abs(velocity.y) > 650 || abs(projectedY) > 135
}

/// True 120Hz ProMotion X (Twitter)-exact media preview overlay for both photos and videos.
/// Uses native CoreAnimation (`UIViewPropertyAnimator` + `CALayer` / `AVPlayerLayer`) so:
/// 1. Opening ALWAYS animates smoothly from the exact Bento thumbnail crop (`originRect`, 12pt corners,
///    file-size badge, and list thumbnail sharpness) to full-screen photo or live video with zero black flash.
/// 2. Vertical drag tracks 1:1 via `UIPanGestureRecognizer` with ZERO SwiftUI re-renders per frame (120Hz!).
/// 3. Interrupting open or snap-back mid-flight captures the live presentation layer with zero jump,
///    and both snap-back and return-to-origin carry true finger velocity into the spring.
struct MediaPreviewOverlay: View {
    let target: MediaPreviewTarget
    let placeholderThumbnail: UIImage?
    let onCopyImage: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copiedImage = false
    @State private var copyTrigger = 0
    @State private var showChrome = false
    @State private var hideStatusBar = false
    @State private var dismissSignal = 0

    var body: some View {
        ZStack {
            if target.item.kind == .video {
                XVideoHeroRepresentable(
                    itemID: target.item.id,
                    fileURL: target.fileURL,
                    placeholderImage: placeholderThumbnail,
                    sizeText: target.item.formattedMediaSize,
                    fallbackSourceFrame: target.sourceFrame,
                    reduceMotion: reduceMotion,
                    dismissSignal: dismissSignal,
                    onChromeStateChanged: { visible, immersiveTap in
                        handleChromeStateChange(visible: visible, immersiveTap: immersiveTap)
                    },
                    onFinishedDismiss: onDismiss
                )
                .ignoresSafeArea()
            } else {
                XPhotoHeroRepresentable(
                    itemID: target.item.id,
                    fileURL: target.fileURL,
                    placeholderImage: placeholderThumbnail,
                    sizeText: target.item.formattedMediaSize,
                    fallbackSourceFrame: target.sourceFrame,
                    reduceMotion: reduceMotion,
                    dismissSignal: dismissSignal,
                    onChromeStateChanged: { visible, immersiveTap in
                        handleChromeStateChange(visible: visible, immersiveTap: immersiveTap)
                    },
                    onFinishedDismiss: onDismiss
                )
                .ignoresSafeArea()
            }

            VStack {
                topChromeBar
                    .opacity(showChrome ? 1 : 0)
                    .offset(y: showChrome || reduceMotion ? 0 : -14)
                    .scaleEffect(showChrome || reduceMotion ? 1 : 0.94, anchor: .top)
                    .allowsHitTesting(showChrome)
                Spacer()
            }
        }
        .statusBarHidden(hideStatusBar)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { dismissSignal += 1 }
        .sensoryFeedback(.success, trigger: copyTrigger)
        .task(id: copyTrigger) {
            guard copyTrigger > 0 else { return }
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            withAnimation(ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion)) {
                copiedImage = false
            }
        }
    }

    private func handleChromeStateChange(visible: Bool, immersiveTap: Bool) {
        let animation = visible
            ? ClipMotion.adaptive(ClipMotion.tactile, reduceMotion: reduceMotion)
            : ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion)

        if showChrome != visible {
            withAnimation(animation) {
                showChrome = visible
            }
        }
        if immersiveTap {
            withAnimation(animation) {
                hideStatusBar = !visible
            }
        } else if visible && hideStatusBar {
            withAnimation(animation) {
                hideStatusBar = false
            }
        }
    }

    private var topChromeBar: some View {
        HStack(spacing: 10) {
            Button {
                dismissSignal += 1
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget)
                    .background(.black.opacity(0.55), in: Circle())
                    .overlay {
                        Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.75)
                    }
                    .contentShape(Circle())
            }
            .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90))
            .accessibilityLabel("关闭预览")

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if target.item.kind == .image {
                    Button {
                        onCopyImage()
                        copyTrigger += 1
                        withAnimation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion)) {
                            copiedImage = true
                        }
                    } label: {
                        Image(systemName: copiedImage ? "checkmark" : "doc.on.doc")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(copiedImage ? .green : .white)
                            .contentTransition(.symbolEffect(.replace.downUp))
                            .symbolEffectsRemoved(reduceMotion)
                            .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget)
                            .background(
                                (copiedImage ? Color.green.opacity(0.24) : Color.black.opacity(0.55)),
                                in: Circle()
                            )
                            .overlay {
                                Circle().strokeBorder(
                                    copiedImage ? Color.green.opacity(0.55) : Color.white.opacity(0.16),
                                    lineWidth: copiedImage ? 1.0 : 0.75
                                )
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90))
                    .animation(ClipMotion.adaptive(ClipMotion.micro, reduceMotion: reduceMotion), value: copiedImage)
                    .accessibilityLabel(copiedImage ? "已拷贝" : "拷贝图片")
                }

                ShareLink(item: target, preview: SharePreview(target.fileURL.lastPathComponent)) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: ClipMetrics.minTouchTarget, height: ClipMetrics.minTouchTarget)
                        .background(.black.opacity(0.55), in: Circle())
                        .overlay {
                            Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.75)
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(ScalePressButtonStyle(pressedScale: 0.90))
                .accessibilityLabel("分享媒体")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }
}

// MARK: - Layer-Backed Views (120Hz Animatable Bounds)

private final class BottomScrimGradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    private var gradientLayer: CAGradientLayer {
        // swiftlint:disable:next force_cast
        layer as! CAGradientLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        gradientLayer.colors = [
            UIColor.clear.cgColor,
            UIColor.black.withAlphaComponent(0.48).cgColor,
        ]
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 0.0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 1.0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// `AVPlayerLayer`-backed `UIView` so CoreAnimation `UIViewPropertyAnimator` bounds/position/cornerRadius
/// spring animations stay 100% lockstep with the live video pixels at 120Hz ProMotion.
private final class PlayerLayerHostView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer {
        // swiftlint:disable:next force_cast
        layer as! AVPlayerLayer
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        playerLayer.videoGravity = .resizeAspectFill
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// Tactile UIKit button with interruptible spring scale press and native SF Symbol
/// `.replace.downUp` transitions for video transport controls.
private final class TactileControlButton: UIButton {
    private let iconView = UIImageView()
    private var pressAnimator: UIViewPropertyAnimator?

    override init(frame: CGRect) {
        super.init(frame: frame)
        iconView.tintColor = .white
        iconView.contentMode = .center
        iconView.isUserInteractionEnabled = false
        addSubview(iconView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        iconView.frame = bounds
    }

    func setSymbol(
        _ systemName: String,
        pointSize: CGFloat = 16,
        weight: UIImage.SymbolWeight = .semibold,
        animated: Bool,
        reduceMotion: Bool
    ) {
        let config = UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        guard let image = UIImage(systemName: systemName, withConfiguration: config) else { return }
        if animated && !reduceMotion {
            iconView.setSymbolImage(image, contentTransition: .replace.downUp)
        } else {
            iconView.image = image
        }
    }

    override var isHighlighted: Bool {
        didSet {
            guard oldValue != isHighlighted else { return }
            if pressAnimator?.isRunning == true, let pres = layer.presentation() {
                let presTransform = pres.affineTransform()
                let presAlpha = pres.opacity
                pressAnimator?.stopAnimation(true)
                transform = presTransform
                alpha = CGFloat(presAlpha)
            } else {
                pressAnimator?.stopAnimation(true)
            }
            let reduceMotion = UIAccessibility.isReduceMotionEnabled
            let targetTransform: CGAffineTransform = (isHighlighted && !reduceMotion)
                ? CGAffineTransform(scaleX: 0.86, y: 0.86)
                : .identity
            let targetAlpha: CGFloat = isHighlighted ? 0.78 : 1.0
            let animator = UIViewPropertyAnimator(
                duration: reduceMotion ? 0.12 : 0.20,
                dampingRatio: 0.80
            ) {
                self.transform = targetTransform
                self.alpha = targetAlpha
            }
            pressAnimator = animator
            animator.startAnimation()
        }
    }
}

// MARK: - Native CoreAnimation 120Hz X-Style Photo Hero Controller

private struct XPhotoHeroRepresentable: UIViewControllerRepresentable {
    let itemID: UUID
    let fileURL: URL
    let placeholderImage: UIImage?
    let sizeText: String?
    let fallbackSourceFrame: CGRect?
    let reduceMotion: Bool
    let dismissSignal: Int
    let onChromeStateChanged: (Bool, Bool) -> Void
    let onFinishedDismiss: () -> Void

    func makeUIViewController(context: Context) -> XPhotoHeroViewController {
        XPhotoHeroViewController(
            itemID: itemID,
            fileURL: fileURL,
            placeholderImage: placeholderImage,
            sizeText: sizeText,
            fallbackSourceFrame: fallbackSourceFrame,
            reduceMotion: reduceMotion,
            onChromeStateChanged: onChromeStateChanged,
            onFinishedDismiss: onFinishedDismiss
        )
    }

    func updateUIViewController(_ vc: XPhotoHeroViewController, context: Context) {
        vc.onChromeStateChanged = onChromeStateChanged
        vc.onFinishedDismiss = onFinishedDismiss
        vc.handleDismissSignal(dismissSignal)
    }
}

@MainActor
private final class XPhotoHeroViewController: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private static let scrimHeight: CGFloat = 34
    private static let badgeInset: CGFloat = 7
    private static let hiddenBadgeTransform = CGAffineTransform(translationX: 0, y: 7).scaledBy(x: 0.88, y: 0.88)

    private let itemID: UUID
    private let fileURL: URL
    private let placeholderImage: UIImage?
    private let sizeText: String?
    private let fallbackSourceFrame: CGRect?
    private let reduceMotion: Bool
    var onChromeStateChanged: (Bool, Bool) -> Void
    var onFinishedDismiss: () -> Void

    private let backdropView = UIView()
    private let scrollView = UIScrollView()
    private let clipContainer = UIView()

    /// Dual-layer image stack for continuous sharpness/blur transition:
    /// - `thumbnailImageView` holds the exact Bento list thumbnail (matching its final softness/blur).
    /// - `highResImageView` holds the crisp 2048px display image and crossfades smoothly (`0 <-> 1`)
    ///   during open and return-to-origin transitions at 120Hz on the GPU.
    private let thumbnailImageView = UIImageView()
    private let highResImageView = UIImageView()

    /// Dynamic list-thumbnail chrome (`bottomScrimView` + hosted `MediaSizeBadge` inside untransformed
    /// `sizeBadgeAnchor`) so the file-size pill matches `MediaWidgetThumbnail` pixel-for-pixel.
    private let bottomScrimView = BottomScrimGradientView()
    private let sizeBadgeAnchor = UIView()
    private var sizeBadgeHost: UIHostingController<MediaSizeBadge>?
    private var sizeBadgePill: UIView = UIView()
    private var badgeSize: CGSize = .zero

    private var activeImage: UIImage?
    private var hasLoadedHighRes = false
    private var hasPreparedStartState = false
    private var hasStartedOpenAnimation = false
    private var needsPostOpenFrameSync = false
    private var lastLaidOutBoundsSize: CGSize = .zero
    private var isDismissing = false
    private var isDraggingToDismiss = false
    private var isChromeVisible = true
    private var lastDismissSignal = 0

    // Captured presentation baseline when drag begins (enables zero-jump mid-flight interruption)
    private var dragStartCornerRadius: CGFloat = 0
    private var dragStartBorderWidth: CGFloat = 0
    private var dragStartBackdropAlpha: CGFloat = 1

    private var activeAnimator: UIViewPropertyAnimator?
    private var badgeAnimator: UIViewPropertyAnimator?
    private var sharpnessAnimator: UIViewPropertyAnimator?
    private var loadTask: Task<Void, Never>?

    init(
        itemID: UUID,
        fileURL: URL,
        placeholderImage: UIImage?,
        sizeText: String?,
        fallbackSourceFrame: CGRect?,
        reduceMotion: Bool,
        onChromeStateChanged: @escaping (Bool, Bool) -> Void,
        onFinishedDismiss: @escaping () -> Void
    ) {
        self.itemID = itemID
        self.fileURL = fileURL
        self.placeholderImage = placeholderImage
        self.sizeText = sizeText
        self.fallbackSourceFrame = fallbackSourceFrame
        self.reduceMotion = reduceMotion
        self.onChromeStateChanged = onChromeStateChanged
        self.onFinishedDismiss = onFinishedDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        loadTask?.cancel()
    }

    private var resolvedThumbnailBorderColor: CGColor {
        UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(0.08).cgColor
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdropView.backgroundColor = .black
        backdropView.alpha = 0
        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropView)

        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.backgroundColor = .clear
        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.0
        scrollView.bouncesZoom = true
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(scrollView)

        clipContainer.clipsToBounds = true
        clipContainer.layer.cornerCurve = .continuous
        clipContainer.layer.borderColor = resolvedThumbnailBorderColor
        clipContainer.backgroundColor = .clear
        scrollView.addSubview(clipContainer)

        thumbnailImageView.contentMode = .scaleAspectFill
        thumbnailImageView.clipsToBounds = true
        thumbnailImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        clipContainer.addSubview(thumbnailImageView)

        highResImageView.contentMode = .scaleAspectFill
        highResImageView.clipsToBounds = true
        highResImageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        highResImageView.alpha = 0
        clipContainer.addSubview(highResImageView)

        if let placeholderImage {
            activeImage = placeholderImage
            thumbnailImageView.image = placeholderImage
        }

        setupThumbnailSizeOverlay()

        // Gestures: 1:1 vertical drag-to-dismiss, double-tap zoom, single-tap chrome toggle
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        view.addGestureRecognizer(singleTap)

        startLoadingDisplayImage()
    }

    private func setupThumbnailSizeOverlay() {
        guard let sizeText, !sizeText.isEmpty else {
            bottomScrimView.isHidden = true
            sizeBadgeAnchor.isHidden = true
            return
        }

        bottomScrimView.autoresizingMask = [.flexibleWidth, .flexibleTopMargin]
        clipContainer.addSubview(bottomScrimView)

        sizeBadgeAnchor.backgroundColor = .clear
        sizeBadgeAnchor.isUserInteractionEnabled = false
        sizeBadgeAnchor.autoresizingMask = [.flexibleRightMargin, .flexibleTopMargin]
        clipContainer.addSubview(sizeBadgeAnchor)

        let host = UIHostingController(rootView: MediaSizeBadge(sizeText: sizeText))
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false

        addChild(host)
        sizeBadgeAnchor.addSubview(host.view)
        host.didMove(toParent: self)

        sizeBadgeHost = host
        sizeBadgePill = host.view
        updateHostedBadgeSize()
    }

    private func updateHostedBadgeSize() {
        guard let host = sizeBadgeHost else { return }
        let exactSize = host.sizeThatFits(in: CGSize(width: 240, height: 60))
        guard exactSize.width > 0, exactSize.height > 0 else { return }
        badgeSize = exactSize
        let savedTransform = sizeBadgePill.transform
        sizeBadgePill.transform = .identity
        sizeBadgePill.frame = CGRect(origin: .zero, size: exactSize)
        sizeBadgePill.transform = savedTransform
    }

    private func layoutClipContainerChildren() {
        let bounds = clipContainer.bounds
        thumbnailImageView.frame = bounds
        highResImageView.frame = bounds
        if !bottomScrimView.isHidden {
            bottomScrimView.frame = CGRect(
                x: 0,
                y: bounds.height - Self.scrimHeight,
                width: bounds.width,
                height: Self.scrimHeight
            )
            sizeBadgeAnchor.frame = CGRect(
                x: Self.badgeInset,
                y: bounds.height - Self.badgeInset - badgeSize.height,
                width: badgeSize.width,
                height: badgeSize.height
            )
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.contentSize = view.bounds.size

        if !hasPreparedStartState {
            prepareStartStateAndScheduleOpenIfReady()
            return
        }

        // Only reposition on actual container resize (e.g., rotation or iPad Split View resize)
        // when no transition or drag is running — NEVER overwrite an in-flight hero animation!
        guard view.bounds.size != lastLaidOutBoundsSize else { return }
        lastLaidOutBoundsSize = view.bounds.size

        if hasStartedOpenAnimation,
           activeAnimator?.isRunning != true,
           !isDismissing,
           !isDraggingToDismiss,
           scrollView.zoomScale <= 1.01 {
            clipContainer.frame = fittedFullRect(for: activeImage?.size)
            layoutClipContainerChildren()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        prepareStartStateAndScheduleOpenIfReady()
    }

    func handleDismissSignal(_ signal: Int) {
        guard signal != lastDismissSignal else { return }
        lastDismissSignal = signal
        performReturnToOriginDismiss(initialVelocity: .zero)
    }

    // MARK: - Open Animation (Exact Bento Thumbnail -> Full Screen at 120Hz)

    private func prepareStartStateAndScheduleOpenIfReady() {
        guard !hasPreparedStartState,
              view.bounds.width > 0,
              view.bounds.height > 0,
              view.window != nil else {
            return
        }
        hasPreparedStartState = true
        lastLaidOutBoundsSize = view.bounds.size
        updateHostedBadgeSize()

        // Commit Frame 0 strictly inside the non-animated mount pass so the overlay starts
        // pixel-identical to the Bento thumbnail (exact crop, corner radius, border, blur, size pill).
        if let originRect = localOriginRect(), !reduceMotion {
            clipContainer.frame = originRect
            layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = 12
            clipContainer.layer.borderWidth = 0.5
            clipContainer.layer.borderColor = resolvedThumbnailBorderColor
            clipContainer.alpha = 1
            backdropView.alpha = 0
            bottomScrimView.alpha = 1
            sizeBadgePill.alpha = 1
            sizeBadgePill.transform = .identity
            highResImageView.alpha = (placeholderImage == nil && hasLoadedHighRes) ? 1 : 0
        } else {
            clipContainer.frame = fittedFullRect(for: activeImage?.size)
            layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = 0
            clipContainer.layer.borderWidth = 0
            clipContainer.alpha = 0
            clipContainer.transform = reduceMotion ? .identity : CGAffineTransform(scaleX: 0.94, y: 0.94)
            backdropView.alpha = 0
            bottomScrimView.alpha = 0
            sizeBadgePill.alpha = 0
            sizeBadgePill.transform = Self.hiddenBadgeTransform
            highResImageView.alpha = hasLoadedHighRes ? 1 : 0
        }

        // Start the spring animation on the next runloop turn OUTSIDE SwiftUI's non-animated
        // mount transaction so UIKit never suppresses the animation (UIView.areAnimationsEnabled == true).
        DispatchQueue.main.async { [weak self] in
            self?.runOpenAnimation()
        }
    }

    private func runOpenAnimation() {
        guard !isDismissing, !hasStartedOpenAnimation else { return }
        hasStartedOpenAnimation = true

        let fullRect = fittedFullRect(for: activeImage?.size)
        if localOriginRect() != nil, !reduceMotion {
            let timing = UISpringTimingParameters(dampingRatio: 0.86, initialVelocity: .zero)
            let animator = UIViewPropertyAnimator(duration: 0.36, timingParameters: timing)
            animator.addAnimations {
                self.clipContainer.frame = fullRect
                self.layoutClipContainerChildren()
                self.clipContainer.layer.cornerRadius = 0
                self.clipContainer.layer.borderWidth = 0
                self.backdropView.alpha = 1
            }
            animator.addCompletion { [weak self] position in
                guard let self, position == .end else { return }
                self.syncFittedFrameIfNeededAfterOpen()
            }
            activeAnimator = animator
            animator.startAnimation()

            // Smoothly tuck & fade out the list size pill + scrim over the first half of expansion
            let bAnim = UIViewPropertyAnimator(duration: 0.16, curve: .easeOut) {
                self.bottomScrimView.alpha = 0
                self.sizeBadgePill.alpha = 0
                self.sizeBadgePill.transform = Self.hiddenBadgeTransform
            }
            badgeAnimator = bAnim
            bAnim.startAnimation()

            // Smoothly sharpen from list thumbnail blur -> crisp 2048px full-res photo
            if hasLoadedHighRes {
                animateHighResSharpness(to: 1, duration: 0.24)
            }
        } else {
            let animator: UIViewPropertyAnimator
            if reduceMotion {
                animator = UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) {
                    self.clipContainer.alpha = 1
                    self.backdropView.alpha = 1
                    if self.hasLoadedHighRes {
                        self.highResImageView.alpha = 1
                    }
                }
            } else {
                let timing = UISpringTimingParameters(dampingRatio: 0.88, initialVelocity: .zero)
                animator = UIViewPropertyAnimator(duration: 0.32, timingParameters: timing)
                animator.addAnimations {
                    self.clipContainer.alpha = 1
                    self.clipContainer.transform = .identity
                    self.backdropView.alpha = 1
                    if self.hasLoadedHighRes {
                        self.highResImageView.alpha = 1
                    }
                }
            }
            animator.addCompletion { [weak self] position in
                guard let self, position == .end else { return }
                self.syncFittedFrameIfNeededAfterOpen()
            }
            activeAnimator = animator
            animator.startAnimation()
        }

        onChromeStateChanged(true, false)
    }

    private func syncFittedFrameIfNeededAfterOpen() {
        guard needsPostOpenFrameSync else { return }
        needsPostOpenFrameSync = false
        guard !isDismissing,
              !isDraggingToDismiss,
              scrollView.zoomScale <= 1.01,
              let size = activeImage?.size else {
            return
        }
        animateAspectFitAdjustment(to: fittedFullRect(for: size))
    }

    private func animateAspectFitAdjustment(to targetRect: CGRect) {
        guard !clipContainer.frame.isNearlyEqual(to: targetRect, tolerance: 0.5) else { return }
        if reduceMotion {
            clipContainer.frame = targetRect
            layoutClipContainerChildren()
            return
        }
        let timing = UISpringTimingParameters(dampingRatio: 0.90, initialVelocity: .zero)
        let animator = UIViewPropertyAnimator(duration: 0.24, timingParameters: timing)
        animator.addAnimations {
            self.clipContainer.frame = targetRect
            self.layoutClipContainerChildren()
        }
        activeAnimator = animator
        animator.startAnimation()
    }

    private func animateHighResSharpness(to alpha: CGFloat, duration: TimeInterval) {
        if sharpnessAnimator?.isRunning == true, let pres = highResImageView.layer.presentation() {
            let presAlpha = pres.opacity
            sharpnessAnimator?.stopAnimation(true)
            highResImageView.alpha = CGFloat(presAlpha)
        } else {
            sharpnessAnimator?.stopAnimation(true)
        }
        let anim = UIViewPropertyAnimator(duration: duration, curve: .easeInOut) {
            self.highResImageView.alpha = alpha
        }
        sharpnessAnimator = anim
        anim.startAnimation()
    }

    // MARK: - Dismiss Animation (Current Dragged State -> Exact Bento Thumbnail Crop, Blur & Size Pill at 120Hz)

    private func captureInFlightPresentationIfNeeded() {
        if activeAnimator?.isRunning == true, let pres = clipContainer.layer.presentation() {
            let presFrame = pres.frame
            let presCorner = pres.cornerRadius
            let presBorder = pres.borderWidth
            let presAlpha = pres.opacity
            let presBackdrop = backdropView.layer.presentation()?.opacity ?? Float(backdropView.alpha)
            activeAnimator?.stopAnimation(true)
            clipContainer.transform = .identity
            clipContainer.frame = presFrame
            layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = presCorner
            clipContainer.layer.borderWidth = presBorder
            clipContainer.alpha = CGFloat(presAlpha)
            backdropView.alpha = CGFloat(presBackdrop)
        } else {
            activeAnimator?.stopAnimation(true)
        }

        if badgeAnimator?.isRunning == true {
            let presScrim = bottomScrimView.layer.presentation()?.opacity ?? Float(bottomScrimView.alpha)
            let presPillAlpha = sizeBadgePill.layer.presentation()?.opacity ?? Float(sizeBadgePill.alpha)
            let presPillTransform = sizeBadgePill.layer.presentation()?.affineTransform() ?? sizeBadgePill.transform
            badgeAnimator?.stopAnimation(true)
            bottomScrimView.alpha = CGFloat(presScrim)
            sizeBadgePill.alpha = CGFloat(presPillAlpha)
            sizeBadgePill.transform = presPillTransform
        } else {
            badgeAnimator?.stopAnimation(true)
        }

        if sharpnessAnimator?.isRunning == true {
            let presHighRes = highResImageView.layer.presentation()?.opacity ?? Float(highResImageView.alpha)
            sharpnessAnimator?.stopAnimation(true)
            highResImageView.alpha = CGFloat(presHighRes)
        } else {
            sharpnessAnimator?.stopAnimation(true)
        }
    }

    private func normalizeContainerTransformToFrame() {
        if scrollView.zoomScale > 1.01 {
            let visualFrame = clipContainer.convert(clipContainer.bounds, to: view)
            scrollView.setZoomScale(1.0, animated: false)
            scrollView.contentOffset = .zero
            clipContainer.transform = .identity
            clipContainer.frame = visualFrame
            layoutClipContainerChildren()
        } else if clipContainer.transform != .identity {
            let currentScale = max(0.1, hypot(clipContainer.transform.a, clipContainer.transform.b))
            let visualFrame = clipContainer.frame
            clipContainer.transform = .identity
            clipContainer.frame = visualFrame
            layoutClipContainerChildren()
            clipContainer.layer.cornerRadius *= currentScale
        }
    }

    private func performReturnToOriginDismiss(initialVelocity: CGPoint) {
        guard !isDismissing else { return }
        isDismissing = true
        isDraggingToDismiss = false
        captureInFlightPresentationIfNeeded()
        onChromeStateChanged(false, false)

        // Normalize zoom or drag transform into pure `clipContainer.frame` so the CoreAnimation
        // spring interpolates bounds/center/cornerRadius smoothly back into the exact list thumbnail!
        normalizeContainerTransformToFrame()

        if let originRect = localOriginRect(), !reduceMotion {
            clipContainer.layer.borderColor = resolvedThumbnailBorderColor
            let springVelocity = normalizedSpringVelocity(
                gestureVelocity: initialVelocity,
                from: clipContainer.center,
                to: CGPoint(x: originRect.midX, y: originRect.midY)
            )
            let timing = UISpringTimingParameters(
                dampingRatio: 0.90,
                initialVelocity: springVelocity
            )
            let animator = UIViewPropertyAnimator(duration: 0.30, timingParameters: timing)
            animator.addAnimations {
                self.clipContainer.frame = originRect
                self.layoutClipContainerChildren()
                self.clipContainer.layer.cornerRadius = 12
                self.clipContainer.layer.borderWidth = 0.5
                self.backdropView.alpha = 0

                // Continuous sharpness/blur transition: smoothly crossfade from sharp 2048px preview
                // back to the exact Bento list thumbnail softness underneath!
                if self.placeholderImage != nil {
                    self.highResImageView.alpha = 0
                }
                self.bottomScrimView.alpha = 0
                self.sizeBadgePill.alpha = 0
            }
            animator.addCompletion { [weak self] _ in
                self?.onFinishedDismiss()
            }
            activeAnimator = animator
            animator.startAnimation()
        } else {
            let animator = UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) {
                self.clipContainer.alpha = 0
                if !self.reduceMotion {
                    self.clipContainer.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
                }
                self.backdropView.alpha = 0
            }
            animator.addCompletion { [weak self] _ in
                self?.onFinishedDismiss()
            }
            activeAnimator = animator
            animator.startAnimation()
        }
    }

    // MARK: - 1:1 Vertical Drag Gesture (Zero SwiftUI Redraws per Frame!)

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !isDismissing, scrollView.zoomScale <= 1.02 else { return }

        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)

        switch gesture.state {
        case .began:
            captureInFlightPresentationIfNeeded()
            dragStartCornerRadius = clipContainer.layer.cornerRadius
            dragStartBorderWidth = clipContainer.layer.borderWidth
            dragStartBackdropAlpha = backdropView.alpha
            isDraggingToDismiss = true
            onChromeStateChanged(false, false)

        case .changed:
            let distance = abs(translation.y)
            let progress = min(1.0, distance / 320.0)
            let cornerProgress = min(1.0, distance / 180.0)
            let borderProgress = min(1.0, distance / 140.0)
            let scale: CGFloat = reduceMotion ? 1.0 : max(0.84, 1.0 - progress * 0.16)
            clipContainer.transform = CGAffineTransform(
                translationX: translation.x * 0.45,
                y: translation.y
            ).scaledBy(x: scale, y: scale)
            clipContainer.layer.cornerRadius = dragStartCornerRadius + (20 - dragStartCornerRadius) * cornerProgress
            clipContainer.layer.borderWidth = dragStartBorderWidth + (0.65 - dragStartBorderWidth) * borderProgress
            clipContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.14 * borderProgress).cgColor
            backdropView.alpha = max(0, dragStartBackdropAlpha * (1.0 - progress * 1.15))

        case .ended, .cancelled:
            let visualVelocity = CGPoint(x: velocity.x * 0.45, y: velocity.y)
            if shouldDismissFromPan(translation: translation, velocity: velocity) {
                performReturnToOriginDismiss(initialVelocity: visualVelocity)
            } else {
                isDraggingToDismiss = false
                needsPostOpenFrameSync = false
                normalizeContainerTransformToFrame()
                let fullRect = fittedFullRect(for: activeImage?.size)
                let springVelocity = normalizedSpringVelocity(
                    gestureVelocity: visualVelocity,
                    from: clipContainer.center,
                    to: CGPoint(x: fullRect.midX, y: fullRect.midY)
                )
                let timing = UISpringTimingParameters(dampingRatio: 0.84, initialVelocity: springVelocity)
                let animator = reduceMotion
                    ? UIViewPropertyAnimator(duration: 0.20, curve: .easeOut)
                    : UIViewPropertyAnimator(duration: 0.32, timingParameters: timing)
                animator.addAnimations {
                    self.clipContainer.frame = fullRect
                    self.layoutClipContainerChildren()
                    self.clipContainer.alpha = 1
                    self.clipContainer.layer.cornerRadius = 0
                    self.clipContainer.layer.borderWidth = 0
                    self.backdropView.alpha = 1
                    self.bottomScrimView.alpha = 0
                    self.sizeBadgePill.alpha = 0
                    self.sizeBadgePill.transform = Self.hiddenBadgeTransform
                    if self.hasLoadedHighRes {
                        self.highResImageView.alpha = 1
                    }
                }
                animator.addCompletion { [weak self] position in
                    guard let self, position == .end, !self.isDismissing, !self.isDraggingToDismiss else { return }
                    self.onChromeStateChanged(self.isChromeVisible, false)
                }
                activeAnimator = animator
                animator.startAnimation()
            }

        default:
            break
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard scrollView.zoomScale <= 1.02, !isDismissing else { return false }
        let v = pan.velocity(in: view)
        return abs(v.y) > abs(v.x) * 0.7
    }

    // MARK: - Tap & UIScrollView Zoom

    @objc private func handleSingleTap() {
        guard !isDismissing, !isDraggingToDismiss else { return }
        isChromeVisible.toggle()
        onChromeStateChanged(isChromeVisible, true)
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard !isDismissing, !isDraggingToDismiss, activeAnimator?.isRunning != true else { return }
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = gesture.location(in: clipContainer)
            let targetScale: CGFloat = 2.4
            let width = scrollView.bounds.width / targetScale
            let height = scrollView.bounds.height / targetScale
            let zoomRect = CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
            scrollView.zoom(to: zoomRect, animated: true)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        clipContainer
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        let boundsSize = scrollView.bounds.size
        var frame = clipContainer.frame
        frame.origin.x = frame.size.width < boundsSize.width ? (boundsSize.width - frame.size.width) / 2 : 0
        frame.origin.y = frame.size.height < boundsSize.height ? (boundsSize.height - frame.size.height) / 2 : 0
        clipContainer.frame = frame
    }

    // MARK: - Geometry & Async Display Image Upgrade

    private func localOriginRect() -> CGRect? {
        let globalRect = ThumbnailFrameRegistry.shared.frame(for: itemID) ?? fallbackSourceFrame
        guard let globalRect,
              globalRect.width > 1,
              globalRect.height > 1 else {
            return nil
        }
        if let window = view.window {
            return view.convert(globalRect, from: window)
        }
        return globalRect
    }

    private func fittedFullRect(for imageSize: CGSize?) -> CGRect {
        let bounds = view.bounds
        guard let imageSize,
              imageSize.width > 0,
              imageSize.height > 0,
              bounds.width > 0,
              bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (bounds.width - w) / 2,
            y: (bounds.height - h) / 2,
            width: w,
            height: h
        )
    }

    private func startLoadingDisplayImage() {
        let url = fileURL
        loadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled,
                  let data = try? Data(contentsOf: url),
                  !Task.isCancelled else { return }
            let displayImage = Self.downsampledDisplayImage(from: data, maxPixelSize: 2048)
                ?? UIImage(data: data)
            let prepared = displayImage?.preparingForDisplay() ?? displayImage
            guard let prepared, !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isDismissing else { return }
                self.activeImage = prepared
                self.hasLoadedHighRes = true
                self.highResImageView.image = prepared

                if self.placeholderImage == nil {
                    self.thumbnailImageView.image = prepared
                    self.highResImageView.alpha = 1
                } else if self.hasStartedOpenAnimation {
                    // Crossfade smoothly from soft list thumbnail -> sharp full-res image
                    self.animateHighResSharpness(to: 1, duration: 0.22)
                }

                if self.hasStartedOpenAnimation {
                    if self.activeAnimator?.isRunning == true {
                        self.needsPostOpenFrameSync = true
                    } else if !self.isDraggingToDismiss, self.scrollView.zoomScale <= 1.01 {
                        self.animateAspectFitAdjustment(to: self.fittedFullRect(for: prepared.size))
                    }
                }
            }
        }
    }

    private nonisolated static func downsampledDisplayImage(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Native CoreAnimation 120Hz X-Style Video Hero Controller

private struct XVideoHeroRepresentable: UIViewControllerRepresentable {
    let itemID: UUID
    let fileURL: URL
    let placeholderImage: UIImage?
    let sizeText: String?
    let fallbackSourceFrame: CGRect?
    let reduceMotion: Bool
    let dismissSignal: Int
    let onChromeStateChanged: (Bool, Bool) -> Void
    let onFinishedDismiss: () -> Void

    func makeUIViewController(context: Context) -> XVideoHeroViewController {
        XVideoHeroViewController(
            itemID: itemID,
            fileURL: fileURL,
            placeholderImage: placeholderImage,
            sizeText: sizeText,
            fallbackSourceFrame: fallbackSourceFrame,
            reduceMotion: reduceMotion,
            onChromeStateChanged: onChromeStateChanged,
            onFinishedDismiss: onFinishedDismiss
        )
    }

    func updateUIViewController(_ vc: XVideoHeroViewController, context: Context) {
        vc.onChromeStateChanged = onChromeStateChanged
        vc.onFinishedDismiss = onFinishedDismiss
        vc.handleDismissSignal(dismissSignal)
    }

    static func dismantleUIViewController(_ uiViewController: XVideoHeroViewController, coordinator: ()) {
        uiViewController.tearDownPlayer()
    }
}

@MainActor
private final class XVideoHeroViewController: UIViewController, UIGestureRecognizerDelegate {
    private static let scrimHeight: CGFloat = 34
    private static let badgeInset: CGFloat = 7
    private static let hiddenBadgeTransform = CGAffineTransform(translationX: 0, y: 7).scaledBy(x: 0.88, y: 0.88)
    private static let hiddenControlsTransform = CGAffineTransform(translationX: 0, y: 18).scaledBy(x: 0.95, y: 0.95)

    private let itemID: UUID
    private let fileURL: URL
    private let placeholderImage: UIImage?
    private let sizeText: String?
    private let fallbackSourceFrame: CGRect?
    private let reduceMotion: Bool
    var onChromeStateChanged: (Bool, Bool) -> Void
    var onFinishedDismiss: () -> Void

    private let backdropView = UIView()
    private let clipContainer = UIView()
    private let thumbnailImageView = UIImageView()
    private let playerLayerView = PlayerLayerHostView()

    // List-thumbnail chrome matching MediaWidgetThumbnail on Frame 0
    private let listPlayBadgeView = UIView()
    private let bottomScrimView = BottomScrimGradientView()
    private let sizeBadgeAnchor = UIView()
    private var sizeBadgeHost: UIHostingController<MediaSizeBadge>?
    private var sizeBadgePill: UIView = UIView()
    private var badgeSize: CGSize = .zero

    // Subtle spinner only shown if hardware decode takes noticeable time
    private let loadingPill = UIView()
    private let loadingSpinner = UIActivityIndicatorView(style: .medium)

    // Floating translucent playback transport dock
    private let controlsBarContainer = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterialDark))
    private let playPauseButton = TactileControlButton(frame: .zero)
    private let elapsedLabel = UILabel()
    private let scrubberSlider = UISlider()
    private let durationLabel = UILabel()
    private let muteButton = TactileControlButton(frame: .zero)

    private var player: AVPlayer?
    private var videoDisplaySize: CGSize?
    private var videoDurationSeconds: Double = 0
    private var isVideoReadyForDisplay = false
    private var isPlaying = false
    private var hasUserControlledPlayback = false
    private var isMuted = false
    private var isScrubbing = false
    private var wasPlayingBeforeScrub = false
    private var isSeekInFlight = false
    private var pendingSeekSeconds: Double?

    private var hasPreparedStartState = false
    private var hasStartedOpenAnimation = false
    private var needsPostOpenFrameSync = false
    private var lastLaidOutBoundsSize: CGSize = .zero
    private var isDismissing = false
    private var isDraggingToDismiss = false
    private var isChromeVisible = true
    private var lastDismissSignal = 0

    private var dragStartCornerRadius: CGFloat = 0
    private var dragStartBorderWidth: CGFloat = 0
    private var dragStartBackdropAlpha: CGFloat = 1

    private var activeAnimator: UIViewPropertyAnimator?
    private var badgeAnimator: UIViewPropertyAnimator?
    private var videoFadeAnimator: UIViewPropertyAnimator?
    private var controlsAnimator: UIViewPropertyAnimator?

    private var timeObserverToken: Any?
    private var readyForDisplayObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var didPlayToEndObserver: NSObjectProtocol?
    private var metadataTask: Task<Void, Never>?
    private var delayedSpinnerTask: Task<Void, Never>?

    init(
        itemID: UUID,
        fileURL: URL,
        placeholderImage: UIImage?,
        sizeText: String?,
        fallbackSourceFrame: CGRect?,
        reduceMotion: Bool,
        onChromeStateChanged: @escaping (Bool, Bool) -> Void,
        onFinishedDismiss: @escaping () -> Void
    ) {
        self.itemID = itemID
        self.fileURL = fileURL
        self.placeholderImage = placeholderImage
        self.sizeText = sizeText
        self.fallbackSourceFrame = fallbackSourceFrame
        self.reduceMotion = reduceMotion
        self.onChromeStateChanged = onChromeStateChanged
        self.onFinishedDismiss = onFinishedDismiss
        self.videoDisplaySize = placeholderImage?.size
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        metadataTask?.cancel()
        delayedSpinnerTask?.cancel()
    }

    private var resolvedThumbnailBorderColor: CGColor {
        UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(0.08).cgColor
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdropView.backgroundColor = .black
        backdropView.alpha = 0
        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropView)

        clipContainer.clipsToBounds = true
        clipContainer.layer.cornerCurve = .continuous
        clipContainer.layer.borderColor = resolvedThumbnailBorderColor
        clipContainer.backgroundColor = placeholderImage == nil ? .black : .clear
        view.addSubview(clipContainer)

        thumbnailImageView.contentMode = .scaleAspectFill
        thumbnailImageView.clipsToBounds = true
        thumbnailImageView.image = placeholderImage
        clipContainer.addSubview(thumbnailImageView)

        playerLayerView.alpha = 0
        clipContainer.addSubview(playerLayerView)

        setupLoadingSpinner()
        setupListPlayBadge()
        setupThumbnailSizeOverlay()
        setupControlsBar()

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.delegate = self
        view.addGestureRecognizer(pan)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        view.addGestureRecognizer(doubleTap)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        singleTap.delegate = self
        view.addGestureRecognizer(singleTap)

        configurePlayerAndLoadMetadata()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        player?.pause()
    }

    private func setupLoadingSpinner() {
        loadingPill.backgroundColor = UIColor.black.withAlphaComponent(0.54)
        loadingPill.layer.cornerRadius = 22
        loadingPill.isUserInteractionEnabled = false
        loadingPill.alpha = 0
        clipContainer.addSubview(loadingPill)

        loadingSpinner.color = .white
        loadingSpinner.hidesWhenStopped = false
        loadingPill.addSubview(loadingSpinner)
    }

    private func setupListPlayBadge() {
        listPlayBadgeView.backgroundColor = UIColor.black.withAlphaComponent(0.58)
        listPlayBadgeView.layer.cornerRadius = 18
        listPlayBadgeView.isUserInteractionEnabled = false
        let iconConfig = UIImage.SymbolConfiguration(pointSize: 15, weight: .bold)
        let iconView = UIImageView(image: UIImage(systemName: "play.fill", withConfiguration: iconConfig))
        iconView.tintColor = .white
        iconView.contentMode = .center
        iconView.frame = CGRect(x: 1, y: 0, width: 36, height: 36)
        listPlayBadgeView.addSubview(iconView)
        clipContainer.addSubview(listPlayBadgeView)
    }

    private func setupThumbnailSizeOverlay() {
        guard let sizeText, !sizeText.isEmpty else {
            bottomScrimView.isHidden = true
            sizeBadgeAnchor.isHidden = true
            return
        }

        clipContainer.addSubview(bottomScrimView)

        sizeBadgeAnchor.backgroundColor = .clear
        sizeBadgeAnchor.isUserInteractionEnabled = false
        clipContainer.addSubview(sizeBadgeAnchor)

        let host = UIHostingController(rootView: MediaSizeBadge(sizeText: sizeText))
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false

        addChild(host)
        sizeBadgeAnchor.addSubview(host.view)
        host.didMove(toParent: self)

        sizeBadgeHost = host
        sizeBadgePill = host.view
        updateHostedBadgeSize()
    }

    private func updateHostedBadgeSize() {
        guard let host = sizeBadgeHost else { return }
        let exactSize = host.sizeThatFits(in: CGSize(width: 240, height: 60))
        guard exactSize.width > 0, exactSize.height > 0 else { return }
        badgeSize = exactSize
        let savedTransform = sizeBadgePill.transform
        sizeBadgePill.transform = .identity
        sizeBadgePill.frame = CGRect(origin: .zero, size: exactSize)
        sizeBadgePill.transform = savedTransform
    }

    private func setupControlsBar() {
        controlsBarContainer.translatesAutoresizingMaskIntoConstraints = false
        controlsBarContainer.clipsToBounds = true
        controlsBarContainer.layer.cornerRadius = 24
        controlsBarContainer.layer.cornerCurve = .continuous
        controlsBarContainer.layer.borderWidth = 0.75
        controlsBarContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.16).cgColor
        controlsBarContainer.alpha = 0
        controlsBarContainer.transform = reduceMotion ? .identity : Self.hiddenControlsTransform
        controlsBarContainer.isUserInteractionEnabled = false
        view.addSubview(controlsBarContainer)

        playPauseButton.setSymbol("pause.fill", animated: false, reduceMotion: reduceMotion)
        playPauseButton.addTarget(self, action: #selector(togglePlayPause), for: .touchUpInside)
        playPauseButton.accessibilityLabel = "暂停"
        playPauseButton.translatesAutoresizingMaskIntoConstraints = false

        muteButton.setSymbol("speaker.wave.2.fill", animated: false, reduceMotion: reduceMotion)
        muteButton.addTarget(self, action: #selector(toggleMute), for: .touchUpInside)
        muteButton.accessibilityLabel = "静音"
        muteButton.translatesAutoresizingMaskIntoConstraints = false

        elapsedLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        elapsedLabel.textColor = UIColor.white.withAlphaComponent(0.88)
        elapsedLabel.text = "0:00"
        elapsedLabel.setContentHuggingPriority(.required, for: .horizontal)
        elapsedLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        durationLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        durationLabel.textColor = UIColor.white.withAlphaComponent(0.68)
        durationLabel.text = "0:00"
        durationLabel.setContentHuggingPriority(.required, for: .horizontal)
        durationLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        scrubberSlider.accessibilityLabel = "播放进度"
        scrubberSlider.minimumValue = 0
        scrubberSlider.maximumValue = 1
        scrubberSlider.value = 0
        scrubberSlider.isContinuous = true
        scrubberSlider.minimumTrackTintColor = .white
        scrubberSlider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        scrubberSlider.setThumbImage(Self.makeScrubberThumb(diameter: 12), for: .normal)
        scrubberSlider.setThumbImage(Self.makeScrubberThumb(diameter: 16), for: .highlighted)
        scrubberSlider.addTarget(self, action: #selector(scrubberTouchDown), for: .touchDown)
        scrubberSlider.addTarget(self, action: #selector(scrubberValueChanged), for: .valueChanged)
        scrubberSlider.addTarget(
            self,
            action: #selector(scrubberTouchUp),
            for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )

        let stack = UIStackView(arrangedSubviews: [
            playPauseButton,
            elapsedLabel,
            scrubberSlider,
            durationLabel,
            muteButton,
        ])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        controlsBarContainer.contentView.addSubview(stack)

        let maxWidthConstraint = controlsBarContainer.widthAnchor.constraint(lessThanOrEqualToConstant: 520)
        let preferredWidthConstraint = controlsBarContainer.widthAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.widthAnchor,
            constant: -32
        )
        preferredWidthConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            controlsBarContainer.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            controlsBarContainer.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            controlsBarContainer.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            controlsBarContainer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -14),
            controlsBarContainer.heightAnchor.constraint(equalToConstant: 52),
            maxWidthConstraint,
            preferredWidthConstraint,

            playPauseButton.widthAnchor.constraint(equalToConstant: 40),
            playPauseButton.heightAnchor.constraint(equalToConstant: 40),
            muteButton.widthAnchor.constraint(equalToConstant: 40),
            muteButton.heightAnchor.constraint(equalToConstant: 40),

            stack.leadingAnchor.constraint(equalTo: controlsBarContainer.contentView.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: controlsBarContainer.contentView.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: controlsBarContainer.contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: controlsBarContainer.contentView.bottomAnchor),
        ])
    }

    private static func makeScrubberThumb(diameter: CGFloat) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: diameter, height: diameter))
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        }
    }

    private func layoutClipContainerChildren() {
        let bounds = clipContainer.bounds
        thumbnailImageView.frame = bounds
        playerLayerView.frame = bounds

        loadingPill.bounds = CGRect(x: 0, y: 0, width: 44, height: 44)
        loadingPill.center = CGPoint(x: bounds.midX, y: bounds.midY)
        loadingSpinner.center = CGPoint(x: 22, y: 22)

        listPlayBadgeView.bounds = CGRect(x: 0, y: 0, width: 36, height: 36)
        listPlayBadgeView.center = CGPoint(x: bounds.midX, y: bounds.midY)

        if !bottomScrimView.isHidden {
            bottomScrimView.frame = CGRect(
                x: 0,
                y: bounds.height - Self.scrimHeight,
                width: bounds.width,
                height: Self.scrimHeight
            )
            sizeBadgeAnchor.frame = CGRect(
                x: Self.badgeInset,
                y: bounds.height - Self.badgeInset - badgeSize.height,
                width: badgeSize.width,
                height: badgeSize.height
            )
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        if !hasPreparedStartState {
            prepareStartStateAndScheduleOpenIfReady()
            return
        }

        guard view.bounds.size != lastLaidOutBoundsSize else { return }
        lastLaidOutBoundsSize = view.bounds.size

        if hasStartedOpenAnimation,
           activeAnimator?.isRunning != true,
           !isDismissing,
           !isDraggingToDismiss {
            clipContainer.frame = fittedFullRect(for: videoDisplaySize)
            layoutClipContainerChildren()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        prepareStartStateAndScheduleOpenIfReady()
    }

    func handleDismissSignal(_ signal: Int) {
        guard signal != lastDismissSignal else { return }
        lastDismissSignal = signal
        performReturnToOriginDismiss(initialVelocity: .zero)
    }

    // MARK: - Player Setup & Async Video Metadata

    private func configurePlayerAndLoadMetadata() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        let asset = AVURLAsset(url: fileURL)
        let playerItem = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: playerItem)
        player.actionAtItemEnd = .pause
        self.player = player
        playerLayerView.playerLayer.player = player

        readyForDisplayObservation = playerLayerView.playerLayer.observe(
            \.isReadyForDisplay,
            options: [.initial, .new]
        ) { [weak self] _, change in
            let ready = change.newValue ?? false
            Task { @MainActor [weak self] in
                guard let self, ready, !self.isVideoReadyForDisplay else { return }
                self.handleVideoReadyForDisplay()
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] _, change in
            let playing = (change.newValue ?? .paused) != .paused
            Task { @MainActor [weak self] in
                self?.updatePlayPauseAppearance(playing: playing)
            }
        }

        didPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updatePlayPauseAppearance(playing: false)
                if self.videoDurationSeconds > 0 {
                    self.scrubberSlider.value = Float(self.videoDurationSeconds)
                    self.elapsedLabel.text = Self.formatTime(self.videoDurationSeconds)
                }
            }
        }

        let interval = CMTime(seconds: 1.0 / 30.0, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing, !self.isDismissing else { return }
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                let clamped = max(0, min(seconds, max(self.videoDurationSeconds, seconds)))
                if self.videoDurationSeconds > 0 {
                    self.scrubberSlider.value = Float(clamped)
                }
                self.elapsedLabel.text = Self.formatTime(clamped)
            }
        }

        delayedSpinnerTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !self.isVideoReadyForDisplay, !self.isDismissing else { return }
                self.loadingSpinner.startAnimating()
                UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) {
                    self.loadingPill.alpha = 1
                }.startAnimation()
            }
        }

        metadataTask = Task { [weak self] in
            do {
                let duration = try await asset.load(.duration)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                var orientedSize: CGSize?
                if let track = tracks.first {
                    let natural = try await track.load(.naturalSize)
                    let transform = try await track.load(.preferredTransform)
                    let transformed = natural.applying(transform)
                    let w = abs(transformed.width)
                    let h = abs(transformed.height)
                    if w > 0, h > 0 {
                        orientedSize = CGSize(width: w, height: h)
                    }
                }
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, !self.isDismissing else { return }
                    let secs = duration.seconds
                    if secs.isFinite && secs > 0 {
                        self.videoDurationSeconds = secs
                        self.scrubberSlider.maximumValue = Float(secs)
                        self.durationLabel.text = Self.formatTime(secs)
                    }
                    if let orientedSize {
                        self.videoDisplaySize = orientedSize
                        if self.hasStartedOpenAnimation {
                            if self.activeAnimator?.isRunning == true {
                                self.needsPostOpenFrameSync = true
                            } else if !self.isDraggingToDismiss {
                                self.animateAspectFitAdjustment(to: self.fittedFullRect(for: orientedSize))
                            }
                        }
                    }
                }
            } catch {
                // Fallback gracefully to placeholder thumbnail aspect ratio
            }
        }
    }

    private func handleVideoReadyForDisplay() {
        isVideoReadyForDisplay = true
        delayedSpinnerTask?.cancel()
        loadingSpinner.stopAnimating()

        if loadingPill.alpha > 0 {
            UIViewPropertyAnimator(duration: 0.16, curve: .easeOut) {
                self.loadingPill.alpha = 0
            }.startAnimation()
        }

        guard !isDismissing else { return }
        if hasStartedOpenAnimation {
            animateVideoLayerAlpha(to: 1, duration: 0.20)
        }
    }

    func tearDownPlayer() {
        metadataTask?.cancel()
        metadataTask = nil
        delayedSpinnerTask?.cancel()
        delayedSpinnerTask = nil

        if let token = timeObserverToken {
            player?.removeTimeObserver(token)
            timeObserverToken = nil
        }
        readyForDisplayObservation?.invalidate()
        readyForDisplayObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let observer = didPlayToEndObserver {
            NotificationCenter.default.removeObserver(observer)
            didPlayToEndObserver = nil
        }
        playerLayerView.playerLayer.player = nil
        if let player {
            player.pause()
            self.player = nil
            // Lets music or podcasts interrupted by this video resume.
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Open Animation (Exact Bento Thumbnail -> Full Screen Live Video at 120Hz)

    private func prepareStartStateAndScheduleOpenIfReady() {
        guard !hasPreparedStartState,
              view.bounds.width > 0,
              view.bounds.height > 0,
              view.window != nil else {
            return
        }
        hasPreparedStartState = true
        lastLaidOutBoundsSize = view.bounds.size
        updateHostedBadgeSize()

        if let originRect = localOriginRect(), !reduceMotion {
            clipContainer.frame = originRect
            layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = 12
            clipContainer.layer.borderWidth = 0.5
            clipContainer.layer.borderColor = resolvedThumbnailBorderColor
            clipContainer.alpha = 1
            backdropView.alpha = 0
            listPlayBadgeView.alpha = 1
            listPlayBadgeView.transform = .identity
            bottomScrimView.alpha = 1
            sizeBadgePill.alpha = 1
            sizeBadgePill.transform = .identity
            playerLayerView.alpha = 0
        } else {
            clipContainer.frame = fittedFullRect(for: videoDisplaySize)
            layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = 0
            clipContainer.layer.borderWidth = 0
            clipContainer.alpha = 0
            clipContainer.transform = reduceMotion ? .identity : CGAffineTransform(scaleX: 0.94, y: 0.94)
            backdropView.alpha = 0
            listPlayBadgeView.alpha = 0
            bottomScrimView.alpha = 0
            sizeBadgePill.alpha = 0
            sizeBadgePill.transform = Self.hiddenBadgeTransform
            playerLayerView.alpha = isVideoReadyForDisplay ? 1 : 0
        }

        DispatchQueue.main.async { [weak self] in
            self?.runOpenAnimation()
        }
    }

    private func runOpenAnimation() {
        guard !isDismissing, !hasStartedOpenAnimation else { return }
        hasStartedOpenAnimation = true

        let fullRect = fittedFullRect(for: videoDisplaySize)
        if localOriginRect() != nil, !reduceMotion {
            let timing = UISpringTimingParameters(dampingRatio: 0.86, initialVelocity: .zero)
            let animator = UIViewPropertyAnimator(duration: 0.36, timingParameters: timing)
            animator.addAnimations {
                self.clipContainer.frame = fullRect
                self.layoutClipContainerChildren()
                self.clipContainer.layer.cornerRadius = 0
                self.clipContainer.layer.borderWidth = 0
                self.backdropView.alpha = 1
            }
            animator.addCompletion { [weak self] position in
                guard let self, position == .end else { return }
                self.syncFittedFrameIfNeededAfterOpen()
            }
            activeAnimator = animator
            animator.startAnimation()

            let bAnim = UIViewPropertyAnimator(duration: 0.16, curve: .easeOut) {
                self.listPlayBadgeView.alpha = 0
                self.listPlayBadgeView.transform = CGAffineTransform(scaleX: 0.65, y: 0.65)
                self.bottomScrimView.alpha = 0
                self.sizeBadgePill.alpha = 0
                self.sizeBadgePill.transform = Self.hiddenBadgeTransform
            }
            badgeAnimator = bAnim
            bAnim.startAnimation()
        } else {
            let animator: UIViewPropertyAnimator
            if reduceMotion {
                animator = UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) {
                    self.clipContainer.alpha = 1
                    self.backdropView.alpha = 1
                }
            } else {
                let timing = UISpringTimingParameters(dampingRatio: 0.88, initialVelocity: .zero)
                animator = UIViewPropertyAnimator(duration: 0.32, timingParameters: timing)
                animator.addAnimations {
                    self.clipContainer.alpha = 1
                    self.clipContainer.transform = .identity
                    self.backdropView.alpha = 1
                }
            }
            animator.addCompletion { [weak self] position in
                guard let self, position == .end else { return }
                self.syncFittedFrameIfNeededAfterOpen()
            }
            activeAnimator = animator
            animator.startAnimation()
        }

        if isVideoReadyForDisplay {
            animateVideoLayerAlpha(to: 1, duration: 0.20)
        }
        if !hasUserControlledPlayback {
            player?.play()
        }

        setControlsChromeVisible(true, immersiveTap: false)
    }

    private func syncFittedFrameIfNeededAfterOpen() {
        guard needsPostOpenFrameSync else { return }
        needsPostOpenFrameSync = false
        guard !isDismissing, !isDraggingToDismiss, let size = videoDisplaySize else { return }
        animateAspectFitAdjustment(to: fittedFullRect(for: size))
    }

    private func animateAspectFitAdjustment(to targetRect: CGRect) {
        guard !clipContainer.frame.isNearlyEqual(to: targetRect, tolerance: 0.5) else { return }
        if reduceMotion {
            clipContainer.frame = targetRect
            layoutClipContainerChildren()
            return
        }
        let timing = UISpringTimingParameters(dampingRatio: 0.90, initialVelocity: .zero)
        let animator = UIViewPropertyAnimator(duration: 0.24, timingParameters: timing)
        animator.addAnimations {
            self.clipContainer.frame = targetRect
            self.layoutClipContainerChildren()
        }
        activeAnimator = animator
        animator.startAnimation()
    }

    private func animateVideoLayerAlpha(to alpha: CGFloat, duration: TimeInterval) {
        if videoFadeAnimator?.isRunning == true, let pres = playerLayerView.layer.presentation() {
            let presAlpha = pres.opacity
            videoFadeAnimator?.stopAnimation(true)
            playerLayerView.alpha = CGFloat(presAlpha)
        } else {
            videoFadeAnimator?.stopAnimation(true)
        }
        let anim = UIViewPropertyAnimator(duration: duration, curve: .easeOut) {
            self.playerLayerView.alpha = alpha
        }
        videoFadeAnimator = anim
        anim.startAnimation()
    }

    private func setControlsChromeVisible(_ visible: Bool, immersiveTap: Bool) {
        onChromeStateChanged(visible, immersiveTap)

        if controlsAnimator?.isRunning == true, let pres = controlsBarContainer.layer.presentation() {
            let presAlpha = pres.opacity
            let presTransform = pres.affineTransform()
            controlsAnimator?.stopAnimation(true)
            controlsBarContainer.alpha = CGFloat(presAlpha)
            controlsBarContainer.transform = presTransform
        } else {
            controlsAnimator?.stopAnimation(true)
        }
        controlsBarContainer.isUserInteractionEnabled = visible
        let duration: TimeInterval = visible ? (reduceMotion ? 0.16 : 0.28) : (reduceMotion ? 0.14 : 0.18)
        let anim: UIViewPropertyAnimator
        if reduceMotion || !visible {
            anim = UIViewPropertyAnimator(duration: duration, curve: .easeOut) {
                self.controlsBarContainer.alpha = visible ? 1 : 0
                self.controlsBarContainer.transform = (visible || self.reduceMotion)
                    ? .identity
                    : Self.hiddenControlsTransform
            }
        } else {
            let timing = UISpringTimingParameters(dampingRatio: 0.86, initialVelocity: .zero)
            anim = UIViewPropertyAnimator(duration: duration, timingParameters: timing)
            anim.addAnimations {
                self.controlsBarContainer.alpha = 1
                self.controlsBarContainer.transform = .identity
            }
        }
        controlsAnimator = anim
        anim.startAnimation()
    }

    // MARK: - Mid-Flight Capture & Return-to-Origin Dismiss

    private func captureInFlightPresentationIfNeeded() {
        if activeAnimator?.isRunning == true, let pres = clipContainer.layer.presentation() {
            let presFrame = pres.frame
            let presCorner = pres.cornerRadius
            let presBorder = pres.borderWidth
            let presAlpha = pres.opacity
            let presBackdrop = backdropView.layer.presentation()?.opacity ?? Float(backdropView.alpha)
            activeAnimator?.stopAnimation(true)
            clipContainer.transform = .identity
            clipContainer.frame = presFrame
            layoutClipContainerChildren()
            clipContainer.layer.cornerRadius = presCorner
            clipContainer.layer.borderWidth = presBorder
            clipContainer.alpha = CGFloat(presAlpha)
            backdropView.alpha = CGFloat(presBackdrop)
        } else {
            activeAnimator?.stopAnimation(true)
        }

        if badgeAnimator?.isRunning == true {
            let presPlayAlpha = listPlayBadgeView.layer.presentation()?.opacity ?? Float(listPlayBadgeView.alpha)
            let presScrim = bottomScrimView.layer.presentation()?.opacity ?? Float(bottomScrimView.alpha)
            let presPillAlpha = sizeBadgePill.layer.presentation()?.opacity ?? Float(sizeBadgePill.alpha)
            let presPillTransform = sizeBadgePill.layer.presentation()?.affineTransform() ?? sizeBadgePill.transform
            badgeAnimator?.stopAnimation(true)
            listPlayBadgeView.alpha = CGFloat(presPlayAlpha)
            bottomScrimView.alpha = CGFloat(presScrim)
            sizeBadgePill.alpha = CGFloat(presPillAlpha)
            sizeBadgePill.transform = presPillTransform
        } else {
            badgeAnimator?.stopAnimation(true)
        }

        if videoFadeAnimator?.isRunning == true {
            let presVideoAlpha = playerLayerView.layer.presentation()?.opacity ?? Float(playerLayerView.alpha)
            videoFadeAnimator?.stopAnimation(true)
            playerLayerView.alpha = CGFloat(presVideoAlpha)
        } else {
            videoFadeAnimator?.stopAnimation(true)
        }
    }

    private func normalizeContainerTransformToFrame() {
        guard clipContainer.transform != .identity else { return }
        let currentScale = max(0.1, hypot(clipContainer.transform.a, clipContainer.transform.b))
        let visualFrame = clipContainer.frame
        clipContainer.transform = .identity
        clipContainer.frame = visualFrame
        layoutClipContainerChildren()
        clipContainer.layer.cornerRadius *= currentScale
    }

    private func performReturnToOriginDismiss(initialVelocity: CGPoint) {
        guard !isDismissing else { return }
        isDismissing = true
        isDraggingToDismiss = false
        player?.pause()
        delayedSpinnerTask?.cancel()
        captureInFlightPresentationIfNeeded()
        setControlsChromeVisible(false, immersiveTap: false)
        normalizeContainerTransformToFrame()

        if let originRect = localOriginRect(), !reduceMotion {
            clipContainer.layer.borderColor = resolvedThumbnailBorderColor
            let springVelocity = normalizedSpringVelocity(
                gestureVelocity: initialVelocity,
                from: clipContainer.center,
                to: CGPoint(x: originRect.midX, y: originRect.midY)
            )
            let timing = UISpringTimingParameters(
                dampingRatio: 0.90,
                initialVelocity: springVelocity
            )
            let animator = UIViewPropertyAnimator(duration: 0.30, timingParameters: timing)
            animator.addAnimations {
                self.clipContainer.frame = originRect
                self.layoutClipContainerChildren()
                self.clipContainer.layer.cornerRadius = 12
                self.clipContainer.layer.borderWidth = 0.5
                self.backdropView.alpha = 0
                self.loadingPill.alpha = 0
                self.listPlayBadgeView.alpha = 0
                self.bottomScrimView.alpha = 0
                self.sizeBadgePill.alpha = 0
                if self.placeholderImage != nil {
                    self.playerLayerView.alpha = 0
                }
            }
            animator.addCompletion { [weak self] _ in
                self?.tearDownPlayer()
                self?.onFinishedDismiss()
            }
            activeAnimator = animator
            animator.startAnimation()
        } else {
            let animator = UIViewPropertyAnimator(duration: 0.20, curve: .easeOut) {
                self.clipContainer.alpha = 0
                if !self.reduceMotion {
                    self.clipContainer.transform = CGAffineTransform(scaleX: 0.94, y: 0.94)
                }
                self.backdropView.alpha = 0
            }
            animator.addCompletion { [weak self] _ in
                self?.tearDownPlayer()
                self?.onFinishedDismiss()
            }
            activeAnimator = animator
            animator.startAnimation()
        }
    }

    // MARK: - 1:1 Vertical Drag Gesture

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !isDismissing else { return }

        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)

        switch gesture.state {
        case .began:
            captureInFlightPresentationIfNeeded()
            dragStartCornerRadius = clipContainer.layer.cornerRadius
            dragStartBorderWidth = clipContainer.layer.borderWidth
            dragStartBackdropAlpha = backdropView.alpha
            isDraggingToDismiss = true
            setControlsChromeVisible(false, immersiveTap: false)

        case .changed:
            let distance = abs(translation.y)
            let progress = min(1.0, distance / 320.0)
            let cornerProgress = min(1.0, distance / 180.0)
            let borderProgress = min(1.0, distance / 140.0)
            let scale: CGFloat = reduceMotion ? 1.0 : max(0.84, 1.0 - progress * 0.16)
            clipContainer.transform = CGAffineTransform(
                translationX: translation.x * 0.45,
                y: translation.y
            ).scaledBy(x: scale, y: scale)
            clipContainer.layer.cornerRadius = dragStartCornerRadius + (20 - dragStartCornerRadius) * cornerProgress
            clipContainer.layer.borderWidth = dragStartBorderWidth + (0.65 - dragStartBorderWidth) * borderProgress
            clipContainer.layer.borderColor = UIColor.white.withAlphaComponent(0.14 * borderProgress).cgColor
            backdropView.alpha = max(0, dragStartBackdropAlpha * (1.0 - progress * 1.15))

        case .ended, .cancelled:
            let visualVelocity = CGPoint(x: velocity.x * 0.45, y: velocity.y)
            if shouldDismissFromPan(translation: translation, velocity: velocity) {
                performReturnToOriginDismiss(initialVelocity: visualVelocity)
            } else {
                isDraggingToDismiss = false
                needsPostOpenFrameSync = false
                normalizeContainerTransformToFrame()
                let fullRect = fittedFullRect(for: videoDisplaySize)
                let springVelocity = normalizedSpringVelocity(
                    gestureVelocity: visualVelocity,
                    from: clipContainer.center,
                    to: CGPoint(x: fullRect.midX, y: fullRect.midY)
                )
                let timing = UISpringTimingParameters(dampingRatio: 0.84, initialVelocity: springVelocity)
                let animator = reduceMotion
                    ? UIViewPropertyAnimator(duration: 0.20, curve: .easeOut)
                    : UIViewPropertyAnimator(duration: 0.32, timingParameters: timing)
                animator.addAnimations {
                    self.clipContainer.frame = fullRect
                    self.layoutClipContainerChildren()
                    self.clipContainer.alpha = 1
                    self.clipContainer.layer.cornerRadius = 0
                    self.clipContainer.layer.borderWidth = 0
                    self.backdropView.alpha = 1
                    self.listPlayBadgeView.alpha = 0
                    self.bottomScrimView.alpha = 0
                    self.sizeBadgePill.alpha = 0
                    self.sizeBadgePill.transform = Self.hiddenBadgeTransform
                    if self.isVideoReadyForDisplay {
                        self.playerLayerView.alpha = 1
                    }
                }
                animator.addCompletion { [weak self] position in
                    guard let self, position == .end, !self.isDismissing, !self.isDraggingToDismiss else { return }
                    self.setControlsChromeVisible(self.isChromeVisible, immersiveTap: false)
                }
                activeAnimator = animator
                animator.startAnimation()
            }

        default:
            break
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if controlsBarContainer.alpha > 0.01 {
            let point = touch.location(in: controlsBarContainer)
            if controlsBarContainer.bounds.insetBy(dx: -8, dy: -8).contains(point) {
                return false
            }
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard !isDismissing, !isScrubbing else { return false }
        let v = pan.velocity(in: view)
        return abs(v.y) > abs(v.x) * 0.7
    }

    // MARK: - Playback Controls & Tap Gestures

    @objc private func handleSingleTap() {
        guard !isDismissing, !isDraggingToDismiss else { return }
        isChromeVisible.toggle()
        setControlsChromeVisible(isChromeVisible, immersiveTap: true)
    }

    @objc private func handleDoubleTap() {
        guard !isDismissing, !isDraggingToDismiss else { return }
        togglePlayPause()
    }

    @objc private func togglePlayPause() {
        guard let player else { return }
        hasUserControlledPlayback = true
        if isPlaying {
            player.pause()
        } else {
            if videoDurationSeconds > 0,
               player.currentTime().seconds >= max(0, videoDurationSeconds - 0.12) {
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            player.play()
        }
    }

    @objc private func toggleMute() {
        guard let player else { return }
        isMuted.toggle()
        player.isMuted = isMuted
        muteButton.setSymbol(
            isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            animated: true,
            reduceMotion: reduceMotion
        )
        muteButton.accessibilityLabel = isMuted ? "取消静音" : "静音"
    }

    private func updatePlayPauseAppearance(playing: Bool) {
        guard isPlaying != playing else { return }
        isPlaying = playing
        playPauseButton.setSymbol(
            playing ? "pause.fill" : "play.fill",
            animated: true,
            reduceMotion: reduceMotion
        )
        playPauseButton.accessibilityLabel = playing ? "暂停" : "播放"
    }

    @objc private func scrubberTouchDown() {
        hasUserControlledPlayback = true
        isScrubbing = true
        wasPlayingBeforeScrub = isPlaying
        player?.pause()
    }

    @objc private func scrubberValueChanged() {
        let targetSeconds = Double(scrubberSlider.value)
        elapsedLabel.text = Self.formatTime(targetSeconds)
        scheduleSmoothSeek(to: targetSeconds, exact: false)
    }

    @objc private func scrubberTouchUp() {
        let targetSeconds = Double(scrubberSlider.value)
        elapsedLabel.text = Self.formatTime(targetSeconds)
        isScrubbing = false
        let resumePlayback = wasPlayingBeforeScrub
        scheduleSmoothSeek(to: targetSeconds, exact: true) { [weak self] in
            guard let self, resumePlayback, !self.isDismissing else { return }
            self.player?.play()
        }
    }

    private func scheduleSmoothSeek(
        to seconds: Double,
        exact: Bool,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard let player else {
            completion?()
            return
        }
        if isSeekInFlight && !exact {
            pendingSeekSeconds = seconds
            return
        }
        isSeekInFlight = true
        pendingSeekSeconds = nil
        let targetTime = CMTime(seconds: seconds, preferredTimescale: 600)
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 0.04, preferredTimescale: 600)
        player.seek(to: targetTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isSeekInFlight = false
                if let queued = self.pendingSeekSeconds, self.isScrubbing {
                    self.scheduleSmoothSeek(to: queued, exact: false)
                } else {
                    completion?()
                }
            }
        }
    }

    // MARK: - Geometry & Formatting

    private func localOriginRect() -> CGRect? {
        let globalRect = ThumbnailFrameRegistry.shared.frame(for: itemID) ?? fallbackSourceFrame
        guard let globalRect,
              globalRect.width > 1,
              globalRect.height > 1 else {
            return nil
        }
        if let window = view.window {
            return view.convert(globalRect, from: window)
        }
        return globalRect
    }

    private func fittedFullRect(for mediaSize: CGSize?) -> CGRect {
        let bounds = view.bounds
        guard let mediaSize,
              mediaSize.width > 0,
              mediaSize.height > 0,
              bounds.width > 0,
              bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / mediaSize.width, bounds.height / mediaSize.height)
        let w = mediaSize.width * scale
        let h = mediaSize.height * scale
        return CGRect(
            x: (bounds.width - w) / 2,
            y: (bounds.height - h) / 2,
            width: w,
            height: h
        )
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
