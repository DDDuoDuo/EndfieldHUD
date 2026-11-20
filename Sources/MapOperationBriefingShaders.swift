import Metal
import CoreGraphics
import QuartzCore
import simd

/// The briefing's Metal programs (MAC-PLAN Phase 7, part A): the shader
/// source, the vertex layouts and buffer indices it reads (fixed, so no
/// pipeline is ever built with reflection: the NVK crash path), and the
/// compiled pipelines. The source is compiled at run time (D91: the
/// Command Line Tools this app builds with have no offline Metal compiler)
/// against MSL 2.0, so this Mac checks the same language a 10.15 Mac runs.
enum MapOperationBriefingShaders {
    /// Vertex-stage buffer slots.
    enum VertexBuffer { static let uniforms = 0, vertices = 1, style = 2 }
    /// Fragment-stage buffer slots.
    enum FragmentBuffer { static let style = 0, random = 1 }

    /// One frame's camera, shared by every draw. `viewport` is the target in
    /// device px; `pixelsPerDemo` maps demo px (the 850 px canvas) to it.
    struct Uniforms {
        var viewProjection: simd_float4x4
        var viewport: SIMD2<Float>
        var pixelsPerDemo: Float
        var focal: Float
    }
    /// Terrain, walls, buildings and colour decals: a world position and a
    /// packed colour (each triangle's three vertices carry its shade).
    struct ModelVertex { var x, y, z: Float; var colour: UInt32 }
    /// A textured decal (a site's shadow picture): world position and picture uv.
    struct PictureVertex { var x, y, z, u, v: Float }
    /// A line's point: world position and its distance along the line (world units, for dashes).
    struct LinePoint { var x, y, z: Float; var along: Float }
    /// One connected line, drawn as `count` points from `start` (closed: the
    /// last joins the first), `width` demo px wide, dashed when `dashOn` > 0
    /// (world units on and off). With `pairs` set the points are loose
    /// segments, two by two, with no joins (the floor's contours).
    struct LineRun {
        var start: UInt32, count: UInt32, closed: UInt32, colour: UInt32
        var width: Float, dashOn: Float, dashOff: Float, pairs: UInt32 = 0
        var segments: Int { Int(pairs != 0 ? count / 2 : closed != 0 ? count : count - 1) }
    }
    /// The floor dots: world size, clamped to `minimum`...`maximum` demo px on screen.
    struct DotStyle { var colour: UInt32; var worldSize, minimum, maximum: Float }
    /// A glyph quad's corner: world position (or demo px for screen text,
    /// `z` unused), atlas uv and packed colour; six per glyph.
    struct GlyphVertex { var x, y, z, u, v: Float; var colour: UInt32 }
    /// A flat 2D shape's vertex in demo px.
    struct ShapeVertex { var x, y: Float; var colour: UInt32 }
    /// The block reveal (part B): block and pixelation cell in device px,
    /// the shown share, the mask's offset and length, the blocks per row and the target size.
    struct RevealStyle { var block, cell, limit: Float; var offset, count, columns: UInt32; var width, height: Float }
    /// The vignette (part C), in device px: centre, the radius its fractions
    /// `inner` (clear) to `outer` (full colour) are of.
    struct VignetteStyle { var centreX, centreY, radius, inner, outer: Float; var colour: UInt32 }
    /// The scan line (part C), in device px: its centre, core thickness, glow
    /// spread (one standard deviation) and the glow's peak alpha.
    struct ScanStyle { var y, thickness, sigma, glowPeak: Float; var colour: UInt32 }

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

