import AppKit
import QuartzCore

/// The Terra map of Map & Operation (DESIGN §2, §5): the continent's relief
/// tilted 26 degrees inside the centre backdrop, with the nation, city and
/// geography labels, held sectors' outlines, the raised block of the hovered
/// and the home sector, the cost and survey chips, the start and unlock pick,
/// the player marker and the assignment dots. Until Phase 3's clouds, land not
/// held is dimmed by one wash in the outline raster and by its smaller, dimmed label.
///
/// Performance (MAC-PLAN Phase 2): a camera event moves two transforms (the
/// world layer and the marks' plane) and, on a zoom, a shared scale set on
/// every label, each shown dot and the player, and runs the names' cover
/// check (`updateCover`); nothing is painted on the main thread. The outlines are one retained
/// raster painted on the maps' paint worker (`WorldMapPaintScheduler`) when
/// the camera settles, and at a lower scale during a gesture; a raised block
/// is painted there on demand and kept only for the hovered and home sectors.
/// Labels are scaled by the GPU while the camera moves and drawn again, sharp,
/// once it settles (a fly-to's landing too); only those on the disc are drawn
/// at their on-screen size. The surface's layer sets its own text scales
/// (`HUDSelfScaledLayer`), so a page's scale walk never resets them. Idle,
/// nothing animates except up to `WorldMapSurface.pulsingPinLimit` pulse
/// loops (the player's two ground rings and the hovered sector's dots), under
/// the Earth map's gate: active, no Reduce Motion, ambient motion on.
/// Coordinates are surface px (the backdrop's square, y down) unless they say world.
final class TerraSurface {
    typealias Metric = MapOperationMetric
    enum Pick: Equatable { case start, unlock }

    /// An assignment dot: its pin's world point.
    struct Dot: Equatable {
        let id: UUID
        let sector: Int
        let point: CGPoint
        let cleared: Bool
        let created: Date
    }

    /// What the map shows of the player's progress (sector bits of `TerraMap`).
    struct Model: Equatable {
        var held: UInt32 = 0
        /// Sectors the current pick may choose.
        var pickable: UInt32 = 0
        var pick: Pick?
        var home: Int?
        /// Surveyed share per sector index.
        var surveyed: [Double] = []
        /// Held sectors with an overdue assignment (their ring turns red).
        var overdue: UInt32 = 0
        var dots: [Dot] = []

        func isHeld(_ sector: Int) -> Bool { held & (1 << UInt32(sector)) != 0 }
        func isPickable(_ sector: Int) -> Bool { pick != nil && pickable & (1 << UInt32(sector)) != 0 }
        /// A click there does something: it picks the sector while a pick is
        /// open, and opens a held one otherwise.
        func acts(_ sector: Int) -> Bool { pick != nil ? isPickable(sector) : isHeld(sector) }
    }

    let layer = HUDSelfScaledLayer()
    /// The sector under the pointer changed.
    var onHover: ((Int?) -> Void)?
    var onError: ((String) -> Void)?
    /// The bundled data arrived (once per surface).
    var onData: ((TerraSurfaceData) -> Void)?
    private(set) var camera = TerraCamera.overview
    private(set) var data: TerraSurfaceData?
    private(set) var model = Model()
    private(set) var hovered: Int?
    /// The pointer's last surface point on the map (nil off it), hit-tested again when a fly-to lands.
    private var pointer: CGPoint?
    private(set) var isActive = false
    var isDragging: Bool { drag != nil }
    var isFlying: Bool { (flight?.ends ?? 0) > CACurrentMediaTime() }
    var pulseAnimationCount: Int { WorldMapPinMarker.pulseCount(in: pinPlane) }
    /// The loops the surface last started (rings and dots), whether or not a
    /// layer tree outside a window kept them.
    private(set) var pulsingMarks = 0
    var isRasterSettledForVerification: Bool { outlineSettled }

    private let env: HUDDesignEnvironment
    private let ambient: () -> Bool
    private let loadsData: Bool
    private var accent: CGColor
    /// One perspective host per drawing layer, in order: the ground, the
    /// labels, the pins. A host flattens its own 3D content, so the pins always
    /// draw over the labels, and within a host nearer marks cover farther ones.
    private let hosts = ["terra.host", "terra.host.labels", "terra.host.pins"].map { HUDLayer.plain($0) }
    private let ground = HUDLayer.plain("terra.ground")
    private let world = HUDLayer.plain("terra.world")
    private let relief = HUDLayer.plain("terra.relief")
    private let outlines = HUDLayer.plain("terra.outlines")
    private let places = HUDLayer.plain("terra.geography")
    private let scan = HUDLayer.gradient("terra.scan")
    /// Labels, then pins: each set stands in its own tilted 3D plane (nearer
    /// marks over farther ones), and the pins' plane is drawn over the labels'.
    private let labelTilt = CATransformLayer(), labelPlane = CATransformLayer()
    private let pinTilt = CATransformLayer(), pinPlane = CATransformLayer()
    private var planes: [CALayer] { [labelPlane, pinPlane] }
    private let fade = HUDLayer.plain("terra.fade")
    private let scrim = HUDLayer.plain("terra.scrim")
    private let cover = HUDLayer.plain("terra.intro")
    private var labels: [Label] = []
    /// The most a label's name line reaches above its point (box px at its
    /// zoom-1 size), kept with the labels' look for `coverReach`.
    private var tallestNameLine: CGFloat = 0
    private var geographyLabels: [Place] = []
    private var player: (mark: CALayer, marker: CALayer, rings: [CAShapeLayer])?
    private var dots: [UUID: (mark: CALayer, marker: CALayer, cleared: Bool)] = [:]
    private var shownDots: Set<UUID> = []
    /// What covers the names (surface px): the header band and a pick banner (`updateCover`).
    private var covers: [CGRect] = []
    /// The dots whose pulse ring loops now.
    private var pulsingDots: Set<UUID> = []
    private var blocks: [Int: Block] = [:]
    private var blockToken = 0
    /// Blocks waiting for the paint worker, and the one render on it: at most
    /// one runs, and a newer request for a sector replaces one not yet started.
    private var blockRequests: [Int: (kind: TerraOutlinePainter.Block, density: CGFloat)] = [:]
    private var blockJob: (sector: Int, cancellation: WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation)?
    private let painter = WorldMapPaintScheduler<TerraOutlineFrame>()
    private var outlineFrame: TerraOutlineFrame?
    private var outlineRevision = -1
    /// A press: where it began, the world point it holds, and whether it
    /// moved or cut a fly-to short (either way the camera settles when it ends).
    private var drag: (start: CGPoint, world: CGPoint, camera: TerraCamera, moved: Bool, cutFlight: Bool)?
    /// The fly-to under way: the world layer's transform on screen when it
    /// began, and when it began and ends (media time). The camera holds its landing.
    private var flight: (start: CGAffineTransform, begins: CFTimeInterval, ends: CFTimeInterval)?
    /// The fly-to whose landing settles the labels and blocks (a newer flight,
    /// a gesture taking over or a deactivation moves it on).
    private var flightToken = 0
    private var dataRequested = false
    /// The relief shown (the quarter-size one until the full one is decoded),
    /// kept while the layers let go of their images behind the other map.
    private var reliefImage: CGImage?
    private var imagesReleased = false
    /// The intro's start (media time) while it plays, and whether its build
    /// (which needs the data) was played.
    private var introStart: CFTimeInterval?
    private var introBuilt = false
    /// The map left while its intro played: the surface's layer is paused on that frame.
    private var introHeld = false
    /// The backing scale labels and the outlines were last set up for.
    private var contentsScale: CGFloat = 0
    private var pulseKey: (dots: Set<UUID>, running: Bool, player: Bool)?

    /// A geography name on the ground and the magnification it was drawn at.
    private struct Place {
        let text: HUDTextLayer
        /// Its text's far edge (world y), for `coverReach`.
        let farEdge: CGFloat
        var magnification: CGFloat = 0
        /// The header or a pick banner covers it (`updateCover`).
        var isCovered = false
    }

    /// One raised block: its layer, and what it shows and at which density
    /// (as asked for: a render may still be on its way).
    private struct Block {
        let layer: CALayer
        var kind: TerraOutlinePainter.Block
        var density: CGFloat
        var token: Int
    }

    /// The cached data, confined to `WorldMapSurface.loaderQueue`: the
    /// sector geometry, the full relief, and the quarter-size relief shown
    /// until the full one is decoded (then dropped).
    private static var cachedData: Result<TerraSurfaceData, Error>?
    private static var cachedRelief: CGImage?
    private static var cachedPreview: Result<CGImage, Error>?

    /// Drops the decoded reliefs and the sector geometry. Only on
    /// `WorldMapSurface.loaderQueue` (`WorldMapSurface.releaseSharedData`).
    static func releaseCachedData() {
        dispatchPrecondition(condition: .onQueue(WorldMapSurface.loaderQueue))
        cachedData = nil; cachedRelief = nil; cachedPreview = nil
    }

