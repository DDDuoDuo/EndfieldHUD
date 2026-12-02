import Foundation
import simd

// MARK: - Files

/// Where a region's Overview files live (OEM's Diorama on the 3D Map's
/// temporary path, permitted with the Layered preview). HOOK: when OEM's
/// channel entry (`OEMLayerChannelEntry`) names the Diorama's files, build
/// these from it and delete the folder token.
enum OEMOverviewSource {
    /// A region's scene file or mesh pack.
    static func file(_ name: String) -> URL? {
        URL(string: OEMRules.Overview.path + OEMRules.Overview.folder + OEMRules.Overview.assets + name, relativeTo: OEMRules.Layer.base)?.absoluteURL
    }

    /// A texture by its file name (its SHA-256).
    static func texture(_ file: String) -> URL? { Self.file(OEMRules.Overview.textures + file) }

    /// The source key kept files are tied to (the folder is content-addressed: nothing in it changes).
    static var key: String { OEMRules.Overview.path + OEMRules.Overview.folder }

    /// A region's files on disk: the scene file, the pack and each texture
    /// (`OEMDiskCache`'s `layer/`), named so they are kept and evicted together.
    static func diskName(region: String) -> String { OEMRules.Overview.diskPrefix + region }
    static func diskName(region: String, pack: String) -> String { diskName(region: region) + "-" + pack.replacingOccurrences(of: ".bin", with: "") }
    static func diskName(region: String, texture file: String) -> String {
        diskName(region: region) + "-" + file.prefix(OEMRules.Overview.diskHashDigits)
    }
}

/// A region's Overview scene file (`atlos-<region>.json`), checked whole as
/// untrusted input: every count, number and name within its cap, every
/// reference resolved. OEM's Unity scene graph (bundles of nodes with local
/// transforms, meshes and renderers), its materials (only the looks the
/// Overview draws are kept, `Material`), its texture table, the pack's
/// manifest, and Wuling's hover and starting values.
struct OEMOverviewFile {
    /// A pack entry (`nt`): its id, per attribute slot its scalar count
    /// (nil when absent), its submeshes' index counts, and which slots are
    /// stored as 16 bits.
    struct Mesh: Equatable {
        let id: String
        let counts: [Int?]
        let subMeshes: [Int]
        let narrow: Int
        var vertices: Int { (counts[0] ?? 0) / 3 }
    }

    enum MeshRef: Equatable {
        /// Unity's built-in plane (10 × 10 units on x and z, facing up) and quad (1 × 1 on x and y).
        case plane, quad
        case asset(String)
    }

    struct Node {
        let id: String
        let parent: String
        let name: String
        let active: Bool
        /// Unity's (left-handed) local transform.
        let position: SIMD3<Double>
        let rotation: SIMD4<Double>
        let scale: SIMD3<Double>
        let mesh: MeshRef?
        /// The renderer's materials (nil: no renderer, or one turned off) and its sorting order.
        let materials: [String]?
        let sortingOrder: Int
    }

    struct Bundle {
        let name: String
        let root: String
        let nodes: [Node]
    }

    struct Slot: Equatable {
        let texture: String
        let scale: SIMD2<Float>
        let offset: SIMD2<Float>
    }

    /// A material the Overview draws (OEM's `MinimapTerrain` looks).
    struct Material {
        enum Variant { case contour, building, outline }
        enum Blend { case over, add }
        enum Cull { case none, front, back }
        let name: String
        let variant: Variant
        let blend: Blend
        let cull: Cull
        let writesDepth: Bool
        let depthAlways: Bool
        /// The values its look reads (`OEMRules.Overview`'s lists).
        let floats: [String: Float]
        let colours: [String: SIMD4<Float>]
        let slot: Slot?
        /// Starting values are scaled by these (`introScale`).
        let intro: [String: Float]
        /// A zero auxiliary normal faces nothing (Wuling's river and miasma).
        let zeroAux: Bool
    }

    struct Texture: Equatable {
        let file: String
        let srgb: Bool
        let clamps: Bool
    }

