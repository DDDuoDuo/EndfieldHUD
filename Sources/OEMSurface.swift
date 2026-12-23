import AppKit
import QuartzCore

/// OEM's camera: the plane point under the disc's centre and OEM's zoom
/// (continuous, as OEM's own map).
struct OEMCamera: Equatable {
    var center: CGPoint
    var zoom: Double
}

/// The OEM map's geometry in surface px (the backdrop disc's 860 px square,
/// y down) and plane units (`OEMRegion`'s plane: OEM pixels, y down).
enum OEMProjection {
    static let side = HUDCentreBackdrop.frame.width
    static let centre = CGPoint(x: side / 2, y: side / 2)

    /// Surface px per plane unit at `zoom` (`OEMRules.Camera`).
    static func scale(_ zoom: Double, region: OEMRegion) -> CGFloat {
        CGFloat(pow(2, zoom - Double(region.maxNativeZoom)) * OEMRules.Camera.boxPixels)
    }

    static func zoom(scale: CGFloat, region: OEMRegion) -> Double {
        log2(Double(scale) / OEMRules.Camera.boxPixels) + Double(region.maxNativeZoom)
    }

    static func surface(_ plane: CGPoint, camera: OEMCamera, scale k: CGFloat) -> CGPoint {
        CGPoint(x: centre.x + (plane.x - camera.center.x) * k, y: centre.y + (plane.y - camera.center.y) * k)
    }

    static func plane(_ point: CGPoint, camera: OEMCamera, scale k: CGFloat) -> CGPoint {
        CGPoint(x: camera.center.x + (point.x - centre.x) / k, y: camera.center.y + (point.y - centre.y) / k)
    }

    static func plane(_ rect: CGRect, camera: OEMCamera, scale k: CGFloat) -> CGRect {
        let origin = plane(rect.origin, camera: camera, scale: k)
        return CGRect(x: origin.x, y: origin.y, width: rect.width / k, height: rect.height / k)
    }

    /// The disc's square in plane units.
    static func visible(_ camera: OEMCamera, scale k: CGFloat) -> CGRect {
        plane(CGRect(x: 0, y: 0, width: side, height: side), camera: camera, scale: k)
    }

    /// The disc's middle square in plane units, `OEMRules.Tile.pictureArea`
    /// of its side across: where the map looks for OEM's picture
    static func middle(_ camera: OEMCamera, scale k: CGFloat) -> CGRect {
        let half = side * OEMRules.Tile.pictureArea / 2 / k
        return CGRect(x: camera.center.x - half, y: camera.center.y - half, width: 2 * half, height: 2 * half)
    }

    /// The share of the disc's middle square (`middle`) where OEM's images
    /// show no picture: of `OEMRules.Tile.pictureSamples` × `pictureSamples`
    /// spots across it, those where the images drawn there, together over
    /// black, go over `litLevel` in no colour channel (none there,
    /// transparent, or dark); with `satellite`, whose images draw no rim,
    /// those where they stay under `clearAlpha` (none there, or transparent).
    /// They are layered as the screen layers them and drawn each once,
    /// nearest pixel and with no antialiased edge, as the screen draws its
    /// tiles (neighbours meet with no seam: a spot takes an image only where
    /// its centre lies in the image's rect), into one small sRGB bitmap of
    /// the spots: the base layer's images (`base`: the main floor's, or the
    /// satellite view's), then, where another floor shows (`floor`), the veil
    /// that dims the main floor (`OEMRules.Marker.dimmedFloorBrightness`) and
    /// that floor's images; each list in layer order (coarser under finer),
    /// each image over its plane rect. Nil when that bitmap cannot be made
    static func emptyShare(base: [(image: CGImage, rect: CGRect)], floor: [(image: CGImage, rect: CGRect)]?, satellite: Bool,
                           camera: OEMCamera, scale k: CGFloat) -> Double? {
        let rules = OEMRules.Tile.self, samples = rules.pictureSamples, area = middle(camera, scale: k)
        guard area.width > 0, area.width.isFinite,
              let context = CGContext(data: nil, width: samples, height: samples, bitsPerComponent: 8, bytesPerRow: 0, space: TerraOutlinePainter.colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return nil }
        let square = CGRect(x: 0, y: 0, width: samples, height: samples), unit = CGFloat(samples) / area.width
        context.clear(square)
        context.interpolationQuality = .none
        context.setShouldAntialias(false)
        func draw(_ images: [(image: CGImage, rect: CGRect)]) {
            for item in images where item.rect.intersects(area) {
                // The bitmap's y runs up: the square's top (its least plane y) is its top row
                context.draw(item.image, in: CGRect(x: (item.rect.minX - area.minX) * unit, y: (area.maxY - item.rect.maxY) * unit,
                                                    width: item.rect.width * unit, height: item.rect.height * unit))
            }
        }
        draw(base)
        if let floor {
            // The dimming veil spans the region and the main floor's images: over the square it darkens all drawn so far
            context.setFillColor(HUDColor.black(1 - OEMRules.Marker.dimmedFloorBrightness))
            context.fill(square)
            draw(floor)
        }
        // Each spot's colour is the first three of its four bytes, premultiplied (its images as drawn over black), its alpha the last
        let bytes = data.assumingMemoryBound(to: UInt8.self), row = context.bytesPerRow
        var empty = 0
        for y in 0..<samples {
            for x in 0..<samples {
                let spot = y * row + x * 4
                let shows = satellite ? bytes[spot + 3] >= rules.clearAlpha : max(bytes[spot], bytes[spot + 1], bytes[spot + 2]) > rules.litLevel
                if !shows { empty += 1 }
            }
        }
        return Double(empty) / Double(samples * samples)
    }

    /// The area the centre may stand in: the images of `base`, the base
    /// layer shown (the pan limit: OEM's site limits panning by the images
    /// it shows), widened by `OEMRules.Camera.panMargin` at the scale `k`.
    static func panArea(_ region: OEMRegion, base: OEMTileLayer, scale k: CGFloat) -> CGRect {
        let margin = OEMRules.Camera.panMargin / k
        return (region.coveredBounds(base) ?? region.bounds).insetBy(dx: -margin, dy: -margin)
    }

    /// The camera within the region's zoom range and the pan area of `base`.
    static func constrained(_ camera: OEMCamera, region: OEMRegion, base: OEMTileLayer) -> OEMCamera {
        let zoom = camera.zoom.isFinite ? min(region.maxZoom, max(region.minZoom, camera.zoom)) : region.minZoom
        let area = panArea(region, base: base, scale: scale(zoom, region: region))
        let x = camera.center.x.isFinite ? camera.center.x : area.midX, y = camera.center.y.isFinite ? camera.center.y : area.midY
        return OEMCamera(center: CGPoint(x: min(area.maxX, max(area.minX, x)), y: min(area.maxY, max(area.minY, y))), zoom: zoom)
    }

    /// OEM's first view of a region: its initial view, else the middle of
    /// its main floor's images at its lowest zoom, within the main floor's pan area.
    static func initial(_ region: OEMRegion) -> OEMCamera {
        guard let view = region.initialView, view.x.isFinite, view.z.isFinite, view.zoom.isFinite else {
            let area = region.coveredBounds(region.mainFloor) ?? region.bounds
            return constrained(OEMCamera(center: CGPoint(x: area.midX, y: area.midY), zoom: region.minZoom), region: region, base: region.mainFloor)
        }
        return constrained(OEMCamera(center: region.plane(pixelX: view.x, z: view.z), zoom: view.zoom), region: region, base: region.mainFloor)
    }

    /// The tiles a view shows: the covered tiles of `layer` at its tile zoom
    /// that meet the disc's circle, nearest the centre first, at most `limit`.
    static func tiles(_ region: OEMRegion, layer: OEMTileLayer, camera: OEMCamera, limit: Int = OEMRules.Tile.visibleLimit) -> [OEMTile] {
        let k = scale(camera.zoom, region: region)
        let z = region.tileZoom(for: camera.zoom, layer: layer)
        let radius = side / 2 / k, middle = camera.center
        // The square holds the circle; ask for enough to fill the circle after the corners are dropped.
        return Array(region.tiles(covering: visible(camera, scale: k), z: z, layer: layer, limit: limit * 2).filter { tile in
            let rect = region.tileRect(tile)
            let dx = middle.x - min(rect.maxX, max(rect.minX, middle.x)), dy = middle.y - min(rect.maxY, max(rect.minY, middle.y))
            return dx * dx + dy * dy <= radius * radius
        }.prefix(limit))
    }

    /// The decoded size of a tile at zoom `z`: its region's tile size at the
    /// largest scale the view draws that zoom at (the rounding band's top, or
    /// the region's top zoom on its last level), at `contentsScale`, within OEM's image size.
    static func tilePixels(_ region: OEMRegion, layer: OEMTileLayer, z: Int, contentsScale: CGFloat) -> Int {
        let top = z < layer.maxNativeZoom ? Double(z) + 0.5 : max(Double(z), region.maxZoom)
        let drawn = region.tileSize * region.drawScale(zoom: top, tileZoom: z) * pow(2, Double(region.maxNativeZoom - layer.maxNativeZoom))
        let pixels = drawn * Double(scale(Double(layer.maxNativeZoom), region: region)) * Double(max(1, contentsScale))
        return min(OEMRules.Tile.imagePixels, max(1, Int(pixels.rounded(.up))))
    }
}

/// The OEM map's 2D Map and Satellite view in the centre disc (PLAN.md
/// section 2, D7, D17, D47): OEM's map images, flat and top-down, the points
/// picture, place names and the player marker, dark in both themes. The 3D
/// Map (`OEMSurface3D`) stands over it while it shows; meanwhile this map
/// only loads the region's icons, which the 3D Map draws (`loadIconsOnly`).
///
/// Layers (surface px, the backdrop disc's square): the dark floor (the
/// layer's background), `world` (the base floor's tiles or the satellite
/// view, a dimming veil and another floor's tiles over it, the area borders,
/// an area's flash, the routes, then the points picture) inside `build` (the
/// disc's size, which the intro's build wipes up, `OEMIntro`), the header
/// veil, then `overlay` (the place names, the hovered and the selected
/// marker, the player). `world` and `overlay` carry the camera's one affine transform;
/// names, markers, line widths, dashes, dots and bubbles keep their size
/// through counter-scales set only when the zoom changes.
///
/// Performance: a camera event moves two layers (and, on a zoom, the shown
/// marks' scales); tiles are worked out at most every
/// `OEMRules.Tile.gestureRefresh` while a gesture runs, and installed at most
/// `OEMRules.Budget.imageInstallsPerFrame` per frame. Images download and
/// decode in `OEMLoader`; the points picture is painted on the map's own paint
/// queue (`OEMSurface.paintQueue`, never Map's, which `releaseSharedData`
/// drains) through `WorldMapPaintScheduler`, at a lower scale during a gesture
/// and sharp at settle. Names are drawn once at their fixed size; at settle
/// every name on the disc shows, overlapping or not (D47).
final class OEMSurface {
    typealias Painter = WorldMapPaintScheduler<OEMPointsPicture>
    /// The OEM map's own paint queue: the points picture never waits on Map's.
    static let paintQueue = DispatchQueue(label: "EndfieldHUD.OEM-paint", qos: .userInitiated)

    /// What the filter panel, the progress and the open card ask the map to
    /// show: the types drawn, the Collected ticks and next goals, stacking,
    /// and the route ends drawn although filtered out.
    struct Filter: Equatable {
        var types: Set<String> = []
        var collected: Set<String> = []
        var hidesCollected = false
        /// OEM's next goals (point IDs): each stands on its own, in the goal look (X4).
        var goals: Set<String> = []
        /// Stacking (OEM's 点位聚合): off draws every point on its own.
        var stacks = OEMRules.Display.stacks
        /// Points drawn although their type is hidden, or they are collected
        /// and hidden (indices into the region's points): the open card's
        /// route ends (X6). Each stands on its own.
        var extras: Set<Int> = []

        /// Whether the filters draw the point at `index`.
        func shows(_ point: OEMPoint, index: Int) -> Bool {
            extras.contains(index) || (types.contains(point.type) && !(hidesCollected && collected.contains(point.id)))
        }
    }

    /// A group's points spread in a ring around its spot (plane), each its own marker.
    struct Spread: Equatable {
        let members: [Int]
        let anchor: CGPoint
    }

    let layer = HUDSelfScaledLayer()
    /// The camera came to rest (a drag, wheel, pinch or key gesture's end, an animated move's landing).
    var onCameraSettled: (() -> Void)?
    /// A points picture landed (tests, previews).
    var onPicture: (() -> Void)?

    private let env: HUDDesignEnvironment
    private let loader: OEMLoader
    private let ambient: () -> Bool
    /// Screen points per box px where the disc shows (`siteZoom`).
    private let screenScale: () -> CGFloat
    private(set) var contentsScale: CGFloat

    private let world = HUDLayer.plain("oem.world")
    /// The disc-sized layer around `world` (whose own bounds are empty): the intro's build wipes it.
    private let build = HUDLayer.plain("oem.build")
    private let baseTiles = HUDLayer.plain("oem.tiles.base")
    private let dim = HUDLayer.plain("oem.tiles.dim")
    private let floorTiles = HUDLayer.plain("oem.tiles.floor")
    /// The area borders and the routes, on the plane under the points picture.
    private let borderHost = HUDLayer.plain("oem.borders")
    private let routeHost = HUDLayer.plain("oem.routes")
    private let scrim = HUDLayer.plain("oem.scrim")
    private let overlay = HUDLayer.plain("oem.overlay")
    private let picture = HUDLayer.plain("oem.points")
    private let labelLayer = HUDLayer.plain("oem.labels")
    /// One layer per kind of name under `labelLayer`, so OEM's swap fades one out and the other in.
    private let siteLabels = HUDLayer.plain("oem.labels.site")
    private let subLabels = HUDLayer.plain("oem.labels.sub")
    private let hoverMark = Focus(name: "oem.hover")
    private let selectedMark = Focus(name: "oem.selected")
    /// The point the shown picture left to the card's mark, once the card
    /// closed or moved on: drawn in its look until the next picture draws it.
    private let leftMark = Focus(name: "oem.left")
    private var player: CALayer?
    /// The player arrow's glyph, the part of the marker that turns (found as the marker is made)
    private var playerGlyph: CALayer?
    /// The way the glyph was last turned to (`WorldMapPinMarker.playerTurn`): once its turn has landed it points there
    private var playerWay: CGFloat?

    private(set) var region: OEMRegion?
    private(set) var camera = OEMCamera(center: .zero, zoom: 0)
    private(set) var floorID = OEMRules.Channel.mainFloor
    /// The satellite view is chosen; it shows on the main floor of a region that has it.
    private(set) var satellite = false
    private(set) var night = false
    private var types = OEMTypes(all: [:])
    private(set) var content: OEMRegionContent?
    private(set) var filter = Filter()
    private(set) var isActive = false
    private var imagesReleased = false

    // MARK: State: points

    private let painter = Painter(queue: OEMSurface.paintQueue)
    /// Confined to `paintQueue`.
    private let paintCache = OEMPointsPainter.Cache()
    private(set) var shown: OEMPointsPicture?
    /// Raised by anything the picture shows (data, filters, floor, icons, style).
    private var contentRevision = 0
    /// Raised by what decides the filtered points (data, shown types, hidden collected points).
    private var filterRevision = 0
    /// Raised by another region or its points landing (the painter's groups all go).
    private var dataRevision = 0
    /// The region's icons by path, held while the page shows (the panel and
    /// the card reuse them; tile churn in the loader's memory never evicts them).
    private var icons: [String: CGImage] = [:]
    /// Icons found nowhere on this Mac (newer than the built-in copy and
    /// never downloaded): the network is asked for these only.
    private var iconMisses: [(request: OEMImageRequest, path: String, type: String)] = []
    /// Network icon requests by key: the path they bring.
    private var iconRequests: [String: String] = [:]
    /// Raised by a region change and a release of the images: a batch of
    /// icons or stand-ins asked for before lands only while it is current.
    private var localToken = 0
    /// Built-in stand-in tiles asked for and not landed yet.
    private var standInsAsked: Set<String> = []
    /// The view's tiles were worked out for the shown region (`refreshTiles`).
    private var tilesAsked = false
    /// Wanted tiles of the built-in copy the loader reads with the rest
    /// (OEM's coarsest zooms), not in yet; and those it could not read.
    private var localPending: Set<String> = []
    private var localMisses: Set<String> = []
    /// The view's local images were in at the last look (`noteLocalImages`).
    private var localImagesNoted = false
    /// The view's local images came in (`showsLocalImages`).
    var onLocalImages: (() -> Void)?
    /// The region's icon batch is out: the points picture waits for it, so
    /// markers never draw for a moment without their icons (a first open, a
    /// return to the module after its images were let go).
    private var awaitingIcons = false
    /// The region's icon batch for its points has landed (or needed nothing):
    /// markers draw with their icons from now on (the 3D Map waits for it, as the picture does).
    private(set) var iconsLanded = false
    /// The icons landed (in one batch, or one from the network): the panel and the card follow.
    var onIconsLanded: (() -> Void)?

    // MARK: State: tiles

    private struct TileKey: Hashable {
        let layer: String
        let tile: OEMTile
        /// A satellite image: it draws over the main floor's image of its zoom standing under it.
        let satellite: Bool
    }
    private final class TileEntry {
        let layer: CALayer
        let rect: CGRect
        let base: Bool
        var bytes = 0
        var loaded: Bool { bytes > 0 }
        init(layer: CALayer, rect: CGRect, base: Bool) { self.layer = layer; self.rect = rect; self.base = base }
    }
    private struct Wanted {
        let request: OEMImageRequest
        let base: Bool
        let rect: CGRect
    }
    private var tiles: [TileKey: TileEntry] = [:]
    /// The view's tiles, by key, and in priority order.
    private var wanted: [TileKey: Wanted] = [:]
    private var wantedOrder: [TileKey] = []
    /// Requests the loader may land: wanted tiles and the coarser ones under them.
    private var requestTiles: [String: (key: TileKey, wanted: Wanted)] = [:]
    /// Tiles whose image is in hand (landed, read with the stand-ins, or
    /// found in the loader's memory), in install order. Each keeps its image
    /// until it installs or is let go, never read back from the loader's
    /// memory, which may have dropped it (after a memory note from macOS it
    /// can keep nothing at all)
    private var installQueue: [(key: TileKey, image: CGImage)] = []
    private var installWork: DispatchWorkItem?
    private var tileRefresh: DispatchWorkItem?
    private var lastTileRefresh: CFTimeInterval = 0
    private(set) var heldTileBytes = 0

    // MARK: State: camera and names

    private var drag: (start: CGPoint, center: CGPoint, moved: Bool, cutMove: Bool)?
    private var appliedScale: CGFloat = 0
    private var moveToken = 0
    private var moving = false
    /// The move running is Follow's (`setCamera(follows:)`), which Follow's zoom carries on.
    private var followsMove = false
    /// The 2D map that took the 3D Map's place zooms out to OEM's picture
    /// (`zoomOutToPicture`), and its look at the middle waiting for the next run-loop turn
    private var seeksPicture = false
    private var pictureLook: DispatchWorkItem?
    private struct Label {
        let source: OEMLabel
        let text: String
        let plane: CGPoint
        var size: CGSize?
        var mark: CALayer?
    }
    private var labels: [Label] = []
    private var places: OEMPlaces?
    private(set) var shownLabels: [Int] = []
    /// The kind of names shown and the camera zoom it was picked at (nil
    /// until the region's first settle), and every name not hidden: the
    /// shown ones and, after a swap, the other kind's fading out with their layer.
    private var labelPick: (kind: OEMLabel.Kind, zoom: Double)?
    private var visibleLabels: Set<Int> = []
    /// When the names a swap left fading out are gone from view: a settle
    /// before then leaves them to fade, as OEM's site leaves its old names
    /// in place until its fade's end.
    private var labelFadeEnds: CFTimeInterval = 0
    private(set) var hovered: Int?
    private(set) var selected: Int?
    /// The open ring: it closes on a zoom, a region, floor or filter change, or `closeSpread`.
    private(set) var spread: Spread?
    /// An area's outline flashing after a jump (its fill and its glowing
    /// line in one layer), and the work that removes it.
    private var flash: (layer: CALayer, line: CAShapeLayer)?
    private var flashWork: DispatchWorkItem?
    private var playerPlane: CGPoint?

    // MARK: State: map switches and routes

