import CoreGraphics
import Foundation
import Metal
import simd

/// A region's Overview laid out on the CPU (a worker): OEM's scene graph
/// placed as its site places it (`qn`: the panel, the region model at its
/// mount, each level's white model under `Buildings` and its plates under
/// `BuildingGround`; Dijiang's hull under the zoom root, turned), Unity's
/// left-handed transforms turned right-handed, every drawn submesh baked
/// into panel space with its material's values (starting values applied)
/// and, under a level's white model, its lit values. Panel space is OEM's
/// scene as its fixed camera sees it: looking along −z, y up on screen.
struct OEMOverviewModel {
    typealias Vertex = OEMOverviewShaders.Vertex
    typealias Style = OEMOverviewShaders.Style
    typealias Material = OEMOverviewFile.Material

    /// One submesh with one material: its index range, look and order; the
    /// level it belongs to, and its style when that level is lit.
    struct Draw {
        let start: Int
        let count: Int
        let variant: Material.Variant
        let hull: Bool
        let blend: Material.Blend
        let cull: Material.Cull
        let writesDepth: Bool
        let depthAlways: Bool
        let texture: String?
        let order: Int
        /// Its node's origin (the farther of two draws of one order draws first).
        let origin: SIMD3<Float>
        let level: Int?
        let style: Style
        let lit: Style?
        let minimum: SIMD3<Float>
        let maximum: SIMD3<Float>
    }

    /// A level (an area's white model and plates): its 3D index level id,
    /// where its name stands (its plates' centre), and its draws a press finds.
    struct Level {
        let id: String
        let anchor: SIMD3<Float>
        let picked: [Int]
    }

    let region: String
    var vertices: [Vertex] = []
    var indices: [UInt32] = []
    var draws: [Draw] = []
    var levels: [Level] = []
    var minimum = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
    var maximum = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
    /// The levels' box (their white models and plates): the view fits it and its middle stays over it.
    var reach = (minimum: SIMD3<Float>.zero, maximum: SIMD3<Float>.zero)
    /// The levels as OEM's view faces them (panel x across, y up): their
    /// vertices' box there, and their middle.
    var fit = (low: SIMD2<Float>.zero, high: SIMD2<Float>.zero, centre: SIMD3<Float>.zero)

    /// A placed node: its panel transform, whether it shows, its names from
    /// the mount (`initialMaterials`) and from its level's white model root
    /// (`hoverTracks`), and its level.
    private struct Placed {
        let node: OEMOverviewFile.Node
        let world: simd_double4x4
        let shown: Bool
        let path: String
        let levelPath: String?
        let level: Int?
        let ground: Bool
    }

