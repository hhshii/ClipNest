import ClipNestCore
import Observation
import SwiftUI
import UIKit
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Observable bridge between `UIInputViewController` and the SwiftUI keyboard UI.
@MainActor
@Observable
final class KeyboardSessionModel {
    struct BannerState: Equatable, Identifiable {
        enum Tone: Equatable {
            case success
            case info
            case warning
        }

        let id = UUID()
        let message: String
        let symbolName: String
        let tone: Tone
    }

    var items: [ClipItem] = []
    var knownDevices: [ClipDeviceSummary] = []
    var isLoading = false
    var isSyncingPasteboard = false
    var hasFullAccess = false
    var needsInputModeSwitchKey = true
    var banner: BannerState?

    @ObservationIgnored let localDeviceID: String = KeyboardSessionModel.sharedDeviceID()
    @ObservationIgnored private let store = SQLiteClipStore()
    @ObservationIgnored private let mediaStore = MediaFileStore()
    @ObservationIgnored private var bannerDismissTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    private static let pasteboardChangeCountKey = "clipnest.pasteboard.lastHandledChangeCount"

    @ObservationIgnored var onInsertText: ((String) -> Void)?
    @ObservationIgnored var onDeleteBackward: (() -> Void)?
    @ObservationIgnored var onAdvanceInputMode: (() -> Void)?
    @ObservationIgnored var onDismissKeyboard: (() -> Void)?

    func refreshItems() {
        loadTask?.cancel()
        isLoading = items.isEmpty
        loadTask = Task { [weak self] in
            guard let self else { return }
            async let fetchedTask = (try? await self.store.list(limit: 48, query: nil, pinnedOnly: false)) ?? []
            async let devicesTask = (try? await self.store.listDevices()) ?? []
            let (fetched, devices) = await (fetchedTask, devicesTask)
            guard !Task.isCancelled else { return }
            let now = Date()
            let visible = fetched.filter { $0.canUseContent(at: now) }
            self.items = visible
            self.knownDevices = devices
            self.isLoading = false
        }
    }

    func handlePrimaryTap(on item: ClipItem) {
        if let text = usableInsertText(for: item) {
            onInsertText?(text)
            let label = item.kind == .image ? "已插入识别文字" : "已插入"
            showBanner(label, symbol: "checkmark.circle.fill", tone: .success)
            return
        }
        copyItemToPasteboard(item)
    }