    /// OEM's 地区边界显示 and 地区名称显示 (`setBorders`, `setShowsNames`).
    private(set) var showsBorders = OEMRules.Display.showsBorders
    private(set) var showsNames = OEMRules.Display.showsNames
    /// Every area's outline (the fill with its hairline, and the line), and
    /// the work that removes them once faded out.
    private var borders: (group: CALayer, fill: CAShapeLayer, line: CAShapeLayer)?
    private var bordersWork: DispatchWorkItem?
    /// The routes shown, by point ID: the card's point's and the hovered one's (X5).
    private var routeDrawings: [String: OEMRouteDrawing] = [:]
    /// The point under the pointer whose routes show (nil: none, or no routes).
    private var hoverRoutePoint: String?
    /// Routes are built on the next run-loop turn, never inside the click or hover that asks for them.
    private var routeWork: DispatchWorkItem?

    /// `screenScale`: the page's (its context's projection of the disc's middle row); a
    /// surface with no page on screen (tests, benchmarks) draws a box px as a point.
    init(env: HUDDesignEnvironment, loader: OEMLoader, ambient: @escaping () -> Bool = { HUDRuntimeAppearance.ambientEnabled },
         screenScale: @escaping () -> CGFloat = { 1 }) {
        self.env = env; self.loader = loader; self.ambient = ambient; self.screenScale = screenScale
        contentsScale = env.renderScale
        let side = OEMProjection.side
        HUDMotion.perform {
            layer.name = "oem.surface"; layer.bounds = CGRect(x: 0, y: 0, width: side, height: side); layer.masksToBounds = true
            // The dark floor under the images, in both themes (D17); missing tiles stay transparent over it.
            layer.backgroundColor = WorldMapCanvas.well
            for item in [world, overlay] { item.anchorPoint = .zero; item.position = .zero; item.bounds = .zero }
            for item in [baseTiles, dim, floorTiles, borderHost, routeHost, labelLayer, siteLabels, subLabels] { item.anchorPoint = .zero; item.bounds = .zero }
            [siteLabels, subLabels].forEach(labelLayer.addSublayer)
            dim.backgroundColor = HUDColor.black(1)
            dim.opacity = Float(1 - OEMRules.Marker.dimmedFloorBrightness)
            dim.isHidden = true
            picture.anchorPoint = .zero; picture.contentsGravity = .resize
            picture.minificationFilter = .linear; picture.magnificationFilter = .linear
            [baseTiles, dim, floorTiles, borderHost, routeHost, picture].forEach(world.addSublayer)
            build.frame = layer.bounds
            build.addSublayer(world)
            scrim.contentsGravity = .resize; scrim.isHidden = true
            [labelLayer, leftMark.mark, hoverMark.mark, selectedMark.mark].forEach(overlay.addSublayer)
            // The veil darkens the images and the points under the header;
            // the names, the hovered and selected markers and the player stand over it (D47).
            [build, scrim, overlay].forEach(layer.addSublayer)
        }
        painter.hasData = { [unowned self] in region != nil && content != nil && !awaitingIcons }
        painter.needsPaint = { [unowned self] in pointsNeedPaint }
        painter.prepare = { [unowned self] job in preparePoints(job) }
        painter.install = { [unowned self] output, job in installPoints(output, job: job) }
    }

    deinit {
        painter.deactivate()
        installWork?.cancel(); tileRefresh?.cancel(); labelsWork?.cancel(); bordersWork?.cancel(); routeWork?.cancel(); pictureLook?.cancel()
    }

    // MARK: Data

    /// Shows `region` at `camera` (its initial view when nil), on `floor`
    /// where the region has it (else its main floor), with the satellite
    /// view chosen when `satellite` (as `setSatellite` chooses it), and no
    /// points until `setContent`. The camera keeps to the pan area of the
    /// images shown on that floor. Its tiles start loading; a zoom out to
    /// OEM's picture ends (`stopPictureZoom`)
    func show(region next: OEMRegion, types: OEMTypes, places: OEMPlaces?, camera start: OEMCamera? = nil, floor: String? = nil,
              satellite chosen: Bool = false, night: Bool = false) {
        stopPictureZoom()
        moveToken += 1; moving = false; drag = nil
        localToken += 1; standInsAsked = []; iconMisses = []; awaitingIcons = false; iconsLanded = false
        tilesAsked = false; localPending = []; localMisses = []; localImagesNoted = false
        region = next; self.types = types; self.places = places
        floorID = floor.flatMap { next.floor($0)?.id } ?? next.mainFloor.id
        satellite = chosen; self.night = night
        content = nil
        contentRevision += 1; filterRevision += 1; dataRevision += 1
        hovered = nil; selected = nil; shown = nil; spread = nil
        removeFlash()
        removeBorders()
        hoverRoutePoint = nil
        removeRoutes()
        HUDMotion.perform {
            removeTiles()
            [world, overlay].forEach { HUDMotion.removeAnimations(in: $0) }
            picture.contents = nil
            [hoverMark, selectedMark, leftMark].forEach { $0.hide() }
            labels.forEach { $0.mark?.removeFromSuperlayer() }
            dim.frame = (next.coveredBounds(next.mainFloor) ?? next.bounds).union(next.bounds)
        }
        labels = []; shownLabels = []; visibleLabels = []; labelPick = nil
        camera = limited(start ?? OEMProjection.initial(next), in: next)
        appliedScale = 0
        applyCamera(animated: false)
        applyFloorLayers()
        painter.invalidate()
        refreshTiles()
    }

    /// The region's points and names landed.
    func setContent(_ next: OEMRegionContent) {
        guard let region, next.regionID == region.id else { return }
        content = next
        contentRevision += 1; filterRevision += 1; dataRevision += 1
        buildLabels(next.labels, region: region)
        scheduleLabels()
        buildBorders(fading: false)
        // Routes of the old content's points go; the card's and the hovered point's come back from the new.
        removeRoutes()
        syncRoutes()
        // The icon batch first: the picture waits for it.
        iconsLanded = false
        loadIcons()
        painter.invalidate()
    }

    /// The decoded size of an icon: the map's bare icon at the backing scale
    /// (the panel and the card draw the same copy smaller).
    private var iconPixels: Int { Int((OEMRules.Marker.bareSize.width * contentsScale).rounded(.up)) }

    /// Every icon and sub icon of the region's types, and the routes' unlock
    /// bubble, in one batch, from memory, the built-in copy or the disk; it
    /// lands once, merged in one step with one paint (the points picture
    /// waits for it). What is found nowhere waits for the network
    /// (`pushWanted`), the shown types first.
    private func loadIcons() {
        guard isActive || loadsIconsOnly, !imagesReleased, let region, let content else { return }
        let token = localToken, regionID = region.id, pixels = iconPixels
        var paths: [String: String] = [:], owners: [String: String] = [:], requests: [OEMImageRequest] = []
        for key in content.typeKeys {
            guard let type = types[key] else { continue }
            // The icons' addresses were checked with `type.json` (`OEMType.iconURL`).
            func ask(_ path: String, _ url: URL) {
                guard icons[path] == nil else { return }
                let request = OEMImageRequest.icon(url, maximumPixelSize: pixels)
                guard paths[request.key] == nil else { return }
                paths[request.key] = path; owners[request.key] = key; requests.append(request)
            }
            ask(type.icon, type.iconURL)
            if let path = type.subIcon, let url = type.subIconURL { ask(path, url) }
        }
        // The bubble's address was checked with the manifest (`OEMBehaviorIndex.unlockIcon`).
        if let path = content.routes.unlockIcon, icons[path] == nil, let request = OEMImageRequest.icon(path, maximumPixelSize: pixels),
           paths[request.key] == nil {
            paths[request.key] = path; owners[request.key] = ""; requests.append(request)
        }
        awaitingIcons = !requests.isEmpty
        guard !requests.isEmpty else {
            // Every icon was here already: the batch counts as landed.
            if !iconsLanded { iconsLanded = true; onIconsLanded?() }
            return
        }
        loader.loadLocal(requests) { [weak self] found, misses in
            guard let self, self.localToken == token, self.isActive || self.loadsIconsOnly, !self.imagesReleased, self.region?.id == regionID else { return }
            self.awaitingIcons = false
            self.iconsLanded = true
            for (key, image) in found { if let path = paths[key] { self.icons[path] = image } }
            self.iconMisses = misses.compactMap { request in paths[request.key].map { (request, $0, owners[request.key] ?? "") } }
            if !found.isEmpty { self.contentRevision += 1 }
            // The picture that waited for the batch is painted now, with its icons.
            if self.isActive { self.painter.requestPaint() }
            // The batch is told even when it found nothing here (the 3D Map's markers wait for it).
            self.onIconsLanded?()
            if !found.isEmpty { self.applyBubbles() }
            self.pushWanted()
        }
    }

    private var labelsWork: DispatchWorkItem?

