import Metal
import CoreGraphics
import Foundation
import simd

/// A briefing camera as the demo's `bcam` makes it (world x east, y south,
/// z up): the eye and an orthonormal basis, `up` = `forward` x `right`.
struct MapOperationBriefingView {
    var eye: SIMD3<Float>
    var forward: SIMD3<Float>
    var right: SIMD3<Float>
    var up: SIMD3<Float>

    /// The demo's projection (focal length and centre on its 850 px canvas)
    /// with near and far fitted to `box`, as one clip-space matrix.
    func viewProjection(box: MapOperationBriefingScene.Box) -> simd_float4x4 {
        let metric = MapOperationMetric.Briefing.self, canvas = Float(MapOperationMetric.demoDisc)
        let (near, far) = box.depthRange(from: self)
        let scale = 2 * Float(metric.focal) / canvas
        let shiftX = 2 * Float(metric.centre.x) / canvas - 1, shiftY = 1 - 2 * Float(metric.centre.y) / canvas
        let depth = far / (far - near)
        let projection = simd_float4x4(columns: (SIMD4(scale, 0, 0, 0), SIMD4(0, scale, 0, 0),
                                                 SIMD4(shiftX, shiftY, depth, 1), SIMD4(0, 0, -near * depth, 0)))
        let view = simd_float4x4(columns: (SIMD4(right.x, up.x, forward.x, 0), SIMD4(right.y, up.y, forward.y, 0),
                                           SIMD4(right.z, up.z, forward.z, 0),
                                           SIMD4(-simd_dot(right, eye), -simd_dot(up, eye), -simd_dot(forward, eye), 1)))
        return projection * view
    }
}

/// One frame, a value: every frame is a function of the scene, the moment
/// and the time left, so tests and renders can draw any moment. Part A
/// carries the camera and the per-frame glyph quads and shapes; parts B and
/// C add the timeline's values.
struct MapOperationBriefingFrame {
    typealias Shaders = MapOperationBriefingShaders
    var view: MapOperationBriefingView
    /// The title card, in demo px, drawn first in the scene pass so the models stand in front of it.
    var titleGlyphs: [Shaders.GlyphVertex] = []
    /// Over the finished models: world text, standing text that inverts
    /// what is behind it, screen text (tags) and flat shapes in demo px.
    var worldGlyphs: [Shaders.GlyphVertex] = []
    var invertedGlyphs: [Shaders.GlyphVertex] = []
    var screenGlyphs: [Shaders.GlyphVertex] = []
    var shapes: [Shaders.ShapeVertex] = []
    /// The tile's block reveal, 0 (hidden) to 1 (whole, drawn straight).
    var tileReveal: Float = 1
    /// Each site's reveal: nil before its buildings appear, then 0 to 1
    /// (its buildings' block reveal; its pad, rim and shadows fade in with it).
    var sites: [Float?] = []
    /// World lines over the models (the markers and the wireframe frames):
    /// their points and runs (`start` counted in `overlayPoints`).
    var overlayPoints: [Shaders.LinePoint] = []
    var overlayRuns: [Shaders.LineRun] = []
    /// The vignette over everything, and the scan line's centre (demo px from the top) while it sweeps.
    var vignette = false
    var scan: Double?
}

/// Encodes one briefing frame into any colour target of the scene's side
/// (the layer's drawable in the app, an offscreen texture in tests). Pass 1
/// (multisampled, depth-tested, cleared to the floor) draws the title, the
/// floor, the tile and its decals and lines and resolves into the target;
/// pass 2 draws over it without multisampling. Used only on the render
/// queue: its per-frame ring is not locked.
final class MapOperationBriefingRenderer {
    typealias Shaders = MapOperationBriefingShaders
    let programs: MapOperationBriefingPrograms
    private let ring: [MTLBuffer]
    private var slot = 0

    init?(programs: MapOperationBriefingPrograms) {
        let metric = MapOperationMetric.Briefing.self
        let ring = (0..<metric.frameRingSlots).compactMap { _ in
            programs.device.makeBuffer(length: metric.frameRingBytes, options: .storageModeShared)
        }
        guard ring.count == metric.frameRingSlots else { return nil }
        self.programs = programs
        self.ring = ring
    }