    func copyItemToPasteboard(_ item: ClipItem) {
        guard hasFullAccess else {
            showBanner("需开启「完全访问」才能写入剪贴板", symbol: "lock.fill", tone: .warning)
            return
        }

        if item.kind == .image {
            let imageData: Data? = {
                if let localName = item.localMediaFileName,
                   let data = mediaStore.loadData(fileName: localName) {
                    return data
                }
                return item.payloadData ?? item.thumbnailData
            }()

            if let imageData, let image = UIImage(data: imageData) {
                UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: image]], options: [.localOnly: true])
                Self.markPasteboardChangeCountHandled()
                showBanner("已复制图片到剪贴板，可长按粘贴", symbol: "photo.fill", tone: .success)
                return
            }
        }

        if let text = usableInsertText(for: item) {
            UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: text]], options: [.localOnly: true])
            Self.markPasteboardChangeCountHandled()
            showBanner("已复制到剪贴板", symbol: "doc.on.doc.fill", tone: .success)
            return
        }

        showBanner("此内容暂不支持直接复制", symbol: "exclamationmark.circle.fill", tone: .warning)
    }

    func syncCurrentPasteboard() {
        guard hasFullAccess else {
            showBanner("请在系统设置中开启「允许完全访问」", symbol: "lock.fill", tone: .warning)
            return
        }
        guard !isSyncingPasteboard else { return }
        isSyncingPasteboard = true

        Task { [weak self] in
            guard let self else { return }
            defer { self.isSyncingPasteboard = false }

            let pasteboard = UIPasteboard.general
            let changeCount = pasteboard.changeCount
            let deviceID = self.localDeviceID
            let deviceName = UIDevice.current.name

            if let rawString = pasteboard.string {
                let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    self.showBanner("系统剪贴板为空", symbol: "doc.on.clipboard", tone: .info)
                    return
                }
                guard !ClipItem.isExcludedSecretText(rawString) else {
                    Self.markPasteboardChangeCountHandled(changeCount)
                    self.showBanner("同步密钥不会写入剪贴板历史", symbol: "lock.shield.fill", tone: .info)
                    return
                }
                let classified = ContentClassifier.classify(text: rawString)
                let clip = ClipItem(
                    kind: classified.kind,
                    text: rawString,
                    originDeviceID: deviceID,
                    originDeviceName: deviceName,
                    tags: classified.tags
                )
                if let outcome = try? await self.store.upsert(clip) {
                    Self.markPasteboardChangeCountHandled(changeCount)
                    switch outcome {
                    case .ignoredDuplicate:
                        self.showBanner("剪贴板内容已在历史中", symbol: "checkmark.circle", tone: .info)
                    case .inserted, .updated:
                        #if canImport(WidgetKit)
                        WidgetCenter.shared.reloadAllTimelines()
                        #endif
                        self.refreshItems()
                        self.showBanner("已同步当前剪贴板", symbol: "checkmark.circle.fill", tone: .success)
                    }
                } else {
                    self.showBanner("同步失败，请稍后重试", symbol: "exclamationmark.triangle.fill", tone: .warning)
                }
                return
            }

            if let url = pasteboard.url {
                let urlString = url.absoluteString
                guard !urlString.isEmpty, !ClipItem.isExcludedSecretText(urlString) else { return }
                let clip = ClipItem(
                    kind: .url,
                    text: urlString,
                    originDeviceID: deviceID,
                    originDeviceName: deviceName,
                    tags: ["url"]
                )
                if let outcome = try? await self.store.upsert(clip) {
                    Self.markPasteboardChangeCountHandled(changeCount)
                    if case .ignoredDuplicate = outcome {
                        self.showBanner("链接已在历史中", symbol: "checkmark.circle", tone: .info)
                    } else {
                        #if canImport(WidgetKit)
                        WidgetCenter.shared.reloadAllTimelines()
                        #endif
                        self.refreshItems()
                        self.showBanner("已同步当前链接", symbol: "link.circle.fill", tone: .success)
                    }
                }
                return
            }

            if let image = pasteboard.image,
               let jpegData = image.jpegData(compressionQuality: 0.85) {
                let itemID = UUID()
                let thumbData = Self.makeThumbnailJPEG(from: image, maxDimension: 220)
                guard let localName = try? self.mediaStore.save(data: jpegData, id: itemID, fileExtension: "jpg") else {
                    self.showBanner("保存图片失败", symbol: "exclamationmark.triangle.fill", tone: .warning)
                    return
                }
                let ocrText = await ImageOCRService.recognizeText(from: jpegData)
                let hash = ClipItem.computeHash(kind: .image, text: nil, payloadData: jpegData)
                let clip = ClipItem(
                    id: itemID,
                    kind: .image,
                    text: ocrText,
                    thumbnailData: thumbData,
                    mediaFileName: "clipboard.jpg",
                    mediaMimeType: "image/jpeg",
                    mediaByteSize: jpegData.count,
                    localMediaFileName: localName,
                    contentHash: hash,
                    originDeviceID: deviceID,
                    originDeviceName: deviceName,
                    tags: ocrText == nil ? ["image"] : ["image", "ocr"]
                )
                if let outcome = try? await self.store.upsert(clip) {
                    Self.markPasteboardChangeCountHandled(changeCount)
                    if case .ignoredDuplicate = outcome {
                        self.mediaStore.delete(fileName: localName)
                        self.showBanner("图片已在历史中", symbol: "checkmark.circle", tone: .info)
                    } else {
                        #if canImport(WidgetKit)
                        WidgetCenter.shared.reloadAllTimelines()
                        #endif
                        self.refreshItems()
                        self.showBanner("已同步剪贴板图片", symbol: "photo.fill", tone: .success)
                    }
                } else {
                    self.mediaStore.delete(fileName: localName)
                    self.showBanner("保存图片失败", symbol: "exclamationmark.triangle.fill", tone: .warning)
                }
                return
            }

            self.showBanner("系统剪贴板暂无可同步内容", symbol: "doc.on.clipboard", tone: .info)
        }
    }

    func insertSpace() {
        onInsertText?(" ")
    }

    func insertReturn() {
        onInsertText?("\n")
    }

    func deleteBackward() {
        onDeleteBackward?()
    }

    func switchKeyboard() {
        onAdvanceInputMode?()
    }

    func dismissKeyboard() {
        onDismissKeyboard?()
    }

    func showBanner(_ message: String, symbol: String, tone: BannerState.Tone) {
        bannerDismissTask?.cancel()
        let next = BannerState(message: message, symbolName: symbol, tone: tone)
        withAnimation(.snappy(duration: 0.22)) {
            banner = next
        }
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self else { return }
            if self.banner?.id == next.id {
                withAnimation(.easeOut(duration: 0.2)) {
                    self.banner = nil
                }
            }
        }
    }

    private func usableInsertText(for item: ClipItem) -> String? {
        guard let text = item.text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : text
    }

    private static func markPasteboardChangeCountHandled(_ count: Int = UIPasteboard.general.changeCount) {
        UserDefaults(suiteName: AppGroupConfig.appGroupID)?.set(count, forKey: pasteboardChangeCountKey)
        UserDefaults.standard.set(count, forKey: pasteboardChangeCountKey)
    }

    private static func sharedDeviceID() -> String {
        let sharedDefaults = UserDefaults(suiteName: AppGroupConfig.appGroupID)
        let key = "clipnest.device.id"
        if let existing = sharedDefaults?.string(forKey: key), !existing.isEmpty {
            return existing
        }
        if let local = UserDefaults.standard.string(forKey: key), !local.isEmpty {
            sharedDefaults?.set(local, forKey: key)
            return local
        }
        let generated = UUID().uuidString
        sharedDefaults?.set(generated, forKey: key)
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }

    private static func makeThumbnailJPEG(from image: UIImage, maxDimension: CGFloat) -> Data? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1.0, maxDimension / max(size.width, size.height))
        let targetSize = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        let renderer = UIGraphicsImageRenderer(size: targetSize)
        let thumb = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return thumb.jpegData(compressionQuality: 0.65)
    }
}

