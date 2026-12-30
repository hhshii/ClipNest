import AVFoundation
import ClipNestCore
import SwiftUI
import UIKit

/// Liquid Glass-consistent pairing sheet for displaying or scanning a ClipNest E2EE pairing QR code.
struct QRPairingSheet: View {
    enum Mode: String, CaseIterable, Identifiable { case show = "展示配对码", scan = "扫码配对"; var id: String { rawValue } }

    let pairingURI: String, roomFingerprint: String, onScanned: (String) -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    @State private var selectedMode: Mode
    @State private var cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var isTorchOn = false
    @State private var hasTorch = false
    @State private var isCameraUnavailable = false
    @State private var hasScannedPayload = false
    @State private var showsUnrecognizedHint = false
    @State private var scanSuccessTrigger = 0
    @State private var selectionTrigger = 0
    @State private var renderedQRImage: UIImage?

    init(pairingURI: String, roomFingerprint: String, initialMode: Mode = .show, onScanned: @escaping (String) -> Bool) {
        self.pairingURI = pairingURI; self.roomFingerprint = roomFingerprint
        _selectedMode = State(initialValue: initialMode); self.onScanned = onScanned
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Picker("配对模式", selection: $selectedMode) { ForEach(Mode.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).padding(.horizontal, 20).padding(.top, 8)
                Group {
                    switch selectedMode { case .show: showQRContent; case .scan: scanQRContent }
                }
                .transition(ClipTransition.softScale(reduceMotion: reduceMotion))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipAnim(ClipMotion.fluid, reduceMotion, value: selectedMode)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("二维码配对").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .sensoryFeedback(.success, trigger: scanSuccessTrigger).sensoryFeedback(.selection, trigger: selectionTrigger)
            .task(id: selectedMode == .show ? pairingURI : "") {
                guard selectedMode == .show else { renderedQRImage = nil; return }
                let uri = pairingURI.trimmingCharacters(in: .whitespacesAndNewlines)
                let cg = await Task.detached(priority: .userInitiated) { QRPairingCodec.generateQRCodeImage(from: uri, scale: 12) }.value
                if !Task.isCancelled { renderedQRImage = cg.map(UIImage.init(cgImage:)) }
            }
            .onChange(of: selectedMode) { _, mode in
                selectionTrigger += 1
                if mode == .scan { hasScannedPayload = false; refreshCameraPermission() } else { isTorchOn = false }
            }
            .onAppear { if selectedMode == .scan { refreshCameraPermission() } }
        }
    }

