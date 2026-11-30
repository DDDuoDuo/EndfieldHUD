import CoreGraphics
import Foundation

/// Why OEM data could not be used. The OEM canvas words these (L10n); nothing
/// here is shown as it is.
enum OEMLoadError: Error, Equatable {
    /// The manifest's schema is not one this build reads ("Map data needs an app update").
    case updateNeeded
    /// Nothing usable is cached and the network gave nothing (offline, or a diagnostic run).
    case unavailable
    /// A file failed its size or SHA-256 check, or could not be read.
    case invalidData
    /// The address is not on OEM's data host over HTTPS; it is never requested.
    case refused
    case http(Int)
    case tooLarge
    case redirect
    case transport
    case cancelled
}

// MARK: - Addresses

/// A file the manifest names: a path on the data host, its SHA-256 and size.
struct OEMAsset: Decodable, Hashable {
    let path: String
    let sha256: String
    let bytes: Int

    /// A relative path, a lower-case hex SHA-256 and a size within the JSON cap.
    var isValid: Bool {
        OEMPath.url(path) != nil && bytes > 0 && bytes <= OEMRules.Network.jsonMaximumBytes && Self.isSHA256(sha256)
    }

    /// 64 lower-case hex digits (also safe as a file name).
    static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// The file's own name without its extension (a point file's subregion, "VL_2").
    var stem: String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return name.hasSuffix(".json") ? String(name.dropLast(5)) : name
    }
}

/// Resolves manifest paths against the data host as OEM's SDK does: only
/// relative paths, so a manifest cannot send a request to another host or a
/// parent folder.
enum OEMPath {
    /// `base` + "/" + `path` (one leading slash dropped), or nil for an empty
    /// path, a scheme, a leading "//", a backslash, a space or control
    /// character, a ".." segment, broken percent-encoding, or a result off `base`'s host.
    static func url(_ path: String, base: URL = OEMRules.Channel.base) -> URL? {
        guard !path.isEmpty, !path.hasPrefix("//"),
              path.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) == nil,
              !path.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || $0 == "\\" }),
              let decoded = path.removingPercentEncoding, !decoded.contains("\\"),
              !decoded.split(separator: "/", omittingEmptySubsequences: false)
                .flatMap({ $0.split(whereSeparator: { $0 == "?" || $0 == "#" }) }).contains("..") else { return nil }
        return join(path, base: base)
    }

    /// `base` + "/" + `path` (one leading slash dropped), still on `base`'s
    /// scheme, host and port; the path itself is checked by the caller.
    static func join(_ path: String, base: URL) -> URL? {
        var root = base.absoluteString
        while root.hasSuffix("/") { root.removeLast() }
        let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let url = URL(string: root + "/" + relative), url.scheme == base.scheme, url.host == base.host,
              url.port == base.port else { return nil }
        return url
    }
}

/// `channels/stable.json`: a pointer to the current manifest, or (as the SDK
/// allows) the manifest itself.
enum OEMChannel: Equatable {
    case pointer(OEMAsset)
    case inline

    static func decode(_ data: Data) throws -> OEMChannel {
        struct Pointer: Decodable { let manifest: OEMAsset? }
        struct Schema: Decodable { let schemaVersion: Int? }
        if let pointer = try? JSONDecoder().decode(Pointer.self, from: data), let manifest = pointer.manifest {
            guard manifest.isValid else { throw OEMLoadError.invalidData }
            return .pointer(manifest)
        }
        guard (try? JSONDecoder().decode(Schema.self, from: data))?.schemaVersion != nil else { throw OEMLoadError.invalidData }
        return .inline
    }
}

// MARK: - Manifest

/// OEM's labels for its own controls (`brandName` is the credit line's name).
struct OEMControls: Decodable, Equatable {
    let brandName: String?
    let termsOfService: String?
}

/// One release: its regions and the files every region shares. Only
/// `schemaVersion` 1 is read; any other is `updateNeeded`.
struct OEMManifest: Decodable {
    let schemaVersion: Int
    let gameVersion: String?
    let gameBuild: String?
    let releaseId: String
    let defaultRegionId: String?
    /// The usable regions, in OEM's order (a region that fails its checks is left out).
    let regions: [OEMRegion]
    let types: OEMAsset
    let pointIndex: OEMAsset?
    /// Place-name files by OEM locale ("en-US", "zh-CN", …).
    let locales: [String: OEMAsset]
    let controls: [String: OEMControls]?
    let fallbackLocale: String?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, gameVersion, gameBuild, releaseId, defaultRegionId, regions, types, pointIndex, locales, controls, fallbackLocale
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        gameVersion = try? container.decodeIfPresent(String.self, forKey: .gameVersion)
        gameBuild = try? container.decodeIfPresent(String.self, forKey: .gameBuild)
        releaseId = try container.decode(String.self, forKey: .releaseId)
        defaultRegionId = try? container.decodeIfPresent(String.self, forKey: .defaultRegionId)
        let decoded = try container.decode([Failable<OEMRegion>].self, forKey: .regions).compactMap(\.value)
        var seen = Set<String>()
        regions = decoded.filter { seen.insert($0.id).inserted }
        types = try container.decode(OEMAsset.self, forKey: .types)
        pointIndex = try? container.decodeIfPresent(OEMAsset.self, forKey: .pointIndex)
        locales = ((try? container.decodeIfPresent([String: OEMAsset].self, forKey: .locales)) ?? [:]).filter { $0.value.isValid }
        controls = try? container.decodeIfPresent([String: OEMControls].self, forKey: .controls)
        fallbackLocale = try? container.decodeIfPresent(String.self, forKey: .fallbackLocale)
    }

    /// Checks the schema before anything else, then the release's own fields.
    static func decode(_ data: Data) throws -> OEMManifest {
        struct Schema: Decodable { let schemaVersion: Int }
        guard let schema = try? JSONDecoder().decode(Schema.self, from: data) else { throw OEMLoadError.invalidData }
        guard schema.schemaVersion == OEMRules.Channel.schemaVersion else { throw OEMLoadError.updateNeeded }
        guard let manifest = try? JSONDecoder().decode(OEMManifest.self, from: data), !manifest.regions.isEmpty,
              OEMRelease.isSafeIdentifier(manifest.releaseId), manifest.types.isValid else { throw OEMLoadError.invalidData }
        return manifest
    }

    func region(_ id: String) -> OEMRegion? { regions.first { $0.id == id } }

    /// Every JSON file the release names (the types, point index, place
    /// names, and each region's points, labels and outlines).
    var files: [OEMAsset] {
        [types] + (pointIndex.map { [$0] } ?? []) + locales.values.sorted { $0.path < $1.path }
            + regions.flatMap { $0.points + [$0.labels, $0.boundaries].compactMap { $0 } }
    }
    /// The manifest's default region when it has it, else its first.
    var defaultRegion: OEMRegion { defaultRegionId.flatMap(region) ?? regions[0] }

    /// The place-name locale for `requested` among the published ones (`OEMLocale.resolve`).
    func locale(for requested: String) -> String {
        OEMLocale.resolve(requested, available: locales.keys.sorted(), fallback: fallbackLocale ?? OEMRules.Channel.fallbackLocale)
    }

    /// The region, subregion and map point of a game position (`OEMLevelTable`),
    /// or nil for an unknown map or level ID or a region this release lacks.
    func locate(mapID: String?, levelID: String?, gameX: Double, gameZ: Double) -> OEMLocation? {
        guard gameX.isFinite, gameZ.isFinite, let place = OEMLevelTable.place(mapID: mapID, levelID: levelID),
              let region = region(place.regionID) else { return nil }
        let subregion = place.subregionID.flatMap { id in region.subregions.first { $0.id == id } }
        let point = region.transform(subregion: subregion?.id).map(gameX: gameX, gameZ: gameZ)
        guard point.x.isFinite, point.z.isFinite else { return nil }
        return OEMLocation(regionID: region.id, subregionID: subregion?.id, point: point)
    }
}

