import AppKit
import Metal
import QuartzCore
import simd

/// The 3D Map's Overview in the centre disc (owner decision 1): OEM's
/// white-model Diorama of the shown region (`OEMOverviewScene`), its
/// switch inside the 3D Map, off by default and kept per region by the
/// page. No points, no arrow: the level the player stands in is lit as
/// OEM lights the one under the pointer, and a press on a level opens that
/// area in the 3D Map (the page's).
///
/// Layers: a host the disc's size over the 3D Map's (the dark well its
/// background), the `CAMetalLayer` in it clear where nothing is drawn, and
/// the areas' names over it (2D's area-name look), shown while the camera
/// rests, hidden while it moves. The Metal layer exists while the page
/// shows (`activate`) and goes with its drawables and targets when the page
/// lets go of its frames (`releaseFrames`); the shown region's Overview
/// stays until the HUD closes.
///
/// A region opens (`open`) through the 3D loader (its pack kept, else
/// downloaded on this first use, each file checked), builds on
/// `OEMScene3D.buildQueue` and lands on the main thread. `status` says
/// what the page shows (the 3D Map's: its loader, or a line).
///
/// The camera is OEM's on its panel: from the default view a drag turns up
/// to `yawRange` and tilts up to `pitchRange`, Shift pans, the wheel and
/// pinches zoom at the pointer from the fit in to `closestHalfHeight`;
/// each region keeps its view for this run. No damping and no glide: a
/// frame is drawn only for a change (a move, a level lit, a landing), never
/// on a timer.
final class OEMOverview3D {
    typealias Executor = HUDMetalFrames.Executor
    typealias Status = OEMSurface3D.Status

    /// What tests and previews inject; `live` is the app's.
    struct Hooks {
        typealias Load = (_ region: String, _ progress: @escaping (OEMLayerProgress) -> Void,
                          _ completion: @escaping (Result<OEMOverviewDownload, OEMLayerFailure>) -> Void) -> Void
        var load: Load
        var cancelLoad: () -> Void
        var build: Executor = { OEMScene3D.buildQueue.async(execute: $0) }
        var deliver: Executor = { DispatchQueue.main.async(execute: $0) }
        var render: Executor?
        var pacing = HUDMetalPresenter<OEMOverviewRenderer>.Pacing()
        var target: ((MTLDevice, Int) -> MTLTexture?)?
        var prepare: () -> Void = { OEMOverviewPrograms.prepare() }
        var settled: (@escaping (OEMOverviewPrograms?) -> Void) -> Void = { OEMOverviewPrograms.whenSettled($0) }

        init(load: @escaping Load, cancelLoad: @escaping () -> Void) {
            self.load = load
            self.cancelLoad = cancelLoad
        }

        static func live(_ layers: OEMLayerLoader) -> Hooks {
            // The cancel drops the Overview's own load: the 3D Map's and the page's index read go on.
            let claim = OEMLayerLoader.Claim()
            return Hooks(load: { [weak layers] region, progress, completion in
                claim.ticket = layers?.loadOverview(region, progress: progress, completion: completion)
            }, cancelLoad: { [weak layers] in
                if let ticket = claim.ticket { layers?.cancel(ticket) }
                claim.ticket = nil
            })
        }
    }

    /// Frames handed to the GPU, counted on the render queue.
    private final class FrameCount {
        private let lock = NSLock()
        private var count = 0
        func add() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    let layer = HUDLayer.plain("oem.overview")
    private let nameLayer = HUDLayer.plain("oem.overview.names")
    private let hooks: Hooks
    private(set) var status = Status.idle
    var onStatusChange: (() -> Void)?

    private(set) var programs: OEMOverviewPrograms?
    private var programsFailed = false
    /// The region asked for, and the Overview drawn (the one before until the asked one lands).
    private(set) var region: String?
    private(set) var scene: OEMOverviewScene?
    private var loading = false
    private var progress: OEMLayerProgress?
    private var failure: OEMSurface3D.Failure?
    private var request = 0

