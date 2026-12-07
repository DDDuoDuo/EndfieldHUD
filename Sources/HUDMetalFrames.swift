import Metal
import QuartzCore
import CoreGraphics
import simd

/// The Metal frame pieces the map's briefing and the OEM 3D Map share, on
/// the app's one device and queue (`HUDMetalDevice`): the drawable's formats
/// and the layer they draw into. The source shell (`HUDSourceMetalRenderer`)
/// hands its frames to the presenter too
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
    /// Where a multisampled target that is cleared and only resolved lives on
    /// `device`: in tile memory alone on Apple GPUs (memoryless, no video
    /// memory), private elsewhere.
    static func targetStorage(_ device: MTLDevice) -> MTLStorageMode {
        if #available(macOS 11.0, *), device.supportsFamily(.apple1) { return .memoryless }
        return .private
    }

    /// A layer's drawables on `device`: `counts.tileMemory` where the
    /// multisampled targets cost no video memory, else `counts.videoMemory` (D107).
    static func drawableCount(_ device: MTLDevice, counts: (tileMemory: Int, videoMemory: Int)) -> Int {
        targetStorage(device) == .private ? counts.videoMemory : counts.tileMemory
    }

    /// A buffer holding `items`, written once on a worker and then only read:
    /// shared storage where the GPU reads system memory (Apple GPUs and Intel's
    /// own), managed where it has its own memory, so it is not read across the
    /// bus every frame.
    static func buffer<T>(_ items: [T], device: MTLDevice) -> MTLBuffer? {
        guard !items.isEmpty else { return nil }
        let storage: MTLResourceOptions = device.hasUnifiedMemory ? .storageModeShared : .storageModeManaged
        return items.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: storage) }
    }

    typealias Executor = (@escaping () -> Void) -> Void
    /// Where programs compile: a utility queue, off the main thread.
    static let compileQueue: Executor = { DispatchQueue.global(qos: .utility).async(execute: $0) }

    /// Blending for colours that come premultiplied by their alpha: the
    /// source over what is there.
    static func blendPremultiplied(_ colour: MTLRenderPipelineColorAttachmentDescriptor) {
        colour.isBlendingEnabled = true
        colour.sourceRGBBlendFactor = .one; colour.destinationRGBBlendFactor = .oneMinusSourceAlpha
        colour.sourceAlphaBlendFactor = .one; colour.destinationAlphaBlendFactor = .oneMinusSourceAlpha
    }

    /// A frame's colour target and, for a drawable, how it is presented.
    struct Target {
        let texture: MTLTexture
        let present: ((MTLCommandBuffer) -> Void)?
    }
}

/// A set of programs compiled once for the app's life, off any click: the
/// first `prepare` starts the one compile (`make`, on the executor tests
/// inject to run it at once); later ones do nothing. A failure (no device, a
/// sample count the GPU lacks, a compile error) is final for the run.
/// Callers never compile: they read `ready` or wait in `whenSettled`.
final class HUDMetalCompile<Programs: AnyObject> {
    enum State { case idle, compiling, ready(Programs), failed }
    typealias Executor = HUDMetalFrames.Executor

    private let make: () -> Programs?
    private let lock = NSLock()
    private var current = State.idle
    private var waiting: [(Programs?) -> Void] = []

    init(make: @escaping () -> Programs?) { self.make = make }

    var state: State { lock.lock(); defer { lock.unlock() }; return current }
    var ready: Programs? {
        if case .ready(let programs) = state { return programs }
        return nil
    }
    var hasFailed: Bool { if case .failed = state { return true }; return false }

    func prepare(work: Executor = HUDMetalFrames.compileQueue) {
        lock.lock()
        guard case .idle = current else { lock.unlock(); return }
        current = .compiling
        lock.unlock()
        work { [self] in
            let made = make()
            lock.lock(); current = made.map(State.ready) ?? .failed
            let waiters = waiting; waiting = []
            lock.unlock()
            waiters.forEach { $0(made) }
        }
    }