/// Decodes a value, or nil when it fails, so one bad region leaves the others.
private struct Failable<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}

/// A normalized map position (OEM's map coordinates: z points up).
struct OEMMapPoint: Equatable {
    var x: Double
    var z: Double
}

/// Where a game position is on OEM's map.
struct OEMLocation: Equatable {
    let regionID: String
    let subregionID: String?
    let point: OEMMapPoint
}

/// Game X / Z to map coordinates: `rotateClockwise90` regions (Dijiang) swap
/// the axes first (map x from game z, map z from −game x).
struct OEMGameTransform: Decodable, Equatable {
    let scaleX: Double
    let scaleZ: Double
    let offsetX: Double
    let offsetZ: Double
    let rotateClockwise90: Bool

    static let identity = OEMGameTransform(scaleX: 1, scaleZ: 1, offsetX: 0, offsetZ: 0, rotateClockwise90: false)

    init(scaleX: Double, scaleZ: Double, offsetX: Double, offsetZ: Double, rotateClockwise90: Bool) {
        self.scaleX = scaleX; self.scaleZ = scaleZ; self.offsetX = offsetX; self.offsetZ = offsetZ
        self.rotateClockwise90 = rotateClockwise90
    }

    private enum CodingKeys: String, CodingKey { case scaleX, scaleZ, offsetX, offsetZ, rotateClockwise90 }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scaleX = try container.decode(Double.self, forKey: .scaleX)
        scaleZ = try container.decode(Double.self, forKey: .scaleZ)
        offsetX = try container.decode(Double.self, forKey: .offsetX)
        offsetZ = try container.decode(Double.self, forKey: .offsetZ)
        rotateClockwise90 = try container.decodeIfPresent(Bool.self, forKey: .rotateClockwise90) ?? false
        guard [scaleX, scaleZ, offsetX, offsetZ].allSatisfy(\.isFinite), scaleX != 0, scaleZ != 0 else {
            throw OEMLoadError.invalidData
        }
    }

    func map(gameX: Double, gameZ: Double) -> OEMMapPoint {
        OEMMapPoint(x: (rotateClockwise90 ? gameZ : gameX) * scaleX + offsetX,
                    z: (rotateClockwise90 ? -gameX : gameZ) * scaleZ + offsetZ)
    }

    /// The game X / Z of a map point (height cannot be recovered).
    func game(_ point: OEMMapPoint) -> (x: Double, z: Double) {
        let x = (point.x - offsetX) / scaleX, z = (point.z - offsetZ) / scaleZ
        return rotateClockwise90 ? (-z, x) : (x, z)
    }
}

// MARK: - Regions and tiles

/// One tile address: OEM's zoom level and its column and row there.
struct OEMTile: Hashable {
    let z: Int
    let x: Int
    let y: Int
}

/// One set of map images: a floor, or a region's satellite view. `coverage`
/// lists, per zoom and row, the inclusive column ranges that have an image
/// (flat pairs [x0, x1, x2, x3, …]); `versions` lists each covered tile's
/// `?v=` key in the same order.
struct OEMTileLayer: Equatable {
    struct Extent: Equatable { let minX: Int, maxX: Int, minY: Int, maxY: Int }
    let id: String
    /// The region the layer belongs to (part of its images' stable keys, `OEMImageRequest`).
    let regionID: String
    let template: String
    let maxNativeZoom: Int
    let isSatellite: Bool
    let coverage: [Int: [Int: [Int]]]
    let versions: [Int: [Int: [String]]]
    /// The covered tiles' extent per zoom.
    let extents: [Int: Extent]
    /// The template split at its placeholders, once: nil when the template
    /// lacks one, or when `OEMPath.url` refuses it with each placeholder as 0.
    /// Numbers in its placeholders and a percent-encoded `?v=` key cannot
    /// make a checked template unsafe, so a tile's address is built without
    /// checking it again (a view asks for over a hundred per change).
    private let pieces: [Piece]?
    private enum Piece: Equatable { case text(String), z, x, y }

    init(id: String, regionID: String, template: String, maxNativeZoom: Int, isSatellite: Bool,
         coverage: [Int: [Int: [Int]]], versions: [Int: [Int: [String]]]) {
        self.id = id; self.regionID = regionID; self.template = template; self.maxNativeZoom = maxNativeZoom; self.isSatellite = isSatellite
        self.coverage = coverage; self.versions = versions
        pieces = Self.pieces(of: template)
        var extents: [Int: Extent] = [:]
        for (z, rows) in coverage {
            let columns = rows.values.flatMap { $0 }
            guard let minX = columns.min(), let maxX = columns.max(), let minY = rows.keys.min(), let maxY = rows.keys.max() else { continue }
            extents[z] = Extent(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
        }
        self.extents = extents
    }

    /// Whether the tile has an image, and its version key.
    func lookup(_ tile: OEMTile) -> (covered: Bool, version: String?) {
        guard let ranges = coverage[tile.z]?[tile.y] else { return (false, nil) }
        var offset = 0, index = 0
        while index + 1 < ranges.count {
            let start = ranges[index], end = ranges[index + 1]
            if tile.x >= start && tile.x <= end {
                let row = versions[tile.z]?[tile.y] ?? []
                let at = offset + tile.x - start
                return (true, at < row.count ? row[at] : nil)
            }
            offset += end - start + 1
            index += 2
        }
        return (false, nil)
    }

    private static let placeholders: [(String, Piece)] = [("{z}", .z), ("{x}", .x), ("{y}", .y)]

    private static func pieces(of template: String) -> [Piece]? {
        let sample = placeholders.reduce(template) { $0.replacingOccurrences(of: $1.0, with: "0") }
        guard placeholders.allSatisfy({ template.contains($0.0) }), OEMPath.url(sample) != nil else { return nil }
        var pieces: [Piece] = [], rest = Substring(template)
        while let next = placeholders.compactMap({ entry in rest.range(of: entry.0).map { ($0, entry.1) } })
                .min(by: { $0.0.lowerBound < $1.0.lowerBound }) {
            if next.0.lowerBound > rest.startIndex { pieces.append(.text(String(rest[..<next.0.lowerBound]))) }
            pieces.append(next.1)
            rest = rest[next.0.upperBound...]
        }
        if !rest.isEmpty { pieces.append(.text(String(rest))) }
        return pieces
    }

    /// The tile's address on `base` with its `?v=` key, and that key, or nil
    /// when it has no image (an uncovered tile is never requested) or the
    /// template failed its check. Built as `OEMPath.url` builds it, without
    /// its per-call checks: the template was checked once (`pieces`).
    func address(for tile: OEMTile, base: URL = OEMRules.Channel.base) -> (url: URL, version: String?)? {
        guard let pieces else { return nil }
        let lookup = self.lookup(tile)
        guard lookup.covered else { return nil }
        var path = ""
        for piece in pieces {
            switch piece {
            case .text(let text): path += text
            case .z: path += String(tile.z)
            case .x: path += String(tile.x)
            case .y: path += String(tile.y)
            }
        }
        if let version = lookup.version, let key = version.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            path += (path.contains("?") ? "&" : "?") + "v=" + key
        }
        return OEMPath.join(path, base: base).map { ($0, lookup.version) }
    }

    func url(for tile: OEMTile, base: URL = OEMRules.Channel.base) -> URL? { address(for: tile, base: base)?.url }

    /// The covered columns of one row between `columns`, in order.
    func covered(row: Int, z: Int, columns: ClosedRange<Int>) -> [Int] {
        guard let ranges = coverage[z]?[row] else { return [] }
        var result: [Int] = []
        var index = 0
        while index + 1 < ranges.count {
            let start = max(ranges[index], columns.lowerBound), end = min(ranges[index + 1], columns.upperBound)
            if start <= end { result.append(contentsOf: start...end) }
            index += 2
        }
        return result
    }
}

