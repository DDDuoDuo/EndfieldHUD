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

    /// The area the centre may stand in: the main floor's images (the pan
    /// limit), widened by `OEMRules.Camera.panMargin` at the scale `k`.
    static func panArea(_ region: OEMRegion, scale k: CGFloat) -> CGRect {
        let margin = OEMRules.Camera.panMargin / k
        return (region.coveredBounds(region.mainFloor) ?? region.bounds).insetBy(dx: -margin, dy: -margin)
    }

    /// The camera within the region's zoom range and pan area.
    static func constrained(_ camera: OEMCamera, region: OEMRegion) -> OEMCamera {
        let zoom = camera.zoom.isFinite ? min(region.maxZoom, max(region.minZoom, camera.zoom)) : region.minZoom
        let area = panArea(region, scale: scale(zoom, region: region))
        let x = camera.center.x.isFinite ? camera.center.x : area.midX, y = camera.center.y.isFinite ? camera.center.y : area.midY
        return OEMCamera(center: CGPoint(x: min(area.maxX, max(area.minX, x)), y: min(area.maxY, max(area.minY, y))), zoom: zoom)
    }

    /// OEM's first view of a region: its initial view, else the middle of its images at its lowest zoom.
    static func initial(_ region: OEMRegion) -> OEMCamera {
        guard let view = region.initialView, view.x.isFinite, view.z.isFinite, view.zoom.isFinite else {
            let area = region.coveredBounds(region.mainFloor) ?? region.bounds
            return constrained(OEMCamera(center: CGPoint(x: area.midX, y: area.midY), zoom: region.minZoom), region: region)
        }
        return constrained(OEMCamera(center: region.plane(pixelX: view.x, z: view.z), zoom: view.zoom), region: region)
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

/// The OEM map in the centre disc (PLAN.md section 2, D7, D17, D47): OEM's
/// map images, flat and top-down, the points picture, place names and the
/// player marker, dark in both themes.
///
/// Layers (surface px, the backdrop disc's square): the dark floor (the
/// layer's background), `world` (the base floor's tiles or the satellite
/// view, a dimming veil and another floor's tiles over it, then the points
/// picture), the header veil, then `overlay` (the place names, the hovered
/// and the selected marker, the player). `world` and `overlay` carry the camera's one
/// affine transform; names and markers keep their size through each mark's
/// counter-scale, set only when the zoom changes.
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

    /// What the filter panel and the Collected ticks show: the types drawn.
    struct Filter: Equatable {
        var types: Set<String> = []
        var collected: Set<String> = []
        var hidesCollected = false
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
    private(set) var contentsScale: CGFloat

    private let world = HUDLayer.plain("oem.world")
    private let baseTiles = HUDLayer.plain("oem.tiles.base")
    private let dim = HUDLayer.plain("oem.tiles.dim")
    private let floorTiles = HUDLayer.plain("oem.tiles.floor")
    private let scrim = HUDLayer.plain("oem.scrim")
    private let overlay = HUDLayer.plain("oem.overlay")
    private let picture = HUDLayer.plain("oem.points")
    private let labelLayer = HUDLayer.plain("oem.labels")
    private let hoverMark = Focus(name: "oem.hover")
    private let selectedMark = Focus(name: "oem.selected")
    private var player: CALayer?

    private(set) var region: OEMRegion?
    private(set) var camera = OEMCamera(center: .zero, zoom: 0)
    private(set) var floorID = OEMRules.Channel.mainFloor
    /// The satellite view is chosen; it shows on the main floor of a region that has it.
    private(set) var satellite = false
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
    /// The region's icon batch is out: the points picture waits for it, so
    /// markers never draw for a moment without their icons (a first open, a
    /// return to the module after its images were let go).
    private var awaitingIcons = false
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
    private var installQueue: [TileKey] = []
    private var installWork: DispatchWorkItem?
    private var tileRefresh: DispatchWorkItem?
    private var lastTileRefresh: CFTimeInterval = 0
    private(set) var heldTileBytes = 0

    // MARK: State: camera and names

    private var drag: (start: CGPoint, center: CGPoint, moved: Bool)?
    private var appliedScale: CGFloat = 0
    private var moveToken = 0
    private var moving = false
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
    private(set) var hovered: Int?
    private(set) var selected: Int?
    /// The open ring: it closes on a zoom, a region, floor or filter change, or `closeSpread`.
    private(set) var spread: Spread?
    /// An area's outline flashing after a jump (its fill and its glowing
    /// line in one layer), and the work that removes it.
    private var flash: (layer: CALayer, line: CAShapeLayer)?
    private var flashWork: DispatchWorkItem?
    private var playerPlane: CGPoint?

    init(env: HUDDesignEnvironment, loader: OEMLoader, ambient: @escaping () -> Bool = { HUDRuntimeAppearance.ambientEnabled }) {
        self.env = env; self.loader = loader; self.ambient = ambient
        contentsScale = env.renderScale
        let side = OEMProjection.side
        HUDMotion.perform {
            layer.name = "oem.surface"; layer.bounds = CGRect(x: 0, y: 0, width: side, height: side); layer.masksToBounds = true
            // The dark floor under the images, in both themes (D17); missing tiles stay transparent over it.
            layer.backgroundColor = WorldMapCanvas.well
            for item in [world, overlay] { item.anchorPoint = .zero; item.position = .zero; item.bounds = .zero }
            for item in [baseTiles, dim, floorTiles, labelLayer] { item.anchorPoint = .zero; item.bounds = .zero }
            dim.backgroundColor = HUDColor.black(1)
            dim.opacity = Float(1 - OEMRules.Marker.dimmedFloorBrightness)
            dim.isHidden = true
            picture.anchorPoint = .zero; picture.contentsGravity = .resize
            picture.minificationFilter = .linear; picture.magnificationFilter = .linear
            [baseTiles, dim, floorTiles, picture].forEach(world.addSublayer)
            scrim.contentsGravity = .resize; scrim.isHidden = true
            [labelLayer, hoverMark.mark, selectedMark.mark].forEach(overlay.addSublayer)
            // The veil darkens the images and the points under the header;
            // the names, the hovered and selected markers and the player stand over it (D47).
            [world, scrim, overlay].forEach(layer.addSublayer)
        }
        painter.hasData = { [unowned self] in region != nil && content != nil && !awaitingIcons }
        painter.needsPaint = { [unowned self] in pointsNeedPaint }
        painter.prepare = { [unowned self] job in preparePoints(job) }
        painter.install = { [unowned self] output, job in installPoints(output, job: job) }
    }

    deinit {
        painter.deactivate()
        installWork?.cancel(); tileRefresh?.cancel(); labelsWork?.cancel()
    }

    // MARK: Data

    /// Shows `region` at `camera` (its initial view when nil), on its main
    /// floor, with no points until `setContent`. Its tiles start loading.
    func show(region next: OEMRegion, types: OEMTypes, places: OEMPlaces?, camera start: OEMCamera? = nil) {
        moveToken += 1; moving = false; drag = nil
        localToken += 1; standInsAsked = []; iconMisses = []; awaitingIcons = false
        region = next; self.types = types; self.places = places
        floorID = next.mainFloor.id
        content = nil
        contentRevision += 1; filterRevision += 1; dataRevision += 1
        hovered = nil; selected = nil; shown = nil; spread = nil
        removeFlash()
        HUDMotion.perform {
            removeTiles()
            [world, overlay].forEach { HUDMotion.removeAnimations(in: $0) }
            picture.contents = nil
            hoverMark.hide(); selectedMark.hide()
            labels.forEach { $0.mark?.removeFromSuperlayer() }
            dim.frame = (next.coveredBounds(next.mainFloor) ?? next.bounds).union(next.bounds)
        }
        labels = []; shownLabels = []
        camera = OEMProjection.constrained(start ?? OEMProjection.initial(next), region: next)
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
        // The icon batch first: the picture waits for it.
        loadIcons()
        painter.invalidate()
    }

    /// The decoded size of an icon: the map's bare icon at the backing scale
    /// (the panel and the card draw the same copy smaller).
    private var iconPixels: Int { Int((OEMRules.Marker.bareSize.width * contentsScale).rounded(.up)) }

    /// Every icon and sub icon of the region's types in one batch, from
    /// memory, the built-in copy or the disk; it lands once, merged in one
    /// step with one paint (the points picture waits for it). What is found
    /// nowhere waits for the network (`pushWanted`), the shown types first.
    private func loadIcons() {
        guard isActive, !imagesReleased, let region, let content else { return }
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
        awaitingIcons = !requests.isEmpty
        guard !requests.isEmpty else { return }
        loader.loadLocal(requests) { [weak self] found, misses in
            guard let self, self.localToken == token, self.isActive, !self.imagesReleased, self.region?.id == regionID else { return }
            self.awaitingIcons = false
            for (key, image) in found { if let path = paths[key] { self.icons[path] = image } }
            self.iconMisses = misses.compactMap { request in paths[request.key].map { (request, $0, owners[request.key] ?? "") } }
            if !found.isEmpty { self.contentRevision += 1 }
            // The picture that waited for the batch is painted now, with its icons.
            self.painter.requestPaint()
            if !found.isEmpty { self.onIconsLanded?() }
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

    func setFilter(_ next: Filter) {
        guard next != filter else { return }
        let refilters = next.types != filter.types || next.hidesCollected != filter.hidesCollected
            || (next.hidesCollected && next.collected != filter.collected)
        let typesChanged = next.types != filter.types
        filter = next
        contentRevision += 1
        if refilters { filterRevision += 1; spread = nil }
        painter.invalidate()
        if typesChanged { pushWanted() }
    }

    /// Another floor: its images over the dimmed main floor, points on other floors grey.
    func setFloor(_ id: String) {
        guard let region, region.floor(id) != nil, id != floorID else { return }
        floorID = id
        spread = nil
        contentRevision += 1
        applyFloorLayers()
        painter.invalidate()
        refreshTiles()
    }

    func setSatellite(_ on: Bool) {
        guard on != satellite else { return }
        satellite = on
        refreshTiles()
    }

    /// The satellite view shows: chosen, on the main floor of a region that has it.
    var showsSatellite: Bool { satellite && region?.satellite != nil && floorID == region?.mainFloor.id }

    private func applyFloorLayers() {
        let other = floorID != region?.mainFloor.id
        HUDMotion.perform { dim.isHidden = !other; floorTiles.isHidden = !other }
    }

    /// The theme colour the hovered, selected, collected and count accents use (D6).
    private var accent = HUDColor.yellow

    /// A new theme colour paints the points picture again.
    func setAccent(_ value: CGColor) {
        guard value != accent else { return }
        accent = value
        contentRevision += 1
        painter.invalidate()
    }

    /// The header veil (`WorldMapSurface.headerScrim`) over the images and the points picture, under every name (D47).
    func setHeaderScrim(_ image: CGImage?, frame: CGRect) {
        HUDMotion.perform { scrim.frame = frame; scrim.contents = image; scrim.isHidden = image == nil }
    }

    // MARK: Lifecycle

    func activate() {
        guard !isActive else { return }
        isActive = true
        loader.onImage = { [weak self] request, result in self?.imageLanded(request, result) }
        if imagesReleased { restoreImages() }
        // The icons a module leave let go of (or that landed while inactive) come back in one batch.
        loadIcons()
        refreshTiles()
        painter.activate()
        settleLabels()
        updatePulse()
    }

    /// Stops painting, tile work and moves: nothing installs into the page
    /// while it leaves; an animated move lands where it was going.
    func deactivate() {
        isActive = false
        removeFlash()
        painter.deactivate()
        installWork?.cancel(); installWork = nil; installQueue = []
        tileRefresh?.cancel(); tileRefresh = nil
        drag = nil
        settleMove()
        hover(at: nil)
        updatePulse()
    }

    /// The page left: the points picture, the names' glyph buffers, the
    /// marker pictures and the icons are let go; a later `activate` builds
    /// them again. The tiles stay installed: their images are the ones the
    /// loader holds in memory until the HUD closes (no byte more is kept),
    /// so the map shows at once when the page enters again.
    func releaseImages() {
        guard !isActive, !imagesReleased else { return }
        imagesReleased = true
        removeFlash()
        localToken += 1; standInsAsked = []; awaitingIcons = false
        paintCache.release(on: Self.paintQueue)
        installQueue = []; installWork?.cancel(); installWork = nil
        HUDMotion.perform {
            picture.contents = nil
            labels.forEach { $0.mark?.sublayers?.forEach { $0.contents = nil } }
            hoverMark.hide(); selectedMark.hide()
        }
        icons = [:]; iconRequests = [:]; iconMisses = []
        shown = nil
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
        let constrained = OEMProjection.constrained(next, region: region)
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
    /// gesture's end when it lands.
    func setCamera(_ next: OEMCamera, animated: Bool, duration: TimeInterval = WorldMapLayerCoordinates.moveDuration) {
        guard let region else { return }
        let constrained = OEMProjection.constrained(next, region: region)
        settleMove()
        guard constrained != camera else { return }
        if constrained.zoom != camera.zoom { dropSpread() }
        camera = constrained
        let flies = animated && !env.reducesMotion && isActive
        painter.exactRequested = false
        painter.cameraAnimationEnds = flies ? CACurrentMediaTime() + duration : 0
        applyCamera(animated: flies, duration: duration)
        guard flies else { endGesture(); return }
        moving = true
        moveToken += 1
        let token = moveToken
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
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
            camera = OEMProjection.constrained(OEMCamera(center: center, zoom: OEMProjection.zoom(scale: k, region: region)), region: region)
        }
        applyCamera(animated: false)
        return true
    }

    /// One transaction: `world` and `overlay` take the camera's affine
    /// transform; a new zoom sets the shown marks' counter-scale.
    private func applyCamera(animated: Bool, duration: TimeInterval = WorldMapLayerCoordinates.moveDuration) {
        let k = scale
        let position = CGPoint(x: OEMProjection.centre.x - camera.center.x * k, y: OEMProjection.centre.y - camera.center.y * k)
        let transform = CGAffineTransform(scaleX: k, y: k)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for item in [world, overlay] {
            WorldMapLayerCoordinates.apply(item, position: position, transform: transform,
                                           from: animated ? WorldMapLayerCoordinates.capture(item) : nil, duration: duration)
        }
        if appliedScale != k {
            appliedScale = k
            // The flash's line and glow keep their screen size (it lies in plane units).
            applyFlashScale(k)
            let counter = Self.counterScale(k)
            for index in shownLabels { labels[index].mark?.transform = counter }
            [hoverMark.mark, selectedMark.mark].forEach { $0.transform = counter }
            player?.transform = counter
        }
        CATransaction.commit()
    }

    private static func counterScale(_ k: CGFloat) -> CATransform3D { CATransform3DMakeScale(1 / k, 1 / k, 1) }

    var isDragging: Bool { drag != nil }
    var isMoving: Bool { moving }

    /// A press on the map: an animated move lands where it is first.
    func beginDrag(at point: CGPoint) {
        settleMove()
        drag = (point, camera.center, false)
    }

    /// Pans once the press moved past `WorldMapSurface.dragThreshold`; returns
    /// whether the press is a pan.
    @discardableResult func drag(to point: CGPoint) -> Bool {
        guard var current = drag, point.x.isFinite, point.y.isFinite else { return false }
        if !current.moved {
            guard abs(point.x - current.start.x) + abs(point.y - current.start.y) > WorldMapSurface.dragThreshold else { return false }
            current.moved = true; drag = current
            hover(at: nil)
        }
        let k = scale
        move(to: OEMCamera(center: CGPoint(x: current.center.x - (point.x - current.start.x) / k,
                                           y: current.center.y - (point.y - current.start.y) / k), zoom: camera.zoom))
        return true
    }

    /// Ends a press: its start point for a click, nil for a pan (the camera settles).
    @discardableResult func endDrag() -> CGPoint? {
        guard let current = drag else { return nil }
        drag = nil
        if current.moved { endGesture(); return nil }
        return current.start
    }

    /// Drops a press without settling (input suspended). Returns whether the camera moved.
    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        return current.moved
    }

    /// Zooms by `factor` keeping the plane point under `point` in place.
    func zoom(at point: CGPoint, factor: Double) {
        guard let region, factor.isFinite, factor > 0 else { return }
        settleMove()
        let k = scale, anchor = OEMProjection.plane(point, camera: camera, scale: k)
        let zoom = min(region.maxZoom, max(region.minZoom, camera.zoom + log2(factor)))
        let next = OEMProjection.scale(zoom, region: region)
        move(to: OEMCamera(center: CGPoint(x: anchor.x - (point.x - OEMProjection.centre.x) / next,
                                           y: anchor.y - (point.y - OEMProjection.centre.y) / next), zoom: zoom))
    }

    /// Arrow keys: the map moves by `delta` surface px.
    func pan(by delta: CGPoint) {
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
        onCameraSettled?()
    }

    // MARK: Area outline

    /// An area's outline flashes in the theme's yellow after a jump (OEM's
    /// fade in, hold and fade out); under Reduce Motion it shows for the hold
    /// with no fades. It lies on the map under the points; a region change
    /// or the page's leave removes it at once.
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
            world.insertSublayer(group, below: picture)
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

    // MARK: Player

    /// The player marker at a plane point (nil hides it), dimmed while offline
    /// in game; it glides over `duration` at the camera move's pace, so a
    /// camera move of the same length keeps it where it is on screen (jumps
    /// under Reduce Motion).
    func setPlayer(_ plane: CGPoint?, online: Bool, animated: Bool, duration: TimeInterval = OEMRules.Follow.glide) {
        guard let plane, plane.x.isFinite, plane.y.isFinite else {
            playerPlane = nil
            if let player { HUDMotion.perform { player.removeAllAnimations(); player.isHidden = true } }
            updatePulse()
            return
        }
        let marker = player ?? makePlayer()
        let from = (marker.presentation() ?? marker).position, wasShown = !marker.isHidden && playerPlane != nil
        playerPlane = plane
        HUDMotion.perform {
            marker.isHidden = false
            marker.opacity = online ? 1 : OEMRules.Position.offlineOpacity
            marker.position = plane
            marker.transform = Self.counterScale(scale)
            marker.removeAnimation(forKey: "oem.player.glide")
        }
        if animated, wasShown, !env.reducesMotion, from != plane {
            let glide = CABasicAnimation(keyPath: "position")
            glide.fromValue = NSValue(point: from); glide.toValue = NSValue(point: plane)
            glide.duration = duration; glide.timingFunction = CAMediaTimingFunction(name: WorldMapLayerCoordinates.moveTiming)
            marker.add(glide, forKey: "oem.player.glide")
        }
        updatePulse()
    }

    var playerPoint: CGPoint? { playerPlane }

    /// Makes the (hidden) player marker ahead of the first reading, so a
    /// position update never builds it (sharing on, or OEM opened while sharing).
    func preparePlayer() {
        if player == nil { _ = makePlayer() }
    }

    /// An icon in memory (the point card shows it).
    func icon(_ path: String) -> CGImage? { icons[path] }
    var playerLayer: CALayer? { player }

    private func makePlayer() -> CALayer {
        let marker = WorldMapPinMarker.make(name: "oem.player", scale: OEMRules.Position.markerScale, contentsScale: contentsScale)
        WorldMapPinMarker.style(marker, as: .player, scale: OEMRules.Position.markerScale, contentsScale: contentsScale)
        HUDMotion.perform { marker.isHidden = true; overlay.addSublayer(marker) }
        env.applyScale(to: marker)
        player = marker
        return marker
    }

    /// The player's pulse ring under Map's gate: active, no Reduce Motion, ambient motion on.
    private func updatePulse() {
        guard let player else { return }
        let pulsing = isActive && playerPlane != nil && !player.isHidden && !env.reducesMotion && ambient()
        HUDMotion.perform { WorldMapPinMarker.setPulse(player, pulsing: pulsing, selected: false) }
    }

    func refreshMotionPreference() { updatePulse() }

    /// Idle loops running (the player's pulse).
    var pulseAnimationCount: Int { WorldMapPinMarker.pulseCount(in: layer) }

    // MARK: Points

    private var pointsNeedPaint: Bool {
        guard region != nil, content != nil else { return false }
        guard let shown, shown.revision == contentRevision, shown.level == OEMGrouping.level(zoom: camera.zoom) else { return true }
        let k = scale, ratio = k / shown.scale
        let origin = OEMProjection.surface(shown.rect.origin, camera: camera, scale: k)
        let covered = CGRect(origin: origin, size: CGSize(width: shown.rect.width * k, height: shown.rect.height * k))
        return painter.needsPaint(painted: (shown.pixelsPerPoint, abs(ratio - 1) < 0.001, ratio, covered), contentsScale: contentsScale) {
            // A hair inside the disc: a picture of exactly the disc covers it through the plane round trip.
            let tolerance = OEMRules.Points.coverageTolerance
            return Self.pictureRect(pixels: self.contentsScale, padded: false).insetBy(dx: tolerance, dy: tolerance)
        }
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
        if let selected, let marker = marker(matching: selected) { showFocus(selectedMark, marker) } else { HUDMotion.perform { selectedMark.hide() } }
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
    /// a framed neighbour's frame); at equal distances, the one drawn on top.
    func markerIndex(at point: CGPoint) -> Int? {
        guard let shown, point.x.isFinite, point.y.isFinite else { return nil }
        let k = scale, plane = OEMProjection.plane(point, camera: camera, scale: k)
        let reach = max(OEMRules.Marker.framedHitSize, OEMRules.Marker.bareHitSize) / k
        let low = OEMPointsPicture.Cell(plane: CGPoint(x: plane.x - reach, y: plane.y - reach), size: shown.cell)
        let high = OEMPointsPicture.Cell(plane: CGPoint(x: plane.x + reach, y: plane.y + reach), size: shown.cell)
        var best: (index: Int, distance: CGFloat)?
        for x in low.x...high.x {
            for y in low.y...high.y {
                for index in shown.grid[OEMPointsPicture.Cell(x: x, y: y)] ?? [] {
                    let marker = shown.markers[index], box = OEMPointsPainter.hitBox(framed: marker.framed)
                    let offset = CGPoint(x: (plane.x - marker.plane.x) * k, y: (plane.y - marker.plane.y) * k)
                    guard box.contains(offset) else { continue }
                    let distance = hypot(offset.x - box.midX, offset.y - box.midY)
                    if let current = best, distance > current.distance || (distance == current.distance && index < current.index) { continue }
                    best = (index, distance)
                }
            }
        }
        return best?.index
    }

    /// Hover shows the marker under the pointer as a separate small layer
    /// (lifted, in the theme's yellow, D6); nothing while a press or a move runs.
    func hover(at point: CGPoint?) {
        let index = point.flatMap { drag == nil && !moving ? markerIndex(at: $0) : nil }
        guard index != hovered else { return }
        hovered = index
        guard let index, let marker = shown?.markers[index], marker.members != selected.map({ [$0] }) else {
            HUDMotion.perform { hoverMark.hide() }
            return
        }
        showFocus(hoverMark, marker, lift: true)
    }

    /// The selected point (its card is open), shown as the selected marker;
    /// nil clears it. A point inside a group stands on its own (its group
    /// keeps its spot, one fewer), so the picture is painted again when the
    /// point is no single marker yet, or when the last one had been taken out.
    func select(_ point: Int?) {
        guard point != selected else { return }
        let regroups = shown?.pulled != nil || point.map { marker(matching: $0) == nil } == true
        selected = point
        if regroups, content != nil {
            contentRevision += 1
            painter.invalidate()
        }
        guard let point, let marker = marker(matching: point) else { HUDMotion.perform { selectedMark.hide() }; return }
        showFocus(selectedMark, marker)
        // The selected look replaces the hover's over the same point.
        if let hovered, shown?.markers[hovered].members == [point] { HUDMotion.perform { hoverMark.hide() } }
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

    private func showFocus(_ focus: Focus, _ marker: OEMPointsPicture.Marker, lift: Bool = false) {
        guard let shown, let sprite = shown.highlights[marker.type] else { HUDMotion.perform { focus.hide() }; return }
        let cluster = marker.members.count > 1
        let raise = lift ? (cluster ? OEMRules.Marker.clusterHoverLift : OEMRules.Marker.hoverLift) : 0
        let badge = marker.badge.flatMap { shown.badges[$0] }
        HUDMotion.perform {
            focus.show(at: marker.plane, sprite: sprite, badge: badge.map { ($0, OEMPointsPainter.badgeRect($0.rect.size, framed: marker.framed, cluster: cluster)) },
                       lift: raise, counter: Self.counterScale(scale))
        }
    }

    // MARK: Tiles

    /// The tile sets the view shows: the base (the satellite view or the main
    /// floor) and another floor's over it.
    private var tileSets: [(layer: OEMTileLayer, base: Bool)] {
        guard let region else { return [] }
        if floorID != region.mainFloor.id, let floor = region.floor(floorID) { return [(floor, false), (region.mainFloor, true)] }
        if satellite, let view = region.satellite { return [(view, true)] }
        return [(region.mainFloor, true)]
    }

    private static func key(_ tile: OEMTile, of layer: OEMTileLayer) -> TileKey {
        TileKey(layer: (layer.isSatellite ? "satellite/" : "") + layer.id, tile: tile, satellite: layer.isSatellite)
    }

    private func scheduleTileRefresh() {
        guard isActive, tileRefresh == nil else { return }
        let wait = max(0, lastTileRefresh + OEMRules.Tile.gestureRefresh - CACurrentMediaTime())
        let work = DispatchWorkItem { [weak self] in self?.tileRefresh = nil; self?.refreshTiles() }
        tileRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// The view's tiles: the loader is asked for them (with the icons), the
    /// ones in memory are installed (a few per frame), a coarser tile held in
    /// memory stands under each missing one (else the built-in coarser one,
    /// read in one batch; under a satellite image, the main floor's built-in
    /// one), and every other tile is let go.
    func refreshTiles() {
        tileRefresh?.cancel(); tileRefresh = nil
        guard isActive, !imagesReleased, let region else { return }
        lastTileRefresh = CACurrentMediaTime()
        var next: [TileKey: Wanted] = [:], order: [TileKey] = [], requests: [String: (key: TileKey, wanted: Wanted)] = [:]
        var standIns: [StandIn] = []
        for set in tileSets {
            for tile in OEMProjection.tiles(region, layer: set.layer, camera: camera) {
                let pixels = OEMProjection.tilePixels(region, layer: set.layer, z: tile.z, contentsScale: contentsScale)
                guard let request = OEMImageRequest.tile(tile, of: set.layer, maximumPixelSize: pixels) else { continue }
                let key = Self.key(tile, of: set.layer), item = Wanted(request: request, base: set.base, rect: region.tileRect(tile))
                next[key] = item; order.append(key); requests[request.key] = (key, item)
                if tiles[key]?.loaded != true, loader.image(for: request) == nil {
                    // A coarser tile in memory stands under the missing one.
                    var covered = false
                    for levels in 1...OEMRules.Tile.fallbackLevels where tile.z - levels >= 0 {
                        let parent = OEMTile(z: tile.z - levels, x: tile.x >> levels, y: tile.y >> levels)
                        let parentKey = Self.key(parent, of: set.layer)
                        if tiles[parentKey]?.loaded == true { covered = true; break }
                        let parentPixels = OEMProjection.tilePixels(region, layer: set.layer, z: parent.z, contentsScale: contentsScale)
                        guard let held = OEMImageRequest.tile(parent, of: set.layer, maximumPixelSize: parentPixels),
                              loader.image(for: held) != nil else { continue }
                        requests[held.key] = (parentKey, Wanted(request: held, base: set.base, rect: region.tileRect(parent)))
                        if !installQueue.contains(parentKey) { installQueue.append(parentKey) }
                        covered = true
                        break
                    }
                    // Else the built-in coarser one, read from disk.
                    if !covered, let standIn = builtInStandIn(for: tile, of: set, region: region, coarsest: false),
                       requests[standIn.request.key] == nil {
                        requests[standIn.request.key] = (standIn.key, standIn.wanted)
                        standIns.append(standIn)
                    }
                }
            }
        }
        wanted = next; wantedOrder = order; requestTiles = requests
        loadStandIns(standIns)
        for key in order where tiles[key]?.loaded != true && !installQueue.contains(key) {
            if let item = next[key], loader.image(for: item.request) != nil { installQueue.append(key) }
        }
        pruneTiles()
        pushWanted()
        // Images in memory install from the next frame on, never inside the event that asked for them.
        scheduleInstalls()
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
            for item in batch where found[item.request.key] != nil {
                guard let entry = self.requestTiles[item.request.key], !self.installQueue.contains(entry.key) else { continue }
                self.installQueue.append(entry.key)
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
        }
    }

    private func scheduleInstalls() {
        guard installWork == nil, !installQueue.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.installWork = nil; self?.drainInstalls() }
        installWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + OEMRules.Budget.installFrame, execute: work)
    }

    /// The loader's wanted list: the other floor's tiles, the missing icons
    /// of the types in view, the base tiles, then the missing icons of the
    /// other shown types and of the rest (for the panel). Built-in and kept
    /// icons never enter it (`loadIcons` found them).
    private func pushWanted() {
        guard isActive, !imagesReleased else { return }
        let floor = wantedOrder.compactMap { key in wanted[key].flatMap { $0.base ? nil : $0.request } }
        let base = wantedOrder.compactMap { key in wanted[key].flatMap { $0.base ? $0.request : nil } }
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
        guard isActive, !imagesReleased else { return }
        if let path = iconRequests[request.key] {
            guard case .success(let image) = result, region != nil else { return }
            icons[path] = image
            // The picture is painted again with it once the current paint lands (never cancelled).
            contentRevision += 1
            painter.requestPaint()
            onIconsLanded?()
            return
        }
        guard let found = requestTiles[request.key], case .success = result else { return }
        if !installQueue.contains(found.key) { installQueue.append(found.key) }
        if installWork == nil { drainInstalls() }
    }

    /// Installs at most `OEMRules.Budget.imageInstallsPerFrame` tiles now and
    /// the rest in later frames; coarser tiles go once their area is covered.
    private func drainInstalls() {
        installWork?.cancel(); installWork = nil
        guard isActive, !imagesReleased else { return }
        var installed = 0, evicted = false
        HUDMotion.perform {
            while installed < OEMRules.Budget.imageInstallsPerFrame, !installQueue.isEmpty {
                let key = installQueue.removeFirst()
                if install(key) { installed += 1 }
                else if let item = wanted[key], tiles[key]?.loaded != true, loader.image(for: item.request) == nil { evicted = true }
            }
        }
        if installed > 0 { HUDMotion.perform { pruneTiles() } }
        // A wanted image the loader's memory let go of before it was installed is asked for again.
        if evicted { pushWanted() }
        scheduleInstalls()
    }

    /// One tile's image into its layer (made on first use); false when it is
    /// no longer wanted, not in memory, or over the held-bytes budget.
    private func install(_ key: TileKey) -> Bool {
        guard let item = wanted[key] ?? requestTiles.values.first(where: { $0.key == key })?.wanted,
              let image = loader.image(for: item.request) else { return false }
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
                ($0.key.layer == key.layer || $0.key.satellite && key.layer == main) && $0.value.rect.intersects(entry.rect)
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

    // MARK: Names

    private func buildLabels(_ source: [OEMLabel], region: OEMRegion) {
        HUDMotion.perform { labels.forEach { $0.mark?.removeFromSuperlayer() } }
        labels = source.map { label in
            Label(source: label, text: label.text(places), plane: region.plane(pixelX: label.x, z: label.z))
        }
        shownLabels = []
    }

    private static func labelStyle(_ kind: OEMLabel.Kind) -> HUDTextStyle {
        let rules = OEMRules.Labels.self
        return kind == .site
            ? HUDTextStyle(size: rules.siteFontSize, weight: rules.siteWeight, color: HUDColor.rgb(rules.ink), lineHeight: rules.lineHeight,
                           tracking: rules.siteTracking, uppercase: true)
            : HUDTextStyle(size: rules.subFontSize, weight: rules.subWeight, color: HUDColor.rgb(rules.ink), lineHeight: rules.lineHeight)
    }

    /// A name's line box (box px): one line, or wrapped at OEM's width.
    private func labelSize(_ index: Int) -> CGSize {
        if let size = labels[index].size { return size }
        let label = labels[index], style = Self.labelStyle(label.source.kind)
        let wrap = label.source.kind == .site ? OEMRules.Labels.siteWrapWidth : OEMRules.Labels.subWrapWidth
        let width = HUDText.width(label.text, style), line = style.size * style.lineHeight
        let size: CGSize
        if width <= wrap {
            size = CGSize(width: ceil(width) + 1, height: line)
        } else {
            let string = HUDText.attributed([HUDText.Run(label.text, style)], language: HUDTextLanguage.tag())
            let count = HUDText.lines(string, width: wrap, maximumLines: OEMRules.Labels.maximumLines, truncate: true).count
            size = CGSize(width: wrap, height: line * CGFloat(max(1, count)))
        }
        labels[index].size = size
        return size
    }

    /// The names of the settled view: OEM's zoom rule picks sub-area or site
    /// names, and every one on the disc shows. A name never hides because it
    /// overlaps another (D47, OEM's website): overlapping names read through
    /// each other, and the disc's rim fade is the only fade.
    func settleLabels() {
        guard isActive, !imagesReleased else { return }
        let kind: OEMLabel.Kind = camera.zoom <= OEMRules.Labels.subZoom && labels.contains { $0.source.kind == .sub } ? .sub : .site
        let k = scale, radius = OEMProjection.side / 2
        let next = labels.indices.filter { index in
            guard labels[index].source.kind == kind else { return false }
            let point = OEMProjection.surface(labels[index].plane, camera: camera, scale: k)
            return hypot(point.x - OEMProjection.centre.x, point.y - OEMProjection.centre.y) <= radius
        }
        let showing = Set(next), counter = Self.counterScale(k)
        HUDMotion.perform {
            for index in shownLabels where !showing.contains(index) { labels[index].mark?.isHidden = true }
            for index in next {
                let mark = labels[index].mark ?? makeLabel(index)
                mark.isHidden = false
                mark.transform = counter
            }
        }
        shownLabels = next
    }

    private func makeLabel(_ index: Int) -> CALayer {
        let label = labels[index], size = labelSize(index), style = Self.labelStyle(label.source.kind)
        let mark = HUDLayer.plain("oem.label")
        mark.bounds = .zero
        mark.position = label.plane
        let text = HUDTextLayer(label.text, style: style, alignment: .center)
        text.maximumLines = OEMRules.Labels.maximumLines
        text.hardShadow = HUDTextLayer.HardShadow(offset: OEMRules.Labels.shadowOffset, color: HUDColor.black(OEMRules.Labels.shadowAlpha))
        text.lineFrame = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
        mark.addSublayer(text)
        labelLayer.addSublayer(mark)
        env.applyScale(to: mark)
        labels[index].mark = mark
        return mark
    }

    var shownLabelTexts: [String] { shownLabels.map { labels[$0].text } }

    // MARK: Verification

    /// The picture, the tiles and the names are settled for the camera (tests, previews, benchmarks).
    var isSettled: Bool {
        !painter.isPainting && !painter.isScheduled && !pointsNeedPaint && installQueue.isEmpty && tileRefresh == nil && !moving
            && labelsWork == nil
    }

    /// What keeps the surface from settling (diagnostics of tests and benchmarks).
    var settleStateForVerification: String {
        "painting \(painter.isPainting), scheduled \(painter.isScheduled), needs \(pointsNeedPaint), installs \(installQueue.count), "
            + "refresh \(tileRefresh != nil), moving \(moving), names \(labelsWork != nil), active \(isActive)"
    }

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

    /// Bytes of the images the map holds on the main thread: tiles, the
    /// points picture, the marks' pictures and the icons (the paint queue's
    /// marker pictures are not counted).
    var retainedImageBytes: Int {
        heldTileBytes + TerraWorldImage.bytes(of: picture.contents) + hoverMark.bytes + selectedMark.bytes
            + icons.values.reduce(0) { $0 + $1.bytesPerRow * $1.height }
    }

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

/// The hovered or the selected marker: its highlighted picture and its
/// badge, in a counter-scaled mark at its point.
private final class Focus {
    let mark: CALayer
    private let sprite = HUDLayer.plain("oem.focus.sprite")
    private let badge = HUDLayer.plain("oem.focus.badge")

    init(name: String) {
        mark = HUDLayer.plain(name)
        mark.bounds = .zero
        mark.isHidden = true
        for item in [sprite, badge] { item.contentsGravity = .resize; mark.addSublayer(item) }
    }

    /// Inside a `HUDMotion.perform`.
    func show(at plane: CGPoint, sprite picture: TerraMarkPicture, badge: (TerraMarkPicture, CGRect)?, lift: CGFloat, counter: CATransform3D) {
        mark.position = plane
        mark.transform = counter
        mark.isHidden = false
        sprite.frame = picture.rect.offsetBy(dx: 0, dy: -lift)
        sprite.contents = picture.image
        badge.map { self.badge.frame = $0.1.offsetBy(dx: 0, dy: -lift) }
        self.badge.contents = badge?.0.image
        self.badge.isHidden = badge == nil
    }

    func hide() {
        mark.isHidden = true
        sprite.contents = nil; badge.contents = nil
    }

    var bytes: Int { TerraWorldImage.bytes(of: sprite.contents) + TerraWorldImage.bytes(of: badge.contents) }
}

// MARK: - The points picture

/// One painted points picture: the image over its plane rectangle, the
/// markers it drew (in draw order, for hit tests), and the highlighted
/// pictures and badges the hovered and selected marks reuse.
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
        /// Drawn faded: every member is collected.
        let collected: Bool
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
    /// plane unit) and its pixels per surface px.
    let rect: CGRect
    let scale: CGFloat
    let pixelsPerPoint: CGFloat
    /// The grouping level it was painted at (`OEMGrouping.level`).
    let level: Int
    let markers: [Marker]
    let grid: [Cell: [Int]]
    let cell: CGFloat
    /// Highlighted pictures by type, badge pictures by key (box px, relative to the anchor).
    let highlights: [String: TerraMarkPicture]
    let badges: [String: TerraMarkPicture]
    let typesInView: Set<String>
    /// Points after the filters (before the view's cull).
    let filteredCount: Int
    /// The selected point when it was taken out of a group to stand on its
    /// own, and that group's members with it (a ring's members left out).
    let pulled: Int?
    let pulledGroup: [Int]
    /// The spread ring's markers (the last ones drawn).
    let ringCount: Int
}

/// Paints the points picture on the OEM map's paint queue: the filters, one
/// marker per type per spot (`OEMGrouping`, cached per level and type), the markers
/// in view in OEM's look (`OEMRules.Marker`, the theme's yellow for
/// collected, selected and count accents, D6), floor and count badges, and a
/// spread ring. Markers come from cached pictures per type and look;
/// collected points draw beneath, groups on top, a ring over everything.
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
        /// The point whose card is open: it stands on its own, its group shows one fewer.
        let selected: Int?
        /// A group spread in a ring (at the top zoom, or points on one spot).
        let spread: OEMSurface.Spread?
        /// Surface px per plane unit.
        let scale: CGFloat
        let rect: CGRect
        /// Pixels per surface px the picture is asked for (the hovered and
        /// selected marks' pictures are drawn at it), and the picture's own
        /// (`OEMSurface.pictureDensity`, within the pixel cap; its markers are drawn at it).
        let pixels: CGFloat
        let density: CGFloat
        let icons: [String: CGImage]
        let accent: CGColor
        let language: String
    }

    /// What one marker looks like.
    struct Look: Hashable {
        var collected = false
        var offFloor = false
        var highlighted = false
    }

    /// Worker-confined caches: the filtered points by type, the groups per
    /// level and type (a filter change regroups only the types whose points
    /// it changed: a type shown or hidden, or a type's collected points
    /// hidden), and the marker and badge pictures for the current accent,
    /// at each scale they were drawn at (a gesture's lower scale and the
    /// settled one keep theirs, so neither is drawn again on every gesture).
    final class Cache {
        fileprivate var dataRevision = -1, filterRevision = -1
        fileprivate var filtered: [Int] = []
        /// The filtered points of each type (data order), the types in order of first appearance.
        fileprivate var byType: [String: [Int]] = [:]
        fileprivate var typeOrder: [String] = []
        fileprivate var groups: [Int: [String: [OEMCluster]]] = [:]
        fileprivate struct SpriteKey: Hashable { let type: String; let look: Look; let icon: Bool; let subIcon: Bool; let pixels: CGFloat }
        fileprivate struct BadgeKey: Hashable { let key: String; let pixels: CGFloat }
        fileprivate var sprites: [SpriteKey: TerraMarkPicture] = [:]
        fileprivate var badges: [BadgeKey: TerraMarkPicture] = [:]
        fileprivate var accent: CGColor?

        /// Drops everything on `queue` (the page let go of its images).
        func release(on queue: DispatchQueue) {
            queue.async { [self] in
                dataRevision = -1; filterRevision = -1; filtered = []; byType = [:]; typeOrder = []; groups = [:]
                sprites = [:]; badges = [:]; accent = nil
            }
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

    static func paint(_ r: Request, cache: Cache, isCancelled: () -> Bool) -> OEMPointsPicture? {
        if cache.accent != r.accent {
            cache.sprites = [:]; cache.badges = [:]; cache.accent = r.accent
        }
        if cache.dataRevision != r.dataRevision {
            cache.byType = [:]; cache.typeOrder = []; cache.groups = [:]
            cache.dataRevision = r.dataRevision; cache.filterRevision = -1
        }
        if cache.filterRevision != r.filterRevision {
            let shown = r.filter.types, hides = r.filter.hidesCollected
            cache.filtered = r.points.indices.filter { index in
                let point = r.points[index]
                // A type missing from `type.json` has no icon and is never drawn.
                guard shown.contains(point.type), r.types[point.type] != nil else { return false }
                return !(hides && r.filter.collected.contains(point.id))
            }
            var byType: [String: [Int]] = [:], order: [String] = []
            for index in cache.filtered {
                let type = r.points[index].type
                if byType[type] == nil { order.append(type) }
                byType[type, default: []].append(index)
            }
            // Only the types whose points changed are grouped again.
            let changed = Set(byType.keys).union(cache.byType.keys).filter { byType[$0] != cache.byType[$0] }
            if !changed.isEmpty { for level in Array(cache.groups.keys) { changed.forEach { cache.groups[level]?[$0] = nil } } }
            cache.byType = byType; cache.typeOrder = order
            cache.filterRevision = r.filterRevision
        }
        guard !isCancelled() else { return nil }
        let level = OEMGrouping.level(zoom: r.zoom), scale = OEMGrouping.scale(level: level, minimumZoom: r.minimumZoom)
        var byLevel = cache.groups[level] ?? [:], groups: [OEMCluster] = []
        for type in cache.typeOrder {
            let typeGroups = byLevel[type] ?? OEMGrouping.groups(cache.byType[type] ?? [], of: r.points, width: { OEMGrouping.width(r.types[$0]) }, scale: scale)
            byLevel[type] = typeGroups
            groups += typeGroups
        }
        cache.groups[level] = byLevel
        guard !isCancelled() else { return nil }
        // The markers in view, in OEM's order: collected beneath, the rest,
        // groups on top, then a spread ring. The selected point and a ring's
        // members leave their group, which keeps its spot with fewer members.
        let reach = OEMRules.Points.reach / r.scale
        let area = r.rect.insetBy(dx: -reach, dy: -reach)
        let apart = Set((r.spread?.members ?? []) + (r.selected.map { [$0] } ?? []))
        var beneath: [(OEMPointsPicture.Marker, Look)] = [], middle = beneath, top = beneath
        var pulled: Int?, pulledGroup: [Int] = [], selectedShown = false, ringed: [Int] = []
        func plane(_ position: OEMMapPoint) -> CGPoint { CGPoint(x: position.x * r.pixelScale, y: -position.z * r.pixelScale) }
        func look(_ members: [Int]) -> Look {
            Look(collected: members.allSatisfy { r.filter.collected.contains(r.points[$0].id) },
                 offFloor: members.allSatisfy { r.points[$0].floorID != r.floorID })
        }
        func single(_ index: Int, at spot: CGPoint) -> (OEMPointsPicture.Marker, Look)? {
            guard let type = r.types[r.points[index].type] else { return nil }
            let point = r.points[index]
            let shown = look([index])
            return (OEMPointsPicture.Marker(plane: spot, type: type.key, framed: !type.noFrame, members: [index],
                                            badge: point.tier != 0 ? "floor:" + point.floorID : nil, collected: shown.collected), shown)
        }
        func place(_ entry: (OEMPointsPicture.Marker, Look)) {
            if entry.0.members.count > 1 { top.append(entry) } else if entry.1.collected { beneath.append(entry) } else { middle.append(entry) }
        }
        for group in groups {
            var kept = group.members
            if !apart.isEmpty, group.members.contains(where: apart.contains) {
                kept = group.members.filter { !apart.contains($0) }
                if let selected = r.selected, group.members.contains(selected) {
                    selectedShown = r.spread?.members.contains(selected) != true
                    if group.members.count > 1, selectedShown {
                        pulled = selected
                        pulledGroup = group.members.filter { r.spread?.members.contains($0) != true }
                    }
                }
                ringed += group.members.filter { r.spread?.members.contains($0) == true }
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
                                           badge: "count:\(kept.count):\(type.noFrame)", collected: shown.collected), shown))
        }
        if let selected = r.selected, selectedShown, let entry = single(selected, at: plane(r.points[selected].position)) { place(entry) }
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
        let ordered = [beneath, middle, top].flatMap { $0.sorted { $0.0.plane.y < $1.0.plane.y } } + ring
        guard !isCancelled() else { return nil }
        let density = r.scale * r.density
        var image: CGImage?
        var typesInView = Set<String>()
        if !ordered.isEmpty {
            guard let ctx = TerraOutlinePainter.context(for: r.rect, density: density) else { return nil }
            ctx.interpolationQuality = .medium
            for (index, entry) in ordered.enumerated() {
                if index % 64 == 0, isCancelled() { return nil }
                if index == ordered.count - ring.count, !lines.isEmpty {
                    ctx.saveGState()
                    ctx.setStrokeColor(r.accent.copy(alpha: OEMRules.Cluster.ringLineAlpha) ?? r.accent)
                    ctx.setLineWidth(OEMRules.Cluster.ringLineWidth / r.scale)
                    for (from, to) in lines { ctx.move(to: from); ctx.addLine(to: to) }
                    ctx.strokePath()
                    ctx.restoreGState()
                }
                let (marker, look) = entry
                guard let type = r.types[marker.type], let sprite = self.sprite(type, look: look, r: r, cache: cache, pixels: r.density) else { continue }
                typesInView.insert(type.key)
                ctx.saveGState()
                ctx.translateBy(x: marker.plane.x, y: marker.plane.y)
                ctx.scaleBy(x: 1 / r.scale, y: 1 / r.scale)
                if look.collected {
                    ctx.setAlpha(type.noFrame ? OEMRules.Marker.collectedIconAlpha : OEMRules.Marker.collectedAlpha)
                }
                drawUpright(sprite.image, in: sprite.rect, ctx: ctx)
                if let key = marker.badge, let badge = self.badge(key, r: r, cache: cache, pixels: r.density) {
                    drawUpright(badge.image, in: badgeRect(badge.rect.size, framed: marker.framed, cluster: marker.members.count > 1), ctx: ctx)
                }
                ctx.restoreGState()
            }
            guard !isCancelled() else { return nil }
            image = ctx.makeImage()
        }
        var highlights: [String: TerraMarkPicture] = [:], badges: [String: TerraMarkPicture] = [:]
        for key in typesInView {
            if let type = r.types[key], let sprite = self.sprite(type, look: Look(highlighted: true), r: r, cache: cache, pixels: r.pixels) {
                highlights[key] = sprite
            }
        }
        for (marker, _) in ordered {
            // The marks reuse the picture's badges (a count's text is costly to draw twice per paint).
            if let key = marker.badge, badges[key] == nil { badges[key] = cache.badges[Cache.BadgeKey(key: key, pixels: r.density)] }
        }
        // The hit grid, in cells of `OEMRules.Points.hitCell` box px at this scale.
        let cell = OEMRules.Points.hitCell / r.scale
        var grid: [OEMPointsPicture.Cell: [Int]] = [:]
        for (index, entry) in ordered.enumerated() { grid[OEMPointsPicture.Cell(plane: entry.0.plane, size: cell), default: []].append(index) }
        return OEMPointsPicture(revision: r.revision, image: image, rect: r.rect, scale: r.scale, pixelsPerPoint: r.pixels, level: level,
                                markers: ordered.map(\.0), grid: grid, cell: cell, highlights: highlights, badges: badges,
                                typesInView: typesInView, filteredCount: cache.filtered.count, pulled: pulled, pulledGroup: pulledGroup,
                                ringCount: ring.count)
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

    /// A marker's picture at `pixels` per box px: the picture's own density
    /// for the markers it draws (one pixel per pixel, no resampling), the
    /// requested one for the hovered and selected marks' layers.
    private static func sprite(_ type: OEMType, look: Look, r: Request, cache: Cache, pixels: CGFloat) -> TerraMarkPicture? {
        let icon = r.icons[type.icon], sub = type.subIcon.flatMap { r.icons[$0] }
        let key = Cache.SpriteKey(type: type.key, look: look, icon: icon != nil, subIcon: sub != nil, pixels: pixels)
        if let cached = cache.sprites[key] { return cached }
        var colour = look; colour.offFloor = false
        let made: TerraMarkPicture?
        if look.offFloor {
            let base = sprite(type, look: colour, r: r, cache: cache, pixels: pixels)
            made = base.flatMap { picture in grey(picture.image).map { TerraMarkPicture(image: $0, rect: picture.rect) } }
        } else {
            made = draw(type, icon: icon, subIcon: sub, look: look, accent: r.accent, pixels: pixels)
        }
        cache.sprites[key] = made
        return made
    }

    /// OEM's framed marker (shadowed disc, ring, cover-fit icon, arrow, sub
    /// icon) or its bare icon, box px with the anchor at the origin.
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
            if let icon { drawUpright(icon, in: fit(icon, in: CGRect(x: -m.bareSize.width / 2, y: -m.bareSize.height / 2,
                                                                         width: m.bareSize.width, height: m.bareSize.height), cover: false), ctx: ctx) }
            if look.highlighted {
                let radius = m.bareSize.width / 2 + m.ringWidth / 2
                ctx.setStrokeColor(accent); ctx.setLineWidth(m.ringWidth)
                ctx.strokeEllipse(in: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius))
            }
        } else {
            func circle(_ radius: CGFloat) -> CGRect { CGRect(x: centre.x - radius, y: centre.y - radius, width: 2 * radius, height: 2 * radius) }
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: m.discShadowBlur * pixels, color: HUDColor.black(1))
            ctx.setFillColor(white); ctx.fillEllipse(in: circle(m.discRadius))
            ctx.restoreGState()
            ctx.setFillColor(look.collected ? accent : white); ctx.fillEllipse(in: circle(m.discRadius))
            ctx.setStrokeColor(look.highlighted ? accent : white); ctx.setLineWidth(m.ringWidth)
            ctx.strokeEllipse(in: circle(m.ringRadius))
            if let icon {
                let box = CGRect(x: centre.x - m.iconBox / 2, y: centre.y - m.iconBox / 2, width: m.iconBox, height: m.iconBox)
                ctx.saveGState(); ctx.clip(to: box)
                drawUpright(icon, in: fit(icon, in: box, cover: true), ctx: ctx)
                ctx.restoreGState()
            }
            let drop = look.highlighted && type.subIcon == nil ? m.arrowSelectedDrop : 0
            let arrow = CGMutablePath()
            arrow.addLines(between: [m.arrowLeft, m.arrowRight, m.arrowTip].map { CGPoint(x: centre.x + $0.x, y: centre.y + $0.y + drop) })
            arrow.closeSubpath()
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: m.arrowShadowBlur * pixels, color: HUDColor.black(m.arrowShadowAlpha))
            ctx.setFillColor(look.highlighted ? accent : white); ctx.addPath(arrow); ctx.fillPath()
            ctx.restoreGState()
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

    /// A floor badge ("floor:L2") or a group's count ("count:12:false"), cached.
    private static func badge(_ key: String, r: Request, cache: Cache, pixels: CGFloat) -> TerraMarkPicture? {
        let cacheKey = Cache.BadgeKey(key: key, pixels: pixels)
        if let cached = cache.badges[cacheKey] { return cached }
        let parts = key.split(separator: ":").map(String.init)
        let made: TerraMarkPicture?
        if parts.first == "count", parts.count == 3 {
            let b = OEMRules.ClusterBadge.self, bare = parts[2] == "true"
            made = pill(parts[1], fill: bare ? r.accent.copy(alpha: b.bareAlpha) ?? r.accent : r.accent, ink: HUDColor.nearBlack,
                        fontSize: b.fontSize, height: b.height, minimumWidth: b.minimumWidth, padding: b.padding, radius: b.cornerRadius,
                        language: r.language, pixels: pixels)
        } else if parts.first == "floor", parts.count == 2 {
            let b = OEMRules.FloorBadge.self
            let tier = parts[1].hasPrefix("B") ? -(Int(parts[1].dropFirst()) ?? 1) : (Int(parts[1].dropFirst()) ?? 1)
            let colours = b.colours(tier: tier) ?? b.upper[0]
            made = pill(parts[1], fill: HUDColor.rgb(colours.fill), ink: HUDColor.rgb(colours.text), fontSize: b.fontSize, height: b.height,
                        minimumWidth: b.minimumWidth, padding: b.padding, radius: b.cornerRadius, language: r.language, pixels: pixels)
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