    /// New names are drawn on the next run-loop turn, never inside the
    /// region change or data landing that brought them.
    private func scheduleLabels() {
        labelsWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.labelsWork = nil; self?.settleLabels() }
        labelsWork = work
        DispatchQueue.main.async(execute: work)
    }

    /// The locale of the place names shown.
    var placesLocale: String? { places?.locale }

    /// Place names in another locale (the app language changed).
    func setPlaces(_ next: OEMPlaces?) {
        guard next?.locale != places?.locale else { return }
        places = next
        guard let region, let content else { return }
        buildLabels(content.labels, region: region)
        scheduleLabels()
    }

    /// New filters, ticks, goals or stacking. Goals and stacking change only
    /// the looks and the markers (no regroup; the groups of each level are
    /// kept for when stacking comes back). Route ends only add points, so an
    /// open ring stays (a card opened from it). An open ring keeps the members
    /// the new filters still show (a member collected under Hide collected
    /// leaves it) and closes below two. The card's point shows its new state
    /// at once, and a route whose point was uncollected draws in again.
    func setFilter(_ next: Filter) {
        guard next != filter else { return }
        let refilters = next.types != filter.types || next.hidesCollected != filter.hidesCollected
            || (next.hidesCollected && next.collected != filter.collected)
        let typesChanged = next.types != filter.types
        let previous = filter
        filter = next
        contentRevision += 1
        if refilters || next.extras != previous.extras { filterRevision += 1 }
        if refilters, let open = spread {
            let left = open.members.filter { index in point(index).map { next.shows($0, index: index) } ?? false }
            spread = left.count > 1 ? Spread(members: left, anchor: open.anchor) : nil
        }
        painter.invalidate()
        if typesChanged { pushWanted() }
        // The card's point (and one the picture still leaves to its mark) shows its new state before the picture repaints.
        if selected != nil || shown?.omitted != nil { showSelected() }
        let uncollected = previous.collected.subtracting(next.collected)
        if !uncollected.isEmpty { for (id, drawing) in routeDrawings where uncollected.contains(id) { drawIn(drawing) } }
    }

    /// The region's point at `index`, when it has one.
    private func point(_ index: Int) -> OEMPoint? {
        guard let content, content.points.indices.contains(index) else { return nil }
        return content.points[index]
    }

    /// Another floor: its images over the dimmed main floor, points on other
    /// floors grey. An open ring closes, unless the floor follows a click on
    /// one of its members (`keepsRing`, X9: the ring may hold several floors).
    /// The camera keeps to the pan area of the images now shown (`keepInside`);
    /// a zoom out to OEM's picture ends
    func setFloor(_ id: String, keepsRing: Bool = false) {
        guard let region, region.floor(id) != nil, id != floorID else { return }
        stopPictureZoom()
        floorID = id
        if !keepsRing { spread = nil }
        contentRevision += 1
        applyFloorLayers()
        keepInside()
        painter.invalidate()
        refreshTiles()
    }

    /// A website update changes only the imagery. Keep the camera, points
    /// and current floor, including while the 3D view is over the map.
    func updateSatellite(_ next: OEMRegion) {
        guard region?.id == next.id else { return }
        region = next
        guard showsSatellite else { return }
        keepInside()
        refreshTiles()
    }

    /// The satellite view chosen or not; the camera keeps to the pan area of
    /// the images now shown (`keepInside`); a zoom out to OEM's picture ends
    func setSatellite(_ on: Bool, night: Bool = false) {
        let switchesView = on != satellite
        let switchesLight = night != self.night && showsSatellite && region?.lighting != nil
        self.night = night
        guard switchesView || switchesLight else { return }
        if switchesView {
            stopPictureZoom()
            satellite = on
            keepInside()
        }
        refreshTiles()
    }

    /// The satellite view shows: chosen, on the main floor of a region that has it.
    var showsSatellite: Bool { satellite && region?.hasSatellite == true && floorID == region?.mainFloor.id }

    /// The images the view stands on: the satellite view while it shows,
    /// else the main floor (under another floor's images too).
    private func baseLayer(of region: OEMRegion) -> OEMTileLayer {
        if showsSatellite {
            if let pair = region.lighting { return night ? pair.night : pair.day }
            if let view = region.satellite { return view }
        }
        return region.mainFloor
    }

    /// `next` within the region's zoom range and the pan area of the images
    /// shown: OEM's site limits panning by the images it shows.
    private func limited(_ next: OEMCamera, in region: OEMRegion) -> OEMCamera {
        OEMProjection.constrained(next, region: region, base: baseLayer(of: region))
    }

    /// Once the images shown change, a camera outside their pan area moves
    /// inside it at once, with no glide (as OEM's site does): the map after
    /// the satellite view brings a camera past the map's edge back inside.
    /// A camera already inside stays where it is.
    private func keepInside() {
        guard let region, limited(camera, in: region) != camera else { return }
        setCamera(camera, animated: false)
    }

    private func applyFloorLayers() {
        let other = floorID != region?.mainFloor.id
        HUDMotion.perform { dim.isHidden = !other; floorTiles.isHidden = !other }
    }

    /// The theme colour the goal, collected and count accents, the area
    /// borders and the butterfly routes use (D6).
    private var accent = HUDColor.yellow

    /// A new theme colour paints the points picture again and recolours the borders and routes.
    func setAccent(_ value: CGColor) {
        guard value != accent else { return }
        accent = value
        contentRevision += 1
        painter.invalidate()
        if let borders { HUDMotion.perform { colourBorders(borders) } }
        routeDrawings.values.forEach { $0.recolour(routeColour) }
    }

    /// The header veil (`WorldMapCanvas.headerScrim`) over the images and the points picture, under every name (D47)
    func setHeaderScrim(_ image: CGImage?, frame: CGRect) {
        HUDMotion.perform { scrim.frame = frame; scrim.contents = image; scrim.isHidden = image == nil }
    }

    // MARK: Lifecycle

    func activate() {
        guard !isActive else { return }
        isActive = true
        loadsIconsOnly = false
        loader.onImage = { [weak self] request, result in self?.imageLanded(request, result) }
        if imagesReleased { restoreImages() }
        // The icons a module leave let go of (or that landed while inactive) come back in one batch.
        loadIcons()
        refreshTiles()
        painter.activate()
        settleLabels()
        // Routes a leave cut short are built; shown ones get their band back.
        syncRoutes()
        updatePulse()
    }

    /// Stops painting, tile work and moves: nothing installs into the page
    /// while it leaves; an animated move lands where it was going, and a zoom
    /// out to OEM's picture ends. Borders fading out go at once; routes stay,
    /// drawn whole, with no band
    func deactivate() {
        isActive = false
        stopPictureZoom()
        removeFlash()
        if bordersWork != nil { removeBorders() }
        routeWork?.cancel(); routeWork = nil
        routeDrawings.values.forEach { $0.stopAnimations() }
        painter.deactivate()
        installWork?.cancel(); installWork = nil; installQueue = []
        tileRefresh?.cancel(); tileRefresh = nil
        drag = nil
        settleMove()
        hover(at: nil)
        updatePulse()
    }

    /// The page left: the points picture, the names' glyph buffers, the
    /// marker pictures, the icons and the tile images waiting to install are
    /// let go; a later `activate` builds them again. The tiles stay
    /// installed, their layers holding their images (at most
    /// `OEMRules.Tile.heldBytes`), so the map shows at once when the page
    /// enters again
    func releaseImages() {
        guard !isActive, !imagesReleased else { return }
        imagesReleased = true
        loadsIconsOnly = false
        removeFlash()
        if bordersWork != nil { removeBorders() }
        routeWork?.cancel(); routeWork = nil
        routeDrawings.values.forEach { $0.stopAnimations() }
        localToken += 1; standInsAsked = []; awaitingIcons = false; iconsLanded = false
        tilesAsked = false; localPending = []; localImagesNoted = false
        paintCache.release(on: Self.paintQueue)
        installQueue = []; installWork?.cancel(); installWork = nil
        HUDMotion.perform {
            picture.contents = nil
            labels.forEach { $0.mark?.sublayers?.forEach { $0.contents = nil } }
            [hoverMark, selectedMark, leftMark].forEach { $0.hide() }
        }
        icons = [:]; iconRequests = [:]; iconMisses = []
        applyBubbles()
        shown = nil
    }

    /// While the 3D Map stands over the inactive 2D map, the region's icons
    /// still load and land (the 3D Map's markers draw with them,
    /// `onIconsLanded`); no tile, picture or name work runs, the loader is
    /// asked for icons only, and a zoom out to OEM's picture ends. `activate` ends it
    private(set) var loadsIconsOnly = false

    func loadIconsOnly() {
        guard !isActive, !loadsIconsOnly else { return }
        stopPictureZoom()
        loadsIconsOnly = true
        loader.onImage = { [weak self] request, result in self?.imageLanded(request, result) }
        if imagesReleased { restoreImages() }
        loadIcons()
        pushWanted()
    }

    private func restoreImages() {
        imagesReleased = false
        HUDMotion.perform { labels.forEach { $0.mark?.sublayers?.forEach { $0.setNeedsDisplay() } } }
        painter.invalidate()
    }

    /// The backing scale of a box px: names, markers and images follow.
    func setContentsScale(_ value: CGFloat) {
        guard value.isFinite, value > 0, value != contentsScale else { return }
        contentsScale = value
        HUDMotion.perform {
            labels.forEach { label in label.mark.map { env.applyScale(to: $0) } }
            player.map { env.applyScale(to: $0) }
        }
        contentRevision += 1
        painter.invalidate()
        refreshTiles()
    }

    // MARK: Camera

    /// Surface px per plane unit now.
    var scale: CGFloat { region.map { OEMProjection.scale(camera.zoom, region: $0) } ?? 1 }

    /// A gesture's step: the camera moves at once (the picture repaints at a lower scale meanwhile).
    private func move(to next: OEMCamera) {
        guard let region else { return }
        let constrained = limited(next, in: region)
        guard constrained != camera else { return }
        if constrained.zoom != camera.zoom { dropSpread() }
        camera = constrained
        if isActive { painter.interacting = true }
        painter.exactRequested = false
        applyCamera(animated: false)
        painter.requestPaint()
        scheduleTileRefresh()
    }

    /// An animated move (Follow, a group's zoom, an area jump), over
    /// `duration` (`WorldMapLayerCoordinates`' own move unless Follow glides
    /// with the player marker); Reduce Motion lands at once. It settles as a
    /// gesture's end when it lands, and ends a zoom out to OEM's picture,
    /// unless it is Follow's move at the zoom shown. `follows`: Follow's move
    /// to the player, which Follow's zoom carries on (`zoomAboutPlayer`)
    func setCamera(_ next: OEMCamera, animated: Bool, duration: TimeInterval = WorldMapLayerCoordinates.moveDuration, follows: Bool = false) {
        // Follow's move at the zoom shown keeps the player in the middle, and the zoom out goes on about it
        if !follows || next.zoom != camera.zoom { stopPictureZoom() }
        flyTo(next, animated: animated, duration: duration, follows: follows)
    }

    /// `setCamera`'s move, which a step of the zoom out to OEM's picture takes too
    private func flyTo(_ next: OEMCamera, animated: Bool, duration: TimeInterval = WorldMapLayerCoordinates.moveDuration, follows: Bool = false) {
        guard let region else { return }
        let constrained = limited(next, in: region)
        settleMove()
        guard constrained != camera else { return }
        if constrained.zoom != camera.zoom { dropSpread() }
        camera = constrained
        fly(animated: animated, clock: (0, duration), follows: follows)
    }

    /// The camera as set goes on the layers: a move over `clock` (begin 0:
    /// as it commits) from `start`, the camera's centre when the clock began
    /// (nil: as drawn now); at once when it does not fly. It settles as a
    /// gesture's end when it lands.
    private func fly(animated: Bool, clock: (begin: CFTimeInterval, duration: TimeInterval), from start: CGPoint? = nil, follows: Bool) {
        let flies = animated && !env.reducesMotion && isActive
        let left = clock.begin > 0 ? clock.begin + clock.duration - world.convertTime(CACurrentMediaTime(), from: nil) : clock.duration
        painter.exactRequested = false
        painter.cameraAnimationEnds = flies ? CACurrentMediaTime() + left : 0
        applyCamera(animated: flies, duration: clock.duration, start: start.map { ($0, clock.begin) })
        guard flies else { endGesture(); return }
        moving = true
        followsMove = follows
        moveToken += 1
        let token = moveToken
        DispatchQueue.main.asyncAfter(deadline: .now() + left) { [weak self] in
            guard let self, self.moveToken == token, self.moving, self.isActive else { return }
            self.moving = false
            self.endGesture()
        }
    }

    /// An animated move still running lands where it is on screen now (a gesture took over).
    @discardableResult private func settleMove() -> Bool {
        guard moving, let region else { return false }
        moving = false; moveToken += 1
        let shown = world.presentation() ?? world
        let transform = shown.affineTransform(), position = shown.position
        if transform.a.isFinite, transform.a > 0 {
            let k = transform.a
            let center = CGPoint(x: (OEMProjection.centre.x - position.x) / k, y: (OEMProjection.centre.y - position.y) / k)
            camera = limited(OEMCamera(center: center, zoom: OEMProjection.zoom(scale: k, region: region)), in: region)
        }
        applyCamera(animated: false)
        return true
    }

    /// One transaction: `world` and `overlay` take the camera's affine
    /// transform; a new zoom sets the shown marks' counter-scale. Animated,
    /// they move from where they are drawn, or with `start` on a clock begun
    /// at its time (both layers keep the surface's clock) from its centre at
    /// this zoom.
    private func applyCamera(animated: Bool, duration: TimeInterval = WorldMapLayerCoordinates.moveDuration,
                             start: (center: CGPoint, begin: CFTimeInterval)? = nil) {
        let k = scale
        func position(_ center: CGPoint) -> CGPoint { CGPoint(x: OEMProjection.centre.x - center.x * k, y: OEMProjection.centre.y - center.y * k) }
        let transform = CGAffineTransform(scaleX: k, y: k)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for item in [world, overlay] {
            // Only a move needs its start (a pan or a wheel step lands at once)
            let from = animated ? start.map {
                WorldMapLayerCoordinates.Presentation(position: position($0.center), bounds: item.bounds, anchorPoint: item.anchorPoint, transform: transform)
            } ?? WorldMapLayerCoordinates.capture(item) : nil
            WorldMapLayerCoordinates.apply(item, position: position(camera.center), transform: transform, from: from,
                                           duration: duration, begin: start?.begin ?? 0)
        }
        if appliedScale != k {
            appliedScale = k
            // The flash's, the borders' and the routes' lines keep their screen size (they lie in plane units).
            applyFlashScale(k)
            applyBorderScale(k)
            routeDrawings.values.forEach { $0.applyScale(k) }
            let counter = Self.counterScale(k)
            for index in visibleLabels { labels[index].mark?.transform = counter }
            [hoverMark.mark, selectedMark.mark, leftMark.mark].forEach { $0.transform = counter }
            player?.transform = counter
        }
        CATransaction.commit()
    }

    private static func counterScale(_ k: CGFloat) -> CATransform3D { CATransform3DMakeScale(1 / k, 1 / k, 1) }

    var isDragging: Bool { drag != nil }
    var isMoving: Bool { moving }

    /// A press on the map: an animated move lands where it is first, and a
    /// zoom out to OEM's picture ends
    func beginDrag(at point: CGPoint) {
        stopPictureZoom()
        let cutMove = settleMove()
        drag = (point, camera.center, false, cutMove)
    }

    /// Pans once the press moved past `HUDMapGestures.dragThreshold`; returns
    /// whether the press is a pan
    @discardableResult func drag(to point: CGPoint) -> Bool {
        guard var current = drag, point.x.isFinite, point.y.isFinite else { return false }
        if !current.moved {
            guard abs(point.x - current.start.x) + abs(point.y - current.start.y) > HUDMapGestures.dragThreshold else { return false }
            current.moved = true; drag = current
            hover(at: nil)
        }
        let k = scale
        move(to: OEMCamera(center: CGPoint(x: current.center.x - (point.x - current.start.x) / k,
                                           y: current.center.y - (point.y - current.start.y) / k), zoom: camera.zoom))
        return true
    }

    /// Ends a press: its start point for a click, nil for a pan (the camera
    /// settles). A press that cut a move short settles the camera where it stopped
    @discardableResult func endDrag() -> CGPoint? {
        guard let current = drag else { return nil }
        drag = nil
        if current.moved || current.cutMove { endGesture() }
        return current.moved ? nil : current.start
    }

    /// Drops a press without settling (input suspended). Returns whether the
    /// camera moved (or a move was cut short) and needs `endGesture`
    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        return current.moved || current.cutMove
    }

    /// Zooms by `factor` keeping the plane point under `point` in place.
    func zoom(at point: CGPoint, factor: Double) { zoom(factor, about: .pointer(point)) }

    /// Follow's zoom: by `factor` about the player arrow as drawn, which keeps
    /// its spot on screen. Follow's move still running (with a reading's
    /// glide, or alone toward the arrow) goes on from the zoomed view on its
    /// own clock, never restarting its pace, to where it was going: the
    /// arrow in the middle. The arrow's glide runs on as it is (it lies on
    /// the plane, which a zoom never moves). False while the arrow is hidden
    /// (nothing zoomed).
    func zoomAboutPlayer(factor: Double) -> Bool {
        guard let drawn = drawnPlayerPoint else { return false }
        let follow = moving && followsMove ? WorldMapLayerCoordinates.clock(world) : nil, end = camera.center
        zoom(factor, about: .plane(drawn))
        guard let follow, let region else { return true }
        let elapsed = follow.begin > 0 ? world.convertTime(CACurrentMediaTime(), from: nil) - follow.begin : 0
        let eased = CGFloat(WorldMapLayerCoordinates.eased(elapsed / follow.duration))
        let next = limited(OEMCamera(center: end, zoom: camera.zoom), in: region)
        guard eased < 1, next != camera else { return true }
        // The path on that clock that passes the zoomed view now and ends there: where it stood as the clock began.
        let now = camera.center, start = CGPoint(x: (now.x - next.center.x * eased) / (1 - eased), y: (now.y - next.center.y * eased) / (1 - eased))
        camera = next
        fly(animated: true, clock: follow, from: start, follows: true)
        return true
    }

    /// What a zoom step keeps in place: the plane point under a surface
    /// point, or a plane point where it stands on screen.
    private enum ZoomPivot {
        case pointer(CGPoint)
        case plane(CGPoint)
    }

    /// A zoom step (the wheel, a pinch, the keys, Follow's zoom) ends a zoom out to OEM's picture
    private func zoom(_ factor: Double, about pivot: ZoomPivot) {
        guard let region, factor.isFinite, factor > 0 else { return }
        stopPictureZoom()
        settleMove()
        // The pivot on screen and on the plane, once a move in flight has landed.
        let point: CGPoint, anchor: CGPoint
        switch pivot {
        case .pointer(let at): point = at; anchor = OEMProjection.plane(at, camera: camera, scale: scale)
        case .plane(let at): point = surfacePoint(at); anchor = at
        }
        let zoom = min(region.maxZoom, max(region.minZoom, camera.zoom + log2(factor)))
        let next = OEMProjection.scale(zoom, region: region)
        move(to: OEMCamera(center: CGPoint(x: anchor.x - (point.x - OEMProjection.centre.x) / next,
                                           y: anchor.y - (point.y - OEMProjection.centre.y) / next), zoom: zoom))
    }

    /// Arrow keys: the map moves by `delta` surface px, and a zoom out to OEM's picture ends
    func pan(by delta: CGPoint) {
        stopPictureZoom()
        settleMove()
        let k = scale
        move(to: OEMCamera(center: CGPoint(x: camera.center.x - delta.x / k, y: camera.center.y - delta.y / k), zoom: camera.zoom))
    }

    var canZoomIn: Bool { region.map { camera.zoom < $0.maxZoom } ?? false }
    var canZoomOut: Bool { region.map { camera.zoom > $0.minZoom } ?? false }

    /// The camera came to rest: the sharp picture, the view's tiles and the names on the disc.
    func endGesture() {
        painter.finishGesture(exact: true)
        refreshTiles()
        settleLabels()
        // A band's length follows its trail's length on screen, measured at rest.
        updateBands()
        onCameraSettled?()
    }

    // MARK: Area outline

    /// An area's outline flashes in the theme's yellow after a jump (OEM's
    /// fade in, hold and fade out); under Reduce Motion it shows for the hold
    /// with no fades. It lies on the map over the borders, under the routes
    /// and the points; a region change or the page's leave removes it at once.
    func flashOutline(_ rings: [[CGPoint]]) {
        guard isActive, region != nil else { return }
        removeFlash()
        let path = CGMutablePath()
        for ring in rings where ring.count >= 3 { path.addLines(between: ring); path.closeSubpath() }
        guard !path.isEmpty else { return }
        let rules = OEMRules.Subarea.self
        // The fill on its own; the glow is the outline's only (OEM's), cast
        // from a shadow path, so nothing is drawn offscreen while it fades.
        let group = HUDLayer.plain("oem.flash"), fill = HUDLayer.shape("oem.flash.fill"), line = HUDLayer.shape("oem.flash.line")
        let total = env.reducesMotion ? rules.flashHold : rules.flashIn + rules.flashHold + rules.flashOut
        HUDMotion.perform {
            fill.path = path
            fill.fillColor = accent.copy(alpha: CGFloat(rules.fillAlpha))
            line.path = path
            line.fillColor = nil
            line.strokeColor = accent
            line.lineJoin = .round
            line.shadowColor = accent; line.shadowOpacity = 1; line.shadowOffset = .zero
            [fill, line].forEach(group.addSublayer)
            world.insertSublayer(group, below: routeHost)
        }
        flash = (group, line)
        applyFlashScale(scale)
        if !env.reducesMotion {
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0, 1, 1, 0]
            fade.keyTimes = [0, rules.flashIn / total, (rules.flashIn + rules.flashHold) / total, 1].map { NSNumber(value: $0) }
            fade.duration = total
            HUDMotion.perform { group.opacity = 0 }
            group.add(fade, forKey: "oem.flash")
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive else { return }
            self.removeFlash()
        }
        flashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + total, execute: work)
    }

    /// An outline is flashing (tests).
    var isFlashing: Bool { flash != nil }

    /// The outline's line, glow and the glow's path at the scale `k`.
    private func applyFlashScale(_ k: CGFloat) {
        guard let line = flash?.line, k > 0, let path = line.path else { return }
        let width = OEMRules.Subarea.lineWidth / k
        HUDMotion.perform {
            line.lineWidth = width
            line.shadowRadius = OEMRules.Subarea.glowRadius / k
            line.shadowPath = path.copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .round, miterLimit: line.miterLimit)
        }
    }

    private func removeFlash() {
        flashWork?.cancel(); flashWork = nil
        guard let flash else { return }
        HUDMotion.perform { flash.layer.removeAllAnimations(); flash.layer.removeFromSuperlayer() }
        self.flash = nil
    }

    /// An area's outline rings on the plane: its outline, else its bounds
    /// rectangle (OEM's fallback); none without either.
    func areaRings(_ area: OEMSubregion) -> [[CGPoint]] {
        if let rings = content?.outlines[area.id] { return rings }
        guard let rect = region?.planeBounds(of: area) else { return [] }
        return [[CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY),
                 CGPoint(x: rect.minX, y: rect.maxY)]]
    }

    // MARK: Area borders

    /// Area borders on or off (OEM's 地区边界显示): every area of the shown
    /// region outlined at once, in OEM's dashed style, faded in or out (at
    /// once under Reduce Motion). Nothing happens when the value is unchanged,
    /// so the filters applied on every click never rebuild or refade them.
    func setBorders(_ on: Bool) {
        guard on != showsBorders else { return }
        showsBorders = on
        if on { buildBorders(fading: true) } else { fadeOutBorders() }
    }

    /// The borders of the region's areas (`OEMRegion.jumpAreas`: none with
    /// fewer than `Subarea.minimumAreas`, as OEM) while the switch is on, in
    /// one path: the fill and its dashed hairline in one layer at
    /// `Boundary.fillPathAlpha` (OEM's one fill path), the dashed line over it.
    private func buildBorders(fading: Bool) {
        removeBorders()
        guard showsBorders, let region, content != nil else { return }
        let path = CGMutablePath()
        for area in region.jumpAreas {
            for ring in areaRings(area) where ring.count >= 3 { path.addLines(between: ring); path.closeSubpath() }
        }
        guard !path.isEmpty else { return }
        let rules = OEMRules.Boundary.self
        let group = HUDLayer.plain("oem.borders.areas"), fill = HUDLayer.shape("oem.borders.fill"), line = HUDLayer.shape("oem.borders.line")
        let made = (group: group, fill: fill, line: line)
        HUDMotion.perform {
            fill.path = path
            fill.opacity = rules.fillPathAlpha
            line.path = path
            line.fillColor = nil
            [fill, line].forEach { $0.lineJoin = .round }
            colourBorders(made)
            [fill, line].forEach(group.addSublayer)
            borderHost.addSublayer(group)
        }
        borders = made
        applyBorderScale(scale)
        if fading { HUDMotion.animate(group, "opacity", to: Float(1), duration: rules.fade, env: env, key: "oem.borders.fade", shown: Float(0)) }
    }

    /// Inside a `HUDMotion.perform`.
    private func colourBorders(_ borders: (group: CALayer, fill: CAShapeLayer, line: CAShapeLayer)) {
        let rules = OEMRules.Boundary.self
        borders.fill.fillColor = accent.copy(alpha: rules.fillAlpha)
        borders.fill.strokeColor = HUDColor.rgb(rules.hairline)
        borders.line.strokeColor = accent.copy(alpha: rules.lineAlpha)
    }

    /// The borders fade out and go; at once under Reduce Motion or off the page.
    private func fadeOutBorders() {
        guard let borders else { return }
        bordersWork?.cancel(); bordersWork = nil
        let fade = OEMRules.Boundary.fade
        guard isActive, !env.reducesMotion else { removeBorders(); return }
        HUDMotion.animate(borders.group, "opacity", to: Float(0), duration: fade, env: env, key: "oem.borders.fade")
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive else { return }
            self.bordersWork = nil
            self.removeBorders()
        }
        bordersWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + fade, execute: work)
    }

    private func removeBorders() {
        bordersWork?.cancel(); bordersWork = nil
        guard let borders else { return }
        HUDMotion.perform { borders.group.removeAllAnimations(); borders.group.removeFromSuperlayer() }
        self.borders = nil
    }

    /// The borders' widths and dashes at the scale `k`: OEM's screen sizes at every zoom.
    private func applyBorderScale(_ k: CGFloat) {
        guard let borders, k > 0 else { return }
        let rules = OEMRules.Boundary.self
        HUDMotion.perform {
            borders.line.lineWidth = rules.lineWidth / k
            borders.line.lineDashPattern = Self.dash(rules.lineDash, scale: k)
            borders.fill.lineWidth = rules.hairlineWidth / k
            borders.fill.lineDashPattern = Self.dash(rules.hairlineDash, scale: k)
        }
    }

    /// A dash pattern in screen points as plane units at the scale `k` (nil for a solid line).
    fileprivate static func dash(_ pattern: [CGFloat], scale k: CGFloat) -> [NSNumber]? {
        pattern.isEmpty ? nil : pattern.map { NSNumber(value: Double($0 / k)) }
    }

    // MARK: Player

    /// The player marker at a plane point (nil hides it), dimmed while offline
    /// in game; it glides over `duration` at the camera move's pace, so a
    /// camera move of the same length keeps it where it is on screen (jumps
    /// under Reduce Motion). Its arrow points along `heading` (the page's
    /// way on the plane; nil: up): only the glyph turns, about the marker's
    /// centre, the short way round over the glide, at once when it lands
    /// at once; the beam and the halo stay upright, as on the 3D Map.
    func setPlayer(_ plane: CGPoint?, heading: CGVector? = nil, online: Bool, animated: Bool, duration: TimeInterval = OEMRules.Follow.glide) {
        guard let plane, plane.x.isFinite, plane.y.isFinite else {
            playerPlane = nil
            if let player {
                HUDMotion.perform { player.removeAllAnimations(); playerGlyph?.removeAllAnimations(); player.isHidden = true }
            }
            updatePulse()
            return
        }
        let marker = player ?? makePlayer()
        let from = (marker.presentation() ?? marker).position, wasShown = !marker.isHidden && playerPlane != nil
        let glides = animated && wasShown && !env.reducesMotion && from != plane
        playerPlane = plane
        HUDMotion.perform {
            marker.isHidden = false
            marker.opacity = online ? 1 : OEMRules.Position.offlineOpacity
            marker.position = plane
            marker.transform = Self.counterScale(scale)
            marker.removeAnimation(forKey: Self.playerGlideKey)
        }
        let timing = CAMediaTimingFunction(name: WorldMapLayerCoordinates.moveTiming)
        if glides {
            let glide = CABasicAnimation(keyPath: "position")
            glide.fromValue = NSValue(point: from); glide.toValue = NSValue(point: plane)
            glide.duration = duration; glide.timingFunction = timing
            marker.add(glide, forKey: Self.playerGlideKey)
        }
        if let glyph = playerGlyph {
            let turnKey = "transform.rotation.z", way = WorldMapPinMarker.playerTurn(toward: heading)
            let turning = glyph.animation(forKey: Self.playerTurnKey) != nil
            // The same way with no turn running: the glyph already points along it (nothing to read or turn)
            if turning || way != playerWay {
                let shown = ((glyph.presentation() ?? glyph).value(forKeyPath: turnKey) as? NSNumber).map { CGFloat($0.doubleValue) } ?? 0
                let next = shown + remainder(way - shown, 2 * .pi)
                if next != shown || turning {
                    HUDMotion.animate(glyph, turnKey, to: next, duration: glides ? duration : 0, timing: timing, env: env,
                                      key: Self.playerTurnKey, shown: shown)
                }
                playerWay = way
            }
        }
        updatePulse()
    }

    private static let playerGlideKey = "oem.player.glide"
    private static let playerTurnKey = "oem.player.turn"

    var playerPoint: CGPoint? { playerPlane }

    /// The player arrow where it is drawn now, on the plane: part way along
    /// a reading's glide while it runs, else `playerPoint` (nil while hidden).
    var drawnPlayerPoint: CGPoint? {
        guard playerPlane != nil, let player, !player.isHidden else { return nil }
        return (player.presentation() ?? player).position
    }

    /// Makes the (hidden) player marker ahead of the first reading, so a
    /// position update never builds it (sharing on, or OEM opened while sharing).
    func preparePlayer() {
        if player == nil { _ = makePlayer() }
    }

    /// An icon in memory (the point card shows it).
    func icon(_ path: String) -> CGImage? { icons[path] }
    /// The region's icons held now (the 3D Map draws its markers with them).
    var iconImages: [String: CGImage] { icons }
    var playerLayer: CALayer? { player }

    /// What the intro builds (`OEMIntro`): the disc-sized layer around the
    /// map's images, borders, routes and points, which wipes up; the
    /// borders, the routes and the place names, which fade in; and the
    /// points picture and the shown player marker, which enter after them.
    var introTargets: (build: CALayer, outlines: [CALayer], marks: [CALayer]) {
        (build, [borderHost, routeHost, labelLayer], [picture] + [player].compactMap { $0 }.filter { !$0.isHidden })
    }

    private func makePlayer() -> CALayer {
        let marker = WorldMapPinMarker.make(name: "oem.player", scale: OEMRules.Position.markerScale, contentsScale: contentsScale)
        WorldMapPinMarker.style(marker, as: .player, scale: OEMRules.Position.markerScale, contentsScale: contentsScale)
        HUDMotion.perform { marker.isHidden = true; overlay.addSublayer(marker) }
        env.applyScale(to: marker)
        player = marker
        playerGlyph = marker.sublayers?.first { $0.name == WorldMapPinMarker.playerGlyphName }
        return marker
    }

    /// The player's pulse ring and the Aurylene bands under Map's gate: active, no Reduce Motion, ambient motion on.
    private func updatePulse() {
        updateBands()
        guard let player else { return }
        let pulsing = idleMotion && playerPlane != nil && !player.isHidden
        HUDMotion.perform { WorldMapPinMarker.setPulse(player, pulsing: pulsing, selected: false) }
    }

    /// Map's gate for idle loops.
    private var idleMotion: Bool { isActive && !env.reducesMotion && ambient() }

    func refreshMotionPreference() { updatePulse() }

    /// Idle loops running (the player's pulse, each Aurylene band).
    var pulseAnimationCount: Int { WorldMapPinMarker.pulseCount(in: layer) + routeDrawings.values.reduce(0) { $0 + $1.runningBands } }

    // MARK: Routes

    /// The point at `index` when it has routes to show (a constant-time check).
    private func routePoint(_ index: Int) -> String? {
        guard let point = point(index), content?.routes.hasRoutes(point.id) == true else { return nil }
        return point.id
    }

    /// X5: the routes of the single under the pointer; they go when it leaves,
    /// unless its card is open. Only the wanted point is noted here (hover
    /// stays within its budget); the layers are built on the next turn.
    private func hoverRoutes(_ index: Int?) {
        let marker = index.flatMap { shown?.markers.indices.contains($0) == true ? shown?.markers[$0] : nil }
        let id = marker.flatMap { $0.members.count == 1 ? routePoint($0.members[0]) : nil }
        guard id != hoverRoutePoint else { return }
        hoverRoutePoint = id
        syncRoutes()
    }

    /// The routes that show (OEM's scene rule, `OEMRouteScene`): the open
    /// card's point's, then the hovered point's less what the card's already
    /// draws (a chest's card and its butterfly under the pointer share their
    /// link and route), so no line is drawn twice. Lookups only (hover stays
    /// within its budget).
    private var wantedScenes: [OEMRouteScene] {
        guard let content else { return [] }
        var scenes: [OEMRouteScene] = []
        if let id = selected.flatMap(routePoint) { scenes.append(OEMRouteScene.make(for: id, in: content.routes)) }
        if let hoverRoutePoint, hoverRoutePoint != scenes.first?.pointID {
            let scene = OEMRouteScene.make(for: hoverRoutePoint, in: content.routes, leaving: Set(scenes.first?.indices ?? []))
            if !scene.isEmpty { scenes.append(scene) }
        }
        return scenes.filter { !$0.isEmpty }
    }

    /// Routes no longer wanted, or no longer drawing what their point's scene
    /// asks now, go at once; wanted ones not drawn yet are built on the next
    /// run-loop turn (a cancellable item, checked again when it runs), never
    /// inside the click or hover that asked. A point's routes drawn while
    /// hovered are kept when its card opens, and the other way round.
    private func syncRoutes() {
        let wanted = wantedScenes
        for (id, drawing) in routeDrawings where !wanted.contains(where: { $0.pointID == id && $0.indices == drawing.layout.indices }) {
            drawing.remove()
            routeDrawings[id] = nil
        }
        routeWork?.cancel(); routeWork = nil
        guard isActive, wanted.contains(where: { routeDrawings[$0.pointID] == nil }) else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.routeWork = nil
            self?.buildRoutes()
        }
        routeWork = work
        DispatchQueue.main.async(execute: work)
    }

    /// Builds the wanted routes not drawn yet. They draw in unless their
    /// point is collected (OEM) or Reduce Motion is on (X7); Aurylene bands
    /// run once their trail is drawn.
    private func buildRoutes() {
        guard isActive, let region, let content else { return }
        for scene in wantedScenes where routeDrawings[scene.pointID] == nil {
            let id = scene.pointID
            let drawing = OEMRouteDrawing(scene: scene, pixelScale: region.pixelScale, colour: routeColour)
            HUDMotion.perform { routeHost.addSublayer(drawing.group) }
            routeDrawings[id] = drawing
            drawing.applyScale(scale)
            drawing.setBubbles(content.routes.unlockIcon.flatMap { icons[$0] })
            if !filter.collected.contains(id) { drawIn(drawing) }
            drawing.setBands(running: idleMotion, scale: scale)
        }
    }

    /// The lines draw in again from their start (a new route, or its point uncollected).
    private func drawIn(_ drawing: OEMRouteDrawing) {
        guard isActive, !env.reducesMotion else { return }
        drawing.drawIn()
        drawing.setBands(running: idleMotion, scale: scale)
    }

    private func removeRoutes() {
        routeWork?.cancel(); routeWork = nil
        routeDrawings.values.forEach { $0.remove() }
        routeDrawings = [:]
    }

    /// The bands under the idle-motion gate, each `Band.share` of its trail on screen at the scale now.
    private func updateBands() {
        let running = idleMotion, k = scale
        routeDrawings.values.forEach { $0.setBands(running: running, scale: k) }
    }

    /// The unlock bubbles show their picture once it is in memory (a dot stands in until then).
    private func applyBubbles() {
        let image = content?.routes.unlockIcon.flatMap { icons[$0] }
        routeDrawings.values.forEach { $0.setBubbles(image) }
    }

    /// A route role's colour: OEM's own, the butterflies' the theme's yellow (D6).
    private func routeColour(_ role: OEMRouteLayout.Role) -> CGColor {
        let rules = OEMRules.Behavior.self
        switch role {
        case .aurylene: return HUDColor.rgb(rules.aurylene)
        case .butterfly: return accent
        case .relation: return HUDColor.rgb(rules.relation)
        case .unlock: return HUDColor.rgb(rules.unlock)
        }
    }

    // MARK: Points

    private var pointsNeedPaint: Bool {
        guard region != nil, content != nil else { return false }
        guard let shown, shown.revision == contentRevision, shown.level == OEMGrouping.level(zoom: camera.zoom) else { return true }
        let k = scale, ratio = k / shown.scale
        let origin = OEMProjection.surface(shown.rect.origin, camera: camera, scale: k)
        let covered = CGRect(origin: origin, size: CGSize(width: shown.rect.width * k, height: shown.rect.height * k))
        // A hair inside the disc: a picture of exactly the disc covers it through the plane round trip.
        let tolerance = OEMRules.Points.coverageTolerance
        let required = Self.pictureRect(pixels: contentsScale, padded: false).insetBy(dx: tolerance, dy: tolerance)
        // Exact: painted at this zoom and still covering the disc, so a jump that keeps the zoom repaints.
        let exact = abs(ratio - 1) < 0.001 && covered.contains(required)
        return painter.needsPaint(painted: (shown.pixelsPerPoint, exact, ratio, covered), contentsScale: contentsScale) { required }
    }

    /// The picture's square on the surface (centred on the disc). It always
    /// covers the disc, the part a picture must cover (`padded: false`);
    /// padded, it reaches past it on every side while the pixel cap allows
    /// at `pixels` per box px, and never below the disc (`pictureDensity`
    /// then lowers the density to fit the cap).
    static func pictureRect(pixels: CGFloat, padded: Bool) -> CGRect {
        let disc = OEMProjection.side
        let cap = CGFloat(WorldMapRasterPainter.maximumPixelDimension) / max(1, pixels)
        let side = padded ? floor(max(disc, min(disc * (1 + 2 * OEMRules.Points.padding), cap))) : disc
        return CGRect(x: OEMProjection.centre.x - side / 2, y: OEMProjection.centre.y - side / 2, width: side, height: side)
    }

    /// The picture's pixels per box px: `pixels`, or less where the pixel
    /// cap does not allow it over `rect` (at 2x the disc alone is 1720 px:
    /// about 1.79 px per box px, as Terra lowers its outlines' density).
    static func pictureDensity(pixels: CGFloat, rect: CGRect) -> CGFloat {
        min(pixels, CGFloat(WorldMapRasterPainter.maximumPixelDimension) / max(1, rect.width, rect.height))
    }

    private func preparePoints(_ job: Painter.Job) -> () -> OEMPointsPicture? {
        guard let region, let content else { return { nil } }
        let pixels = job.interacting ? min(Painter.interactionScale, contentsScale) : contentsScale
        let k = scale, square = Self.pictureRect(pixels: pixels, padded: true)
        let rect = OEMProjection.plane(square, camera: camera, scale: k)
        let request = OEMPointsPainter.Request(
            revision: contentRevision, dataRevision: dataRevision, filterRevision: filterRevision, points: content.points, types: types, filter: filter,
            floorID: floorID, pixelScale: region.pixelScale, zoom: camera.zoom, minimumZoom: region.minZoom, selected: selected,
            spread: spread, scale: k, rect: rect, pixels: pixels,
            density: Self.pictureDensity(pixels: pixels, rect: square), icons: icons, accent: accent, language: HUDTextLanguage.tag())
        let cache = paintCache
        return { OEMPointsPainter.paint(request, cache: cache, isCancelled: { job.cancellation.isCancelled }) }
    }

    private func installPoints(_ output: OEMPointsPicture, job: Painter.Job) -> Bool {
        HUDMotion.perform {
            picture.frame = output.rect
            picture.contents = output.image
        }
        let first = shown == nil || shown?.typesInView != output.typesInView
        shown = output
        // The marks follow the new picture (another zoom or filter may have moved or dropped them).
        hovered = nil
        HUDMotion.perform { hoverMark.hide() }
        showSelected()
        if first { pushWanted() }
        onPicture?()
        return true
    }

    /// The marker of the new picture with the selected point among its members.
    private func marker(matching point: Int) -> OEMPointsPicture.Marker? {
        shown?.markers.first { $0.members.count == 1 && $0.members[0] == point }
    }

    /// The marker under a surface point (OEM's hit squares: a framed
    /// marker's 32 px square above its point, a bare icon's 50 px square on it).
    func marker(at point: CGPoint) -> OEMPointsPicture.Marker? {
        markerIndex(at: point).flatMap { shown?.markers[$0] }
    }

    /// The marker's index in the shown picture, through its hit grid. Where
    /// hit squares overlap, the one whose centre is nearest the point wins
    /// (a bare icon's wide, mostly empty square never takes a press aimed at
    /// a framed neighbour's frame); at equal distances unfinished markers come first, then a group over a
    /// single (a next goal, a route end or the card's point standing on the
    /// spot of the stack it left: the press spreads the stack, and the single,
    /// alone there once the ring opens, takes the next), else the one drawn on top.
    func markerIndex(at point: CGPoint) -> Int? {
        guard let shown, point.x.isFinite, point.y.isFinite else { return nil }
        let k = scale, plane = OEMProjection.plane(point, camera: camera, scale: k)
        let reach = max(OEMRules.Marker.framedHitSize, OEMRules.Marker.bareHitSize) / k
        let low = OEMPointsPicture.Cell(plane: CGPoint(x: plane.x - reach, y: plane.y - reach), size: shown.cell)
        let high = OEMPointsPicture.Cell(plane: CGPoint(x: plane.x + reach, y: plane.y + reach), size: shown.cell)
        var best: OEMPointsPainter.Hit?
        for x in low.x...high.x {
            for y in low.y...high.y {
                for index in shown.grid[OEMPointsPicture.Cell(x: x, y: y)] ?? [] {
                    let marker = shown.markers[index], box = OEMPointsPainter.hitBox(framed: marker.framed)
                    let offset = CGPoint(x: (plane.x - marker.plane.x) * k, y: (plane.y - marker.plane.y) * k)
                    guard box.contains(offset) else { continue }
                    let hit = OEMPointsPainter.Hit(index: index, distance: hypot(offset.x - box.midX, offset.y - box.midY),
                                                   collected: marker.collected, group: marker.members.count > 1)
                    if let current = best, current < hit { continue }
                    best = hit
                }
            }
        }
        return best?.index
    }

    /// Hover shows the marker under the pointer as a separate small layer in
    /// its own look, lifted, with OEM's faint ring (`OEMPointsPainter.hoverRing`);
    /// nothing while a press or a move runs. A single's routes show while the
    /// pointer rests on it (X5), built on the next run-loop turn.
    func hover(at point: CGPoint?) {
        let index = point.flatMap { drag == nil && !moving ? markerIndex(at: $0) : nil }
        hoverRoutes(index)
        guard index != hovered else { return }
        hovered = index
        guard let index, let marker = shown?.markers[index], marker.members != selected.map({ [$0] }) else {
            HUDMotion.perform { hoverMark.hide() }
            return
        }
        showFocus(hoverMark, marker, lift: true)
    }

    /// The selected point (its card is open), shown as the selected marker in
    /// its own state's look, with its routes; nil clears it. The picture is
    /// painted again: it leaves the card's point to its mark (so a collected
    /// one is drawn once), and a point inside a group stands on its own (its
    /// group keeps its spot, one fewer). Until it lands, the point the picture
    /// left out shows in `leftMark`.
    func select(_ point: Int?) {
        guard point != selected else { return }
        selected = point
        if content != nil {
            contentRevision += 1
            painter.invalidate()
        }
        syncRoutes()
        showSelected()
        // The selected look replaces the hover's over the same point.
        if let point, let hovered, shown?.markers[hovered].members == [point] { HUDMotion.perform { hoverMark.hide() } }
    }

    /// The selected mark in the card's point's look now (the picture never
    /// draws that point, so it is drawn once), and the left mark on the point
    /// the shown picture left out for a card since closed or moved on. Each
    /// hides while the filters hide its point or the picture has no marker for it.
    private func showSelected() {
        showMark(selectedMark, on: selected)
        showMark(leftMark, on: shown?.omitted == selected ? nil : shown?.omitted)
    }

    private func showMark(_ focus: Focus, on index: Int?) {
        guard let index, let point = point(index), filter.shows(point, index: index), let marker = marker(matching: index) else {
            HUDMotion.perform { focus.hide() }
            return
        }
        showFocus(focus, marker)
    }

    /// A marker's points: a group drawn one fewer while its member's card is
    /// open counts that member again (a click on it closes the card first).
    private func members(of marker: OEMPointsPicture.Marker) -> [Int] {
        guard let shown, let pulled = shown.pulled, marker.members.count > 1, !marker.members.contains(pulled),
              Set(marker.members).isSubset(of: shown.pulledGroup) else { return marker.members }
        return shown.pulledGroup
    }

    /// Spreads a group's points in a ring around its spot (at the top zoom,
    /// or points that share one spot); each can then be clicked.
    func spread(_ marker: OEMPointsPicture.Marker) {
        guard marker.members.count > 1 else { return }
        let next = Spread(members: members(of: marker), anchor: marker.plane)
        guard next != spread else { return }
        spread = next
        contentRevision += 1
        painter.invalidate()
    }

    /// The shown ring's markers on the surface (their hit squares, surface
    /// px), or nil while no ring shows.
    var ringFrame: CGRect? {
        guard let shown, shown.ringCount > 0 else { return nil }
        let k = scale
        return shown.markers.suffix(shown.ringCount).reduce(CGRect.null) { frame, marker in
            let at = OEMProjection.surface(marker.plane, camera: camera, scale: k)
            return frame.union(OEMPointsPainter.hitBox(framed: marker.framed).offsetBy(dx: at.x, dy: at.y))
        }
    }

    /// Closes the ring (Esc, a click on the empty map); returns whether one was open.
    @discardableResult func closeSpread() -> Bool {
        guard spread != nil else { return false }
        dropSpread()
        return true
    }

    private func dropSpread() {
        guard spread != nil else { return }
        spread = nil
        contentRevision += 1
        painter.invalidate()
    }

    /// The zoom at which a group's points part (OEM's levels up to the
    /// region's top zoom), or nil when they never do there.
    func splitZoom(of marker: OEMPointsPicture.Marker) -> Double? {
        guard let region, let content, marker.members.count > 1, camera.zoom < region.maxZoom else { return nil }
        let level = OEMGrouping.splitLevel(members(of: marker), of: content.points, width: OEMGrouping.width(types[marker.type]),
                                           from: OEMGrouping.level(zoom: camera.zoom) + 1,
                                           maximumLevel: OEMGrouping.level(zoom: region.maxZoom), minimumZoom: region.minZoom)
        return level.map { min(Double($0), region.maxZoom) }
    }

    /// A mark over `marker` in its look now (`look(of:)`), lifted and ringed
    /// while hovered. Its picture comes from the shown picture; a look it has
    /// none of (a first click's next state) is drawn here, so the click shows
    /// before the next picture lands.
    private func showFocus(_ focus: Focus, _ marker: OEMPointsPicture.Marker, lift: Bool = false) {
        let look = self.look(of: marker)
        guard let shown, let sprite = shown.sprites[OEMPointsPicture.SpriteKey(type: marker.type, look: look)]
                ?? types[marker.type].flatMap({ OEMPointsPainter.picture($0, look: look, icons: icons, accent: accent, pixels: shown.density) }) else {
            HUDMotion.perform { focus.hide() }
            return
        }
        let m = OEMRules.Marker.self, cluster = marker.members.count > 1
        let raise = lift ? (cluster ? m.clusterHoverLift : m.hoverLift) : 0
        let badge = marker.badge.flatMap { shown.badges[$0] }
        let ring = lift ? OEMPointsPainter.hoverRing(framed: marker.framed, cluster: cluster, goal: look.goal) : nil
        HUDMotion.perform {
            focus.show(at: marker.plane, sprite: sprite, look: look,
                       badge: badge.map { ($0, OEMPointsPainter.badgeRect($0.rect.size, framed: marker.framed, cluster: cluster)) },
                       ring: ring, fade: look.collected ? (marker.framed ? m.collectedAlpha : m.collectedIconAlpha) : 1,
                       lift: raise, counter: Self.counterScale(scale))
        }
    }

    /// A marker's look now: a single's state from the filters (a click, the
    /// tick or Space shows before the picture repaints), its floor as painted.
    private func look(of marker: OEMPointsPicture.Marker) -> OEMPointsPainter.Look {
        guard marker.members.count == 1, let point = point(marker.members[0]) else { return marker.look }
        return OEMPointsPainter.Look(collected: filter.collected.contains(point.id), offFloor: marker.look.offFloor,
                                     goal: filter.goals.contains(point.id))
    }

    // MARK: Tiles

    /// The tile sets the view shows: the base (the satellite view or the main
    /// floor) and another floor's over it.
    private var tileSets: [(layer: OEMTileLayer, base: Bool)] {
        guard let region else { return [] }
        let base = (layer: baseLayer(of: region), base: true)
        if floorID != region.mainFloor.id, let floor = region.floor(floorID) { return [(floor, false), base] }
        return [base]
    }

    private static func key(_ tile: OEMTile, of layer: OEMTileLayer) -> TileKey {
        TileKey(layer: layer.isSatellite ? layer.template : layer.id, tile: tile, satellite: layer.isSatellite)
    }

    private func scheduleTileRefresh() {
        guard isActive, tileRefresh == nil else { return }
        let wait = max(0, lastTileRefresh + OEMRules.Tile.gestureRefresh - CACurrentMediaTime())
        let work = DispatchWorkItem { [weak self] in self?.tileRefresh = nil; self?.refreshTiles() }
        tileRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// The view's tiles: the ones its memory holds are installed (a few per
    /// frame) with the image read there once, the loader is asked for the
    /// rest (with the icons; never for a tile drawn or waiting to install), a
    /// coarser tile in hand or held in memory stands under each missing one
    /// (else the built-in coarser one, read in one batch; under a satellite
    /// image, the main floor's built-in one), and every other tile, with
    /// every image in hand for one, is let go
    func refreshTiles() {
        tileRefresh?.cancel(); tileRefresh = nil
        guard isActive, !imagesReleased, let region else { return }
        lastTileRefresh = CACurrentMediaTime()
        var next: [TileKey: Wanted] = [:], order: [TileKey] = [], requests: [String: (key: TileKey, wanted: Wanted)] = [:]
        var standIns: [StandIn] = [], inMemory: [(key: TileKey, image: CGImage)] = [], pending: Set<String> = []
        for set in tileSets {
            for tile in OEMProjection.tiles(region, layer: set.layer, camera: camera) {
                let pixels = OEMProjection.tilePixels(region, layer: set.layer, z: tile.z, contentsScale: contentsScale)
                guard let request = OEMImageRequest.tile(tile, of: set.layer, maximumPixelSize: pixels) else { continue }
                let key = Self.key(tile, of: set.layer), item = Wanted(request: request, base: set.base, rect: region.tileRect(tile))
                next[key] = item; order.append(key); requests[request.key] = (key, item)
                guard tiles[key]?.loaded != true, !isQueued(key) else { continue }
                if let image = loader.image(for: request) { inMemory.append((key, image)); continue }
                if request.local != nil, !localMisses.contains(request.key) { pending.insert(request.key) }
                // A coarser tile in hand or in memory stands under the missing one
                var covered = false
                for levels in 1...OEMRules.Tile.fallbackLevels where tile.z - levels >= 0 {
                    let parent = OEMTile(z: tile.z - levels, x: tile.x >> levels, y: tile.y >> levels)
                    let parentKey = Self.key(parent, of: set.layer)
                    if tiles[parentKey]?.loaded == true { covered = true; break }
                    let parentPixels = OEMProjection.tilePixels(region, layer: set.layer, z: parent.z, contentsScale: contentsScale)
                    guard let held = OEMImageRequest.tile(parent, of: set.layer, maximumPixelSize: parentPixels) else { continue }
                    if !isQueued(parentKey) {
                        guard let image = loader.image(for: held) else { continue }
                        installQueue.append((parentKey, image))
                    }
                    requests[held.key] = (parentKey, Wanted(request: held, base: set.base, rect: region.tileRect(parent)))
                    covered = true
                    break
                }
                // Else the built-in coarser one, read from disk unless it is in hand
                if !covered, let standIn = builtInStandIn(for: tile, of: set, region: region, coarsest: false),
                   requests[standIn.request.key] == nil {
                    requests[standIn.request.key] = (standIn.key, standIn.wanted)
                    if !isQueued(standIn.key) { standIns.append(standIn) }
                }
            }
        }
        wanted = next; wantedOrder = order; requestTiles = requests
        localPending = pending
        tilesAsked = true
        // Images in hand for tiles the view no longer asks for go; the ones found in memory join the rest
        let asked = Set(requests.values.map(\.key))
        installQueue.removeAll { !asked.contains($0.key) }
        installQueue += inMemory
        loadStandIns(standIns)
        pruneTiles()
        pushWanted()
        // Images in hand install from the next frame on, never inside the event that asked for them
        scheduleInstalls()
        noteLocalImages()
        lookForPicture()
    }

    /// The view's images found on this Mac are on screen: its tiles were
    /// worked out, the built-in stand-ins asked for have been read, nothing
    /// read waits to install, and the wanted tiles of the built-in copy are
    /// in (or could not be read). A tile only the network has may still be on
    /// its way, with its stand-in under it. The intro waits for this (`OEMCanvas`).
    var showsLocalImages: Bool {
        isActive && !imagesReleased && tilesAsked && standInsAsked.isEmpty && installQueue.isEmpty && localPending.isEmpty
    }

    /// Tells the page when the view's local images have come in (once each time).
    private func noteLocalImages() {
        let shows = showsLocalImages
        defer { localImagesNoted = shows }
        if shows, !localImagesNoted { onLocalImages?() }
    }

    /// A built-in coarser tile asked for under a missing one.
    private struct StandIn {
        let request: OEMImageRequest
        let key: TileKey
        let wanted: Wanted
        let tile: OEMTile
        let set: (layer: OEMTileLayer, base: Bool)
    }

    /// The built-in coarser tile under `tile` (the finest built-in zoom, or
    /// the coarsest with `coarsest`), unless one stands there already or the
    /// tile itself is built in; nil when none can be. Satellite images are
    /// never built in: the main floor's built-in image stands under them (at
    /// their own zoom when it is built in), so the satellite view offline,
    /// or while its images download, shows the map rather than a dark disc.
    private func builtInStandIn(for tile: OEMTile, of set: (layer: OEMTileLayer, base: Bool), region: OEMRegion, coarsest: Bool) -> StandIn? {
        let zooms = OEMRules.Bundle.tileZooms, layer = set.layer.isSatellite ? region.mainFloor : set.layer
        guard set.layer.isSatellite || tile.z > zooms.upperBound else { return nil }
        let z = min(tile.z, coarsest ? zooms.lowerBound : zooms.upperBound), levels = tile.z - z
        let parent = OEMTile(z: z, x: tile.x >> levels, y: tile.y >> levels)
        let key = Self.key(parent, of: layer)
        guard tiles[key]?.loaded != true else { return nil }
        let pixels = OEMProjection.tilePixels(region, layer: layer, z: parent.z, contentsScale: contentsScale)
        guard let request = OEMImageRequest.tile(parent, of: layer, maximumPixelSize: pixels), request.local != nil else { return nil }
        return StandIn(request: request, key: key, wanted: Wanted(request: request, base: set.base, rect: region.tileRect(parent)), tile: tile, set: set)
    }

    /// Reads built-in stand-ins in one batch; they install as they land
    /// while still wanted (a later view's request may drop them). A stand-in
    /// the built-in copy lost (stale after an OEM release) is asked again at
    /// the coarsest built-in zoom.
    private func loadStandIns(_ asked: [StandIn]) {
        let batch = asked.filter { !standInsAsked.contains($0.request.key) }
        guard !batch.isEmpty, let region else { return }
        let token = localToken, regionID = region.id
        batch.forEach { standInsAsked.insert($0.request.key) }
        loader.loadLocal(batch.map(\.request)) { [weak self] found, misses in
            guard let self else { return }
            batch.forEach { self.standInsAsked.remove($0.request.key) }
            guard self.localToken == token, self.isActive, !self.imagesReleased, let region = self.region, region.id == regionID else { return }
            for item in batch {
                guard let image = found[item.request.key], let entry = self.requestTiles[item.request.key], !self.isQueued(entry.key) else { continue }
                self.installQueue.append((entry.key, image))
            }
            let missed = Set(misses.map(\.key))
            var coarser: [StandIn] = []
            for item in batch where missed.contains(item.request.key) && item.request.local != nil {
                guard self.requestTiles[item.request.key] != nil,
                      let next = self.builtInStandIn(for: item.tile, of: item.set, region: region, coarsest: true),
                      next.request.key != item.request.key, self.requestTiles[next.request.key] == nil else { continue }
                self.requestTiles[next.request.key] = (next.key, next.wanted)
                coarser.append(next)
            }
            self.loadStandIns(coarser)
            self.scheduleInstalls()
            self.noteLocalImages()
            self.lookForPicture()
        }
    }

    private func scheduleInstalls() {
        guard installWork == nil, !installQueue.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.installWork = nil; self?.drainInstalls() }
        installWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + OEMRules.Budget.installFrame, execute: work)
    }

    /// The loader's wanted list: the other floor's missing tiles, the missing
    /// icons of the types in view, the base's missing tiles, then the missing
    /// icons of the other shown types and of the rest (for the panel). A tile
    /// drawn or with its image in hand never enters it, nor do built-in and
    /// kept icons (`loadIcons` found them)
    private func pushWanted() {
        guard isActive || loadsIconsOnly, !imagesReleased else { return }
        // Icons only while the 3D Map stands over the map.
        let missing = isActive ? wantedOrder.compactMap { key in tiles[key]?.loaded == true || isQueued(key) ? nil : wanted[key] } : []
        let floor = missing.filter { !$0.base }.map(\.request), base = missing.filter(\.base).map(\.request)
        let inView = shown?.typesInView ?? []
        var near: [OEMImageRequest] = [], far: [OEMImageRequest] = [], rest: [OEMImageRequest] = [], paths: [String: String] = [:]
        for miss in iconMisses where icons[miss.path] == nil {
            paths[miss.request.key] = miss.path
            if inView.contains(miss.type) { near.append(miss.request) }
            else if types[miss.type].map(shows) == true { far.append(miss.request) }
            else { rest.append(miss.request) }
        }
        iconRequests = paths
        loader.setWanted(floor + near + base + far + rest)
    }

    /// The filters show this type's points.
    private func shows(_ type: OEMType) -> Bool { filter.types.contains(type.key) }

    private func imageLanded(_ request: OEMImageRequest, _ result: Result<CGImage, OEMLoadError>) {
        guard isActive || loadsIconsOnly, !imagesReleased else { return }
        if let path = iconRequests[request.key] {
            guard case .success(let image) = result, region != nil else { return }
            icons[path] = image
            if path == content?.routes.unlockIcon { applyBubbles(); return }
            // The picture is painted again with it once the current paint lands (never cancelled).
            contentRevision += 1
            if isActive { painter.requestPaint() }
            onIconsLanded?()
            return
        }
        guard isActive, let found = requestTiles[request.key] else { return }
        let local = localPending.remove(request.key) != nil
        guard case .success(let image) = result else {
            // A built-in tile that could not be read is not waited for again in this region.
            if local, case .failure(let error) = result, error != .cancelled { localMisses.insert(request.key) }
            noteLocalImages()
            lookForPicture()
            return
        }
        if !isQueued(found.key) { installQueue.append((found.key, image)) }
        if installWork == nil { drainInstalls() }
    }

    /// The tile's image is in hand, waiting to install
    private func isQueued(_ key: TileKey) -> Bool { installQueue.contains { $0.key == key } }

    /// Installs at most `OEMRules.Budget.imageInstallsPerFrame` tiles now and
    /// the rest in later frames; coarser tiles go once their area is covered.
    /// An image that does not install is let go
    private func drainInstalls() {
        installWork?.cancel(); installWork = nil
        guard isActive, !imagesReleased else { return }
        var installed = 0
        HUDMotion.perform {
            while installed < OEMRules.Budget.imageInstallsPerFrame, !installQueue.isEmpty {
                let next = installQueue.removeFirst()
                if install(next.key, next.image) { installed += 1 }
            }
        }
        if installed > 0 { HUDMotion.perform { pruneTiles() } }
        scheduleInstalls()
        noteLocalImages()
        lookForPicture()
    }

    /// One tile's image in hand into its layer (made on first use); false
    /// when it is no longer wanted, drawn already, or over the held-bytes budget
    private func install(_ key: TileKey, _ image: CGImage) -> Bool {
        guard let item = wanted[key] ?? requestTiles.values.first(where: { $0.key == key })?.wanted else { return false }
        let bytes = image.bytesPerRow * image.height
        let entry = tiles[key] ?? makeTile(key, item)
        guard !entry.loaded else { return false }
        if heldTileBytes + bytes > OEMRules.Tile.heldBytes {
            // Coarser stand-ins go first; a tile still over the budget stays transparent.
            for (other, held) in tiles where held.loaded && wanted[other] == nil { removeTile(other) }
            guard heldTileBytes + bytes <= OEMRules.Tile.heldBytes else { return false }
        }
        entry.layer.contents = image
        entry.bytes = bytes
        heldTileBytes += bytes
        return true
    }

    private func makeTile(_ key: TileKey, _ item: Wanted) -> TileEntry {
        let tile = HUDLayer.plain("oem.tile")
        tile.anchorPoint = .zero
        tile.frame = item.rect
        tile.contentsGravity = .resize
        tile.minificationFilter = .linear; tile.magnificationFilter = .linear
        // Neighbours meet on whole device pixels: an antialiased edge on a
        // fractional one let the dark floor show through as a thin seam.
        tile.edgeAntialiasingMask = []
        // Coarser tiles stand under finer ones, and the main floor's under satellite images of their zoom.
        tile.zPosition = CGFloat(key.tile.z) + (key.satellite ? OEMRules.Tile.satelliteRaise : 0)
        (item.base ? baseTiles : floorTiles).addSublayer(tile)
        let entry = TileEntry(layer: tile, rect: item.rect, base: item.base)
        tiles[key] = entry
        return entry
    }

    /// Lets go of every tile not in the view, except loaded ones still
    /// standing under a wanted tile of their own set (the same floor, or the
    /// satellite view) that has not loaded, and the main floor's under a
    /// missing satellite image: another floor's images never stand in for a
    /// missing tile.
    private func pruneTiles() {
        let missing = wanted.filter { tiles[$0.key]?.loaded != true }, main = region?.mainFloor.id
        for (key, entry) in tiles where wanted[key] == nil {
            let standsIn = entry.loaded && missing.contains {
                ($0.key.layer == key.layer || $0.key.satellite && (key.satellite || key.layer == main)) && $0.value.rect.intersects(entry.rect)
            }
            if !standsIn { removeTile(key) }
        }
    }

    private func removeTile(_ key: TileKey) {
        guard let entry = tiles.removeValue(forKey: key) else { return }
        heldTileBytes -= entry.bytes
        entry.layer.contents = nil
        entry.layer.removeFromSuperlayer()
    }

    private func removeTiles() {
        for key in Array(tiles.keys) { removeTile(key) }
        installQueue = []; installWork?.cancel(); installWork = nil
        wanted = [:]; wantedOrder = []; requestTiles = [:]
    }

    // MARK: OEM's picture in the middle

    /// The 2D map takes the 3D Map's place: while OEM's picture leaves the
    /// disc's middle empty (`OEMRules.Tile.emptyShare`: too few spots show
    /// it, its images there transparent or none, or on the 2D Map dark), it
    /// zooms out about its centre on its floor, by the + and − keys' step
    /// (`HUDMapGestures.keyZoomStep`) with the map's own move, one step each
    /// time the tiles under the middle have settled (drawn, or failed or
    /// missing), until the picture shows or the region's widest zoom.
    /// With Follow on, its readings' moves keep the player at that centre and
    /// the steps go on about it. Any input, another floor, view or region,
    /// Follow's press and a leave end it (`stopPictureZoom`)
    func zoomOutToPicture() {
        seeksPicture = true
        lookForPicture()
    }

    /// Ends the zoom out to OEM's picture: no step comes after it
    func stopPictureZoom() {
        seeksPicture = false
        pictureLook?.cancel(); pictureLook = nil
    }

    /// While the zoom out runs, the middle is looked at on the next run-loop
    /// turn: never inside the event, the landing or the install that changed
    /// the tiles, and once for several of them
    private func lookForPicture() {
        guard seeksPicture, isActive, pictureLook == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.pictureLook = nil
            self?.stepToPicture()
        }
        pictureLook = work
        DispatchQueue.main.async(execute: work)
    }

    /// Once the middle's tiles have settled and no move or press runs: a step
    /// out while the middle is empty (its drawn images, as the screen layers
    /// them, show picture in too few spots), else the zoom out ends (the
    /// picture shows, or the region's widest zoom is reached)
    private func stepToPicture() {
        guard seeksPicture, isActive, !imagesReleased, !moving, drag == nil, let region, middleSettled else { return }
        typealias Drawn = (image: CGImage, rect: CGRect, order: CGFloat)
        var base: [Drawn] = [], floor: [Drawn] = []
        for entry in tiles.values where entry.loaded {
            guard let contents = entry.layer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { continue }
            let item = (image: contents as! CGImage, rect: entry.rect, order: entry.layer.zPosition)
            if entry.base { base.append(item) } else { floor.append(item) }
        }
        // Each container's tiles in their layer order: coarser under finer
        func layered(_ items: [Drawn]) -> [(image: CGImage, rect: CGRect)] { items.sorted { $0.order < $1.order }.map { ($0.image, $0.rect) } }
        // Another floor's images show, over the main floor's dimming veil, only while their container does
        guard camera.zoom > region.minZoom,
              let empty = OEMProjection.emptyShare(base: layered(base), floor: floorTiles.isHidden ? nil : layered(floor), satellite: showsSatellite,
                                                   camera: camera, scale: scale),
              empty > OEMRules.Tile.emptyShare else {
            seeksPicture = false
            return
        }
        flyTo(OEMCamera(center: camera.center, zoom: max(region.minZoom, camera.zoom - log2(HUDMapGestures.keyZoomStep))), animated: true)
    }

    /// The tiles under the disc's middle square have settled: the view's
    /// tiles were worked out, nothing read or in hand waits to install, and
    /// each wanted tile there is drawn or no longer on its way (it failed, or
    /// OEM has none)
    private var middleSettled: Bool {
        guard tilesAsked, standInsAsked.isEmpty, installQueue.isEmpty else { return false }
        let middle = OEMProjection.middle(camera, scale: scale)
        // A coarse tile can still show through the transparent centre while
        // a neighbouring tile loads. Wait until pruneTiles can remove it.
        let standIns = tiles.compactMap { key, entry in
            wanted[key] == nil && entry.loaded && entry.rect.intersects(middle) ? entry.rect : nil
        }
        return wanted.allSatisfy { key, item in
            if tiles[key]?.loaded == true { return true }
            let affectsMiddle = item.rect.intersects(middle) || standIns.contains(where: item.rect.intersects)
            return !affectsMiddle || !loader.isLoading(item.request)
        }
    }

    // MARK: Names

    private func buildLabels(_ source: [OEMLabel], region: OEMRegion) {
        HUDMotion.perform { labels.forEach { $0.mark?.removeFromSuperlayer() } }
        labels = source.map { label in
            Label(source: label, text: label.text(places), plane: region.plane(pixelX: label.x, z: label.z))
        }
        shownLabels = []; visibleLabels = []; labelPick = nil
    }

    /// A name's line box (box px), measured once.
    private func labelSize(_ index: Int) -> CGSize {
        if let size = labels[index].size { return size }
        let size = labels[index].source.kind.size(of: labels[index].text, language: HUDTextLanguage.tag())
        labels[index].size = size
        return size
    }

    /// OEM's site's zoom for the map at the size the disc shows it on screen:
    /// the site draws a plane unit at 2^(zoom − native) points, the disc at
    /// that many box px of `screenScale()` points each.
    var siteZoom: Double { camera.zoom + log2(Double(screenScale())) }

    /// The names of the settled view: OEM's zoom rule picks sub-area or site
    /// names, and every one on the disc shows. As on OEM's site, the kind is
    /// picked again only once the zoom changed: a pan never swaps names (the
    /// disc's size on screen moves with the parallax tilt). When the kind
    /// changes, the names shown fade out and the other kind fades in after
    /// them, as on OEM's site; a settle during the fade leaves the fading
    /// names to it. A name never hides because it overlaps another (D47,
    /// OEM's website): overlapping names read through each other.
    func settleLabels() {
        guard isActive, !imagesReleased, showsNames else { return }
        let kind = labelPick.flatMap { $0.zoom == camera.zoom ? $0.kind : nil }
            ?? OEMLabels.kind(at: siteZoom, hasSubAreas: labels.contains { $0.source.kind == .sub })
        let k = scale, radius = OEMProjection.side / 2
        let next = labels.indices.filter { index in
            guard labels[index].source.kind == kind else { return false }
            let point = OEMProjection.surface(labels[index].plane, camera: camera, scale: k)
            return hypot(point.x - OEMProjection.centre.x, point.y - OEMProjection.centre.y) <= radius
        }
        let swaps = labelPick.map { $0.kind != kind } ?? false
        let now = CACurrentMediaTime()
        if swaps { labelFadeEnds = now + (env.reducesMotion ? 0 : OEMRules.Labels.swapOut) }
        // Until the swap's fade ends, the other kind's names stay to fade out with their layer
        let fading = now < labelFadeEnds ? visibleLabels.filter { labels[$0].source.kind != kind } : []
        let showing = Set(next), counter = Self.counterScale(k)
        HUDMotion.perform {
            for index in visibleLabels where !showing.contains(index) && !fading.contains(index) { labels[index].mark?.isHidden = true }
            for index in next {
                let mark = labels[index].mark ?? makeLabel(index)
                mark.isHidden = false
                mark.transform = counter
            }
        }
        if swaps, let shown = labelPick?.kind {
            HUDMotion.animate(labelHost(shown), "opacity", to: Float(0), duration: OEMRules.Labels.swapOut, timing: HUDEasing.easeInOut, env: env)
            HUDMotion.animate(labelHost(kind), "opacity", to: Float(1), duration: OEMRules.Labels.swapIn, timing: HUDEasing.easeInOut,
                              delay: OEMRules.Labels.swapOut, env: env)
        } else if labelPick == nil {
            for each in [OEMLabel.Kind.site, .sub] { HUDMotion.animate(labelHost(each), "opacity", to: Float(each == kind ? 1 : 0), duration: 0, env: env) }
        }
        labelPick = (kind, camera.zoom)
        visibleLabels = showing.union(fading)
        shownLabels = next
    }

    private func labelHost(_ kind: OEMLabel.Kind) -> CALayer { kind == .sub ? subLabels : siteLabels }

    private func makeLabel(_ index: Int) -> CALayer {
        let label = labels[index], size = labelSize(index), layout = OEMLabel.Kind.layout
        let mark = HUDLayer.plain("oem.label")
        mark.bounds = .zero
        mark.position = label.plane
        let text = HUDTextLayer(label.text, style: label.source.kind.style, alignment: layout.alignment)
        text.maximumLines = layout.maximumLines
        text.hardShadow = layout.hardShadow
        text.lineFrame = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        mark.addSublayer(text)
        labelHost(label.source.kind).addSublayer(mark)
        env.applyScale(to: mark)
        labels[index].mark = mark
        return mark
    }

    var shownLabelTexts: [String] { shownLabels.map { labels[$0].text } }

    /// Place names on or off (OEM's 地区名称显示): off hides the area and the
    /// site names, and no name is laid out or drawn until it is on again.
    /// Nothing happens when the value is unchanged.
    func setShowsNames(_ on: Bool) {
        guard on != showsNames else { return }
        showsNames = on
        HUDMotion.perform { labelLayer.isHidden = !on }
        if on { settleLabels() } else { dropLabels() }
    }

    /// The 2D map hidden behind a 3D view, or shown again. Its names go with
    /// it, as on a region change: the first settle once it shows sets them at
    /// once, with no swap fade over the switch.
    func setHidden(_ hidden: Bool) {
        HUDMotion.perform { layer.isHidden = hidden }
        if hidden { dropLabels() }
    }

    /// Every name hidden and the kind shown forgotten: the next settle picks
    /// the kind again and shows it at once.
    private func dropLabels() {
        HUDMotion.perform { visibleLabels.forEach { labels[$0].mark?.isHidden = true } }
        shownLabels = []; visibleLabels = []; labelPick = nil
    }

    /// Names with a drawn mark (tests: names off builds none).
    var builtLabelCount: Int { labels.filter { $0.mark != nil }.count }

    // MARK: Verification

    /// The picture, the tiles and the names are settled for the camera (tests, previews, benchmarks).
    var isSettled: Bool {
        !painter.isPainting && !painter.isScheduled && !pointsNeedPaint && installQueue.isEmpty && tileRefresh == nil && !moving
            && labelsWork == nil && routeWork == nil
    }

    /// What keeps the surface from settling (diagnostics of tests and benchmarks).
    var settleStateForVerification: String {
        "painting \(painter.isPainting), scheduled \(painter.isScheduled), needs \(pointsNeedPaint), installs \(installQueue.count), "
            + "refresh \(tileRefresh != nil), moving \(moving), names \(labelsWork != nil), routes \(routeWork != nil), active \(isActive)"
    }

    /// The area borders' layers while shown (tests).
    var bordersForVerification: (fill: CAShapeLayer, line: CAShapeLayer)? { borders.map { ($0.fill, $0.line) } }
    /// The hovered, the selected and the left marks: the look shown and the hover ring's radius (tests).
    var hoverMarkForVerification: (look: OEMPointsPainter.Look, ring: CGFloat?)? { hoverMark.shown }
    var selectedMarkForVerification: (look: OEMPointsPainter.Look, ring: CGFloat?)? { selectedMark.shown }
    var leftMarkForVerification: (look: OEMPointsPainter.Look, ring: CGFloat?)? { leftMark.shown }
    /// The points whose routes are drawn (tests, benchmarks).
    var shownRoutes: Set<String> { Set(routeDrawings.keys) }
    /// Builds the routes asked for now instead of on the next run-loop turn
    /// (tests, benchmarks: Core Animation drops the animations of a layer
    /// tree no window shows at its next commit, so they are read before it).
    func buildRoutesForVerification() {
        routeWork?.cancel(); routeWork = nil
        buildRoutes()
    }
    /// A shown route's drawing (tests, benchmarks).
    func routeDrawing(_ id: String) -> OEMRouteDrawing? { routeDrawings[id] }

    var tileLayerCount: Int { tiles.count }
    /// The tile sets (floors, the satellite view) with a tile layer.
    var heldTileSets: Set<String> { Set(tiles.keys.map(\.layer)) }
    var loadedTileCount: Int { tiles.values.filter(\.loaded).count }
    /// The zooms of the images installed (a coarser stand-in's included).
    var loadedTileZooms: Set<Int> { Set(tiles.filter { $0.value.loaded }.map(\.key.tile.z)) }
    var wantedTileCount: Int { wanted.count }
    var wantedTiles: [OEMTile] { wantedOrder.map(\.tile) }
    /// The wanted tiles' addresses, in priority order (another floor's first).
    var wantedTilePaths: [String] { wantedOrder.compactMap { wanted[$0]?.request.url.path } }
    /// The main floor is dimmed under another floor's images.
    var isMainFloorDimmed: Bool { !dim.isHidden }
    var completedPaintCount: Int { painter.completedPaintCount }

    /// Layers in the surface (the benchmark bounds it).
    var layerCount: Int {
        func count(_ item: CALayer) -> Int { 1 + (item.sublayers ?? []).reduce(0) { $0 + count($1) } }
        return count(layer)
    }

    /// Bytes of the images the map holds on the main thread: tiles (drawn
    /// and in hand), the points picture, the marks' pictures and the icons
    /// (the paint queue's marker pictures are not counted)
    var retainedImageBytes: Int {
        heldTileBytes + installQueue.reduce(0) { $0 + TerraWorldImage.bytes(of: $1.image) } + TerraWorldImage.bytes(of: picture.contents)
            + hoverMark.bytes + selectedMark.bytes + leftMark.bytes + icons.values.reduce(0) { $0 + $1.bytesPerRow * $1.height }
    }

    /// Bytes of the paint queue's marker and badge pictures (`OEMPointsPainter.Cache`;
    /// benchmarks: it waits for a paint running).
    var paintCacheBytes: Int { Self.paintQueue.sync { paintCache.bytes } }

    /// Bytes of the names' glyph buffers (bounds × backing scale², 4 bytes a pixel).
    var labelGlyphBytes: Int {
        shownLabels.reduce(0) { total, index in
            guard let text = labels[index].mark?.sublayers?.first else { return total }
            let scale = text.contentsScale
            return total + Int(text.bounds.width * scale) * Int(text.bounds.height * scale) * 4
        }
    }

    /// The surface point of a plane point under the camera now.
    func surfacePoint(_ plane: CGPoint) -> CGPoint { OEMProjection.surface(plane, camera: camera, scale: scale) }
}

