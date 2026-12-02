import CoreGraphics
import Foundation

// MARK: - Source

/// Where the 3D Map's files live (OEM's Layered preview): the one place
/// that knows it.
///
/// - `temporaryPath`: OEM's temporary path, permitted until OEM moves the
///   files into its data channel. JSON sits in a version folder
///   (`OEMRules.Layer.base` + "regions/<folder>/"), the content-addressed
///   binaries one folder up. `OEMLayerDiscovery` finds the folder.
/// - `channel`: the files OEM names in its data channel (`stable.json`),
///   found by the hook `OEMLayerChannelEntry`. Once OEM publishes that entry,
///   write its decoding there, then delete `temporaryPath`,
///   `OEMLayerDiscovery` and `OEMLayerRecord` (no fallback stays).
enum OEMLayerSource: Equatable {
    case temporaryPath(folder: String)
    case channel(OEMLayerChannelEntry)

    /// What kept files are tied to: a version folder, or the channel's index.
    var key: String {
        switch self {
        case .temporaryPath(let folder): return folder
        case .channel(let entry): return "channel:" + entry.index.sha256
        }
    }

    /// A JSON file (`index.json`, `<level>.json`).
    func json(_ name: String) -> URL? {
        switch self {
        case .temporaryPath(let folder):
            return URL(string: OEMRules.Layer.regionsFolder + folder + "/" + name, relativeTo: OEMRules.Layer.base)?.absoluteURL
        case .channel(let entry):
            return OEMPath.url(name == OEMRules.Layer.indexFile ? entry.index.path : entry.folder + name)
        }
    }

    /// A mesh by its content-addressed name.
    func binary(_ name: String) -> URL? {
        switch self {
        case .temporaryPath: return URL(string: OEMRules.Layer.regionsFolder + name, relativeTo: OEMRules.Layer.base)?.absoluteURL
        case .channel(let entry): return OEMPath.url(entry.parentFolder + name)
        }
    }

    /// An index body this source vouches for: the channel's must be its
    /// entry's size and SHA-256 (as the 2D manifest is checked); the temporary path names none.
    func vouches(forIndex data: Data) -> Bool {
        switch self {
        case .temporaryPath: return true
        case .channel(let entry): return OEMDiskCache.matches(data, entry.index)
        }
    }
}

/// HOOK. OEM's entry for the 3D files in its data channel. OEM will add the
/// Layered preview to `stable.json` once it is final (owner decision 12), but
/// has not published the entry's format. Until then this looks for an object
/// under `OEMRules.Layer.channelKey` in `stable.json`, then in the manifest,
/// shaped like the channel's own manifest pointer: the `path`, `sha256` and
/// `bytes` of the 3D index on the data host, the level JSON beside it and the
/// meshes one folder up (the temporary path's layout). An entry this cannot
/// read counts as none, so the temporary path keeps working. Rewrite `find`
/// when OEM publishes the format.
struct OEMLayerChannelEntry: Equatable {
    let index: OEMAsset

    /// The index's folder on the data host, with a trailing "/".
    var folder: String {
        let parts = index.path.split(separator: "/", omittingEmptySubsequences: false).dropLast()
        return parts.joined(separator: "/") + "/"
    }

    /// The folder above it, with a trailing "/".
    var parentFolder: String {
        let parts = index.path.split(separator: "/", omittingEmptySubsequences: false).dropLast(2)
        return parts.joined(separator: "/") + "/"
    }

    static func find(channel: Data, manifest: Data?) -> OEMLayerChannelEntry? {
        for data in [channel] + (manifest.map { [$0] } ?? []) {
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let entry = object[OEMRules.Layer.channelKey] as? [String: Any],
                  let path = entry["path"] as? String, let sha256 = entry["sha256"] as? String,
                  let bytes = (entry["bytes"] as? NSNumber).flatMap({ Int(exactly: $0.doubleValue) }) else { continue }
            let asset = OEMAsset(path: path, sha256: sha256, bytes: bytes)
            guard asset.isValid, path.hasPrefix("/"), asset.bytes <= OEMRules.Layer.jsonMaximumBytes else { continue }
            return OEMLayerChannelEntry(index: asset)
        }
        return nil
    }
}

/// What discovery keeps (`layer/record.bin`), overwritten in place, never a
/// history: the last folder that worked, the build id it was read from, the
/// validators of the home page's and the main script's last answers, and
/// when discovery last ran. Dropped once the data channel names the files.
struct OEMLayerRecord: Codable, Equatable {
    var folder: String?
    /// The main script's name stem (`OEMRules.Layer.entryPattern`'s group).
    var build: String?
    var page = OEMTransport.Validators()
    /// The validators of the script of `scriptBuild`, for a conditional re-read.
    var script = OEMTransport.Validators()
    var scriptBuild: String?
    var checked: Date?
}

/// Finding OEM's current version folder until the data channel names it
/// (`OEMLayerSource.temporaryPath`): OEM's home page names its main script,
/// and the script holds the folder's address. Both are untrusted text: one
/// regular expression each, nothing run or interpreted. Anything but exactly
/// one answer keeps the folder already known.
enum OEMLayerDiscovery {
    /// The main script's address and build id, when the page names exactly one script.
    static func entry(inPage data: Data) -> (url: URL, build: String)? {
        let found = matches(OEMRules.Layer.entryPattern, in: data)
        guard Set(found.map(\.whole)).count == 1, let first = found.first, let url = URL(string: first.whole),
              OEMTransport.isAllowed(url) else { return nil }
        return (url, first.group)
    }