    /// Wuling's hover (`hoverTracks`): a node under a level's building
    /// root, by its path of names, goes from `from` to `to`.
    struct Track: Equatable {
        let path: String
        let property: String
        let from: Float
        let to: Float
    }

    /// A starting value (`initialMaterials`) for the materials of the node at `path` from the mount.
    struct Setting: Equatable {
        let path: String
        let property: String
        let value: Float
    }

    let region: String
    let pack: OEMRules.Overview.Pack
    let binary: String
    let meshes: [Mesh]
    let bundles: [String: Bundle]
    let materials: [String: Material]
    let textures: [String: Texture]
    let hover: [Track]
    let initial: [Setting]
    /// Dijiang's hull mesh.
    let hull: String?

    /// The pack's exact size, from its manifest (`nt`'s layout).
    var packBytes: Int? { try? OEMOverviewPack.layout(meshes, slots: pack.slots, hull: hull).total }

    /// The bundles the Overview places: the region model and its levels' (none for Dijiang's hull).
    var placedBundles: [Bundle] {
        guard let mount = pack.mount, let prefix = pack.levelPrefix, let region = bundles[mount] else { return [] }
        let rules = OEMRules.Overview.self
        return [region] + bundles.values.filter { $0.name.hasPrefix(prefix) && ($0.name.hasSuffix(rules.buildingSuffix) || $0.name.hasSuffix(rules.groundSuffix)) }
            .sorted { $0.name < $1.name }
    }

    /// The ids of a bundle's nodes that show: each active, under active parents.
    func shown(_ bundle: Bundle) -> Set<String> {
        var parents: [String: String] = [:], active: [String: Bool] = [:]
        for node in bundle.nodes { parents[node.id] = node.parent; active[node.id] = node.active }
        var shown = Set<String>()
        for node in bundle.nodes {
            var id: String? = node.id, depth = 0, visible = true
            while let current = id, depth <= OEMRules.Overview.maximumDepth {
                guard active[current] == true else { visible = false; break }
                id = current == bundle.root ? nil : parents[current]
                depth += 1
            }
            if visible, id == nil { shown.insert(node.id) }
        }
        return shown
    }

    /// The textures the drawn nodes' looks read, by name.
    var drawnTextures: [String: Texture] {
        var used: [String: Texture] = [:]
        for bundle in placedBundles {
            let visible = shown(bundle)
            for node in bundle.nodes where visible.contains(node.id) && node.mesh != nil && !OEMRules.Overview.skippedNodes.contains(node.name) {
                for name in node.materials ?? [] {
                    guard let material = materials[name], material.variant != .building, let slot = material.slot,
                          let texture = textures[slot.texture] else { continue }
                    used[slot.texture] = texture
                }
            }
        }
        return used
    }