/// The hovered or the selected marker: its picture in its look, its badge
/// and, while hovered, OEM's ring under them, in a counter-scaled mark at its
/// point; a collected marker's badge and ring at its fade (its picture
/// carries its own, `OEMPointsPainter.sprite`).
private final class Focus {
    let mark: CALayer
    private let ring = HUDLayer.shape("oem.focus.ring")
    private let sprite = HUDLayer.plain("oem.focus.sprite")
    private let badge = HUDLayer.plain("oem.focus.badge")
    /// The look and the ring's radius shown (nil while hidden).
    private(set) var shown: (look: OEMPointsPainter.Look, ring: CGFloat?)?

    init(name: String) {
        mark = HUDLayer.plain(name)
        mark.bounds = .zero
        mark.isHidden = true
        ring.fillColor = nil
        ring.lineWidth = OEMRules.Marker.ringWidth
        mark.addSublayer(ring)
        for item in [sprite, badge] { item.contentsGravity = .resize; mark.addSublayer(item) }
    }

    /// Inside a `HUDMotion.perform`. `ring` circles the frame's centre (box px).
    func show(at plane: CGPoint, sprite picture: TerraMarkPicture, look: OEMPointsPainter.Look, badge: (TerraMarkPicture, CGRect)?,
              ring circle: (radius: CGFloat, alpha: CGFloat)?, fade: CGFloat, lift: CGFloat, counter: CATransform3D) {
        mark.position = plane
        mark.transform = counter
        mark.isHidden = false
        self.badge.opacity = Float(fade); ring.opacity = Float(fade)
        sprite.frame = picture.rect.offsetBy(dx: 0, dy: -lift)
        sprite.contents = picture.image
        badge.map { self.badge.frame = $0.1.offsetBy(dx: 0, dy: -lift) }
        self.badge.contents = badge?.0.image
        self.badge.isHidden = badge == nil
        if let circle {
            let r = circle.radius, centre = CGPoint(x: 0, y: -OEMRules.Marker.frameCentreLift - lift)
            ring.path = CGPath(ellipseIn: CGRect(x: centre.x - r, y: centre.y - r, width: 2 * r, height: 2 * r), transform: nil)
            ring.strokeColor = HUDColor.rgb(OEMRules.Marker.discFill, circle.alpha)
        }
        ring.isHidden = circle == nil
        shown = (look, circle?.radius)
    }