    private var showQRContent: some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 16) {
                    Group {
                        if let renderedQRImage {
                            Image(uiImage: renderedQRImage).interpolation(.none).resizable().scaledToFit()
                                .frame(width: 224, height: 224).privacySensitive().accessibilityLabel("剪存设备配对二维码")
                        } else {
                            VStack(spacing: 8) {
                                Image(systemName: "qrcode").font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
                                Text("暂无可用配对码").font(.footnote).foregroundStyle(.secondary)
                            }.frame(width: 224, height: 224)
                        }
                    }
                    .padding(18).background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.08), radius: 14, y: 6)

                    VStack(spacing: 4) {
                        Text("房间指纹").font(.caption).foregroundStyle(.secondary)
                        Text(roomFingerprint.isEmpty ? "—" : roomFingerprint).font(.callout.monospaced().weight(.semibold))
                            .foregroundStyle(.primary).textSelection(.enabled)
                    }.padding(.horizontal, 14).padding(.vertical, 8).adaptiveGlassCapsule()
                }.padding(.vertical, 24).padding(.horizontal, 20).frame(maxWidth: .infinity).clipCardSurface(cornerRadius: ClipMetrics.heroRadius)

                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lock.shield.fill").font(.subheadline).foregroundStyle(.orange).padding(.top, 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("端到端加密配对提示").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        Text("仅含加密密钥与可选中继地址，切勿截图公开").font(.footnote).foregroundStyle(.secondary)
                    }; Spacer(minLength: 0)
                }
                .padding(14).background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.orange.opacity(0.24), lineWidth: 0.75) }
            }.padding(.horizontal, 20).padding(.bottom, 24)
        }
    }

    private var scanQRContent: some View {
        Group {
            if isCameraUnavailable {
                cameraStatusCard("camera.metering.unknown", "当前设备不支持相机扫码", "请改用另一台设备展示配对码，或在设置中通过口令 / 密钥手动配对。")
            } else {
                switch cameraPermission {
                case .authorized: activeScannerView
                case .notDetermined:
                    cameraStatusCard("camera.viewfinder", "需要相机权限", "用于扫描另一台设备上的剪存配对二维码，仅在本地识别，不上传任何画面。", actionTitle: "允许使用相机") { requestCameraAccess() }
                case .denied, .restricted:
                    cameraStatusCard("camera.fill.badge.ellipsis", "未开启相机权限", "请在系统设置中允许剪存访问相机，然后返回即可扫码配对。", actionTitle: "前往系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                @unknown default: cameraStatusCard("camera.viewfinder", "无法访问相机", "请检查系统相机权限后重试。")
                }
            }
        }.padding(.horizontal, 20).padding(.bottom, 20)
    }

    private var activeScannerView: some View {
        let shape = RoundedRectangle(cornerRadius: ClipMetrics.heroRadius, style: .continuous)
        return ZStack {
            QRCodeScannerRepresentable(
                isScanningActive: selectedMode == .scan && !hasScannedPayload, isTorchOn: isTorchOn,
                onCameraStateChange: { isCameraUnavailable = !$0; hasTorch = $1 },
                onCodeDetected: { payload in
                    guard !hasScannedPayload, !showsUnrecognizedHint else { return }
                    let lower = payload.lowercased()
                    guard (lower.hasPrefix("clipnest-pair:") || lower.hasPrefix("clipnest-key:")), onScanned(payload) else {
                        showsUnrecognizedHint = true; return
                    }
                    hasScannedPayload = true; isTorchOn = false; scanSuccessTrigger += 1
                }
            ).clipShape(shape)

            QRScannerViewfinderOverlay(isScanned: hasScannedPayload).clipShape(shape).allowsHitTesting(false)

            VStack {
                HStack {
                    Spacer()
                    if hasTorch && !hasScannedPayload {
                        Button { selectionTrigger += 1; isTorchOn.toggle() } label: {
                            Image(systemName: isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.subheadline.weight(.semibold)).foregroundStyle(isTorchOn ? .yellow : .white)
                                .frame(width: 40, height: 40).adaptiveGlassCircle(interactive: true)
                        }.buttonStyle(ScalePressButtonStyle(pressedScale: 0.92)).accessibilityLabel(isTorchOn ? "关闭手电筒" : "打开手电筒")
                    }
                }.padding(14)
                Spacer()
                if hasScannedPayload {
                    HStack(spacing: 10) {
                        Label("配对成功", systemImage: "checkmark.circle.fill").font(.subheadline.weight(.semibold)).foregroundStyle(.green)
                        Button("重新扫描") { hasScannedPayload = false }.font(.caption.weight(.semibold)).adaptiveGlassButtonStyle().controlSize(.small)
                    }.padding(.horizontal, 14).padding(.vertical, 10).adaptiveGlassCapsule().padding(.bottom, 18)
                        .transition(ClipTransition.pop(reduceMotion: reduceMotion))
                } else {
                    Text(showsUnrecognizedHint ? "这不是有效的剪存配对码" : "将另一台设备的配对二维码置于框内")
                        .font(.footnote.weight(.medium)).foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(showsUnrecognizedHint ? Color.orange.opacity(0.82) : Color.black.opacity(0.46), in: Capsule())
                        .padding(.bottom, 18).clipAnim(ClipMotion.gentle, reduceMotion, value: showsUnrecognizedHint)
                        .task(id: showsUnrecognizedHint) {
                            guard showsUnrecognizedHint else { return }
                            try? await Task.sleep(for: .seconds(2.2))
                            if !Task.isCancelled { showsUnrecognizedHint = false }
                        }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { shape.strokeBorder(.primary.opacity(0.10), lineWidth: 0.75).allowsHitTesting(false) }
    }

    private func cameraStatusCard(_ symbol: String, _ title: String, _ message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 38, weight: .medium)).foregroundStyle(Color.accentColor).padding(16).background(Color.accentColor.opacity(0.12), in: Circle())
            Text(title).font(.headline).foregroundStyle(.primary)
            Text(message).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 12)
            if let actionTitle, let action { Button(actionTitle, action: action).adaptiveGlassButtonStyle(prominent: true).padding(.top, 4) }
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity).clipCardSurface(cornerRadius: ClipMetrics.heroRadius)
    }

    private func refreshCameraPermission() {
        cameraPermission = AVCaptureDevice.authorizationStatus(for: .video)
        if cameraPermission == .notDetermined { requestCameraAccess() }
    }
    private func requestCameraAccess() { Task { cameraPermission = await AVCaptureDevice.requestAccess(for: .video) ? .authorized : .denied } }
}

private struct QRScannerViewfinderOverlay: View {
    let isScanned: Bool
    private let frameSize: CGFloat = 228, cornerRadius: CGFloat = 22
    var body: some View {
        GeometryReader { proxy in
            let rect = CGRect(x: (proxy.size.width - frameSize) / 2, y: (proxy.size.height - frameSize) / 2, width: frameSize, height: frameSize)
            ZStack {
                Path { p in p.addRect(CGRect(origin: .zero, size: proxy.size)); p.addRoundedRect(in: rect, cornerSize: CGSize(width: cornerRadius, height: cornerRadius)) }
                    .fill(Color.black.opacity(0.48), style: FillStyle(eoFill: true))
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(isScanned ? Color.green : Color.white.opacity(0.88), lineWidth: isScanned ? 3 : 2)
                    .frame(width: frameSize, height: frameSize).position(x: rect.midX, y: rect.midY)
            }
        }
    }
}

