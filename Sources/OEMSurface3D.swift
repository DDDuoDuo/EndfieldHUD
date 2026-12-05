import AppKit
import Metal
import QuartzCore
import simd

/// The 3D Map in the centre disc (OEM's Layered preview, its Region mode):
/// one area's level at a time, its floors stacked and coloured by height,
/// with its links, bridges, mechanisms and landmarks, seen through
/// `OEMOrbitCamera`.
///
/// Layers: a host the disc's size inside the page's disc (whose mask gives
/// the clip and the rim fade), over the 2D map (which the page hides while
/// the 3D Map is chosen); the dark well is its
/// background, and the `CAMetalLayer` in it is clear where nothing is drawn.
/// The Metal layer exists while the page shows (`activate`) and goes with
/// its drawables, targets and shadow map when the page lets go of its
/// frames after leaving (`releaseFrames`); the shown area's scene stays
/// until the HUD closes, for a quick return.
///
/// An area opens (`open`) through the 3D loader (kept or downloaded, each
/// file checked), then its scene builds on `OEMScene3D.buildQueue` and
/// lands on the main thread; the scene before stays until then.
/// `status` says what the page shows: its loader while the area prepares
/// or failed, a line for an answer no retry changes; a failure is final
/// until the page opens an area again (the loader paces retries).
///
/// The camera moves as OEM's site moves it: a drag turns and tilts about
/// the floor point under the press, Shift pans, the wheel and pinches zoom
/// at the pointer, within OEM's tilt and the region's zoom (`Limits`); a
/// turn damps out after its release and a reset or a floor's fit glides,
/// on a frame timer that runs only while they do (none under Reduce Motion).
/// Each level keeps its view (camera and floor) for this run.
///
/// Over the scene stand the region's points as the 2D map draws them (its
/// painter's pictures, looks, filters and stacking, one floor at a time),
/// each cut by a solid floor in front of it as on OEM's site, the header's
/// veil, the level's names by OEM's rules, an open ring and the card's
/// point (`OEMSceneOverlay`, laid out on the paint queue when what shows
/// changes or the camera rests at another turn, tilt or zoom). Presses and
/// hover find a marker by OEM's hit squares, passing one a floor hides.
///
/// The player's arrow lies on its floor in the level it stands in, its beam
/// up from it, both seen faintly through floors in front (`OEMScenePlayer`);
/// each reading glides it, and with Follow on the camera's target with it
/// (from where Follow's glide drew it, when one runs), in as many frames as
/// the move on the disc needs. Turns, tilts and zooms pivot on it while
/// Follow is on. 2D's pulse ring stands over it on the disc, placed after
/// each frame and hidden while anything moves.
///
/// Frames are drawn on demand only: a scene landing, a camera, floor,
/// landmark, link or scale change asks for one; the latest wins and at most
/// one is drawn per frame interval (`HUDRuntimeAppearance`'s, 30 a second
/// under Low Power). Nothing runs while nothing changes: no timer, no
/// display link. The main thread makes the frame's values; the render
/// queue encodes, commits and presents (`HUDMetalPresenter`).
final class OEMSurface3D {
    typealias Executor = HUDMetalFrames.Executor

    /// Why the 3D Map cannot draw an area.
    enum Failure: Equatable {
        /// Nothing kept and no connection.
        case offline
        /// A download or a check failed, or the level would not fit.
        case unavailable
        /// OEM's 3D files have no such area.
        case notInIndex
        /// This Mac has no Metal device, or the programs did not compile.
        case unsupported

        init(_ failure: OEMLayerFailure) {
            switch failure {
            case .offline: self = .offline
            case .unavailable: self = .unavailable
            case .notInIndex: self = .notInIndex
            }
        }
    }

    enum Status: Equatable {
        /// No area asked for.
        case idle
        /// The asked area downloads (bytes so far, when any must be) or builds,
        /// or the programs are still compiling.
        case preparing(OEMLayerProgress?)
        /// The asked area's scene is there to draw.
        case ready
        case failed(Failure)

        /// The line the page shows in place of the 3D Map for an answer no
        /// retry changes; a load preparing or failed (offline, could not be
        /// loaded) has none: the page's loader stands for it.
        var line: String? {
            switch self {
            case .failed(.notInIndex): return L10n.text("No 3D map for this area", "此区域没有 3D 地图")
            case .failed(.unsupported): return L10n.text("3D map is not available on this Mac", "此 Mac 无法使用 3D 地图")
            case .idle, .preparing, .ready, .failed(.offline), .failed(.unavailable): return nil
            }
        }
    }

    /// What tests and previews inject; `live` is the app's.
    struct Hooks {
        typealias Load = (_ place: OEMLayerPlace, _ region: String, _ landmarks: Bool,
                          _ progress: @escaping (OEMLayerProgress) -> Void,
                          _ completion: @escaping (Result<OEMLayerArea, OEMLayerFailure>) -> Void) -> Void
        /// The 3D loader's area loads, and dropping this map's one under way.
        var load: Load
        var cancelLoad: () -> Void
        /// Whether an area opens with no download, and the 3D index (known, and its read).
        var isKept: (_ place: OEMLayerPlace, _ landmarks: Bool, _ completion: @escaping (Bool) -> Void) -> Void = { _, _, done in done(false) }
        var index: () -> OEMLayerIndex? = { nil }
        var loadIndex: (_ completion: @escaping (Result<OEMLayerIndex, OEMLayerFailure>) -> Void) -> Void = { $0(.failure(.notInIndex)) }
        /// The scene builds' worker and the main-thread hop.
        var build: Executor = { OEMScene3D.buildQueue.async(execute: $0) }
        var deliver: Executor = { DispatchQueue.main.async(execute: $0) }
        /// The render queue and the frames' pacing (the presenter's own when nil and default).
        var render: Executor?
        var pacing = HUDMetalPresenter<OEMSceneRenderer>.Pacing()
        /// An offscreen colour target instead of the layer's drawables (tests and previews).
        var target: ((MTLDevice, Int) -> MTLTexture?)?
        /// The programs' one compile, and its result.
        var prepare: () -> Void = { OEMScenePrograms.prepare() }
        var settled: (@escaping (OEMScenePrograms?) -> Void) -> Void = { OEMScenePrograms.whenSettled($0) }
        /// The markers' and names' layouts (the OEM map's paint queue).
        var paint: Executor = { OEMSurface.paintQueue.async(execute: $0) }
        /// The clock and the frame timer that run glides and a turn's damping (the briefing's).
        var now: () -> TimeInterval = { CACurrentMediaTime() }
        var schedule: WorkModeController.ScheduleTimer = WorkModeController.scheduleOnMainRunLoop

        init(load: @escaping Load, cancelLoad: @escaping () -> Void) {
            self.load = load
            self.cancelLoad = cancelLoad
        }

        static func live(_ layers: OEMLayerLoader) -> Hooks {
            // The cancel drops this map's own load: the Overview's and the page's index read go on.
            let claim = OEMLayerLoader.Claim()
            var hooks = Hooks(load: { [weak layers] place, region, landmarks, progress, completion in
                claim.ticket = layers?.load(place, region: region, landmarks: landmarks, progress: progress, completion: completion)
            }, cancelLoad: { [weak layers] in
                if let ticket = claim.ticket { layers?.cancel(ticket) }
                claim.ticket = nil
            })
            hooks.isKept = { [weak layers] place, landmarks, done in
                guard let layers else { done(false); return }
                layers.isKept(place, landmarks: landmarks, completion: done)
            }
            hooks.index = { [weak layers] in layers?.index }
            hooks.loadIndex = { [weak layers] done in
                guard let layers else { done(.failure(.unavailable)); return }
                layers.loadIndex(completion: done)
            }
            return hooks
        }
    }

    /// Frames handed to the GPU, counted on the render queue.
    private final class FrameCount {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    let layer = HUDLayer.plain("oem.surface3d")
    private let hooks: Hooks
    private let cache: OEMSceneCache
    private(set) var status = Status.idle
    /// The status changed (the page's line follows it).
    var onStatusChange: (() -> Void)?

    private(set) var programs: OEMScenePrograms?
    private var programsFailed = false
    /// The area asked for, its region, and the scene drawn (the one before
    /// until the asked one lands).
    private(set) var place: OEMLayerPlace?
    private var region: String?
    private(set) var scene: OEMScene3D?
    private var loading = false
    private var progress: OEMLayerProgress?
    private var failure: Failure?
    /// Raised by each load and by a leave: what an older one brings is dropped.
    private var request = 0

    private(set) var camera: OEMOrbitCamera?
    /// What the camera may do in the shown level (its region's top 2D zoom is the closest).
    private(set) var limits: OEMOrbitCamera.Limits?
    /// The shown region (its top zoom and its game-to-map transforms).
    private var shownRegion: OEMRegion?
    /// Each level's view when it was left (the camera and the floor), and
    /// each region's last level, for this run (never written to disk; a
    /// later page's 3D Map starts from them, `memory`).
    fileprivate struct View {
        let camera: OEMOrbitCamera
        let tier: Int?
    }
    private var views: [String: View] = [:]
    private var lastPlaces: [String: OEMLayerPlace] = [:]
    /// The 3D index the last levels were opened from: they open again only
    /// while it is the index (a newer one may list none of them).
    private var placesIndex: OEMLayerIndex?

    /// The levels' views (the shown one's as it is now) and the regions'
    /// last levels, which a later page's 3D Map starts from (`OEMPageMemory`).
    struct Memory {
        fileprivate let views: [String: View]
        fileprivate let places: [String: OEMLayerPlace]
        fileprivate let placesIndex: OEMLayerIndex?
    }

    var memory: Memory {
        var kept = views
        if let scene, let camera { kept[scene.level] = View(camera: camera, tier: tier) }
        return Memory(views: kept, places: lastPlaces, placesIndex: placesIndex)
    }

    /// Takes what an earlier page's 3D Map left, before any level opens here.
    func restore(_ memory: Memory) {
        views = memory.views
        lastPlaces = memory.places
        placesIndex = memory.placesIndex
    }