    func hide() {
        mark.isHidden = true
        sprite.contents = nil; badge.contents = nil
        shown = nil
    }

    var bytes: Int { TerraWorldImage.bytes(of: sprite.contents) + TerraWorldImage.bytes(of: badge.contents) }
}

// MARK: - The points picture

/// One painted points picture: the image over its plane rectangle, the
/// markers it drew (in draw order, for hit tests), and the marker pictures
/// and badges the hovered and selected marks reuse.
struct OEMPointsPicture {
    struct Marker: Equatable {
        /// Where the marker stands (plane).
        let plane: CGPoint
        let type: String
        let framed: Bool
        /// Indices into the region content's points (several for a group).
        let members: [Int]
        /// The key of its badge picture: the floor of a point off the main
        /// floor, or a group's count.
        let badge: String?
        /// Its look when painted (a group's: collected once every member is, off the floor once every member is).
        let look: OEMPointsPainter.Look
        /// Drawn faded: every member is collected.
        var collected: Bool { look.collected }
    }
    /// A marker picture's key: its type and look.
    struct SpriteKey: Hashable {
        let type: String
        let look: OEMPointsPainter.Look
    }
    struct Cell: Hashable {
        let x: Int, y: Int
        init(x: Int, y: Int) { self.x = x; self.y = y }
        init(plane: CGPoint, size: CGFloat) {
            func index(_ value: CGFloat) -> Int {
                let cell = (value / size).rounded(.down)
                return cell.isFinite ? Int(max(-1e9, min(1e9, cell))) : 0
            }
            x = index(plane.x); y = index(plane.y)
        }
    }
    let revision: Int
    let image: CGImage?
    /// Its plane rectangle, the scale it was painted for (surface px per
    /// plane unit), the pixels per surface px it was asked for, and the
    /// pixels per box px its marker pictures are drawn at (`density`, within the pixel cap).
    let rect: CGRect
    let scale: CGFloat
    let pixelsPerPoint: CGFloat
    let density: CGFloat
    /// The grouping level it was painted at (`OEMGrouping.level`).
    let level: Int
    let markers: [Marker]
    let grid: [Cell: [Int]]
    let cell: CGFloat
    /// The hovered and selected marks' pictures (the picture's own, at
    /// `density`): every type and look drawn, and the card's point's type in
    /// each of its three states. Badge pictures by key. Box px, relative to the anchor.
    let sprites: [SpriteKey: TerraMarkPicture]
    let badges: [String: TerraMarkPicture]
    let typesInView: Set<String>
    /// Points after the filters, before the view's cull (tests).
    let filteredCount: Int
    /// The selected point when its card alone took it out of a group to
    /// stand on its own, and that group's members with it (a ring's members,
    /// goals and route ends left out: they stand apart with the card closed too).
    let pulled: Int?
    let pulledGroup: [Int]
    /// The card's point when the picture has its marker but left it to the
    /// card's mark (not drawn into `image`).
    let omitted: Int?
    /// The spread ring's markers (the last ones drawn).
    let ringCount: Int
}

