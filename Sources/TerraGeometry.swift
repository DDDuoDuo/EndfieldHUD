import AppKit
import QuartzCore

/// The Terra map's camera: the world point (`TerraMap.worldSize` units) at the
/// disc centre and the zoom in demo px per world unit (`MapOperationMetric`).
/// The country view looks straight down (`isFlat`); the wider map is tilted.
struct TerraCamera: Equatable {
    var center: CGPoint
    var zoom: CGFloat
    var isFlat = false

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

    /// The ground's and the marks' tilt about their anchor (the pivot) at
    /// `share` of the full tilt (1 tilted, 0 the country view's flat camera,
    /// in between while it untilts). A mark stands upright by undoing its
    /// plane's share about its own anchor (the negative share).
    static func tiltTransform(share: CGFloat = 1) -> CATransform3D { CATransform3DMakeRotation(tilt * share, 1, 0, 0) }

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
    /// tilt and the disc are fixed): every projection of a camera event goes
    /// through it. The country view's flat ground has no tilt, which the
    /// perspective leaves unchanged.
    static let groundToSurface: CATransform3D = {
        let pivot = CGPoint(x: tiltOrigin.x - perspectiveOrigin.x, y: tiltOrigin.y - perspectiveOrigin.y)
        return CATransform3DConcat(CATransform3DConcat(CATransform3DConcat(
            CATransform3DMakeTranslation(-pivot.x, -pivot.y, 0), tiltTransform()),
            CATransform3DMakeTranslation(pivot.x, pivot.y, 0)), perspective)
    }()
    static let flatGroundToSurface = perspective

    /// Surface px of a ground point, and the perspective magnification there
    /// (NaN behind the eye).
    static func surface(fromGround point: CGPoint, flat: Bool = false) -> (point: CGPoint, depthScale: CGFloat) {
        let o = perspectiveOrigin
        guard let projected = HUDMotionMath.projection(CGPoint(x: point.x - o.x, y: point.y - o.y), through: flat ? flatGroundToSurface : groundToSurface),
              projected.w > 0 else { return (CGPoint(x: CGFloat.nan, y: .nan), 0) }
        return (CGPoint(x: o.x + projected.point.x, y: o.y + projected.point.y), 1 / projected.w)
    }

    static func ground(fromSurface point: CGPoint, flat: Bool = false) -> CGPoint? {
        let o = perspectiveOrigin
        return HUDMotionMath.unproject(CGPoint(x: point.x - o.x, y: point.y - o.y), through: flat ? flatGroundToSurface : groundToSurface)
            .map { CGPoint(x: $0.x + o.x, y: $0.y + o.y) }
    }

    static func screen(_ world: CGPoint, camera: TerraCamera) -> CGPoint {
        surface(fromGround: ground(world, camera: camera), flat: camera.isFlat).point
    }

    /// The world point under a surface point, through the tilt; nil above the horizon.
    static func world(at point: CGPoint, camera: TerraCamera) -> CGPoint? {
        ground(fromSurface: point, flat: camera.isFlat).map { world(fromGround: $0, camera: camera) }
    }