    /// Reduce Motion (the page's): no damping, and glides land at once.
    var reducesMotion: () -> Bool = { false }
    /// The camera came to rest: a drag's end (after its damping), a held
    /// gesture's end, a glide's landing.
    var onCameraSettled: (() -> Void)?
    /// A press on the disc: where it started and was last, whether it pans
    /// (Shift) or turns about `pivot`, whether it moved past the click's
    /// reach, and its last turn per second (yaw, tilt) and when it came;
    /// `follows`: it stopped Follow's move, which goes on once its turn rests.
    private struct Drag {
        let start: CGPoint
        var last: CGPoint
        let panning: Bool
        var moved = false
        let pivot: SIMD3<Float>
        let from: OEMOrbitCamera
        var velocity = SIMD2<Float>.zero
        var time: TimeInterval
        let follows: Bool
        /// The press stopped a glide, a damping or a reading's glide with the camera
        let cutMotion: Bool
    }
    private var drag: Drag?
    /// A turn's damping after its drag (about the drag's pivot; `follows`:
    /// Follow's move the drag stopped goes on once it rests), or a glide
    /// (`drawn`: how far along its path the last frame drew it, eased;
    /// `follows`: Follow's, to the player, which Follow's zoom and turn carry on).
    private enum Motion {
        case damping(velocity: SIMD2<Float>, pivot: SIMD3<Float>, last: TimeInterval, follows: Bool)
        case glide(from: OEMOrbitCamera, to: OEMOrbitCamera, start: TimeInterval, drawn: Float, follows: Bool)
    }
    private var motion: Motion?
    /// The frame timer: it runs only while a glide or a damping does.
    private var timer: WorkModeTimer?
    /// The floor tier picked (nil: every floor, M), and the view before the
    /// first pick, which M glides back to (OEM's `Eo`).
    private(set) var tier: Int?
    private var overview: OEMOrbitCamera?

    // MARK: State: the player

    /// The last reading and the way the arrow points (the page's, nil before
    /// the first move: north), in memory only.
    private(set) var reading: OEMScenePlayer.Reading?
    private var heading: SIMD2<Double>?
    /// The arrow as drawn now (its scene point and way), while its level shows.
    private(set) var drawnPlayer: (anchor: SIMD3<Float>, direction: SIMD2<Float>)?
    /// A reading's glide: the arrow's, and the camera with it while Follow
    /// keeps the player in the middle (its target, and the zoom Follow's
    /// press still makes when the reading came during its glide)
    private struct PlayerGlide {
        let from: SIMD3<Float>
        let to: SIMD3<Float>
        let turnFrom: SIMD2<Float>
        let turnTo: SIMD2<Float>
        let start: TimeInterval
        /// Nil once a gesture or a glide took the camera; Follow's zoom and
        /// turn, which pivot on the arrow, hand it on (`gestureMove(to:)`),
        /// and so does Follow's glide landing before it (`tick`)
        var camera: (from: OEMOrbitCamera, to: OEMOrbitCamera)?
        /// How far along its path the last frame drew it (eased).
        var drawn: Float = 0
    }
    private var playerGlide: PlayerGlide?
    private var playerTimer: WorkModeTimer?
    /// Follow keeps the player in the middle (the page's): turns, tilts and zooms pivot on it.
    private(set) var following = false
    /// The shown level opened on OEM's default fit (no view kept for it) and its arrow has not shown yet: with Follow,
    /// the arrow's first showing comes in to 2D's Follow zoom
    private var fitted = false
    /// Follow's press came while the arrow did not show (its level not yet shown): with Follow, its first showing comes
    /// in to 2D's Follow zoom
    private var pressWaits = false
    /// 2D's pulse ring over the arrow (made with the first reading).
    private var pulse: CALayer?
    /// Map's gate for idle loops (the pulse ring).
    var ambient: () -> Bool = { HUDRuntimeAppearance.ambientEnabled }

    // MARK: State: markers and names

    private var content: OEMRegionContent?
    private var types = OEMTypes(all: [:])
    private var icons: [String: CGImage] = [:]
    /// Raised by each new set of icons (the atlas draws its markers again).
    private var iconsRevision = 0
    /// The region's icon batch has landed (the page's 2D map loads it):
    /// until then no marker is laid out, so none shows without its icon.
    private var iconsReady = true
    private(set) var filter = OEMSurface.Filter()
    private var accent = HUDColor.yellow
    /// OEM's 地区名称显示: off hides every name of the 3D Map too.
    private(set) var showsNames = OEMRules.Display.showsNames
    private var places: OEMPlaces?
    /// The region's areas' names (a portal's name when it has none of its own).
    private var areaNames: [String: String] = [:]
    /// The point whose card is open (an index into the region's points).
    private(set) var selected: Int?
    /// The open ring; a turn, a tilt or a zoom closes it, a pan carries it.
    private(set) var spread: OEMSceneOverlay.Spread?
    /// The marker under the pointer (an index into the overlay's markers).
    private(set) var hovered: Int?
    /// The markers, names and ring laid out last, and the points and names it reads.
    private(set) var overlay: OEMSceneOverlay?
    private var placed: [OEMScenePoint] = []
    private var placedIndex: [Int: Int] = [:]
    private var names: [OEMSceneName] = []
    /// Raised by anything the overlay shows; a layout lands, and runs again while it is behind.
    private var layoutRevision = 0
    private var laying = false
    /// The paint queue's own: the atlas and the painter's pictures.
    private let atlas = OEMSpriteAtlas()
    private let pictures = OEMPointsPainter.Cache()
    /// The header's veil (`WorldMapCanvas.headerScrim`) and its texture
    private var veil: (image: CGImage, frame: CGRect)?
    private var veilTexture: MTLTexture?
    /// A layout landed (the page checks the card).
    var onOverlay: (() -> Void)?
    private(set) var landmarks = true
    /// Link kinds left out (nil: the mechanisms' paths).
    private(set) var hiddenLinks: Set<OEMLayerLevel.LinkKind?> = []
    private(set) var isActive = false
    private(set) var isShown = false
    private var contentsScale: CGFloat

    private var metal: CAMetalLayer?
    /// The hidden Metal layer still holds a left scene's last frame: it shows again only once a new frame is done.
    private var holdsStaleFrame = false
    private var presenter: HUDMetalPresenter<OEMSceneRenderer>?
    private var offscreen: MTLTexture?
    /// Cancelled when the page leaves: a frame still queued then is not drawn.
    private var frames = WorldMapPaintScheduler<OEMScene3D>.Cancellation()
    private let drawn = FrameCount()

    init(hooks: Hooks, contentsScale: CGFloat, cache: OEMSceneCache? = nil) {
        self.hooks = hooks
        self.contentsScale = contentsScale
        self.cache = cache ?? OEMSceneCache(work: hooks.build, deliver: hooks.deliver)
        HUDMotion.perform {
            layer.frame = CGRect(x: 0, y: 0, width: OEMProjection.side, height: OEMProjection.side)
            layer.backgroundColor = WorldMapCanvas.well
            layer.masksToBounds = true
            layer.isHidden = true
        }
        let deliver = hooks.deliver
        hooks.settled { [weak self] programs in deliver { self?.programsSettled(programs) } }
    }

    /// Frames handed to the GPU so far (tests).
    var framesDrawn: Int { drawn.value }
    /// The kept scenes' GPU memory and its share of the budget (tests and the benchmark).
    var keptSceneBytes: Int { cache.allocatedBytes }
    var sceneBudget: Int { cache.budget }
    /// The Metal layer, its drawables and targets are held (a hidden view lets go of them).
    var holdsFrames: Bool { presenter != nil }
    /// The shadow maps the renderer drew (tests).
    var shadowPassesForTesting: Int { presenter?.renderer.shadowPasses ?? 0 }
    /// The Metal layer while the page holds frames (tests).
    var metalLayerForTesting: CAMetalLayer? { metal }
    /// What the intro builds (`OEMIntro`): the Metal layer, which wipes up
    /// over the frame the scene draws anyway, and the player's pulse ring,
    /// which enters with the points.
    var introTargets: (picture: CALayer?, pulse: CALayer?) { (metal, pulse) }
    /// The offscreen target the frames are drawn into (tests and previews).
    var offscreenForTesting: MTLTexture? { offscreen }

    // MARK: Showing

    /// Starts the programs' one compile (the page's preparation, off any click).
    func prepare() { hooks.prepare() }

    /// The page shows the 3D Map (or the 2D map): its host shows or hides.
    /// Hidden it draws no frame and lays nothing out (a move lands where it
    /// was going, the ring hides), loads and all else kept; shown again, it
    /// lays out and draws what shows now.
    func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        HUDMotion.perform { layer.isHidden = !shown }
        if shown {
            requestLayout()
            requestFrame()
        } else {
            landMotion()
        }
        updatePulse()
    }

    // MARK: Areas

    /// Opens `place` of `region`: its kept scene at once, else its files
    /// and a build. An area already shown or on its way stays; one that
    /// failed, or whose load a leave cut short, is asked for again (the
    /// loader decides whether it may retry). `arrival` (a portal's, game
    /// metres in the level's frame) is moved into the map's window when the
    /// level shows; `tier` (a floor chosen on the 2D map) shows when the
    /// level has it, as a pick on the strip without its glide (after
    /// `onWantedTierShown`), every floor for 0 (M) or a floor the level
    /// lacks; with no `tier` the level shows its own floor
    func open(_ place: OEMLayerPlace, region: String, arrival: SIMD3<Double>? = nil, tier: Int? = nil) {
        self.arrival = arrival.map { (place.level, $0) }
        wantedTier = tier.map { (place.level, $0) }
        guard place != self.place || failure != nil || needsLoad else { showWantedTier(); return }
        self.place = place
        self.region = region
        failure = nil
        load()
    }
    /// Where a portal lands, kept until its level shows.
    private var arrival: (level: String, point: SIMD3<Double>)?
    /// The floor asked for with the level (the 2D map's), shown when the level shows
    private var wantedTier: (level: String, tier: Int)?

    /// The floor asked for with the level is about to show: the page ends
    /// Follow first, as for a floor picked on the strip (every floor shows
    /// while it is on)
    var onWantedTierShown: (() -> Void)?

    private func showWantedTier() {
        guard let wanted = wantedTier, let scene, scene.level == wanted.level else { return }
        wantedTier = nil
        let next = wanted.tier != 0 && scene.slabs.contains { $0.tier == wanted.tier } ? wanted.tier : nil
        if next != nil { onWantedTierShown?() }
        // As `pickTier` keeps it: the view before a first floor is kept for M, and every floor lets it go
        if next == nil { overview = nil } else if tier == nil { overview = camera }
        setTier(next)
    }

