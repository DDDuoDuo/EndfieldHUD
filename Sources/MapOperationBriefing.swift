import AppKit
import Metal
import QuartzCore

/// One briefing run (MAC-PLAN Phase 7, C.3; DESIGN §4 Briefing): DEPLOY's
/// white-model animation over the disc. It owns its host layer (the disc's
/// frame and rim fade, the floor colour until its first frame) with the
/// `CAMetalLayer`, the scene job on the paint worker, the frame timer and
/// the fade into the focus bar. The countdown already runs from DEPLOY; the
/// FOCUS TIME digits are the session's own (`time`).
///
/// States: `preparing` (waiting for the programs and the scene; no timer
/// runs), `playing` (the frame timer, `HUDRuntimeAppearance.frameInterval`
/// or the Low Power interval, D80; each tick only reads the clock and the
/// time left and hands the frame to the render queue, D92), `fading`
/// (`finish`: the timer stops, the host fades out over 0.4 s, `onFinish`
/// hands over), `stopped` (`stop`: the HUD closed or the module left; the
/// last frame leaves with it, nothing fades, nothing is handed over). Everything it holds on the GPU
/// is let go of on the render queue when it is removed, and its owner then
/// drops it (`onRemoved`) with the layer and its drawables; the programs stay.
final class MapOperationBriefing {
    enum State { case preparing, playing, fading, stopped, removed }
    typealias Executor = (@escaping () -> Void) -> Void