    /// Runs `work` with the programs (nil when they failed) once the compile
    /// has settled: at once when it has, else on the compiling thread when it does.
    func whenSettled(_ work: @escaping (Programs?) -> Void) {
        lock.lock()
        switch current {
        case .ready(let programs): lock.unlock(); work(programs)
        case .failed: lock.unlock(); work(nil)
        case .idle, .compiling: waiting.append(work); lock.unlock()
        }
    }
}

/// A camera's eye and orthonormal basis. Its view matrix puts x along
/// `right`, y along `up` and the depth along `forward` from the eye; the
/// briefing pairs it with its perspective, the 3D Map with an orthographic
/// projection.
struct HUDMetalView {
    var eye: SIMD3<Float>
    var forward: SIMD3<Float>
    var right: SIMD3<Float>
    var up: SIMD3<Float>

    var matrix: simd_float4x4 {
        simd_float4x4(columns: (SIMD4(right.x, up.x, forward.x, 0), SIMD4(right.y, up.y, forward.y, 0),
                                SIMD4(right.z, up.z, forward.z, 0),
                                SIMD4(-simd_dot(right, eye), -simd_dot(up, eye), -simd_dot(forward, eye), 1)))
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
/// - `request` with no interval (the source shell, whose frames the watch's
///   frame timer already paces): each frame starts once the render queue frees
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

/// A frame's multisampled colour and depth, `side` px square, `sampleCount`
/// samples. Every pass clears the colour and only resolves out of it, so on
/// Apple GPUs it lives in tile memory alone (memoryless), private elsewhere;
/// the depth too, unless a later pass loads it (`keepsDepth`).
class HUDMetalTargets {
    let side: Int
    let sampleCount: Int
    let colour: MTLTexture
    let depth: MTLTexture

    init?(device: MTLDevice, side: Int, sampleCount: Int, keepsDepth: Bool) {
        let tile = HUDMetalFrames.targetStorage(device)
        guard let colour = Self.texture(device, HUDMetalFrames.colourFormat, side: side, sampleCount: sampleCount, storage: tile, usage: .renderTarget),
              let depth = Self.texture(device, HUDMetalFrames.depthFormat, side: side, sampleCount: sampleCount, storage: keepsDepth ? .private : tile,
                                       usage: .renderTarget) else { return nil }
        self.side = side
        self.sampleCount = sampleCount
        self.colour = colour
        self.depth = depth
    }

    var allocatedBytes: Int { colour.allocatedSize + depth.allocatedSize }

    /// A `side` px square texture, multisampled when `sampleCount` is over 1.
    static func texture(_ device: MTLDevice, _ format: MTLPixelFormat, side: Int, sampleCount: Int, storage: MTLStorageMode,
                        usage: MTLTextureUsage) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: false)
        if sampleCount > 1 {
            descriptor.textureType = .type2DMultisample
            descriptor.sampleCount = sampleCount
        }
        descriptor.storageMode = storage
        descriptor.usage = usage
        return device.makeTexture(descriptor: descriptor)
    }
}

/// The shader pieces the briefing and the 3D Map share, compiled into each
/// one's library (MSL 2.0 at run time): screen-width lines with dashes and
/// mitred joins, the anti-aliased fragment they need, screen-aligned squares
/// and flat shapes in device px, premultiplied colours. Also the Swift side
/// of the line layouts and the colour packing the shaders read.
enum HUDMetalShaders {
    /// Lines: the anti-aliased fringe beyond half the width (device px), and
    /// the sharpest join kept mitred (the cosine of half its turn; sharper
    /// joins are clipped to this).
    enum Line {
        static let feather: Float = 1
        static let miterCosine: Float = 0.25
    }