    /// The world rect the disc shows (its square's corners through the tilt).
    static func visibleWorld(_ camera: TerraCamera) -> CGRect {
        let corners = [CGPoint.zero, CGPoint(x: side, y: 0), CGPoint(x: 0, y: side), CGPoint(x: side, y: side)]
        return corners.compactMap { world(at: $0, camera: camera) }.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// How far from its centre (world units) the widest camera shows: the
    /// disc's square at the lowest zoom, through the tilt. The centre stays
    /// in the camera's limit (`constrained`), so every view the wider map
    /// allows lies within that box grown by this.
    static let widestReach: CGFloat = {
        let shown = visibleWorld(TerraCamera(center: .zero, zoom: Metric.zoomRange.lowerBound))
        return max(-shown.minX, shown.maxX, -shown.minY, shown.maxY)
    }()

    /// The open country's limits: its enlarged box, the zoom it may reach
    /// (its landing, when that is closer than `Camera.zoomRange` allows), and
    /// the floor the flat disc must stay on (the fog grid, which the mist covers).
    struct CountryLimit: Equatable {
        let box: CGRect
        let maximumZoom: CGFloat
        let floor: CGRect
    }

    /// The flat disc's half width in world units at `zoom` (the country view's camera).
    static func flatDiscReach(zoom: CGFloat) -> CGFloat { MapOperationMetric.demoDisc / 2 / zoom }

    /// The zoom range: the wider map's, raised to the open country's landing
    /// (a small country lands closer than the wider map may go; the demo's
    /// wheel drops it to the wider map's limit at the first notch). In the
    /// country view it zooms out only until the flat disc spans its floor.
    static func zoomRange(country: CountryLimit?) -> ClosedRange<CGFloat> {
        let upper = max(Metric.zoomRange.upperBound, country?.maximumZoom ?? 0)
        guard let floor = country?.floor, floor.width > 0, floor.height > 0 else { return Metric.zoomRange.lowerBound...upper }
        let spanning = MapOperationMetric.demoDisc / min(floor.width, floor.height)
        return min(upper, max(Metric.zoomRange.lowerBound, spanning))...upper
    }

    /// The share of the disc the camera keeps over the map, in world units
    /// at `zoom`: `Camera.panFit` of the disc's half-width, and of its
    /// half-height through the tilt.
    static func panMargins(zoom: CGFloat) -> CGSize {
        let halfWidth = MapOperationMetric.demoDisc / 2 / zoom
        let halfHeight = halfWidth / max(Metric.minimumTiltCosine, cos(tilt))
        return CGSize(width: halfWidth * Metric.panFit.width, height: halfHeight * Metric.panFit.height)
    }

    /// `panMargins`' height over its width (the same at every zoom): the
    /// map edge measures its room with y divided by this (`TerraEdge.reach`).
    static var panAspect: CGFloat { let margins = panMargins(zoom: 1); return margins.height / margins.width }

    /// Zoom within range. On the wider map the centre first stays within the
    /// open map's box less the pan margins (the demo's `clampCam` on its
    /// `RIM.b`), then on the open map itself: a gesture passes the camera it
    /// moves from (`previous`), and the centre slides along the cut where the
    /// pan margins would leave the open map (`TerraEdge.roomyCentre`, D118),
    /// so only a band of floor beyond the cut can come into view, never so
    /// wide that a sector's frame is out of reach; a target on the open map
    /// without one (a fly-to) is kept. In the country view
    /// the mist hides the edge: the centre stays within the enlarged
    /// sector's box and `CountryView.panMargin`, and the flat disc on the
    /// country's floor, so the mist's edge never comes into view (the floor wins).
    static func constrained(_ camera: TerraCamera, edge: TerraEdge, country: CountryLimit? = nil, from previous: TerraCamera? = nil) -> TerraCamera {
        var next = camera
        guard next.center.x.isFinite, next.center.y.isFinite, next.zoom.isFinite else { return .overview }
        let range = zoomRange(country: country)
        next.zoom = min(range.upperBound, max(range.lowerBound, next.zoom))
        if let country {
            let box = country.box.insetBy(dx: -MapOperationMetric.CountryView.panMargin, dy: -MapOperationMetric.CountryView.panMargin)
            let reach = flatDiscReach(zoom: next.zoom), floor = country.floor
            func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat, floor floorLow: CGFloat, _ floorHigh: CGFloat) -> CGFloat {
                let kept = min(high, max(low, value))
                guard floorLow + reach <= floorHigh - reach else { return (floorLow + floorHigh) / 2 }
                return min(floorHigh - reach, max(floorLow + reach, kept))
            }
            next.center.x = clamp(next.center.x, box.minX, box.maxX, floor: floor.minX, floor.maxX)
            next.center.y = clamp(next.center.y, box.minY, box.maxY, floor: floor.minY, floor.maxY)
            return next
        }
        let bounds = edge.openBounds
        guard !bounds.isNull, !bounds.isEmpty else { return next }
        func margins(_ zoom: CGFloat) -> CGSize {
            let margins = panMargins(zoom: zoom)
            return CGSize(width: min(bounds.width / 2, margins.width), height: min(bounds.height / 2, margins.height))
        }
        func room(_ margins: CGSize) -> CGFloat { min(margins.width, margins.height / panAspect) }
        let shown = margins(next.zoom), wanted = room(shown)
        let allowed = CGRect(x: bounds.minX + shown.width, y: bounds.minY + shown.height,
                             width: max(0, bounds.width - 2 * shown.width), height: max(0, bounds.height - 2 * shown.height))
        // Zooming out, the room wanted grows by as much as the view widens.
        let widened = previous.map { max(0, wanted - room(margins($0.zoom))) } ?? 0
        next.center = edge.roomyCentre(for: next.center, from: previous?.center, room: wanted, widened: widened, within: allowed)
        return next
    }