/// An area of a region with its own key, names and (sometimes) its own game transform.
struct OEMSubregion: Decodable, Equatable {
    struct Names: Decodable, Equatable { let name: String?; let short: String? }
    let id: String
    let key: String?
    /// Pixel rectangle [[x0, z0], [x1, z1]] when published.
    let bounds: [[Double]]?
    let gameTransform: OEMGameTransform?
    let locales: [String: Names]?

    func name(locale: String) -> String? { locales?[locale]?.name.map(OEMText.display) }
    func short(locale: String) -> String? { locales?[locale]?.short.map(OEMText.display) }

    /// The area strip's label: the short name in `locale`, else in en-US
    /// (`OEMRules.Channel.fallbackLocale`), else the area's ID, so an area is
    /// never left out for a missing name.
    func shortLabel(locale: String) -> String {
        [short(locale: locale), short(locale: OEMRules.Channel.fallbackLocale)].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? id
    }
}

/// The view OEM opens a region at (pixel coordinates).
struct OEMView: Decodable, Equatable {
    let floorId: String?
    let x: Double
    let z: Double
    let zoom: Double
}

/// One region of the map (Valley IV, Wuling, …) and its images.
///
/// Coordinate spaces: points are normalized map coordinates (x right, z up);
/// labels, bounds and the initial view are OEM pixels, map × 2^`maxNativeZoom`.
/// The app draws on the "plane": OEM pixels with y pointing down,
/// (pixel x, −pixel z), the Leaflet layer at the native zoom. At OEM zoom Z
/// one plane unit is 2^(Z − `maxNativeZoom`) screen points.
struct OEMRegion: Decodable {
    let id: String
    let name: String?
    let locales: [String: String]
    /// Width and height in OEM pixels, from `boundsOffset` (x, z).
    let dimensions: CGSize
    let boundsOffset: CGPoint
    let gameTransform: OEMGameTransform?
    /// Map pixels per tile at its own zoom (200).
    let tileSize: Double
    let minZoom: Double
    let maxNativeZoom: Int
    let maxZoom: Double
    let initialView: OEMView?
    /// Top to bottom, as OEM lists them.
    let floors: [OEMTileLayer]
    let satellite: OEMTileLayer?
    let subregions: [OEMSubregion]
    let points: [OEMAsset]
    let labels: OEMAsset?
    let boundaries: OEMAsset?

    private enum CodingKeys: String, CodingKey {
        case id, name, locales, dimensions, boundsOffset, gameTransform, tileSize, minZoom, maxNativeZoom, maxZoom
        case initialView, floors, satellite, subregions, points, coverage, labels, boundaries
    }
    private struct Offset: Decodable { let x: Double; let z: Double }
    private struct Floor: Decodable {
        let id: String
        let tileTemplate: String
        let tileVersions: [String: [String: [String]]]?
        let maxNativeZoom: Int?
        let coverage: [String: [String: [String: [Int]]]]?
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let size = try container.decode([Double].self, forKey: .dimensions)
        let offset = try container.decode(Offset.self, forKey: .boundsOffset)
        let tileSize = try container.decode(Double.self, forKey: .tileSize)
        let minZoom = try container.decode(Double.self, forKey: .minZoom)
        let nativeZoom = try container.decode(Int.self, forKey: .maxNativeZoom)
        let maxZoom = try container.decode(Double.self, forKey: .maxZoom)
        let coverage = try container.decode([String: [String: [String: [Int]]]].self, forKey: .coverage)
        let floors = try container.decode([Floor].self, forKey: .floors)
        let satellite = try? container.decodeIfPresent(Floor.self, forKey: .satellite)
        let points = try container.decode([OEMAsset].self, forKey: .points)
        let labels = try? container.decodeIfPresent(OEMAsset.self, forKey: .labels)
        guard OEMRelease.isSafeIdentifier(id), size.count == 2, size.allSatisfy({ $0.isFinite && $0 > 0 }),
              offset.x.isFinite, offset.z.isFinite, tileSize.isFinite, tileSize > 0,
              Self.zoomLimit.contains(nativeZoom), minZoom.isFinite, maxZoom.isFinite, minZoom <= maxZoom,
              !floors.isEmpty, Set(floors.map(\.id)).count == floors.count,
              points.allSatisfy(\.isValid), labels?.isValid ?? true else { throw OEMLoadError.invalidData }
        self.id = id
        name = try? container.decodeIfPresent(String.self, forKey: .name)
        locales = (try? container.decodeIfPresent([String: String].self, forKey: .locales)) ?? [:]
        dimensions = CGSize(width: size[0], height: size[1])
        boundsOffset = CGPoint(x: offset.x, y: offset.z)
        gameTransform = try container.decodeIfPresent(OEMGameTransform.self, forKey: .gameTransform)
        self.tileSize = tileSize
        self.minZoom = minZoom
        maxNativeZoom = nativeZoom
        self.maxZoom = maxZoom
        initialView = try? container.decodeIfPresent(OEMView.self, forKey: .initialView)
        self.floors = try floors.map { try Self.layer($0, regionID: id, coverage: coverage, satellite: false, nativeZoom: nativeZoom) }
        self.satellite = try satellite.flatMap { floor in
            try floor.coverage.map { try Self.layer(floor, regionID: id, coverage: $0, satellite: true, nativeZoom: nativeZoom) }
        }
        subregions = (try? container.decodeIfPresent([Failable<OEMSubregion>].self, forKey: .subregions))?.compactMap(\.value) ?? []
        self.points = points
        self.labels = labels
        boundaries = (try? container.decodeIfPresent(OEMAsset.self, forKey: .boundaries)).flatMap { $0.isValid ? $0 : nil }
    }

    private static let zoomLimit = 0...10

    /// One floor's (or the satellite view's) images, checked: a template on the
    /// data host with {z}, {x} and {y}, even and ordered column pairs.
    private static func layer(_ floor: Floor, regionID: String, coverage source: [String: [String: [String: [Int]]]], satellite: Bool,
                              nativeZoom: Int) throws -> OEMTileLayer {
        let layerZoom = floor.maxNativeZoom ?? nativeZoom
        let placeholders = ["{z}", "{x}", "{y}"]
        let sample = placeholders.reduce(floor.tileTemplate) { $0.replacingOccurrences(of: $1, with: "0") }
        guard OEMRelease.isSafeIdentifier(floor.id), zoomLimit.contains(layerZoom), OEMPath.url(sample) != nil,
              placeholders.allSatisfy(floor.tileTemplate.contains) else { throw OEMLoadError.invalidData }
        var rows: [Int: [Int: [Int]]] = [:]
        for (zKey, floors) in source {
            guard let z = Int(zKey), zoomLimit.contains(z) else { throw OEMLoadError.invalidData }
            guard let ranges = floors[floor.id] else { continue }
            var byRow: [Int: [Int]] = [:]
            for (yKey, pairs) in ranges {
                guard let y = Int(yKey), pairs.count % 2 == 0,
                      stride(from: 0, to: pairs.count, by: 2).allSatisfy({ pairs[$0] <= pairs[$0 + 1] }) else { throw OEMLoadError.invalidData }
                byRow[y] = pairs
            }
            rows[z] = byRow
        }
        var versions: [Int: [Int: [String]]] = [:]
        for (zKey, byRow) in floor.tileVersions ?? [:] {
            guard let z = Int(zKey) else { throw OEMLoadError.invalidData }
            var keyed: [Int: [String]] = [:]
            for (yKey, row) in byRow {
                guard let y = Int(yKey) else { throw OEMLoadError.invalidData }
                keyed[y] = row
            }
            versions[z] = keyed
        }
        return OEMTileLayer(id: floor.id, regionID: regionID, template: floor.tileTemplate, maxNativeZoom: layerZoom, isSatellite: satellite,
                            coverage: rows, versions: versions)
    }

