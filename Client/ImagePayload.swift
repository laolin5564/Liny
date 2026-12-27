import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Runs off the main thread. ImageIO can downsample during decoding instead of
/// expanding a full-resolution HEIC or Retina screenshot into an NSImage.
enum ImagePayload {
    private static let maxEdge = 2_000
    private static let maxBytes = 5_000_000

    enum Failure: LocalizedError {
        case unreadable, conversion
        var errorDescription: String? {
            switch self {
            case .unreadable: return "无法读取图片，请检查文件是否完整。"
            case .conversion: return "图片转换失败，请尝试 PNG 或 JPEG 格式。"
            }
        }
    }

    static func prepare(_ data: Data) throws -> (data: Data, ext: String) {
        let noCache = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, noCache),
            CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete,
            let identifier = CGImageSourceGetType(source),
            let type = UTType(identifier as String), type.conforms(to: .image)
        else {
            throw Failure.unreadable
        }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, noCache) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
            let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else {
            throw Failure.unreadable
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let dimension = max(width, height)
        if dimension <= maxEdge, data.count <= maxBytes, orientation == 1,
            type == .png || type == .jpeg, CGImageSourceGetStatusAtIndex(source, index) == .statusComplete
        {
            // Do not re-compress normal screenshots and camera files.
            return (data, type == .png ? "png" : "jpg")
        }

        var edge = min(maxEdge, dimension)
        let preferLossless = type != .jpeg && type != .heic && type != .heif
        while edge > 0 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
                throw Failure.unreadable
            }
            var size = 0
            if preferLossless, let png = encode(image, .png) {
                if let data = png.data { return (data, "png") }
                size = png.count
            }
            if let opaque = opaqueImage(image) {
                for quality in [0.95, 0.9, 0.82] {
                    guard let jpg = encode(opaque, .jpeg, quality: quality) else { break }
                    if let data = jpg.data { return (data, "jpg") }
                    size = jpg.count
                }
            }
            if size == 0, let png = encode(image, .png) {
                if let data = png.data { return (data, "png") }
                size = png.count
            }
            guard size > 0 else { throw Failure.conversion }
            // Re-render from the source, never a previous lossy rendition. A
            // transparent screenshot stays transparent even if it is very large.
            let scale = sqrt(Double(maxBytes) / Double(size)) * 0.98
            edge = min(edge - 1, Int(Double(edge) * scale))
        }
        throw Failure.conversion
    }

    private static func encode(
        _ image: CGImage, _ type: UTType, quality: Double? = nil
    ) -> (count: Int, data: Data?)? {
        autoreleasepool {
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else {
                return nil
            }
            var options: [CFString: Any] = [kCGImageDestinationEmbedThumbnail: false]
            if let quality { options[kCGImageDestinationLossyCompressionQuality] = quality }
            CGImageDestinationAddImage(destination, image, options as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            // Only the byte count is needed to retry. Avoid copying a rejected
            // NSMutableData into Data and drain ImageIO temporaries between attempts.
            let count = bytes.length
            return (count, count <= maxBytes ? bytes as Data : nil)
        }
    }

    /// macOS may supply screen captures with an unused alpha channel. Only
    /// consider JPEG when every pixel is actually opaque.
    private static func opaqueImage(_ image: CGImage) -> CGImage? {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return image
        default: break
        }
        let w = image.width
        let h = image.height
        let order = CGBitmapInfo.byteOrder32Big.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: space, bitmapInfo: order | CGImageAlphaInfo.premultipliedLast.rawValue),
            let pixels = context.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for offset in stride(from: 3, to: w * h * 4, by: 4) where pixels[offset] != 255 { return nil }
        guard let provider = context.makeImage()?.dataProvider else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: order | CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
