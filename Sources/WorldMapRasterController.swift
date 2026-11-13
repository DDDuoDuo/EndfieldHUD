import AppKit
import QuartzCore

/// The maps' single paint queue: Earth's detail image, the Terra outlines and
/// raised blocks all paint on it, so a map never runs two paints at once.
enum WorldMapPaintWorker {
    static let queue = DispatchQueue(label: "EndfieldHUD.map-paint", qos: .userInitiated)
}

/// The single paint worker both map rasters share (Earth's detail image and
/// the Terra map's held-sector outlines): one serial queue, one cancellation
/// token per data revision, one re-armed delayed start instead of a queue of
/// requests, the cooldown that keeps painting under a seventeenth of a core
/// during sustained movement, and the wait for an animated camera. Its owner
/// supplies the geometry test (`needsPaint`, usually through
/// `needsPaint(painted:contentsScale:required:)`) and the paint itself.
/// Confined to the main thread except `queue`.
final class WorldMapPaintScheduler<Output> {

    final class Cancellation {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }
    /// One paint as started on the main thread: the data revision it paints,
    /// its cancellation, and whether it used the lower interaction scale.
    struct Job {
        let revision: Int
        let cancellation: Cancellation
        let interacting: Bool
    }
    /// Images are replaced only when their scale against the camera leaves this band.
    static var scaleBand: ClosedRange<CGFloat> { 0.84...1.18 }
    /// Pixels per point while the camera moves; one sharp image follows at settle.
    static var interactionScale: CGFloat { 1.4 }
    /// How long the last camera step waits before the final image starts.
    static var settleDelay: TimeInterval { 0.08 }
    /// The shortest wait between two paints; a slow paint waits longer.
    static var minimumCooldown: TimeInterval { 0.125 }

    let queue: DispatchQueue
    private(set) var token = Cancellation()
    private var scheduled: DispatchWorkItem?
    private(set) var revision = 0
    private(set) var completedPaintCount = 0
    private(set) var isPainting = false
    private var lastPaintFinished: TimeInterval = 0
    private var cooldown: TimeInterval = WorldMapPaintScheduler.minimumCooldown
    var cameraAnimationEnds: TimeInterval = 0
    var active = false
    var interacting = false
    var exactRequested = false
    var isScheduled: Bool { scheduled != nil }
    /// The owner has something to paint (its data arrived).
    var hasData: () -> Bool = { false }
    /// The owner's geometry test against the camera now.
    var needsPaint: () -> Bool = { true }
    /// Called on the main thread to start one paint: returns the work that
    /// runs on `queue` (nil output: allocation failure or cancellation).
    var prepare: ((Job) -> () -> Output?)?
    /// The output of a current job, on the main thread. Returns false when it
    /// kept the image it had and asked for its own follow-up paint.
    var install: ((Output, Job) -> Bool)?

    init(queue: DispatchQueue = WorldMapPaintWorker.queue) {
        self.queue = queue
    }
    deinit { scheduled?.cancel(); token.cancel() }

    /// The geometry test both rasters share: no current image, a sharper one
    /// due once input stops, the exact camera asked for at settle, or an image
    /// whose scale left `scaleBand` or whose coverage no longer holds `required`.
    func needsPaint(painted: (pixelsPerPoint: CGFloat, isExact: Bool, scale: CGFloat, covered: CGRect)?,
                    contentsScale: CGFloat, required: () -> CGRect) -> Bool {
        guard let painted else { return true }
        if !interacting && painted.pixelsPerPoint + 0.002 < contentsScale { return true }
        if exactRequested { return !painted.isExact }
        if !Self.scaleBand.contains(painted.scale) { return true }
        return !painted.covered.contains(required())
    }

    /// New data or style: everything painted is stale and in-flight work is dropped.
    func invalidate() {
        revision += 1; token.cancel(); token = Cancellation()
        exactRequested = true
        requestPaint(immediate: true)
    }

    func activate() {
        active = true
        requestPaint(immediate: true)
    }

    /// Stops painting; in-flight work is cancelled and never installed.
    func deactivate() {
        active = false; interacting = false; scheduled?.cancel(); scheduled = nil
        token.cancel(); token = Cancellation()
    }

    /// The camera came to rest: one exact image after `settleDelay`.
    func finishGesture(exact: Bool) {
        interacting = false
        exactRequested = exact
        // Coalesce repeated arrow keys and end-phase notifications. The camera
        // and persistence are already current; only final detail waits briefly.
        cameraAnimationEnds = max(cameraAnimationEnds, CACurrentMediaTime() + Self.settleDelay)
        requestPaint(immediate: true)
    }

