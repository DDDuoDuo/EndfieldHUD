import CoreGraphics
import Metal
import QuartzCore
import simd

// MARK: - Camera

/// The 3D Map's camera: OEM's orthographic orbit (`LS@744076`) around a
/// target in scene units, turned by `yaw` about the vertical (0 looks along
/// the scene's −z) and raised by `elevation` above the horizon; `scale` is
/// box px per scene unit. Its view puts x along `right` and y along `up` on
/// the disc, and its depth along the view, so an orthographic projection
/// only scales them.
struct OEMOrbitCamera: Equatable {
    var target: SIMD3<Float>
    var yaw: Float
    var elevation: Float
    var scale: Float

    init(target: SIMD3<Float>, yaw: Float, elevation: Float, scale: Float) {
        self.target = target; self.yaw = yaw; self.elevation = elevation; self.scale = scale
    }

    /// OEM's default view of `scene` (`Pw`, `Lw`): from its level's
    /// direction, the box of its fit hull on the disc filling `fitShare` of
    /// `window` (disc px, the map's clear window), centred on it.
    init(fitting scene: OEMScene3D, window: CGRect) {
        let rules = OEMRules.Scene.self
        let toward = simd_normalize(rules.directionOverrides[scene.level] ?? rules.defaultDirection)
        self.init(target: .zero, yaw: atan2(toward.x, toward.z), elevation: asin(toward.y), scale: 1)
        let view = self.view
        guard let box = scene.hull.bounds(right: view.right, up: view.up) else { return }
        self = fitted(low: box.low, high: box.high, depth: 0, into: window, share: rules.fitShare)
    }

    /// Turned and tilted as it is, its target and zoom putting a box on the
    /// screen plane (scene units along the view's right and up, `depth`
    /// along its forward) inside `share` of `window` (disc px), its middle
    /// at the window's centre.
    func fitted(low: SIMD2<Float>, high: SIMD2<Float>, depth: Float, into window: CGRect, share: Float) -> OEMOrbitCamera {
        let view = self.view, size = high - low, room = SIMD2(Float(window.width), Float(window.height)) * share
        var next = self
        let fits = SIMD2(size.x > 0 ? room.x / size.x : .infinity, size.y > 0 ? room.y / size.y : .infinity).min()
        if fits.isFinite, fits > 0 { next.scale = fits }
        // The target shows at the disc's centre: it sits that far from the box's middle.
        let middle = (low + high) / 2
        let shift = SIMD2(Float(window.midX - OEMProjection.centre.x), Float(window.midY - OEMProjection.centre.y)) / next.scale
        next.target = view.right * (middle.x - shift.x) + view.up * (middle.y + shift.y) + view.forward * depth
        return next
    }

    /// A unit step from the target toward the camera.
    var toCamera: SIMD3<Float> { SIMD3(cos(elevation) * sin(yaw), sin(elevation), cos(elevation) * cos(yaw)) }

    var view: HUDMetalView {
        let forward = -toCamera, right = SIMD3<Float>(cos(yaw), 0, -sin(yaw))
        return HUDMetalView(eye: target, forward: forward, right: right, up: simd_cross(right, forward))
    }