    var allocatedBytes: Int { ring.reduce(0) { $0 + $1.allocatedSize } }

    private struct Placed { let offset: Int; let count: Int }
    /// Uniform and vertex data share one slot; each part starts on this boundary.
    private static let alignment = 256

    func encode(_ frame: MapOperationBriefingFrame, scene: MapOperationBriefingScene, into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let metric = MapOperationMetric.Briefing.self, side = scene.targets.side
        precondition(target.width == side && target.height == side, "The target matches the scene's targets")
        let buffer = ring[slot]
        slot = (slot + 1) % ring.count
        var uniforms = Shaders.Uniforms(viewProjection: frame.view.viewProjection(box: scene.box), viewport: SIMD2(Float(side), Float(side)),
                                        pixelsPerDemo: Float(side) / Float(MapOperationMetric.demoDisc), focal: Float(metric.focal))
        withUnsafeBytes(of: &uniforms) { buffer.contents().copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        var cursor = Self.aligned(MemoryLayout<Shaders.Uniforms>.stride)
        // Vertices go in whole quads (six) while the slot has room; a frame
        // never holds more than the ring was sized for (MapOperationMetric.Briefing).
        func place<T>(_ items: [T], whole: Int = 6) -> Placed {
            let stride = MemoryLayout<T>.stride, room = (buffer.length - cursor) / stride
            let count = min(items.count, room - room % whole)
            guard count > 0 else { return Placed(offset: cursor, count: 0) }
            items.withUnsafeBytes { buffer.contents().advanced(by: cursor).copyMemory(from: $0.baseAddress!, byteCount: count * stride) }
            defer { cursor = Self.aligned(cursor + count * stride) }
            return Placed(offset: cursor, count: count)
        }
        let title = place(frame.titleGlyphs), world = place(frame.worldGlyphs), inverted = place(frame.invertedGlyphs)
        let screen = place(frame.screenGlyphs), shapes = place(frame.shapes)
        // A run is drawn only when every one of its points found room.
        let overlayPoints = place(frame.overlayPoints, whole: 1)
        let overlayRuns = frame.overlayRuns.filter { Int($0.start + $0.count) <= overlayPoints.count && $0.count >= 2 }

        let floor = Shaders.clearColour(MapOperationPalette.Briefing.floor)
        let revealingTile = frame.tileReveal < 1 && scene.reveal != nil
        let revealingSite = revealingTile ? nil : frame.sites.indices.first { index in
            frame.sites[index].map { $0 < 1 } ?? false && scene.reveal != nil && index < scene.sites.count
        }

        // Pass 1: the title, the floor and (unless it is being revealed) the tile.
        let scenePass = MTLRenderPassDescriptor()
        scenePass.colorAttachments[0].texture = scene.targets.colour
        scenePass.colorAttachments[0].resolveTexture = target
        scenePass.colorAttachments[0].loadAction = .clear
        scenePass.colorAttachments[0].clearColor = floor
        scenePass.colorAttachments[0].storeAction = .multisampleResolve
        scenePass.depthAttachment.texture = scene.targets.depth
        scenePass.depthAttachment.loadAction = .clear
        scenePass.depthAttachment.clearDepth = 1
        // A site's buildings are revealed in pass 2 against this pass's depth, so hills in front still hide them.
        scenePass.depthAttachment.storeAction = revealingSite == nil ? .dontCare : .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: scenePass) else { return }
        // Faces wound counter-clockwise seen from outside (right-handed
        // world) are clockwise on screen: they face the camera.
        encoder.setFrontFacing(.clockwise)
        encoder.setVertexBuffer(buffer, offset: 0, index: Shaders.VertexBuffer.uniforms)
        if let atlas = scene.atlas { glyphs(title, pipeline: .titleGlyph, atlas: atlas, buffer: buffer, encoder: encoder) }
        // The floor reaches past the tile's near and far planes: clamped, not clipped.
        encoder.setDepthClipMode(.clamp)
        if let dots = scene.dots {
            encoder.setRenderPipelineState(programs.pipeline(.dots))
            encoder.setDepthStencilState(programs.depth(.none))
            encoder.setVertexBuffer(dots.centres.buffer, offset: 0, index: Shaders.VertexBuffer.vertices)
            var style = dots.style
            encoder.setVertexBytes(&style, length: MemoryLayout<Shaders.DotStyle>.stride, index: Shaders.VertexBuffer.style)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: dots.centres.count)
        }
        if let lines = scene.floorLines { draw(lines, pipeline: .lineFlat, depth: .none, encoder: encoder) }
        encoder.setDepthClipMode(.clip)
        if !revealingTile { tile(scene, frame: frame, except: revealingSite, encoder: encoder) }
        encoder.endEncoding()