    init(env: HUDDesignEnvironment, accent: CGColor, data: TerraSurfaceData? = nil, relief image: CGImage? = nil, loadsData: Bool = true,
         ambient: @escaping () -> Bool) {
        self.env = env; self.accent = accent; self.loadsData = loadsData; self.ambient = ambient
        let side = TerraProjection.side
        HUDMotion.perform {
            layer.name = "terra.surface"; layer.bounds = CGRect(x: 0, y: 0, width: side, height: side); layer.masksToBounds = true
            fade.frame = layer.bounds; fade.contentsGravity = .resize
            layer.mask = fade
            for host in hosts {
                host.bounds = layer.bounds
                host.anchorPoint = CGPoint(x: TerraProjection.perspectiveOrigin.x / side, y: TerraProjection.perspectiveOrigin.y / side)
                host.position = TerraProjection.perspectiveOrigin
                host.sublayerTransform = TerraProjection.perspective
            }
            for tilted in [ground, labelTilt, pinTilt] {
                tilted.bounds = layer.bounds
                tilted.anchorPoint = CGPoint(x: TerraProjection.tiltOrigin.x / side, y: TerraProjection.tiltOrigin.y / side)
                // The pivot in the host's own coordinates (whose bounds are the square).
                tilted.position = TerraProjection.tiltOrigin
                tilted.transform = TerraProjection.tiltTransform
            }
            labelTilt.name = "terra.labels"; pinTilt.name = "terra.pins"
            world.anchorPoint = .zero; world.position = .zero
            relief.anchorPoint = .zero; relief.contentsGravity = .resize
            relief.minificationFilter = .trilinear; relief.magnificationFilter = .linear
            outlines.anchorPoint = .zero; outlines.contentsGravity = .resize
            outlines.minificationFilter = .linear; outlines.magnificationFilter = .linear
            scan.isHidden = true
            [relief, places, outlines, scan].forEach(world.addSublayer)
            ground.addSublayer(world)
            for (plane, tilted, name) in [(labelPlane, labelTilt, "terra.labelPlane"), (pinPlane, pinTilt, "terra.pinPlane")] {
                plane.name = name; plane.anchorPoint = .zero; plane.position = .zero
                tilted.addSublayer(plane)
            }
            for (host, tilted) in zip(hosts, [ground, labelTilt, pinTilt]) { host.addSublayer(tilted) }
            scrim.contentsGravity = .resize; scrim.isHidden = true
            cover.frame = layer.bounds; cover.isHidden = true
            (hosts + [scrim, cover]).forEach(layer.addSublayer)
        }
        painter.hasData = { [unowned self] in self.data != nil }
        painter.needsPaint = { [unowned self] in self.outlineNeedsPaint }
        painter.prepare = { [unowned self] job in self.prepareOutlines(job) }
        painter.install = { [unowned self] frame, job in self.install(frame, job: job) }
        if let data { install(data, relief: image) }
        applyCamera(animated: false, interacting: false)
    }

    deinit { painter.deactivate() }

    // MARK: Lifecycle

    /// The backing scale of a box px (`HUDDesignEnvironment.renderScale`):
    /// the surface sets its own layers' scales (the page's walk skips it).
    func setContentsScale(_ value: CGFloat) {
        guard value.isFinite, value > 0, value != contentsScale else { return }
        contentsScale = value
        HUDMotion.perform {
            env.applyScale(to: pinPlane); env.applyScale(to: scan)
            renderLabels(force: true)
            player?.marker.sublayers?.forEach { $0.contentsScale = value }
        }
        painter.invalidate()
        refreshBlocks()
    }

    func setAccent(_ value: CGColor) {
        guard value != accent else { return }
        accent = value
        if model.pick != nil { painter.invalidate(); refreshBlocks() }
        updateLabels()
    }

    /// The header veil (`WorldMapSurface.headerScrim`'s image, at Terra's
    /// strength), over the labels and pins as the demo's horizon covers its
    /// marks. `covering` holds the header band and a pick banner (surface
    /// px): a name they cover fades out (`updateCover`), so none reads
    /// through the header or the banner. A page's rebuild hands the same
    /// covers again and changes no name (nor a fly-to's fades).
    func setHeaderScrim(_ image: CGImage?, frame: CGRect, covering: [CGRect]) {
        let moved = covering != covers
        covers = covering
        HUDMotion.perform {
            scrim.frame = frame; scrim.contents = image; scrim.isHidden = image == nil
            if moved { updateCover() }
        }
    }

    /// Starts the one-time data load before input is enabled. Shown again
    /// after `releaseImages`, the relief comes back and the text is drawn for the camera.
    func prepareForPresentation() {
        endHeldIntro()
        if fade.contents == nil { HUDMotion.perform { fade.contents = HUDCentreBackdrop.mask } }
        if imagesReleased {
            imagesReleased = false
            HUDMotion.perform { relief.contents = reliefImage; forEachText { $0.setNeedsDisplay() }; renderLabels() }
        }
        requestData()
    }

    /// The labels are drawn for the camera again: a fly-to or a gesture that
    /// the deactivation cut short never reached its settle.
    func activate() {
        endHeldIntro()
        guard !isActive else { return }
        isActive = true
        painter.activate()
        HUDMotion.perform { updatePulses(); renderLabels(); updateCover() }
        refreshBlocks()
    }

    /// Stops first, so ending a drag or a hover leaves no paint behind. The
    /// map is still drawn while it leaves (a module switch, the TERRA / EARTH
    /// wipe): an intro still playing holds its frame, the whole surface
    /// paused, so the built map never shows through the leave; the hide
    /// (`releaseImages`) or the next showing ends it.
    func deactivate() {
        painter.deactivate()
        isActive = false; pulseKey = nil; pulsingMarks = 0
        // Blocks still on their way are asked for again when shown.
        for sector in Set(blockRequests.keys).union(blockJob.map { [$0.sector] } ?? []) { blocks[sector]?.density = 0 }
        blockJob?.cancellation.cancel(); blockRequests = [:]
        flightToken += 1; flight = nil
        if cancelDrag() { endGesture() }
        pointer = nil
        setHovered(nil)
        if isIntroPlaying && !introHeld {
            introStart = nil; introBuilt = false; introHeld = true
            HUDMotion.perform { layer.timeOffset = layer.convertTime(CACurrentMediaTime(), from: nil); layer.speed = 0 }
        } else if !introHeld { stopAnimations() }
    }

    /// Nothing animates while hidden: pulses, a fly-to and block fades end here.
    private func stopAnimations() {
        HUDMotion.perform {
            for id in pulsingDots { if let dot = dots[id] { WorldMapPinMarker.setPulse(dot.marker, pulsing: false, selected: false) } }
            hosts.forEach { HUDMotion.removeAnimations(in: $0) }
        }
        pulsingDots = []
    }

    /// The intro frame held since `deactivate` ends: the surface plays again,
    /// without the intro, and nothing it froze keeps animating.
    private func endHeldIntro() {
        guard introHeld else { return }
        introHeld = false
        HUDMotion.perform { layer.speed = 1; layer.timeOffset = 0 }
        skipIntro()
        stopAnimations()
    }

    /// The map is hidden behind the other one (the TERRA / EARTH wipe ended):
    /// the layers let go of the relief, the outline raster, the raised blocks
    /// and the text's glyph buffers. The relief comes back from the decoded
    /// image the surface keeps (the loader's cache holds it until the HUD
    /// closes), the text is drawn again when the map is shown, and the rest is
    /// painted again when it is shown and active.
    func releaseImages() {
        endHeldIntro()
        guard !isActive, !imagesReleased else { return }
        imagesReleased = true
        blockJob?.cancellation.cancel(); blockRequests = [:]
        HUDMotion.perform {
            relief.contents = nil; outlines.contents = nil
            blocks.values.forEach { $0.layer.removeFromSuperlayer() }
            forEachText { $0.contents = nil }
        }
        // Drawn again at the camera's scale when shown (`renderLabels`).
        for label in labels { label.magnification = 0 }
        for index in geographyLabels.indices { geographyLabels[index].magnification = 0 }
        blocks = [:]
        outlineFrame = nil; outlineRevision = -1
    }

    private func requestData() {
        guard data == nil, !dataRequested, loadsData else { return }
        dataRequested = true
        WorldMapSurface.loaderQueue.async { [weak self] in
            if Self.cachedData == nil { Self.cachedData = Result { try TerraSurfaceData.load() } }
            let full = Self.cachedRelief
            let loaded = Self.cachedData!.flatMap { data -> Result<(TerraSurfaceData, CGImage), Error> in
                if let full { return .success((data, full)) }
                if Self.cachedPreview == nil { Self.cachedPreview = Result { try TerraRelief.loadPreview(worldSize: data.map.worldSize) } }
                return Self.cachedPreview!.map { (data, $0) }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch loaded {
                case .success(let (data, relief)):
                    self.install(data, relief: relief)
                    if full == nil { self.requestFullRelief(data) }
                case .failure(let error): self.onError?(error.localizedDescription)
                }
            }
        }
    }