    /// The depths (along the view, from the target) of a box's corners,
    /// `depthMargin` wider either way.
    func depthRange(_ box: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)) -> ClosedRange<Float> {
        let forward = -toCamera
        var near = Float.infinity, far = -Float.infinity
        for index in 0..<8 {
            let depth = simd_dot(Self.corner(index, of: box) - target, forward)
            near = min(near, depth); far = max(far, depth)
        }
        let margin = OEMRules.Scene.depthMargin
        return near.isFinite && far.isFinite ? (near - margin)...(far + margin) : -margin...margin
    }

    /// A box's corner `index`: bits 1, 2 and 4 take the maximum's x, y and z
    static func corner(_ index: Int, of box: (minimum: SIMD3<Float>, maximum: SIMD3<Float>)) -> SIMD3<Float> {
        SIMD3(index & 1 == 0 ? box.minimum.x : box.maximum.x, index & 2 == 0 ? box.minimum.y : box.maximum.y,
              index & 4 == 0 ? box.minimum.z : box.maximum.z)
    }

    /// Scene to clip space, the depth range mapped onto 0 to 1.
    func viewProjection(depth: ClosedRange<Float>) -> simd_float4x4 {
        let side = scale / Float(OEMProjection.side / 2), span = max(depth.upperBound - depth.lowerBound, .ulpOfOne)
        let projection = simd_float4x4(columns: (SIMD4(side, 0, 0, 0), SIMD4(0, side, 0, 0), SIMD4(0, 0, 1 / span, 0),
                                                 SIMD4(0, 0, -depth.lowerBound / span, 1)))
        return projection * view.matrix
    }

    // MARK: Screen

    /// Where a scene point shows on the disc (box px from its corner, y down).
    func project(_ point: SIMD3<Float>) -> CGPoint {
        let view = self.view, offset = point - target, centre = OEMProjection.centre
        return CGPoint(x: centre.x + CGFloat(simd_dot(offset, view.right) * scale), y: centre.y - CGFloat(simd_dot(offset, view.up) * scale))
    }

    /// The scene point on the disc point `point` in the plane through the
    /// target across the view: every point along `-toCamera` from it shows there.
    func unproject(_ point: CGPoint) -> SIMD3<Float> {
        let view = self.view, centre = OEMProjection.centre
        let across: SIMD3<Float> = view.right * (Float(point.x - centre.x) / scale), down: SIMD3<Float> = view.up * (Float(point.y - centre.y) / scale)
        return target + across - down
    }

    // MARK: Moves

    /// What a camera may do in a level: its tilt, its zoom (box px per
    /// scene unit) and where its target may go (the level's box).
    struct Limits: Equatable {
        var elevation: ClosedRange<Float>
        var scale: ClosedRange<Float>
        var minimum: SIMD3<Float>
        var maximum: SIMD3<Float>
        /// The target is kept in the box by sliding it along the view (the
        /// 3D Map's, `kept(_:in:)`); false clamps it on each axis (the
        /// Overview's, which turns about its target)
        var slides: Bool
        /// The turn allowed (nil: free, the 3D Map's; the Overview's is OEM's).
        var yaw: ClosedRange<Float>?

        /// `scene`'s: out to `zoomOutShare` of its default fit into `window`;
        /// in to `closest` box px per scene unit (the region's top 2D zoom), none when nil.
        init(scene: OEMScene3D, closest: Float?, window: CGRect) {
            let rules = OEMRules.Scene.self, fit = OEMOrbitCamera(fitting: scene, window: window).scale * rules.zoomOutShare
            elevation = rules.minimumElevation...rules.maximumElevation
            scale = fit...max(fit, closest ?? .greatestFiniteMagnitude)
            minimum = scene.reach.minimum
            maximum = scene.reach.maximum
            slides = true
        }

        init(elevation: ClosedRange<Float>, scale: ClosedRange<Float>, minimum: SIMD3<Float>, maximum: SIMD3<Float>, slides: Bool,
             yaw: ClosedRange<Float>? = nil) {
            self.elevation = elevation; self.scale = scale; self.minimum = minimum; self.maximum = maximum; self.slides = slides; self.yaw = yaw
        }
    }

    /// Inside `limits`: the turn, the tilt and the zoom clamped, the target
    /// kept in the level's box for the view they leave (`kept(_:in:)`)
    func clamped(_ limits: Limits) -> OEMOrbitCamera {
        var next = self
        if let turn = limits.yaw { next.yaw = min(turn.upperBound, max(turn.lowerBound, yaw)) }
        next.elevation = min(limits.elevation.upperBound, max(limits.elevation.lowerBound, elevation))
        next.scale = min(limits.scale.upperBound, max(limits.scale.lowerBound, scale))
        next.target = next.kept(target, in: limits)
        return next
    }

    /// `wanted` as this view's target, kept in the level's box. With
    /// `limits.slides` it moves along the view, which changes nothing on
    /// the disc, to the nearest point of its line inside the box (a target
    /// inside stays as it is); where that line misses the box it becomes
    /// the box's point drawn nearest the disc's centre, so the view stops at
    /// the level's edge as drawn. Else it is clamped on each axis
    private func kept(_ wanted: SIMD3<Float>, in limits: Limits) -> SIMD3<Float> {
        guard limits.slides else { return simd_clamp(wanted, limits.minimum, limits.maximum) }
        let view = self.view
        guard let along = Self.slide(wanted, along: view.forward, into: limits) else {
            return simd_clamp(Self.outlinePoint(nearest: wanted, view, limits), limits.minimum, limits.maximum)
        }
        return simd_clamp(wanted + view.forward * along, limits.minimum, limits.maximum)
    }

    /// How far along `forward` from `point` the nearest point of its line
    /// inside the box lies (0 for a point inside), or nil where the line
    /// misses the box: the stretch inside each pair of faces, overlapped
    private static func slide(_ point: SIMD3<Float>, along forward: SIMD3<Float>, into limits: Limits) -> Float? {
        var low = -Float.infinity, high = Float.infinity
        for axis in 0..<3 {
            let toMinimum = limits.minimum[axis] - point[axis], toMaximum = limits.maximum[axis] - point[axis]
            guard forward[axis] != 0 else {
                // The line runs square to this axis, so the point must already lie between these two faces
                guard toMinimum <= 0, toMaximum >= 0 else { return nil }
                continue
            }
            let a = toMinimum / forward[axis], b = toMaximum / forward[axis]
            low = max(low, min(a, b)); high = min(high, max(a, b))
        }
        return low <= high ? min(high, max(low, 0)) : nil
    }

    /// The box's point drawn nearest the disc's centre for `view` with its
    /// target at `target`: the nearest of its 12 edges as drawn holds it
    /// (the box's outline on the disc runs along them)
    private static func outlinePoint(nearest target: SIMD3<Float>, _ view: HUDMetalView, _ limits: Limits) -> SIMD3<Float> {
        let box = (minimum: limits.minimum, maximum: limits.maximum)
        func drawn(_ point: SIMD3<Float>) -> SIMD2<Float> { SIMD2(simd_dot(point - target, view.right), simd_dot(point - target, view.up)) }
        var nearest = box.minimum, gap = Float.infinity
        for index in 0..<8 {
            for axis in [1, 2, 4] where index & axis == 0 {
                let from = corner(index, of: box), to = corner(index | axis, of: box)
                let start = drawn(from), run = drawn(to) - start, length = simd_length_squared(run)
                let share = length > 0 ? min(1, max(0, -simd_dot(start, run) / length)) : 0
                let distance = simd_length_squared(start + run * share)
                if distance < gap { gap = distance; nearest = from + (to - from) * share }
            }
        }
        return nearest
    }

    /// Turned by `yaw` and tilted by `elevation` (radians, the tilt clamped)
    /// about `pivot`, which stays where it shows on the disc.
    func turned(yaw: Float, elevation: Float, around pivot: SIMD3<Float>, limits: Limits) -> OEMOrbitCamera {
        let before = view
        var next = self
        next.yaw = limits.yaw.map { min($0.upperBound, max($0.lowerBound, yaw + self.yaw)) } ?? yaw + self.yaw
        next.elevation = min(limits.elevation.upperBound, max(limits.elevation.lowerBound, self.elevation + elevation))
        let after = next.view, offset = target - pivot
        // The turn takes the old view's axes onto the new one's: the target turns with it about the pivot.
        next.target = pivot + after.right * simd_dot(offset, before.right) + after.up * simd_dot(offset, before.up)
            + after.forward * simd_dot(offset, before.forward)
        return next
    }

    /// Moved across the view so the scene moves `delta` box px on the disc
    /// (every point under the pointer stays under it) as far as the target
    /// can be kept in the level's box (`kept(_:in:)`)
    func panned(by delta: CGPoint, limits: Limits) -> OEMOrbitCamera {
        let view = self.view, across: SIMD3<Float> = view.right * (Float(delta.x) / scale), down: SIMD3<Float> = view.up * (Float(delta.y) / scale)
        var next = self
        next.target = kept(target - across + down, in: limits)
        return next
    }

    /// Zoomed by `factor` (within the limits) keeping the scene point under
    /// `point` (disc box px) where it is, as far as the target can be kept
    /// in the level's box (`kept(_:in:)`)
    func zoomed(at point: CGPoint, factor: Double, limits: Limits) -> OEMOrbitCamera {
        guard factor.isFinite, factor > 0 else { return self }
        let view = self.view, centre = OEMProjection.centre
        var next = self
        next.scale = min(limits.scale.upperBound, max(limits.scale.lowerBound, scale * Float(factor)))
        let shift: Float = 1 / scale - 1 / next.scale
        let across: SIMD3<Float> = view.right * (Float(point.x - centre.x) * shift), down: SIMD3<Float> = view.up * (Float(point.y - centre.y) * shift)
        next.target = next.kept(target + across - down, in: limits)
        return next
    }

    /// The camera `progress` (0 to 1) of the way from `from` to `to`: the
    /// target and the tilt in a straight line, the yaw the short way round,
    /// the zoom linearly (OEM's `Se`).
    static func between(_ from: OEMOrbitCamera, _ to: OEMOrbitCamera, progress: Float) -> OEMOrbitCamera {
        let t = min(1, max(0, progress)), turn = remainder(to.yaw - from.yaw, 2 * .pi)
        return OEMOrbitCamera(target: from.target + (to.target - from.target) * t, yaw: from.yaw + turn * t,
                              elevation: from.elevation + (to.elevation - from.elevation) * t, scale: from.scale + (to.scale - from.scale) * t)
    }
}

// MARK: - Shaders

/// The 3D Map's Metal programs' source and the layouts they read (fixed
/// buffer slots, so no pipeline needs reflection): after the shared pieces
/// (`HUDMetalShaders.common`), OEM's floors (its lights, height lines and
/// the key light's shadow, three.js's standard material, no tone mapping,
/// sRGB out), the landmarks' see-through white, OEM's bridge decks, links
/// through the shared screen-width lines and their end marks, and the flat
/// pictures over them (markers, badges, names, the veil) from the atlas, and
/// the player's halo, beam and arrow as quads in the scene. Colours are
/// written premultiplied.
enum OEMSceneShaders {
    enum VertexBuffer { static let uniforms = 0, vertices = 1, style = 2, scale = 3 }
    enum FragmentBuffer { static let uniforms = 0, style = 1 }

    /// One frame's camera and scene values: the view and the key light's
    /// projections, a unit step toward the camera, the target's side
    /// (device px) twice with device px per box px and per scene unit, and
    /// the scene's landmark clip height and its centre's game height.
    struct Uniforms {
        var viewProjection: simd_float4x4
        var light: simd_float4x4
        var toCamera: SIMD4<Float>
        var viewport: SIMD4<Float>
        var scene: SIMD4<Float>
    }
    /// A floor or body draw: height lines (1 or 0), roughness, whether the
    /// shadow falls on it (1 or 0), and its opacity.
    struct SlabStyle { var contour, roughness, shadowed, alpha: Float }
    /// A landmark draw: its sRGB colour and opacity.
    struct ModelStyle { var colour: UInt32; var opacity: Float }

