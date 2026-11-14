import AppKit
import QuartzCore

/// The Terra map's camera: the world point (`TerraMap.worldSize` units) at the
/// disc centre and the zoom in demo px per world unit (`MapOperationMetric`).
struct TerraCamera: Equatable {
    var center: CGPoint
    var zoom: CGFloat

    static var overview: TerraCamera {
        TerraCamera(center: MapOperationMetric.Camera.overview, zoom: MapOperationMetric.Camera.overviewZoom)
    }
}

/// The wider map's fixed 26 degree tilt and its camera, in surface px (the
/// centre backdrop's square, y down). Layers: a host with the perspective as
/// its sublayer transform (its anchor is the perspective origin), the tilted
/// ground and the tilted marks (anchor at the tilt pivot), and inside them the
/// camera: an affine transform on the world layer, and the same scale as a 3D
/// transform on the marks' plane. Picking runs the same matrices backwards
/// through `HUDMotionMath.unproject`.
enum TerraProjection {
    typealias Metric = MapOperationMetric.Camera

    static var side: CGFloat { HUDCentreBackdrop.frame.width }
    static var tilt: CGFloat { Metric.tiltDegrees * .pi / 180 }
    static var distance: CGFloat { side * Metric.perspectiveShare }
    /// Surface px: where the perspective looks from, and the tilt's pivot.
    static var perspectiveOrigin: CGPoint { CGPoint(x: side / 2, y: side * Metric.perspectiveOriginShare) }
    static var tiltOrigin: CGPoint { CGPoint(x: side / 2, y: side * Metric.tiltOriginShare) }
    /// The camera centre's place on the ground (the disc centre).
    static var groundCentre: CGPoint { CGPoint(x: side / 2, y: side / 2) }

    /// Box px per world unit.
    static func scale(_ zoom: CGFloat) -> CGFloat { zoom * MapOperationMetric.demoScale }

    /// The host's sublayer transform.
    static var perspective: CATransform3D {
        var transform = CATransform3DIdentity
        transform.m34 = -1 / distance
        return transform
    }

    /// The ground's and the marks' tilt about their anchor (the pivot).
    static var tiltTransform: CATransform3D { CATransform3DMakeRotation(tilt, 1, 0, 0) }

    /// The marks stand upright: each undoes the tilt about its own anchor.
    static var counterTilt: CATransform3D { CATransform3DMakeRotation(-tilt, 1, 0, 0) }

    /// Ground px of a world point: the camera alone.
    static func ground(_ world: CGPoint, camera: TerraCamera) -> CGPoint {
        let k = scale(camera.zoom)
        return CGPoint(x: groundCentre.x + (world.x - camera.center.x) * k, y: groundCentre.y + (world.y - camera.center.y) * k)
    }

    static func world(fromGround point: CGPoint, camera: TerraCamera) -> CGPoint {
        let k = scale(camera.zoom)
        return CGPoint(x: camera.center.x + (point.x - groundCentre.x) / k, y: camera.center.y + (point.y - groundCentre.y) / k)
    }

    /// The world layer's camera (its anchor at the world origin).
    static func worldTransform(_ camera: TerraCamera) -> CGAffineTransform {
        let k = scale(camera.zoom)
        return CGAffineTransform(a: k, b: 0, c: 0, d: k, tx: groundCentre.x - camera.center.x * k, ty: groundCentre.y - camera.center.y * k)
    }

    /// The camera a world-layer transform shows (`worldTransform` backwards),
    /// such as a fly-to's point on screen.
    static func camera(showing transform: CGAffineTransform) -> TerraCamera {
        let k = max(0.0001, transform.a)
        return TerraCamera(center: CGPoint(x: (groundCentre.x - transform.tx) / k, y: (groundCentre.y - transform.ty) / k),
                           zoom: k / MapOperationMetric.demoScale)
    }

    /// The marks' plane: the same camera with a uniform 3D scale, so a mark's
    /// counter-tilt keeps its proportions.
    static func markPlaneTransform(_ camera: TerraCamera) -> CATransform3D {
        let k = scale(camera.zoom)
        return CATransform3DConcat(CATransform3DMakeScale(k, k, k),
                                   CATransform3DMakeTranslation(groundCentre.x - camera.center.x * k, groundCentre.y - camera.center.y * k, 0))
    }