    static func decode(_ data: Data, region: String) throws -> OEMOverviewFile {
        let rules = OEMRules.Overview.self
        typealias J = OEMLayerJSON
        guard let pack = rules.packs[region] else { throw OEMLoadError.invalidData }
        guard data.count <= OEMRules.Layer.jsonMaximumBytes else { throw OEMLoadError.tooLarge }
        let root = try J.object(try JSONSerialization.jsonObject(with: data))
        guard try J.integer(root["packVersion"]) == rules.packVersion else { throw OEMLoadError.invalidData }
        let binary = try J.string(root["binary"])
        guard J.matches(binary, "^" + pack.stem + "-[a-f0-9]{\(OEMRules.Layer.hashDigits)}[.]bin$") else { throw OEMLoadError.invalidData }
        var hull: String?
        if pack.hullLevel != nil {
            hull = try J.string(try J.object(root["hull"])["mesh"])
        }

        // The pack's manifest.
        var meshIDs = Set<String>()
        let meshes = try J.array(root["entries"], maximum: rules.maximumMeshes).map { item -> Mesh in
            let entry = try J.array(item)
            guard entry.count == 5 else { throw OEMLoadError.invalidData }
            let id = try J.string(entry[0])
            _ = try J.string(entry[1])
            let counts = try J.array(entry[2]).map { value -> Int? in
                value is NSNull ? nil : try J.count(value, maximum: rules.maximumIndices * 4)
            }
            let subMeshes = try J.array(entry[3], maximum: rules.maximumSubMeshes).map { value -> Int in
                let sub = try J.object(value)
                return try J.count(sub["indexCount"], maximum: rules.maximumIndices)
            }
            let narrow = try J.count(entry[4], maximum: (1 << pack.slots.count) - 1)
            guard meshIDs.insert(id).inserted, counts.count == pack.slots.count else { throw OEMLoadError.invalidData }
            return Mesh(id: id, counts: counts, subMeshes: subMeshes, narrow: narrow)
        }
        guard !meshes.isEmpty else { throw OEMLoadError.invalidData }
        _ = try OEMOverviewPack.layout(meshes, slots: pack.slots, hull: hull)
        if let hull, !meshIDs.contains(hull) { throw OEMLoadError.invalidData }

        // The scene graph.
        let scene = try J.object(root["scene"])
        var bundles: [String: Bundle] = [:], nodeCount = 0
        for item in try J.array(scene["bundles"], maximum: rules.maximumBundles) {
            let bundle = try J.object(item)
            let name = try J.string(bundle["rootName"]), rootID = try J.string(bundle["rootPathId"])
            let items = try J.array(bundle["nodes"], maximum: rules.maximumNodes)
            nodeCount = try J.sum(nodeCount, items.count, cap: rules.maximumNodes)
            var ids = Set<String>()
            let nodes = try items.map { value -> Node in
                let node = try J.object(value)
                let id = try J.string(node["pathId"])
                guard ids.insert(id).inserted else { throw OEMLoadError.invalidData }
                var mesh: MeshRef?
                if let value = node["mesh"] {
                    let object = try J.object(value)
                    switch try J.string(object["kind"]) {
                    case "plane": mesh = .plane
                    case "quad": mesh = .quad
                    case "asset": mesh = .asset(try J.string(object["sourcePathId"]))
                    default: mesh = nil
                    }
                }
                var materials: [String]?, sorting = 0
                if let value = node["renderer"] {
                    let renderer = try J.object(value)
                    let names = try J.array(renderer["materials"] ?? [Any](), maximum: rules.maximumRendererMaterials).map { try J.string($0) }
                    let enabled = try renderer["enabled"].map { try J.bool($0) } ?? true
                    sorting = try renderer["sortingOrder"].map { try J.integer($0) } ?? 0
                    materials = enabled && !names.isEmpty ? names : nil
                }
                let rotation = try J.array(node["localRotation"])
                guard rotation.count == 4 else { throw OEMLoadError.invalidData }
                let quaternion = SIMD4(try J.coordinate(rotation[0]), try J.coordinate(rotation[1]), try J.coordinate(rotation[2]),
                                       try J.coordinate(rotation[3]))
                let scale = try J.position(node["localScale"])
                guard simd_length(quaternion) > 0, [scale.x, scale.y, scale.z].allSatisfy({ abs($0) <= rules.maximumScale }) else {
                    throw OEMLoadError.invalidData
                }
                return Node(id: id, parent: try J.string(node["parentPathId"]), name: try J.string(node["name"]), active: try J.bool(node["active"]),
                            position: try J.position(node["localPosition"]), rotation: quaternion, scale: scale, mesh: mesh,
                            materials: materials, sortingOrder: sorting)
            }
            guard ids.contains(rootID), bundles[name] == nil else { throw OEMLoadError.invalidData }
            bundles[name] = Bundle(name: name, root: rootID, nodes: nodes)
        }
        guard bundles[rules.panelBundle] != nil else { throw OEMLoadError.invalidData }

        // Textures and materials.
        let table = try J.object(root["textures"])
        guard table.count <= rules.maximumTextures else { throw OEMLoadError.invalidData }
        var textures: [String: Texture] = [:]
        for (name, value) in table {
            let texture = try J.object(value)
            let file = try J.string(texture["file"])
            guard J.matches(file, rules.textureFilePattern) else { throw OEMLoadError.invalidData }
            let wrap = try (texture["sampler"].map { try J.object($0) }).map { try J.count($0["wrapU"], maximum: Int(Int16.max)) }
            let clamps = try wrap.map { $0 == rules.wrapClamp } ?? (texture["clamp"].map { try J.bool($0) } ?? rules.clampTextures.contains(name))
            let srgb = try texture["srgb"].map { try J.bool($0) } ?? (name.range(of: rules.linearTextures, options: [.regularExpression, .caseInsensitive]) == nil)
            textures[name] = Texture(file: file, srgb: srgb, clamps: clamps)
        }
        let materialTable = try J.object(root["materials"])
        guard materialTable.count <= rules.maximumMaterials else { throw OEMLoadError.invalidData }
        var materials: [String: Material] = [:]
        for (name, value) in materialTable {
            if let material = try Self.material(name, try J.object(value), pack: pack), material.slot.map({ textures[$0.texture] != nil }) ?? true {
                materials[name] = material
            }
        }

        // Wuling's hover and starting values.
        var hover: [Track] = [], initial: [Setting] = []
        if let value = scene["hoverTracks"] {
            hover = try J.array(value, maximum: rules.maximumTracks).map { item in
                let track = try J.object(item)
                let keys = try J.array(track["keys"])
                guard keys.count >= 2 else { throw OEMLoadError.invalidData }
                return Track(path: try J.string(track["path"]), property: try J.string(track["property"]),
                             from: Float(try J.coordinate(try J.object(keys.first)["value"])), to: Float(try J.coordinate(try J.object(keys.last)["value"])))
            }
        }
        if let value = scene["initialMaterials"] {
            initial = try J.array(value, maximum: rules.maximumTracks).map { item in
                let setting = try J.object(item)
                return Setting(path: try J.string(setting["path"]), property: try J.string(setting["property"]),
                               value: Float(try J.coordinate(setting["value"])))
            }
        }
        return OEMOverviewFile(region: region, pack: pack, binary: binary, meshes: meshes, bundles: bundles, materials: materials,
                               textures: textures, hover: hover, initial: initial, hull: hull)
    }

