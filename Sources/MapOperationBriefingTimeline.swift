import CoreGraphics
import Foundation
import simd

/// A briefing camera as the demo describes one (`bcam`): it looks at
/// `target` from `distance` away, turned by `yaw` and raised by `pitch`
/// (world x east, y south, z up).
struct MapOperationBriefingCamera {
    var target: SIMD3<Double>
    var distance: Double
    var yaw: Double
    var pitch: Double

    var view: MapOperationBriefingView {
        let cp = cos(pitch), sp = sin(pitch)
        let eye = target + SIMD3(distance * cp * sin(yaw), distance * cp * cos(yaw), distance * sp)
        let forward = simd_normalize(target - eye)
        var right = SIMD2(-forward.y, forward.x)
        right = simd_length(right) > 0 ? simd_normalize(right) : SIMD2(1, 0)
        let side = SIMD3(right.x, right.y, 0)
        return MapOperationBriefingView(eye: SIMD3<Float>(eye), forward: SIMD3<Float>(forward), right: SIMD3<Float>(side),
                                        up: SIMD3<Float>(simd_cross(forward, side)))
    }

    /// The blend toward `other` at `amount` (the demo's `camLerp`): each value
    /// straight, the yaw the short way round.
    func blended(to other: MapOperationBriefingCamera, _ amount: Double) -> MapOperationBriefingCamera {
        let turn = (other.yaw - yaw + .pi).truncatingRemainder(dividingBy: 2 * .pi)
        let shortest = (turn < 0 ? turn + 2 * .pi : turn) - .pi
        return MapOperationBriefingCamera(target: target + (other.target - target) * amount, distance: distance + (other.distance - distance) * amount,
                                          yaw: yaw + shortest * amount, pitch: pitch + (other.pitch - pitch) * amount)
    }

    /// A world point on the demo's 850 px canvas (the demo's `P`); nil
    /// nearer than its clip.
    func project(_ point: SIMD3<Double>) -> CGPoint? { projection.project(point) }

    /// Its view worked out once, for projecting many points.
    var projection: MapOperationBriefingProjection { MapOperationBriefingProjection(view) }
}

/// A camera's projection onto the demo's 850 px canvas with its view worked out once.
struct MapOperationBriefingProjection {
    let eye: SIMD3<Double>, forward: SIMD3<Double>, right: SIMD3<Double>, up: SIMD3<Double>

    init(_ view: MapOperationBriefingView) {
        eye = SIMD3<Double>(view.eye); forward = SIMD3<Double>(view.forward); right = SIMD3<Double>(view.right); up = SIMD3<Double>(view.up)
    }

    /// Nil nearer than the demo's clip.
    func project(_ point: SIMD3<Double>) -> CGPoint? {
        let metric = MapOperationMetric.Briefing.self
        let d = point - eye, depth = simd_dot(d, forward)
        guard depth >= Double(metric.minimumNear) else { return nil }
        let scale = Double(metric.focal) / depth
        return CGPoint(x: Double(metric.centre.x) + simd_dot(d, right) * scale, y: Double(metric.centre.y) - simd_dot(d, up) * scale)
    }
}

/// The briefing's timeline (B.2; the demo's `drawBriefing2`): the camera
/// at any moment, the tile's and each site's reveal, and the end. A pure
/// function of the time since the first frame, so any moment can be drawn.
struct MapOperationBriefingTimeline {
    typealias D = MapOperationDuration.Briefing
    typealias M = MapOperationMetric.Briefing

    let wide: MapOperationBriefingCamera
    let shots: [MapOperationBriefingCamera]

    init(wide: MapOperationBriefingCamera, shots: [MapOperationBriefingCamera]) {
        self.wide = wide
        self.shots = shots
    }
    /// The layout's shots from the script's wide camera (pulled back for the title, part C).
    init(_ layout: MapOperationBriefingLayout, script: MapOperationBriefingScript) {
        self.init(wide: script.wide, shots: layout.shots.map(\.camera))
    }

