import Metal
import CoreGraphics
import simd

/// The briefing's render targets, made on the worker with the scene and let
/// go with it: the scene pass's multisampled colour and depth (the colour
/// resolved into the drawable) and the block reveal's picture. Both passes
/// clear the multisampled colour and only resolve out of it, so on Apple GPUs
/// it lives in tile memory alone (memoryless); depth stays private, since the
/// site reveal loads the scene pass's.
final class MapOperationBriefingTargets {
    static let colourFormat = MTLPixelFormat.bgra8Unorm
    static let depthFormat = MTLPixelFormat.depth16Unorm

    let side: Int
    let colour: MTLTexture
    let depth: MTLTexture
    let reveal: MTLTexture

    /// The drawable's side for a HUD drawn at `renderScale`: the demo's
    /// canvas at the disc's device px, at most `density` px per demo px (D83).
    static func side(renderScale: CGFloat) -> Int {
        let metric = MapOperationMetric.self
        return Int((metric.demoDisc * min(renderScale * metric.demoScale, metric.Briefing.density)).rounded())
    }

    /// Where the multisampled colour lives: tile memory on Apple GPUs, private elsewhere.
    static func colourStorage(_ device: MTLDevice) -> MTLStorageMode {
        if #available(macOS 11.0, *), device.supportsFamily(.apple1) { return .memoryless }
        return .private
    }

    /// The layer's drawables on `device`: a third one only where the
    /// multisampled colour costs no video memory (D107).
    static func drawableCount(_ device: MTLDevice) -> Int {
        let counts = MapOperationMetric.Briefing.drawableCounts
        return colourStorage(device) == .private ? counts.videoMemory : counts.tileMemory
    }

    init?(device: MTLDevice, side: Int) {
        func texture(_ format: MTLPixelFormat, multisampled: Bool, storage: MTLStorageMode = .private, usage: MTLTextureUsage) -> MTLTexture? {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: side, height: side, mipmapped: false)
            if multisampled {
                descriptor.textureType = .type2DMultisample
                descriptor.sampleCount = MapOperationMetric.Briefing.sampleCount
            }
            descriptor.storageMode = storage
            descriptor.usage = usage
            return device.makeTexture(descriptor: descriptor)
        }
        guard let colour = texture(Self.colourFormat, multisampled: true, storage: Self.colourStorage(device), usage: .renderTarget),
              let depth = texture(Self.depthFormat, multisampled: true, usage: .renderTarget),
              let reveal = texture(Self.colourFormat, multisampled: false, usage: [.renderTarget, .shaderRead]) else { return nil }
        self.side = side
        self.colour = colour
        self.depth = depth
        self.reveal = reveal
    }

    var allocatedBytes: Int { colour.allocatedSize + depth.allocatedSize + reveal.allocatedSize }
}

/// What the briefing draws: immutable GPU buffers and textures per kind,
/// made on the worker (part B's builder fills it) and only read by the
/// renderer. Static meshes are managed buffers written once.
final class MapOperationBriefingScene {
    typealias Shaders = MapOperationBriefingShaders
    /// `count` vertices (or instances) in `buffer`.
    struct Draw { let buffer: MTLBuffer; let count: Int }
    /// Connected lines over one point buffer.
    struct Lines { let points: MTLBuffer; let runs: [Shaders.LineRun] }
    /// A shadow picture drawn as one decal quad (six vertices) in `colour`.
    struct Picture { let texture: MTLTexture; let quad: Draw; let colour: UInt32 }
    struct Dots { let centres: Draw; let style: Shaders.DotStyle }
    /// A close shot's site (part B): its buildings and their window bands
    /// (both shown with the site's block reveal), its tinted pad, the pad's
    /// dashed rim and its shadows (these three fade in).
    struct Site { let buildings: Draw; let windows: Draw?; let pad: Draw; let rim: Lines; let shadow: Picture? }
    /// The block reveal's random values (two per block of the target) and
    /// its block size and blocks per row, in device px.
    struct RevealMask { let values: MTLBuffer; let count: Int; let columns: Int; let block: Int }
    /// The tile's bounds (terrain, walls down to the floor, buildings,
    /// loops) and the script's marks off it (`MapOperationBriefingScript.reach`:
    /// FOCUS TIME can hover off the tile toward the camera), which fit each
    /// frame's near and far planes.
    struct Box {
        var minimum: SIMD3<Float>, maximum: SIMD3<Float>