    /// 2^`maxNativeZoom`: OEM pixels (and plane units) per map unit.
    var pixelScale: Double { pow(2, Double(maxNativeZoom)) }

    /// The base floor: M when the region has it, else its first (OEM's rule).
    var mainFloor: OEMTileLayer { floors.first { $0.id == OEMRules.Channel.mainFloor } ?? floors[0] }
    func floor(_ id: String) -> OEMTileLayer? { floors.first { $0.id == id } }

    func name(locale: String) -> String { OEMText.display(locales[locale] ?? name ?? id) }

    /// The areas a jump can go to: those with bounds, in the manifest's
    /// order; none when fewer than `OEMRules.Subarea.minimumAreas` (OEM's rule).
    var jumpAreas: [OEMSubregion] {
        let areas = subregions.filter { planeBounds(of: $0) != nil }
        return areas.count >= OEMRules.Subarea.minimumAreas ? areas : []
    }

    /// An area's bounds rectangle on the plane, or nil when it has none.
    func planeBounds(of area: OEMSubregion) -> CGRect? {
        guard let corners = area.bounds, corners.count == 2, corners.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isFinite) }) else { return nil }
        let a = plane(pixelX: corners[0][0], z: corners[0][1]), b = plane(pixelX: corners[1][0], z: corners[1][1])
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    /// The middle of an area's bounds on the plane (where a jump lands).
    func centre(of area: OEMSubregion) -> CGPoint? { planeBounds(of: area).map { CGPoint(x: $0.midX, y: $0.midY) } }

    /// The subregion's transform when it has one, else the region's (else identity).
    func transform(subregion: String?) -> OEMGameTransform {
        subregion.flatMap { id in subregions.first { $0.id == id }?.gameTransform } ?? gameTransform ?? .identity
    }

    // MARK: Plane coordinates

    func plane(_ point: OEMMapPoint) -> CGPoint {
        CGPoint(x: point.x * pixelScale, y: -point.z * pixelScale)
    }

    func map(plane point: CGPoint) -> OEMMapPoint {
        OEMMapPoint(x: Double(point.x) / pixelScale, z: -Double(point.y) / pixelScale)
    }

    /// An OEM pixel position (labels, bounds, the initial view) on the plane.
    func plane(pixelX x: Double, z: Double) -> CGPoint { CGPoint(x: x, y: -z) }

    /// OEM's map bounds on the plane: [`boundsOffset`, `boundsOffset` + `dimensions`],
    /// far larger than the area with images (see `coveredBounds`).
    var bounds: CGRect {
        CGRect(x: boundsOffset.x, y: -(boundsOffset.y + dimensions.height), width: dimensions.width, height: dimensions.height)
    }

    // MARK: Tiles

    /// Leaflet's tile zoom: the zoom rounded, kept within 0 and the layer's own
    /// `maxNativeZoom` (Dijiang's imagery reaches 3 over a coordinate basis of 2).
    func tileZoom(for zoom: Double, layer: OEMTileLayer) -> Int {
        guard zoom.isFinite else { return 0 }
        return max(0, min(layer.maxNativeZoom, Int((zoom + 0.5).rounded(.down))))
    }

    /// The scale a tile of zoom `tileZoom` is drawn at when the map shows `zoom`.
    func drawScale(zoom: Double, tileZoom: Int) -> Double { pow(2, zoom - Double(tileZoom)) }

    /// Plane units one tile spans at zoom `z`.
    func tileSpan(z: Int) -> Double { tileSize * pow(2, Double(maxNativeZoom - z)) }

    func tileRect(_ tile: OEMTile) -> CGRect {
        let span = tileSpan(z: tile.z)
        return CGRect(x: Double(tile.x) * span, y: Double(tile.y) * span, width: span, height: span)
    }

    /// The covered tiles of `layer` at zoom `z` that meet `rect` (plane), the
    /// ones nearest its centre first, at most `limit`.
    func tiles(covering rect: CGRect, z: Int, layer: OEMTileLayer, limit: Int = OEMRules.Cache.wantedLimit) -> [OEMTile] {
        guard limit > 0, !rect.isNull, [rect.minX, rect.minY, rect.maxX, rect.maxY].allSatisfy(\.isFinite),
              let extent = layer.extents[z] else { return [] }
        let span = tileSpan(z: z)
        // Clamped to the covered extent before conversion, so a far-off rectangle cannot overflow Int.
        let lowX = max(Double(extent.minX), (Double(rect.minX) / span).rounded(.down))
        let highX = min(Double(extent.maxX), (Double(rect.maxX) / span).rounded(.up) - 1)
        let lowY = max(Double(extent.minY), (Double(rect.minY) / span).rounded(.down))
        let highY = min(Double(extent.maxY), (Double(rect.maxY) / span).rounded(.up) - 1)
        guard lowX <= highX, lowY <= highY else { return [] }
        let minX = Int(lowX), maxX = Int(highX), minY = Int(lowY), maxY = Int(highY)
        var found: [OEMTile] = []
        for y in minY...maxY {
            for x in layer.covered(row: y, z: z, columns: minX...maxX) { found.append(OEMTile(z: z, x: x, y: y)) }
        }
        let centre = (x: Double(rect.midX) / span - 0.5, y: Double(rect.midY) / span - 0.5)
        func distance(_ tile: OEMTile) -> Double {
            let dx = Double(tile.x) - centre.x, dy = Double(tile.y) - centre.y
            return dx * dx + dy * dy
        }
        return Array(found.sorted { distance($0) < distance($1) }.prefix(limit))
    }

    /// The plane rectangle of the area with images (the pan limit), from the
    /// layer's covered tiles at its most detailed zoom.
    func coveredBounds(_ layer: OEMTileLayer) -> CGRect? {
        guard let z = layer.extents.keys.max(), let extent = layer.extents[z] else { return nil }
        let span = tileSpan(z: z)
        return CGRect(x: Double(extent.minX) * span, y: Double(extent.minY) * span,
                      width: Double(extent.maxX - extent.minX + 1) * span, height: Double(extent.maxY - extent.minY + 1) * span)
    }
}

// MARK: - Game map and level IDs

/// The game's map and level IDs (SKPORT position `mapId` / `levelId`) to OEM's
/// region and subregion, as Atlos resolves them (`locatorTransform.ts`; D2).
/// IDs are trimmed and lower-cased. The subregion picks the game transform
/// (its own when the manifest gives it one, else the region's); an
/// open-world level such as map02_lv002 uses the region's. Anything
/// unrecognised is nil, so the player marker hides instead of guessing.
/// Kept in the app until OEM publishes the table.
enum OEMLevelTable {
    struct Place: Equatable {
        let regionID: String
        let subregionID: String?
    }

    /// ID prefixes of whole regions, checked on the map ID then the level ID.
    static let regionPrefixes: [(prefix: String, region: String)] = [
        ("map01", "Valley_4"), ("map02", "Wuling"), ("base01", "Dijiang"), ("dung01", "Weekraid_1")
    ]
    /// Scenes with their own subregion (and, for most, their own transform).
    static let scenes: [String: Place] = [
        "map02_lv010": Place(regionID: "Wuling", subregionID: "WL_10"),
        "map02_lv011": Place(regionID: "Wuling", subregionID: "WL_11"),
        "indie_dg005": Place(regionID: "Wuling", subregionID: "WL_2"),
        "indie_dg007": Place(regionID: "Wuling", subregionID: "WL_4"),
        "indie_dg016": Place(regionID: "Wuling", subregionID: "WL_16")
    ]

