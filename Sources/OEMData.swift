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
    /// The address is not on OEM's allow-list (`OEMTransport.isAllowed`); it is never requested.
    case refused
    case http(Int)
    case tooLarge
    case redirect
    case transport
    /// The Mac has no connection (the 3D Map words this one apart).
    case offline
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

    var filename: String { path.split(separator: "/").last.map(String.init) ?? path }

    /// The file's own name without its extension (a point file's subregion, "VL_2").
    var stem: String {
        let name = filename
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

/// OEM's labels for its own controls (the English locale's `brandName` is the credit line's name).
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
    /// The route files and how to read them, or nil when the release has
    /// none this build reads (routes are extras: the release still opens).
    let behaviors: OEMBehaviorIndex?
    let layers: OEMLayerIndex?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, gameVersion, gameBuild, releaseId, defaultRegionId, regions, types, pointIndex, locales, controls, fallbackLocale
        case behaviors, layers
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
        behaviors = try? container.decodeIfPresent(OEMBehaviorIndex.self, forKey: .behaviors)
        // The bundled 2D snapshot predates layers. Only that snapshot uses
        // the separate SDK catalog. A malformed live catalog disables 3D.
        if !container.contains(.layers), releaseId == OEMRules.Bundle.preLayersRelease {
            layers = OEMBundle.app()?.atlos("layers").flatMap { try? JSONDecoder().decode(OEMLayerIndex.self, from: $0) }
        } else {
            layers = try? container.decodeIfPresent(OEMLayerIndex.self, forKey: .layers)
        }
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

    /// When OEM generated the release a manifest describes (its
    /// `generatedAt`, ISO 8601 with milliseconds as OEM writes it), read
    /// without decoding the rest; nil when it has none.
    static func generated(_ data: Data) -> Date? {
        struct Stamp: Decodable { let generatedAt: String? }
        guard let text = (try? JSONDecoder().decode(Stamp.self, from: data))?.generatedAt else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }

    func region(_ id: String) -> OEMRegion? { regions.first { $0.id == id } }

    /// Every JSON file the release names (the types, point index, place
    /// names, each region's points, labels and outlines, and the route files).
    var files: [OEMAsset] {
        let release = [types] + (pointIndex.map { [$0] } ?? []) + locales.values.sorted { $0.path < $1.path }
        let routes: [OEMAsset] = behaviors?.files.values.sorted { $0.path < $1.path } ?? []
        return release + regions.flatMap { $0.points + [$0.labels, $0.boundaries].compactMap { $0 } } + routes
    }
    /// The manifest's default region when it has it, else its first.
    var defaultRegion: OEMRegion { defaultRegionId.flatMap(region) ?? regions[0] }

    /// The place-name locale for `requested` among the published ones (`OEMLocale.resolve`).
    func locale(for requested: String) -> String {
        OEMLocale.resolve(requested, available: locales.keys.sorted(), fallback: fallbackLocale ?? OEMRules.Channel.fallbackLocale)
    }

    /// The region, subregion and map point of a live reading's x and z
    /// (`OEMLevelTable`, `OEMGameTransform.game(reading:)`), or nil for an
    /// unknown map or level ID or a region this release lacks.
    func locate(mapID: String?, levelID: String?, gameX: Double, gameZ: Double) -> OEMLocation? {
        guard gameX.isFinite, gameZ.isFinite, let place = OEMLevelTable.place(mapID: mapID, levelID: levelID),
              let region = region(place.regionID) else { return nil }
        let subregion = place.subregionID.flatMap { id in region.subregions.first { $0.id == id } }
        let transform = region.transform(subregion: subregion?.id), game = transform.game(reading: SIMD2(gameX, gameZ))
        let point = transform.map(gameX: game.x, gameZ: game.y)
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

/// Game X / Z in OEM's data frame (its points and 3D files) to map
/// coordinates: `rotateClockwise90` regions (Dijiang) swap the axes first
/// (map x from game z, map z from −game x). A live reading comes into that
/// frame through `game(reading:)`.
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

    /// A live reading's x and z (or a way between two readings) in OEM's
    /// data frame. The game's readings are not turned with the data: OEM's
    /// map places them on its floor plans as they come, a reading's x along
    /// the map's x and its z along the map's z (OEM commit f4f45a70, "align
    /// live Dijiang positions with the 2D floor plan"), and OEM's 3D files
    /// hold Dijiang's ship at (−z, y, x) of a reading. So on a
    /// `rotateClockwise90` region the reading (x, z) is the data's (−z, x);
    /// elsewhere it is the data's as it comes.
    func game(reading: SIMD2<Double>) -> SIMD2<Double> {
        rotateClockwise90 ? SIMD2(-reading.y, reading.x) : reading
    }
}

// MARK: - Regions and tiles

/// One tile address: OEM's zoom level and its column and row there.
struct OEMTile: Hashable {
    let z: Int
    let x: Int
    let y: Int
}

/// The website publishes a version per region and matching light and night
/// rows. Keep only those data tables. The downloaded program is never run.
enum OEMSatellite {
    typealias Pair = (day: OEMTileLayer, night: OEMTileLayer)
    typealias Rows = [String: [Int]]
    struct Table: Codable {
        let version: String
        let coverage: [String: [String: Rows]]
    }
    struct Record: Codable {
        let bundled: URL
        let script: URL
        let validators: OEMTransport.Validators
        let checked: Date
        let tables: [String: Table]
    }

    static let bundledPairs: [String: Pair] = {
        guard let data = OEMBundle.app()?.atlos("satellite"),
              let tables = try? JSONDecoder().decode([String: Table].self, from: data) else { return [:] }
        return pairs(tables) ?? [:]
    }()

    static func pairs(_ tables: [String: Table], replacing previous: [String: Pair] = [:]) -> [String: Pair]? {
        var pairs: [String: Pair] = [:]
        for (id, table) in tables {
            guard let pair = OEMRegion.satellitePair(table, region: id) else { return nil }
            pairs[id] = pair
        }
        // A truncated deployment must not drop an existing region or zoom.
        for (id, old) in previous {
            guard let next = pairs[id], next.day.maxNativeZoom >= old.day.maxNativeZoom else { return nil }
        }
        return pairs.isEmpty ? nil : pairs
    }

    /// Both sources.json and the site home page name the entry script.
    static func entry(in data: Data) -> URL? {
        let pattern = OEMRules.Atlos.scriptPattern
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let text = String(decoding: data, as: UTF8.self) as NSString
        let urls = Set(expression.matches(in: text as String, range: NSRange(location: 0, length: text.length))
            .map { text.substring(with: $0.range) })
        guard urls.count == 1, let only = urls.first else { return nil }
        return URL(string: only)
    }

    static func tables(in script: Data) -> [String: Table]? {
        let text = String(decoding: script, as: UTF8.self)
        guard let start = text.range(of: "satellite:{"), let end = text[start.upperBound...].firstIndex(of: "}") else { return nil }
        var versions: [String: String] = [:]
        for item in text[start.upperBound..<end].split(separator: ",") {
            let fields = item.split(separator: ":")
            guard fields.count == 2, fields[1].first == "\"", fields[1].last == "\"" else { return nil }
            let key = String(fields[0]), value = String(fields[1].dropFirst().dropLast())
            guard OEMRelease.isSafeIdentifier(value), versions.updateValue(value, forKey: key) == nil else { return nil }
        }

        // Ignore the separate tables for standard floors and other site data.
        typealias Coverage = [String: [String: [String: Rows]]]
        var result: [String: Table] = [:]
        for part in text.components(separatedBy: "JSON.parse('").dropFirst() {
            guard let end = part.firstIndex(of: "'") else { continue }
            let body = part[..<end]
            guard body.contains(#""night":{"#), let regions = try? JSONDecoder().decode(Coverage.self, from: Data(body.utf8)),
                  Set(regions.keys) == Set(versions.keys) else { continue }
            guard result.isEmpty else { return nil }
            for (id, zooms) in regions where zooms.values.contains(where: { $0["night"] != nil }) {
                guard let version = versions[id] else { return nil }
                let rows = zooms.compactMapValues { variants -> [String: Rows]? in
                    guard let day = variants["light"], day == variants["night"] else { return nil }
                    return [OEMRules.Channel.mainFloor: day]
                }
                guard rows.count == zooms.count else { return nil }
                result[id] = Table(version: version, coverage: rows)
            }
        }
        return result.isEmpty ? nil : result
    }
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
    let origin: URL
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
         coverage: [Int: [Int: [Int]]], versions: [Int: [Int: [String]]], origin: URL = OEMRules.Channel.base) {
        self.origin = origin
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
    func address(for tile: OEMTile, base: URL? = nil) -> (url: URL, version: String?)? {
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
        return OEMPath.join(path, base: base ?? origin).map { ($0, lookup.version) }
    }

    func url(for tile: OEMTile, base: URL? = nil) -> URL? { address(for: tile, base: base)?.url }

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
    /// The main floor's satellite view; nil when the region has none it can show (`satelliteView`).
    let satellite: OEMTileLayer?
    var lighting: OEMSatellite.Pair?
    var hasSatellite: Bool { lighting != nil || satellite != nil }
    let subregions: [OEMSubregion]
    let points: [OEMAsset]
    let labels: OEMAsset?
    let boundaries: OEMAsset?

    private enum CodingKeys: String, CodingKey {
        case id, name, locales, dimensions, boundsOffset, gameTransform, tileSize, minZoom, maxNativeZoom, maxZoom
        case initialView, floors, satellite, subregions, points, coverage, labels, boundaries
    }
    /// Use the same template, zoom and row checks as SDK floors for both sources.
    static func satellitePair(_ table: OEMSatellite.Table, region: String) -> OEMSatellite.Pair? {
        guard OEMLayerJSON.matches(region, #"^[A-Za-z0-9_]{1,64}$"#), OEMRelease.isSafeIdentifier(table.version),
              let zoom = table.coverage.keys.compactMap(Int.init).max(), zoomLimit.contains(zoom),
              Set(table.coverage.keys) == Set((0...zoom).map(String.init)) else { return nil }
        // Limit site coordinates before lookup adds up the column widths.
        for floors in table.coverage.values {
            guard let rows = floors[OEMRules.Channel.mainFloor], !rows.isEmpty else { return nil }
            for (key, columns) in rows {
                guard Int16(key).map(String.init) == key, !columns.isEmpty,
                      columns.allSatisfy({ Int16(exactly: $0) != nil }) else { return nil }
            }
        }
        func view(_ variant: String) throws -> OEMTileLayer {
            let template = "\(region)/\(variant)/{z}/{x}_{y}.webp?v=\(table.version)"
            let floor = Floor(id: variant, tileTemplate: template, tileVersions: nil, maxNativeZoom: zoom, coverage: nil)
            let rows = table.coverage.mapValues { [variant: $0[OEMRules.Channel.mainFloor] ?? [:]] }
            return try layer(floor, regionID: region, coverage: rows, satellite: true, nativeZoom: zoom, origin: OEMRules.Atlos.satellite)
        }
        guard let day = try? view("light"), day.extents.count == zoom + 1, let night = try? view("night") else { return nil }
        return (day, night)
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
        let layers = try floors.map { try Self.layer($0, regionID: id, coverage: coverage, satellite: false, nativeZoom: nativeZoom) }
        self.floors = layers
        lighting = OEMSatellite.bundledPairs[id]
        self.satellite = satellite.flatMap { Self.satelliteView($0, main: Self.mainFloor(of: layers), regionID: id, nativeZoom: nativeZoom) }
        subregions = (try? container.decodeIfPresent([Failable<OEMSubregion>].self, forKey: .subregions))?.compactMap(\.value) ?? []
        self.points = points
        self.labels = labels
        boundaries = (try? container.decodeIfPresent(OEMAsset.self, forKey: .boundaries)).flatMap { $0.isValid ? $0 : nil }
    }

    private static let zoomLimit = 0...10

    /// One floor's (or the satellite view's) images, checked: a template on the
    /// data host with {z}, {x} and {y}, even and ordered column pairs.
    private static func layer(_ floor: Floor, regionID: String, coverage source: [String: [String: [String: [Int]]]], satellite: Bool,
                              nativeZoom: Int, origin: URL = OEMRules.Channel.base) throws -> OEMTileLayer {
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
                            coverage: rows, versions: versions, origin: origin)
    }

    /// The main floor's satellite view, or nil when it fails its checks
    /// (`layer`), belongs to another floor or covers no tile: OEM's site
    /// offers Satellite only where the main floor's satellite coverage has
    /// rows (`hasSatelliteTiles`). A bad satellite costs the region its
    /// Satellite only, never the region or its map.
    private static func satelliteView(_ floor: Floor, main: OEMTileLayer, regionID: String, nativeZoom: Int) -> OEMTileLayer? {
        guard floor.id == main.id, let source = floor.coverage,
              let view = try? layer(floor, regionID: regionID, coverage: source, satellite: true, nativeZoom: nativeZoom),
              !view.extents.isEmpty else { return nil }
        return view
    }

    /// 2^`maxNativeZoom`: OEM pixels (and plane units) per map unit.
    var pixelScale: Double { pow(2, Double(maxNativeZoom)) }

    /// The base floor: M when the region has it, else its first (OEM's rule).
    var mainFloor: OEMTileLayer { Self.mainFloor(of: floors) }
    private static func mainFloor(of floors: [OEMTileLayer]) -> OEMTileLayer { floors.first { $0.id == OEMRules.Channel.mainFloor } ?? floors[0] }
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

/// A point type from `type.json`. Its icons' checked addresses are worked
/// out once, where `type.json` is decoded (off the main thread), so a region
/// change or a paint only looks them up.
struct OEMType: Equatable {
    let key: String
    let main: String
    let sub: String
    /// Icon path on the data host (content-addressed under `/marker/assets/{sha}/`).
    let icon: String
    /// Drawn as the bare icon (50 × 50) instead of the framed marker.
    let noFrame: Bool
    let subIcon: String?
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
    }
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
            guard x.isFinite, z.isFinite, OEMRules.Points.idLength.contains(id.count), !type.isEmpty, type.count <= 64 else {
                throw OEMLoadError.invalidData
            }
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

    /// The tier a floor ID names (`from`'s inverse); nil for any other ID.
    static func tier(of id: String) -> Int? {
        if id == OEMRules.Channel.mainFloor { return 0 }
        guard let kind = id.first, kind == "L" || kind == "B", let number = Int(id.dropFirst()), number > 0, from(tier: kind == "B" ? -number : number) == id else {
            return nil
        }
        return kind == "B" ? -number : number
    }
}

// MARK: - Groups

/// A marker on the map: one point, or several points of one type grouped.
struct OEMCluster: Equatable {
    let type: String
    /// The members' mean position (normalized map coordinates).
    let position: OEMMapPoint
    /// Indices into the grouped points, in their order.
    let members: [Int]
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

    /// A marker's drawn width: a framed marker's ring, or a bare icon's
    /// square (its hit square), so two markers of a type one width apart never touch.
    static func width(_ type: OEMType?) -> Double {
        Double(type?.noFrame == true ? OEMRules.Marker.bareHitSize : OEMRules.Marker.framedWidth)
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

    /// One spot of `gather`: its members (the given indices) and their mean position.
    struct Spot: Equatable {
        let members: [Int]
        let x: Double
        let y: Double
    }

    /// The same grouping on positions in any one plane (the 3D Map passes
    /// screen px with a reach of one marker width): `members[k]` stands at
    /// `positions[k]`. Members of a spot keep the order given.
    static func gather(_ members: [Int], at positions: [CGPoint], reach: Double) -> [Spot] {
        precondition(members.count == positions.count)
        return gather(members, plane: positions.map { (x: Double($0.x), y: Double($0.y)) }, reach: reach).map {
            Spot(members: $0.members, x: $0.x, y: $0.y)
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
        gather(indices, plane: indices.map { (x: points[$0].x, y: -points[$0].z) }, reach: reach)
    }

    /// `members[k]` at `positions[k]`, grouped within `reach` (see the type's notes).
    private static func gather(_ indices: [Int], plane positions: [(x: Double, y: Double)], reach: Double) -> [Bucket] {
        guard reach > 0, reach.isFinite else {
            return zip(indices, positions).map { Bucket(members: [$0], x: $1.x, y: $1.y, sumX: $1.x, sumY: $1.y) }
        }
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
        for (index, position) in zip(indices, positions) {
            let x = position.x, y = position.y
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

/// A point's page on OEM's site (D15, `OEMRules.Site`): the token is
/// v = (id × 25214903917 + 11) mod 2^36, in base 62 (0-9a-zA-Z) padded to 7
/// characters. IDs are all digits and below 2^36.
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

    /// The point's page on the site for `language` (the HUD's by default).
    static func url(for id: String, language: AppLanguage = L10n.resolvedLanguage) -> URL? {
        token(for: id).flatMap { URL(string: OEMRules.Site.addresses(for: language).point + $0) }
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

extension OEMLabel.Kind {
    /// OEM's look for a name of this kind (`OEMRules.Labels`): a site name
    /// upper case and tracked, a sub-area name larger and bolder.
    var style: HUDTextStyle {
        let rules = OEMRules.Labels.self
        return self == .site
            ? HUDTextStyle(size: rules.siteFontSize, weight: rules.siteWeight, color: HUDColor.rgb(rules.ink), lineHeight: rules.lineHeight,
                           tracking: rules.siteTracking, uppercase: true)
            : HUDTextStyle(size: rules.subFontSize, weight: rules.subWeight, color: HUDColor.rgb(rules.ink), lineHeight: rules.lineHeight)
    }

    /// The line box (box px) of `text` set in `language`: one line, or
    /// wrapped at OEM's width onto at most `OEMRules.Labels.maximumLines`.
    /// It reads no main-thread state, so a worker may measure names too.
    func size(of text: String, language: String) -> CGSize {
        let style = self.style, wrap = self == .site ? OEMRules.Labels.siteWrapWidth : OEMRules.Labels.subWrapWidth
        let width = HUDText.width(text, style, language: language), line = style.size * style.lineHeight
        guard width > wrap else { return CGSize(width: ceil(width) + 1, height: line) }
        let string = HUDText.attributed([HUDText.Run(text, style)], language: language)
        let count = HUDText.lines(string, width: wrap, maximumLines: OEMRules.Labels.maximumLines, truncate: true).count
        return CGSize(width: wrap, height: line * CGFloat(max(1, count)))
    }

    /// How a name's lines are set: centred, wrapped, over OEM's hard shadow.
    static var layout: HUDTextLayer.Layout {
        HUDTextLayer.Layout(alignment: .center, maximumLines: OEMRules.Labels.maximumLines,
                            hardShadow: HUDTextLayer.HardShadow(offset: OEMRules.Labels.shadowOffset, color: HUDColor.black(OEMRules.Labels.shadowAlpha)))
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

// MARK: - Routes

/// The manifest's route data (`behaviors`): the letter of each record kind
/// and the number of each butterfly stage mode its files use, one file per
/// subregion, and the unlock bubble's picture. Decoding fails (so the
/// manifest has none) unless it is `OEMRules.Behavior.schemaVersion` in
/// `OEMRules.Behavior.encoding` with every kind and mode named once; routes
/// are extras, so another schema shows none and never asks for an app update.
struct OEMBehaviorIndex: Decodable {
    enum Kind: String, CaseIterable { case relation, butterflyPath, unlockGroup, trajectory }

    let schemaVersion: Int
    let encoding: String
    /// Each record kind's letter (`layout.records`).
    let records: [Kind: String]
    /// Each stage mode's number (`layout.stageModes`).
    let stageModes: [OEMBehaviorRecord.Stage.Mode: Int]
    /// The route files by subregion ID ("WL_2"); entries that fail their checks are left out.
    let files: [String: OEMAsset]
    /// The unlock bubble's picture on the data host (`/marker/assets/<sha256>/…`),
    /// when `OEMPath.url` accepts its path.
    let unlockIcon: String?

    private enum CodingKeys: String, CodingKey { case schemaVersion, encoding, layout, files, unlockIcon }
    private struct Layout: Decodable {
        let records: [String: Failable<String>]
        let stageModes: [String: Failable<Int>]
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        encoding = try container.decode(String.self, forKey: .encoding)
        let layout = try container.decode(Layout.self, forKey: .layout)
        var records: [Kind: String] = [:], stageModes: [OEMBehaviorRecord.Stage.Mode: Int] = [:]
        for kind in Kind.allCases {
            if let letter = layout.records[kind.rawValue]?.value, !letter.isEmpty { records[kind] = letter }
        }
        for mode in OEMBehaviorRecord.Stage.Mode.allCases { stageModes[mode] = layout.stageModes[mode.rawValue]?.value }
        self.records = records
        self.stageModes = stageModes
        guard schemaVersion == OEMRules.Behavior.schemaVersion, encoding == OEMRules.Behavior.encoding,
              records.count == Kind.allCases.count, Set(records.values).count == records.count,
              stageModes.count == OEMBehaviorRecord.Stage.Mode.allCases.count, Set(stageModes.values).count == stageModes.count else {
            throw OEMLoadError.invalidData
        }
        files = ((try? container.decodeIfPresent([String: Failable<OEMAsset>].self, forKey: .files)) ?? [:])
            .compactMapValues(\.value).filter { OEMRelease.isSafeIdentifier($0.key) && $0.value.isValid }
        unlockIcon = (try? container.decodeIfPresent(String.self, forKey: .unlockIcon)).flatMap { OEMPath.url($0) == nil ? nil : $0 }
    }
}

/// One record of a route file, on the plane (`OEMRegion.plane`). Each names
/// the point it belongs to (`anchor`, a point ID).
enum OEMBehaviorRecord: Equatable {
    /// One stage of a butterfly route: `collinear` is one line through its
    /// butterflies, `branch` its butterflies around `centre`, `multiline`
    /// each line in turn (at least two lines of at least two points).
    struct Stage: Equatable {
        enum Mode: String, CaseIterable { case collinear, branch, multiline }
        let mode: Mode
        let lines: [[CGPoint]]
        /// A branch's centre (another mode may carry one; it is not drawn).
        let centre: CGPoint?
        /// Every butterfly of the stage, in order.
        var points: [CGPoint] { lines.flatMap { $0 } }
    }

    /// A Guiding Butterfly (`anchor`) and the chest it leads to (`target`, a point ID).
    case relation(anchor: String, target: String, from: CGPoint, to: CGPoint)
    /// A Guiding Butterfly's route from `start`, stage by stage, into its chest (`target`, when known).
    case butterflyPath(anchor: String, start: CGPoint, target: CGPoint?, stages: [Stage])
    /// A Locked Crate at `at` and its unlock bubbles (`OEMRules.Behavior.helpers`).
    case unlockGroup(anchor: String, at: CGPoint, helpers: [CGPoint])
    /// An Aurylene's trail: a smooth curve through `points` (`OEMBehaviorPath`), a loop when `closed`.
    case trajectory(anchor: String, points: [CGPoint], closed: Bool)

    var anchor: String {
        switch self {
        case .relation(let anchor, _, _, _), .butterflyPath(let anchor, _, _, _), .unlockGroup(let anchor, _, _),
             .trajectory(let anchor, _, _): return anchor
        }
    }
}

/// A route file (`behaviors.files`, `tuple-v1`): a JSON array of tuples, the
/// first element the record's letter (OEM's `wK`):
/// - relation `[r, anchorId, targetId, anchorPos, targetPos]`
/// - butterfly path `[b, anchorId, startPos, targetPos or null, [[mode, points, centre?]…]]`
///   (a multiline stage's points are its lines)
/// - unlock group `[u, anchorId, anchorPos, [h1, h2, h3]]`
/// - trajectory `[t, anchorId, points, closed]`
///
/// A position `[a, b]` is ordered like a point row's (`[id, z, x, …]`), so it
/// is the map point (x b, z a). A record that breaks a rule (an unknown
/// letter or mode, an ID of another length than a point's, a position that is
/// not two finite numbers or lies outside the region's map bounds, a list
/// past `OEMRules.Behavior`'s limits, a branch without its centre, a trail of
/// fewer than two points) is left out alone; a file that is no array is invalid.
enum OEMBehaviors {
    static func decode(_ data: Data, index: OEMBehaviorIndex, region: OEMRegion) throws -> [OEMBehaviorRecord] {
        let decoder = JSONDecoder()
        // The index names every kind and mode once (`OEMBehaviorIndex`), so the reverse lookups are one to one.
        decoder.userInfo[Row.context] = Row.Context(kinds: Dictionary(index.records.map { ($0.value, $0.key) }) { first, _ in first },
                                                    modes: Dictionary(index.stageModes.map { ($0.value, $0.key) }) { first, _ in first },
                                                    region: region)
        guard let rows = try? decoder.decode([Failable<Row>].self, from: data) else { throw OEMLoadError.invalidData }
        return rows.compactMap { $0.value?.record }
    }

    private struct Row: Decodable {
        static let context = CodingUserInfoKey(rawValue: "OEMBehaviors.context")!
        struct Context {
            let kinds: [String: OEMBehaviorIndex.Kind]
            let modes: [Int: OEMBehaviorRecord.Stage.Mode]
            let region: OEMRegion
        }
        let record: OEMBehaviorRecord

        init(from decoder: Decoder) throws {
            guard let context = decoder.userInfo[Self.context] as? Context else { throw OEMLoadError.invalidData }
            let rules = OEMRules.Behavior.self
            var tuple = try decoder.unkeyedContainer()
            guard let kind = context.kinds[try tuple.decode(String.self)] else { throw OEMLoadError.invalidData }
            func position(_ value: [Double]) throws -> CGPoint {
                guard value.count == 2, value.allSatisfy(\.isFinite) else { throw OEMLoadError.invalidData }
                let plane = context.region.plane(OEMMapPoint(x: value[1], z: value[0]))
                guard context.region.bounds.contains(plane) else { throw OEMLoadError.invalidData }
                return plane
            }
            func line(_ values: [[Double]], minimum: Int) throws -> [CGPoint] {
                guard (minimum...rules.maximumPoints).contains(values.count) else { throw OEMLoadError.invalidData }
                return try values.map(position)
            }
            func identifier() throws -> String {
                let id = try (try? tuple.decode(String.self)) ?? String(tuple.decode(UInt64.self))
                guard OEMRules.Points.idLength.contains(id.count) else { throw OEMLoadError.invalidData }
                return id
            }
            switch kind {
            case .relation:
                let anchor = try identifier(), target = try identifier()
                let from = try position(tuple.decode([Double].self)), to = try position(tuple.decode([Double].self))
                record = .relation(anchor: anchor, target: target, from: from, to: to)
            case .butterflyPath:
                let anchor = try identifier()
                let start = try position(tuple.decode([Double].self))
                let target: CGPoint? = try tuple.decodeNil() ? nil : position(tuple.decode([Double].self))
                var list = try tuple.nestedUnkeyedContainer()
                var stages: [OEMBehaviorRecord.Stage] = []
                while !list.isAtEnd {
                    guard stages.count < rules.maximumStages else { throw OEMLoadError.invalidData }
                    var stage = try list.nestedUnkeyedContainer()
                    guard let mode = context.modes[try stage.decode(Int.self)] else { throw OEMLoadError.invalidData }
                    if mode == .multiline {
                        let lines = try stage.decode([[[Double]]].self)
                        guard (2...rules.maximumLines).contains(lines.count) else { throw OEMLoadError.invalidData }
                        stages.append(OEMBehaviorRecord.Stage(mode: mode, lines: try lines.map { try line($0, minimum: 2) }, centre: nil))
                        continue
                    }
                    let points = try line(stage.decode([[Double]].self), minimum: 1)
                    let centre: CGPoint? = try stage.isAtEnd ? nil : position(stage.decode([Double].self))
                    guard mode != .branch || centre != nil else { throw OEMLoadError.invalidData }
                    stages.append(OEMBehaviorRecord.Stage(mode: mode, lines: [points], centre: centre))
                }
                record = .butterflyPath(anchor: anchor, start: start, target: target, stages: stages)
            case .unlockGroup:
                let anchor = try identifier()
                let at = try position(tuple.decode([Double].self))
                let helpers = try line(tuple.decode([[Double]].self), minimum: rules.helpers)
                guard helpers.count == rules.helpers else { throw OEMLoadError.invalidData }
                record = .unlockGroup(anchor: anchor, at: at, helpers: helpers)
            case .trajectory:
                let anchor = try identifier()
                let points = try line(tuple.decode([[Double]].self), minimum: 2)
                let closed = try tuple.decode(Bool.self)
                record = .trajectory(anchor: anchor, points: points, closed: closed)
            }
        }
    }
}

/// OEM's smooth trail (`jK`): a cubic Bézier spline through every point
/// with continuous first and second derivatives, natural at the ends of an
/// open trail (the tridiagonal system with diagonals 2, 4 … 4, 7) and
/// cyclic around a loop. A point within `OEMRules.Behavior.mergeDistance`
/// of the one before it is dropped, as is a loop's last point on its first.
/// The curve is linear in its points, so built once on the plane it matches
/// OEM's, drawn in screen pixels, at every zoom.
enum OEMBehaviorPath {
    /// The curve through `points`, ending where it starts when `closed`; two
    /// points give a straight line; nil with fewer than two distinct points
    /// (zero length) or a system that cannot be solved.
    static func spline(_ points: [CGPoint], closed: Bool) -> CGPath? {
        let merge = OEMRules.Behavior.mergeDistance
        func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
        var knots = points.indices.filter { $0 == 0 || distance(points[$0], points[$0 - 1]) > merge }.map { points[$0] }
        if closed, knots.count > 1, distance(knots[0], knots[knots.count - 1]) < merge { knots.removeLast() }
        guard knots.count >= 2 else { return nil }
        let count = closed ? knots.count : knots.count - 1
        func next(_ index: Int) -> CGPoint { knots[(index + 1) % knots.count] }
        func firstControls(_ axis: (CGPoint) -> Double) -> [Double]? {
            if closed {
                return cyclic(diagonal: Array(repeating: 4, count: count), rhs: (0..<count).map { 4 * axis(knots[$0]) + 2 * axis(next($0)) })
            }
            if count == 1 { return [(2 * axis(knots[0]) + axis(knots[1])) / 3] }
            var diagonal = Array(repeating: 4.0, count: count), lower = Array(repeating: 1.0, count: count - 1)
            diagonal[0] = 2; diagonal[count - 1] = 7; lower[count - 2] = 2
            var rhs = (0..<count).map { 4 * axis(knots[$0]) + 2 * axis(knots[$0 + 1]) }
            rhs[0] = axis(knots[0]) + 2 * axis(knots[1])
            rhs[count - 1] = 8 * axis(knots[count - 1]) + axis(knots[count])
            return tridiagonal(lower: lower, diagonal: diagonal, upper: Array(repeating: 1, count: count - 1), rhs: rhs)
        }
        guard let xs = firstControls({ Double($0.x) }), let ys = firstControls({ Double($0.y) }) else { return nil }
        let first = zip(xs, ys).map { CGPoint(x: $0, y: $1) }
        let path = CGMutablePath()
        path.move(to: knots[0])
        for index in 0..<count {
            let end = next(index)
            let following: CGPoint? = closed ? first[(index + 1) % count] : (index < count - 1 ? first[index + 1] : nil)
            let second = following.map { CGPoint(x: 2 * end.x - $0.x, y: 2 * end.y - $0.y) }
                ?? CGPoint(x: (knots[knots.count - 1].x + first[index].x) / 2, y: (knots[knots.count - 1].y + first[index].y) / 2)
            path.addCurve(to: end, control1: first[index], control2: second)
        }
        return path
    }

    /// The Thomas algorithm (OEM's `Hu`), or nil on a vanishing pivot.
    private static func tridiagonal(lower: [Double], diagonal: [Double], upper: [Double], rhs: [Double]) -> [Double]? {
        let count = rhs.count, tolerance = OEMRules.Behavior.solverTolerance
        guard count > 0 else { return [] }
        var b = diagonal, d = rhs
        for index in 1..<max(1, count) {
            let pivot = b[index - 1]
            guard pivot.isFinite, abs(pivot) >= tolerance else { return nil }
            let factor = lower[index - 1] / pivot
            b[index] -= factor * upper[index - 1]
            d[index] -= factor * d[index - 1]
        }
        guard b[count - 1].isFinite, abs(b[count - 1]) >= tolerance else { return nil }
        var x = Array(repeating: 0.0, count: count)
        x[count - 1] = d[count - 1] / b[count - 1]
        for index in stride(from: count - 2, through: 0, by: -1) {
            guard b[index].isFinite, abs(b[index]) >= tolerance else { return nil }
            x[index] = (d[index] - upper[index] * x[index + 1]) / b[index]
        }
        return x.allSatisfy(\.isFinite) ? x : nil
    }

    /// A cyclic tridiagonal system with every off-diagonal 1 (OEM's `Y2`,
    /// Sherman-Morrison over `tridiagonal`), or nil when it cannot be solved.
    private static func cyclic(diagonal: [Double], rhs: [Double]) -> [Double]? {
        let count = rhs.count, tolerance = OEMRules.Behavior.solverTolerance
        guard count >= 2 else { return nil }
        if count == 2 {
            let determinant = diagonal[0] * diagonal[1] - 4
            guard abs(determinant) >= tolerance else { return nil }
            return [(rhs[0] * diagonal[1] - 2 * rhs[1]) / determinant, (diagonal[0] * rhs[1] - 2 * rhs[0]) / determinant]
        }
        let gamma = -diagonal[0]
        guard abs(gamma) >= tolerance else { return nil }
        var modified = diagonal
        modified[0] -= gamma
        modified[count - 1] -= 1 / gamma
        let ones = Array(repeating: 1.0, count: count - 1)
        guard let y = tridiagonal(lower: ones, diagonal: modified, upper: ones, rhs: rhs) else { return nil }
        var u = Array(repeating: 0.0, count: count)
        u[0] = gamma; u[count - 1] = 1
        guard let z = tridiagonal(lower: ones, diagonal: modified, upper: ones, rhs: u) else { return nil }
        let denominator = 1 + z[0] + z[count - 1] / gamma
        guard denominator.isFinite, abs(denominator) >= tolerance else { return nil }
        let factor = (y[0] + y[count - 1] / gamma) / denominator
        let x = zip(y, z).map { $0 - factor * $1 }
        return x.allSatisfy(\.isFinite) ? x : nil
    }
}

/// A region's routes, indexed for the card and hover (built on the loader's
/// queue with the region's content, `OEMRegionContent.routes`).
struct OEMRouteIndex {
    /// An Aurylene trail: its smooth curve on the plane and its length in map
    /// units (along its points, the measure OEM times its draw-in by).
    struct Trail {
        let path: CGPath
        let length: Double
    }

    /// Every record of the region's route files, in subregion and file order.
    let records: [OEMBehaviorRecord]
    /// Records by the point they belong to, and relations by the point they
    /// lead to (indices into `records`, in order).
    let byAnchor: [String: [Int]]
    let relationsByTarget: [String: [Int]]
    /// Each trajectory's trail by record index; a trail of zero length has
    /// none (it draws nothing, as on OEM).
    let trails: [Int: Trail]
    /// The unlock bubble's picture (`OEMBehaviorIndex.unlockIcon`), drawn at a Locked Crate's helpers.
    let unlockIcon: String?

    /// `pixelScale` is the region's plane units per map unit (`OEMRegion.pixelScale`).
    init(records: [OEMBehaviorRecord] = [], pixelScale: Double = 1, unlockIcon: String? = nil) {
        var byAnchor: [String: [Int]] = [:], byTarget: [String: [Int]] = [:], trails: [Int: Trail] = [:]
        for (index, record) in records.enumerated() {
            byAnchor[record.anchor, default: []].append(index)
            switch record {
            case .relation(_, let target, _, _): byTarget[target, default: []].append(index)
            case .trajectory(_, let points, let closed):
                guard let path = OEMBehaviorPath.spline(points, closed: closed) else { continue }
                let length = zip(points, points.dropFirst()).reduce(0.0) { $0 + Double(hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)) }
                trails[index] = Trail(path: path, length: length / pixelScale)
            default: break
            }
        }
        self.records = records
        self.byAnchor = byAnchor
        relationsByTarget = byTarget
        self.trails = trails
        self.unlockIcon = unlockIcon
    }

    /// Whether `id` has anything to show (a constant-time check, for hover).
    func hasRoutes(_ id: String) -> Bool { byAnchor[id] != nil || relationsByTarget[id] != nil }
}

/// The routes shown for one point, by OEM's rule (`EK`): every record of the
/// point, every relation that leads to it, then the routes of those
/// relations' butterflies, in file order; so a chest shows its butterfly's
/// link and route. Built for the open card's point and the hovered one (X5)
/// from the index's lookups and prebuilt trails; the same point gives the
/// same scene (`pointID`, `indices`), so a hovered route's layers can serve
/// its card, and a hovered point's scene can leave out what the card's
/// already draws (a chest's card and its butterfly share their link and route).
struct OEMRouteScene {
    let pointID: String
    /// The records' places in the region's index (`OEMRouteIndex.records`), in draw order.
    let indices: [Int]
    let records: [OEMBehaviorRecord]
    /// Trails by position in `records`.
    let trails: [Int: OEMRouteIndex.Trail]
    /// The points at the other end of its relations, in order, never the
    /// point itself: shown while the scene is, even when filtered out (X6).
    let ends: [String]

    var isEmpty: Bool { records.isEmpty }

    /// The scene of `id`, without the records in `drawn` (another scene's `indices`).
    static func make(for id: String, in routes: OEMRouteIndex, leaving drawn: Set<Int> = []) -> OEMRouteScene {
        var picked = Set<Int>(), order: [Int] = []
        for index in ((routes.byAnchor[id] ?? []) + (routes.relationsByTarget[id] ?? [])).sorted() where picked.insert(index).inserted {
            order.append(index)
        }
        var butterflies = Set<String>(), ends: [String] = []
        for index in order {
            guard case .relation(let anchor, let target, _, _) = routes.records[index] else { continue }
            butterflies.insert(anchor)
            let other = anchor == id ? target : anchor
            if other != id, !ends.contains(other) { ends.append(other) }
        }
        order += butterflies.flatMap { routes.byAnchor[$0] ?? [] }.filter { index in
            guard case .butterflyPath = routes.records[index] else { return false }
            return !picked.contains(index)
        }.sorted()
        if !drawn.isEmpty { order.removeAll(where: drawn.contains) }
        var trails: [Int: OEMRouteIndex.Trail] = [:]
        for (position, index) in order.enumerated() { trails[position] = routes.trails[index] }
        return OEMRouteScene(pointID: id, indices: order, records: order.map { routes.records[$0] }, trails: trails, ends: ends)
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
    /// names (when the region has any); above it, the site names.
    static func kind(at zoom: Double, hasSubAreas: Bool) -> OEMLabel.Kind {
        zoom <= OEMRules.Labels.subZoom && hasSubAreas ? .sub : .site
    }
}

// MARK: - Type names

/// Bundled ordering and offline names for releases or locales missing
/// marker text. The live places file takes priority in OEMRelease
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
        markerName("key." + key, locale: locale) ?? names?.type(key, locale: locale)
            ?? types[key].map { categoryName($0.sub, locale: locale, fallback: key) } ?? OEMText.display(key)
    }

    /// A sub-category's shown title: OEM's words, else its key as text.
    func categoryName(_ sub: String, locale: String, fallback: String? = nil) -> String {
        markerName("category." + sub, locale: locale) ?? names?.category(sub, locale: locale) ?? OEMText.display(fallback ?? sub)
    }

    private func markerName(_ key: String, locale: String) -> String? {
        guard let places, places.locale == manifest.locale(for: locale),
              let text = places.text("markerType." + key)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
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
    /// The region's routes (`OEMRouteIndex`), empty when the release has none.
    let routes: OEMRouteIndex

    init(regionID: String, points rows: [OEMPoint], labels: [OEMLabel], types: OEMTypes? = nil, names: OEMTypeNames? = nil,
         outlines: [String: [[CGPoint]]] = [:], routes: OEMRouteIndex = OEMRouteIndex()) {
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
        self.regionID = regionID; self.points = points; self.labels = labels; self.outlines = outlines; self.routes = routes
        self.typeKeys = indices.keys.sorted()
        self.sections = sections
        totals = indices.mapValues(\.count)
        indicesByType = indices
    }
}
