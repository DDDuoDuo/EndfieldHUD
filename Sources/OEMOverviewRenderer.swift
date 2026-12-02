import CoreGraphics
import Foundation
import Metal
import simd

// MARK: - Shaders

/// The Overview's Metal programs (OEM's Diorama looks, its `Qn` and `In`
/// written for Metal) and the layouts they read: the contour terrain (dark
/// relief lit by facing, OEM's height lines coloured by its ramp, faded to
/// the frame's edge), the white models (grey where they face the camera,
/// white at the rim, the screen hatch on the faces), the plates and glows
/// (one-channel pictures adding light), and Dijiang's hull (OEM's lights in
/// its own frame, see-through, back faces fainter). Colours are written as
/// OEM's site writes them, display values, premultiplied; the plates add
/// light without covering what is under the frame.
enum OEMOverviewShaders {
    enum VertexBuffer { static let uniforms = 0, vertices = 1 }
    enum FragmentBuffer { static let uniforms = 0, style = 1 }

    /// A vertex in panel space: its model's height, its normal and the
    /// terrain's auxiliary normal (signed 8-bit; w 0 when it has none), and
    /// its texture coordinates (two half floats). 28 bytes.
    struct Vertex {
        var x, y, z: Float
        var height: Float
        var normal: UInt32
        var aux: UInt32
        var uv: UInt32

        init(position: SIMD3<Float>, height: Float, normal: UInt32, aux: UInt32, uv: UInt32) {
            x = position.x; y = position.y; z = position.z
            self.height = height; self.normal = normal; self.aux = aux; self.uv = uv
        }

        var position: SIMD3<Float> { SIMD3(x, y, z) }
    }

    /// A frame's camera: the view and projection, a unit step toward the
    /// camera, and the target's side (device px) twice.
    struct Uniforms {
        var viewProjection: simd_float4x4
        var toCamera: SIMD4<Float>
        var viewport: SIMD4<Float>
    }

    /// One draw's values (`OEMOverviewModel.style`): its look's two colours
    /// (the hull: its turn's first two columns), its picture's scale and
    /// offset (the hatch: its repeat and grey), the terrain's height axis
    /// (the hull: its turn's last column and how lit it is), the terrain's
    /// contour values, and its opacity, lightness and rim.
    struct Style: Equatable {
        var colourA = SIMD4<Float>.zero
        var colourB = SIMD4<Float>.zero
        var texture = SIMD4<Float>.zero
        var axis = SIMD4<Float>.zero
        var contourA = SIMD4<Float>.zero
        var contourB = SIMD4<Float>.zero
        var contourC = SIMD4<Float>.zero
        var contourD = SIMD4<Float>.zero
        var look = SIMD4<Float>.zero
    }