    /// The full relief follows the quarter-size one, decoded on the loader queue.
    private func requestFullRelief(_ data: TerraSurfaceData) {
        WorldMapSurface.loaderQueue.async { [weak self] in
            let loaded = Self.cachedRelief.map { Result<CGImage, Error>.success($0) }
                ?? Result { try TerraRelief.loadFull(worldSize: data.map.worldSize) }
            if case .success(let image) = loaded { Self.cachedRelief = image; Self.cachedPreview = nil }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.data === data else { return }
                let image: CGImage
                switch loaded {
                case .success(let full): image = full
                case .failure(let error): self.onError?(error.localizedDescription); return
                }
                self.reliefImage = image
                // Behind the other map the layer waits for the next show.
                if !self.imagesReleased { HUDMotion.perform { self.relief.contents = image } }
            }
        }
    }

    /// The loader's result, on the main thread (`requestData`; the
    /// performance harness times this step).
    func install(_ data: TerraSurfaceData, relief image: CGImage?) {
        self.data = data
        reliefImage = image
        // The names are built and covered for the camera the map opens at.
        camera = TerraProjection.constrained(camera, bounds: data.bounds)
        HUDMotion.perform {
            world.bounds = CGRect(origin: .zero, size: data.map.worldSize)
            relief.frame = world.bounds
            // Behind the other map the layer waits for the next show.
            relief.contents = imagesReleased ? nil : image
            places.frame = world.bounds
            buildNames(data)
        }
        applyCamera(animated: false, interacting: false)
        onData?(data)
        painter.invalidate()
        playIntroBuild()
    }

    // MARK: Model

    func setModel(_ next: Model) {
        let previous = model
        model = next
        guard let data else { return }
        // The app's language changed while the HUD was open (its Settings):
        // the names are drawn again in it (the page's rebuild brings the model).
        if namesLanguage != L10n.resolvedLanguage { HUDMotion.perform { buildNames(data) } }
        if previous.held != next.held || previous.pickable != next.pickable || previous.pick != next.pick || previous.overdue != next.overdue {
            painter.invalidate()
        }
        HUDMotion.perform {
            updateLabels()
            updatePlayer()
            updateDots()
        }
        refreshBlocks()
    }

    // MARK: Camera

    /// Places the camera (a reopened map: its home sector). An animated move
    /// settles the labels and blocks once it lands.
    func setCamera(_ next: TerraCamera, animated: Bool = false, duration: TimeInterval = MapOperationDuration.flyTo) {
        let flies = animated && !env.reducesMotion
        if !flies { settleFlight() }
        let constrained = data.map { TerraProjection.constrained(next, bounds: $0.bounds) } ?? next
        guard constrained != camera else { return }
        camera = constrained
        applyCamera(animated: flies, interacting: false, duration: duration)
        if !flies { endGesture() }
    }

    /// Frames a sector (after a start or unlock, and on a held sector's open).
    func fly(toSector sector: Int, duration: TimeInterval = MapOperationDuration.sectorFly) {
        guard let data, data.sectors.indices.contains(sector) else { return }
        setCamera(TerraProjection.framing(data.map.sectors[sector].bounds), animated: true, duration: duration)
    }

    /// A fly-to lands where it is on screen first, so the press holds the
    /// world point drawn under it, not one under the flight's target.
    func beginDrag(at point: CGPoint) {
        let cutFlight = settleFlight()
        guard let world = TerraProjection.world(at: point, camera: camera) else {
            if cutFlight { endGesture() }
            return
        }
        drag = (point, world, camera, false, cutFlight)
    }

    func drag(to point: CGPoint) {
        guard var current = drag, point.x.isFinite, point.y.isFinite else { return }
        guard current.moved || abs(point.x - current.start.x) + abs(point.y - current.start.y) > WorldMapSurface.dragThreshold else { return }
        current.moved = true; drag = current
        guard let moved = TerraProjection.camera(keeping: current.world, at: point, zoom: current.camera.zoom) else { return }
        move(to: moved)
    }

    /// Ends a press. Returns its start point when it was a click, not a pan.
    /// A click that cut a fly-to short settles the camera where it stopped.
    @discardableResult func endDrag() -> CGPoint? {
        guard let current = drag else { return nil }
        drag = nil
        if current.moved || current.cutFlight { endGesture() }
        return current.moved ? nil : current.start
    }

    /// Drops a press without settling, so nothing is painted while input is
    /// suspended; returns whether the camera moved (or a fly-to was cut short) and needs `endGesture`.
    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        return current.moved || current.cutFlight
    }

    /// Keeps the world point under `point` in place.
    func zoom(at point: CGPoint, factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        settleFlight()
        let anchor = TerraProjection.world(at: point, camera: camera) ?? camera.center
        let zoom = min(Metric.Camera.zoomRange.upperBound, max(Metric.Camera.zoomRange.lowerBound, camera.zoom * factor))
        guard let next = TerraProjection.camera(keeping: anchor, at: point, zoom: zoom) else { return }
        move(to: next)
    }

    /// Arrow keys: the ground moves by `delta` surface px at the disc centre.
    func pan(by delta: CGPoint) {
        settleFlight()
        let k = TerraProjection.scale(camera.zoom)
        move(to: TerraCamera(center: CGPoint(x: camera.center.x - delta.x / k, y: camera.center.y - delta.y / k), zoom: camera.zoom))
    }

    private func move(to next: TerraCamera) {
        let constrained = data.map { TerraProjection.constrained(next, bounds: $0.bounds) } ?? next
        guard constrained != camera else { return }
        camera = constrained
        applyCamera(animated: false, interacting: true)
    }

    /// The camera came to rest: one sharp outline image and sharp labels.
    func endGesture() {
        painter.finishGesture(exact: !outlineIsExact)
        settleMarks()
    }

    /// Labels and blocks for the camera at rest (the outline raster follows
    /// through the painter's own settle; the cover already follows each camera event).
    private func settleMarks() {
        HUDMotion.perform { renderLabels() }
        refreshBlocks()
    }

    /// A fly-to landed: the outlines are painted sharp for it and the labels
    /// and blocks settle, once; the pointer, which moved or had the map move
    /// under it, is hit-tested again.
    private func flightLanded(_ token: Int) {
        guard token == flightToken, isActive else { return }
        flight = nil
        endGesture()
        hover(at: pointer)
    }

    /// A fly-to in progress lands where it is on screen now (a gesture took
    /// over): the camera is read back from the world layer's presentation.
    /// Returns whether a flight was cut short (the outlines are then in the
    /// gesture's mode until the caller ends it).
    @discardableResult private func settleFlight() -> Bool {
        guard isFlying else { return false }
        flight = nil; flightToken += 1
        if let shown = world.presentation()?.affineTransform() {
            let current = TerraProjection.camera(showing: shown)
            camera = data.map { TerraProjection.constrained(current, bounds: $0.bounds) } ?? current
        }
        HUDMotion.perform {
            for item in [world] + planes + allMarks { item.removeAnimation(forKey: Self.flyKey) }
            holdCoverFades()
        }
        applyCamera(animated: false, interacting: true)
        return true
    }

    private static let flyKey = "terra.fly"

    private var allMarks: [CALayer] {
        labels.map(\.mark) + (player.map { [$0.mark] } ?? []) + dots.values.map(\.mark)
    }

    /// One transaction per camera event: the world layer's affine camera, the
    /// marks' plane, on a zoom each mark's own scale, and the names' cover.
    /// `interacting` is a gesture's step (the outlines paint at the lower
    /// scale until it ends).
    ///
    /// The fly-to animates the first three with Core Animation from what is
    /// on screen, and times the cover's fades along it (`coverFlight`), every
    /// track on the flight's one clock (`timeFlight`).
    /// `WorldMapLayerCoordinates.apply` is not used: it moves one affine
    /// layer over a fixed 0.18 s, while the fly-to also moves the marks' 3D
    /// plane and each mark's scale in step over `MapOperationDuration`.
    private func applyCamera(animated: Bool, interacting: Bool, duration: TimeInterval = MapOperationDuration.flyTo) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if animated {
            flightToken += 1
            let token = flightToken
            // Fires once every fly track has finished or been removed.
            CATransaction.setCompletionBlock { [weak self] in self?.flightLanded(token) }
        }
        let start = animated ? (world.presentation() ?? world).affineTransform() : nil
        let startPlane = animated ? (labelPlane.presentation() ?? labelPlane).transform : nil
        world.setAffineTransform(TerraProjection.worldTransform(camera))
        let plane = TerraProjection.markPlaneTransform(camera)
        planes.forEach { $0.transform = plane }
        updateMarkScales()
        if let start, let startPlane {
            let begins = CACurrentMediaTime()
            flight = (start, begins, begins + MapOperationDuration.resolved(duration, reduceMotion: env.reducesMotion))
            animate(world, from: CATransform3DMakeAffineTransform(start), to: CATransform3DMakeAffineTransform(world.affineTransform()))
            planes.forEach { animate($0, from: startPlane, to: plane) }
            animateMarkScales(from: start)
            coverFlight(at: 0)
        } else {
            updateCover(flipsOnly: true)
        }
        painter.exactRequested = false
        if isActive { painter.interacting = interacting }
        painter.cameraAnimationEnds = animated ? flight?.ends ?? 0 : 0
        painter.requestPaint()
        CATransaction.commit()
    }

    /// A fly-to's track on the flight's clock: from its start, over its
    /// length, in its timing, so a keyframe's key time is the flight's progress.
    private func timeFlight(_ track: CAAnimation, on item: CALayer) {
        guard let flight else { return }
        track.beginTime = item.convertTime(flight.begins, from: nil)
        track.duration = flight.ends - flight.begins; track.timingFunction = HUDEasing.easeInOut
    }

    /// The camera a fly-to shows at `progress` (the share of its eased time
    /// flown): the world layer's track interpolates its scale and offset linearly.
    private static func flightCamera(from start: CGAffineTransform, to end: CGAffineTransform, at progress: CGFloat) -> TerraCamera {
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }
        let k = mix(start.a, end.a)
        return TerraProjection.camera(showing: CGAffineTransform(a: k, b: 0, c: 0, d: k, tx: mix(start.tx, end.tx), ty: mix(start.ty, end.ty)))
    }

    /// The share of the fly-to flown on screen now, read back from the world layer.
    private var flightProgress: CGFloat {
        guard let flight else { return 1 }
        let end = TerraProjection.worldTransform(camera), shown = (world.presentation() ?? world).affineTransform()
        let spans = [(flight.start.a, end.a, shown.a), (flight.start.tx, end.tx, shown.tx), (flight.start.ty, end.ty, shown.ty)]
        guard let widest = spans.max(by: { abs($0.1 - $0.0) < abs($1.1 - $1.0) }), widest.1 != widest.0 else { return 1 }
        return min(1, max(0, (widest.2 - widest.0) / (widest.1 - widest.0)))
    }

    private func animate(_ item: CALayer, from: CATransform3D, to: CATransform3D) {
        let motion = CABasicAnimation(keyPath: "transform")
        motion.fromValue = NSValue(caTransform3D: from); motion.toValue = NSValue(caTransform3D: to)
        timeFlight(motion, on: item)
        item.add(motion, forKey: Self.flyKey)
    }

    /// The marks' own scale follows the zoom through a fly-to in step with
    /// their plane, sampled `flightScaleSteps` times along the flight.
    private func animateMarkScales(from start: CGAffineTransform) {
        let end = TerraProjection.worldTransform(camera)
        guard start.a != end.a else { return }
        let samples = Metric.Camera.flightScaleSteps
        let zooms = (0...samples).map { Self.flightCamera(from: start, to: end, at: CGFloat($0) / CGFloat(samples)).zoom }
        for mark in allMarks where !mark.isHidden {
            let isLabel = mark.name == Label.markName
            let motion = CAKeyframeAnimation(keyPath: "transform")
            // The plane's scale is linear in time; its inverse is sampled.
            motion.values = zooms.map { zoom in
                let k = TerraProjection.scale(zoom)
                return NSValue(caTransform3D: Self.markTransform(scale: isLabel ? Self.labelScale(zoom) / k : 1 / k))
            }
            timeFlight(motion, on: mark)
            mark.add(motion, forKey: Self.flyKey)
        }
    }

    /// A label's scale for the zoom, before the tilt's depth scale: one value
    /// for every label, which a zoom sets on each label's mark.
    static func labelScale(_ zoom: CGFloat) -> CGFloat {
        min(Metric.Label.scaleRange.upperBound, max(Metric.Label.scaleRange.lowerBound, zoom))
    }

    /// A mark's own transform: its scale, then the counter-tilt.
    static func markTransform(scale: CGFloat) -> CATransform3D {
        CATransform3DConcat(CATransform3DMakeScale(scale, scale, scale), TerraProjection.counterTilt)
    }

    private var markScaleZoom: CGFloat = 0

    private func updateMarkScales() {
        guard markScaleZoom != camera.zoom else { return }
        markScaleZoom = camera.zoom
        let k = TerraProjection.scale(camera.zoom)
        let label = Self.markTransform(scale: Self.labelScale(camera.zoom) / k), pin = Self.markTransform(scale: 1 / k)
        for item in labels where !CATransform3DEqualToTransform(item.mark.transform, label) { item.mark.transform = label }
        // Hidden dots take their scale when they are shown.
        for mark in (player.map { [$0.mark] } ?? []) + dots.values.map(\.mark)
        where !mark.isHidden && !CATransform3DEqualToTransform(mark.transform, pin) {
            mark.transform = pin
        }
    }

    // MARK: Picking

    /// The world point under a surface point, through the tilt.
    func world(at point: CGPoint) -> CGPoint? { TerraProjection.world(at: point, camera: camera) }
    func screen(_ world: CGPoint) -> CGPoint { TerraProjection.screen(world, camera: camera) }

    /// The sector a surface point belongs to: a label first (so the
    /// highlight never drops over a name; one the header or a pick banner
    /// covers is skipped), then the country around the cell.
    func sector(at point: CGPoint) -> Int? {
        guard let data, point.x.isFinite, point.y.isFinite else { return nil }
        var best: (sector: Int, distance: CGFloat)?
        for label in labels where !label.isCovered {
            let box = labelBox(label)
            guard box.contains(point) else { continue }
            let distance = abs(point.x - box.midX) + abs(point.y - box.maxY)
            if distance < (best?.distance ?? .infinity) { best = (label.sector, distance) }
        }
        if let best { return best.sector }
        return world(at: point).flatMap { data.hover.sector(at: $0) }
    }

    /// The shown dot under a surface point: within `WorldMapSurface.pinHitRadius`
    /// at the dots' pin scale and their anchor's depth scale, so the hit circle
    /// matches the drawn pin. Only the hovered sector's few dots are shown.
    /// Hover keeps the dot's sector there, and a press on it does nothing in
    /// the world view, as the demo's dots above its hit layer do.
    func shownDot(at point: CGPoint) -> Dot? {
        guard !shownDots.isEmpty else { return nil }
        var best: (dot: Dot, distance: CGFloat)?
        for dot in model.dots where shownDots.contains(dot.id) {
            let pin = pinCircle(dot)
            let distance = hypot(point.x - pin.centre.x, point.y - pin.centre.y)
            if distance <= pin.radius, distance < best?.distance ?? .infinity { best = (dot, distance) }
        }
        return best?.dot
    }

    /// A dot's pin on the surface: its centre and its hit radius at its anchor's depth scale.
    private func pinCircle(_ dot: Dot) -> (centre: CGPoint, radius: CGFloat) {
        let projected = TerraProjection.surface(fromGround: TerraProjection.ground(dot.point, camera: camera))
        return (projected.point, WorldMapSurface.pinHitRadius(dot.cleared ? .green : .yellow) * Metric.pinScale * projected.depthScale)
    }

    /// Fades out the names the header or a pick banner covers: a label whose
    /// name line, or a ground name whose projected text, reaches above a
    /// cover's bottom within its x range, so no name is cut by a cover's
    /// edge. The assignment dots simply draw over the names, as in the demo.
    /// Runs on every camera event of a drag, a wheel or pinch and the arrow
    /// keys and on each change (the labels' look, the names, the covers); a
    /// name lying well below every cover is clear without its own test
    /// (`coverReach`), so an event tests only the few names near a cover's
    /// edge. A camera event (`flipsOnly`) compares with each name's last
    /// state and touches only the layers that flipped; the other changes
    /// compare with each layer's opacity. On a camera event a name that
    /// slides under a cover hides at once, as a fly-to's fade out ends where
    /// the name slides under (a fade would show it through the cover while it
    /// moves on), and one that comes clear fades in. During a fly-to the fades are timed along
    /// the rest of its path instead (`coverFlight`). Names just built take it
    /// at once (`animated`), and so does a name off the disc, which the
    /// disc's mask hides.
    private func updateCover(animated: Bool = true, flipsOnly: Bool = false) {
        if isFlying { return coverFlight(at: flightProgress, fresh: !animated) }
        // With no covers every name already shows (the covers' change set it), so a camera event checks none.
        if flipsOnly && covers.isEmpty { return }
        let reach = coverReach()
        for label in labels {
            let covered = label.point.y < reach.label && isCovered(label, at: camera)
            guard !flipsOnly || covered != label.isCovered else { continue }
            label.isCovered = covered
            let fades = animated && !(flipsOnly && covered) && TerraProjection.reachesDisc(labelBox(label))
            setCovered(label.mark, covered, animated: fades)
        }
        for index in geographyLabels.indices {
            let place = geographyLabels[index]
            let covered = place.farEdge < reach.place && isCovered(place, at: camera)
            guard !flipsOnly || covered != place.isCovered else { continue }
            geographyLabels[index].isCovered = covered
            let fades = animated && !(flipsOnly && covered) && TerraProjection.reachesDisc(groundName(place, at: camera))
            setCovered(place.text, covered, animated: fades)
        }
    }

    /// The world y at and below which a name cannot reach a cover at the
    /// camera: for a label's point, and for a ground name's far edge
    /// (`infinity` tests every name). A surface y depends on the ground y
    /// alone and grows with it, so a ground name whose far edge lies below
    /// the lowest cover's bottom is clear, and so is a label whose point lies
    /// below it by more than the tallest name line at the disc's nearest
    /// magnification (`nearDepthScale`; a point below the disc lies far
    /// lower than any name is tall).
    private func coverReach() -> (label: CGFloat, place: CGFloat) {
        guard let lowest = covers.map(\.maxY).max() else { return (.infinity, .infinity) }
        let side = TerraProjection.side, reach = lowest + tallestNameLine * Self.labelScale(camera.zoom) * TerraProjection.nearDepthScale
        func worldY(_ y: CGFloat) -> CGFloat { TerraProjection.world(at: CGPoint(x: side / 2, y: y), camera: camera)?.y ?? .infinity }
        return (worldY(reach), worldY(lowest))
    }

    /// A fly-to's cover. Core Animation moves the camera, so each name's fades
    /// are timed once along the rest of the flight from `progress` (the share
    /// flown): at its start, and again when the covers or the labels' look
    /// change on the way. The flight is sampled `flightScaleSteps` times, as
    /// for the marks' scales, and where a name's state flips between two
    /// samples the crossing is found by halving that step
    /// `flightCrossingHalvings` times. The name then fades in from the moment
    /// it is clear and has faded out by the moment it slides under, so no
    /// fade plays while a cover hides it. Its track starts from the opacity
    /// on screen (the state there for names just built, `fresh`); the model
    /// holds the landing's state, which hit-testing uses, from the start.
    /// Most names never come near a cover or the disc (`span`): one that
    /// stays below every cover keeps no track, and one that stays above the
    /// disc, where its mask hides it, takes the landing's state at once.
    private func coverFlight(at progress: CGFloat, fresh: Bool = false) {
        guard let flight else { return }
        let end = TerraProjection.worldTransform(camera), steps = Metric.Camera.flightScaleSteps
        let samples = (0...steps).map { progress + (1 - progress) * CGFloat($0) / CGFloat(steps) }
        let cameras = samples.map { Self.flightCamera(from: flight.start, to: end, at: $0) }
        let lowestCover = covers.map(\.maxY).max() ?? -.infinity
        let discTop = TerraProjection.groundCentre.y - HUDCentreBackdrop.radius
        func track(_ item: CALayer, span: (top: CGFloat, bottom: CGFloat), _ covered: (TerraCamera) -> Bool) -> Bool {
            if span.top >= lowestCover {
                // Shown all the way: only a fade still running, or a name not shown, needs a track.
                if item.opacity != 1 || item.animation(forKey: Self.coverKey) != nil {
                    setCovered(item, along: [], from: progress, coveredFirst: false, fresh: fresh)
                }
                return false
            }
            if span.bottom < discTop {
                let landing = covered(camera)
                item.removeAnimation(forKey: Self.coverKey)
                setCovered(item, landing, animated: false)
                return landing
            }
            let states = cameras.map(covered)
            var crossings: [(progress: CGFloat, clears: Bool)] = []
            for index in 1..<states.count where states[index] != states[index - 1] {
                // The last sample in the earlier state, and the first in the later one.
                var low = samples[index - 1], high = samples[index]
                for _ in 0..<Metric.Camera.flightCrossingHalvings {
                    let middle = (low + high) / 2
                    if covered(Self.flightCamera(from: flight.start, to: end, at: middle)) == states[index - 1] { low = middle } else { high = middle }
                }
                crossings.append(states[index] ? (low, false) : (high, true))
            }
            setCovered(item, along: crossings, from: progress, coveredFirst: states[0], fresh: fresh)
            return states[states.count - 1]
        }
        let first = cameras[0], last = cameras[cameras.count - 1]
        for label in labels {
            label.isCovered = track(label.mark, span: span(of: label, from: first, to: last)) { isCovered(label, at: $0) }
        }
        for index in geographyLabels.indices {
            let place = geographyLabels[index]
            geographyLabels[index].isCovered = track(place.text, span: span(of: place, from: first, to: last)) { isCovered(place, at: $0) }
        }
    }

    /// The least surface y a label's name line reaches, and the greatest its
    /// box's bottom (its anchor) reaches, while the camera moves in a
    /// straight line of the world layer's transform from `a` to `b` (a
    /// fly-to's path): a ground point's ground y is linear along it, so its
    /// surface y and the tilt's depth scale are monotonic and the zoom too;
    /// the anchor's highest point less the line's height at the largest
    /// scale bounds the top. NaN (behind the eye) compares as neither clear nor above.
    private func span(of label: Label, from a: TerraCamera, to b: TerraCamera) -> (top: CGFloat, bottom: CGFloat) {
        let p = TerraProjection.surface(fromGround: TerraProjection.ground(label.point, camera: a))
        let q = TerraProjection.surface(fromGround: TerraProjection.ground(label.point, camera: b))
        guard !p.point.y.isNaN, !q.point.y.isNaN else { return (.nan, .nan) }
        let scale = Self.labelScale(max(a.zoom, b.zoom)) * max(p.depthScale, q.depthScale)
        return (min(p.point.y, q.point.y) - (label.size.height - label.text.lineFrame.minY) * scale, max(p.point.y, q.point.y))
    }

    /// The same for a ground name: the surface y of its far and near edges (a
    /// surface y depends on the ground y alone) at either end.
    private func span(of place: Place, from a: TerraCamera, to b: TerraCamera) -> (top: CGFloat, bottom: CGFloat) {
        let frame = place.text.frame
        let far = [a, b].map { TerraProjection.screen(CGPoint(x: frame.midX, y: frame.minY), camera: $0).y }
        let near = [a, b].map { TerraProjection.screen(CGPoint(x: frame.midX, y: frame.maxY), camera: $0).y }
        guard !(far + near).contains(where: \.isNaN) else { return (.nan, .nan) }
        return (min(far[0], far[1]), max(near[0], near[1]))
    }

    /// A cut-short fly-to's fades stop where they are on screen, and the
    /// cover for the camera it stopped at fades on from there.
    private func holdCoverFades() {
        for item in labels.map(\.mark) + geographyLabels.map(\.text) where item.animation(forKey: Self.coverKey) != nil {
            let shown = item.presentation()?.opacity ?? item.opacity
            item.removeAnimation(forKey: Self.coverKey)
            item.opacity = shown
        }
        updateCover()
    }

    private static let coverKey = "terra.cover"

    /// Whether a cover hides a label at `camera` (`nameLine`).
    private func isCovered(_ label: Label, at camera: TerraCamera) -> Bool {
        !covers.isEmpty && isCovered(nameLine(label, labelPlacement(label, camera: camera)))
    }

    /// Whether a cover hides a ground name at `camera` (`groundName`).
    private func isCovered(_ place: Place, at camera: TerraCamera) -> Bool {
        !covers.isEmpty && isCovered(groundName(place, at: camera))
    }

    /// A label's name line on the surface, at the label's on-screen scale.
    private func nameLine(_ label: Label, _ shown: (box: CGRect, scale: CGFloat)) -> CGRect {
        let line = label.text.lineFrame
        return CGRect(x: shown.box.minX + line.minX * shown.scale, y: shown.box.minY + line.minY * shown.scale,
                      width: line.width * shown.scale, height: line.height * shown.scale)
    }

    /// A ground name on the surface at `camera`: it lies on the tilted
    /// ground, so its box bounds its four corners.
    private func groundName(_ place: Place, at camera: TerraCamera) -> CGRect {
        let frame = place.text.frame
        let a = TerraProjection.screen(CGPoint(x: frame.minX, y: frame.minY), camera: camera)
        let b = TerraProjection.screen(CGPoint(x: frame.maxX, y: frame.minY), camera: camera)
        let c = TerraProjection.screen(CGPoint(x: frame.minX, y: frame.maxY), camera: camera)
        let d = TerraProjection.screen(CGPoint(x: frame.maxX, y: frame.maxY), camera: camera)
        let minX = min(a.x, b.x, c.x, d.x), minY = min(a.y, b.y, c.y, d.y)
        return CGRect(x: minX, y: minY, width: max(a.x, b.x, c.x, d.x) - minX, height: max(a.y, b.y, c.y, d.y) - minY)
    }

    /// A cover hides a name whose top lies above its bottom within its x
    /// range (the header band reaches the surface's top; a banner sits just under it).
    private func isCovered(_ name: CGRect) -> Bool {
        covers.contains { name.minY < $0.maxY && name.minX < $0.maxX && $0.minX < name.maxX }
    }

    private func setCovered(_ item: CALayer, _ covered: Bool, animated: Bool) {
        let opacity: Float = covered ? 0 : 1
        guard item.opacity != opacity else { return }
        if animated {
            // With no fade running the model value is what shows, so the presentation layer is not read.
            let shown: Float? = item.animation(forKey: Self.coverKey) == nil ? item.opacity : nil
            HUDMotion.animate(item, "opacity", to: opacity, duration: HUDDuration.hover, env: env, key: Self.coverKey, shown: shown)
        } else {
            item.removeAnimation(forKey: Self.coverKey)
            HUDMotion.perform { item.opacity = opacity }
        }
    }

    /// A name's fades along a fly-to (`coverFadeKeys`), on the flight's clock
    /// (`timeFlight`). The model holds the landing's state.
    private func setCovered(_ item: CALayer, along crossings: [(progress: CGFloat, clears: Bool)], from progress: CGFloat,
                            coveredFirst: Bool, fresh: Bool) {
        guard let flight else { return }
        let shown = fresh ? (coveredFirst ? 0 : 1) : item.animation(forKey: Self.coverKey) == nil ? item.opacity : item.presentation()?.opacity ?? item.opacity
        let keys = Self.coverFadeKeys(shown: shown, coveredFirst: coveredFirst, crossings: crossings, from: progress,
                                      span: CGFloat(HUDDuration.hover / (flight.ends - flight.begins)))
        let landing = keys[keys.count - 1].value
        if item.opacity != landing { HUDMotion.perform { item.opacity = landing } }
        guard keys.contains(where: { $0.value != landing }) else { return item.removeAnimation(forKey: Self.coverKey) }
        let track = CAKeyframeAnimation(keyPath: "opacity")
        track.values = keys.map(\.value); track.keyTimes = keys.map { NSNumber(value: Double($0.time)) }
        timeFlight(track, on: item)
        item.add(track, forKey: Self.coverKey)
    }

    /// A name's opacity keys along a fly-to from flight progress `progress`
    /// (key times are the flight's progress): `shown`, its opacity there,
    /// first; a fade to `coveredFirst`'s state when they differ; then at each
    /// crossing a fade in that starts there or a fade out that ends there,
    /// each `span` long (one hover fade of the flight's time). A fade that
    /// must start before the one before it ends cuts that one short at the
    /// value it has reached, so a fade out still ends where the name slides
    /// under and none shows through a cover.
    static func coverFadeKeys(shown: Float, coveredFirst: Bool, crossings: [(progress: CGFloat, clears: Bool)],
                              from progress: CGFloat, span: CGFloat) -> [(time: CGFloat, value: Float)] {
        var keys: [(time: CGFloat, value: Float)] = [(0, shown), (progress, shown)]
        func addFade(to value: Float, from start: CGFloat, until end: CGFloat) {
            let last = keys[keys.count - 1], previous = keys[keys.count - 2]
            var begin = min(1, max(start, progress))
            if begin < last.time {
                begin = max(begin, previous.time)
                let share = last.time > previous.time ? Float((begin - previous.time) / (last.time - previous.time)) : 1
                keys[keys.count - 1] = (begin, previous.value + (last.value - previous.value) * share)
            } else {
                keys.append((begin, last.value))
            }
            keys.append((min(1, max(end, begin)), value))
        }
        let first: Float = coveredFirst ? 0 : 1
        if shown != first { addFade(to: first, from: progress, until: progress + span) }
        for crossing in crossings {
            if crossing.clears {
                addFade(to: 1, from: crossing.progress, until: crossing.progress + span)
            } else {
                addFade(to: 0, from: crossing.progress - span, until: crossing.progress)
            }
        }
        keys.append((1, keys[keys.count - 1].value))
        return keys
    }

    /// A label's rect on the surface (upright, so its anchor's depth scale applies).
    func labelBox(_ label: Label) -> CGRect { labelPlacement(label, camera: camera).box }

    /// The scale a label's name is drawn at for the camera (`renderLabels`):
    /// its on-screen scale while it reaches the disc, zoom 1 off it.
    func magnification(of label: Label) -> CGFloat {
        let shown = labelPlacement(label, camera: camera)
        return TerraProjection.reachesDisc(shown.box) ? shown.scale : 1
    }

    /// A label's rect on the surface and its on-screen scale at `camera` (the
    /// zoom's, times its anchor's depth scale).
    private func labelPlacement(_ label: Label, camera: TerraCamera) -> (box: CGRect, scale: CGFloat) {
        let projected = TerraProjection.surface(fromGround: TerraProjection.ground(label.point, camera: camera))
        let scale = Self.labelScale(camera.zoom) * projected.depthScale
        let size = CGSize(width: label.size.width * scale, height: label.size.height * scale)
        return (CGRect(x: projected.point.x - size.width / 2, y: projected.point.y - size.height, width: size.width, height: size.height), scale)
    }

    /// Hover (pointer moves); nil leaves the map. During a fly-to only the
    /// point is kept, for the landing.
    func hover(at point: CGPoint?) {
        pointer = point
        guard !isFlying, drag?.moved != true else { return }
        setHovered(point.flatMap { shownDot(at: $0)?.sector ?? sector(at: $0) })
    }

    /// Only the dots of the sectors left and entered change.
    private func setHovered(_ sector: Int?) {
        guard sector != hovered else { return }
        let left = hovered
        hovered = sector
        HUDMotion.perform { updateDots(in: Set([left, sector].compactMap { $0 })) }
        refreshBlocks()
        onHover?(sector)
    }

    /// Accessibility and the canvas: each sector's name and its label's rect,
    /// leaving out the names the header or a pick banner covers.
    var sectorLabels: [(sector: Int, name: String, rect: CGRect)] {
        labels.filter { !$0.isCity && !$0.isCovered }.map { ($0.sector, $0.name, labelBox($0)) }
    }

    // MARK: Outline raster

    /// The pixels per world unit a sharp image needs: the camera's scale at
    /// the disc's near edge, where the tilt magnifies most.
    static func outlineDensity(camera: TerraCamera, contentsScale: CGFloat) -> CGFloat {
        TerraProjection.scale(camera.zoom) * contentsScale * TerraProjection.nearDepthScale
    }

    /// The world the disc shows, within the map.
    static func requiredWorld(camera: TerraCamera, data: TerraSurfaceData) -> CGRect {
        TerraProjection.visibleWorld(camera).intersection(data.bounds)
    }

    /// The outline raster the surface asks the worker for: the shown world
    /// with `rasterPadding` around it, at the near edge's density within the
    /// raster's pixel limit (the performance harness times the same request).
    static func outlineRequest(camera: TerraCamera, data: TerraSurfaceData, contentsScale: CGFloat, model: Model,
                               accent: CGColor) -> TerraOutlineRequest {
        let required = requiredWorld(camera: camera, data: data)
        let padding = Metric.rasterPadding
        var rect = required.insetBy(dx: -required.width * padding, dy: -required.height * padding).intersection(data.bounds).integral
        if rect.isNull || rect.isEmpty { rect = data.bounds }
        // The longer side stays within the raster's pixel limit.
        let density = min(outlineDensity(camera: camera, contentsScale: contentsScale),
                          CGFloat(WorldMapRasterPainter.maximumPixelDimension) / max(rect.width, rect.height))
        return TerraOutlineRequest(worldRect: rect, density: density, camera: camera, contentsScale: contentsScale, held: model.held,
                                   pickable: model.pick == nil ? 0 : model.pickable, overdue: model.overdue, accent: accent)
    }

    private func outlineDensity(contentsScale: CGFloat) -> CGFloat { Self.outlineDensity(camera: camera, contentsScale: contentsScale) }

    private var requiredWorld: CGRect { data.map { Self.requiredWorld(camera: camera, data: $0) } ?? .null }

    private var outlineIsExact: Bool { outlineFrame?.request.camera == camera && outlineRevision == painter.revision }
    private var outlineSettled: Bool { outlineIsExact && !painter.isPainting && !painter.isScheduled && !outlineNeedsPaint }

    private var outlineNeedsPaint: Bool {
        let painted = outlineFrame.flatMap { frame -> (CGFloat, Bool, CGFloat, CGRect)? in
            guard outlineRevision == painter.revision else { return nil }
            return (frame.request.contentsScale, frame.request.camera == camera, camera.zoom / frame.request.camera.zoom, frame.request.worldRect)
        }
        return painter.needsPaint(painted: painted, contentsScale: env.renderScale) { requiredWorld }
    }

    private func prepareOutlines(_ job: WorldMapPaintScheduler<TerraOutlineFrame>.Job) -> () -> TerraOutlineFrame? {
        guard let data else { return { nil } }
        let scale = job.interacting ? min(WorldMapPaintScheduler<TerraOutlineFrame>.interactionScale, env.renderScale) : env.renderScale
        let request = Self.outlineRequest(camera: camera, data: data, contentsScale: scale, model: model, accent: accent)
        return { TerraOutlinePainter.render(request, data: data, isCancelled: { job.cancellation.isCancelled }) }
    }

    private func install(_ frame: TerraOutlineFrame, job: WorldMapPaintScheduler<TerraOutlineFrame>.Job) -> Bool {
        HUDMotion.perform {
            outlineFrame = frame; outlineRevision = job.revision
            outlines.frame = frame.request.worldRect
            outlines.contents = frame.image
        }
        if frame.request.camera == camera { painter.exactRequested = false }
        return true
    }

    // MARK: Raised blocks

    /// The home sector (when held) and the hovered one (when held, or
    /// pickable during a pick) show a block; others are dropped. Hidden, the
    /// surface only drops blocks (at once); it paints when shown again.
    private func refreshBlocks() {
        guard let data else { return }
        var wanted: [Int: TerraOutlinePainter.Block] = [:]
        if model.pick == nil {
            for sector in [model.home, hovered].compactMap({ $0 }) where model.isHeld(sector) { wanted[sector] = .raised }
        } else if let hovered, model.isPickable(hovered) {
            wanted[hovered] = .pick(accent: accent)
        }
        for (sector, block) in blocks where wanted[sector] == nil {
            blocks[sector] = nil; blockRequests[sector] = nil
            if blockJob?.sector == sector { blockJob?.cancellation.cancel() }
            if isActive { fadeOut(block.layer) } else { HUDMotion.perform { block.layer.removeFromSuperlayer() } }
        }
        guard isActive else { return }
        let density = outlineDensity(contentsScale: env.renderScale)
        for (sector, kind) in wanted {
            if let block = blocks[sector], block.kind == kind,
               WorldMapPaintScheduler<TerraOutlineFrame>.scaleBand.contains(density / block.density) { continue }
            requestBlock(kind, sector: sector, density: density)
        }
        startBlockPaint(data)
    }

    /// The block's fade-out and its removal once the fade has played.
    private func fadeOut(_ item: CALayer) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak item, weak self] in
            guard let item, let self, !self.blocks.values.contains(where: { $0.layer === item }) else { return }
            HUDMotion.perform { item.removeFromSuperlayer() }
        }
        HUDMotion.animate(item, "opacity", to: Float(0), duration: HUDDuration.hover, env: env, key: "terra.block.fade")
        CATransaction.commit()
        if env.reducesMotion { HUDMotion.perform { item.removeFromSuperlayer() } }
    }

    /// Asks for a sector's block; one already asked for and not yet started is replaced.
    private func requestBlock(_ kind: TerraOutlinePainter.Block, sector: Int, density: CGFloat) {
        blockToken += 1
        let existing = blocks[sector]?.layer ?? {
            let item = HUDLayer.plain("terra.block")
            item.anchorPoint = .zero; item.contentsGravity = .resize; item.opacity = 0
            HUDMotion.perform { world.insertSublayer(item, above: outlines) }
            return item
        }()
        blocks[sector] = Block(layer: existing, kind: kind, density: density, token: blockToken)
        blockRequests[sector] = (kind, density)
        if blockJob?.sector == sector { blockJob?.cancellation.cancel() }
    }

    /// Starts the next block render when none runs: the hovered sector first.
    private func startBlockPaint(_ data: TerraSurfaceData) {
        guard blockJob == nil, isActive, let sector = hovered.flatMap({ blockRequests[$0] == nil ? nil : $0 }) ?? blockRequests.keys.min(),
              let request = blockRequests.removeValue(forKey: sector), let token = blocks[sector]?.token else { return }
        let geometry = data.sectors[sector], cancellation = WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation()
        blockJob = (sector, cancellation)
        painter.queue.async { [weak self] in
            let painted = TerraOutlinePainter.renderBlock(request.kind, sector: geometry, density: request.density,
                                                          isCancelled: { cancellation.isCancelled })
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.blockJob = nil
                if !cancellation.isCancelled, self.isActive, let painted, let block = self.blocks[sector], block.token == token {
                    HUDMotion.perform { block.layer.frame = painted.rect; block.layer.contents = painted.image }
                    if block.layer.opacity < 1 {
                        // During the intro the block fades in with the outlines.
                        if let start = self.introStart, self.isIntroPlaying, TerraIntro.overlaysWait(start: start) {
                            HUDMotion.perform { block.layer.opacity = 1 }
                            TerraIntro.fadeIn(overlay: block.layer, start: start)
                        } else {
                            HUDMotion.animate(block.layer, "opacity", to: Float(1), duration: HUDDuration.hover, env: self.env, key: "terra.block.fade")
                        }
                    }
                }
                if let data = self.data { self.startBlockPaint(data) }
            }
        }
    }

    // MARK: Labels

    /// A nation or city label: name over its tag and status chips, standing on its point.
    final class Label {
        /// What the label was last drawn for: compared directly, so a model
        /// update costs no text formatting per label.
        struct State: Equatable {
            let large: Bool
            let status: String?
            let variant: HUDChip.Variant?
            let paletteGeneration: Int
        }

        static let markName = "terra.label"
        let sector: Int
        let isCity: Bool
        let point: CGPoint
        let name: String
        let mark = HUDLayer.plain(Label.markName)
        /// The name, with its hard shadow in the same buffer.
        let text: HUDTextLayer
        let badge = HUDLayer.plain("terra.label.badge")
        let code: HUDChip
        var status: HUDChip?
        /// Box px at the label's zoom-1 size.
        var size: CGSize = .zero
        /// The chips' scale inside the label (`Label.badgeHeight` over the chip's own height).
        var chipScale: CGFloat = 1
        var state: State?
        /// The magnification its text was last drawn at (0: not yet).
        var magnification: CGFloat = 0
        /// The header or a pick banner covers it: faded out and not hit-tested (`updateCover`).
        var isCovered = false

        init(sector: Int, isCity: Bool, point: CGPoint, name: String, tag: String, sea: Bool, env: HUDDesignEnvironment) {
            self.sector = sector; self.isCity = isCity; self.point = point; self.name = name
            // The look is set by `updateLabels` for the model.
            text = HUDTextLayer(name, style: HUDTextStyle(size: MapOperationMetric.Label.nameSize, weight: .black, color: HUDColor.white(1)))
            code = HUDChip(tag, variant: sea ? .custom(fill: MapOperationPalette.seaBadge, text: MapOperationPalette.seaBadgeText) : .dark, env: env)
            mark.anchorPoint = CGPoint(x: 0.5, y: 1)
            mark.position = point
            [text, badge].forEach(mark.addSublayer)
            badge.addSublayer(code.layer)
        }
    }

    /// The language the names were drawn in.
    private var namesLanguage: AppLanguage?

    /// The labels and the ground's names, in the app's language now.
    private func buildNames(_ data: TerraSurfaceData) {
        namesLanguage = L10n.resolvedLanguage
        buildLabels(data)
        buildPlaces(data)
        // Fresh names show nothing yet: what a cover hides is hidden at once.
        updateCover(animated: false)
    }

    private func buildLabels(_ data: TerraSurfaceData) {
        labels.forEach { $0.mark.removeFromSuperlayer() }
        // Every ID the bundled data holds is named (TerraNames; the core suite checks it).
        labels = data.map.sectors.enumerated().map { index, sector in
            Label(sector: index, isCity: false, point: sector.label, name: TerraNames.sector(sector.id)!,
                  tag: TerraNames.tag(sector), sea: sector.kind == .sea, env: env)
        } + data.map.cities.map { city in
            let parent = data.map.sectors[city.sector]
            return Label(sector: city.sector, isCity: true, point: city.position, name: TerraNames.city(city.id)!,
                         tag: TerraNames.cityTag(parent), sea: false, env: env)
        }
        for label in labels { labelPlane.addSublayer(label.mark) }
        markScaleZoom = 0
        updateMarkScales()
        updateLabels()
    }

    /// Each label's look for the model: held (large, its survey), pickable
    /// during a pick (its cost), locked (small and dimmed) or a city (shown
    /// during a pick too; a click on it picks its nation).
    private func updateLabels() {
        guard let data else { return }
        typealias L = MapOperationMetric.Label
        let ds = Metric.demoScale
        var changed = false
        // Labels just built are covered by `buildNames`, once the ground's names exist too.
        let built = labels.contains { $0.state == nil }
        for label in labels {
            let sector = data.map.sectors[label.sector]
            let held = model.isHeld(label.sector), pickable = model.isPickable(label.sector)
            let surveyed = model.surveyed.indices.contains(label.sector) ? model.surveyed[label.sector] : 0
            let large = !label.isCity && (held || pickable)
            var status: (String, HUDChip.Variant)?
            if !label.isCity {
                if pickable {
                    status = (L10n.text("COST", "消耗") + " \(sector.cost)", .yellow)
                } else if held {
                    status = (L10n.text("SURVEYED", "已勘测") + " \(Int((surveyed * 100).rounded()))%",
                              surveyed >= 1 ? .custom(fill: HUDColor.green, text: HUDColor.nearBlack) : .yellow)
                } else {
                    status = (L10n.text("LOCKED", "未解锁"), .custom(fill: HUDTheme.dark.ringField, text: HUDTheme.dark.description))
                }
            }
            let state = Label.State(large: large, status: status?.0, variant: status?.1, paletteGeneration: HUDColor.paletteGeneration)
            guard state != label.state else { continue }
            label.state = state; label.magnification = 0; changed = true
            let size = (label.isCity ? L.cityNameSize : large ? L.nameSize : L.lockedNameSize) * ds
            let style = HUDTextStyle(size: size, weight: large || label.isCity ? .black : .bold, color: HUDColor.white(1),
                                     tracking: L.nameTracking, uppercase: true)
            label.text.textStyle = style
            label.text.opacity = large || label.isCity ? 1 : L.lockedOpacity
            if let status {
                if let chip = label.status { chip.layer.removeFromSuperlayer() }
                let chip = HUDChip(status.0, variant: status.1, env: env)
                label.status = chip; label.badge.addSublayer(chip.layer)
            } else if let chip = label.status { chip.layer.removeFromSuperlayer(); label.status = nil }
            layout(label, nameSize: size, large: large)
        }
        guard changed else { return }
        tallestNameLine = labels.map { $0.size.height - $0.text.lineFrame.minY }.max() ?? 0
        HUDMotion.perform { renderLabels(); if !built { updateCover() } }
    }

    private func layout(_ label: Label, nameSize: CGFloat, large: Bool) {
        typealias L = MapOperationMetric.Label
        let ds = Metric.demoScale
        let shadowOffset = large ? L.nameShadow : L.smallShadow
        let nameWidth = label.text.preferredWidth
        let chipScale = (label.isCity ? L.cityBadgeHeight : L.badgeHeight) * ds / label.code.layer.bounds.height
        var x: CGFloat = 0
        for chip in [label.code] + (label.status.map { [$0] } ?? []) {
            chip.layer.frame = CGRect(origin: CGPoint(x: x, y: 0), size: chip.layer.bounds.size); x += chip.layer.bounds.width
        }
        let badgeSize = CGSize(width: x * chipScale, height: label.code.layer.bounds.height * chipScale)
        let width = max(nameWidth + abs(shadowOffset.width) * ds, badgeSize.width)
        let height = nameSize + L.badgeGap * ds + badgeSize.height
        label.size = CGSize(width: width, height: height)
        label.mark.bounds = CGRect(origin: .zero, size: label.size)
        let nameFrame = CGRect(x: (width - nameWidth) / 2, y: 0, width: nameWidth + 1, height: nameSize)
        label.text.hardShadow = HUDTextLayer.HardShadow(offset: CGSize(width: shadowOffset.width * ds, height: shadowOffset.height * ds),
                                                        color: HUDColor.black(1))
        label.text.lineFrame = nameFrame
        label.badge.anchorPoint = .zero
        label.badge.bounds = CGRect(x: 0, y: 0, width: x, height: label.code.layer.bounds.height)
        label.badge.position = CGPoint(x: (width - badgeSize.width) / 2, y: nameSize + L.badgeGap * ds)
        label.badge.setAffineTransform(CGAffineTransform(scaleX: chipScale, y: chipScale))
        label.chipScale = chipScale
    }

    /// Draws the labels and the ground's names again once the camera settles.
    /// A label that reaches the disc (its circle, not the square around it) is
    /// drawn at its on-screen size: the zoom clamped to `Label.scaleRange`,
    /// times the tilt's depth scale where it stands (the demo clamps the
    /// product, see MAC-PLAN Phase 2, so near labels above zoom 3 draw up to
    /// 15 % larger); its chips at that size times their own scale. A ground
    /// name is drawn at its size where its part on the disc is nearest. The
    /// rest are drawn at zoom 1, so text off screen keeps small glyph buffers;
    /// a name a zoomed-in drag brings onto the disc sharpens when the drag
    /// ends. A sharp margin around the disc that fits the glyph buffers'
    /// limit covers only the first few px of a drag, and drawing a name again
    /// mid-gesture would put glyph drawing in a camera event (MAC-PLAN Phase 2).
    /// A layer is drawn again only when its scale changed by more than
    /// `rerenderChange` (or when forced), so a pan that moves a label nearer
    /// draws it again once the camera settles.
    private func renderLabels(force: Bool = false) {
        func due(_ drawn: CGFloat, _ next: CGFloat) -> Bool {
            force || drawn == 0 || abs(next / drawn - 1) > Metric.Label.rerenderChange
        }
        for label in labels {
            let next = magnification(of: label)
            guard due(label.magnification, next) else { continue }
            label.magnification = next
            env.applyScale(to: label.text, magnification: next)
            env.applyScale(to: label.badge, magnification: next * label.chipScale)
        }
        let visible = TerraProjection.visibleWorld(camera)
        let ground = Self.labelScale(TerraProjection.scale(camera.zoom))
        for index in geographyLabels.indices {
            let place = geographyLabels[index]
            let next = TerraProjection.nearestDepthScale(of: place.text.frame.intersection(visible), camera: camera).map { ground * $0 } ?? 1
            guard due(place.magnification, next) else { continue }
            geographyLabels[index].magnification = next
            env.applyScale(to: place.text, magnification: next)
        }
    }

    /// Infy Icefield, the Foehn Hotlands, the Sea of Clariside and the Unknown
    /// Area lie on the ground as large world text with a hard shadow.
    private func buildPlaces(_ data: TerraSurfaceData) {
        typealias L = MapOperationMetric.Label
        places.sublayers?.forEach { $0.removeFromSuperlayer() }
        geographyLabels = data.map.geography.map { place in
            let name = TerraNames.place(place.id)!
            let size: CGFloat, color: CGColor
            switch place.id {
            case "clariside": size = L.seaSize; color = MapOperationPalette.seaInk
            case "unknown": size = L.unknownSize; color = MapOperationPalette.unknownInk
            default: size = L.geographySize; color = MapOperationPalette.landInk
            }
            let style = HUDTextStyle(size: size, weight: .black, color: color, tracking: L.geographyTracking, uppercase: true)
            let text = HUDTextLayer(name, style: style, alignment: .center)
            text.hardShadow = HUDTextLayer.HardShadow(offset: L.smallShadow, color: HUDColor.black(L.geographyShadowAlpha))
            let width = text.preferredWidth
            text.lineFrame = CGRect(x: place.position.x - width / 2, y: place.position.y - size / 2, width: width + 1, height: size)
            places.addSublayer(text)
            return Place(text: text, farEdge: text.frame.minY)
        }
        renderLabels()
    }

    // MARK: Player and dots

    /// The player marker stands in the home sector (hidden while picking),
    /// with its two ground rings in the pin yellow.
    private func updatePlayer() {
        guard let data, let home = model.home, model.isHeld(home), model.pick == nil else {
            if let player { player.mark.removeFromSuperlayer(); self.player = nil; pulseKey = nil }
            return
        }
        let spot = data.map.sectors[home].home
        let point = CGPoint(x: spot.x, y: spot.y + data.map.cellRadius * Metric.playerDrop)
        if player == nil {
            let mark = HUDLayer.plain("terra.player")
            let marker = WorldMapPinMarker.make(name: "terra.player.marker", scale: Metric.playerScale, contentsScale: env.renderScale)
            WorldMapPinMarker.style(marker, as: .player, scale: Metric.playerScale, contentsScale: env.renderScale)
            // The pulse ring stays at rest: the ground rings pulse instead.
            WorldMapPinMarker.setPulse(marker, pulsing: false, selected: true)
            let groundLayer = HUDLayer.plain("terra.player.ground")
            groundLayer.setAffineTransform(CGAffineTransform(scaleX: 1, y: Metric.groundSquash))
            let radius = Metric.groundRingRadius * Metric.demoScale
            let rings = (0..<2).map { _ -> CAShapeLayer in
                let ring = HUDLayer.shape("terra.player.ring")
                ring.path = CGPath(ellipseIn: CGRect(x: -radius, y: -radius, width: 2 * radius, height: 2 * radius), transform: nil)
                ring.fillColor = nil; ring.strokeColor = WorldMapPinArtwork.yellow.cgColor
                ring.lineWidth = Metric.groundRingWidth * Metric.demoScale; ring.opacity = 0
                ring.contentsScale = env.renderScale
                groundLayer.addSublayer(ring)
                return ring
            }
            mark.addSublayer(groundLayer); mark.addSublayer(marker)
            pinPlane.addSublayer(mark)
            player = (mark, marker, rings)
            mark.transform = Self.markTransform(scale: 1 / TerraProjection.scale(camera.zoom))
            pulseKey = nil
        }
        player?.mark.position = point
        updatePulses()
    }

    /// The hovered sector's assignment dots pop in one after another; other
    /// sectors' dots stay hidden, and none show while picking. `sectors`
    /// limits the pass to those sectors' dots (a hover change).
    private func updateDots(in sectors: Set<Int>? = nil) {
        let visible = Set(model.pick == nil ? model.dots.filter { $0.sector == hovered }.map(\.id) : [])
        if sectors == nil {
            let known = Set(model.dots.map(\.id))
            for (id, dot) in dots where !known.contains(id) { dot.mark.removeFromSuperlayer(); dots[id] = nil; pulsingDots.remove(id) }
        }
        var popping: [CALayer] = []
        let pin = Self.markTransform(scale: 1 / TerraProjection.scale(camera.zoom))
        for dot in model.dots where sectors?.contains(dot.sector) ?? true {
            var entry = dots[dot.id], changed = entry == nil
            if entry == nil {
                let mark = HUDLayer.plain("terra.dot")
                let marker = WorldMapPinMarker.make(name: "terra.dot.marker", scale: Metric.pinScale, contentsScale: env.renderScale)
                WorldMapPinMarker.setPulse(marker, pulsing: false, selected: false)
                mark.addSublayer(marker); pinPlane.addSublayer(mark)
                mark.transform = pin
                entry = (mark, marker, !dot.cleared)
            }
            guard var current = entry else { continue }
            if current.cleared != dot.cleared {
                WorldMapPinMarker.style(current.marker, as: dot.cleared ? .green : .yellow, scale: Metric.pinScale, contentsScale: env.renderScale)
                current.cleared = dot.cleared; changed = true
            }
            if current.mark.position != dot.point { current.mark.position = dot.point }
            let show = visible.contains(dot.id)
            if show, current.mark.isHidden || !shownDots.contains(dot.id) {
                current.mark.isHidden = false
                if !CATransform3DEqualToTransform(current.mark.transform, pin) { current.mark.transform = pin }
                popping.append(current.marker)
            } else if !show, !current.mark.isHidden { current.mark.isHidden = true }
            if changed { dots[dot.id] = current }
        }
        HUDMotion.popStaggered(popping, env: env)
        shownDots = visible
        updatePulses()
    }

    /// The idle loops: the player's rings first, then the newest shown dots,
    /// `WorldMapSurface.pulsingPinLimit` in all, under the Earth map's gate.
    private func updatePulses() {
        let running = isActive && !env.reducesMotion && ambient()
        let key = (dots: shownDots, running: running, player: player != nil)
        if let current = pulseKey, current.dots == key.dots, current.running == key.running, current.player == key.player { return }
        pulseKey = key
        var budget = WorldMapSurface.pulsingPinLimit
        if let player {
            for (index, ring) in player.rings.enumerated() {
                let pulsing = running && budget > 0
                if pulsing { budget -= 1 }
                setGroundPulse(ring, on: pulsing, offset: Double(index) * MapOperationDuration.groundRingOffset)
            }
        }
        let shown = model.dots.filter { shownDots.contains($0.id) }
        let pulsing = running ? WorldMapPinMarker.pulsing(shown.map { ($0.id, false, $0.created) }, limit: budget) : []
        // Only the dots whose loop starts or stops are touched.
        for id in pulsing.symmetricDifference(pulsingDots) {
            if let dot = dots[id] { WorldMapPinMarker.setPulse(dot.marker, pulsing: pulsing.contains(id), selected: false) }
        }
        pulsingDots = pulsing
        pulsingMarks = WorldMapSurface.pulsingPinLimit - budget + pulsing.count
    }

    private func setGroundPulse(_ ring: CAShapeLayer, on: Bool, offset: TimeInterval) {
        guard on else { ring.removeAnimation(forKey: WorldMapPinMarker.pulseKey); return }
        guard ring.animation(forKey: WorldMapPinMarker.pulseKey) == nil else { return }
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = Metric.groundRingScale.lowerBound; grow.toValue = Metric.groundRingScale.upperBound
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        fade.values = [0, Metric.groundRingPeak, 0]; fade.keyTimes = [0, NSNumber(value: Metric.groundRingPeakShare), 1]
        let loop = CAAnimationGroup(); loop.animations = [grow, fade]
        loop.duration = MapOperationDuration.groundRing; loop.repeatCount = .infinity; loop.timingFunction = HUDEasing.standard
        loop.beginTime = ring.convertTime(CACurrentMediaTime(), from: nil) + offset; loop.fillMode = .backwards
        ring.add(loop, forKey: WorldMapPinMarker.pulseKey)
    }

    // MARK: Intro

    /// The Terra intro (DESIGN §2): a CRT line, the hatched loader with
    /// ESTABLISHING UPLINK and its count, then the relief builds from the
    /// bottom under a scan line, the outlines fade in and the marks enter.
    /// Core Animation plays all of it (no timers); every model value holds
    /// the end state, so `skipIntro` only removes the animations. The build
    /// waits for the data when it is still loading, and keeps the same start.
    func playIntro(delay: CFTimeInterval) {
        guard !env.reducesMotion else { return }
        skipIntro()
        let start = CACurrentMediaTime() + delay
        introStart = start; introBuilt = false
        TerraIntro.playCover(on: self, cover: cover, start: start)
        playIntroBuild()
    }

    /// The intro's build, once the data is installed and the intro still plays.
    private func playIntroBuild() {
        guard let start = introStart, !introBuilt, data != nil, isIntroPlaying,
              CACurrentMediaTime() < start + MapOperationDuration.introEnd else { return }
        introBuilt = true
        TerraIntro.playBuild(on: self, start: start)
    }

    /// The intro's end track finished: it is over.
    func introEnded() { introStart = nil; introBuilt = false }

    /// Any click or key skips it, as with the boot log.
    func skipIntro() {
        if introHeld { endHeldIntro(); return }
        introStart = nil; introBuilt = false
        guard !cover.isHidden || (cover.animationKeys()?.isEmpty == false) else { return }
        TerraIntro.remove(from: [cover, relief, outlines, places, scan] + blocks.values.map(\.layer) + allMarks + planes)
        HUDMotion.removeWipe(relief, key: TerraIntro.key)
        HUDMotion.perform { cover.isHidden = true; scan.isHidden = true; cover.sublayers?.forEach { $0.removeFromSuperlayer() } }
    }

    var isIntroPlaying: Bool { !cover.isHidden }

    /// The intro has not reached its marks yet: the header and the page,
    /// which enter with the marks, still wait.
    var introHoldsEntrance: Bool {
        guard isIntroPlaying, let start = introStart else { return false }
        return CACurrentMediaTime() < start + MapOperationDuration.introMarks
    }

    /// The intro's targets, read by `TerraIntro`.
    var introTargets: (relief: CALayer, overlays: [CALayer], scan: CAGradientLayer, marks: [CALayer], world: CGRect, env: HUDDesignEnvironment) {
        (relief, [outlines, places] + blocks.values.map(\.layer), scan, allMarks.filter { !$0.isHidden }, world.bounds, env)
    }

    // MARK: Verification

    /// Layers in the surface (the harness bounds it).
    var layerCount: Int {
        func count(_ item: CALayer) -> Int { 1 + (item.sublayers ?? []).reduce(0) { $0 + count($1) } }
        return count(layer)
    }

    /// Bytes of the images the surface holds: the relief, the outline raster and the blocks.
    var retainedImageBytes: Int {
        func bytes(_ contents: Any?) -> Int {
            guard let contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return 0 }
            let image = contents as! CGImage
            return image.bytesPerRow * image.height
        }
        return bytes(relief.contents) + bytes(outlines.contents) + blocks.values.reduce(0) { $0 + bytes($1.layer.contents) }
    }

    /// Bytes of the glyph buffers the labels and the ground's names hold
    /// (bounds × backing scale², 4 bytes a pixel, for each text layer drawn),
    /// and the text layers' count.
    var textBacking: (bytes: Int, layers: Int) {
        var bytes = 0, layers = 0
        forEachText { text in
            layers += 1
            guard text.contents != nil else { return }
            bytes += Int(ceil(text.bounds.width * text.contentsScale) * ceil(text.bounds.height * text.contentsScale)) * 4
        }
        return (bytes, layers)
    }

    /// Every text layer of the labels and the ground's names.
    private func forEachText(_ body: (HUDTextLayer) -> Void) {
        func walk(_ item: CALayer) {
            if let text = item as? HUDTextLayer { body(text) }
            item.sublayers?.forEach(walk)
        }
        walk(labelPlane); walk(places)
    }

    var outlineFrameForVerification: TerraOutlineFrame? { outlineFrame }
    var labelsForVerification: [Label] { labels }
    var placeLayersForVerification: [HUDTextLayer] { geographyLabels.map(\.text) }
    var dotLayersForVerification: [UUID: CALayer] { dots.mapValues(\.mark) }
    var playerForVerification: CALayer? { player?.mark }
    var blockSectorsForVerification: Set<Int> { Set(blocks.keys) }
    var worldLayerForVerification: CALayer { world }
}

