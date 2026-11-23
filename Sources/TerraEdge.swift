import CoreGraphics
import Foundation

/// The Terra map's edge (DESIGN §5 "Map edge"; the demo's `buildRim`): beyond
/// the surveyed world the floor is a square grid on black, and the map is cut
/// along it in steps, with loose black and grey squares along the cut and a
/// few grey ones just outside; grid lines lie on everything that is not open
/// map and fade out outward. Worked out once with the Terra data
/// (`TerraSurfaceData`), from the cells and Aegir's oval, with the demo's
/// noise and hash (`MapOperationBriefingNoise`), so every open shows the same
/// edge as the demo. The open map's box and the room round each square are
/// the camera's limit (`TerraProjection.constrained`); the picture is painted once
/// on the maps' paint worker (`paint`) and shown on the tilted plane by
/// `TerraSurface`.
struct TerraEdge {
    typealias E = MapOperationMetric.Edge

    enum Square: UInt8 {
        /// Off the map: the floor and its grid.
        case outside
        /// On the map.
        case open
        /// A loose black step along the cut, inside the open box.
        case black
        /// A grey step: the map under the floor at `Edge.greyFloor`.
        case grey
    }

    /// The world point of square (0, 0)'s top left corner, and the grid's size.
    let origin: CGPoint
    let columns: Int, rows: Int
    /// Row by row.
    let squares: [Square]
    /// Squares from the nearest open square (0 on one, 4-neighbour steps).
    let outward: [Int16]
    /// The open squares' box: the camera's limit.
    let openBounds: CGRect
    /// Each square's reach, at its centre. A square's room is how far its
    /// centre lies from the nearest square that is not open (on an open
    /// square), or less how far from the nearest open one (on the others),
    /// in world units with y divided by `TerraProjection.panAspect`, so the
    /// camera's pan margins fit round a centre whose room is at least their
    /// width. The reach is the most room a way from the open box's centre
    /// keeps all the way to the square (never more than its own room), so
    /// every place with at least some reach joins the middle by a way that
    /// has at least that much. Read between centres by `reach(at:)`.
    let reach: [Float]
    /// The places the camera must be able to get to: the open box's centre
    /// (where the box clamp keeps a camera too wide to move), the overview
    /// camera's centre (the first open), and each sector's box centre (a
    /// fly-to's frame) and centroid (a reopen and Esc out of a country).
    /// The limit never asks for more room than each has where the box clamp
    /// puts it (`roomyCentre`).
    let places: [CGPoint]
    /// The picture's world rect: the open box with `Edge.pictureSquares` around it.
    let pictureRect: CGRect

