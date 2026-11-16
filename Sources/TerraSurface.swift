import AppKit
import QuartzCore

/// The Terra map of Map & Operation (DESIGN §2, §5): the continent's relief
/// tilted 26 degrees inside the centre backdrop, with the nation, city and
/// geography labels, held sectors' outlines, the raised block of the hovered
/// and the home sector, the cost and survey chips, the start and unlock pick,
/// the player marker and the assignment dots, and the clouds over land not
/// held (`TerraFogLayer`), which break apart when a sector is held.
///
/// Performance (MAC-PLAN Phase 2): a camera event moves two transforms (the
/// world layer and the marks' plane) and, on a zoom, a shared scale set on
/// every label, each shown dot and the player, and runs the names' cover
/// check (`updateCover`); nothing is painted on the main thread. The outlines are one retained
/// raster painted on the maps' paint worker (`WorldMapPaintScheduler`) when
/// the camera settles, and at a lower scale during a gesture; a raised block
/// is painted there on demand and kept only for the hovered and home sectors.
/// The clouds are one image built there when the held sectors change (the
/// first with the data, on the loader queue), and their dissolve is played
/// by Core Animation from mask frames built with it.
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

    /// An assignment dot: its pin's world point, and what its label plate
    /// reads (the assignment's code, title and progress).
    struct Dot: Equatable {
        let id: UUID
        let sector: Int
        let point: CGPoint
        let cleared: Bool
        let created: Date
        var code = ""
        var title = ""
        var progress: Double = 0
    }

    /// An operation tag of the open assignment (the demo's `fillNode`): its
    /// stored world point, its code (`QR-1`), its status and its badge (the
    /// demo's `opBadge`: none, the progress, overdue, cleared on time or late).
    struct Tag: Equatable {
        enum Badge: Equatable { case none, progress(Double), overdue, onTime, late }
        let id: UUID
        let point: CGPoint
        let label: String
        let status: MapOperationAssignments.OperationStatus
        let badge: Badge
        /// The operation that must clear first (`MapOperationAssignments.predecessor`): the route joins them.
        var previous: UUID? = nil
    }

    /// A pin (an assignment, by its ID) or an operation tag (an operation) in the country levels.
    enum Mark: Hashable { case pin(UUID), tag(UUID) }

    /// How a press on the map ended (`endDrag`): a click on the map, a click
    /// on a pin or tag, or a pin or tag dragged to a stored world point.
    enum Release: Equatable {
        case click(CGPoint)
        case markClick(Mark)
        case markMoved(Mark, to: CGPoint)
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
        /// The open country (the country view) and, inside it, the open
        /// assignment: the canvas owns both levels, so each model carries them.
        var country: Int?
        var assignment: UUID?
        /// The open country's assignments' operation spots (stored world
        /// points), which its framing takes in.
        var countrySpots: [CGPoint] = []
        /// The progress cycle (the coordinate tag reads it as a year).
        var cycle = 1
        /// The open assignment's operation tags (the assignment level), and the
        /// one whose operation panel is open (it shows the corner marks).
        var tags: [Tag] = []
        var selectedTag: UUID?
        /// The store takes edits (not read-only, not archiving): pins and tags can be dragged.
        var editable = false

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
    /// The camera came to rest (`endGesture`: a drag's or a gesture's end,
    /// a zoom step, a placed camera, a fly-to's landing).
    var onCameraSettled: (() -> Void)?
    /// The small emblem set landed (`smallEmblem`), once per paint.
    var onSmallEmblems: (() -> Void)?
    /// The saved held sector IDs while the surface has no model yet (nil
    /// while the file is still being read): the loader builds the first
    /// clouds for them, so they need no second build when the model comes.
    var heldSectors: () -> [String]? = { nil }
    private(set) var camera = TerraCamera.overview
    private(set) var data: TerraSurfaceData?
    private(set) var model = Model()
    private(set) var hovered: Int?
    /// The pointer's last surface point on the map (nil off it), hit-tested again when a fly-to lands.
    private var pointer: CGPoint?
    private(set) var isActive = false
    var isDragging: Bool { drag != nil || markDrag != nil }
    var isFlying: Bool { (flight?.ends ?? 0) > CACurrentMediaTime() }
    var pulseAnimationCount: Int { WorldMapPinMarker.pulseCount(in: pinPlane) }
    /// The loops the surface last started (rings and dots), whether or not a
    /// layer tree outside a window kept them.
    private(set) var pulsingMarks = 0
    /// Settled: the outlines painted for the camera (the country view paints
    /// none: its art landed instead) and no clouds on their way.
    var isRasterSettledForVerification: Bool {
        (model.country == nil ? outlineSettled : countryJob == nil && countryArt != nil && countryArtInstalling == nil) && !fog.isBuilding && markJob == nil
    }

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
    /// The pickable sectors' dashed outlines, over the clouds.
    private let pickOutlines = HUDLayer.plain("terra.outlines.pick")
    private let fog: TerraFogLayer
    /// The model has been set once (until then the first field is the saved
    /// sectors' or the all-cloud one).
    private var modelSeen = false
    /// The installed field was built before the model was known: the first
    /// change from it lands without a dissolve.
    private var fogPlaceholder = false
    private let places = HUDLayer.plain("terra.geography")
    private let scan = HUDLayer.gradient("terra.scan")
    /// The country view (DESIGN §2 item 2): the mist (one picture over the
    /// fog grid with the country's clearing), the decoration and the slab,
    /// painted per country on the paint worker.
    private let mist = HUDLayer.plain("terra.mist")
    private let decoration = HUDLayer.plain("terra.decoration")
    private let slab = HUDLayer.plain("terra.slab")
    /// The open country's limits for the camera.
    private var countryLimit: TerraProjection.CountryLimit?
    private let countryCache = TerraCountryCache()
    /// The art shown, the job on the paint worker, and whether the home country was prepared ahead.
    private var countryArt: TerraCountryArt?
    private var countryJob: (key: TerraCountryArt.Key, cancellation: WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation)?
    /// The art whose decoration and slab are still on their way to the layers (`installCountryArt`).
    private var countryArtInstalling: TerraCountryArt.Key?
    /// Counts the leaves from a country: the faded art's release belongs to the last one.
    private var countryLeave = 0
    private var homeCountryPrepared = false
    /// The coordinate tag of the open country (country level only).
    private var coordinate: (sector: Int, title: String, mark: CALayer)?
    /// The well behind the map (`setWell`); the country view shows the light one.
    private var well: CGColor?
    private static let countryKey = "terra.country"
    /// A raised block's fade in or out.
    static let blockFadeKey = "terra.block.fade"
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
    /// The tallest and the widest label (box px at their zoom-1 size), for the cover boxes' reach.
    private var tallestLabel: CGFloat = 0, widestLabel: CGFloat = 0
    private var geographyLabels: [Place] = []
    private var player: (mark: CALayer, marker: CALayer, rings: [CAShapeLayer])?
    private var dots: [UUID: DotMark] = [:]
    private var shownDots: Set<UUID> = []
    /// The open assignment's operation tags, and the assignment they were shown for (its tags pop in when it opens).
    private var tags: [UUID: TerraOperationTag] = [:]
    private var tagsShownFor: UUID?
    /// The open assignment's route between its tags (world units, under the pin plane).
    private let route = TerraRoute()
    /// The pin or tag under the pointer: it grows (a pin also glows, `updatePulses`).
    private var hoveredMark: Mark?
    /// A pin or tag held by a press in the country levels: its sector, the
    /// stored point it started from, the press's reduced world point and
    /// surface point, the offset the clearing let it reach last, and whether
    /// it moved or cut a fly-to short.
    private var markDrag: (mark: Mark, sector: Int, origin: CGPoint, press: CGPoint, start: CGPoint, accepted: CGVector, moved: Bool,
                           cutFlight: Bool)?

    /// An assignment dot's layers: the mark (the pin plane's transform), the
    /// body (it pops in and grows on hover), the marker and the label plate,
    /// whose picture is painted on the paint worker while the dot is shown:
    /// the look it wants (nil while hidden), the look painted and its rect.
    private final class DotMark {
        let mark: CALayer
        let body: CALayer
        let marker: CALayer
        let plate: CALayer
        var cleared: Bool
        var wanted: TerraPinPlate.Look?
        var painted: TerraPinPlate.Look?
        var plateRect: CGRect = .zero

        init(mark: CALayer, body: CALayer, marker: CALayer, plate: CALayer, cleared: Bool) {
            self.mark = mark; self.body = body; self.marker = marker; self.plate = plate; self.cleared = cleared
        }
    }
    /// The job painting the shown plates' and the tags' pictures (at most one
    /// runs; a change waits for it), and the pins whose plates it paints.
    private var markJob: WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation?
    private var markJobPlates: Set<UUID> = []
    /// The small emblem set (`MapOperationMetric.Emblem.smallSide`): each
    /// sector's label emblem, white and dark, painted once per data and
    /// backing scale in the mark job, let go with the labels' pictures.
    private var smallEmblems: [TerraLabelEmblem.Look: CGImage] = [:]
    private var smallEmblemsLanding = false
    /// What covers the names (surface px): the header band, a pick banner and the focus bar (`setCovers`).
    private var covers: [CGRect] = []
    /// The text over the map without a backing (surface px): the LOCATION
    /// block and the empty list's line. A label or a ground name whose box
    /// meets one fades out as under the header (`setCoverBoxes`).
    private var coverBoxes: [CGRect] = []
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
    /// began, the tilt's share it untilts or tilts from and to (1 tilted, 0
    /// the country view's flat camera), and when it began and ends (media
    /// time). The camera holds its landing.
    private var flight: (start: CGAffineTransform, tilt: (from: CGFloat, to: CGFloat), begins: CFTimeInterval, ends: CFTimeInterval)?
    /// The fly-to whose landing settles the labels and blocks (a newer flight,
    /// a gesture taking over or a deactivation moves it on).
    private var flightToken = 0
    /// Leaving a country, the labels' host fades in from nothing: the names'
    /// scale keyframes and cover fades of the fly-out are added on the next
    /// run-loop turn, on the flight's clock, so the leaving event stays light.
    private var labelFlightWaits = false
    /// While those wait (set from the leaving event to the next turn): a
    /// cover change meanwhile is timed there, once, instead of at once too;
    /// true when names were built meanwhile (`coverFlight`'s `fresh`).
    private var waitingCoverFlight: Bool?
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
    private var pulseKey: (dots: Set<UUID>, running: Bool, player: Bool, selected: UUID?)?

    /// A geography name on the ground and the magnification it was drawn at.
    private struct Place {
        let text: HUDTextLayer
        /// Its text's far and near edges (world y) and its left and right
        /// edges (world x), for `coverReach`.
        let farEdge: CGFloat
        let nearEdge: CGFloat
        let left: CGFloat
        let right: CGFloat
        var magnification: CGFloat = 0
        /// The header, a pick banner or a cover box covers it (`updateCover`).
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

    /// The cached data, confined to `WorldMapSurface.loaderQueue`: the Terra
    /// data (sector geometry, fog noise and emblem masks), the full relief,
    /// and the quarter-size relief shown until the full one is decoded (then
    /// dropped).
    private static var cachedData: Result<TerraSurfaceData, Error>?
    private static var cachedRelief: CGImage?
    private static var cachedPreview: Result<CGImage, Error>?

    /// Drops the decoded reliefs and the Terra data (sector geometry, fog
    /// noise and emblem masks). Only on
    /// `WorldMapSurface.loaderQueue` (`WorldMapSurface.releaseSharedData`).
    static func releaseCachedData() {
        dispatchPrecondition(condition: .onQueue(WorldMapSurface.loaderQueue))
        cachedData = nil; cachedRelief = nil; cachedPreview = nil
    }

    /// `fogCache`: where the built clouds are kept between opens (the app's
    /// `WorldMap/` folder; tests and previews pass their own, or none).
    init(env: HUDDesignEnvironment, accent: CGColor, data: TerraSurfaceData? = nil, relief image: CGImage? = nil, loadsData: Bool = true,
         fogCache: TerraFogCache? = nil, ambient: @escaping () -> Bool) {
        self.env = env; self.accent = accent; self.loadsData = loadsData; self.ambient = ambient
        fog = TerraFogLayer(cache: fogCache)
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
            for tilted in tiltedLayers {
                tilted.bounds = layer.bounds
                tilted.anchorPoint = CGPoint(x: TerraProjection.tiltOrigin.x / side, y: TerraProjection.tiltOrigin.y / side)
                // The pivot in the host's own coordinates (whose bounds are the square).
                tilted.position = TerraProjection.tiltOrigin
                tilted.transform = TerraProjection.tiltTransform()
            }
            labelTilt.name = "terra.labels"; pinTilt.name = "terra.pins"
            world.anchorPoint = .zero; world.position = .zero
            relief.anchorPoint = .zero; relief.contentsGravity = .resize
            relief.minificationFilter = .trilinear; relief.magnificationFilter = .linear
            for raster in [outlines, pickOutlines, mist, decoration, slab] {
                raster.anchorPoint = .zero; raster.contentsGravity = .resize
                raster.minificationFilter = .linear; raster.magnificationFilter = .linear
            }
            mist.opacity = 0; decoration.opacity = 0
            scan.isHidden = true
            // The demo's order: relief, held sectors, clouds, the country
            // view's mist and decoration, then the pick outlines and blocks,
            // the slab, the scan line and the ground's names over them.
            [relief, outlines, fog.layer, mist, decoration, pickOutlines, slab, route.layer, scan, places].forEach(world.addSublayer)
            ground.addSublayer(world)
            for (plane, tilted, name) in [(labelPlane, labelTilt, "terra.labelPlane"), (pinPlane, pinTilt, "terra.pinPlane")] {
                plane.name = name; plane.anchorPoint = .zero; plane.position = .zero
                tilted.addSublayer(plane)
            }
            for (host, tilted) in zip(hosts, tiltedLayers) { host.addSublayer(tilted) }
            scrim.contentsGravity = .resize; scrim.isHidden = true
            cover.frame = layer.bounds; cover.isHidden = true
            (hosts + [scrim, cover]).forEach(layer.addSublayer)
        }
        painter.hasData = { [unowned self] in self.data != nil }
        painter.needsPaint = { [unowned self] in self.outlineNeedsPaint }
        painter.prepare = { [unowned self] job in self.prepareOutlines(job) }
        painter.install = { [unowned self] frame, job in self.install(frame, job: job) }
        fog.canAnimate = { [unowned self] in self.isActive && !self.env.reducesMotion }
        // Injected data lands before any model: the all-cloud field, not cached.
        if let data { install(data, relief: image, fog: TerraFogLayer.prepare(held: nil, data: data, cache: fogCache)) }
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
        // The small emblem set is painted again for it with the labels' emblems.
        smallEmblems = [:]
        // The open country's art, the pins' plates and the tags are painted again for the new backing scale.
        if let country = model.country { showCountryArt(country) }
        if let data { HUDMotion.perform { updateDots(); updateTags(data) } }
    }

    func setAccent(_ value: CGColor) {
        guard value != accent else { return }
        accent = value
        if let data { updateRoute(data) }
        if model.pick != nil { painter.invalidate(); refreshBlocks() }
        updateLabels()
    }

    /// The well behind the map (`WorldMapCanvas.well`). The surface keeps it,
    /// so a page rebuilt after a level change keeps the country view's light
    /// well (`MapOperationPalette.countryWell`) while a country is open.
    func setWell(_ value: CGColor) {
        well = value
        guard layer.animation(forKey: Self.countryKey) == nil else { return }
        HUDMotion.perform { layer.backgroundColor = model.country == nil ? value : MapOperationPalette.countryWell }
    }

    /// The header veil (`WorldMapSurface.headerScrim`'s image, at Terra's
    /// strength), over the labels and pins as the demo's horizon covers its
    /// marks, and the covers (`setCovers`).
    func setHeaderScrim(_ image: CGImage?, frame: CGRect, covering: [CGRect]) {
        HUDMotion.perform { scrim.frame = frame; scrim.contents = image; scrim.isHidden = image == nil }
        setCovers(covering)
    }

    /// What covers the names from the top (surface px): the header band, a
    /// pick banner and the focus bar. A name they cover fades out
    /// (`updateCover`), so none reads through them or is cut by their edge.
    /// A page's rebuild hands the same covers again and changes no name (nor
    /// a fly-to's fades).
    func setCovers(_ covering: [CGRect]) {
        guard covering != covers else { return }
        covers = covering
        HUDMotion.perform { updateCover() }
    }

    /// The LOCATION block's and the empty list's line's boxes (surface px;
    /// none while they are hidden). A label (its emblem, name and chips) or
    /// a ground name whose box meets one fades out as under the header, and
    /// back in once the box moves away or hides, so neither the text nor
    /// the names under it read through each other. The dots still draw over
    /// both. Unchanged boxes change no name.
    func setCoverBoxes(_ boxes: [CGRect]) {
        guard boxes != coverBoxes else { return }
        coverBoxes = boxes
        HUDMotion.perform { updateCover() }
    }

    /// Starts the one-time data load before input is enabled. Shown again
    /// after `releaseImages`, the relief comes back and the text is drawn for the camera.
    func prepareForPresentation() {
        endHeldIntro()
        if fade.contents == nil { HUDMotion.perform { fade.contents = HUDCentreBackdrop.mask } }
        if imagesReleased {
            imagesReleased = false
            HUDMotion.perform { relief.contents = reliefImage; fog.restoreContents(); forEachText { $0.setNeedsDisplay() }; renderLabels() }
        }
        requestData()
    }

    /// The labels are drawn for the camera again: a fly-to or a gesture that
    /// the deactivation cut short never reached its settle. An open country's
    /// art that landed while inactive (cached only) is installed, and one a
    /// working-set release cancelled is asked for again.
    func activate() {
        endHeldIntro()
        guard !isActive else { return }
        isActive = true
        painter.activate()
        HUDMotion.perform { updatePulses(); renderLabels(); updateCover() }
        refreshBlocks()
        requestMarkPictures()
        if let country = model.country, !imagesReleased { showCountryArt(country) }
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
        // Pictures still on their way are asked for again when shown.
        markJob?.cancel(); markJob = nil; markJobPlates = []
        flightToken += 1; flight = nil
        if cancelDrag() { endGesture() }
        pointer = nil
        setHoveredMark(nil)
        setHovered(nil)
        // A dissolve still playing ends at its end state; a fog job still
        // running lands without one (`TerraFogLayer.canAnimate`).
        fog.endDissolve()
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
            layer.removeAnimation(forKey: Self.countryKey)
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
    /// the layers let go of the relief, the clouds, the outline raster, the
    /// raised blocks, the text's glyph buffers, the pins' plates, the labels'
    /// emblem pictures and the country view's art. The relief and the clouds
    /// come back from the images the surface keeps (the loader's cache holds
    /// the relief until the HUD closes), the text is drawn again when the map
    /// is shown, and the rest is painted again on the paint worker when it is
    /// shown and active.
    func releaseImages() {
        endHeldIntro()
        guard !isActive, !imagesReleased else { return }
        imagesReleased = true
        blockJob?.cancellation.cancel(); blockRequests = [:]
        fog.releaseContents()
        releaseCountryArt(keepingShown: false)
        HUDMotion.perform {
            relief.contents = nil; outlines.contents = nil; pickOutlines.contents = nil
            blocks.values.forEach { $0.layer.removeFromSuperlayer() }
            forEachText { $0.contents = nil }
        }
        // The pins' plates are painted again when shown.
        for dot in dots.values where dot.painted != nil {
            HUDMotion.perform { dot.plate.contents = nil }
            dot.painted = nil; dot.plateRect = .zero
        }
        // Drawn again at the camera's scale when shown (`renderLabels`), the emblems painted again.
        HUDMotion.perform { labels.forEach { $0.emblem.contents = nil } }
        for label in labels { label.magnification = 0; label.paintedEmblem = nil }
        smallEmblems = [:]
        for index in geographyLabels.indices { geographyLabels[index].magnification = 0 }
        blocks = [:]
        outlineFrame = nil; outlineRevision = -1
    }

    /// The data, the relief and the first clouds, on the loader queue: the
    /// field for the held sectors the model shows now, or before the canvas
    /// has set one the saved sectors (`heldSectors`), read from the disk
    /// cache or built, so the relief never shows locked land uncovered. With
    /// neither (the file still being read) it is the all-cloud field, which
    /// is not cached.
    private func requestData() {
        guard data == nil, !dataRequested, loadsData else { return }
        dataRequested = true
        let modelHeld = modelSeen ? model.held : nil, saved = modelSeen ? nil : heldSectors(), cache = fog.cache
        WorldMapSurface.loaderQueue.async { [weak self] in
            if Self.cachedData == nil { Self.cachedData = Result { try TerraSurfaceData.load() } }
            let full = Self.cachedRelief
            let loaded = Self.cachedData!.flatMap { data -> Result<(TerraSurfaceData, CGImage), Error> in
                if let full { return .success((data, full)) }
                if Self.cachedPreview == nil { Self.cachedPreview = Result { try TerraRelief.loadPreview(worldSize: data.map.worldSize) } }
                return Self.cachedPreview!.map { (data, $0) }
            }.map { ($0.0, $0.1, TerraFogLayer.prepare(held: modelHeld ?? saved.map($0.0.map.heldMask(of:)), data: $0.0, cache: cache)) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch loaded {
                case .success(let (data, relief, fog)):
                    self.install(data, relief: relief, fog: fog)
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
                self.installFullRelief(image)
            }
        }
    }

    /// The full relief landed (`requestFullRelief`; tests call it with
    /// their own image). A slab painted from the quarter relief is painted
    /// again from the full one: the open country's at once, the home
    /// country's ahead, so opening it still paints nothing.
    func installFullRelief(_ image: CGImage) {
        reliefImage = image
        // Behind the other map the layer waits for the next show.
        if !imagesReleased { HUDMotion.perform { relief.contents = image } }
        if let country = model.country {
            showCountryArt(country)
        } else if homeCountryPrepared {
            homeCountryPrepared = false
            prepareHomeCountry()
        }
    }

    /// The loader's result, on the main thread (`requestData`; the
    /// performance harness times this step). The first clouds land in the
    /// relief's transaction.
    func install(_ data: TerraSurfaceData, relief image: CGImage?, fog field: TerraFogLayer.Prepared) {
        self.data = data
        reliefImage = image
        fogPlaceholder = !modelSeen || field.held != model.held
        // The names are built and covered for the camera the map opens at.
        camera = TerraProjection.constrained(camera, bounds: data.bounds, country: countryLimit)
        HUDMotion.perform {
            world.bounds = CGRect(origin: .zero, size: data.map.worldSize)
            relief.frame = world.bounds
            mist.frame = data.fog.worldRect
            // Behind the other map the layers wait for the next show.
            if imagesReleased { fog.releaseContents() }
            relief.contents = imagesReleased ? nil : image
            fog.install(field, noise: data.fog)
            places.frame = world.bounds
            buildNames(data)
        }
        applyCamera(animated: false, interacting: false)
        if modelSeen { updateFog(data) }
        onData?(data)
        painter.invalidate()
        playIntroBuild()
    }

    // MARK: Model

    /// The open operation panel's tag shows its corner marks; nothing else changes.
    func setSelectedTag(_ id: UUID?) {
        guard model.selectedTag != id else { return }
        model.selectedTag = id
        for (tagID, tag) in tags { tag.setSelected(tagID == id) }
    }

    func setModel(_ next: Model) {
        let previous = model
        model = next
        modelSeen = true
        guard let data else { return }
        updateFog(data)
        // The app's language changed while the HUD was open (its Settings):
        // the names are drawn again in it (the page's rebuild brings the model).
        // The pins' plates are painted in it again too.
        if namesLanguage != L10n.resolvedLanguage { dotsBasis = nil; HUDMotion.perform { buildNames(data) } }
        if previous.held != next.held || previous.pickable != next.pickable || previous.pick != next.pick || previous.overdue != next.overdue {
            painter.invalidate()
        }
        if previous.country != next.country {
            updateCountry(leaving: previous.country, data: data)
        } else if previous.assignment != next.assignment, cancelDrag() {
            // A press held across the level change (Esc during a tag drag) ends, as across a country change.
            endGesture()
        }
        HUDMotion.perform {
            updateLabels()
            updatePlayer()
            // The hover and the camera update the dots themselves; an edit that leaves them alone (a check) skips the pass.
            if DotsBasis(next) != dotsBasis { updateDots() }
            updateTags(data)
            updateCoordinateTag(data)
        }
        refreshBlocks()
    }

    /// The clouds follow the held sectors: a change breaks them apart (or
    /// grows them back) over the changed area while the surface is active and
    /// motion is allowed; the first change from the all-cloud field, a change
    /// while hidden or inactive, and every change under Reduce Motion land at once.
    private func updateFog(_ data: TerraSurfaceData) {
        fog.setHeld(model.held, data: data, animated: !fogPlaceholder && fog.canAnimate())
        fogPlaceholder = false
    }

    // MARK: Camera

    /// Places the camera (a reopened map: its home sector). An animated move
    /// settles the labels and blocks once it lands.
    func setCamera(_ next: TerraCamera, animated: Bool = false, duration: TimeInterval = MapOperationDuration.flyTo) {
        let flies = animated && !env.reducesMotion
        if !flies { settleFlight() }
        let constrained = data.map { TerraProjection.constrained(next, bounds: $0.bounds, country: countryLimit) } ?? next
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
    /// world point drawn under it, not one under the flight's target. In the
    /// country levels, while the store takes edits, a press on a pin (the
    /// country level) or a tag (the assignment level) holds that mark instead of the camera.
    func beginDrag(at point: CGPoint) {
        let cutFlight = settleFlight()
        guard let world = TerraProjection.world(at: point, camera: camera) else {
            if cutFlight { endGesture() }
            return
        }
        if let data, let country = model.country, model.editable, let mark = mark(at: point), let origin = storedPoint(of: mark) {
            let press = TerraProjection.reduced(world, in: data.map.sectors[country])
            markDrag = (mark, country, origin, press, point, .zero, false, cutFlight)
            return
        }
        drag = (point, world, camera, false, cutFlight)
    }

    /// A camera pan, or a held pin or tag following the pointer within the
    /// clearing (`TerraClearing`): one unprojection, the clearing's tests and
    /// one layer's position per event.
    func drag(to point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        if var held = markDrag {
            guard held.moved || abs(point.x - held.start.x) + abs(point.y - held.start.y) > WorldMapSurface.dragThreshold,
                  let data, let world = TerraProjection.world(at: point, camera: camera) else { return }
            held.moved = true
            let sector = data.map.sectors[held.sector], reduced = TerraProjection.reduced(world, in: sector)
            held.accepted = TerraClearing.clamp(origin: held.origin, desired: CGVector(dx: reduced.x - held.press.x, dy: reduced.y - held.press.y),
                                                sector: held.sector, map: data.map)
            markDrag = held
            let stored = CGPoint(x: held.origin.x + held.accepted.dx, y: held.origin.y + held.accepted.dy)
            if let layer = markLayer(held.mark) { HUDMotion.perform { layer.position = TerraProjection.enlarged(stored, in: sector) } }
            // A tag's route lines follow it.
            if case .tag = held.mark { updateRoute(sector: sector) }
            return
        }
        guard var current = drag else { return }
        guard current.moved || abs(point.x - current.start.x) + abs(point.y - current.start.y) > WorldMapSurface.dragThreshold else { return }
        current.moved = true; drag = current
        guard let moved = TerraProjection.camera(keeping: current.world, at: point, zoom: current.camera.zoom, flat: current.camera.isFlat) else { return }
        move(to: moved)
    }

    /// Ends a press: a click on the map (its start point), a click on a pin
    /// or tag, a pin or tag moved (its new stored world point, which the
    /// canvas saves), or nil for a pan. A press that cut a fly-to short
    /// settles the camera where it stopped.
    @discardableResult func endDrag() -> Release? {
        if let held = markDrag {
            markDrag = nil
            if held.cutFlight { endGesture() }
            guard held.moved else { return .markClick(held.mark) }
            return .markMoved(held.mark, to: CGPoint(x: held.origin.x + held.accepted.dx, y: held.origin.y + held.accepted.dy))
        }
        guard let current = drag else { return nil }
        drag = nil
        if current.moved || current.cutFlight { endGesture() }
        return current.moved ? nil : .click(current.start)
    }

    /// Drops a press without settling, so nothing is painted while input is
    /// suspended; a held pin or tag goes back to its spot and nothing is
    /// saved. Returns whether the camera moved (or a fly-to was cut short) and needs `endGesture`.
    @discardableResult func cancelDrag() -> Bool {
        if let held = markDrag {
            markDrag = nil
            placeMark(held.mark)
            return held.cutFlight
        }
        guard let current = drag else { return false }
        drag = nil
        return current.moved || current.cutFlight
    }

    /// Keeps the world point under `point` in place.
    func zoom(at point: CGPoint, factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        settleFlight()
        let anchor = TerraProjection.world(at: point, camera: camera) ?? camera.center
        let range = TerraProjection.zoomRange(country: countryLimit)
        let zoom = min(range.upperBound, max(range.lowerBound, camera.zoom * factor))
        guard let next = TerraProjection.camera(keeping: anchor, at: point, zoom: zoom, flat: camera.isFlat) else { return }
        move(to: next)
    }

    /// Arrow keys: the ground moves by `delta` surface px at the disc centre.
    func pan(by delta: CGPoint) {
        settleFlight()
        let k = TerraProjection.scale(camera.zoom)
        move(to: TerraCamera(center: CGPoint(x: camera.center.x - delta.x / k, y: camera.center.y - delta.y / k), zoom: camera.zoom, isFlat: camera.isFlat))
    }

    private func move(to next: TerraCamera) {
        let constrained = data.map { TerraProjection.constrained(next, bounds: $0.bounds, country: countryLimit) } ?? next
        guard constrained != camera else { return }
        camera = constrained
        applyCamera(animated: false, interacting: true)
    }

    /// The camera came to rest: one sharp outline image and sharp labels.
    func endGesture() {
        painter.finishGesture(exact: !outlineIsExact)
        route.setScale(routeScale)
        settleMarks()
        onCameraSettled?()
    }

    /// Labels and blocks for the camera at rest (the outline raster follows
    /// through the painter's own settle; the cover already follows each camera event).
    private func settleMarks() {
        // The country view hides the labels; they are drawn again on the way out.
        if model.country == nil { HUDMotion.perform { renderLabels() } }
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
    /// A flight into or out of the country view, which also tilts, lands at
    /// its end instead (one frame's jump): a half-tilted camera has no
    /// projection to read back. Returns whether a flight was cut short (the
    /// outlines are then in the gesture's mode until the caller ends it).
    @discardableResult private func settleFlight() -> Bool {
        guard let current = flight, isFlying else { return false }
        flight = nil; flightToken += 1
        if current.tilt.from == current.tilt.to, let shown = world.presentation()?.affineTransform() {
            var read = TerraProjection.camera(showing: shown)
            read.isFlat = camera.isFlat
            camera = data.map { TerraProjection.constrained(read, bounds: $0.bounds, country: countryLimit) } ?? read
        }
        HUDMotion.perform {
            for item in [world] + planes + tiltedLayers + allMarks { item.removeAnimation(forKey: Self.flyKey) }
            holdCoverFades()
        }
        applyCamera(animated: false, interacting: true)
        return true
    }

    private static let flyKey = "terra.fly"

    private var allMarks: [CALayer] {
        labels.map(\.mark) + pinPlaneMarks
    }

    /// The marks in the pin plane: the player, the dots, the operation tags and the coordinate tag.
    private var pinPlaneMarks: [CALayer] {
        (player.map { [$0.mark] } ?? []) + dots.values.map(\.mark) + tags.values.map(\.mark) + (coordinate.map { [$0.mark] } ?? [])
    }

    /// The layers the tilt turns: the ground and the marks' two planes.
    private var tiltedLayers: [CALayer] { [ground, labelTilt, pinTilt] }

    /// The tilt's share a camera shows: 1 tilted, 0 flat.
    private static func tiltShare(_ camera: TerraCamera) -> CGFloat { camera.isFlat ? 0 : 1 }

    /// The share a transform of a tilted layer shows (a rotation about x:
    /// its angle over the tilt's; `TerraProjection.tiltTransform` backwards).
    private static func tiltShare(of transform: CATransform3D) -> CGFloat {
        CGFloat(atan2(Double(transform.m23), Double(transform.m22))) / TerraProjection.tilt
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
        let tilt = Self.tiltShare(camera)
        let startTilt = animated ? Self.tiltShare(of: (ground.presentation() ?? ground).transform) : tilt
        world.setAffineTransform(TerraProjection.worldTransform(camera))
        let plane = TerraProjection.markPlaneTransform(camera)
        planes.forEach { $0.transform = plane }
        // Into the country view the camera untilts, and tilts again on the way out.
        let tilted = TerraProjection.tiltTransform(share: tilt)
        if !CATransform3DEqualToTransform(ground.transform, tilted) { tiltedLayers.forEach { $0.transform = tilted } }
        updateMarkScales()
        if let start, let startPlane {
            let begins = CACurrentMediaTime()
            flight = (start, (from: startTilt, to: tilt), begins, begins + MapOperationDuration.resolved(duration, reduceMotion: env.reducesMotion))
            animate(world, from: CATransform3DMakeAffineTransform(start), to: CATransform3DMakeAffineTransform(world.affineTransform()))
            planes.forEach { animate($0, from: startPlane, to: plane) }
            if abs(startTilt - tilt) > Metric.Camera.tiltTolerance {
                tiltedLayers.forEach { animate($0, from: TerraProjection.tiltTransform(share: startTilt), to: tilted) }
            }
            if labelFlightWaits {
                animateMarkScales(from: start, marks: pinPlaneMarks)
                let token = flightToken
                waitingCoverFlight = false
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    let fresh = self.waitingCoverFlight ?? false
                    self.waitingCoverFlight = nil
                    // A newer camera timed the cover itself, for names built meanwhile too.
                    guard self.flightToken == token else {
                        if fresh { HUDMotion.perform { self.updateCover(animated: false) } }
                        return
                    }
                    HUDMotion.perform {
                        // A stall as long as the flight: the cover is set for its landing.
                        guard self.isFlying else { return self.updateCover(animated: false) }
                        self.animateMarkScales(from: start, marks: self.labels.map(\.mark))
                        self.coverFlight(at: self.flightProgress, fresh: fresh)
                    }
                }
            } else {
                animateMarkScales(from: start, marks: allMarks)
                coverFlight(at: 0)
            }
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
    /// their plane, and their counter-tilt the untilt, sampled
    /// `flightScaleSteps` times along the flight.
    private func animateMarkScales(from start: CGAffineTransform, marks: [CALayer]) {
        let end = TerraProjection.worldTransform(camera), tilt = flight?.tilt ?? (from: 1, to: 1)
        guard start.a != end.a || abs(tilt.from - tilt.to) > Metric.Camera.tiltTolerance else { return }
        let samples = Metric.Camera.flightScaleSteps
        let steps = (0...samples).map { index -> (zoom: CGFloat, tilt: CGFloat) in
            let progress = CGFloat(index) / CGFloat(samples)
            return (Self.flightCamera(from: start, to: end, at: progress).zoom, tilt.from + (tilt.to - tilt.from) * progress)
        }
        // The plane's scale is linear in time; its inverse is sampled, once
        // for every label and once for every pin-plane mark (they share it).
        func values(_ scale: @escaping (CGFloat) -> CGFloat) -> [NSValue] {
            steps.map { NSValue(caTransform3D: Self.markTransform(scale: scale($0.zoom) / TerraProjection.scale($0.zoom), tiltShare: $0.tilt)) }
        }
        var labelValues: [NSValue]?, pinValues: [NSValue]?
        for mark in marks where !mark.isHidden {
            let motion = CAKeyframeAnimation(keyPath: "transform")
            if mark.name == Label.markName {
                if labelValues == nil { labelValues = values(Self.labelScale) }
                motion.values = labelValues
            } else {
                if pinValues == nil { pinValues = values { _ in 1 } }
                motion.values = pinValues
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

    /// A mark's own transform: its scale, then the counter-tilt at
    /// `tiltShare` of the tilt (none on the country view's flat camera).
    static func markTransform(scale: CGFloat, tiltShare: CGFloat = 1) -> CATransform3D {
        CATransform3DConcat(CATransform3DMakeScale(scale, scale, scale), TerraProjection.tiltTransform(share: -tiltShare))
    }

    /// A pin-plane mark's transform for the camera now (dots, the player, the coordinate tag).
    private var pinTransform: CATransform3D {
        Self.markTransform(scale: 1 / TerraProjection.scale(camera.zoom), tiltShare: Self.tiltShare(camera))
    }

    private var markScaleKey: (zoom: CGFloat, flat: Bool) = (0, false)

    private func updateMarkScales() {
        guard markScaleKey.zoom != camera.zoom || markScaleKey.flat != camera.isFlat else { return }
        markScaleKey = (camera.zoom, camera.isFlat)
        let k = TerraProjection.scale(camera.zoom)
        let label = Self.markTransform(scale: Self.labelScale(camera.zoom) / k, tiltShare: Self.tiltShare(camera)), pin = pinTransform
        for item in labels where !CATransform3DEqualToTransform(item.mark.transform, label) { item.mark.transform = label }
        // Hidden dots take their scale when they are shown.
        for mark in pinPlaneMarks where !mark.isHidden && !CATransform3DEqualToTransform(mark.transform, pin) {
            mark.transform = pin
        }
    }

    // MARK: Picking

    /// The world point under a surface point, through the tilt.
    func world(at point: CGPoint) -> CGPoint? { TerraProjection.world(at: point, camera: camera) }
    func screen(_ world: CGPoint) -> CGPoint { TerraProjection.screen(world, camera: camera) }

    /// The sector a surface point belongs to: a label first (so the
    /// highlight never drops over a name; one the header, a pick banner or
    /// a cover box covers is skipped), then the country around the cell.
    /// The hovered sector's own label keeps the hover while only a cover box
    /// covers it: the LOCATION block names the hovered sector and grows with
    /// a longer name, so it may cover the label it names, which would
    /// otherwise drop the hover, shrink the block and hover it again on the
    /// next move.
    func sector(at point: CGPoint) -> Int? {
        guard let data, point.x.isFinite, point.y.isFinite else { return nil }
        var best: (sector: Int, distance: CGFloat)?
        for label in labels where !label.isCovered || (label.sector == hovered && !isCovered(nameLine(label, labelPlacement(label, camera: camera)))) {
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
    /// matches the drawn pin, or on its label plate (part of the pin, as in
    /// the demo). Only the hovered sector's few dots are shown, or the open
    /// country's. Hover keeps the dot's sector there, and a press on it does
    /// nothing in the world view, as the demo's dots above its hit layer do.
    func shownDot(at point: CGPoint) -> Dot? {
        guard !shownDots.isEmpty, point.x.isFinite, point.y.isFinite else { return nil }
        var best: (dot: Dot, distance: CGFloat)?
        for dot in model.dots where shownDots.contains(dot.id) {
            let pin = pinCircle(dot)
            let distance = hypot(point.x - pin.centre.x, point.y - pin.centre.y)
            let onPlate = dots[dot.id].map { entry -> Bool in
                let plate = entry.plateRect
                return CGRect(x: pin.centre.x + plate.minX * pin.depthScale, y: pin.centre.y + plate.minY * pin.depthScale,
                              width: plate.width * pin.depthScale, height: plate.height * pin.depthScale).contains(point)
            } ?? false
            guard distance <= pin.radius || onPlate else { continue }
            // On a plate, a pin under the pointer still wins.
            let rank = distance <= pin.radius ? distance : pin.radius + distance
            if rank < best?.distance ?? .infinity { best = (dot, rank) }
        }
        return best?.dot
    }

    /// A dot's pin on the surface: its centre, its hit radius and its anchor's depth scale.
    private func pinCircle(_ dot: Dot) -> (centre: CGPoint, radius: CGFloat, depthScale: CGFloat) {
        let projected = TerraProjection.surface(fromGround: TerraProjection.ground(shownPoint(of: dot), camera: camera), flat: camera.isFlat)
        return (projected.point, WorldMapSurface.pinHitRadius(dot.cleared ? .green : .yellow) * Metric.pinScale * projected.depthScale,
                projected.depthScale)
    }

    /// Where a dot stands: at its enlarged spot in its open country.
    private func shownPoint(of dot: Dot) -> CGPoint {
        guard model.country == dot.sector, let data, data.map.sectors.indices.contains(dot.sector) else { return dot.point }
        return TerraProjection.enlarged(dot.point, in: data.map.sectors[dot.sector])
    }

    /// The pin (the country level) or operation tag (the assignment level)
    /// under a surface point; nil elsewhere and on the wider map.
    func mark(at point: CGPoint) -> Mark? {
        guard model.country != nil else { return nil }
        if model.assignment == nil { return shownDot(at: point).map { .pin($0.id) } }
        let flat = model.tags.reversed().first { tag in
            guard let shown = tags[tag.id] else { return false }
            let spot = TerraProjection.screen(shown.mark.position, camera: camera)
            return shown.hitBox.offsetBy(dx: spot.x, dy: spot.y).contains(point)
        }
        return flat.map { .tag($0.id) }
    }

    /// A pin's or tag's stored world point in the model.
    private func storedPoint(of mark: Mark) -> CGPoint? {
        switch mark {
        case .pin(let id): return model.dots.first { $0.id == id }?.point
        case .tag(let id): return model.tags.first { $0.id == id }?.point
        }
    }

    private func markLayer(_ mark: Mark) -> CALayer? {
        switch mark {
        case .pin(let id): return dots[id]?.mark
        case .tag(let id): return tags[id]?.mark
        }
    }

    /// A pin or tag back at its model spot (a drag cancelled).
    private func placeMark(_ mark: Mark) {
        guard let data, let country = model.country, let point = storedPoint(of: mark), let layer = markLayer(mark) else { return }
        HUDMotion.perform { layer.position = TerraProjection.enlarged(point, in: data.map.sectors[country]) }
        if case .tag = mark { updateRoute(sector: data.map.sectors[country]) }
    }

    /// The pin or tag under the pointer grows: a pin to `CountryView.pinHoverScale`
    /// with its plate nudged right, drawn over the others with the selected
    /// pin's brighter ring (`updatePulses`); a tag to `Tag.hoverScale`, its
    /// pill hopping in the country levels.
    private func setHoveredMark(_ next: Mark?) {
        guard next != hoveredMark else { return }
        let previous = hoveredMark
        hoveredMark = next
        typealias V = MapOperationMetric.CountryView
        for (mark, hovered) in [(previous, false), (next, true)] {
            switch mark {
            case .pin(let id)?:
                guard let dot = dots[id] else { continue }
                let scale = hovered ? V.pinHoverScale : 1, nudge = hovered ? V.pinLabelNudge * Metric.demoScale : 0
                HUDMotion.perform { dot.mark.zPosition = hovered ? V.pinHoverDepth : 0 }
                HUDMotion.animate(dot.body, "transform", to: CATransform3DMakeScale(scale, scale, 1), duration: HUDDuration.hover,
                                  timing: HUDEasing.snap, env: env, key: Self.hoverKey)
                HUDMotion.animate(dot.plate, "transform", to: CATransform3DMakeTranslation(nudge, 0, 0), duration: HUDDuration.hover,
                                  timing: HUDEasing.snap, env: env, key: Self.hoverKey)
            case .tag(let id)?:
                tags[id]?.setHovered(hovered, hops: model.country != nil, env: env)
            case nil:
                continue
            }
        }
        HUDMotion.perform { updatePulses() }
    }

    private static let hoverKey = "terra.mark.hover"

    /// In the country level each shown pin, for accessibility: its
    /// assignment, title and rect on the surface (its plate and pin).
    var pinTargets: [(id: UUID, title: String, rect: CGRect)] {
        guard model.country != nil, model.assignment == nil else { return [] }
        return model.dots.filter { shownDots.contains($0.id) }.compactMap { dot in
            guard let entry = dots[dot.id] else { return nil }
            let pin = pinCircle(dot), plate = entry.plateRect
            let circle = CGRect(x: pin.centre.x - pin.radius, y: pin.centre.y - pin.radius, width: 2 * pin.radius, height: 2 * pin.radius)
            return (dot.id, dot.title, circle.union(plate.offsetBy(dx: pin.centre.x, dy: pin.centre.y)))
        }
    }

    /// Fades out the names the header, a pick banner or the focus bar
    /// covers: a label whose name line, or a ground name whose projected
    /// text, reaches above a cover's bottom within its x range, so no name is cut by a cover's
    /// edge. A label's emblem, above its name, passes under a cover until
    /// its name reaches it, as the demo's header lies over its labels. A
    /// cover box (`setCoverBoxes`) hides a label whose whole box (emblem,
    /// name and chips) or a ground name whose projected text meets it.
    /// The assignment dots simply draw over the names, as in the demo.
    /// Runs on every camera event of a drag, a wheel or pinch and the arrow
    /// keys and on each change (the labels' look, the names, the covers); a
    /// name lying well below every cover and outside each box's band is
    /// clear without its own test (`coverReach`), so an event tests only the
    /// few names near a cover's edge or a box. A camera event (`flipsOnly`)
    /// compares with each name's last state and touches only the layers
    /// that flipped; the other changes
    /// compare with each layer's opacity. On a camera event a name that
    /// slides under a cover hides at once, as a fly-to's fade out ends where
    /// the name slides under (a fade would show it through the cover while it
    /// moves on), and one that comes clear fades in. During a fly-to the fades are timed along
    /// the rest of its path instead (`coverFlight`). Names just built take it
    /// at once (`animated`), and so does a name off the disc, which the
    /// disc's mask hides.
    private func updateCover(animated: Bool = true, flipsOnly: Bool = false) {
        // The country view hides the labels' host and the ground's names.
        guard model.country == nil else { return }
        if isFlying {
            if let waiting = waitingCoverFlight { waitingCoverFlight = waiting || !animated; return }
            return coverFlight(at: flightProgress, fresh: !animated)
        }
        // With no covers every name already shows (the covers' change set it), so a camera event checks none.
        if flipsOnly && covers.isEmpty && coverBoxes.isEmpty { return }
        let reach = coverReach()
        for label in labels {
            let near = label.point.y < reach.label || reach.boxLabels.contains { $0.y.contains(label.point.y) && $0.x.contains(label.point.x) }
            let covered = near && isCovered(label, at: camera)
            guard !flipsOnly || covered != label.isCovered else { continue }
            label.isCovered = covered
            let fades = animated && !(flipsOnly && covered) && TerraProjection.reachesDisc(labelBox(label))
            setCovered(label.mark, covered, animated: fades)
        }
        for index in geographyLabels.indices {
            let place = geographyLabels[index]
            let near = place.farEdge < reach.place || reach.boxPlaces.contains {
                place.nearEdge > $0.y.lowerBound && place.farEdge < $0.y.upperBound && place.right > $0.x.lowerBound && place.left < $0.x.upperBound
            }
            let covered = near && isCovered(place, at: camera)
            guard !flipsOnly || covered != place.isCovered else { continue }
            geographyLabels[index].isCovered = covered
            let fades = animated && !(flipsOnly && covered) && TerraProjection.reachesDisc(groundName(place, at: camera))
            setCovered(place.text, covered, animated: fades)
        }
    }

    /// The world y at and below which a name cannot reach a cover at the
    /// camera: for a label's point, and for a ground name's far edge
    /// (`infinity` tests every name; `-infinity` none). A surface y depends
    /// on the ground y alone and grows with it, so a ground name whose far
    /// edge lies below the lowest cover's bottom is clear, and so is a label
    /// whose point lies below it by more than the tallest name line at the
    /// disc's nearest magnification (`nearDepthScale`; a point below the
    /// disc lies far lower than any name is tall). For each cover box, the
    /// world rows and columns a label's point must lie in to meet it (below
    /// the box's top, above its bottom by less than the tallest label, and
    /// within half the widest label of its sides), and those a ground name's
    /// text must overlap (an edge above the horizon lies beyond every name).
    /// A surface x at one ground row maps linearly to a world x (the tilt
    /// turns about the x axis), so the box's corners bound its columns, and
    /// a label's half width on the ground does not depend on its depth.
    private func coverReach() -> (label: CGFloat, place: CGFloat, boxLabels: [CoverBand], boxPlaces: [CoverBand]) {
        let side = TerraProjection.side, scale = Self.labelScale(camera.zoom), tallest = scale * TerraProjection.nearDepthScale
        func worldY(_ y: CGFloat) -> CGFloat { TerraProjection.world(at: CGPoint(x: side / 2, y: y), camera: camera)?.y ?? .infinity }
        func edge(_ y: CGFloat) -> CGFloat { TerraProjection.world(at: CGPoint(x: side / 2, y: y), camera: camera)?.y ?? -.infinity }
        func band(_ box: CGRect, bottom: CGFloat, reach: CGFloat) -> CoverBand {
            let a = edge(box.minY), b = edge(bottom)
            let corners = [box.minX, box.maxX].flatMap { x in [box.minY, bottom].map { TerraProjection.world(at: CGPoint(x: x, y: $0), camera: camera)?.x } }
            let xs = corners.compactMap { $0 }
            let columns = xs.count == corners.count ? (xs.min()! - reach)..<(xs.max()! + reach) : -.infinity..<CGFloat.infinity
            return CoverBand(y: min(a, b)..<max(a, b), x: columns)
        }
        let halfWidest = widestLabel / 2 * scale / TerraProjection.scale(camera.zoom)
        let boxLabels = coverBoxes.map { band($0, bottom: $0.maxY + tallestLabel * tallest, reach: halfWidest) }
        let boxPlaces = coverBoxes.map { band($0, bottom: $0.maxY, reach: 0) }
        guard let lowest = covers.map(\.maxY).max() else { return (-.infinity, -.infinity, boxLabels, boxPlaces) }
        return (worldY(lowest + tallestNameLine * tallest), worldY(lowest), boxLabels, boxPlaces)
    }

    /// The world rows and columns where a name may meet a cover box (`coverReach`).
    private struct CoverBand {
        let y: Range<CGFloat>
        let x: Range<CGFloat>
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
    /// stays below every cover and clear of each cover box's rows keeps no
    /// track, and one that stays above the disc, where its mask hides it,
    /// takes the landing's state at once.
    private func coverFlight(at progress: CGFloat, fresh: Bool = false) {
        guard let flight, model.country == nil else { return }
        let end = TerraProjection.worldTransform(camera), steps = Metric.Camera.flightScaleSteps
        let samples = (0...steps).map { progress + (1 - progress) * CGFloat($0) / CGFloat(steps) }
        let cameras = samples.map { Self.flightCamera(from: flight.start, to: end, at: $0) }
        let lowestCover = covers.map(\.maxY).max() ?? -.infinity
        let discTop = TerraProjection.groundCentre.y - HUDCentreBackdrop.radius
        func track(_ item: CALayer, span: FlightSpan, _ covered: (TerraCamera) -> Bool) -> Bool {
            if span.top >= lowestCover,
               !coverBoxes.contains(where: { span.bottom > $0.minY && span.boxTop < $0.maxY && span.right > $0.minX && span.left < $0.maxX }) {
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

    /// The least surface y a label's name line and its whole box reach, and
    /// the greatest its box's bottom (its anchor) reaches, while the camera
    /// moves in a straight line of the world layer's transform from `a` to
    /// `b` (a fly-to's path): a ground point's ground y is linear along it,
    /// so its surface y and the tilt's depth scale are monotonic and the zoom
    /// too; the anchor's highest point less the line's (or the box's) height
    /// at the largest scale bounds the top. Its sides (`columns`) bound where
    /// the box can meet a cover box. NaN (behind the eye) compares as neither
    /// clear nor above.
    private func span(of label: Label, from a: TerraCamera, to b: TerraCamera) -> FlightSpan {
        let g = TerraProjection.ground(label.point, camera: a), h = TerraProjection.ground(label.point, camera: b)
        let p = TerraProjection.surface(fromGround: g), q = TerraProjection.surface(fromGround: h)
        guard !p.point.y.isNaN, !q.point.y.isNaN else { return FlightSpan(top: .nan, boxTop: .nan, bottom: .nan, left: .nan, right: .nan) }
        let scale = Self.labelScale(max(a.zoom, b.zoom)) * max(p.depthScale, q.depthScale), highest = min(p.point.y, q.point.y)
        let sides = Self.columns(ground: [g.x, h.x], depthScales: [p.depthScale, q.depthScale]), half = label.size.width / 2 * scale
        return FlightSpan(top: highest - (label.size.height - label.text.lineFrame.minY) * scale, boxTop: highest - label.size.height * scale,
                          bottom: max(p.point.y, q.point.y), left: sides.left - half, right: sides.right + half)
    }

    /// The same for a ground name: the surface y of its far and near edges (a
    /// surface y depends on the ground y alone) at either end and the sides
    /// its corners reach; its text is its box.
    private func span(of place: Place, from a: TerraCamera, to b: TerraCamera) -> FlightSpan {
        let frame = place.text.frame
        let rows = [a, b].flatMap { camera in [frame.minY, frame.maxY].map { TerraProjection.surface(fromGround: TerraProjection.ground(CGPoint(x: frame.midX, y: $0), camera: camera), flat: camera.isFlat) } }
        guard !rows.contains(where: { $0.point.y.isNaN }) else { return FlightSpan(top: .nan, boxTop: .nan, bottom: .nan, left: .nan, right: .nan) }
        let far = [rows[0].point.y, rows[2].point.y], near = [rows[1].point.y, rows[3].point.y]
        let ground = [a, b].flatMap { camera in [frame.minX, frame.maxX].map { TerraProjection.ground(CGPoint(x: $0, y: frame.minY), camera: camera).x } }
        let sides = Self.columns(ground: ground, depthScales: rows.map(\.depthScale))
        let top = min(far[0], far[1])
        return FlightSpan(top: top, boxTop: top, bottom: max(near[0], near[1]), left: sides.left, right: sides.right)
    }

    /// What a name reaches along a fly-to (`span`): surface px.
    private struct FlightSpan {
        let top: CGFloat, boxTop: CGFloat, bottom: CGFloat, left: CGFloat, right: CGFloat
    }

    /// The surface x range of ground points whose ground x lies within
    /// `ground` and whose depth scale within `depthScales`: a surface x is
    /// the perspective origin's plus the ground x's offset from it times the
    /// depth scale (the tilt turns about the x axis), so the range's ends are
    /// products of the ends.
    private static func columns(ground: [CGFloat], depthScales: [CGFloat]) -> (left: CGFloat, right: CGFloat) {
        let o = TerraProjection.perspectiveOrigin.x
        let low = ground.min()! - o, high = ground.max()! - o, near = depthScales.max()!, far = depthScales.min()!
        let products = [low * near, low * far, high * near, high * far]
        return (o + products.min()!, o + products.max()!)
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

    /// Whether a cover hides a label at `camera` (`nameLine`), or a cover
    /// box meets its whole box.
    private func isCovered(_ label: Label, at camera: TerraCamera) -> Bool {
        guard !covers.isEmpty || !coverBoxes.isEmpty else { return false }
        let shown = labelPlacement(label, camera: camera)
        return isCovered(nameLine(label, shown)) || coverBoxes.contains { $0.intersects(shown.box) }
    }

    /// Whether a cover hides a ground name at `camera` (`groundName`), or a
    /// cover box meets it.
    private func isCovered(_ place: Place, at camera: TerraCamera) -> Bool {
        guard !covers.isEmpty || !coverBoxes.isEmpty else { return false }
        let name = groundName(place, at: camera)
        return isCovered(name) || coverBoxes.contains { $0.intersects(name) }
    }

    /// A label's name line on the surface, at the label's on-screen scale.
    private func nameLine(_ label: Label, _ shown: (box: CGRect, scale: CGFloat)) -> CGRect {
        surfaceRect(label.text.lineFrame, shown)
    }

    /// A rect in a label (box px at its zoom-1 size) on the surface, where
    /// the label is `shown`.
    private func surfaceRect(_ part: CGRect, _ shown: (box: CGRect, scale: CGFloat)) -> CGRect {
        CGRect(x: shown.box.minX + part.minX * shown.scale, y: shown.box.minY + part.minY * shown.scale,
               width: part.width * shown.scale, height: part.height * shown.scale)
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
    /// range (the header band reaches the surface's top; a banner sits just
    /// under it and the focus bar over it, both from near the top).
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

    /// The scale a label's name and chips are drawn at for the camera
    /// (`renderLabels`): their on-screen scale while they reach the disc,
    /// zoom 1 off it.
    func magnification(of label: Label) -> CGFloat { magnifications(of: label).text }

    /// The same for the name and chips and for the emblem, each by its own
    /// rect, so a label whose emblem alone reaches the disc draws only the
    /// emblem at its on-screen scale.
    func magnifications(of label: Label) -> (text: CGFloat, emblem: CGFloat) {
        let shown = labelPlacement(label, camera: camera)
        func scale(_ part: CGRect) -> CGFloat { TerraProjection.reachesDisc(surfaceRect(part, shown)) ? shown.scale : 1 }
        return (scale(label.textBox), scale(label.emblemBox))
    }

    /// A label's rect on the surface and its on-screen scale at `camera` (the
    /// zoom's, times its anchor's depth scale).
    private func labelPlacement(_ label: Label, camera: TerraCamera) -> (box: CGRect, scale: CGFloat) {
        let projected = TerraProjection.surface(fromGround: TerraProjection.ground(label.point, camera: camera), flat: camera.isFlat)
        let scale = Self.labelScale(camera.zoom) * projected.depthScale
        let size = CGSize(width: label.size.width * scale, height: label.size.height * scale)
        return (CGRect(x: projected.point.x - size.width / 2, y: projected.point.y - size.height, width: size.width, height: size.height), scale)
    }

    /// Hover (pointer moves); nil leaves the map. During a fly-to only the
    /// point is kept, for the landing.
    func hover(at point: CGPoint?) {
        pointer = point
        guard !isFlying, drag?.moved != true, markDrag == nil else { return }
        // The country view raises no sector; its pins or tags take the hover.
        guard model.country == nil else {
            setHovered(nil)
            return setHoveredMark(point.flatMap(mark(at:)))
        }
        let dot = point.flatMap(shownDot(at:))
        setHoveredMark(dot.map { .pin($0.id) })
        setHovered(point.flatMap { dot?.sector ?? sector(at: $0) })
    }

    /// The canvas raises a sector from outside the map (a hovered card of
    /// the assignment list); ignored while the camera flies or a press holds
    /// it, in the country view and during the intro, as `hover(at:)` is.
    func setHoveredSector(_ sector: Int?) {
        guard !isFlying, drag?.moved != true, markDrag == nil, model.country == nil, !isIntroPlaying else { return }
        setHovered(sector)
    }

    /// The small emblem picture of a sector (white, or `dark` for the light
    /// well), at the backing scale; nil until it lands (`onSmallEmblems`).
    func smallEmblem(_ id: String, dark: Bool) -> CGImage? {
        smallEmblems[smallEmblemLook(id, dark: dark)]
    }

    private func smallEmblemLook(_ id: String, dark: Bool) -> TerraLabelEmblem.Look {
        TerraLabelEmblem.Look(id: id, side: MapOperationMetric.Emblem.smallSide * MapOperationMetric.demoScale, scale: contentsScale, dark: dark)
    }

    /// Bytes of the small emblem set.
    var smallEmblemBytes: Int { smallEmblems.values.reduce(0) { $0 + TerraWorldImage.bytes(of: $1) } }

    /// Only the dots of the sectors left and entered change.
    private func setHovered(_ sector: Int?) {
        guard sector != hovered else { return }
        let left = hovered
        hovered = sector
        // The raised block is asked for first, so its paint goes ahead of the entered sector's plates.
        refreshBlocks()
        HUDMotion.perform { updateDots(in: Set([left, sector].compactMap { $0 })) }
        onHover?(sector)
    }

    /// Accessibility and the canvas: each sector's name and its label's rect,
    /// leaving out the names the header, a pick banner or a cover box covers.
    var sectorLabels: [(sector: Int, name: String, rect: CGRect)] {
        // The country view hides them.
        guard model.country == nil else { return [] }
        return labels.filter { !$0.isCity && !$0.isCovered }.map { ($0.sector, $0.name, labelBox($0)) }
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
        // Nothing to paint under the country view's mist; leaving invalidates.
        guard model.country == nil else { return false }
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
            pickOutlines.frame = frame.request.worldRect
            pickOutlines.contents = frame.overlay
        }
        if frame.request.camera == camera { painter.exactRequested = false }
        prepareHomeCountry()
        return true
    }

    // MARK: Raised blocks

    /// The home sector (when held) and the hovered one (when held, or
    /// pickable during a pick) show a block; others are dropped. The country
    /// view shows its slab instead: the open country's block stays, hidden
    /// (fading out with the outlines), painted for the fly-out's landing, so
    /// leaving swaps the slab for it at once, as the demo's one highlight
    /// canvas does, and the country never shows unraised on the way out.
    /// Hidden, the surface only drops blocks (at once); it paints when shown again.
    private func refreshBlocks() {
        guard let data else { return }
        var wanted: [Int: TerraOutlinePainter.Block] = [:]
        var density = outlineDensity(contentsScale: env.renderScale)
        if let country = model.country, data.map.sectors.indices.contains(country) {
            wanted[country] = .raised
            density = Self.outlineDensity(camera: leaveCamera(country, data: data), contentsScale: env.renderScale)
        } else if model.pick == nil {
            for sector in [model.home, hovered].compactMap({ $0 }) where model.isHeld(sector) { wanted[sector] = .raised }
        } else if let hovered, model.isPickable(hovered) {
            wanted[hovered] = .pick(accent: accent)
        }
        for (sector, block) in blocks where wanted[sector] == nil {
            blocks[sector] = nil; blockRequests[sector] = nil
            if blockJob?.sector == sector { blockJob?.cancellation.cancel() }
            if isActive { fadeOut(block.layer) } else { HUDMotion.perform { block.layer.removeFromSuperlayer() } }
        }
        // A painted block kept across the country view: hidden there, shown at once on leaving.
        let shown: Float = model.country == nil ? 1 : 0
        for block in blocks.values where block.layer.contents != nil && block.layer.opacity != shown {
            if shown == 0 {
                let fade = isActive ? MapOperationDuration.countryOutlineFade : 0
                HUDMotion.animate(block.layer, "opacity", to: shown, duration: fade, env: env, key: Self.blockFadeKey)
            } else {
                block.layer.removeAnimation(forKey: Self.blockFadeKey)
                HUDMotion.perform { block.layer.opacity = shown }
            }
        }
        guard isActive else { return }
        for (sector, kind) in wanted {
            // The country view keeps a block painted or on its way as it is; the fly-out's landing paints it again if needed.
            if let block = blocks[sector], block.kind == kind,
               model.country != nil ? block.density > 0 : WorldMapPaintScheduler<TerraOutlineFrame>.scaleBand.contains(density / block.density) { continue }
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
        HUDMotion.animate(item, "opacity", to: Float(0), duration: HUDDuration.hover, env: env, key: Self.blockFadeKey)
        CATransaction.commit()
        if env.reducesMotion { HUDMotion.perform { item.removeFromSuperlayer() } }
    }

    /// Asks for a sector's block; one already asked for and not yet started is replaced.
    private func requestBlock(_ kind: TerraOutlinePainter.Block, sector: Int, density: CGFloat) {
        blockToken += 1
        let existing = blocks[sector]?.layer ?? {
            let item = HUDLayer.plain("terra.block")
            item.anchorPoint = .zero; item.contentsGravity = .resize; item.opacity = 0
            HUDMotion.perform { world.insertSublayer(item, above: pickOutlines) }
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
                    // In the country view the block waits hidden for the leave.
                    if block.layer.opacity < 1 && self.model.country == nil {
                        // During the intro the block fades in with the outlines.
                        if let start = self.introStart, self.isIntroPlaying, TerraIntro.overlaysWait(start: start) {
                            HUDMotion.perform { block.layer.opacity = 1 }
                            TerraIntro.fadeIn(overlay: block.layer, start: start)
                        } else {
                            HUDMotion.animate(block.layer, "opacity", to: Float(1), duration: HUDDuration.hover, env: self.env, key: Self.blockFadeKey)
                        }
                    }
                }
                if let data = self.data { self.startBlockPaint(data) }
            }
        }
    }

    // MARK: Country view

    /// The open country changed (`setModel`): entering, the camera flies in
    /// and untilts over `countryFly`; the outlines, the ground's names and
    /// the labels fade out while the mist, the decoration and the light well
    /// fade in, and the country's art is installed (from the cache, or once
    /// painted). Leaving, the camera flies out to the sector's centre at
    /// `CountryView.leaveZoom`, tilted, and the rest fades back. Only an
    /// active surface animates; otherwise (and under Reduce Motion) all of
    /// it lands at once. The fog stays.
    private func updateCountry(leaving previous: Int?, data: TerraSurfaceData) {
        // A press held across the change (Esc during a drag) ends: it holds the other camera's projection.
        if cancelDrag() { endGesture() }
        setHovered(nil)
        if let country = model.country, data.map.sectors.indices.contains(country) {
            let sector = data.map.sectors[country]
            let landing = TerraProjection.countryFraming(sector, spots: model.countrySpots)
            countryLimit = TerraProjection.CountryLimit(box: TerraProjection.enlarged(sector.bounds, in: sector), maximumZoom: landing.zoom,
                                                        floor: data.fog.worldRect)
            fadeCountry(shown: true)
            showCountryArt(country)
            setCamera(landing, animated: isActive, duration: MapOperationDuration.countryFly)
        } else {
            countryLimit = nil
            HUDMotion.perform { slab.contents = nil }
            countryArt = nil; countryArtInstalling = nil
            fadeCountry(shown: false)
            // The mist and the decoration let go of their images once faded
            // out (the cache keeps its own), in a wake of their own; a newer
            // leave takes it over and an open country keeps them. The outlines,
            // the names and the labels keep theirs while a country is open:
            // they fade back in on the way out.
            countryLeave += 1
            let leave = countryLeave
            let release = { [weak self] in
                guard let self, self.countryLeave == leave, self.model.country == nil else { return }
                HUDMotion.perform { self.mist.contents = nil; self.decoration.contents = nil }
            }
            if isActive && !env.reducesMotion {
                DispatchQueue.main.asyncAfter(deadline: .now() + MapOperationDuration.countryFade, execute: release)
            } else {
                release()
            }
            if let previous, data.map.sectors.indices.contains(previous) {
                // The country's pins hide first, so the flight times no track for them (the largest save has 64).
                HUDMotion.perform { updateDots(in: [previous]) }
                labelFlightWaits = true
                setCamera(leaveCamera(previous, data: data), animated: isActive, duration: MapOperationDuration.flyTo)
                labelFlightWaits = false
            }
            // After the camera, so the outlines are painted for the landing once the flight ends.
            painter.invalidate()
        }
    }

    /// Where leaving a country flies to: its centre at `CountryView.leaveZoom`, tilted again.
    private func leaveCamera(_ sector: Int, data: TerraSurfaceData) -> TerraCamera {
        TerraCamera(center: data.map.sectors[sector].centroid, zoom: MapOperationMetric.CountryView.leaveZoom)
    }

    /// The fades in and out of the country view (DESIGN §2 item 2; the demo's `body.country` rules).
    private func fadeCountry(shown: Bool) {
        let animates = isActive
        let outlineFade = animates ? MapOperationDuration.countryOutlineFade : 0, fade = animates ? MapOperationDuration.countryFade : 0
        for item in [outlines, pickOutlines, places, hosts[1]] {
            HUDMotion.animate(item, "opacity", to: Float(shown ? 0 : 1), duration: outlineFade, env: env, key: Self.countryKey)
        }
        for item in [mist, decoration] {
            HUDMotion.animate(item, "opacity", to: Float(shown ? 1 : 0), duration: fade, env: env, key: Self.countryKey)
        }
        if let well {
            HUDMotion.animate(layer, "backgroundColor", to: shown ? MapOperationPalette.countryWell : well, duration: fade, env: env, key: Self.countryKey)
        }
    }

    /// What the open country's art is painted for now.
    private func countryArtKey(_ sector: Int) -> TerraCountryArt.Key? {
        guard let data else { return nil }
        return TerraCountryArt.Key(sector: sector, density: TerraCountryArt.density(of: data.map.sectors[sector], contentsScale: env.renderScale),
                                   reliefWidth: reliefImage?.width ?? 0, language: HUDTextLanguage.tag())
    }

    /// Shows the open country's art: at once from the cache, otherwise
    /// nothing until the paint worker's job lands (the slab then fades in).
    private func showCountryArt(_ sector: Int) {
        guard let key = countryArtKey(sector), countryArt?.key != key else { return }
        if let cached = countryCache.art(for: key) {
            installCountryArt(cached, fades: false)
        } else {
            // A sector's art painted for another density or relief is kept until its own lands.
            if countryArt?.key.sector != sector { installCountryArt(nil, fades: false) }
            requestCountryArt(key)
        }
    }

    /// The home country's art, painted ahead once the first outlines landed
    /// (and again once the full relief replaced the quarter one), so opening it needs no paint.
    private func prepareHomeCountry() {
        guard !homeCountryPrepared, isActive, model.country == nil, let home = model.home, model.isHeld(home),
              let key = countryArtKey(home) else { return }
        homeCountryPrepared = true
        if countryCache.art(for: key) == nil { requestCountryArt(key) }
    }

    /// One job on the paint worker for `key` (a running one for another key
    /// is cancelled). Its art fills the cache, and is shown when its country is open.
    private func requestCountryArt(_ key: TerraCountryArt.Key) {
        guard let data, countryJob?.key != key else { return }
        countryJob?.cancellation.cancel()
        let cancellation = WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation()
        countryJob = (key, cancellation)
        let relief = reliefImage
        // Text a worker draws is resolved here, on the main thread (its language is in the key).
        let keyText = L10n.text("authorisation key", "授权密钥")
        painter.queue.async { [weak self] in
            let art = autoreleasepool {
                TerraCountryArt.paint(key, data: data, relief: relief, keyText: keyText, isCancelled: { cancellation.isCancelled })
            }
            DispatchQueue.main.async { [weak self] in self?.finishCountryArt(art, key: key, cancellation: cancellation) }
        }
    }

    private func finishCountryArt(_ art: TerraCountryArt?, key: TerraCountryArt.Key,
                                  cancellation: WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation) {
        guard countryJob?.cancellation === cancellation else { return }
        countryJob = nil
        guard !cancellation.isCancelled, let art else { return }
        countryCache.insert(art)
        guard isActive, !imagesReleased, let open = model.country else { return }
        if open == key.sector { installCountryArt(art, fades: true) }
        // The country's wanted art changed meanwhile (the full relief, the backing scale).
        showCountryArt(open)
    }

    /// The art's layers: the mist (over the fog grid), then the decoration,
    /// then the slab (which fades in when it lands after the country opened),
    /// each on its own run-loop turn: a window's commit prepares every new
    /// image on the main thread, and all three in one commit take more than
    /// a frame. Another country's decoration and slab go at once. Nil clears them.
    private func installCountryArt(_ art: TerraCountryArt?, fades: Bool) {
        let previous = countryArt?.key.sector
        countryArt = art
        countryArtInstalling = art?.key
        guard let art else {
            HUDMotion.perform { [mist, decoration, slab].forEach { $0.contents = nil } }
            return
        }
        HUDMotion.perform {
            mist.contents = art.mist
            if previous != art.key.sector { decoration.contents = nil; slab.contents = nil }
        }
        let key = art.key
        /// Whether a step still installs the art asked for (a newer install, a clear or a release ends it).
        func stillWanted(_ surface: TerraSurface) -> Bool {
            guard surface.countryArtInstalling == key else { return false }
            guard !surface.imagesReleased else { surface.countryArtInstalling = nil; return false }
            return true
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, stillWanted(self) else { return }
            HUDMotion.perform { self.decoration.frame = art.decoration.rect; self.decoration.contents = art.decoration.image }
            DispatchQueue.main.async { [weak self] in
                guard let self, stillWanted(self) else { return }
                self.countryArtInstalling = nil
                HUDMotion.perform {
                    self.slab.frame = art.slab.rect; self.slab.contents = art.slab.image
                    if fades { self.slab.opacity = 0 }
                }
                if fades { HUDMotion.animate(self.slab, "opacity", to: Float(1), duration: HUDDuration.hover, env: self.env, key: Self.countryKey) }
            }
        }
    }

    /// The coordinate tag (the demo's `coord`, CSS lines 443 to 446): a target
    /// ring and dot in near-black and a dark chip reading the first word of
    /// the sector's name, its code with `CountryView.codeSuffix` and the year
    /// (`CountryView.yearBase` plus the cycle), at
    /// `TerraProjection.coordinateSpot` for the landing zoom. As in the demo
    /// it draws over the resting pins (`coordinateDepth`), under a hovered
    /// one. Shown in the country level only; built again when its text
    /// changes (the app's language, a new cycle).
    private func updateCoordinateTag(_ data: TerraSurfaceData) {
        let wanted = model.assignment == nil ? model.country.flatMap { data.map.sectors.indices.contains($0) ? $0 : nil } : nil
        typealias V = MapOperationMetric.CountryView
        // Every ID of the bundled data is named (TerraNames); a name of several words gives its first.
        let title = wanted.map { index -> String in
            let sector = data.map.sectors[index]
            let name = TerraNames.sector(sector.id)!.split(separator: " ").first.map(String.init) ?? ""
            return [name, sector.code + V.codeSuffix, String(V.yearBase + model.cycle)].joined(separator: ",")
        }
        guard coordinate?.sector != wanted || coordinate?.title != title else { return }
        coordinate?.mark.removeFromSuperlayer(); coordinate = nil
        guard let wanted, let title else { return }
        let sector = data.map.sectors[wanted], ds = Metric.demoScale
        let mark = HUDLayer.plain("terra.coordinate")
        let ring = HUDLayer.shape("terra.coordinate.target"), dot = HUDLayer.shape("terra.coordinate.dot")
        let r = V.targetSize * ds / 2, d = V.targetDot * ds / 2, line = V.targetLine * ds
        ring.path = CGPath(ellipseIn: CGRect(x: -r + line / 2, y: -r + line / 2, width: 2 * r - line, height: 2 * r - line), transform: nil)
        ring.fillColor = nil; ring.strokeColor = HUDColor.nearBlack; ring.lineWidth = line
        dot.path = CGPath(ellipseIn: CGRect(x: -d, y: -d, width: 2 * d, height: 2 * d), transform: nil)
        dot.fillColor = HUDColor.nearBlack
        let chip = HUDChip(title, variant: .dark, env: env)
        let chipScale = V.tagHeight * ds / chip.layer.bounds.height
        chip.layer.anchorPoint = .zero
        chip.layer.position = CGPoint(x: V.tagOffset.x * ds, y: V.tagOffset.y * ds)
        chip.layer.setAffineTransform(CGAffineTransform(scaleX: chipScale, y: chipScale))
        [ring, dot].forEach { $0.contentsScale = env.renderScale }
        [ring, dot, chip.layer].forEach(mark.addSublayer)
        let landing = TerraProjection.countryFraming(sector, spots: model.countrySpots)
        // What the tag covers around its target (demo px): the ring, and the chip on its right.
        let ringBox = CGRect(x: -V.targetSize / 2, y: -V.targetSize / 2, width: V.targetSize, height: V.targetSize)
        let chipBox = CGRect(origin: V.tagOffset, size: CGSize(width: chip.layer.bounds.width * chipScale / ds, height: V.tagHeight))
        mark.position = TerraProjection.coordinateSpot(sector, cellWidth: data.map.cellWidth, zoom: landing.zoom, tag: ringBox.union(chipBox))
        mark.transform = pinTransform
        mark.zPosition = V.coordinateDepth
        pinPlane.addSublayer(mark)
        coordinate = (wanted, title, mark)
    }

    /// Lets go of the country art (the surface hidden behind Earth, or a
    /// module switch's working-set release): the cache, the job and the
    /// layers' images; the home country is prepared again when shown. With
    /// `keepingShown`, an open country's layers stay: they are the picture
    /// of a module that is leaving, let go when its level closes.
    func releaseCountryArt(keepingShown: Bool) {
        countryJob?.cancellation.cancel(); countryJob = nil
        countryCache.removeAll()
        homeCountryPrepared = false
        guard !keepingShown || model.country == nil else { return }
        installCountryArt(nil, fades: false)
    }

    // MARK: Labels

    /// A nation or city label: its emblem over its name over its tag and
    /// status chips, standing on its point.
    final class Label {
        /// What the label was last drawn for: compared directly, so a model
        /// update costs no text formatting per label.
        struct State: Equatable {
            let large: Bool
            let dimmed: Bool
            let status: String?
            let variant: HUDChip.Variant?
            let paletteGeneration: Int
        }

        static let markName = "terra.label"
        let sector: Int
        let isCity: Bool
        let point: CGPoint
        let name: String
        /// The sector's or city's ID, which names its emblem.
        let emblemID: String
        let mark = HUDLayer.plain(Label.markName)
        /// The emblem with its hard shadow, a picture painted on the paint
        /// worker (`TerraLabelEmblem`) covering `emblemShare` of the emblem's box.
        let emblem = HUDLayer.plain("terra.label.emblem")
        /// The emblem's box in the label, and the name and chips' rect (box
        /// px at its zoom-1 size), each drawn at its own scale (`magnifications`).
        var emblemBox: CGRect = .zero
        var textBox: CGRect = .zero
        /// The shown picture's rect in shares of the emblem's box.
        var emblemShare: CGRect = .zero
        /// The name, with its hard shadow in the same buffer.
        let text: HUDTextLayer
        let badge = HUDLayer.plain("terra.label.badge")
        let code: HUDChip
        var status: HUDChip?
        /// Box px at the label's zoom-1 size.
        var size: CGSize = .zero
        /// Its name and emblem are drawn this many times the demo's sizes (`fitGrowth`).
        var growth: CGFloat = 1
        /// The chips' scale inside the label (`Label.badgeHeight` over the chip's own height).
        var chipScale: CGFloat = 1
        var state: State?
        /// The magnification its text was last drawn at (0: not yet).
        var magnification: CGFloat = 0
        /// The header, a pick banner or a cover box covers it: faded out and not hit-tested (`updateCover`).
        var isCovered = false
        /// The emblem picture the label wants for its size and scale, and the one shown.
        var wantedEmblem: TerraLabelEmblem.Look?
        var paintedEmblem: TerraLabelEmblem.Look?

        init(sector: Int, isCity: Bool, point: CGPoint, name: String, emblemID: String, tag: String, sea: Bool, env: HUDDesignEnvironment) {
            self.sector = sector; self.isCity = isCity; self.point = point; self.name = name; self.emblemID = emblemID
            // The look is set by `updateLabels` for the model.
            text = HUDTextLayer(name, style: HUDTextStyle(size: MapOperationMetric.Label.nameSize, weight: .black, color: HUDColor.white(1)))
            code = HUDChip(tag, variant: sea ? .custom(fill: MapOperationPalette.seaBadge, text: MapOperationPalette.seaBadgeText) : .dark, env: env)
            mark.anchorPoint = CGPoint(x: 0.5, y: 1)
            mark.position = point
            [emblem, text, badge].forEach(mark.addSublayer)
            badge.addSublayer(code.layer)
        }

        /// Places the shown picture in the emblem's box.
        func placeEmblem() {
            let box = emblemBox, share = emblemShare
            emblem.frame = CGRect(x: box.minX + share.minX * box.width, y: box.minY + share.minY * box.height,
                                  width: share.width * box.width, height: share.height * box.height)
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
            Label(sector: index, isCity: false, point: sector.label, name: TerraNames.sector(sector.id)!, emblemID: sector.id,
                  tag: TerraNames.tag(sector), sea: sector.kind == .sea, env: env)
        } + data.map.cities.map { city in
            let parent = data.map.sectors[city.sector]
            return Label(sector: city.sector, isCity: true, point: city.position, name: TerraNames.city(city.id)!, emblemID: city.id,
                         tag: TerraNames.cityTag(parent), sea: false, env: env)
        }
        for label in labels { labelPlane.addSublayer(label.mark) }
        growthKey = nil
        markScaleKey = (0, false)
        updateMarkScales()
        updateLabels()
    }

    /// Each label's look for the model: held (large, its survey), pickable
    /// during a pick (its cost), locked (small and dimmed) or a city (shown
    /// during a pick too, dimmed while its nation is locked, as in the demo;
    /// a click on it picks its nation).
    private func updateLabels() {
        guard let data else { return }
        typealias L = MapOperationMetric.Label
        var changed: [Label] = []
        // Labels just built are covered by `buildNames`, once the ground's names exist too.
        let built = labels.contains { $0.state == nil }
        for label in labels {
            let sector = data.map.sectors[label.sector]
            let held = model.isHeld(label.sector), pickable = model.isPickable(label.sector)
            let surveyed = model.surveyed.indices.contains(label.sector) ? model.surveyed[label.sector] : 0
            let large = !label.isCity && (held || pickable), dimmed = !held && !pickable
            var status: (String, HUDChip.Variant)?
            if !label.isCity {
                if pickable {
                    status = (L10n.text("COST", "消耗") + " \(sector.cost)", .yellow)
                } else if held {
                    status = (L10n.text("SURVEYED", "已勘测") + " " + HUDFormat.percent(surveyed),
                              surveyed >= 1 ? .custom(fill: HUDColor.green, text: HUDColor.nearBlack) : .yellow)
                } else {
                    status = (L10n.text("LOCKED", "未解锁"), .custom(fill: HUDTheme.dark.ringField, text: HUDTheme.dark.description))
                }
            }
            let state = Label.State(large: large, dimmed: dimmed, status: status?.0, variant: status?.1, paletteGeneration: HUDColor.paletteGeneration)
            guard state != label.state else { continue }
            label.state = state; label.magnification = 0
            label.text.opacity = dimmed ? L.lockedOpacity : 1
            label.emblem.opacity = dimmed ? L.lockedEmblemOpacity : 1
            if let status, let chip = label.status {
                // A survey step or a lock change restyles the chip in place.
                chip.setVariant(status.1); chip.setTitle(status.0)
            } else if let status {
                let chip = HUDChip(status.0, variant: status.1, env: env)
                label.status = chip; label.badge.addSublayer(chip.layer)
            } else if let chip = label.status { chip.layer.removeFromSuperlayer(); label.status = nil }
            changed.append(label)
        }
        guard !changed.isEmpty else { return }
        // The growths are fitted again when a label's size changes (held,
        // pickable or locked; labels built again), not when a chip's text does.
        var relaid = changed
        let key = labels.map { $0.state?.large ?? false }
        if key != growthKey {
            growthKey = key
            for (label, growth) in zip(labels, fitGrowth()) where growth != label.growth {
                label.growth = growth; label.magnification = 0
                if !relaid.contains(where: { $0 === label }) { relaid.append(label) }
            }
        }
        relaid.forEach(layout)
        tallestNameLine = labels.map { $0.size.height - $0.text.lineFrame.minY }.max() ?? 0
        tallestLabel = labels.map(\.size.height).max() ?? 0
        widestLabel = labels.map(\.size.width).max() ?? 0
        HUDMotion.perform { renderLabels(); if !built { updateCover() } }
    }

    /// The labels' look the growths were fitted for (each label's `large`).
    private var growthKey: [Bool]?

    /// A label's parts at `growth` (box px at its zoom-1 size, from its top
    /// left): the emblem's box, the name's line (`nameWidth` wide at that
    /// growth) with its shadow and the chips' row, the whole label's size,
    /// the name's size and the chips' scale.
    private static func parts(_ label: Label, growth: CGFloat, nameWidth: CGFloat)
        -> (emblem: CGRect, name: CGRect, badge: CGRect, size: CGSize, nameSize: CGFloat, chipScale: CGFloat) {
        typealias L = MapOperationMetric.Label
        let ds = Metric.demoScale, grown = growth * ds, large = label.state?.large ?? false
        let shadow = abs((large ? L.nameShadow : L.smallShadow).width) * grown
        let nameSize = (label.isCity ? L.cityNameSize : large ? L.nameSize : L.lockedNameSize) * grown
        let chipScale = (label.isCity ? L.cityBadgeHeight : L.badgeHeight) * ds / label.code.layer.bounds.height
        let chipsWidth = ([label.code] + (label.status.map { [$0] } ?? [])).reduce(0) { $0 + $1.layer.bounds.width }
        let badge = CGSize(width: chipsWidth * chipScale, height: label.code.layer.bounds.height * chipScale)
        let emblem = (label.isCity ? L.cityEmblemSize : large ? L.emblemSize : L.lockedEmblemSize) * grown
        let nameTop = emblem + L.emblemNameGap * grown, name = nameWidth
        let width = max(emblem, name + shadow, badge.width)
        let height = nameTop + nameSize + L.badgeGap * ds + badge.height
        return (CGRect(x: (width - emblem) / 2, y: 0, width: emblem, height: emblem),
                CGRect(x: (width - name) / 2, y: nameTop, width: name + shadow, height: nameSize),
                CGRect(x: (width - badge.width) / 2, y: nameTop + nameSize + L.badgeGap * ds, width: badge.width, height: badge.height),
                CGSize(width: width, height: height), nameSize, chipScale)
    }

    /// The name's style at its label's look and growth.
    private static func nameStyle(_ label: Label, size: CGFloat) -> HUDTextStyle {
        let large = label.state?.large ?? false
        return HUDTextStyle(size: size, weight: large || label.isCity ? .black : .bold, color: HUDColor.white(1),
                            tracking: MapOperationMetric.Label.nameTracking, uppercase: true)
    }

    /// Each label's growth on the wider map (the owner's larger names and
    /// emblems, 2026-11-14): up to `Label.growth` as far as its neighbours
    /// leave room, down to the demo's size (1) where they do not, so no
    /// emblem, name or chip grows over another label's (`Label.growthClearance`
    /// apart, or touching for two already closer at the demo's size). A label
    /// scales with the map like print, so the room between two labels is the
    /// same at every zoom: it is measured once, at the overview camera. Two
    /// labels that overlap at the demo's size keep it (the demo's own
    /// overlaps, such as Siracusa's emblem over Kazdel's tag).
    private func fitGrowth() -> [CGFloat] {
        typealias L = MapOperationMetric.Label
        let camera = TerraCamera.overview, zoomScale = Self.labelScale(camera.zoom)
        let steps = Int(((L.growth - 1) / L.growthStep).rounded())
        let growths = (0...steps).map { 1 + CGFloat($0) * L.growthStep }
        let anchors = labels.map { label -> (point: CGPoint, scale: CGFloat) in
            let projected = TerraProjection.surface(fromGround: TerraProjection.ground(label.point, camera: camera), flat: false)
            return (projected.point, zoomScale * projected.depthScale)
        }
        let nameWidths = labels.map { label in
            HUDText.width(label.name, Self.nameStyle(label, size: Self.parts(label, growth: 1, nameWidth: 0).nameSize))
        }
        // Each label's parts on the surface at each growth step, and with half the clearance around each.
        let margin = L.growthClearance * Metric.demoScale / 2
        func shape(_ index: Int, _ growth: CGFloat) -> [CGRect] {
            let parts = Self.parts(labels[index], growth: growth, nameWidth: nameWidths[index] * growth)
            let anchor = anchors[index], width = parts.size.width, height = parts.size.height
            return [parts.emblem, parts.name, parts.badge].map { part -> CGRect in
                let x: CGFloat = anchor.point.x + anchor.scale * (part.minX - width / 2)
                let y: CGFloat = anchor.point.y + anchor.scale * (part.minY - height)
                return CGRect(x: x, y: y, width: anchor.scale * part.width, height: anchor.scale * part.height)
            }
        }
        let bare: [[[CGRect]]] = labels.indices.map { index in growths.map { shape(index, $0) } }
        let padded = bare.map { steps in steps.map { parts in parts.map { $0.insetBy(dx: -margin, dy: -margin) } } }
        func touch(_ shapes: [[[CGRect]]], _ a: Int, _ stepA: Int, _ b: Int, _ stepB: Int) -> Bool {
            shapes[a][stepA].contains { part in shapes[b][stepB].contains(where: part.intersects) }
        }
        // Two labels clear of each other at the demo's size stay the clearance
        // apart; two already closer may grow until they touch; two that
        // overlap there (the demo's own overlaps) keep the demo's size.
        func meet(_ a: Int, _ stepA: Int, _ b: Int, _ stepB: Int) -> Bool {
            touch(padded, a, 0, b, 0) ? touch(bare, a, stepA, b, stepB) : touch(padded, a, stepA, b, stepB)
        }
        var chosen = Array(repeating: steps, count: labels.count)
        for a in labels.indices {
            for b in labels.indices where b > a && meet(a, steps, b, steps) {
                // The largest step both can take together (the demo's size when even that is close).
                let shared = (0..<steps).last { !meet(a, $0, b, $0) } ?? 0
                chosen[a] = min(chosen[a], shared); chosen[b] = min(chosen[b], shared)
            }
        }
        // A label's parts move up as it grows, so two labels at different
        // steps can still meet: the larger one steps down until they do not.
        var settled = false
        while !settled {
            settled = true
            for a in labels.indices {
                for b in labels.indices where b > a && (chosen[a] > 0 || chosen[b] > 0) && meet(a, chosen[a], b, chosen[b]) {
                    if chosen[a] >= chosen[b] { chosen[a] -= 1 } else { chosen[b] -= 1 }
                    settled = false
                }
            }
        }
        return chosen.map { growths[$0] }
    }

    private func layout(_ label: Label) {
        typealias L = MapOperationMetric.Label
        let grown = label.growth * Metric.demoScale
        let shadowOffset = (label.state?.large ?? false) ? L.nameShadow : L.smallShadow
        label.text.textStyle = Self.nameStyle(label, size: Self.parts(label, growth: label.growth, nameWidth: 0).nameSize)
        let nameWidth = label.text.preferredWidth
        let parts = Self.parts(label, growth: label.growth, nameWidth: nameWidth)
        var x: CGFloat = 0
        for chip in [label.code] + (label.status.map { [$0] } ?? []) {
            chip.layer.frame = CGRect(origin: CGPoint(x: x, y: 0), size: chip.layer.bounds.size); x += chip.layer.bounds.width
        }
        label.size = parts.size
        label.mark.bounds = CGRect(origin: .zero, size: label.size)
        label.emblemBox = parts.emblem
        label.placeEmblem()
        let nameFrame = CGRect(x: parts.name.minX, y: parts.name.minY, width: nameWidth + 1, height: parts.nameSize)
        label.text.hardShadow = HUDTextLayer.HardShadow(offset: CGSize(width: shadowOffset.width * grown, height: shadowOffset.height * grown),
                                                        color: HUDColor.black(1))
        label.text.lineFrame = nameFrame
        label.badge.anchorPoint = .zero
        label.badge.bounds = CGRect(x: 0, y: 0, width: x, height: label.code.layer.bounds.height)
        label.badge.position = parts.badge.origin
        label.badge.setAffineTransform(CGAffineTransform(scaleX: parts.chipScale, y: parts.chipScale))
        label.chipScale = parts.chipScale
        label.textBox = nameFrame.union(label.badge.frame)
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
    /// draws it again once the camera settles. A label's emblem picture is
    /// asked for the same way at the emblem's own scale and painted on the
    /// paint worker, only while no country is open: the country view hides
    /// the labels, and leaving it settles them at the landing.
    private func renderLabels(force: Bool = false) {
        func due(_ drawn: CGFloat, _ next: CGFloat) -> Bool {
            force || drawn == 0 || abs(next / drawn - 1) > Metric.Label.rerenderChange
        }
        var emblemsWanted = false
        for label in labels {
            let next = magnifications(of: label)
            if due(label.magnification, next.text) {
                label.magnification = next.text
                env.applyScale(to: label.text, magnification: next.text)
                env.applyScale(to: label.badge, magnification: next.text * label.chipScale)
            }
            guard model.country == nil else { continue }
            let scale = env.scale(for: label.emblem, magnification: next.emblem)
            if label.wantedEmblem?.side != label.emblemBox.width || due(label.wantedEmblem?.scale ?? 0, scale) {
                label.wantedEmblem = TerraLabelEmblem.Look(id: label.emblemID, side: label.emblemBox.width, scale: scale, dark: false)
            }
            if label.wantedEmblem != label.paintedEmblem { emblemsWanted = true }
        }
        if emblemsWanted { requestMarkPictures() }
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
            return Place(text: text, farEdge: text.frame.minY, nearEdge: text.frame.maxY, left: text.frame.minX, right: text.frame.maxX)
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
            mark.transform = pinTransform
            pulseKey = nil
        }
        // In its country's view the player stands at its enlarged spot.
        player?.mark.position = model.country == home ? TerraProjection.enlarged(point, in: data.map.sectors[home]) : point
        updatePulses()
    }

    /// The hovered sector's assignment dots pop in one after another; other
    /// sectors' dots stay hidden, and none show while picking. In the country
    /// level the open country's dots show at their enlarged spots, and none
    /// in the assignment level (the demo's `updateMarks`). `sectors` limits
    /// the pass to those sectors' dots (a hover change). A dot held by a
    /// drag stays where the pointer holds it.
    /// What a full dots pass works from, besides the hover, the camera and a held mark.
    private struct DotsBasis: Equatable {
        let dots: [Dot], pick: Pick?, country: Int?, assignment: UUID?
        init(_ model: Model) { dots = model.dots; pick = model.pick; country = model.country; assignment = model.assignment }
    }
    private var dotsBasis: DotsBasis?

    private func updateDots(in sectors: Set<Int>? = nil) {
        if sectors == nil { dotsBasis = DotsBasis(model) }
        let visible: Set<UUID>
        if model.pick != nil || model.assignment != nil {
            visible = []
        } else {
            let shown = model.country ?? hovered
            visible = Set(model.dots.filter { $0.sector == shown }.map(\.id))
        }
        if sectors == nil {
            let known = Set(model.dots.map(\.id))
            for (id, dot) in dots where !known.contains(id) {
                dot.mark.removeFromSuperlayer(); dots[id] = nil; pulsingDots.remove(id)
                if hoveredMark == .pin(id) { hoveredMark = nil }
            }
        }
        var popping: [CALayer] = []
        let pin = pinTransform
        // The UI's language, read once a plate is wanted.
        var language: String?
        // Plates hidden by this pass, let go of on a worker (`releaseOffMain`).
        var dropped: [Any] = []
        for dot in model.dots where sectors?.contains(dot.sector) ?? true {
            let current = dots[dot.id] ?? {
                let mark = HUDLayer.plain("terra.dot"), body = HUDLayer.plain("terra.dot.body")
                let marker = WorldMapPinMarker.make(name: "terra.dot.marker", scale: Metric.pinScale, contentsScale: env.renderScale)
                WorldMapPinMarker.setPulse(marker, pulsing: false, selected: false)
                let plate = HUDLayer.plain("terra.dot.plate")
                plate.anchorPoint = .zero; plate.contentsGravity = .resize
                body.addSublayer(marker); body.addSublayer(plate)
                mark.addSublayer(body); pinPlane.addSublayer(mark)
                mark.transform = pin
                let made = DotMark(mark: mark, body: body, marker: marker, plate: plate, cleared: !dot.cleared)
                dots[dot.id] = made
                return made
            }()
            if current.cleared != dot.cleared {
                WorldMapPinMarker.style(current.marker, as: dot.cleared ? .green : .yellow, scale: Metric.pinScale, contentsScale: env.renderScale)
                current.cleared = dot.cleared
            }
            let spot = shownPoint(of: dot)
            if markDrag?.mark != .pin(dot.id), current.mark.position != spot { current.mark.position = spot }
            let show = visible.contains(dot.id)
            // A shown pin wants its plate painted for its look now; a hidden one lets its picture go.
            if show, language == nil { language = HUDTextLanguage.tag() }
            current.wanted = show ? TerraPinPlate.Look(code: dot.code, title: dot.title, percent: HUDFormat.percentValue(dot.progress),
                                                       cleared: dot.cleared, language: language ?? "", scale: env.renderScale) : nil
            if !show, current.painted != nil {
                if let picture = current.plate.contents { dropped.append(picture) }
                current.plate.contents = nil; current.painted = nil; current.plateRect = .zero
            }
            if show, current.mark.isHidden || !shownDots.contains(dot.id) {
                current.mark.isHidden = false
                if !CATransform3DEqualToTransform(current.mark.transform, pin) { current.mark.transform = pin }
                popping.append(current.body)
            } else if !show, !current.mark.isHidden { current.mark.isHidden = true }
        }
        HUDMotion.popStaggered(popping, env: env)
        shownDots = visible
        updatePulses()
        requestMarkPictures()
        Self.releaseOffMain(dropped)
    }

    /// Pictures a pass let go of, kept until the commit that dropped them is
    /// long past and then let go of on a worker, so freeing their memory
    /// never lands in a main-thread commit (leaving a country, or Quick
    /// Switch away from it, hides up to 64 pin plates at once). Only the
    /// worker empties the bin.
    private final class PictureBin {
        var pictures: [Any]
        init(_ pictures: [Any]) { self.pictures = pictures }
    }

    private static func releaseOffMain(_ pictures: [Any]) {
        guard !pictures.isEmpty else { return }
        let bin = PictureBin(pictures)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + MapOperationDuration.pictureRelease) { bin.pictures = [] }
    }

    /// The open assignment's operation tags (the assignment level) at their
    /// enlarged spots; they pop in one after another when it opens (the
    /// demo's white-block reveal, with the app's pop). A tag held by a drag
    /// stays where the pointer holds it.
    private func updateTags(_ data: TerraSurfaceData) {
        let country = model.country.flatMap { data.map.sectors.indices.contains($0) ? data.map.sectors[$0] : nil }
        let wanted = country != nil && model.assignment != nil ? model.tags : []
        let ids = Set(wanted.map(\.id))
        for (id, tag) in tags where !ids.contains(id) {
            tag.mark.removeFromSuperlayer(); tags[id] = nil
            if hoveredMark == .tag(id) { hoveredMark = nil }
        }
        let opening = model.assignment != tagsShownFor
        tagsShownFor = model.assignment
        guard let country else { updateRoute(sector: nil); return }
        var popping: [CALayer] = []
        let sea = country.kind == .sea, pin = pinTransform, language = HUDTextLanguage.tag(), inks = TerraOperationTag.Inks.current
        let bands: [MapOperationAssignments.OperationStatus: String] = [
            .active: L10n.text("OPERATION", "OPERATION"), .cleared: L10n.text("OPERATION", "OPERATION"),
            .overdue: L10n.text("OVERDUE", "已逾期"), .locked: L10n.text("LOCKED", "未解锁")
        ]
        for item in wanted {
            let tag = tags[item.id] ?? {
                let made = TerraOperationTag()
                made.mark.transform = pin
                pinPlane.addSublayer(made.mark)
                tags[item.id] = made
                popping.append(made.body)
                return made
            }()
            tag.update(TerraOperationTag.Look(label: item.label, status: item.status, badge: item.badge, band: bands[item.status] ?? "",
                                              language: language, inks: inks, sea: sea, scale: env.renderScale))
            tag.setSelected(item.id == model.selectedTag)
            let spot = TerraProjection.enlarged(item.point, in: country)
            if markDrag?.mark != .tag(item.id), tag.mark.position != spot { tag.mark.position = spot }
            if opening, !popping.contains(where: { $0 === tag.body }) { popping.append(tag.body) }
        }
        HUDMotion.popStaggered(popping, env: env)
        updateRoute(sector: country)
        // The route comes in with the tags.
        if opening, !wanted.isEmpty { HUDMotion.animate(route.layer, "opacity", to: Float(1), duration: HUDDuration.pop, env: env, shown: Float(0)) }
        requestMarkPictures()
    }

    /// The route between the shown tags where they stand (a held tag where
    /// the pointer holds it), in the land's or the sea's ink; none outside the assignment level.
    private func updateRoute(_ data: TerraSurfaceData) {
        updateRoute(sector: model.country.flatMap { data.map.sectors.indices.contains($0) ? data.map.sectors[$0] : nil })
    }

    private func updateRoute(sector: TerraSector?) {
        let shown = sector != nil && model.assignment != nil ? model.tags.filter { tags[$0.id] != nil } : []
        route.setColors(accent: accent, ink: sector?.kind == .sea ? MapOperationPalette.seaInk : MapOperationPalette.landInk)
        route.show(shown, at: { [tags] in tags[$0.id]?.mark.position ?? $0.point }, scale: routeScale)
    }

    /// The route's backing scale: a world unit's size on screen at the camera's zoom.
    private var routeScale: CGFloat { contentsScale * TerraProjection.scale(camera.zoom) }

    /// What a mark job painted: the pins' plates, the tags' pictures and the
    /// labels' emblems (each label by its identity, so the job holds no label).
    private typealias MarkPictures = (plates: [(UUID, TerraPinPlate.Look, TerraMarkPicture?)],
                                      tags: [(UUID, TerraOperationTag.Look, TerraOperationTag.Painted?)],
                                      emblems: [(ObjectIdentifier, TerraLabelEmblem.Look, TerraMarkPicture?)],
                                      small: [(TerraLabelEmblem.Look, TerraMarkPicture?)])

    /// Paints the shown pins' plates, the tags and the labels' emblems whose
    /// picture is not the one their look wants, in one job on the paint
    /// worker; while one runs, the next waits for it. A running job whose
    /// pins are no longer shown (the hover moved on) stops at its next
    /// picture, so it does not hold the paint worker for a sector already
    /// left. Results land only for marks that still want them.
    private func requestMarkPictures() {
        if let markJob {
            if !markJobPlates.isSubset(of: shownDots) { markJob.cancel() }
            return
        }
        guard isActive else { return }
        let plates = shownDots.compactMap { id in dots[id].flatMap { dot in dot.wanted.flatMap { $0 != dot.painted ? (id, $0) : nil } } }
        let tagLooks = tags.compactMap { id, tag in tag.look.flatMap { $0 != tag.paintedLook ? (id, $0) : nil } }
        // Labels exist only with the data, whose loader checked that every sector and city has an emblem.
        let emblems = labels.compactMap { label in
            label.wantedEmblem.flatMap { $0 != label.paintedEmblem ? (ObjectIdentifier(label), $0, data!.emblems.emblem($0.id)!) : nil }
        }
        // The small set, white and dark, once the data is in, for the backing scale shown (once one is set).
        let small = data.flatMap { data in contentsScale > 0 ? data : nil }.map { data in
            data.map.sectors.flatMap { sector in [false, true].map { smallEmblemLook(sector.id, dark: $0) } }
                .filter { smallEmblems[$0] == nil }.map { ($0, data.emblems.emblem($0.id)!) }
        } ?? []
        guard !plates.isEmpty || !tagLooks.isEmpty || !emblems.isEmpty || !small.isEmpty else { return }
        let cancellation = WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation()
        markJob = cancellation; markJobPlates = Set(plates.map(\.0))
        painter.queue.async { [weak self] in
            let painted = autoreleasepool { () -> MarkPictures in
                (plates.map { ($0.0, $0.1, cancellation.isCancelled ? nil : TerraPinPlate.picture($0.1)) },
                 tagLooks.map { ($0.0, $0.1, cancellation.isCancelled ? nil : TerraOperationTag.picture($0.1)) },
                 emblems.map { ($0.0, $0.1, cancellation.isCancelled ? nil : TerraLabelEmblem.picture($0.1, emblem: $0.2)) },
                 small.map { ($0.0, cancellation.isCancelled ? nil : TerraLabelEmblem.picture($0.0, emblem: $0.1)) })
            }
            DispatchQueue.main.async { [weak self] in self?.showMarkPictures(painted, cancellation: cancellation) }
        }
    }

    /// A finished job's pictures land a few at a time, at most
    /// `PinPlate.landingBytes` per run-loop turn (a window's commit prepares
    /// each new image on the main thread), the job held until the last turn.
    /// A job a hover stopped asks again for what is shown now.
    private func showMarkPictures(_ painted: MarkPictures, cancellation: WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation) {
        guard markJob === cancellation else { return }
        guard !cancellation.isCancelled else {
            markJob = nil; markJobPlates = []
            return requestMarkPictures()
        }
        var plates = painted.plates[...], pictures = painted.tags[...], emblems = painted.emblems[...], small = painted.small[...]
        var budget = MapOperationMetric.PinPlate.landingBytes
        HUDMotion.perform {
            // Each turn lands at least one picture, so a large one still lands.
            while budget > 0, let item = plates.popFirst() {
                let (id, look, picture) = item
                guard let dot = dots[id], dot.wanted == look, let picture else { continue }
                dot.plate.bounds = CGRect(origin: .zero, size: picture.rect.size); dot.plate.position = picture.rect.origin
                dot.plate.contentsScale = look.scale; dot.plate.contents = picture.image
                dot.painted = look; dot.plateRect = picture.rect
                budget -= picture.byteCount
            }
            while budget > 0, let item = pictures.popFirst() {
                let (id, look, painted) = item
                guard let painted, let tag = tags[id] else { continue }
                tag.show(painted, for: look)
                budget -= painted.picture.byteCount + TerraWorldImage.bytes(of: painted.pill)
            }
            while budget > 0, let item = emblems.popFirst() {
                let (id, look, picture) = item
                // A language change rebuilds the labels while a job runs.
                guard let picture, let label = labels.first(where: { ObjectIdentifier($0) == id }), label.wantedEmblem == look else { continue }
                label.emblemShare = CGRect(x: picture.rect.minX / look.side, y: picture.rect.minY / look.side,
                                           width: picture.rect.width / look.side, height: picture.rect.height / look.side)
                label.placeEmblem()
                label.emblem.contentsScale = look.scale; label.emblem.contents = picture.image
                label.paintedEmblem = look
                budget -= picture.byteCount
            }
        }
        // The small set is kept for the canvas, which shows it on its own layers.
        while budget > 0, let item = small.popFirst() {
            let (look, picture) = item
            // A scale change while the job ran wants other looks.
            guard let picture, look.scale == contentsScale else { continue }
            smallEmblems[look] = picture.image
            smallEmblemsLanding = true
            budget -= picture.byteCount
        }
        guard plates.isEmpty, pictures.isEmpty, emblems.isEmpty, small.isEmpty else {
            DispatchQueue.main.async { [weak self] in
                self?.showMarkPictures((Array(plates), Array(pictures), Array(emblems), Array(small)), cancellation: cancellation)
            }
            return
        }
        markJob = nil; markJobPlates = []
        if smallEmblemsLanding {
            smallEmblemsLanding = false
            onSmallEmblems?()
        }
        // Looks that changed while it ran.
        requestMarkPictures()
    }

    /// The idle loops: the player's rings first, then the hovered pin (with
    /// the selected pin's brighter ring), then the newest shown dots,
    /// `WorldMapSurface.pulsingPinLimit` in all, under the Earth map's gate.
    private func updatePulses() {
        let running = isActive && !env.reducesMotion && ambient()
        var selected: UUID?
        if case .pin(let id)? = hoveredMark, shownDots.contains(id) { selected = id }
        let key = (dots: shownDots, running: running, player: player != nil, selected: selected)
        if let current = pulseKey, current.dots == key.dots, current.running == key.running, current.player == key.player,
           current.selected == key.selected { return }
        let wasSelected = pulseKey?.selected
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
        let pulsing = running ? WorldMapPinMarker.pulsing(shown.map { ($0.id, $0.id == selected, $0.created) }, limit: budget) : []
        // Only the dots whose loop starts or stops, or whose selection changed, are touched.
        for id in pulsing.symmetricDifference(pulsingDots).union([wasSelected, selected].compactMap { $0 }) {
            if let dot = dots[id] { WorldMapPinMarker.setPulse(dot.marker, pulsing: pulsing.contains(id), selected: id == selected) }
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
        TerraIntro.remove(from: [cover, relief, outlines, fog.layer, pickOutlines, places, scan] + blocks.values.map(\.layer) + allMarks + planes)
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
        (relief, [outlines, fog.layer, pickOutlines, places] + blocks.values.map(\.layer), scan, allMarks.filter { !$0.isHidden }, world.bounds, env)
    }

    // MARK: Verification

    /// Layers in the surface (the harness bounds it).
    var layerCount: Int {
        func count(_ item: CALayer) -> Int { 1 + (item.sublayers ?? []).reduce(0) { $0 + count($1) } }
        return count(layer)
    }

    /// Bytes of the images the surface shows: the relief, the outline
    /// rasters, the blocks and the clouds (with a dissolve's pictures and masks).
    var retainedImageBytes: Int {
        let bytes = TerraWorldImage.bytes(of:)
        return bytes(relief.contents) + bytes(outlines.contents) + bytes(pickOutlines.contents)
            + blocks.values.reduce(0) { $0 + bytes($1.layer.contents) } + fog.retainedImageBytes
            + bytes(slab.contents) + bytes(decoration.contents) + bytes(mist.contents)
            + dots.values.reduce(0) { $0 + bytes($1.plate.contents) } + tags.values.reduce(0) { $0 + $1.pictureBytes }
    }

    /// Bytes of the labels' emblem pictures (their own rows in the harness).
    var emblemPictureBytes: Int { labels.reduce(0) { $0 + TerraWorldImage.bytes(of: $1.emblem.contents) } }

    /// The same without the pins' plates (the harness reports the plates apart).
    var retainedImageBytesWithoutPlates: Int {
        retainedImageBytes - dots.values.reduce(0) { $0 + TerraWorldImage.bytes(of: $1.plate.contents) }
    }

    /// Bytes of the country art the cache keeps (installed or not), and of its mist pictures alone.
    var countryCacheBytes: Int { countryCache.byteCount }
    var countryCacheMistBytes: Int { countryCache.entries.reduce(0) { $0 + TerraWorldImage.bytes(of: $1.mist) } }
    /// Bytes of the cached art not shown (the shown art's images are in `retainedImageBytes`).
    var countryCacheBytesNotShown: Int { countryCache.entries.filter { $0.key != countryArt?.key }.reduce(0) { $0 + $1.byteCount } }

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
    var tagLayersForVerification: [UUID: CALayer] { tags.mapValues(\.mark) }
    /// The route's segments drawn now, and its layer (shown or not).
    var routeForVerification: (segments: [TerraRoute.Segment], layer: CALayer) { (route.shown, route.layer) }
    var hoveredMarkForVerification: Mark? { hoveredMark }
    var playerForVerification: CALayer? { player?.mark }
    var blockSectorsForVerification: Set<Int> { Set(blocks.keys) }
    var blockLayersForVerification: [Int: CALayer] { blocks.mapValues(\.layer) }
    /// The sectors whose raised or pick block has its picture.
    var landedBlockSectorsForVerification: Set<Int> { Set(blocks.filter { $0.value.layer.contents != nil }.keys) }
    var worldLayerForVerification: CALayer { world }
    var fogForVerification: TerraFogLayer { fog }
    var reliefLayerForVerification: CALayer { relief }
    var countryLayersForVerification: (outlines: CALayer, places: CALayer, labels: CALayer, mist: CALayer, decoration: CALayer, slab: CALayer) {
        (outlines, places, hosts[1], mist, decoration, slab)
    }
    var countryCacheSectorsForVerification: [Int] { countryCache.sectors }
    var countryCacheKeysForVerification: [TerraCountryArt.Key] { countryCache.entries.map(\.key) }
    var countryArtForVerification: TerraCountryArt? { countryArt }
    var coordinateTagForVerification: CALayer? { coordinate?.mark }
    var isCountryArtPaintingForVerification: Bool { countryJob != nil }
    var isCountryArtInstallingForVerification: Bool { countryArtInstalling != nil }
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