    /// The version folder, when the script names exactly one.
    static func folder(inScript data: Data) -> String? {
        let folders = Set(matches(OEMRules.Layer.folderPattern, in: data).map(\.group))
        return folders.count == 1 ? folders.first : nil
    }

    private static func matches(_ pattern: String, in data: Data) -> [(whole: String, group: String)] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let text = String(decoding: data, as: UTF8.self) as NSString
        return expression.matches(in: text as String, range: NSRange(location: 0, length: text.length)).compactMap { match in
            guard match.numberOfRanges == 2, match.range(at: 1).location != NSNotFound else { return nil }
            return (text.substring(with: match.range), text.substring(with: match.range(at: 1)))
        }
    }
}

// MARK: - Index

/// `index.json`: each area (OEM subregion) and its main level. OEM's site
/// also insists on `WL_11`; the HUD does not.
struct OEMLayerIndex: Equatable {
    let levels: [String: String]

    func level(of area: String) -> String? { levels[area] }
    func area(of level: String) -> String? { levels.first { $0.value == level }?.key }

    /// A region offers the 3D Map when the index lists one of its areas.
    func covers(_ region: OEMRegion) -> Bool { region.subregions.contains { levels[$0.id] != nil } }

    static func decode(_ data: Data) throws -> OEMLayerIndex {
        guard data.count <= OEMRules.Layer.jsonMaximumBytes else { throw OEMLoadError.tooLarge }
        let root = try OEMLayerJSON.object(try JSONSerialization.jsonObject(with: data))
        guard try OEMLayerJSON.integer(root["version"]) == OEMRules.Layer.formatVersion else { throw OEMLoadError.invalidData }
        let regions = try OEMLayerJSON.object(root["regions"])
        guard regions.count <= OEMRules.Layer.maximumItems else { throw OEMLoadError.invalidData }
        var levels: [String: String] = [:]
        for (area, value) in regions {
            let level = try OEMLayerJSON.string(value)
            guard OEMLayerJSON.matches(area, OEMRules.Layer.subregionPattern), OEMLayerJSON.matches(level, OEMRules.Layer.levelPattern) else {
                throw OEMLoadError.invalidData
            }
            levels[area] = level
        }
        guard Set(levels.values).count == levels.count else { throw OEMLoadError.invalidData }
        return OEMLayerIndex(levels: levels)
    }
}

// MARK: - Level

/// One level's JSON, checked whole (the plan's section 1.4): every number
/// finite and inside `coordinateLimit`, every count, id and index an exact
/// integer within its cap before any arithmetic, every reference resolved,
/// every text short and cleaned. A file failing any check is refused; none is
/// partly used. Positions are game metres (y up) in the level's own frame.
struct OEMLayerLevel {
    /// One mesh part as the JSON declares it: floats (vertices × 3), indices, u16 or u32.
    struct Part: Equatable {
        let floats: Int
        let indices: Int
        let wide: Bool
        var vertices: Int { floats / 3 }
        /// Its bytes in the binary, padding included (both counts are capped, so this cannot overflow).
        var bytes: Int { floats * 4 + indices * (wide ? 4 : 2) + (!wide && indices % 2 == 1 ? 2 : 0) }
    }

    /// A floor surface: `id` 0 is the open ground, else a `floors` id.
    struct Batch: Equatable {
        let id: Int
        let part: Part
    }

    struct Floor: Equatable {
        let id: Int
        /// 0 is M, n > 0 is Ln, n < 0 is Bn.
        let tier: Int
        let names: [String: String]
    }

    struct Point: Equatable {
        let position: SIMD3<Double>
        /// A floor id, 0 for the ground.
        let floor: Int
    }

    struct Label: Equatable {
        let id: String
        let names: [String: String]
        /// The key of OEM's own place name (`region.<Region>.sub.<sub>.site.<site>`).
        let site: String?
        let floor: Int
        let position: SIMD3<Double>
    }

    struct Portal: Equatable {
        let id: String
        let target: String
        let position: SIMD3<Double>
        /// A direction in the game's x–z plane.
        let bearing: SIMD2<Double>
        let floor: Int
        /// The target's region and area.
        let regionKey: String
        let subregion: String?
        let names: [String: String]
        /// Where one lands, in the target level's frame.
        let arrival: SIMD3<Double>?
    }

    enum LinkKind: String, CaseIterable {
        case rope, lift, waterLift, launch, jumpMachine, zipline, bridge, rainbowBridge
    }

    struct Link: Equatable {
        let id: String
        let kind: LinkKind
        let positions: [SIMD3<Double>]
        let floors: [Int]
        let apex: Double?
        /// A bridge's own triangles (indices into `positions`), and whether it is a closed deck.
        let surface: Surface?
    }

    struct Surface: Equatable {
        let indices: [Int]
        let deck: Bool
    }

    struct Motion: Equatable {
        let frameRate: Double
        /// Radians, each within ±π.
        let angles: [Double]
    }

    /// A spinning part of the landmark model: its vertices are local to `pivot`.
    struct Rotor: Equatable {
        let part: Part
        let pivot: SIMD3<Double>
        let axis: SIMD3<Double>
        let speed: Double
        let motion: Motion?
    }