    init(map: TerraMap) {
        let q = E.square, size = map.worldSize
        origin = CGPoint(x: -CGFloat(E.gridPadding) * q, y: -CGFloat(E.gridPadding) * q)
        columns = Int((size.width / q).rounded(.up)) + E.gridPadding * 2
        rows = Int((size.height / q).rounded(.up)) + E.gridPadding * 2
        let columns = columns, rows = rows, origin = origin, count = columns * rows

        // Each square's distance to the nearest cell, then to Aegir's grown
        // oval (wide enough to join the open sea to the coast); stored in
        // single precision, as the demo's. The cells' are compared squared.
        func near(_ centre: CGPoint, _ radius: CGFloat, _ body: (Int, CGFloat, CGFloat) -> Void) {
            let column = Int(floor((centre.x - origin.x) / q)), row = Int(floor((centre.y - origin.y) / q))
            let reach = E.searchSquares + Int((radius / q).rounded(.up))
            for j in stride(from: max(0, row - reach), through: min(rows - 1, row + reach), by: 1) {
                for i in stride(from: max(0, column - reach), through: min(columns - 1, column + reach), by: 1) {
                    body(j * columns + i, origin.x + (CGFloat(i) + 0.5) * q - centre.x, origin.y + (CGFloat(j) + 0.5) * q - centre.y)
                }
            }
        }
        var nearest = [CGFloat](repeating: .infinity, count: count)
        for cell in map.cells {
            near(cell.position, 0) { k, dx, dy in nearest[k] = min(nearest[k], dx * dx + dy * dy) }
        }
        var distance = nearest.map { $0.isFinite ? Float($0.squareRoot()) : 1e9 }
        for sector in map.sectors where sector.kind == .sea {
            guard let oval = sector.oval else { continue }
            let radius = oval.radii.width + E.seaReach
            near(oval.centre, radius) { k, dx, dy in
                let d = Double(hypot(dx, dy) - radius)
                if d < Double(distance[k]) { distance[k] = Float(d) }
            }
        }

        // Open: inside the world, within the noisy reach.
        var squares = [Square](repeating: .outside, count: count)
        for j in 0..<rows {
            for i in 0..<columns {
                let x = origin.x + CGFloat(i) * q, y = origin.y + CGFloat(j) * q
                guard x >= 0, y >= 0, x + q <= size.width, y + q <= size.height else { continue }
                let reach = Double(q) * (E.reachBase + E.reachNoise * MapOperationBriefingNoise.value(Double(i) / E.noiseScale, Double(j) / E.noiseScale))
                if Double(distance[j * columns + i]) < reach { squares[j * columns + i] = .open }
            }
        }
        func forEachNeighbour(_ k: Int, _ body: (Int) -> Void) {
            let i = k % columns, j = k / columns
            if i > 0 { body(k - 1) }
            if i < columns - 1 { body(k + 1) }
            if j > 0 { body(k - columns) }
            if j < rows - 1 { body(k + columns) }
        }

        // No holes inside: bays and inner seas stay on the map.
        var seen = [Bool](repeating: false, count: count), stack: [Int] = []
        for i in 0..<columns { stack.append(i); stack.append((rows - 1) * columns + i) }
        for j in 0..<rows { stack.append(j * columns); stack.append(j * columns + columns - 1) }
        while let k = stack.popLast() {
            guard !seen[k], squares[k] == .outside else { continue }
            seen[k] = true
            forEachNeighbour(k) { stack.append($0) }
        }
        for k in 0..<count where squares[k] == .outside && !seen[k] { squares[k] = .open }

        /// Squares from the nearest square matching `source` (a breadth-first walk).
        func steps(from source: (Square) -> Bool) -> [Int16] {
            var result = [Int16](repeating: .max, count: count), queue: [Int] = []
            for k in 0..<count where source(squares[k]) { result[k] = 0; queue.append(k) }
            var head = 0
            while head < queue.count {
                let k = queue[head]; head += 1
                forEachNeighbour(k) { n in if result[n] > result[k] + 1 { result[n] = result[k] + 1; queue.append(n) } }
            }
            return result
        }

        // The loose steps along the cut, one and two squares in.
        let depth = steps { $0 == .outside }
        for k in 0..<count where squares[k] == .open {
            let draw = MapOperationBriefingNoise.hash(Int32(truncatingIfNeeded: k), E.stepSeed)
            switch depth[k] {
            case 1 where draw < E.firstBlack: squares[k] = .black
            case 1 where draw < E.firstGrey: squares[k] = .grey
            case 2 where draw < E.secondBlack: squares[k] = .black
            case 2 where draw < E.secondGrey: squares[k] = .grey
            default: break
            }
        }

        // Outward from the open map, for the grid's fade; a few grey squares just outside.
        let outward = steps { $0 == .open }
        for k in 0..<count where squares[k] == .outside && outward[k] == 1
            && MapOperationBriefingNoise.hash(Int32(truncatingIfNeeded: k), E.outsideSeed) < E.outsideGrey {
            squares[k] = .grey
        }
        self.squares = squares
        self.outward = outward
        var box = CGRect.null
        for k in 0..<count where squares[k] == .open {
            box = box.union(CGRect(x: origin.x + CGFloat(k % columns) * q, y: origin.y + CGFloat(k / columns) * q, width: q, height: q))
        }
        openBounds = box

        // The room: the nearest point of the squares on the other side that
        // touch it (any square farther off lies behind one of them).
        let aspect = TerraProjection.panAspect
        var shore: [CGRect] = [], coast: [CGRect] = []
        for k in 0..<count {
            let i = k % columns, j = k / columns, isOpen = squares[k] == .open
            var touches = false
            for nj in max(0, j - 1)...min(rows - 1, j + 1) {
                for ni in max(0, i - 1)...min(columns - 1, i + 1) where (squares[nj * columns + ni] == .open) != isOpen { touches = true }
            }
            guard touches else { continue }
            let rect = CGRect(x: origin.x + CGFloat(i) * q, y: origin.y + CGFloat(j) * q, width: q, height: q)
            if isOpen { coast.append(rect) } else { shore.append(rect) }
        }
        var room = [Float](repeating: 0, count: count)
        for k in 0..<count {
            let x = origin.x + (CGFloat(k % columns) + 0.5) * q, y = origin.y + (CGFloat(k / columns) + 0.5) * q
            let isOpen = squares[k] == .open
            var nearest = CGFloat.infinity
            for rect in isOpen ? shore : coast {
                let dx = max(rect.minX - x, 0, x - rect.maxX), dy = max(rect.minY - y, 0, y - rect.maxY) / aspect
                nearest = min(nearest, dx * dx + dy * dy)
            }
            room[k] = nearest.isFinite ? Float(isOpen ? nearest.squareRoot() : -nearest.squareRoot()) : 0
        }
        // The reach: out from the middle's square over each square's four
        // neighbours, keeping the least room met, until nothing gains.
        var reach = [Float](repeating: -.greatestFiniteMagnitude, count: count)
        if !box.isNull {
            let middle = Int(floor((box.midY - origin.y) / q)) * columns + Int(floor((box.midX - origin.x) / q))
            reach[middle] = room[middle]
        }
        var gained = true
        while gained {
            gained = false
            for k in 0..<count {
                var best = reach[k]
                if k % columns > 0 { best = max(best, min(reach[k - 1], room[k])) }
                if k >= columns { best = max(best, min(reach[k - columns], room[k])) }
                if best > reach[k] { reach[k] = best; gained = true }
            }
            for k in stride(from: count - 1, through: 0, by: -1) {
                var best = reach[k]
                if k % columns < columns - 1 { best = max(best, min(reach[k + 1], room[k])) }
                if k < count - columns { best = max(best, min(reach[k + columns], room[k])) }
                if best > reach[k] { reach[k] = best; gained = true }
            }
        }
        self.reach = reach
        places = (box.isNull ? [] : [CGPoint(x: box.midX, y: box.midY), MapOperationMetric.Camera.overview])
            + map.sectors.flatMap { [CGPoint(x: $0.bounds.midX, y: $0.bounds.midY), $0.centroid] }
        pictureRect = box.insetBy(dx: -CGFloat(E.pictureSquares) * q, dy: -CGFloat(E.pictureSquares) * q)
    }