    /// What tests inject: the clock, the frame timer, the worker and the
    /// main-thread hop, the render executor and an offscreen target, and the
    /// programs' state. The defaults are the app's.
    struct Hooks {
        var now: () -> TimeInterval = { CACurrentMediaTime() }
        var schedule: WorkModeController.ScheduleTimer = WorkModeController.scheduleOnMainRunLoop
        var build: Executor = { WorldMapPaintWorker.queue.async(execute: $0) }
        var deliver: Executor = { DispatchQueue.main.async(execute: $0) }
        var later: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work) }
        var render: MapOperationBriefingPresenter.Executor?
        /// An offscreen colour target instead of the layer's drawables (tests and renders).
        var target: ((MTLDevice, Int) -> MTLTexture?)?
        var prepare: () -> Void = { MapOperationBriefingPrograms.prepare() }
        var failed: () -> Bool = { MapOperationBriefingPrograms.hasFailed }
        var settled: (@escaping (MapOperationBriefingPrograms?) -> Void) -> Void = { MapOperationBriefingPrograms.whenSettled($0) }
    }

    let host = HUDLayer.plain("map.briefing")
    let operation: UUID
    /// The accessibility item's words: OPERATION, the code, the codename (or Redacted).
    let summary: String
    private let metal: CAMetalLayer
    private let input: MapOperationBriefingInput
    private let hooks: Hooks
    private let interval: TimeInterval
    private let time: () -> String
    private let env: HUDDesignEnvironment
    private(set) var state = State.preparing
    var onFinish: (() -> Void)?
    /// Once it is removed: its owner lets go of it, and with it the
    /// `CAMetalLayer` and its drawables (a frame still in flight holds its own).
    var onRemoved: (() -> Void)?
    private var timer: WorkModeTimer?
    private var start: TimeInterval?
    private var scene: MapOperationBriefingScene?
    private var presenter: MapOperationBriefingPresenter?
    private var timeline: MapOperationBriefingTimeline?
    private var script: MapOperationBriefingScript?
    private var offscreen: MTLTexture?
    /// Set once the run stops, so a late scene, frame or completion is dropped
    /// (the map paint worker's own token, as the fog and the marks use it).
    private let cancelled = WorldMapPaintScheduler<TerraOutlineFrame>.Cancellation()
    /// Frames handed to the render queue (tests read it).
    private(set) var framesSubmitted = 0

    /// Input is taken and the bar held back: preparing or playing.
    var holdsInput: Bool { state == .preparing || state == .playing }
    /// Presses are taken while it holds input and through its fade, so the
    /// second press of a double-click that skipped it does nothing (D84).
    var takesPresses: Bool { holdsInput || state == .fading }
    var isStopped: Bool { state == .stopped }
    /// The moment shown, while it plays.
    var elapsed: TimeInterval? { start.map { hooks.now() - $0 } }
    var end: TimeInterval? { timeline?.end }
    var isTicking: Bool { timer != nil }
    var hasScene: Bool { scene != nil }
    /// Whether its frames are on screen (tests read it).
    var showsFramesForVerification: Bool { !metal.isHidden }
    var inputForVerification: MapOperationBriefingInput { input }

    init(input: MapOperationBriefingInput, operation: UUID, summary: String, hooks: Hooks, interval: TimeInterval,
         time: @escaping () -> String, env: HUDDesignEnvironment) {
        self.input = input; self.operation = operation; self.summary = summary; self.hooks = hooks; self.interval = interval
        self.time = time; self.env = env
        metal = Self.makeLayer(side: input.side)
        HUDMotion.perform {
            host.frame = HUDCentreBackdrop.frame
            host.backgroundColor = MapOperationPalette.Briefing.floor
            let fade = HUDLayer.plain("map.briefing.fade")
            fade.frame = host.bounds; fade.contentsGravity = .resize; fade.contents = HUDCentreBackdrop.mask
            host.mask = fade
            metal.frame = host.bounds
            host.addSublayer(metal)
        }
    }

    /// The briefing's Metal layer for a `side` px drawable, hidden until its
    /// first frame. The first one a process makes loads Core Animation's
    /// Metal support (about 1 to 5 ms on this M2), so the programs' compile
    /// at the Map's open makes one first, off the DEPLOY click.
    static func makeLayer(side: Int) -> CAMetalLayer {
        let metal = CAMetalLayer()
        HUDMotion.perform {
            metal.pixelFormat = MapOperationBriefingTargets.colourFormat
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metal.framebufferOnly = true
            metal.isOpaque = true
            metal.drawableSize = CGSize(width: side, height: side)
            metal.isHidden = true
        }
        return metal
    }

    /// Waits for the programs (never compiles them itself), then builds the
    /// scene on the paint worker; failed programs finish at once into the bar (D82).
    func begin() {
        hooks.prepare()
        let cancelled = self.cancelled, deliver = hooks.deliver, build = hooks.build, input = self.input
        hooks.settled { [weak self] programs in
            guard let programs else { deliver { self?.finish() }; return }
            build {
                guard !cancelled.isCancelled else { return }
                let scene = MapOperationBriefingBuilder.build(input, programs: programs, isCancelled: { cancelled.isCancelled })
                let renderer = scene == nil ? nil : MapOperationBriefingRenderer(programs: programs)
                deliver {
                    guard let self, !cancelled.isCancelled else { return }
                    guard let scene, let renderer else { self.finish(); return }
                    self.play(scene, renderer: renderer, programs: programs)
                }
            }
        }
    }

    private func play(_ scene: MapOperationBriefingScene, renderer: MapOperationBriefingRenderer, programs: MapOperationBriefingPrograms) {
        guard state == .preparing else { return }
        // The builder's scenes always carry their layout and text (only the renderer's tests make one without).
        guard let layout = scene.layout, let script = scene.script else { finish(); return }
        self.scene = scene
        self.script = script
        presenter = MapOperationBriefingPresenter(renderer: renderer, render: hooks.render)
        timeline = MapOperationBriefingTimeline(layout, script: script)
        offscreen = hooks.target?(programs.device, scene.targets.side)
        HUDMotion.perform {
            metal.device = programs.device
            metal.maximumDrawableCount = MapOperationBriefingTargets.drawableCount(programs.device)
            metal.isHidden = false
        }
        state = .playing
        timer = hooks.schedule(interval, true, 0) { [weak self] in self?.tick() }
        tick()
    }

    /// One frame: the clock (its first tick is the briefing's 0), the time
    /// left and a Reduce Motion check on the main thread; the frame is made,
    /// encoded and presented on the render queue. The overview's end finishes it.
    private func tick() {
        guard state == .playing, let scene, let script, let presenter, let timeline else { return }
        if env.reducesMotion { finish(); return }
        let now = hooks.now()
        if start == nil { start = now }
        let t = now - (start ?? now)
        guard t < timeline.end else { finish(); return }
        let digits = time(), metal = self.metal, offscreen = self.offscreen
        let cancelled = self.cancelled, deliver = hooks.deliver
        let submitted = presenter.submit({ script.frame(at: t, time: digits, timeline: timeline) }, scene: scene, target: {
            guard !cancelled.isCancelled else { return nil }
            if let offscreen { return MapOperationBriefingPresenter.Target(texture: offscreen, present: nil) }
            guard let drawable = metal.nextDrawable() else { return nil }
            return MapOperationBriefingPresenter.Target(texture: drawable.texture, present: { $0.present(drawable) })
        }, completed: { [weak self] buffer in
            guard buffer.status == .error else { return }
            deliver { self?.finish() }
        })
        if submitted { framesSubmitted += 1 }
    }

    /// The end of the overview, a skip, the session ending, Recording mode
    /// or Reduce Motion turned on: the timer stops, the host fades out over
    /// `fade` and `onFinish` hands over to the focus bar under it. With
    /// `hidingText` (Recording mode turned on) the scene, which holds the
    /// user's text, goes at once and only the bare floor fades.
    func finish(hidingText: Bool = false) {
        guard holdsInput else { return }
        state = .fading
        halt()
        if hidingText { HUDMotion.perform { metal.isHidden = true } }
        // Under Reduce Motion (turned on while it played) it goes at once.
        HUDMotion.animate(host, "opacity", to: Float(0), duration: MapOperationDuration.Briefing.fade, timing: HUDEasing.standard, env: env)
        hooks.later(MapOperationDuration.Briefing.fade) { [weak self] in self?.remove() }
        onFinish?()
    }

    /// The HUD's close or the module's leave: it stops where it is (the last
    /// frame leaves with them); the session keeps running. `releasing`: it is
    /// removed once a module's leave has gone (the HUD's close keeps it until
    /// the hidden HUD's deactivation asks again, so it never goes mid-close).
    func stop(releasing: Bool) {
        if holdsInput {
            state = .stopped
            halt()
        }
        guard releasing, state == .stopped else { return }
        hooks.later(HUDModuleContent.transitionDuration) { [weak self] in
            guard self?.state == .stopped else { return }
            self?.remove()
        }
    }

    /// Takes the host away at once and lets go of the scene, its targets and
    /// the frame ring on the render queue, after any frame still there.
    func remove() {
        guard state != .removed else { return }
        if holdsInput { halt() }
        state = .removed
        HUDMotion.perform { host.removeFromSuperlayer() }
        var held: [AnyObject] = []
        if let scene { held.append(scene) }
        if let offscreen { held.append(offscreen) }
        presenter?.release(held)
        scene = nil; script = nil; presenter = nil; timeline = nil; offscreen = nil
        onRemoved?()
    }

    private func halt() {
        cancelled.cancel()
        timer?.invalidate()
        timer = nil
    }
}
