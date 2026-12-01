import AppKit
import Metal
import QuartzCore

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
    /// The floor tier picked (nil: every floor, M).
    private(set) var tier: Int?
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
    func open(_ place: OEMLayerPlace, region: String) {
        guard place != self.place || failure != nil else { return }
        self.place = place
        self.region = region
        failure = nil
        load()
    }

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

    private func install(_ scene: OEMScene3D) {
        loading = false
        if self.scene?.level != scene.level {
            camera = OEMOrbitCamera(fitting: scene)
            if let tier, !scene.slabs.contains(where: { $0.tier == tier }) { self.tier = nil }
        }
        self.scene = scene
        refreshStatus()
        requestFrame()
    }

    private func programsSettled(_ programs: OEMScenePrograms?) {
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

    func setCamera(_ camera: OEMOrbitCamera) {
        guard camera != self.camera, scene != nil else { return }
        self.camera = camera
        requestFrame()
    }

    /// Picks a floor tier (nil: every floor).
    func setTier(_ tier: Int?) {
        guard tier != self.tier else { return }
        self.tier = tier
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
        requestFrame()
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
        let frame = OEMSceneFrame(scene: scene, camera: camera, side: side, tier: tier, landmarks: landmarks, hiddenLinks: hiddenLinks)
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