    /// The level that failed is asked for again (the page's retry), with the
    /// landing and the floor it was asked with
    func retry() {
        guard place != nil, failure != nil else { return }
        failure = nil
        load()
    }

    /// Another region opens: the shown scene leaves the disc (its view kept
    /// for a return, its scene in the cache) and nothing is drawn until the
    /// next scene lands.
    func leaveScene() {
        guard let shown = scene else { return }
        if let camera { views[shown.level] = View(camera: camera, tier: tier) }
        stopMotion()
        stopPlayerGlide()
        drag = nil
        drawnPlayer = nil
        overview = nil
        spread = nil
        hovered = nil
        scene = nil
        camera = nil
        limits = nil
        tier = nil
        refreshPoints()
        refreshNames()
        // Hidden until the next scene's first frame is on its way out: its last drawable never shows again.
        HUDMotion.perform { metal?.isHidden = true }
        holdsStaleFrame = metal != nil
        updatePulse()
        refreshStatus()
    }

    /// An area OEM's 3D index has no level for: nothing loads, and the line
    /// says so (`.notInIndex`) until another area opens.
    func openMissing(area: String, region: String) {
        if loading { hooks.cancelLoad() }
        request += 1
        loading = false
        cache.cancel()
        place = nil
        self.region = region
        failure = .notInIndex
        refreshStatus()
    }

    /// A one-off wait on the surface's clock (the page's empty wait; tests run it by hand).
    func schedule(_ delay: TimeInterval, _ work: @escaping () -> Void) -> WorkModeTimer { hooks.schedule(delay, false, 0, work) }

    /// OEM's 3D index once known, and its read (the loader's, kept or downloaded).
    var index: OEMLayerIndex? { hooks.index() }
    /// Reads the index; when none can be had, the status says why (`indexFailed`) until an area opens.
    func loadIndex(_ completion: @escaping (Result<OEMLayerIndex, OEMLayerFailure>) -> Void) { hooks.loadIndex(completion) }

    /// No index could be had: nothing loads, and the status says why.
    func indexFailed(_ reason: OEMLayerFailure) {
        if loading { hooks.cancelLoad() }
        request += 1
        loading = false
        cache.cancel()
        place = nil
        failure = Failure(reason)
        refreshStatus()
    }
    /// Whether `place` opens with no download (its files are kept).
    func isKept(_ place: OEMLayerPlace, completion: @escaping (Bool) -> Void) { hooks.isKept(place, landmarks, completion) }
    /// A region offers the 3D Map when the index lists one of its areas (assumed until the index is known).
    func offers3D(_ region: OEMRegion) -> Bool { index?.covers(region) ?? true }
    /// The 3D index's level for each of a region's areas (in the manifest's order).
    func levels(in region: OEMRegion) -> [(area: OEMSubregion, level: String)] {
        guard let index else { return [] }
        return region.subregions.compactMap { area in index.level(of: area.id).map { (area, $0) } }
    }

    private func load() {
        guard let place, let region, !programsFailed else { refreshStatus(); return }
        request += 1
        let token = request
        if loading { hooks.cancelLoad() }
        cache.cancel()
        if let kept = cache.scene(level: place.level, landmarks: landmarks) { install(kept); return }
        loading = true
        progress = nil
        refreshStatus()
        hooks.load(place, region, landmarks, { [weak self] progress in
            guard let self, self.request == token else { return }
            self.progress = progress
            self.refreshStatus()
        }, { [weak self] result in
            guard let self, self.request == token else { return }
            switch result {
            case .success(let area): self.build(area, token: token)
            case .failure(let failure): self.fail(Failure(failure))
            }
        })
    }

    private func build(_ area: OEMLayerArea, token: Int) {
        guard let device = HUDMetalDevice.shared?.device else { programsFailed = true; loading = false; refreshStatus(); return }
        cache.build(area, device: device) { [weak self] result in
            guard let self, self.request == token else { return }
            switch result {
            case .success(let scene): self.install(scene)
            case .failure(.cancelled): break
            case .failure: self.fail(.unavailable)
            }
        }
    }

    private func fail(_ failure: Failure) {
        loading = false
        self.failure = failure
        refreshStatus()
    }

    /// A scene lands. Another level than the one shown keeps the shown one's
    /// view for a return, and shows its own remembered view (camera and
    /// floor; every floor while following) or OEM's default fit on every floor
    private func install(_ scene: OEMScene3D) {
        loading = false
        if self.scene?.level != scene.level {
            stopMotion()
            stopPlayerGlide()
            drag = nil
            drawnPlayer = nil
            overview = nil
            if let shown = self.scene, let camera { views[shown.level] = View(camera: camera, tier: tier) }
            let window = self.window(for: scene)
            let limits = OEMOrbitCamera.Limits(scene: scene, closest: closestScale(scene), window: window)
            let kept = views[scene.level]
            fitted = kept == nil
            self.limits = limits
            camera = (kept?.camera ?? OEMOrbitCamera(fitting: scene, window: window)).clamped(limits)
            tier = following ? nil : kept?.tier.flatMap { tier in scene.slabs.contains { $0.tier == tier } ? tier : nil }
            if let arrival, arrival.level == scene.level, let shown = camera {
                camera = Self.framing(scene.placement.scene(arrival.point), in: shown, limits: limits, window: window)
            }
        }
        if arrival?.level == scene.level { arrival = nil }
        if let place, place.level == scene.level, let region {
            // Levels kept from another index are dropped (`rememberedPlace`).
            if placesIndex != index { lastPlaces = [:]; placesIndex = index }
            lastPlaces[region] = place
        }
        let changed = self.scene !== scene
        let fades = changed && self.scene != nil && self.scene?.level != scene.level
        self.scene = scene
        showWantedTier()
        if changed {
            spread = nil
            hovered = nil
            refreshPoints()
            refreshNames()
            requestLayout()
            // The player's level landed: its arrow shows (with Follow, the view goes to it).
            placePlayer(.cut, follows: following)
        }
        refreshStatus()
        if fades, isActive, !reducesMotion(), let metal {
            // Another area's scene fades in over the well (Core Animation's; no extra frame).
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0; fade.toValue = 1; fade.duration = OEMRules.Scene.areaFade; fade.timingFunction = HUDEasing.ease
            metal.add(fade, forKey: "oem.surface3d.areaFade")
        }
        requestFrame()
    }

    /// `camera` panned just enough that `point` shows inside the fit's share of the map's window.
    private static func framing(_ point: SIMD3<Float>, in camera: OEMOrbitCamera, limits: OEMOrbitCamera.Limits, window: CGRect) -> OEMOrbitCamera {
        let margin = 1 - CGFloat(OEMRules.Scene.fitShare)
        let room = window.insetBy(dx: window.width * margin / 2, dy: window.height * margin / 2), at = camera.project(point)
        let inside = CGPoint(x: min(max(at.x, room.minX), room.maxX), y: min(max(at.y, room.minY), room.maxY))
        guard inside != at else { return camera }
        return camera.panned(by: CGPoint(x: inside.x - at.x, y: inside.y - at.y), limits: limits)
    }

    /// The map's clear window on the disc (disc px, `OEMRules.Layout.mapWindow`).
    static func window(areaStrip: Bool, floorStrip: Bool) -> CGRect {
        OEMRules.Layout.mapWindow(areaStrip: areaStrip, floorStrip: floorStrip).offsetBy(dx: -WorldMapCanvas.mapFrame.minX, dy: -WorldMapCanvas.mapFrame.minY)
    }

    /// The window for `scene` in the shown region: clear of the area strip
    /// where the region has one, and of the floor strip where the level has
    /// floors to pick (the page's strips).
    func window(for scene: OEMScene3D) -> CGRect {
        Self.window(areaStrip: shownRegion.map { !$0.jumpAreas.isEmpty } ?? false, floorStrip: Set(scene.slabs.map(\.tier)).union([0]).count > 1)
    }

    /// OEM's default view of the shown level, fitted to its window (tests).
    var homeCamera: OEMOrbitCamera? { scene.map { OEMOrbitCamera(fitting: $0, window: window(for: $0)) } }

    /// The level a region showed last in this run (the page opens it on the
    /// region's return), while the 3D index it was opened from is the index.
    func rememberedPlace(in region: String) -> OEMLayerPlace? { placesIndex == index ? lastPlaces[region] : nil }

    /// The region the 3D Map was given last (`setRegion`).
    var regionID: String? { shownRegion?.id }

    /// The shown region: the closest zoom follows its top 2D zoom, and its
    /// areas' names in the manifest's `locale` name the portals that have none.
    func setRegion(_ next: OEMRegion?, locale: String) {
        let names = Dictionary((next?.subregions ?? []).map { ($0.id, $0.name(locale: locale) ?? $0.shortLabel(locale: locale)) }) { first, _ in first }
        guard next?.id != shownRegion?.id || names != areaNames else { return }
        shownRegion = next
        areaNames = names
        refreshPoints()
        refreshNames()
        requestLayout()
        guard let scene, let camera else { return }
        let limits = OEMOrbitCamera.Limits(scene: scene, closest: closestScale(scene), window: window(for: scene))
        self.limits = limits
        setCamera(camera.clamped(limits))
    }

    /// Box px per scene unit at the region's top 2D zoom (the closest).
    private func closestScale(_ scene: OEMScene3D) -> Float? { shownRegion.flatMap { scale(zoom: $0.maxZoom, scene) } }

    /// Box px per scene unit at the 2D `zoom`, through the level's own
    /// game-to-map transform (so the same ground shows as wide in both
    /// views); nil while the region is not known.
    func scale(zoom: Double, _ scene: OEMScene3D) -> Float? {
        guard let region = shownRegion, let transform = OEMLayerResolver.transform(of: scene.level, in: region) else { return nil }
        return Float(OEMProjection.scale(zoom, region: region) * CGFloat(region.pixelScale) * CGFloat(abs(transform.scaleX)))
    }

    /// The 2D zoom showing ground as wide as `camera` does (the 2D map's after a switch).
    func zoom(of camera: OEMOrbitCamera, _ scene: OEMScene3D) -> Double? {
        guard let region = shownRegion, let transform = OEMLayerResolver.transform(of: scene.level, in: region),
              camera.scale > 0, camera.scale.isFinite else { return nil }
        return OEMProjection.zoom(scale: CGFloat(camera.scale) / CGFloat(region.pixelScale * abs(transform.scaleX)), region: region)
    }