    /// Lays out `file` with its decoded `meshes`; `cancelled` is checked between nodes.
    static func build(_ file: OEMOverviewFile, meshes: [String: OEMOverviewMesh], cancelled: () -> Bool) throws -> OEMOverviewModel {
        let rules = OEMRules.Overview.self
        var model = OEMOverviewModel(region: file.region)
        guard let panel = file.bundles[rules.panelBundle] else { throw OEMLoadError.invalidData }
        let panelNodes = Self.tree(panel)
        // OEM's panel root is made at scale 1 (its file says 0).
        func world(_ names: [String]) throws -> simd_double4x4 {
            var current = panelNodes.byID[panel.root], matrix = matrix_identity_double4x4
            for name in names {
                guard let id = current?.id, let next = panelNodes.children[id]?.first(where: { $0.name == name }) else { throw OEMLoadError.invalidData }
                matrix = matrix * Self.local(next)
                current = next
            }
            return matrix
        }

        if let hull = file.hull, let level = file.pack.hullLevel {
            guard let mesh = meshes[hull], let material = file.materials[rules.hullMaterial], material.variant == .building else { throw OEMLoadError.invalidData }
            let turn = simd_quatd(angle: Double(rules.hullTurn), axis: SIMD3(0, 1, 0))
            let placement = try world(rules.hullMount) * simd_double4x4(turn)
            model.levels.append(Level(id: level, anchor: .zero, picked: []))
            try model.add(mesh: mesh, at: placement, materials: [material], node: nil, level: 0, path: "", levelPath: "", ground: false, file: file, hull: true)
            model.finishLevels(ground: [:])
        } else if let mount = file.pack.mount, let levelPrefix = file.pack.levelPrefix, let region = file.placedBundles.first {
            let mounted = try world(rules.mountPath + [mount])
            var placed = Self.place(region, in: file, under: mounted, rootName: mount + rules.cloneSuffix, path: "", level: nil, ground: false)
            func mountPoint(_ names: [String]) throws -> (world: simd_double4x4, path: String) {
                let path = ([mount + rules.cloneSuffix] + names).joined(separator: "/")
                guard let found = placed.first(where: { $0.path == path }) else { throw OEMLoadError.invalidData }
                return (found.world, path)
            }
            let buildings = try mountPoint(rules.buildingsPath), grounds = try mountPoint(rules.groundsPath)
            var levelIndex: [String: Int] = [:]
            for bundle in file.placedBundles where bundle.name.hasPrefix(levelPrefix) {
                let name = bundle.name, building = name.hasSuffix(rules.buildingSuffix), ground = name.hasSuffix(rules.groundSuffix)
                let stem = String(name.dropLast(building ? rules.buildingSuffix.count : rules.groundSuffix.count))
                let id = stem.replacingOccurrences(of: rules.insidePrefix, with: "", options: .regularExpression)
                let index = levelIndex[id] ?? model.levels.count
                if levelIndex[id] == nil { levelIndex[id] = index; model.levels.append(Level(id: id, anchor: .zero, picked: [])) }
                let mountedAt = building ? buildings : grounds
                placed += Self.place(bundle, in: file, under: mountedAt.world, rootName: name + rules.cloneSuffix, path: mountedAt.path,
                                     level: index, ground: ground)
            }
            var groundBounds: [Int: (SIMD3<Float>, SIMD3<Float>)] = [:]
            for item in placed {
                if cancelled() { throw OEMSceneBuildError.cancelled }
                guard item.shown, let names = item.node.materials, let reference = item.node.mesh, !rules.skippedNodes.contains(item.node.name) else { continue }
                let mesh: OEMOverviewMesh
                switch reference {
                case .plane: mesh = Self.plane
                case .quad: mesh = Self.quad
                case .asset(let id):
                    guard let found = meshes[id] else { continue }
                    mesh = found
                }
                let groups = max(1, mesh.subMeshes.count)
                let materials = (0..<groups).map { file.materials[names[min($0, names.count - 1)]] }
                let first = model.draws.count
                try model.add(mesh: mesh, at: item.world, materials: materials, node: item.node, level: item.level, path: item.path,
                              levelPath: item.levelPath, ground: item.ground, file: file, hull: false)
                if item.ground, let level = item.level, model.draws.count > first {
                    for draw in model.draws[first...] {
                        let kept = groundBounds[level]
                        groundBounds[level] = (simd_min(kept?.0 ?? draw.minimum, draw.minimum), simd_max(kept?.1 ?? draw.maximum, draw.maximum))
                    }
                }
            }
            model.finishLevels(ground: groundBounds)
        } else {
            throw OEMLoadError.invalidData
        }
        guard !model.draws.isEmpty, model.minimum.x <= model.maximum.x else { throw OEMLoadError.invalidData }
        model.fitView()
        return model
    }

    // MARK: Placing

    /// A bundle's nodes by id and by parent.
    private static func tree(_ bundle: OEMOverviewFile.Bundle) -> (byID: [String: OEMOverviewFile.Node], children: [String: [OEMOverviewFile.Node]]) {
        var byID: [String: OEMOverviewFile.Node] = [:], children: [String: [OEMOverviewFile.Node]] = [:]
        for node in bundle.nodes {
            byID[node.id] = node
            if node.id != bundle.root { children[node.parent, default: []].append(node) }
        }
        return (byID, children)
    }

