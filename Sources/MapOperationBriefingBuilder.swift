import Metal
import CoreGraphics
import Foundation
import simd

/// What a briefing is built from, captured on the main thread at DEPLOY
/// (C.4): the map, the sector, the relief the surface shows, the operation
/// (its ID seeds every random choice), its checklist texts (or its title;
/// the redacted text under Recording mode), the country's colour and the
/// theme colour's contour tone, the drawable's side and the words it
/// writes (none: a scene without text). Nothing here reads `L10n` or the
/// Theme on the worker.
struct MapOperationBriefingInput {
    let map: TerraMap
    let sector: Int
    let relief: CGImage?
    let operationID: UUID
    let items: [String]
    let colour: CGColor
    let contour: CGColor
    let side: Int
    var words = MapOperationBriefingWords()
}

/// The demo's value noise (`hash2`, `vnoise`), ported once: the same
/// integer hash, so a country's hills match the demo's.
enum MapOperationBriefingNoise {
    static func hash(_ x: Int32, _ y: Int32) -> Double {
        var h = x &* 374_761_393 &+ y &* 668_265_263
        h = (h ^ Int32(bitPattern: UInt32(bitPattern: h) >> 13)) &* 1_274_126_177
        let mixed = UInt32(bitPattern: h) ^ (UInt32(bitPattern: h) >> 16)
        return Double(mixed) / 4_294_967_295
    }

    static func value(_ x: Double, _ y: Double) -> Double {
        let xi = floor(x), yi = floor(y), fx = x - xi, fy = y - yi
        let u = fx * fx * (3 - 2 * fx), v = fy * fy * (3 - 2 * fy)
        let i = Int32(truncatingIfNeeded: Int(xi)), j = Int32(truncatingIfNeeded: Int(yi))
        let top = hash(i, j) + (hash(i &+ 1, j) - hash(i, j)) * u
        let bottom = hash(i, j &+ 1) + (hash(i &+ 1, j &+ 1) - hash(i, j &+ 1)) * u
        return top + (bottom - top) * v
    }
}

/// One side of the tile with no neighbour: its ends and its outward normal (world units).
struct MapOperationBriefingWall {
    let a: SIMD2<Double>, b: SIMD2<Double>, normal: SIMD2<Double>
}

/// The country's white-model tile on the CPU (the demo's `briefTerrain`):
/// the height grid over the sector's box, the mesh of its own hexagons (or
/// Aegir's oval) and its border walls. Kept with the scene for the camera
/// fits (`tileCover`) and the tests.
struct MapOperationBriefingTile {
    typealias M = MapOperationMetric.Briefing
    /// The box's corner and size, the tile size `s` (the longer side) and the grid step.
    let origin: SIMD2<Double>, extent: SIMD2<Double>, size: Double, step: Double
    let columns: Int, rows: Int
    /// Grid points on the land, their heights before any site is levelled,
    /// and their distance to the tile's edge in grid steps (0 off the land).
    let inside: [Bool]
    let grid: [Double]
    let depth: [Int]
    /// Grid squares whose four corners are on the land.
    let quads: [Int]
    /// Mesh points, triangles (three indices each, counter-clockwise seen
    /// from above), the walls and the hexagons' subdivision.
    let points: [SIMD2<Double>]
    let triangles: [Int32]
    let walls: [MapOperationBriefingWall]
    let subdivision: Int
    /// Each levelled site: centre, radius and pad height, in levelling order.
    private(set) var pads: [(centre: SIMD2<Double>, radius: Double, height: Double)] = []

    var centre: SIMD2<Double> { origin + extent / 2 }
    var thickness: Double { size * M.thickness }
    /// The building unit of a site at `scale` of the usual size.
    func unit(scale: Double) -> Double { size * scale * M.unit }
    /// The floor's height (under the tile's walls).
    var floor: Double { -thickness * M.floorDrop }

    /// The ground at a world point: the grid's heights read bilinearly, then
    /// each site's levelling in order (flat at its pad height within its
    /// radius, blending back out to `levelReach` radii). At grid points it
    /// equals the demo's levelled grid; between them the pads stay flat.
    func height(_ p: SIMD2<Double>) -> Double {
        let fi = min(max((p.x - origin.x) / step, 0), Double(columns) - M.gridEdgeGuard)
        let fj = min(max((p.y - origin.y) / step, 0), Double(rows) - M.gridEdgeGuard)
        let i = Int(fi), j = Int(fj), u = fi - Double(i), v = fj - Double(j), k = j * columns + i
        var h = (grid[k] * (1 - u) + grid[k + 1] * u) * (1 - v) + (grid[k + columns] * (1 - u) + grid[k + columns + 1] * u) * v
        for pad in pads {
            let d = simd_distance(p, pad.centre)
            let range = Float(pad.radius)...Float(pad.radius * M.levelReach)
            let t = 1 - Double(TerraFogField.smooth(range, Float(d)))
            h += (pad.height - h) * t
        }
        return h
    }

    func gridPoint(_ k: Int) -> SIMD2<Double> {
        origin + SIMD2(Double(k % columns), Double(k / columns)) * step
    }

    /// The distance to the edge (grid steps) at the grid point nearest `p`; 0 off the grid.
    func depth(at p: SIMD2<Double>) -> Int {
        let i = Int(((p.x - origin.x) / step).rounded()), j = Int(((p.y - origin.y) / step).rounded())
        guard i >= 0, j >= 0, i < columns, j < rows else { return 0 }
        return max(0, depth[j * columns + i])
    }

    /// Levels the ground under a site (the demo's `levelSite`) and returns
    /// the pad's height: the mean of the land's grid points within
    /// `radius`. Sites stand `siteGap` radii apart, so no levelling reaches
    /// another site's pad and every pad keeps its own level.
    mutating func level(_ centre: SIMD2<Double>, radius: Double) -> Double {
        var sum = 0.0, count = 0
        for k in grid.indices where inside[k] && simd_distance(gridPoint(k), centre) < radius {
            sum += height(gridPoint(k)); count += 1
        }
        let height = count > 0 ? sum / Double(count) : height(centre)
        pads.append((centre, radius, height))
        return height
    }

    // MARK: Building the tile

    init(map: TerraMap, sector index: Int, relief: CGImage?) {
        let sector = map.sectors[index], r = Double(map.cellRadius)
        let box: CGRect
        if let oval = sector.oval {
            box = CGRect(x: oval.centre.x - oval.radii.width, y: oval.centre.y - oval.radii.height,
                         width: 2 * oval.radii.width, height: 2 * oval.radii.height)
        } else {
            box = sector.bounds
        }
        origin = SIMD2(Double(box.minX), Double(box.minY))
        extent = SIMD2(Double(box.width), Double(box.height))
        size = max(extent.x, extent.y)
        step = size / Double(M.gridSteps)
        columns = Int((extent.x / step).rounded(.up)) + 1
        rows = Int((extent.y / step).rounded(.up)) + 1
        let columns = self.columns, rows = self.rows, count = columns * rows, origin = self.origin, step = self.step, size = self.size

        let cells = sector.oval == nil ? Self.meshCells(map: map, sector: index) : []
        let reliefValues = relief.flatMap { Self.relief(map: map, sector: sector, relief: $0, box: box, columns: columns, rows: rows) }
        let reliefTop = max(1, reliefValues?.max() ?? 1)
        var inside = [Bool](repeating: false, count: count), heights = [Double](repeating: 0, count: count)
        let hills = M.hillScales, ridges = M.ridgeScales
        for j in 0..<rows {
            for i in 0..<columns {
                let k = j * columns + i, p = origin + SIMD2(Double(i), Double(j)) * step
                if let oval = sector.oval {
                    let dx = (p.x - Double(oval.centre.x)) / Double(oval.radii.width), dy = (p.y - Double(oval.centre.y)) / Double(oval.radii.height)
                    inside[k] = dx * dx + dy * dy <= 1
                }
                let x = Double(i), y = Double(j), noise = MapOperationBriefingNoise.value
                let soft = noise(x / hills.coarse, y / hills.coarse) * hills.coarseWeight
                    + noise(x / hills.fine + hills.fineShift, y / hills.fine) * (1 - hills.coarseWeight)
                let ridge = 1 - abs(2 * (noise(x / ridges.coarse + ridges.coarseShift.x, y / ridges.coarse + ridges.coarseShift.y) * ridges.coarseWeight
                    + noise(x / ridges.fine + ridges.fineShift, y / ridges.fine) * (1 - ridges.coarseWeight)) - 1)
                let reliefShare = reliefValues.map { $0[k] / reliefTop * M.reliefHeight } ?? 0
                heights[k] = size * (reliefShare + ridge * ridge * M.mountainHeight + soft * M.noiseHeight)
            }
        }
        // The tile's hexagons (gaps included, each grown by `insideReach`)
        // make the land: the grid follows the mesh, so a site never lands off
        // the tile (the demo took every point within a circle around a cell,
        // which reaches past a lone hexagon's sides).
        let apothem = r * 3.squareRoot() / 2 * M.insideReach
        let sides = (0..<3).map { SIMD2(cos(Double($0) * .pi / 3), sin(Double($0) * .pi / 3)) }
        for cell in cells {
            let i0 = max(0, Int(((cell.position.x - r - origin.x) / step).rounded(.down))), i1 = min(columns - 1, Int(((cell.position.x + r - origin.x) / step).rounded(.up)))
            let j0 = max(0, Int(((cell.position.y - r - origin.y) / step).rounded(.down))), j1 = min(rows - 1, Int(((cell.position.y + r - origin.y) / step).rounded(.up)))
            guard i0 <= i1, j0 <= j1 else { continue }
            for j in j0...j1 { for i in i0...i1 {
                let offset = origin + SIMD2(Double(i), Double(j)) * step - cell.position
                if sides.allSatisfy({ abs(simd_dot(offset, $0)) <= apothem }) { inside[j * columns + i] = true }
            } }
        }
        var quads: [Int] = []
        for j in 0..<max(0, rows - 1) { for i in 0..<max(0, columns - 1) {
            let k = j * columns + i
            if inside[k] && inside[k + 1] && inside[k + columns] && inside[k + columns + 1] { quads.append(k) }
        } }
        // Distance to the edge in grid steps: shots and cameras stay over the land; mountains rise inland.
        var depth = [Int](repeating: -1, count: count), queue: [Int] = []
        for k in 0..<count where !inside[k] { depth[k] = 0; queue.append(k) }
        for k in 0..<count where inside[k] {
            let i = k % columns, j = k / columns
            if i == 0 || j == 0 || i == columns - 1 || j == rows - 1 { depth[k] = 1; queue.append(k) }
        }
        var head = 0
        while head < queue.count {
            let k = queue[head], i = k % columns, j = k / columns
            head += 1
            for (di, dj) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                let i2 = i + di, j2 = j + dj
                guard i2 >= 0, j2 >= 0, i2 < columns, j2 < rows, depth[j2 * columns + i2] < 0 else { continue }
                depth[j2 * columns + i2] = depth[k] + 1
                queue.append(j2 * columns + i2)
            }
        }
        for k in 0..<count {
            heights[k] *= M.edgeFloor + (1 - M.edgeFloor) * Double(TerraFogField.smooth(0...Float(M.edgeRamp), Float(max(0, depth[k]))))
        }
        self.inside = inside
        grid = heights
        self.depth = depth
        self.quads = quads