    /// Ground px relative to the perspective origin → surface px relative to
    /// it: the pivot's offset, the tilt, then the perspective. Built once (the
    /// tilt and the disc are fixed): every projection of a camera event goes through it.
    static let groundToSurface: CATransform3D = {
        let pivot = CGPoint(x: tiltOrigin.x - perspectiveOrigin.x, y: tiltOrigin.y - perspectiveOrigin.y)
        return CATransform3DConcat(CATransform3DConcat(CATransform3DConcat(
            CATransform3DMakeTranslation(-pivot.x, -pivot.y, 0), tiltTransform),
            CATransform3DMakeTranslation(pivot.x, pivot.y, 0)), perspective)
    }()

    /// Surface px of a ground point, and the perspective magnification there
    /// (NaN behind the eye).
    static func surface(fromGround point: CGPoint) -> (point: CGPoint, depthScale: CGFloat) {
        let o = perspectiveOrigin
        guard let projected = HUDMotionMath.projection(CGPoint(x: point.x - o.x, y: point.y - o.y), through: groundToSurface),
              projected.w > 0 else { return (CGPoint(x: CGFloat.nan, y: .nan), 0) }
        return (CGPoint(x: o.x + projected.point.x, y: o.y + projected.point.y), 1 / projected.w)
    }

    static func ground(fromSurface point: CGPoint) -> CGPoint? {
        let o = perspectiveOrigin
        return HUDMotionMath.unproject(CGPoint(x: point.x - o.x, y: point.y - o.y), through: groundToSurface)
            .map { CGPoint(x: $0.x + o.x, y: $0.y + o.y) }
    }

    static func screen(_ world: CGPoint, camera: TerraCamera) -> CGPoint { surface(fromGround: ground(world, camera: camera)).point }

    /// The world point under a surface point, through the tilt; nil above the horizon.
    static func world(at point: CGPoint, camera: TerraCamera) -> CGPoint? {
        ground(fromSurface: point).map { world(fromGround: $0, camera: camera) }
    }

    /// The world rect the disc shows (its square's corners through the tilt).
    static func visibleWorld(_ camera: TerraCamera) -> CGRect {
        let corners = [CGPoint.zero, CGPoint(x: side, y: 0), CGPoint(x: 0, y: side), CGPoint(x: side, y: side)]
        return corners.compactMap { world(at: $0, camera: camera) }.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Zoom within range; the centre keeps the disc over the map, so only a
    /// thin band of floor beyond `bounds` (the land and Aegir with the edge
    /// margin) can come into view (the demo's `clampCam`).
    static func constrained(_ camera: TerraCamera, bounds: CGRect) -> TerraCamera {
        var next = camera
        guard next.center.x.isFinite, next.center.y.isFinite, next.zoom.isFinite else { return .overview }
        next.zoom = min(Metric.zoomRange.upperBound, max(Metric.zoomRange.lowerBound, next.zoom))
        guard !bounds.isNull, !bounds.isEmpty else { return next }
        let halfWidth = MapOperationMetric.demoDisc / 2 / next.zoom
        let halfHeight = halfWidth / max(Metric.minimumTiltCosine, cos(tilt))
        let mx = min(bounds.width / 2, halfWidth * Metric.panFit.width), my = min(bounds.height / 2, halfHeight * Metric.panFit.height)
        next.center.x = min(bounds.maxX - mx, max(bounds.minX + mx, next.center.x))
        next.center.y = min(bounds.maxY - my, max(bounds.minY + my, next.center.y))
        return next
    }

    /// The camera that keeps `world` under `point` at `zoom` (pan and zoom at the pointer).
    static func camera(keeping world: CGPoint, at point: CGPoint, zoom: CGFloat) -> TerraCamera? {
        guard let ground = ground(fromSurface: point) else { return nil }
        let k = scale(zoom)
        return TerraCamera(center: CGPoint(x: world.x - (ground.x - groundCentre.x) / k, y: world.y - (ground.y - groundCentre.y) / k), zoom: zoom)
    }

    /// A sector's frame after a start, an unlock or an open.
    static func framing(_ box: CGRect) -> TerraCamera {
        let fit = Metric.sectorFit, range = Metric.sectorZoom
        let zoom = min(range.upperBound, max(range.lowerBound, min(fit.width / max(1, box.width), fit.height / max(1, box.height))))
        return TerraCamera(center: CGPoint(x: box.midX, y: box.midY), zoom: zoom)
    }
}

/// One sector's paths in world units, built once on the loader queue and read
/// by the paint worker: the wash (its hexagons slightly widened, or Aegir's
/// oval), the traced outline and its edges grouped by colour (blending toward
/// a neighbouring nation where two meet), and the faint ring around it.
final class TerraSectorGeometry {
    let colour: CGColor
    let wash: CGPath
    let outline: CGPath
    let borders: [(colour: CGColor, path: CGPath)]
    let ring: (centre: CGPoint, radius: CGFloat)
    /// The wash's box, which the raised block and its image cover.
    let bounds: CGRect
    let oval: TerraOval?