    static var source: String {
        let rules = OEMRules.Scene.self, deck = rules.Deck.self, mark = rules.EndMark.self
        func light(_ hex: UInt32, _ strength: Double) -> String {
            let c = OEMSceneColour.linear(hex) * strength
            return "float3(\(Float(c.x)), \(Float(c.y)), \(Float(c.z)))"
        }
        func vector(_ v: SIMD3<Float>) -> String { "float3(\(v.x), \(v.y), \(v.z))" }
        func pair(_ v: SIMD2<Float>) -> String { "float2(\(v.x), \(v.y))" }
        let ink = OEMSceneColour.linear(rules.bridgeInk), corners = mark.triangleCorners
        return HUDMetalShaders.common + """

        constant float3 skyLight = \(light(rules.skyLight, rules.hemisphereStrength));
        constant float3 groundLight = \(light(rules.groundLight, rules.hemisphereStrength));
        constant float3 keyLight = \(light(rules.keyLight, rules.keyStrength));
        constant float3 keyDirection = \(vector(simd_normalize(rules.keyFrom)));
        constant float3 fillLight = \(light(rules.fillLight, rules.fillStrength));
        constant float3 fillDirection = \(vector(simd_normalize(rules.fillFrom)));
        constant float reflectance = \(rules.reflectance);
        constant float landmarkRoughness = \(rules.landmarkRoughness);
        constant float heightStretch = \(Float(rules.heightStretch));
        constant float contourStep = \(rules.contourStep);
        constant float contourStrength = \(rules.contourStrength);
        constant float2 contourWidth = float2(\(rules.contourWidth.lowerBound), \(rules.contourWidth.upperBound));
        constant float2 contourSlope = float2(\(rules.contourSlope.lowerBound), \(rules.contourSlope.upperBound));
        constant float2 contourFade = float2(\(rules.contourFade.lowerBound), \(rules.contourFade.upperBound));
        constant float shadowNormalBias = \(rules.shadowNormalBias);
        constant float shadowBias = \(rules.shadowBias);
        constant int shadowTaps = \(rules.shadowTaps);
        constant float shadowReach = \(rules.shadowRadius / Float(rules.shadowMapSide));
        constant float shadowStrength = \(rules.shadowStrength);
        constant float3 deckInk = \(vector(SIMD3<Float>(ink)));
        constant float deckWidth = \(rules.bridgeWidth);
        constant float stripePeriod = \(deck.stripePeriod);
        constant float stripeShare = \(deck.stripeShare);
        constant float2 stripeOpacity = float2(\(deck.stripeOpacity.lowerBound), \(deck.stripeOpacity.upperBound));
        constant float blurredOpacity = \(deck.blurredOpacity);
        constant float2 blurPixels = float2(\(deck.blurPixels.lowerBound), \(deck.blurPixels.upperBound));
        constant float deckBorder = \(deck.border);
        constant float featherLimit = \(deck.featherLimit);
        constant float sideShade = \(deck.sideShade);
        constant float sideAlpha = \(deck.sideAlpha);
        constant float4 rainbowWave = float4(\(deck.rainbowWave.x), \(deck.rainbowWave.y), \(deck.rainbowWave.z), \(deck.rainbowWave.w));
        constant float rainbowStripe = \(deck.rainbowStripe);
        constant float rainbowBorder = \(deck.rainbowBorder);
        constant float2 rainbowSide = float2(\(deck.rainbowSide.lowerBound), \(deck.rainbowSide.upperBound));
        constant float2 nightLuma = float2(\(deck.nightLuma.lowerBound), \(deck.nightLuma.upperBound));
        constant float2 stripeNight = \(pair(deck.stripeTint.night));
        constant float2 stripeDay = \(pair(deck.stripeTint.day));
        constant float2 borderNight = \(pair(deck.borderTint.night));
        constant float2 borderDay = \(pair(deck.borderTint.day));
        constant float markCanvas = \(mark.canvas);
        constant float2 markTip = \(pair(corners[0]));
        constant float2 markRight = \(pair(corners[1]));
        constant float2 markLeft = \(pair(corners[2]));
        constant float markRadius = \(mark.circleRadius);
        constant float markCut = \(mark.coverageCut);

        struct Uniforms { float4x4 viewProjection; float4x4 light; float4 toCamera; float4 viewport; float4 scene; };
        struct SlabStyle { float contour; float roughness; float shadowed; float alpha; };
        struct ModelStyle { uint colour; float opacity; };
        struct SlabVertex { packed_float3 position; uint normal; uint colour; };
        struct ModelVertex { packed_float3 position; uint normal; };
        struct BridgeVertex { packed_float3 position; float u; float v; float length; float face; };
        struct Mark { packed_float3 position; uint colour; float size; uint shape; };

        static float3 encodeSRGB(float3 c) { c = saturate(c); return select(1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c * 12.92, c <= 0.0031308); }
        static float3 decodeSRGB(float3 c) { return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= 0.04045); }

        // three.js's direct specular (GGX, Smith height-correlated, Schlick's Fresnel).
        static float3 specular(float3 L, float3 V, float3 N, float roughness) {
            float a = roughness * roughness, a2 = a * a;
            float3 H = normalize(L + V);
            float NL = saturate(dot(N, L)), NV = saturate(dot(N, V)), NH = saturate(dot(N, H)), VH = saturate(dot(V, H));
            float fresnel = exp2((-5.55473 * VH - 6.98316) * VH);
            float3 F = float3(reflectance) * (1.0 - fresnel) + fresnel;
            float gv = NL * sqrt(a2 + (1.0 - a2) * NV * NV), gl = NV * sqrt(a2 + (1.0 - a2) * NL * NL);
            float d = NH * NH * (a2 - 1.0) + 1.0;
            return F * (0.5 / max(gv + gl, 1e-6)) * M_1_PI_F * a2 / (d * d);
        }
        // The hemisphere, the key light (`lit` of it reaches the surface) and the fill light, as three.js adds them.
        static float3 shade(float3 N, float3 V, float3 albedo, float roughness, float lit) {
            float3 diffuse = albedo * M_1_PI_F;
            float3 c = saturate(dot(N, keyDirection)) * keyLight * lit * (diffuse + specular(keyDirection, V, N, roughness));
            c += saturate(dot(N, fillDirection)) * fillLight * (diffuse + specular(fillDirection, V, N, roughness));
            return c + mix(groundLight, skyLight, 0.5 * N.y + 0.5) * diffuse;
        }
        // OEM's height lines (`gd`): shown on slopes only, where a pixel spans enough height.
        static float contour(float h) {
            float fw = fwidth(h), d = abs(fract(h / contourStep + 0.5) - 0.5) * contourStep;
            return (1.0 - smoothstep(0.0, clamp(fw, contourWidth.x, contourWidth.y), d)) * smoothstep(contourSlope.x, contourSlope.y, fw)
                * (1.0 - smoothstep(contourFade.x, contourFade.y, fw));
        }
        // The share of the key light that reaches a point: the shadow map
        // tested at points of a Vogel disc around it, turned by interleaved
        // gradient noise on the pixel (three.js's soft shadows). Each point
        // compares the surface's own depth there (its plane's slope across
        // the map), so the disc's spread never shadows the surface itself.
        static float keyLit(float4 at, float2 pixel, depth2d<float> shadow, sampler compare) {
            float3 p = at.xyz / at.w;
            p = float3(p.x * 0.5 + 0.5, 0.5 - p.y * 0.5, p.z);
            float3 dx = dfdx(p), dy = dfdy(p);
            float det = dx.x * dy.y - dx.y * dy.x;
            float2 slope = abs(det) > 0.0 ? float2(dy.y * dx.z - dx.y * dy.z, dx.x * dy.z - dy.x * dx.z) / det : float2(0.0);
            if (any(p.xy < 0.0) || any(p.xy > 1.0) || p.z > 1.0) return 1.0;
            float turn = fract(52.9829189 * fract(dot(pixel, float2(0.06711056, 0.00583715)))) * 2.0 * M_PI_F;
            float sum = 0.0;
            for (int i = 0; i < shadowTaps; i++) {
                float r = sqrt((float(i) + 0.5) / float(shadowTaps)), angle = float(i) * 2.399963229728653 + turn;
                float2 offset = float2(cos(angle), sin(angle)) * r * shadowReach;
                sum += shadow.sample_compare(compare, p.xy + offset, p.z + shadowBias + dot(slope, offset));
            }
            return mix(1.0, sum / float(shadowTaps), shadowStrength);
        }

        struct SlabOut { float4 position [[position]]; float3 normal; float3 albedo; float height; float4 shadowAt; };
        vertex SlabOut oemSlabVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]], const device SlabVertex* vertices [[buffer(1)]]) {
            SlabVertex v = vertices[vid];
            float3 p = float3(v.position), n = unpack_snorm4x8_to_float(v.normal).xyz;
            SlabOut out;
            out.position = u.viewProjection * float4(p, 1);
            out.normal = n;
            out.albedo = decodeSRGB(unpack_unorm4x8_to_float(v.colour).rgb);
            out.height = p.y / heightStretch + u.scene.y;
            out.shadowAt = u.light * float4(p + n * shadowNormalBias, 1);
            return out;
        }
        fragment float4 oemSlabFragment(SlabOut in [[stage_in]], bool front [[front_facing]], constant Uniforms& u [[buffer(0)]],
                                        constant SlabStyle& style [[buffer(1)]], depth2d<float> shadow [[texture(0)]],
                                        sampler compare [[sampler(0)]]) {
            float3 N = normalize(in.normal);
            // Both faces show, as OEM's double-sided floors: a back face turns its normal round.
            if (!front) N = -N;
            float3 albedo = in.albedo * (1.0 - contourStrength * style.contour * contour(in.height));
            float lit = style.shadowed > 0.5 ? keyLit(in.shadowAt, in.position.xy, shadow, compare) : 1.0;
            float3 c = encodeSRGB(shade(N, u.toCamera.xyz, albedo, style.roughness, lit));
            return float4(c * style.alpha, style.alpha);
        }
        vertex float4 oemShadowVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]], const device SlabVertex* vertices [[buffer(1)]]) {
            return u.light * float4(float3(vertices[vid].position), 1);
        }

        struct ModelOut { float4 position [[position]]; float3 normal; float height; };
        vertex ModelOut oemModelVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]], const device ModelVertex* vertices [[buffer(1)]]) {
            ModelVertex v = vertices[vid];
            ModelOut out;
            out.position = u.viewProjection * float4(float3(v.position), 1);
            out.normal = unpack_snorm4x8_to_float(v.normal).xyz;
            out.height = v.position[1];
            return out;
        }
        // Landmarks: front faces, clipped under the lowest floor, see-through.
        fragment float4 oemModelFragment(ModelOut in [[stage_in]], constant Uniforms& u [[buffer(0)]], constant ModelStyle& style [[buffer(1)]]) {
            if (in.height < u.scene.x) discard_fragment();
            float3 tint = decodeSRGB(unpack_unorm4x8_to_float(style.colour).rgb);
            float3 c = encodeSRGB(shade(normalize(in.normal), u.toCamera.xyz, tint, landmarkRoughness, 1.0));
            return float4(c * style.opacity, style.opacity);
        }

        struct BridgeOut { float4 position [[position]]; float2 deck; float length; float face; float2 ground; };
        vertex BridgeOut oemBridgeVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]], const device BridgeVertex* vertices [[buffer(1)]]) {
            BridgeVertex v = vertices[vid];
            float3 p = float3(v.position);
            BridgeOut out;
            out.position = u.viewProjection * float4(p, 1);
            out.deck = float2(v.u, v.v); out.length = v.length; out.face = v.face; out.ground = p.xz;
            return out;
        }
        // OEM's deck: faces 0 a centre-line deck's top, 1 a solid side, 2 an open surface, 3 a closed deck's top.
        fragment float4 oemBridgeFragment(BridgeOut in [[stage_in]], bool front [[front_facing]], constant float& rainbow [[buffer(1)]]) {
            bool solid = in.face > 0.5 && in.face < 1.5;
            if (!front && (solid || in.face > 2.5)) discard_fragment();
            float wave = rainbowWave.x * in.ground.x + rainbowWave.y * in.ground.y + rainbowWave.z * sin(rainbowWave.w * in.ground.y);
            float3 hue = 0.5 + 0.5 * cos(2.0 * M_PI_F * (wave + float3(0.0, 2.0 / 3.0, 1.0 / 3.0)));
            float night = smoothstep(nightLuma.x, nightLuma.y, dot(deckInk, float3(0.2126, 0.7152, 0.0722)));
            float3 stripeTint = mix(stripeNight.x + stripeNight.y * hue, stripeDay.x + stripeDay.y * hue, night);
            float3 borderTint = mix(borderNight.x + borderNight.y * hue, borderDay.x + borderDay.y * hue, night);
            float3 stripeInk = mix(deckInk, stripeTint, rainbowStripe * rainbow), borderInk = mix(deckInk, borderTint, rainbowBorder * rainbow);
            float4 c;
            if (solid) {
                c = float4(mix(deckInk * sideShade, borderInk * mix(rainbowSide.x, rainbowSide.y, night), rainbow), sideAlpha);
            } else {
                float phase = (in.deck.x - in.deck.y) / stripePeriod, pixel = max(fwidth(phase), 0.001);
                float stripe = 1.0 - smoothstep(stripeShare - pixel * 0.5, stripeShare + pixel * 0.5, abs(fract(phase) - 0.5));
                stripe = mix(stripe, blurredOpacity, smoothstep(blurPixels.x, blurPixels.y, pixel));
                float opacity = mix(stripeOpacity.x, stripeOpacity.y, stripe);
                if (in.face > 1.5) {
                    c = float4(deckInk, opacity);
                } else {
                    float edge = min(min(in.deck.y, deckWidth - in.deck.y), min(in.deck.x, in.length - in.deck.x));
                    float feather = min(fwidth(edge) * 0.5, featherLimit);
                    float border = 1.0 - smoothstep(deckBorder - feather, deckBorder + 0.001 + feather, edge);
                    c = float4(mix(stripeInk, borderInk, border * rainbow), max(border, opacity));
                }
            }
            return float4(encodeSRGB(c.rgb) * c.a, c.a);
        }

        vertex Stroke oemLineVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms& u [[buffer(0)]],
                                    const device LinePoint* points [[buffer(1)]], constant LineRun& run [[buffer(2)]],
                                    constant StrokeScale& scale [[buffer(3)]]) {
            return strokeCorner(vid, iid, u.viewProjection, u.viewport.xy, scale, points, run);
        }

        // End marks: a triangle, circle or square of a fixed size on screen.
        struct MarkOut { float4 position [[position]]; float4 colour; float2 at; float shape [[flat]]; float side [[flat]]; };
        vertex MarkOut oemMarkVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms& u [[buffer(0)]],
                                     const device Mark* marks [[buffer(1)]]) {
            Mark m = marks[iid];
            MarkOut out;
            out.side = m.size * u.viewport.z;
            out.position = screenSquare(u.viewProjection * float4(float3(m.position), 1), out.side, u.viewport.xy, vid);
            out.colour = premultiplied(m.colour);
            out.at = float2(unitQuad[vid].x, 1.0 - unitQuad[vid].y) * markCanvas;
            out.shape = float(m.shape);
            return out;
        }
        // Flat pictures on the disc (markers, badges, names, the veil): at
        // their anchor's whole device px, one depth pulled toward the camera
        // and tested against the solid floors, unless drawn over everything.
        constant uint spriteOver = 1, spriteTurned = 2, spriteScreen = 4;
        struct Sprite { packed_float3 anchor; float pull; float4 rect; float4 uv; float alpha; uint flags; float2 turn; };
        struct SpriteOut { float4 position [[position]]; float2 uv; float alpha [[flat]]; };
        vertex SpriteOut oemSpriteVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant Uniforms& u [[buffer(0)]],
                                         const device Sprite* sprites [[buffer(1)]]) {
            Sprite s = sprites[iid];
            float2 corner = unitQuad[vid], size = u.viewport.xy, at = float2(0), offset;
            float3 anchor = float3(s.anchor);
            float4 clip = u.viewProjection * float4(anchor, 1);
            float depth = 0;
            if ((s.flags & spriteScreen) == 0) {
                at = floor(float2(clip.x * 0.5 + 0.5, 0.5 - clip.y * 0.5) * size + 0.5);
                depth = (u.viewProjection * float4(anchor + u.toCamera.xyz * s.pull, 1)).z;
            }
            if ((s.flags & spriteTurned) != 0) {
                // Turned about its centre to the scene direction `turn` as the disc shows it (y down).
                float4 tip = u.viewProjection * float4(anchor + float3(s.turn.x, 0, s.turn.y), 1);
                float2 d = direction(float2(tip.x - clip.x, clip.y - tip.y), float2(1, 0)), local = (corner - 0.5) * s.rect.zw;
                offset = s.rect.xy + float2(local.x * d.x - local.y * d.y, local.x * d.y + local.y * d.x);
            } else {
                offset = s.rect.xy + s.rect.zw * corner;
            }
            SpriteOut out;
            out.position = float4(pixelClip(at + offset, size), (s.flags & spriteOver) != 0 ? 0.0 : depth, 1);
            out.uv = mix(s.uv.xy, s.uv.zw, corner);
            out.alpha = s.alpha;
            return out;
        }
        fragment float4 oemSpriteFragment(SpriteOut in [[stage_in]], texture2d<float> atlas [[texture(0)]], sampler linear [[sampler(0)]]) {
            return atlas.sample(linear, in.uv) * in.alpha;
        }

        // The player's pictures: a quad in the scene from its top-left corner
        // (w: its opacity) along its right and bottom edges, its picture whole.
        struct PlayerQuad { float4 corner; float4 across; float4 along; };
        struct PlayerOut { float4 position [[position]]; float2 uv; float alpha [[flat]]; };
        vertex PlayerOut oemPlayerVertex(uint vid [[vertex_id]], constant Uniforms& u [[buffer(0)]], constant PlayerQuad& q [[buffer(1)]]) {
            float2 corner = unitQuad[vid];
            PlayerOut out;
            out.position = u.viewProjection * float4(q.corner.xyz + q.across.xyz * corner.x + q.along.xyz * corner.y, 1);
            out.uv = corner;
            out.alpha = q.corner.w;
            return out;
        }
        fragment float4 oemPlayerFragment(PlayerOut in [[stage_in]], texture2d<float> picture [[texture(0)]], sampler linear [[sampler(0)]]) {
            return picture.sample(linear, in.uv) * in.alpha;
        }

        fragment float4 oemMarkFragment(MarkOut in [[stage_in]]) {
            float cover = 1.0, unit = markCanvas / in.side;
            if (in.shape < 0.5) {
                // Each side's outward normal: a point is inside when it lies behind all three edges.
                float2 left = normalize(float2(markTip.y - markLeft.y, markLeft.x - markTip.x));
                float2 right = normalize(float2(markRight.y - markTip.y, markTip.x - markRight.x));
                float d = max(in.at.y - markLeft.y, max(dot(in.at - markTip, left), dot(in.at - markTip, right)));
                cover = saturate(0.5 - d / unit);
            } else if (in.shape < 1.5) {
                cover = saturate(0.5 - (length(in.at - markCanvas * 0.5) - markRadius) / unit);
            }
            if (cover < markCut) discard_fragment();
            return in.colour * cover;
        }
        """
    }
}