    private(set) var camera: OEMOrbitCamera?
    private(set) var limits: OEMOrbitCamera.Limits?
    /// Each region's view when it was left, for this run (a later page's Overview starts from them, `memory`).
    private var views: [String: OEMOrbitCamera] = [:]

    /// Each region's view, the shown one's as it is now (`OEMPageMemory`).
    var memory: [String: OEMOrbitCamera] {
        var kept = views
        if let scene, let camera { kept[scene.region] = camera }
        return kept
    }

    /// Takes the views an earlier page's Overview left, before any region opens here.
    func restore(_ memory: [String: OEMOrbitCamera]) { views = memory }

    /// A press: where it started and was last, whether it pans (Shift), whether it moved past a click.
    private struct Drag {
        let start: CGPoint
        var last: CGPoint
        let panning: Bool
        var moved = false
    }
    private var drag: Drag?
    /// A wheel, pinch or key gesture is held (the names wait for its end).
    private var gesturing = false

    /// Each level's area (the 3D index's) and each area's name (the manifest's).
    private var areas: [String: String] = [:]
    private var areaNames: [String: String] = [:]
    /// The player's area, and the level under the pointer (an index into the model's levels).
    private(set) var playerArea: String?
    private(set) var hovered: Int?
    private(set) var showsNames = OEMRules.Display.showsNames
    private var names: [(level: Int, layer: CALayer)] = []
    /// The page's scale for the names (`HUDDesignEnvironment.applyScale`).
    var applyScale: (CALayer) -> Void = { _ in }
    private(set) var isActive = false
    private(set) var isShown = false
    private var contentsScale: CGFloat

    private var metal: CAMetalLayer?
    /// The hidden Metal layer still holds another region's last frame: it shows again only once a new frame is done.
    private var holdsStaleFrame = false
    private var presenter: HUDMetalPresenter<OEMOverviewRenderer>?
    private var offscreen: MTLTexture?
    private var frames = WorldMapPaintScheduler<OEMOverviewScene>.Cancellation()
    private let drawn = FrameCount()

    init(hooks: Hooks, contentsScale: CGFloat) {
        self.hooks = hooks
        self.contentsScale = contentsScale
        HUDMotion.perform {
            layer.frame = CGRect(x: 0, y: 0, width: OEMProjection.side, height: OEMProjection.side)
            layer.backgroundColor = WorldMapCanvas.well
            layer.masksToBounds = true
            layer.isHidden = true
            nameLayer.frame = layer.bounds
            layer.addSublayer(nameLayer)
        }
        let deliver = hooks.deliver
        hooks.settled { [weak self] programs in deliver { self?.programsSettled(programs) } }
    }

    /// Frames handed to the GPU so far, and the offscreen target (tests and previews).
    var framesDrawn: Int { drawn.value }
    /// The Metal layer, its drawables and targets are held (a hidden Overview lets go of them).
    var holdsFrames: Bool { presenter != nil }
    var offscreenForTesting: MTLTexture? { offscreen }
    /// What the intro builds (`OEMIntro`): the Metal layer, which wipes up,
    /// and the areas' names, which fade in.
    var introTargets: (picture: CALayer?, names: CALayer) { (metal, nameLayer) }
    /// The names shown (tests).
    var shownNames: [String] {
        names.filter { !$0.layer.isHidden }.compactMap { ($0.layer.sublayers?.first as? HUDTextLayer)?.text }
    }

    /// A region has an Overview (Weekraid has none).
    static func offers(_ region: String) -> Bool { OEMRules.Overview.packs[region] != nil }

    // MARK: Showing

    func prepare() { hooks.prepare() }

    func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        if !shown { drag = nil; gesturing = false; hovered = nil }
        HUDMotion.perform { layer.isHidden = !shown }
        placeNames()
        requestFrame()
    }

