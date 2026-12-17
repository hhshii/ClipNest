import Foundation
#if canImport(Vision)
import Vision
#endif

/// On-device OCR service backed by Apple's Vision framework.
/// Extracts text from image data off the main actor so image clips can be
/// indexed by full-text search and previewed as text snippets.
public enum ImageOCRService: Sendable {
    /// Default character cap for recognized text stored on `ClipItem.text`.
    public static let defaultMaxCharacters = 4000

    /// Recognizes text from raw image bytes (PNG/JPEG/HEIC/etc.) using Apple's
    /// on-device Vision text recognizer (`.accurate`, automatic language detection
    /// with Simplified Chinese, Traditional Chinese, and English hints).
    ///
    /// Returns `nil` when Vision is unavailable, the image cannot be decoded,
    /// the task is cancelled, or no readable text is detected.
    public static func recognizeText(
        from imageData: Data,
        maxCharacters: Int = defaultMaxCharacters
    ) async -> String? {
        guard !imageData.isEmpty, maxCharacters > 0 else { return nil }
        #if canImport(Vision)
        let task = Task.detached(priority: .utility) { () -> String? in
            guard !Task.isCancelled else { return nil }
            let lines = performVisionRecognition(on: imageData)
            guard !Task.isCancelled, !lines.isEmpty else { return nil }
            return normalizeRecognizedLines(lines, maxCharacters: maxCharacters)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        #else
        return nil
        #endif
    }

    #if canImport(Vision)
    private static func performVisionRecognition(on imageData: Data) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

        let handler = VNImageRequestHandler(data: imageData, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results, !observations.isEmpty else {
            return []
        }

        var lines: [String] = []
        lines.reserveCapacity(observations.count)
        for observation in observations {
            if let candidate = observation.topCandidates(1).first?.string {
                lines.append(candidate)
            }
        }
        return lines
    }
    #endif

    /// Normalizes raw OCR lines by collapsing runs of horizontal whitespace,
    /// removing blank lines, trimming surrounding whitespace, and capping the
    /// final output to `maxCharacters`.
    static func normalizeRecognizedLines(
        _ lines: [String],
        maxCharacters: Int = defaultMaxCharacters
    ) -> String? {
        guard maxCharacters > 0 else { return nil }

        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)

        for rawLine in lines {
            let sublines = rawLine.components(separatedBy: .newlines)
            for subline in sublines {
                let collapsed = collapseHorizontalWhitespace(in: subline)
                if !collapsed.isEmpty {
                    cleanedLines.append(collapsed)
                }
            }
        }

        guard !cleanedLines.isEmpty else { return nil }
        let joined = cleanedLines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return nil }

        if joined.count <= maxCharacters {
            return joined
        }

        let capped = String(joined.prefix(maxCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return capped.isEmpty ? nil : capped
    }

    private static func collapseHorizontalWhitespace(in line: String) -> String {
        var result = ""
        result.reserveCapacity(line.count)
        var pendingSpace = false

        for scalar in line.unicodeScalars {
            if CharacterSet.whitespaces.contains(scalar) {
                if !result.isEmpty {
                    pendingSpace = true
                }
            } else {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
