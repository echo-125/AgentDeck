import UIKit

enum ImageProcessorError: LocalizedError {
    case encodingFailed
    case payloadTooLarge(Int)

    var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return "图片 JPEG 编码失败"
        case .payloadTooLarge(let bytes):
            let mb = Double(bytes) / (1024.0 * 1024.0)
            return String(format: "图片体积 %.1f MB 超过 12 MB 上限", mb)
        }
    }
}

enum ImageProcessor {
    /// Fixes EXIF orientation, scales down so the longest edge is <= 1920px,
    /// and encodes as JPEG (quality 0.84, stepping down if needed to stay <= 12 MiB).
    static func prepareJPEGForUpload(
        image: UIImage,
        maxLongEdge: CGFloat = AgentDeckConstants.maxImageLongEdge,
        initialQuality: CGFloat = AgentDeckConstants.jpegCompressionQuality,
        maxBytes: Int = AgentDeckConstants.maxImageBytes
    ) throws -> (data: Data, width: Int, height: Int) {
        return try autoreleasepool {
            let normalized = normalizeAndResize(image: image, maxLongEdge: maxLongEdge)
            var quality = initialQuality
            guard var data = normalized.jpegData(compressionQuality: quality) else {
                throw ImageProcessorError.encodingFailed
            }
            while data.count > maxBytes && quality > 0.35 {
                quality -= 0.12
                guard let reencoded = normalized.jpegData(compressionQuality: quality) else {
                    break
                }
                data = reencoded
            }
            if data.count > maxBytes {
                throw ImageProcessorError.payloadTooLarge(data.count)
            }
            let width = Int((normalized.size.width * normalized.scale).rounded())
            let height = Int((normalized.size.height * normalized.scale).rounded())
            return (data, width, height)
        }
    }

    static func normalizeAndResize(image: UIImage, maxLongEdge: CGFloat) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let maxSide = max(pixelWidth, pixelHeight)

        let targetSize: CGSize
        if maxSide > maxLongEdge && maxSide > 0 {
            let ratio = maxLongEdge / maxSide
            targetSize = CGSize(
                width: max(1.0, (pixelWidth * ratio).rounded()),
                height: max(1.0, (pixelHeight * ratio).rounded())
            )
        } else if image.imageOrientation == .up && image.scale == 1.0 {
            return image
        } else {
            targetSize = CGSize(
                width: max(1.0, pixelWidth.rounded()),
                height: max(1.0, pixelHeight.rounded())
            )
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    /// Creates a minimal valid 1x1 JPEG for protocol probe testing.
    static func makeOnePixelTestJPEG() -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format)
        let img = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return img.jpegData(compressionQuality: 0.9)
    }
}