    static var source: String {
        let rules = OEMRules.Overview.self, scene = OEMRules.Scene.self
        func light(_ hex: UInt32, _ strength: Double) -> String {
            let c = OEMSceneColour.linear(hex) * strength
            return "float3(\(Float(c.x)), \(Float(c.y)), \(Float(c.z)))"
        }
        func vector(_ v: SIMD3<Float>) -> String { "float3(\(v.x), \(v.y), \(v.z))" }
        return HUDMetalShaders.common + """

        constant float2 hatchBand = float2(\(rules.hatchBand.lowerBound), \(rules.hatchBand.upperBound));
        constant float3 skyLight = \(light(scene.skyLight, scene.hemisphereStrength));
        constant float3 groundLight = \(light(scene.groundLight, scene.hemisphereStrength));
        constant float3 keyLight = \(light(scene.keyLight, scene.keyStrength));
        constant float3 keyDirection = \(vector(simd_normalize(scene.keyFrom)));
        constant float3 fillLight = \(light(scene.fillLight, scene.fillStrength));
        constant float3 fillDirection = \(vector(simd_normalize(scene.fillFrom)));
        constant float hullShade = \(rules.hullShade);
        constant float hullRim = \(rules.hullRim);
        constant float hullRimPower = \(rules.hullRimPower);
        constant float hullHatch = \(rules.hullHatch);
        constant float2 hullCrease = float2(\(rules.hullCrease.lowerBound), \(rules.hullCrease.upperBound));
        constant float2 hullFaceMix = float2(\(rules.hullFaceMix.base), \(rules.hullFaceMix.crease));
        constant float2 hullAlpha = float2(\(rules.hullFront), \(rules.hullBack));
        constant float3 hullLit = \(vector(rules.hullLit));

        struct OverviewUniforms { float4x4 viewProjection; float4 toCamera; float4 viewport; };
        struct OverviewStyle { float4 colourA; float4 colourB; float4 texture; float4 axis; float4 contourA; float4 contourB; float4 contourC;
                               float4 contourD; float4 look; };
        struct OverviewVertex { packed_float3 position; float height; uint normal; uint aux; uint uv; };
        struct OverviewOut {
            float4 position [[position]];
            float3 world;
            float3 normal;
            float3 aux;
            float auxSet;
            float height;
            float2 uv;
        };

        vertex OverviewOut oemOverviewVertex(uint vid [[vertex_id]], constant OverviewUniforms& u [[buffer(0)]],
                                             const device OverviewVertex* vertices [[buffer(1)]]) {
            OverviewVertex v = vertices[vid];
            OverviewOut out;
            out.world = float3(v.position);
            out.position = u.viewProjection * float4(out.world, 1);
            out.normal = unpack_snorm4x8_to_float(v.normal).xyz;
            float4 aux = unpack_snorm4x8_to_float(v.aux);
            out.aux = aux.xyz;
            out.auxSet = aux.w;
            out.height = v.height;
            out.uv = float2(as_type<half2>(v.uv));
            return out;
        }

        // OEM's smoothstep, which also runs downhill and steps when its ends meet.
        static float recovered(float e0, float e1, float x) {
            float d = e1 - e0;
            if (abs(d) < 1e-7) return x >= e0 ? 1.0 : 0.0;
            float t = clamp((x - e0) / d, 0.0, 1.0);
            return t * t * (3.0 - 2.0 * t);
        }
        // The hatch's band length from 0 to x along the diagonal (one band per tile).
        static float bandTo(float x) { return floor(x) * (hatchBand.y - hatchBand.x) + clamp(fract(x), hatchBand.x, hatchBand.y) - hatchBand.x; }
        // OEM's `T_building_lines` tiled `repeat` times across the frame: the
        // pixel's share of the diagonal band (y down, as the picture shows upright).
        static float hatch(float2 px, float2 viewport, float2 repeat) {
            float u = px.x * repeat.x / viewport.x - px.y * repeat.y / viewport.y;
            float w = max(abs(repeat.x / viewport.x) + abs(repeat.y / viewport.y), 1e-4);
            return (bandTo(u + w * 0.5) - bandTo(u - w * 0.5)) / w;
        }

        fragment float4 oemOverviewContour(OverviewOut in [[stage_in]], constant OverviewUniforms& u [[buffer(0)]],
                                           constant OverviewStyle& s [[buffer(1)]], texture2d<float> ramp [[texture(0)]],
                                           sampler rampSampler [[sampler(0)]]) {
            float3 v = normalize(u.toCamera.xyz), n = normalize(in.normal);
            float phase = fract(in.height * s.contourA.x);
            float2 rampUV = float2(in.height, 0.5) * s.texture.xy + s.texture.zw;
            float3 rampColour = ramp.sample(rampSampler, float2(rampUV.x, 1 - rampUV.y)).rgb;
            float nh = dot(n, s.axis.xyz);
            float slope = sqrt(max(1 - nh * nh, 0.0));
            float3 rowX = float3(u.viewProjection[0][0], u.viewProjection[1][0], u.viewProjection[2][0]);
            float3 rowY = float3(u.viewProjection[0][1], u.viewProjection[1][1], u.viewProjection[2][1]);
            float2 pn = normalize(float2(dot(rowX, n), dot(rowY, n)) + float2(1e-9));
            float2 q = pn * float2(u.viewport.y / u.viewport.x, 1) * (0.1 * s.contourA.y);
            float eps = (1.0 / 3600.0) * s.contourA.z;
            float2 rep = float2(abs(q.x) < eps ? -sign(q.x) * eps : 0.0, abs(q.y) < eps ? -sign(q.y) * eps : 0.0);
            float aa = max(length(rep), 0.1 * s.contourA.y);
            float cover = clamp((aa * slope - phase) * s.contourA.w, 0.0, 1.0) + clamp((aa * slope + phase - 1) * s.contourA.w, 0.0, 1.0);
            float facing = recovered(s.contourB.x, s.contourB.y, recovered(0, 1, clamp(dot(v, n), 0.0, 1.0)));
            cover += s.contourB.z * facing;
            float3 terrainN = mix(normalize(in.aux + float3(1e-9)), n, s.contourC.y);
            float faced = s.axis.w > 0.5 && in.auxSet <= 0 ? 0.0 : clamp(dot(v, terrainN), 0.0, 1.0);
            float3 terrain = mix(s.colourB.rgb * s.colourB.a, s.colourA.rgb * s.colourA.a, recovered(s.contourB.w, s.contourC.x, faced));
            float3 rgb = (cover * rampColour * s.contourC.z + terrain * s.contourC.w) * s.look.y;
            float2 e = clamp(abs(in.position.xy / u.viewport.xy * 2 - 1) * s.contourD.x, 0.0, 1.0);
            float num = max(1 - dot(e, e), 0.0), den = max((1 - s.contourD.y) * num + s.contourD.y, 0.001);
            float a = s.look.x * (s.contourD.z == 0 ? 1.0 : num / den);
            return float4(rgb * a, a);
        }

        fragment float4 oemOverviewBuilding(OverviewOut in [[stage_in]], constant OverviewUniforms& u [[buffer(0)]],
                                            constant OverviewStyle& s [[buffer(1)]]) {
            float facing = clamp(dot(normalize(u.toCamera.xyz), normalize(in.normal)), 0.0, 1.0);
            float sf = facing * facing * (3 - 2 * facing);
            float dw = max(abs(dfdx(sf)) + abs(dfdy(sf)), 1e-5);
            float rim = recovered(s.look.z - dw, s.look.w + dw, sf);
            float lines = s.texture.z * hatch(in.position.xy, u.viewport.xy, s.texture.xy);
            float3 rgb = mix(s.colourA.rgb, s.colourB.rgb, rim) * s.look.y + lines * rim;
            return float4(rgb * s.look.x, s.look.x);
        }

        fragment float4 oemOverviewPlate(OverviewOut in [[stage_in]], constant OverviewStyle& s [[buffer(1)]],
                                         texture2d<float> picture [[texture(0)]], sampler pictureSampler [[sampler(0)]]) {
            float2 uv = in.uv * s.texture.xy + s.texture.zw;
            float value = picture.sample(pictureSampler, float2(uv.x, 1 - uv.y)).r;
            return float4(s.colourA.rgb * (s.look.y * s.look.x * value), 0);
        }

        fragment float4 oemOverviewHull(OverviewOut in [[stage_in]], bool front [[front_facing]], constant OverviewUniforms& u [[buffer(0)]],
                                        constant OverviewStyle& s [[buffer(1)]]) {
            float3x3 turn = float3x3(s.colourA.xyz, s.colourB.xyz, s.axis.xyz);
            // The face's own normal from the screen's derivatives (y down: toward the camera on both sides).
            float3 raw = cross(dfdy(in.world), dfdx(in.world));
            float rawLength = length(raw);
            float3 smoothN = normalize(in.normal) * (front ? 1.0 : -1.0);
            float3 faceN = rawLength > 1e-8 ? raw / rawLength : smoothN;
            float crease = 1 - smoothstep(hullCrease.x, hullCrease.y, dot(smoothN, faceN));
            float3 n = normalize(mix(smoothN, faceN, hullFaceMix.x + hullFaceMix.y * crease));
            float3 local = transpose(turn) * n;
            float3 irradiance = mix(groundLight, skyLight, 0.5 + 0.5 * local.y) + keyLight * max(dot(local, keyDirection), 0.0)
                + fillLight * max(dot(local, fillDirection), 0.0);
            float3 shade = hullShade * sqrt(irradiance / M_PI_F);
            float facing = clamp(dot(n, normalize(u.toCamera.xyz)), 0.0, 1.0);
            shade += hullRim * pow(1 - facing, hullRimPower) + hullHatch * s.texture.z * hatch(in.position.xy, u.viewport.xy, s.texture.xy);
            shade = mix(shade, hullLit, s.axis.w);
            float a = front ? hullAlpha.x : hullAlpha.y;
            return float4(shade * a, a);
        }
        """
    }
}

