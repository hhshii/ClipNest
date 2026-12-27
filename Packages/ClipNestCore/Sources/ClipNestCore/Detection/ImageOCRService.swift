import Foundation
#if canImport(Vision)
import Vision
#endif

public enum ImageOCRService: Sendable {
    public static let defaultMaxCharacters = 4000

    public static func recognizeText(from imageData: Data, maxCharacters: Int = defaultMaxCharacters) async -> String? {
        guard !imageData.isEmpty, maxCharacters > 0 else { return nil }
        #if canImport(Vision)
        let task = Task.detached(priority: .utility) { () -> String? in
            guard !Task.isCancelled else { return nil }
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate; req.usesLanguageCorrection = true
            req.automaticallyDetectsLanguage = true; req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            let handler = VNImageRequestHandler(data: imageData, options: [:])
            guard (try? handler.perform([req])) != nil, !Task.isCancelled, let obs = req.results, !obs.isEmpty else { return nil }
            let lines = obs.compactMap { $0.topCandidates(1).first?.string }
            return lines.isEmpty ? nil : normalizeRecognizedLines(lines, maxCharacters: maxCharacters)
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        #else
        return nil
        #endif
    }

    static func normalizeRecognizedLines(_ lines: [String], maxCharacters: Int = defaultMaxCharacters) -> String? {
        guard maxCharacters > 0 else { return nil }
        var cleaned: [String] = []
        for raw in lines {
            for sub in raw.components(separatedBy: .newlines) {
                var out = "", pending = false
                for s in sub.unicodeScalars {
                    if CharacterSet.whitespaces.contains(s) { if !out.isEmpty { pending = true } }
                    else { if pending { out.append(" "); pending = false }; out.unicodeScalars.append(s) }
                }
                if !out.isEmpty { cleaned.append(out) }
            }
        }
        let joined = cleaned.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }
        if joined.count <= maxCharacters { return joined }
        let capped = String(joined.prefix(maxCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
        return capped.isEmpty ? nil : capped
    }
}