    /// The camera that keeps `world` under `point` at `zoom` (pan and zoom at the pointer).
    static func camera(keeping world: CGPoint, at point: CGPoint, zoom: CGFloat, flat: Bool) -> TerraCamera? {
        guard let ground = ground(fromSurface: point, flat: flat) else { return nil }
        let k = scale(zoom)
        return TerraCamera(center: CGPoint(x: world.x - (ground.x - groundCentre.x) / k, y: world.y - (ground.y - groundCentre.y) / k),
                           zoom: zoom, isFlat: flat)
    }

    /// A sector's frame after a start, an unlock or an open.
    static func framing(_ box: CGRect) -> TerraCamera {
        let fit = Metric.sectorFit, range = Metric.sectorZoom
        let zoom = min(range.upperBound, max(range.lowerBound, min(fit.width / max(1, box.width), fit.height / max(1, box.height))))
        return TerraCamera(center: CGPoint(x: box.midX, y: box.midY), zoom: zoom)
    }

    /// A point of a sector drawn larger about its centroid in the country
    /// view (`MapOperationMetric.enlargement`; the demo's `D`), and back (`Dinv`).
    static func enlarged(_ point: CGPoint, in sector: TerraSector) -> CGPoint {
        let f = MapOperationMetric.enlargement(of: sector), c = sector.centroid
        return CGPoint(x: c.x + (point.x - c.x) * f, y: c.y + (point.y - c.y) * f)
    }

    static func reduced(_ point: CGPoint, in sector: TerraSector) -> CGPoint {
        let f = MapOperationMetric.enlargement(of: sector), c = sector.centroid
        return CGPoint(x: c.x + (point.x - c.x) / f, y: c.y + (point.y - c.y) / f)
    }

    static func enlarged(_ rect: CGRect, in sector: TerraSector) -> CGRect {
        let a = enlarged(CGPoint(x: rect.minX, y: rect.minY), in: sector), b = enlarged(CGPoint(x: rect.maxX, y: rect.maxY), in: sector)
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }

    /// The coordinate tag's spot in the country view (the demo's `coord`):
    /// `CountryView.coordinateOffset` cell widths from the centroid, enlarged
    /// with the country as the demo does, but no further out than its target
    /// standing one target width (`CountryView.targetSize` demo px at `zoom`)
    /// beyond the enlarged sector's box, so a small country's tag stands
    /// beside its slab, in its clearing and on the disc, not off it. `tag` is
    /// what the tag covers around its target (demo px at `zoom`): where that
    /// would cover the emblem's square (`emblemSpot`), the tag moves straight
    /// down until it clears the square's bottom, along the slab's side.
    static func coordinateSpot(_ sector: TerraSector, cellWidth: CGFloat, zoom: CGFloat, tag: CGRect) -> CGPoint {
        typealias V = MapOperationMetric.CountryView
        let c = sector.centroid, box = enlarged(sector.bounds, in: sector), unit = 1 / max(zoom, .ulpOfOne), clearance = V.targetSize * unit
        let step = CGVector(dx: V.coordinateOffset.dx * cellWidth, dy: V.coordinateOffset.dy * cellWidth)
        // The share of `step` that takes the target just past the box on its first side out.
        var leaves = CGFloat.infinity
        if step.dx > 0 { leaves = min(leaves, (box.maxX + clearance - c.x) / step.dx) }
        if step.dx < 0 { leaves = min(leaves, (box.minX - clearance - c.x) / step.dx) }
        if step.dy > 0 { leaves = min(leaves, (box.maxY + clearance - c.y) / step.dy) }
        if step.dy < 0 { leaves = min(leaves, (box.minY - clearance - c.y) / step.dy) }
        let share = min(MapOperationMetric.enlargement(of: sector), max(1, leaves))
        let spot = CGPoint(x: c.x + step.dx * share, y: c.y + step.dy * share)
        let covered = CGRect(x: spot.x + tag.minX * unit, y: spot.y + tag.minY * unit, width: tag.width * unit, height: tag.height * unit)
        let emblem = emblemSpot(sector)
        guard covered.intersects(emblem) else { return spot }
        return CGPoint(x: spot.x, y: emblem.maxY - tag.minY * unit)
    }

