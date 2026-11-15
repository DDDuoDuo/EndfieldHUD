import Foundation
import CoreGraphics
import ImageIO

enum TerraSectorKind: UInt8 {
    case land = 0
    /// Undersea (Aegir): an oval of open sea with lattice points instead of hexagons.
    case sea = 1
}

struct TerraColour: Equatable {
    let red: UInt8, green: UInt8, blue: UInt8
    /// 0xRRGGBB, as `HUDColor.rgb` takes it.
    var hex: UInt32 { UInt32(red) << 16 | UInt32(green) << 8 | UInt32(blue) }
}

struct TerraOval: Equatable {
    let centre: CGPoint
    let radii: CGSize
}

/// One sector of the Terra map. Positions are world units (`TerraMap.worldSize`).
struct TerraSector {
    let id: String
    /// The short code from the prepared data (`VIC`, `AEG`). Tags show it with
    /// `_SECTOR`, or `_UNDERSEA` for `kind == .sea` (`VIC_SECTOR`,
    /// `AEG_UNDERSEA`), as the demo builds them.
    let code: String
    let kind: TerraSectorKind
    /// Nation colour: map content, never the theme colour.
    let colour: TerraColour
    let label: CGPoint
    let cost: Int
    /// Bit `n` is set when this sector borders sector `n`.
    let neighbours: UInt32
    /// The sector's own cell nearest its centre, where the player marker stands.
    let home: CGPoint
    let oval: TerraOval?
    /// Indices into `TerraMap.cells`, built at load.
    let cells: [Int]
    /// The cells' hexagons (centres widened by the cell radius).
    let bounds: CGRect
    let centroid: CGPoint
    var cellCount: Int { cells.count }
}

struct TerraCity {
    let id: String
    /// Index into `TerraMap.sectors`: the nation it opens.
    let sector: Int
    let position: CGPoint
}

struct TerraPlace {
    let id: String
    let position: CGPoint
}

enum TerraCellKind: Equatable {
    case sector(Int)
    case land, ice, unknown, foehn

    var sectorIndex: Int? {
        if case .sector(let index) = self { return index }
        return nil
    }
}

struct TerraCell {
    /// Stable ID issued by the generator and never reused. Saves refer to cells only by it.
    let id: UInt32
    let position: CGPoint
    let kind: TerraCellKind
    /// Indices into `TerraMap.wildRules`: wild ground clears when either rule is fully held.
    let regionRule: Int?
    let localRule: Int?
}

/// The prepared Terra map (`Resources/WorldMap/Terra.bin`): every hex cell with
/// its stable ID, the 19 sectors with their bordering, unlock costs and wild
/// ground rules, as worked out once by a local generator that is not published
/// (its inputs and outputs are listed in `Resources/WorldMap/Terra-SOURCES.json`).
/// `init(data:)` defines the file's layout, which the Windows port reads too.
/// Load it off the main thread; the lookups below are built during the load.
struct TerraMap {
    static let resourcePath = "WorldMap/Terra.bin"
    static let magic = Data("EHUDTRA1".utf8)
    static let maximumBytes = 256 * 1024
    /// The spatial index's bucket, in world units (the demo's `forNear` hash).
    static let gridBucket: CGFloat = 20
    /// Sectors are bits of a `UInt32` mask (bordering, wild ground rules, held sectors).
    static let maximumSectors = UInt32.bitWidth
    static let maximumCells = 8192
    /// Sector, city and place IDs (`isIdentifier`); sector codes are shorter.
    static let maximumIdentifierLength = 16
    private static let maximumCodeLength = 8, maximumPlaces = 16, maximumRules = 4096
    private static let noRule: UInt16 = 0xFFFF
    private static let landKind: UInt8 = 252, iceKind: UInt8 = 253, unknownKind: UInt8 = 254, foehnKind: UInt8 = 255

