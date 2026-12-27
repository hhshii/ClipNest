@testable import ClipNestCore
import Foundation
import Testing
#if canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
#endif

struct ImageOCRServiceTests {
    @Test
    func emptyAndInvalidDataReturnNil() async {
        let emptyResult = await ImageOCRService.recognizeText(from: Data())
        #expect(emptyResult == nil)

        let garbage = Data("not-an-image-payload".utf8)
        let invalidResult = await ImageOCRService.recognizeText(from: garbage)
        #expect(invalidResult == nil)
    }

    @Test
    func normalizesWhitespaceAndCapsLength() {
        let lines = [
            "   Hello\t\tWorld   ",
            "   ",
            "\n  ClipNest   OCR  \n\n  Line   Two ",
        ]
        let normalized = ImageOCRService.normalizeRecognizedLines(lines)
        #expect(normalized == "Hello World\nClipNest OCR\nLine Two")

        let capped = ImageOCRService.normalizeRecognizedLines(lines, maxCharacters: 11)
        #expect(capped == "Hello World")

        let onlyWhitespace = ImageOCRService.normalizeRecognizedLines(["   ", "\t\n"])
        #expect(onlyWhitespace == nil)
    }

    #if canImport(Vision) && canImport(CoreGraphics) && canImport(CoreText) && canImport(ImageIO)
    @Test
    func recognizesRenderedTextImage() async throws {
        let pngData = try renderTextPNG(
            lines: ["CLIPNEST OCR 2026", "HELLO WORLD"],
            width: 900,
            height: 280
        )

        let recognized = await ImageOCRService.recognizeText(from: pngData)
        let unwrapped = try #require(recognized)
        let upper = unwrapped.uppercased()
        #expect(upper.contains("CLIPNEST"))
        #expect(upper.contains("2026"))
        #expect(upper.contains("HELLO"))
        #expect(upper.contains("WORLD"))
    }

    @Test
    func capsRecognizedOutputToMaxCharacters() async throws {
        let pngData = try renderTextPNG(
            lines: ["CLIPNEST OCR 2026", "HELLO WORLD"],
            width: 900,
            height: 280
        )

        let capped = await ImageOCRService.recognizeText(from: pngData, maxCharacters: 8)
        let unwrapped = try #require(capped)
        #expect(!unwrapped.isEmpty)
        #expect(unwrapped.count <= 8)
    }

    @Test
    func blankImageReturnsNil() async throws {
        let pngData = try renderTextPNG(lines: [], width: 320, height: 120)
        let recognized = await ImageOCRService.recognizeText(from: pngData)
        #expect(recognized == nil)
    }

    @Test("A stale thumbnail result cannot replace a newer revision or resurrect an evicted slot")
    @MainActor
    func thumbnailRevisions() async throws {
        let media = MediaFileStore(baseDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: media.baseDirectory) }
        let png = try renderTextPNG(lines: [], width: 320, height: 120)
        let name = try media.save(data: png, id: UUID(), fileExtension: "png")
        let cache = ClipThumbnailCache<CGImage>(maxPixelSize: 80, count: 10) { slot, image in slot.image = image }
        var item = ClipItem(kind: .image, thumbnailData: Data([0]), localMediaFileName: name,
                            contentHash: "first", originDeviceID: "d", originDeviceName: "Mac")
        let first = cache.slot(for: item, store: media)
        #expect(cache.slot(for: item, store: media) === first)
        item.contentHash = "next"
        let second = cache.slot(for: item, store: media)
        #expect(first !== second)
        cache.remove(item)
        let deadline = ContinuousClock.now + .seconds(5)
        while (first.image == nil || second.image == nil) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(first.image?.width == 80)
        #expect(second.image?.height == 30)
        #expect(cache.cachedImage(for: item) == nil)
    }

    private func renderTextPNG(lines: [String], width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }

        // Fill solid white background for crisp high-contrast OCR.
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 56, nil)
        let textColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor,
        ]

        context.textMatrix = .identity
        let lineSpacing: CGFloat = 86
        let startY = CGFloat(height) - 96

        for (index, text) in lines.enumerated() {
            let attrString = CFAttributedStringCreate(
                kCFAllocatorDefault,
                text as CFString,
                attributes as CFDictionary
            )!
            let ctLine = CTLineCreateWithAttributedString(attrString)
            context.textPosition = CGPoint(x: 48, y: startY - CGFloat(index) * lineSpacing)
            CTLineDraw(ctLine, context)
        }

        guard let cgImage = context.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data as Data
    }
    #endif
}