// MARK: - Programs

/// The 3D Map's compiled programs, made once for the app's life (as the
/// briefing's): `prepare` compiles them on a utility queue when OEM first
/// shows, off any click; a failure (no device, no multisampling, a compile
/// error) is final for the run, and the 3D Map then says it is not
/// available on this Mac. The sample count suits the GPU: tile-memory GPUs
/// draw 4 samples for free; others 2 where they have it.
final class OEMScenePrograms {
    typealias Executor = HUDMetalFrames.Executor

    /// The frame pass's pipelines (multisampled, with depth): the player's
    /// beam is screen-blended, as 2D's (`WorldMapPinMarker.Player.beamCompositing`).
    enum Pipeline: CaseIterable {
        case slab, fadedSlab, model, bridge, line, mark, sprite, player, playerBeam

        fileprivate var functions: (vertex: String, fragment: String) {
            switch self {
            case .slab, .fadedSlab: return ("oemSlabVertex", "oemSlabFragment")
            case .model: return ("oemModelVertex", "oemModelFragment")
            case .bridge: return ("oemBridgeVertex", "oemBridgeFragment")
            case .line: return ("oemLineVertex", "hudLineFragment")
            case .mark: return ("oemMarkVertex", "oemMarkFragment")
            case .sprite: return ("oemSpriteVertex", "oemSpriteFragment")
            case .player, .playerBeam: return ("oemPlayerVertex", "oemPlayerFragment")
            }
        }
    }
    /// Depth use: written (solid floors and bodies), tested only, none (the
    /// ring's lines over everything), behind (only where something stands in
    /// front: the player seen through floors).
    enum Depth: CaseIterable { case write, test, none, behind }
    /// The player's pictures (`WorldMapPinArtwork`'s), made once.
    struct PlayerPictures {
        let halo: MTLTexture
        let beam: MTLTexture
        let arrow: MTLTexture
    }

