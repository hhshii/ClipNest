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
        enum Tone: Equatable { case success, info, warning }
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

    @ObservationIgnored let localDeviceID: String = AppGroupConfig.loadOrCreateDeviceID()
    @ObservationIgnored private let store = SQLiteClipStore()
    @ObservationIgnored private let mediaStore = MediaFileStore()
    @ObservationIgnored private var bannerDismissTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    private static let maxImageBytes = 10 * 1024 * 1024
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
            async let fetchedTask = try? await self.store.list(limit: 48, query: nil, pinnedOnly: false)
            async let devicesTask = try? await self.store.listDevices()
            let (fetched, devices) = await (fetchedTask, devicesTask)
            guard !Task.isCancelled else { return }
            if let fetched {
                let now = Date()
                self.items = fetched.filter { $0.canUseContent(at: now) }
            }
            if let devices { self.knownDevices = devices }
            self.isLoading = false
        }
    }

    func handlePrimaryTap(on item: ClipItem) {
        if let text = usableInsertText(for: item) {
            onInsertText?(text)
            showBanner(item.kind == .image ? "已插入识别文字" : "已插入", symbol: "checkmark.circle.fill", tone: .success)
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
            let data = item.localMediaFileName.flatMap { mediaStore.loadData(fileName: $0) } ?? item.payloadData ?? item.thumbnailData
            if let data, let image = UIImage(data: data) {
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
            let pb = UIPasteboard.general
            let changeCount = pb.changeCount
            let deviceID = self.localDeviceID
            let deviceName = UIDevice.current.name

            if let raw = pb.string {
                guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.showBanner("系统剪贴板为空", symbol: "doc.on.clipboard", tone: .info); return
                }
                guard !ClipItem.isExcludedSecretText(raw) else {
                    Self.markPasteboardChangeCountHandled(changeCount)
                    self.showBanner("同步密钥不会写入剪贴板历史", symbol: "lock.shield.fill", tone: .info); return
                }
                let classified = ContentClassifier.classify(text: raw)
                let clip = ClipItem(kind: classified.kind, text: raw, originDeviceID: deviceID, originDeviceName: deviceName, tags: classified.tags)
                await self.saveClip(clip, changeCount: changeCount, duplicateMsg: "剪贴板内容已在历史中", savedMsg: "已收录，打开剪存后同步", symbol: "checkmark.circle.fill")
                return
            }
            if let url = pb.url {
                let s = url.absoluteString
                guard !s.isEmpty, !ClipItem.isExcludedSecretText(s) else { return }
                let clip = ClipItem(kind: .url, text: s, originDeviceID: deviceID, originDeviceName: deviceName, tags: ["url"])
                await self.saveClip(clip, changeCount: changeCount, duplicateMsg: "链接已在历史中", savedMsg: "链接已收录，打开剪存后同步", symbol: "link.circle.fill")
                return
            }
            if let image = pb.image, let jpeg = ClipImageEncoding.jpegData(from: image, maxBytes: Self.maxImageBytes) {
                let itemID = UUID()
                let thumb = ClipImageEncoding.thumbnailJPEGData(from: image)
                guard let localName = try? self.mediaStore.save(data: jpeg, id: itemID, fileExtension: "jpg") else {
                    self.showBanner("保存图片失败", symbol: "exclamationmark.triangle.fill", tone: .warning); return
                }
                let ocr = await ImageOCRService.recognizeText(from: jpeg)
                let hash = ClipItem.computeHash(kind: .image, text: nil, payloadData: jpeg)
                let clip = ClipItem(id: itemID, kind: .image, text: ocr, thumbnailData: thumb, mediaFileName: "clipboard.jpg", mediaMimeType: "image/jpeg", mediaByteSize: jpeg.count, localMediaFileName: localName, contentHash: hash, originDeviceID: deviceID, originDeviceName: deviceName, tags: ocr == nil ? ["image"] : ["image", "ocr"])
                await self.saveClip(clip, changeCount: changeCount, duplicateMsg: "图片已在历史中", savedMsg: "图片已收录，打开剪存后同步", symbol: "photo.fill", failMsg: "保存图片失败", cleanupFile: localName)
                return
            }
            self.showBanner("系统剪贴板暂无可收录内容", symbol: "doc.on.clipboard", tone: .info)
        }
    }

    private func saveClip(_ clip: ClipItem, changeCount: Int, duplicateMsg: String, savedMsg: String, symbol: String, failMsg: String = "收录失败，请稍后重试", cleanupFile: String? = nil) async {
        guard let outcome = try? await store.upsert(clip) else {
            if let cleanupFile { mediaStore.delete(fileName: cleanupFile) }
            showBanner(failMsg, symbol: "exclamationmark.triangle.fill", tone: .warning)
            return
        }
        Self.markPasteboardChangeCountHandled(changeCount)
        switch outcome {
        case .ignoredDuplicate:
            if let cleanupFile { mediaStore.delete(fileName: cleanupFile) }
            showBanner(duplicateMsg, symbol: "checkmark.circle", tone: .info)
        case .inserted(let saved), .updated(let saved):
            PendingBroadcastQueue().enqueue(saved.id)
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
            refreshItems()
            showBanner(savedMsg, symbol: symbol, tone: .success)
        }
    }

    func insertSpace() { onInsertText?(" ") }
    func insertReturn() { onInsertText?("\n") }
    func deleteBackward() { onDeleteBackward?() }
    func switchKeyboard() { onAdvanceInputMode?() }
    func dismissKeyboard() { onDismissKeyboard?() }

    func showBanner(_ message: String, symbol: String, tone: BannerState.Tone) {
        bannerDismissTask?.cancel()
        let next = BannerState(message: message, symbolName: symbol, tone: tone)
        withAnimation(.snappy(duration: 0.22)) { banner = next }
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self, self.banner?.id == next.id else { return }
            withAnimation(.easeOut(duration: 0.2)) { self.banner = nil }
        }
    }

    private func usableInsertText(for item: ClipItem) -> String? {
        guard let text = item.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    private static func markPasteboardChangeCountHandled(_ count: Int = UIPasteboard.general.changeCount) {
        UserDefaults(suiteName: AppGroupConfig.appGroupID)?.set(count, forKey: pasteboardChangeCountKey)
        UserDefaults.standard.set(count, forKey: pasteboardChangeCountKey)
    }
}