    /// The emblem's square in the country view, in world units (the demo's
    /// `drawDeco`): `Decoration.emblemShare` of the enlarged box's height
    /// within `Decoration.emblemSize` demo px at the country's box-only zoom,
    /// moved in by `emblemOffset` of its side from the box's upper right. The
    /// decoration draws the emblem there and places its hexagons, mosaic and
    /// puff around it, and the coordinate tag stays out of it.
    static func emblemSpot(_ sector: TerraSector) -> CGRect {
        typealias D = MapOperationMetric.Decoration
        let box = enlarged(sector.bounds, in: sector), unit = MapOperationMetric.demoScale / MapOperationMetric.countryViewScale(of: sector)
        let side = min(D.emblemSize.upperBound * unit, max(D.emblemSize.lowerBound * unit, box.height * D.emblemShare))
        return CGRect(x: box.maxX - side * D.emblemOffset.x, y: box.minY - side * D.emblemOffset.y, width: side, height: side)
    }

    /// The country view's camera, flat (the demo's `enterNation`): the
    /// enlarged sector with its assignments' operation spots (`spots`, stored
    /// world points; each with `CountryView.spotMargin` around it), fitted
    /// into `CountryView.fitArea` and centred on it, so the sector sits right
    /// of centre beside the assignment list and above the LOCATION block. The
    /// pan limit (`CountryView.panMargin`) holds the shifted centre.
    static func countryFraming(_ sector: TerraSector, spots: [CGPoint]) -> TerraCamera {
        let margin = MapOperationMetric.CountryView.spotMargin
        var box = enlarged(sector.bounds, in: sector)
        for spot in spots {
            let point = enlarged(spot, in: sector)
            box = box.union(CGRect(x: point.x - margin, y: point.y - margin, width: 2 * margin, height: 2 * margin))
        }
        let zoom = MapOperationMetric.countryViewScale(fitting: box.size) / MapOperationMetric.demoScale
        // The area's centre from the disc's, in demo px at the landing zoom.
        let area = MapOperationMetric.CountryView.fitArea, middle = MapOperationMetric.demoDisc / 2
        return TerraCamera(center: CGPoint(x: box.midX - (area.midX - middle) / zoom, y: box.midY - (area.midY - middle) / zoom),
                           zoom: zoom, isFlat: true)
    }

    /// The assignment level's camera while a panel is open (the demo's
    /// `frameAsg`): the operations' enlarged spots fitted into
    /// `CountryView.panelFit` demo px within `panelZoom`, the centre moved by
    /// `panelShift` demo px, so the route sits in the open part of the disc
    /// left of the panel. Nil without a placed operation.
    static func assignmentFraming(_ sector: TerraSector, spots: [CGPoint]) -> TerraCamera? {
        guard !spots.isEmpty else { return nil }
        typealias V = MapOperationMetric.CountryView
        let box = spots.reduce(CGRect.null) { $0.union(CGRect(origin: enlarged($1, in: sector), size: .zero)) }
        // The demo's +1 keeps a single spot's zoom finite.
        let fit = min(V.panelFit.width / (box.width + 1), V.panelFit.height / (box.height + 1))
        let zoom = min(V.panelZoom.upperBound, max(V.panelZoom.lowerBound, fit))
        return TerraCamera(center: CGPoint(x: box.midX + V.panelShift.x / zoom, y: box.midY + V.panelShift.y / zoom), zoom: zoom, isFlat: true)
    }
}

/// The clearing around an open country, where its pins and operation tags
/// may be dragged (DESIGN §2 item 2; the demo's `inSector` and `markDrag`),
/// in stored world points (before the country view's enlargement).
enum TerraClearing {
    /// A land sector holds a point within `CountryView.dragReach` cell radii
    /// of one of its cells; Aegir one inside its oval grown by `seaDragMargin`.
    static func contains(_ point: CGPoint, sector index: Int, map: TerraMap) -> Bool {
        guard point.x.isFinite, point.y.isFinite, map.sectors.indices.contains(index) else { return false }
        typealias V = MapOperationMetric.CountryView
        if let oval = map.sectors[index].oval {
            let dx = (point.x - oval.centre.x) / (oval.radii.width + V.seaDragMargin)
            let dy = (point.y - oval.centre.y) / (oval.radii.height + V.seaDragMargin)
            return dx * dx + dy * dy <= 1
        }
        var holds = false
        map.forEachCell(near: point, radius: map.cellRadius * V.dragReach) { cell, _ in
            if !holds, map.cells[cell].kind.sectorIndex == index { holds = true }
        }
        return holds
    }