    static var source: String {
        let metric = MapOperationMetric.Briefing.self
        return """
        #include <metal_stdlib>
        using namespace metal;

        constant float lineFeather = \(metric.lineFeather);
        constant float miterCosine = \(metric.miterCosine);
        constant int revealTaps = \(metric.revealTaps);
        constant float glowReach = \(metric.glowReach);
        constant float minimumNear = \(metric.minimumNear);

        struct Uniforms { float4x4 viewProjection; float2 viewport; float pixelsPerDemo; float focal; };
        struct ModelVertex { packed_float3 position; uint colour; };
        struct PictureVertex { packed_float3 position; packed_float2 uv; };
        struct LinePoint { packed_float3 position; float along; };
        struct LineRun { uint start; uint count; uint closed; uint colour; float width; float dashOn; float dashOff; uint pairs; };
        struct DotStyle { uint colour; float worldSize; float minimum; float maximum; };
        struct GlyphVertex { packed_float3 position; packed_float2 uv; uint colour; };
        struct ShapeVertex { packed_float2 position; uint colour; };
        struct RevealStyle { float block; float cell; float limit; uint offset; uint count; uint columns; float width; float height; };
        struct VignetteStyle { float centreX; float centreY; float radius; float inner; float outer; uint colour; };
        struct ScanStyle { float y; float thickness; float sigma; float glowPeak; uint colour; };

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
        struct Plain { float4 position [[position]]; };
        struct Band { float4 position [[position]]; float offset [[center_no_perspective]]; };

        // Two triangles of the unit square: x picks a line's end, y its side.
        constant float2 unitQuad[6] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(0, 1), float2(1, 0), float2(1, 1) };

        static float4 premultiplied(uint colour) {
            float4 c = unpack_unorm4x8_to_float(colour);
            return float4(c.rgb * c.a, c.a);
        }
        // Demo px (y down) to clip space.
        static float2 screenClip(constant Uniforms& u, float2 demo) {
            float2 px = demo * u.pixelsPerDemo;
            return float2(px.x / u.viewport.x * 2 - 1, 1 - px.y / u.viewport.y * 2);
        }
        static float2 pixels(float4 clip, float2 viewport) { return clip.xy / clip.w * 0.5 * viewport; }
        static float2 direction(float2 v, float2 fallback) {
            float l = length(v);
            return l > 1e-4 ? v / l : fallback;
        }
        static float2 normalTo(float2 d) { return float2(-d.y, d.x); }

        // `fade` scales a draw's colours (a site's pad tint fading in); models pass 1.
        vertex Shaded briefingModelVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                          const device ModelVertex* vertices [[buffer(1)]], constant float& fade [[buffer(2)]]) {
            ModelVertex v = vertices[vid];
            Shaded out;
            out.position = u.viewProjection * float4(float3(v.position), 1);
            out.colour = premultiplied(v.colour) * fade;
            return out;
        }
        fragment float4 briefingShadedFragment(Shaded in [[stage_in]]) { return in.colour; }

        vertex Textured briefingPictureVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                              const device PictureVertex* vertices [[buffer(1)]], constant uint& tint [[buffer(2)]]) {
            PictureVertex v = vertices[vid];
            Textured out;
            out.position = u.viewProjection * float4(float3(v.position), 1);
            out.uv = float2(v.uv);
            out.colour = premultiplied(tint);
            return out;
        }
        fragment float4 briefingCoverageFragment(Textured in [[stage_in]], texture2d<float> coverage [[texture(0)]],
                                                 sampler s [[sampler(0)]]) {
            return in.colour * coverage.sample(s, in.uv).r;
        }

        vertex Textured briefingWorldGlyphVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                                 const device GlyphVertex* vertices [[buffer(1)]]) {
            GlyphVertex v = vertices[vid];
            Textured out;
            out.position = u.viewProjection * float4(float3(v.position), 1);
            out.uv = float2(v.uv);
            out.colour = premultiplied(v.colour);
            return out;
        }
        vertex Textured briefingScreenGlyphVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                                  const device GlyphVertex* vertices [[buffer(1)]]) {
            GlyphVertex v = vertices[vid];
            Textured out;
            out.position = float4(screenClip(u, float3(v.position).xy), 0, 1);
            out.uv = float2(v.uv);
            out.colour = premultiplied(v.colour);
            return out;
        }
        vertex Shaded briefingShapeVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                          const device ShapeVertex* vertices [[buffer(1)]]) {
            ShapeVertex v = vertices[vid];
            Shaded out;
            out.position = float4(screenClip(u, float2(v.position)), 0, 1);
            out.colour = premultiplied(v.colour);
            return out;
        }

        // Floor dots: screen-aligned squares sized by their depth (the demo's
        // g.rect). A dot behind the demo's clip collapses to nothing (the
        // floor reaches past the near plane, drawn with depth clamping).
        vertex Shaded briefingDotVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms& u [[buffer(0)]],
                                        const device packed_float3* centres [[buffer(1)]], constant DotStyle& style [[buffer(2)]]) {
            float4 clip = u.viewProjection * float4(float3(centres[iid]), 1);
            float side = clamp(style.worldSize * u.focal / clip.w, style.minimum, style.maximum) * u.pixelsPerDemo;
            clip.xy += (unitQuad[vid] - 0.5) * side / u.viewport * 2 * clip.w;
            if (clip.w < minimumNear) clip = float4(0, 0, 0, 1);
            Shaded out;
            out.position = clip;
            out.colour = premultiplied(style.colour);
            return out;
        }

        // Lines: each segment a screen-space quad, mitred against its
        // neighbours so joined segments share their join edge exactly (no
        // gap, no overlap); the fragment computes the pixel's coverage.
        vertex Stroke briefingLineVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms& u [[buffer(0)]],
                                         const device LinePoint* points [[buffer(1)]], constant LineRun& run [[buffer(2)]]) {
            uint n = run.count;
            bool closed = run.closed != 0, pairs = run.pairs != 0;
            uint k0 = pairs ? iid * 2 : iid, k1 = pairs ? k0 + 1 : closed ? (iid + 1) % n : iid + 1;
            uint kp = pairs ? k0 : k0 > 0 ? k0 - 1 : (closed ? n - 1 : k0);
            uint kn = pairs ? k1 : k1 + 1 < n ? k1 + 1 : (closed ? (k1 + 1) % n : k1);
            float4 c0 = u.viewProjection * float4(float3(points[run.start + k0].position), 1);
            float4 c1 = u.viewProjection * float4(float3(points[run.start + k1].position), 1);
            float4 cp = u.viewProjection * float4(float3(points[run.start + kp].position), 1);
            float4 cn = u.viewProjection * float4(float3(points[run.start + kn].position), 1);
            float2 s0 = pixels(c0, u.viewport), s1 = pixels(c1, u.viewport);
            float2 d = direction(s1 - s0, float2(1, 0));
            float2 dp = kp == k0 ? d : direction(s0 - pixels(cp, u.viewport), d);
            float2 dn = kn == k1 ? d : direction(pixels(cn, u.viewport) - s1, d);
            float2 n0 = normalTo(d);
            bool end = unitQuad[vid].x > 0.5;
            float side = unitQuad[vid].y * 2 - 1;
            float2 miter = direction(normalTo(end ? dn : dp) + n0, n0);
            float halfWidth = run.width * u.pixelsPerDemo * 0.5;
            float reach = (halfWidth + lineFeather) / max(dot(miter, n0), miterCosine);
            float4 clip = end ? c1 : c0;
            float2 at = (end ? s1 : s0) + side * miter * reach;
            Stroke out;
            out.position = float4(at / (0.5 * u.viewport) * clip.w, clip.z, clip.w);
            // A segment reaching behind the demo's clip is left out (the demo skips it).
            if (c0.w < minimumNear || c1.w < minimumNear) out.position = float4(0, 0, 0, 1);
            out.colour = premultiplied(run.colour);
            out.across = side * (halfWidth + lineFeather);
            out.halfWidth = halfWidth;
            out.along = points[run.start + (end ? k1 : k0)].along;
            out.dashOn = run.dashOn;
            out.dashOff = run.dashOff;
            return out;
        }
        fragment float4 briefingLineFragment(Stroke in [[stage_in]]) {
            if (in.dashOn > 0 && fmod(in.along, in.dashOn + in.dashOff) > in.dashOn) discard_fragment();
            float e = abs(in.across);
            float cover = clamp(min(in.halfWidth, e + 0.5) - max(-in.halfWidth, e - 0.5), 0.0, 1.0);
            return in.colour * cover;
        }

        vertex Plain briefingFullScreenVertex(uint vid [[vertex_id]]) {
            float2 p = float2((vid << 1) & 2, vid & 2);
            Plain out;
            out.position = float4(p * 2 - 1, 0, 1);
            return out;
        }
        // The block reveal: a block shows once its mask value is under the
        // shown share; a shown pixel reads its pixelation cell's average.
        fragment float4 briefingRevealFragment(Plain in [[stage_in]], texture2d<float> picture [[texture(0)]], sampler s [[sampler(0)]],
                                               constant RevealStyle& r [[buffer(0)]], const device float* random [[buffer(1)]]) {
            float2 p = in.position.xy;
            uint2 block = uint2(p / r.block);
            if (random[(block.y * r.columns + block.x + r.offset) % r.count] >= r.limit) discard_fragment();
            if (r.cell <= 1) return picture.read(uint2(p));
            float2 origin = floor(p / r.cell) * r.cell, size = float2(r.width, r.height);
            float4 sum = 0;
            for (int j = 0; j < revealTaps; j++)
                for (int i = 0; i < revealTaps; i++)
                    sum += picture.sample(s, (origin + (float2(i, j) + 0.5) * r.cell / revealTaps) / size);
            return sum / float(revealTaps * revealTaps);
        }
        fragment float4 briefingVignetteFragment(Plain in [[stage_in]], constant VignetteStyle& v [[buffer(0)]]) {
            float d = distance(in.position.xy, float2(v.centreX, v.centreY)) / v.radius;
            return premultiplied(v.colour) * clamp((d - v.inner) / (v.outer - v.inner), 0.0, 1.0);
        }
        vertex Band briefingScanVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]], constant ScanStyle& scan [[buffer(2)]]) {
            float reach = scan.thickness * 0.5 + glowReach * scan.sigma;
            float2 q = unitQuad[vid];
            float offset = (q.y * 2 - 1) * reach;
            Band out;
            out.position = float4(q.x * 2 - 1, 1 - (scan.y + offset) / u.viewport.y * 2, 0, 1);
            out.offset = offset;
            return out;
        }
        fragment float4 briefingScanFragment(Band in [[stage_in]], constant ScanStyle& scan [[buffer(0)]]) {
            float outside = max(abs(in.offset) - scan.thickness * 0.5, 0.0);
            float4 c = unpack_unorm4x8_to_float(scan.colour);
            float a = max(outside > 0 ? 0.0 : c.a, scan.glowPeak * exp(-outside * outside / (2 * scan.sigma * scan.sigma)));
            return float4(c.rgb * a, a);
        }
        """
    }
}