        // The mesh: the country's own hexagons, each cut finely enough for the
        // relief to read (no grid squares); walls follow the hexagon border.
        var mesh = Mesh()
        var walls: [MapOperationBriefingWall] = []
        let subdivision: Int
        if let oval = sector.oval {
            subdivision = 0
            let c = SIMD2(Double(oval.centre.x), Double(oval.centre.y)), radii = SIMD2(Double(oval.radii.width), Double(oval.radii.height))
            let segments = M.ovalSegments, rings = M.ovalRings
            func rim(_ k: Int) -> SIMD2<Double> {
                let a = Double(k % segments) / Double(segments) * 2 * .pi
                return c + SIMD2(cos(a), sin(a)) * radii
            }
            // Each ring has as many points as its length allows (the centre
            // one, the rim `segments`), so no spokes run to the centre; the
            // strip between two rings walks round both, always on to the
            // nearer next point, into even triangles.
            func count(_ ring: Int) -> Int { max(1, Int((Double(segments * ring) / Double(rings)).rounded())) }
            func point(_ ring: Int, _ k: Int) -> Int32 {
                let n = count(ring), a = Double(k % n) / Double(n) * 2 * .pi
                return mesh.vertex(c + SIMD2(cos(a), sin(a)) * radii * (Double(ring) / Double(rings)))
            }
            for ring in 0..<rings {
                let inner = count(ring), outer = count(ring + 1)
                var i = 0, j = 0
                while i < inner || j < outer {
                    if j == outer || (i < inner && Double(i + 1) / Double(inner) <= Double(j + 1) / Double(outer)) {
                        // The centre is a single point: it only fans.
                        if inner > 1 { mesh.triangle(point(ring, i), point(ring + 1, j), point(ring, i + 1)) }
                        i += 1
                    } else {
                        mesh.triangle(point(ring, i), point(ring + 1, j), point(ring + 1, j + 1))
                        j += 1
                    }
                }
            }
            for k in 0..<segments {
                let a = rim(k), b = rim(k + 1), m = (a + b) / 2 - c
                walls.append(MapOperationBriefingWall(a: a, b: b, normal: simd_normalize(m / (radii * radii))))
            }
        } else {
            let lattice = Dictionary(cells.map { (MeshCell.Key(group: $0.group, q: $0.q, r: $0.r), $0) }, uniquingKeysWith: { a, _ in a })
            let rounded = (M.triangleTarget / Double(6 * max(1, cells.count))).squareRoot().rounded()
            subdivision = Int(min(max(rounded, Double(M.subdivision.lowerBound)), Double(M.subdivision.upperBound)))
            let L = subdivision
            func neighbour(_ cell: MeshCell, _ d: Int) -> MeshCell? {
                let step = MeshCell.directions[d]
                return lattice[MeshCell.Key(group: cell.group, q: cell.q + step.0, r: cell.r + step.1)]
            }
            // Each corner is shared by up to three hexagons: they meet where they put it on average.
            func corner(_ cell: MeshCell, _ e: Int) -> SIMD2<Double> {
                let a0 = (60 * Double(e) - 30) * .pi / 180, third = 2 * Double.pi / 3
                var sum = cell.position + SIMD2(cos(a0), sin(a0)) * r, n = 1.0
                if let n1 = neighbour(cell, (e + 5) % 6) { sum += n1.position + SIMD2(cos(a0 + third), sin(a0 + third)) * r; n += 1 }
                if let n2 = neighbour(cell, e % 6) { sum += n2.position + SIMD2(cos(a0 - third), sin(a0 - third)) * r; n += 1 }
                return sum / n
            }
            for cell in cells {
                let corners = (0..<6).map { corner(cell, $0) }
                for e in 0..<6 {
                    let b = corners[e], c = corners[(e + 1) % 6], o = cell.position
                    func point(_ i: Int, _ j: Int) -> Int32 {
                        i + j == L ? mesh.vertex(b + (c - b) * Double(j) / Double(L))
                            : mesh.vertex(o + ((b - o) * Double(i) + (c - o) * Double(j)) / Double(L))
                    }
                    for i in 0..<L { for j in 0..<(L - i) {
                        mesh.triangle(point(i, j), point(i + 1, j), point(i, j + 1))
                        if j < L - i - 1 { mesh.triangle(point(i + 1, j), point(i + 1, j + 1), point(i, j + 1)) }
                    } }
                }
                for d in 0..<6 where neighbour(cell, d) == nil {
                    let a = Double(d) * .pi / 3
                    walls.append(MapOperationBriefingWall(a: corners[d], b: corners[(d + 1) % 6], normal: SIMD2(cos(a), sin(a))))
                }
            }
        }
        points = mesh.points
        triangles = mesh.triangles
        self.walls = walls
        self.subdivision = subdivision
    }

    /// Mesh points shared within 1 / `vertexKey` world units; triangles wound
    /// counter-clockwise seen from above (+z), as the renderer culls.
    private struct Mesh {
        var points: [SIMD2<Double>] = []
        var triangles: [Int32] = []
        private var index: [SIMD2<Int64>: Int32] = [:]

        mutating func vertex(_ p: SIMD2<Double>) -> Int32 {
            let key = SIMD2(Int64((p.x * M.vertexKey).rounded()), Int64((p.y * M.vertexKey).rounded()))
            if let found = index[key] { return found }
            let made = Int32(points.count)
            points.append(p)
            index[key] = made
            return made
        }
        mutating func triangle(_ a: Int32, _ b: Int32, _ c: Int32) {
            let pa = points[Int(a)], pb = points[Int(b)], pc = points[Int(c)]
            let turn = (pb.x - pa.x) * (pc.y - pa.y) - (pb.y - pa.y) * (pc.x - pa.x)
            triangles += turn >= 0 ? [a, b, c] : [a, c, b]
        }
    }

    /// A hexagon of the tile: its centre and its place on its group's own lattice.
    struct MeshCell {
        struct Key: Hashable { let group: Int, q: Int, r: Int }
        /// Axial steps in the order of the six directions (angle `d` x 60 degrees).
        static let directions = [(1, 0), (0, 1), (-1, 1), (-1, 0), (0, -1), (1, -1)]
        let position: SIMD2<Double>
        let q: Int, r: Int, group: Int
    }

    /// The tile's hexagons (the demo's `meshCells`): the country's own cells
    /// plus the gaps they enclose (lakes, cells under labels), never another
    /// nation's cells. Cells drift slightly off a perfect lattice, so each
    /// connected group gets its own axial grid walked from cell to cell.
    static func meshCells(map: TerraMap, sector index: Int) -> [MeshCell] {
        let r = Double(map.cellRadius), width = Double(map.cellWidth), directions = MeshCell.directions
        var seen = Set<Int>(), out: [MeshCell] = [], group = 0
        func position(_ cell: Int) -> SIMD2<Double> { SIMD2(Double(map.cells[cell].position.x), Double(map.cells[cell].position.y)) }
        func step(_ d: Int) -> SIMD2<Double> { let a = Double(d) * .pi / 3; return SIMD2(cos(a), sin(a)) * width }
        for start in map.sectors[index].cells where !seen.contains(start) {
            group += 1
            seen.insert(start)
            var members: [SIMD2<Int>: SIMD2<Double>] = [SIMD2(0, 0): position(start)]
            var order: [SIMD2<Int>] = [SIMD2(0, 0)]
            var walk: [(Int, SIMD2<Int>)] = [(start, SIMD2(0, 0))]
            var head = 0
            while head < walk.count {
                let (cell, at) = walk[head]
                head += 1
                for d in 0..<6 {
                    let probe = position(cell) + step(d)
                    guard let j = map.cellIndex(at: CGPoint(x: probe.x, y: probe.y), radius: CGFloat(r * M.neighbourReach)),
                          map.cells[j].kind == .sector(index), !seen.contains(j) else { continue }
                    seen.insert(j)
                    let next = at &+ SIMD2(directions[d].0, directions[d].1)
                    guard members[next] == nil else { continue }
                    members[next] = position(j)
                    order.append(next)
                    walk.append((j, next))
                }
            }
            var low = SIMD2(Int.max, Int.max), high = SIMD2(Int.min, Int.min)
            for key in members.keys { low = simd_min(low, key); high = simd_max(high, key) }
            low &-= 1; high &+= 1
            // Lattice places reached from the frame without crossing a member are outside; the rest are enclosed gaps.
            var outside = Set<SIMD2<Int>>(), stack: [SIMD2<Int>] = []
            for q in low.x...high.x { for rr in low.y...high.y where q == low.x || q == high.x || rr == low.y || rr == high.y {
                let key = SIMD2(q, rr)
                if members[key] == nil { outside.insert(key); stack.append(key) }
            } }
            while let key = stack.popLast() {
                for (dq, dr) in directions {
                    let next = key &+ SIMD2(dq, dr)
                    guard next.x >= low.x, next.x <= high.x, next.y >= low.y, next.y <= high.y,
                          !outside.contains(next), members[next] == nil else { continue }
                    outside.insert(next)
                    stack.append(next)
                }
            }
            var holes: [SIMD2<Int>] = []
            if high.x - low.x >= 2, high.y - low.y >= 2 {
                for q in (low.x + 1)..<high.x { for rr in (low.y + 1)..<high.y {
                    let key = SIMD2(q, rr)
                    if members[key] == nil && !outside.contains(key) { holes.append(key) }
                } }
            }
            var positions = members
            for _ in 0..<M.gapPasses where !holes.isEmpty {
                var left: [SIMD2<Int>] = []
                for hole in holes {
                    var sum = SIMD2<Double>(0, 0), n = 0.0
                    for (d, (dq, dr)) in directions.enumerated() {
                        let near = hole &+ SIMD2(dq, dr)
                        guard let p = positions[near], !left.contains(near) else { continue }
                        sum += p - step(d); n += 1
                    }
                    guard n > 0 else { left.append(hole); continue }
                    let p = sum / n
                    positions[hole] = p
                    let own = map.cellIndex(at: CGPoint(x: p.x, y: p.y), radius: CGFloat(r * M.gapReach))
                    let foreign = own.map { map.cells[$0].kind.sectorIndex.map { $0 != index } ?? false } ?? false
                    if !foreign { members[hole] = p; order.append(hole) }
                }
                holes = left
            }
            for key in order { if let p = members[key] { out.append(MeshCell(position: p, q: key.x, r: key.y, group: group)) } }
        }
        return out
    }

    /// The relief under the box as an `columns` x `rows` grey grid (the
    /// demo's `SLABIMG` drawn over the box), top row first.
    private static func relief(map: TerraMap, sector: TerraSector, relief: CGImage, box: CGRect, columns: Int, rows: Int) -> [Double]? {
        guard let (image, rect) = TerraSlabPainter.reliefTexture(sector: sector, relief: relief, worldSize: map.worldSize),
              let context = CGContext(data: nil, width: columns, height: rows, bitsPerComponent: 8, bytesPerRow: columns,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        // World units to grid px, top row first: the box's width spans every column.
        context.interpolationQuality = .medium
        context.translateBy(x: 0, y: CGFloat(rows))
        context.scaleBy(x: CGFloat(columns) / box.width, y: -CGFloat(rows) / box.height)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        guard let data = context.data else { return nil }
        let bytes = data.assumingMemoryBound(to: UInt8.self), rowBytes = context.bytesPerRow
        return (0..<(columns * rows)).map { Double(bytes[($0 / columns) * rowBytes + $0 % columns]) }
    }
}