    /// The offset from `origin` a drag that wants `desired` reaches: all of
    /// it inside the clearing; otherwise the clearing's edge on the way from
    /// the sector's cell nearest the wanted point (Aegir: its centre) to it,
    /// found in `CountryView.dragHalvings` halvings, so a push outward stops
    /// at the edge and a push along it slides. The demo halves from the last
    /// point reached instead, which sticks on a rounded edge pushed from outside.
    static func clamp(origin: CGPoint, desired: CGVector, sector index: Int, map: TerraMap) -> CGVector {
        let wanted = CGPoint(x: origin.x + desired.dx, y: origin.y + desired.dy)
        guard map.sectors.indices.contains(index), !contains(wanted, sector: index, map: map) else { return desired }
        let sector = map.sectors[index]
        func distance(_ cell: Int) -> CGFloat {
            let p = map.cells[cell].position
            return (p.x - wanted.x) * (p.x - wanted.x) + (p.y - wanted.y) * (p.y - wanted.y)
        }
        guard let anchor = sector.oval?.centre ?? sector.cells.min(by: { distance($0) < distance($1) }).map({ map.cells[$0].position }) else {
            return .zero
        }
        func toward(_ share: CGFloat) -> CGPoint {
            CGPoint(x: anchor.x + (wanted.x - anchor.x) * share, y: anchor.y + (wanted.y - anchor.y) * share)
        }
        var low: CGFloat = 0, high: CGFloat = 1
        for _ in 0..<MapOperationMetric.CountryView.dragHalvings {
            let middle = (low + high) / 2
            if contains(toward(middle), sector: index, map: map) { low = middle } else { high = middle }
        }
        let reached = toward(low)
        return CGVector(dx: reached.x - origin.x, dy: reached.y - origin.y)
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
    /// The traced edges in the demo's order (`sectorEdges`: by cell, then by
    /// side 0 right to 5 up-right, y down): the slab colours them by side,
    /// and the decoration links its nodes to their corners. Empty for Aegir.
    let edges: [(a: CGPoint, b: CGPoint, side: Int)]
    /// The wash's box, which the raised block and its image cover.
    let bounds: CGRect
    let oval: TerraOval?

    init(colour: CGColor, wash: CGPath, outline: CGPath, borders: [(colour: CGColor, path: CGPath)],
         ring: (centre: CGPoint, radius: CGFloat), edges: [(a: CGPoint, b: CGPoint, side: Int)], oval: TerraOval?) {
        self.colour = colour; self.wash = wash; self.outline = outline; self.borders = borders; self.ring = ring; self.edges = edges; self.oval = oval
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
                                           borders: [], ring: ring, edges: [], oval: oval)
            }
            let wash = CGMutablePath(), outline = CGMutablePath()
            var groups: [Int: (CGColor, CGMutablePath)] = [:]
            var edges: [(a: CGPoint, b: CGPoint, side: Int)] = []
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
                    edges.append((a, b, side))
                    let tone = edgeTone(map, sector: index, at: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
                    let key = tone.red << 16 | tone.green << 8 | tone.blue
                    let group = groups[key] ?? (HUDTheme.mixed(HUDColor.rgb(UInt32(key)), HUDColor.white(1), S.outlineTint), CGMutablePath())
                    group.1.move(to: a); group.1.addLine(to: b)
                    groups[key] = group
                }
            }
            return TerraSectorGeometry(colour: nation, wash: wash, outline: outline,
                                       borders: groups.keys.sorted().map { (groups[$0]!.0, groups[$0]!.1 as CGPath) }, ring: ring,
                                       edges: edges, oval: nil)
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
    /// The clouds' prepared noise on the fog grid.
    let fog: TerraFogNoise
    /// The sectors' and cities' emblems.
    let emblems: TerraEmblems
    /// The map edge: the stepped cut along the floor's grid (`TerraEdge`).
    let edge: TerraEdge
    /// The open map's box (`TerraEdge.openBounds`): the camera's limit.
    var bounds: CGRect { edge.openBounds }
    /// The initial-letter tables a new assignment's code is made from (its form's live code).
    let codes: MapOperationCodeTable

    init(map: TerraMap, fog: TerraFogNoise, emblems: TerraEmblems, codes: MapOperationCodeTable) {
        self.map = map
        self.fog = fog
        self.emblems = emblems
        self.codes = codes
        sectors = TerraSectorGeometry.build(map)
        hover = TerraHoverGrid(map: map)
        edge = TerraEdge(map: map)
    }

    /// Reads and builds everything; call off the main thread.
    static func load() throws -> TerraSurfaceData {
        let map = try TerraMap.load()
        return TerraSurfaceData(map: map, fog: try TerraFogNoise.load(map: map), emblems: try TerraEmblems.load(map: map),
                                codes: try MapOperationCodeTable.load())
    }
}