    static func place(mapID: String?, levelID: String?) -> Place? {
        func normalized(_ value: String?) -> String { (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let map = normalized(mapID), level = normalized(levelID)
        guard !map.isEmpty || !level.isEmpty else { return nil }
        func region(prefixOf id: String) -> String? {
            id.isEmpty ? nil : regionPrefixes.first { id.hasPrefix($0.prefix) }?.region
        }
        let scene = scenes[level] ?? scenes[map]
        guard let regionID = region(prefixOf: map) ?? scenes[map]?.regionID ?? region(prefixOf: level) ?? scenes[level]?.regionID else {
            return nil
        }
        return Place(regionID: regionID, subregionID: scene?.regionID == regionID ? scene?.subregionID : nil)
    }
}

// MARK: - Points and types

/// A point type from `type.json`. Its filter group and its icons' checked
/// addresses are worked out once, where `type.json` is decoded (off the main
/// thread), so a region change or a paint only looks them up.
struct OEMType: Equatable {
    let key: String
    let main: String
    let sub: String
    /// Icon path on the data host (content-addressed under `/marker/assets/{sha}/`).
    let icon: String
    /// Drawn as the bare icon (50 × 50) instead of the framed marker.
    let noFrame: Bool
    let subIcon: String?
    let group: OEMFilterGroup?
    /// `icon` and `subIcon` on the data host (`OEMPath.url`).
    let iconURL: URL
    let subIconURL: URL?

    /// Nil when the icon's path is not one `OEMPath.url` accepts; a sub icon
    /// whose path it refuses is left out.
    init?(key: String, main: String, sub: String, icon: String, noFrame: Bool, subIcon: String?) {
        guard let iconURL = OEMPath.url(icon) else { return nil }
        let subIconURL = subIcon.flatMap { OEMPath.url($0) }
        self.key = key; self.main = main; self.sub = sub; self.icon = icon; self.noFrame = noFrame
        self.subIcon = subIconURL == nil ? nil : subIcon
        self.iconURL = iconURL; self.subIconURL = subIconURL
        group = OEMFilterGroup(main: main, sub: sub)
    }

    /// Whether far-out points of this type gather into clusters.
    var gathers: Bool { OEMRules.Cluster.subcategories.contains(sub) }
}

/// Every type of a release by key; entries without a usable icon are left out.
struct OEMTypes: Equatable {
    let all: [String: OEMType]
    subscript(key: String) -> OEMType? { all[key] }

    static func decode(_ data: Data) throws -> OEMTypes {
        struct Category: Decodable { let main: String; let sub: String }
        struct Raw: Decodable {
            let category: Category
            let icon: String
            let noFrame: Bool?
            let subIcon: String?
        }
        guard let raw = try? JSONDecoder().decode([String: Failable<Raw>].self, from: data) else { throw OEMLoadError.invalidData }
        var all: [String: OEMType] = [:]
        for (key, entry) in raw {
            guard let value = entry.value, !key.isEmpty,
                  let type = OEMType(key: key, main: value.category.main, sub: value.category.sub, icon: value.icon,
                                     noFrame: value.noFrame ?? false, subIcon: value.subIcon) else { continue }
            all[key] = type
        }
        return OEMTypes(all: all)
    }
}

/// One point from a region's point files.
struct OEMPoint: Equatable {
    let id: String
    /// Normalized map coordinates.
    let x: Double
    let z: Double
    /// Game height, when published.
    let height: Double?
    /// The floor: 0 is M, n > 0 is Ln, n < 0 is Bn.
    let tier: Int
    let type: String
    let subregion: String

    var floorID: String { OEMFloorID.from(tier: tier) }
    var position: OEMMapPoint { OEMMapPoint(x: x, z: z) }

    /// The rows of one point file (`[id, z, x, y, tier, type]` tuples, or the
    /// object form). `subregion` is the file's own (its name, "VL_2"); an
    /// object row may name its own. Unusable rows are left out.
    static func decodeFile(_ data: Data, subregion: String) throws -> [OEMPoint] {
        guard let rows = try? JSONDecoder().decode([Failable<Row>].self, from: data) else { throw OEMLoadError.invalidData }
        return rows.compactMap { row in
            guard let row = row.value else { return nil }
            return OEMPoint(id: row.id, x: row.x, z: row.z, height: row.height, tier: row.tier, type: row.type,
                            subregion: row.subregion ?? subregion)
        }
    }

    private struct Row: Decodable {
        let id: String, x: Double, z: Double, height: Double?, tier: Int, type: String, subregion: String?
        private enum Keys: String, CodingKey { case id, z, x, y, tier, pos, subregId, type }

        init(from decoder: Decoder) throws {
            if var tuple = try? decoder.unkeyedContainer() {
                id = try Self.identifier(&tuple)
                z = try tuple.decode(Double.self)
                x = try tuple.decode(Double.self)
                height = try? tuple.decodeIfPresent(Double.self)
                tier = try Self.tier(try tuple.decode(Double.self))
                type = try tuple.decode(String.self)
                subregion = nil
            } else {
                let object = try decoder.container(keyedBy: Keys.self)
                let pos = try? object.decodeIfPresent([Double].self, forKey: .pos)
                if let text = try? object.decode(String.self, forKey: .id) { id = text }
                else { id = String(try object.decode(UInt64.self, forKey: .id)) }
                guard let z = (try? object.decodeIfPresent(Double.self, forKey: .z)) ?? pos.flatMap({ $0.count > 1 ? $0[0] : nil }),
                      let x = (try? object.decodeIfPresent(Double.self, forKey: .x)) ?? pos.flatMap({ $0.count > 1 ? $0[1] : nil }) else {
                    throw OEMLoadError.invalidData
                }
                self.z = z; self.x = x
                height = (try? object.decodeIfPresent(Double.self, forKey: .y)) ?? pos.flatMap { $0.count > 2 ? $0[2] : nil }
                tier = try Self.tier((try? object.decodeIfPresent(Double.self, forKey: .tier)) ?? 0)
                type = try object.decode(String.self, forKey: .type)
                subregion = try? object.decodeIfPresent(String.self, forKey: .subregId)
            }
            guard x.isFinite, z.isFinite, !id.isEmpty, id.count <= 32, !type.isEmpty, type.count <= 64 else { throw OEMLoadError.invalidData }
        }

        private static func identifier(_ tuple: inout UnkeyedDecodingContainer) throws -> String {
            if let text = try? tuple.decode(String.self) { return text }
            return String(try tuple.decode(UInt64.self))
        }

        private static func tier(_ value: Double) throws -> Int {
            guard value.isFinite, value == value.rounded(), abs(value) <= 64 else { throw OEMLoadError.invalidData }
            return Int(value)
        }
    }
}

/// Floor IDs from point tiers, as OEM names them.
enum OEMFloorID {
    static func from(tier: Int) -> String {
        tier == 0 ? OEMRules.Channel.mainFloor : (tier < 0 ? "B" : "L") + String(abs(tier))
    }
}

/// The filter panel's groups, each one OEM category (main / sub), in panel order.
enum OEMFilterGroup: String, CaseIterable, Codable {
    case collectables, exploration, combat, archives, resources, valuables, enemies, bosses, facilities, npcs

    /// The first open shows these (D8).
    static let firstOpen: Set<OEMFilterGroup> = [.collectables, .exploration, .combat, .archives]

    var category: (main: String, sub: String) {
        switch self {
        case .collectables: return ("poi", "collection")
        case .exploration: return ("poi", "exploration")
        case .combat: return ("poi", "combat")
        case .archives: return ("files", "archives")
        case .resources: return ("resource", "natural")
        case .valuables: return ("resource", "valuable")
        case .enemies: return ("enemy", "mob")
        case .bosses: return ("enemy", "boss")
        case .facilities: return ("general", "facility")
        case .npcs: return ("npc", "npc")
        }
    }

    /// The group of a category; nil for one no group shows.
    init?(main: String, sub: String) {
        guard let group = Self.allCases.first(where: { $0.category == (main, sub) }) else { return nil }
        self = group
    }
}

// MARK: - Clusters

/// A marker on the map: one point, or several points of one type gathered.
struct OEMCluster: Equatable {
    let type: String
    /// The members' mean position (normalized map coordinates).
    let position: OEMMapPoint
    /// Indices into the clustered points, in their order.
    let members: [Int]
}

/// OEM's clusters: per type, only for types that gather (`OEMRules.Cluster`),
/// at level = the zoom rounded, none from `OEMRules.Cluster.lastLevel` on.
/// Points are projected at zoom 0 (x, −z) and gathered greedily, each into the
/// nearest group whose mean lies within the radius on screen at that level,
/// found through a grid of radius-sized cells (the nine around the point).
/// Pure; results depend only on the points, so a caller may keep them per level.
enum OEMClustering {
    static func level(zoom: Double) -> Int { Int((zoom + 0.5).rounded(.down)) }

    static func markers(_ points: [OEMPoint], types: OEMTypes, zoom: Double) -> [OEMCluster] {
        let level = self.level(zoom: zoom)
        var byType: [String: [Int]] = [:], order: [String] = []
        var markers: [OEMCluster] = []
        for (index, point) in points.enumerated() {
            guard level < OEMRules.Cluster.lastLevel, types[point.type]?.gathers == true else {
                markers.append(OEMCluster(type: point.type, position: point.position, members: [index]))
                continue
            }
            if byType[point.type] == nil { order.append(point.type) }
            byType[point.type, default: []].append(index)
        }
        let scale = pow(2, Double(level)), radius = OEMRules.Cluster.radius
        for type in order {
            markers += gather(byType[type] ?? [], of: points, scale: scale, radius: radius).map {
                OEMCluster(type: type, position: OEMMapPoint(x: $0.x, z: -$0.y), members: $0.members)
            }
        }
        return markers
    }

    private struct Cell: Hashable { let x: Int, y: Int }
    private struct Bucket { var members: [Int]; var x: Double, y: Double, sumX: Double, sumY: Double; var cell: Cell }

    private static func gather(_ indices: [Int], of points: [OEMPoint], scale: Double, radius: Double) -> [Bucket] {
        var buckets: [Bucket] = [], cells: [Cell: [Int]] = [:]
        func cell(_ x: Double, _ y: Double) -> Cell {
            Cell(x: Int((x * scale / radius).rounded(.down)), y: Int((y * scale / radius).rounded(.down)))
        }
        for index in indices {
            let x = points[index].x, y = -points[index].z
            let home = cell(x, y)
            var nearest: Int?, distance = radius * radius
            for dx in -1...1 {
                for dy in -1...1 {
                    for candidate in cells[Cell(x: home.x + dx, y: home.y + dy)] ?? [] {
                        let bucket = buckets[candidate]
                        let squared = ((x - bucket.x) * (x - bucket.x) + (y - bucket.y) * (y - bucket.y)) * scale * scale
                        if squared < distance {
                            distance = squared; nearest = candidate
                        }
                    }
                }
            }
            guard let found = nearest else {
                cells[home, default: []].append(buckets.count)
                buckets.append(Bucket(members: [index], x: x, y: y, sumX: x, sumY: y, cell: home))
                continue
            }
            buckets[found].members.append(index)
            buckets[found].sumX += x; buckets[found].sumY += y
            let count = Double(buckets[found].members.count)
            buckets[found].x = buckets[found].sumX / count; buckets[found].y = buckets[found].sumY / count
            let next = cell(buckets[found].x, buckets[found].y)
            if next != buckets[found].cell {
                cells[buckets[found].cell]?.removeAll { $0 == found }
                buckets[found].cell = next
                cells[next, default: []].append(found)
            }
        }
        return buckets
    }
}

/// One marker per type per spot, at every zoom: points of one type whose
/// markers would overlap are drawn as one marker with a count. Markers of
/// different types never merge. Collected points and points on other floors
/// count inside their type's group (OEM's way, Q3).
///
/// - Level = the zoom rounded. Distances are measured at the level's lowest
///   zoom (scale 2^max(minimum zoom, level − `Cluster.levelEdge`)), so no two
///   same-type markers overlap anywhere in the level.
/// - A point joins the nearest group of its type (by the larger of the x and
///   y gaps) whose mean is closer than one marker width on both axes, found
///   through a grid of width-sized cells (the nine around the point); the
///   mean moves as points join. A clean-up pass then merges groups whose means
///   ended within one width, until nothing changes (at most `Cluster.mergePasses`).
/// - Members keep the order given; the mean is the marker's position.
/// Pure; a caller may keep the result per level.
enum OEMGrouping {
    static func level(zoom: Double) -> Int { Int((zoom + 0.5).rounded(.down)) }

    /// Box px per map unit where a level's groups are measured.
    static func scale(level: Int, minimumZoom: Double) -> Double {
        pow(2, max(minimumZoom, Double(level) - OEMRules.Cluster.levelEdge))
    }

    /// A marker's width (its hit square's side): framed or bare.
    static func width(_ type: OEMType?) -> Double {
        Double(type?.noFrame == true ? OEMRules.Marker.bareHitSize : OEMRules.Marker.framedHitSize)
    }

    /// The markers of `indices` (into `points`) at `scale`, each type's
    /// grouped with its own `width`, the types in order of first appearance.
    static func groups(_ indices: [Int], of points: [OEMPoint], width: (String) -> Double, scale: Double) -> [OEMCluster] {
        var byType: [String: [Int]] = [:], order: [String] = []
        for index in indices {
            let type = points[index].type
            if byType[type] == nil { order.append(type) }
            byType[type, default: []].append(index)
        }
        return order.flatMap { type in
            gather(byType[type] ?? [], of: points, reach: width(type) / scale).map {
                OEMCluster(type: type, position: OEMMapPoint(x: $0.x, z: -$0.y), members: $0.members)
            }
        }
    }

    /// The first level from `from` up to `maximumLevel` at which one type's
    /// `members` form two or more markers, or nil (they share one spot, or
    /// stay together to the top). Levels where the members' extent fits
    /// within one width are skipped: there any mean is within one width of
    /// every member, so they cannot part.
    static func splitLevel(_ members: [Int], of points: [OEMPoint], width: Double, from: Int, maximumLevel: Int, minimumZoom: Double) -> Int? {
        guard members.count > 1, from <= maximumLevel else { return nil }
        let xs = members.map { points[$0].x }, zs = members.map { points[$0].z }
        let extent = max(xs.max()! - xs.min()!, zs.max()! - zs.min()!)
        guard extent > 0 else { return nil }
        for level in from...maximumLevel {
            let scale = self.scale(level: level, minimumZoom: minimumZoom)
            guard extent * scale >= width else { continue }
            if gather(members, of: points, reach: width / scale).count > 1 { return level }
        }
        return nil
    }

    private struct Cell: Hashable { let x: Int, y: Int }
    private struct Bucket { var members: [Int]; var x: Double, y: Double, sumX: Double, sumY: Double }

    /// One type's points, projected at zoom 0 (x, −z), grouped within `reach` map units.
    private static func gather(_ indices: [Int], of points: [OEMPoint], reach: Double) -> [Bucket] {
        guard reach > 0, reach.isFinite else { return indices.map { Bucket(members: [$0], x: points[$0].x, y: -points[$0].z, sumX: points[$0].x, sumY: -points[$0].z) } }
        func cell(_ x: Double, _ y: Double) -> Cell { Cell(x: Int((x / reach).rounded(.down)), y: Int((y / reach).rounded(.down))) }
        func gap(_ x: Double, _ y: Double, _ bucket: Bucket) -> Double { max(abs(x - bucket.x), abs(y - bucket.y)) }
        var buckets: [Bucket] = [], homes: [Cell] = [], cells: [Cell: [Int]] = [:]
        func move(_ index: Int) {
            let next = cell(buckets[index].x, buckets[index].y)
            guard next != homes[index] else { return }
            cells[homes[index]]?.removeAll { $0 == index }
            homes[index] = next
            cells[next, default: []].append(index)
        }
        for index in indices {
            let x = points[index].x, y = -points[index].z
            let home = cell(x, y)
            var nearest: Int?, distance = reach
            for dx in -1...1 {
                for dy in -1...1 {
                    for candidate in cells[Cell(x: home.x + dx, y: home.y + dy)] ?? [] where gap(x, y, buckets[candidate]) < distance {
                        distance = gap(x, y, buckets[candidate]); nearest = candidate
                    }
                }
            }
            guard let found = nearest else {
                cells[home, default: []].append(buckets.count)
                homes.append(home)
                buckets.append(Bucket(members: [index], x: x, y: y, sumX: x, sumY: y))
                continue
            }
            buckets[found].members.append(index)
            buckets[found].sumX += x; buckets[found].sumY += y
            let count = Double(buckets[found].members.count)
            buckets[found].x = buckets[found].sumX / count; buckets[found].y = buckets[found].sumY / count
            move(found)
        }
        // Clean-up: merge groups whose means drifted within the reach.
        var alive = Array(repeating: true, count: buckets.count), mixed = Array(repeating: false, count: buckets.count)
        for _ in 0..<OEMRules.Cluster.mergePasses {
            var merged = false
            for index in buckets.indices where alive[index] {
                let home = homes[index]
                for dx in -1...1 {
                    for dy in -1...1 {
                        for other in cells[Cell(x: home.x + dx, y: home.y + dy)] ?? [] where other != index && alive[other]
                            && gap(buckets[other].x, buckets[other].y, buckets[index]) < reach {
                            buckets[index].members += buckets[other].members
                            buckets[index].sumX += buckets[other].sumX; buckets[index].sumY += buckets[other].sumY
                            alive[other] = false; mixed[index] = true
                            cells[homes[other]]?.removeAll { $0 == other }
                            merged = true
                        }
                    }
                }
                let count = Double(buckets[index].members.count)
                buckets[index].x = buckets[index].sumX / count; buckets[index].y = buckets[index].sumY / count
                move(index)
            }
            guard merged else { break }
        }
        let kept = buckets.indices.filter { alive[$0] }
        guard kept.contains(where: { mixed[$0] }) else { return kept.map { buckets[$0] } }
        let rank = Dictionary(indices.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return kept.map { index in
            var bucket = buckets[index]
            if mixed[index] { bucket.members.sort { rank[$0, default: 0] < rank[$1, default: 0] } }
            return bucket
        }
    }
}

// MARK: - Point links

/// `oem.re/{token}` for a point (D15): v = (id × 25214903917 + 11) mod 2^36,
/// in base 62 (0-9a-zA-Z) padded to 7 characters. IDs are all digits and below 2^36.
enum OEMPointLink {
    static func token(for id: String) -> String? {
        let rules = OEMRules.PointLink.self
        let modulus = UInt64(1) << rules.bits
        guard !id.isEmpty, id.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }), let value = UInt64(id), value < modulus else {
            return nil
        }
        // The product passes 2^64; 2^36 divides 2^64, so its low bits (the
        // wrapped partial value) are the product modulo 2^36.
        let product = value.multipliedReportingOverflow(by: rules.multiplier).partialValue
        var remaining = product.addingReportingOverflow(rules.increment).partialValue & (modulus - 1)
        var token: [Character] = []
        let base = UInt64(rules.alphabet.count)
        repeat {
            token.append(rules.alphabet[Int(remaining % base)])
            remaining /= base
        } while remaining > 0
        while token.count < rules.length { token.append("0") }
        return String(token.reversed())
    }

    static func url(for id: String) -> URL? {
        token(for: id).flatMap { URL(string: OEMRules.Channel.pointLinkBase + $0) }
    }
}

// MARK: - Place names

/// OEM's text shown as data (place, region and game names): a middle dot
/// between words is shown as a space (D11), runs of spaces collapse.
enum OEMText {
    /// U+00B7 and the characters drawn like it (Greek ano teleia, hyphenation
    /// point, dot operator). The katakana middle dots stay, as in the app's
    /// own Japanese text (ロドス・アイランド).
    static let middleDots: Set<Character> = ["\u{00B7}", "\u{0387}", "\u{2027}", "\u{22C5}"]