    private func programsSettled(_ programs: OEMScenePrograms?) {
        if let programs { self.programs = programs } else { programsFailed = true }
        budgetScenes()
        if isActive { makeFrames(); requestLayout(); requestFrame() }
        refreshStatus()
    }

    private func refreshStatus() {
        let next: Status
        if programsFailed {
            next = .failed(.unsupported)
        } else if let failure {
            next = .failed(failure)
        } else if let place, scene?.level == place.level, programs != nil {
            next = .ready
        } else if place != nil {
            next = .preparing(loading ? progress : nil)
        } else {
            next = .idle
        }
        guard next != status else { return }
        status = next
        onStatusChange?()
    }

    // MARK: What shows

    /// Puts the camera at `camera` (within the level's limits) at once; a glide or damping stops.
    func setCamera(_ camera: OEMOrbitCamera) {
        stopMotion()
        move(to: camera)
    }

    /// One step of a move: the camera within the limits, and a frame
    /// (`frame` false: the caller asks for it).
    private func move(to next: OEMOrbitCamera, frame: Bool = true) {
        guard scene != nil else { return }
        let clamped = limits.map(next.clamped) ?? next
        guard clamped != camera else { return }
        if spread != nil, let current = camera, clamped.yaw != current.yaw || clamped.elevation != current.elevation || clamped.scale != current.scale {
            closeSpread()
        }
        hovered = nil
        camera = clamped
        if frame { requestFrame() }
    }

    // MARK: Camera motion

    /// What a press did as it moved.
    enum DragMove { case none, turn, pan }

    var isDragging: Bool { drag != nil }
    /// A glide or a turn's damping runs.
    var isMoving: Bool { motion != nil }

    /// A press on the disc (box px): a glide or damping stops where it is.
    /// It turns and tilts about the floor point under it (OEM's `AA`), or
    /// with `panning` (Shift) moves the view with the pointer. Follow's move
    /// it stops goes on once its turn rests (a pan turns Follow off; a click,
    /// as on the 2D map, leaves it where it stopped).
    func beginDrag(at point: CGPoint, panning: Bool) {
        let follows = !panning && followMoves, cutMotion = motion != nil || playerGlide?.camera != nil
        stopMotion()
        guard let camera, point.x.isFinite, point.y.isFinite else {
            drag = nil
            if cutMotion { settle() }
            return
        }
        let pivot = panning ? .zero : followPivot ?? self.pivot(at: point)
        drag = Drag(start: point, last: point, panning: panning, pivot: pivot, from: camera, time: hooks.now(), follows: follows,
                    cutMotion: cutMotion)
        updatePulse()
    }

    /// Follow's move runs (its glide to the player, or a reading's glide with
    /// the camera), or waits for a turn's damping to rest.
    private var followMoves: Bool {
        switch motion {
        case .glide(_, _, _, _, true)?, .damping(_, _, _, true)?: return true
        default: return playerGlide?.camera != nil
        }
    }

    /// The press moved: once past `HUDMapGestures.dragThreshold` it turns
    /// (a disc's height of drag is a full turn) or pans
    @discardableResult func drag(to point: CGPoint) -> DragMove {
        guard var current = drag, let camera, let limits, point.x.isFinite, point.y.isFinite else { return .none }
        if !current.moved {
            guard abs(point.x - current.start.x) + abs(point.y - current.start.y) > HUDMapGestures.dragThreshold else { return .none }
            current.moved = true
        }
        let now = hooks.now()
        defer { current.last = point; current.time = now; drag = current }
        if current.panning {
            move(to: current.from.panned(by: CGPoint(x: point.x - current.start.x, y: point.y - current.start.y), limits: limits))
            return .pan
        }
        let turn = OEMRules.Scene.turnPerBoxPixel
        let next = camera.turned(yaw: -Float(point.x - current.last.x) * turn, elevation: Float(point.y - current.last.y) * turn,
                                 around: current.pivot, limits: limits)
        let step = SIMD2(next.yaw - camera.yaw, next.elevation - camera.elevation)
        current.velocity = step / Float(max(now - current.time, HUDRuntimeAppearance.currentFrameInterval))
        move(to: next)
        return .turn
    }

    /// The press ends: its start for a click, else nil; a turn damps out
    /// (not under Reduce Motion), and the camera settles once it rests. A
    /// click that stopped a move settles the camera where it stopped
    @discardableResult func endDrag() -> CGPoint? {
        guard let current = drag else { return nil }
        drag = nil
        guard current.moved else {
            if current.cutMotion { settle() } else { updatePulse() }
            return current.start
        }
        if current.panning || reducesMotion() || !startDamping(current) { turnRested(follows: current.follows) }
        return nil
    }

    /// A press's turn came to rest: Follow's move it stopped goes on while
    /// Follow is still on (a glide to the arrow, the zoom kept), which ends
    /// with the arrow in the middle and the camera settled; else the camera settles now.
    private func turnRested(follows: Bool) {
        if !(follows && following && glideToPlayer(zoomIn: false)) { settle() }
    }