        // Pass 2: what is being revealed, into the reveal picture; composited
        // over the frame first thing in the overlay pass (the mask, its
        // progress and its layer: 0 the tile, 1 + k site k).
        var composite: (MapOperationBriefingScene.RevealMask, Float, Int)?
        if let mask = scene.reveal, revealingTile || revealingSite != nil {
            let revealPass = MTLRenderPassDescriptor()
            revealPass.colorAttachments[0].texture = scene.targets.colour
            revealPass.colorAttachments[0].resolveTexture = scene.targets.reveal
            revealPass.colorAttachments[0].loadAction = .clear
            revealPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            revealPass.colorAttachments[0].storeAction = .multisampleResolve
            revealPass.depthAttachment.texture = scene.targets.depth
            revealPass.depthAttachment.loadAction = revealingTile ? .clear : .load
            revealPass.depthAttachment.clearDepth = 1
            revealPass.depthAttachment.storeAction = .dontCare
            guard let reveal = commandBuffer.makeRenderCommandEncoder(descriptor: revealPass) else { return }
            reveal.setFrontFacing(.clockwise)
            reveal.setVertexBuffer(buffer, offset: 0, index: Shaders.VertexBuffer.uniforms)
            if let site = revealingSite {
                buildings(scene.sites[site], encoder: reveal)
            } else {
                tile(scene, frame: frame, except: nil, encoder: reveal)
            }
            reveal.endEncoding()
            let progress = revealingSite.flatMap { frame.sites[$0] } ?? frame.tileReveal
            let layer = revealingSite.map { $0 + 1 } ?? 0
            composite = (mask, progress, layer)
        }