    func requestPaint(immediate: Bool = false) {
        guard active, hasData() else { return }
        guard needsPaint() else { scheduled?.cancel(); scheduled = nil; return }
        guard !isPainting else { return }
        if immediate { scheduled?.cancel(); scheduled = nil }
        guard scheduled == nil else { return }
        let now = CACurrentMediaTime()
        let delay = max(cameraAnimationEnds - now, immediate ? 0 : max(0, cooldown - (now - lastPaintFinished)))
        if delay < 0.001 { startPaint(); return }
        let task = DispatchWorkItem { [weak self] in self?.scheduled = nil; self?.startPaint() }
        scheduled = task; DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func startPaint() {
        guard active, !isPainting, needsPaint(), let prepare else { return }
        if cameraAnimationEnds > CACurrentMediaTime() { requestPaint(); return }
        isPainting = true
        let job = Job(revision: revision, cancellation: token, interacting: interacting)
        let work = prepare(job)
        queue.async { [weak self] in
            let started = CACurrentMediaTime()
            let output: Output? = autoreleasepool { job.cancellation.isCancelled ? nil : work() }
            let elapsed = CACurrentMediaTime() - started
            DispatchQueue.main.async { [weak self] in self?.finish(output, job: job, elapsed: elapsed) }
        }
    }

    private func finish(_ output: Output?, job: Job, elapsed: TimeInterval) {
        isPainting = false; lastPaintFinished = CACurrentMediaTime()
        // Rendering gets at most a seventeenth of one core during sustained
        // camera movement. Existing pixels continue tracking every event.
        cooldown = max(Self.minimumCooldown, elapsed * 16)
        // Allocation failure should not create an automatic retry loop.
        // A later camera/style change can try again with fresh state.
        if output == nil && !job.cancellation.isCancelled { return }
        // A toolbar action may have begun after this job started.
        // Replacing its coordinate frame mid-animation would snap the
        // image ahead of the still-animating native markers.
        if cameraAnimationEnds > CACurrentMediaTime() { requestPaint(immediate: true); return }
        if active, !job.cancellation.isCancelled, job.revision == revision, let output {
            guard install?(output, job) ?? true else { return }
            completedPaintCount += 1
        }
        // Only inspect the latest camera, never replay old wheel samples.
        requestPaint(immediate: exactRequested)
    }
}

/// A single worker and one retained detail image. Camera events only transform
/// four image layers; superseded requests never form a rendering queue.
final class WorldMapRasterController {
    let layer = CALayer()
    private let detail = CALayer()
    private let backgrounds = (-1...1).map { _ in CALayer() }
    private let scheduler = WorldMapPaintScheduler<(WorldMapRasterFrame, CGImage?)>()
    private let worker = Worker()
    private var terrain: WorldMapTerrain?
    private var countries: WorldMapCountries?
    private var frameRevision = -1
    private var backdropRevision = -1
    private var dark = true
    private var accent = NSColor.yellow.cgColor
    private var contentsScale: CGFloat = 2
    private var viewport = WorldMapViewport()
    private(set) var frame: WorldMapRasterFrame?
    var completedPaintCount: Int { scheduler.completedPaintCount }
    var isPainting: Bool { scheduler.isPainting }
    var isSettled: Bool {
        frame?.viewport == viewport && frameRevision == scheduler.revision && !isPainting && !scheduler.isScheduled && !needsPaint
    }

    /// Mutable geometry caches are confined to the scheduler's queue, including their teardown.
    private final class Worker {
        var painter: WorldMapRasterPainter?
        var revision = -1
    }
    init() {
        layer.name = "map.raster"; layer.frame = CGRect(origin: .zero, size: WorldMapGeometry.size)
        for image in backgrounds + [detail] {
            image.anchorPoint = .zero; image.contentsGravity = .resize
            image.minificationFilter = .linear; image.magnificationFilter = .linear
            image.name = image === detail ? "map.raster.detail" : "map.raster.backdrop"
            layer.addSublayer(image)
        }
        scheduler.hasData = { [unowned self] in terrain != nil || countries != nil }
        scheduler.needsPaint = { [unowned self] in needsPaint }
        scheduler.prepare = { [unowned self] job in prepare(job) }
        scheduler.install = { [unowned self] output, job in install(output, job: job) }
    }

    func setData(terrain: WorldMapTerrain?, countries: WorldMapCountries?) {
        self.terrain = terrain; self.countries = countries
        scheduler.invalidate()
    }
    func configure(dark: Bool, accent: CGColor, contentsScale: CGFloat) {
        let scale = min(2.2, max(1, contentsScale))
        guard self.dark != dark || self.accent != accent || self.contentsScale != scale else { return }
        self.dark = dark; self.accent = accent; self.contentsScale = scale
        scheduler.invalidate()
    }
    func activate() { scheduler.activate() }
    func deactivate() {
        scheduler.deactivate()
        (backgrounds + [detail]).forEach { $0.removeAllAnimations() }
        // Keep the small last image for the shell's closing/reopening animation,
        // but release geographic working caches once the in-flight paint ends.
        scheduler.queue.async { [worker] in worker.painter = nil; worker.revision = -1 }
    }
    func update(viewport: WorldMapViewport, animated: Bool = false) {
        if self.viewport != viewport {
            scheduler.exactRequested = false
            if scheduler.active { scheduler.interacting = !animated }
        }
        self.viewport = viewport
        scheduler.cameraAnimationEnds = animated ? CACurrentMediaTime() + 0.18 : 0
        applyCamera(animated: animated)
        scheduler.requestPaint()
    }
    func finishGesture() {
        scheduler.finishGesture(exact: frame?.viewport != viewport || frameRevision != scheduler.revision)
    }

