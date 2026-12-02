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
/// the clip and the rim fade), over the 2D map; the dark well is its
/// background, and the `CAMetalLayer` in it is clear where nothing is drawn.
/// The Metal layer exists while the page shows (`activate`) and goes with
/// its drawables, targets and shadow map when the page lets go of its
/// frames after leaving (`releaseFrames`); the shown area's scene stays
/// until the HUD closes, for a quick return.
///
/// An area opens (`open`) through the 3D loader (kept or downloaded, each
/// file checked), then its scene builds on `OEMScene3D.buildQueue` and
/// lands on the main thread; the scene before stays until then.
/// `status` says what the page shows: the line words a failure, which is
/// final until the page opens an area again (the loader paces retries).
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

        /// The line the page shows in place of the 3D Map.
        var line: String? {
            switch self {
            case .idle, .ready: return nil
            case .preparing: return L10n.text("Preparing 3D map", "正在准备 3D 地图")
            case .failed(.offline): return L10n.text("Connect to the internet to download the 3D map", "连接网络以下载 3D 地图")
            case .failed(.unavailable): return L10n.text("3D map data could not be loaded", "无法载入 3D 地图数据")
            case .failed(.notInIndex): return L10n.text("No 3D map for this area", "此区域没有 3D 地图")
            case .failed(.unsupported): return L10n.text("3D map is not available on this Mac", "此 Mac 无法使用 3D 地图")
            }
        }
    }

    /// What tests and previews inject; `live` is the app's.
    struct Hooks {
        typealias Load = (_ place: OEMLayerPlace, _ region: String, _ landmarks: Bool,
                          _ progress: @escaping (OEMLayerProgress) -> Void,
                          _ completion: @escaping (Result<OEMLayerArea, OEMLayerFailure>) -> Void) -> Void
        /// The 3D loader's area loads, and dropping those under way.
        var load: Load
        var cancelLoad: () -> Void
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
            Hooks(load: { [weak layers] place, region, landmarks, progress, completion in
                layers?.load(place, region: region, landmarks: landmarks, progress: progress, completion: completion)
            }, cancelLoad: { [weak layers] in layers?.cancel() })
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
    /// each region's last level, for this run (never written to disk).
    private struct View {
        let camera: OEMOrbitCamera
        let tier: Int?
    }
    private var views: [String: View] = [:]
    private var lastPlaces: [String: OEMLayerPlace] = [:]
    /// Reduce Motion (the page's): no damping, and glides land at once.
    var reducesMotion: () -> Bool = { false }
    /// The camera came to rest: a drag's end (after its damping), a held
    /// gesture's end, a glide's landing.
    var onCameraSettled: (() -> Void)?
    /// A press on the disc: where it started and was last, whether it pans
    /// (Shift) or turns about `pivot`, whether it moved past the click's
    /// reach, and its last turn per second (yaw, tilt) and when it came.
    private struct Drag {
        let start: CGPoint
        var last: CGPoint
        let panning: Bool
        var moved = false
        let pivot: SIMD3<Float>
        let from: OEMOrbitCamera
        var velocity = SIMD2<Float>.zero
        var time: TimeInterval
    }
    private var drag: Drag?
    /// A turn's damping after its drag (about the drag's pivot), or a glide.
    private enum Motion {
        case damping(velocity: SIMD2<Float>, pivot: SIMD3<Float>, last: TimeInterval)
        case glide(from: OEMOrbitCamera, to: OEMOrbitCamera, start: TimeInterval)
    }
    private var motion: Motion?
    /// The frame timer: it runs only while a glide or a damping does.
    private var timer: WorkModeTimer?
    /// The floor tier picked (nil: every floor, M).
    private(set) var tier: Int?

    // MARK: State: markers and names

    private var content: OEMRegionContent?
    private var types = OEMTypes(all: [:])
    private var icons: [String: CGImage] = [:]
    /// Raised by each new set of icons (the atlas draws its markers again).
    private var iconsRevision = 0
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
    /// The header's veil (`WorldMapSurface.headerScrim`) and its texture.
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
    /// The shadow maps the renderer drew (tests).
    var shadowPassesForTesting: Int { presenter?.renderer.shadowPasses ?? 0 }
    /// The Metal layer while the page holds frames (tests).
    var metalLayerForTesting: CAMetalLayer? { metal }
    /// The offscreen target the frames are drawn into (tests and previews).
    var offscreenForTesting: MTLTexture? { offscreen }

    // MARK: Showing

    /// Starts the programs' one compile (the page's preparation, off any click).
    func prepare() { hooks.prepare() }

    /// The page shows the 3D Map (or the 2D map): its host shows or hides.
    func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        HUDMotion.perform { layer.isHidden = !shown }
    }

    // MARK: Areas

    /// Opens `place` of `region`: its kept scene at once, else its files
    /// and a build. An area already shown or on its way stays; one that
    /// failed is asked for again (the loader decides whether it may retry).
    /// `arrival` (a portal's, game metres in the level's frame) is moved
    /// into the fit's circle when the level shows.
    func open(_ place: OEMLayerPlace, region: String, arrival: SIMD3<Double>? = nil) {
        self.arrival = arrival.map { (place.level, $0) }
        guard place != self.place || failure != nil else { return }
        self.place = place
        self.region = region
        failure = nil
        load()
    }
    /// Where a portal lands, kept until its level shows.
    private var arrival: (level: String, point: SIMD3<Double>)?

    private func load() {
        guard let place, let region, !programsFailed else { refreshStatus(); return }
        request += 1
        let token = request
        // Only a load of this surface's is dropped: the loader's cancel drops every waiter, the page's index read too.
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
    /// floor) or OEM's default fit on every floor.
    private func install(_ scene: OEMScene3D) {
        loading = false
        if self.scene?.level != scene.level {
            stopMotion()
            drag = nil
            if let shown = self.scene, let camera { views[shown.level] = View(camera: camera, tier: tier) }
            let limits = OEMOrbitCamera.Limits(scene: scene, closest: closestScale(scene))
            let kept = views[scene.level]
            self.limits = limits
            camera = (kept?.camera ?? OEMOrbitCamera(fitting: scene)).clamped(limits)
            tier = kept?.tier.flatMap { tier in scene.slabs.contains { $0.tier == tier } ? tier : nil }
            if let arrival, arrival.level == scene.level, let shown = camera { camera = Self.framing(scene.placement.scene(arrival.point), in: shown, limits: limits) }
        }
        if arrival?.level == scene.level { arrival = nil }
        if let place, place.level == scene.level, let region { lastPlaces[region] = place }
        let changed = self.scene !== scene
        self.scene = scene
        if changed {
            spread = nil
            hovered = nil
            refreshPoints()
            refreshNames()
            requestLayout()
        }
        refreshStatus()
        requestFrame()
    }

    /// `camera` panned just enough that `point` shows inside the fit's circle.
    private static func framing(_ point: SIMD3<Float>, in camera: OEMOrbitCamera, limits: OEMOrbitCamera.Limits) -> OEMOrbitCamera {
        let at = camera.project(point), centre = OEMProjection.centre, reach = CGFloat(OEMRules.Scene.fitRadius) * OEMProjection.side / 2
        let offset = CGPoint(x: at.x - centre.x, y: at.y - centre.y), distance = hypot(offset.x, offset.y)
        guard distance > reach else { return camera }
        let share = 1 - reach / distance
        return camera.panned(by: CGPoint(x: -offset.x * share, y: -offset.y * share), limits: limits)
    }

    /// The level a region showed last in this run (the page opens it on the region's return).
    func rememberedPlace(in region: String) -> OEMLayerPlace? { lastPlaces[region] }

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
        let limits = OEMOrbitCamera.Limits(scene: scene, closest: closestScale(scene))
        self.limits = limits
        setCamera(camera.clamped(limits))
    }

    /// Box px per scene unit at the region's top 2D zoom, through the
    /// level's own game-to-map transform (so the same ground shows as wide
    /// in both views); nil while the region is not known.
    private func closestScale(_ scene: OEMScene3D) -> Float? {
        guard let region = shownRegion, let transform = OEMLayerResolver.transform(of: scene.level, in: region) else { return nil }
        return Float(OEMProjection.scale(region.maxZoom, region: region) * CGFloat(region.pixelScale) * CGFloat(abs(transform.scaleX)))
    }

    private func programsSettled(_ programs: OEMScenePrograms?) {
        if let programs { self.programs = programs } else { programsFailed = true }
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

    /// One step of a move: the camera within the limits, and a frame.
    private func move(to next: OEMOrbitCamera) {
        guard scene != nil else { return }
        let clamped = limits.map(next.clamped) ?? next
        guard clamped != camera else { return }
        if spread != nil, let current = camera, clamped.yaw != current.yaw || clamped.elevation != current.elevation || clamped.scale != current.scale {
            closeSpread()
        }
        hovered = nil
        camera = clamped
        requestFrame()
    }

    // MARK: Camera motion

    /// What a press did as it moved.
    enum DragMove { case none, turn, pan }

    var isDragging: Bool { drag != nil }
    /// A glide or a turn's damping runs.
    var isMoving: Bool { motion != nil }

    /// A press on the disc (box px): a glide or damping stops where it is.
    /// It turns and tilts about the floor point under it (OEM's `AA`), or
    /// with `panning` (Shift) moves the view with the pointer.
    func beginDrag(at point: CGPoint, panning: Bool) {
        stopMotion()
        guard let camera, point.x.isFinite, point.y.isFinite else { drag = nil; return }
        drag = Drag(start: point, last: point, panning: panning, pivot: pivot(at: point), from: camera, time: hooks.now())
    }

    /// The press moved: once past `WorldMapSurface.dragThreshold` it turns
    /// (a disc's height of drag is a full turn) or pans.
    @discardableResult func drag(to point: CGPoint) -> DragMove {
        guard var current = drag, let camera, let limits, point.x.isFinite, point.y.isFinite else { return .none }
        if !current.moved {
            guard abs(point.x - current.start.x) + abs(point.y - current.start.y) > WorldMapSurface.dragThreshold else { return .none }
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
    /// (not under Reduce Motion), and the camera settles once it rests.
    @discardableResult func endDrag() -> CGPoint? {
        guard let current = drag else { return nil }
        drag = nil
        guard current.moved else { return current.start }
        if current.panning || reducesMotion() || !startDamping(current) { settle() }
        return nil
    }

    /// Drops a press without settling (input stopped); returns whether the camera moved.
    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        return current.moved
    }

    /// The wheel or a pinch: zooms by `factor` about the point under `point` (box px).
    func zoom(at point: CGPoint, factor: Double) {
        guard let camera, let limits else { return }
        stopMotion()
        move(to: camera.zoomed(at: point, factor: factor, limits: limits))
    }

    /// The arrows: the view moves `delta` box px.
    func pan(by delta: CGPoint) {
        guard let camera, let limits else { return }
        stopMotion()
        move(to: camera.panned(by: delta, limits: limits))
    }

    /// Shift and the arrows: turns and tilts about the floor point at the disc's centre.
    func turn(yaw: Float, elevation: Float) {
        guard let camera, let limits else { return }
        stopMotion()
        move(to: camera.turned(yaw: yaw, elevation: elevation, around: pivot(at: OEMProjection.centre), limits: limits))
    }

    /// A wheel, pinch or key gesture ended: the camera rests.
    func endGesture() { settle() }

    /// Glides to `next` (smoothstep over `floorGlide`); under Reduce Motion,
    /// or while the page is away, it lands at once.
    func glide(to next: OEMOrbitCamera) {
        guard let camera, let limits else { return }
        stopMotion()
        let end = next.clamped(limits)
        guard end != camera else { settle(); return }
        guard isActive, !reducesMotion() else { move(to: end); settle(); return }
        motion = .glide(from: camera, to: end, start: hooks.now())
        startTimer()
    }

    /// Pressing 3D Map again: every floor, and a glide to OEM's default view.
    func resetView() {
        guard let scene else { return }
        setTier(nil)
        glide(to: OEMOrbitCamera(fitting: scene))
    }

    /// The scene point a turn pivots on, under `point` (box px): the first
    /// solid floor along the view (then a faded one), else the plane at the
    /// target's height, inside the level's box.
    private func pivot(at point: CGPoint) -> SIMD3<Float> {
        guard let scene, let camera else { return .zero }
        let forward = -camera.toCamera, depth = camera.depthRange(scene.reach)
        let start = camera.unproject(point) + forward * depth.lowerBound, length = depth.upperBound - depth.lowerBound
        let solid = tier.map { picked in Set(scene.slabs.filter { $0.tier == picked }.map(\.floor)) }
        let hit = scene.grid.hit(from: start, along: forward, within: length, floors: solid)
            ?? solid.flatMap { _ in scene.grid.hit(from: start, along: forward, within: length) }
        if let hit { return start + forward * hit.distance }
        let along = forward.y < 0 ? (camera.target.y - start.y) / forward.y : 0
        return simd_clamp(start + forward * along, scene.reach.minimum, scene.reach.maximum)
    }

    /// A turn's damping after its drag (OEM's, by time): the drag's last
    /// turn per second, faded by the time since that move, turns on about
    /// the drag's pivot. False when what is left is too small to start.
    private func startDamping(_ drag: Drag) -> Bool {
        let now = hooks.now(), velocity = drag.velocity * Float(exp(-(now - drag.time) / OEMRules.Scene.dampingTime))
        guard isActive, !Self.rests(velocity) else { return false }
        motion = .damping(velocity: velocity, pivot: drag.pivot, last: now)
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
        case .damping(let velocity, let pivot, let last):
            let decay = Float(exp(-max(0, now - last) / rules.dampingTime))
            let step = velocity * Float(rules.dampingTime) * (1 - decay), left = velocity * decay
            move(to: camera.turned(yaw: step.x, elevation: step.y, around: pivot, limits: limits))
            if Self.rests(left) { finishMotion() } else { self.motion = .damping(velocity: left, pivot: pivot, last: now) }
        case .glide(let from, let to, let start):
            let t = Float(min(1, max(0, (now - start) / rules.floorGlide)))
            move(to: OEMOrbitCamera.between(from, to, progress: t * t * (3 - 2 * t)))
            if t >= 1 { finishMotion() }
        }
    }

    private func finishMotion() {
        stopMotion()
        settle()
    }

    /// A glide or damping stops where it is, and its timer goes.
    private func stopMotion() {
        timer?.invalidate()
        timer = nil
        motion = nil
    }

    /// The camera rests: the markers group again for a new turn, tilt or
    /// zoom (a pan changes no distance on the disc).
    private func settle() {
        if let overlay, let camera, overlay.camera.yaw != camera.yaw || overlay.camera.elevation != camera.elevation || overlay.camera.scale != camera.scale {
            requestLayout()
        }
        onCameraSettled?()
    }

    /// Picks a floor tier (nil: every floor).
    func setTier(_ tier: Int?) {
        guard tier != self.tier else { return }
        self.tier = tier
        spread = nil
        hovered = nil
        requestLayout()
        requestFrame()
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

    /// The HUD's backing scale: the drawable's side follows it.
    func setContentsScale(_ value: CGFloat) {
        guard value.isFinite, value > 0, value != contentsScale else { return }
        contentsScale = value
        guard let programs, presenter != nil else { return }
        let side = programs.side(renderScale: value)
        HUDMotion.perform { metal?.drawableSize = CGSize(width: side, height: side) }
        if let target = hooks.target { offscreen.map { presenter?.release([$0]) }; offscreen = target(programs.device, side) }
        requestLayout()
        requestFrame()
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

    /// The region's icons (the 2D map loads them; the markers draw with them).
    func setIcons(_ next: [String: CGImage]) {
        guard next.count != icons.count || next.contains(where: { icons[$0.key] !== $0.value }) else { return }
        icons = next
        iconsRevision += 1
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
        guard !laying, isActive, let scene, let camera, let programs else { return }
        let density = CGFloat(programs.side(renderScale: contentsScale)) / OEMProjection.side
        let request = OEMSceneOverlay.Request(
            revision: layoutRevision, scene: scene, placed: placed, points: content?.points ?? [], types: types, filter: filter, tier: tier,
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
    /// its pulled anchor toward the camera, OEM's `ae`).
    func marker(at point: CGPoint) -> OEMSceneOverlay.Marker? {
        markerIndex(at: point).flatMap { overlay?.markers[$0] }
    }

    func markerIndex(at point: CGPoint) -> Int? {
        guard let overlay, overlay.scene === scene, let camera, point.x.isFinite, point.y.isFinite else { return nil }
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
        let solid = tier.map { picked in Set(scene.slabs.filter { $0.tier == picked }.map(\.floor)) }
        return scene.grid.hit(from: marker.anchor + toward * OEMRules.Scene.iconPull, along: toward, within: depth.upperBound - depth.lowerBound,
                              floors: solid) != nil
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
    }

    /// An area asked for whose scene (with the landmarks when they show) is
    /// not there and is not on its way, nor failed.
    private var needsLoad: Bool {
        guard let place, failure == nil, !loading else { return false }
        guard let scene, scene.level == place.level else { return true }
        return landmarks && !scene.withLandmarks
    }

    /// The page leaves: no frame is drawn from now on (one still queued is
    /// dropped), and loads and builds under way stop. The last frame stays
    /// on screen through the page's transition.
    func deactivate() {
        guard isActive else { return }
        isActive = false
        frames.cancel()
        // The frame timer stops: a glide lands where it was going, a damping stops where it is.
        let landing: OEMOrbitCamera?
        if case .glide(_, let to, _)? = motion { landing = to } else { landing = nil }
        stopMotion()
        drag = nil
        hovered = nil
        if let landing { move(to: landing) }
        if loading {
            loading = false
            request += 1
            hooks.cancelLoad()
            cache.cancel()
        }
        refreshStatus()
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

    /// Asks for a frame of what shows now (see the type's notes).
    private func requestFrame() {
        guard isActive, let programs, let scene, let camera, let presenter, let metal else { return }
        let side = programs.side(renderScale: contentsScale)
        var frame = OEMSceneFrame(scene: scene, camera: camera, side: side, tier: tier, landmarks: landmarks, hiddenLinks: hiddenLinks)
        frame.overlay = overlay?.scene === scene ? overlay : nil
        frame.veil = veilSprite(programs: programs, side: side)
        frame.hover = hoverSprites
        let frames = self.frames, offscreen = self.offscreen, drawn = self.drawn
        if metal.isHidden { HUDMotion.perform { metal.isHidden = false } }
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
        })
    }
}
