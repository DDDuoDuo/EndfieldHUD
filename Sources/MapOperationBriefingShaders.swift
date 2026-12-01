import Metal
import CoreGraphics
import QuartzCore
import simd

/// The briefing's Metal programs (MAC-PLAN Phase 7, part A): the shader
/// source (after the shared pieces, `HUDMetalShaders.common`), the vertex
/// layouts and buffer indices it reads (fixed, so no pipeline is ever built
/// with reflection: the NVK crash path), and the compiled pipelines. The
/// source is compiled at run time (D91: the Command Line Tools this app
/// builds with have no offline Metal compiler) against MSL 2.0, so this Mac
/// checks the same language a 10.15 Mac runs.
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

    static var source: String {
        let metric = MapOperationMetric.Briefing.self
        return HUDMetalShaders.common + """

        constant int revealTaps = \(metric.revealTaps);
        constant float glowReach = \(metric.glowReach);
        constant float minimumNear = \(metric.minimumNear);

        struct Uniforms { float4x4 viewProjection; float2 viewport; float pixelsPerDemo; float focal; };
        struct ModelVertex { packed_float3 position; uint colour; };
        struct PictureVertex { packed_float3 position; packed_float2 uv; };
        struct DotStyle { uint colour; float worldSize; float minimum; float maximum; };
        struct GlyphVertex { packed_float3 position; packed_float2 uv; uint colour; };
        struct ShapeVertex { packed_float2 position; uint colour; };
        struct RevealStyle { float block; float cell; float limit; uint offset; uint count; uint columns; float width; float height; };
        struct VignetteStyle { float centreX; float centreY; float radius; float inner; float outer; uint colour; };
        struct ScanStyle { float y; float thickness; float sigma; float glowPeak; uint colour; };

        struct Plain { float4 position [[position]]; };
        struct Band { float4 position [[position]]; float offset [[center_no_perspective]]; };

        // Demo px (y down) to clip space.
        static float2 screenClip(constant Uniforms& u, float2 demo) { return pixelClip(demo * u.pixelsPerDemo, u.viewport); }

        // `fade` scales a draw's colours (a site's pad tint fading in); models pass 1.
        vertex Shaded briefingModelVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                          const device ModelVertex* vertices [[buffer(1)]], constant float& fade [[buffer(2)]]) {
            ModelVertex v = vertices[vid];
            Shaded out;
            out.position = u.viewProjection * float4(float3(v.position), 1);
            out.colour = premultiplied(v.colour) * fade;
            return out;
        }

        vertex Textured briefingPictureVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]],
                                              const device PictureVertex* vertices [[buffer(1)]], constant uint& tint [[buffer(2)]]) {
            PictureVertex v = vertices[vid];
            Textured out;
            out.position = u.viewProjection * float4(float3(v.position), 1);
            out.uv = float2(v.uv);
            out.colour = premultiplied(tint);
            return out;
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
            clip = screenSquare(clip, side, u.viewport, vid);
            if (clip.w < minimumNear) clip = float4(0, 0, 0, 1);
            Shaded out;
            out.position = clip;
            out.colour = premultiplied(style.colour);
            return out;
        }

        vertex Stroke briefingLineVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms& u [[buffer(0)]],
                                         const device LinePoint* points [[buffer(1)]], constant LineRun& run [[buffer(2)]]) {
            StrokeScale scale = { u.pixelsPerDemo, 1, 1, minimumNear };
            return strokeCorner(vid, iid, u.viewProjection, u.viewport, scale, points, run);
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
            case .model, .decal: return ("briefingModelVertex", "hudShadedFragment")
            case .picture: return ("briefingPictureVertex", "hudCoverageFragment")
            case .lineDepth, .lineFlat, .overlayLine: return ("briefingLineVertex", "hudLineFragment")
            case .dots: return ("briefingDotVertex", "hudShadedFragment")
            case .titleGlyph, .screenGlyph: return ("briefingScreenGlyphVertex", "hudCoverageFragment")
            case .worldGlyph, .invertedGlyph: return ("briefingWorldGlyphVertex", "hudCoverageFragment")
            case .shape: return ("briefingShapeVertex", "hudShadedFragment")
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
            if made != nil { _ = HUDMetalFrames.makeLayer(side: MapOperationBriefingTargets.side(renderScale: 1), opaque: true) }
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
            if pipeline.scenePass { descriptor.depthAttachmentPixelFormat = HUDMetalFrames.depthFormat }
            let colour = descriptor.colorAttachments[0]!
            colour.pixelFormat = HUDMetalFrames.colourFormat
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
