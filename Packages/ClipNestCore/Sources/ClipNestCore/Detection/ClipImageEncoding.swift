#if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

public enum ClipImageEncoding {
    public static let maxImageBytes = 25 * 1024 * 1024

    /// Use the encoded type, even when a peer supplied an inaccurate MIME type or file extension.
    public static func pasteboardType(for data: Data) -> UTType? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .image) else { return nil }
        return type
    }

    /// Keep the original PNG (including alpha) or JPEG. Only the preview needs decoding.
    public static func originalImage(_ data: Data, fileName: String, maxBytes: Int = maxImageBytes) -> (data: Data, thumbnail: Data?, fileName: String, mimeType: String)? {
        guard !data.isEmpty, data.count <= maxBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type == .png || type == .jpeg,
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height,
              let preview = thumbnail(from: source, maxPixelSize: 240) else { return nil }
        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let ext = type == .png ? "png" : "jpg"
        let name = "\(stem.isEmpty ? "image" : stem).\(ext)"
        return (data, jpegData(from: preview, quality: 0.65), name, type == .png ? "image/png" : "image/jpeg")
    }

    public static func thumbnail(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
    }

    public static func thumbnail(from url: URL, maxPixelSize: Int) -> CGImage? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { thumbnail(from: $0, maxPixelSize: maxPixelSize) }
    }

    static func thumbnail(from data: Data, maxPixelSize: Int) -> CGImage? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
            .flatMap { thumbnail(from: $0, maxPixelSize: maxPixelSize) }
    }

    public static func videoThumbnail(for url: URL) async -> Data? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true; gen.maximumSize = CGSize(width: 320, height: 320)
        guard let frame = try? await gen.image(at: CMTime(seconds: 0.2, preferredTimescale: 600)).image else { return nil }
        return jpegData(from: frame, quality: 0.65)
    }

    public static func flattenedOntoWhite(_ image: CGImage) -> CGImage {
        switch image.alphaInfo { case .none, .noneSkipFirst, .noneSkipLast: return image; default: break }
        let info = CGImageAlphaInfo.noneSkipLast.rawValue
        func ctx(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
        }
        let preferred = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? ctx($0) : nil }
        guard let context = preferred ?? CGColorSpace(name: CGColorSpace.sRGB).flatMap(ctx) else { return image }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); context.fill(bounds); context.draw(image, in: bounds)
        return context.makeImage() ?? image
    }

    public static func jpegData(from image: CGImage, quality: Double, orientation: UInt32? = nil) -> Data? {
        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let orientation { props[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, flattenedOntoWhite(image), props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? (output as Data) : nil
    }

    #if canImport(UIKit)
    public static func resized(_ image: UIImage, maxPixelSize: CGFloat) -> UIImage {
        let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(px.width, px.height)
        guard longest > 0 else { return image }
        let ratio = min(1.0, maxPixelSize / longest)
        let target = CGSize(width: max(1, (px.width * ratio).rounded(.down)), height: max(1, (px.height * ratio).rounded(.down)))
        let fmt = UIGraphicsImageRendererFormat(); fmt.scale = 1; fmt.opaque = true
        return UIGraphicsImageRenderer(size: target, format: fmt).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: target)); image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    public static func jpegData(from image: UIImage, maxBytes: Int) -> Data? {
        let opaque: UIImage = {
            guard let cg = image.cgImage else { return image }
            let flat = flattenedOntoWhite(cg)
            return flat === cg ? image : UIImage(cgImage: flat, scale: image.scale, orientation: image.imageOrientation)
        }()
        for q in [0.85, 0.72, 0.55, 0.35] { if let d = opaque.jpegData(compressionQuality: q), d.count <= maxBytes { return d } }
        for maxPx in [1440.0, 1080.0, 800.0, 640.0, 480.0] {
            let c = resized(opaque, maxPixelSize: maxPx)
            for q in [0.72, 0.55, 0.4, 0.28] { if let d = c.jpegData(compressionQuality: q), d.count <= maxBytes { return d } }
        }
        return nil
    }

    public static func thumbnailJPEGData(from image: UIImage, maxPixelSize: CGFloat = 240) -> Data? {
        image.size.width > 0 && image.size.height > 0 ? resized(image, maxPixelSize: maxPixelSize).jpegData(compressionQuality: 0.65) : nil
    }
    #endif
}

@MainActor
public final class ClipThumbnailCache<Image: AnyObject> {
    @Observable public final class Slot { public var image: Image? }
    private let slots = NSCache<NSString, Slot>(), maxPixelSize: Int, display: (Slot, CGImage) -> Void

    public init(maxPixelSize: Int, count: Int, display: @escaping (Slot, CGImage) -> Void) {
        self.maxPixelSize = maxPixelSize; self.display = display; slots.countLimit = count
    }

    private func key(for item: ClipItem) -> NSString {
        "\(item.id)|\(item.contentHash)|\(item.localMediaFileName ?? "")|\(item.thumbnailData?.count ?? 0)" as NSString
    }

    public func cachedImage(for item: ClipItem) -> Image? { slots.object(forKey: key(for: item))?.image }
    public func remove(_ item: ClipItem) { slots.removeObject(forKey: key(for: item)) }

    public func slot(for item: ClipItem, store: MediaFileStore) -> Slot {
        let k = key(for: item)
        if let existing = slots.object(forKey: k) { return existing }
        let slot = Slot()
        let thumb = item.thumbnailData, localName = item.kind == .image ? item.localMediaFileName : nil, payload = item.kind == .image ? item.payloadData : nil
        guard thumb != nil || localName != nil || payload != nil else { return slot }
        slots.setObject(slot, forKey: k)
        let size = maxPixelSize
        Task { [weak self] in
            let image = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                if let thumb, let img = ClipImageEncoding.thumbnail(from: thumb, maxPixelSize: size) { return img }
                if let localName, let url = store.validatedURL(for: localName), let img = ClipImageEncoding.thumbnail(from: url, maxPixelSize: size) { return img }
                return payload.flatMap { ClipImageEncoding.thumbnail(from: $0, maxPixelSize: size) }
            }.value
            guard let self else { return }
            if let image { display(slot, image) } else if slots.object(forKey: k) === slot { slots.removeObject(forKey: k) }
        }
        return slot
    }
}
#endif
