import AppKit
import CryptoKit
import ImageIO

/// Display > Pointer: the picture of the HUD's pointer. The drawn pointer and the
/// hidden hardware cursor under it both show it; text, resize, grab and drag
/// cursors still take over where they always did
enum HUDPointerStyle: String, CaseIterable {
    case endfield, prts, custom

    var title: String {
        switch self {
        case .endfield: return HUDApplicationIcon.endfield.title
        case .prts: return L10n.text("PRTS", "PRTS")
        case .custom: return HUDCenterLogo.custom.title
        }
    }

    /// This choice's picture and click point. Custom reads `revision` from `store`
    /// and clicks at `clickPoint` (fractions of its width and height from its
    /// top-left corner); it throws when that picture no longer loads. Main thread only
    func art(revision: String?, clickPoint: CGPoint, store: HUDCenterLogoStore = .pointer) throws -> HUDPointerArt {
        switch self {
        case .endfield: return try .endfield()
        case .prts: return try .prts()
        case .custom: return HUDPointerArt(image: try HUDPointerArt.customImage(revision: revision, store: store), clickPoint: clickPoint)
        }
    }
}

/// A pointer picture and its click point, in the picture's pixels (the click point
/// from its top-left corner). The HUD draws every picture at its own pixel size
/// over the window's backing scale, as it always drew the Endfield pointer
struct HUDPointerArt {
    let image: CGImage
    let hotspotPixels: CGPoint

    init(image: CGImage, hotspotPixels: CGPoint) {
        self.image = image; self.hotspotPixels = hotspotPixels
    }

    /// `image` clicking at `clickPoint`, fractions of its width and height from its
    /// top-left corner. 1 lands on the last pixel: a cursor's click point lies inside its picture
    init(image: CGImage, clickPoint: CGPoint) {
        func pixel(_ fraction: CGFloat, _ size: Int) -> CGFloat {
            CGFloat(min(size - 1, Int((min(1, max(0, fraction)) * CGFloat(size)).rounded(.down))))
        }
        self.init(image: image, hotspotPixels: CGPoint(x: pixel(clickPoint.x, image.width), y: pixel(clickPoint.y, image.height)))
    }

    /// The original PlayerSettings pointer: the game's bitmap and hotspot, checked against its manifest
    static func endfield() throws -> HUDPointerArt { try endfieldResult.get() }

    private static let endfieldResult = Result { () throws -> HUDPointerArt in
        guard let cursorURL = HUDResources.url(for: "WatchSource/Cursor/player-default-icon_mouse.png"),
              let image = NSImage(contentsOf: cursorURL),
              let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let cursorManifestURL = HUDResources.url(for: "WatchSource/Cursor/player-default.json") else {
            throw HUDSourceError.invalid("Missing original Watch cursor resource")
        }
        let cursorManifest = try HUDSourceJSON.decoder().decode(HUDSourceJSONValue.self,
            from: Data(contentsOf: cursorManifestURL))
        guard bitmap.width == Int(cursorManifest["width"].float()),
              bitmap.height == Int(cursorManifest["height"].float()),
              let hotspot = cursorManifest["typed_prefix_fields"].array.first(where: { $0["name"].string == "cursorHotspot" }),
              let hotspotX = hotspot["value"]["x"].number,
              let hotspotY = hotspot["value"]["y"].number else {
            throw HUDSourceError.invalid("Invalid original Watch cursor manifest")
        }
        return HUDPointerArt(image: bitmap, hotspotPixels: CGPoint(x: hotspotX, y: hotspotY))
    }

    /// The user-supplied PRTS pointer, bundled byte for byte beside its manifest. Scaled
    /// once by the manifest's draw scale (the owner allowed 2 to 3 times the Endfield
    /// pointer), then drawn at that pixel size as Endfield is; never tinted
    static func prts() throws -> HUDPointerArt { try prtsResult.get() }

    private static let prtsResult = Result { try prts(in: HUDResources.url(for: "AppIconSources/Pointers")) }

    /// prts.png in `folder`, checked against prts.json beside it: the PNG's SHA-256,
    /// its pixel size and a click point inside it. The picture and its click point are
    /// then scaled by the manifest's draw scale
    static func prts(in folder: URL?) throws -> HUDPointerArt {
        struct Manifest: Decodable {
            struct Pixel: Decodable { let x: Int, y: Int }
            let width: Int, height: Int, hotspot: Pixel, drawScale: CGFloat, pngSHA256: String
            enum CodingKeys: String, CodingKey { case width, height, hotspot, drawScale = "draw_scale", pngSHA256 = "png_sha256" }
        }
        guard let folder,
              let manifest = try? JSONDecoder().decode(Manifest.self, from: Data(contentsOf: folder.appendingPathComponent("prts.json"))),
              let png = try? Data(contentsOf: folder.appendingPathComponent("prts.png")) else {
            throw HUDSourceError.invalid("Missing PRTS pointer resource")
        }
        guard SHA256.hash(data: png).map({ String(format: "%02x", $0) }).joined() == manifest.pngSHA256 else {
            throw HUDSourceError.invalid("PRTS pointer picture differs from its manifest")
        }
        guard let source = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == manifest.width, image.height == manifest.height,
              (0..<image.width).contains(manifest.hotspot.x), (0..<image.height).contains(manifest.hotspot.y),
              manifest.drawScale > 0,
              let drawn = HUDMenu.Icon.raster(image, fitting: CGSize(width: CGFloat(image.width) * manifest.drawScale,
                                                                     height: CGFloat(image.height) * manifest.drawScale), scale: 1) else {
            throw HUDSourceError.invalid("Invalid PRTS pointer manifest")
        }
        // The click point stays on the tip, on a whole pixel as Endfield's and a custom picture's are
        return HUDPointerArt(image: drawn, hotspotPixels: CGPoint(
            x: (CGFloat(manifest.hotspot.x * drawn.width) / CGFloat(image.width)).rounded(),
            y: (CGFloat(manifest.hotspot.y * drawn.height) / CGFloat(image.height)).rounded()))
    }

    /// A custom picture with its see-through margins trimmed, fitted into `box`
    /// (pixels) with its ratio kept; nil when nothing in it shows
    static func fitted(_ source: CGImage, into box: CGSize) -> CGImage? {
        HUDCenterLogoPresentation.visibleArtwork(source).flatMap { HUDMenu.Icon.raster($0, fitting: box, scale: 1) }
    }

    /// The last custom picture fitted into the Endfield pointer's box, by store and
    /// revision: dragging the click point only moves the click point
    private static var fittedCustom: (store: ObjectIdentifier, revision: String, image: CGImage)?

    fileprivate static func customImage(revision: String?, store: HUDCenterLogoStore) throws -> CGImage {
        precondition(Thread.isMainThread)
        if let cached = fittedCustom, cached.store == ObjectIdentifier(store), cached.revision == revision { return cached.image }
        let box = try endfield().image
        guard let revision, let source = store.image(revision: revision),
              let image = fitted(source, into: CGSize(width: box.width, height: box.height)) else {
            throw HUDSourceError.invalid("Custom pointer picture unavailable")
        }
        fittedCustom = (ObjectIdentifier(store), revision, image)
        return image
    }
}