/// The briefing's compiled programs, made once for the app's life (about
/// 1 MB, as the source shell's programs survive a closed overlay). `prepare`
/// compiles on a utility queue at the first Map open (part C wires it), so
/// DEPLOY only reads `state`: a DEPLOY never compiles (the counters).
final class MapOperationBriefingPrograms {
    enum State { case idle, compiling, ready(MapOperationBriefingPrograms), failed }
    typealias Executor = (@escaping () -> Void) -> Void

    /// Scene-pass pipelines (multisampled, with the depth attachment, also
    /// for states that do not test depth; the reveal's M2 pass uses them
    /// too), then overlay-pass ones (one sample, no depth). A state used in
    /// both passes exists twice.
    enum Pipeline: CaseIterable {
        case model, decal, picture, lineDepth, lineFlat, dots, titleGlyph
        case reveal, worldGlyph, invertedGlyph, screenGlyph, overlayLine, shape, vignette, scan

        var scenePass: Bool {
            switch self {
            case .model, .decal, .picture, .lineDepth, .lineFlat, .dots, .titleGlyph: return true
            default: return false
            }
        }
        fileprivate var functions: (vertex: String, fragment: String) {
            switch self {
            case .model, .decal: return ("briefingModelVertex", "briefingShadedFragment")
            case .picture: return ("briefingPictureVertex", "briefingCoverageFragment")
            case .lineDepth, .lineFlat, .overlayLine: return ("briefingLineVertex", "briefingLineFragment")
            case .dots: return ("briefingDotVertex", "briefingShadedFragment")
            case .titleGlyph, .screenGlyph: return ("briefingScreenGlyphVertex", "briefingCoverageFragment")
            case .worldGlyph, .invertedGlyph: return ("briefingWorldGlyphVertex", "briefingCoverageFragment")
            case .shape: return ("briefingShapeVertex", "briefingShadedFragment")
            case .reveal: return ("briefingFullScreenVertex", "briefingRevealFragment")
            case .vignette: return ("briefingFullScreenVertex", "briefingVignetteFragment")
            case .scan: return ("briefingScanVertex", "briefingScanFragment")
            }
        }
        fileprivate enum Blend { case opaque, premultiplied, invert }
        fileprivate var blend: Blend {
            switch self {
            case .model: return .opaque
            case .invertedGlyph: return .invert
            default: return .premultiplied
            }
        }
    }
    /// Depth use: write (models), test only (decals and the tile's lines), none.
    enum Depth: CaseIterable { case write, test, none }

