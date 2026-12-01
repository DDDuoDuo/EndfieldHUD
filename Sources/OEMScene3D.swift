import Foundation
import Metal
import simd

// MARK: - Placement

/// OEM's Region-mode placement (its site's `Rf`, `Ep` and `Gg`): game metres
/// to the 3D Map's scene units. The origin is the centre of the box of every
/// floor vertex; heights are stretched by `OEMRules.Scene.heightStretch` and
/// z is mirrored, so a triangle (a, b, c) is wound (a, c, b) in the scene. A
/// level with a height squeeze (Marker Stone's inside level) squeezes its
/// heights first. Floors, landmarks, links, mechanisms, names, portals, points
/// and the player all go through this one function.
struct OEMScenePlacement: Equatable {
    /// The floor box's centre, its height squeezed.
    let centre: SIMD3<Double>
    let squeeze: OEMRules.Scene.Squeeze?

    init(level: String, minimum: SIMD3<Float>, maximum: SIMD3<Float>) {
        let squeeze = OEMRules.Scene.squeezes[level]
        let low = SIMD3<Double>(minimum), high = SIMD3<Double>(maximum)
        let bottom = squeeze?.squeezed(low.y) ?? low.y, top = squeeze?.squeezed(high.y) ?? high.y
        self.squeeze = squeeze
        centre = SIMD3((low.x + high.x) / 2, (bottom + top) / 2, (low.z + high.z) / 2)
    }

    /// A game height in scene units.
    func height(_ y: Double) -> Float {
        Float(((squeeze?.squeezed(y) ?? y) - centre.y) * OEMRules.Scene.heightStretch)
    }

    func scene(_ game: SIMD3<Double>) -> SIMD3<Float> {
        SIMD3(Float(game.x - centre.x), height(game.y), Float(centre.z - game.z))
    }

    /// A scene point back in game metres (the 2D map's centre after a switch).
    func game(_ scene: SIMD3<Float>) -> SIMD3<Double> {
        let y = Double(scene.y) / OEMRules.Scene.heightStretch + centre.y
        return SIMD3(Double(scene.x) + centre.x, squeeze?.unsqueezed(y) ?? y, centre.z - Double(scene.z))
    }
}

// MARK: - Colours

/// OEM's height colours (its site's `hd`) and the packing the shaders read.
/// three.js mixes colours in linear RGB (its colour management is on), so
/// the ramp's three sRGB colours are made linear, mixed, and stored sRGB
/// encoded again, eight bits a channel, red in the low byte.
enum OEMSceneColour {
    /// The sRGB transfer function (IEC 61966-2-1).
    private static let encodedKnee = 0.04045, linearKnee = 0.0031308, slope = 12.92, offset = 0.055, exponent = 2.4

    static func linear(_ hex: UInt32) -> SIMD3<Double> {
        func channel(_ byte: UInt32) -> Double {
            let c = Double(byte & 0xFF) / 255
            return c <= encodedKnee ? c / slope : pow((c + offset) / (1 + offset), exponent)
        }
        return SIMD3(channel(hex >> 16), channel(hex >> 8), channel(hex))
    }

    /// A linear colour as sRGB bytes, opaque.
    static func packed(_ colour: SIMD3<Double>) -> UInt32 {
        func byte(_ value: Double) -> UInt32 {
            let c = min(1, max(0, value))
            let encoded = c <= linearKnee ? c * slope : (1 + offset) * pow(c, 1 / exponent) - offset
            return UInt32((encoded * 255).rounded())
        }
        return byte(colour.x) | byte(colour.y) << 8 | byte(colour.z) << 16 | 0xFF << 24
    }

    /// An sRGB hex colour (0xRRGGBB) as the shaders read it, opaque.
    static func packed(hex: UInt32) -> UInt32 {
        (hex >> 16 & 0xFF) | (hex >> 8 & 0xFF) << 8 | (hex & 0xFF) << 16 | 0xFF << 24
    }

    /// OEM's ramp over a level's `elevation`: purple, blue at `rampMidAt`,
    /// gold, each half a smoothstep, in linear RGB.
    struct Ramp {
        let elevation: ClosedRange<Double>
        private let low = OEMSceneColour.linear(OEMRules.Scene.rampLow)
        private let middle = OEMSceneColour.linear(OEMRules.Scene.rampMid)
        private let high = OEMSceneColour.linear(OEMRules.Scene.rampHigh)

        init(elevation: ClosedRange<Double>) { self.elevation = elevation }

        func colour(at y: Double) -> SIMD3<Double> {
            let mid = OEMRules.Scene.rampMidAt
            let t = min(1, max(0, (y - elevation.lowerBound) / (elevation.upperBound - elevation.lowerBound)))
            let lower = t <= mid
            let s = lower ? t / mid : (t - mid) / (1 - mid)
            let (a, b) = lower ? (low, middle) : (middle, high)
            return a + (b - a) * (s * s * (3 - 2 * s))
        }
    }

    /// A unit normal as four signed bytes (x in the low byte), as `unpack_snorm4x8_to_float` reads it.
    static func packed(normal: SIMD3<Float>) -> UInt32 {
        let length = simd_length(normal)
        let unit = length > 0 && length.isFinite ? normal / length : SIMD3<Float>(0, 1, 0)
        func byte(_ value: Float) -> UInt32 { UInt32(UInt8(bitPattern: Int8((min(1, max(-1, value)) * Float(Int8.max)).rounded()))) }
        return byte(unit.x) | byte(unit.y) << 8 | byte(unit.z) << 16
    }
}

// MARK: - Scene

/// One level's 3D Map scene, built once on `buildQueue` from its checked
/// files (`OEMLayerArea`) by `OEMSceneBuilder` and never changed: the GPU's
/// buffers (shared storage on unified memory, managed elsewhere) and what the
/// CPU works with (the floors' boxes and the names' anchors), all in placed
/// scene units. Draws are grouped by the
/// floor tiers they belong to (0 is M), so a picked tier shows its own and
/// fades or hides the rest.
final class OEMScene3D {
    static let buildQueue = DispatchQueue(label: "EndfieldHUD.OEMScene3D.build", qos: .utility)