    /// Raised by the generator whenever the content changes.
    let dataRevision: UInt32
    let worldSize: CGSize
    let cellRadius: CGFloat
    let highestIssuedCellID: UInt32
    let sectors: [TerraSector]
    let cities: [TerraCity]
    let geography: [TerraPlace]
    let cells: [TerraCell]
    /// Sector masks; a rule is held when every sector in it is held.
    let wildRules: [UInt32]
    /// Every sector's bit: the mask while the whole map is held.
    let allSectorsMask: UInt32
    private let indexByCellID: [UInt32: Int]
    private let indexBySectorID: [String: Int]
    private let grid: Grid

    /// One cell width (flat to flat), the unit of the map's distance rules.
    var cellWidth: CGFloat { cellRadius * CGFloat(3).squareRoot() }

    static func load() throws -> TerraMap {
        try TerraMap(data: WorldMapBinaryReader.bundledData(resourcePath, bytes: magic.count...maximumBytes))
    }

    init(data: Data) throws {
        let invalid = WorldMapResourceError.invalidData
        guard (Self.magic.count...Self.maximumBytes).contains(data.count), data.prefix(Self.magic.count) == Self.magic else { throw invalid }
        var reader = WorldMapBinaryReader(data: data, offset: Self.magic.count, failure: invalid)
        dataRevision = try reader.uint32()
        let width = CGFloat(try reader.float32()), height = CGFloat(try reader.float32())
        let radius = CGFloat(try reader.float32())
        highestIssuedCellID = try reader.uint32()
        guard dataRevision > 0, width.isFinite, height.isFinite, (1...8192).contains(width), (1...8192).contains(height),
              radius.isFinite, (1...64).contains(radius) else { throw invalid }
        worldSize = CGSize(width: width, height: height)
        cellRadius = radius
        let world = CGRect(origin: .zero, size: worldSize)
        func point() throws -> CGPoint {
            let value = CGPoint(x: CGFloat(try reader.float32()), y: CGFloat(try reader.float32()))
            guard value.x.isFinite, value.y.isFinite, world.contains(value) else { throw invalid }
            return value
        }
        func identifier(maximum: Int, allowed: (UInt8) -> Bool) throws -> String {
            let value = try reader.string(length: Int(try reader.byte()), maximum: maximum)
            guard value.utf8.allSatisfy(allowed) else { throw invalid }
            return value
        }
        let lowercase: (UInt8) -> Bool = Self.isIdentifierByte
        let uppercase: (UInt8) -> Bool = { MapOperationCode.isLetter(UInt32($0)) || Self.isDigitOrUnderscore($0) }

        struct Header { let id: String, code: String, kind: TerraSectorKind, colour: TerraColour, label: CGPoint
                        let cost: Int, neighbours: UInt32, home: CGPoint, oval: TerraOval? }
        let sectorCount = Int(try reader.uint32())
        guard (1...Self.maximumSectors).contains(sectorCount) else { throw invalid }
        var headers: [Header] = []
        for _ in 0..<sectorCount {
            let id = try identifier(maximum: Self.maximumIdentifierLength, allowed: lowercase)
            let code = try identifier(maximum: Self.maximumCodeLength, allowed: uppercase)
            guard let kind = TerraSectorKind(rawValue: try reader.byte()) else { throw invalid }
            let colour = TerraColour(red: try reader.byte(), green: try reader.byte(), blue: try reader.byte())
            let label = try point()
            let cost = Int(try reader.byte())
            let neighbours = try reader.uint32()
            let home = try point()
            var oval: TerraOval?
            if kind == .sea {
                let centre = try point()
                let radii = CGSize(width: CGFloat(try reader.float32()), height: CGFloat(try reader.float32()))
                guard radii.width.isFinite, radii.height.isFinite, radii.width > 0, radii.height > 0 else { throw invalid }
                oval = TerraOval(centre: centre, radii: radii)
            }
            guard (1...15).contains(cost) else { throw invalid }
            headers.append(Header(id: id, code: code, kind: kind, colour: colour, label: label, cost: cost,
                                  neighbours: neighbours, home: home, oval: oval))
        }
        let sectorBits: UInt32 = sectorCount == Self.maximumSectors ? .max : (1 << UInt32(sectorCount)) - 1
        allSectorsMask = sectorBits
        var sectorIDs: [String: Int] = [:]
        for (index, header) in headers.enumerated() {
            guard sectorIDs.updateValue(index, forKey: header.id) == nil, header.neighbours & ~sectorBits == 0,
                  header.neighbours & (1 << UInt32(index)) == 0 else { throw invalid }
            for other in headers.indices where header.neighbours & (1 << UInt32(other)) != 0 {
                guard headers[other].neighbours & (1 << UInt32(index)) != 0 else { throw invalid }
            }
        }
        indexBySectorID = sectorIDs

        let cityCount = Int(try reader.uint32())
        guard cityCount <= Self.maximumPlaces else { throw invalid }
        var decodedCities: [TerraCity] = []
        for _ in 0..<cityCount {
            let id = try identifier(maximum: Self.maximumIdentifierLength, allowed: lowercase)
            let sector = Int(try reader.byte())
            guard sector < sectorCount, !decodedCities.contains(where: { $0.id == id }) else { throw invalid }
            decodedCities.append(TerraCity(id: id, sector: sector, position: try point()))
        }
        cities = decodedCities
        let placeCount = Int(try reader.uint32())
        guard placeCount <= Self.maximumPlaces else { throw invalid }
        var places: [TerraPlace] = []
        for _ in 0..<placeCount {
            let id = try identifier(maximum: Self.maximumIdentifierLength, allowed: lowercase)
            guard !places.contains(where: { $0.id == id }) else { throw invalid }
            places.append(TerraPlace(id: id, position: try point()))
        }
        geography = places

        let cellCount = Int(try reader.uint32())
        guard (1...Self.maximumCells).contains(cellCount) else { throw invalid }
        var decodedCells: [TerraCell] = []
        decodedCells.reserveCapacity(cellCount)
        var rawRules: [(UInt16, UInt16)] = []
        rawRules.reserveCapacity(cellCount)
        var cellIDs: [UInt32: Int] = [:]
        cellIDs.reserveCapacity(cellCount)
        var members = [[Int]](repeating: [], count: sectorCount)
        for index in 0..<cellCount {
            let id = try reader.uint32()
            let x = CGFloat(try reader.uint16()) / 65535 * width, y = CGFloat(try reader.uint16()) / 65535 * height
            let rawKind = try reader.byte()
            let region = try reader.uint16(), local = try reader.uint16()
            let kind: TerraCellKind
            switch rawKind {
            case Self.landKind: kind = .land
            case Self.iceKind: kind = .ice
            case Self.unknownKind: kind = .unknown
            case Self.foehnKind: kind = .foehn
            case let value where Int(value) < sectorCount: kind = .sector(Int(value)); members[Int(value)].append(index)
            default: throw invalid
            }
            // Only wild ground carries rules; the Unknown Area never clears.
            let wild = kind == .land || kind == .ice || kind == .foehn
            guard id > 0, id <= highestIssuedCellID, cellIDs.updateValue(index, forKey: id) == nil,
                  wild || (region == Self.noRule && local == Self.noRule) else { throw invalid }
            decodedCells.append(TerraCell(id: id, position: CGPoint(x: x, y: y), kind: kind, regionRule: nil, localRule: nil))
            rawRules.append((region, local))
        }
        let ruleCount = Int(try reader.uint32())
        guard ruleCount <= Self.maximumRules else { throw invalid }
        var rules: [UInt32] = []
        rules.reserveCapacity(ruleCount)
        for _ in 0..<ruleCount {
            let mask = try reader.uint32()
            guard mask != 0, mask & ~sectorBits == 0 else { throw invalid }
            rules.append(mask)
        }
        guard reader.offset == data.count else { throw invalid }
        for index in decodedCells.indices {
            let (region, local) = rawRules[index]
            func rule(_ value: UInt16) throws -> Int? {
                if value == Self.noRule { return nil }
                guard Int(value) < ruleCount else { throw invalid }
                return Int(value)
            }
            let cell = decodedCells[index]
            decodedCells[index] = TerraCell(id: cell.id, position: cell.position, kind: cell.kind,
                                            regionRule: try rule(region), localRule: try rule(local))
        }
        cells = decodedCells
        wildRules = rules
        indexByCellID = cellIDs

        var decodedSectors: [TerraSector] = []
        for (index, header) in headers.enumerated() {
            let list = members[index]
            guard !list.isEmpty else { throw invalid }
            var box = CGRect.null, sum = CGPoint.zero
            for cell in list {
                let p = decodedCells[cell].position
                box = box.union(CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius))
                sum.x += p.x; sum.y += p.y
            }
            decodedSectors.append(TerraSector(id: header.id, code: header.code, kind: header.kind, colour: header.colour,
                                              label: header.label, cost: header.cost, neighbours: header.neighbours,
                                              home: header.home, oval: header.oval, cells: list, bounds: box,
                                              centroid: CGPoint(x: sum.x / CGFloat(list.count), y: sum.y / CGFloat(list.count))))
        }
        sectors = decodedSectors
        grid = Grid(positions: decodedCells.map(\.position), size: worldSize, bucket: Self.gridBucket)
    }

    /// Sector, city and place IDs: 1 to `maximumIdentifierLength` lowercase ASCII letters, digits or underscores.
    static func isIdentifier(_ text: String) -> Bool {
        (1...maximumIdentifierLength).contains(text.utf8.count) && text.utf8.allSatisfy(isIdentifierByte)
    }

    private static func isIdentifierByte(_ byte: UInt8) -> Bool {
        (97...122).contains(byte) || isDigitOrUnderscore(byte)
    }

    /// ASCII digits and the underscore, allowed in sector, city and place IDs and in sector codes.
    private static func isDigitOrUnderscore(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || byte == 95
    }

    func cellIndex(id: UInt32) -> Int? { indexByCellID[id] }

    /// Whether the clouds have left a cell for the held sectors: a held
    /// sector's cell, or wild ground whose region or local rule is fully held.
    /// The Unknown Area never clears.
    func isCleared(cell index: Int, held: UInt32) -> Bool {
        let cell = cells[index]
        if let sector = cell.kind.sectorIndex { return held & (1 << UInt32(sector)) != 0 }
        if let rule = cell.regionRule, wildRules[rule] & held == wildRules[rule] { return true }
        if let rule = cell.localRule, wildRules[rule] & held == wildRules[rule] { return true }
        return false
    }

    /// A saved normalised point in world units.
    func worldPoint(_ point: MapOperationPoint) -> CGPoint {
        CGPoint(x: point.x * worldSize.width, y: point.y * worldSize.height)
    }

    /// A world point saved normalised, kept on the map.
    func normalised(_ point: CGPoint) -> MapOperationPoint {
        MapOperationPoint(x: Double(point.x / worldSize.width), y: Double(point.y / worldSize.height)).clamped
    }
    func sectorIndex(id: String) -> Int? { indexBySectorID[id] }

    /// The held mask of saved sector IDs (bit `n` for sector `n`); an ID the map does not know holds nothing.
    func heldMask(of ids: [String]) -> UInt32 {
        ids.reduce(0) { mask, id in sectorIndex(id: id).map { mask | 1 << UInt32($0) } ?? mask }
    }
    func sector(id: String) -> TerraSector? { indexBySectorID[id].map { sectors[$0] } }

    /// Calls `body` with every cell index strictly within `radius` of `point`,
    /// and its squared distance (the demo's `forNear`).
    func forEachCell(near point: CGPoint, radius: CGFloat, _ body: (Int, CGFloat) -> Void) {
        grid.forEach(near: point, radius: radius) { index in
            let p = cells[index].position, d = (p.x - point.x) * (p.x - point.x) + (p.y - point.y) * (p.y - point.y)
            if d < radius * radius { body(index, d) }
        }
    }

    /// The nearest cell within `radius` (the demo's `cellAt`, by default
    /// `MapOperationRules.cellHitRadius` cell radii).
    func cellIndex(at point: CGPoint, radius: CGFloat? = nil) -> Int? {
        var best: Int?, bestDistance = CGFloat.infinity
        forEachCell(near: point, radius: radius ?? cellRadius * MapOperationRules.cellHitRadius) { index, d in
            if d < bestDistance { bestDistance = d; best = index }
        }
        return best
    }

    /// A flat bucket grid: `starts[b]..<starts[b + 1]` are bucket `b`'s cells in `members`.
    private struct Grid {
        let bucket: CGFloat, columns: Int, rows: Int
        let starts: [Int32], members: [Int32]

        init(positions: [CGPoint], size: CGSize, bucket: CGFloat) {
            let columns = Int((size.width / bucket).rounded(.up)) + 1, rows = Int((size.height / bucket).rounded(.up)) + 1
            self.bucket = bucket
            self.columns = columns
            self.rows = rows
            var counts = [Int32](repeating: 0, count: columns * rows + 1)
            let keys = positions.map { p -> Int in
                let column = min(columns - 1, max(0, Int(p.x / bucket))), row = min(rows - 1, max(0, Int(p.y / bucket)))
                return row * columns + column
            }
            for key in keys { counts[key + 1] += 1 }
            for index in 1..<counts.count { counts[index] += counts[index - 1] }
            var fill = counts, list = [Int32](repeating: 0, count: positions.count)
            for (index, key) in keys.enumerated() { list[Int(fill[key])] = Int32(index); fill[key] += 1 }
            starts = counts; members = list
        }

        func forEach(near point: CGPoint, radius: CGFloat, _ body: (Int) -> Void) {
            guard point.x.isFinite, point.y.isFinite, radius.isFinite, radius > 0 else { return }
            let reach = Int((radius / bucket).rounded(.up))
            let column = Int((point.x / bucket).rounded(.down)), row = Int((point.y / bucket).rounded(.down))
            let x0 = max(0, column - reach), x1 = min(columns - 1, column + reach)
            let y0 = max(0, row - reach), y1 = min(rows - 1, row + reach)
            guard x0 <= x1, y0 <= y1 else { return }
            for y in y0...y1 {
                for x in x0...x1 {
                    let key = y * columns + x
                    for member in starts[key]..<starts[key + 1] { body(Int(members[Int(member)])) }
                }
            }
        }
    }
}