// MARK: - Programs

/// The Overview's compiled programs, made once for the app's life after the
/// 3D Map's (whose device, queue, sample count, density and drawable count
/// they share), off any click; a failure is final for the run.
final class OEMOverviewPrograms {
    typealias Executor = HUDMetalFrames.Executor

    enum Look: CaseIterable { case contour, building, plate, hull }
    /// Depth use: tested (most), tested and written (OEM's walls and rivers), none.
    enum Depth: CaseIterable { case test, write, none }

    let scene: OEMScenePrograms
    /// Linear with mipmaps, repeating or clamped as a texture's table says.
    let repeating: MTLSamplerState
    let clamped: MTLSamplerState
    private let pipelines: [Look: [OEMOverviewFile.Material.Blend: MTLRenderPipelineState]]
    private let depths: [Depth: MTLDepthStencilState]

    func pipeline(_ look: Look, _ blend: OEMOverviewFile.Material.Blend) -> MTLRenderPipelineState { pipelines[look]![blend]! }
    func depth(_ depth: Depth) -> MTLDepthStencilState { depths[depth]! }

    private static let compile = HUDMetalCompile<OEMOverviewPrograms> {
        OEMScenePrograms.ready.flatMap { try? OEMOverviewPrograms(scene: $0) }
    }