/// One part of a facility (the demo's `facilities` entries): a box, a
/// cylinder or a gable roof, standing on the pad or on the part below.
struct MapOperationBriefingPart {
    enum Kind { case box, cylinder, gable }
    let kind: Kind
    let centre: SIMD2<Double>
    let base: Double
    let rotation: Double
    let lift: Double
    let width: Double, depth: Double, height: Double, radius: Double
    let windows: Bool
    var top: Double { lift + height }
}

/// A close shot's site: where it is, its pad, its facilities and its camera.
struct MapOperationBriefingShot {
    let text: String
    let centre: SIMD2<Double>
    let radius: Double
    /// The operation's site size against the usual one (below 1 where the
    /// land is too narrow for every pad at full size): the buildings, the
    /// camera's distance, the marker with its tag and the task's text scale
    /// with it, so the close shot looks the same.
    let scale: Double
    /// The pad's height and the tallest part's top above it.
    let base: Double
    let top: Double
    let parts: [MapOperationBriefingPart]
    let camera: MapOperationBriefingCamera
}

/// The border loops round one rim: its `loops` closed lines, outermost
/// first, each point with the land's height beside it.
struct MapOperationBriefingLoop {
    let lines: [[(point: SIMD2<Double>, height: Double)]]
}

/// Everything the builder works out on the CPU before the GPU buffers:
/// tests read it directly.
struct MapOperationBriefingLayout {
    let tile: MapOperationBriefingTile
    /// The mesh points' heights once every site is levelled.
    let heights: [Double]
    let shots: [MapOperationBriefingShot]
    let wide: MapOperationBriefingCamera
    /// Closed border loops, one round each rim.
    let loops: [MapOperationBriefingLoop]
    /// The walls chained into closed rims (indices into `tile.walls`).
    let rims: [[Int]]
    /// Floor contour segments (pairs of floor points).
    let contours: [SIMD2<Double>]
    /// The next random value after the shots, kept for part C's text placement (the demo's `textLayouts` offset).
    let textOffset: Double
}

/// Builds a briefing's scene on the worker (B.1): the tile, the shots and
/// their facilities, the border loops, the floor, the shadow pictures and
/// every GPU buffer. Every random choice comes from the operation's ID, in
/// the demo's order, so the same operation always briefs the same way.
enum MapOperationBriefingBuilder {
    typealias M = MapOperationMetric.Briefing
    typealias P = MapOperationPalette.Briefing
    typealias Shaders = MapOperationBriefingShaders

    static func layout(_ input: MapOperationBriefingInput) -> MapOperationBriefingLayout {
        let land = MapOperationBriefingTile(map: input.map, sector: input.sector, relief: input.relief)
        let seed = SeededRandom(seed: SeededRandom.hash(input.operationID.uuidString + "brief"))
        let items = Array(input.items.prefix(M.maximumShots))
        // Each grid square's centre, its distance to the edge (grid steps) and to the nearest wall.
        let squares = land.quads.map { (point: land.gridPoint($0) + SIMD2(repeating: land.step / 2), depth: land.depth[$0]) }
        let clearance = squares.map { square in land.walls.reduce(Double.infinity) { min($0, distance(square.point, toSegment: $1.a, $1.b)) } }
        // Full-size sites first; smaller ones only where the land cannot hold
        // every item's pad apart (each size starts again from the same draws).
        // The smallest size fits every country of the bundled map (the scene
        // tests build every one), so no item ever goes without its own site.
        var tile = land, random = seed, placed: [MapOperationBriefingShot]?
        for shrink in 0...M.siteShrinks where placed == nil {
            tile = land; random = seed
            placed = sites(items, scale: 1 - Double(shrink) * M.siteShrink, squares: squares, clearance: clearance, tile: &tile, random: &random)
        }
        guard let shots = placed else { preconditionFailure("Sector \(input.sector) cannot hold \(items.count) separate sites even at the smallest size") }
        let textOffset = random.next()
        let contours = floorContours(tile, random: &random)
        let wide = MapOperationBriefingCamera(target: SIMD3(tile.centre.x, tile.centre.y, 0), distance: tile.size * M.wideDistance,
                                              yaw: M.wideYaw, pitch: M.widePitch)
        let chained = chain(tile.walls)
        return MapOperationBriefingLayout(tile: tile, heights: tile.points.map { tile.height($0) }, shots: shots, wide: wide, loops: chained.map { loop(tile, $0, cellRadius: Double(input.map.cellRadius)) },
                                          rims: chained, contours: contours, textOffset: textOffset)
    }