/// Custom iOS Keyboard Extension entry point hosting the ClipNest clipboard picker.
final class KeyboardViewController: UIInputViewController {
    private let session = KeyboardSessionModel()
    private var hostingController: UIHostingController<KeyboardClipListView>?
    private var heightConstraint: NSLayoutConstraint?
    private let impactFeedback = UIImpactFeedbackGenerator(style: .light)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        impactFeedback.prepare()

        configureSessionCallbacks()
        updateHostCapabilities()
        embedSwiftUIKeyboard()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateHostCapabilities()
        session.refreshItems()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateHeightForCurrentOrientation()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        updateHostCapabilities()
    }

    private func configureSessionCallbacks() {
        session.onInsertText = { [weak self] text in
            guard let self else { return }
            self.textDocumentProxy.insertText(text)
            self.impactFeedback.impactOccurred(intensity: 0.55)
        }
        session.onDeleteBackward = { [weak self] in
            guard let self else { return }
            self.textDocumentProxy.deleteBackward()
            self.impactFeedback.impactOccurred(intensity: 0.4)
        }
        session.onAdvanceInputMode = { [weak self] in
            self?.advanceToNextInputMode()
        }
        session.onDismissKeyboard = { [weak self] in
            self?.dismissKeyboard()
        }
    }

    private func updateHostCapabilities() {
        session.hasFullAccess = hasFullAccess
        session.needsInputModeSwitchKey = needsInputModeSwitchKey
    }

    private func embedSwiftUIKeyboard() {
        let rootView = KeyboardClipListView(session: session)
        let host = UIHostingController(rootView: rootView)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear

        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)

        let preferredHeight = view.heightAnchor.constraint(equalToConstant: preferredKeyboardHeight())
        preferredHeight.priority = .defaultHigh
        heightConstraint = preferredHeight

        NSLayoutConstraint.activate([
            preferredHeight,
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        hostingController = host
    }

    private func preferredKeyboardHeight() -> CGFloat {
        let isLandscape = view.bounds.width > view.bounds.height && view.bounds.width > 500
        return isLandscape ? 228 : 292
    }

    private func updateHeightForCurrentOrientation() {
        let target = preferredKeyboardHeight()
        if let heightConstraint, abs(heightConstraint.constant - target) > 1 {
            heightConstraint.constant = target
        }
    }
}