    /// The square at a world point (nil off the grid).
    func square(at point: CGPoint) -> Square? {
        let i = Int(floor((point.x - origin.x) / E.square)), j = Int(floor((point.y - origin.y) / E.square))
        guard i >= 0, j >= 0, i < columns, j < rows else { return nil }
        return squares[j * columns + i]
    }

    /// The reach at a world point (`reach` read bilinearly between the
    /// squares' centres, so it changes smoothly as the camera moves) and its slope.
    func reach(at point: CGPoint) -> (value: CGFloat, slope: CGVector) {
        let q = E.square, u = (point.x - origin.x) / q - 0.5, v = (point.y - origin.y) / q - 0.5
        let i = min(columns - 2, max(0, Int(floor(u)))), j = min(rows - 2, max(0, Int(floor(v))))
        let fu = min(1, max(0, u - CGFloat(i))), fv = min(1, max(0, v - CGFloat(j)))
        let a = CGFloat(reach[j * columns + i]), b = CGFloat(reach[j * columns + i + 1])
        let c = CGFloat(reach[(j + 1) * columns + i]), d = CGFloat(reach[(j + 1) * columns + i + 1])
        let value = (a * (1 - fu) + b * fu) * (1 - fv) + (c * (1 - fu) + d * fu) * fv
        return (value, CGVector(dx: ((b - a) * (1 - fv) + (d - c) * fv) / q, dy: ((c - a) * (1 - fu) + (d - b) * fu) / q))
    }