    /// One site per checklist item at `scale` of the usual size, levelled,
    /// with its facilities and its close shot's camera; nil when an item
    /// finds no spot. A site's whole pad lies on the land, at least
    /// `siteGap` radii from the earlier sites, leaving room for the later
    /// ones (from it, each next one farthest from those before it still
    /// keeps the gap), as deep as the demo asks where the land allows (one
    /// grid step less at a time where it does not). At each depth, of
    /// `siteTries` random picks (the demo's draws) the one farthest from the
    /// earlier sites that will do wins; when none will, the spot farthest
    /// from them (for the first item, from the tile's centre), if it will.
    /// The room left is judged by that one greedy spread, so a size can fail
    /// where another start would have fitted every pad (a known limit: the
    /// sites are then a step smaller than they need be).
    private static func sites(_ items: [String], scale: Double, squares: [(point: SIMD2<Double>, depth: Int)], clearance: [Double],
                              tile: inout MapOperationBriefingTile, random: inout SeededRandom) -> [MapOperationBriefingShot]? {
        let radius = tile.size * M.siteRadius * scale, gap = radius * M.siteGap
        let deepest = tile.depth.max() ?? 0, wanted = min(M.siteDepth, max(1, deepest - 1))
        let clear = squares.indices.filter { clearance[$0] >= radius }
        var used: [SIMD2<Double>] = [], shots: [MapOperationBriefingShot] = []
        func nearest(_ p: SIMD2<Double>, to sites: [SIMD2<Double>]) -> Double { sites.map { simd_distance($0, p) }.min() ?? .greatestFiniteMagnitude }
        func farthest(_ spots: [SIMD2<Double>], from sites: [SIMD2<Double>]) -> (distance: Double, point: SIMD2<Double>)? {
            spots.map { (nearest($0, to: sites), $0) }.max { $0.0 < $1.0 }
        }
        /// Whether the items after `placed` still find spots `gap` apart, each farthest from those before it.
        func room(after placed: [SIMD2<Double>], in spots: [SIMD2<Double>]) -> Bool {
            var placed = placed
            while placed.count < items.count {
                guard let far = farthest(spots, from: placed), far.distance >= gap else { return false }
                placed.append(far.point)
            }
            return true
        }
        for text in items {
            var centre: SIMD2<Double>?
            for depth in stride(from: wanted, through: 1, by: -1) {
                let spots = clear.filter { squares[$0].depth >= depth }.map { squares[$0].point }
                guard !spots.isEmpty else { continue }
                var best: (distance: Double, point: SIMD2<Double>)?
                for _ in 0..<M.siteTries {
                    let p = spots[Int(random.next() * Double(spots.count))], d = nearest(p, to: used)
                    if d >= gap && (best == nil || d > best!.distance) && room(after: used + [p], in: spots) { best = (d, p) }
                }
                if best == nil, let far = used.isEmpty ? spots.max(by: { simd_distance($0, tile.centre) < simd_distance($1, tile.centre) }) : farthest(spots, from: used)?.point,
                   nearest(far, to: used) >= gap, room(after: used + [far], in: spots) {
                    best = (nearest(far, to: used), far)
                }
                guard let best else { continue }
                centre = best.point
                break
            }
            guard let centre else { return nil }
            used.append(centre)
            let base = tile.level(centre, radius: radius)
            let parts = facilities(on: tile, at: centre, base: base, scale: scale, random: &random)
            // Look from over the land, not from beyond the edge.
            let distance = tile.size * scale * (M.shotDistance + random.next() * M.shotDistanceRandom)
            let pitch = M.shotPitch + random.next() * M.shotPitchRandom
            // Never across an earlier site: one in the middle of the lower half of the view, between the target and the
            // viewer, fills the foreground, and one anywhere in the lower half, nearer the camera than the subject,
            // outweighs it once it looks as big (at a lower corner it may show, smaller than the subject).
            let top = parts.map(\.top).max() ?? 0
            func shot(yaw: Double) -> MapOperationBriefingShot {
                MapOperationBriefingShot(text: text, centre: centre, radius: radius, scale: scale, base: base, top: top, parts: parts,
                                         camera: MapOperationBriefingCamera(target: SIMD3(centre.x, centre.y, base), distance: distance, yaw: yaw, pitch: pitch))
            }
            func area(_ rect: CGRect) -> Double { rect.isNull ? 0 : Double(rect.width * rect.height) }
            let view = M.textViewRadius, half = view * M.yawForegroundWidth, middle = Double(M.centre.y)
            let lower = CGRect(x: Double(M.centre.x) - half, y: middle, width: 2 * half, height: view)
            /// A footprint's area below the view's middle where any of it shows, past the frame's edges too (a site cut by
            /// them looks no smaller; one wholly out of view does not count).
            let canvas = CGRect(x: 0, y: 0, width: MapOperationMetric.demoDisc, height: MapOperationMetric.demoDisc)
            func below(_ rect: CGRect) -> Double {
                rect.isNull || !rect.intersects(canvas) ? 0 : Double(rect.width) * max(0, Double(rect.maxY) - max(Double(rect.minY), middle))
            }
            var yaw = 0.0, bestScore = -Double.greatestFiniteMagnitude
            for n in 0..<M.yawCandidates {
                let y = Double(n) / Double(M.yawCandidates) * 2 * .pi, toward = SIMD2(sin(y), cos(y))
                let ground = centre + toward * distance * cos(pitch) * M.yawGroundReach
                let front = abs((y + .pi).truncatingRemainder(dividingBy: 2 * .pi) - .pi) < M.yawFront ? 1.0 : 0
                // Room for the task's text on the land in front of the pad, about the pad's level.
                let subject = shot(yaw: y), side = SIMD2(toward.y, -toward.x)
                let room = M.textDistances.reduce(0) { sum, along in
                    sum + M.yawRoom.across.filter { across in
                        let p = centre + (toward * along + side * across) * radius
                        return tile.depth(at: p) > 0 && abs(tile.height(p) - base) <= radius * M.yawRoom.rise
                    }.count
                }
                // The earlier sites in the lower view against the subject's own size, arriving and settled, each share
                // against its limit.
                let foreground = [subject.camera, MapOperationBriefingTimeline.settled(subject.camera)].map { camera in
                    let footprints = shots.map { MapOperationBriefingScript.siteFootprint($0, camera: camera, tile: tile) }
                    let own = max(area(MapOperationBriefingScript.siteFootprint(subject, camera: camera, tile: tile)), 1)
                    return max(footprints.reduce(0.0) { $0 + area($1.intersection(lower)) } / own / M.yawForeground,
                               footprints.reduce(0.0) { $0 + below($1) } / own / M.yawForegroundWhole)
                }.max() ?? 0
                let crowd = foreground > 1 ? foreground : 0
                let score = Double(tile.depth(at: ground) + room) + random.next() * M.yawRandom + front - crowd * M.yawSiteWeight
                if score > bestScore { bestScore = score; yaw = y > .pi ? y - 2 * .pi : y }
            }
            shots.append(shot(yaw: yaw))
        }
        return shots
    }

    /// The scene: the layout's GPU buffers, shadow pictures and targets.
    /// Nil when cancelled or when Metal cannot make a buffer.
    static func build(_ input: MapOperationBriefingInput, programs: MapOperationBriefingPrograms,
                      isCancelled: () -> Bool = { false }) -> MapOperationBriefingScene? {
        let layout = self.layout(input)
        guard !isCancelled() else { return nil }
        return scene(layout, input: input, programs: programs, isCancelled: isCancelled)
    }

    // MARK: Sites

