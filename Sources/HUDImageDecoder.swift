import CoreGraphics
import Foundation
import ImageIO

/// The shared Data → CGImage decode (made from the Terra relief's decoder):
/// the declared size is read and checked before anything is decoded, since a
/// byte cap does not bound the decoded size of a damaged or swapped file. After
/// the property read, `CGImageSourceCreateImageAtIndex` would return a lazy
/// image that decodes on first draw; a thumbnail with
/// `kCGImageSourceShouldCacheImmediately` decodes here instead, as in
/// `ClipboardStore` and `HypergryphAvatarLoader`. Every call decodes completely
/// on the calling queue, which must not be the main thread.
enum HUDImageDecoder {
    /// An image whose longest side is at most `maximumPixelSize` (smaller
    /// images keep their size; the aspect is kept), or nil when the data is no
    /// image, declares no size, or declares more than `maximumPixels`.
    static func decode(_ data: Data, maximumPixelSize: Int, maximumPixels: Int) -> CGImage? {
        guard maximumPixelSize > 0, maximumPixels > 0 else { return nil }
        return decode(data) { width, height in
            guard width <= maximumPixels / height else { return nil }
            return min(maximumPixelSize, max(width, height))
        }
    }

    /// An image that declares exactly `width` × `height` and decodes at that
    /// size, or nil.
    static func decode(_ data: Data, width: Int, height: Int) -> CGImage? {
        guard let image = decode(data, accepting: { $0 == width && $1 == height ? max(width, height) : nil }),
              image.width == width, image.height == height else { return nil }
        return image
    }

    /// Whether this Mac's ImageIO reads the type (a uniform type identifier,
    /// for example "org.webmproject.webp", which ImageIO reads from macOS 11).
    static func canDecode(_ typeIdentifier: String) -> Bool {
        (CGImageSourceCopyTypeIdentifiers() as? [String])?.contains(typeIdentifier) ?? false
    }

    /// `accepting` gets the declared width and height (both above zero) and
    /// returns the longest side to decode at, or nil to refuse the image.
    private static func decode(_ data: Data, accepting: (Int, Int) -> Int?) -> CGImage? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, let side = accepting(width, height), side > 0 else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }
}