    /// The overview starts here; the briefing finishes after its hold.
    var overview: TimeInterval { D.opening + Double(shots.count) * D.shot }
    var end: TimeInterval { overview + D.overviewHold }

    private static func eased(_ value: Double) -> Double { HUDSourceScalarCurve.ease(value, HUDEasing.easeInOut) }

    /// The camera's glide at `t` after the opening, for a briefing of
    /// `count` shots: into shot `index` (`count`: into the overview), how far
    /// along it (`along`, unclamped: past 1 the camera drifts) and that share
    /// eased (`progress`). `camera(at:)` and FOCUS TIME's fade both read it.
    static func glide(at t: TimeInterval, count: Int) -> (index: Int, along: Double, progress: Double) {
        let index = min(count, Int((t - D.opening) / D.shot))
        let along = (t - D.opening - Double(index) * D.shot) / (index < count ? D.cameraMove : D.overviewMove)
        return (index, along, eased(along))
    }

    /// Where shot `k` has drifted to at its end (`k` = -1: the opening's
    /// end). Each glide starts from there, so the path never jumps (the demo
    /// started each glide from the shot's undrifted camera, a small cut).
    func settled(_ k: Int) -> MapOperationBriefingCamera {
        guard k >= 0 else { var camera = wide; camera.yaw += M.openingYaw; return camera }
        return Self.settled(shots[k])
    }
    /// A close shot's camera drifted to its shot's end.
    static func settled(_ shot: MapOperationBriefingCamera) -> MapOperationBriefingCamera {
        var camera = shot
        camera.yaw += (D.shot / D.cameraMove - 1) * M.shotDrift
        return camera
    }

    func camera(at t: TimeInterval) -> MapOperationBriefingCamera {
        if t < D.opening {
            var camera = wide
            camera.yaw += max(0, t) / D.opening * M.openingYaw
            return camera
        }
        let glide = Self.glide(at: t, count: shots.count)
        if glide.index < shots.count {
            var camera = settled(glide.index - 1).blended(to: shots[glide.index], glide.progress)
            camera.yaw += max(0, glide.along - 1) * M.shotDrift
            return camera
        }
        var overview = wide
        overview.yaw += M.overviewYaw
        overview.distance *= M.overviewDistance
        var camera = settled(shots.count - 1).blended(to: overview, glide.progress)
        camera.yaw += max(0, t - self.overview - D.overviewMove) * M.overviewDrift
        return camera
    }

    /// The tile's reveal, 0 (hidden) to 1 (whole).
    func tileReveal(at t: TimeInterval) -> Float {
        Float(min(1, max(0, (t - D.tileRevealDelay) / D.tileReveal)))
    }

    /// Site `k`'s reveal: nil before its buildings appear, then 0 to 1.
    func siteReveal(_ k: Int, at t: TimeInterval) -> Float? {
        let start = D.opening + Double(k) * D.shot + D.siteRevealDelay
        guard t >= start else { return nil }
        return Float(min(1, (t - start) / D.siteReveal))
    }

    /// The frame at `t`: the camera and the reveals (`MapOperationBriefingScript` adds the text).
    func frame(at t: TimeInterval) -> MapOperationBriefingFrame {
        var frame = MapOperationBriefingFrame(view: camera(at: t).view)
        frame.tileReveal = tileReveal(at: t)
        frame.sites = shots.indices.map { siteReveal($0, at: t) }
        return frame
    }
}