    /// Screen-space placement also handles crossing the antimeridian. Pins use
    /// the same nearest-copy projection, keeping markers attached while painting.
    static func placement(of frame: WorldMapRasterFrame, in viewport: WorldMapViewport) -> (position: CGPoint, scale: CGFloat) {
        let ratio = CGFloat(viewport.zoom / frame.viewport.zoom)
        var dx = frame.viewport.centerX - viewport.centerX; dx -= dx.rounded()
        return (CGPoint(x: 220 + (frame.screenRect.minX - 220) * ratio + dx * 440 * viewport.zoom,
                        y: 220 + (frame.screenRect.minY - 220) * ratio + (frame.viewport.centerY - viewport.centerY) * 220 * viewport.zoom), ratio)
    }
    private func applyCamera(animated: Bool = false) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let frame {
            let p = Self.placement(of: frame, in: viewport)
            let start = animated ? WorldMapLayerCoordinates.capture(detail) : nil
            WorldMapLayerCoordinates.apply(detail, position: p.position,
                transform: CGAffineTransform(scaleX: p.scale, y: p.scale), from: start)
        }
        let factor = CGFloat(440 * viewport.zoom) / 1024
        for (index, image) in backgrounds.enumerated() {
            let start = animated && image.contents != nil ? WorldMapLayerCoordinates.capture(image) : nil
            image.bounds = CGRect(origin: .zero, size: WorldMapTerrain.worldSize)
            WorldMapLayerCoordinates.apply(image,
                position: CGPoint(x: 220 + (Double(index - 1) - viewport.centerX) * 440 * viewport.zoom,
                                  y: 220 - viewport.centerY * 220 * viewport.zoom),
                transform: CGAffineTransform(scaleX: factor, y: factor), from: start)
        }
        CATransaction.commit()
    }
    private var needsPaint: Bool {
        let painted = frame.flatMap { frame -> (CGFloat, Bool, CGFloat, CGRect)? in
            guard frameRevision == scheduler.revision else { return nil }
            let p = Self.placement(of: frame, in: viewport)
            return (frame.pixelsPerPoint, frame.viewport == viewport, p.scale,
                    CGRect(origin: p.position, size: CGSize(width: frame.screenRect.width * p.scale, height: frame.screenRect.height * p.scale)))
        }
        return scheduler.needsPaint(painted: painted, contentsScale: contentsScale) {
            CGRect(origin: .zero, size: WorldMapGeometry.size).insetBy(dx: -36, dy: -36)
        }
    }
    private func prepare(_ job: WorldMapPaintScheduler<(WorldMapRasterFrame, CGImage?)>.Job) -> () -> (WorldMapRasterFrame, CGImage?)? {
        // Motion uses a smaller texture; once input stops, one sharp image
        // replaces it. Labels and markers are native layers at full resolution.
        let request = WorldMapRasterRequest(viewport: viewport, dark: dark, accent: accent,
                                            contentsScale: job.interacting
                                                ? min(WorldMapPaintScheduler<(WorldMapRasterFrame, CGImage?)>.interactionScale, contentsScale)
                                                : contentsScale)
        let needsBackdrop = backdropRevision != job.revision
        let terrain = terrain, countries = countries, worker = worker
        return {
            if worker.revision != job.revision || worker.painter == nil {
                worker.painter = WorldMapRasterPainter(terrain: terrain, countries: countries); worker.revision = job.revision
            }
            let isCancelled = { job.cancellation.isCancelled }
            let backdrop = needsBackdrop ? worker.painter?.renderBackdrop(dark: request.dark, isCancelled: isCancelled) : nil
            guard let frame = worker.painter?.render(request, isCancelled: isCancelled) else { return nil }
            return (frame, backdrop)
        }
    }
    private func install(_ output: (WorldMapRasterFrame, CGImage?), job: WorldMapPaintScheduler<(WorldMapRasterFrame, CGImage?)>.Job) -> Bool {
        let frame = output.0
        // A gesture can return to an already-current texture while
        // an older camera is still being painted. Keep the correct
        // image rather than replacing it and painting it again.
        if let current = self.frame, frameRevision == job.revision,
           current.viewport == viewport, current.pixelsPerPoint + 0.002 >= contentsScale,
           frame.viewport != viewport {
            scheduler.exactRequested = false; scheduler.requestPaint(); return false
        }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        self.frame = frame; frameRevision = job.revision
        detail.removeAllAnimations()
        detail.bounds = CGRect(origin: .zero, size: frame.screenRect.size)
        detail.contents = frame.image
        if let backdrop = output.1 {
            backdropRevision = job.revision
            backgrounds.forEach { $0.contents = backdrop }
        }
        applyCamera(); CATransaction.commit()
        if frame.viewport == viewport { scheduler.exactRequested = false }
        return true
    }
}
