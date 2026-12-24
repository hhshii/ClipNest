import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// Liquid Glass-consistent pairing sheet for displaying or scanning a ClipNest E2EE pairing QR code.
/// Self-contained by design: accepts a pre-encoded `pairingURI` and `roomFingerprint` and returns
/// scanned payloads through `onScanned`.
struct QRPairingSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case show = "展示配对码"
        case scan = "扫码配对"

        var id: String { rawValue }
    }

    let pairingURI: String
    let roomFingerprint: String
    /// Returns `false` when the payload could not be imported, so scanning continues.
    let onScanned: (String) -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var selectedMode: Mode
    @State private var cameraPermission: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var isTorchOn = false
    @State private var hasTorch = false
    @State private var isCameraUnavailable = false
    @State private var hasScannedPayload = false
    @State private var showsUnrecognizedHint = false
    @State private var scanSuccessTrigger = 0
    @State private var selectionTrigger = 0
    @State private var renderedQRImage: UIImage?

    init(
        pairingURI: String,
        roomFingerprint: String,
        initialMode: Mode = .show,
        onScanned: @escaping (String) -> Bool
    ) {
        self.pairingURI = pairingURI
        self.roomFingerprint = roomFingerprint
        self._selectedMode = State(initialValue: initialMode)
        self.onScanned = onScanned
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                modePicker
                    .padding(.horizontal, 20)
                    .padding(.top, 8)

                Group {
                    switch selectedMode {
                    case .show:
                        showQRContent
                            .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                    case .scan:
                        scanQRContent
                            .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(ClipMotion.adaptive(ClipMotion.fluid, reduceMotion: reduceMotion), value: selectedMode)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("二维码配对")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
            .sensoryFeedback(.success, trigger: scanSuccessTrigger)
            .sensoryFeedback(.selection, trigger: selectionTrigger)
            .task(id: pairingURI) {
                renderedQRImage = QRCodeRenderer.render(from: pairingURI, scale: 12)
            }
            .onChange(of: selectedMode) { _, newMode in
                selectionTrigger += 1
                if newMode == .scan {
                    hasScannedPayload = false
                    refreshCameraPermissionAndRequestIfNeeded()
                } else {
                    isTorchOn = false
                }
            }
            .onAppear {
                if selectedMode == .scan {
                    refreshCameraPermissionAndRequestIfNeeded()
                }
            }
        }
    }

    // MARK: - Mode Picker

    private var modePicker: some View {
        Picker("配对模式", selection: $selectedMode) {
            ForEach(Mode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    // MARK: - Show QR Tab

    private var showQRContent: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 16) {
                    // Always keep a crisp pure-white quiet zone so dark mode never breaks QR scanning.
                    Group {
                        if let renderedQRImage {
                            Image(uiImage: renderedQRImage)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 224, height: 224)
                                .accessibilityLabel("剪存设备配对二维码")
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "qrcode")
                                    .font(.system(size: 44, weight: .light))
                                    .foregroundStyle(.secondary)
                                Text("暂无可用配对码")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 224, height: 224)
                        }
                    }
                    .padding(18)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 14, y: 6)

                    VStack(spacing: 4) {
                        Text("房间指纹")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(roomFingerprint.isEmpty ? "—" : roomFingerprint)
                            .font(.callout.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .adaptiveGlassCapsule()
                }
                .padding(.vertical, 24)
                .padding(.horizontal, 20)
                .frame(maxWidth: .infinity)
                .clipCardSurface(cornerRadius: ClipMetrics.heroRadius)

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        Text("端到端加密配对提示")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("仅含加密密钥与可选中继地址，切勿截图公开")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.24), lineWidth: 0.75)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
    }

    // MARK: - Scan QR Tab

    private var scanQRContent: some View {
        Group {
            if isCameraUnavailable {
                cameraStatusCard(
                    symbol: "camera.metering.unknown",
                    title: "当前设备不支持相机扫码",
                    message: "请改用另一台设备展示配对码，或在设置中通过口令 / 密钥手动配对。",
                    actionTitle: nil,
                    action: nil
                )
            } else {
                switch cameraPermission {
                case .authorized:
                    activeScannerView
                case .notDetermined:
                    cameraStatusCard(
                        symbol: "camera.viewfinder",
                        title: "需要相机权限",
                        message: "用于扫描另一台设备上的剪存配对二维码，仅在本地识别，不上传任何画面。",
                        actionTitle: "允许使用相机"
                    ) {
                        requestCameraAccess()
                    }
                case .denied, .restricted:
                    cameraStatusCard(
                        symbol: "camera.fill.badge.ellipsis",
                        title: "未开启相机权限",
                        message: "请在系统设置中允许剪存访问相机，然后返回即可扫码配对。",
                        actionTitle: "前往系统设置"
                    ) {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                @unknown default:
                    cameraStatusCard(
                        symbol: "camera.viewfinder",
                        title: "无法访问相机",
                        message: "请检查系统相机权限后重试。",
                        actionTitle: nil,
                        action: nil
                    )
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var activeScannerView: some View {
        ZStack {
            QRCodeScannerRepresentable(
                isScanningActive: selectedMode == .scan && !hasScannedPayload,
                isTorchOn: isTorchOn,
                onCameraStateChange: { available, torchAvailable in
                    isCameraUnavailable = !available
                    hasTorch = torchAvailable
                },
                onCodeDetected: { payload in
                    // The camera reports the same code many times a second; the hint doubles as a cooldown.
                    guard !hasScannedPayload, !showsUnrecognizedHint else { return }
                    guard Self.isPairingPayload(payload), onScanned(payload) else {
                        showsUnrecognizedHint = true
                        return
                    }
                    hasScannedPayload = true
                    isTorchOn = false
                    scanSuccessTrigger += 1
                }
            )
            .clipShape(RoundedRectangle(cornerRadius: ClipMetrics.heroRadius, style: .continuous))

            QRScannerViewfinderOverlay(isScanned: hasScannedPayload)
                .clipShape(RoundedRectangle(cornerRadius: ClipMetrics.heroRadius, style: .continuous))
                .allowsHitTesting(false)

            VStack {
                HStack {
                    Spacer()
                    if hasTorch && !hasScannedPayload {
                        Button {
                            selectionTrigger += 1
                            isTorchOn.toggle()
                        } label: {
                            Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isTorchOn ? .yellow : .white)
                                .frame(width: 40, height: 40)
                                .adaptiveGlassCircle(interactive: true)
                        }
                        .buttonStyle(ScalePressButtonStyle(pressedScale: 0.92))
                        .accessibilityLabel(isTorchOn ? "关闭手电筒" : "打开手电筒")
                    }
                }
                .padding(14)

                Spacer()

                if hasScannedPayload {
                    HStack(spacing: 10) {
                        Label("配对成功", systemImage: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.green)

                        Button("重新扫描") {
                            hasScannedPayload = false
                        }
                        .font(.caption.weight(.semibold))
                        .adaptiveGlassButtonStyle()
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .adaptiveGlassCapsule()
                    .padding(.bottom, 18)
                    .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                } else {
                    Text(showsUnrecognizedHint ? "这不是有效的剪存配对码" : "将另一台设备的配对二维码置于框内")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(
                            showsUnrecognizedHint ? Color.orange.opacity(0.82) : Color.black.opacity(0.46),
                            in: Capsule()
                        )
                        .padding(.bottom, 18)
                        .animation(
                            ClipMotion.adaptive(ClipMotion.gentle, reduceMotion: reduceMotion),
                            value: showsUnrecognizedHint
                        )
                        .task(id: showsUnrecognizedHint) {
                            guard showsUnrecognizedHint else { return }
                            try? await Task.sleep(for: .seconds(2.2))
                            guard !Task.isCancelled else { return }
                            showsUnrecognizedHint = false
                        }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            RoundedRectangle(cornerRadius: ClipMetrics.heroRadius, style: .continuous)
                .strokeBorder(.primary.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }

    private static func isPairingPayload(_ payload: String) -> Bool {
        let lower = payload.lowercased()
        return lower.hasPrefix("clipnest-pair:") || lower.hasPrefix("clipnest-key:")
    }

    private func cameraStatusCard(
        symbol: String,
        title: String,
        message: String,
        actionTitle: String?,
        action: (() -> Void)?
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(16)
                .background(Color.accentColor.opacity(0.12), in: Circle())

            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)

            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .adaptiveGlassButtonStyle(prominent: true)
                    .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipCardSurface(cornerRadius: ClipMetrics.heroRadius)
    }

    private func refreshCameraPermissionAndRequestIfNeeded() {
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        cameraPermission = status
        if status == .notDetermined {
            requestCameraAccess()
        }
    }

    private func requestCameraAccess() {
        Task {
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            cameraPermission = granted ? .authorized : .denied
        }
    }
}

// MARK: - Crisp Nearest-Neighbor CoreImage QR Renderer

private enum QRCodeRenderer {
    private static let context = CIContext()

    static func render(from string: String, scale: CGFloat = 12) -> UIImage? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return nil
        }

        let filter = CIFilter.qrCodeGenerator()
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")

        guard let outputImage = filter.outputImage else { return nil }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

// MARK: - Scanner Viewfinder Overlay

private struct QRScannerViewfinderOverlay: View {
    let isScanned: Bool
    private let frameSize: CGFloat = 228
    private let cornerRadius: CGFloat = 22

    var body: some View {
        GeometryReader { proxy in
            let rect = CGRect(
                x: (proxy.size.width - frameSize) / 2,
                y: (proxy.size.height - frameSize) / 2,
                width: frameSize,
                height: frameSize
            )

            ZStack {
                // Dimmed surround with clean cutout window
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: proxy.size))
                    path.addRoundedRect(
                        in: rect,
                        cornerSize: CGSize(width: cornerRadius, height: cornerRadius)
                    )
                }
                .fill(Color.black.opacity(0.48), style: FillStyle(eoFill: true))

                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isScanned ? Color.green : Color.white.opacity(0.88),
                        lineWidth: isScanned ? 3 : 2
                    )
                    .frame(width: frameSize, height: frameSize)
                    .position(x: rect.midX, y: rect.midY)
            }
        }
    }
}

// MARK: - AVFoundation QR Scanner Bridge

private struct QRCodeScannerRepresentable: UIViewControllerRepresentable {
    let isScanningActive: Bool
    let isTorchOn: Bool
    let onCameraStateChange: (Bool, Bool) -> Void
    let onCodeDetected: (String) -> Void

    func makeUIViewController(context: Context) -> QRCodeScannerViewController {
        let controller = QRCodeScannerViewController()
        controller.onCameraStateChange = onCameraStateChange
        controller.onCodeDetected = onCodeDetected
        return controller
    }

    func updateUIViewController(_ uiViewController: QRCodeScannerViewController, context: Context) {
        uiViewController.onCameraStateChange = onCameraStateChange
        uiViewController.onCodeDetected = onCodeDetected
        uiViewController.setScanningActive(isScanningActive)
        uiViewController.setTorchEnabled(isTorchOn)
    }
}

private final class QRScannerPipeline: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "app.fawen.clipnest.qrscanner.session")
    private(set) var captureDevice: AVCaptureDevice?
    private var isConfigured = false
    var onQRCodeString: (@Sendable (String) -> Void)?

    func configure(completion: @escaping @Sendable (Bool, Bool) -> Void) {
        queue.async { [self] in
            if isConfigured {
                completion(captureDevice != nil, captureDevice?.hasTorch ?? false)
                return
            }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video) else {
                completion(false, false)
                return
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureMetadataOutput()

                session.beginConfiguration()
                session.sessionPreset = .high
                if session.canAddInput(input) {
                    session.addInput(input)
                }
                if session.canAddOutput(output) {
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: queue)
                    if output.availableMetadataObjectTypes.contains(.qr) {
                        output.metadataObjectTypes = [.qr]
                    }
                }
                session.commitConfiguration()

                captureDevice = device
                isConfigured = true
                completion(true, device.hasTorch)
            } catch {
                completion(false, false)
            }
        }
    }

    func startRunning() {
        queue.async { [self] in
            guard isConfigured, !session.isRunning else { return }
            session.startRunning()
        }
    }

    func stopRunning() {
        queue.async { [self] in
            guard session.isRunning else { return }
            session.stopRunning()
        }
    }

    func setTorchEnabled(_ enabled: Bool) {
        queue.async { [self] in
            guard let device = captureDevice, device.hasTorch else { return }
            do {
                try device.lockForConfiguration()
                device.torchMode = enabled ? .on : .off
                device.unlockForConfiguration()
            } catch {}
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        for case let readable as AVMetadataMachineReadableCodeObject in metadataObjects
            where readable.type == .qr {
            if let value = readable.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                onQRCodeString?(value)
                return
            }
        }
    }
}