/// The prepared Terra relief: `TerraRelief.jpg` is the full image (two pixels
/// per world unit, about 31 MB decoded) and `TerraRelief-small.jpg` the quarter
/// level shown first (a quarter-size decode of the progressive full image cost
/// 38 ms, the small file 1.3 ms). Both decode completely on the calling queue,
/// which must not be the main thread.
enum TerraRelief {
    static let fullPath = "WorldMap/TerraRelief.jpg"
    static let previewPath = "WorldMap/TerraRelief-small.jpg"
    static let fullScale: CGFloat = 2
    static let previewScale: CGFloat = 0.5
    static let maximumBytes = 4 * 1024 * 1024

    static func loadPreview(worldSize: CGSize) throws -> CGImage {
        try decode(previewPath, worldSize: worldSize, scale: previewScale)
    }

    static func loadFull(worldSize: CGSize) throws -> CGImage {
        try decode(fullPath, worldSize: worldSize, scale: fullScale)
    }

    /// Checks the declared size before decoding, since the byte cap does not
    /// bound the decoded size of a damaged or swapped file. After the property
    /// read, `CGImageSourceCreateImageAtIndex` returns a lazy image that
    /// decodes on first draw; a full-size thumbnail with
    /// `kCGImageSourceShouldCacheImmediately` decodes here, as in
    /// `ClipboardStore` and `HypergryphAvatarLoader`.
    private static func decode(_ path: String, worldSize: CGSize, scale: CGFloat) throws -> CGImage {
        let data = try WorldMapBinaryReader.bundledData(path, bytes: 1...maximumBytes)
        let width = Int((worldSize.width * scale).rounded()), height = Int((worldSize.height * scale).rounded())
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == width, properties[kCGImagePropertyPixelHeight] as? Int == height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              image.width == width, image.height == height else {
            throw WorldMapResourceError.invalidData
        }
        return image
    }
}