    static var ready: OEMOverviewPrograms? { compile.ready }
    /// The 3D Map's programs first, then these.
    static func prepare(work: @escaping Executor = HUDMetalFrames.compileQueue) {
        OEMScenePrograms.prepare(work: work)
        OEMScenePrograms.whenSettled { _ in compile.prepare(work: work) }
    }
    static func whenSettled(_ work: @escaping (OEMOverviewPrograms?) -> Void) {
        OEMScenePrograms.whenSettled { scene in
            guard scene != nil else { work(nil); return }
            compile.whenSettled(work)
        }
    }

    private enum Failure: Error { case missing }

    private init(scene: OEMScenePrograms) throws {
        self.scene = scene
        let device = scene.device
        let options = MTLCompileOptions()
        options.languageVersion = .version2_0
        let library = try device.makeLibrary(source: OEMOverviewShaders.source, options: options)
        guard let vertex = library.makeFunction(name: "oemOverviewVertex") else { throw Failure.missing }
        var states: [Look: [OEMOverviewFile.Material.Blend: MTLRenderPipelineState]] = [:]
        for look in Look.allCases {
            let name: String
            switch look {
            case .contour: name = "oemOverviewContour"
            case .building: name = "oemOverviewBuilding"
            case .plate: name = "oemOverviewPlate"
            case .hull: name = "oemOverviewHull"
            }
            guard let fragment = library.makeFunction(name: name) else { throw Failure.missing }
            for blend in [OEMOverviewFile.Material.Blend.over, .add] {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = vertex
                descriptor.fragmentFunction = fragment
                descriptor.rasterSampleCount = scene.sampleCount
                descriptor.depthAttachmentPixelFormat = HUDMetalFrames.depthFormat
                let colour = descriptor.colorAttachments[0]!
                colour.pixelFormat = HUDMetalFrames.colourFormat
                HUDMetalFrames.blendPremultiplied(colour)
                if blend == .add {
                    // Light added to what is there; the coverage stays as it was.
                    colour.destinationRGBBlendFactor = .one
                    colour.sourceAlphaBlendFactor = .zero; colour.destinationAlphaBlendFactor = .one
                }
                states[look, default: [:]][blend] = try device.makeRenderPipelineState(descriptor: descriptor)
            }
        }
        pipelines = states
        var depthStates: [Depth: MTLDepthStencilState] = [:]
        for depth in Depth.allCases {
            let descriptor = MTLDepthStencilDescriptor()
            descriptor.depthCompareFunction = depth == .none ? .always : .lessEqual
            descriptor.isDepthWriteEnabled = depth == .write
            guard let state = device.makeDepthStencilState(descriptor: descriptor) else { throw Failure.missing }
            depthStates[depth] = state
        }
        depths = depthStates
        func sampler(_ mode: MTLSamplerAddressMode) throws -> MTLSamplerState {
            let descriptor = MTLSamplerDescriptor()
            descriptor.minFilter = .linear; descriptor.magFilter = .linear; descriptor.mipFilter = .linear
            descriptor.sAddressMode = mode; descriptor.tAddressMode = mode
            guard let state = device.makeSamplerState(descriptor: descriptor) else { throw Failure.missing }
            return state
        }
        repeating = try sampler(.repeat)
        clamped = try sampler(.clampToEdge)
    }
}