/// Where the tile lands on screen for a camera (B.3; the demo's
/// `tileCover`): its projected land triangles and walls, each point tested
/// against the triangles a coarse grid over the 850 px canvas lists for its
/// cell (the demo marked whole cells, so the floor between a country's
/// separate parts read as tile). `walls` is the share of each wall, from its
/// top, that counts: all of it where the tile hides what lies behind it (the
/// title), its upper part, down to its dark stop, for FOCUS TIME (`lit`).
/// A `drawn` cover also knows the surface the model shows at a point,
/// nearest first (land or a wall, and its grey), for the task text (which
/// inverts what lies behind it) and the frame's number and micro codes.
struct MapOperationBriefingTileCover {
    let grid: Int
    /// Three projected corners per triangle (demo px).
    private let corners: [SIMD2<Double>]
    /// A `drawn` cover's land triangles come first: this many of them.
    private let land: Int
    /// A `drawn` cover's values per corner (empty otherwise): one over its
    /// depth from the camera (which, unlike the depth, changes evenly across
    /// the screen), and its grey value (a land triangle's the same at each corner).
    private let nearness: [Double]
    private let greys: [Double]
    /// Per grid cell, its triangles: `members[starts[cell]..<starts[cell + 1]]`.
    private let starts: [Int]
    private let members: [Int32]

    /// The share of a wall, from its top, that reads as the white model: down to its dark stop.
    static let lit = Double(MapOperationPalette.Briefing.wallDarkStop)

    init(_ layout: MapOperationBriefingLayout, camera: MapOperationBriefingCamera, grid: Int = MapOperationMetric.Briefing.coverGrid, walls: Double = 1) {
        let tile = layout.tile, camera = camera.projection
        var corners: [SIMD2<Double>] = []
        corners.reserveCapacity(tile.triangles.count + tile.walls.count * 6)
        func add(_ points: [CGPoint?]) {
            guard points.allSatisfy({ $0 != nil }) else { return }
            corners += points.map { SIMD2(Double($0!.x), Double($0!.y)) }
        }
        let projected = tile.points.indices.map { camera.project(SIMD3(tile.points[$0].x, tile.points[$0].y, layout.heights[$0])) }
        for t in stride(from: 0, to: tile.triangles.count, by: 3) {
            add([projected[Int(tile.triangles[t])], projected[Int(tile.triangles[t + 1])], projected[Int(tile.triangles[t + 2])]])
        }
        for wall in tile.walls {
            let za = tile.height(wall.a), zb = tile.height(wall.b)
            let topA = camera.project(SIMD3(wall.a.x, wall.a.y, za)), topB = camera.project(SIMD3(wall.b.x, wall.b.y, zb))
            let lowA = camera.project(SIMD3(wall.a.x, wall.a.y, za + (tile.floor - za) * walls))
            let lowB = camera.project(SIMD3(wall.b.x, wall.b.y, zb + (tile.floor - zb) * walls))
            add([topA, topB, lowB])
            add([topA, lowB, lowA])
        }
        self.init(grid: grid, corners: corners, nearness: [], greys: [], land: 0)
    }

    /// What a `drawn` cover shows at a point: land or a wall, and its grey value there.
    struct Surface {
        let land: Bool, grey: Double
        /// Land, or a wall at `grey` or lighter: the lit model, whose edge
        /// standing task text keeps to one side of.
        func lit(from grey: Double) -> Bool { land || self.grey >= grey }
    }

