import Metal
import QuartzCore
import CoreGraphics

/// The Metal frame pieces the map's briefing and the OEM 3D Map share, on
/// the app's one device and queue (`HUDMetalDevice`): the drawable's formats
/// and the layer they draw into.
enum HUDMetalFrames {
    /// Drawables and resolve targets: 8-bit BGRA tagged sRGB (the shaders
    /// encode sRGB themselves), and 16-bit depth.
    static let colourFormat = MTLPixelFormat.bgra8Unorm
    static let depthFormat = MTLPixelFormat.depth16Unorm

    /// A Metal layer for a `side` px drawable, hidden until its first frame.
    /// `opaque`: its frames cover it (the briefing); else they are clear
    /// where nothing is drawn, premultiplied, over what lies under the layer
    /// (the 3D Map over its well). The first layer a process makes loads Core
    /// Animation's Metal support (about 1 to 5 ms on this M2), so the
    /// programs' compiles make one first, off any click.
    static func makeLayer(side: Int, opaque: Bool) -> CAMetalLayer {
        let metal = CAMetalLayer()
        HUDMotion.perform {
            metal.pixelFormat = colourFormat
            metal.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
            metal.framebufferOnly = true
            metal.isOpaque = opaque
            metal.drawableSize = CGSize(width: side, height: side)
            metal.isHidden = true
        }
        return metal
    }
}

extension HUDMetalFrames {
    typealias Executor = (@escaping () -> Void) -> Void

    /// A frame's colour target and, for a drawable, how it is presented.
    struct Target {
        let texture: MTLTexture
        let present: ((MTLCommandBuffer) -> Void)?
    }
}

/// What a presenter draws with: one frame of its scene into a colour target.
protocol HUDMetalRenderer: AnyObject {
    associatedtype Frame
    associatedtype Scene
    var queue: MTLCommandQueue { get }
    func encode(_ frame: Frame, scene: Scene, into target: MTLTexture, commandBuffer: MTLCommandBuffer)
}

/// Frame pacing (D92): the main thread hands a frame over and returns; one
/// serial render queue waits for a target (a layer's `nextDrawable` blocks
/// until one is free), encodes, commits and presents, with at most
/// `framesInFlight` command buffers on the GPU (waited on by the render
/// queue only), so the main thread never waits on the GPU or the compositor.
/// A presenter is used one of two ways:
/// - `submit`, from a frame timer (the briefing): a tick while the previous
///   frame is still on the render queue is skipped; the next tick follows.
/// - `request`, on each change to show (the 3D Map, which has no timer when
///   idle): the latest request wins and is drawn once the render queue frees,
///   at most one frame per `Pacing.interval`, so a burst of changes costs one
///   frame an interval and the last state always shows.
/// The render executor and the pacing's clock are injected by tests.
final class HUDMetalPresenter<Renderer: HUDMetalRenderer> {
    typealias Executor = HUDMetalFrames.Executor
    typealias Target = HUDMetalFrames.Target

    /// When requested frames start: one per `interval` (the frame loop's,
    /// longer under Low Power) by `now`; a frame asked for sooner waits
    /// through `later`; `deliver` brings the render queue's end of a frame
    /// back to the main thread.
    struct Pacing {
        var interval: () -> TimeInterval = { HUDRuntimeAppearance.currentFrameInterval }
        var now: () -> TimeInterval = { CACurrentMediaTime() }
        var later: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
        var deliver: Executor = { DispatchQueue.main.async(execute: $0) }
    }

    private struct Request {
        let make: () -> Renderer.Frame
        let scene: Renderer.Scene
        let target: () -> Target?
        let completed: ((MTLCommandBuffer) -> Void)?
    }

    let renderer: Renderer
    private let render: Executor
    private let pacing: Pacing
    private let inFlight: DispatchSemaphore
    private let lock = NSLock()
    private var queued = false
    /// Main thread: the latest request not yet handed over, whether it waits
    /// for the interval, and when the last requested frame was handed over.
    private var pending: Request?
    private var waiting = false
    private var lastStart: TimeInterval?

    init(renderer: Renderer, framesInFlight: Int, label: String, render: Executor? = nil, pacing: Pacing = Pacing()) {
        self.renderer = renderer
        self.pacing = pacing
        inFlight = DispatchSemaphore(value: framesInFlight)
        let queue = DispatchQueue(label: label, qos: .userInteractive)
        self.render = render ?? { queue.async(execute: $0) }
    }

    /// Hands a frame to the render queue, made there by `make` (the main
    /// thread only reads the clock and the time left); false (the tick is
    /// skipped) while the previous one is still there. `target` runs on the
    /// render queue (nil skips the frame: the last one stays); `completed`
    /// runs on the GPU's completion thread.
    @discardableResult
    func submit(_ make: @escaping () -> Renderer.Frame, scene: Renderer.Scene, target: @escaping () -> Target?,
                completed: ((MTLCommandBuffer) -> Void)? = nil) -> Bool {
        submit(make, scene: scene, target: target, completed: completed, ended: nil)
    }

    /// Asks for a frame of the current state (main thread); see the type's notes.
    func request(_ make: @escaping () -> Renderer.Frame, scene: Renderer.Scene, target: @escaping () -> Target?,
                 completed: ((MTLCommandBuffer) -> Void)? = nil) {
        pending = Request(make: make, scene: scene, target: target, completed: completed)
        pump()
    }

    /// Lets go of `objects` on the render queue, after any frame still queued there.
    func release(_ objects: [AnyObject]) {
        render { withExtendedLifetime(objects) {} }
    }

    /// Hands the pending request over when it may start; `waited`: its wait for the interval is over.
    private func pump(waited: Bool = false) {
        guard let next = pending, !waiting else { return }
        let now = pacing.now(), interval = pacing.interval()
        if !waited, let last = lastStart, now - last < interval {
            waiting = true
            pacing.later(interval - (now - last)) { [weak self] in
                self?.waiting = false
                self?.pump(waited: true)
            }
            return
        }
        let deliver = pacing.deliver
        guard submit(next.make, scene: next.scene, target: next.target, completed: next.completed,
                     ended: { [weak self] in deliver { self?.pump() } }) else { return }
        pending = nil
        lastStart = now
    }

    private func submit(_ make: @escaping () -> Renderer.Frame, scene: Renderer.Scene, target: @escaping () -> Target?,
                        completed: ((MTLCommandBuffer) -> Void)?, ended: (() -> Void)?) -> Bool {
        lock.lock()
        guard !queued else { lock.unlock(); return false }
        queued = true
        lock.unlock()
        render { [self] in
            defer {
                lock.lock(); queued = false; lock.unlock()
                ended?()
            }
            inFlight.wait()
            guard let destination = target(), let commands = renderer.queue.makeCommandBuffer() else { inFlight.signal(); return }
            renderer.encode(make(), scene: scene, into: destination.texture, commandBuffer: commands)
            destination.present?(commands)
            commands.addCompletedHandler { [inFlight] buffer in
                inFlight.signal()
                completed?(buffer)
            }
            commands.commit()
        }
        return true
    }
}
