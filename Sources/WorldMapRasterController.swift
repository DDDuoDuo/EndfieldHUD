import AppKit
import QuartzCore

/// Map's paint queue: the Terra map's outlines, raised blocks, edge, country
/// art, mark pictures and clouds and the briefing's build all run on it, so
/// Map never runs two paints at once (OEM paints on its own,
/// `OEMSurface.paintQueue`)
enum WorldMapPaintWorker {
    static let queue = DispatchQueue(label: "EndfieldHUD.map-paint", qos: .userInitiated)
}

/// The paint scheduler of the map rasters (the Terra map's held-sector
/// outlines on `WorldMapPaintWorker.queue`, OEM's points picture on
/// `OEMSurface.paintQueue`): one serial queue each, one cancellation
/// token per data revision, one re-armed delayed start instead of a queue of
/// requests, the cooldown that keeps painting under a seventeenth of a core
/// during sustained movement, and the wait for an animated camera. Its owner
/// supplies the geometry test (`needsPaint`, usually through
/// `needsPaint(painted:contentsScale:required:)`) and the paint itself.
/// Confined to the main thread except `queue`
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

    /// The geometry test the rasters share: no current image, a sharper one
    /// due once input stops, the exact camera asked for at settle, or an image
    /// whose scale left `scaleBand` or whose coverage no longer holds `required`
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