    /// Opens `region`'s Overview: the one shown stays, one on its way
    /// stays, one that failed is asked for again (the loader paces retries).
    /// `areaStrip`: the page shows the region's area strip (the default view keeps clear of it).
    func open(_ region: String, areaStrip: Bool) {
        self.areaStrip = areaStrip
        guard Self.offers(region), region != self.region || failure != nil || (scene?.region != region && !loading) else { return }
        // Its programs compile on its first use, while its files load (it shows only once both are there).
        hooks.prepare()
        if let shown = scene, let camera { views[shown.region] = camera }
        self.region = region
        // Another region's Overview leaves the disc until this one lands (the well shows, no frame of the old one).
        if scene?.region != region {
            hovered = nil
            HUDMotion.perform { metal?.isHidden = true }
            holdsStaleFrame = metal != nil
            hideNames()
        }
        failure = nil
        load()
    }

    private func load() {
        guard let region, !programsFailed else { refreshStatus(); return }
        request += 1
        let token = request
        setLiveToken(token)
        if loading { hooks.cancelLoad() }
        if scene?.region == region { loading = false; refreshStatus(); return }
        loading = true
        progress = nil
        refreshStatus()
        hooks.load(region, { [weak self] progress in
            guard let self, self.request == token else { return }
            self.progress = progress
            self.refreshStatus()
        }, { [weak self] result in
            guard let self, self.request == token else { return }
            switch result {
            case .success(let files): self.build(files, token: token)
            case .failure(let failure): self.fail(OEMSurface3D.Failure(failure))
            }
        })
    }

    private func build(_ files: OEMOverviewDownload, token: Int) {
        guard let device = HUDMetalDevice.shared?.device else { programsFailed = true; loading = false; refreshStatus(); return }
        let deliver = hooks.deliver
        hooks.build { [weak self] in
            let result = Result { try OEMOverviewScene.build(file: files.file, pack: files.pack, textures: files.textures, device: device,
                                                            cancelled: { [weak self] in self.map { $0.isCancelled(token) } ?? true }) }
            deliver {
                guard let self, self.request == token else { return }
                switch result {
                case .success(let scene): self.install(scene)
                case .failure(let error as OEMSceneBuildError) where error == .cancelled: break
                case .failure: self.fail(.unavailable)
                }
            }
        }
    }