/// Paints the points picture on the OEM map's paint queue: the filters, one
/// marker per type per spot (`OEMGrouping`, cached per level and type; with
/// stacking off, one per point, `spots`), the markers in view in OEM's look
/// (`OEMRules.Marker`, the theme's yellow for collected, goal and count
/// accents, D6), floor and count badges, and a spread ring. Markers come
/// from cached pictures per type and look; collected points draw beneath,
/// groups over the rest, the points standing on their own (next goals,
/// route ends) over the groups, a ring over everything. The open card's
/// point is left to its mark (`OEMSurface.select`), so it is drawn once.
enum OEMPointsPainter {
    struct Request {
        let revision: Int
        /// Raised by new points or another region (every cached group goes).
        let dataRevision: Int
        let filterRevision: Int
        let points: [OEMPoint]
        let types: OEMTypes
        let filter: OEMSurface.Filter
        let floorID: String
        /// Plane units per map unit.
        let pixelScale: Double
        let zoom: Double
        /// The region's lowest zoom (where its first level's groups are measured).
        let minimumZoom: Double
        /// The point whose card is open: it stands on its own, its group shows
        /// one fewer; its marker is not drawn (its mark draws it).
        let selected: Int?
        /// A group spread in a ring (at the top zoom, or points on one spot).
        let spread: OEMSurface.Spread?
        /// Surface px per plane unit.
        let scale: CGFloat
        let rect: CGRect
        /// Pixels per surface px the picture is asked for, and the picture's
        /// own (`OEMSurface.pictureDensity`, within the pixel cap): its marker
        /// and badge pictures are drawn at it, and the marks reuse them.
        let pixels: CGFloat
        let density: CGFloat
        let icons: [String: CGImage]
        let accent: CGColor
        let language: String
    }

    /// 2D and 3D keep the nearest target. At the same spot unfinished
    /// markers win, then stacks, then the marker drawn last.
    struct Hit: Comparable {
        let index: Int
        let distance: CGFloat
        let collected: Bool
        let group: Bool

        static func < (lhs: Hit, rhs: Hit) -> Bool {
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.collected != rhs.collected { return !lhs.collected }
            if lhs.group != rhs.group { return lhs.group }
            return lhs.index > rhs.index
        }
    }

    /// What one marker looks like (OEM's three states, and grey on another floor).
    struct Look: Hashable {
        var collected = false
        var offFloor = false
        /// OEM's next goal (its `selected`): the accent ring and dropped
        /// pointer with a white halo; a bare icon's colours inverted.
        var goal = false
        /// A stack's completed fraction. Singles keep their original artwork.
        var progress: CGFloat = 0

        static func marker(_ members: [Int], points: [OEMPoint], filter: OEMSurface.Filter, offFloor: Bool) -> Look {
            let count = members.reduce(0) { $0 + (filter.collected.contains(points[$1].id) ? 1 : 0) }
            return Look(collected: count == members.count, offFloor: offFloor,
                        goal: members.count == 1 && filter.goals.contains(points[members[0]].id),
                        progress: members.count > 1 ? CGFloat(count) / CGFloat(members.count) : 0)
        }
    }

    /// Worker-confined caches: the filtered points by type, the groups per
    /// level and type and, with stacking off, per type (a filter change
    /// regroups only the types whose points it changed: a type shown or
    /// hidden, or a type's collected points hidden), and the shown region's
    /// marker and badge pictures for the current accent, at each density they
    /// were drawn at (a gesture's lower one and the settled one keep theirs,
    /// so neither is drawn again on every gesture).
    final class Cache {
        fileprivate var dataRevision = -1, filterRevision = -1
        fileprivate var filtered: [Int] = []
        /// The filtered points of each type (data order), the types in order of first appearance.
        fileprivate var byType: [String: [Int]] = [:]
        fileprivate var typeOrder: [String] = []
        fileprivate var groups: [Int: [String: [OEMCluster]]] = [:]
        fileprivate var spots: [String: [OEMCluster]] = [:]
        fileprivate struct SpriteKey: Hashable { let type: String; let look: Look; let icon: Bool; let subIcon: Bool; let pixels: CGFloat }
        fileprivate struct BadgeKey: Hashable { let key: String; let pixels: CGFloat }
        fileprivate var sprites: [SpriteKey: TerraMarkPicture] = [:]
        fileprivate var badges: [BadgeKey: TerraMarkPicture] = [:]
        fileprivate var accent: CGColor?

        /// The marker and badge pictures held (bytes); on the paint queue only.
        var bytes: Int { sprites.values.reduce(0) { $0 + $1.byteCount } + badges.values.reduce(0) { $0 + $1.byteCount } }

        /// The marker and badge pictures are drawn in `accent`: another one drops them.
        func use(accent next: CGColor) {
            guard accent != next else { return }
            sprites = [:]; badges = [:]; accent = next
        }

        /// Drops everything on `queue` (the page let go of its images).
        func release(on queue: DispatchQueue) {
            queue.async { [self] in removeAll() }
        }

        /// Drops everything now (on its own queue).
        func removeAll() {
            dataRevision = -1; filterRevision = -1; filtered = []; byType = [:]; typeOrder = []; groups = [:]; spots = [:]
            sprites = [:]; badges = [:]; accent = nil
        }
    }

    static func hitBox(framed: Bool) -> CGRect {
        let m = OEMRules.Marker.self
        if framed {
            return CGRect(x: -m.framedHitSize / 2, y: -m.frameCentreLift - m.framedHitSize / 2, width: m.framedHitSize, height: m.framedHitSize)
        }
        return CGRect(x: -m.bareHitSize / 2, y: -m.bareHitSize / 2, width: m.bareHitSize, height: m.bareHitSize)
    }

    /// A badge's rect from the marker's anchor (box px): the floor badge at
    /// OEM's corner, or a group's count badge at its own.
    static func badgeRect(_ size: CGSize, framed: Bool, cluster: Bool) -> CGRect {
        let m = OEMRules.Marker.self
        if cluster {
            let b = OEMRules.ClusterBadge.self
            return framed ? CGRect(x: b.framedCorner - size.width, y: -m.frameCentreLift - b.framedCorner, width: size.width, height: size.height)
                : CGRect(x: b.bareCorner - size.width, y: -b.bareCorner, width: size.width, height: size.height)
        }
        let b = OEMRules.FloorBadge.self
        return framed ? CGRect(x: b.framedCorner - size.width, y: -m.frameCentreLift - b.framedCorner, width: size.width, height: size.height)
            : CGRect(x: -size.width / 2, y: b.bareTop, width: size.width, height: size.height)
    }

    /// OEM's hover ring around a framed marker (radius and alpha, `discFill`
    /// at `ringWidth`): a group's wider and brighter. None for a bare icon,
    /// and none for a goal, whose halo stays as it is (OEM).
    static func hoverRing(framed: Bool, cluster: Bool, goal: Bool) -> (radius: CGFloat, alpha: CGFloat)? {
        guard framed, !goal else { return nil }
        let m = OEMRules.Marker.self
        return cluster ? (m.clusterHoverRingRadius, m.clusterHoverRingAlpha) : (m.hoverRingRadius, m.hoverRingAlpha)
    }

    /// Stacking off: every point its own marker, except points of one type
    /// on exactly one spot, which stay one group with a count so the ring can
    /// still reach each (OEM leaves them overlapped, only the top one clickable).
    static func spots(_ indices: [Int], of points: [OEMPoint]) -> [OEMCluster] {
        struct Spot: Hashable { let x: UInt64, z: UInt64 }
        var order: [Spot] = [], members: [Spot: [Int]] = [:]
        for index in indices {
            let spot = Spot(x: points[index].x.bitPattern, z: points[index].z.bitPattern)
            if members[spot] == nil { order.append(spot) }
            members[spot, default: []].append(index)
        }
        return order.compactMap { spot in
            members[spot].map { OEMCluster(type: points[$0[0]].type, position: points[$0[0]].position, members: $0) }
        }
    }