    /// Floors and mechanism bodies: position, normal (`OEMSceneColour.packed(normal:)`), sRGB colour.
    struct SlabVertex { var x, y, z: Float; var normal: UInt32; var colour: UInt32 }
    /// Landmarks and wheels: position and normal.
    struct ModelVertex { var x, y, z: Float; var normal: UInt32 }
    /// Bridges (OEM's deck): position, the deck's uv (scene units), the
    /// deck's length and the face (`BridgeFace`).
    struct BridgeVertex { var x, y, z: Float; var u, v: Float; var length: Float; var face: Float }
    /// A link's end mark: where, its sRGB colour, its side in box px and its shape.
    struct Mark { var x, y, z: Float; var colour: UInt32; var size: Float; var shape: UInt32 }

    /// OEM's bridge faces (`deckSide`): a centre-line deck's top, a solid side
    /// (a centre-line deck's sides and ends, a closed deck's bottom and
    /// walls), an open surface (both faces) and a closed deck's top.
    enum BridgeFace: Float { case deck = 0, side = 1, surface = 2, top = 3 }

    /// Vertices and indices on the GPU; u16 indices when every vertex fits.
    struct Mesh {
        let vertices: MTLBuffer
        let indices: MTLBuffer
        let indexType: MTLIndexType
        let indexCount: Int
        var allocatedBytes: Int { vertices.allocatedSize + indices.allocatedSize }
    }

    /// Indices (or points, or marks) `start..<start + count`.
    struct Span: Equatable {
        let start: Int
        let count: Int
    }

    /// One floor batch: its top (`top`) then its skirts, within `span`.
    struct Slab {
        let floor: Int
        let tier: Int
        let span: Span
        let top: Span
    }

    struct Body {
        let tiers: Set<Int>
        let span: Span
    }

    /// A landmark range in its own colour (sRGB) and opacity (OEM's `styles`).
    struct LandmarkDraw: Equatable {
        let span: Span
        let colour: UInt32
        let opacity: Float
    }

    struct Landmarks {
        let mesh: Mesh
        let draws: [LandmarkDraw]
    }

    struct BridgeDraw {
        let rainbow: Bool
        /// Open surfaces and closed decks are drawn with both faces (their
        /// fragments drop what OEM drops); centre-line decks only their front.
        let surface: Bool
        let tiers: Set<Int>
        let span: Span
    }

    /// One kind's lines for a set of tiers, as loose segments (`pairs`); nil kind is the mechanisms' paths.
    struct LineGroup {
        let kind: OEMLayerLevel.LinkKind?
        let tiers: Set<Int>
        let run: HUDMetalShaders.LineRun
    }

    struct MarkGroup {
        let kind: OEMLayerLevel.LinkKind
        let tiers: Set<Int>
        let span: Span
    }

    struct WheelDraw {
        let tiers: Set<Int>
        let span: Span
    }

    let level: String
    let area: String
    let placement: OEMScenePlacement
    /// The floors' box in the scene.
    let minimum: SIMD3<Float>
    let maximum: SIMD3<Float>
    /// Landmarks show only above this scene height (the floors' lowest).
    let clipHeight: Float
    /// Floor batches (with their skirts), then mechanism bodies.
    let opaque: Mesh
    let slabs: [Slab]
    let bodies: [Body]
    let landmarks: Landmarks?
    /// Mechanism wheels, drawn as landmarks (and shown with them).
    let wheels: Mesh?
    let wheelDraws: [WheelDraw]
    let bridges: Mesh?
    let bridgeDraws: [BridgeDraw]
    /// Link and mechanism-path segments: `along` in scene units, widths and dashes in box px.
    let linePoints: MTLBuffer?
    let lines: [LineGroup]
    let marks: MTLBuffer?
    let markGroups: [MarkGroup]
    /// Each floor id's box (its top surface), for its name and a tier's fit.
    let floorBoxes: [Int: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)]
    /// The level's labels and portals placed, in their JSON order (site
    /// names stand `siteNameLift` above their point).
    let labelAnchors: [SIMD3<Float>]
    let portalAnchors: [SIMD3<Float>]

    init(level: String, area: String, placement: OEMScenePlacement, minimum: SIMD3<Float>, maximum: SIMD3<Float>, clipHeight: Float,
         opaque: Mesh, slabs: [Slab], bodies: [Body], landmarks: Landmarks?, wheels: Mesh?, wheelDraws: [WheelDraw],
         bridges: Mesh?, bridgeDraws: [BridgeDraw], linePoints: MTLBuffer?, lines: [LineGroup], marks: MTLBuffer?, markGroups: [MarkGroup],
         floorBoxes: [Int: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)],
         labelAnchors: [SIMD3<Float>], portalAnchors: [SIMD3<Float>]) {
        self.level = level; self.area = area; self.placement = placement
        self.minimum = minimum; self.maximum = maximum; self.clipHeight = clipHeight
        self.opaque = opaque; self.slabs = slabs; self.bodies = bodies; self.landmarks = landmarks
        self.wheels = wheels; self.wheelDraws = wheelDraws; self.bridges = bridges; self.bridgeDraws = bridgeDraws
        self.linePoints = linePoints; self.lines = lines; self.marks = marks; self.markGroups = markGroups
        self.floorBoxes = floorBoxes
        self.labelAnchors = labelAnchors; self.portalAnchors = portalAnchors
    }

    /// GPU memory its buffers hold.
    var allocatedBytes: Int {
        var total = opaque.allocatedBytes + (landmarks?.mesh.allocatedBytes ?? 0) + (wheels?.allocatedBytes ?? 0) + (bridges?.allocatedBytes ?? 0)
        total += (linePoints?.allocatedSize ?? 0) + (marks?.allocatedSize ?? 0)
        return total
    }
}

/// Why a level has no scene.
enum OEMSceneBuildError: Error, Equatable {
    case cancelled
    /// Its buffers would pass `OEMRules.Scene.gpuBudget`.
    case tooLarge
    /// A buffer could not be made.
    case failed
}

// MARK: - Builder