    /// A range of the base mesh's indices drawn in its own colour and opacity.
    struct Style: Equatable {
        let start: Int
        let count: Int
        let color: UInt32?
        let opacity: Double?
    }

    struct Landmark: Equatable {
        let binary: String
        let base: Part
        /// Extra points the default view's fit includes (not drawn).
        let fitPoints: [SIMD3<Double>]
        let rotors: [Rotor]
        let styles: [Style]
        /// The landmark file's parts in binary order.
        var parts: [Part] { [base] + rotors.map(\.part) }
    }

    /// A model given in the JSON itself (flat lists, local metres).
    struct InlineMesh: Equatable {
        let vertices: [SIMD3<Double>]
        let normals: [SIMD3<Double>]
        let indices: [Int]
    }

    struct Body: Equatable {
        /// A key of `rockModels`.
        let model: String
        let scale: SIMD3<Double>
        /// Degrees, Euler order YXZ.
        let rotation: SIMD3<Double>
    }

    enum MechanismShape: Equatable {
        /// A board or rock moving along `path` (drawn still at its start).
        case body(Body)
        /// A lotus with its own mesh.
        case mesh(InlineMesh)
        case wheel(centre: SIMD3<Double>, axis: SIMD3<Double>, radius: Double, halfWidth: Double)
    }

    struct Mechanism: Equatable {
        let id: String
        let kind: String
        /// Path samples; empty for a wheel.
        let path: [SIMD3<Double>]
        let shape: MechanismShape
        let floors: [Int]
    }

    let level: String
    let scene: String
    let regionKey: String
    let subregion: String
    let binary: String
    /// The colour ramp's range (metres).
    let elevation: ClosedRange<Double>
    let batches: [Batch]
    let floors: [Floor]
    let points: [String: Point]
    let labels: [Label]
    let portals: [Portal]
    let names: [String: String]
    let links: [Link]
    let landmark: Landmark?
    let mechanisms: [Mechanism]
    let rockModels: [String: InlineMesh]

    /// The floor file's parts in binary order.
    var floorParts: [Part] { batches.map(\.part) }
    /// The floor file's exact size, and the landmark file's.
    var floorBytes: Int { floorParts.reduce(0) { $0 + $1.bytes } }
    var landmarkBytes: Int? { landmark.map { $0.parts.reduce(0) { $0 + $1.bytes } } }