    /// White-model facilities around a site (the demo's `facilities`):
    /// blocks with window bands and roof clutter, gable-roof halls, silo rows
    /// with a catwalk, stepped towers, terraced blocks, tank farms and pipe
    /// bridges, sized and spread at `scale` of the usual site. Random draws
    /// in the demo's order.
    static func facilities(on tile: MapOperationBriefingTile, at centre: SIMD2<Double>, base: Double, scale: Double,
                           random: inout SeededRandom) -> [MapOperationBriefingPart] {
        typealias F = M.Facility
        let u = tile.unit(scale: scale)
        var parts: [MapOperationBriefingPart] = [], spots: [SIMD2<Double>] = []
        let count = M.facilityCount + Int(random.next() * Double(M.facilityRandom)), turn = random.next() * .pi / 2
        func part(_ kind: MapOperationBriefingPart.Kind, _ at: SIMD2<Double>, _ rotation: Double, width: Double = 0, depth: Double = 0,
                  height: Double, radius: Double = 0, lift: Double = 0, windows: Bool = false) {
            parts.append(MapOperationBriefingPart(kind: kind, centre: at, base: base, rotation: rotation, lift: lift, width: width, depth: depth,
                                                  height: height, radius: radius, windows: windows))
        }
        var tries = 0
        while tries < M.facilityTries && spots.count < count {
            tries += 1
            let a = random.next() * 2 * .pi, reach = random.next().squareRoot() * tile.size * scale * M.facilitySpread
            let p = centre + SIMD2(cos(a), sin(a)) * reach
            // Far enough inside that no part hangs over the tile's edge (the demo asked only for land under the centre).
            if spots.contains(where: { simd_distance($0, p) < M.facilitySpacing * u }) || Double(tile.depth(at: p)) < M.facilityDepth * scale { continue }
            spots.append(p)
            let rotation = turn + (random.next() < 0.5 ? 0 : .pi / 2), kind = Int(random.next() * Double(M.facilityKinds))
            let c = cos(rotation), s = sin(rotation)
            func offset(_ x: Double, _ y: Double) -> SIMD2<Double> { p + SIMD2(x * c - y * s, x * s + y * c) }
            switch kind {
            case 0:
                let b = F.block, h = (b.height + random.next() * b.heightRandom) * u
                let w = (b.width + random.next() * b.widthRandom) * u, d = (b.depth + random.next() * b.depthRandom) * u
                part(.box, p, rotation, width: w, depth: d, height: h, windows: true)
                let roof = F.roofBox
                for _ in 0..<2 {
                    let x = (random.next() - 0.5) * roof.spreadX * u, y = (random.next() - 0.5) * roof.spreadY * u
                    part(.box, offset(x, y), rotation, width: roof.width * u, depth: roof.depth * u, height: roof.height * u, lift: h)
                }
            case 1:
                let hall = F.hall
                part(.box, p, rotation, width: hall.width * u, depth: hall.depth * u, height: hall.height * u, windows: true)
                part(.gable, p, rotation, width: hall.width * u, depth: hall.depth * u, height: hall.roof * u, lift: hall.height * u)
            case 2:
                let silo = F.silo, h = (silo.height + random.next() * silo.heightRandom) * u
                for m in -1...1 {
                    let at = offset(Double(m) * silo.spacing * u, 0)
                    part(.cylinder, at, rotation, height: h, radius: silo.radius * u)
                    part(.cylinder, at, rotation, height: silo.cap * u, radius: silo.capRadius * u, lift: h)
                }
                let walk = F.catwalk
                part(.box, p, rotation, width: walk.width * u, depth: walk.depth * u, height: walk.height * u, lift: h + silo.cap * u)
            case 3:
                let t = F.tower
                part(.box, p, rotation, width: t.base * u, depth: t.base * u, height: t.baseHeight * u, windows: true)
                part(.box, p, rotation, width: t.shaft * u, depth: t.shaft * u, height: t.shaftHeight * u, lift: t.baseHeight * u, windows: true)
                let deck = (t.baseHeight + t.shaftHeight) * u
                part(.box, p, rotation, width: t.deck * u, depth: t.deck * u, height: t.deckHeight * u, lift: deck)
                part(.box, p, rotation, width: t.mast * u, depth: t.mast * u, height: t.mastHeight * u, lift: deck + t.deckHeight * u)
            case 4:
                var z = 0.0
                for level in F.terraces {
                    part(.box, p, rotation, width: level.width * u, depth: level.depth * u, height: level.height * u, lift: z, windows: true)
                    z += level.height * u
                }
            default:
                let tank = F.tank
                for m in stride(from: -1, through: 1, by: 2) {
                    let at = offset(Double(m) * tank.spacing * u, 0)
                    part(.cylinder, at, rotation, height: tank.height * u, radius: tank.radius * u)
                    part(.cylinder, at, rotation, height: tank.cap * u, radius: tank.capRadius * u, lift: tank.height * u)
                }
            }
        }
        // Pipe bridges between neighbours.
        let pipe = F.pipe
        for m in 0..<min(M.pipes, max(0, spots.count - 1)) {
            let a = spots[m], b = spots[m + 1], length = simd_distance(a, b)
            guard length <= M.pipeReach * u else { continue }
            let rotation = atan2(b.y - a.y, b.x - a.x)
            part(.box, (a + b) / 2, rotation, width: length, depth: pipe.size * u, height: pipe.size * u, lift: pipe.lift * u)
            for end in [a, b] { part(.box, end, rotation, width: pipe.leg * u, depth: pipe.leg * u, height: pipe.lift * u) }
        }
        return parts
    }

    /// The distance from `p` to the segment `a`-`b`.
    static func distance(_ p: SIMD2<Double>, toSegment a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let t = min(1, max(0, simd_dot(p - a, b - a) / max(simd_length_squared(b - a), .leastNormalMagnitude)))
        return simd_distance(p, a + (b - a) * t)
    }

    /// `sides` points evenly round a circle, from east.
    static func circle(_ centre: SIMD2<Double>, radius: Double, sides: Int) -> [SIMD2<Double>] {
        (0..<sides).map { index -> SIMD2<Double> in
            let angle = Double(index) / Double(sides) * 2 * .pi
            return centre + SIMD2(cos(angle), sin(angle)) * radius
        }
    }

    /// A part's faces in world space (the demo's `partFaces`), each a
    /// polygon wound counter-clockwise seen from outside, its flags: a roof
    /// (`top`) or a side with window bands. `size` is the tile size `s`.
    static func faces(of part: MapOperationBriefingPart, size: Double) -> [(points: [SIMD3<Double>], top: Bool, windows: Bool)] {
        typealias F = M.Facility
        let z0 = part.base + part.lift, z1 = z0 + part.height, c = cos(part.rotation), s = sin(part.rotation)
        func at(_ a: Double, _ b: Double) -> SIMD2<Double> { part.centre + SIMD2(a * c - b * s, a * s + b * c) }
        func lifted(_ p: SIMD2<Double>, _ z: Double) -> SIMD3<Double> { SIMD3(p.x, p.y, z) }
        var faces: [(points: [SIMD3<Double>], top: Bool, windows: Bool)] = []
        let middle = SIMD3(part.centre.x, part.centre.y, (z0 + z1) / 2)
        // Wound outward: away from the part's middle.
        func add(_ points: [SIMD3<Double>], top: Bool = false, windows: Bool = false) {
            let normal = simd_cross(points[1] - points[0], points[2] - points[0])
            let centre = points.reduce(SIMD3<Double>(repeating: 0), +) / Double(points.count)
            let outward = top ? normal.z >= 0 : simd_dot(normal, centre - middle) >= 0
            faces.append((outward ? points : points.reversed(), top, windows))
        }
        // A part on the pad goes on below it as a foundation, so wherever the
        // ground under a corner dips below the pad the building still meets it.
        func foundation(_ ring: [SIMD2<Double>]) {
            guard part.lift == 0 else { return }
            let bottom = z0 - F.foundation * size
            for (index, a) in ring.enumerated() {
                let b = ring[(index + 1) % ring.count]
                add([lifted(a, bottom), lifted(b, bottom), lifted(b, z0), lifted(a, z0)])
            }
        }
        switch part.kind {
        case .cylinder:
            let sides = F.cylinderSides
            let ring = circle(part.centre, radius: part.radius, sides: sides)
            foundation(ring)
            for (index, a) in ring.enumerated() {
                let b = ring[(index + 1) % sides]
                add([lifted(a, z0), lifted(b, z0), lifted(b, z1), lifted(a, z1)])
            }
            add(ring.map { lifted($0, z1) }, top: true)
        case .gable:
            let w = part.width / 2, d = part.depth / 2
            let ring = [at(-w, -d), at(w, -d), at(w, d), at(-w, d)], ridgeA = at(-w, 0), ridgeB = at(w, 0)
            add([lifted(ring[0], z0), lifted(ring[1], z0), lifted(ridgeB, z1), lifted(ridgeA, z1)])
            add([lifted(ring[2], z0), lifted(ring[3], z0), lifted(ridgeA, z1), lifted(ridgeB, z1)])
            add([lifted(ring[1], z0), lifted(ring[2], z0), lifted(ridgeB, z1)])
            add([lifted(ring[3], z0), lifted(ring[0], z0), lifted(ridgeA, z1)])
        case .box:
            let w = part.width / 2, d = part.depth / 2
            let ring = [at(-w, -d), at(w, -d), at(w, d), at(-w, d)]
            foundation(ring)
            let windows = part.windows && part.height > F.windowRule * (part.width + part.depth)
            for index in 0..<4 {
                let a = ring[index], b = ring[(index + 1) % 4]
                add([lifted(a, z0), lifted(b, z0), lifted(b, z1), lifted(a, z1)], windows: windows)
            }
            add(ring.map { lifted($0, z1) }, top: true)
        }
        return faces
    }

    // MARK: Border loops and the floor

    /// The walls chained end to end into closed rims (the demo's `borderLoops` walk).
    static func chain(_ walls: [MapOperationBriefingWall]) -> [[Int]] {
        func key(_ p: SIMD2<Double>) -> SIMD2<Int64> { SIMD2(Int64((p.x * M.wallKey).rounded()), Int64((p.y * M.wallKey).rounded())) }
        var from: [SIMD2<Int64>: [Int]] = [:]
        for (index, wall) in walls.enumerated() { from[key(wall.a), default: []].append(index) }
        var used = Set<Int>(), loops: [[Int]] = []
        for start in walls.indices where !used.contains(start) {
            var sequence: [Int] = [], next: Int? = start
            while let index = next, !used.contains(index) {
                used.insert(index)
                sequence.append(index)
                next = from[key(walls[index].b)]?.first { !used.contains($0) }
            }
            if sequence.count >= 3 { loops.append(sequence) }
        }
        return loops
    }