    /// The model as the scene draws it from `camera`: its land triangles and
    /// the walls that face the camera (the rest are culled), cut and shaded
    /// as `MapOperationBriefingBuilder` builds them, white at the rim through
    /// the dark stop to the floor.
    static func drawn(_ layout: MapOperationBriefingLayout, camera: MapOperationBriefingCamera,
                      grid: Int = MapOperationMetric.Briefing.coverGrid) -> MapOperationBriefingTileCover {
        typealias Builder = MapOperationBriefingBuilder
        let tile = layout.tile, camera = camera.projection
        var corners: [SIMD2<Double>] = [], nearness: [Double] = [], greys: [Double] = []
        /// A point on screen with its nearness; nil nearer than the clip.
        func seen(_ p: SIMD3<Double>) -> (SIMD2<Double>, Double)? {
            camera.project(p).map { (SIMD2(Double($0.x), Double($0.y)), 1 / simd_dot(p - camera.eye, camera.forward)) }
        }
        func add(_ a: (SIMD2<Double>, Double)?, _ b: (SIMD2<Double>, Double)?, _ c: (SIMD2<Double>, Double)?) -> Bool {
            guard let a, let b, let c else { return false }
            corners.append(a.0); corners.append(b.0); corners.append(c.0)
            nearness.append(a.1); nearness.append(b.1); nearness.append(c.1)
            return true
        }
        let lifted = tile.points.indices.map { SIMD3(tile.points[$0].x, tile.points[$0].y, layout.heights[$0]) }, points = lifted.map(seen)
        for t in stride(from: 0, to: tile.triangles.count, by: 3) {
            let a = Int(tile.triangles[t]), b = Int(tile.triangles[t + 1]), c = Int(tile.triangles[t + 2])
            guard add(points[a], points[b], points[c]) else { continue }
            let grey = Builder.landValue(lifted[a], lifted[b], lifted[c], tile: tile)
            greys.append(grey); greys.append(grey); greys.append(grey)
        }
        let land = corners.count / 3
        let floor = tile.floor, stop = Double(MapOperationPalette.Briefing.wallDarkStop), eye = SIMD2(camera.eye.x, camera.eye.y)
        let bottom = Double(MapOperationBriefingShaders.packed(MapOperationPalette.Briefing.floor) & 0xFF)
        for whole in tile.walls {
            let pieces = Builder.pieces(whole, max(1, tile.subdivision))
            let facing = pieces.map { simd_dot($0.normal, eye - $0.a) > 0 }
            guard facing.contains(true) else { continue }
            // Each cut point at the rim, the dark stop and the floor.
            let cuts = pieces.map(\.a) + [whole.b]
            let levels = cuts.map { p -> [(SIMD2<Double>, Double)?] in
                let z = tile.height(p)
                return [z, z + (floor - z) * stop, floor].map { seen(SIMD3(p.x, p.y, $0)) }
            }
            let top = Builder.wallValue(whole.normal), dark = Builder.darkValue(top)
            for (k, faces) in facing.enumerated() where faces {
                let a = levels[k], b = levels[k + 1]
                for (p, q, r, shades) in [(a[0], b[0], b[1], (top, top, dark)), (a[0], b[1], a[1], (top, dark, dark)),
                                          (a[1], b[1], b[2], (dark, dark, bottom)), (a[1], b[2], a[2], (dark, bottom, bottom))] where add(p, q, r) {
                    greys.append(shades.0); greys.append(shades.1); greys.append(shades.2)
                }
            }
        }
        return MapOperationBriefingTileCover(grid: grid, corners: corners, nearness: nearness, greys: greys, land: land)
    }

    private init(grid: Int, corners: [SIMD2<Double>], nearness: [Double], greys: [Double], land: Int) {
        let cell = Double(MapOperationMetric.demoDisc) / Double(grid)
        // Each triangle is listed in every cell its box touches (points off the canvas read its edge cells).
        func cells(_ t: Int) -> (i: ClosedRange<Int>, j: ClosedRange<Int>) {
            let a = corners[3 * t], b = corners[3 * t + 1], c = corners[3 * t + 2]
            func index(_ value: Double) -> Int { min(max(Int(value / cell), 0), grid - 1) }
            return (index(min(a.x, b.x, c.x))...index(max(a.x, b.x, c.x)), index(min(a.y, b.y, c.y))...index(max(a.y, b.y, c.y)))
        }
        let count = corners.count / 3
        var starts = [Int](repeating: 0, count: grid * grid + 1)
        for t in 0..<count {
            let box = cells(t)
            for j in box.j { for i in box.i { starts[j * grid + i + 1] += 1 } }
        }
        for k in 0..<(grid * grid) { starts[k + 1] += starts[k] }
        var members = [Int32](repeating: 0, count: starts[grid * grid]), filled = starts
        for t in 0..<count {
            let box = cells(t)
            for j in box.j { for i in box.i {
                members[filled[j * grid + i]] = Int32(t)
                filled[j * grid + i] += 1
            } }
        }
        self.grid = grid
        self.corners = corners
        self.nearness = nearness
        self.greys = greys
        self.land = land
        self.starts = starts
        self.members = members
    }