    let device: MTLDevice
    let queue: MTLCommandQueue
    /// Trilinear, clamped (glyph atlas, shadow pictures); bilinear without mips (the reveal).
    let mipmapSampler: MTLSamplerState
    let linearSampler: MTLSamplerState
    /// How long the library compile and the pipeline builds took (the harness reports them).
    let libraryMilliseconds: Double
    let pipelineMilliseconds: Double
    private let pipelines: [Pipeline: MTLRenderPipelineState]
    private let depths: [Depth: MTLDepthStencilState]

    func pipeline(_ pipeline: Pipeline) -> MTLRenderPipelineState { pipelines[pipeline]! }
    func depth(_ depth: Depth) -> MTLDepthStencilState { depths[depth]! }

    // MARK: State

    private static let lock = NSLock()
    private static var current = State.idle
    private static var libraries = 0, builds = 0
    private static var waiting: [(MapOperationBriefingPrograms?) -> Void] = []

    static var state: State { lock.lock(); defer { lock.unlock() }; return current }
    static var ready: MapOperationBriefingPrograms? {
        if case .ready(let programs) = state { return programs }
        return nil
    }
    /// Library compiles and pipeline builds so far in this run.
    static var libraryCompilations: Int { lock.lock(); defer { lock.unlock() }; return libraries }
    static var pipelineBuilds: Int { lock.lock(); defer { lock.unlock() }; return builds }