    static func paint(_ r: Request, cache: Cache, isCancelled: () -> Bool) -> OEMPointsPicture? {
        cache.use(accent: r.accent)
        if cache.dataRevision != r.dataRevision {
            // Another region (or new points): its groups and its marker pictures start over, so the
            // pictures held stay one region's (`Cache.bytes`).
            cache.byType = [:]; cache.typeOrder = []; cache.groups = [:]; cache.spots = [:]; cache.sprites = [:]; cache.badges = [:]
            cache.dataRevision = r.dataRevision; cache.filterRevision = -1
        }
        if cache.filterRevision != r.filterRevision {
            cache.filtered = r.points.indices.filter { index in
                // A type missing from `type.json` has no icon and is never drawn.
                r.types[r.points[index].type] != nil && r.filter.shows(r.points[index], index: index)
            }
            var byType: [String: [Int]] = [:], order: [String] = []
            for index in cache.filtered {
                let type = r.points[index].type
                if byType[type] == nil { order.append(type) }
                byType[type, default: []].append(index)
            }
            // Only the types whose points changed are grouped again.
            let changed = Set(byType.keys).union(cache.byType.keys).filter { byType[$0] != cache.byType[$0] }
            if !changed.isEmpty {
                for level in Array(cache.groups.keys) { changed.forEach { cache.groups[level]?[$0] = nil } }
                changed.forEach { cache.spots[$0] = nil }
            }
            cache.byType = byType; cache.typeOrder = order
            cache.filterRevision = r.filterRevision
        }
        guard !isCancelled() else { return nil }
        let level = OEMGrouping.level(zoom: r.zoom)
        var groups: [OEMCluster] = []
        if r.filter.stacks {
            let scale = OEMGrouping.scale(level: level, minimumZoom: r.minimumZoom)
            var byLevel = cache.groups[level] ?? [:]
            for type in cache.typeOrder {
                let typeGroups = byLevel[type] ?? OEMGrouping.groups(cache.byType[type] ?? [], of: r.points, width: { OEMGrouping.width(r.types[$0]) },
                                                                     scale: scale)
                byLevel[type] = typeGroups
                groups += typeGroups
            }
            cache.groups[level] = byLevel
        } else {
            for type in cache.typeOrder {
                let typeSpots = cache.spots[type] ?? spots(cache.byType[type] ?? [], of: r.points)
                cache.spots[type] = typeSpots
                groups += typeSpots
            }
        }
        guard !isCancelled() else { return nil }
        // The markers in view, in OEM's order: collected beneath, the rest,
        // groups, the points standing on their own (next goals and route
        // ends, X4 and X6, and the card's point), then a spread ring. A point
        // standing on its own or in the ring leaves its group, which keeps its
        // spot with fewer members.
        let reach = OEMRules.Points.reach / r.scale
        let area = r.rect.insetBy(dx: -reach, dy: -reach)
        let ringMembers = Set(r.spread?.members ?? [])
        let anyStand = !r.filter.goals.isEmpty || !r.filter.extras.isEmpty
        func stands(_ index: Int) -> Bool { anyStand && (r.filter.extras.contains(index) || r.filter.goals.contains(r.points[index].id)) }
        var beneath: [(OEMPointsPicture.Marker, Look)] = [], middle = beneath, top = beneath, raised = beneath
        var pulled: Int?, pulledGroup: [Int] = [], selectedShown = false, ringed: [Int] = [], standing: [Int] = []
        func plane(_ position: OEMMapPoint) -> CGPoint { CGPoint(x: position.x * r.pixelScale, y: -position.z * r.pixelScale) }
        func look(_ members: [Int]) -> Look {
            Look.marker(members, points: r.points, filter: r.filter, offFloor: members.allSatisfy { r.points[$0].floorID != r.floorID })
        }
        func single(_ index: Int, at spot: CGPoint) -> (OEMPointsPicture.Marker, Look)? {
            guard let type = r.types[r.points[index].type] else { return nil }
            let point = r.points[index]
            let shown = look([index])
            return (OEMPointsPicture.Marker(plane: spot, type: type.key, framed: !type.noFrame, members: [index],
                                            badge: point.tier != 0 ? "floor:" + point.floorID : nil, look: shown), shown)
        }
        func place(_ entry: (OEMPointsPicture.Marker, Look)) {
            if entry.1.collected { beneath.append(entry) }
            else if entry.0.members.count > 1 { top.append(entry) }
            else { middle.append(entry) }
        }
        for group in groups {
            var kept = group.members
            if r.selected != nil || !ringMembers.isEmpty || anyStand {
                kept = []
                for member in group.members {
                    if ringMembers.contains(member) { ringed.append(member) }
                    else if member == r.selected { selectedShown = true }
                    else if stands(member) { standing.append(member) }
                    else { kept.append(member) }
                }
                // The card alone took its point out: a click on the group counts it again (`OEMSurface.members(of:)`).
                if let selected = r.selected, group.members.count > 1, group.members.contains(selected), !ringMembers.contains(selected), !stands(selected) {
                    pulled = selected
                    pulledGroup = group.members.filter { !ringMembers.contains($0) && ($0 == selected || !stands($0)) }
                }
            }
            guard !kept.isEmpty else { continue }
            // A group left with one member is that member's own marker at its own spot.
            let spot = kept.count == 1 && group.members.count > 1 ? plane(r.points[kept[0]].position) : plane(group.position)
            guard area.contains(spot), let type = r.types[group.type] else { continue }
            if kept.count == 1 {
                if let entry = single(kept[0], at: spot) { place(entry) }
                continue
            }
            let shown = look(kept)
            place((OEMPointsPicture.Marker(plane: spot, type: type.key, framed: !type.noFrame, members: kept,
                                           badge: "count:\(kept.count):\(type.noFrame)", look: shown), shown))
        }
        for index in standing {
            let spot = plane(r.points[index].position)
            if area.contains(spot), let entry = single(index, at: spot) { raised.append(entry) }
        }
        if let selected = r.selected, selectedShown, let entry = single(selected, at: plane(r.points[selected].position)) { raised.append(entry) }
        // The ring: each member at its place around the group's spot, a thin line to its real spot.
        var ring: [(OEMPointsPicture.Marker, Look)] = [], lines: [(CGPoint, CGPoint)] = []
        if let spread = r.spread, !ringed.isEmpty {
            let members = spread.members.filter(ringed.contains)
            // Neighbours a marker's width and a gap apart, so no two touch.
            let width = CGFloat(OEMGrouping.width(r.types[r.points[members[0]].type])) + HUDMetric.rowGap
            for (index, offset) in zip(members, ringOffsets(count: members.count, width: width)) {
                let spot = CGPoint(x: spread.anchor.x + offset.x / r.scale, y: spread.anchor.y + offset.y / r.scale)
                guard let entry = single(index, at: spot) else { continue }
                ring.append(entry)
                lines.append((spot, plane(r.points[index].position)))
            }
        }
        let ordered = [beneath, middle, top, raised].flatMap { $0.sorted { $0.0.plane.y < $1.0.plane.y } } + ring
        guard !isCancelled() else { return nil }
        var image: CGImage?
        var typesInView = Set<String>(), omitted: Int?
        if !ordered.isEmpty {
            guard let ctx = TerraOutlinePainter.context(for: r.rect, density: r.scale * r.density) else { return nil }
            // Drawn in the context's own pixels: every marker and badge picture is drawn at the picture's
            // density, so each lands pixel for pixel at a whole-pixel origin, a straight blend with no
            // resampling (thousands of markers with stacking off far out).
            let device = ctx.ctm
            ctx.concatenate(device.inverted())
            ctx.interpolationQuality = .none
            /// A picture whose `rect` (box px, y down) hangs from `anchor` (pixels, y up).
            func blit(_ image: CGImage, _ rect: CGRect, from anchor: CGPoint) {
                let left = (anchor.x + rect.minX * r.density).rounded(), top = (anchor.y - rect.minY * r.density).rounded()
                ctx.draw(image, in: CGRect(x: left, y: top - CGFloat(image.height), width: CGFloat(image.width), height: CGFloat(image.height)))
            }
            for (index, entry) in ordered.enumerated() {
                if index % 64 == 0, isCancelled() { return nil }
                if index == ordered.count - ring.count, !lines.isEmpty {
                    ctx.setStrokeColor(r.accent.copy(alpha: OEMRules.Cluster.ringLineAlpha) ?? r.accent)
                    ctx.setLineWidth(OEMRules.Cluster.ringLineWidth * r.density)
                    for (from, to) in lines { ctx.move(to: from.applying(device)); ctx.addLine(to: to.applying(device)) }
                    ctx.strokePath()
                }
                let (marker, look) = entry
                typesInView.insert(marker.type)
                // The card's point is drawn by its mark alone (drawn twice, a collected one would read darker).
                if marker.members.count == 1, marker.members[0] == r.selected { omitted = r.selected; continue }
                guard let type = r.types[marker.type], let sprite = self.sprite(type, look: look, icons: r.icons, accent: r.accent, pixels: r.density,
                                                                                 cache: cache) else { continue }
                // A collected marker's picture carries its fade (`sprite`); its badge is drawn faded here.
                let anchor = marker.plane.applying(device)
                blit(sprite.image, sprite.rect, from: anchor)
                if let key = marker.badge, let badge = self.badge(key, accent: r.accent, language: r.language, pixels: r.density, cache: cache) {
                    if look.collected { ctx.setAlpha(fade(type)) }
                    blit(badge.image, badgeRect(badge.rect.size, framed: marker.framed, cluster: marker.members.count > 1), from: anchor)
                    ctx.setAlpha(1)
                }
            }
            guard !isCancelled() else { return nil }
            image = ctx.makeImage()
        }
        // The marks' pictures, the picture's own: every type and look drawn, and
        // the card's point's type in each state at its floor's look, so a click,
        // the tick or Space shows the point's next state before the next picture lands.
        var keys = Set<OEMPointsPicture.SpriteKey>(), badges: [String: TerraMarkPicture] = [:]
        for (marker, look) in ordered {
            keys.insert(OEMPointsPicture.SpriteKey(type: marker.type, look: look))
            // The marks reuse the picture's badges (a count's text is costly to draw twice per paint).
            if let key = marker.badge, badges[key] == nil { badges[key] = cache.badges[Cache.BadgeKey(key: key, pixels: r.density)] }
        }
        if let selected = r.selected, selectedShown || ringed.contains(selected) {
            let point = r.points[selected], offFloor = point.floorID != r.floorID
            for state in [Look(offFloor: offFloor), Look(offFloor: offFloor, goal: true), Look(collected: true, offFloor: offFloor)] {
                keys.insert(OEMPointsPicture.SpriteKey(type: point.type, look: state))
            }
        }
        var sprites: [OEMPointsPicture.SpriteKey: TerraMarkPicture] = [:]
        for key in keys {
            if let type = r.types[key.type], let sprite = self.sprite(type, look: key.look, icons: r.icons, accent: r.accent, pixels: r.density, cache: cache) {
                sprites[key] = sprite
            }
        }
        // The hit grid, in cells of `OEMRules.Points.hitCell` box px at this scale.
        let cell = OEMRules.Points.hitCell / r.scale
        var grid: [OEMPointsPicture.Cell: [Int]] = [:]
        for (index, entry) in ordered.enumerated() { grid[OEMPointsPicture.Cell(plane: entry.0.plane, size: cell), default: []].append(index) }
        return OEMPointsPicture(revision: r.revision, image: image, rect: r.rect, scale: r.scale, pixelsPerPoint: r.pixels, density: r.density, level: level,
                                markers: ordered.map(\.0), grid: grid, cell: cell, sprites: sprites, badges: badges,
                                typesInView: typesInView, filteredCount: cache.filtered.count, pulled: pulled, pulledGroup: pulledGroup,
                                omitted: omitted, ringCount: ring.count)
    }

    /// Where a spread ring puts its `count` members around their group's
    /// spot (box px): the first circle holds at most `Cluster.ringPerCircle`
    /// at a radius that keeps neighbours one `width` apart (and at least one
    /// width out); each further circle is one width further out and holds as
    /// many as fit one width apart. Members go round from the top.
    static func ringOffsets(count: Int, width: CGFloat) -> [CGPoint] {
        guard count > 0, width > 0 else { return [] }
        var offsets: [CGPoint] = [], left = count
        let first = min(count, OEMRules.Cluster.ringPerCircle)
        var radius = max(width, width / (2 * sin(.pi / CGFloat(max(2, first))))), capacity = first
        while left > 0 {
            let here = min(left, capacity)
            for index in 0..<here {
                let angle = -CGFloat.pi / 2 + 2 * .pi * CGFloat(index) / CGFloat(here)
                offsets.append(CGPoint(x: radius * cos(angle), y: radius * sin(angle)))
            }
            left -= here
            radius += width
            capacity = max(1, Int((2 * .pi * radius / width).rounded(.down)))
        }
        return offsets
    }

    /// Draws `image` upright into `rect` of a y-down context.
    static func drawUpright(_ image: CGImage, in rect: CGRect, ctx: CGContext) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX, y: rect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(origin: .zero, size: rect.size))
        ctx.restoreGState()
    }

    // MARK: Marker pictures

    /// A marker's picture at `pixels` per box px (the points picture's own
    /// density, `Request.density`; the 3D Map's drawable's), cached in
    /// `cache` (its owner's queue only): the picture draws it pixel for
    /// pixel, and the hovered and selected marks show the same picture. A
    /// collected one is faded as a whole (`fade`), so it too is drawn at full alpha.
    static func sprite(_ type: OEMType, look asked: Look, icons: [String: CGImage], accent: CGColor, pixels: CGFloat, cache: Cache) -> TerraMarkPicture? {
        let look = drawnLook(type, asked)
        let icon = icons[type.icon], sub = type.subIcon.flatMap { icons[$0] }
        let key = Cache.SpriteKey(type: type.key, look: look, icon: icon != nil, subIcon: sub != nil, pixels: pixels)
        if let cached = cache.sprites[key] { return cached }
        var colour = look; colour.offFloor = false
        // Another floor's grey reuses the coloured picture, unless it is faded (`finished`).
        let made = look.offFloor && !look.collected
            ? sprite(type, look: colour, icons: icons, accent: accent, pixels: pixels, cache: cache).flatMap(greyed)
            : finished(draw(type, icon: icon, subIcon: sub, look: colour, accent: accent, pixels: pixels), type, look)
        cache.sprites[key] = made
        return made
    }

    /// One marker picture drawn now, with no cache: the main thread's marks
    /// use it for a look the shown picture has no picture of (a first
    /// click's next state, before the picture with it lands). The same
    /// picture as the painter's.
    static func picture(_ type: OEMType, look asked: Look, icons: [String: CGImage], accent: CGColor, pixels: CGFloat) -> TerraMarkPicture? {
        let look = drawnLook(type, asked)
        var colour = look; colour.offFloor = false
        return finished(draw(type, icon: icons[type.icon], subIcon: type.subIcon.flatMap { icons[$0] }, look: colour, accent: accent, pixels: pixels),
                        type, look)
    }

    /// A drawn marker picture in its look: grey on another floor, then a
    /// collected one faded as a whole (grey first: `grey` keeps a picture's own alpha).
    private static func finished(_ drawn: TerraMarkPicture?, _ type: OEMType, _ look: Look) -> TerraMarkPicture? {
        let shown = look.offFloor ? drawn.flatMap(greyed) : drawn
        return look.collected ? shown.flatMap { faded($0, fade(type)) } : shown
    }

    /// A collected marker's alpha (OEM's): a framed one's, a bare icon's.
    static func fade(_ type: OEMType) -> CGFloat {
        type.noFrame ? OEMRules.Marker.collectedIconAlpha : OEMRules.Marker.collectedAlpha
    }

    /// A picture drawn whole at `alpha` (as OEM fades the whole marker).
    private static func faded(_ picture: TerraMarkPicture, _ alpha: CGFloat) -> TerraMarkPicture? {
        let image = picture.image
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.setAlpha(alpha)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: picture.rect) }
    }

    /// The look a marker is drawn in: a bare goal stays in colour on another floor (OEM).
    private static func drawnLook(_ type: OEMType, _ asked: Look) -> Look {
        var look = asked
        if type.noFrame, look.goal { look.offFloor = false }
        return look
    }

    private static func greyed(_ picture: TerraMarkPicture) -> TerraMarkPicture? {
        grey(picture.image).map { TerraMarkPicture(image: $0, rect: picture.rect) }
    }

    /// OEM's framed marker (shadowed disc, ring, cover-fit icon, arrow, sub
    /// icon) or its bare icon, box px with the anchor at the origin, in a
    /// look: collected, the disc in the accent; a goal, the ring and the
    /// dropped pointer in the accent with OEM's white halo, a bare icon's
    /// colours inverted.
    static func draw(_ type: OEMType, icon: CGImage?, subIcon: CGImage?, look: Look, accent: CGColor, pixels: CGFloat) -> TerraMarkPicture? {
        let m = OEMRules.Marker.self
        let centre = CGPoint(x: 0, y: -m.frameCentreLift)
        let shadowReach = m.ringRadius + m.ringWidth + m.discShadowBlur
        var rect: CGRect
        if type.noFrame {
            rect = CGRect(x: -m.bareSize.width / 2, y: -m.bareSize.height / 2, width: m.bareSize.width, height: m.bareSize.height)
                .insetBy(dx: -m.ringWidth * 2, dy: -m.ringWidth * 2)
        } else {
            rect = CGRect(x: centre.x - shadowReach, y: centre.y - shadowReach, width: 2 * shadowReach, height: 2 * shadowReach)
            rect = rect.union(CGRect(x: -m.arrowShadowBlur * 2, y: centre.y + m.arrowTip.y, width: m.arrowShadowBlur * 4,
                                     height: m.arrowSelectedDrop + m.arrowShadowBlur * 2))
        }
        let subRect = CGRect(x: centre.x + m.subIconOffset.x - m.subIconSize / 2, y: centre.y + m.subIconOffset.y - m.subIconSize / 2,
                             width: m.subIconSize, height: m.subIconSize)
        if type.subIcon != nil { rect = rect.union(subRect) }
        rect = rect.integral
        guard let ctx = TerraOutlinePainter.context(for: rect, density: pixels) else { return nil }
        ctx.interpolationQuality = .high
        let white = HUDColor.rgb(m.discFill)
        if type.noFrame {
            if let icon {
                let shown = look.goal ? invert(icon) ?? icon : icon
                drawUpright(shown, in: fit(icon, in: CGRect(x: -m.bareSize.width / 2, y: -m.bareSize.height / 2,
                                                            width: m.bareSize.width, height: m.bareSize.height), cover: false), ctx: ctx)
            }
        } else {
            func circle(_ radius: CGFloat) -> CGRect { CGRect(x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius) }
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: m.discShadowBlur * pixels, color: HUDColor.black(1))
            ctx.setFillColor(white); ctx.fillEllipse(in: circle(m.discRadius))
            ctx.restoreGState()
            ctx.setFillColor(look.collected ? accent : white); ctx.fillEllipse(in: circle(m.discRadius))
            ctx.setStrokeColor(look.goal ? accent : white); ctx.setLineWidth(m.ringWidth)
            ctx.strokeEllipse(in: circle(m.ringRadius))
            if look.goal { ctx.setStrokeColor(white); ctx.strokeEllipse(in: circle(m.goalHaloRadius)) }
            if let icon {
                let box = CGRect(x: centre.x - m.iconBox / 2, y: centre.y - m.iconBox / 2, width: m.iconBox, height: m.iconBox)
                ctx.saveGState(); ctx.clip(to: box)
                drawUpright(icon, in: fit(icon, in: box, cover: true), ctx: ctx)
                ctx.restoreGState()
            }
            let drop = look.goal && type.subIcon == nil ? m.arrowSelectedDrop : 0
            let arrow = CGMutablePath()
            arrow.addLines(between: [m.arrowLeft, m.arrowRight, m.arrowTip].map { CGPoint(x: centre.x + $0.x, y: centre.y + $0.y + drop) })
            arrow.closeSubpath()
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: m.arrowShadowBlur * pixels, color: HUDColor.black(m.arrowShadowAlpha))
            ctx.setFillColor(look.goal ? accent : white); ctx.addPath(arrow); ctx.fillPath()
            ctx.restoreGState()
        }
        if look.progress > 0 {
            let radius = type.noFrame ? m.bareSize.width / 2 + m.ringWidth : m.ringRadius
            let start = -CGFloat.pi / 2
            ctx.setLineWidth(m.ringWidth)
            ctx.setStrokeColor(accent)
            ctx.addArc(center: type.noFrame ? .zero : centre, radius: radius, startAngle: start,
                       endAngle: start + 2 * .pi * look.progress, clockwise: false)
            ctx.strokePath()
        }
        if let subIcon {
            ctx.saveGState()
            if look.collected { ctx.setAlpha(m.collectedIconAlpha) }
            drawUpright(subIcon, in: fit(subIcon, in: subRect, cover: false), ctx: ctx)
            ctx.restoreGState()
        }
        return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
    }

    /// `image` fitted into `box`: cover (cropped by the caller) or contain, centred.
    static func fit(_ image: CGImage, in box: CGRect, cover: Bool) -> CGRect {
        let w = CGFloat(max(1, image.width)), h = CGFloat(max(1, image.height))
        let s = cover ? max(box.width / w, box.height / h) : min(box.width / w, box.height / h)
        return CGRect(x: box.midX - w * s / 2, y: box.midY - h * s / 2, width: w * s, height: h * s)
    }

    /// A bare goal's icon (OEM's `invert`): each colour turned over, its alpha
    /// kept (premultiplied: a channel becomes alpha less itself).
    static func invert(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for offset in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = pixels[offset + 3]
            for channel in 0..<3 { pixels[offset + channel] = alpha &- min(alpha, pixels[offset + channel]) }
        }
        return ctx.makeImage()
    }

    /// A marker on another floor: the same picture in grey (OEM's grayscale):
    /// its saturation taken away, then its own alpha again.
    static func grey(_ image: CGImage) -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(image, in: rect)
        ctx.setBlendMode(.saturation); ctx.setFillColor(HUDColor.black(1)); ctx.fill(rect)
        ctx.setBlendMode(.destinationIn); ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    /// A floor badge ("floor:L2") or a group's count ("count:12:false") at `pixels` per box px, cached.
    static func badge(_ key: String, accent: CGColor, language: String, pixels: CGFloat, cache: Cache) -> TerraMarkPicture? {
        let cacheKey = Cache.BadgeKey(key: key, pixels: pixels)
        if let cached = cache.badges[cacheKey] { return cached }
        let parts = key.split(separator: ":").map(String.init)
        let made: TerraMarkPicture?
        if parts.first == "count", parts.count == 3 {
            let b = OEMRules.ClusterBadge.self, bare = parts[2] == "true"
            made = pill(parts[1], fill: bare ? accent.copy(alpha: b.bareAlpha) ?? accent : accent, ink: HUDColor.nearBlack,
                        fontSize: b.fontSize, height: b.height, minimumWidth: b.minimumWidth, padding: b.padding, radius: b.cornerRadius,
                        language: language, pixels: pixels)
        } else if parts.first == "floor", parts.count == 2 {
            let b = OEMRules.FloorBadge.self
            let tier = parts[1].hasPrefix("B") ? -(Int(parts[1].dropFirst()) ?? 1) : (Int(parts[1].dropFirst()) ?? 1)
            let colours = b.colours(tier: tier) ?? b.upper[0]
            made = pill(parts[1], fill: HUDColor.rgb(colours.fill), ink: HUDColor.rgb(colours.text), fontSize: b.fontSize, height: b.height,
                        minimumWidth: b.minimumWidth, padding: b.padding, radius: b.cornerRadius, language: language, pixels: pixels)
        } else { made = nil }
        cache.badges[cacheKey] = made
        return made
    }

    static func pill(_ text: String, fill: CGColor, ink: CGColor, fontSize: CGFloat, height: CGFloat, minimumWidth: CGFloat,
                     padding: CGFloat, radius: CGFloat, language: String, pixels: CGFloat) -> TerraMarkPicture? {
        let style = HUDTextStyle(size: fontSize, weight: .bold, color: ink, tabular: true)
        let textWidth = HUDText.width(text, style, language: language)
        let width = max(minimumWidth, ceil(textWidth + padding))
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let ctx = TerraOutlinePainter.context(for: rect, density: pixels) else { return nil }
        ctx.setFillColor(fill)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: min(radius, height / 2), cornerHeight: min(radius, height / 2), transform: nil))
        ctx.fillPath()
        HUDArtwork.draw(text, style: style, in: CGRect(x: (width - textWidth) / 2, y: 0, width: textWidth, height: height), ctx: ctx, language: language)
        return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
    }
}