    /// A build checks this between nodes (any thread): a newer load or a leave stops it.
    private let cancelLock = NSLock()
    private var liveToken = 0
    private func isCancelled(_ token: Int) -> Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return liveToken != token }
    private func setLiveToken(_ token: Int) { cancelLock.lock(); liveToken = token; cancelLock.unlock() }

    private func fail(_ failure: OEMSurface3D.Failure) {
        loading = false
        self.failure = failure
        refreshStatus()
    }

    /// An Overview lands: the region's remembered view, else OEM's default.
    private func install(_ next: OEMOverviewScene) {
        loading = false
        scene = next
        let limits = Self.limits(next, window: window)
        self.limits = limits
        camera = (views[next.region] ?? Self.home(next, window: window)).clamped(limits)
        hovered = nil
        buildNames()
        refreshStatus()
        requestFrame()
    }

    /// OEM's default view of `scene`: its panel faced as its camera faces
    /// it, the levels inside `fitShare` of the map's `window` (disc px), centred on it.
    static func home(_ scene: OEMOverviewScene, window: CGRect) -> OEMOrbitCamera {
        let fit = scene.model.fit, facing = OEMOrbitCamera(target: .zero, yaw: 0, elevation: 0, scale: 1)
        return facing.fitted(low: fit.low, high: fit.high, depth: simd_dot(fit.centre, facing.view.forward), into: window, share: OEMRules.Scene.fitShare)
    }

    /// The map's window for the Overview: clear of the area strip where the region has one (it has no floor strip).
    private var window: CGRect { OEMSurface3D.window(areaStrip: areaStrip, floorStrip: false) }
    /// The shown region has an area strip (the page's).
    private var areaStrip = false

    /// OEM's default view of the shown region (tests).
    var homeCamera: OEMOrbitCamera? { scene.map { Self.home($0, window: window) } }

    /// OEM's turn, tilt and zoom about its default view in `window`; the view's middle stays over the levels.
    static func limits(_ scene: OEMOverviewScene, window: CGRect) -> OEMOrbitCamera.Limits {
        let rules = OEMRules.Overview.self, fit = home(scene, window: window).scale, closest = Float(OEMProjection.side / 2) / rules.closestHalfHeight
        return OEMOrbitCamera.Limits(elevation: -rules.pitchRange...rules.pitchRange, scale: fit...max(fit, closest), minimum: scene.model.reach.minimum,
                                     maximum: scene.model.reach.maximum, slides: false, yaw: -rules.yawRange...rules.yawRange)
    }

    private func programsSettled(_ programs: OEMOverviewPrograms?) {
        if let programs { self.programs = programs } else { programsFailed = true }
        if isActive { makeFrames(); requestFrame() }
        refreshStatus()
    }

    private func refreshStatus() {
        let next: Status
        if programsFailed {
            next = .failed(.unsupported)
        } else if let failure {
            next = .failed(failure)
        } else if let region, scene?.region == region, programs != nil {
            next = .ready
        } else if region != nil {
            next = .preparing(loading ? progress : nil)
        } else {
            next = .idle
        }
        guard next != status else { return }
        status = next
        onStatusChange?()
    }

    // MARK: Areas and the player

    /// The region's levels' areas and the areas' names (the names show at once).
    func setAreas(_ levels: [String: String], names: [String: String]) {
        guard levels != areas || names != areaNames else { return }
        areas = levels
        areaNames = names
        buildNames()
        requestFrame()
    }

    /// The player's area (nil: none, or another region's): its level is lit.
    func setPlayer(area: String?) {
        guard area != playerArea else { return }
        playerArea = area
        requestFrame()
    }

    /// The lit levels: the player's and the one under the pointer.
    var litLevels: Set<Int> {
        guard let scene else { return [] }
        var lit = Set(scene.model.levels.indices.filter { index in playerArea != nil && areas[scene.model.levels[index].id] == playerArea })
        if let hovered { lit.insert(hovered) }
        return lit
    }

    /// The area of the level under `point` (box px), as OEM's hover finds it (its white model, first along the view).
    func area(at point: CGPoint) -> String? {
        guard let scene, let index = levelIndex(at: point) else { return nil }
        return areas[scene.model.levels[index].id]
    }

    func levelIndex(at point: CGPoint) -> Int? {
        guard let scene, let camera, point.x.isFinite, point.y.isFinite else { return nil }
        let forward = -camera.toCamera, depth = camera.depthRange((scene.model.minimum, scene.model.maximum))
        return scene.model.level(along: camera.unproject(point) + forward * depth.lowerBound, forward)
    }

    /// The pointer over the disc (nil: off it): the level under it is lit; nothing while a press or a gesture runs.
    func hover(at point: CGPoint?) {
        let index = point.flatMap { drag == nil && !gesturing ? levelIndex(at: $0) : nil }
        guard index != hovered else { return }
        hovered = index
        requestFrame()
    }

    /// Place names on or off (OEM's 地区名称显示): off hides the areas' names here too.
    func setShowsNames(_ on: Bool) {
        guard on != showsNames else { return }
        showsNames = on
        placeNames()
    }

    // MARK: Camera

    var isDragging: Bool { drag != nil }

    func beginDrag(at point: CGPoint, panning: Bool) {
        guard camera != nil, point.x.isFinite, point.y.isFinite else { drag = nil; return }
        drag = Drag(start: point, last: point, panning: panning)
    }

    /// The press moved: past `HUDMapGestures.dragThreshold` it turns and tilts (OEM's rates) or pans
    @discardableResult func drag(to point: CGPoint) -> OEMSurface3D.DragMove {
        guard var current = drag, let camera, let limits, point.x.isFinite, point.y.isFinite else { return .none }
        if !current.moved {
            guard abs(point.x - current.start.x) + abs(point.y - current.start.y) > HUDMapGestures.dragThreshold else { return .none }
            current.moved = true
            hideNames()
        }
        defer { current.last = point; drag = current }
        if current.panning {
            move(to: camera.panned(by: CGPoint(x: point.x - current.last.x, y: point.y - current.last.y), limits: limits))
            return .pan
        }
        let rules = OEMRules.Overview.self
        move(to: camera.turned(yaw: -Float(point.x - current.last.x) * rules.turnPerPixel, elevation: Float(point.y - current.last.y) * rules.tiltPerPixel,
                               around: camera.target, limits: limits))
        return .turn
    }

    /// The press ends: its start for a click, else nil (the names come back).
    @discardableResult func endDrag() -> CGPoint? {
        guard let current = drag else { return nil }
        drag = nil
        guard current.moved else { return current.start }
        placeNames()
        return nil
    }

    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        placeNames()
        return current.moved
    }

    func zoom(at point: CGPoint, factor: Double) {
        guard let camera, let limits else { return }
        startGesture()
        move(to: camera.zoomed(at: point, factor: factor, limits: limits))
    }

    func pan(by delta: CGPoint) {
        guard let camera, let limits else { return }
        startGesture()
        move(to: camera.panned(by: delta, limits: limits))
    }

    func turn(yaw: Float, elevation: Float) {
        guard let camera, let limits else { return }
        startGesture()
        move(to: camera.turned(yaw: yaw, elevation: elevation, around: camera.target, limits: limits))
    }

    /// A wheel, pinch or key gesture ended: the names come back.
    func endGesture() {
        gesturing = false
        placeNames()
    }

    /// Pressing 3D Map again: OEM's default view.
    func resetView() {
        guard let scene else { return }
        setCamera(Self.home(scene, window: window))
    }

    func setCamera(_ next: OEMOrbitCamera) {
        move(to: next)
        placeNames()
    }

    private func startGesture() {
        guard !gesturing else { return }
        gesturing = true
        hideNames()
    }

    private func move(to next: OEMOrbitCamera) {
        guard scene != nil else { return }
        let clamped = limits.map(next.clamped) ?? next
        guard clamped != camera else { return }
        camera = clamped
        hovered = nil
        requestFrame()
    }

    // MARK: Names

    /// Each level's area name, made once per region and names (2D's area-name look).
    private func buildNames() {
        HUDMotion.perform { names.forEach { $0.layer.removeFromSuperlayer() } }
        names = []
        guard let scene else { return }
        let kind = OEMLabel.Kind.sub, layout = OEMLabel.Kind.layout, language = HUDTextLanguage.tag()
        for (index, level) in scene.model.levels.enumerated() {
            guard let area = areas[level.id], let text = areaNames[area] else { continue }
            let size = kind.size(of: text, language: language)
            let mark = HUDLayer.plain("oem.overview.name")
            mark.bounds = .zero
            let label = HUDTextLayer(text, style: kind.style, alignment: layout.alignment)
            label.maximumLines = layout.maximumLines
            label.hardShadow = layout.hardShadow
            label.lineFrame = CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
            HUDMotion.perform {
                mark.addSublayer(label)
                mark.isHidden = true
                nameLayer.addSublayer(mark)
            }
            applyScale(mark)
            names.append((index, mark))
        }
        placeNames()
    }

    /// The names where their levels show on the disc, while the camera rests and names are on.
    private func placeNames() {
        let resting = drag?.moved != true && !gesturing
        guard let scene, scene.region == region, let camera, isShown, showsNames, resting else { hideNames(); return }
        let radius = OEMProjection.side / 2, centre = OEMProjection.centre
        HUDMotion.perform {
            for (level, mark) in names {
                let at = camera.project(scene.model.levels[level].anchor)
                mark.position = at
                mark.isHidden = hypot(at.x - centre.x, at.y - centre.y) > radius
            }
        }
    }

    private func hideNames() {
        HUDMotion.perform { names.forEach { $0.layer.isHidden = true } }
    }

    // MARK: Frames

    func setContentsScale(_ value: CGFloat) {
        guard value.isFinite, value > 0, value != contentsScale else { return }
        contentsScale = value
        guard let programs, presenter != nil else { return }
        let side = programs.scene.side(renderScale: value)
        HUDMotion.perform { metal?.drawableSize = CGSize(width: side, height: side) }
        if let target = hooks.target { offscreen.map { presenter?.release([$0]) }; offscreen = target(programs.scene.device, side) }
        requestFrame()
    }

    /// The page shows: frames may be drawn again, and a region a leave cut short loads again.
    func activate() {
        guard !isActive else { return }
        isActive = true
        frames = WorldMapPaintScheduler<OEMOverviewScene>.Cancellation()
        hooks.prepare()
        makeFrames()
        if region != nil, failure == nil, !loading, scene?.region != region { load() }
        placeNames()
        requestFrame()
    }

    /// The page leaves (or the Overview is left): no frame from now on, the
    /// load and build under way stop, shown or not (`open` starts them again).
    func deactivate() {
        if loading {
            loading = false
            request += 1
            hooks.cancelLoad()
            setLiveToken(-1)
        }
        guard isActive else { refreshStatus(); return }
        isActive = false
        frames.cancel()
        drag = nil
        gesturing = false
        hovered = nil
        setLiveToken(-1)
        refreshStatus()
    }

    /// After the page's transition: the Metal layer, its drawables and targets go; the shown Overview stays.
    func releaseFrames() {
        guard !isActive else { return }
        presenter?.release(offscreen.map { [$0] } ?? [])
        presenter = nil
        offscreen = nil
        HUDMotion.perform { metal?.removeFromSuperlayer() }
        metal = nil
        holdsStaleFrame = false
    }

    private func makeFrames() {
        guard presenter == nil, let programs else { return }
        presenter = HUDMetalPresenter(renderer: OEMOverviewRenderer(programs: programs), framesInFlight: OEMRules.Scene.framesInFlight,
                                      label: "EndfieldHUD.OEMOverview3D.render", render: hooks.render, pacing: hooks.pacing)
        let side = programs.scene.side(renderScale: contentsScale)
        offscreen = hooks.target?(programs.scene.device, side)
        let metal = HUDMetalFrames.makeLayer(side: side, opaque: false)
        HUDMotion.perform {
            metal.device = programs.scene.device
            metal.maximumDrawableCount = programs.scene.drawableCount
            metal.frame = layer.bounds
            layer.insertSublayer(metal, below: nameLayer)
        }
        self.metal = metal
    }

    /// Asks for a frame of what shows now (the latest wins, at most one a frame interval).
    private func requestFrame() {
        guard isActive, isShown, let programs, let scene, scene.region == region, let camera, let presenter, let metal else { return }
        let side = programs.scene.side(renderScale: contentsScale)
        let frame = OEMOverviewFrame(scene: scene, camera: camera, side: side, lit: litLevels)
        let frames = self.frames, offscreen = self.offscreen, drawn = self.drawn
        // A new layer shows at once (it holds nothing yet); one holding another region's frame once this frame is done.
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

    /// A new region's first frame is done: the layer that hid the last region's shows.
    private func revealFrame() {
        guard holdsStaleFrame, isActive, let metal else { return }
        holdsStaleFrame = false
        HUDMotion.perform { metal.isHidden = false }
    }
}
