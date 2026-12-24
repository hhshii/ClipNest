#if canImport(CoreGraphics) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Shared JPEG encoding helpers for the apps and their extensions.
///
/// JPEG has no alpha channel, so translucent sources are composited onto white first; otherwise
/// transparent areas of PNG/TIFF clips turn black on the receiving device.
public enum ClipImageEncoding {
    /// Returns `image` unchanged when it is already opaque, otherwise a copy composited onto white.
    public static func flattenedOntoWhite(_ image: CGImage) -> CGImage {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return image
        default:
            break
        }
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
        func makeContext(_ colorSpace: CGColorSpace) -> CGContext? {
            CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        }
        var context: CGContext?
        // Keep wide-gamut RGB sources in their own space; anything else falls back to sRGB.
        if let sourceSpace = image.colorSpace, sourceSpace.model == .rgb, sourceSpace.supportsOutput {
            context = makeContext(sourceSpace)
        }
        if context == nil {
            context = CGColorSpace(name: CGColorSpace.sRGB).flatMap(makeContext)
        }
        guard let context else { return image }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(bounds)
        context.draw(image, in: bounds)
        return context.makeImage() ?? image
    }

    /// Encodes one JPEG frame, flattening transparency first.
    public static func jpegData(from image: CGImage, quality: Double, orientation: UInt32? = nil) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let orientation {
            properties[kCGImagePropertyOrientation] = orientation
        }
        CGImageDestinationAddImage(destination, flattenedOntoWhite(image), properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    #if canImport(UIKit)
    /// Redraws `image` as an opaque bitmap whose longest side is at most `maxPixelSize` **pixels**.
    ///
    /// The renderer scale is pinned to 1: the default follows the screen (3x on most iPhones), which
    /// silently triples every requested dimension and can exceed an extension's memory limit.
    public static func resized(_ image: UIImage, maxPixelSize: CGFloat) -> UIImage {
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(pixelSize.width, pixelSize.height)
        guard longest > 0 else { return image }
        let ratio = min(1.0, maxPixelSize / longest)
        let target = CGSize(
            width: max(1, (pixelSize.width * ratio).rounded(.down)),
            height: max(1, (pixelSize.height * ratio).rounded(.down))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: target))
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// Encodes `image` at full size, stepping quality and then dimensions down until it fits `maxBytes`.
    public static func jpegData(from image: UIImage, maxBytes: Int) -> Data? {
        let opaque = flattenedIfNeeded(image)
        for quality in [0.85, 0.72, 0.55, 0.35] {
            if let data = opaque.jpegData(compressionQuality: quality), data.count <= maxBytes {
                return data
            }
        }
        for maxPixelSize in [1440.0, 1080.0, 800.0, 640.0, 480.0] {
            let candidate = resized(opaque, maxPixelSize: maxPixelSize)
            for quality in [0.72, 0.55, 0.4, 0.28] {
                if let data = candidate.jpegData(compressionQuality: quality), data.count <= maxBytes {
                    return data
                }
            }
        }
        return nil
    }

    public static func thumbnailJPEGData(from image: UIImage, maxPixelSize: CGFloat = 240) -> Data? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        return resized(image, maxPixelSize: maxPixelSize).jpegData(compressionQuality: 0.65)
    }

    private static func flattenedIfNeeded(_ image: UIImage) -> UIImage {
        guard let cgImage = image.cgImage else { return image }
        let flattened = flattenedOntoWhite(cgImage)
        guard flattened !== cgImage else { return image }
        return UIImage(cgImage: flattened, scale: image.scale, orientation: image.imageOrientation)
    }
    #endif
}
#endif