    let device: MTLDevice
    let queue: MTLCommandQueue
    let sampleCount: Int
    /// The drawable's most px per box px on this GPU.
    let density: CGFloat
    let drawableCount: Int
    /// The key light's depth from the floors that cast (one sample, no colour, the frames' depth format).
    let shadow: MTLRenderPipelineState
    /// The shadow map's test: lit where the surface is no farther than the map's depth.
    let compare: MTLSamplerState
    /// The sprites' pictures, read between texels at the edges only.
    let linear: MTLSamplerState
    /// Nil when an image is missing: the 3D Map then draws no player.
    let player: PlayerPictures?
    private let pipelines: [Pipeline: MTLRenderPipelineState]
    private let depths: [Depth: MTLDepthStencilState]

    func pipeline(_ pipeline: Pipeline) -> MTLRenderPipelineState { pipelines[pipeline]! }
    func depth(_ depth: Depth) -> MTLDepthStencilState { depths[depth]! }

    private static let compile = HUDMetalCompile<OEMScenePrograms> {
        HUDMetalDevice.shared.flatMap { try? OEMScenePrograms(device: $0.device, queue: $0.queue) }
    }

    static var ready: OEMScenePrograms? { compile.ready }
    static var hasFailed: Bool { compile.hasFailed }
    static func prepare(work: Executor = HUDMetalFrames.compileQueue) { compile.prepare(work: work) }
    static func whenSettled(_ work: @escaping (OEMScenePrograms?) -> Void) { compile.whenSettled(work) }

    private enum Failure: Error { case unsupported, missing }