// MARK: - Scene

/// A region's Overview ready to draw: its laid-out model (kept for picking
/// and the names) with its vertices and indices in buffers, and its
/// textures, each plate's and glow's picture one channel at most
/// `textureSide` px with mipmaps, the contour ramp in colour, all within
/// `textureBudget` (sides halved until they fit).
final class OEMOverviewScene {
    let model: OEMOverviewModel
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let textures: [String: MTLTexture]
    let clamps: Set<String>

    var region: String { model.region }
    /// The textures' bytes, mipmaps included.
    let textureBytes: Int
    var allocatedBytes: Int { vertices.allocatedSize + indices.allocatedSize + textures.values.reduce(0) { $0 + $1.allocatedSize } }

    private init(model: OEMOverviewModel, vertices: MTLBuffer, indices: MTLBuffer, textures: [String: MTLTexture], clamps: Set<String>, textureBytes: Int) {
        self.model = model; self.vertices = vertices; self.indices = indices; self.textures = textures; self.clamps = clamps
        self.textureBytes = textureBytes
    }

    /// Builds the region's Overview (on `OEMScene3D.buildQueue`) from its
    /// checked file, its pack's bytes and its textures' bytes by name.
    static func build(file: OEMOverviewFile, pack: Data, textures: [String: Data], device: MTLDevice,
                      cancelled: () -> Bool) throws -> OEMOverviewScene {
        let meshes = try OEMOverviewPack.decode(pack, name: file.binary, file: file)
        if cancelled() { throw OEMSceneBuildError.cancelled }
        let model = try OEMOverviewModel.build(file, meshes: meshes, cancelled: cancelled)
        if cancelled() { throw OEMSceneBuildError.cancelled }
        let wanted = Set(model.draws.compactMap(\.texture))
        let colour = Set(model.draws.filter { $0.variant == .contour }.compactMap(\.texture))
        var side = OEMRules.Overview.textureSide
        var made: [String: MTLTexture] = [:], bytes = 0
        repeat {
            made = [:]; bytes = 0
            for name in wanted.sorted() {
                guard let entry = file.textures[name], let data = textures[name],
                      let texture = Self.texture(data, colour: colour.contains(name), srgb: entry.srgb, side: side, device: device) else {
                    throw OEMLoadError.invalidData
                }
                made[name] = texture.texture
                bytes += texture.bytes
            }
            side /= 2
        } while bytes > OEMRules.Overview.textureBudget && side > 0
        guard bytes <= OEMRules.Overview.textureBudget,
              let vertexBuffer = HUDMetalFrames.buffer(model.vertices, device: device),
              let indexBuffer = HUDMetalFrames.buffer(model.indices, device: device) else { throw OEMSceneBuildError.failed }
        return OEMOverviewScene(model: model, vertices: vertexBuffer, indices: indexBuffer, textures: made,
                                clamps: Set(wanted.filter { file.textures[$0]?.clamps == true }), textureBytes: bytes)
    }