private final class QRCodeScannerViewController: UIViewController {
    var onCameraStateChange: ((Bool, Bool) -> Void)?
    var onCodeDetected: ((String) -> Void)?

    private let pipeline = QRScannerPipeline()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isScanningDesired = true
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        pipeline.onQRCodeString = { [weak self] code in
            Task { @MainActor [weak self] in
                guard let self, self.isScanningDesired else { return }
                self.onCodeDetected?(code)
            }
        }

        let preview = AVCaptureVideoPreviewLayer(session: pipeline.session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        pipeline.configure { [weak self] available, hasTorch in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onCameraStateChange?(available, hasTorch)
                self.trackPreviewRotation()
                if available && self.isScanningDesired {
                    self.pipeline.startRunning()
                }
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    /// Keeps the preview upright when an iPad is used in landscape or rotated while scanning.
    private func trackPreviewRotation() {
        guard rotationCoordinator == nil, let previewLayer, let device = pipeline.captureDevice else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotationCoordinator = coordinator
        rotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelPreview,
            options: [.initial, .new]
        ) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor [weak self] in
                guard let connection = self?.previewLayer?.connection,
                      connection.isVideoRotationAngleSupported(angle) else { return }
                connection.videoRotationAngle = angle
            }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if isScanningDesired {
            pipeline.startRunning()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        pipeline.setTorchEnabled(false)
        pipeline.stopRunning()
    }

    func setScanningActive(_ active: Bool) {
        isScanningDesired = active
        if active {
            pipeline.startRunning()
        } else {
            pipeline.stopRunning()
        }
    }

    func setTorchEnabled(_ enabled: Bool) {
        pipeline.setTorchEnabled(enabled)
    }
}