extension TerraProjection {
    /// The tilt's magnification at the bottom of the disc, where it is
    /// largest. Built once (the tilt and the disc are fixed): the names'
    /// cover reads it on every camera event.
    static let nearDepthScale: CGFloat = {
        guard let groundPoint = ground(fromSurface: CGPoint(x: side / 2, y: side)) else { return 1 }
        return max(1, surface(fromGround: groundPoint).depthScale)
    }()

    /// Whether a surface rect reaches the disc (the centre backdrop's circle).
    static func reachesDisc(_ rect: CGRect) -> Bool {
        let centre = CGPoint(x: side / 2, y: side / 2)
        let nearest = CGPoint(x: min(max(centre.x, rect.minX), rect.maxX), y: min(max(centre.y, rect.minY), rect.maxY))
        return hypot(nearest.x - centre.x, nearest.y - centre.y) <= HUDCentreBackdrop.radius
    }

    /// The tilt's largest magnification over the part of a world rect inside
    /// `visibleWorld` (its corners, as the ground is flat), or nil when that
    /// part misses the disc.
    static func nearestDepthScale(of visiblePart: CGRect, camera: TerraCamera) -> CGFloat? {
        guard !visiblePart.isNull, !visiblePart.isEmpty else { return nil }
        let corners = [CGPoint(x: visiblePart.minX, y: visiblePart.minY), CGPoint(x: visiblePart.maxX, y: visiblePart.minY),
                       CGPoint(x: visiblePart.minX, y: visiblePart.maxY), CGPoint(x: visiblePart.maxX, y: visiblePart.maxY)]
            .map { surface(fromGround: ground($0, camera: camera)) }
        let box = corners.reduce(CGRect.null) { $0.union(CGRect(origin: $1.point, size: .zero)) }
        guard reachesDisc(box) else { return nil }
        return min(nearDepthScale, corners.map(\.depthScale).max() ?? 1)
    }
}