    /// A material entry as a look the Overview draws, or nil for one it
    /// leaves out (another shader or keyword, an unsupported blend, a dropped
    /// name, a value missing); a malformed value refuses the file.
    private static func material(_ name: String, _ object: [String: Any], pack: OEMRules.Overview.Pack) throws -> Material? {
        let rules = OEMRules.Overview.self
        typealias J = OEMLayerJSON
        let shader = try J.string(object["shader"])
        let keywords = try J.array(object["keywords"] ?? [Any]()).map { try J.string($0) }
        var floats: [String: Float] = [:], colours: [String: SIMD4<Float>] = [:], intro: [String: Float] = [:]
        for (key, value) in try J.object(object["floats"] ?? [String: Any]()) { floats[key] = Float(try J.coordinate(value)) }
        for (key, value) in try J.object(object["colors"] ?? [String: Any]()) {
            let items = try J.array(value)
            guard items.count == 4 else { throw OEMLoadError.invalidData }
            colours[key] = SIMD4(Float(try J.coordinate(items[0])), Float(try J.coordinate(items[1])), Float(try J.coordinate(items[2])),
                                 Float(try J.coordinate(items[3])))
        }
        for (key, value) in try J.object(object["introScale"] ?? [String: Any]()) { intro[key] = Float(try J.coordinate(value)) }
        var slots: [String: Slot] = [:]
        for (key, value) in try J.object(object["textures"] ?? [String: Any]()) {
            guard let slot = value as? [String: Any], let texture = slot["tex"] as? String else { continue }
            let scale = try J.array(slot["scale"]), offset = try J.array(slot["offset"])
            guard scale.count == 2, offset.count == 2 else { throw OEMLoadError.invalidData }
            slots[key] = Slot(texture: try J.string(texture), scale: SIMD2(Float(try J.coordinate(scale[0])), Float(try J.coordinate(scale[1]))),
                              offset: SIMD2(Float(try J.coordinate(offset[0])), Float(try J.coordinate(offset[1]))))
        }

        guard shader.contains(rules.shader), !rules.droppedMaterials.contains(name) else { return nil }
        let variant: Material.Variant, needed: [String], tinted: [String], slot: Slot?
        if keywords.contains(rules.contourKeyword) {
            variant = .contour; needed = rules.contourFloats; tinted = rules.contourColours; slot = slots[rules.contourSlot]
        } else if keywords.contains(rules.buildingKeyword) {
            variant = .building; needed = rules.buildingFloats; tinted = rules.buildingColours; slot = slots[rules.buildingSlot]
        } else if keywords.contains(rules.outlineKeyword) {
            variant = .outline; needed = []; tinted = rules.outlineColours; slot = slots[rules.outlineSlot]
        } else {
            return nil
        }
        let values = rules.commonFloats + needed
        guard values.allSatisfy({ floats[$0] != nil }), tinted.allSatisfy({ colours[$0] != nil }), variant == .building || slot != nil else { return nil }
        let blend: Material.Blend
        switch (Int(floats["_SrcBlend"]!), Int(floats["_DstBlend"]!)) {
        case (rules.blendOne, rules.blendOneMinusSourceAlpha): blend = .over
        case (rules.blendOne, rules.blendOne): blend = .add
        default: return nil
        }
        // The terrain reads the model's height; a plate's picture is one channel with no content colour or alpha test.
        if variant == .contour, let axis = colours["_HDir"], SIMD3(axis.x, axis.y, axis.z) != rules.heightAxis { return nil }
        if variant == .outline, let content = colours["_ContentColor"], content.x != 0 || content.y != 0 || content.z != 0 { return nil }
        if (floats[rules.alphaTest] ?? 0) > 0.5 { return nil }
        if pack.wuling, let names = rules.linearColours[name] {
            func linear(_ c: Float) -> Float { Float(OEMSceneColour.linear(channel: Double(c))) }
            for key in names { colours[key] = colours[key].map { SIMD4(linear($0.x), linear($0.y), linear($0.z), $0.w) } }
        }
        let cull: Material.Cull
        switch Int(floats["_CullMode"]!) {
        case rules.cullBack: cull = .back
        case rules.cullFront: cull = .front
        default: cull = .none
        }
        var kept: [String: Float] = [:]
        for key in values { kept[key] = floats[key] }
        return Material(name: name, variant: variant, blend: blend, cull: cull, writesDepth: floats["_MiniMapZWrite"]! > 0.5,
                        depthAlways: Int(floats["_ZTest"]!) == rules.depthAlways || (floats[rules.disableDepthTest] ?? 0) > 0.5,
                        floats: kept, colours: colours, slot: slot, intro: intro, zeroAux: pack.wuling && rules.zeroAuxMaterials.contains(name))
    }
}