    /// Starts the one compile (idempotent); the executor is injected by
    /// tests to run it at once. A failure (no device, no 4x multisampling,
    /// a compile error) is final for this run: DEPLOY then goes straight to
    /// the timer (D82).
    static func prepare(work: Executor = { DispatchQueue.global(qos: .utility).async(execute: $0) }) {
        lock.lock()
        guard case .idle = current else { lock.unlock(); return }
        current = .compiling
        lock.unlock()
        work {
            let made = HUDMetalDevice.shared.flatMap { try? MapOperationBriefingPrograms(device: $0.device, queue: $0.queue) }
            // Core Animation's Metal support loads here too, not on the first DEPLOY (its layer is made on the main thread).
            if made != nil { _ = MapOperationBriefing.makeLayer(side: MapOperationBriefingTargets.side(renderScale: 1)) }
            lock.lock(); current = made.map(State.ready) ?? .failed
            let waiters = waiting; waiting = []
            lock.unlock()
            waiters.forEach { $0(made) }
        }
    }

    /// Runs `work` with the programs (nil when they failed) once the compile
    /// has settled: at once when it has, else on the compiling thread when it
    /// does. A DEPLOY within the compile waits here; it never compiles itself.
    static func whenSettled(_ work: @escaping (MapOperationBriefingPrograms?) -> Void) {
        lock.lock()
        switch current {
        case .ready(let programs): lock.unlock(); work(programs)
        case .failed: lock.unlock(); work(nil)
        case .idle, .compiling: waiting.append(work); lock.unlock()
        }
    }