    private init(device: MTLDevice, queue: MTLCommandQueue) throws {
        let rules = OEMRules.Scene.self
        let tile = HUDMetalFrames.targetStorage(device) != .private
        let wanted = tile ? rules.sampleCount.tileMemory : rules.sampleCount.videoMemory
        sampleCount = device.supportsTextureSampleCount(wanted) ? wanted : rules.fallbackSampleCount
        guard device.supportsTextureSampleCount(sampleCount) else { throw Failure.unsupported }
        density = tile ? rules.density.tileMemory : rules.density.videoMemory
        drawableCount = HUDMetalFrames.drawableCount(device, counts: rules.drawableCounts)
        self.device = device
        self.queue = queue
        let options = MTLCompileOptions()
        options.languageVersion = .version2_0
        let library = try device.makeLibrary(source: OEMSceneShaders.source, options: options)
        var states: [Pipeline: MTLRenderPipelineState] = [:]
        for pipeline in Pipeline.allCases {
            let descriptor = MTLRenderPipelineDescriptor()
            guard let vertex = library.makeFunction(name: pipeline.functions.vertex),
                  let fragment = library.makeFunction(name: pipeline.functions.fragment) else { throw Failure.missing }
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.rasterSampleCount = sampleCount
            descriptor.depthAttachmentPixelFormat = HUDMetalFrames.depthFormat
            let colour = descriptor.colorAttachments[0]!
            colour.pixelFormat = HUDMetalFrames.colourFormat
            if pipeline != .slab { HUDMetalFrames.blendPremultiplied(colour) }
            // Screen: the beam lightens what is under it (its picture is premultiplied).
            if pipeline == .playerBeam { colour.destinationRGBBlendFactor = .oneMinusSourceColor }
            states[pipeline] = try device.makeRenderPipelineState(descriptor: descriptor)
        }
        pipelines = states
        let shadowDescriptor = MTLRenderPipelineDescriptor()
        guard let shadowVertex = library.makeFunction(name: "oemShadowVertex") else { throw Failure.missing }
        shadowDescriptor.vertexFunction = shadowVertex
        shadowDescriptor.depthAttachmentPixelFormat = HUDMetalFrames.depthFormat
        shadow = try device.makeRenderPipelineState(descriptor: shadowDescriptor)
        var depthStates: [Depth: MTLDepthStencilState] = [:]
        for depth in Depth.allCases {
            let descriptor = MTLDepthStencilDescriptor()
            switch depth {
            case .write: descriptor.depthCompareFunction = .less
            case .test: descriptor.depthCompareFunction = .lessEqual
            case .none: descriptor.depthCompareFunction = .always
            case .behind: descriptor.depthCompareFunction = .greater
            }
            descriptor.isDepthWriteEnabled = depth == .write
            guard let state = device.makeDepthStencilState(descriptor: descriptor) else { throw Failure.missing }
            depthStates[depth] = state
        }
        depths = depthStates
        let sampler = MTLSamplerDescriptor()
        sampler.minFilter = .linear; sampler.magFilter = .linear
        sampler.sAddressMode = .clampToEdge; sampler.tAddressMode = .clampToEdge
        sampler.compareFunction = .lessEqual
        guard let compare = device.makeSamplerState(descriptor: sampler) else { throw Failure.missing }
        self.compare = compare
        let pictures = MTLSamplerDescriptor()
        pictures.minFilter = .linear; pictures.magFilter = .linear
        pictures.sAddressMode = .clampToEdge; pictures.tAddressMode = .clampToEdge
        guard let linear = device.makeSamplerState(descriptor: pictures) else { throw Failure.missing }
        self.linear = linear
        let art = WorldMapPinArtwork.self
        if let halo = art.playerHalo.flatMap({ OEMSpriteAtlas.texture($0, device: device) }),
           let beam = art.playerBeam.flatMap({ OEMSpriteAtlas.texture($0, device: device) }),
           let arrow = art.playerGlyph.flatMap({ OEMSpriteAtlas.texture($0, device: device) }) {
            player = PlayerPictures(halo: halo, beam: beam, arrow: arrow)
        } else {
            player = nil
        }
    }

    /// The drawable's side for a HUD drawn at `renderScale`: the disc at the
    /// HUD's px, at most `density` px per box px.
    func side(renderScale: CGFloat) -> Int {
        max(1, Int((OEMProjection.side * min(renderScale, density)).rounded()))
    }

    /// The GPU memory a 3D Map's frames take beside its scenes at
    /// `renderScale`, as this device sizes them: the drawables, the
    /// multisampled targets where they take video memory (not tile memory),
    /// the shadow map and the marker atlas at its largest.
    func frameBytes(renderScale: CGFloat) -> Int {
        let side = self.side(renderScale: renderScale), rules = OEMRules.Scene.self
        func bytes(_ format: MTLPixelFormat, side: Int, samples: Int = 1) -> Int {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: false)
            if samples > 1 { descriptor.textureType = .type2DMultisample; descriptor.sampleCount = samples }
            descriptor.storageMode = .private
            return device.heapTextureSizeAndAlign(descriptor: descriptor).size
        }
        let targets = HUDMetalFrames.targetStorage(device) == .private
            ? bytes(HUDMetalFrames.colourFormat, side: side, samples: sampleCount) + bytes(HUDMetalFrames.depthFormat, side: side, samples: sampleCount) : 0
        return bytes(HUDMetalFrames.colourFormat, side: side) * drawableCount + targets + bytes(HUDMetalFrames.depthFormat, side: rules.shadowMapSide)
            + bytes(OEMSpriteAtlas.format, side: rules.atlasMaximumSide)
    }
}

// MARK: - Frames

/// One 3D Map frame, a value made on the main thread: the camera's and the
/// key light's projections and what shows. `tier` nil shows every floor
/// (M); a tier keeps its floors solid and fades the rest, and hides the
/// links, mechanisms and bodies of other tiers. Hidden link kinds (nil:
/// the mechanisms' paths) and the landmarks (with the wheels) are left out.
struct OEMSceneFrame {
    var uniforms: OEMSceneShaders.Uniforms
    var stroke: HUDMetalShaders.StrokeScale
    var tier: Int?
    var landmarks: Bool
    var hiddenLinks: Set<OEMLayerLevel.LinkKind?>
    /// The markers, names and ring over the scene, the header's veil
    /// between the markers and the names, and the hovered marker's sprites.
    var overlay: OEMSceneOverlay?
    var veil: (texture: MTLTexture, sprite: OEMSceneOverlay.Sprite)?
    var hover: [OEMSceneOverlay.Sprite] = []
    /// The player's halo, beam and arrow, while its level shows.
    var player: OEMScenePlayer.Draw?

    init(scene: OEMScene3D, camera: OEMOrbitCamera, side: Int, tier: Int?, landmarks: Bool, hiddenLinks: Set<OEMLayerLevel.LinkKind?>) {
        let pixels = Float(side) / Float(OEMProjection.side)
        uniforms = OEMSceneShaders.Uniforms(viewProjection: camera.viewProjection(depth: camera.depthRange(scene.reach)),
                                            light: Self.keyLight(scene), toCamera: SIMD4(camera.toCamera, 0),
                                            viewport: SIMD4(Float(side), Float(side), pixels, camera.scale * pixels),
                                            scene: SIMD4(scene.clipHeight, Float(scene.placement.centre.y), 0, 0))
        stroke = HUDMetalShaders.StrokeScale(width: pixels, along: camera.scale * pixels, dash: pixels, minimumW: 0)
        self.tier = tier
        self.landmarks = landmarks
        self.hiddenLinks = hiddenLinks
    }

