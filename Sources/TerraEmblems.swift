import Compression
import CoreGraphics
import Foundation

/// The Terra nation and city emblems (`Resources/WorldMap/TerraEmblems.bin`,
/// from the Arknights Wiki's files, credited in CREDITS.md with
/// `Emblems-SOURCES.json`): one alpha plane per sector and city, cropped to
/// its alpha box inside the sources' square frame, each its own xz stream
/// (LZMA2: smaller than DEFLATE for a few ms more on the loader), as the generator (`scripts/generate-terra-map.py`, which
/// documents the layout) packed them.
/// The sources are white, so the alpha is the whole emblem; the label's hard
/// shadow and the country view's grey are drawn from it. Immutable, so the
/// loader, the main thread and the paint worker share it without copies.
/// Loaded with the map by `TerraSurfaceData.load()` and released with it.
struct TerraEmblems {
    static let resourcePath = "WorldMap/TerraEmblems.bin"
    static let magic = Data("EHUDTEM2".utf8)
    static let maximumBytes = 1024 * 1024
    private static let maximumSide = 1024

    /// One emblem: its mask (8-bit grey acting as alpha, row 0 at the top)
    /// and the mask's box inside the `side` × `side` frame, in frame px.
    struct Emblem {
        let id: String
        let mask: CGImage
        let box: CGRect
        let side: CGFloat

        /// Where the mask lands when the whole frame square is drawn over `frame`.
        func maskRect(in frame: CGRect) -> CGRect {
            let k = frame.width / side
            return CGRect(x: frame.minX + box.minX * k, y: frame.minY + box.minY * k, width: box.width * k, height: box.height * k)
        }

        /// Clips a y-down context (`TerraOutlinePainter.context(for:density:)`)
        /// to the emblem drawn over `frame`, the whole frame square. Wrap it in
        /// `saveGState` / `restoreGState`.
        func clip(_ ctx: CGContext, frame: CGRect) {
            let rect = maskRect(in: frame)
            ctx.interpolationQuality = .high
            // A mask's first row lands at the rect's maxY in user space: flip about the rect so it lands at the top.
            ctx.translateBy(x: 0, y: rect.minY + rect.maxY); ctx.scaleBy(x: 1, y: -1)
            ctx.clip(to: rect, mask: mask)
            ctx.scaleBy(x: 1, y: -1); ctx.translateBy(x: 0, y: -(rect.minY + rect.maxY))
        }
    }

    let side: Int
    private let emblems: [String: Emblem]

    func emblem(_ id: String) -> Emblem? { emblems[id] }
    var ids: Set<String> { Set(emblems.keys) }
    /// Bytes of the decoded masks.
    var byteCount: Int { emblems.values.reduce(0) { $0 + $1.mask.bytesPerRow * $1.mask.height } }

    /// Reads and checks the bundled file against the map's sectors and cities. Call off the main thread.
    static func load(map: TerraMap) throws -> TerraEmblems {
        try TerraEmblems(data: WorldMapBinaryReader.bundledData(resourcePath, bytes: magic.count...maximumBytes), map: map)
    }

    init(data: Data, map: TerraMap) throws {
        let invalid = WorldMapResourceError.invalidData
        guard (Self.magic.count...Self.maximumBytes).contains(data.count), data.prefix(Self.magic.count) == Self.magic else { throw invalid }
        var reader = WorldMapBinaryReader(data: data, offset: Self.magic.count, failure: invalid)
        side = Int(try reader.uint16())
        let count = Int(try reader.byte())
        let wanted = Set(map.sectors.map(\.id) + map.cities.map(\.id))
        guard (1...Self.maximumSide).contains(side), count == wanted.count else { throw invalid }
        var emblems: [String: Emblem] = [:]
        for _ in 0..<count {
            let id = try reader.string(length: Int(try reader.byte()), maximum: TerraMap.maximumIdentifierLength)
            let x = Int(try reader.uint16()), y = Int(try reader.uint16())
            let width = Int(try reader.uint16()), height = Int(try reader.uint16())
            let packedLength = Int(try reader.uint32())
            guard wanted.contains(id), emblems[id] == nil, width > 0, height > 0, x + width <= side, y + height <= side,
                  packedLength > 0, packedLength <= data.count - reader.offset else { throw invalid }
            let start = data.startIndex + reader.offset
            guard let plane = WorldMapBinaryReader.decompress(data[start..<(start + packedLength)], count: width * height, algorithm: COMPRESSION_LZMA),
                  let provider = CGDataProvider(data: Data(plane) as CFData),
                  let mask = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                                     space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                                     provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw invalid }
            reader.offset += packedLength
            emblems[id] = Emblem(id: id, mask: mask, box: CGRect(x: x, y: y, width: width, height: height), side: CGFloat(side))
        }
        guard reader.offset == data.count else { throw invalid }
        self.emblems = emblems
    }
}

/// A nation or city label's emblem picture (the demo's baked label set): the
/// emblem in white over its black silhouette moved down-left, both scaled
/// with the emblem's box, the picture cropped to what they cover. Painted on
/// the maps' paint worker with the pins' plates (`TerraSurface` starts the job).
enum TerraLabelEmblem {
    /// What a picture shows: the emblem, its box's side (box px), the
    /// backing scale and its ink.
    struct Look: Hashable {
        let id: String
        let side: CGFloat
        let scale: CGFloat
        let ink: Ink
    }

    /// The emblem white over its black silhouette; `dark` inverted (the
    /// demo's `filter:invert(1)` on the country view's light well), black
    /// over a white silhouette; `locked` a locked sector's label, in
    /// `MapOperationPalette.lockedLabelInk` over the black silhouette.
    enum Ink: Hashable {
        case white, dark, locked
    }

    /// The silhouette's and the emblem's frames in the emblem's box (box px), each the whole frame square, with their colours.
    private static func layers(_ look: Look) -> [(frame: CGRect, colour: CGColor)] {
        typealias L = MapOperationMetric.Label
        let art = L.emblemArt
        let (shadow, emblem): (CGColor, CGColor)
        switch look.ink {
        case .white: (shadow, emblem) = (HUDColor.black(1), HUDColor.white(1))
        case .dark: (shadow, emblem) = (HUDColor.white(1), HUDColor.black(1))
        case .locked: (shadow, emblem) = (HUDColor.black(1), MapOperationPalette.lockedLabelInk)
        }
        return [(L.emblemShadow, shadow), (art.origin, emblem)].map { origin, colour in
            (CGRect(x: origin.x * look.side, y: origin.y * look.side, width: art.width * look.side, height: art.height * look.side), colour)
        }
    }

    /// The picture's rect in the emblem's box (box px): what the emblem and its silhouette cover.
    static func pictureRect(_ look: Look, emblem: TerraEmblems.Emblem) -> CGRect {
        layers(look).reduce(CGRect.null) { $0.union(emblem.maskRect(in: $1.frame)) }
    }

    /// Paints the picture (any thread), its rect `pictureRect`; nil when out of memory.
    static func picture(_ look: Look, emblem: TerraEmblems.Emblem) -> TerraMarkPicture? {
        let rect = pictureRect(look, emblem: emblem)
        guard let ctx = TerraOutlinePainter.context(for: rect, density: look.scale) else { return nil }
        for (frame, colour) in layers(look) {
            ctx.saveGState()
            emblem.clip(ctx, frame: frame)
            ctx.setFillColor(colour); ctx.fill(frame)
            ctx.restoreGState()
        }
        return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
    }
}