    /// Refuses the file unless it is `level` of `subregion` in `region` (as
    /// the index, or the portal that led to it, said) and passes every check.
    static func decode(_ data: Data, level: String, subregion: String, region: String) throws -> OEMLayerLevel {
        guard data.count <= OEMRules.Layer.jsonMaximumBytes else { throw OEMLoadError.tooLarge }
        typealias J = OEMLayerJSON
        let limits = OEMRules.Layer.self
        let root = try J.object(try JSONSerialization.jsonObject(with: data))
        guard try J.integer(root["version"]) == limits.formatVersion, try J.string(root["level"]) == level,
              try J.string(root["subregion"]) == subregion, try J.string(root["regionKey"]) == region else { throw OEMLoadError.invalidData }
        let scene = try J.string(root["scene"])
        let binary = try J.string(root["binary"])
        guard J.matches(level, limits.levelPattern), OEMRelease.isSafeIdentifier(scene),
              J.matches(binary, "^" + level + "-[a-f0-9]{\(limits.hashDigits)}\\.bin$") else { throw OEMLoadError.invalidData }
        let range = try J.array(root["elevation"])
        guard range.count == 2 else { throw OEMLoadError.invalidData }
        let low = try J.coordinate(range[0]), high = try J.coordinate(range[1])
        guard high > low else { throw OEMLoadError.invalidData }

        var vertices = 0, indices = 0
        func count(_ part: Part) throws {
            vertices = try J.sum(vertices, part.vertices, cap: limits.maximumVertices)
            indices = try J.sum(indices, part.indices, cap: limits.maximumIndices)
        }

        let floors = try J.array(root["floors"]).map { item -> Floor in
            let floor = try J.object(item)
            return Floor(id: try J.id(floor["id"]), tier: try J.integer(floor["number"]), names: try J.names(floor["names"]))
        }
        let floorIDs = Set(floors.map(\.id))
        guard floorIDs.count == floors.count, !floorIDs.contains(0) else { throw OEMLoadError.invalidData }
        func resolved(_ value: Any?) throws -> Int {
            let id = try J.id(value)
            guard id == 0 || floorIDs.contains(id) else { throw OEMLoadError.invalidData }
            return id
        }

        let batches = try J.array(root["batches"]).map { item -> Batch in
            let batch = try J.object(item)
            let part = try J.part(batch)
            try count(part)
            return Batch(id: try resolved(batch["id"]), part: part)
        }
        let batchIDs = batches.map(\.id)
        guard !batches.isEmpty, Set(batchIDs).count == batchIDs.count, Set(batchIDs.filter { $0 != 0 }) == floorIDs else {
            throw OEMLoadError.invalidData
        }

        var points: [String: Point] = [:]
        let pointItems = try J.object(root["points"])
        guard pointItems.count <= limits.maximumItems else { throw OEMLoadError.invalidData }
        for (id, item) in pointItems {
            guard OEMRules.Points.idLength.contains(id.count), id.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else {
                throw OEMLoadError.invalidData
            }
            let point = try J.object(item)
            points[id] = Point(position: try J.position(point["position"]), floor: try resolved(point["floor"]))
        }

        let labels = try J.array(root["labels"]).map { item -> Label in
            let label = try J.object(item)
            return Label(id: try J.string(label["id"]), names: try J.names(label["names"]),
                         site: try label["site"].map { try J.string($0) }, floor: try resolved(label["floor"]),
                         position: try J.position(label["position"]))
        }

        let portals = try J.array(root["portals"]).map { item -> Portal in
            let portal = try J.object(item)
            let target = try J.string(portal["target"]), regionKey = try J.string(portal["regionKey"])
            let subregion = try portal["subregion"].map { try J.string($0) }
            let bearing = try J.array(portal["bearing"])
            guard J.matches(target, limits.levelPattern), OEMRelease.isSafeIdentifier(regionKey), bearing.count == 2,
                  subregion.map({ J.matches($0, limits.subregionPattern) }) ?? true else { throw OEMLoadError.invalidData }
            let direction = SIMD2(try J.coordinate(bearing[0]), try J.coordinate(bearing[1]))
            guard direction != .zero else { throw OEMLoadError.invalidData }
            return Portal(id: try J.string(portal["id"]), target: target, position: try J.position(portal["position"]), bearing: direction,
                          floor: try resolved(portal["floor"]), regionKey: regionKey, subregion: subregion,
                          names: try portal["names"].map { try J.names($0) } ?? [:], arrival: try portal["arrival"].map { try J.position($0) })
        }

        let links = try J.array(root["connections"]).compactMap { item -> Link? in
            let link = try J.object(item)
            guard let kind = LinkKind(rawValue: try J.string(link["kind"])) else {
                guard link["surface"] == nil else { throw OEMLoadError.invalidData }
                return nil
            }
            let positions = try J.array(link["positions"]).map { try J.position($0) }
            let floors = try J.array(link["floors"]).map { try resolved($0) }
            guard !positions.isEmpty, (1...positions.count).contains(floors.count) else { throw OEMLoadError.invalidData }
            var surface: Surface?
            if let value = link["surface"] {
                guard kind.rawValue == limits.surfaceKind else { throw OEMLoadError.invalidData }
                let object = try J.object(value)
                let corners = try J.array(object["indices"], maximum: limits.maximumIndices).map { try J.index($0, below: positions.count) }
                let deck = try object["deck"].map { try J.bool($0) }
                guard !corners.isEmpty, corners.count % 3 == 0, deck != false else { throw OEMLoadError.invalidData }
                surface = Surface(indices: corners, deck: deck == true)
            }
            return Link(id: try J.string(link["id"]), kind: kind, positions: positions, floors: floors,
                        apex: try link["apex"].map { try J.coordinate($0) }, surface: surface)
        }

        var landmark: Landmark?
        if let value = root["landmark"] {
            let object = try J.object(value)
            let name = try J.string(object["binary"])
            guard J.matches(name, "^" + level + limits.landmarkInfix + "-[a-f0-9]{\(limits.hashDigits)}[.]bin$") else { throw OEMLoadError.invalidData }
            let base = try J.part(object)
            try count(base)
            let rotors = try (object["rotors"].map { try J.array($0) } ?? []).map { item -> Rotor in
                let rotor = try J.object(item)
                let part = try J.part(rotor)
                try count(part)
                let axis = try J.position(rotor["axis"]), speed = try J.coordinate(rotor["speed"])
                guard axis != .zero, speed != 0 else { throw OEMLoadError.invalidData }
                let motion = try rotor["motion"].map { value -> Motion in
                    let motion = try J.object(value)
                    let rate = try J.coordinate(motion["frameRate"])
                    let angles = try J.array(motion["angles"]).map { try J.coordinate($0) }
                    guard rate > 0, angles.count >= 2, angles.allSatisfy({ abs($0) <= Double.pi }) else { throw OEMLoadError.invalidData }
                    return Motion(frameRate: rate, angles: angles)
                }
                return Rotor(part: part, pivot: try J.position(rotor["pivot"]), axis: axis, speed: speed, motion: motion)
            }
            var end = 0
            let styles = try (object["styles"].map { try J.array($0) } ?? []).map { item -> Style in
                let style = try J.object(item)
                let start = try J.count(style["start"], maximum: base.indices), size = try J.count(style["count"], maximum: base.indices)
                let color = try style["color"].map { UInt32(try J.count($0, maximum: 0xFFFFFF)) }
                let opacity = try style["opacity"].map { try J.coordinate($0) }
                guard start >= end, start % 3 == 0, size > 0, size % 3 == 0, size <= base.indices - start,
                      opacity.map({ (0...1).contains($0) }) ?? true else { throw OEMLoadError.invalidData }
                end = start + size
                return Style(start: start, count: size, color: color, opacity: opacity)
            }
            landmark = Landmark(binary: name, base: base, fitPoints: try (object["fitPoints"].map { try J.array($0) } ?? []).map { try J.position($0) },
                                rotors: rotors, styles: styles)
        }

        var models: [String: InlineMesh] = [:]
        if let value = root["rockModels"] {
            let object = try J.object(value)
            guard object.count <= limits.maximumItems else { throw OEMLoadError.invalidData }
            for (key, item) in object {
                guard OEMRelease.isSafeIdentifier(key) else { throw OEMLoadError.invalidData }
                let model = try J.object(item)
                let mesh = try J.mesh(model["vertices"], indices: model["indices"], normals: model["normals"])
                try count(Part(floats: mesh.vertices.count * 3, indices: mesh.indices.count, wide: true))
                models[key] = mesh
            }
        }

        let mechanisms = try (root["mechanisms"].map { try J.array($0) } ?? []).compactMap { item -> Mechanism? in
            let mechanism = try J.object(item)
            let kind = try J.string(mechanism["kind"])
            let shape: MechanismShape
            var path: [SIMD3<Double>] = []
            func moving() throws {
                path = try J.array(mechanism["path"]).map { try J.position($0) }
                let rate = try J.coordinate(mechanism["rate"])
                _ = try mechanism["turns"].map { try J.bool($0) }
                guard !path.isEmpty, rate >= 0, limits.mechanismModes.contains(try J.string(mechanism["mode"])) else { throw OEMLoadError.invalidData }
            }
            switch kind {
            case "board", "rock":
                try moving()
                let body = try J.object(mechanism["body"])
                let model = try J.string(body["model"])
                guard models[model] != nil else { throw OEMLoadError.invalidData }
                shape = .body(Body(model: model, scale: try J.position(body["scale"]), rotation: try J.position(body["rotation"])))
            case "lotus":
                try moving()
                let mesh = try J.mesh(mechanism["vertices"], indices: mechanism["indices"], normals: nil)
                try count(Part(floats: mesh.vertices.count * 3, indices: mesh.indices.count, wide: true))
                shape = .mesh(mesh)
            case "wheel":
                let axis = try J.position(mechanism["axis"]), radius = try J.coordinate(mechanism["radius"])
                let half = try J.coordinate(mechanism["halfWidth"]), period = try J.coordinate(mechanism["period"])
                let sign = try J.integer(mechanism["sign"])
                guard axis != .zero, radius > 0, half >= 0, period > 0, abs(sign) == 1 else { throw OEMLoadError.invalidData }
                shape = .wheel(centre: try J.position(mechanism["center"]), axis: axis, radius: radius, halfWidth: half)
            default:
                return nil
            }
            return Mechanism(id: try J.string(mechanism["id"]), kind: kind, path: path, shape: shape,
                             floors: try J.array(mechanism["floors"]).map { try resolved($0) })
        }

        return OEMLayerLevel(level: level, scene: scene, regionKey: region, subregion: subregion, binary: binary, elevation: low...high,
                             batches: batches, floors: floors, points: points, labels: labels, portals: portals,
                             names: try J.names(root["names"]), links: links, landmark: landmark, mechanisms: mechanisms, rockModels: models)
    }
}