    /// A texture as the Overview reads it: the ramp as colour, a plate's or
    /// glow's picture as the one value OEM's plate look uses (its alpha
    /// squared times its red, linear when its table says sRGB), with mipmaps.
    static func texture(_ data: Data, colour: Bool, srgb: Bool, side: Int, device: MTLDevice) -> (texture: MTLTexture, bytes: Int)? {
        guard data.count <= OEMRules.Overview.textureMaximumBytes,
              let image = HUDImageDecoder.decode(data, maximumPixelSize: max(1, side), maximumPixels: OEMRules.Overview.textureMaximumPixels) else { return nil }
        let width = image.width, height = image.height, row = width * 4
        var pixels = [UInt8](repeating: 0, count: row * height)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row,
                                      space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        func linear(_ value: Float) -> Float { srgb ? Float(OEMSceneColour.linear(channel: Double(value))) : value }
        let storage: MTLStorageMode = device.hasUnifiedMemory ? .shared : .managed
        if colour {
            var straight = pixels
            for k in stride(from: 0, to: pixels.count, by: 4) {
                let a = Float(pixels[k + 3]) / 255
                for c in 0..<3 {
                    let value = a > 0 ? min(1, Float(pixels[k + c]) / 255 / a) : 0
                    straight[k + c] = UInt8((linear(value) * 255).rounded())
                }
            }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .shaderRead; descriptor.storageMode = storage
            guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: straight, bytesPerRow: row)
            return (texture, straight.count)
        }
        var level = [UInt8](repeating: 0, count: width * height)
        for k in 0..<(width * height) {
            let a = Float(pixels[k * 4 + 3]) / 255, red = Float(pixels[k * 4]) / 255
            let value = a > 0 ? a * a * linear(min(1, red / a)) : 0
            level[k] = UInt8((min(1, value) * 255).rounded())
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: true)
        descriptor.usage = .shaderRead; descriptor.storageMode = storage
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        var w = width, h = height, bytes = 0
        for mip in 0..<texture.mipmapLevelCount {
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: mip, withBytes: level, bytesPerRow: w)
            bytes += w * h
            guard w > 1 || h > 1 else { break }
            // The next level: each texel the mean of the two by two under it.
            let nw = max(1, w / 2), nh = max(1, h / 2)
            var next = [UInt8](repeating: 0, count: nw * nh)
            for y in 0..<nh {
                for x in 0..<nw {
                    var sum = 0, count = 0
                    for dy in 0..<2 where y * 2 + dy < h {
                        for dx in 0..<2 where x * 2 + dx < w { sum += Int(level[(y * 2 + dy) * w + x * 2 + dx]); count += 1 }
                    }
                    next[y * nw + x] = UInt8((sum + count / 2) / max(1, count))
                }
            }
            level = next; w = nw; h = nh
        }
        return (texture, bytes)
    }
}

// MARK: - Frames

/// One Overview frame, made on the main thread: the camera, the draws in
/// OEM's order (by order, the farther first within one), and the lit levels.
struct OEMOverviewFrame {
    var uniforms: OEMOverviewShaders.Uniforms
    var order: [Int]
    var lit: Set<Int>