    /// A node's local transform, Unity's left-handed one turned as OEM's site
    /// turns it (`Gn`, `Yn`: z and the rotation's x and y negated).
    private static func local(_ node: OEMOverviewFile.Node) -> simd_double4x4 {
        let p = node.position, q = node.rotation
        var matrix = simd_double4x4(simd_normalize(simd_quatd(ix: -q.x, iy: -q.y, iz: q.z, r: q.w)))
        matrix.columns.0 *= node.scale.x; matrix.columns.1 *= node.scale.y; matrix.columns.2 *= node.scale.z
        matrix.columns.3 = SIMD4(p.x, p.y, -p.z, 1)
        return matrix
    }

    /// A bundle placed under `parent`, every node with its panel transform,
    /// depth first, no deeper than `maximumDepth`; a node shows while it and
    /// its parents are active. Paths name the root `rootName`.
    private static func place(_ bundle: OEMOverviewFile.Bundle, in file: OEMOverviewFile, under parent: simd_double4x4, rootName: String,
                              path: String, level: Int?, ground: Bool) -> [Placed] {
        let (byID, children) = tree(bundle), shown = file.shown(bundle)
        guard let root = byID[bundle.root] else { return [] }
        var placed: [Placed] = []
        var stack: [(node: OEMOverviewFile.Node, parent: simd_double4x4, path: String, levelPath: String?, depth: Int)] =
            [(root, parent, path.isEmpty ? rootName : path + "/" + rootName, level == nil || ground ? nil : "", 0)]
        while let next = stack.popLast() {
            let world = next.parent * local(next.node)
            placed.append(Placed(node: next.node, world: world, shown: shown.contains(next.node.id), path: next.path, levelPath: next.levelPath,
                                 level: level, ground: ground))
            guard next.depth < OEMRules.Overview.maximumDepth else { continue }
            for child in (children[next.node.id] ?? []).reversed() {
                let levelPath = next.levelPath.map { $0.isEmpty ? child.name : $0 + "/" + child.name }
                stack.append((child, world, next.path + "/" + child.name, levelPath, next.depth + 1))
            }
        }
        return placed
    }

    // MARK: Draws