        /// The box widened to take in `points`.
        func including(_ points: [SIMD3<Double>]) -> Box {
            points.reduce(self) { box, p in
                let q = SIMD3<Float>(p)
                return Box(minimum: simd_min(box.minimum, q), maximum: simd_max(box.maximum, q))
            }
        }

        /// Near and far planes for `view`: the nearest and farthest depth
        /// along the view of the part of the box that shows on the canvas
        /// (the box's faces cut to the four planes through the eye and the
        /// canvas's edges; the least and the most of a depth over that part
        /// lie at the corners of the cut faces, or at the eye when it is
        /// inside the box). A close shot's eye comes near the box's top, but
        /// what lies under it is out of the view, so the near plane stays
        /// with what shows. Never nearer than the demo's clip.
        func depthRange(from view: MapOperationBriefingView) -> (near: Float, far: Float) {
            let metric = MapOperationMetric.Briefing.self, eye = view.eye
            let canvas = Float(MapOperationMetric.demoDisc), focal = Float(metric.focal)
            let centre = SIMD2(Float(metric.centre.x), Float(metric.centre.y))
            func ray(_ x: Float, _ y: Float) -> SIMD3<Float> { view.forward * focal + view.right * (x - centre.x) - view.up * (y - centre.y) }
            let rays = [ray(0, 0), ray(canvas, 0), ray(canvas, canvas), ray(0, canvas)]
            // Each edge's plane through the eye, its normal toward the canvas's middle.
            let edges = (0..<4).map { k -> SIMD3<Float> in
                let normal = simd_cross(rays[k], rays[(k + 1) % 4])
                return simd_dot(normal, view.forward) < 0 ? -normal : normal
            }
            let corners = (0..<8).map { index -> SIMD3<Float> in
                SIMD3(index & 1 == 0 ? minimum.x : maximum.x, index & 2 == 0 ? minimum.y : maximum.y, index & 4 == 0 ? minimum.z : maximum.z)
            }
            // The box's six faces, each a loop of its corners' indices.
            let faces = [[0, 1, 3, 2], [4, 5, 7, 6], [0, 1, 5, 4], [2, 3, 7, 6], [0, 2, 6, 4], [1, 3, 7, 5]]
            var nearest = Float.greatestFiniteMagnitude, farthest = -Float.greatestFiniteMagnitude
            for face in faces {
                var polygon = face.map { corners[$0] }
                for normal in edges where !polygon.isEmpty {
                    var kept: [SIMD3<Float>] = []
                    for (k, p) in polygon.enumerated() {
                        let q = polygon[(k + 1) % polygon.count], sp = simd_dot(normal, p - eye), sq = simd_dot(normal, q - eye)
                        if sp >= 0 { kept.append(p) }
                        if (sp >= 0) != (sq >= 0) { kept.append(p + (q - p) * (sp / (sp - sq))) }
                    }
                    polygon = kept
                }
                for p in polygon {
                    let depth = simd_dot(p - eye, view.forward)
                    nearest = min(nearest, depth); farthest = max(farthest, depth)
                }
            }
            let inside = all(eye .>= minimum) && all(eye .<= maximum)
            let near = inside || farthest < nearest ? metric.minimumNear : max(nearest, metric.minimumNear)
            return (near, max(farthest, near + metric.minimumNear))
        }
    }

    let targets: MapOperationBriefingTargets
    let box: Box
    /// Terrain, walls and buildings (depth-written, back faces culled).
    let models: [Draw]
    /// Pad tints and window bands (depth-tested, pulled toward the camera).
    let decals: [Draw]
    let pictures: [Picture]
    /// Floor contours (under the tile, not depth-tested) and the tile's own
    /// lines (loops and rim edges, depth-tested so the tile hides them).
    let floorLines: Lines?
    let tileLines: Lines?
    let dots: Dots?
    /// The R8 glyph atlas the frame's glyph quads read (part C).
    let atlas: MTLTexture?
    /// What the builder worked out on the CPU (the tile, its shots and
    /// cameras), kept for the timeline and the camera fits; the sites drawn
    /// with it; the block reveal's mask. Empty for a hand-made scene.
    let layout: MapOperationBriefingLayout?
    let sites: [Site]
    let reveal: RevealMask?
    /// The text the frames compose (part C); nil only in a hand-made scene (the renderer's tests).
    let script: MapOperationBriefingScript?