    /// The border loops round one rim (D95): each line is where the distance
    /// to the rim's land equals its offset, so it runs round the land with
    /// that gap everywhere, as a curve round the hexagons' corners and across
    /// any inlet too narrow for it, never under the tile, and the lines never
    /// cross; lightly smoothed. Each point carries the land's height beside
    /// it, smoothed along the line, so the lines rise and fall with it.
    /// (Loops of a country's separate parts may still cross each other's land
    /// where those lie closer together than the offsets.)
    static func loop(_ tile: MapOperationBriefingTile, _ sequence: [Int], cellRadius: Double) -> MapOperationBriefingLoop {
        let rim = sequence.map { tile.walls[$0] }
        let offsets = (0..<M.loops).map { tile.thickness * (M.loopOffset - M.loopOffsetStep * Double($0)) }
        /// The nearest wall to `p`, where on it, and whether `p` is on the land.
        func nearest(_ p: SIMD2<Double>) -> (distance: Double, at: SIMD2<Double>, wall: Int, onLand: Bool) {
            var found = (distance: Double.greatestFiniteMagnitude, at: p, wall: 0, onLand: false)
            for (index, wall) in rim.enumerated() {
                let d = wall.b - wall.a, t = min(1, max(0, simd_dot(p - wall.a, d) / max(simd_length_squared(d), .leastNormalMagnitude)))
                let at = wall.a + d * t, distance = simd_distance(p, at)
                if distance < found.distance { found = (distance, at, index, found.onLand) }
                if (wall.a.y > p.y) != (wall.b.y > p.y), p.x < d.x * (p.y - wall.a.y) / d.y + wall.a.x { found.onLand.toggle() }
            }
            return found
        }
        // The distance to the land (negative on it) on a grid round the rim,
        // `loopGridStep` of the innermost offset apart.
        let step = offsets[offsets.count - 1] * M.loopGridStep, reach = offsets[0] + 2 * step
        var low = rim[0].a, high = rim[0].a
        for wall in rim { low = simd_min(low, wall.a); high = simd_max(high, wall.a) }
        let corner = low - SIMD2(repeating: reach)
        let columns = Int(((high.x - low.x + 2 * reach) / step).rounded(.up)) + 1, rows = Int(((high.y - low.y + 2 * reach) / step).rounded(.up)) + 1
        var field = [Double](repeating: 0, count: columns * rows)
        for j in 0..<rows { for i in 0..<columns {
            let found = nearest(corner + SIMD2(Double(i), Double(j)) * step)
            field[j * columns + i] = found.onLand ? -found.distance : found.distance
        } }
        /// The line at `level` (marching squares): each crossed grid edge is a
        /// point, chained cell to cell; the longest closed chain (a pocket
        /// inside a deep inlet is left out).
        func line(at level: Double) -> [SIMD2<Double>] {
            func value(_ i: Int, _ j: Int) -> Double { field[j * columns + i] - level }
            // Edge ids: 2 x grid point for the edge east of it, plus 1 for the one south of it.
            func crossing(_ edge: Int) -> SIMD2<Double> {
                let k = edge / 2, i = k % columns, j = k / columns, (i2, j2) = edge % 2 == 0 ? (i + 1, j) : (i, j + 1)
                let a = value(i, j), b = value(i2, j2), t = a / (a - b)
                return corner + (SIMD2(Double(i), Double(j)) + SIMD2(Double(i2 - i), Double(j2 - j)) * t) * step
            }
            var links: [Int: [Int]] = [:]
            for j in 0..<(rows - 1) { for i in 0..<(columns - 1) {
                let north = 2 * (j * columns + i), south = 2 * ((j + 1) * columns + i), west = 2 * (j * columns + i) + 1, east = 2 * (j * columns + i + 1) + 1
                let a = value(i, j) > 0, b = value(i + 1, j) > 0, c = value(i + 1, j + 1) > 0, d = value(i, j + 1) > 0
                var cut: [Int] = []
                if a != b { cut.append(north) }
                if b != c { cut.append(east) }
                if c != d { cut.append(south) }
                if d != a { cut.append(west) }
                var pairs: [(Int, Int)] = []
                if cut.count == 2 { pairs = [(cut[0], cut[1])] }
                if cut.count == 4 {
                    // A saddle: the cell's middle decides which corners join.
                    let middle = (value(i, j) + value(i + 1, j) + value(i + 1, j + 1) + value(i, j + 1)) / 4 > 0
                    pairs = middle == a ? [(north, east), (south, west)] : [(north, west), (east, south)]
                }
                for (x, y) in pairs { links[x, default: []].append(y); links[y, default: []].append(x) }
            } }
            var used = Set<Int>(), best: [Int] = []
            for start in links.keys.sorted() where !used.contains(start) {
                var chain = [start], previous = -1, at = start
                used.insert(start)
                while let next = links[at]?.first(where: { $0 != previous && !used.contains($0) }) {
                    chain.append(next); used.insert(next); previous = at; at = next
                }
                if chain.count > best.count { best = chain }
            }
            return best.map(crossing)
        }
        func smoothed(_ values: [SIMD2<Double>], reach k: Int) -> [SIMD2<Double>] {
            let n = values.count
            guard k > 0, n > 2 * k else { return values }
            var current = values
            for _ in 0..<M.loopSmoothingPasses {
                current = (0..<n).map { j in
                    var sum = SIMD2<Double>(repeating: 0)
                    for d in -k...k { sum += current[(j + d + n) % n] }
                    return sum / Double(2 * k + 1)
                }
            }
            return current
        }
        let lines = offsets.map { offset -> [(point: SIMD2<Double>, height: Double)] in
            let points = smoothed(line(at: offset), reach: M.loopSmoothing)
            // The land's height beside each point: at its nearest wall, or `loopInland` cell radii inland from it.
            let heights = points.map { p -> SIMD2<Double> in
                let found = nearest(p), inland = found.at - rim[found.wall].normal * cellRadius * M.loopInland
                return SIMD2(max(tile.height(found.at), tile.height(inland) * M.loopInlandShare), 0)
            }
            // Smoothed over about `loopHeightSmoothing` walls' worth of points.
            let along = smoothed(heights, reach: Int((Double(M.loopHeightSmoothing * points.count) / Double(max(1, rim.count))).rounded()))
            return zip(points, along).map { ($0, $1.x) }
        }
        return MapOperationBriefingLoop(lines: lines)
    }

    /// Floor contours around the tile (the demo's `floorContours`): iso-lines
    /// of a soft noise field as loose segments, two points each.
    static func floorContours(_ tile: MapOperationBriefingTile, random: inout SeededRandom) -> [SIMD2<Double>] {
        let scales = M.contourScales, n = M.contourSteps, reach = tile.size * M.contourExtent
        let step = reach * 2 / Double(n), corner = tile.centre - SIMD2(repeating: reach), seed = random.next() * scales.seedRange
        let noise = MapOperationBriefingNoise.value
        var field = [Double](repeating: 0, count: (n + 1) * (n + 1))
        for j in 0...n { for i in 0...n {
            let x = Double(i), y = Double(j)
            field[j * (n + 1) + i] = noise(x / scales.coarse + seed, y / scales.coarse) * scales.coarseWeight
                + noise(x / scales.fine + seed, y / scales.fine + scales.fineShift) * (1 - scales.coarseWeight)
        } }
        var segments: [SIMD2<Double>] = []
        for level in M.contourLevels { for j in 0..<n { for i in 0..<n {
            let a = field[j * (n + 1) + i], b = field[j * (n + 1) + i + 1], c = field[(j + 1) * (n + 1) + i + 1], d = field[(j + 1) * (n + 1) + i]
            var found: [SIMD2<Double>] = []
            func edge(_ p: Double, _ q: Double, _ from: SIMD2<Double>, _ to: SIMD2<Double>) {
                guard (p < level) != (q < level) else { return }
                found.append(corner + (from + (to - from) * ((level - p) / (q - p))) * step)
            }
            let x = Double(i), y = Double(j)
            edge(a, b, SIMD2(x, y), SIMD2(x + 1, y)); edge(b, c, SIMD2(x + 1, y), SIMD2(x + 1, y + 1))
            edge(d, c, SIMD2(x, y + 1), SIMD2(x + 1, y + 1)); edge(a, d, SIMD2(x, y), SIMD2(x, y + 1))
            if found.count >= 2 { segments += [found[0], found[1]] }
        } } }
        return segments
    }

    // MARK: GPU buffers

