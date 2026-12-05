import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Maximum decoded pixel count allowed before thumbnailing/re-encoding (100 MP).
/// Accommodates 48 MP ProRAW photos while rejecting gigapixel decompression bombs.
let maximumPreparedImagePixels = 100_000_000

/// A lossless PNG above this size is re-encoded as JPEG instead: a see-through
/// photo can otherwise exceed the server's 10 MB upload default.
let maximumPNGBytes = 8 * 1024 * 1024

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
/// A PNG larger than `pngByteLimit` falls back to JPEG, since lossless PNG has
/// no size bound.
/// Uses ImageIO's thumbnail path so the full-resolution bitmap is never decoded
/// into memory, and bakes in the EXIF orientation so the upload displays upright
/// everywhere.
///
/// The type is not cosmetic: the backend magic-sniffs the bytes and stores the
/// attachment under an `-unsafe` key (which won't render inline) if they disagree
/// with the filename extension. Always pairing this output's `fileExtension` and
/// `contentType` keeps the two in agreement.
///
/// **Privacy:** the output is rebuilt from a bare `CGImage`, passing no source
/// properties to the destination (only the JPEG quality) — so the original photo's EXIF
/// (including **GPS coordinates**) is dropped. Never copy the source properties
/// into `CGImageDestinationAddImage`; that would silently upload geotags.
///
/// Returns nil for undecodable or oversized (> 100 MP) images.
func preparedImageData(
    from data: Data, maxPixelSize: Int = 2048, compressionQuality: Double = 0.8,
    pngByteLimit: Int = maximumPNGBytes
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
    if transparent,
        let png = encodedImageData(image, as: .png, options: [:]),
        png.count <= pngByteLimit
    {
        return PreparedImageData(data: png, contentType: "image/png", fileExtension: "png")
    }
    // shortcut: a large see-through image loses its transparency; revisit once uploads stream from disk / the cap is raised.
    guard
        let jpeg = encodedImageData(
            image, as: .jpeg, options: [kCGImageDestinationLossyCompressionQuality: compressionQuality])
    else { return nil }
    return PreparedImageData(data: jpeg, contentType: "image/jpeg", fileExtension: "jpg")
}

/// Encodes `image` as `type`, passing only `options` to the destination so no
/// source metadata (EXIF/GPS) is carried over.
private func encodedImageData(_ image: CGImage, as type: UTType, options: [CFString: Any]) -> Data? {
    let output = NSMutableData()
    guard
        let destination = CGImageDestinationCreateWithData(
            output, type.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, image, options as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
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