    /// The compile failed (no device, no 4x multisampling, a compile error): DEPLOY goes straight to the timer (D82).
    static var hasFailed: Bool { if case .failed = state { return true }; return false }

    private enum Failure: Error { case unsupported, missing }

    private init(device: MTLDevice, queue: MTLCommandQueue) throws {
        let metric = MapOperationMetric.Briefing.self
        guard device.supportsTextureSampleCount(metric.sampleCount) else { throw Failure.unsupported }
        self.device = device
        self.queue = queue
        let options = MTLCompileOptions()
        options.languageVersion = .version2_0
        let started = CACurrentMediaTime()
        let library = try device.makeLibrary(source: MapOperationBriefingShaders.source, options: options)
        Self.lock.lock(); Self.libraries += 1; Self.lock.unlock()
        let compiled = CACurrentMediaTime()
        var states: [Pipeline: MTLRenderPipelineState] = [:]
        for pipeline in Pipeline.allCases {
            let descriptor = MTLRenderPipelineDescriptor()
            guard let vertex = library.makeFunction(name: pipeline.functions.vertex),
                  let fragment = library.makeFunction(name: pipeline.functions.fragment) else { throw Failure.missing }
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.rasterSampleCount = pipeline.scenePass ? metric.sampleCount : 1
            if pipeline.scenePass { descriptor.depthAttachmentPixelFormat = MapOperationBriefingTargets.depthFormat }
            let colour = descriptor.colorAttachments[0]!
            colour.pixelFormat = MapOperationBriefingTargets.colourFormat
            switch pipeline.blend {
            case .opaque: colour.isBlendingEnabled = false
            case .premultiplied:
                colour.isBlendingEnabled = true
                colour.sourceRGBBlendFactor = .one; colour.destinationRGBBlendFactor = .oneMinusSourceAlpha
                colour.sourceAlphaBlendFactor = .one; colour.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            case .invert:
                // src x (1 - dst) + dst x (1 - src): white text turns what is
                // behind it to its inverse (the demo's `difference` with white).
                colour.isBlendingEnabled = true
                colour.sourceRGBBlendFactor = .oneMinusDestinationColor; colour.destinationRGBBlendFactor = .oneMinusSourceColor
                colour.sourceAlphaBlendFactor = .zero; colour.destinationAlphaBlendFactor = .one
            }
            states[pipeline] = try device.makeRenderPipelineState(descriptor: descriptor)
            Self.lock.lock(); Self.builds += 1; Self.lock.unlock()
        }
        pipelines = states
        var depthStates: [Depth: MTLDepthStencilState] = [:]
        for depth in Depth.allCases {
            let descriptor = MTLDepthStencilDescriptor()
            switch depth {
            case .write: descriptor.depthCompareFunction = .less; descriptor.isDepthWriteEnabled = true
            case .test: descriptor.depthCompareFunction = .lessEqual; descriptor.isDepthWriteEnabled = false
            case .none: descriptor.depthCompareFunction = .always; descriptor.isDepthWriteEnabled = false
            }
            guard let state = device.makeDepthStencilState(descriptor: descriptor) else { throw Failure.missing }
            depthStates[depth] = state
        }
        depths = depthStates
        func sampler(mipmapped: Bool) throws -> MTLSamplerState {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = .linear; descriptor.magFilter = .linear
            descriptor.mipFilter = mipmapped ? .linear : .notMipmapped
            descriptor.sAddressMode = .clampToEdge; descriptor.tAddressMode = .clampToEdge
            guard let state = device.makeSamplerState(descriptor: descriptor) else { throw Failure.missing }
            return state
        }
        mipmapSampler = try sampler(mipmapped: true)
        linearSampler = try sampler(mipmapped: false)
        libraryMilliseconds = (compiled - started) * 1000
        pipelineMilliseconds = (CACurrentMediaTime() - compiled) * 1000
    }
}