    /// A line's point: its position and its distance along the line (for dashes).
    struct LinePoint { var x, y, z: Float; var along: Float }
    /// One connected line, drawn as `count` points from `start` (closed: the
    /// last joins the first), `width` wide, dashed when `dashOn` > 0. With
    /// `pairs` set the points are loose segments, two by two, with no joins.
    struct LineRun {
        var start: UInt32, count: UInt32, closed: UInt32, colour: UInt32
        var width: Float, dashOn: Float, dashOff: Float, pairs: UInt32 = 0
        var segments: Int { Int(pairs != 0 ? count / 2 : closed != 0 ? count : count - 1) }
    }
    /// How a view measures its lines: device px per width unit, dash units
    /// per unit along the line, device px per dash unit, and the clip w under
    /// which a segment is left out (behind a perspective's near clip).
    struct StrokeScale { var width, along, dash, minimumW: Float }

    /// `colour` in sRGB as the shaders unpack it (`unpack_unorm4x8_to_float`:
    /// red in the low byte), straight alpha.
    static func packed(_ colour: CGColor) -> UInt32 {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let parts = colour.converted(to: space, intent: .defaultIntent, options: nil)?.components ?? [0, 0, 0, 1]
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(1, max(0, value)) * 255).rounded()) }
        let rgb = parts.count >= 3 ? (parts[0], parts[1], parts[2]) : (parts[0], parts[0], parts[0])
        return byte(rgb.0) | byte(rgb.1) << 8 | byte(rgb.2) << 16 | byte(parts.last ?? 1) << 24
    }

    /// `colour` as a pass's clear colour (sRGB values, as the target stores them).
    static func clearColour(_ colour: CGColor) -> MTLClearColor {
        let value = unpack(packed(colour))
        return MTLClearColor(red: Double(value.x), green: Double(value.y), blue: Double(value.z), alpha: Double(value.w))
    }

    /// `colour` with its alpha scaled by `fade` (0 to 1).
    static func faded(_ colour: UInt32, by fade: Float) -> UInt32 {
        guard fade < 1 else { return colour }
        let alpha = UInt32((Float(colour >> 24) * max(0, fade)).rounded())
        return colour & 0x00FF_FFFF | alpha << 24
    }

    static func unpack(_ colour: UInt32) -> SIMD4<Float> {
        SIMD4(Float(colour & 255), Float(colour >> 8 & 255), Float(colour >> 16 & 255), Float(colour >> 24 & 255)) / 255
    }

    static var common: String {
        """
        #include <metal_stdlib>
        using namespace metal;

        constant float lineFeather = \(Line.feather);
        constant float miterCosine = \(Line.miterCosine);

        struct LinePoint { packed_float3 position; float along; };
        struct LineRun { uint start; uint count; uint closed; uint colour; float width; float dashOn; float dashOff; uint pairs; };
        struct StrokeScale { float width; float along; float dash; float minimumW; };

        struct Shaded { float4 position [[position]]; float4 colour; };
        struct Textured { float4 position [[position]]; float2 uv; float4 colour; };
        struct Stroke {
            float4 position [[position]];
            float4 colour [[flat]];
            float across [[center_no_perspective]];
            float halfWidth [[flat]];
            float along;
            float dashOn [[flat]];
            float dashOff [[flat]];
        };

        // Two triangles of the unit square: x picks a line's end, y its side.
        constant float2 unitQuad[6] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(0, 1), float2(1, 0), float2(1, 1) };

        static float4 premultiplied(uint colour) {
            float4 c = unpack_unorm4x8_to_float(colour);
            return float4(c.rgb * c.a, c.a);
        }
        // Device px (y down) to clip space.
        static float2 pixelClip(float2 px, float2 viewport) { return float2(px.x / viewport.x * 2 - 1, 1 - px.y / viewport.y * 2); }
        static float2 pixels(float4 clip, float2 viewport) { return clip.xy / clip.w * 0.5 * viewport; }
        static float2 direction(float2 v, float2 fallback) {
            float l = length(v);
            return l > 1e-4 ? v / l : fallback;
        }
        static float2 normalTo(float2 d) { return float2(-d.y, d.x); }
        // A screen-aligned square `side` device px wide around `clip`: corner `vid` of `unitQuad`.
        static float4 screenSquare(float4 clip, float side, float2 viewport, uint vid) {
            clip.xy += (unitQuad[vid] - 0.5) * side / viewport * 2 * clip.w;
            return clip;
        }

        // Lines: each segment a screen-space quad, mitred against its
        // neighbours so joined segments share their join edge exactly (no
        // gap, no overlap); the fragment computes the pixel's coverage.
        static Stroke strokeCorner(uint vid, uint iid, float4x4 viewProjection, float2 viewport, StrokeScale scale,
                                   const device LinePoint* points, constant LineRun& run) {
            uint n = run.count;
            bool closed = run.closed != 0, pairs = run.pairs != 0;
            uint k0 = pairs ? iid * 2 : iid, k1 = pairs ? k0 + 1 : closed ? (iid + 1) % n : iid + 1;
            uint kp = pairs ? k0 : k0 > 0 ? k0 - 1 : (closed ? n - 1 : k0);
            uint kn = pairs ? k1 : k1 + 1 < n ? k1 + 1 : (closed ? (k1 + 1) % n : k1);
            float4 c0 = viewProjection * float4(float3(points[run.start + k0].position), 1);
            float4 c1 = viewProjection * float4(float3(points[run.start + k1].position), 1);
            float4 cp = viewProjection * float4(float3(points[run.start + kp].position), 1);
            float4 cn = viewProjection * float4(float3(points[run.start + kn].position), 1);
            float2 s0 = pixels(c0, viewport), s1 = pixels(c1, viewport);
            float2 d = direction(s1 - s0, float2(1, 0));
            float2 dp = kp == k0 ? d : direction(s0 - pixels(cp, viewport), d);
            float2 dn = kn == k1 ? d : direction(pixels(cn, viewport) - s1, d);
            float2 n0 = normalTo(d);
            bool end = unitQuad[vid].x > 0.5;
            float side = unitQuad[vid].y * 2 - 1;
            float2 miter = direction(normalTo(end ? dn : dp) + n0, n0);
            float halfWidth = run.width * scale.width * 0.5;
            float reach = (halfWidth + lineFeather) / max(dot(miter, n0), miterCosine);
            float4 clip = end ? c1 : c0;
            float2 at = (end ? s1 : s0) + side * miter * reach;
            Stroke out;
            out.position = float4(at / (0.5 * viewport) * clip.w, clip.z, clip.w);
            // A segment reaching behind a perspective's near clip is left out.
            if (c0.w < scale.minimumW || c1.w < scale.minimumW) out.position = float4(0, 0, 0, 1);
            out.colour = premultiplied(run.colour);
            out.across = side * (halfWidth + lineFeather);
            out.halfWidth = halfWidth;
            out.along = points[run.start + (end ? k1 : k0)].along * scale.along;
            out.dashOn = run.dashOn * scale.dash;
            out.dashOff = run.dashOff * scale.dash;
            return out;
        }

        fragment float4 hudShadedFragment(Shaded in [[stage_in]]) { return in.colour; }
        fragment float4 hudCoverageFragment(Textured in [[stage_in]], texture2d<float> coverage [[texture(0)]], sampler s [[sampler(0)]]) {
            return in.colour * coverage.sample(s, in.uv).r;
        }
        fragment float4 hudLineFragment(Stroke in [[stage_in]]) {
            if (in.dashOn > 0 && fmod(in.along, in.dashOn + in.dashOff) > in.dashOn) discard_fragment();
            float e = abs(in.across);
            float cover = clamp(min(in.halfWidth, e + 0.5) - max(-in.halfWidth, e - 0.5), 0.0, 1.0);
            return in.colour * cover;
        }
        """
    }
}
