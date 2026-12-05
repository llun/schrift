import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Maximum decoded pixel count allowed before thumbnailing/re-encoding (100 MP).
/// Accommodates 48 MP ProRAW photos while rejecting gigapixel decompression bombs.
let maximumPreparedImagePixels = 100_000_000

/// A prepared upload image: its bytes and the type they were encoded as, so the
/// caller names the file and its content type to match.
struct PreparedImageData: Equatable, Sendable {
    let data: Data
    let contentType: String
    let fileExtension: String
}

/// True when `data` sniffs as a non-SVG raster image container via ImageIO metadata.
func isNonSVGRasterImageData(_ data: Data) -> Bool {
    guard !data.isEmpty,
        let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
        let typeIdentifier = CGImageSourceGetType(source) as String?,
        let type = UTType(typeIdentifier)
    else { return false }
    return type.conforms(to: .image) && !type.conforms(to: .svg) && !type.conforms(to: .pdf)
}

/// Downscales an image (HEIC/PNG/JPEG…) to at most `maxPixelSize` on its long
/// edge and re-encodes it: PNG when it has transparent pixels, JPEG otherwise.
/// Uses ImageIO's thumbnail path so the full-resolution bitmap is never decoded
/// into memory, and bakes in the EXIF orientation so the upload displays upright
/// everywhere.
///
/// The type is not cosmetic: the backend magic-sniffs the bytes and stores the
/// attachment under an `-unsafe` key (which won't render inline) if they disagree
/// with the filename extension. Always pairing this output's `fileExtension` and
/// `contentType` keeps the two in agreement.
///
/// **Privacy:** the output is rebuilt from a bare `CGImage`, passing only the
/// compression quality to the destination — so the original photo's EXIF
/// (including **GPS coordinates**) is dropped. Never copy the source properties
/// into `CGImageDestinationAddImage`; that would silently upload geotags.
///
/// Returns nil for undecodable or oversized (> 100 MP) images.
func preparedImageData(
    from data: Data, maxPixelSize: Int = 2048, compressionQuality: Double = 0.8
) -> PreparedImageData? {
    guard !data.isEmpty, maxPixelSize > 0,
        let source = CGImageSourceCreateWithData(
            data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
        CGImageSourceGetCount(source) > 0,
        let properties = CGImageSourceCopyPropertiesAtIndex(
            source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        width > 0, height > 0, width <= maximumPreparedImagePixels / height
    else { return nil }

    let thumbnailOptions: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
        return nil
    }
    let transparent = hasTransparentPixels(image)
    let output = NSMutableData()
    guard
        let destination = CGImageDestinationCreateWithData(
            output, (transparent ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil)
    else { return nil }
    let destinationOptions: [CFString: Any] =
        transparent ? [:] : [kCGImageDestinationLossyCompressionQuality: compressionQuality]
    CGImageDestinationAddImage(destination, image, destinationOptions as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return PreparedImageData(
        data: output as Data,
        contentType: transparent ? "image/png" : "image/jpeg",
        fileExtension: transparent ? "png" : "jpg")
}

/// Whether `image` has an alpha channel with at least one pixel below fully
/// opaque. Renders into an RGBA buffer because the decoded format varies; it
/// runs on the thumbnail, so at most `maxPixelSize`² pixels are scanned.
private func hasTransparentPixels(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: return false
    default: break
    }
    let width = image.width
    let height = image.height
    guard width > 0, height > 0,
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
        let buffer = context.data
    else { return false }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let alpha = buffer.bindMemory(to: UInt8.self, capacity: width * height * 4)
    return stride(from: 3, to: width * height * 4, by: 4).contains { alpha[$0] < 255 }
}