// MARK: - Mesh pack

/// One mesh of a pack, decoded: positions, normals (OEM's octahedral
/// packing undone), the first two texture coordinate sets (the terrain's
/// auxiliary normal rides in them), indices and its submeshes' index ranges.
struct OEMOverviewMesh {
    let positions: [Float]
    let normals: [Float]?
    let uv0: [Float]?
    let uv0Width: Int
    let uv1: [Float]?
    let uv1Width: Int
    let indices: [UInt32]
    let subMeshes: [Range<Int>]
    var vertexCount: Int { positions.count / 3 }
}

/// OEM's Diorama mesh pack (`nt`, version 2): no header, little-endian,
/// attribute-major (every mesh's positions, then every mesh's normals, and
/// so on in the manifest's order), each array aligned to its element's size
/// with zero padding, 16-bit where the entry's narrow mask says (half
/// floats, 16-bit indices); the arrays fill the file exactly, its SHA-256
/// starts with the digits in its name, every value is finite and within
/// `coordinateLimit`, every index in range and no primitive restart, the
/// submeshes cover the indices. Offsets are summed with overflow checks.
enum OEMOverviewPack {
    struct Span {
        let mesh: Int
        let slot: Int
        let offset: Int
        let count: Int
        let narrow: Bool
    }

    /// Every array's place and the file's size, from the manifest alone.
    static func layout(_ meshes: [OEMOverviewFile.Mesh], slots: [String], hull: String?) throws -> (spans: [Span], total: Int) {
        let rules = OEMRules.Overview.self
        guard let indexSlot = slots.firstIndex(of: "indices") else { throw OEMLoadError.invalidData }
        var spans: [Span] = [], offset = 0, vertices = 0, indices = 0
        for mesh in meshes {
            guard let count = mesh.counts[0], count > 0, count % 3 == 0, let indexCount = mesh.counts[indexSlot], indexCount > 0, indexCount % 3 == 0,
                  mesh.subMeshes.reduce(0, +) == indexCount else { throw OEMLoadError.invalidData }
            let vertexCount = count / 3
            // The hull keeps full-precision positions and normals.
            if mesh.id == hull, mesh.narrow & 3 != 0 { throw OEMLoadError.invalidData }
            for (slot, name) in slots.enumerated() {
                guard let scalars = mesh.counts[slot] else {
                    if mesh.narrow & (1 << slot) != 0 { throw OEMLoadError.invalidData }
                    continue
                }
                let perVertex = scalars / vertexCount
                switch name {
                case "vertices", "normals": guard scalars == vertexCount * 3 else { throw OEMLoadError.invalidData }
                case "indices": break
                default: guard scalars % vertexCount == 0, (1...4).contains(perVertex) else { throw OEMLoadError.invalidData }
                }
            }
            vertices = try OEMLayerJSON.sum(vertices, vertexCount, cap: rules.maximumVertices)
            indices = try OEMLayerJSON.sum(indices, indexCount, cap: rules.maximumIndices)
        }
        for slot in slots.indices {
            for (index, mesh) in meshes.enumerated() {
                guard let count = mesh.counts[slot] else { continue }
                let narrow = mesh.narrow & (1 << slot) != 0, size = narrow ? 2 : 4
                let start = (offset + size - 1) / size * size
                let (bytes, over) = count.multipliedReportingOverflow(by: size)
                let end = start.addingReportingOverflow(bytes)
                guard !over, !end.overflow else { throw OEMLoadError.invalidData }
                spans.append(Span(mesh: index, slot: slot, offset: start, count: count, narrow: narrow))
                offset = end.partialValue
            }
        }
        guard offset <= OEMRules.Layer.binaryMaximumBytes else { throw OEMLoadError.invalidData }
        return (spans, offset)
    }