    /// The key light's view of `scene` (`$A`): from `keyFrom` (moved out
    /// past a wide scene) toward its centre, square over `shadowReach` of
    /// its size, depths from `shadowNear` to `shadowFar` times its size.
    static func keyLight(_ scene: OEMScene3D) -> simd_float4x4 {
        let rules = OEMRules.Scene.self
        let size = scene.maximum - scene.minimum, span = max(size.x, size.y, size.z, .ulpOfOne)
        let eye = span > rules.keyDistanceFrom ? simd_normalize(rules.keyFrom) * span * rules.keyReach : rules.keyFrom
        let forward = simd_normalize(-eye), right = simd_normalize(simd_cross(forward, SIMD3(0, 1, 0)))
        let view = HUDMetalView(eye: eye, forward: forward, right: right, up: simd_cross(right, forward))
        let half = span * rules.shadowReach, near = rules.shadowNear, depth = max(span * rules.shadowFar - near, .ulpOfOne)
        let projection = simd_float4x4(columns: (SIMD4(1 / half, 0, 0, 0), SIMD4(0, 1 / half, 0, 0), SIMD4(0, 0, 1 / depth, 0),
                                                 SIMD4(0, 0, -near / depth, 1)))
        return projection * view.matrix
    }

    /// Whether a draw of `tiers` shows: every one with all floors, else the picked tier's.
    func shows(_ tiers: Set<Int>) -> Bool { tier.map(tiers.contains) ?? true }
    func isSolid(_ slab: OEMScene3D.Slab) -> Bool { tier.map { slab.tier == $0 } ?? true }
}

/// Encodes 3D Map frames (the render queue only): the key light's shadow
/// map when the scene or the floors that cast change, then one
/// multisampled pass resolved into the target, clear where nothing is
/// drawn: the solid floors with their skirts and the mechanisms' bodies
/// (depth written, shadowed), the bridges, the links and their end marks,
/// then the see-through faded floors, landmarks and wheels (depth tested,
/// not written), in OEM's order, and last the overlay (`overlay(_:_:)`).
/// It keeps its multisampled targets (memoryless
/// on tile-memory GPUs) and the shadow map until it is let go of.
final class OEMSceneRenderer: HUDMetalRenderer {
    typealias Frame = OEMSceneFrame
    typealias Scene = OEMScene3D
    let programs: OEMScenePrograms
    var queue: MTLCommandQueue { programs.queue }
    private var targets: HUDMetalTargets?
    private var shadowMap: MTLTexture?
    /// What the shadow map holds: the scene's casting floors for a tier.
    private weak var shadowScene: OEMScene3D?
    private var shadowTier: Int?
    /// Shadow maps drawn (tests).
    private(set) var shadowPasses = 0

    init(programs: OEMScenePrograms) { self.programs = programs }

    var allocatedBytes: Int { (targets?.allocatedBytes ?? 0) + (shadowMap?.allocatedSize ?? 0) }

