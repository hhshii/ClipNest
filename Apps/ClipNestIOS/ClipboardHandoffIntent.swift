import AppIntents
import ClipNestCore
import UIKit
import UniformTypeIdentifiers

struct ClipboardHandoffIntent: AppIntent {
    static let title: LocalizedStringResource = "剪存接力"
    static let description = IntentDescription(
        "接收「获取剪贴板」传入的文字、链接或图片。仅在取回内容时返回结果，请在结果有值时执行「拷贝至剪贴板」。",
        categoryName: "跨设备接力", resultValueName: "取回的内容"
    )
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresLocalDeviceAuthentication
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .background }
    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .appIntentsExtension }

    @Parameter(title: "接力方式", default: .smart) var direction: HandoffDirection
    @Parameter(title: "本机剪贴板", supportedContentTypes: [.plainText, .url, .image],
               inputConnectionBehavior: .connectToPreviousIntentResult)
    var content: IntentFile?

    static var parameterSummary: some ParameterSummary {
        Switch(\.$direction) {
            Case(.pull) { Summary("\(\.$direction)") }
            DefaultCase() { Summary("\(\.$direction) \(\.$content)") }
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile?> & ProvidesDialog {
        let initialCount = UIPasteboard.general.changeCount
        let result = try await performHandoff($direction, count: initialCount) {
            guard !UIPasteboard.general.contains(pasteboardTypes: ClipItem.protectedPasteboardTypes) else {
                throw HandoffError.protectedInput
            }
            return try content.map(Self.input)
        }
        let output: IntentFile?
        if case .received(let item, let media) = result {
            guard initialCount == UIPasteboard.general.changeCount else { throw HandoffError.stale }
            if let media {
                let type = item.mediaMimeType.flatMap { UTType(mimeType: $0) } ?? .image
                output = try Self.resultFile(media, name: item.mediaFileName ?? "image", type: type)
            } else if let text = item.text {
                output = try Self.resultFile(Data(text.utf8), name: "剪存.txt", type: .utf8PlainText)
            } else { throw HandoffError.unsupportedInput }
            await ClipNestIntentHelper.notifyStoreUpdated()
        } else { output = nil }
        return .result(value: output, dialog: try result.feedback(for: direction.mode))
    }

    /// The system rejects large inline intent results. Only the disposable export may be
    /// removed by Shortcuts. The encrypted sync history owns a separate copy.
    private static func resultFile(_ data: Data, name: String, type: UTType) throws -> IntentFile {
        guard data.count > 512 * 1024 else { return IntentFile(data: data, filename: name, type: type) }
        let url = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(type.preferredFilenameExtension ?? "data")
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        var file = IntentFile(fileURL: url, filename: name, type: type)
        file.removedOnCompletion = true
        return file
    }

    private static func input(_ file: IntentFile) throws -> HandoffInput {
        let accessing = file.fileURL?.startAccessingSecurityScopedResource() == true
        defer { if accessing { file.fileURL?.stopAccessingSecurityScopedResource() } }
        if let url = file.fileURL, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > ClipImageEncoding.maxImageBytes { throw HandoffError.inputTooLarge }
        let data = file.data
        guard !data.isEmpty else { throw HandoffError.unsupportedInput }
        guard data.count <= ClipImageEncoding.maxImageBytes else { throw HandoffError.inputTooLarge }
        let type = file.type ?? UTType(filenameExtension: (file.filename as NSString).pathExtension)
        if type?.conforms(to: .image) == true || type == nil || type == .data {
            if let image = HandoffInput.encodedImage(data, filename: file.filename) { return image }
        }
        guard type == nil || type == .data || type?.conforms(to: .plainText) == true || type == .url,
              let text = String(data: data, encoding: type == .utf16PlainText ? .utf16 : .utf8),
              !text.contains("\0"), text.prefix(7).lowercased() != "file://" else { throw HandoffError.unsupportedInput }
        return .text(text)
    }
}