    /// The white model's grey for a value (the demo's `GREY`), and its wall's dark stop (`GREYD`).
    static func grey(_ value: Double, alpha: CGFloat = 1) -> UInt32 {
        let v = Int(min(max(value, 0), 255)), tint = P.modelTint
        return rgb(v, min(255, v + tint.green), min(255, v + tint.blue), alpha)
    }
    static func darkGrey(_ value: Double) -> UInt32 {
        let v = Int(darkValue(value))
        return rgb(v, v, v + P.wallDark.blue, 1)
    }
    /// A land triangle's grey value: lit by its slope, with a faint stripe
    /// on every other height band, in steps of four.
    static func landValue(_ a: SIMD3<Double>, _ b: SIMD3<Double>, _ c: SIMD3<Double>, tile: MapOperationBriefingTile) -> Double {
        var normal = simd_cross(b - a, c - a)
        if normal.z < 0 { normal = -normal }
        let lit = max(0, simd_dot(normal, light) / max(simd_length(normal), 1e-12))
        let stripe = Int(floor((a.z + b.z + c.z) / 3 / (tile.size * M.band))) % 2 != 0 ? P.landBand : 0
        let value = min(max(P.landBase + P.landLight * lit + stripe, 0), P.landMaximum).rounded()
        return Double(Int(value) & ~3)
    }
    /// The grey value of a wall's dark stop under a rim of `value`.
    static func darkValue(_ value: Double) -> Double { Double(Int(Double(Int(min(max(value, 0), 255))) * P.wallDark.share)) }
    /// A wall's grey value at its rim, lit by the way it faces.
    static func wallValue(_ normal: SIMD2<Double>) -> Double {
        let light = self.light
        return (P.wallBase + P.wallLight * max(0, normal.x * light.x + normal.y * light.y + P.wallLift)).rounded()
    }
    /// A wall cut as its hexagon's side is (`pieces` of it), so its top meets the land's edge exactly.
    static func pieces(_ wall: MapOperationBriefingWall, _ pieces: Int) -> [MapOperationBriefingWall] {
        let along = (0...pieces).map { wall.a + (wall.b - wall.a) * (Double($0) / Double(pieces)) }
        return (0..<pieces).map { MapOperationBriefingWall(a: along[$0], b: along[$0 + 1], normal: wall.normal) }
    }
    private static func rgb(_ r: Int, _ g: Int, _ b: Int, _ alpha: CGFloat) -> UInt32 {
        HUDMetalShaders.packed(HUDColor.rgb(UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b), alpha))
    }
    static var light: SIMD3<Double> { simd_normalize(M.light) }
    /// The demo's `tint`: the colour `amount` toward white at `alpha`.
    static func tint(_ colour: CGColor, _ amount: CGFloat, _ alpha: CGFloat) -> CGColor {
        HUDTheme.mixed(colour, HUDColor.white(1), amount).copy(alpha: alpha) ?? colour
    }

    private static func scene(_ layout: MapOperationBriefingLayout, input: MapOperationBriefingInput, programs: MapOperationBriefingPrograms,
                              isCancelled: () -> Bool) -> MapOperationBriefingScene? {
        let device = programs.device, tile = layout.tile
        func vertex(_ p: SIMD3<Double>, _ colour: UInt32) -> Shaders.ModelVertex {
            Shaders.ModelVertex(x: Float(p.x), y: Float(p.y), z: Float(p.z), colour: colour)
        }
        let heights = layout.heights
        func lifted(_ index: Int32) -> SIMD3<Double> { let p = tile.points[Int(index)]; return SIMD3(p.x, p.y, heights[Int(index)]) }

        // Land: flat triangles lit by their slope, with faint height stripes.
        var terrain: [Shaders.ModelVertex] = []
        terrain.reserveCapacity(tile.triangles.count)
        for t in stride(from: 0, to: tile.triangles.count, by: 3) {
            let a = lifted(tile.triangles[t]), b = lifted(tile.triangles[t + 1]), c = lifted(tile.triangles[t + 2])
            let shade = grey(landValue(a, b, c, tile: tile))
            terrain += [vertex(a, shade), vertex(b, shade), vertex(c, shade)]
        }
        // Walls: white at the rim, fading through their dark stop into the floor.
        var walls: [Shaders.ModelVertex] = []
        let floor = tile.floor, stop = Double(P.wallDarkStop)
        let cuts = max(1, tile.subdivision)
        for whole in tile.walls {
            for wall in pieces(whole, cuts) {
                let value = wallValue(wall.normal)
                let top = grey(value), dark = darkGrey(value), bottom = HUDMetalShaders.packed(P.floor)
                let za = tile.height(wall.a), zb = tile.height(wall.b)
                let a0 = SIMD3(wall.a.x, wall.a.y, za), b0 = SIMD3(wall.b.x, wall.b.y, zb)
                let a1 = SIMD3(wall.a.x, wall.a.y, za + (floor - za) * stop), b1 = SIMD3(wall.b.x, wall.b.y, zb + (floor - zb) * stop)
                let a2 = SIMD3(wall.a.x, wall.a.y, floor), b2 = SIMD3(wall.b.x, wall.b.y, floor)
                // Counter-clockwise seen from outside: the normal points along the wall's.
                let outward = simd_dot(simd_cross(b0 - a0, a1 - a0), SIMD3(wall.normal.x, wall.normal.y, 0)) >= 0
                for (upper, lower) in [((a0, b0, top), (a1, b1, dark)), ((a1, b1, dark), (a2, b2, bottom))] {
                    let quad = [vertex(upper.0, upper.2), vertex(upper.1, upper.2), vertex(lower.1, lower.2),
                                vertex(upper.0, upper.2), vertex(lower.1, lower.2), vertex(lower.0, lower.2)]
                    walls += outward ? quad : quad.reversed()
                }
            }
        }
        guard !isCancelled(), let terrainDraw = MapOperationBriefingScene.draw(terrain, device: device),
              let wallDraw = MapOperationBriefingScene.draw(walls, device: device) else { return nil }

        // The tile's lines: the rim (each wall's top edge) and the border loops.
        var linePoints: [HUDMetalShaders.LinePoint] = [], runs: [HUDMetalShaders.LineRun] = []
        func run(_ points: [SIMD3<Double>], colour: CGColor, width: Float, closed: Bool = true) {
            guard points.count >= 2 else { return }
            let start = linePoints.count
            for p in points { linePoints.append(HUDMetalShaders.LinePoint(x: Float(p.x), y: Float(p.y), z: Float(p.z), along: 0)) }
            runs.append(HUDMetalShaders.LineRun(start: UInt32(start), count: UInt32(points.count), closed: closed ? 1 : 0,
                                        colour: HUDMetalShaders.packed(colour), width: width, dashOn: 0, dashOff: 0))
        }
        for rim in layout.rims {
            run(rim.flatMap { pieces(tile.walls[$0], cuts).map { SIMD3($0.a.x, $0.a.y, tile.height($0.a)) } }, colour: P.rim, width: M.rimWidth)
        }
        for index in 0..<M.loops {
            let i = Double(index), t = tile.thickness
            let drop = t * (M.loopDrop + M.loopDropStep * i), damping = 1 - M.loopDamping * i
            let first = index == 0
            let colour = tint(input.colour, first ? P.loopTint : P.loopTintOthers,
                              (first ? P.loopAlpha : P.loopAlphaOthers) * (1 - CGFloat(index) / P.loopFade))
            for loop in layout.loops {
                run(loop.lines[index].map { SIMD3($0.point.x, $0.point.y, $0.height * damping - drop) },
                    colour: colour, width: first ? M.loopWidths.first : M.loopWidths.others)
            }
        }
        // The floor: contours as loose segments, dots on a disc.
        let contourPoints: [HUDMetalShaders.LinePoint] = layout.contours.map {
            HUDMetalShaders.LinePoint(x: Float($0.x), y: Float($0.y), z: Float(floor), along: 0)
        }
        let contourRun = HUDMetalShaders.LineRun(start: 0, count: UInt32(contourPoints.count), closed: 0,
                                         colour: HUDMetalShaders.packed(input.contour.copy(alpha: P.contourAlpha) ?? input.contour),
                                         width: M.contourWidth, dashOn: 0, dashOff: 0, pairs: 1)
        var dots: [Float] = []
        let spacing = tile.size * M.dotSpacing, rings = M.dotRings
        for j in -rings...rings { for i in -rings...rings where i * i + j * j <= rings * rings {
            dots += [Float(tile.centre.x + Double(i) * spacing), Float(tile.centre.y + Double(j) * spacing), Float(floor)]
        } }
        guard !isCancelled(), let tileLinePoints = HUDMetalFrames.buffer(linePoints, device: device),
              let dotBuffer = HUDMetalFrames.buffer(dots, device: device) else { return nil }
        let floorLines = HUDMetalFrames.buffer(contourPoints, device: device)
            .map { MapOperationBriefingScene.Lines(points: $0, runs: [contourRun]) }
        let dotStyle = Shaders.DotStyle(colour: HUDMetalShaders.packed(P.dots), worldSize: Float(tile.size * M.dotSize),
                                        minimum: M.dotPixels.lowerBound, maximum: M.dotPixels.upperBound)

        // The sites.
        var sites: [MapOperationBriefingScene.Site] = []
        var top = heights.max() ?? 0
        for shot in layout.shots {
            guard !isCancelled(), let site = site(shot, tile: tile, input: input, programs: programs) else { return nil }
            sites.append(site)
            top = max(top, shot.base + shot.top)
        }

        let reach = tile.thickness * M.loopOffset
        // The text (part C): its layouts and the glyph atlas, mipmapped on the GPU; a briefing always has its words.
        // It is the longest step and comes before the targets and the mask: a skip or a close during it stops
        // the build at its next check (after the title, the timer or a task), and a dropped scene never makes them.
        // The atlas's pixels are uploaded and let go here; the scene keeps only the texture.
        guard !isCancelled(), let made = MapOperationBriefingScript.make(layout, input: input, isCancelled: isCancelled), !isCancelled(),
              let atlas = MapOperationBriefingPicture.texture(made.atlas, width: made.script.atlasSide, height: made.script.atlasSide, mipmapped: true,
                                                              device: device, queue: programs.queue),
              !isCancelled(), let targets = MapOperationBriefingTargets(device: device, side: input.side),
              let mask = revealMask(side: input.side, device: device) else { return nil }
        let box = MapOperationBriefingScene.Box(minimum: SIMD3(Float(tile.origin.x - reach), Float(tile.origin.y - reach), Float(floor)),
                                                maximum: SIMD3(Float(tile.origin.x + tile.extent.x + reach), Float(tile.origin.y + tile.extent.y + reach),
                                                               Float(top))).including(made.script.reach)
        return MapOperationBriefingScene(targets: targets, box: box, models: [terrainDraw, wallDraw],
                                         floorLines: floorLines,
                                         tileLines: MapOperationBriefingScene.Lines(points: tileLinePoints, runs: runs),
                                         dots: MapOperationBriefingScene.Dots(centres: MapOperationBriefingScene.Draw(buffer: dotBuffer, count: dots.count / 3),
                                                                             style: dotStyle),
                                         atlas: atlas, layout: layout, sites: sites, reveal: mask, script: made.script)
    }

    /// A site's GPU pieces: its buildings, window bands, tinted pad with its
    /// dashed rim, and its shadows as one picture.
    private static func site(_ shot: MapOperationBriefingShot, tile: MapOperationBriefingTile, input: MapOperationBriefingInput,
                             programs: MapOperationBriefingPrograms) -> MapOperationBriefingScene.Site? {
        typealias F = M.Facility
        let device = programs.device, light = self.light
        func vertex(_ p: SIMD3<Double>, _ colour: UInt32) -> Shaders.ModelVertex {
            Shaders.ModelVertex(x: Float(p.x), y: Float(p.y), z: Float(p.z), colour: colour)
        }
        func fan(_ polygon: [SIMD3<Double>], _ colour: UInt32) -> [Shaders.ModelVertex] {
            (1..<(polygon.count - 1)).flatMap { [vertex(polygon[0], colour), vertex(polygon[$0], colour), vertex(polygon[$0 + 1], colour)] }
        }
        var buildings: [Shaders.ModelVertex] = [], windows: [Shaders.ModelVertex] = []
        let windowColour = HUDMetalShaders.packed(P.windows)
        for part in shot.parts {
            for face in faces(of: part, size: tile.size) {
                let normal = simd_normalize(simd_cross(face.points[1] - face.points[0], face.points[2] - face.points[0]))
                let lit = abs(simd_dot(normal, light))
                buildings += fan(face.points, grey(face.top ? P.roofGrey : (P.sideBase + P.sideLight * lit).rounded()))
                guard face.windows, face.points.count == 4 else { continue }
                let a = face.points[0], b = face.points[1], d = face.points[3]
                for rows in F.bands {
                    func at(_ s0: Double, _ s1: Double) -> SIMD3<Double> {
                        SIMD3(a.x + (b.x - a.x) * s0, a.y + (b.y - a.y) * s0, a.z + (d.z - a.z) * s1)
                    }
                    let span = F.bandSpan
                    windows += fan([at(span.lowerBound, rows.lowerBound), at(span.upperBound, rows.lowerBound),
                                    at(span.upperBound, rows.upperBound), at(span.lowerBound, rows.upperBound)], windowColour)
                }
            }
        }
        // The pad: a tinted disc and its dashed rim at the pad's height.
        let segments = M.padSegments
        let ring = (0..<segments).map { k -> SIMD3<Double> in
            let a = Double(k) / Double(segments) * 2 * .pi
            return SIMD3(shot.centre.x + cos(a) * shot.radius, shot.centre.y + sin(a) * shot.radius, shot.base)
        }
        let padColour = HUDMetalShaders.packed(tint(input.colour, P.padTint, P.padFill))
        let pad = fan(ring, padColour)
        var along: Float = 0
        var rimPoints: [HUDMetalShaders.LinePoint] = []
        for (index, p) in ring.enumerated() {
            if index > 0 { along += Float(simd_distance(p, ring[index - 1])) }
            rimPoints.append(HUDMetalShaders.LinePoint(x: Float(p.x), y: Float(p.y), z: Float(p.z), along: along))
        }
        // The dash is demo px seen from the shot's own camera.
        let perPixel = Float(shot.camera.distance / Double(M.focal))
        let rimRun = HUDMetalShaders.LineRun(start: 0, count: UInt32(rimPoints.count), closed: 1,
                                     colour: HUDMetalShaders.packed(tint(input.colour, P.padTint, P.padRim)), width: M.padRimWidth,
                                     dashOn: Float(M.padDash.on) * perPixel, dashOff: Float(M.padDash.off) * perPixel)
        guard let buildingDraw = MapOperationBriefingScene.draw(buildings, device: device),
              let padDraw = MapOperationBriefingScene.draw(pad, device: device),
              let rimBuffer = HUDMetalFrames.buffer(rimPoints, device: device) else { return nil }
        return MapOperationBriefingScene.Site(buildings: buildingDraw, windows: MapOperationBriefingScene.draw(windows, device: device), pad: padDraw,
                                              rim: MapOperationBriefingScene.Lines(points: rimBuffer, runs: [rimRun]),
                                              shadow: shadow(shot, programs: programs))
    }

    /// The site's shadows as one picture (section 2): each grounded part's
    /// base, its cast shape and the sides between them (the demo's `G.sh`),
    /// filled with the nonzero rule so overlaps darken once, drawn as one
    /// decal quad at the pad's height.
    static func shadowPolygons(_ shot: MapOperationBriefingShot) -> [[SIMD2<Double>]] {
        typealias F = M.Facility
        let light = self.light, shift = SIMD2(-light.x / light.z, -light.y / light.z)
        var polygons: [[SIMD2<Double>]] = []
        for part in shot.parts where part.lift == 0 || (part.kind == .box && part.width > part.depth * F.thinRatio) {
            let ring: [SIMD2<Double>]
            if part.kind == .cylinder {
                ring = circle(part.centre, radius: part.radius, sides: F.shadowSides)
            } else {
                let c = cos(part.rotation), s = sin(part.rotation), w = part.width / 2, d = part.depth / 2
                ring = [(-1.0, -1.0), (1, -1), (1, 1), (-1, 1)].map { a, b in part.centre + SIMD2(a * w * c - b * d * s, a * w * s + b * d * c) }
            }
            let cast = ring.map { $0 + shift * part.top }
            polygons.append(ring)
            polygons.append(cast)
            for index in ring.indices {
                let next = (index + 1) % ring.count
                polygons.append([ring[index], ring[next], cast[next], cast[index]])
            }
        }
        return polygons
    }

    private static func shadow(_ shot: MapOperationBriefingShot, programs: MapOperationBriefingPrograms) -> MapOperationBriefingScene.Picture? {
        let polygons = shadowPolygons(shot)
        guard !polygons.isEmpty else { return nil }
        let reach = polygons.joined().reduce(shot.radius) { max($0, abs($1.x - shot.centre.x), abs($1.y - shot.centre.y)) }
        let half = reach * (1 + 2 / Double(M.pictureSide)), side = M.pictureSide, corner = shot.centre - SIMD2(repeating: half)
        let scale = Double(side) / (2 * half)
        let pixels = MapOperationBriefingPicture.coverage(of: polygons.map { $0.map { CGPoint(x: ($0.x - corner.x) * scale, y: ($0.y - corner.y) * scale) } },
                                                          side: side)
        guard let texture = MapOperationBriefingPicture.texture(pixels, width: side, height: side, mipmapped: true,
                                                                device: programs.device, queue: programs.queue) else { return nil }
        let z = Float(shot.base), x0 = Float(corner.x), y0 = Float(corner.y), x1 = Float(corner.x + 2 * half), y1 = Float(corner.y + 2 * half)
        let quad = [Shaders.PictureVertex(x: x0, y: y0, z: z, u: 0, v: 0), Shaders.PictureVertex(x: x1, y: y0, z: z, u: 1, v: 0),
                    Shaders.PictureVertex(x: x1, y: y1, z: z, u: 1, v: 1), Shaders.PictureVertex(x: x0, y: y0, z: z, u: 0, v: 0),
                    Shaders.PictureVertex(x: x1, y: y1, z: z, u: 1, v: 1), Shaders.PictureVertex(x: x0, y: y1, z: z, u: 0, v: 1)]
        guard let draw = MapOperationBriefingScene.draw(quad, device: programs.device) else { return nil }
        return MapOperationBriefingScene.Picture(texture: texture, quad: draw, colour: HUDMetalShaders.packed(P.shadow))
    }

    /// The block reveal's random values (the demo's `mulberry(77)` sequence,
    /// two per block of the drawable) and its block size in device px.
    static func revealMask(side: Int, device: MTLDevice) -> MapOperationBriefingScene.RevealMask? {
        let block = max(M.revealMinimumBlock, Int((M.revealBlock * CGFloat(side) / MapOperationMetric.demoDisc).rounded()))
        let columns = (side + block - 1) / block, count = columns * columns * 2
        var random = SeededRandom(seed: M.revealSeed)
        let values = (0..<count).map { _ in Float(random.next()) }
        guard let buffer = HUDMetalFrames.buffer(values, device: device) else { return nil }
        return MapOperationBriefingScene.RevealMask(values: buffer, count: count, columns: columns, block: block)
    }
}