        guard composite != nil || frame.vignette || frame.scan != nil || world.count + inverted.count + screen.count + shapes.count + overlayRuns.count > 0
        else { return }
        let overlayPass = MTLRenderPassDescriptor()
        overlayPass.colorAttachments[0].texture = target
        overlayPass.colorAttachments[0].loadAction = .load
        overlayPass.colorAttachments[0].storeAction = .store
        guard let overlay = commandBuffer.makeRenderCommandEncoder(descriptor: overlayPass) else { return }
        overlay.setVertexBuffer(buffer, offset: 0, index: Shaders.VertexBuffer.uniforms)
        if let (mask, progress, layer) = composite {
            var style = Self.revealStyle(mask, progress: progress, layer: layer, side: side)
            overlay.setRenderPipelineState(programs.pipeline(.reveal))
            overlay.setFragmentBytes(&style, length: MemoryLayout<Shaders.RevealStyle>.stride, index: Shaders.FragmentBuffer.style)
            overlay.setFragmentBuffer(mask.values, offset: 0, index: Shaders.FragmentBuffer.random)
            overlay.setFragmentTexture(scene.targets.reveal, index: 0)
            overlay.setFragmentSamplerState(programs.linearSampler, index: 0)
            overlay.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        // Over the finished models (the demo draws them last): FOCUS TIME and
        // lying text, standing text inverting what is behind it, the markers
        // and frames, the tags' plates and their words, the vignette, the scan line.
        if let atlas = scene.atlas {
            glyphs(world, pipeline: .worldGlyph, atlas: atlas, buffer: buffer, encoder: overlay)
            glyphs(inverted, pipeline: .invertedGlyph, atlas: atlas, buffer: buffer, encoder: overlay)
        }
        if !overlayRuns.isEmpty {
            overlay.setRenderPipelineState(programs.pipeline(.overlayLine))
            overlay.setVertexBuffer(buffer, offset: overlayPoints.offset, index: Shaders.VertexBuffer.vertices)
            for var run in overlayRuns {
                overlay.setVertexBytes(&run, length: MemoryLayout<Shaders.LineRun>.stride, index: Shaders.VertexBuffer.style)
                overlay.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.segments)
            }
        }
        if shapes.count > 0 {
            overlay.setRenderPipelineState(programs.pipeline(.shape))
            overlay.setVertexBuffer(buffer, offset: shapes.offset, index: Shaders.VertexBuffer.vertices)
            overlay.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: shapes.count)
        }
        if let atlas = scene.atlas { glyphs(screen, pipeline: .screenGlyph, atlas: atlas, buffer: buffer, encoder: overlay) }
        let pixels = Float(side) / Float(MapOperationMetric.demoDisc)
        if frame.vignette {
            var style = Self.vignetteStyle(side: side)
            overlay.setRenderPipelineState(programs.pipeline(.vignette))
            overlay.setFragmentBytes(&style, length: MemoryLayout<Shaders.VignetteStyle>.stride, index: Shaders.FragmentBuffer.style)
            overlay.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        if let scan = frame.scan {
            var style = Shaders.ScanStyle(y: Float(scan) * pixels, thickness: Float(metric.scanCore) * pixels, sigma: Float(metric.scanSigma) * pixels,
                                          glowPeak: metric.scanGlow, colour: Shaders.packed(MapOperationPalette.Briefing.scan))
            overlay.setRenderPipelineState(programs.pipeline(.scan))
            overlay.setVertexBytes(&style, length: MemoryLayout<Shaders.ScanStyle>.stride, index: Shaders.VertexBuffer.style)
            overlay.setFragmentBytes(&style, length: MemoryLayout<Shaders.ScanStyle>.stride, index: Shaders.FragmentBuffer.style)
            overlay.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        overlay.endEncoding()
    }

    /// The vignette in device px: clear to `inner` and full at `outer` of
    /// the distance from its centre to the canvas's farthest corner.
    static func vignetteStyle(side: Int) -> Shaders.VignetteStyle {
        let metric = MapOperationMetric.Briefing.self, full = CGFloat(side)
        let centre = CGPoint(x: metric.vignetteCentre.x * full, y: metric.vignetteCentre.y * full)
        let radius = hypot(max(centre.x, full - centre.x), max(centre.y, full - centre.y))
        return Shaders.VignetteStyle(centreX: Float(centre.x), centreY: Float(centre.y), radius: Float(radius), inner: Float(metric.vignetteRamp.inner),
                                     outer: Float(metric.vignetteRamp.outer), colour: Shaders.packed(MapOperationPalette.Briefing.vignette))
    }

    /// The block reveal's values for a progress (the demo's `pixReveal`):
    /// blocks show once their value is under the gain times the progress;
    /// the picture is pixelated to a block, a half and a quarter until the
    /// stages, then sharp.
    static func revealStyle(_ mask: MapOperationBriefingScene.RevealMask, progress: Float, layer: Int, side: Int) -> Shaders.RevealStyle {
        let metric = MapOperationMetric.Briefing.self, blocks = mask.count / 2
        let stage = metric.revealStages.firstIndex { progress < $0 } ?? metric.revealStages.count
        let cell = stage < metric.revealStages.count ? max(1, mask.block >> stage) : 1
        return Shaders.RevealStyle(block: Float(mask.block), cell: Float(cell), limit: progress * metric.revealGain,
                                   offset: UInt32(layer * metric.revealSiteOffset % max(1, blocks)), count: UInt32(mask.count),
                                   columns: UInt32(mask.columns), width: Float(side), height: Float(side))
    }

    /// The tile: terrain, walls and the shown sites' buildings (depth
    /// written), then the decals (the sites' pads fading in, window bands),
    /// the shadow pictures, and the depth-tested lines (rim, loops and the
    /// pads' dashed rims). `except` leaves out a site whose buildings are
    /// being revealed (pass 2 draws them).
    private func tile(_ scene: MapOperationBriefingScene, frame: MapOperationBriefingFrame, except: Int?, encoder: MTLRenderCommandEncoder) {
        let metric = MapOperationMetric.Briefing.self
        let shown = scene.sites.indices.compactMap { index in
            index < frame.sites.count ? frame.sites[index].map { (index, scene.sites[index], $0) } : nil
        }
        var opaque: Float = 1
        encoder.setRenderPipelineState(programs.pipeline(.model))
        encoder.setDepthStencilState(programs.depth(.write))
        encoder.setCullMode(.back)
        encoder.setVertexBytes(&opaque, length: MemoryLayout<Float>.stride, index: Shaders.VertexBuffer.style)
        for model in scene.models + shown.filter({ $0.0 != except }).map(\.1.buildings) {
            encoder.setVertexBuffer(model.buffer, offset: 0, index: Shaders.VertexBuffer.vertices)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: model.count)
        }
        encoder.setCullMode(.none)
        encoder.setDepthBias(metric.decalDepthBias, slopeScale: metric.decalSlopeBias, clamp: 0)
        encoder.setRenderPipelineState(programs.pipeline(.decal))
        encoder.setDepthStencilState(programs.depth(.test))
        let decals = scene.decals.map { ($0, Float(1)) } + shown.map { ($0.1.pad, $0.2) }
            + shown.filter { $0.0 != except }.compactMap { site in site.1.windows.map { ($0, Float(1)) } }
        for (decal, fade) in decals {
            var fade = fade
            encoder.setVertexBytes(&fade, length: MemoryLayout<Float>.stride, index: Shaders.VertexBuffer.style)
            encoder.setVertexBuffer(decal.buffer, offset: 0, index: Shaders.VertexBuffer.vertices)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: decal.count)
        }
        let pictures = scene.pictures.map { ($0, Float(1)) } + shown.compactMap { site in site.1.shadow.map { ($0, site.2) } }
        if !pictures.isEmpty {
            encoder.setRenderPipelineState(programs.pipeline(.picture))
            encoder.setFragmentSamplerState(programs.mipmapSampler, index: 0)
            for (picture, fade) in pictures {
                var colour = Shaders.faded(picture.colour, by: fade)
                encoder.setVertexBuffer(picture.quad.buffer, offset: 0, index: Shaders.VertexBuffer.vertices)
                encoder.setVertexBytes(&colour, length: MemoryLayout<UInt32>.stride, index: Shaders.VertexBuffer.style)
                encoder.setFragmentTexture(picture.texture, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: picture.quad.count)
            }
        }
        if let lines = scene.tileLines { draw(lines, pipeline: .lineDepth, depth: .test, encoder: encoder) }
        for (_, site, fade) in shown { draw(site.rim, pipeline: .lineDepth, depth: .test, fade: fade, encoder: encoder) }
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
    }

    /// A site's buildings and window bands alone (its block reveal's pass).
    private func buildings(_ site: MapOperationBriefingScene.Site, encoder: MTLRenderCommandEncoder) {
        let metric = MapOperationMetric.Briefing.self
        var opaque: Float = 1
        encoder.setRenderPipelineState(programs.pipeline(.model))
        encoder.setDepthStencilState(programs.depth(.write))
        encoder.setCullMode(.back)
        encoder.setVertexBytes(&opaque, length: MemoryLayout<Float>.stride, index: Shaders.VertexBuffer.style)
        encoder.setVertexBuffer(site.buildings.buffer, offset: 0, index: Shaders.VertexBuffer.vertices)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: site.buildings.count)
        encoder.setCullMode(.none)
        guard let windows = site.windows else { return }
        encoder.setDepthBias(metric.decalDepthBias, slopeScale: metric.decalSlopeBias, clamp: 0)
        encoder.setRenderPipelineState(programs.pipeline(.decal))
        encoder.setDepthStencilState(programs.depth(.test))
        encoder.setVertexBuffer(windows.buffer, offset: 0, index: Shaders.VertexBuffer.vertices)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: windows.count)
        encoder.setDepthBias(0, slopeScale: 0, clamp: 0)
    }

    private func glyphs(_ placed: Placed, pipeline: MapOperationBriefingPrograms.Pipeline, atlas: MTLTexture,
                        buffer: MTLBuffer, encoder: MTLRenderCommandEncoder) {
        guard placed.count > 0 else { return }
        encoder.setRenderPipelineState(programs.pipeline(pipeline))
        if pipeline.scenePass { encoder.setDepthStencilState(programs.depth(.none)) }
        encoder.setVertexBuffer(buffer, offset: placed.offset, index: Shaders.VertexBuffer.vertices)
        encoder.setFragmentTexture(atlas, index: 0)
        encoder.setFragmentSamplerState(programs.mipmapSampler, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: placed.count)
    }

    private func draw(_ lines: MapOperationBriefingScene.Lines, pipeline: MapOperationBriefingPrograms.Pipeline,
                      depth: MapOperationBriefingPrograms.Depth, fade: Float = 1, encoder: MTLRenderCommandEncoder) {
        encoder.setRenderPipelineState(programs.pipeline(pipeline))
        if pipeline.scenePass { encoder.setDepthStencilState(programs.depth(depth)) }
        encoder.setVertexBuffer(lines.points, offset: 0, index: Shaders.VertexBuffer.vertices)
        for var run in lines.runs where run.count >= 2 {
            run.colour = Shaders.faded(run.colour, by: fade)
            encoder.setVertexBytes(&run, length: MemoryLayout<Shaders.LineRun>.stride, index: Shaders.VertexBuffer.style)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.segments)
        }
    }

    private static func aligned(_ offset: Int) -> Int { (offset + alignment - 1) / alignment * alignment }
}