/// The checks every 3D JSON value passes (untrusted input): numbers are
/// finite and never Booleans, counts and ids exact integers within caps,
/// lists capped, texts short. Any failure is `invalidData`.
enum OEMLayerJSON {
    static func object(_ value: Any?) throws -> [String: Any] {
        guard let object = value as? [String: Any] else { throw OEMLoadError.invalidData }
        return object
    }

    static func array(_ value: Any?, maximum: Int = OEMRules.Layer.maximumItems) throws -> [Any] {
        guard let array = value as? [Any], array.count <= maximum else { throw OEMLoadError.invalidData }
        return array
    }

    static func number(_ value: Any?) throws -> Double {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else {
            throw OEMLoadError.invalidData
        }
        return number.doubleValue
    }

    /// An exact integer of any sign within `coordinateLimit` (a NaN, a fraction, 1e300 or -2^63 is refused).
    static func integer(_ value: Any?) throws -> Int {
        // A range check, never `abs`: -2^63 has no positive twin and would trap.
        let limit = Int(OEMRules.Layer.coordinateLimit)
        guard let integer = Int(exactly: try number(value)), (-limit...limit).contains(integer) else {
            throw OEMLoadError.invalidData
        }
        return integer
    }

    /// An exact integer in 0...`maximum`.
    static func count(_ value: Any?, maximum: Int) throws -> Int {
        guard let count = Int(exactly: try number(value)), (0...maximum).contains(count) else { throw OEMLoadError.invalidData }
        return count
    }

    /// A floor or batch id: an exact integer in 0...`Int32.max`.
    static func id(_ value: Any?) throws -> Int { try count(value, maximum: Int(Int32.max)) }

    static func index(_ value: Any?, below count: Int) throws -> Int {
        guard count > 0 else { throw OEMLoadError.invalidData }
        return try self.count(value, maximum: count - 1)
    }

    static func coordinate(_ value: Any?) throws -> Double {
        let number = try self.number(value)
        guard abs(number) <= OEMRules.Layer.coordinateLimit else { throw OEMLoadError.invalidData }
        return number
    }

    static func position(_ value: Any?) throws -> SIMD3<Double> {
        let items = try array(value)
        guard items.count == 3 else { throw OEMLoadError.invalidData }
        return SIMD3(try coordinate(items[0]), try coordinate(items[1]), try coordinate(items[2]))
    }