    init(targets: MapOperationBriefingTargets, box: Box, models: [Draw] = [], decals: [Draw] = [], pictures: [Picture] = [],
         floorLines: Lines? = nil, tileLines: Lines? = nil, dots: Dots? = nil, atlas: MTLTexture? = nil,
         layout: MapOperationBriefingLayout? = nil, sites: [Site] = [], reveal: RevealMask? = nil, script: MapOperationBriefingScript? = nil) {
        self.targets = targets
        self.box = box
        self.models = models
        self.decals = decals
        self.pictures = pictures
        self.floorLines = floorLines
        self.tileLines = tileLines
        self.dots = dots
        self.atlas = atlas
        self.layout = layout
        self.sites = sites
        self.reveal = reveal
        self.script = script
    }

    /// A managed buffer holding `items`, written once.
    static func buffer<T>(_ items: [T], device: MTLDevice) -> MTLBuffer? {
        guard !items.isEmpty else { return nil }
        return items.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeManaged) }
    }
    static func draw<T>(_ items: [T], device: MTLDevice) -> Draw? {
        buffer(items, device: device).map { Draw(buffer: $0, count: items.count) }
    }

    var allocatedBytes: Int {
        var total = targets.allocatedBytes + (atlas?.allocatedSize ?? 0)
        total += (models + decals).reduce(0) { $0 + $1.buffer.allocatedSize }
        total += pictures.reduce(0) { $0 + $1.texture.allocatedSize + $1.quad.buffer.allocatedSize }
        total += [floorLines, tileLines].reduce(0) { $0 + ($1?.points.allocatedSize ?? 0) }
        for site in sites {
            total += site.buildings.buffer.allocatedSize + (site.windows?.buffer.allocatedSize ?? 0) + site.pad.buffer.allocatedSize
            total += site.rim.points.allocatedSize + (site.shadow.map { $0.texture.allocatedSize + $0.quad.buffer.allocatedSize } ?? 0)
        }
        total += reveal?.values.allocatedSize ?? 0
        return total + (dots?.centres.buffer.allocatedSize ?? 0)
    }
}

/// Single-channel pictures: a site's shadows (part B) and the glyph atlas
/// (part C). R8 is filterable and colour-renderable on every Mac GPU, so its
/// mip levels can be generated there (A8 cannot on Intel and AMD Macs).
enum MapOperationBriefingPicture {
    /// `polygons` (picture px, x right, y down) filled with the nonzero rule
    /// into a `side` px square coverage picture, top row first: overlapping
    /// shapes cover once, so overlapping shadows darken once (the demo's
    /// `fill(path, 'nonzero')`). Edges are anti-aliased.
    static func coverage(of polygons: [[CGPoint]], side: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: side * side)
        pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.translateBy(x: 0, y: CGFloat(side))
            context.scaleBy(x: 1, y: -1)
            context.setFillColor(gray: 1, alpha: 1)
            for polygon in polygons where polygon.count >= 3 { context.addLines(between: polygon); context.closePath() }
            context.fillPath(using: .winding)
        }
        return pixels
    }

    /// A managed R8 texture of `pixels` (`width` x `height`, top row first);
    /// its mip levels generated on the GPU when `mipmapped`. Waits for that
    /// work, so it runs on the worker only.
    static func texture(_ pixels: [UInt8], width: Int, height: Int, mipmapped: Bool, device: MTLDevice, queue: MTLCommandQueue) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: width, height: height, mipmapped: mipmapped)
        descriptor.storageMode = .managed
        descriptor.usage = .shaderRead
        guard pixels.count == width * height, let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        pixels.withUnsafeBytes {
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width)
        }
        if mipmapped {
            guard let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() else { return nil }
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commands.commit()
            commands.waitUntilCompleted()
            guard commands.status == .completed else { return nil }
        }
        return texture
    }
}