    init(colour: CGColor, wash: CGPath, outline: CGPath, borders: [(colour: CGColor, path: CGPath)],
         ring: (centre: CGPoint, radius: CGFloat), oval: TerraOval?) {
        self.colour = colour; self.wash = wash; self.outline = outline; self.borders = borders; self.ring = ring; self.oval = oval
        bounds = wash.boundingBoxOfPath
    }

    /// A pointy-top hexagon, as the demo's `hexPath`.
    static func addHexagon(to path: CGMutablePath, centre: CGPoint, radius: CGFloat) {
        for corner in 0..<6 {
            let angle = CGFloat(60 * corner - 30) * .pi / 180
            let point = CGPoint(x: centre.x + radius * cos(angle), y: centre.y + radius * sin(angle))
            if corner == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
    }

    static func ovalPath(_ oval: TerraOval, scale: CGFloat) -> CGPath {
        CGPath(ellipseIn: CGRect(x: oval.centre.x - oval.radii.width * scale, y: oval.centre.y - oval.radii.height * scale,
                                 width: 2 * oval.radii.width * scale, height: 2 * oval.radii.height * scale), transform: nil)
    }

    static func build(_ map: TerraMap) -> [TerraSectorGeometry] {
        typealias S = MapOperationMetric.Sector
        let r = map.cellRadius, width = map.cellWidth
        return map.sectors.enumerated().map { index, sector in
            let nation = HUDColor.rgb(sector.colour.hex)
            let rr = max(S.ringMinimum, CGFloat(sector.cellCount).squareRoot() * r * S.ringCellFactor) * S.ringScale
            let ring = (centre: sector.centroid, radius: rr)
            if let oval = sector.oval {
                return TerraSectorGeometry(colour: nation, wash: ovalPath(oval, scale: S.washScale / S.ovalScale), outline: ovalPath(oval, scale: 1),
                                           borders: [], ring: ring, oval: oval)
            }
            let wash = CGMutablePath(), outline = CGMutablePath()
            var groups: [Int: (CGColor, CGMutablePath)] = [:]
            for cell in sector.cells {
                let centre = map.cells[cell].position
                addHexagon(to: wash, centre: centre, radius: r * S.washScale)
                for side in 0..<6 {
                    let angle = CGFloat(side) * .pi / 3
                    let probe = CGPoint(x: centre.x + width * cos(angle), y: centre.y + width * sin(angle))
                    if let next = map.cellIndex(at: probe, radius: r * S.neighbourReach), map.cells[next].kind == .sector(index) { continue }
                    let a = CGPoint(x: centre.x + r * cos(angle - .pi / 6), y: centre.y + r * sin(angle - .pi / 6))
                    let b = CGPoint(x: centre.x + r * cos(angle + .pi / 6), y: centre.y + r * sin(angle + .pi / 6))
                    outline.move(to: a); outline.addLine(to: b)
                    let tone = edgeTone(map, sector: index, at: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
                    let key = tone.red << 16 | tone.green << 8 | tone.blue
                    let group = groups[key] ?? (HUDTheme.mixed(HUDColor.rgb(UInt32(key)), HUDColor.white(1), S.outlineTint), CGMutablePath())
                    group.1.move(to: a); group.1.addLine(to: b)
                    groups[key] = group
                }
            }
            return TerraSectorGeometry(colour: nation, wash: wash, outline: outline,
                                       borders: groups.keys.sorted().map { (groups[$0]!.0, groups[$0]!.1 as CGPath) }, ring: ring, oval: nil)
        }
    }

    /// The nation colour along an edge, blended toward the nearest other
    /// nation within reach, in steps of `colourStep` levels.
    private static func edgeTone(_ map: TerraMap, sector: Int, at point: CGPoint) -> (red: Int, green: Int, blue: Int) {
        typealias S = MapOperationMetric.Sector
        var nearest: (sector: Int, distance: CGFloat)?
        map.forEachCell(near: point, radius: S.blendReach) { index, d in
            guard let other = map.cells[index].kind.sectorIndex, other != sector, d < (nearest?.distance ?? .infinity) else { return }
            nearest = (other, d)
        }
        let own = map.sectors[sector].colour
        var channels = [CGFloat(own.red), CGFloat(own.green), CGFloat(own.blue)]
        if let nearest {
            let other = map.sectors[nearest.sector].colour
            let weight = S.blendWeight * min(1, max(0, 1 - (nearest.distance.squareRoot() - map.cellWidth / 2) / S.blendFade))
            for (i, value) in [CGFloat(other.red), CGFloat(other.green), CGFloat(other.blue)].enumerated() {
                channels[i] += (value - channels[i]) * weight
            }
        }
        let stepped = channels.map { min(255, Int(($0 / S.colourStep).rounded() * S.colourStep)) }
        return (stepped[0], stepped[1], stepped[2])
    }
}

/// Which sector a world point belongs to for hover: the nearest nation cell
/// within `hoverReach` cell widths (so the gaps inside a country and a ring
/// around it count as that country), on a coarse grid built once.
struct TerraHoverGrid {
    let step: CGFloat
    let columns: Int, rows: Int
    let owners: [UInt8]
    static let none: UInt8 = .max

    init(map: TerraMap) {
        typealias S = MapOperationMetric.Sector
        step = S.hoverGridStep
        columns = Int((map.worldSize.width / step).rounded(.up)); rows = Int((map.worldSize.height / step).rounded(.up))
        var owners = [UInt8](repeating: Self.none, count: columns * rows)
        var distances = [Float](repeating: .infinity, count: columns * rows)
        let reach = S.hoverReach * map.cellWidth, span = Int((reach / step).rounded(.up))
        for cell in map.cells {
            guard let sector = cell.kind.sectorIndex, sector < Int(Self.none) else { continue }
            let column = Int(cell.position.x / step), row = Int(cell.position.y / step)
            for y in max(0, row - span)...min(rows - 1, row + span) {
                for x in max(0, column - span)...min(columns - 1, column + span) {
                    let dx = (CGFloat(x) + 0.5) * step - cell.position.x, dy = (CGFloat(y) + 0.5) * step - cell.position.y
                    let d = Float(dx * dx + dy * dy)
                    guard d < Float(reach * reach), d < distances[y * columns + x] else { continue }
                    distances[y * columns + x] = d; owners[y * columns + x] = UInt8(sector)
                }
            }
        }
        self.owners = owners
    }

    func sector(at point: CGPoint) -> Int? {
        guard point.x.isFinite, point.y.isFinite, point.x >= 0, point.y >= 0 else { return nil }
        let column = Int(point.x / step), row = Int(point.y / step)
        guard column < columns, row < rows else { return nil }
        let owner = owners[row * columns + column]
        return owner == Self.none ? nil : Int(owner)
    }

    var byteCount: Int { owners.count }
}

/// The Terra map's bundled data as the surface uses it, built once off the
/// main thread and shared until the HUD closes (`TerraSurface.releaseCachedData`).
/// The relief images are held by the surface's cache, not here, so the
/// quarter-size one goes once the full one is decoded.
final class TerraSurfaceData {
    let map: TerraMap
    let sectors: [TerraSectorGeometry]
    let hover: TerraHoverGrid
    /// The land and Aegir with the edge margin: the camera's limit.
    let bounds: CGRect

    init(map: TerraMap) {
        self.map = map
        sectors = TerraSectorGeometry.build(map)
        hover = TerraHoverGrid(map: map)
        var land = map.cells.reduce(CGRect.null) { $0.union(CGRect(origin: $1.position, size: .zero)) }
        for geometry in sectors { land = land.union(geometry.bounds) }
        bounds = land.insetBy(dx: -MapOperationMetric.Camera.edgeMargin, dy: -MapOperationMetric.Camera.edgeMargin)
            .intersection(CGRect(origin: .zero, size: map.worldSize).insetBy(dx: -MapOperationMetric.Camera.edgeMargin,
                                                                             dy: -MapOperationMetric.Camera.edgeMargin))
    }

    /// Reads and builds everything; call off the main thread.
    static func load() throws -> TerraSurfaceData {
        TerraSurfaceData(map: try TerraMap.load())
    }
}