    init(scene: OEMOverviewScene, camera: OEMOrbitCamera, side: Int, lit: Set<Int>) {
        let model = scene.model
        uniforms = OEMOverviewShaders.Uniforms(viewProjection: camera.viewProjection(depth: camera.depthRange((model.minimum, model.maximum))),
                                               toCamera: SIMD4(camera.toCamera, 0), viewport: SIMD4(Float(side), Float(side), 0, 0))
        let forward = -camera.toCamera
        let depths = model.draws.map { simd_dot($0.origin, forward) }
        order = model.draws.indices.sorted { a, b in
            let x = model.draws[a], y = model.draws[b]
            if x.order != y.order { return x.order < y.order }
            if depths[a] != depths[b] { return depths[a] > depths[b] }
            return a < b
        }
        self.lit = lit
    }
}

/// Encodes Overview frames (the render queue only): one multisampled pass
/// resolved into the target, clear where nothing is drawn, the draws in the
/// frame's order with their materials' blending, depth and culling.
final class OEMOverviewRenderer: HUDMetalRenderer {
    typealias Frame = OEMOverviewFrame
    typealias Scene = OEMOverviewScene
    let programs: OEMOverviewPrograms
    var queue: MTLCommandQueue { programs.scene.queue }
    private var targets: HUDMetalTargets?

    init(programs: OEMOverviewPrograms) { self.programs = programs }

    var allocatedBytes: Int { targets?.allocatedBytes ?? 0 }

    func encode(_ frame: OEMOverviewFrame, scene: OEMOverviewScene, into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let side = target.width
        if targets?.side != side {
            targets = HUDMetalTargets(device: programs.scene.device, side: side, sampleCount: programs.scene.sampleCount, keepsDepth: false)
        }
        guard let targets else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targets.colour
        pass.colorAttachments[0].resolveTexture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .multisampleResolve
        pass.depthAttachment.texture = targets.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .dontCare
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniforms = frame.uniforms
        let size = MemoryLayout<OEMOverviewShaders.Uniforms>.stride
        encoder.setVertexBytes(&uniforms, length: size, index: OEMOverviewShaders.VertexBuffer.uniforms)
        encoder.setFragmentBytes(&uniforms, length: size, index: OEMOverviewShaders.FragmentBuffer.uniforms)
        encoder.setVertexBuffer(scene.vertices, offset: 0, index: OEMOverviewShaders.VertexBuffer.vertices)
        encoder.setDepthClipMode(.clamp)
        // Faces wound counter-clockwise on screen face the camera (three.js's front).
        encoder.setFrontFacing(.counterClockwise)
        let model = scene.model
        for index in frame.order {
            let draw = model.draws[index]
            let look: OEMOverviewPrograms.Look = draw.hull ? .hull : draw.variant == .contour ? .contour : draw.variant == .building ? .building : .plate
            if let name = draw.texture {
                guard let texture = scene.textures[name] else { continue }
                encoder.setFragmentTexture(texture, index: 0)
                encoder.setFragmentSamplerState(scene.clamps.contains(name) ? programs.clamped : programs.repeating, index: 0)
            }
            encoder.setRenderPipelineState(programs.pipeline(look, draw.blend))
            encoder.setDepthStencilState(programs.depth(draw.depthAlways ? .none : draw.writesDepth ? .write : .test))
            switch draw.cull {
            case .none: encoder.setCullMode(.none)
            case .back: encoder.setCullMode(.back)
            case .front: encoder.setCullMode(.front)
            }
            var style = draw.level.flatMap { frame.lit.contains($0) ? draw.lit : nil } ?? draw.style
            encoder.setFragmentBytes(&style, length: MemoryLayout<OEMOverviewShaders.Style>.stride, index: OEMOverviewShaders.FragmentBuffer.style)
            encoder.drawIndexedPrimitives(type: .triangle, indexCount: draw.count, indexType: .uint32, indexBuffer: scene.indices,
                                          indexBufferOffset: draw.start * MemoryLayout<UInt32>.stride)
        }
        encoder.endEncoding()
    }
}