    func encode(_ frame: OEMSceneFrame, scene: OEMScene3D, into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let side = target.width
        if targets?.side != side {
            targets = HUDMetalTargets(device: programs.device, side: side, sampleCount: programs.sampleCount, keepsDepth: false)
        }
        guard let targets, let shadow = shadowMap(scene, frame: frame, commandBuffer: commandBuffer) else { return }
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
        let uniformBytes = MemoryLayout<OEMSceneShaders.Uniforms>.stride
        encoder.setVertexBytes(&uniforms, length: uniformBytes, index: OEMSceneShaders.VertexBuffer.uniforms)
        encoder.setFragmentBytes(&uniforms, length: uniformBytes, index: OEMSceneShaders.FragmentBuffer.uniforms)
        // Something placed past the depth range is pressed onto its ends, never cut.
        encoder.setDepthClipMode(.clamp)
        // Faces wound counter-clockwise on screen face the camera (the scene's z is mirrored).
        encoder.setFrontFacing(.counterClockwise)
        encoder.setCullMode(.none)
        encoder.setFragmentTexture(shadow, index: 0)
        encoder.setFragmentSamplerState(programs.compare, index: 0)

        let rules = OEMRules.Scene.self
        encoder.setRenderPipelineState(programs.pipeline(.slab))
        encoder.setDepthStencilState(programs.depth(.write))
        encoder.setVertexBuffer(scene.opaque.vertices, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
        style(OEMSceneShaders.SlabStyle(contour: 1, roughness: rules.slabRoughness, shadowed: 1, alpha: 1), encoder)
        for slab in scene.slabs where frame.isSolid(slab) { draw(scene.opaque, slab.span, encoder) }
        for body in scene.bodies where frame.shows(body.tiers) {
            style(OEMSceneShaders.SlabStyle(contour: 0, roughness: body.roughness, shadowed: 1, alpha: 1), encoder)
            draw(scene.opaque, body.span, encoder)
        }

        encoder.setDepthStencilState(programs.depth(.test))
        if let bridges = scene.bridges {
            encoder.setRenderPipelineState(programs.pipeline(.bridge))
            encoder.setDepthBias(rules.bridgeDepthBias, slopeScale: rules.bridgeSlopeBias, clamp: 0)
            encoder.setVertexBuffer(bridges.vertices, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
            for bridge in scene.bridgeDraws where frame.shows(bridge.tiers)
                && !frame.hiddenLinks.contains(bridge.rainbow ? OEMLayerLevel.LinkKind.rainbowBridge : .bridge) {
                var rainbow: Float = bridge.rainbow ? 1 : 0
                encoder.setFragmentBytes(&rainbow, length: MemoryLayout<Float>.stride, index: OEMSceneShaders.FragmentBuffer.style)
                // Centre-line decks show their front faces; surfaces both (their fragments drop what OEM drops).
                encoder.setCullMode(bridge.surface ? .none : .back)
                draw(bridges, bridge.span, encoder)
            }
            encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
            encoder.setCullMode(.none)
        }
        if let points = scene.linePoints {
            encoder.setRenderPipelineState(programs.pipeline(.line))
            encoder.setVertexBuffer(points, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
            var stroke = frame.stroke
            encoder.setVertexBytes(&stroke, length: MemoryLayout<HUDMetalShaders.StrokeScale>.stride, index: OEMSceneShaders.VertexBuffer.scale)
            for group in scene.lines where frame.shows(group.tiers) && !frame.hiddenLinks.contains(group.kind) {
                var run = group.run
                encoder.setVertexBytes(&run, length: MemoryLayout<HUDMetalShaders.LineRun>.stride, index: OEMSceneShaders.VertexBuffer.style)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.segments)
            }
        }
        if let marks = scene.marks {
            encoder.setRenderPipelineState(programs.pipeline(.mark))
            encoder.setVertexBuffer(marks, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
            for group in scene.markGroups where group.span.count > 0 && frame.shows(group.tiers) && !frame.hiddenLinks.contains(group.kind) {
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: group.span.count, baseInstance: group.span.start)
            }
        }

        // See-through, in OEM's order: the faded floors (batch order), then the landmarks and wheels.
        if frame.tier != nil {
            encoder.setRenderPipelineState(programs.pipeline(.fadedSlab))
            encoder.setVertexBuffer(scene.opaque.vertices, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
            style(OEMSceneShaders.SlabStyle(contour: 1, roughness: rules.slabRoughness, shadowed: 0, alpha: rules.fadedFloorAlpha), encoder)
            for slab in scene.slabs where !frame.isSolid(slab) { draw(scene.opaque, slab.span, encoder) }
        }
        if frame.landmarks {
            encoder.setRenderPipelineState(programs.pipeline(.model))
            encoder.setCullMode(.back)
            if let models = scene.landmarks {
                encoder.setVertexBuffer(models.mesh.vertices, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
                for landmark in models.draws {
                    var look = OEMSceneShaders.ModelStyle(colour: landmark.colour, opacity: landmark.opacity)
                    encoder.setFragmentBytes(&look, length: MemoryLayout<OEMSceneShaders.ModelStyle>.stride, index: OEMSceneShaders.FragmentBuffer.style)
                    draw(models.mesh, landmark.span, encoder)
                }
            }
            if let wheels = scene.wheels {
                var look = OEMSceneShaders.ModelStyle(colour: OEMSceneColour.packed(hex: rules.landmarkTint), opacity: rules.landmarkAlpha)
                encoder.setFragmentBytes(&look, length: MemoryLayout<OEMSceneShaders.ModelStyle>.stride, index: OEMSceneShaders.FragmentBuffer.style)
                encoder.setVertexBuffer(wheels.vertices, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
                for wheel in scene.wheelDraws where frame.shows(wheel.tiers) { draw(wheels, wheel.span, encoder) }
            }
        }
        overlay(frame, encoder)
        encoder.endEncoding()
    }

    /// Over the scene, in the plan's order: the markers (cut by the solid
    /// floors in front), the header's veil, the names, the player, the
    /// ring's lines and members, the card's point, the hovered marker.
    private func overlay(_ frame: OEMSceneFrame, _ encoder: MTLRenderCommandEncoder) {
        guard frame.overlay != nil || frame.veil != nil || frame.player != nil else { return }
        encoder.setCullMode(.none)
        encoder.setFragmentSamplerState(programs.linear, index: 0)
        func sprites(_ range: Range<Int>) {
            guard let overlay = frame.overlay, let buffer = overlay.buffer, let atlas = overlay.atlas, !range.isEmpty else { return }
            encoder.setRenderPipelineState(programs.pipeline(.sprite))
            encoder.setDepthStencilState(programs.depth(.test))
            encoder.setVertexBuffer(buffer, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
            encoder.setFragmentTexture(atlas, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: range.count, baseInstance: range.lowerBound)
        }
        func loose(_ items: [OEMSceneOverlay.Sprite], _ texture: MTLTexture?) {
            guard let texture, !items.isEmpty else { return }
            var items = items
            encoder.setRenderPipelineState(programs.pipeline(.sprite))
            encoder.setDepthStencilState(programs.depth(.test))
            encoder.setVertexBytes(&items, length: MemoryLayout<OEMSceneOverlay.Sprite>.stride * items.count, index: OEMSceneShaders.VertexBuffer.vertices)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: items.count)
        }
        let overlay = frame.overlay
        sprites(overlay?.icons ?? 0..<0)
        if let veil = frame.veil { loose([veil.sprite], veil.texture) }
        sprites(overlay?.names ?? 0..<0)
        if let player = frame.player, let pictures = programs.player { draw(player, pictures, encoder) }
        if let lines = overlay?.lines, var run = overlay?.lineRun {
            encoder.setRenderPipelineState(programs.pipeline(.line))
            encoder.setDepthStencilState(programs.depth(.none))
            encoder.setVertexBuffer(lines, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
            var stroke = frame.stroke
            encoder.setVertexBytes(&stroke, length: MemoryLayout<HUDMetalShaders.StrokeScale>.stride, index: OEMSceneShaders.VertexBuffer.scale)
            encoder.setVertexBytes(&run, length: MemoryLayout<HUDMetalShaders.LineRun>.stride, index: OEMSceneShaders.VertexBuffer.style)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.segments)
        }
        sprites(overlay?.ring ?? 0..<0)
        sprites(overlay?.selected ?? 0..<0)
        loose(frame.hover, overlay?.atlas)
    }

    /// The player as 2D draws it (halo, beam, arrow), the halo and arrow
    /// lying on the floor just in front of it; then the arrow and the beam
    /// again, fainter, where a floor stands in front of them (OEM's
    /// see-through copy), so the player is found under a stack of floors.
    private func draw(_ player: OEMScenePlayer.Draw, _ pictures: OEMScenePrograms.PlayerPictures, _ encoder: MTLRenderCommandEncoder) {
        let rules = OEMRules.Scene.self
        func quad(_ quad: OEMScenePlayer.Quad, _ texture: MTLTexture, _ pipeline: OEMScenePrograms.Pipeline,
                  _ depth: OEMScenePrograms.Depth, alpha: Float = 1, decal: Bool) {
            var item = quad
            item.corner.w *= alpha
            encoder.setRenderPipelineState(programs.pipeline(pipeline))
            encoder.setDepthStencilState(programs.depth(depth))
            encoder.setDepthBias(decal ? rules.decalDepthBias : 0, slopeScale: decal ? rules.decalSlopeBias : 0, clamp: 0)
            encoder.setVertexBytes(&item, length: MemoryLayout<OEMScenePlayer.Quad>.stride, index: OEMSceneShaders.VertexBuffer.vertices)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        encoder.setCullMode(.none)
        encoder.setFragmentSamplerState(programs.linear, index: 0)
        quad(player.halo, pictures.halo, .player, .test, decal: true)
        quad(player.beam, pictures.beam, .playerBeam, .test, decal: false)
        quad(player.arrow, pictures.arrow, .player, .test, decal: true)
        quad(player.beam, pictures.beam, .playerBeam, .behind, alpha: rules.beamSeeThrough, decal: false)
        quad(player.arrow, pictures.arrow, .player, .behind, alpha: rules.arrowSeeThrough, decal: true)
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
    }

    /// The shadow map for the scene's casting floors (all, or the picked
    /// tier's), drawn into this command buffer first when it holds others.
    private func shadowMap(_ scene: OEMScene3D, frame: OEMSceneFrame, commandBuffer: MTLCommandBuffer) -> MTLTexture? {
        if shadowMap == nil {
            let side = OEMRules.Scene.shadowMapSide
            shadowMap = HUDMetalTargets.texture(programs.device, HUDMetalFrames.depthFormat, side: side, sampleCount: 1, storage: .private,
                                                usage: [.renderTarget, .shaderRead])
        }
        guard let map = shadowMap else { return nil }
        if shadowScene === scene && shadowTier == frame.tier { return map }
        let pass = MTLRenderPassDescriptor()
        pass.depthAttachment.texture = map
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.clearDepth = 1
        pass.depthAttachment.storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var uniforms = frame.uniforms
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<OEMSceneShaders.Uniforms>.stride, index: OEMSceneShaders.VertexBuffer.uniforms)
        encoder.setRenderPipelineState(programs.shadow)
        encoder.setDepthStencilState(programs.depth(.write))
        encoder.setCullMode(.none)
        encoder.setVertexBuffer(scene.opaque.vertices, offset: 0, index: OEMSceneShaders.VertexBuffer.vertices)
        for slab in scene.slabs where frame.isSolid(slab) { draw(scene.opaque, slab.span, encoder) }
        encoder.endEncoding()
        shadowScene = scene
        shadowTier = frame.tier
        shadowPasses += 1
        return map
    }

    private func style(_ style: OEMSceneShaders.SlabStyle, _ encoder: MTLRenderCommandEncoder) {
        var style = style
        encoder.setFragmentBytes(&style, length: MemoryLayout<OEMSceneShaders.SlabStyle>.stride, index: OEMSceneShaders.FragmentBuffer.style)
    }

    private func draw(_ mesh: OEMScene3D.Mesh, _ span: OEMScene3D.Span, _ encoder: MTLRenderCommandEncoder) {
        guard span.count > 0 else { return }
        let size = mesh.indexType == .uint16 ? MemoryLayout<UInt16>.stride : MemoryLayout<UInt32>.stride
        encoder.drawIndexedPrimitives(type: .triangle, indexCount: span.count, indexType: mesh.indexType, indexBuffer: mesh.indices,
                                      indexBufferOffset: span.start * size)
    }
}