/// Custom iOS Keyboard Extension entry point hosting the ClipNest clipboard picker.
final class KeyboardViewController: UIInputViewController {
    private let session = KeyboardSessionModel()
    private var hostingController: UIHostingController<KeyboardClipListView>?
    private var heightConstraint: NSLayoutConstraint?
    private let impact = UIImpactFeedbackGenerator(style: .light)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        impact.prepare()
        session.onInsertText = { [weak self] text in
            self?.textDocumentProxy.insertText(text)
            self?.impact.impactOccurred(intensity: 0.55)
        }
        session.onDeleteBackward = { [weak self] in
            self?.textDocumentProxy.deleteBackward()
            self?.impact.impactOccurred(intensity: 0.4)
        }
        session.onAdvanceInputMode = { [weak self] in self?.advanceToNextInputMode() }
        session.onDismissKeyboard = { [weak self] in self?.dismissKeyboard() }
        updateHostCapabilities()

        let host = UIHostingController(rootView: KeyboardClipListView(session: session))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        host.didMove(toParent: self)
        let height = view.heightAnchor.constraint(equalToConstant: preferredKeyboardHeight())
        height.priority = .defaultHigh
        heightConstraint = height
        NSLayoutConstraint.activate([
            height,
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hostingController = host
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateHostCapabilities()
        session.refreshItems()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let target = preferredKeyboardHeight()
        if let heightConstraint, abs(heightConstraint.constant - target) > 1 { heightConstraint.constant = target }
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        updateHostCapabilities()
    }

    private func updateHostCapabilities() {
        session.hasFullAccess = hasFullAccess
        session.needsInputModeSwitchKey = needsInputModeSwitchKey
    }

    private func preferredKeyboardHeight() -> CGFloat {
        (view.bounds.width > view.bounds.height && view.bounds.width > 500) ? 228 : 292
    }
}