    /// The camera centre for `target`, within `allowed` (the box clamp's
    /// rect round the open box's centre, which may be a line or a point;
    /// `target` and `start` are clamped to it first, as the demo's
    /// `clampCam`) where the reach is at least `wanted` (the pan margins'
    /// room), so the margins stay over the open map, not only over its box.
    /// It never asks for more than the least reach of `places` where the box
    /// clamp puts them, so every sector can still be framed and brought to
    /// the middle, and a view the map is too small to fill moves no farther
    /// from the middle than the box clamp lets it.
    ///
    /// A gesture passes the centre it moves from (`start`): the centre
    /// follows the move as far as the reach stays at least the room needed,
    /// or, from a place with less (a fly-to cut short, a zoom out), at least
    /// as much as there, then slides along the cut with the rest. So it never
    /// jumps, never goes farther out than where it was, and can always head
    /// back to the middle. Zooming out, the view widens by `widened` (world
    /// units of room) and the centre first climbs toward more reach by at
    /// most that much, so the cut comes no nearer the view's edge.
    ///
    /// Without a start (a fly-to, the first open, a reopen on the home
    /// sector) a target on the open map is kept where the box clamp puts it,
    /// as the demo frames a sector, if that place is on the open map too; any
    /// other target climbs to the nearest place with the room, or takes the
    /// nearest square that has it.
    func roomyCentre(for target: CGPoint, from start: CGPoint?, room wanted: CGFloat, widened: CGFloat, within allowed: CGRect) -> CGPoint {
        func inside(_ point: CGPoint) -> CGPoint { CGPoint(x: min(allowed.maxX, max(allowed.minX, point.x)), y: min(allowed.maxY, max(allowed.minY, point.y))) }
        let needed = places.reduce(wanted) { min($0, reach(at: inside($1)).value - E.placeSlack) }
        func fits(_ point: CGPoint, _ enough: CGFloat) -> Bool { reach(at: point).value >= enough }
        // Up the reach's slope until it is enough (Newton steps of at most
        // `climbReach` squares and `budget` world units in all, kept in
        // `allowed`, each one taken only where it gains reach, so it settles
        // on a peak rather than rocking over it).
        func climb(_ from: CGPoint, budget: CGFloat) -> (point: CGPoint, fits: Bool) {
            var point = inside(from), value = reach(at: point).value, left = budget
            for _ in 0..<E.climbSteps where value < needed && left > 0 {
                let slope = reach(at: point).slope, steep = hypot(slope.dx, slope.dy)
                guard steep > E.flatSlope else { break }
                var step = min((needed + E.roomOvershoot - value) / (steep * steep), min(E.square * E.climbReach, left) / steep), gained = false
                for _ in 0..<E.climbHalvings {
                    let next = inside(CGPoint(x: point.x + slope.dx * step, y: point.y + slope.dy * step)), nextValue = reach(at: next).value
                    if nextValue > value { left -= hypot(next.x - point.x, next.y - point.y); point = next; value = nextValue; gained = true; break }
                    step /= 2
                }
                if !gained { break }
            }
            return (point, value >= needed)
        }
        guard let start else {
            if reach(at: target).value > 0, reach(at: inside(target)).value > 0 { return inside(target) }
            let climbed = climb(target, budget: .infinity)
            if climbed.fits { return climbed.point }
            var best = CGPoint(x: allowed.midX, y: allowed.midY), bestDistance = hypot(best.x - target.x, best.y - target.y)
            for k in reach.indices where CGFloat(reach[k]) >= needed {
                let centre = CGPoint(x: rect(k).midX, y: rect(k).midY), distance = hypot(centre.x - target.x, centre.y - target.y)
                if allowed.contains(centre), distance < bestDistance { best = centre; bestDistance = distance }
            }
            return best
        }
        // Slide: as far along the move as the reach allows, then on along the cut with what is left.
        var point = widened > 0 ? climb(start, budget: widened).point : inside(start)
        let enough = min(needed, reach(at: point).value)
        var move = CGVector(dx: inside(target).x - point.x, dy: inside(target).y - point.y)
        for _ in 0..<E.slideTurns {
            let length = hypot(move.dx, move.dy)
            guard length > E.slideMinimum else { break }
            let steps = max(1, Int((length / (E.square * E.slideStep)).rounded(.up)))
            var reached: CGFloat = 0, blocked: CGFloat?
            for n in 1...steps {
                let t = CGFloat(n) / CGFloat(steps)
                if fits(CGPoint(x: point.x + move.dx * t, y: point.y + move.dy * t), enough) { reached = t } else { blocked = t; break }
            }
            guard var high = blocked else { return CGPoint(x: point.x + move.dx, y: point.y + move.dy) }
            for _ in 0..<E.slideBisections {
                let middle = (reached + high) / 2
                if fits(CGPoint(x: point.x + move.dx * middle, y: point.y + move.dy * middle), enough) { reached = middle } else { high = middle }
            }
            point = CGPoint(x: point.x + move.dx * reached, y: point.y + move.dy * reached)
            var left = CGVector(dx: move.dx * (1 - reached), dy: move.dy * (1 - reached))
            let slope = reach(at: point).slope, steep = hypot(slope.dx, slope.dy)
            guard steep > E.flatSlope else { break }
            let into = (left.dx * slope.dx + left.dy * slope.dy) / steep
            if into < 0 { left = CGVector(dx: left.dx - slope.dx / steep * into, dy: left.dy - slope.dy / steep * into) }
            let end = inside(CGPoint(x: point.x + left.dx, y: point.y + left.dy))
            move = CGVector(dx: end.x - point.x, dy: end.y - point.y)
        }
        return point
    }