    /// Whether the tile lies under `point` (demo px).
    func covers(_ point: CGPoint) -> Bool {
        var found = false
        triangles(under: SIMD2(Double(point.x), Double(point.y))) { _, _ in found = true; return false }
        return found
    }

    /// The nearest surface a `drawn` cover shows at `point` (demo px); nil
    /// over the floor (and on a plain cover).
    func surface(at point: CGPoint) -> Surface? {
        guard !nearness.isEmpty else { return nil }
        var nearest = 0.0, front = -1, weights = SIMD3<Double>.zero
        triangles(under: SIMD2(Double(point.x), Double(point.y))) { t, sides in
            let area = sides.sum()
            guard area != 0 else { return true }
            // Each corner's weight is the share of the triangle facing it; nearness and grey times nearness blend evenly on screen.
            let weighted = SIMD3(sides.y / area * nearness[t], sides.z / area * nearness[t + 1], sides.x / area * nearness[t + 2]), near = weighted.sum()
            if near > nearest { nearest = near; front = t / 3; weights = weighted }
            return true
        }
        guard front >= 0 else { return nil }
        let g = 3 * front
        return Surface(land: front < land, grey: simd_dot(weights, SIMD3(greys[g], greys[g + 1], greys[g + 2])) / nearest)
    }

    /// Each triangle listed in the grid cell under `p` that holds it, by its
    /// first corner's index into `corners`, with `p`'s sides of its edges
    /// (`side`: a to b, b to c, c to a), until `body` returns false.
    @inline(__always) private func triangles(under p: SIMD2<Double>, _ body: (Int, SIMD3<Double>) -> Bool) {
        let cell = Double(MapOperationMetric.demoDisc) / Double(grid)
        let i = min(max(Int(p.x / cell), 0), grid - 1), j = min(max(Int(p.y / cell), 0), grid - 1), k = j * grid + i
        for index in members[starts[k]..<starts[k + 1]] {
            let t = 3 * Int(index), a = corners[t], b = corners[t + 1], c = corners[t + 2]
            let sides = SIMD3(Self.side(p, a, b), Self.side(p, b, c), Self.side(p, c, a))
            if !Self.outside(least: sides.min(), most: sides.max()) && !body(t, sides) { return }
        }
    }

    /// Which side of the line from `a` to `b` the point `p` lies on: positive
    /// one way, negative the other, zero on it (twice the area of the
    /// triangle `a`, `b`, `p`).
    static func side(_ p: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x)
    }

    /// Whether a point lies outside a convex polygon on screen, from the
    /// least and the most of its sides of the polygon's edges (`side`): two
    /// edges put it on opposite sides. On an edge, and whichever way round
    /// the polygon runs, it lies inside.
    static func outside(least: Double, most: Double) -> Bool { least < 0 && most > 0 }

    /// Whether `p` lies inside the convex polygon `ring` on screen, or on its
    /// edge (`outside`).
    static func inside(_ p: SIMD2<Double>, _ ring: [SIMD2<Double>]) -> Bool {
        guard !ring.isEmpty else { return false }
        var least = 0.0, most = 0.0
        for (i, a) in ring.enumerated() {
            let d = side(p, a, ring[(i + 1) % ring.count])
            least = min(least, d); most = max(most, d)
            if outside(least: least, most: most) { return false }
        }
        return true
    }
}