    static func display(_ text: String) -> String {
        guard text.contains(where: { middleDots.contains($0) }) else { return text }
        let spaced = String(text.map { middleDots.contains($0) ? " " : $0 })
        return spaced.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
    }
}

/// App languages to OEM's locales, and OEM's fallback between locales.
enum OEMLocale {
    /// The OEM locale for an app language; System follows L10n's resolved language.
    static func requested(for language: AppLanguage = L10n.language) -> String {
        switch language {
        case .system: return requested(for: SystemLanguages.current.language)
        case .english: return "en-US"
        case .simplifiedChinese: return "zh-CN"
        case .traditionalChinese: return "zh-HK"
        case .japanese: return "ja-JP"
        case .korean: return "ko-KR"
        }
    }

    /// OEM's rule: an exact match (any case, "_" as "-"); then Chinese with
    /// hant, tw, hk or mo as zh-HK and other Chinese as zh-CN; then the first
    /// locale of the same language; then `fallback`.
    static func resolve(_ requested: String, available: [String], fallback: String) -> String {
        let locale = requested.replacingOccurrences(of: "_", with: "-").lowercased()
        if let exact = available.first(where: { $0.lowercased() == locale }) { return exact }
        if locale.hasPrefix("zh") {
            let chinese = ["hant", "tw", "hk", "mo"].contains(where: locale.contains) ? "zh-HK" : "zh-CN"
            if available.contains(chinese) { return chinese }
        }
        let language = locale.split(separator: "-").first.map(String.init) ?? locale
        return available.first { $0.lowercased().split(separator: "-").first.map(String.init) == language } ?? fallback
    }
}

/// One locale's `places.json`: names by text key.
struct OEMPlaces: Equatable {
    let locale: String
    let names: [String: String]