    /// A square's world rect.
    func rect(_ k: Int) -> CGRect {
        CGRect(x: origin.x + CGFloat(k % columns) * E.square, y: origin.y + CGFloat(k / columns) * E.square, width: E.square, height: E.square)
    }

    /// The grid's alpha on a square (none on the open map, fading out beyond the cut).
    func lineAlpha(_ k: Int) -> Double {
        switch squares[k] {
        case .open: return 0
        case .black: return E.blackLine
        case .grey: return E.greyLine
        case .outside: return E.outsideLine * pow(min(1, max(0, 1 - (Double(outward[k]) - 1) / E.fadeSquares)), E.fadePower)
        }
    }

    /// The picture over `pictureRect` (call off the main thread: the maps'
    /// paint worker): the floor everywhere but the open map, grey over the
    /// grey steps, then the grid lines, each in one path per alpha step.
    func paint(isCancelled: () -> Bool = { false }) -> TerraWorldImage? {
        let picture = pictureRect
        guard !picture.isNull, !picture.isEmpty else { return nil }
        let density = min(E.density, CGFloat(WorldMapRasterPainter.maximumPixelDimension) / max(picture.width, picture.height))
        guard !isCancelled(), let context = TerraOutlinePainter.context(for: picture, density: density) else { return nil }
        context.setFillColor(MapOperationPalette.edgeFloor)
        context.fill(picture)
        // One path each, so neighbouring squares leave no seam between them.
        let cleared = CGMutablePath(), grey = CGMutablePath()
        for k in squares.indices where squares[k] == .open || squares[k] == .grey {
            cleared.addRect(rect(k))
            if squares[k] == .grey { grey.addRect(rect(k)) }
        }
        context.setBlendMode(.clear)
        context.addPath(cleared); context.fillPath()
        context.setBlendMode(.normal)
        context.setFillColor(MapOperationPalette.edgeFloor.copy(alpha: E.greyFloor)!)
        context.addPath(grey); context.fillPath()
        guard !isCancelled() else { return nil }

        // Each square draws its left and top lines, at the brighter of the two squares beside them.
        let lines = (0...E.lineSteps).map { _ in CGMutablePath() }, q = E.square
        for j in 0..<rows {
            for i in 0..<columns {
                let k = j * columns + i, x = origin.x + CGFloat(i) * q, y = origin.y + CGFloat(j) * q
                let left = max(lineAlpha(k), i > 0 ? lineAlpha(k - 1) : 0), top = max(lineAlpha(k), j > 0 ? lineAlpha(k - columns) : 0)
                if left > E.lineFloor {
                    let path = lines[Int((left * Double(E.lineSteps)).rounded())]
                    path.move(to: CGPoint(x: x, y: y)); path.addLine(to: CGPoint(x: x, y: y + q))
                }
                if top > E.lineFloor {
                    let path = lines[Int((top * Double(E.lineSteps)).rounded())]
                    path.move(to: CGPoint(x: x, y: y)); path.addLine(to: CGPoint(x: x + q, y: y))
                }
            }
        }
        context.setLineCap(.butt); context.setLineWidth(E.lineWidth)
        for (step, path) in lines.enumerated() where step > 0 && !path.isEmpty {
            context.setStrokeColor(MapOperationPalette.edgeGrid.copy(alpha: CGFloat(step) / CGFloat(E.lineSteps))!)
            context.addPath(path); context.strokePath()
        }
        guard !isCancelled(), let image = context.makeImage() else { return nil }
        // The bitmap's whole pixels, so the layer shows it at exactly its density.
        return TerraWorldImage(image: image, rect: CGRect(origin: picture.origin, size: CGSize(width: CGFloat(image.width) / density,
                                                                                             height: CGFloat(image.height) / density)))
    }
}