/// Builds a level's `OEMScene3D` from its checked files (worker only): OEM's
/// Region mode (`Cp`, `Lf`, `s0`, `Tw`, `aT`), placed once.
/// - Floors: each batch's vertices in OEM's height colours (the ground
///   darker), its triangles, and a skirt down every open edge
///   (`OEMLayerMesh.openEdges`); area-weighted normals over the placed
///   triangles, skirts with their own copies of the vertices.
/// - Mechanism bodies (boards, rocks, lotuses) at their path's start, still;
///   wheels, drawn as landmarks.
/// - Landmarks: the base model and its rotors at rest; OEM's styles.
/// - Links: ropes, lifts and water lifts solid, launches, jump machines and
///   ziplines dashed, with their arcs, rings and end marks; mechanism paths
///   dashed; bridges as OEM's decks.
/// - The floors' boxes and the anchors.
/// `cancelled` is asked between stages; a cancelled build makes nothing.
enum OEMSceneBuilder {
    static func build(_ area: OEMLayerArea, device: MTLDevice, cancelled: () -> Bool = { false }) throws -> OEMScene3D {
        let level = area.level, floors = area.floors, rules = OEMRules.Scene.self
        func check() throws { if cancelled() { throw OEMSceneBuildError.cancelled } }
        // The largest buffers' size is known before any is made.
        let skirts = floors.openEdgeCount
        let slabBytes = (floors.vertexCount + 4 * skirts) * MemoryLayout<OEMScene3D.SlabVertex>.stride + (floors.indexCount + 6 * skirts) * 4
        let modelBytes = area.landmarks.map { $0.vertexCount * MemoryLayout<OEMScene3D.ModelVertex>.stride + $0.indexCount * 4 } ?? 0
        guard slabBytes + modelBytes <= rules.gpuBudget else { throw OEMSceneBuildError.tooLarge }
        let placement = OEMScenePlacement(level: level.level, minimum: floors.minimum, maximum: floors.maximum)
        var tiers: [Int: Int] = [0: 0]
        for floor in level.floors { tiers[floor.id] = floor.tier }
        func tierSet(_ ids: [Int]) -> Set<Int> { Set(ids.map { tiers[$0] ?? 0 }) }

        var opaque = Geometry()
        let (slabs, tops) = buildSlabs(level, floors: floors, placement: placement, tiers: tiers, into: &opaque)
        try check()
        let bodies = buildBodies(level, placement: placement, tierSet: tierSet, into: &opaque)
        try check()

        var landmarks: OEMScene3D.Landmarks?
        if let mesh = area.landmarks, let model = level.landmark {
            var geometry = Geometry()
            let draws = buildLandmarks(model, mesh: mesh, placement: placement, into: &geometry)
            guard let made = geometry.modelMesh(device: device) else { throw OEMSceneBuildError.failed }
            landmarks = OEMScene3D.Landmarks(mesh: made, draws: draws)
        }
        try check()

        var wheelGeometry = Geometry(), bridgeGeometry = BridgeGeometry()
        let wheelDraws = buildWheels(level, placement: placement, tierSet: tierSet, into: &wheelGeometry)
        let bridgeDraws = buildBridges(level, placement: placement, tierSet: tierSet, into: &bridgeGeometry)
        var points: [HUDMetalShaders.LinePoint] = [], marks: [OEMScene3D.Mark] = []
        let links = buildLinks(level, placement: placement, tierSet: tierSet, points: &points, marks: &marks)
        let paths = buildPaths(level, placement: placement, tierSet: tierSet, points: &points)
        try check()

        let portals = level.portals.map { placement.scene($0.position) }
        var boxes: [Int: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)] = [:]
        for top in tops where top.floor != 0 && !top.vertices.isEmpty {
            let box = opaque.positions[top.vertices].reduce((minimum: opaque.positions[top.vertices.lowerBound],
                                                             maximum: opaque.positions[top.vertices.lowerBound])) {
                (minimum: simd_min($0.minimum, $1), maximum: simd_max($0.maximum, $1))
            }
            boxes[top.floor] = boxes[top.floor].map { (simd_min($0.minimum, box.minimum), simd_max($0.maximum, box.maximum)) } ?? box
        }
        let labels = level.labels.map { placement.scene($0.position + SIMD3(0, rules.siteNameLift, 0)) }
        try check()