private struct QRCodeScannerRepresentable: UIViewControllerRepresentable {
    let isScanningActive: Bool, isTorchOn: Bool, onCameraStateChange: (Bool, Bool) -> Void, onCodeDetected: (String) -> Void
    func makeUIViewController(context: Context) -> QRCodeScannerViewController {
        let vc = QRCodeScannerViewController(); vc.onCameraStateChange = onCameraStateChange; vc.onCodeDetected = onCodeDetected; return vc
    }
    func updateUIViewController(_ vc: QRCodeScannerViewController, context: Context) {
        vc.onCameraStateChange = onCameraStateChange; vc.onCodeDetected = onCodeDetected
        vc.setScanningActive(isScanningActive); vc.setTorchEnabled(isTorchOn)
    }
    static func dismantleUIViewController(_ vc: QRCodeScannerViewController, coordinator: ()) { vc.stopAll() }
}

private final class QRScannerPipeline: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "app.fawen.clipnest.qrscanner.session")
    private(set) var captureDevice: AVCaptureDevice?
    private var isConfigured = false
    var onQRCodeString: (@Sendable (String) -> Void)?

    func configure(completion: @escaping @Sendable (Bool, Bool) -> Void) {
        queue.async { [self] in
            if isConfigured { completion(captureDevice != nil, captureDevice?.hasTorch ?? false); return }
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video) else { completion(false, false); return }
            do {
                let input = try AVCaptureDeviceInput(device: device), output = AVCaptureMetadataOutput()
                session.beginConfiguration(); session.sessionPreset = .high
                if session.canAddInput(input) { session.addInput(input) }
                if session.canAddOutput(output) {
                    session.addOutput(output); output.setMetadataObjectsDelegate(self, queue: queue)
                    if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
                }
                session.commitConfiguration(); captureDevice = device; isConfigured = true; completion(true, device.hasTorch)
            } catch { completion(false, false) }
        }
    }

    func startRunning() { queue.async { [self] in if isConfigured, !session.isRunning { session.startRunning() } } }
    func stopRunning() { queue.async { [self] in if session.isRunning { session.stopRunning() } } }
    func setTorchEnabled(_ enabled: Bool) {
        queue.async { [self] in
            guard let d = captureDevice, d.hasTorch else { return }
            try? d.lockForConfiguration(); d.torchMode = enabled ? .on : .off; d.unlockForConfiguration()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        for case let r as AVMetadataMachineReadableCodeObject in metadataObjects where r.type == .qr {
            if let v = r.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { onQRCodeString?(v); return }
        }
    }
}

private final class QRCodeScannerViewController: UIViewController {
    var onCameraStateChange: ((Bool, Bool) -> Void)?, onCodeDetected: ((String) -> Void)?
    private let pipeline = QRScannerPipeline()
    private var previewLayer: AVCaptureVideoPreviewLayer?, isScanningDesired = true
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?, rotationObservation: NSKeyValueObservation?

    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .black
        pipeline.onQRCodeString = { [weak self] code in Task { @MainActor [weak self] in if let self, self.isScanningDesired { self.onCodeDetected?(code) } } }
        let preview = AVCaptureVideoPreviewLayer(session: pipeline.session)
        preview.videoGravity = .resizeAspectFill; preview.frame = view.bounds; view.layer.addSublayer(preview); previewLayer = preview
        pipeline.configure { [weak self] available, hasTorch in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onCameraStateChange?(available, hasTorch); self.trackPreviewRotation()
                if available && self.isScanningDesired { self.pipeline.startRunning() }
            }
        }
    }

    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); previewLayer?.frame = view.bounds }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); if isScanningDesired { pipeline.startRunning() } }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); stopAll() }

    private func trackPreviewRotation() {
        guard rotationCoordinator == nil, let previewLayer, let device = pipeline.captureDevice else { return }
        let coord = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer); rotationCoordinator = coord
        rotationObservation = coord.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelPreview
            Task { @MainActor [weak self] in if let conn = self?.previewLayer?.connection, conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle } }
        }
    }

    func setScanningActive(_ active: Bool) { isScanningDesired = active; if active { pipeline.startRunning() } else { pipeline.stopRunning() } }
    func setTorchEnabled(_ enabled: Bool) { pipeline.setTorchEnabled(enabled) }
    func stopAll() { pipeline.setTorchEnabled(false); pipeline.stopRunning() }
}