    /// The pack `name` of `file`, checked whole; nothing of a refused pack is used.
    static func decode(_ bytes: Data, name: String, file: OEMOverviewFile) throws -> [String: OEMOverviewMesh] {
        guard !bytes.isEmpty, bytes.count <= OEMRules.Layer.binaryMaximumBytes, name == file.binary,
              let hash = name.range(of: "[a-f0-9]{\(OEMRules.Layer.hashDigits)}(?=[.]bin$)", options: .regularExpression),
              OEMDiskCache.sha256(bytes).hasPrefix(String(name[hash])) else { throw OEMLoadError.invalidData }
        let slots = file.pack.slots, layout = try layout(file.meshes, slots: slots, hull: file.hull)
        guard layout.total == bytes.count else { throw OEMLoadError.invalidData }
        let limit = Float(OEMRules.Layer.coordinateLimit)
        var floats: [Int: [Int: [Float]]] = [:], indexArrays: [Int: [UInt32]] = [:]
        let indexSlot = slots.firstIndex(of: "indices")!, normalSlot = slots.firstIndex(of: "normals")!
        let valid: Bool = bytes.withUnsafeBytes { raw -> Bool in
            var cursor = 0
            for span in layout.spans {
                // Alignment padding is zero.
                while cursor < span.offset {
                    guard raw[cursor] == 0 else { return false }
                    cursor += 1
                }
                let size = span.narrow ? 2 : 4
                if span.slot == indexSlot {
                    let vertices = file.meshes[span.mesh].vertices
                    var values = [UInt32](repeating: 0, count: span.count)
                    for k in 0..<span.count {
                        let value = span.narrow ? UInt32(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: span.offset + k * 2, as: UInt16.self)))
                            : UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: span.offset + k * 4, as: UInt32.self))
                        guard Int(value) < vertices else { return false }
                        values[k] = value
                    }
                    indexArrays[span.mesh] = values
                } else {
                    var values = [Float](repeating: 0, count: span.count)
                    let packed = span.slot == normalSlot && !span.narrow
                    for k in 0..<span.count {
                        let bits = span.narrow ? half(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: span.offset + k * 2, as: UInt16.self)))
                            : UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: span.offset + k * 4, as: UInt32.self))
                        values[k] = Float(bitPattern: bits)
                    }
                    if packed { unpackNormals(&values) }
                    guard values.allSatisfy({ $0.isFinite && abs($0) <= limit }) else { return false }
                    floats[span.mesh, default: [:]][span.slot] = values
                }
                cursor = span.offset + span.count * size
            }
            return cursor == raw.count
        }
        guard valid else { throw OEMLoadError.invalidData }
        var meshes: [String: OEMOverviewMesh] = [:]
        let uv0 = slots.firstIndex(of: "uv0")!, uv1 = slots.firstIndex(of: "uv1")!
        for (index, entry) in file.meshes.enumerated() {
            guard let positions = floats[index]?[0], let indices = indexArrays[index] else { throw OEMLoadError.invalidData }
            var ranges: [Range<Int>] = [], start = 0
            for count in entry.subMeshes { ranges.append(start..<(start + count)); start += count }
            let vertices = entry.vertices
            meshes[entry.id] = OEMOverviewMesh(positions: positions, normals: floats[index]?[normalSlot], uv0: floats[index]?[uv0],
                                               uv0Width: (entry.counts[uv0] ?? 0) / vertices, uv1: floats[index]?[uv1],
                                               uv1Width: (entry.counts[uv1] ?? 0) / vertices, indices: indices, subMeshes: ranges)
        }
        return meshes
    }

    /// A half float's value as a float's bits.
    static func half(_ bits: UInt16) -> UInt32 {
        let sign = UInt32(bits & 0x8000) << 16, exponent = UInt32(bits >> 10) & 0x1F, fraction = UInt32(bits & 0x3FF)
        switch exponent {
        case 0:
            guard fraction != 0 else { return sign }
            // A subnormal half: normalised into a float.
            var e: UInt32 = 113, f = fraction
            while f & 0x400 == 0 { f <<= 1; e -= 1 }
            return sign | (e << 23) | ((f & 0x3FF) << 13)
        case 0x1F: return sign | 0x7F80_0000 | (fraction << 13)
        default: return sign | ((exponent + 112) << 23) | (fraction << 13)
        }
    }

    /// OEM's packed normals (`DecodePackedOctNormal`): a normal whose x has
    /// bit 30 set holds two 10-bit signed octahedral values in its low 20 bits.
    static func unpackNormals(_ values: inout [Float]) {
        for vertex in 0..<(values.count / 3) {
            let bits = values[vertex * 3].bitPattern
            guard bits & 0x4000_0000 != 0 else { continue }
            let sx = Int32(bitPattern: bits << 22) >> 22, sy = Int32(bitPattern: (bits >> 10) << 22) >> 22
            let p = SIMD2(Float(sx), Float(sy)) / 511
            var n = SIMD3(p.x, p.y, 1 - abs(p.x) - abs(p.y))
            if n.z < 0 {
                let folded = SIMD2(1 - abs(n.y), 1 - abs(n.x))
                n.x = folded.x * (n.x >= 0 ? 1 : -1)
                n.y = folded.y * (n.y >= 0 ? 1 : -1)
            }
            n = simd_normalize(n)
            values[vertex * 3] = n.x; values[vertex * 3 + 1] = n.y; values[vertex * 3 + 2] = n.z
        }
    }
}
