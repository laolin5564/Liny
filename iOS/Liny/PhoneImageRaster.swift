import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// ImageIO runs on a worker task. Match the Mac's 2,000-pixel input edge and
/// orient before displaying or applying any normalized coordinates.
enum PhoneImageRaster {
    private static var unreadable: LinkFailure { .rejected("无法读取图片，请重新选择。") }

    static func prepare(_ data: Data, maxBytes: Int = 4_194_304) throws -> Data {
        try render(data, edits: [], maxBytes: maxBytes)
    }

    static func render(_ data: Data, edits: [PhoneImageEdit], maxBytes: Int = 4_194_304) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0, CGImageSourceGetStatus(source) == .statusComplete,
            let type = CGImageSourceGetType(source), let format = UTType(type as String), format.conforms(to: .image)
        else { throw unreadable }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let preferPNG = format != .jpeg && format != .heic && format != .heif
        guard let metadata = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
            let width = metadata[kCGImagePropertyPixelWidth] as? Int, width > 0,
            let height = metadata[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { throw unreadable }
        var edge = min(2_000, max(width, height))
        while edge > 0 && maxBytes > 0 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard var image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
            else { throw unreadable }
            for edit in edits {
                try Task.checkCancellation()
                image = try apply(edit, to: image)
            }
            if preferPNG, let png = encode(image, as: .png), png.count <= maxBytes { return png }
            var size = 0
            for quality in [0.95, 0.87, 0.78] {
                guard let jpeg = encode(image, as: .jpeg, quality: quality) else { break }
                if jpeg.count <= maxBytes { return jpeg }
                size = jpeg.count
            }
            guard size > 0 else { break }
            // Rerender from the original rather than repeatedly recompressing a JPEG.
            edge = min(edge - 1, Int(Double(edge) * sqrt(Double(maxBytes) / Double(size)) * 0.96))
        }
        throw LinkFailure.rejected("图片转换失败，请换一张图片或先裁剪。")
    }

    private static func apply(_ edit: PhoneImageEdit, to image: CGImage) throws -> CGImage {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        func pixels(_ rect: CGRect) throws -> CGRect {
            let result = rect.standardized.applying(
                CGAffineTransform(scaleX: bounds.width, y: bounds.height)
            ).intersection(bounds)
            guard !result.isNull, !result.isInfinite, result.width > 0, result.height > 0 else {
                throw LinkFailure.rejected("请在图片上拖出要标注或裁剪的范围。")
            }
            return result
        }
        switch edit {
        case .crop(let area):
            let rect = try pixels(area)
            guard let result = image.cropping(to: rect.integral) else { throw unreadable }
            return result
        case .circle(let area):
            var rect = try pixels(area)
            // CGImage cropping uses top-left coordinates. A bitmap context draws from the bottom.
            rect.origin.y = bounds.height - rect.maxY
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw unreadable }
            context.draw(image, in: bounds)
            let stroke = max(1, min(bounds.width, bounds.height) * 0.009)
            context.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.9)
            context.setLineWidth(stroke * 1.7)
            context.strokeEllipse(in: rect)
            context.setStrokeColor(red: 0.94, green: 0.12, blue: 0.13, alpha: 1)
            context.setLineWidth(stroke)
            context.strokeEllipse(in: rect)
            guard let result = context.makeImage() else { throw unreadable }
            return result
        }
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)
        else { return nil }
        var options: [CFString: Any] = [kCGImageDestinationEmbedThumbnail: false]
        if let quality { options[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