        guard let opaqueMesh = opaque.slabMesh(device: device) else { throw OEMSceneBuildError.failed }
        let wheels = wheelGeometry.indices.isEmpty ? nil : wheelGeometry.modelMesh(device: device)
        let bridges = bridgeGeometry.indices.isEmpty ? nil : bridgeGeometry.mesh(device: device)
        let linePoints = HUDMetalFrames.buffer(points, device: device), markBuffer = HUDMetalFrames.buffer(marks, device: device)
        guard wheelGeometry.indices.isEmpty || wheels != nil, bridgeGeometry.indices.isEmpty || bridges != nil,
              points.isEmpty || linePoints != nil, marks.isEmpty || markBuffer != nil else { throw OEMSceneBuildError.failed }
        let a = placement.scene(SIMD3<Double>(floors.minimum)), b = placement.scene(SIMD3<Double>(floors.maximum))
        let low = simd_min(a, b), high = simd_max(a, b)
        return OEMScene3D(level: level.level, area: area.place.area, placement: placement, minimum: low, maximum: high, clipHeight: low.y,
                          opaque: opaqueMesh, slabs: slabs, bodies: bodies, landmarks: landmarks, wheels: wheels, wheelDraws: wheelDraws,
                          bridges: bridges, bridgeDraws: bridgeDraws, linePoints: linePoints, lines: links.lines + paths, marks: markBuffer,
                          markGroups: links.marks, floorBoxes: boxes, labelAnchors: labels, portalAnchors: portals)
    }

    // MARK: Geometry

    /// Placed positions, their normals (area-weighted when not given),
    /// linear colours and triangle indices, before packing.
    struct Geometry {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var colours: [SIMD3<Float>] = []
        var indices: [UInt32] = []

        func slabMesh(device: MTLDevice) -> OEMScene3D.Mesh? {
            let vertices = positions.indices.map { k in
                OEMScene3D.SlabVertex(x: positions[k].x, y: positions[k].y, z: positions[k].z, normal: OEMSceneColour.packed(normal: normals[k]),
                                      colour: OEMSceneColour.packed(SIMD3<Double>(colours[k])))
            }
            return OEMSceneBuilder.mesh(vertices, indices: indices, device: device)
        }

        func modelMesh(device: MTLDevice) -> OEMScene3D.Mesh? {
            let vertices = positions.indices.map { k in
                OEMScene3D.ModelVertex(x: positions[k].x, y: positions[k].y, z: positions[k].z, normal: OEMSceneColour.packed(normal: normals[k]))
            }
            return OEMSceneBuilder.mesh(vertices, indices: indices, device: device)
        }
    }

    struct BridgeGeometry {
        var vertices: [OEMScene3D.BridgeVertex] = []
        var indices: [UInt32] = []

        func mesh(device: MTLDevice) -> OEMScene3D.Mesh? { OEMSceneBuilder.mesh(vertices, indices: indices, device: device) }
    }

    /// Vertices and indices on the GPU, u16 indices when every vertex fits (OEM's rule).
    static func mesh<Vertex>(_ vertices: [Vertex], indices: [UInt32], device: MTLDevice) -> OEMScene3D.Mesh? {
        let narrow = vertices.count <= Int(UInt16.max)
        let indexBuffer = narrow ? HUDMetalFrames.buffer(indices.map { UInt16($0) }, device: device) : HUDMetalFrames.buffer(indices, device: device)
        guard let vertexBuffer = HUDMetalFrames.buffer(vertices, device: device), let indexBuffer else { return nil }
        return OEMScene3D.Mesh(vertices: vertexBuffer, indices: indexBuffer, indexType: narrow ? .uint16 : .uint32, indexCount: indices.count)
    }

    // MARK: Floors

    /// Each batch's top (its triangles turned, as z is mirrored) and its skirts (`Cp`, `Vw`, `Nw`).
    static func buildSlabs(_ level: OEMLayerLevel, floors: OEMLayerMesh, placement: OEMScenePlacement, tiers: [Int: Int],
                           into geometry: inout Geometry) -> (slabs: [OEMScene3D.Slab], tops: [(floor: Int, vertices: Range<Int>)]) {
        let rules = OEMRules.Scene.self
        let ramp = OEMSceneColour.Ramp(elevation: level.elevation)
        let drop = SIMD3<Float>(0, rules.skirtDepth, 0)
        geometry.positions.reserveCapacity(floors.vertexCount + 4 * floors.openEdgeCount)
        geometry.colours.reserveCapacity(floors.vertexCount + 4 * floors.openEdgeCount)
        geometry.indices.reserveCapacity(floors.indexCount + 6 * floors.openEdgeCount)
        var slabs: [OEMScene3D.Slab] = [], tops: [(floor: Int, vertices: Range<Int>)] = []
        for (part, batch) in level.batches.enumerated() {
            let base = UInt32(geometry.positions.count), start = geometry.indices.count
            let shade = batch.id == 0 ? rules.groundShade : 1
            floors.withPositions(of: part) { raw in
                for v in 0..<batch.part.vertices {
                    let game = SIMD3<Double>(Double(raw[3 * v]), Double(raw[3 * v + 1]), Double(raw[3 * v + 2]))
                    geometry.positions.append(placement.scene(game))
                    geometry.colours.append(SIMD3<Float>(ramp.colour(at: game.y) * shade))
                }
            }
            tops.append((batch.id, Int(base)..<geometry.positions.count))
            let corners = floors.indices(of: part)
            for t in stride(from: 0, to: corners.count, by: 3) {
                geometry.indices.append(base + corners[t]); geometry.indices.append(base + corners[t + 2]); geometry.indices.append(base + corners[t + 1])
            }
            let topEnd = geometry.indices.count
            let edges = floors.openEdges[part]
            for e in stride(from: 0, to: edges.count, by: 2) {
                let a = Int(base + edges[e]), b = Int(base + edges[e + 1]), p = UInt32(geometry.positions.count)
                let top = geometry.positions[a], next = geometry.positions[b]
                geometry.positions += [top, next, top - drop, next - drop]
                let ca = geometry.colours[a], cb = geometry.colours[b]
                geometry.colours += [ca * rules.skirtTop, cb * rules.skirtTop, ca * rules.skirtBottom, cb * rules.skirtBottom]
                geometry.indices += [p, p + 1, p + 2, p + 1, p + 3, p + 2]
            }
            slabs.append(OEMScene3D.Slab(floor: batch.id, tier: tiers[batch.id] ?? 0, span: OEMScene3D.Span(start: start, count: geometry.indices.count - start),
                                         top: OEMScene3D.Span(start: start, count: topEnd - start)))
        }
        geometry.normals = areaNormals(geometry.positions, geometry.indices)
        return (slabs, tops)
    }

    // MARK: Mechanisms

    /// Boards and rocks (their model, turned YXZ, scaled, raised as OEM
    /// raises them) and lotuses (stretched as floors) at their path's start (`rT`).
    static func buildBodies(_ level: OEMLayerLevel, placement: OEMScenePlacement, tierSet: ([Int]) -> Set<Int>,
                            into geometry: inout Geometry) -> [OEMScene3D.Body] {
        let rules = OEMRules.Scene.self, stretch = Float(rules.heightStretch)
        var bodies: [OEMScene3D.Body] = []
        for mechanism in level.mechanisms {
            guard let first = mechanism.path.first else { continue }
            let origin = placement.scene(first)
            let mesh: OEMLayerLevel.InlineMesh, transform: simd_float3x3, scale: SIMD3<Float>, lift: Float, colour: UInt32
            switch mechanism.shape {
            case .body(let body):
                guard let model = level.rockModels[body.model] else { continue }
                mesh = model
                transform = rotationYXZ(degrees: SIMD3<Float>(body.rotation))
                scale = SIMD3<Float>(body.scale)
                let top = Float(model.vertices.map(\.y).max() ?? 0)
                lift = (transform * SIMD3(0, top * scale.y, 0)).y * (stretch - 1)
                colour = mechanism.kind == "rock" ? rules.rockBody : rules.boardBody
            case .mesh(let lotus):
                mesh = lotus
                transform = matrix_identity_float3x3
                scale = SIMD3(1, stretch, 1)
                lift = 0
                colour = rules.lotusBody
            case .wheel:
                continue
            }
            let base = UInt32(geometry.positions.count), start = geometry.indices.count
            let mirror = SIMD3<Float>(1, 1, -1)
            for vertex in mesh.vertices {
                geometry.positions.append(origin + mirror * (transform * (scale * SIMD3<Float>(vertex)) + SIMD3(0, lift, 0)))
            }
            for t in stride(from: 0, to: mesh.indices.count, by: 3) {
                geometry.indices += [base + UInt32(mesh.indices[t]), base + UInt32(mesh.indices[t + 2]), base + UInt32(mesh.indices[t + 1])]
            }
            // Normals as three.js turns them (the inverse transpose): the model's own, else area-weighted on the model.
            let local = mesh.normals.isEmpty ? areaNormals(mesh.vertices.map { SIMD3<Float>($0) }, mesh.indices) : mesh.normals.map { SIMD3<Float>($0) }
            geometry.normals += local.map { mirror * (transform * ($0 / scale)) }
            geometry.colours += [SIMD3<Float>](repeating: SIMD3<Float>(OEMSceneColour.linear(colour)), count: mesh.vertices.count)
            bodies.append(OEMScene3D.Body(tiers: tierSet(mechanism.floors), span: OEMScene3D.Span(start: start, count: geometry.indices.count - start)))
        }
        return bodies
    }

    /// OEM's wheels (`sT`, `oT`): two rims, an axle, spokes and paddles, turned to the axis, at rest.
    static func buildWheels(_ level: OEMLayerLevel, placement: OEMScenePlacement, tierSet: ([Int]) -> Set<Int>,
                            into geometry: inout Geometry) -> [OEMScene3D.WheelDraw] {
        var draws: [OEMScene3D.WheelDraw] = []
        for mechanism in level.mechanisms {
            guard case .wheel(let centre, let axis, let radius, let halfWidth) = mechanism.shape else { continue }
            let model = wheelModel(radius: Float(radius), halfWidth: Float(halfWidth))
            let turn = simd_quatf(from: SIMD3(0, 0, 1), to: simd_normalize(SIMD3<Float>(axis)))
            let origin = placement.scene(centre), mirror = SIMD3<Float>(1, 1, -1)
            let base = UInt32(geometry.positions.count), start = geometry.indices.count
            geometry.positions += model.positions.map { origin + mirror * turn.act($0) }
            geometry.normals += model.normals.map { mirror * turn.act($0) }
            for t in stride(from: 0, to: model.indices.count, by: 3) {
                geometry.indices += [base + model.indices[t], base + model.indices[t + 2], base + model.indices[t + 1]]
            }
            draws.append(OEMScene3D.WheelDraw(tiers: tierSet(mechanism.floors), span: OEMScene3D.Span(start: start, count: geometry.indices.count - start)))
        }
        return draws
    }

    /// A wheel in its own frame (axis z): OEM's `sT` with three.js's torus and box shapes.
    static func wheelModel(radius: Float, halfWidth: Float) -> (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32]) {
        let rules = OEMRules.Scene.Wheel.self
        let tube = max(rules.tubeMinimum, radius * rules.tubeShare)
        var positions: [SIMD3<Float>] = [], normals: [SIMD3<Float>] = [], indices: [UInt32] = []
        func torus(z: Float) {
            let base = UInt32(positions.count), sides = rules.tubeSides, segments = rules.rimSegments
            for j in 0...sides {
                for i in 0...segments {
                    let u = Float(i) / Float(segments) * 2 * .pi, v = Float(j) / Float(sides) * 2 * .pi
                    let ring = SIMD3<Float>(radius * cos(u), radius * sin(u), 0)
                    let point = SIMD3<Float>((radius + tube * cos(v)) * cos(u), (radius + tube * cos(v)) * sin(u), tube * sin(v))
                    positions.append(point + SIMD3(0, 0, z)); normals.append(simd_normalize(point - ring))
                }
            }
            for j in 1...sides {
                for i in 1...segments {
                    let row = UInt32(segments + 1)
                    let a = base + row * UInt32(j) + UInt32(i - 1), b = base + row * UInt32(j - 1) + UInt32(i - 1)
                    let c = base + row * UInt32(j - 1) + UInt32(i), d = base + row * UInt32(j) + UInt32(i)
                    indices += [a, b, d, b, c, d]
                }
            }
        }
        /// A box of `size` at `offset`, turned `angle` about z (three.js's BoxGeometry, translated, then rotated).
        func box(_ size: SIMD3<Float>, offset: SIMD3<Float>, angle: Float) {
            let turn = simd_quatf(angle: angle, axis: SIMD3(0, 0, 1)), half = size / 2
            for axis in 0..<3 {
                for sign: Float in [1, -1] {
                    var normal = SIMD3<Float>(repeating: 0); normal[axis] = sign
                    let u = (axis + 1) % 3, v = (axis + 2) % 3
                    let base = UInt32(positions.count)
                    for (a, b): (Float, Float) in [(-1, -1), (1, -1), (-1, 1), (1, 1)] {
                        var corner = normal * half
                        corner[u] = a * half[u] * sign; corner[v] = b * half[v]
                        positions.append(turn.act(corner + offset)); normals.append(turn.act(normal))
                    }
                    indices += [base, base + 1, base + 2, base + 2, base + 1, base + 3]
                }
            }
        }
        torus(z: -halfWidth); torus(z: halfWidth)
        box(SIMD3(tube * 2, tube * 2, halfWidth * 2 + tube * 2), offset: .zero, angle: 0)
        for k in 0..<rules.spokes {
            let angle = 2 * Float.pi * Float(k) / Float(rules.spokes)
            box(SIMD3(radius, tube, tube), offset: SIMD3(radius / 2, 0, 0), angle: angle)
            box(SIMD3(tube, radius * rules.paddleShare, halfWidth * 2), offset: SIMD3(radius, 0, 0), angle: angle)
        }
        return (positions, normals, indices)
    }

    // MARK: Landmarks

    /// The base model (y stretched) and each rotor at its pivot, at rest
    /// (y stretched only for a vertical axis), with their normals worked
    /// out on the model as three.js does and turned as it turns them (`jw`).
    /// The draws cover every index once: OEM's styles in their own colour and
    /// opacity, the rest white at `landmarkAlpha`.
    static func buildLandmarks(_ landmark: OEMLayerLevel.Landmark, mesh: OEMLayerMesh, placement: OEMScenePlacement,
                               into geometry: inout Geometry) -> [OEMScene3D.LandmarkDraw] {
        let rules = OEMRules.Scene.self, stretch = Float(rules.heightStretch), mirror = SIMD3<Float>(1, 1, -1)
        for part in mesh.spans.indices {
            let rotor = part == 0 ? nil : landmark.rotors[part - 1]
            let vertical = rotor.map { $0.axis.x == 0 && $0.axis.z == 0 } ?? true
            let scale = SIMD3<Float>(1, vertical ? stretch : 1, 1)
            let local: [SIMD3<Float>] = mesh.withPositions(of: part) { raw in
                (0..<mesh.spans[part].part.vertices).map { SIMD3(raw[3 * $0], raw[3 * $0 + 1], raw[3 * $0 + 2]) }
            }
            let corners = mesh.indices(of: part)
            let normals = areaNormals(local, corners)
            let base = UInt32(geometry.positions.count)
            if let rotor {
                let pivot = placement.scene(rotor.pivot)
                geometry.positions += local.map { pivot + mirror * scale * $0 }
            } else {
                geometry.positions += local.map { placement.scene(SIMD3<Double>($0)) }
            }
            geometry.normals += normals.map { mirror * ($0 / scale) }
            for t in stride(from: 0, to: corners.count, by: 3) {
                geometry.indices += [base + corners[t], base + corners[t + 2], base + corners[t + 1]]
            }
        }
        let white = OEMSceneColour.packed(hex: rules.landmarkTint)
        var draws: [OEMScene3D.LandmarkDraw] = [], at = 0
        func plain(until end: Int) {
            if end > at { draws.append(OEMScene3D.LandmarkDraw(span: OEMScene3D.Span(start: at, count: end - at), colour: white, opacity: rules.landmarkAlpha)) }
        }
        for style in landmark.styles {
            plain(until: style.start)
            draws.append(OEMScene3D.LandmarkDraw(span: OEMScene3D.Span(start: style.start, count: style.count),
                                                 colour: OEMSceneColour.packed(hex: style.color ?? rules.landmarkTint),
                                                 opacity: style.opacity.map(Float.init) ?? rules.landmarkAlpha))
            at = style.start + style.count
        }
        plain(until: geometry.indices.count)
        return draws
    }

    // MARK: Links

    /// Ropes, lifts, water lifts, launches, jump machines and ziplines (`s0`),
    /// one group a kind and set of tiers, in OEM's legend order: their
    /// segments (launch and two-point jump arcs through `apex`, a one-point
    /// jump machine's ring, ziplines raised; an arc that repeats another's
    /// ends and apex drawn once) and their end marks (a zipline's repeated
    /// ends once). Bridges are `buildBridges`'s.
    static func buildLinks(_ level: OEMLayerLevel, placement: OEMScenePlacement, tierSet: ([Int]) -> Set<Int>,
                           points: inout [HUDMetalShaders.LinePoint], marks: inout [OEMScene3D.Mark])
        -> (lines: [OEMScene3D.LineGroup], marks: [OEMScene3D.MarkGroup]) {
        let rules = OEMRules.Scene.self
        var lines: [OEMScene3D.LineGroup] = [], markGroups: [OEMScene3D.MarkGroup] = []
        for kind in OEMLayerLevel.LinkKind.allCases {
            guard let style = rules.links[kind.rawValue] else { continue }
            let colour = OEMSceneColour.packed(hex: style.colour), stroke = style.dashed ? rules.dashedLine : rules.solidLine
            for (tiers, links) in grouped(level.links.filter { $0.kind == kind }, tiers: { tierSet($0.floors) }) {
                let start = points.count, markStart = marks.count
                var arcs: [(start: SIMD3<Double>, end: SIMD3<Double>, apex: Double)] = [], ends = Set<SIMD3<Double>>(), along: Float = 0
                for link in links {
                    let raw = kind == .zipline ? link.positions.map { $0 + SIMD3(0, rules.ziplineLift, 0) } : link.positions
                    for point in raw where kind != .zipline || ends.insert(point).inserted {
                        let p = placement.scene(point)
                        marks.append(OEMScene3D.Mark(x: p.x, y: p.y, z: p.z, colour: colour, size: style.end.size, shape: style.end.rawValue))
                    }
                    let arc = (kind == .launch || kind == .jumpMachine) && raw.count == 2
                    if arc, let apex = link.apex {
                        func near(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Bool { simd_distance(a, b) <= rules.linkMatch }
                        let repeated = arcs.contains { abs($0.apex - apex) <= rules.linkMatch
                            && (near(raw[0], $0.start) && near(raw[1], $0.end) || near(raw[0], $0.end) && near(raw[1], $0.start)) }
                        if repeated { continue }
                        arcs.append((raw[0], raw[1], apex))
                    }
                    let line: [SIMD3<Float>]
                    if kind == .jumpMachine && raw.count == 1 {
                        let centre = placement.scene(raw[0]), steps = Float(rules.jumpRingPoints - 1)
                        line = (0..<rules.jumpRingPoints).map { k in
                            let angle = Float(k) * 2 * .pi / steps
                            return centre + SIMD3(rules.jumpRingRadius * cos(angle), rules.jumpRingLift, rules.jumpRingRadius * sin(angle))
                        }
                    } else if arc {
                        line = arcPoints(raw[0], raw[1], apex: link.apex).map(placement.scene)
                    } else {
                        line = raw.map(placement.scene)
                    }
                    segments(line, along: &along, into: &points)
                }
                lines.append(OEMScene3D.LineGroup(kind: kind, tiers: tiers, run: HUDMetalShaders.LineRun(
                    start: UInt32(start), count: UInt32(points.count - start), closed: 0, colour: colour,
                    width: stroke.width, dashOn: stroke.dash, dashOff: stroke.gap, pairs: 1)))
                markGroups.append(OEMScene3D.MarkGroup(kind: kind, tiers: tiers, span: OEMScene3D.Span(start: markStart, count: marks.count - markStart)))
            }
        }
        return (lines, markGroups)
    }

    /// A launch's or jump machine's flight (OEM's `n0`), in game metres: a
    /// parabola from `a` to `b` whose top is at `apex` (or `arcLift` over the
    /// higher end), sampled `arcSamples` times.
    static func arcPoints(_ a: SIMD3<Double>, _ b: SIMD3<Double>, apex: Double?) -> [SIMD3<Double>] {
        let rules = OEMRules.Scene.self
        let top = apex ?? max(a.y, b.y) + rules.arcLift
        let k = pow(max(0, top - a.y).squareRoot() + max(0, top - b.y).squareRoot(), 2)
        return (0..<rules.arcSamples).map { s in
            let l = Double(s) / Double(rules.arcSamples - 1)
            return SIMD3(a.x + (b.x - a.x) * l, a.y + (b.y - a.y) * l + k * l * (1 - l), a.z + (b.z - a.z) * l)
        }
    }

    /// A polyline as loose segments, `along` running on through the group (three.js's `computeLineDistances`).
    static func segments(_ line: [SIMD3<Float>], along: inout Float, into points: inout [HUDMetalShaders.LinePoint]) {
        for (a, b) in zip(line, line.dropFirst()) {
            let length = simd_distance(a, b)
            points.append(HUDMetalShaders.LinePoint(x: a.x, y: a.y, z: a.z, along: along))
            points.append(HUDMetalShaders.LinePoint(x: b.x, y: b.y, z: b.z, along: along + length))
            along += length
        }
    }

    /// `items` grouped by their tiers, groups in the order first met, items in their own order.
    static func grouped<Item>(_ items: [Item], tiers: (Item) -> Set<Int>) -> [(tiers: Set<Int>, items: [Item])] {
        var groups: [(tiers: Set<Int>, items: [Item])] = []
        for item in items {
            let key = tiers(item)
            if let index = groups.firstIndex(where: { $0.tiers == key }) { groups[index].items.append(item) } else { groups.append((key, [item])) }
        }
        return groups
    }

    /// Mechanisms' paths (`aT`), dashed, one group a set of tiers: a moving
    /// body's path, a wheel's circle (`o0`: turned to its axis, z mirrored, not stretched).
    static func buildPaths(_ level: OEMLayerLevel, placement: OEMScenePlacement, tierSet: ([Int]) -> Set<Int>,
                           points: inout [HUDMetalShaders.LinePoint]) -> [OEMScene3D.LineGroup] {
        let rules = OEMRules.Scene.self, colour = OEMSceneColour.packed(hex: rules.mechanismPath), stroke = rules.mechanismLine
        return grouped(level.mechanisms, tiers: { tierSet($0.floors) }).map { tiers, mechanisms in
            let start = points.count
            var along: Float = 0
            for mechanism in mechanisms {
                if case .wheel(let centre, let axis, let radius, _) = mechanism.shape {
                    let turn = simd_quatf(from: SIMD3(0, 0, 1), to: simd_normalize(SIMD3<Float>(axis)))
                    let origin = placement.scene(centre), steps = Float(rules.Wheel.pathPoints - 1)
                    let circle = (0..<rules.Wheel.pathPoints).map { k -> SIMD3<Float> in
                        let angle = Float(k) * 2 * .pi / steps
                        return origin + SIMD3(1, 1, -1) * turn.act(SIMD3(Float(radius) * cos(angle), Float(radius) * sin(angle), 0))
                    }
                    segments(circle, along: &along, into: &points)
                } else {
                    segments(mechanism.path.map(placement.scene), along: &along, into: &points)
                }
            }
            return OEMScene3D.LineGroup(kind: nil, tiers: tiers, run: HUDMetalShaders.LineRun(
                start: UInt32(start), count: UInt32(points.count - start), closed: 0, colour: colour,
                width: stroke.width, dashOn: stroke.dash, dashOff: stroke.gap, pairs: 1))
        }.filter { $0.run.count > 0 }
    }

    // MARK: Bridges

    /// Bridges and rainbow bridges (`Tw`), one draw a kind, shape and set of
    /// tiers: a centre line becomes OEM's deck (`yp`: `bridgeWidth` wide,
    /// mitred, with sides `bridgeSide` deep and closed ends); a surface keeps
    /// its triangles (`Og`), and a closed deck gains a bottom `deckDrop`
    /// lower and walls along its open edges, its top turned up.
    static func buildBridges(_ level: OEMLayerLevel, placement: OEMScenePlacement, tierSet: ([Int]) -> Set<Int>,
                             into geometry: inout BridgeGeometry) -> [OEMScene3D.BridgeDraw] {
        var draws: [OEMScene3D.BridgeDraw] = []
        for kind in [OEMLayerLevel.LinkKind.bridge, .rainbowBridge] {
            for surface in [false, true] {
                for (tiers, links) in grouped(level.links.filter { $0.kind == kind && ($0.surface != nil) == surface }, tiers: { tierSet($0.floors) }) {
                    let start = geometry.indices.count
                    for link in links {
                        if let shape = link.surface {
                            surfaceBridge(link.positions, shape, placement: placement, into: &geometry)
                        } else {
                            deckBridge(link.positions.map(placement.scene), into: &geometry)
                        }
                    }
                    guard geometry.indices.count > start else { continue }
                    draws.append(OEMScene3D.BridgeDraw(rainbow: kind == .rainbowBridge, surface: surface, tiers: tiers,
                                                       span: OEMScene3D.Span(start: start, count: geometry.indices.count - start)))
                }
            }
        }
        return draws
    }

    /// OEM's deck along a placed centre line (`yp`).
    static func deckBridge(_ line: [SIMD3<Float>], into geometry: inout BridgeGeometry) {
        let rules = OEMRules.Scene.self, width = rules.bridgeWidth
        var kept: [SIMD3<Float>] = [], along: [Float] = [0], sides: [SIMD3<Float>] = []
        for point in line {
            if let last = kept.last {
                let dx = point.x - last.x, dz = point.z - last.z, run = (dx * dx + dz * dz).squareRoot()
                if run < rules.bridgeMinimumStep { continue }
                sides.append(SIMD3(-dz / run, 0, dx / run))
                along.append(along[along.count - 1] + simd_distance(point, last))
            }
            kept.append(point)
        }
        guard kept.count >= 2 else { return }
        let first = UInt32(geometry.vertices.count), length = along[kept.count - 1]
        func quad(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) { geometry.indices += [a, b, c, c, b, d] }
        func vertex(_ p: SIMD3<Float>, _ u: Float, _ v: Float, _ length: Float, _ face: OEMScene3D.BridgeFace) {
            geometry.vertices.append(OEMScene3D.BridgeVertex(x: p.x, y: p.y, z: p.z, u: u, v: v, length: length, face: face.rawValue))
        }
        for (k, point) in kept.enumerated() {
            let before = sides[max(0, k - 1)], after = sides[min(k, sides.count - 1)]
            var mitre = before + after
            if simd_length_squared(mitre) < rules.bridgeMinimumMitre { mitre = after }
            mitre = simd_normalize(mitre)
            mitre *= width / 2 / max(rules.bridgeMitreLimit, simd_dot(mitre, after))
            vertex(point - mitre, along[k], 0, length, .deck)
            vertex(point + mitre, along[k], width, length, .deck)
            if k > 0 {
                let b = first + UInt32(k * 2)
                quad(b - 2, b - 1, b, b + 1)
            }
        }
        let sideStart = UInt32(geometry.vertices.count)
        for k in Int(first)..<Int(sideStart) {
            let top = geometry.vertices[k], p = SIMD3(top.x, top.y, top.z)
            vertex(p, 0, 0, 0, .side)
            vertex(p - SIMD3(0, rules.bridgeSide, 0), 0, 0, 0, .side)
        }
        for k in 1..<kept.count {
            let g = sideStart + UInt32((k - 1) * 4), v = g + 4
            quad(g, v, g + 1, v + 1); quad(v + 2, g + 2, v + 3, g + 3); quad(g + 3, g + 1, v + 3, v + 1)
        }
        quad(sideStart + 2, sideStart, sideStart + 3, sideStart + 1)
        let end = sideStart + UInt32((kept.count - 1) * 4)
        quad(end, end + 2, end + 1, end + 3)
    }

    /// A bridge's own triangles (`Og`, `Sp`), in game metres: open (both
    /// faces) or a closed deck (its top wound up, a bottom `deckDrop` lower,
    /// walls along the top's open edges); each triangle placed, its uv taken
    /// on the plane its normal is closest to, and wound back after the mirror.
    static func surfaceBridge(_ positions: [SIMD3<Double>], _ shape: OEMLayerLevel.Surface, placement: OEMScenePlacement,
                              into geometry: inout BridgeGeometry) {
        let drop = SIMD3(0, OEMRules.Scene.deckDrop, 0)
        var triangles: [(corners: [SIMD3<Double>], face: OEMScene3D.BridgeFace)] = []
        var open: [Int: (Int, Int)?] = [:], order: [Int] = []
        for t in stride(from: 0, to: shape.indices.count, by: 3) {
            let a = shape.indices[t]
            var b = shape.indices[t + 1], c = shape.indices[t + 2]
            guard shape.deck else { triangles.append(([positions[a], positions[b], positions[c]], .surface)); continue }
            let pa = positions[a], pb = positions[b], pc = positions[c]
            let up = (pb.z - pa.z) * (pc.x - pa.x) - (pb.x - pa.x) * (pc.z - pa.z)
            guard up != 0 else { continue }
            if up < 0 { swap(&b, &c) }
            triangles.append(([positions[a], positions[b], positions[c]], .top))
            triangles.append(([positions[a] - drop, positions[c] - drop, positions[b] - drop], .side))
            for (g, v) in [(a, b), (b, c), (c, a)] {
                let key = min(g, v) * positions.count + max(g, v)
                if let seen = open[key] { if seen != nil { open[key] = .some(nil) } } else { open[key] = (g, v); order.append(key) }
            }
        }
        for key in order {
            guard let kept = open[key], let edge = kept else { continue }
            let (a, b) = edge
            triangles.append(([positions[a], positions[a] - drop, positions[b]], .side))
            triangles.append(([positions[b], positions[a] - drop, positions[b] - drop], .side))
        }
        for (corners, face) in triangles {
            var placed = corners.map(placement.scene)
            let normal = simd_abs(simd_cross(placed[1] - placed[0], placed[2] - placed[0]))
            let flat = normal.y >= normal.x && normal.y >= normal.z, side = !flat && normal.x >= normal.z
            if face != .surface { placed.swapAt(1, 2) }
            let base = UInt32(geometry.vertices.count)
            for p in placed {
                geometry.vertices.append(OEMScene3D.BridgeVertex(x: p.x, y: p.y, z: p.z, u: side ? p.z : p.x, v: flat ? p.z : p.y, length: 0,
                                                                 face: face.rawValue))
            }
            geometry.indices += [base, base + 1, base + 2]
        }
    }

    // MARK: Helpers

    /// Area-weighted vertex normals, not normalised (three.js's `computeVertexNormals`, OEM's `Ww`).
    static func areaNormals<Index: BinaryInteger>(_ positions: [SIMD3<Float>], _ indices: [Index]) -> [SIMD3<Float>] {
        var normals = [SIMD3<Float>](repeating: .zero, count: positions.count)
        for t in stride(from: 0, to: indices.count, by: 3) {
            let a = Int(indices[t]), b = Int(indices[t + 1]), c = Int(indices[t + 2])
            let n = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            normals[a] += n; normals[b] += n; normals[c] += n
        }
        return normals
    }

    /// three.js's Euler rotation in order YXZ (angles in degrees, x y z).
    static func rotationYXZ(degrees: SIMD3<Float>) -> simd_float3x3 {
        let r = degrees * .pi / 180
        let x = simd_float3x3(simd_quatf(angle: r.x, axis: SIMD3(1, 0, 0)))
        let y = simd_float3x3(simd_quatf(angle: r.y, axis: SIMD3(0, 1, 0)))
        let z = simd_float3x3(simd_quatf(angle: r.z, axis: SIMD3(0, 0, 1)))
        return y * x * z
    }
}