    /// Bakes `mesh` at `world` into the vertices, and a draw per submesh
    /// whose material the Overview draws.
    private mutating func add(mesh: OEMOverviewMesh, at world: simd_double4x4, materials: [Material?], node: OEMOverviewFile.Node?, level: Int?,
                              path: String, levelPath: String?, ground: Bool, file: OEMOverviewFile, hull: Bool) throws {
        guard materials.contains(where: { $0 != nil }) else { return }
        let base = vertices.count
        guard base + mesh.vertexCount <= OEMRules.Overview.maximumVertices else { throw OEMLoadError.invalidData }
        let w = simd_float4x4(columns: (SIMD4<Float>(world.columns.0), SIMD4<Float>(world.columns.1), SIMD4<Float>(world.columns.2),
                                        SIMD4<Float>(world.columns.3)))
        let linear = simd_float3x3(SIMD3(w.columns.0.x, w.columns.0.y, w.columns.0.z),
                                                               SIMD3(w.columns.1.x, w.columns.1.y, w.columns.1.z),
                                                               SIMD3(w.columns.2.x, w.columns.2.y, w.columns.2.z))
        let normalMatrix = linear.determinant != 0 ? linear.inverse.transpose : linear
        let normals = mesh.normals ?? Self.smoothNormals(mesh)
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude), high = -low
        for v in 0..<mesh.vertexCount {
            let p = SIMD3(mesh.positions[v * 3], mesh.positions[v * 3 + 1], mesh.positions[v * 3 + 2])
            let at = w * SIMD4(p, 1), placed = SIMD3(at.x, at.y, at.z)
            low = simd_min(low, placed); high = simd_max(high, placed)
            let n = simd_normalize(normalMatrix * SIMD3(normals[v * 3], normals[v * 3 + 1], normals[v * 3 + 2]))
            var aux = SIMD3<Float>.zero
            if let uv0 = mesh.uv0, let uv1 = mesh.uv1, mesh.uv0Width >= 2, mesh.uv1Width >= 1 {
                aux = linear * SIMD3(uv0[v * mesh.uv0Width], uv0[v * mesh.uv0Width + 1], -uv1[v * mesh.uv1Width])
            }
            let uv = mesh.uv0.flatMap { mesh.uv0Width >= 2 ? SIMD2($0[v * mesh.uv0Width], $0[v * mesh.uv0Width + 1]) : nil } ?? .zero
            vertices.append(Vertex(position: placed, height: p.y, normal: Self.packed(n.x.isFinite && n.y.isFinite && n.z.isFinite ? n : SIMD3(0, 1, 0), w: 1),
                                   aux: simd_length(aux) > 0 ? Self.packed(simd_normalize(aux), w: 1) : 0, uv: Self.halves(uv)))
        }
        let origin = SIMD3(w.columns.3.x, w.columns.3.y, w.columns.3.z)
        let ranges = mesh.subMeshes.isEmpty ? [0..<mesh.indices.count] : mesh.subMeshes
        for (group, range) in ranges.enumerated() {
            guard let material = materials[min(group, materials.count - 1)], !range.isEmpty, range.upperBound <= mesh.indices.count else { continue }
            // A plate's one-channel picture only adds light.
            if material.variant == .outline, material.blend != .add { continue }
            let start = indices.count
            guard start + range.count <= OEMRules.Overview.maximumIndices else { throw OEMLoadError.invalidData }
            indices += mesh.indices[range].map { $0 + UInt32(base) }
            // A level's plates (Unity's plane in its ground bundle) are read mirrored on both axes (`uo`).
            let groundPlane = ground && node?.mesh == .plane
            let (style, lit) = Self.styles(material, node: node, path: path, levelPath: levelPath, file: file, world: linear, groundPlane: groundPlane,
                                           hull: hull)
            draws.append(Draw(start: start, count: range.count, variant: material.variant, hull: hull, blend: material.blend, cull: hull ? .none : material.cull,
                              writesDepth: hull ? false : material.writesDepth, depthAlways: material.depthAlways,
                              texture: material.variant == .building ? nil : material.slot?.texture,
                              order: hull ? OEMRules.Overview.hullOrder : Self.order(material.name, sorting: node?.sortingOrder ?? 0),
                              origin: origin, level: level, style: style, lit: level == nil ? nil : lit, minimum: low, maximum: high))
        }
        minimum = simd_min(minimum, low); maximum = simd_max(maximum, high)
    }

    /// The draw order of a material (`qn`), else the renderer's.
    private static func order(_ material: String, sorting: Int) -> Int {
        OEMRules.Overview.drawOrders.first { material.range(of: $0.pattern, options: .regularExpression) != nil }?.order ?? sorting
    }

    /// A draw's style, and its style while its level is lit (nil when lighting changes nothing).
    private static func styles(_ material: Material, node: OEMOverviewFile.Node?, path: String, levelPath: String?, file: OEMOverviewFile,
                               world: simd_float3x3, groundPlane: Bool, hull: Bool) -> (Style, Style?) {
        let rules = OEMRules.Overview.self
        var floats = material.floats
        // OEM's starting values for this node's materials (`initialMaterials`), scaled by the material's `introScale`.
        for setting in file.initial where setting.path == path && floats[setting.property] != nil {
            floats[setting.property] = setting.value * (material.intro[setting.property] ?? 1)
        }
        let style = Self.style(material, floats: floats, file: file, world: world, groundPlane: groundPlane, hull: hull, lit: false)
        guard let levelPath else { return (style, nil) }
        if hull { return (style, Self.style(material, floats: floats, file: file, world: world, groundPlane: groundPlane, hull: true, lit: true)) }
        var lit = floats
        if !file.hover.isEmpty {
            // Wuling's own hover (`kn`'s authored tracks).
            for track in file.hover where track.path == levelPath && lit[track.property] != nil {
                switch track.property {
                case rules.lightnessProperty: lit[track.property] = track.from != 0 ? floats[track.property]! * track.to / track.from : track.to
                case rules.alphaProperty: lit[track.property] = track.to
                default: break
                }
            }
        } else if let name = node?.name, let match = name.range(of: rules.hoverGlowPattern, options: .regularExpression) {
            // OEM's defaults: a hover glow shows, its shadow faintly.
            lit[rules.alphaProperty] = name[match].contains("_shadow") ? rules.litShadowGlow : rules.litGlow
        } else if material.variant == .building {
            lit[rules.lightnessProperty] = floats[rules.lightnessProperty]! * rules.litLightness
        }
        guard lit != floats else { return (style, nil) }
        return (style, Self.style(material, floats: lit, file: file, world: world, groundPlane: groundPlane, hull: false, lit: true))
    }

    private static func style(_ material: Material, floats f: [String: Float], file: OEMOverviewFile, world: simd_float3x3, groundPlane: Bool,
                              hull: Bool, lit: Bool) -> Style {
        let rules = OEMRules.Overview.self
        var style = Style()
        style.look = SIMD4(f["_Alpha"] ?? 0, f["_Lightness"] ?? 0, f["_RimMin"] ?? 0, f["_RimMax"] ?? 0)
        let slot = material.slot
        switch material.variant {
        case .contour:
            let c = material.colours
            style.colourA = c["_MountainFresnelColor"] ?? .zero
            style.colourB = c["_MountainFresnelColor2"] ?? .zero
            style.texture = SIMD4(lowHalf: slot?.scale ?? .one, highHalf: slot?.offset ?? .zero)
            let axis = simd_normalize(world * rules.heightAxis)
            style.axis = SIMD4(axis, material.zeroAux ? 1 : 0)
            style.contourA = SIMD4(f["_HeightInterval"]!, f["_Width"]!, f["_MinWidth"]!, f["_ContourSmooth"]!)
            style.contourB = SIMD4(f["_ContourFresnelMin"]!, f["_ContourFresnelMax"]!, f["_ContourFresnelIntensity"]!, f["_TerrainFresnelMin"]!)
            style.contourC = SIMD4(f["_TerrainFresnelMax"]!, f["_TerrainNormalSmoothness"]!, f["_ContourColorIntensity"]!, f["_TerrainColorIntensity"]!)
            style.contourD = SIMD4(f["_TerrainEdgeBlurIntensity"]!, f["_TerrainEdgeBlurSmoothness"]!, f["_RegionMapEditor"]!, 0)
        case .building:
            // The hatch tiles the frame as the material's texture does, at its picture's grey (linear when its table says sRGB).
            let srgb = slot.flatMap { file.textures[$0.texture]?.srgb } ?? true
            let level = srgb ? Float(OEMSceneColour.linear(channel: Double(rules.hatchLevel))) : rules.hatchLevel
            let repeats = slot?.scale ?? .zero
            style.texture = SIMD4(repeats.x, repeats.y, level, 0)
            if hull {
                // The hull lights itself in its own frame (`In`): its turn's columns, and how lit it is.
                let turn = world
                style.colourA = SIMD4(turn.columns.0, 0); style.colourB = SIMD4(turn.columns.1, 0)
                style.axis = SIMD4(turn.columns.2, lit ? rules.hullLitShare : 0)
            } else {
                style.colourA = material.colours["_InnerColor"] ?? .zero
                style.colourB = material.colours["_OuterColor"] ?? .zero
            }
        case .outline:
            style.colourA = material.colours["_OutlineColor"] ?? .zero
            style.texture = groundPlane ? SIMD4(-1, -1, 1, 1) : SIMD4(lowHalf: slot?.scale ?? .one, highHalf: slot?.offset ?? .zero)
        }
        return style
    }

    /// Each level's name spot (its plates' centre, else its white model's) and its draws a press finds.
    private mutating func finishLevels(ground: [Int: (SIMD3<Float>, SIMD3<Float>)]) {
        levels = levels.enumerated().map { index, level in
            let picked = draws.indices.filter { draws[$0].level == index && (draws[$0].variant != .outline || draws[$0].hull) }
            var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude), high = -low
            for k in picked { low = simd_min(low, draws[k].minimum); high = simd_max(high, draws[k].maximum) }
            let box = ground[index] ?? (low, high)
            return Level(id: level.id, anchor: box.0.x <= box.1.x ? (box.0 + box.1) / 2 : .zero, picked: picked)
        }
    }

    /// OEM's default view holds the levels (its fit reads their boxes, not
    /// the terrain, which runs out past the frame and fades at its edge):
    /// their middle, and their vertices' box across the view as its camera sees it.
    private mutating func fitView() {
        let levelDraws = draws.filter { $0.level != nil }
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude), high = -low
        for draw in levelDraws { low = simd_min(low, draw.minimum); high = simd_max(high, draw.maximum) }
        if levelDraws.isEmpty { low = minimum; high = maximum }
        reach = (low, high)
        var across = SIMD2<Float>(repeating: .greatestFiniteMagnitude), upper = -across
        for draw in levelDraws.isEmpty ? draws : levelDraws {
            for k in draw.start..<(draw.start + draw.count) {
                let p = vertices[Int(indices[k])].position
                across = simd_min(across, SIMD2(p.x, p.y)); upper = simd_max(upper, SIMD2(p.x, p.y))
            }
        }
        fit = across.x <= upper.x ? (across, upper, (low + high) / 2) : (SIMD2(low.x, low.y), SIMD2(high.x, high.y), (low + high) / 2)
    }

    // MARK: Picking

    /// The level whose white model a ray from `start` along `direction`
    /// (unit, panel space) meets first, OEM's hover (`kn.hover`): boxes first, then triangles.
    func level(along start: SIMD3<Float>, _ direction: SIMD3<Float>) -> Int? {
        var best: (level: Int, distance: Float)?
        for (index, level) in levels.enumerated() {
            for k in level.picked {
                let draw = draws[k]
                guard let near = Self.box(start, direction, draw.minimum, draw.maximum), near < (best?.distance ?? .greatestFiniteMagnitude) else { continue }
                var t = draw.start
                while t + 2 < draw.start + draw.count {
                    let a = vertices[Int(indices[t])].position, b = vertices[Int(indices[t + 1])].position, c = vertices[Int(indices[t + 2])].position
                    if let hit = Self.triangle(start, direction, a, b, c), hit < (best?.distance ?? .greatestFiniteMagnitude) { best = (index, hit) }
                    t += 3
                }
            }
        }
        return best?.level
    }

    /// Where a ray enters a box (slab test), or nil.
    private static func box(_ origin: SIMD3<Float>, _ direction: SIMD3<Float>, _ low: SIMD3<Float>, _ high: SIMD3<Float>) -> Float? {
        var near = -Float.greatestFiniteMagnitude, far = Float.greatestFiniteMagnitude
        for axis in 0..<3 {
            if abs(direction[axis]) < .ulpOfOne {
                guard origin[axis] >= low[axis], origin[axis] <= high[axis] else { return nil }
                continue
            }
            let a = (low[axis] - origin[axis]) / direction[axis], b = (high[axis] - origin[axis]) / direction[axis]
            near = max(near, min(a, b)); far = min(far, max(a, b))
        }
        return near <= far && far >= 0 ? max(near, 0) : nil
    }

    /// Where a ray meets a triangle (either face), or nil.
    private static func triangle(_ origin: SIMD3<Float>, _ direction: SIMD3<Float>, _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) -> Float? {
        let e1 = b - a, e2 = c - a, p = simd_cross(direction, e2), det = simd_dot(e1, p)
        guard abs(det) > 1e-9 else { return nil }
        let s = origin - a, u = simd_dot(s, p) / det
        guard u >= 0, u <= 1 else { return nil }
        let q = simd_cross(s, e1), v = simd_dot(direction, q) / det
        guard v >= 0, u + v <= 1 else { return nil }
        let t = simd_dot(e2, q) / det
        return t >= 0 ? t : nil
    }

    // MARK: Pieces

    /// Unity's built-in plane as three.js makes it (`Nt`): 10 units square
    /// on x and z, facing up, its picture upright from −z (one quad: it is flat).
    static let plane = OEMOverviewMesh(positions: [-5, 0, -5, 5, 0, -5, -5, 0, 5, 5, 0, 5], normals: [0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0],
                                       uv0: [0, 1, 1, 1, 0, 0, 1, 0], uv0Width: 2, uv1: nil, uv1Width: 0, indices: [0, 2, 1, 2, 3, 1], subMeshes: [])
    /// Unity's built-in quad (`Xn`): 1 unit square on x and y, facing +z.
    static let quad = OEMOverviewMesh(positions: [-0.5, 0.5, 0, 0.5, 0.5, 0, -0.5, -0.5, 0, 0.5, -0.5, 0], normals: [0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 1],
                                      uv0: [0, 1, 1, 1, 0, 0, 1, 0], uv0Width: 2, uv1: nil, uv1Width: 0, indices: [0, 2, 1, 2, 3, 1], subMeshes: [])

    /// three.js's normals for a mesh with none: each vertex's faces' normals summed.
    private static func smoothNormals(_ mesh: OEMOverviewMesh) -> [Float] {
        var sums = [SIMD3<Float>](repeating: .zero, count: mesh.vertexCount)
        var t = 0
        while t + 2 < mesh.indices.count {
            let i = (Int(mesh.indices[t]), Int(mesh.indices[t + 1]), Int(mesh.indices[t + 2]))
            func p(_ k: Int) -> SIMD3<Float> { SIMD3(mesh.positions[k * 3], mesh.positions[k * 3 + 1], mesh.positions[k * 3 + 2]) }
            let n = simd_cross(p(i.1) - p(i.0), p(i.2) - p(i.0))
            sums[i.0] += n; sums[i.1] += n; sums[i.2] += n
            t += 3
        }
        return sums.flatMap { n -> [Float] in
            let length = simd_length(n)
            return length > 0 ? [n.x / length, n.y / length, n.z / length] : [0, 1, 0]
        }
    }

    /// A unit vector as signed 8-bit x, y, z and `w`.
    static func packed(_ v: SIMD3<Float>, w: Float) -> UInt32 {
        func byte(_ x: Float) -> UInt32 { UInt32(UInt8(bitPattern: Int8(max(-127, min(127, (x * 127).rounded()))))) }
        return byte(v.x) | byte(v.y) << 8 | byte(v.z) << 16 | byte(w) << 24
    }

    /// Two floats as half floats (the texture coordinates).
    static func halves(_ v: SIMD2<Float>) -> UInt32 {
        func half(_ x: Float) -> UInt32 {
            let bits = x.bitPattern, sign = (bits >> 16) & 0x8000
            let exponent = Int((bits >> 23) & 0xFF) - 127 + 15, fraction = bits & 0x7F_FFFF
            if exponent <= 0 { return sign }
            if exponent >= 31 { return sign | 0x7C00 }
            return sign | UInt32(exponent) << 10 | (fraction + 0x1000) >> 13
        }
        return half(v.x) | half(v.y) << 16
    }
}
