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
        var camera = shots[k]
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
/// title), its lit upper part where text must read against the white model
/// (`lit`: FOCUS TIME and the task text).
struct MapOperationBriefingTileCover {
    let grid: Int
    /// Three projected corners per triangle (demo px).
    private let corners: [SIMD2<Double>]
    /// Per grid cell, its triangles: `members[starts[cell]..<starts[cell + 1]]`.
    private let starts: [Int]
    private let members: [Int32]

    /// The share of a wall, from its top, that reads as the white model: down to its dark stop.
    static let lit = Double(MapOperationPalette.Briefing.wallDarkStop)

    init(_ layout: MapOperationBriefingLayout, camera: MapOperationBriefingCamera, grid: Int = MapOperationMetric.Briefing.coverGrid, walls: Double = 1) {
        let tile = layout.tile, cell = Double(MapOperationMetric.demoDisc) / Double(grid), camera = camera.projection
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
        self.starts = starts
        self.members = members
    }

    /// Whether the tile lies under `point` (demo px).
    func covers(_ point: CGPoint) -> Bool {
        let cell = Double(MapOperationMetric.demoDisc) / Double(grid), p = SIMD2(Double(point.x), Double(point.y))
        let i = min(max(Int(p.x / cell), 0), grid - 1), j = min(max(Int(p.y / cell), 0), grid - 1), k = j * grid + i
        func side(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double { (b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) }
        for index in members[starts[k]..<starts[k + 1]] {
            let t = 3 * Int(index), a = corners[t], b = corners[t + 1], c = corners[t + 2]
            let d1 = side(a, b), d2 = side(b, c), d3 = side(c, a)
            // Inside (or on an edge) when no two sides disagree, whichever way the triangle winds on screen.
            if !((d1 < 0 || d2 < 0 || d3 < 0) && (d1 > 0 || d2 > 0 || d3 > 0)) { return true }
        }
        return false
    }
}