/// Frame pacing (D92): the main-thread tick hands a frame over and returns;
/// one serial render queue waits for a target (the layer's `nextDrawable`
/// blocks until one is free), encodes, commits and presents, with at most
/// `framesInFlight` command buffers on the GPU (waited on by the render
/// queue only). A tick while the previous frame is still on the render
/// queue is skipped, so the main thread never waits on the GPU or the
/// compositor. The render executor is injected by tests to run at once.
final class MapOperationBriefingPresenter {
    typealias Executor = (@escaping () -> Void) -> Void
    /// A frame's colour target and, for a drawable, how it is presented.
    struct Target { let texture: MTLTexture; let present: ((MTLCommandBuffer) -> Void)? }

    let renderer: MapOperationBriefingRenderer
    private let render: Executor
    private let inFlight = DispatchSemaphore(value: MapOperationMetric.Briefing.framesInFlight)
    private let lock = NSLock()
    private var queued = false

    init(renderer: MapOperationBriefingRenderer, render: Executor? = nil) {
        self.renderer = renderer
        let queue = DispatchQueue(label: "EndfieldHUD.MapOperationBriefing.render", qos: .userInteractive)
        self.render = render ?? { queue.async(execute: $0) }
    }

    /// Hands a frame to the render queue, made there by `make` (the main
    /// thread only reads the clock and the time left); false (the tick is
    /// skipped) while the previous one is still there. `target` runs on the
    /// render queue (nil skips the frame: the last one stays); `completed`
    /// runs on the GPU's completion thread.
    @discardableResult
    func submit(_ make: @escaping () -> MapOperationBriefingFrame, scene: MapOperationBriefingScene, target: @escaping () -> Target?,
                completed: ((MTLCommandBuffer) -> Void)? = nil) -> Bool {
        lock.lock()
        guard !queued else { lock.unlock(); return false }
        queued = true
        lock.unlock()
        render { [self] in
            defer { lock.lock(); queued = false; lock.unlock() }
            inFlight.wait()
            guard let destination = target(), let commands = renderer.programs.queue.makeCommandBuffer() else { inFlight.signal(); return }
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

    /// Lets go of `objects` on the render queue, after any frame still queued there.
    func release(_ objects: [AnyObject]) {
        render { withExtendedLifetime(objects) {} }
    }
}