    static func decode(_ data: Data, locale: String) throws -> OEMPlaces {
        guard let names = try? JSONDecoder().decode([String: Failable<String>].self, from: data) else { throw OEMLoadError.invalidData }
        return OEMPlaces(locale: locale, names: names.compactMapValues(\.value))
    }

    func text(_ key: String) -> String? { names[key].map(OEMText.display) }
}

/// A place name on the map (pixel position).
struct OEMLabel: Equatable {
    enum Kind: String, Decodable { case site, sub }
    let id: String
    let kind: Kind
    let x: Double
    let z: Double
    let textKey: String?

    /// The name in `places`, else the last segment of the label's ID.
    func text(_ places: OEMPlaces?) -> String {
        if let key = textKey, let name = places?.text(key), !name.isEmpty { return name }
        return OEMText.display(id.split(separator: "/").last.map(String.init) ?? id)
    }
}

/// A region's area outlines (`boundaries/<region>.json`, `{boundaries: [{id,
/// rings: [[{x, z}]]}]}` in OEM pixels, the manifest bounds' sign), on the
/// plane by area ID (the file's order differs from the manifest's). Rings of
/// fewer than three usable points are left out.
enum OEMBoundaries {
    static func decode(_ data: Data, region: OEMRegion) throws -> [String: [[CGPoint]]] {
        struct Point: Decodable { let x: Double; let z: Double }
        struct Area: Decodable { let id: String; let rings: [[Point]] }
        struct File: Decodable { let boundaries: [Failable<Area>] }
        guard let file = try? JSONDecoder().decode(File.self, from: data) else { throw OEMLoadError.invalidData }
        var outlines: [String: [[CGPoint]]] = [:]
        for area in file.boundaries.compactMap(\.value) {
            let rings = area.rings.filter { $0.count >= 3 && $0.allSatisfy { $0.x.isFinite && $0.z.isFinite } }
                .map { $0.map { region.plane(pixelX: $0.x, z: $0.z) } }
            if !rings.isEmpty { outlines[area.id, default: []] += rings }
        }
        return outlines
    }
}

enum OEMLabels {
    /// A region's label file; labels placed in another region are left out.
    static func decode(_ data: Data, regionID: String) throws -> [OEMLabel] {
        struct Position: Decodable { let regionId: String?; let x: Double; let z: Double }
        struct Raw: Decodable { let id: String; let type: OEMLabel.Kind; let position: Position; let textKey: String? }
        guard let raw = try? JSONDecoder().decode([Failable<Raw>].self, from: data) else { throw OEMLoadError.invalidData }
        return raw.compactMap { entry in
            guard let label = entry.value, label.position.regionId == nil || label.position.regionId == regionID,
                  label.position.x.isFinite, label.position.z.isFinite else { return nil }
            return OEMLabel(id: label.id, kind: label.type, x: label.position.x, z: label.position.z, textKey: label.textKey)
        }
    }

