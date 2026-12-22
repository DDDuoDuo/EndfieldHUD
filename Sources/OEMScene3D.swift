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
        func channel(_ byte: UInt32) -> Double { linear(channel: Double(byte & 0xFF) / 255) }
        return SIMD3(channel(hex >> 16), channel(hex >> 8), channel(hex))
    }

    /// One sRGB channel (0 to 1) as linear.
    static func linear(channel c: Double) -> Double { c <= encodedKnee ? c / slope : pow((c + offset) / (1 + offset), exponent) }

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
            let span = elevation.upperBound - elevation.lowerBound
            let t = span > 0 ? min(1, max(0, (y - elevation.lowerBound) / span)) : mid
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
/// CPU works with (the triangle grid, the fit hull, the floors' boxes and the
/// names' anchors), all in placed scene units. Draws are grouped by the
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

    /// A mechanism body and its material's roughness (OEM's rock, board and lotus).
    struct Body {
        let tiers: Set<Int>
        let span: Span
        let roughness: Float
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
    /// The level's checked file: its floors, names, portals and which of
    /// the area's points it holds (the icons and the names read them).
    let source: OEMLayerLevel
    let placement: OEMScenePlacement
    /// The floors' box in the scene.
    let minimum: SIMD3<Float>
    let maximum: SIMD3<Float>
    /// The box of everything drawn (skirts, landmarks, arcs and marks
    /// reach past the floors): a frame's depth range takes it in.
    let reach: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)
    /// Landmarks show only above this scene height (the floors' lowest).
    let clipHeight: Float
    /// Floor batches (with their skirts), then mechanism bodies.
    let opaque: Mesh
    let slabs: [Slab]
    let bodies: [Body]
    let landmarks: Landmarks?
    /// Built with its landmarks (also when its level has none), so a view
    /// that shows them needs no other build.
    let withLandmarks: Bool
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
    let grid: OEMSceneGrid
    let hull: OEMSceneHull
    /// Each floor id's box (its top surface), for its name and a tier's fit.
    let floorBoxes: [Int: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)]
    /// Each floor id's tier, the file's "number" (`floorTiers(of:)`)
    let floorTiers: [Int: Int]
    /// The level's labels and portals placed, in their JSON order (site
    /// names stand `siteNameLift` above their point).
    let labelAnchors: [SIMD3<Float>]
    let portalAnchors: [SIMD3<Float>]

    init(source: OEMLayerLevel, area: String, placement: OEMScenePlacement, minimum: SIMD3<Float>, maximum: SIMD3<Float>,
         reach: (minimum: SIMD3<Float>, maximum: SIMD3<Float>), clipHeight: Float,
         opaque: Mesh, slabs: [Slab], bodies: [Body], landmarks: Landmarks?, withLandmarks: Bool, wheels: Mesh?, wheelDraws: [WheelDraw],
         bridges: Mesh?, bridgeDraws: [BridgeDraw], linePoints: MTLBuffer?, lines: [LineGroup], marks: MTLBuffer?, markGroups: [MarkGroup],
         grid: OEMSceneGrid, hull: OEMSceneHull, floorBoxes: [Int: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)], floorTiers: [Int: Int],
         labelAnchors: [SIMD3<Float>], portalAnchors: [SIMD3<Float>]) {
        level = source.level; self.area = area; self.source = source; self.placement = placement
        self.minimum = minimum; self.maximum = maximum; self.reach = reach; self.clipHeight = clipHeight
        self.opaque = opaque; self.slabs = slabs; self.bodies = bodies; self.landmarks = landmarks; self.withLandmarks = withLandmarks
        self.wheels = wheels; self.wheelDraws = wheelDraws; self.bridges = bridges; self.bridgeDraws = bridgeDraws
        self.linePoints = linePoints; self.lines = lines; self.marks = marks; self.markGroups = markGroups
        self.grid = grid; self.hull = hull; self.floorBoxes = floorBoxes; self.floorTiers = floorTiers
        self.labelAnchors = labelAnchors; self.portalAnchors = portalAnchors
    }

    /// GPU memory its buffers hold.
    var allocatedBytes: Int {
        var total = opaque.allocatedBytes + (landmarks?.mesh.allocatedBytes ?? 0) + (wheels?.allocatedBytes ?? 0) + (bridges?.allocatedBytes ?? 0)
        total += (linePoints?.allocatedSize ?? 0) + (marks?.allocatedSize ?? 0)
        return total
    }

    /// Each floor id's tier in `level` (0 is M): the ground batch (id 0) is M
    static func floorTiers(of level: OEMLayerLevel) -> [Int: Int] {
        var tiers: [Int: Int] = [0: 0]
        for floor in level.floors { tiers[floor.id] = floor.tier }
        return tiers
    }

    /// A floor's tier: M for an id the level does not list, as its slab is drawn
    func tier(ofFloor floor: Int) -> Int { floorTiers[floor] ?? 0 }

    /// The floor under a game point by the floor rule (`OEMSceneGrid.floor`):
    /// the band runs `floorBandBelow` under to `floorBandAbove` over it, both
    /// ends placed, so a squeezed level is measured in its own heights.
    func floor(atGame point: SIMD3<Double>) -> (floor: Int, height: Float)? {
        let rules = OEMRules.Scene.self
        guard [point.x, point.y, point.z].allSatisfy({ $0.isFinite && abs($0) <= OEMRules.Layer.coordinateLimit }) else { return nil }
        let band = placement.height(point.y - rules.floorBandBelow)...placement.height(point.y + rules.floorBandAbove)
        return grid.floor(at: placement.scene(point), band: band, reach: rules.edgeSearch)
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
/// - The triangle grid, the fit hull, the floors' boxes and the anchors.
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
        let tiers = OEMScene3D.floorTiers(of: level)
        func tierSet(_ ids: [Int]) -> Set<Int> { Set(ids.map { tiers[$0] ?? 0 }) }

        var opaque = Geometry()
        let (slabs, tops) = buildSlabs(level, floors: floors, placement: placement, tiers: tiers, into: &opaque)
        let grid = OEMSceneGrid(positions: opaque.positions, indices: opaque.indices, slabs: slabs)
        try check()
        let bodies = buildBodies(level, placement: placement, tierSet: tierSet, into: &opaque)
        try check()

        var landmarks: OEMScene3D.Landmarks?
        var reach = Box(opaque.positions)
        if let mesh = area.landmarks, let model = level.landmark {
            var geometry = Geometry()
            let draws = buildLandmarks(model, mesh: mesh, placement: placement, into: &geometry)
            guard let made = geometry.modelMesh(device: device) else { throw OEMSceneBuildError.failed }
            landmarks = OEMScene3D.Landmarks(mesh: made, draws: draws)
            reach.take(geometry.positions)
        }
        try check()

        var wheelGeometry = Geometry(), bridgeGeometry = BridgeGeometry()
        let wheelDraws = buildWheels(level, placement: placement, tierSet: tierSet, into: &wheelGeometry)
        let bridgeDraws = buildBridges(level, placement: placement, tierSet: tierSet, into: &bridgeGeometry)
        var points: [HUDMetalShaders.LinePoint] = [], marks: [OEMScene3D.Mark] = []
        let links = buildLinks(level, placement: placement, tierSet: tierSet, points: &points, marks: &marks)
        let paths = buildPaths(level, placement: placement, tierSet: tierSet, points: &points)
        reach.take(wheelGeometry.positions)
        reach.take(bridgeGeometry.vertices.map { SIMD3($0.x, $0.y, $0.z) })
        reach.take(points.map { SIMD3($0.x, $0.y, $0.z) })
        reach.take(marks.map { SIMD3($0.x, $0.y, $0.z) })
        try check()

        let portals = level.portals.map { placement.scene($0.position) }
        var fit = tops.flatMap { opaque.positions[$0.vertices] }
        if !rules.terrainOnlyAreas.contains(area.place.area) { fit += (level.landmark?.fitPoints ?? []).map(placement.scene) }
        let hull = OEMSceneHull(fit + portals)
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
        reach.take([low, high])
        return OEMScene3D(source: level, area: area.place.area, placement: placement, minimum: low, maximum: high,
                          reach: (reach.minimum, reach.maximum), clipHeight: low.y,
                          opaque: opaqueMesh, slabs: slabs, bodies: bodies, landmarks: landmarks,
                          withLandmarks: area.landmarks != nil || level.landmark == nil, wheels: wheels, wheelDraws: wheelDraws,
                          bridges: bridges, bridgeDraws: bridgeDraws, linePoints: linePoints, lines: links.lines + paths, marks: markBuffer,
                          markGroups: links.marks, grid: grid, hull: hull, floorBoxes: boxes, floorTiers: tiers, labelAnchors: labels, portalAnchors: portals)
    }

    // MARK: Geometry

    /// The box of the points taken so far.
    struct Box {
        var minimum = SIMD3<Float>(repeating: .infinity)
        var maximum = SIMD3<Float>(repeating: -.infinity)

        init(_ points: [SIMD3<Float>]) { take(points) }

        mutating func take(_ points: [SIMD3<Float>]) {
            for point in points { minimum = simd_min(minimum, point); maximum = simd_max(maximum, point) }
        }
    }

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

    /// Vertices and indices on the GPU: u16 indices when every vertex fits
    /// (OEM's rule) on an Apple GPU (tile memory), which reads them from any
    /// 2-byte offset; u32 on Intel and AMD GPUs, whose index offsets must be
    /// multiples of 4 bytes, which a span (a floor's, a landmark style's) need not start on.
    static func mesh<Vertex>(_ vertices: [Vertex], indices: [UInt32], device: MTLDevice) -> OEMScene3D.Mesh? {
        let narrow = vertices.count <= Int(UInt16.max) && HUDMetalFrames.targetStorage(device) != .private
        let indexBuffer = narrow ? HUDMetalFrames.buffer(indices.map { UInt16($0) }, device: device) : HUDMetalFrames.buffer(indices, device: device)
        guard let vertexBuffer = HUDMetalFrames.buffer(vertices, device: device), let indexBuffer else { return nil }
        return OEMScene3D.Mesh(vertices: vertexBuffer, indices: indexBuffer, indexType: narrow ? .uint16 : .uint32, indexCount: indices.count)
    }

    // MARK: Floors

    /// Each batch's top (its triangles turned, as z is mirrored) and its skirts (`Cp`, `Vw`, `Nw`).
    static func buildSlabs(_ level: OEMLayerLevel, floors: OEMLayerMesh, placement: OEMScenePlacement, tiers: [Int: Int],
                           into geometry: inout Geometry) -> (slabs: [OEMScene3D.Slab], tops: [(floor: Int, vertices: Range<Int>)]) {
        let rules = OEMRules.Scene.self
        let ramp = OEMSceneColour.Ramp(elevation: level.elevation ?? Double(floors.minimum.y)...Double(floors.maximum.y))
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
            let mesh: OEMLayerLevel.InlineMesh, transform: simd_float3x3, scale: SIMD3<Float>, lift: Float, colour: UInt32, roughness: Float
            switch mechanism.shape {
            case .body(let body):
                guard let model = level.rockModels[body.model] else { continue }
                mesh = model
                transform = rotationYXZ(degrees: SIMD3<Float>(body.rotation))
                scale = SIMD3<Float>(body.scale)
                let top = Float(model.vertices.map(\.y).max() ?? 0)
                lift = (transform * SIMD3(0, top * scale.y, 0)).y * (stretch - 1)
                let rock = mechanism.kind == "rock"
                colour = rock ? rules.rockBody : rules.boardBody
                roughness = rock ? rules.rockRoughness : rules.boardRoughness
            case .mesh(let lotus):
                mesh = lotus
                transform = matrix_identity_float3x3
                scale = SIMD3(1, stretch, 1)
                lift = 0
                colour = rules.lotusBody
                roughness = rules.lotusRoughness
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
            bodies.append(OEMScene3D.Body(tiers: tierSet(mechanism.floors), span: OEMScene3D.Span(start: start, count: geometry.indices.count - start),
                                          roughness: roughness))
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
                // A group whose links drew no segment (one-point links) draws nothing (as `buildPaths`).
                if points.count > start {
                    lines.append(OEMScene3D.LineGroup(kind: kind, tiers: tiers, run: HUDMetalShaders.LineRun(
                        start: UInt32(start), count: UInt32(points.count - start), closed: 0, colour: colour,
                        width: stroke.width, dashOn: stroke.dash, dashOff: stroke.gap, pairs: 1)))
                }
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

// MARK: - Triangle grid

/// The floors' triangles as placed (tops and skirts), filed in
/// `OEMRules.Scene.gridCell` cells on scene x and z, so a ray or a point
/// looks at a few hundred triangles, not the level's tens of thousands. It
/// works in placed scene space, where an orthographic ray is straight (in a
/// squeezed level's game heights it bends): the orbit's pivot, the icons'
/// and picking's rays, portal anchors, the player's floor and the floor the
/// 2D map opens on after the 3D Map (`nearest` alone looks at every
/// triangle, at most twice per switch: for the picked floor's, then for
/// every floor). Read-only once made, so any thread may ask
struct OEMSceneGrid {
    struct Hit: Equatable {
        /// Along the ray, in units of its direction's length.
        let distance: Float
        let triangle: Int
        let floor: Int
    }

    let positions: [SIMD3<Float>]
    let triangles: [SIMD3<UInt32>]
    let floors: [Int32]
    /// A floor's top (true) or one of its skirts.
    let tops: [Bool]
    /// Cell (0, 0)'s corner on scene x and z, and the cells across x (`columns`) and z (`rows`).
    let origin: SIMD2<Float>
    let columns: Int
    let rows: Int
    /// Each cell's triangles: `entries[starts[cell]..<starts[cell + 1]]`, cells row by row.
    private let starts: [Int32]
    private let entries: [Int32]

    init(positions: [SIMD3<Float>], indices: [UInt32], slabs: [OEMScene3D.Slab]) {
        let cell = OEMRules.Scene.gridCell
        var triangles: [SIMD3<UInt32>] = [], floors: [Int32] = [], tops: [Bool] = []
        for slab in slabs {
            for t in stride(from: slab.span.start, to: slab.span.start + slab.span.count, by: 3) {
                triangles.append(SIMD3(indices[t], indices[t + 1], indices[t + 2]))
                floors.append(Int32(slab.floor))
                tops.append(t < slab.top.start + slab.top.count)
            }
        }
        var low = SIMD2<Float>(repeating: .infinity), high = SIMD2<Float>(repeating: -.infinity)
        for p in positions { low = simd_min(low, SIMD2(p.x, p.z)); high = simd_max(high, SIMD2(p.x, p.z)) }
        if triangles.isEmpty { low = .zero; high = .zero }
        let columns = max(1, Int(((high.x - low.x) / cell).rounded(.down)) + 1), rows = max(1, Int(((high.y - low.y) / cell).rounded(.down)) + 1)
        func cells(_ t: SIMD3<UInt32>) -> (x: ClosedRange<Int>, z: ClosedRange<Int>) {
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            let lo = (simd_min(simd_min(SIMD2(a.x, a.z), SIMD2(b.x, b.z)), SIMD2(c.x, c.z)) - low) / cell
            let hi = (simd_max(simd_max(SIMD2(a.x, a.z), SIMD2(b.x, b.z)), SIMD2(c.x, c.z)) - low) / cell
            return (min(columns - 1, Int(lo.x))...min(columns - 1, Int(hi.x)), min(rows - 1, Int(lo.y))...min(rows - 1, Int(hi.y)))
        }
        var counts = [Int32](repeating: 0, count: columns * rows + 1)
        for t in triangles {
            let (xs, zs) = cells(t)
            for z in zs { for x in xs { counts[z * columns + x + 1] += 1 } }
        }
        for k in 1..<counts.count { counts[k] += counts[k - 1] }
        var fill = counts, entries = [Int32](repeating: 0, count: Int(counts[counts.count - 1]))
        for (k, t) in triangles.enumerated() {
            let (xs, zs) = cells(t)
            for z in zs { for x in xs { entries[Int(fill[z * columns + x])] = Int32(k); fill[z * columns + x] += 1 } }
        }
        self.positions = positions; self.triangles = triangles; self.floors = floors; self.tops = tops
        origin = low; self.columns = columns; self.rows = rows; starts = counts; self.entries = entries
    }

    /// Scene coordinates a query may use: finite and inside the layer's coordinate limit (so a cell index never overflows).
    private static let limit = Float(OEMRules.Layer.coordinateLimit) * Float(OEMRules.Scene.heightStretch)
    private static func isUsable(_ p: SIMD3<Float>) -> Bool { p.x.isFinite && p.y.isFinite && p.z.isFinite && simd_reduce_max(simd_abs(p)) <= limit }

    /// The column of scene x, the row of scene z (outside the grid too).
    private func column(_ x: Float) -> Int { Int(((x - origin.x) / OEMRules.Scene.gridCell).rounded(.down)) }
    private func row(_ z: Float) -> Int { Int(((z - origin.y) / OEMRules.Scene.gridCell).rounded(.down)) }

    private func cell(_ x: Float, _ z: Float) -> (x: Int, z: Int)? {
        guard Self.isUsable(SIMD3(x, 0, z)) else { return nil }
        let cx = column(x), cz = row(z)
        return (0..<columns).contains(cx) && (0..<rows).contains(cz) ? (cx, cz) : nil
    }

    private func triangles(inColumn x: Int, row z: Int) -> ArraySlice<Int32> {
        let k = z * columns + x
        return entries[Int(starts[k])..<Int(starts[k + 1])]
    }

    /// The first triangle a ray meets (either face): from `origin` along
    /// `direction`, at most `limit` direction lengths. `floors` keeps only
    /// those floors' triangles (nil: every floor). The cells are walked along
    /// the ray's x–z track, nearest first.
    func hit(from start: SIMD3<Float>, along direction: SIMD3<Float>, within limit: Float = .greatestFiniteMagnitude,
             floors kept: Set<Int>? = nil) -> Hit? {
        guard Self.isUsable(start), Self.isUsable(direction), direction != .zero, !limit.isNaN else { return nil }
        let size = OEMRules.Scene.gridCell
        let low = origin, high = origin + SIMD2(Float(columns), Float(rows)) * size
        var enter: Float = 0, leave = limit
        for (o, d, a, b) in [(start.x, direction.x, low.x, high.x), (start.z, direction.z, low.y, high.y)] {
            if d == 0 {
                if o < a || o > b { return nil }
            } else {
                let t0 = (a - o) / d, t1 = (b - o) / d
                enter = max(enter, min(t0, t1)); leave = min(leave, max(t0, t1))
            }
        }
        guard enter <= leave else { return nil }
        let first = start + direction * enter
        var cx = min(columns - 1, max(0, column(first.x))), cz = min(rows - 1, max(0, row(first.z)))
        let stepX = direction.x > 0 ? 1 : -1, stepZ = direction.z > 0 ? 1 : -1
        func boundary(_ c: Int, _ step: Int, _ o: Float, _ d: Float, _ base: Float) -> Float {
            d == 0 ? .infinity : (base + Float(c + (step > 0 ? 1 : 0)) * size - o) / d
        }
        var nextX = boundary(cx, stepX, start.x, direction.x, low.x), nextZ = boundary(cz, stepZ, start.z, direction.z, low.y)
        let acrossX = direction.x == 0 ? Float.infinity : size / abs(direction.x), acrossZ = direction.z == 0 ? Float.infinity : size / abs(direction.z)
        var best: Hit?
        while true {
            for index in triangles(inColumn: cx, row: cz) {
                let k = Int(index)
                if let kept, !kept.contains(Int(floors[k])) { continue }
                guard let t = intersect(k, start, direction), t >= 0, t <= limit, t < (best?.distance ?? .infinity) else { continue }
                best = Hit(distance: t, triangle: k, floor: Int(floors[k]))
            }
            let exit = min(nextX, nextZ, leave)
            if let best, best.distance <= exit { return best }
            if exit >= leave { return best }
            if nextX < nextZ { cx += stepX; nextX += acrossX } else { cz += stepZ; nextZ += acrossZ }
            guard (0..<columns).contains(cx), (0..<rows).contains(cz) else { return best }
        }
    }

    /// The first point of a ray under a floor's top (its x–z inside the top,
    /// the top at or over it), looked for in `OEMRules.Scene.groundStep`
    /// steps along it, and the floor it passes under there (of the tops at
    /// or over it, the lowest): where a ray that meets no triangle passes
    /// under a floor through a gap the floors leave open (a cliff's face, a
    /// building's footprint). In direction lengths, as `hit`
    func under(from start: SIMD3<Float>, along direction: SIMD3<Float>, within limit: Float) -> (distance: Float, floor: Int)? {
        guard Self.isUsable(start), Self.isUsable(direction), direction != .zero, limit.isFinite, limit >= 0 else { return nil }
        for along in stride(from: Float(0), through: limit, by: OEMRules.Scene.groundStep / simd_length(direction)) {
            let p = start + direction * along
            if let over = surfaces(x: p.x, z: p.z).filter({ $0.height >= p.y }).min(by: { $0.height < $1.height }) { return (along, over.floor) }
        }
        return nil
    }

    /// The triangle point (a top or a skirt; `floors` keeps only those
    /// floors' triangles, nil every floor) drawn nearest a line seen end on
    /// in an orthographic view: the line through `start` along the view,
    /// whose screen axes are `right` and `up` (unit vectors across it). Of
    /// the points within `radius` of the line across the view, the nearest
    /// to it, the one in front on a tie, and its floor; nil where none lies
    /// that near. Every triangle is looked at once, each corner placed on the
    /// view once
    func nearest(to start: SIMD3<Float>, along direction: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>, within radius: Float,
                 floors kept: Set<Int>? = nil) -> (point: SIMD3<Float>, floor: Int)? {
        guard Self.isUsable(start), Self.isUsable(direction), direction != .zero, radius.isFinite, radius >= 0 else { return nil }
        let drawn = positions.map { SIMD2(simd_dot($0 - start, right), simd_dot($0 - start, up)) }
        var best: (gap: Float, depth: Float, point: SIMD3<Float>, floor: Int)?
        for (k, t) in triangles.enumerated() {
            if let kept, !kept.contains(Int(floors[k])) { continue }
            let ia = Int(t.x), ib = Int(t.y), ic = Int(t.z), a = drawn[ia], b = drawn[ib], c = drawn[ic]
            // The triangle's box on the view already lies farther than the nearest point found
            let low = simd_min(simd_min(a, b), c), high = simd_max(simd_max(a, b), c)
            let boxGap = simd_length(simd_max(simd_max(low, -high), .zero))
            guard boxGap <= min(radius, best?.gap ?? .infinity) else { continue }
            var found: (gap: Float, point: SIMD3<Float>)?
            // The line passes through the triangle as drawn: its point there
            if let along = intersect(k, start, direction) { found = (0, start + direction * along) }
            // Else the nearest point of its edges as drawn, on the edge in the scene (an orthographic view keeps the share along it)
            func edge(_ i: Int, _ j: Int) {
                let p = drawn[i], share = Self.share(of: .zero, from: p, to: drawn[j])
                let gap = simd_length(p + (drawn[j] - p) * share)
                if gap < found?.gap ?? .infinity { found = (gap, positions[i] + (positions[j] - positions[i]) * share) }
            }
            if found == nil {
                edge(ia, ib); edge(ib, ic); edge(ic, ia)
            }
            guard let found, found.gap <= radius else { continue }
            let depth = simd_dot(found.point - start, direction)
            if best.map({ (found.gap, depth) < ($0.gap, $0.depth) }) ?? true {
                best = (found.gap, depth, found.point, Int(floors[k]))
            }
        }
        return best.map { ($0.point, $0.floor) }
    }

    /// Möller–Trumbore, both faces: the distance along `direction`, or nil.
    private func intersect(_ k: Int, _ start: SIMD3<Float>, _ direction: SIMD3<Float>) -> Float? {
        let t = triangles[k]
        let a = positions[Int(t.x)], e1 = positions[Int(t.y)] - a, e2 = positions[Int(t.z)] - a
        let p = simd_cross(direction, e2), det = simd_dot(e1, p)
        guard det != 0 else { return nil }
        let s = start - a, u = simd_dot(s, p) / det
        guard u >= 0, u <= 1 else { return nil }
        let q = simd_cross(s, e1), v = simd_dot(direction, q) / det
        guard v >= 0, u + v <= 1 else { return nil }
        return simd_dot(e2, q) / det
    }

    /// Of the segment from `a` to `b`, the share along it (0 at `a`, 1 at `b`) of its point nearest `point`
    private static func share(of point: SIMD2<Float>, from a: SIMD2<Float>, to b: SIMD2<Float>) -> Float {
        let run = b - a, length = simd_length_squared(run)
        return length > 0 ? min(1, max(0, simd_dot(point - a, run) / length)) : 0
    }

    /// The floors' tops over the scene point (`x`, `z`): each one's height there and floor.
    func surfaces(x: Float, z: Float) -> [(height: Float, floor: Int)] {
        guard let (cx, cz) = cell(x, z) else { return [] }
        var found: [(height: Float, floor: Int)] = []
        for index in triangles(inColumn: cx, row: cz) where tops[Int(index)] {
            let t = triangles[Int(index)]
            let a = positions[Int(t.x)], b = positions[Int(t.y)], c = positions[Int(t.z)]
            let d = (b.z - c.z) * (a.x - c.x) + (c.x - b.x) * (a.z - c.z)
            guard d != 0 else { continue }
            let l1 = ((b.z - c.z) * (x - c.x) + (c.x - b.x) * (z - c.z)) / d
            let l2 = ((c.z - a.z) * (x - c.x) + (a.x - c.x) * (z - c.z)) / d
            let l3 = 1 - l1 - l2, edge = -OEMRules.Scene.surfaceTolerance
            guard l1 >= edge, l2 >= edge, l3 >= edge else { continue }
            found.append((l1 * a.y + l2 * b.y + l3 * c.y, Int(floors[Int(index)])))
        }
        return found
    }

    /// The floor rule for a scene point (the plan's rule C): the floor top
    /// nearest in height over it within `band` (scene heights); else the
    /// top's edge nearest on x–z within `reach` whose height there lies in
    /// the band (the closer in height on a tie).
    func floor(at point: SIMD3<Float>, band: ClosedRange<Float>, reach: Float) -> (floor: Int, height: Float)? {
        guard Self.isUsable(point), reach.isFinite, abs(reach) <= Self.limit else { return nil }
        if let over = surfaces(x: point.x, z: point.z).filter({ band.contains($0.height) }).min(by: { abs($0.height - point.y) < abs($1.height - point.y) }) {
            return (over.floor, over.height)
        }
        let x0 = max(0, column(point.x - reach)), x1 = min(columns - 1, column(point.x + reach))
        let z0 = max(0, row(point.z - reach)), z1 = min(rows - 1, row(point.z + reach))
        guard x0 <= x1, z0 <= z1 else { return nil }
        let xs = x0...x1, zs = z0...z1
        var best: (distance: Float, gap: Float, floor: Int, height: Float)?
        var seen = Set<Int32>()
        for z in zs {
            for x in xs {
                for index in triangles(inColumn: x, row: z) where tops[Int(index)] && seen.insert(index).inserted {
                    let t = triangles[Int(index)]
                    let corners = [positions[Int(t.x)], positions[Int(t.y)], positions[Int(t.z)]]
                    for (a, b) in [(corners[0], corners[1]), (corners[1], corners[2]), (corners[2], corners[0])] {
                        let d = SIMD2(b.x - a.x, b.z - a.z), along = Self.share(of: SIMD2(point.x, point.z), from: SIMD2(a.x, a.z), to: SIMD2(b.x, b.z))
                        let distance = simd_length_squared(SIMD2(point.x - a.x - d.x * along, point.z - a.z - d.y * along))
                        guard distance <= reach * reach else { continue }
                        let height = a.y + (b.y - a.y) * along, gap = abs(point.y - height)
                        guard band.contains(height) else { continue }
                        if best.map({ (distance, gap) < ($0.distance, $0.gap) }) ?? true {
                            best = (distance, gap, Int(floors[Int(index)]), height)
                        }
                    }
                }
            }
        }
        return best.map { ($0.floor, $0.height) }
    }
}

// MARK: - Fit hull

/// The points that matter for fitting a level into the disc from any side:
/// of the floors' vertices, the landmarks' fit points (not in OEM's
/// terrain-only areas) and the portals (OEM's `S0` and `VA`), only the
/// farthest along each of a sphere of directions, `hullDirections` round and
/// as many steps from pole to pole. A fit for any yaw and tilt then projects
/// a hundred points, not the level's every vertex.
struct OEMSceneHull {
    let points: [SIMD3<Float>]

    init(_ all: [SIMD3<Float>]) {
        let round = OEMRules.Scene.hullDirections, step = 2 * Float.pi / Float(round)
        var directions: [SIMD3<Float>] = [SIMD3(0, 1, 0), SIMD3(0, -1, 0)]
        for ring in 1..<(round / 2) {
            let elevation = Float(ring) * step - .pi / 2
            for k in 0..<round {
                let azimuth = Float(k) * step
                directions.append(SIMD3(cos(elevation) * cos(azimuth), sin(elevation), cos(elevation) * sin(azimuth)))
            }
        }
        var best = [Float](repeating: -.infinity, count: directions.count), chosen = [Int](repeating: -1, count: directions.count)
        for (k, p) in all.enumerated() {
            for (d, direction) in directions.enumerated() {
                let reach = simd_dot(p, direction)
                if reach > best[d] { best[d] = reach; chosen[d] = k }
            }
        }
        points = Set(chosen.filter { $0 >= 0 }).sorted().map { all[$0] }
    }

    /// The points' box seen along a view whose screen axes are `right` and
    /// `up` (scene units along each); nil with no point.
    func bounds(right: SIMD3<Float>, up: SIMD3<Float>) -> (low: SIMD2<Float>, high: SIMD2<Float>)? {
        guard !points.isEmpty else { return nil }
        var low = SIMD2<Float>(repeating: .infinity), high = SIMD2<Float>(repeating: -.infinity)
        for p in points {
            let q = SIMD2(simd_dot(p, right), simd_dot(p, up))
            low = simd_min(low, q); high = simd_max(high, q)
        }
        return (low, high)
    }
}

// MARK: - Memory

/// Built scenes kept for a quick way back (main thread): the shown level's
/// and the one before (`cachedAreas`), together within `budget` (the 3D
/// Map's `gpuBudget` less what its frames take); and the
/// one build under way on `OEMScene3D.buildQueue`. A newer build, `cancel`
/// or `removeAll` drops an unfinished one: it stops at its next stage and
/// installs nothing. The page drops them all when it leaves.
final class OEMSceneCache {
    typealias Executor = HUDMetalFrames.Executor

    private let work: Executor
    private let deliver: Executor
    /// Most recently used first.
    private(set) var scenes: [OEMScene3D] = []
    private var building: WorldMapPaintScheduler<OEMScene3D>.Cancellation?
    /// The GPU memory the kept scenes may take together (the surface sets it from its frames').
    var budget = OEMRules.Scene.gpuBudget

    init(work: @escaping Executor = { OEMScene3D.buildQueue.async(execute: $0) },
         deliver: @escaping Executor = { DispatchQueue.main.async(execute: $0) }) {
        self.work = work
        self.deliver = deliver
    }

    var isBuilding: Bool { building != nil }
    var allocatedBytes: Int { scenes.reduce(0) { $0 + $1.allocatedBytes } }

    /// The level's scene if kept (with landmarks when `landmarks`), now the most recent.
    func scene(level: String, landmarks: Bool) -> OEMScene3D? {
        guard let index = scenes.firstIndex(where: { $0.level == level && (!landmarks || $0.withLandmarks) }) else { return nil }
        let scene = scenes.remove(at: index)
        scenes.insert(scene, at: 0)
        return scene
    }

    /// Builds `area`'s scene and keeps it; `landed` gets it (or why there is
    /// none) on the main thread, unless the build is dropped first.
    func build(_ area: OEMLayerArea, device: MTLDevice, landed: @escaping (Result<OEMScene3D, OEMSceneBuildError>) -> Void) {
        cancel()
        let token = WorldMapPaintScheduler<OEMScene3D>.Cancellation()
        building = token
        let deliver = self.deliver
        work {
            let result = Result { try OEMSceneBuilder.build(area, device: device, cancelled: { token.isCancelled }) }
                .mapError { $0 as? OEMSceneBuildError ?? .failed }
            deliver { [weak self] in
                guard let self, !token.isCancelled, self.building === token else { return }
                self.building = nil
                if case .success(let scene) = result { self.keep(scene) }
                landed(result)
            }
        }
    }

    func cancel() {
        building?.cancel()
        building = nil
    }

    func removeAll() {
        cancel()
        scenes = []
    }

    /// Drops every scene but `kept` (the map let go of its frames, and keeps
    /// the shown area for a quick return); a build under way goes on (a leave cancels it first).
    func removeAll(except kept: OEMScene3D?) {
        scenes = scenes.filter { $0 === kept }
    }

    /// The newest first; older ones go past `cachedAreas` or `budget` (the newest always stays).
    private func keep(_ scene: OEMScene3D) {
        scenes.removeAll { $0.level == scene.level }
        scenes.insert(scene, at: 0)
        while scenes.count > 1, scenes.count > OEMRules.Scene.cachedAreas || allocatedBytes > budget { scenes.removeLast() }
    }
}