// MARK: - Routes

/// One point's routes laid out for drawing (OEM's `DK`, `gK` and its
/// timeline): the lines in draw order with their draw-in timing, the dots
/// and the unlock bubbles, on the plane. Built from `OEMRouteScene` on the
/// main thread, on the next run-loop turn after a card opens or the pointer
/// rests on an icon.
///
/// - A relation is a dashed line from the butterfly to its chest, with a dot
///   at the end away from the point shown.
/// - A butterfly route runs solid from the butterfly to each stage's entry,
///   dashed through the stage and solid into its chest: a branch stage solid
///   to its centre, then dashed to every member together; a collinear line,
///   and each multiline line, one dashed line timed by its ends' distance.
///   A hollow dot marks every butterfly, a filled one a branch's centre.
/// - A Locked Crate's three dashed lines to its bubbles draw together.
/// - An Aurylene trail is its smooth curve (`OEMRouteIndex.Trail`), with the red band.
///
/// Lines draw in one after another, each over min(`maximum`, `minimum` + `k`
/// × √length in map units); a whole draw-in longer than `sequenceCap` is
/// sped up to fit it.
struct OEMRouteLayout {
    enum Role { case aurylene, butterfly, relation, unlock }

    struct Line {
        let path: CGPath
        let style: OEMRules.Behavior.Line
        let role: Role
        /// Seconds after the draw-in starts, and how long the line takes.
        let begin: TimeInterval
        let duration: TimeInterval
        /// An Aurylene trail's length in plane units (the red band runs along it).
        let trailLength: CGFloat?
    }

    struct Dot: Equatable {
        let point: CGPoint
        let style: OEMRules.Behavior.Dot
        let role: Role
    }

    let pointID: String
    /// The scene's records (`OEMRouteScene.indices`): another scene with the same draws the same.
    let indices: [Int]
    let lines: [Line]
    let dots: [Dot]
    /// A Locked Crate's unlock bubbles.
    let bubbles: [CGPoint]
    /// The whole draw-in (seconds).
    let duration: TimeInterval

    /// At most `Behavior.maximumSceneLines` lines and bubbles and
    /// `maximumSceneDots` dots, in draw order (far above any real point's).
    init(scene: OEMRouteScene, pixelScale: Double) {
        let rules = OEMRules.Behavior.self
        var lines: [Line] = [], dots: [Dot] = [], bubbles: [CGPoint] = []
        var timeline: TimeInterval = 0
        func distance(_ a: CGPoint, _ b: CGPoint) -> Double { Double(hypot(b.x - a.x, b.y - a.y)) / pixelScale }
        func length(_ points: [CGPoint]) -> Double { zip(points, points.dropFirst()).reduce(0) { $0 + distance($1.0, $1.1) } }
        func polyline(_ points: [CGPoint]) -> CGPath {
            let path = CGMutablePath()
            path.addLines(between: points)
            return path
        }
        var full: Bool { lines.count >= rules.maximumSceneLines }
        func dot(_ item: Dot) { if dots.count < rules.maximumSceneDots { dots.append(item) } }
        // OEM's `Lo`: a line after the ones before; one of no length is left out.
        func next(_ path: CGPath, length: Double, time: TimeInterval? = nil, style: OEMRules.Behavior.Line, role: Role,
                  drawIn: OEMRules.Behavior.DrawIn, trail: CGFloat? = nil) {
            guard length > 0, !full else { return }
            let time = time ?? drawIn.duration(mapLength: length)
            lines.append(Line(path: path, style: style, role: role, begin: timeline, duration: time, trailLength: trail))
            timeline += time
        }
        // OEM's `kh`: lines drawn together; the next starts after the longest.
        func together(_ items: [[CGPoint]], style: OEMRules.Behavior.Line, role: Role, drawIn: OEMRules.Behavior.DrawIn) {
            var longest: TimeInterval = 0
            for points in items where !full {
                let size = length(points)
                guard size > 0 else { continue }
                let time = drawIn.duration(mapLength: size)
                lines.append(Line(path: polyline(points), style: style, role: role, begin: timeline, duration: time, trailLength: nil))
                longest = max(longest, time)
            }
            timeline += longest
        }
        func butterfly(start: CGPoint, stages: [OEMBehaviorRecord.Stage], target: CGPoint?) {
            // OEM's `gK`: the route's segments in order; one whose points all lie near its first is left out.
            struct Segment { let stage: Int; let members: Bool; let dashed: Bool; let points: [CGPoint] }
            var segments: [Segment] = []
            func add(_ stage: Int, members: Bool, dashed: Bool, _ points: [CGPoint]) {
                guard let first = points.first, points.contains(where: { distance(first, $0) > rules.segmentMinimum }) else { return }
                segments.append(Segment(stage: stage, members: members, dashed: dashed, points: points))
            }
            var at = start
            for (index, stage) in stages.enumerated() {
                if stage.mode == .branch {
                    guard let centre = stage.centre else { continue }
                    add(index, members: false, dashed: false, [at, centre])
                    for member in stage.points { add(index, members: true, dashed: true, [centre, member]) }
                    at = centre
                    continue
                }
                for line in stage.lines where !line.isEmpty {
                    add(index, members: false, dashed: false, [at, line[0]])
                    for (from, to) in zip(line, line.dropFirst()) { add(index, members: true, dashed: true, [from, to]) }
                    at = line[line.count - 1]
                }
            }
            if let target { add(stages.count, members: false, dashed: false, [at, target]) }
            // OEM's `DK`: the dashed members of one stage drawn as OEM groups them.
            var position = 0
            while position < segments.count {
                let segment = segments[position]
                guard segment.dashed, segment.members else {
                    next(polyline(segment.points), length: length(segment.points), style: rules.butterflyLine, role: .butterfly,
                         drawIn: rules.butterflyDrawIn)
                    position += 1
                    continue
                }
                var run: [[CGPoint]] = []
                while position < segments.count, segments[position].dashed, segments[position].members, segments[position].stage == segment.stage {
                    run.append(segments[position].points)
                    position += 1
                }
                if stages[segment.stage].mode == .branch {
                    together(run, style: rules.butterflyDashLine, role: .butterfly, drawIn: rules.butterflyDrawIn)
                } else {
                    let points = run[0] + run.dropFirst().flatMap { $0.dropFirst() }
                    next(polyline(points), length: length(points), time: rules.butterflyDrawIn.duration(mapLength: distance(points[0], points[points.count - 1])),
                         style: rules.butterflyDashLine, role: .butterfly, drawIn: rules.butterflyDrawIn)
                }
            }
            for stage in stages {
                stage.points.forEach { dot(Dot(point: $0, style: rules.butterflyDot, role: .butterfly)) }
                if stage.mode == .branch, let centre = stage.centre { dot(Dot(point: centre, style: rules.branchDot, role: .butterfly)) }
            }
        }
        for (position, record) in scene.records.enumerated() where !full {
            switch record {
            case .relation(let anchor, _, let from, let to):
                next(polyline([from, to]), length: distance(from, to), style: rules.relationLine, role: .relation, drawIn: rules.relationDrawIn)
                dot(Dot(point: anchor == scene.pointID ? to : from, style: rules.endDot, role: .relation))
            case .butterflyPath(_, let start, let target, let stages):
                butterfly(start: start, stages: stages, target: target)
            case .unlockGroup(_, let at, let helpers):
                together(helpers.map { [at, $0] }, style: rules.unlockLine, role: .unlock, drawIn: rules.unlockDrawIn)
                bubbles += helpers.prefix(rules.maximumSceneLines - bubbles.count)
            case .trajectory:
                // A trail of no length has no curve and draws nothing (OEM).
                guard let trail = scene.trails[position] else { continue }
                next(trail.path, length: trail.length, style: rules.trailLine, role: .aurylene, drawIn: rules.trailDrawIn,
                     trail: CGFloat(trail.length * pixelScale))
            }
        }
        // OEM's `MK`: a draw-in past the cap is sped up to fit it.
        let fit = timeline > rules.sequenceCap ? rules.sequenceCap / timeline : 1
        pointID = scene.pointID
        indices = scene.indices
        self.lines = lines.map { Line(path: $0.path, style: $0.style, role: $0.role, begin: $0.begin * fit, duration: $0.duration * fit, trailLength: $0.trailLength) }
        self.dots = dots
        self.bubbles = bubbles
        duration = timeline * fit
    }
}

/// One point's routes on the map (`OEMRouteLayout`) in one group on the
/// plane: every line's black casing (OEM's drop shadow, drawn without an
/// offscreen pass), the lines, the Aurylene bands, the dots and the unlock
/// bubbles. Widths, dashes, dots and bubbles keep their screen size at every
/// zoom (`applyScale`). The draw-in and the band are Core Animation only:
/// no timer runs, and `stopAnimations` leaves the lines drawn whole.
final class OEMRouteDrawing {
    let layout: OEMRouteLayout
    let group = HUDLayer.plain("oem.route")
    /// Each line of `layout.lines` with its casing.
    private var lines: [(line: CAShapeLayer, casing: CAShapeLayer)] = []
    /// Each trail's band over a doubled copy of its curve: its steps
    /// (`bandSteps`), outermost first, each over the one before, the core last.
    private var bands: [(steps: [CAShapeLayer], line: Int)] = []
    private var dots: [(layer: CAShapeLayer, style: OEMRules.Behavior.Dot, role: OEMRouteLayout.Role, points: [CGPoint])] = []
    /// The dots standing in for the bubbles while their picture is not in memory.
    private let standIns = HUDLayer.shape("oem.route.standin")
    private var bubbles: [CALayer] = []
    private var hasBubble = false
    /// When each band's cycle began (host time): once its trail drew in.
    private var bandEpochs: [CFTimeInterval]
    /// The scale the running bands were measured at (none while stopped).
    private var bandScale: CGFloat?
    private var scale: CGFloat = 0

    private static let drawInKey = "oem.route.draw"
    private static let bandKey = "oem.route.band"

    /// Inside no transaction: the layers are built in one.
    init(scene: OEMRouteScene, pixelScale: Double, colour: (OEMRouteLayout.Role) -> CGColor) {
        layout = OEMRouteLayout(scene: scene, pixelScale: pixelScale)
        let rules = OEMRules.Behavior.self
        bandEpochs = Array(repeating: CACurrentMediaTime(), count: layout.lines.count)
        HUDMotion.perform {
            group.anchorPoint = .zero; group.bounds = .zero
            func stroke(_ name: String, _ path: CGPath, cap: CAShapeLayerLineCap) -> CAShapeLayer {
                let layer = HUDLayer.shape(name)
                layer.path = path; layer.fillColor = nil; layer.lineCap = cap; layer.lineJoin = .round
                return layer
            }
            for line in layout.lines {
                lines.append((stroke("oem.route.line", line.path, cap: .round), stroke("oem.route.casing", line.path, cap: .round)))
            }
            for (index, line) in layout.lines.enumerated() where line.trailLength != nil {
                let doubled = CGMutablePath()
                doubled.addPath(line.path); doubled.addPath(line.path)
                let steps = Self.bandSteps.map { step -> CAShapeLayer in
                    let layer = stroke("oem.route.band", doubled, cap: .butt)
                    layer.strokeColor = HUDTheme.mixed(HUDColor.rgb(rules.aurylene), HUDColor.rgb(rules.flow), step.flow)
                    // Empty until a band runs: the trail shows plain.
                    layer.strokeStart = 0; layer.strokeEnd = 0
                    return layer
                }
                bands.append((steps, index))
            }
            var order: [(OEMRules.Behavior.Dot, OEMRouteLayout.Role)] = [], points: [Int: [CGPoint]] = [:]
            for dot in layout.dots {
                let index = order.firstIndex { $0.0 == dot.style && $0.1 == dot.role } ?? { order.append((dot.style, dot.role)); return order.count - 1 }()
                points[index, default: []].append(dot.point)
            }
            dots = order.enumerated().map { (HUDLayer.shape("oem.route.dots"), $0.element.0, $0.element.1, points[$0.offset] ?? []) }
            bubbles = layout.bubbles.map { point in
                let bubble = HUDLayer.plain("oem.route.bubble")
                bubble.bounds = CGRect(x: 0, y: 0, width: rules.bubbleSize, height: rules.bubbleSize)
                bubble.position = point
                bubble.contentsGravity = .resize
                bubble.isHidden = true
                return bubble
            }
            lines.forEach { group.addSublayer($0.casing) }
            lines.forEach { group.addSublayer($0.line) }
            bands.forEach { $0.steps.forEach(group.addSublayer) }
            dots.forEach { group.addSublayer($0.layer) }
            group.addSublayer(standIns)
            bubbles.forEach(group.addSublayer)
        }
        recolour(colour)
    }

    /// The role colours (a new theme colour recolours the butterflies).
    func recolour(_ colour: (OEMRouteLayout.Role) -> CGColor) {
        let rules = OEMRules.Behavior.self
        HUDMotion.perform {
            for (index, line) in layout.lines.enumerated() {
                lines[index].line.strokeColor = colour(line.role).copy(alpha: line.style.alpha)
                lines[index].casing.strokeColor = HUDColor.black(rules.casingAlpha)
            }
            for dot in dots {
                dot.layer.strokeColor = colour(dot.role)
                dot.layer.fillColor = dot.style.filled ? colour(dot.role) : nil
            }
            standIns.strokeColor = colour(.unlock)
            standIns.fillColor = rules.standInDot.filled ? colour(.unlock) : nil
        }
    }

    /// Screen sizes at the scale `k`: widths, dashes, the casings' drop, the
    /// dots' radii and the bubbles' counter-scale.
    func applyScale(_ k: CGFloat) {
        guard k > 0, k.isFinite, k != scale else { return }
        scale = k
        let rules = OEMRules.Behavior.self
        HUDMotion.perform {
            for (index, line) in layout.lines.enumerated() {
                let pair = lines[index], dash = OEMSurface.dash(line.style.dash, scale: k)
                pair.line.lineWidth = line.style.width / k
                pair.line.lineDashPattern = dash
                pair.casing.lineWidth = (line.style.width + 2 * rules.shadowRadius) / k
                pair.casing.lineDashPattern = dash
                pair.casing.position = CGPoint(x: 0, y: rules.shadowOffset / k)
            }
            for band in bands {
                let width = layout.lines[band.line].style.width / k
                band.steps.forEach { $0.lineWidth = width }
            }
            for dot in dots { dot.layer.path = Self.circles(dot.points, radius: dot.style.radius / k); dot.layer.lineWidth = dot.style.stroke / k }
            standIns.path = hasBubble ? nil : Self.circles(layout.bubbles, radius: rules.standInDot.radius / k)
            standIns.lineWidth = rules.standInDot.stroke / k
            let counter = CATransform3DMakeScale(1 / k, 1 / k, 1)
            bubbles.forEach { $0.transform = counter }
        }
    }

    private static func circles(_ points: [CGPoint], radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for point in points { path.addEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: 2 * radius, height: 2 * radius)) }
        return path
    }

    /// The bubbles' picture, or the stand-in dots while it is not in memory.
    func setBubbles(_ image: CGImage?) {
        guard !bubbles.isEmpty else { return }
        hasBubble = image != nil
        let rules = OEMRules.Behavior.self
        HUDMotion.perform {
            for bubble in bubbles { bubble.contents = image; bubble.isHidden = image == nil }
            standIns.path = hasBubble || scale <= 0 ? nil : Self.circles(layout.bubbles, radius: rules.standInDot.radius / scale)
        }
    }

    /// The lines draw in from their start, one after another (casings with
    /// their line); each band starts once its trail is drawn.
    func drawIn() {
        let now = CACurrentMediaTime()
        let (a, b, c, d) = OEMRules.Behavior.drawInCurve
        let curve = CAMediaTimingFunction(controlPoints: a, b, c, d)
        for (index, line) in layout.lines.enumerated() {
            for layer in [lines[index].line, lines[index].casing] {
                let grow = CABasicAnimation(keyPath: "strokeEnd")
                grow.fromValue = 0; grow.toValue = 1
                grow.beginTime = layer.convertTime(now, from: nil) + line.begin
                grow.duration = line.duration
                grow.timingFunction = curve
                grow.fillMode = .backwards
                layer.add(grow, forKey: Self.drawInKey)
            }
            bandEpochs[index] = now + line.begin + line.duration
        }
        bandScale = nil
    }

    /// The band's steps, outermost first: each one's reach from the band's
    /// middle (a share of the band's length) and its share of the flow colour
    /// (the rest the trail's), from OEM's smoothstep at the step's middle; the core last, all flow.
    static let bandSteps: [(reach: CGFloat, flow: CGFloat)] = {
        let band = OEMRules.Behavior.Band.self, count = CGFloat(band.steps)
        return (0..<band.steps).map { step -> (reach: CGFloat, flow: CGFloat) in
            let outer = count - CGFloat(step), t = (outer - 0.5) / count
            return (band.core + band.shoulder * outer / count, 1 - t * t * (3 - 2 * t))
        } + [(band.core, 1)]
    }()

    /// The bands run (each `Band.share` of its trail's length on screen at
    /// the scale `k`, within `Band.minimum` and `Band.maximum`), keeping their
    /// phase, or stop and leave the trail plain.
    func setBands(running: Bool, scale k: CGFloat) {
        guard !bands.isEmpty else { return }
        guard running, k > 0 else {
            bands.forEach { band in band.steps.forEach { $0.removeAnimation(forKey: Self.bandKey) } }
            bandScale = nil
            return
        }
        guard bandScale != k || runningBands < bands.count else { return }
        bandScale = k
        let rules = OEMRules.Behavior.Band.self
        for band in bands {
            guard let length = layout.lines[band.line].trailLength, length > 0 else { continue }
            let screen = length * k
            // The band's share of the trail; its middle runs from the start to the end once a cycle and wraps.
            let share = min(1, max(rules.minimum, min(rules.maximum, rules.share * screen)) / screen)
            for (layer, step) in zip(band.steps, Self.bandSteps) {
                let half = step.reach * share
                // On the doubled curve the middle runs from 1/4 to 3/4 (the first copy's middle to the
                // second's), so the band never leaves it; the phase starts at the trail's start.
                func move(_ keyPath: String, _ offset: CGFloat) -> CABasicAnimation {
                    let animation = CABasicAnimation(keyPath: keyPath)
                    animation.fromValue = (0.5 + offset) / 2; animation.toValue = (1.5 + offset) / 2
                    animation.duration = rules.cycle
                    return animation
                }
                let cycle = CAAnimationGroup()
                cycle.animations = [move("strokeStart", -half), move("strokeEnd", half)]
                cycle.duration = rules.cycle
                cycle.repeatCount = .infinity
                cycle.timeOffset = rules.cycle / 2
                cycle.beginTime = layer.convertTime(bandEpochs[band.line], from: nil)
                layer.add(cycle, forKey: Self.bandKey)
            }
        }
    }

    /// Bands running (one per trail).
    var runningBands: Int { bands.filter { $0.steps.last?.animation(forKey: Self.bandKey) != nil }.count }

    /// Draw-in animations running (tests).
    var drawingInCount: Int { lines.filter { $0.line.animation(forKey: Self.drawInKey) != nil }.count }

    /// The line layers (tests, benchmarks): every line once, without casings or bands.
    var lineLayers: [CAShapeLayer] { lines.map(\.line) }
    var bubbleLayers: [CALayer] { bubbles }

    /// The page left: the lines show whole, the bands stop.
    func stopAnimations() {
        lines.forEach { pair in [pair.line, pair.casing].forEach { $0.removeAnimation(forKey: Self.drawInKey) } }
        setBands(running: false, scale: scale)
    }

    func remove() {
        HUDMotion.perform {
            group.sublayers?.forEach { $0.removeAllAnimations() }
            group.removeFromSuperlayer()
        }
    }
}