    /// Drops a press without settling (input stopped); returns whether the
    /// camera moved (or the press stopped a move) and needs `endGesture`
    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        updatePulse()
        return current.moved || current.cutMotion
    }

    /// The wheel or a pinch: zooms by `factor` about the point under
    /// `point` (box px), or about the player while Follow is on (`gestureMove(to:)`).
    func zoom(at point: CGPoint, factor: Double) {
        guard let camera, let limits else { return }
        gestureMove(to: camera.zoomed(at: followPivot.map(camera.project) ?? point, factor: factor, limits: limits))
    }

    /// The arrows: the view moves `delta` box px.
    func pan(by delta: CGPoint) {
        guard let camera, let limits else { return }
        stopMotion()
        move(to: camera.panned(by: delta, limits: limits))
    }

    /// Shift and the arrows (and VoiceOver's rotation and tilt): turns and
    /// tilts about the floor point at the disc's centre, or the player while
    /// Follow is on (`gestureMove(to:)`).
    func turn(yaw: Float, elevation: Float) {
        guard let camera, let limits else { return }
        gestureMove(to: camera.turned(yaw: yaw, elevation: elevation, around: followPivot ?? pivot(at: OEMProjection.centre), limits: limits))
    }

    /// What turns, tilts and zooms pivot on while Follow is on (owner decision 7): the arrow.
    private var followPivot: SIMD3<Float>? { following ? drawnPlayer?.anchor : nil }

    /// A zoom's or a turn's step: the camera takes `next` at once and a glide
    /// or damping stops. While Follow is on (the step pivots on the arrow),
    /// Follow's move still running goes on from `next` on its own clock to
    /// where it was going, the arrow in the middle: Follow's glide to the
    /// player (`next`'s turn, tilt and zoom kept) from where its last frame
    /// drew it, on its running frame timer, landing at once when that frame
    /// drew its end, or a reading's glide's camera.
    private func gestureMove(to next: OEMOrbitCamera) {
        let follows = followPivot != nil, running = motion, follow = playerGlide?.camera, shown = camera
        motion = nil
        playerGlide?.camera = nil
        // The step's frame waits until the moves going on are set again: with none set, its pulse ring would show
        move(to: next, frame: false)
        defer { if camera != shown { requestFrame() } }
        if follows, let camera, case .glide(_, let to, let start, let drawn, true)? = running {
            var end = camera
            end.target = to.target
            guard drawn < 1 else { move(to: end, frame: false); finishMotion(); return }
            // The frame timer runs on: a new one would first fire a whole interval later, so steps closer than that would hold the glide.
            var from = camera
            from.target = Self.start(through: camera.target, to: to.target, at: drawn)
            motion = .glide(from: from, to: end, start: start, drawn: drawn, follows: true)
            return
        }
        stopMotion()
        // A turn's damping that waited to hand Follow's move on: it goes on from the step.
        if follows, case .damping(_, _, _, true)? = running { glideToPlayer(zoomIn: false); return }
        if follows, let camera, let follow, let glide = playerGlide, glide.drawn < 1 {
            // From the glide as drawn, which the arrow and the step's pivot show (the step's zoom kept)
            playerGlide?.camera = Self.carried(camera, to: follow.to.target, at: glide.drawn)
        }
    }

    /// Where a straight move to `end` starts so that it passes `now` when
    /// `eased` (below 1) of the way along: a move going on from a new view on its own clock.
    private static func start(through now: SIMD3<Float>, to end: SIMD3<Float>, at eased: Float) -> SIMD3<Float> {
        (now - end * eased) / (1 - eased)
    }

    /// A wheel, pinch or key gesture ended: the camera rests.
    func endGesture() { settle() }

    /// Glides to `next` (smoothstep over `floorGlide`; `follows`: Follow's
    /// to the player); under Reduce Motion, or while the page is away, it lands at once.
    func glide(to next: OEMOrbitCamera, follows: Bool = false) {
        guard let camera, let limits else { return }
        stopMotion()
        let end = next.clamped(limits)
        guard end != camera else { settle(); return }
        guard isActive, isShown, !reducesMotion() else { move(to: end); settle(); return }
        motion = .glide(from: camera, to: end, start: hooks.now(), drawn: 0, follows: follows)
        startTimer()
    }

    /// How far a glide begun at `start` is now (smoothstep over `floorGlide`).
    private func glideProgress(since start: TimeInterval) -> (done: Bool, eased: Float) {
        let t = Float(min(1, max(0, (hooks.now() - start) / OEMRules.Scene.floorGlide)))
        return (t >= 1, t * t * (3 - 2 * t))
    }

    /// Pressing 3D Map again: every floor, and a glide to OEM's default view.
    func resetView() {
        guard let scene else { return }
        overview = nil
        setTier(nil)
        glide(to: OEMOrbitCamera(fitting: scene, window: window(for: scene)))
    }

    /// The scene point a turn pivots on, under `point` (box px): the first
    /// solid floor along the view (then a faded one), else the plane at the
    /// target's height, inside the level's box.
    private func pivot(at point: CGPoint) -> SIMD3<Float> {
        guard let scene, let camera else { return .zero }
        let (start, forward, length) = Self.sight(camera, scene, at: point)
        if let hit = firstFloor(from: start, along: forward, within: length) { return start + forward * hit.distance }
        let along = forward.y < 0 ? (camera.target.y - start.y) / forward.y : 0
        return simd_clamp(start + forward * along, scene.reach.minimum, scene.reach.maximum)
    }

    /// The floor point the view shows at the disc's centre and its floor's
    /// tier (where the 2D map opens after a switch, and on which floor): the
    /// player's while Follow keeps it there, on the floor the arrow stands on
    /// (M where none is near); else the first floor along the view there,
    /// solid before faded as a turn's pivot; where the view meets none, where
    /// it first passes under one through a gap the floors leave open (a
    /// cliff's face, a building's footprint), that one; where it passes under
    /// none either, the floor point drawn nearest the centre (`nearestFloor`);
    /// nil where no floor draws on the disc
    var centreFloor: (point: SIMD3<Float>, tier: Int)? {
        guard let scene else { return nil }
        if let followPivot { return (followPivot, reading.flatMap { scene.floor(atGame: $0.game) }.map { scene.tier(ofFloor: $0.floor) } ?? 0) }
        guard let camera else { return nil }
        let (start, forward, length) = Self.sight(camera, scene, at: OEMProjection.centre)
        if let hit = firstFloor(from: start, along: forward, within: length) { return (start + forward * hit.distance, scene.tier(ofFloor: hit.floor)) }
        if let under = scene.grid.under(from: start, along: forward, within: length) { return (start + forward * under.distance, scene.tier(ofFloor: under.floor)) }
        return nearestFloor(camera, scene, through: start, along: forward).map { ($0.point, scene.tier(ofFloor: $0.floor)) }
    }

    /// The floor point drawn nearest the disc's centre (a view's line through
    /// it, from `start` along `forward`), within the disc: the picked floor's
    /// (solid) before the faded ones, as `firstFloor`; any while every floor shows
    private func nearestFloor(_ camera: OEMOrbitCamera, _ scene: OEMScene3D, through start: SIMD3<Float>,
                              along forward: SIMD3<Float>) -> (point: SIMD3<Float>, floor: Int)? {
        let view = camera.view, radius = Float(OEMProjection.side / 2) / camera.scale, solid = solidFloors
        return scene.grid.nearest(to: start, along: forward, right: view.right, up: view.up, within: radius, floors: solid)
            ?? solid.flatMap { _ in scene.grid.nearest(to: start, along: forward, right: view.right, up: view.up, within: radius) }
    }

    /// The first floor a view's line meets: the picked floor's (solid)
    /// before the faded ones; any while every floor shows
    private func firstFloor(from start: SIMD3<Float>, along forward: SIMD3<Float>, within length: Float) -> OEMSceneGrid.Hit? {
        guard let scene else { return nil }
        let solid = solidFloors
        return scene.grid.hit(from: start, along: forward, within: length, floors: solid)
            ?? solid.flatMap { _ in scene.grid.hit(from: start, along: forward, within: length) }
    }

    /// The view's line through `point` (box px): its start before the
    /// level's box, its direction and its length across the box
    private static func sight(_ camera: OEMOrbitCamera, _ scene: OEMScene3D, at point: CGPoint) -> (start: SIMD3<Float>, forward: SIMD3<Float>, length: Float) {
        let forward = -camera.toCamera, depth = camera.depthRange(scene.reach)
        return (camera.unproject(point) + forward * depth.lowerBound, forward, depth.upperBound - depth.lowerBound)
    }

    /// The picked floor's floors, which show solid (nil while every floor shows)
    private var solidFloors: Set<Int>? {
        guard let scene else { return nil }
        return tier.map { picked in Set(scene.slabs.filter { $0.tier == picked }.map(\.floor)) }
    }

    /// A turn's damping after its drag (OEM's, by time): the drag's last
    /// turn per second, faded by the time since that move, turns on about
    /// the drag's pivot. False when what is left is too small to start.
    private func startDamping(_ drag: Drag) -> Bool {
        let now = hooks.now(), velocity = drag.velocity * Float(exp(-(now - drag.time) / OEMRules.Scene.dampingTime))
        guard isActive, isShown, !Self.rests(velocity) else { return false }
        motion = .damping(velocity: velocity, pivot: drag.pivot, last: now, follows: drag.follows)
        startTimer()
        return true
    }

    /// What a damping still turns moves the disc's rim less than `dampingRest`.
    private static func rests(_ velocity: SIMD2<Float>) -> Bool {
        simd_length(velocity) * Float(OEMRules.Scene.dampingTime) * Float(OEMProjection.side / 2) < OEMRules.Scene.dampingRest
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = hooks.schedule(HUDRuntimeAppearance.currentFrameInterval, true, 0) { [weak self] in self?.tick() }
    }

    /// The frame timer's step: the glide or the damping moves on with the clock.
    private func tick() {
        guard isActive, let motion, let camera, let limits else { stopMotion(); return }
        let now = hooks.now(), rules = OEMRules.Scene.self
        switch motion {
        case .damping(let velocity, let pivot, let last, let follows):
            let decay = Float(exp(-max(0, now - last) / rules.dampingTime))
            let step = velocity * Float(rules.dampingTime) * (1 - decay), left = velocity * decay
            move(to: camera.turned(yaw: step.x, elevation: step.y, around: pivot, limits: limits))
            if Self.rests(left) {
                stopMotion()
                turnRested(follows: follows)
            } else {
                self.motion = .damping(velocity: left, pivot: pivot, last: now, follows: follows)
            }
        case .glide(let from, let to, let start, _, let follows):
            let progress = glideProgress(since: start)
            move(to: OEMOrbitCamera.between(from, to, progress: progress.eased))
            guard progress.done else { self.motion = .glide(from: from, to: to, start: start, drawn: progress.eased, follows: follows); return }
            stopMotion()
            // Follow's glide lands before a reading's glide it went to: the camera goes on with that glide from here, so a
            // zoom or a turn about the arrow as drawn still ends with it in the middle (`gestureMove(to:)`)
            if follows, following, let glide = playerGlide, glide.camera == nil, glide.drawn < 1, let camera = self.camera {
                playerGlide?.camera = Self.carried(camera, to: glide.to, at: glide.drawn)
            }
            settle()
        }
    }

    private func finishMotion() {
        stopMotion()
        settle()
    }

    /// A glide or damping stops where it is, and its timer goes; a
    /// reading's glide leaves the camera where it is (`takeGlideCamera`)
    private func stopMotion() {
        timer?.invalidate()
        timer = nil
        motion = nil
        takeGlideCamera()
    }

    /// A gesture, a glide or Follow's end takes the camera from a reading's
    /// glide: the arrow glides on, and a glide that only moved the camera
    /// (Follow bringing a standing arrow back to the middle) ends, the ring
    /// showing again over the arrow while nothing else moves
    private func takeGlideCamera() {
        guard let glide = playerGlide, glide.camera != nil else { return }
        if glide.from == glide.to, glide.turnFrom == glide.turnTo {
            stopPlayerGlide()
            updatePulse()
        } else {
            playerGlide?.camera = nil
        }
    }

    /// The camera rests: the markers group again for a new turn, tilt or
    /// zoom (`regroups`).
    private func settle() {
        if let overlay, let camera, Self.regroups(overlay.camera, camera) { requestLayout() }
        updatePulse()
        onCameraSettled?()
    }

    /// Two views differ by a turn, a tilt or a zoom, which group the markers
    /// anew (a pan changes no distance on the disc).
    private static func regroups(_ one: OEMOrbitCamera, _ other: OEMOrbitCamera) -> Bool {
        one.yaw != other.yaw || one.elevation != other.elevation || one.scale != other.scale
    }

    /// Picks a floor tier (nil: every floor) where the camera is.
    func setTier(_ tier: Int?) {
        guard tier != self.tier else { return }
        self.tier = tier
        spread = nil
        hovered = nil
        requestLayout()
        requestFrame()
    }

    /// The floor strip's tiers in the shown level, OEM's order (highest first; 0 is M).
    var tiers: [Int] { Array(Set((scene?.slabs ?? []).map(\.tier)).union([0])).sorted(by: >) }

    /// The floor strip: a tier keeps the turn and tilt and glides to fit
    /// its slabs in `floorFit` of the view; the view before the first pick
    /// is kept, and M (nil) glides back to it (OEM's `Eo`).
    func pickTier(_ next: Int?) {
        guard next != tier, let camera else { return }
        if tier == nil { overview = camera }
        setTier(next)
        if let next {
            if let fit = fit(tier: next, from: camera) { glide(to: fit) }
        } else if let overview {
            self.overview = nil
            glide(to: overview)
        }
    }

    /// `camera` turned and tilted as it is, its target and zoom fitting the
    /// tier's floor boxes into `floorFit` of the map's window, centred on it.
    private func fit(tier picked: Int, from camera: OEMOrbitCamera) -> OEMOrbitCamera? {
        guard let scene else { return nil }
        let view = camera.view
        var low = SIMD3<Float>(repeating: .greatestFiniteMagnitude), high = -low
        for floor in Set(scene.slabs.filter({ $0.tier == picked }).map(\.floor)) {
            guard let box = scene.floorBoxes[floor] else { continue }
            for corner in 0..<8 {
                let p = OEMOrbitCamera.corner(corner, of: box)
                let along = SIMD3(simd_dot(p, view.right), simd_dot(p, view.up), simd_dot(p, view.forward))
                low = simd_min(low, along); high = simd_max(high, along)
            }
        }
        guard low.x <= high.x else { return nil }
        return camera.fitted(low: SIMD2(low.x, low.y), high: SIMD2(high.x, high.y), depth: (low.z + high.z) / 2, into: window(for: scene),
                             share: OEMRules.Scene.floorFit)
    }

    /// Shows or hides the landmarks; an area built without them loads them first.
    func setLandmarks(_ shown: Bool) {
        guard shown != landmarks else { return }
        landmarks = shown
        if needsLoad { load() }
        requestFrame()
    }

    func setHiddenLinks(_ hidden: Set<OEMLayerLevel.LinkKind?>) {
        guard hidden != hiddenLinks else { return }
        hiddenLinks = hidden
        requestFrame()
    }

    /// The kept scenes share what the frames leave of the 3D Map's GPU budget.
    private func budgetScenes() {
        guard let programs else { return }
        cache.budget = OEMRules.Scene.gpuBudget - programs.frameBytes(renderScale: contentsScale)
    }

    /// The HUD's backing scale: the drawable's side follows it.
    func setContentsScale(_ value: CGFloat) {
        guard value.isFinite, value > 0, value != contentsScale else { return }
        contentsScale = value
        budgetScenes()
        guard let programs, presenter != nil else { return }
        let side = programs.side(renderScale: value)
        HUDMotion.perform { metal?.drawableSize = CGSize(width: side, height: side) }
        if let target = hooks.target { offscreen.map { presenter?.release([$0]) }; offscreen = target(programs.device, side) }
        requestLayout()
        requestFrame()
    }

    // MARK: The player

    /// A reading (nil: none, or Recording mode). The arrow shows while its
    /// level is the shown one: it glides there over `Follow.glide`, and when
    /// `follows` (Follow on and the page's map free) the camera's target with
    /// it (yaw, tilt and zoom stay); a first reading, another level, a jump,
    /// a gap, Reduce Motion or `animated` false move it at once. With Follow
    /// the camera keeps its zoom: it comes in to at least 2D's Follow zoom
    /// only where the arrow first shows on a level opened on OEM's default
    /// fit, or after Follow's press that came before it showed. Standing
    /// still draws nothing, unless Follow glides the camera back to an arrow
    /// a gesture left off the middle, or the player goes online or offline.
    /// It points along `heading` (x and z in OEM's data frame, as `next`'s
    /// game), the way the page decided for both maps; nil: north.
    func setPlayer(_ next: OEMScenePlayer.Reading?, heading way: SIMD2<Double>? = nil, animated: Bool, follows: Bool = false) {
        guard let next, [next.game.x, next.game.y, next.game.z].allSatisfy(\.isFinite) else {
            reading = nil
            stopPlayerGlide()
            if drawnPlayer != nil { drawnPlayer = nil; requestFrame() }
            updatePulse()
            return
        }
        let previous = reading
        reading = next
        heading = way
        let step = animated && !reducesMotion() ? OEMScenePlayer.step(from: previous, to: next) : .cut
        placePlayer(step, follows: follows)
        guard previous?.online != next.online else { return }
        // Online or offline changes the arrow's look: a still step draws it now (the others draw their own frames)
        if step == .still, drawnPlayer != nil { requestFrame() }
        updatePulse()
    }

    /// Follow on or off (the page's). While it is on every floor shows
    /// (owner decision 9, OEM's way), and turns, tilts and zooms pivot on the player.
    func setFollowing(_ on: Bool) {
        guard on != following else { return }
        following = on
        guard on else { takeGlideCamera(); pressWaits = false; return }
        overview = nil
        wantedTier = nil
        setTier(nil)
    }

    /// Follow pressed: the view glides to the player, at least as close as
    /// 2D's Follow zoom; while the arrow does not show (its level not yet
    /// shown), the view comes in to that zoom where it first shows. False
    /// when the arrow does not show
    @discardableResult func followPlayer() -> Bool {
        let glides = glideToPlayer(zoomIn: true)
        pressWaits = !glides
        return glides
    }

    /// Follow's glide to the player (where a reading's glide takes it), at
    /// least as close as 2D's Follow zoom when `zoomIn`; false when the
    /// player's level does not show.
    @discardableResult private func glideToPlayer(zoomIn: Bool) -> Bool {
        guard let anchor = playerGlide?.to ?? drawnPlayer?.anchor, let camera else { return false }
        glide(to: centred(on: anchor, camera: camera, zoomIn: zoomIn), follows: true)
        return true
    }

    /// The player's scene point on its floor (the floor rule, section 9),
    /// or at the reading's height where no floor is near.
    private func playerAnchor(_ reading: OEMScenePlayer.Reading, in scene: OEMScene3D) -> SIMD3<Float> {
        var anchor = scene.placement.scene(reading.game)
        if let floor = scene.floor(atGame: reading.game) { anchor.y = floor.height }
        return anchor
    }

    /// The 2D map's up in the shown level, on the scene's x and z.
    private func north(_ scene: OEMScene3D) -> SIMD2<Float> {
        let transform = shownRegion.flatMap { OEMLayerResolver.transform(of: scene.level, in: $0) } ?? .identity
        return OEMScenePlayer.scene(OEMScenePlayer.north(transform))
    }

    /// `camera` with its target on `point`, and at least 2D's Follow zoom when `zoomIn`.
    private func centred(on point: SIMD3<Float>, camera: OEMOrbitCamera, zoomIn: Bool) -> OEMOrbitCamera {
        var next = camera
        next.target = point
        if zoomIn, let scene, let closer = scale(zoom: OEMRules.Follow.zoom, scene) { next.scale = max(camera.scale, closer) }
        return limits.map(next.clamped) ?? next
    }

    /// The arrow goes where the last reading puts it in the shown level (see `setPlayer`)
    private func placePlayer(_ step: OEMScenePlayer.Step, follows wanted: Bool) {
        guard let reading, let scene, scene.level == reading.level, let camera else {
            // Another level shows (or none yet): the arrow waits for its level.
            stopPlayerGlide()
            if drawnPlayer != nil { drawnPlayer = nil; requestFrame() }
            updatePulse()
            return
        }
        let target = playerAnchor(reading, in: scene), way = heading.map(OEMScenePlayer.scene) ?? north(scene)
        // Follow moves the camera only while nothing else does; its own glide to the player hands the camera to a moving
        // reading's glide, or takes a cut's new spot as its end
        var follows = wanted && drag == nil && motion == nil
        let retargets = wanted && drag == nil
        guard let current = drawnPlayer, step != .cut else {
            // With Follow the view keeps its zoom; it comes in to 2D's Follow zoom only where the arrow first shows on a
            // level opened on OEM's default fit, or after Follow's press that came before it showed
            let zoomIn = drawnPlayer == nil && (fitted || pressWaits)
            if drawnPlayer == nil { fitted = false; pressWaits = false }
            stopPlayerGlide()
            drawnPlayer = (target, way)
            if follows { move(to: centred(on: target, camera: camera, zoomIn: zoomIn), frame: false) }
            if retargets { retargetFollow(to: target) }
            requestFrame()
            return
        }
        // Standing still while a reading's glide runs, the glide goes on to
        // where it was going (the reading again, Follow's press); with Follow
        // it takes the camera on from where it is, as `gestureMove(to:)` hands it on.
        if step == .still, let glide = playerGlide, way == glide.turnTo, glide.drawn < 1 {
            if follows, glide.camera == nil { playerGlide?.camera = Self.carried(camera, to: glide.to, at: glide.drawn) }
            return
        }
        // Else standing still the arrow stays where it is drawn; Follow still
        // brings it back to the middle when a gesture left it off (2D's
        // Follow centres every reading), and its glide running already ends on it
        let still = step == .still && way == current.direction, goal = still ? current.anchor : target
        // A move while Follow's glide runs: that glide stops where its last frame drew it, and this reading's glide takes
        // the camera on from there with the arrow, with the zoom Follow's press still makes, on the reading's clock as the
        // 2D map's Follow does
        var lead = camera
        if retargets, !still, case .glide(_, let to, _, _, true)? = motion {
            stopMotion()
            follows = true
            lead = to
        }
        let rules = OEMRules.Scene.self, from = current.anchor, followed = centred(on: goal, camera: lead, zoomIn: false)
        let start = camera.project(from), end = camera.project(goal)
        // What moves on the disc: the arrow, and with Follow the scene as far as the camera can take the arrow's end
        // towards the middle (within the level's box: none where it already stands as close as it may)
        let moved = max(hypot(end.x - start.x, end.y - start.y), follows ? Self.sceneMove(from: camera, to: followed) : 0)
        if still, moved < rules.skipGlideBelow { return }
        let disc = CGRect(x: 0, y: 0, width: OEMProjection.side, height: OEMProjection.side)
        // Off the disc with Follow off, or a move too small to see, lands at once (off the disc with no frame).
        let seen = follows || disc.contains(start) || disc.contains(end)
        guard seen, moved >= rules.skipGlideBelow, isActive, isShown else {
            stopPlayerGlide()
            drawnPlayer = (goal, way)
            if follows { move(to: followed, frame: false) }
            // Follow's zoom or turn taken on lands at once: the camera settles, as Follow's glide would have
            if follows, Self.regroups(camera, lead) { settle() }
            if seen { requestFrame() }
            return
        }
        // A frame per `glideStep` device px of that move.
        let pixels = Float(programs.map { CGFloat($0.side(renderScale: contentsScale)) / OEMProjection.side } ?? contentsScale)
        let frames = max(1, min(rules.maximumGlideFrames, Int((Float(moved) * pixels / rules.glideStep).rounded(.up))))
        let interval = max(rules.followFrameInterval, OEMRules.Follow.glide / Double(frames))
        stopPlayerGlide()
        var carries = lead
        carries.target = goal
        playerGlide = PlayerGlide(from: from, to: goal, turnFrom: current.direction, turnTo: way, start: hooks.now(),
                                  camera: follows ? (camera, carries) : nil)
        playerTimer = hooks.schedule(interval, true, 0) { [weak self] in self?.playerTick() }
        updatePulse()
    }

    /// How far the scene moves on the disc from `camera` to `next` at most
    /// (box px): at the disc's corners, where a zoom moves it most (a pan
    /// moves it alike everywhere)
    private static func sceneMove(from camera: OEMOrbitCamera, to next: OEMOrbitCamera) -> CGFloat {
        let side = OEMProjection.side
        return [CGPoint.zero, CGPoint(x: side, y: 0), CGPoint(x: 0, y: side), CGPoint(x: side, y: side)].map { corner in
            let moved = next.project(camera.unproject(corner))
            return hypot(moved.x - corner.x, moved.y - corner.y)
        }.max() ?? 0
    }

    /// A reading's glide's camera from `camera` (as drawn now) to `point`,
    /// turn, tilt and zoom as drawn, passing `camera` at `drawn` of the
    /// glide's way (eased): it goes on on that glide's clock
    private static func carried(_ camera: OEMOrbitCamera, to point: SIMD3<Float>, at drawn: Float) -> (from: OEMOrbitCamera, to: OEMOrbitCamera) {
        var from = camera, end = camera
        end.target = point
        from.target = start(through: camera.target, to: point, at: drawn)
        return (from, end)
    }

    /// A cut while Follow's glide to the player runs: the glide takes
    /// `point` (where the arrow now stands) as its end, going on from where
    /// its last frame drew it on its own clock
    private func retargetFollow(to point: SIMD3<Float>) {
        guard case .glide(var from, let to, let start, let drawn, true)? = motion, drawn < 1, let camera else { return }
        let end = centred(on: point, camera: to, zoomIn: false)
        from.target = Self.start(through: camera.target, to: end.target, at: drawn)
        motion = .glide(from: from, to: end, start: start, drawn: drawn, follows: true)
    }

    /// A step of a reading's glide (`WorldMapLayerCoordinates.moveTiming`, as 2D's): one frame.
    private func playerTick() {
        guard isActive, let glide = playerGlide, camera != nil else { stopPlayerGlide(); return }
        let t = min(1, max(0, (hooks.now() - glide.start) / OEMRules.Follow.glide))
        // The last step lands within a clock tick of the glide's end, exactly where it was going.
        let done = t >= 1 - OEMRules.Scene.glideEndTolerance
        let eased = done ? 1 : Float(WorldMapLayerCoordinates.eased(t))
        drawnPlayer = done ? (glide.to, glide.turnTo)
            : (glide.from + (glide.to - glide.from) * eased, OEMScenePlayer.turned(glide.turnFrom, glide.turnTo, progress: eased))
        if let follow = glide.camera {
            move(to: done ? follow.to : OEMOrbitCamera.between(follow.from, follow.to, progress: eased), frame: false)
        }
        if done {
            stopPlayerGlide()
            // A glide that carried Follow's zoom or turn on lands as Follow's glide would: the camera settles
            if let follow = glide.camera, Self.regroups(follow.from, follow.to) { settle() }
        } else {
            playerGlide?.drawn = eased
        }
        requestFrame()
    }

    private func stopPlayerGlide() {
        playerTimer?.invalidate()
        playerTimer = nil
        playerGlide = nil
    }

    /// The pulse ring over the arrow (2D's loop, no frames): at the arrow's
    /// spot on the disc while nothing moves, under Map's gate for idle loops.
    private func updatePulse() {
        let moving = drag != nil || motion != nil || playerGlide != nil
        guard let drawn = drawnPlayer, let camera, isActive, isShown, !moving else {
            if let pulse, !pulse.isHidden { HUDMotion.perform { pulse.isHidden = true }; WorldMapPinMarker.setPulse(pulse, pulsing: false, selected: false) }
            return
        }
        let ring = pulse ?? makePulse(), at = camera.project(drawn.anchor)
        HUDMotion.perform {
            ring.position = at
            ring.opacity = reading?.online == false ? OEMRules.Position.offlineOpacity : 1
            ring.isHidden = false
        }
        WorldMapPinMarker.setPulse(ring, pulsing: !reducesMotion() && ambient(), selected: false)
    }

    /// Map's pin with only its pulse ring, in the player's colour, over the Metal layer.
    private func makePulse() -> CALayer {
        let marker = WorldMapPinMarker.make(name: "oem.surface3d.pulse", scale: OEMRules.Position.markerScale, contentsScale: contentsScale)
        HUDMotion.perform {
            for part in marker.sublayers ?? [] {
                part.isHidden = part.name != WorldMapPinMarker.pulseName
                (part as? CAShapeLayer)?.strokeColor = WorldMapPinArtwork.color(for: .player).cgColor
            }
            marker.isHidden = true
            layer.addSublayer(marker)
        }
        pulse = marker
        return marker
    }

    /// The pulse loop running (Map's count of idle loops).
    var pulseAnimationCount: Int { pulse.map { WorldMapPinMarker.pulseCount(in: $0) } ?? 0 }

    /// The motion setting changed: the ring follows.
    func refreshMotionPreference() { updatePulse() }

    /// The player's pictures for a frame: while its level shows and the programs have them.
    private func playerDraw(camera: OEMOrbitCamera, side: Int) -> OEMScenePlayer.Draw? {
        guard let drawn = drawnPlayer, let scene, let reading, reading.level == scene.level else { return nil }
        return OEMScenePlayer.draw(anchor: drawn.anchor, direction: drawn.direction, north: north(scene), camera: camera,
                                   pixels: Float(side) / Float(OEMProjection.side), online: reading.online)
    }

    // MARK: Markers and names

    /// The region's points landed (or went), and the types that draw them.
    func setContent(_ next: OEMRegionContent?, types: OEMTypes) {
        content = next
        self.types = types
        spread = nil
        hovered = nil
        refreshPoints()
        requestLayout()
    }

    /// The region's icons (the 2D map loads them; the markers draw with
    /// them), and whether its batch has landed (`ready`: the markers show).
    func setIcons(_ next: [String: CGImage], ready: Bool = true) {
        let changed = next.count != icons.count || next.contains(where: { icons[$0.key] !== $0.value })
        guard changed || ready != iconsReady else { return }
        if changed {
            icons = next
            iconsRevision += 1
        }
        iconsReady = ready
        requestLayout()
    }

    /// The filters, ticks, goals, stacking and route ends, as the 2D map's.
    /// An open ring keeps the members still shown, and closes below two.
    func setFilter(_ next: OEMSurface.Filter) {
        guard next != filter else { return }
        filter = next
        if let open = spread, let content {
            let kept = zip(open.members, open.spots).filter { content.points.indices.contains($0.0) && next.shows(content.points[$0.0], index: $0.0) }
            spread = kept.count > 1 ? OEMSceneOverlay.Spread(members: kept.map(\.0), spots: kept.map(\.1), anchor: open.anchor) : nil
        }
        requestLayout()
    }

    /// The theme colour of the goal, collected and count accents.
    func setAccent(_ value: CGColor) {
        guard value != accent else { return }
        accent = value
        requestLayout()
    }

    /// Place names on or off (OEM's 地区名称显示): the 3D Map's floor, site and portal names too.
    func setShowsNames(_ on: Bool) {
        guard on != showsNames else { return }
        showsNames = on
        requestLayout()
    }

    /// Place names in another locale (the site names the HUD has a name for).
    func setPlaces(_ next: OEMPlaces?) {
        guard next != places else { return }
        places = next
        refreshNames()
        requestLayout()
    }

    /// The point whose card is open (nil: none): it stands alone and is drawn last.
    func select(_ index: Int?) {
        guard index != selected else { return }
        selected = index
        hovered = nil
        requestLayout()
    }

    /// The header's veil over the markers, under the names (D47).
    func setHeaderScrim(_ image: CGImage?, frame: CGRect) {
        veil = image.map { ($0, frame) }
        veilTexture = nil
        requestFrame()
    }

    /// The area's points placed in the shown level (`OEMScene3D.place`).
    private func refreshPoints() {
        guard let scene, let content, let region = shownRegion, content.regionID == region.id else { placed = []; placedIndex = [:]; return }
        placed = scene.place(content.points, region: region)
        placedIndex = Dictionary(placed.enumerated().map { ($1.index, $0) }) { first, _ in first }
    }

    private func refreshNames() {
        names = scene?.names(locale: OEMLocale.requested(), places: places, areaNames: areaNames) ?? []
    }

    /// A point's place in 3D: its spot on the disc (box px) and its floor tier there.
    func screenPoint(of index: Int) -> CGPoint? {
        guard let camera, let at = placedIndex[index] else { return nil }
        return camera.project(placed[at].anchor)
    }
    func tier(of index: Int) -> Int? { placedIndex[index].map { placed[$0].tier } }

    /// Asks for a layout of what shows now; one runs at a time, and the
    /// latest state is laid out again when one lands behind it.
    private func requestLayout() {
        layoutRevision += 1
        startLayout()
    }

    private func startLayout() {
        guard !laying, isActive, isShown, let scene, let camera, let programs else { return }
        let density = CGFloat(programs.side(renderScale: contentsScale)) / OEMProjection.side
        let request = OEMSceneOverlay.Request(
            revision: layoutRevision, scene: scene, placed: iconsReady ? placed : [], points: content?.points ?? [], types: types, filter: filter, tier: tier,
            selected: selected, spread: spread, camera: camera, names: showsNames ? names : [], icons: icons, iconsRevision: iconsRevision,
            accent: accent, density: density, language: HUDTextLanguage.tag(), device: programs.device, queue: programs.queue)
        laying = true
        let atlas = self.atlas, pictures = self.pictures, deliver = hooks.deliver
        hooks.paint {
            let made = OEMSceneOverlay.make(request, atlas: atlas, cache: pictures)
            deliver { [weak self] in self?.overlayLanded(made) }
        }
    }

    /// A layout landed: shown unless the page left or the level changed;
    /// a newer state is laid out next.
    private func overlayLanded(_ made: OEMSceneOverlay) {
        laying = false
        guard isActive else { return }
        if made.scene === scene {
            // A layout with nothing to draw over one that drew nothing changes no pixel: no frame.
            let blank = made.sprites.isEmpty && made.lineRun == nil && (overlay.map { $0.sprites.isEmpty && $0.lineRun == nil } ?? true)
            overlay = made
            hovered = nil
            if !blank { requestFrame() }
            onOverlay?()
        }
        if made.revision != layoutRevision { startLayout() }
    }

    /// The marker under `point` (box px on the disc): OEM's hit squares,
    /// the centre nearest the point first (at equal distances a group, else
    /// the one drawn on top), skipping one a solid floor hides (one ray from
    /// its pulled anchor toward the camera, OEM's `ae`). None under a
    /// portal's name: it is drawn over the markers and takes the press.
    func marker(at point: CGPoint) -> OEMSceneOverlay.Marker? {
        markerIndex(at: point).flatMap { overlay?.markers[$0] }
    }

    func markerIndex(at point: CGPoint) -> Int? {
        guard let overlay, overlay.scene === scene, let camera, point.x.isFinite, point.y.isFinite, portal(at: point) == nil else { return nil }
        var found: [(index: Int, distance: CGFloat, group: Bool)] = []
        for (index, marker) in overlay.markers.enumerated() {
            let at = camera.project(marker.anchor), box = OEMPointsPainter.hitBox(framed: marker.framed)
            let offset = CGPoint(x: point.x - at.x, y: point.y - at.y)
            guard box.contains(offset) else { continue }
            found.append((index, hypot(offset.x - box.midX, offset.y - box.midY), marker.members.count > 1))
        }
        found.sort { $0.distance != $1.distance ? $0.distance < $1.distance : $0.group != $1.group ? $0.group : $0.index > $1.index }
        return found.first { !isHidden(overlay.markers[$0.index]) }?.index
    }

    /// A solid floor stands between the marker's pulled anchor and the camera.
    private func isHidden(_ marker: OEMSceneOverlay.Marker) -> Bool {
        guard !marker.over, let scene, let camera else { return false }
        let toward = camera.toCamera, depth = camera.depthRange(scene.reach)
        return scene.grid.hit(from: marker.anchor + toward * OEMRules.Scene.iconPull, along: toward, within: depth.upperBound - depth.lowerBound,
                              floors: solidFloors) != nil
    }

    /// The portal whose name (or arrow) is under `point` (box px).
    func portal(at point: CGPoint) -> OEMLayerLevel.Portal? {
        guard let overlay, overlay.scene === scene, let scene, let camera else { return nil }
        for name in overlay.shownNames.reversed() {
            guard let index = name.portal, scene.source.portals.indices.contains(index) else { continue }
            let at = camera.project(name.anchor)
            if name.box.contains(CGPoint(x: point.x - at.x, y: point.y - at.y)) { return scene.source.portals[index] }
        }
        return nil
    }

    /// The pointer over the disc (box px; nil: off it): the marker under
    /// it shows lifted with OEM's ring; nothing while a press or a move runs.
    func hover(at point: CGPoint?) {
        let index = point.flatMap { drag == nil && motion == nil ? markerIndex(at: $0) : nil }
        guard index != hovered else { return }
        hovered = index
        requestFrame()
    }

    /// The hovered marker drawn again over the rest: lifted, over OEM's
    /// ring (a framed one's), faded with it when collected; none on the card's point.
    private var hoverSprites: [OEMSceneOverlay.Sprite] {
        guard let overlay, overlay.scene === scene, let hovered, overlay.markers.indices.contains(hovered) else { return [] }
        let marker = overlay.markers[hovered]
        guard marker.members != selected.map({ [$0] }) else { return [] }
        let m = OEMRules.Marker.self, cluster = marker.members.count > 1
        let lift = Float(((cluster ? m.clusterHoverLift : m.hoverLift) * overlay.density).rounded())
        var items: [OEMSceneOverlay.Sprite] = []
        if OEMPointsPainter.hoverRing(framed: marker.framed, cluster: cluster, goal: marker.look.goal) != nil, let ring = overlay.rings[cluster],
           !marker.sprites.isEmpty {
            let first = overlay.sprites[marker.sprites.lowerBound]
            let fade = marker.look.collected ? Float(m.collectedAlpha) : 1
            items.append(OEMSceneOverlay.Sprite(x: first.x, y: first.y, z: first.z, pull: first.pull, rect: ring.rect - SIMD4(0, lift, 0, 0), uv: ring.uv,
                                                alpha: fade, flags: first.flags, turn: .zero))
        }
        for k in marker.sprites {
            var sprite = overlay.sprites[k]
            sprite.rect.y -= lift
            items.append(sprite)
        }
        return items
    }

    /// Spreads a group's points in a ring round its spot on the disc
    /// (2D's ring offsets), each its own marker over everything.
    func spread(_ marker: OEMSceneOverlay.Marker) {
        guard marker.group.count > 1, let camera else { return }
        let view = camera.view, width = CGFloat(OEMGrouping.width(types[marker.type])) + HUDMetric.rowGap
        let across = view.right / camera.scale, down = -view.up / camera.scale
        let spots = OEMPointsPainter.ringOffsets(count: marker.group.count, width: width).map { offset -> SIMD3<Float> in
            marker.anchor + across * Float(offset.x) + down * Float(offset.y)
        }
        let next = OEMSceneOverlay.Spread(members: marker.group, spots: spots, anchor: marker.anchor)
        guard next != spread else { return }
        spread = next
        hovered = nil
        requestLayout()
    }

    /// Closes the ring; returns whether one was open.
    @discardableResult func closeSpread() -> Bool {
        guard spread != nil else { return false }
        spread = nil
        hovered = nil
        requestLayout()
        return true
    }

    /// The open ring's markers on the disc (their hit squares, box px), or nil.
    var ringFrame: CGRect? {
        guard let spread, let camera, let first = spread.members.first, let points = content?.points, points.indices.contains(first) else { return nil }
        let framed = types[points[first].type]?.noFrame != true
        return spread.spots.reduce(CGRect.null) { frame, spot in
            let at = camera.project(spot)
            return frame.union(OEMPointsPainter.hitBox(framed: framed).offsetBy(dx: at.x, dy: at.y))
        }
    }

    /// The veil as a sprite over the disc (device px), its texture made once.
    private func veilSprite(programs: OEMScenePrograms, side: Int) -> (texture: MTLTexture, sprite: OEMSceneOverlay.Sprite)? {
        guard let veil else { return nil }
        if veilTexture == nil { veilTexture = OEMSpriteAtlas.texture(veil.image, device: programs.device) }
        guard let texture = veilTexture else { return nil }
        let k = Float(side) / Float(OEMProjection.side), frame = veil.frame
        return (texture, OEMSceneOverlay.Sprite(x: 0, y: 0, z: 0, pull: 0,
                                                rect: SIMD4(Float(frame.minX) * k, Float(frame.minY) * k, Float(frame.width) * k, Float(frame.height) * k),
                                                uv: SIMD4(0, 0, 1, 1), alpha: 1, flags: OEMSceneOverlay.Flags.over | OEMSceneOverlay.Flags.screen, turn: .zero))
    }

    // MARK: Frames

    /// The page shows: frames may be drawn again, and an area a leave cut short loads again.
    func activate() {
        guard !isActive else { return }
        isActive = true
        frames = WorldMapPaintScheduler<OEMScene3D>.Cancellation()
        hooks.prepare()
        makeFrames()
        if needsLoad { load() }
        requestLayout()
        requestFrame()
        updatePulse()
    }

    /// An area asked for whose scene (with the landmarks when they show) is
    /// not there and is not on its way, nor failed.
    private var needsLoad: Bool {
        guard let place, failure == nil, !loading else { return false }
        guard let scene, scene.level == place.level else { return true }
        return landmarks && !scene.withLandmarks
    }

    /// The page leaves, or the 3D Map is left: no frame is drawn from now on
    /// (one still queued is dropped), and a load or build under way stops,
    /// shown or not (a first download under the page's loader too:
    /// `resumeLoad` starts it again). The last frame stays on screen through the page's transition.
    func deactivate() {
        stopLoad()
        guard isActive else { refreshStatus(); return }
        isActive = false
        frames.cancel()
        landMotion()
        hovered = nil
        updatePulse()
        refreshStatus()
    }

    /// The frame timers stop: a glide lands where it was going (a reading's
    /// with the camera it carries), a damping stops where it is, a press ends.
    private func landMotion() {
        let landing: OEMOrbitCamera?
        if case .glide(_, let to, _, _, _)? = motion { landing = to } else { landing = nil }
        if let glide = playerGlide {
            drawnPlayer = (glide.to, glide.turnTo)
            if let follow = glide.camera { camera = limits.map(follow.to.clamped) ?? follow.to }
        }
        stopMotion()
        stopPlayerGlide()
        drag = nil
        if let landing { move(to: landing) }
    }

    private func stopLoad() {
        guard loading else { return }
        loading = false
        request += 1
        hooks.cancelLoad()
        cache.cancel()
    }

    /// The asked area loads again when a leave cut its load short (the
    /// page's return to a 3D Map not yet shown; `activate` does it for a shown one).
    func resumeLoad() {
        if needsLoad { load() }
    }

    /// After the page's transition: the Metal layer, its drawables, the
    /// targets, the shadow map and every scene but the shown one go (after a
    /// frame still on the render queue); `activate` makes them again.
    func releaseFrames() {
        guard !isActive else { return }
        presenter?.release(offscreen.map { [$0] } ?? [])
        presenter = nil
        offscreen = nil
        HUDMotion.perform { metal?.removeFromSuperlayer() }
        metal = nil
        holdsStaleFrame = false
        cache.removeAll(except: scene)
        overlay = nil
        hovered = nil
        veilTexture = nil
        let atlas = self.atlas, pictures = self.pictures
        hooks.paint { atlas.use(nil); pictures.removeAll() }
    }

    /// The renderer, the Metal layer (hidden until its first frame) and, for
    /// tests and previews, the offscreen target.
    private func makeFrames() {
        guard presenter == nil, let programs else { return }
        presenter = HUDMetalPresenter(renderer: OEMSceneRenderer(programs: programs), framesInFlight: OEMRules.Scene.framesInFlight,
                                      label: "EndfieldHUD.OEMSurface3D.render", render: hooks.render, pacing: hooks.pacing)
        let side = programs.side(renderScale: contentsScale)
        offscreen = hooks.target?(programs.device, side)
        let metal = HUDMetalFrames.makeLayer(side: side, opaque: false)
        HUDMotion.perform {
            metal.device = programs.device
            metal.maximumDrawableCount = programs.drawableCount
            metal.frame = layer.bounds
            layer.addSublayer(metal)
        }
        self.metal = metal
    }

    /// Asks for a frame of what shows now (see the type's notes); none while hidden.
    private func requestFrame() {
        guard isActive, isShown, let programs, let scene, let camera, let presenter, let metal else { return }
        let side = programs.side(renderScale: contentsScale)
        var frame = OEMSceneFrame(scene: scene, camera: camera, side: side, tier: tier, landmarks: landmarks, hiddenLinks: hiddenLinks)
        frame.overlay = overlay?.scene === scene ? overlay : nil
        frame.veil = veilSprite(programs: programs, side: side)
        frame.hover = hoverSprites
        frame.player = playerDraw(camera: camera, side: side)
        updatePulse()
        let frames = self.frames, offscreen = self.offscreen, drawn = self.drawn
        // A new layer shows at once (it holds nothing yet); one holding a left scene's frame once this frame is done.
        if metal.isHidden, !holdsStaleFrame { HUDMotion.perform { metal.isHidden = false } }
        let reveal: ((MTLCommandBuffer) -> Void)? = holdsStaleFrame ? { [weak self] _ in HUDMainRunLoop.perform { self?.revealFrame() } } : nil
        presenter.request({ frame }, scene: scene, target: {
            guard !frames.isCancelled else { return nil }
            let target: HUDMetalFrames.Target?
            if let offscreen {
                target = HUDMetalFrames.Target(texture: offscreen, present: nil)
            } else if let drawable = metal.nextDrawable() {
                target = HUDMetalFrames.Target(texture: drawable.texture, present: { $0.present(drawable) })
            } else {
                target = nil
            }
            if target != nil { drawn.add() }
            return target
        }, completed: reveal)
    }

    /// A new scene's first frame is done: the layer that hid the left scene's shows.
    private func revealFrame() {
        guard holdsStaleFrame, isActive, let metal else { return }
        holdsStaleFrame = false
        HUDMotion.perform { metal.isHidden = false }
    }
}