    /// OEM's zoom rule: at or below `OEMRules.Labels.subZoom`, the sub-area
    /// names (when there are any); above it, the site names.
    static func shown(_ labels: [OEMLabel], zoom: Double) -> [OEMLabel] {
        let subs = labels.filter { $0.kind == .sub }
        if zoom <= OEMRules.Labels.subZoom, !subs.isEmpty { return subs }
        return labels.filter { $0.kind == .site }
    }
}

// MARK: - Type names

/// Type and category names from Atlos, built into the app
/// (`Resources/OEM/OEMTypeNames.json`, written by the local refresh script
/// from the Atlos commit the release was built from); OEM's data channel
/// publishes none. The raw text is kept and shown through `OEMText.display`
/// (D11). Columns are OEM locales (zh-HK holds Atlos's zh-TW text, as Atlos
/// reads it); another locale reads its closest column (`OEMLocale.resolve`),
/// else en-US.
struct OEMTypeNames: Equatable {
    let locales: [String]
    private let ranks: [String: Int]
    private let names: [String: [String]]
    private let categories: [String: [String]]

    /// The app's table, read wherever the loader runs (`HUDResources`), or
    /// nil when it is missing or unreadable.
    static func builtIn() -> OEMTypeNames? {
        guard let url = HUDResources.url(for: OEMRules.Bundle.folder + "/" + OEMRules.Bundle.namesFile),
              let data = try? WorldMapBinaryReader.data(at: url, bytes: 1...OEMRules.Network.jsonMaximumBytes) else { return nil }
        return try? decode(data)
    }

    /// `{"locales": [...], "order": [keys], "names": {key: [text per locale]},
    /// "categories": {sub: [text per locale]}}`; rows of another width are left out.
    static func decode(_ data: Data) throws -> OEMTypeNames {
        struct Raw: Decodable {
            let locales: [String]
            let order: [String]?
            let names: [String: [String]]?
            let categories: [String: [String]]?
        }
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data), !raw.locales.isEmpty else { throw OEMLoadError.invalidData }
        var ranks: [String: Int] = [:]
        for (index, key) in (raw.order ?? []).enumerated() where ranks[key] == nil { ranks[key] = index }
        let width = raw.locales.count
        return OEMTypeNames(locales: raw.locales, ranks: ranks, names: (raw.names ?? [:]).filter { $0.value.count == width },
                            categories: (raw.categories ?? [:]).filter { $0.value.count == width })
    }

    /// The type's own name, or nil (Archives and NPC points have none: OEM's
    /// data merges each into one type).
    func type(_ key: String, locale: String) -> String? { text(names[key], locale: locale) }

    /// A sub-category's name in OEM's words.
    func category(_ sub: String, locale: String) -> String? { text(categories[sub], locale: locale) }

    /// The type's place in Atlos's type list (the filter panel's order inside a card).
    func rank(_ key: String) -> Int? { ranks[key] }

    private func text(_ row: [String]?, locale: String) -> String? {
        guard let row, let column = locales.firstIndex(of: OEMLocale.resolve(locale, available: locales, fallback: OEMRules.Channel.fallbackLocale)) else {
            return nil
        }
        let text = OEMText.display(row[column])
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}

// MARK: - Loaded content

/// A loaded release: its manifest, types, one locale's place names and the type names.
struct OEMRelease {
    let manifest: OEMManifest
    let types: OEMTypes
    let places: OEMPlaces?
    /// The built-in type names, or nil when the table cannot be read.
    let names: OEMTypeNames?
    /// OEM published a manifest this build cannot read; this is the last
    /// release it can (kept or built in), shown with "Map data needs an app update" (Q19).
    var updateNeeded = false

    /// The same release with another locale's place names (the app language changed).
    func with(places: OEMPlaces?) -> OEMRelease {
        OEMRelease(manifest: manifest, types: types, places: places, names: names, updateNeeded: updateNeeded)
    }

    /// A type's shown name: its own, else its category's, else its key as text
    /// (only when the table cannot be read or OEM adds a category after this build).
    func typeName(_ key: String, locale: String) -> String {
        names?.type(key, locale: locale) ?? types[key].flatMap { names?.category($0.sub, locale: locale) } ?? OEMText.display(key)
    }

    /// A sub-category's shown title: OEM's words, else its key as text.
    func categoryName(_ sub: String, locale: String) -> String {
        names?.category(sub, locale: locale) ?? OEMText.display(sub)
    }

    /// Release, region and floor IDs used as folder names and keys: 1 to 64
    /// letters, digits, "_", "-" or ".", never "." or "..".
    static func isSafeIdentifier(_ value: String) -> Bool {
        (1...64).contains(value.count) && value != "." && value != ".."
            && value.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || "_-.".unicodeScalars.contains($0) }
    }
}

/// A loaded region: its points (every point file), place names and area
/// outlines, and what the filter panel lists. Assembled off the main thread
/// (the loader's queue).
struct OEMRegionContent {
    let regionID: String
    /// Exact duplicates are dropped (same type, position, height and floor,
    /// the first kept): OEM draws and counts one of each.
    let points: [OEMPoint]
    let labels: [OEMLabel]
    /// The types its points use, sorted (the map groups them for the icons it asks for).
    let typeKeys: [String]
    /// Sub-category to its types that have points here and are in `type.json`
    /// (a type without one has no icon and is never drawn), in Atlos's order
    /// (`OEMTypeNames.rank`), keys the table lacks after them by key.
    let sections: [String: [String]]
    /// Points per type, and each type's points (indices into `points`, in order).
    let totals: [String: Int]
    let indicesByType: [String: [Int]]
    /// Each area's outline rings on the plane, by area ID (`OEMBoundaries`).
    let outlines: [String: [[CGPoint]]]

    init(regionID: String, points rows: [OEMPoint], labels: [OEMLabel], types: OEMTypes? = nil, names: OEMTypeNames? = nil,
         outlines: [String: [[CGPoint]]] = [:]) {
        struct Spot: Hashable { let type: String, x: UInt64, z: UInt64, height: UInt64?, tier: Int }
        var seen = Set<Spot>(), points: [OEMPoint] = [], indices: [String: [Int]] = [:]
        points.reserveCapacity(rows.count)
        for point in rows where seen.insert(Spot(type: point.type, x: point.x.bitPattern, z: point.z.bitPattern,
                                                height: point.height?.bitPattern, tier: point.tier)).inserted {
            indices[point.type, default: []].append(points.count)
            points.append(point)
        }
        var sections: [String: [String]] = [:]
        for key in indices.keys { if let sub = types?[key]?.sub { sections[sub, default: []].append(key) } }
        for (sub, keys) in sections {
            sections[sub] = keys.sorted { (names?.rank($0) ?? .max, $0) < (names?.rank($1) ?? .max, $1) }
        }
        self.regionID = regionID; self.points = points; self.labels = labels; self.outlines = outlines
        self.typeKeys = indices.keys.sorted()
        self.sections = sections
        totals = indices.mapValues(\.count)
        indicesByType = indices
    }
}