    static func bool(_ value: Any?) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw OEMLoadError.invalidData }
        return number.boolValue
    }

    static func string(_ value: Any?, maximum: Int = OEMRules.Layer.maximumNameLength) throws -> String {
        guard let string = value as? String, string.count <= maximum else { throw OEMLoadError.invalidData }
        return string
    }

    /// A locale → name map: at most `maximumLocales` names of at most
    /// `maximumNameLength` characters, trimmed (some end in a line break),
    /// OEM's ruby readings dropped and middle dots shown as spaces (`OEMText.display`).
    static func names(_ value: Any?) throws -> [String: String] {
        let object = try self.object(value)
        guard object.count <= OEMRules.Layer.maximumLocales else { throw OEMLoadError.invalidData }
        var names: [String: String] = [:]
        for (locale, text) in object {
            guard locale.count <= OEMRules.Layer.maximumNameLength else { throw OEMLoadError.invalidData }
            let cleaned = clean(try string(text))
            if !cleaned.isEmpty { names[locale] = cleaned }
        }
        return names
    }

    static func clean(_ text: String) -> String {
        let plain = text.replacingOccurrences(of: "<rt>.*?</rt>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "</?ruby>", with: "", options: .regularExpression)
        return OEMText.display(plain.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// A mesh part's counts: floats and indices multiples of 3, within the area's caps; "u16" or "u32" (missing means u32).
    static func part(_ object: [String: Any]) throws -> OEMLayerLevel.Part {
        let floats = try count(object["positions"], maximum: OEMRules.Layer.maximumVertices * 3)
        let indices = try count(object["indices"], maximum: OEMRules.Layer.maximumIndices)
        let type = try object["indexType"].map { try string($0) }
        guard floats % 3 == 0, indices % 3 == 0, type == nil || type == "u16" || type == "u32" else { throw OEMLoadError.invalidData }
        return OEMLayerLevel.Part(floats: floats, indices: indices, wide: type != "u16")
    }

    /// An inline model: flat vertices (and normals of the same count), triangles indexing them.
    static func mesh(_ vertices: Any?, indices: Any?, normals: Any?) throws -> OEMLayerLevel.InlineMesh {
        let limits = OEMRules.Layer.self
        func triples(_ value: Any?) throws -> [SIMD3<Double>] {
            let flat = try array(value, maximum: limits.maximumVertices * 3)
            guard flat.count % 3 == 0 else { throw OEMLoadError.invalidData }
            return try stride(from: 0, to: flat.count, by: 3).map { SIMD3(try coordinate(flat[$0]), try coordinate(flat[$0 + 1]), try coordinate(flat[$0 + 2])) }
        }
        let points = try triples(vertices)
        let normals = try normals.map { try triples($0) } ?? []
        let corners = try array(indices, maximum: limits.maximumIndices).map { try index($0, below: points.count) }
        guard !points.isEmpty, corners.count % 3 == 0, normals.isEmpty || normals.count == points.count else { throw OEMLoadError.invalidData }
        return OEMLayerLevel.InlineMesh(vertices: points, normals: normals, indices: corners)
    }

    /// `total + value`, refused past `cap` or on overflow.
    static func sum(_ total: Int, _ value: Int, cap: Int) throws -> Int {
        let (sum, overflow) = total.addingReportingOverflow(value)
        guard !overflow, sum <= cap else { throw OEMLoadError.invalidData }
        return sum
    }

    static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}

// MARK: - Meshes

/// A checked mesh file (OEM's reader `mb`): per part, little-endian float32
/// positions, then u16 or u32 indices, then 2 zero bytes after an odd u16
/// count; the parts fill the file exactly; every float finite and inside
/// `coordinateLimit`; every index below its part's vertex count; the SHA-256
/// starts with the digits in the name. Offsets are summed with overflow
/// checks; the bytes stay in one 4-byte-aligned buffer read in place.
///
/// A floor file also carries each part's open edges (OEM's skirt rule `Vw`)
/// and is refused when its skirts would build past
/// `maximumBuiltVertices` or `maximumBuiltIndices`, or when its floors span
/// less than `minimumExtent` on x or z.
struct OEMLayerMesh {
    struct Span: Equatable {
        let part: OEMLayerLevel.Part
        /// Byte offsets of the positions and the indices.
        let positions: Int
        let indices: Int
    }

    let name: String
    let data: Data
    let spans: [Span]
    /// Per part, the open edges as vertex index pairs (empty for landmarks).
    let openEdges: [[UInt32]]
    /// The bounds of every vertex (raw game metres).
    let minimum: SIMD3<Float>
    let maximum: SIMD3<Float>

    var vertexCount: Int { spans.reduce(0) { $0 + $1.part.vertices } }
    var indexCount: Int { spans.reduce(0) { $0 + $1.part.indices } }
    var openEdgeCount: Int { openEdges.reduce(0) { $0 + $1.count / 2 } }

    static func decode(_ bytes: Data, name: String, parts: [OEMLayerLevel.Part], floors: Bool) throws -> OEMLayerMesh {
        let limits = OEMRules.Layer.self
        guard !bytes.isEmpty, bytes.count <= limits.binaryMaximumBytes, !parts.isEmpty,
              let hash = name.range(of: "[a-f0-9]{\(limits.hashDigits)}(?=\\.bin$)", options: .regularExpression),
              OEMDiskCache.sha256(bytes).hasPrefix(String(name[hash])) else { throw OEMLoadError.invalidData }
        let data = bytes.withUnsafeBytes { Int(bitPattern: $0.baseAddress) % 4 == 0 } ? bytes : Data(Array(bytes))
        var spans: [Span] = [], offset = 0
        for part in parts {
            let (positionBytes, overPositions) = part.floats.multipliedReportingOverflow(by: 4)
            let (indexBytes, overIndices) = part.indices.multipliedReportingOverflow(by: part.wide ? 4 : 2)
            let indexStart = offset.addingReportingOverflow(positionBytes)
            guard !overPositions, !overIndices, !indexStart.overflow else { throw OEMLoadError.invalidData }
            let end = indexStart.partialValue.addingReportingOverflow(indexBytes)
            let padding = !part.wide && part.indices % 2 == 1 ? 2 : 0
            let next = end.partialValue.addingReportingOverflow(padding)
            guard !end.overflow, !next.overflow, next.partialValue <= data.count else { throw OEMLoadError.invalidData }
            spans.append(Span(part: part, positions: offset, indices: indexStart.partialValue))
            offset = next.partialValue
        }
        guard offset == data.count else { throw OEMLoadError.invalidData }
        var low = SIMD3<Float>(repeating: .infinity), high = SIMD3<Float>(repeating: -.infinity)
        let limit = Float(limits.coordinateLimit)
        let valid: Bool = data.withUnsafeBytes { raw in
            for span in spans {
                let floats = raw.baseAddress!.advanced(by: span.positions).assumingMemoryBound(to: UInt32.self)
                for vertex in 0..<span.part.vertices {
                    var point = SIMD3<Float>()
                    for axis in 0..<3 {
                        let value = Float(bitPattern: UInt32(littleEndian: floats[vertex * 3 + axis]))
                        guard value.isFinite, abs(value) <= limit else { return false }
                        point[axis] = value
                    }
                    low = pointwiseMin(low, point); high = pointwiseMax(high, point)
                }
                let count = UInt32(span.part.vertices)
                if span.part.wide {
                    let indices = raw.baseAddress!.advanced(by: span.indices).assumingMemoryBound(to: UInt32.self)
                    for k in 0..<span.part.indices where UInt32(littleEndian: indices[k]) >= count { return false }
                } else {
                    let indices = raw.baseAddress!.advanced(by: span.indices).assumingMemoryBound(to: UInt16.self)
                    for k in 0..<span.part.indices where UInt32(UInt16(littleEndian: indices[k])) >= count { return false }
                    if span.part.indices % 2 == 1, indices[span.part.indices] != 0 { return false }
                }
            }
            return true
        }
        guard valid else { throw OEMLoadError.invalidData }
        var mesh = OEMLayerMesh(name: name, data: data, spans: spans, openEdges: [], minimum: low, maximum: high)
        guard floors else { return mesh }
        guard Double(high.x - low.x) >= limits.minimumExtent, Double(high.z - low.z) >= limits.minimumExtent else { throw OEMLoadError.invalidData }
        mesh = OEMLayerMesh(name: name, data: data, spans: spans, openEdges: spans.indices.map(mesh.openEdges(of:)), minimum: low, maximum: high)
        let skirts = mesh.openEdgeCount
        guard mesh.vertexCount + 4 * skirts <= limits.maximumBuiltVertices, mesh.indexCount + 6 * skirts <= limits.maximumBuiltIndices else {
            throw OEMLoadError.invalidData
        }
        return mesh
    }

    /// A part's positions (x, y, z per vertex, raw game metres).
    func withPositions<Result>(of part: Int, _ body: (UnsafeBufferPointer<Float>) throws -> Result) rethrows -> Result {
        let span = spans[part]
        return try data.withUnsafeBytes { raw in
            try body(UnsafeBufferPointer(start: raw.baseAddress!.advanced(by: span.positions).assumingMemoryBound(to: Float.self),
                                         count: span.part.floats))
        }
    }

    /// A part's indices, widened.
    func indices(of part: Int) -> [UInt32] {
        let span = spans[part]
        return data.withUnsafeBytes { raw in
            let start = raw.baseAddress!.advanced(by: span.indices)
            if span.part.wide {
                return Array(UnsafeBufferPointer(start: start.assumingMemoryBound(to: UInt32.self), count: span.part.indices))
            }
            return UnsafeBufferPointer(start: start.assumingMemoryBound(to: UInt16.self), count: span.part.indices).map { UInt32($0) }
        }
    }

    /// OEM's skirt edges (`Vw`): every edge of `part` used by exactly one of
    /// its triangles (keyed by its two vertex indices; a second use cancels
    /// it for good), at least `skirtMinimumEdge` long, in its triangle's
    /// direction and in the order met. Pairs of vertex indices.
    func openEdges(of part: Int) -> [UInt32] {
        let indices = self.indices(of: part)
        guard !indices.isEmpty else { return [] }
        let minimum = OEMRules.Layer.skirtMinimumEdge * OEMRules.Layer.skirtMinimumEdge
        var size = 1
        while size < indices.count + indices.count / 2 { size <<= 1 }
        var table = [UInt32](repeating: 0, count: size), open = [Bool](repeating: false, count: indices.count)
        func next(_ corner: Int) -> Int { corner % 3 == 2 ? corner - 2 : corner + 1 }
        withPositions(of: part) { positions in
            for corner in indices.indices {
                let a = Int(indices[corner]), b = Int(indices[next(corner)])
                let dx = Double(positions[a * 3]) - Double(positions[b * 3])
                let dy = Double(positions[a * 3 + 1]) - Double(positions[b * 3 + 1])
                let dz = Double(positions[a * 3 + 2]) - Double(positions[b * 3 + 2])
                guard dx * dx + dy * dy + dz * dz >= minimum else { continue }
                let low = UInt32(min(a, b)), high = UInt32(max(a, b))
                let mixed = (low &* 2_654_435_761) ^ (high &* 2_246_822_519)
                var slot = Int((mixed ^ (mixed >> 16)) & UInt32(size - 1))
                var seen = false
                while table[slot] != 0 {
                    let other = Int(table[slot]) - 1
                    let c = indices[other], d = indices[next(other)]
                    if min(c, d) == low, max(c, d) == high { open[other] = false; seen = true; break }
                    slot = (slot + 1) & (size - 1)
                }
                if !seen { table[slot] = UInt32(corner + 1); open[corner] = true }
            }
        }
        var edges: [UInt32] = []
        for corner in indices.indices where open[corner] { edges.append(indices[corner]); edges.append(indices[next(corner)]) }
        return edges
    }
}

// MARK: - Resolver

/// A level of OEM's 3D files and the area (OEM subregion) it belongs to.
/// `exact` is false when the area came from the 2D outline guess (a reading
/// on map01 or map02 with no level id): Follow then switches only once two
/// readings agree (`OEMLayerResolver.Agreement`).
struct OEMLayerPlace: Equatable {
    let level: String
    let area: String
    let exact: Bool
}

/// Readings and levels to OEM's 3D files (OEM's `D1`, written for the HUD).
/// Pure: the index, the manifest's regions, the area under a 2D point and the
/// loaded levels' portals come in as values or closures.
enum OEMLayerResolver {
    enum Resolution: Equatable {
        case place(OEMLayerPlace)
        /// A portal-only level: `area`'s main level must be loaded first to
        /// see whether it has a portal to it.
        case needsPortals(area: String, level: String)
        /// No 3D data for this reading.
        case none
    }

    /// - `regionOf`: an area's region id (the manifest's).
    /// - `outlineArea`: the area whose 2D outline holds the reading (only for map01 and map02 with no level).
    /// - `portalTargets`: the targets of an area's main level's portals into that same area, or nil while it is not loaded.
    static func resolve(mapID: String?, levelID: String?, index: OEMLayerIndex, regionOf: (String) -> String?,
                        outlineArea: () -> String?, portalTargets: (String) -> Set<String>?) -> Resolution {
        func normalized(_ value: String?) -> String { (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        var ids: [String] = []
        for id in [normalized(levelID), normalized(mapID)] where !id.isEmpty && !ids.contains(id) { ids.append(id) }
        guard !ids.isEmpty else { return .none }
        let maps = Set(OEMLevelTable.regionPrefixes.map(\.prefix))
        let levels = ids.filter { OEMLayerJSON.matches($0, OEMRules.Layer.levelPattern) }, mapIDs = ids.filter(maps.contains)
        guard levels.count <= 1, mapIDs.count <= 1, levels.count + mapIDs.count == ids.count else { return .none }
        let map = mapIDs.first, region = map.flatMap { id in OEMLevelTable.regionPrefixes.first { $0.prefix == id }?.region }
        func place(_ level: String, _ area: String, exact: Bool = true) -> Resolution {
            guard region == nil || regionOf(area) == region else { return .none }
            return .place(OEMLayerPlace(level: level, area: area, exact: exact))
        }
        // A map with no level but one 3D level (Dijiang's ship, Etchspace); any other level of those maps has none.
        if let map, let only = OEMRules.Layer.mapLevels[map] {
            guard levels.isEmpty || levels == [only], let area = index.area(of: only) else { return .none }
            return place(only, area)
        }
        guard let level = levels.first else {
            guard let area = outlineArea(), let level = index.level(of: area) else { return .none }
            return place(level, area, exact: false)
        }
        if let area = index.area(of: level) { return place(level, area) }
        guard let scene = OEMLevelTable.scenes[level], let area = scene.subregionID, index.level(of: area) != nil else { return .none }
        guard let targets = portalTargets(area) else {
            return region == nil || regionOf(area) == region ? .needsPortals(area: area, level: level) : .none
        }
        return targets.contains(level) ? place(level, area) : .none
    }

    /// OEM's rule for a guessed area (`Rm`): an exact place is taken at
    /// once; a guessed one only when the reading before guessed the same.
    struct Agreement {
        private var last: OEMLayerPlace?

        mutating func accept(_ place: OEMLayerPlace) -> OEMLayerPlace? {
            defer { last = place.exact ? nil : place }
            return place.exact || last == place ? place : nil
        }
    }

    /// The game ↔ 2D map transform of a level (the HUD's, chosen by level id).
    static func transform(of level: String, in region: OEMRegion) -> OEMGameTransform? {
        guard let place = OEMLevelTable.place(mapID: nil, levelID: level), place.regionID == region.id else { return nil }
        return region.transform(subregion: place.subregionID)
    }
}
