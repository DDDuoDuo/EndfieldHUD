import Foundation
import CoreGraphics
import simd

/// The original scene, animation, layout and raycast share one resolved pose.
/// UI vertices are baked into their nearest Canvas space, as CanvasRenderer
/// batches them; this also keeps RectMask2D clipping in the shader's space.
final class HUDSourceWatchFrameBuilder {
    struct Hit {
        let graphicID: HUDSourceID
        let buttonID: HUDSourceID
        let rect: HUDSourceRect
        let world: simd_double4x4
        let masks: [(rect: HUDSourceRect, world: simd_double4x4)]
        /// Arrange on HUD: where a tile drawn away from its slot rests (nil: at `world`).
        var restWorld: simd_double4x4? = nil
    }
    struct Frame {
        private let resolvedBase: [HUDSourceID: HUDSourceResolvedNode]
        private let resolvedDelta: [HUDSourceID: HUDSourceResolvedNode]
        private let resolvedMotion: [HUDSourceID: HUDSourceResolvedNode]
        /// Complete snapshots remain available to fixtures. Production queries
        /// individual nodes without copying the789-node immutable base.
        var resolved: [HUDSourceID: HUDSourceResolvedNode] {
            let stationary = resolvedMotion.isEmpty ? resolvedBase : resolvedBase.merging(resolvedMotion) { _, current in current }
            return resolvedDelta.isEmpty ? stationary : stationary.merging(resolvedDelta) { _, current in current }
        }
        func node(_ id: HUDSourceID) -> HUDSourceResolvedNode? { resolvedDelta[id] ?? resolvedMotion[id] ?? resolvedBase[id] }
        let batches: [HUDSourceMetalRenderer.Batch]
        let batchStructureToken: HUDSourceMetalRenderer.BatchStructureToken
        let hits: [Hit]
        let layoutReport: HUDSourceWatchLayout.Report
        let diagnostics: [String]
        var inheritedAlpha: [HUDSourceID: Double] = [:]
        /// Arrange on HUD: the buttons drawn away from their slots, by this
        /// scene translation (`desktopTilePlacements`).
        var tileTranslations: [HUDSourceID: SIMD3<Double>] = [:]

        init(resolved: [HUDSourceID: HUDSourceResolvedNode], batches: [HUDSourceMetalRenderer.Batch], hits: [Hit],
             layoutReport: HUDSourceWatchLayout.Report, diagnostics: [String], inheritedAlpha: [HUDSourceID: Double] = [:],
             resolvedDelta: [HUDSourceID: HUDSourceResolvedNode] = [:],
             resolvedMotion: [HUDSourceID: HUDSourceResolvedNode] = [:],
             batchStructureToken: HUDSourceMetalRenderer.BatchStructureToken = .init()) {
            resolvedBase = resolved; self.resolvedDelta = resolvedDelta; self.resolvedMotion = resolvedMotion
            self.batches = batches; self.hits = hits
            self.batchStructureToken = batchStructureToken
            self.layoutReport = layoutReport; self.diagnostics = diagnostics; self.inheritedAlpha = inheritedAlpha
        }

        func button(at point: CGPoint, camera: HUDSourceCamera, viewport: CGRect) -> HUDSourceID? {
            for hit in hits.reversed() {
                guard camera.hit(point, world: hit.world, rect: hit.rect, viewport: viewport) != nil,
                      hit.masks.allSatisfy({ camera.hit(point, world: $0.world, rect: $0.rect, viewport: viewport) != nil }) else { continue }
                return hit.buttonID
            }
            return nil
        }
    }
    let document: HUDSourceWatchDocument
    let text: HUDSourceTextGeometry?
    let domain: HUDSourceWatchDomain?
    var desktopTextOverrides: [HUDSourceID: String] = [:] {
        didSet { if oldValue != desktopTextOverrides { cacheGeneration &+= 1 } }
    }
    var desktopHiddenNodes: Set<HUDSourceID> = [] {
        didSet { if oldValue != desktopHiddenNodes { cacheGeneration &+= 1 } }
    }
    struct DesktopImage: Equatable {
        let texture: String
        let size: SIMD2<Float>
        var displaySize: SIMD2<Double>? = nil
    }
    var desktopImages: [HUDSourceID: DesktopImage] = [:] {
        didSet { if oldValue != desktopImages { cacheGeneration &+= 1 } }
    }
    var desktopSprites: [HUDSourceID: String] = [:] {
        didSet { if oldValue != desktopSprites { cacheGeneration &+= 1 } }
    }
    var desktopProperties: [HUDSourceID: [String: Double]] = [:] {
        didSet { if oldValue != desktopProperties { cacheGeneration &+= 1 } }
    }
    /// The rim meters' cuts (HUDSourceRimMeters): each of these images keeps
    /// one side of a line in its own local space
    var desktopCuts: [HUDSourceID: HUDSourceImageGeometry.HalfPlane] = [:] {
        didSet { if oldValue != desktopCuts { cacheGeneration &+= 1 } }
    }
    /// Only explicitly replaced desktop plates use the ordinary alpha UI shader.
    var desktopNormalMaterialNodes: Set<HUDSourceID> = [] {
        didSet { if oldValue != desktopNormalMaterialNodes { cacheGeneration &+= 1 } }
    }
    struct DesktopGraphicStyle: Equatable {
        var tint: SIMD3<Float>? = nil
        var opacity: Float = 1
    }
    var desktopGraphicStyles: [HUDSourceID: DesktopGraphicStyle] = [:] {
        didSet { if oldValue != desktopGraphicStyles { cacheGeneration &+= 1 } }
    }
    var widgetState: HUDSourceWatchWidgets.State = .desktopReference { didSet { cacheGeneration &+= 1 } }
    /// Arrange on HUD: right-hand buttons drawn away from their slots. Applied
    /// after layout and slant on both the complete and the pointer path, so
    /// a change keeps the layout and the pointer fast path.
    var desktopTilePlacements: [HUDSourceID: HUDSourceDesktopTiles.Placement] = [:]
    /// Arrange on HUD: this button's subtree draws above the other tiles.
    /// Draw order is fixed per complete frame, so a change takes one.
    var desktopRaisedButton: HUDSourceID? {
        didSet {
            guard oldValue != desktopRaisedButton else { return }
            cacheGeneration &+= 1
            raisedNodeIDs = desktopRaisedButton.map { Self.subtrees(of: [$0], in: document.scene) } ?? []
        }
    }
    private var raisedNodeIDs: Set<HUDSourceID> = []
    /// The recycled right-hand rows and everything under them.
    private let rowPoolNodeIDs: Set<HUDSourceID>
    /// The watch's floating marks (Watch_Dot) and everything under them, drawn below the desktop profile card
    private let watchDotNodeIDs: Set<HUDSourceID>
    /// The placements, and the nodes they moved, of the cached complete frame
    /// and of the latest pointer frame.
    private var builtTilePlacements: [HUDSourceID: HUDSourceDesktopTiles.Placement] = [:]
    private var builtTileNodes: [HUDSourceID: HUDSourceResolvedNode] = [:]
    private var pointerPresentationPlacements: [HUDSourceID: HUDSourceDesktopTiles.Placement] = [:]
    private let includeSourceText: Bool
    private let desktopProfileNodeIDs: Set<HUDSourceID>
    private let ambientRoots: Set<HUDSourceID>
    private let ambientNodes: Set<HUDSourceID>
    private let traversalIDs: [HUDSourceID]
    private let ambientTraversalIDs: [HUDSourceID]
    private let pointerRootIDs: Set<HUDSourceID>
    private let pointerNodeIDs: Set<HUDSourceID>
    private let pointerTraversalIDs: [HUDSourceID]
    private let softMaskIDs: [HUDSourceID]
    private let cutNodeIDs: [HUDSourceID]
    private let sourceSorting: [HUDSourceID: HUDSourceCanvasSorting.State]
    private let sourceLayout: HUDSourceWatchLayout
    private let sceneResolver: HUDSourceScene.IncrementalResolver
    private var cacheGeneration: UInt64 = 0
    private var cachedGeneration: UInt64 = .max
    private var cachedStaticTransforms: [HUDSourceID: HUDSourceTransformOverride] = [:]
    private var cachedLayoutText: [HUDSourceID: String] = [:]
    private var cachedProperties: [HUDSourceID: [String: Double]] = [:]
    private var cachedUnboundPaths: Set<String> = []
    private var cachedUnregisteredBindings: Set<String> = []
    private var cachedTints: [HUDSourceID: SIMD4<Float>] = [:]
    private var cachedRoot = matrix_identity_double4x4
    private var cachedScroll: Double = .nan
    private var cachedEntryCount: Int?
    private var cachedLayoutPose: HUDSourceWatchPose?
    private var cachedBeforeSlant: HUDSourceWatchPose?
    private var cachedBeforeSlantResolved: [HUDSourceID: HUDSourceResolvedNode]?
    private let slantIndependentOfAmbient: Bool
    private var cachedLayoutReport: HUDSourceWatchLayout.Report?
    private var cachedAlpha: [HUDSourceID: Double] = [:]
    private let alphaChannels: [(node: HUDSourceID, fallback: Double)]
    private var cachedAlphaInputs: [Double]?
    private(set) var reusedInheritedAlphaCount = 0
    private(set) var reusedClipRectCount = 0
    private(set) var reusedImagePresentationCount = 0
    private var cachedResolved: [HUDSourceID: HUDSourceResolvedNode] = [:]
    private typealias OrderedBatch = (order: Int, sequence: Int, batch: HUDSourceMetalRenderer.Batch)
    private typealias OrderedHit = (order: Int, sequence: Int, hit: Hit)
    private struct ImagePresentationKey: Equatable {
        let generation: UInt64
        let rect: HUDSourceRect?
        let pivot: SIMD2<Double>
        let toCanvas: simd_double4x4
        let clip: [Float]?
        let properties: [String: Double]?
        let tint: SIMD4<Float>?
        let alpha: Double
    }
    private let imagePresentationNodeIDs: Set<HUDSourceID>
    private struct NodeOutput {
        let batches: [OrderedBatch]
        let hits: [OrderedHit]
        let diagnostics: [String]
        let sequenceStart: Int
        let sequenceCount: Int
        let imageKey: ImagePresentationKey?
    }
    private var nodeOutputs: [HUDSourceID: NodeOutput] = [:]
    private struct AmbientGeometry {
        let componentID: HUDSourceID
        let nodeID: HUDSourceID
        let canvasID: HUDSourceID
        let mesh: String
        let positions: [SIMD4<Float>]
        let uv: [SIMD2<Float>]
        let normals: [SIMD3<Float>]
        let uv1: [SIMD2<Float>]
        let indices: [UInt32]
        let baseKey: [Double]
        let contentKey: String
    }
    private var ambientGeometry: [AmbientGeometry] = []
    private var pointerGeometryByMesh: [String: AmbientGeometry] = [:]
    private var pointerGeometry: [AmbientGeometry] = []
    private struct PointerBatch {
        let nodeID: HUDSourceID
        let canvasID: HUDSourceID?
        let masks: [HUDSourceID]
        let softMaskID: HUDSourceID?
    }
    private var pointerBatches: [PointerBatch] = []
    private var pointerFastPathSupported = false
    private var pointerLayoutPose: HUDSourceWatchPose?
    // One latest pointer presentation, sharing the immutable full-frame base.
    // Ambient frames replace this value without retaining a frame history.
    private var pointerPresentation: Frame?
    private var pointerPresentationRoot: simd_double4x4?
    private var pointerPresentationNodes: [HUDSourceID: HUDSourceResolvedNode] = [:]
    private var pointerPresentationHasAmbient = false
    private var cachedPresentation: Frame?
    private var cachedResourceGeneration: UInt64 = .max
    private var ambientBatchIndices: [Int] = []
    private var ambientFastPathSupported = false
    private(set) var presentationRevision: UInt64 = 0
    private(set) var directAmbientFrameCount = 0
    private(set) var directPointerFrameCount = 0
    private(set) var fastAmbientFrameCount = 0
    private(set) var cachedLayoutFrameCount = 0
    private(set) var rebuiltLayoutFrameCount = 0
    private var bannerPlayback: HUDSourceWatchWidgets.BannerPlayback?
    private var bannerScroll: HUDSourceBannerScroll?
    private var bannerClockTime: Double?
    var widgetBannerSample: HUDSourceWatchWidgets.BannerSample? {
        guard var sample = bannerPlayback?.sample else { return nil }
        sample.contentPosition = bannerScroll.map { Double($0.position) }
        return sample
    }
    var isWidgetBannerDragging: Bool { bannerScroll?.isDragging == true }
    var requiresWidgetFrames: Bool {
        bannerPlayback?.isTweening == true || bannerScroll?.requiresFrames == true
            || (!widgetState.bannerPaused && (widgetState.bannerArtworks?.count ?? 0) > 1)
    }
    /// Drop only the timestamp anchor during a temporary wrapper suspension.
    /// The desktop page, remaining hold and running tween are retained without
    /// counting that wait; real hide/recreation has a separate lifecycle below.
    func resetWidgetBannerClock() { bannerClockTime = nil }
    func resetWidgetBannerForPanelCreation() {
        bannerPlayback = nil; bannerScroll = nil; bannerClockTime = nil
    }
    /// Models real component deactivation rather than a temporary wrapper
    /// cancellation: kill the adjust tween without completion, clear velocity,
    /// and instant-scroll to the clamped actual center. Hold is reset only if
    /// the normal sampled-center callback actually changes the center.
    func deactivateWidgetBanner() throws {
        bannerClockTime = nil
        guard var playback = bannerPlayback, var scroll = bannerScroll else { return }
        playback.beganDrag()
        scroll.onDisable()
        let count = playback.artworks.count
        let normalized = count > 1 ? Float(playback.centerIndex) / Float(count - 1) : 0
        try scroll.setNormalizedPosition(normalized)
        try playback.scrolled(to: Double(scroll.normalizedPosition))
        bannerPlayback = playback; bannerScroll = scroll
    }
    func selectWidgetBanner(index: Int, at time: Double) throws {
        try updateWidgetBanner(at: time); try bannerPlayback?.select(index: index)
    }
    func dragWidgetBanner(to position: Double, at time: Double) throws {
        try updateWidgetBanner(at: time)
        if var scroll = bannerScroll {
            try scroll.setNormalizedPosition(Float(position)); bannerScroll = scroll
            bannerPlayback?.dragged(); try bannerPlayback?.scrolled(to: Double(scroll.normalizedPosition))
        }
    }
    func beginWidgetBannerDrag(at time: Double) throws {
        try updateWidgetBanner(at: time); bannerPlayback?.beganDrag()
    }
    func initializeWidgetBannerPointer(at time: Double, screenPosition: SIMD2<Float>) throws {
        try updateWidgetBanner(at: time)
        try bannerScroll?.initializePotentialDrag(screenPosition: screenPosition)
    }
    func dragWidgetBannerPointer(at time: Double, screenPosition: SIMD2<Float>,
                                 frameDelta: SIMD2<Float>, viewportLocalX: Float) throws -> HUDSourceBannerScroll.DragResult {
        try updateWidgetBanner(at: time)
        guard var scroll = bannerScroll, var playback = bannerPlayback else { return .ignored }
        let result = try scroll.drag(screenPosition: screenPosition, frameDelta: frameDelta,
            viewportLocalX: viewportLocalX, currentCenter: playback.centerIndex)
        if result == .began { playback.beganDrag() }
        if result == .began || result == .dragged {
            playback.dragged(); try playback.scrolled(to: Double(scroll.normalizedPosition))
        }
        bannerScroll = scroll; bannerPlayback = playback
        return result
    }
    func endWidgetBannerPointer(at time: Double, screenPosition: SIMD2<Float>, frameDelta: SIMD2<Float>,
                                screenWidth: Float, panelRectWidth: Float, reduceMotion: Bool) throws {
        try updateWidgetBanner(at: time)
        guard var scroll = bannerScroll, var playback = bannerPlayback else { return }
        let decision = try scroll.endDrag(screenPosition: screenPosition, frameDelta: frameDelta,
            screenWidth: screenWidth, panelRectWidth: panelRectWidth, currentCenter: playback.centerIndex)
        if let decision {
            try playback.snapTo(index: decision.targetIndex)
            if reduceMotion {
                playback.settleTween(); try scroll.setNormalizedPosition(Float(playback.normalizedPosition))
                try playback.scrolled(to: Double(scroll.normalizedPosition))
            }
        }
        bannerScroll = scroll; bannerPlayback = playback
    }
    func cancelWidgetBannerPointer() { bannerScroll?.cancelPointer() }
    private func updateWidgetBanner(at time: Double) throws {
        guard time.isFinite else { throw HUDSourceError.invalid("Nonfinite source widget clock") }
        guard let artworks = widgetState.bannerArtworks, let widgets = document.widgets else {
            bannerPlayback = nil; bannerScroll = nil; bannerClockTime = nil; return
        }
        if bannerPlayback?.artworks != artworks {
            bannerPlayback = try widgets.makeBannerPlayback(artworks: artworks)
            bannerScroll = artworks.isEmpty ? nil : try widgets.makeBannerScroll(pageCount: artworks.count)
            bannerClockTime = nil
        }
        if let previous = bannerClockTime, time >= previous {
            let delta = time - previous
            if var playback = bannerPlayback, var scroll = bannerScroll {
                // Explicit desktop phase order; the original DOTween/Unity/Lua
                // global PlayerLoop order remains unobserved.
                let hadTween = playback.isTweening
                try playback.advanceTween(delta: delta, sampleCenter: false)
                if hadTween { try scroll.setNormalizedPosition(Float(playback.normalizedPosition)) }
                try scroll.lateUpdate(unscaledDelta: Float(delta))
                try playback.scrolled(to: Double(scroll.normalizedPosition))
                try playback.advanceHoldClock(delta: delta, paused: widgetState.bannerPaused)
                bannerScroll = scroll; bannerPlayback = playback
            } else {
                try bannerPlayback?.advance(delta: delta, paused: widgetState.bannerPaused)
            }
        }
        bannerClockTime = time
    }
    private let renderer: HUDSourceMetalRenderer
    private let defaultSelectableTints: [HUDSourceID: SIMD4<Float>]
    private let materials: [HUDSourceID: HUDSourceJSONValue]
    private var sprites: [HUDSourceID: HUDSourceImageGeometry.Sprite] = [:]
    private var sourceSprites: [String: HUDSourceImageGeometry.Sprite] = [:]
    private var textureSizes: [String: SIMD2<Float>] = ["__white": SIMD2(1, 1)]
    private var sourceMeshNames: [HUDSourceID: String] = [:]
    private var registeredDomainMeshes: Set<HUDSourceID> = []
    private var geometryKeys: [HUDSourceID: [Double]] = [:]
    private var geometryContentKeys: [HUDSourceID: String] = [:]
    private struct ImageMeshKey: Equatable {
        let rect: HUDSourceRect
        let pivot: SIMD2<Double>
        let fill: Double?
        let sprite: String?
        let desktopUV: Bool
        let cut: HUDSourceImageGeometry.HalfPlane?
    }
    private struct CachedImageMesh {
        let key: ImageMeshKey
        let mesh: HUDSourceImageMesh
    }
    /// One entry per immutable source component, replaced when its inputs
    /// change. Gyro/hover transforms do not change the local sprite mesh.
    private var imageMeshes: [HUDSourceID: CachedImageMesh] = [:]
    private(set) var reusedImageMeshCount = 0
    private(set) var rebuiltImageMeshCount = 0
    /// The cached local mesh of one image component, in its own rect space
    func imageMeshForVerification(component id: HUDSourceID) -> HUDSourceImageMesh? { imageMeshes[id]?.mesh }
    private var textMeshes: [HUDSourceID: (key: [Double], literal: String, mesh: HUDSourceTextGeometry.Mesh)] = [:]
    private var sourceMaterialVectors: [HUDSourceID: [String: [Float]]] = [:]
    private let buttonIDs: Set<HUDSourceID>
    private let canvasSorting: HUDSourceCanvasSorting
    private struct ClipKey: Hashable {
        let canvas: HUDSourceID
        let masks: [HUDSourceID]
    }
    private struct CachedClipRect { let value: [Float]? }
    private struct NodeAncestry {
        let button: HUDSourceID?
        let softMask: HUDSourceID?
        let acceptsInput: Bool
        let masks: [HUDSourceID]
        let clipKey: ClipKey?
    }
    private let ancestry: [HUDSourceID: NodeAncestry]
    private struct SoftMask {
        let worldToUnit: simd_double4x4
        let textureID: String
        let textureST: [Float]
        let inner: [Float]
        let innerUV: [Float]
        let sliced: Bool
        func apply(to batch: inout HUDSourceMetalRenderer.Batch) {
            batch.uniformOverrides["_WorldToSoftMask"] = HUDSourceWatchFrameBuilder.flatten(
                simd_mul(worldToUnit, HUDSourceGeometry.doubleMatrix(batch.world)))
            batch.uniformOverrides["_SoftMaskTex_ST"] = textureST
            batch.uniformOverrides["_InnerSoftMask"] = inner
            batch.uniformOverrides["_InnerSoftMaskUV"] = innerUV
            batch.uniformOverrides["_SpriteIsSliced"] = [sliced ? 1 : 0]
            batch.textureOverrides["_SoftMaskTex"] = textureID
        }
    }

    init(document: HUDSourceWatchDocument, renderer: HUDSourceMetalRenderer,
         domain: HUDSourceWatchDomain? = nil, includeDomain: Bool = true, includeSourceText: Bool = true,
         additionalAmbientRotationIDs: Set<HUDSourceID> = []) throws {
        self.document = document; self.renderer = renderer; self.includeSourceText = includeSourceText
        sourceLayout = HUDSourceWatchLayout(document: document)
        sceneResolver = HUDSourceScene.IncrementalResolver(scene: document.scene)
        desktopProfileNodeIDs = Set(document.desktopProfileCard?.scene.nodes.map(\.id) ?? [])
        ambientRoots = Set(document.animation.ambient.curves.filter { $0.group == "m_RotationCurves" }.flatMap(\.nodeIDs))
            .union(additionalAmbientRotationIDs)
        let dynamicNodes = Self.subtrees(of: ambientRoots, in: document.scene)
        ambientNodes = dynamicNodes
        pointerRootIDs = ambientRoots.union(sourceLayout.slantRootIDs)
        let pointerNodes = Self.subtrees(of: pointerRootIDs, in: document.scene)
        pointerNodeIDs = pointerNodes
        pointerTraversalIDs = document.scene.traversalIDs.filter { pointerNodes.contains($0) }
        rowPoolNodeIDs = Self.subtrees(of: sourceLayout.slantRootIDs, in: document.scene)
        watchDotNodeIDs = Self.subtrees(of: Set(document.scene.nodes.filter { $0.name == "Watch_Dot" }.map(\.id)), in: document.scene)
        slantIndependentOfAmbient = !document.scene.nodes.contains { node in
            guard let effect = document.component("UIScrollCellSlantEffect", on: node.id) else { return false }
            return dynamicNodes.contains(node.id) || effect["_cells"].array.compactMap(\.targetID).contains { dynamicNodes.contains($0) }
        }
        traversalIDs = document.scene.traversalIDs
        ambientTraversalIDs = document.scene.traversalIDs.filter { dynamicNodes.contains($0) }
        softMaskIDs = document.scene.traversalIDs.filter { document.component("UISoftMask", on: $0) != nil }
        cutNodeIDs = document.scene.traversalIDs.filter { document.component("UIWatchPanelCut", on: $0) != nil }
        defaultSelectableTints = try HUDSourceSelectableColor(document: document).colors(at: 0)
        canvasSorting = HUDSourceCanvasSorting(scene: document.scene, components: document.components)
        sourceSorting = canvasSorting.resolve(panelBase: Int(document.component("Canvas", on: document.scene.rootID)?["m_SortingOrder"].float() ?? 0))
        alphaChannels = traversalIDs.flatMap { id in
            (document.components[id] ?? []).compactMap { component in
                component.kind == "CanvasGroup" && component.enabled
                    ? (node: id, fallback: component["m_Alpha"].float(1)) : nil
            }
        }
        let sourceDomain = try includeDomain ? (domain ?? HUDSourceWatchDomain(resourceRoot: document.root.appendingPathComponent("Domain"))) : nil
        self.domain = sourceDomain
        text = includeSourceText || sourceDomain != nil
            ? try HUDSourceTextGeometry(document: document, additionalComponents: sourceDomain?.components ?? [:],
                additionalLabels: sourceDomain?.labels ?? .null, additionalMaterials: sourceDomain?.materials ?? [:]) : nil
        let metadata = try document.renderMetadata()
        materials = metadata.materials.merging(sourceDomain?.materials ?? [:]) { watch, _ in watch }
        buttonIDs = Set(document.components.compactMap { id, records in
            records.contains(where: { $0.kind == "UIButton" && $0.enabled }) ? id : nil
        })
        var ancestry: [HUDSourceID: NodeAncestry] = [:]
        for id in traversalIDs {
            let parent = document.scene.node(id)?.parentID.flatMap { ancestry[$0] }
            let components = document.components[id] ?? []
            let closestMask = components.first { $0.kind == "UISoftMask" }
            // A disabled closest mask still stops the ancestor search.
            let mask: HUDSourceID?
            if let closestMask { mask = closestMask.enabled ? id : nil }
            else { mask = parent?.softMask }
            var acceptsInput = true, ignoresParent = false
            for group in components where group.kind == "CanvasGroup" && group.enabled {
                acceptsInput = acceptsInput && group["m_BlocksRaycasts"].flag(true) && group["m_Interactable"].flag(true)
                ignoresParent = ignoresParent || group["m_IgnoreParentGroups"].flag()
            }
            if !ignoresParent { acceptsInput = acceptsInput && (parent?.acceptsInput ?? true) }
            var masks = sourceSorting[id]?.startsSortingBoundary == true ? [] : (parent?.masks ?? [])
            if document.component("RectMask2D", on: id) != nil { masks.append(id) }
            let clipKey = masks.isEmpty ? nil : sourceSorting[id]?.nearestCanvasID.map { ClipKey(canvas: $0, masks: masks) }
            ancestry[id] = NodeAncestry(button: buttonIDs.contains(id) ? id : parent?.button,
                softMask: mask, acceptsInput: acceptsInput, masks: masks, clipKey: clipKey)
        }
        self.ancestry = ancestry
        imagePresentationNodeIDs = Set(traversalIDs.filter { id in
            guard !dynamicNodes.contains(id) else { return false }
            let components = document.components[id] ?? []
            // World-dependent text, meshes and soft-mask uniforms retain the
            // complete builder. Plain UI graphics have Canvas-local geometry.
            return components.contains { ["UIImage", "Image", "UIRawImage", "RawImage", "NonDrawingGraphic"].contains($0.kind) && $0.enabled }
                && !components.contains { ["UIText", "MeshFilter", "UISoftMask", "UISoftMaskable"].contains($0.kind) }
        })
        for texture in metadata.textures {
            guard renderer.containsTexture(named: texture.id) else {
                throw HUDSourceError.invalid("Original Sprite mip chain missing from renderer: \(texture.id), \(texture.file)")
            }
        }
        textureSizes = metadata.textureSizes
        sourceSprites = metadata.sourceSprites
        sprites = metadata.sprites
        var domainTextures: [String: HUDSourceJSONValue] = [:]
        for record in sourceDomain?.textures["textures"].array ?? [] {
            guard let id = record["texture_id"].string, renderer.containsTexture(named: id) else {
                throw HUDSourceError.invalid("Original Domain texture mip chain missing")
            }
            var raw = record.object; raw["id"] = .string(id)
            domainTextures[id] = .object(raw)
            textureSizes[id] = SIMD2(Float(record["width"].float()), Float(record["height"].float()))
        }
        for (component, sprite) in sourceDomain?.spriteByComponent ?? [:] {
            guard let id = sprite["texture_id"].string, let texture = domainTextures[id] else {
                throw HUDSourceError.invalid("Unresolved original Domain Sprite texture")
            }
            sprites[component] = try HUDSourceImageGeometry.Sprite(source: sprite, texture: texture)
        }
        sourceMeshNames = renderer.sourceMeshNames
    }

    func build(pose input: HUDSourceWatchPose, worldRoot: simd_double4x4,
               verticalNormalizedPosition: Double = 1,
               desktopNavigation: HUDSourceDesktopNavigationLayout? = nil,
               domainAnimationState: HUDSourceDomainAnimation.State = .init(),
               widgetTime: Double = 0,
               selectableTints: [HUDSourceID: SIMD4<Float>] = [:], forceRebuild: Bool = false) throws -> Frame {
        presentationRevision &+= 1
        let restoringPointer = pointerPresentation != nil
        if restoringPointer {
            // Only these subtrees' local vertex buffers changed. Preserve
            // unrelated image templates and their exact dependency keys.
            for id in pointerTraversalIDs { nodeOutputs.removeValue(forKey: id) }
            pointerPresentation = nil; pointerPresentationRoot = nil
            pointerPresentationNodes.removeAll(keepingCapacity: true)
        }
        if forceRebuild || cachedResourceGeneration != renderer.resourceGeneration {
            cacheGeneration &+= 1
            geometryKeys.removeAll(keepingCapacity: true)
            geometryContentKeys.removeAll(keepingCapacity: true)
        }
        var pose = input
        for (id, properties) in desktopProperties { pose.properties[id, default: [:]].merge(properties) { _, desktop in desktop } }
        try updateWidgetBanner(at: widgetTime)
        var widget = try document.widgets?.apply(to: &pose, state: widgetState, at: widgetTime,
            banner: widgetBannerSample) ?? HUDSourceWatchWidgets.Overrides()
        widget.text.merge(desktopTextOverrides) { _, desktop in desktop }
        for id in desktopHiddenNodes {
            var value = pose.transforms[id] ?? HUDSourceTransformOverride()
            value.active = false; pose.transforms[id] = value
        }
        for (id, image) in desktopImages {
            guard let size = image.displaySize else { continue }
            var value = pose.transforms[id] ?? HUDSourceTransformOverride()
            value.sizeDelta = HUDSourceVector2(size.x, size.y); pose.transforms[id] = value
        }
        // Decorative rotations do not affect intrinsic sizing. The layout
        // writers read transforms, text and scroll inputs; color/material
        // changes still invalidate presentation without repeating sizing.
        // Reference Domain/widget playback keeps its authoritative path.
        var staticTransforms = pose.transforms
        for id in ambientRoots {
            var value = staticTransforms[id] ?? HUDSourceTransformOverride()
            value.localRotation = nil; staticTransforms[id] = value
        }
        let staticProperties = pose.properties
        let canCache = domain == nil && document.widgets == nil
        let reuseLayout = canCache && !forceRebuild
            && cachedStaticTransforms == staticTransforms && cachedLayoutText == widget.text
            && cachedScroll == verticalNormalizedPosition && cachedEntryCount == desktopNavigation?.entryCount
            && cachedLayoutPose != nil && cachedLayoutReport != nil
        let reuseTransform = reuseLayout && cachedRoot == worldRoot
        let reuse = reuseTransform && !restoringPointer && cachedGeneration == cacheGeneration
            && builtTilePlacements == desktopTilePlacements
            && cachedProperties == pose.properties && cachedTints == selectableTints
            && cachedUnboundPaths == pose.unboundPaths && cachedUnregisteredBindings == pose.unregisteredBindings
        let report: HUDSourceWatchLayout.Report
        if reuseLayout {
            var layoutPose = reuseTransform ? cachedLayoutPose! : cachedBeforeSlant!
            for id in ambientRoots { layoutPose.transforms[id]?.localRotation = pose.transforms[id]?.localRotation }
            if !reuseTransform {
                if slantIndependentOfAmbient && cachedBeforeSlantResolved == nil {
                    cachedBeforeSlantResolved = try document.scene.resolve(overrides: cachedBeforeSlant!.transforms)
                }
                try sourceLayout.applySlant(to: &layoutPose, worldRoot: worldRoot,
                    resolvedBeforeSlant: slantIndependentOfAmbient ? cachedBeforeSlantResolved : nil)
            }
            // Layout does not write these fields. Always retain this frame's
            // current alpha, material channels and diagnostics.
            layoutPose.properties = pose.properties
            layoutPose.unboundPaths = pose.unboundPaths
            layoutPose.unregisteredBindings = pose.unregisteredBindings
            cachedLayoutPose = layoutPose
            pose = layoutPose; report = cachedLayoutReport!; cachedLayoutFrameCount += 1
        } else {
            cachedBeforeSlantResolved = nil
            var layout = sourceLayout
            layout.intrinsicSize = { [weak self] id, _ in
                guard let self else { return nil }
                return try? self.text?.preferredSize(on: id, literal: widget.text[id])
            }
            report = try layout.apply(to: &pose, verticalNormalizedPosition: verticalNormalizedPosition,
                worldRoot: worldRoot, desktopNavigation: desktopNavigation, beforeSlant: { [weak self] in self?.cachedBeforeSlant = $0 },
                forceSlantRebuild: forceRebuild)
            cachedLayoutPose = pose; cachedLayoutReport = report; rebuiltLayoutFrameCount += 1
        }
        if reuse, ambientFastPathSupported, let cached = cachedPresentation {
            return try ambientFrame(rotations: pose.transforms, layoutPose: pose, cached: cached, worldRoot: worldRoot)
        }
        var resolved: [HUDSourceID: HUDSourceResolvedNode]
        if reuse {
            resolved = cachedResolved.merging(try ambientResolved(rotations: pose.transforms, layoutPose: pose)) { _, current in current }
        } else {
            resolved = try canCache && !forceRebuild
                ? sceneResolver.resolve(overrides: pose.transforms)
                : document.scene.resolve(overrides: pose.transforms)
            cachedResolved = resolved
        }
        // Tiles away from their slots; the cache keeps the resting resolve.
        let tileMoves = tileTranslations(planeID: report.scroll?.viewportID) { resolved[$0] }
        let tileNodes = HUDSourceDesktopTiles.movedNodes(resolved, by: tileMoves, traversal: traversalIDs)
        resolved.merge(tileNodes) { _, moved in moved }
        ambientGeometry.removeAll(keepingCapacity: true)
        ambientFastPathSupported = canCache && !cutNodeIDs.contains(where: { ambientNodes.contains($0) })
        // CanvasGroup inheritance does not inspect transforms or visibility.
        // Preserve the exact ordered scalar inputs, including inactive groups;
        // pointer/slant movement alone cannot invalidate their products.
        let alphaInputs = canCache ? alphaChannels.map { pose.value("m_Alpha", on: $0.node, fallback: $0.fallback) } : []
        let alpha: [HUDSourceID: Double]
        if canCache && !forceRebuild && cachedAlphaInputs == alphaInputs {
            alpha = cachedAlpha; reusedInheritedAlphaCount += 1
        } else { alpha = document.inheritedAlpha(pose: pose) }
        var batches: [(order: Int, sequence: Int, batch: HUDSourceMetalRenderer.Batch)] = []
        var hits: [(order: Int, sequence: Int, hit: Hit)] = []
        var diagnostics: [String] = []
        var softMasks: [HUDSourceID: SoftMask] = [:]
        for id in softMaskIDs where resolved[id]?.activeInHierarchy == true {
            do { softMasks[id] = try softMask(on: id, resolved: resolved, worldRoot: worldRoot) }
            catch { diagnostics.append("Source soft mask \(document.scene.node(id)?.path ?? id.rawValue): \(error)") }
        }
        guard cutNodeIDs.count == 1, let cut = resolved[cutNodeIDs[0]],
              let watchInverse = HUDSourceGeometry.inverse(simd_mul(worldRoot, cut.worldMatrix)) else {
            throw HUDSourceError.invalid("Unresolved original UIWatchPanelCut world matrix")
        }
        let watchWorldToLocal = Self.flatten(watchInverse)
        // The standalone port has one Watch panel. Keep its authored base as
        // a source reference; registered Canvas writers all receive that same
        // base, independently of their parent Canvas's offset.
        let sorting = sourceSorting
        var canvasInverses: [HUDSourceID: simd_double4x4] = [:]
        var singularCanvases: Set<HUDSourceID> = []
        var clipRects: [ClipKey: CachedClipRect] = [:]
        var rebuiltMasks: [HUDSourceID: [HUDSourceID]] = [:]
        var sequence = 0
        var completedPresentation = false
        defer {
            // Never retain a partially built template after a throwing image
            // or material path. Successful frames keep one output per node.
            if !completedPresentation { nodeOutputs.removeAll(keepingCapacity: true) }
        }
        for id in traversalIDs {
            guard let n = resolved[id], n.activeInHierarchy else { continue }
            let batchStart = batches.count, hitStart = hits.count, diagnosticStart = diagnostics.count
            let sequenceStart = sequence
            var imageKey: ImagePresentationKey?, reusedImageOutput = false
            if forceRebuild {
                rebuiltMasks[id] = sorting[id]?.startsSortingBoundary == true ? [] : (n.node.parentID.flatMap { rebuiltMasks[$0] } ?? [])
                if document.component("RectMask2D", on: id) != nil { rebuiltMasks[id, default: []].append(id) }
            }
            defer {
                if canCache && !ambientNodes.contains(id) && !reuse && !reusedImageOutput {
                    nodeOutputs[id] = NodeOutput(batches: Array(batches[batchStart...]), hits: Array(hits[hitStart...]),
                        diagnostics: Array(diagnostics[diagnosticStart...]), sequenceStart: sequenceStart,
                        sequenceCount: sequence - sequenceStart, imageKey: imageKey)
                }
            }
            if reuse, let output = nodeOutputs[id], output.imageKey == nil, !ambientNodes.contains(id) {
                let offset = sequence - output.sequenceStart
                batches.append(contentsOf: output.batches.map { ($0.order, $0.sequence + offset, $0.batch) })
                hits.append(contentsOf: output.hits.map { ($0.order, $0.sequence + offset, $0.hit) })
                diagnostics.append(contentsOf: output.diagnostics)
                sequence += output.sequenceCount
                continue
            }
            guard let canvasID = sorting[id]?.nearestCanvasID, let canvasNode = resolved[canvasID],
                  !singularCanvases.contains(canvasID) else { continue }
            let canvasWorld = simd_mul(worldRoot, canvasNode.worldMatrix)
            let inverseCanvas: simd_double4x4
            if !forceRebuild, let cached = canvasInverses[canvasID] { inverseCanvas = cached }
            else if let inverse = HUDSourceGeometry.inverse(canvasNode.worldMatrix) {
                inverseCanvas = inverse; canvasInverses[canvasID] = inverse
            } else { singularCanvases.insert(canvasID); continue }
            let toCanvas = simd_mul(inverseCanvas, n.worldMatrix)
            let world = simd_mul(worldRoot, n.worldMatrix)
            let maskIDs = (forceRebuild ? rebuiltMasks[id] : ancestry[id]?.masks) ?? []
            let clip: [Float]?
            if !forceRebuild, let key = ancestry[id]?.clipKey {
                if let cached = clipRects[key] { clip = cached.value; reusedClipRectCount += 1 }
                else {
                    clip = clipRect(maskIDs, resolved: resolved, inverseCanvas: inverseCanvas)
                    clipRects[key] = CachedClipRect(value: clip)
                }
            } else { clip = clipRect(maskIDs, resolved: resolved, inverseCanvas: inverseCanvas) }
            if canCache && imagePresentationNodeIDs.contains(id) {
                let key = ImagePresentationKey(generation: cacheGeneration, rect: n.rect,
                    pivot: pose.transforms[id]?.pivot?.simd ?? n.node.transform.rect?.pivot.simd ?? SIMD2(0.5, 0.5),
                    toCanvas: toCanvas, clip: clip, properties: pose.properties[id],
                    tint: selectableTints[id], alpha: alpha[id] ?? 1)
                imageKey = key
                if !forceRebuild, let output = nodeOutputs[id], output.imageKey == key {
                    let offset = sequence - output.sequenceStart
                    let batchWorld = HUDSourceGeometry.floatMatrix(canvasWorld)
                    for entry in output.batches {
                        var batch = entry.batch
                        batch.world = batchWorld
                        batches.append((entry.order, entry.sequence + offset, batch))
                    }
                    if !output.hits.isEmpty {
                        let hitMasks = maskIDs.compactMap { mask -> (rect: HUDSourceRect, world: simd_double4x4)? in
                            guard let m = resolved[mask], let r = m.rect else { return nil }
                            return (r, simd_mul(worldRoot, m.worldMatrix))
                        }
                        for entry in output.hits {
                            let hit = entry.hit
                            hits.append((entry.order, entry.sequence + offset, Hit(graphicID: hit.graphicID,
                                buttonID: hit.buttonID, rect: hit.rect, world: world, masks: hitMasks)))
                        }
                    }
                    diagnostics.append(contentsOf: output.diagnostics)
                    sequence += output.sequenceCount
                    reusedImageOutput = true; reusedImagePresentationCount += 1
                    continue
                }
            }
            for component in document.components[id] ?? [] where component.enabled {
                if component.kind == "NonDrawingGraphic", let rect = n.rect,
                   component["m_RaycastTarget"].flag(), let buttonID = buttonAncestor(id, forceWalk: forceRebuild), canReceiveInput(id, forceWalk: forceRebuild) {
                    let padding = component["m_RaycastPadding"]
                    let hitRect = HUDSourceRect(origin: rect.origin + SIMD2(padding["x"].float(), padding["y"].float()),
                        size: rect.size - SIMD2(padding["x"].float() + padding["z"].float(), padding["y"].float() + padding["w"].float()))
                    let hitMasks = maskIDs.compactMap { mask -> (rect: HUDSourceRect, world: simd_double4x4)? in
                        guard let m = resolved[mask], let r = m.rect else { return nil }
                        return (r, simd_mul(worldRoot, m.worldMatrix))
                    }
                    hits.append((sorting[id]?.sortingOrder ?? 0, sequence, Hit(graphicID: id, buttonID: buttonID,
                        rect: hitRect, world: world, masks: hitMasks))); sequence += 1
                    continue
                }
                guard ["UIImage", "Image", "UIRawImage", "RawImage", "UIText"].contains(component.kind), let rect = n.rect else { continue }
                let isText = component.kind == "UIText"
                if isText && !includeSourceText { continue }
                let localPositions: [SIMD4<Float>], uv: [SIMD2<Float>], indices: [UInt32]
                var normals: [SIMD3<Float>] = [], uv1: [SIMD2<Float>] = []
                var color = component["m_Color"].color
                var textureID = "__white"
                var materialID = component["m_Material"].targetID
                var key = [rect.origin.x, rect.origin.y, rect.size.x, rect.size.y]
                var contentKey = ""
                if isText {
                    guard let literal = widget.text[id] ?? text?.literal(on: id), !literal.isEmpty else { continue }
                    contentKey = literal
                    let sdfScale = simd_length(SIMD3(world.columns.1.x, world.columns.1.y, world.columns.1.z))
                    do {
                        let mesh = try localText(on: id, rect: rect, sdfScale: sdfScale, literal: literal)
                        localPositions = mesh.positions; uv = mesh.uv; indices = mesh.indices
                        normals = mesh.normals; uv1 = mesh.uv2; color = mesh.color
                        materialID = mesh.materialID; textureID = mesh.atlasID.rawValue
                        key.append(sdfScale)
                    } catch { diagnostics.append("\(n.node.path): \(error)"); continue }
                } else if component.kind == "UIRawImage" || component.kind == "RawImage" {
                    let mesh = try localImage(component: component, sprite: nil, spriteID: nil, rect: rect,
                        pivot: .zero, fill: nil, desktopUV: false, forceRebuild: forceRebuild)
                    localPositions = mesh.positions; uv = mesh.uv; indices = mesh.indices
                    textureID = component["m_Texture"].targetID?.rawValue ?? "__white"
                    if let animation = document.component("UIGraphicAnimation", on: id) {
                        materialID = animation["_material"].targetID ?? materialID
                    }
                } else {
                    let selectedSprite: HUDSourceImageGeometry.Sprite?
                    let spriteID = desktopSprites[id] ?? widget.sprites[component.id]
                    if let spriteID {
                        guard let original = sourceSprites[spriteID] else { throw HUDSourceError.invalid("Explicit widget Sprite missing: " + spriteID) }
                        selectedSprite = original; contentKey = spriteID
                    } else { selectedSprite = sprites[component.id] }
                    if selectedSprite == nil {
                        let dynamicPath = component["imgRefPath"].string ?? ""
                        if component["m_Sprite"].targetID != nil || !dynamicPath.isEmpty {
                            diagnostics.append("Unresolved original UIImage Sprite: \(n.node.path) / \(dynamicPath)")
                            continue
                        }
                    }
                    let fill = pose.value("m_FillAmount", on: id, fallback: component["m_FillAmount"].float(1))
                    let pivot = pose.transforms[id]?.pivot?.simd ?? n.node.transform.rect?.pivot.simd ?? SIMD2(0.5, 0.5)
                    // A proportionally sized desktop logo owns its complete
                    // rectangle; the original sprite's trim must not crop it.
                    let sizedReplacement = desktopImages[id]?.displaySize != nil
                    let cut = desktopCuts[id]
                    let mesh = try localImage(component: component, sprite: sizedReplacement ? nil : selectedSprite,
                        spriteID: sizedReplacement ? nil : spriteID,
                        rect: rect, pivot: pivot, fill: fill, desktopUV: desktopImages[id] != nil, cut: cut, forceRebuild: forceRebuild)
                    localPositions = mesh.positions; indices = mesh.indices; uv = mesh.uv
                    if let replacement = desktopImages[id] {
                        // Preserve the authored sprite mesh and ordering; only
                        // map this user image across its existing local rect.
                        textureID = replacement.texture; contentKey += "desktop:" + replacement.texture
                        textureSizes[textureID] = replacement.size
                    } else { textureID = selectedSprite?.textureID ?? "__white" }
                    key.append(fill)
                    // The registered geometry changes with the cut, as the local mesh does
                    if let cut { key.append(contentsOf: [cut.normal.x, cut.normal.y, cut.offset]) }
                }
                let colorPrefix = isText ? "m_fontColor" : "m_Color"
                for (axis, suffix) in ["r", "g", "b", "a"].enumerated() {
                    let sampled = Float(pose.value(colorPrefix + "." + suffix, on: id, fallback: Double(color[axis])))
                    // Graphic/TMP vertex streams carry Color32, before
                    // CanvasRenderer multiplies inherited CanvasGroup alpha.
                    color[axis] = (min(1, max(0, sampled)) * 255).rounded(.toNearestOrEven) / 255
                }
                // CanvasRenderer tint is independent of Graphic.m_Color and
                // its Animator curves. Apply the authored Normal/Disabled tint
                // even in a static fixture; dynamic states replace that tint.
                if let tint = selectableTints[id] ?? defaultSelectableTints[id] {
                    color *= tint
                }
                color = Self.canvasVertexColor(color, alwaysGamma: document.component("Canvas", on: canvasID)?["m_VertexColorAlwaysGammaSpace"].flag() ?? false)
                color.w *= Float(alpha[id] ?? 1)
                let order = sorting[id]?.sortingOrder ?? 0
                if component["m_RaycastTarget"].flag(), let buttonID = buttonAncestor(id, forceWalk: forceRebuild), canReceiveInput(id, forceWalk: forceRebuild) {
                    let padding = component["m_RaycastPadding"]
                    let hitRect = HUDSourceRect(origin: rect.origin + SIMD2(padding["x"].float(), padding["y"].float()),
                        size: rect.size - SIMD2(padding["x"].float() + padding["z"].float(), padding["y"].float() + padding["w"].float()))
                    let hitMasks = maskIDs.compactMap { mask -> (rect: HUDSourceRect, world: simd_double4x4)? in
                        guard let m = resolved[mask], let r = m.rect else { return nil }
                        return (r, simd_mul(worldRoot, m.worldMatrix))
                    }
                    hits.append((order, sequence, Hit(graphicID: id, buttonID: buttonID, rect: hitRect, world: world, masks: hitMasks)))
                }
                sequence += 1
                guard !indices.isEmpty, color.w > 0 else { continue }
                let baseGeometryKey = key
                key.append(contentsOf: HUDSourceGeometry.matrixElements(toCanvas))
                let meshName = "ui/" + component.id.rawValue
                if geometryKeys[component.id] != key || geometryContentKeys[component.id] != contentKey {
                    let positions = localPositions.map { p -> SIMD4<Float> in
                        let result = simd_mul(toCanvas, SIMD4<Double>(Double(p.x), Double(p.y), Double(p.z), Double(p.w)))
                        return SIMD4(Float(result.x), Float(result.y), Float(result.z), Float(result.w))
                    }
                    let normalMatrix = simd_double3x3(columns: (SIMD3(toCanvas.columns.0.x, toCanvas.columns.0.y, toCanvas.columns.0.z),
                        SIMD3(toCanvas.columns.1.x, toCanvas.columns.1.y, toCanvas.columns.1.z), SIMD3(toCanvas.columns.2.x, toCanvas.columns.2.y, toCanvas.columns.2.z))).inverse.transpose
                    let bakedNormals = normals.map { normal -> SIMD3<Float> in
                        let value = simd_normalize(simd_mul(normalMatrix, SIMD3<Double>(Double(normal.x), Double(normal.y), Double(normal.z))))
                        return SIMD3(Float(value.x), Float(value.y), Float(value.z))
                    }
                    try renderer.registerGeometry(named: meshName, positions: positions, uv: uv, indices: indices, normals: bakedNormals, uv1: uv1)
                    geometryKeys[component.id] = key
                    geometryContentKeys[component.id] = contentKey
                }
                let baseMaterial = desktopNormalMaterialNodes.contains(id) ? "__ui_default" : (materialID?.rawValue ?? "__ui_default")
                let maskable = document.component("UISoftMaskable", on: id) != nil
                let softMaskID = maskable ? nearestSoftMask(id, forceWalk: forceRebuild) : nil
                let sourceSoftMask = softMaskID.flatMap { softMasks[$0] }
                if softMaskID != nil && sourceSoftMask == nil {
                    diagnostics.append("Unresolved original soft mask: " + n.node.path); continue
                }
                let material: String
                if let key = renderer.materialKey(named: baseMaterial, clipRect: clip != nil, alphaClip: false,
                    softMask: sourceSoftMask != nil) { material = key }
                else { diagnostics.append("Unresolved original material clipping variant: \(n.node.path)"); continue }
                if let style = desktopGraphicStyles[id] {
                    if let tint = style.tint { color.x = tint.x; color.y = tint.y; color.z = tint.z }
                    color.w *= style.opacity
                }
                var batch = HUDSourceMetalRenderer.Batch(mesh: meshName, material: material,
                    world: HUDSourceGeometry.floatMatrix(canvasWorld), color: color, textureOverrides: ["_MainTex": textureID])
                batch.sourceNodeID = id.rawValue
                batch.appliesDesktopAccent = !desktopProfileNodeIDs.contains(id)
                if let size = textureSizes[textureID] { batch.uniformOverrides["mainTexTexelSize"] = [1 / size.x, 1 / size.y, size.x, size.y] }
                if let clip {
                    batch.uniformOverrides["clipRect"] = clip
                    batch.uniformOverrides.merge(HUDSourceRectClipping.uniforms(graphicID: id, maskIDs: maskIDs,
                        components: document.components)) { _, value in value }
                }
                applyMaterialProperties(pose, on: id, materialID: materialID, to: &batch)
                if let animation = document.component("UIGraphicAnimation", on: id) {
                    let sx = pose.value("_scale.x", on: id, fallback: animation["_scale"]["x"].float(1))
                    let sy = pose.value("_scale.y", on: id, fallback: animation["_scale"]["y"].float(1))
                    // UIGraphicAnimation.LateTick writes its cloned material,
                    // never the transform. Approximately(scale,0) uses Unity's
                    // subnormal-zero threshold for this particular comparison.
                    let zero = Double(Float.leastNonzeroMagnitude) * 8
                    let ix = abs(sx) < zero ? 0 : 1 / sx, iy = abs(sy) < zero ? 0 : 1 / sy
                    batch.uniformOverrides["_VFXMainTex_ST"] = [Float(ix), Float(iy), Float((1 - ix) * 0.5), Float((1 - iy) * 0.5)]
                    batch.uniformOverrides["_TintColorAlpha"] = [Float(pose.value("_alpha", on: id, fallback: animation["_alpha"].float()))]
                }
                // Native material refresh copies the base properties first,
                // then writes the six active soft-mask parameters.
                sourceSoftMask?.apply(to: &batch)
                if canCache && pointerNodeIDs.contains(id) && !isText {
                    pointerGeometryByMesh[meshName] = AmbientGeometry(componentID: component.id, nodeID: id,
                        canvasID: canvasID, mesh: meshName, positions: localPositions, uv: uv,
                        normals: normals, uv1: uv1, indices: indices, baseKey: baseGeometryKey, contentKey: contentKey)
                }
                if canCache && ambientNodes.contains(id) {
                    if isText || !maskIDs.isEmpty || sourceSoftMask != nil {
                        ambientFastPathSupported = false
                    } else {
                        ambientGeometry.append(AmbientGeometry(componentID: component.id, nodeID: id,
                            canvasID: canvasID, mesh: meshName, positions: localPositions, uv: uv,
                            normals: normals, uv1: uv1, indices: indices, baseKey: baseGeometryKey, contentKey: contentKey))
                    }
                }
                batches.append((order, sequence, batch))
            }
            if let mesh = document.component("MeshFilter", on: id), let sourceID = mesh["m_Mesh"].targetID,
               let meshName = sourceMeshNames[sourceID], let render = document.component("MeshRenderer", on: id) {
                for material in render["m_Materials"].array {
                    guard let materialID = material.targetID, materials[materialID]?["name"].string != nil else { continue }
                    var batch = HUDSourceMetalRenderer.Batch(mesh: meshName, material: materialID.rawValue, world: HUDSourceGeometry.floatMatrix(world), color: SIMD4(repeating: 1))
                    if let style = desktopGraphicStyles[id] {
                        if let tint = style.tint { batch.color.x = tint.x; batch.color.y = tint.y; batch.color.z = tint.z }
                        batch.color.w *= style.opacity
                    }
                    batch.sourceNodeID = id.rawValue
                    batch.appliesDesktopAccent = !desktopProfileNodeIDs.contains(id)
                    batch.uniformOverrides["_WatchWorldToLocalMatrix"] = watchWorldToLocal
                    applyMaterialProperties(pose, on: id, materialID: materialID, to: &batch)
                    let sourceOrder = HUDSourceWatchDomain.rendererSortingOrder(renderer: .object(render.data),
                        ownComponents: document.components[id] ?? [])
                    batches.append((sourceOrder, sequence, batch)); sequence += 1
                }
            }
        }
        // Watch's serialized Region01/02/Spaceship placement is retained.
        // The generic RegionMap rotation tween is not called by Watch; its
        // -90 degree target must not be stacked onto this authored placement.
        if let domain {
        guard let placement = document.scene.nodes.first(where: {
            $0.path.hasSuffix("/Map/RegionRoot/RegionMask/MoveRoot/" + domain.domainName)
        }), let region = resolved[placement.id] else {
            throw HUDSourceError.invalid("Unresolved original Domain placement")
        }
        if region.activeInHierarchy {
            let source = try domain.frame(domainWorld: simd_mul(worldRoot, region.worldMatrix), parentRect: region.rect,
                animationState: domainAnimationState)
            diagnostics.append("Domain selection: " + source.selectionPolicy)
            diagnostics.append(contentsOf: source.limitations)
            for instance in source.meshes {
                let mesh = instance.mesh, name = "domain/" + mesh.id.rawValue
                if registeredDomainMeshes.insert(mesh.id).inserted {
                    let positions = mesh.positions.map { SIMD4<Float>(Float($0[0]), Float($0[1]), Float($0[2]), 1) }
                    let uv = mesh.uv0.isEmpty ? Array(repeating: SIMD2<Float>(repeating: 0), count: positions.count)
                        : mesh.uv0.map { SIMD2<Float>(Float($0[0]), Float($0[1])) }
                    let normals = try mesh.normalVectors()
                    let uv1 = mesh.uv1.map { SIMD2<Float>(Float($0[0]), Float($0[1])) }
                    let colors = mesh.colors.map { SIMD4<Float>(Float($0[0]), Float($0[1]), Float($0[2]), Float($0[3])) }
                    try renderer.registerGeometry(named: name, positions: positions, uv: uv, colors: colors,
                        indices: mesh.indices, normals: normals, uv1: uv1)
                }
                for (slot, materialID) in instance.materialIDs.enumerated() {
                    guard let materialID, !mesh.submeshes.isEmpty else { continue }
                    // Unity repeats the final submesh for surplus material
                    // slots. Exported indices already include baseVertex.
                    let submesh = mesh.submeshes[min(slot, mesh.submeshes.count - 1)]
                    guard mesh.index_format == 0 || mesh.index_format == 1 else {
                        throw HUDSourceError.invalid("Unknown source mesh index format")
                    }
                    let first = Int(submesh["firstByte"].float()) / (mesh.index_format == 1 ? 4 : 2)
                    let count = Int(submesh["indexCount"].float())
                    guard Int(submesh["topology"].float()) == 0, first >= 0, count > 0,
                          first + count <= mesh.indices.count else {
                        throw HUDSourceError.invalid("Unsupported original Domain submesh")
                    }
                    var batch = HUDSourceMetalRenderer.Batch(mesh: name, material: materialID.rawValue,
                        world: HUDSourceGeometry.floatMatrix(instance.worldMatrix), color: SIMD4(repeating: 1),
                        textureOverrides: instance.sourceTextureOverrides, indexRange: first..<(first + count))
                    batch.sourceNodeID = instance.nodeID.rawValue
                    for (uniform, value) in instance.sourceUniformOverrides {
                        if let number = value.number { batch.uniformOverrides[uniform] = [Float(number)] }
                    }
                    // The installed Legacy Renderer handler writes plain
                    // material.* channels into its renderer-wide property
                    // block. Every submesh/material slot reads that override;
                    // the original Material assets remain unchanged.
                    applyMaterialProperties(source.animationPose, on: instance.nodeID,
                        materialID: materialID, to: &batch)
                    batch.uniformOverrides["_WatchWorldToLocalMatrix"] = watchWorldToLocal
                    batches.append((instance.sourceRuntimeSortingOrder, sequence, batch)); sequence += 1
                }
            }
            let regionMaskID = nearestSoftMask(placement.id)
            for (order, batch) in try domainUIBatches(source, watchWorldToLocal: watchWorldToLocal,
                softMask: regionMaskID.flatMap { softMasks[$0] }, expectsSoftMask: regionMaskID != nil,
                diagnostics: &diagnostics) {
                batches.append((order, sequence, batch)); sequence += 1
            }
        }
        }
        batches.sort { $0.order == $1.order ? $0.sequence < $1.sequence : $0.order < $1.order }
        hits.sort { $0.order == $1.order ? $0.sequence < $1.sequence : $0.order < $1.order }
        func node(_ entry: (order: Int, sequence: Int, batch: HUDSourceMetalRenderer.Batch)) -> HUDSourceID? {
            entry.batch.sourceNodeID.map { HUDSourceID(rawValue: $0) }
        }
        // Watch_Dot shares canvas_watch's sorting order and comes after it, so its + marks would paint over the
        // profile card canvas_watch holds: the card moves to just after them
        if !desktopProfileNodeIDs.isEmpty {
            batches = HUDSourceDesktopTiles.raising(batches, isRaised: { node($0).map(desktopProfileNodeIDs.contains) ?? false },
                                                    inGroup: { node($0).map(watchDotNodeIDs.contains) ?? false })
        }
        if !raisedNodeIDs.isEmpty {
            batches = HUDSourceDesktopTiles.raising(batches, isRaised: { node($0).map(raisedNodeIDs.contains) ?? false },
                                                    inGroup: { node($0).map(rowPoolNodeIDs.contains) ?? false })
        }
        if !tileMoves.isEmpty {
            for index in hits.indices {
                guard let translation = tileMoves[hits[index].hit.buttonID] else { continue }
                hits[index].hit.restWorld = HUDSourceDesktopTiles.restWorld(hits[index].hit.world,
                    translation: translation, worldRoot: worldRoot)
            }
        }
        if canCache {
            cachedStaticTransforms = staticTransforms; cachedProperties = staticProperties
            cachedLayoutText = widget.text
            cachedUnboundPaths = input.unboundPaths; cachedUnregisteredBindings = input.unregisteredBindings
            cachedTints = selectableTints; cachedRoot = worldRoot; cachedScroll = verticalNormalizedPosition
            cachedEntryCount = desktopNavigation?.entryCount; cachedGeneration = cacheGeneration; cachedAlpha = alpha
            cachedAlphaInputs = alphaInputs
            builtTilePlacements = desktopTilePlacements; builtTileNodes = tileNodes
        }
        var frame = Frame(resolved: resolved, batches: batches.map(\.batch), hits: hits.map(\.hit), layoutReport: report,
            diagnostics: diagnostics + pose.unboundPaths.sorted().map { "Unbound source curve: " + $0 }
                + pose.unregisteredBindings.sorted().map { "Ignored unregistered native animation binding: " + $0 }, inheritedAlpha: alpha)
        frame.tileTranslations = tileMoves
        if frame.hits.contains(where: { ambientNodes.contains($0.graphicID) }) { ambientFastPathSupported = false }
        if canCache {
            cachedPresentation = frame
            ambientBatchIndices = frame.batches.indices.filter { index in
                frame.batches[index].sourceNodeID.map { ambientNodes.contains(HUDSourceID(rawValue: $0)) } ?? false
            }
            preparePointerPresentation(frame, pose: pose)
        }
        cachedResourceGeneration = renderer.resourceGeneration
        completedPresentation = true
        return frame
    }

    private func preparePointerPresentation(_ frame: Frame, pose: HUDSourceWatchPose) {
        pointerFastPathSupported = slantIndependentOfAmbient && cachedBeforeSlant != nil
        pointerLayoutPose = cachedBeforeSlant
        // Layout reuse excludes ambient rotations from its dependency key.
        // Seed the current full frame's rotations, including nil when ambient
        // was just disabled, without modifying the full layout oracle.
        for id in ambientRoots { pointerLayoutPose?.transforms[id]?.localRotation = pose.transforms[id]?.localRotation }
        pointerGeometry.removeAll(keepingCapacity: true)
        pointerBatches.removeAll(keepingCapacity: true)
        var retainedMeshes: Set<String> = []
        for batch in frame.batches {
            guard let raw = batch.sourceNodeID else { pointerFastPathSupported = false; return }
            let id = HUDSourceID(rawValue: raw)
            if batch.mesh.hasPrefix("ui/") {
                guard document.component("UIText", on: id) == nil,
                      !(pose.properties[id]?.keys.contains { $0.hasPrefix("material.clipRect") } ?? false),
                      let canvas = sourceSorting[id]?.nearestCanvasID else { pointerFastPathSupported = false; return }
                if pointerNodeIDs.contains(id), retainedMeshes.insert(batch.mesh).inserted {
                    guard let geometry = pointerGeometryByMesh[batch.mesh] else { pointerFastPathSupported = false; return }
                    pointerGeometry.append(geometry)
                }
                pointerBatches.append(PointerBatch(nodeID: id, canvasID: canvas, masks: ancestry[id]?.masks ?? [],
                    softMaskID: document.component("UISoftMaskable", on: id) == nil ? nil : nearestSoftMask(id)))
            } else {
                guard document.component("MeshFilter", on: id) != nil,
                      !(pose.properties[id]?.keys.contains { $0.hasPrefix("material._WatchWorldToLocalMatrix") } ?? false) else {
                    pointerFastPathSupported = false; return
                }
                pointerBatches.append(PointerBatch(nodeID: id, canvasID: nil, masks: [], softMaskID: nil))
            }
        }
    }

    /// Advance the unchanged desktop presentation using only the exact source
    /// rotations. The caller's revision binds this request to its last complete
    /// pose; source/resource/layout changes always return to build(pose:).
    func buildSettledAmbient(_ ambient: HUDSourceWatchPose, expectedRevision: UInt64,
                             worldRoot: simd_double4x4, canvasResolution: SIMD2<Double>,
                             verticalNormalizedPosition: Double = 1,
                             desktopNavigation: HUDSourceDesktopNavigationLayout? = nil,
                             selectableTints: [HUDSourceID: SIMD4<Float>] = [:]) throws -> Frame? {
        guard presentationRevision == expectedRevision, domain == nil, document.widgets == nil,
              cachedGeneration == cacheGeneration, cachedResourceGeneration == renderer.resourceGeneration,
              ambientFastPathSupported, pointerPresentation == nil, cachedRoot == worldRoot,
              builtTilePlacements == desktopTilePlacements,
              cachedScroll == verticalNormalizedPosition, cachedEntryCount == desktopNavigation?.entryCount,
              cachedTints == selectableTints, let layoutPose = cachedLayoutPose, let cached = cachedPresentation,
              layoutPose.transforms[document.scene.rootID]?.sizeDelta?.simd == canvasResolution,
              ambient.properties.isEmpty, ambient.unboundPaths.isEmpty, ambient.unregisteredBindings.isEmpty,
              ambient.transforms.count == ambientRoots.count,
              ambient.transforms.allSatisfy({ id, value in
                  guard ambientRoots.contains(id), let rotation = value.localRotation else { return false }
                  return value == HUDSourceTransformOverride(localRotation: rotation)
              }) else { return nil }
        let frame = try ambientFrame(rotations: ambient.transforms, layoutPose: layoutPose, cached: cached, worldRoot: worldRoot)
        cachedLayoutFrameCount += 1; directAmbientFrameCount += 1
        return frame
    }

    /// Reuses one settled desktop presentation while the pointer moves. The
    /// only scene writers permitted here are the original slant effect and
    /// decorative rotations. A nil ambient sample keeps its seeded rotations
    /// fixed for ambient-off mode; it never starts another animation clock.
    func buildSettledMotion(_ ambient: HUDSourceWatchPose?, expectedRevision: UInt64,
                            worldRoot: simd_double4x4, canvasResolution: SIMD2<Double>,
                            verticalNormalizedPosition: Double = 1,
                            desktopNavigation: HUDSourceDesktopNavigationLayout? = nil,
                            selectableTints: [HUDSourceID: SIMD4<Float>] = [:]) throws -> Frame? {
        guard presentationRevision == expectedRevision, domain == nil, document.widgets == nil,
              cachedGeneration == cacheGeneration, cachedResourceGeneration == renderer.resourceGeneration,
              pointerFastPathSupported, cachedScroll == verticalNormalizedPosition,
              cachedEntryCount == desktopNavigation?.entryCount, cachedTints == selectableTints,
              let cached = cachedPresentation, var pose = pointerLayoutPose,
              pose.transforms[document.scene.rootID]?.sizeDelta?.simd == canvasResolution,
              pointerBatches.count == cached.batches.count else { return nil }
        if let ambient {
            guard ambient.properties.isEmpty, ambient.unboundPaths.isEmpty, ambient.unregisteredBindings.isEmpty,
                  ambient.transforms.count == ambientRoots.count,
                  ambient.transforms.allSatisfy({ id, value in
                      guard ambientRoots.contains(id), let rotation = value.localRotation else { return false }
                      return value == HUDSourceTransformOverride(localRotation: rotation)
                  }) else { return nil }
        }
        // Moved tiles key the latest pointer frame as the root does.
        if pointerPresentationRoot == worldRoot, pointerPresentationPlacements == desktopTilePlacements,
           let latest = pointerPresentation {
            if let ambient, ambientFastPathSupported {
                let frame = try ambientFrame(rotations: ambient.transforms, layoutPose: pose, cached: latest,
                    worldRoot: worldRoot, stationaryDelta: pointerPresentationNodes)
                pointerPresentation = frame; pointerPresentationHasAmbient = true
                directAmbientFrameCount += 1; cachedLayoutFrameCount += 1
                return frame
            }
            if ambient == nil && !pointerPresentationHasAmbient { return latest }
        } else if pointerPresentation == nil, let ambient, cachedRoot == worldRoot,
                  let frame = try buildSettledAmbient(ambient, expectedRevision: expectedRevision, worldRoot: worldRoot,
                      canvasResolution: canvasResolution, verticalNormalizedPosition: verticalNormalizedPosition,
                      desktopNavigation: desktopNavigation, selectableTints: selectableTints) { return frame }
        if let ambient {
            for id in ambientRoots { pose.transforms[id]?.localRotation = ambient.transforms[id]?.localRotation }
        }
        if cachedBeforeSlantResolved == nil {
            cachedBeforeSlantResolved = try document.scene.resolve(overrides: cachedBeforeSlant!.transforms)
        }
        // Source slant uses world axes. Keep the original inverses/products,
        // including their rounding, rather than cancelling the root matrix.
        try sourceLayout.applySlant(to: &pose, worldRoot: worldRoot, resolvedBeforeSlant: cachedBeforeSlantResolved)
        var tileTranslations: [HUDSourceID: SIMD3<Double>] = [:]
        guard let changed = try pointerResolved(pose: pose, tileTranslations: &tileTranslations) else { return nil }
        func node(_ id: HUDSourceID) -> HUDSourceResolvedNode? { changed[id] ?? cachedResolved[id] }
        var softMasks: [HUDSourceID: SoftMask] = [:]
        for id in softMaskIDs where node(id)?.activeInHierarchy == true {
            guard let mask = try? softMask(on: id, worldRoot: worldRoot, nodeAt: node) else { return nil }
            softMasks[id] = mask
        }
        guard cutNodeIDs.count == 1, let cut = node(cutNodeIDs[0]),
              let watchInverse = HUDSourceGeometry.inverse(simd_mul(worldRoot, cut.worldMatrix)) else { return nil }
        let watchWorldToLocal = Self.flatten(watchInverse)
        var batches = cached.batches
        var inverseCanvases: [HUDSourceID: simd_double4x4] = [:]
        var clips: [ClipKey: CachedClipRect] = [:]
        for index in batches.indices {
            let info = pointerBatches[index]
            guard let graphic = node(info.nodeID) else { return nil }
            if let canvasID = info.canvasID {
                guard let canvas = node(canvasID) else { return nil }
                batches[index].world = HUDSourceGeometry.floatMatrix(simd_mul(worldRoot, canvas.worldMatrix))
                if !info.masks.isEmpty {
                    let key = ClipKey(canvas: canvasID, masks: info.masks)
                    let clip: [Float]?
                    if let cached = clips[key] { clip = cached.value }
                    else {
                        let inverse: simd_double4x4
                        if let cached = inverseCanvases[canvasID] { inverse = cached }
                        else {
                            guard let value = HUDSourceGeometry.inverse(canvas.worldMatrix) else { return nil }
                            inverse = value; inverseCanvases[canvasID] = value
                        }
                        clip = clipRect(info.masks, inverseCanvas: inverse, nodeAt: node)
                        clips[key] = CachedClipRect(value: clip)
                    }
                    // Material variant selection must remain identical. An
                    // unsupported mask transition takes the complete builder.
                    guard (clip != nil) == (batches[index].uniformOverrides["clipRect"] != nil) else { return nil }
                    if let clip { batches[index].uniformOverrides["clipRect"] = clip }
                }
                if let maskID = info.softMaskID {
                    guard let mask = softMasks[maskID] else { return nil }
                    mask.apply(to: &batches[index])
                }
            } else {
                batches[index].world = HUDSourceGeometry.floatMatrix(simd_mul(worldRoot, graphic.worldMatrix))
                batches[index].uniformOverrides["_WatchWorldToLocalMatrix"] = watchWorldToLocal
            }
        }
        var hits: [Hit] = []
        hits.reserveCapacity(cached.hits.count)
        for hit in cached.hits {
            guard let graphic = node(hit.graphicID) else { return nil }
            let masks = (ancestry[hit.graphicID]?.masks ?? []).compactMap { id -> (rect: HUDSourceRect, world: simd_double4x4)? in
                guard let mask = node(id), let rect = mask.rect else { return nil }
                return (rect, simd_mul(worldRoot, mask.worldMatrix))
            }
            let world = simd_mul(worldRoot, graphic.worldMatrix)
            hits.append(Hit(graphicID: hit.graphicID, buttonID: hit.buttonID, rect: hit.rect, world: world, masks: masks,
                restWorld: tileTranslations[hit.buttonID].map {
                    HUDSourceDesktopTiles.restWorld(world, translation: $0, worldRoot: worldRoot)
                }))
        }
        try updateMovingGeometry(pointerGeometry, nodeAt: node)
        cachedResourceGeneration = renderer.resourceGeneration
        // Pointer motion changes hit geometry, unlike the idle ambient packet.
        presentationRevision &+= 1
        directPointerFrameCount += 1; cachedLayoutFrameCount += 1
        var frame = Frame(resolved: cachedResolved, batches: batches, hits: hits, layoutReport: cached.layoutReport,
            diagnostics: cached.diagnostics, inheritedAlpha: cached.inheritedAlpha, resolvedMotion: changed,
            batchStructureToken: cached.batchStructureToken)
        frame.tileTranslations = tileTranslations
        pointerPresentation = frame; pointerPresentationRoot = worldRoot
        pointerPresentationPlacements = desktopTilePlacements
        pointerPresentationNodes = changed; pointerPresentationHasAmbient = ambient != nil
        return frame
    }

    /// Arrange on HUD: each placed tile's translation from its slot, given its
    /// resting node, in the list viewport's plane (`planeID`).
    private func tileTranslations(planeID: HUDSourceID?,
                                  nodeAt node: (HUDSourceID) -> HUDSourceResolvedNode?) -> [HUDSourceID: SIMD3<Double>] {
        guard !desktopTilePlacements.isEmpty, let planeID, let plane = node(planeID) else { return [:] }
        var result: [HUDSourceID: SIMD3<Double>] = [:]
        for id in desktopTilePlacements.keys {
            if let button = node(id), let translation = tileTranslation(id, resting: button, plane: plane) { result[id] = translation }
        }
        return result
    }
    private func tileTranslation(_ id: HUDSourceID, resting button: HUDSourceResolvedNode,
                                 plane: HUDSourceResolvedNode) -> SIMD3<Double>? {
        guard let placement = desktopTilePlacements[id], button.activeInHierarchy, let rect = button.rect else { return nil }
        return HUDSourceDesktopTiles.translation(placement, world: button.worldMatrix, rect: rect, plane: plane.worldMatrix)
    }

    /// Every node a tile placement moves is under a right-hand row (a slant
    /// root), so it is re-resolved here; its children follow their parent.
    private func pointerResolved(pose: HUDSourceWatchPose,
                                 tileTranslations: inout [HUDSourceID: SIMD3<Double>]) throws -> [HUDSourceID: HUDSourceResolvedNode]? {
        var changed: [HUDSourceID: HUDSourceResolvedNode] = [:]
        changed.reserveCapacity(pointerTraversalIDs.count)
        let plane = desktopTilePlacements.isEmpty ? nil
            : cachedLayoutReport?.scroll.flatMap { cachedResolved[$0.viewportID] }
        for id in pointerTraversalIDs {
            guard let previous = cachedResolved[id] else { return nil }
            let parent = previous.node.parentID.flatMap { changed[$0] ?? cachedResolved[$0] }
            var next: HUDSourceResolvedNode
            if pointerRootIDs.contains(id) {
                next = try HUDSourceScene.resolveNode(previous.node, override: pose.transforms[id],
                    parentRect: parent?.rect, parentWorld: parent?.worldMatrix ?? matrix_identity_double4x4,
                    parentActive: parent?.activeInHierarchy ?? true)
                guard next.rect == previous.rect, next.activeInHierarchy == previous.activeInHierarchy else { return nil }
            } else {
                let world = (parent?.worldMatrix ?? matrix_identity_double4x4) * previous.localMatrix
                guard HUDSourceGeometry.isFinite(world) else { return nil }
                next = HUDSourceResolvedNode(node: previous.node, localMatrix: previous.localMatrix,
                    worldMatrix: world, rect: previous.rect, activeInHierarchy: previous.activeInHierarchy)
            }
            if let plane, let translation = tileTranslation(id, resting: next, plane: plane) {
                next = HUDSourceDesktopTiles.translated(next, by: translation)
                tileTranslations[id] = translation
            }
            changed[id] = next
        }
        return changed
    }

    private func ambientResolved(rotations: [HUDSourceID: HUDSourceTransformOverride],
                                 layoutPose: HUDSourceWatchPose,
                                 stationaryDelta: [HUDSourceID: HUDSourceResolvedNode] = [:]) throws -> [HUDSourceID: HUDSourceResolvedNode] {
        var changed: [HUDSourceID: HUDSourceResolvedNode] = [:]
        changed.reserveCapacity(ambientTraversalIDs.count)
        for id in ambientTraversalIDs {
            guard let previous = stationaryDelta[id] ?? cachedResolved[id] else { continue }
            let local: simd_double4x4
            if ambientRoots.contains(id) {
                let translation = previous.localMatrix.columns.3
                let rotation = try (rotations[id]?.localRotation ?? previous.node.transform.localRotation).matrix()
                let scale = (layoutPose.transforms[id]?.localScale ?? previous.node.transform.localScale).simd
                local = HUDSourceGeometry.translation(SIMD3(translation.x, translation.y, translation.z))
                    * rotation * HUDSourceGeometry.scale(scale)
            } else { local = previous.localMatrix }
            let parent = previous.node.parentID.flatMap { changed[$0]?.worldMatrix ?? stationaryDelta[$0]?.worldMatrix ?? cachedResolved[$0]?.worldMatrix }
                ?? matrix_identity_double4x4
            changed[id] = HUDSourceResolvedNode(node: previous.node, localMatrix: local,
                worldMatrix: parent * local, rect: previous.rect, activeInHierarchy: previous.activeInHierarchy)
        }
        return changed
    }

    private func ambientFrame(rotations: [HUDSourceID: HUDSourceTransformOverride], layoutPose: HUDSourceWatchPose,
                              cached: Frame, worldRoot: simd_double4x4,
                              stationaryDelta: [HUDSourceID: HUDSourceResolvedNode] = [:]) throws -> Frame {
        // A complete frame's moved tiles stay where it drew them.
        let stationaryDelta = stationaryDelta.isEmpty ? builtTileNodes : stationaryDelta
        let changed = try ambientResolved(rotations: rotations, layoutPose: layoutPose, stationaryDelta: stationaryDelta)
        func node(_ id: HUDSourceID) -> HUDSourceResolvedNode? { changed[id] ?? stationaryDelta[id] ?? cachedResolved[id] }
        var batches = cached.batches
        try updateMovingGeometry(ambientGeometry, nodeAt: node)
        for index in ambientBatchIndices {
            guard let raw = batches[index].sourceNodeID else { continue }
            let id = HUDSourceID(rawValue: raw)
            guard let graphic = node(id) else { continue }
            if let canvasID = sourceSorting[id]?.nearestCanvasID, batches[index].mesh.hasPrefix("ui/"),
               let canvas = node(canvasID) {
                batches[index].world = HUDSourceGeometry.floatMatrix(worldRoot * canvas.worldMatrix)
            } else { batches[index].world = HUDSourceGeometry.floatMatrix(worldRoot * graphic.worldMatrix) }
        }
        cachedResourceGeneration = renderer.resourceGeneration
        fastAmbientFrameCount += 1
        var frame = Frame(resolved: cachedResolved, batches: batches, hits: cached.hits, layoutReport: cached.layoutReport,
            diagnostics: cached.diagnostics, inheritedAlpha: cached.inheritedAlpha, resolvedDelta: changed,
            resolvedMotion: stationaryDelta, batchStructureToken: cached.batchStructureToken)
        frame.tileTranslations = cached.tileTranslations
        return frame
    }

    private func updateMovingGeometry(_ geometries: [AmbientGeometry],
                                      nodeAt node: (HUDSourceID) -> HUDSourceResolvedNode?) throws {
        for geometry in geometries {
            guard let graphic = node(geometry.nodeID), let canvas = node(geometry.canvasID),
                  let inverse = HUDSourceGeometry.inverse(canvas.worldMatrix) else {
                throw HUDSourceError.invalid("Missing cached ambient Canvas")
            }
            let toCanvas = inverse * graphic.worldMatrix
            let key = geometry.baseKey + HUDSourceGeometry.matrixElements(toCanvas)
            if geometryKeys[geometry.componentID] != key || geometryContentKeys[geometry.componentID] != geometry.contentKey {
                let positions = geometry.positions.map { p -> SIMD4<Float> in
                    let value = toCanvas * SIMD4<Double>(Double(p.x), Double(p.y), Double(p.z), Double(p.w))
                    return SIMD4(Float(value.x), Float(value.y), Float(value.z), Float(value.w))
                }
                var normals: [SIMD3<Float>] = []
                if !geometry.normals.isEmpty {
                    let normalMatrix = simd_double3x3(columns: (SIMD3(toCanvas.columns.0.x, toCanvas.columns.0.y, toCanvas.columns.0.z),
                        SIMD3(toCanvas.columns.1.x, toCanvas.columns.1.y, toCanvas.columns.1.z),
                        SIMD3(toCanvas.columns.2.x, toCanvas.columns.2.y, toCanvas.columns.2.z))).inverse.transpose
                    normals = geometry.normals.map { p -> SIMD3<Float> in
                        let value = simd_normalize(normalMatrix * SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)))
                        return SIMD3(Float(value.x), Float(value.y), Float(value.z))
                    }
                }
                try renderer.registerGeometry(named: geometry.mesh, positions: positions, uv: geometry.uv,
                    indices: geometry.indices, normals: normals, uv1: geometry.uv1)
                geometryKeys[geometry.componentID] = key
                geometryContentKeys[geometry.componentID] = geometry.contentKey
            }
        }
    }

    private func domainUIBatches(_ frame: HUDSourceWatchDomain.Frame, watchWorldToLocal: [Float],
                                 softMask: SoftMask?, expectsSoftMask: Bool,
                                 diagnostics: inout [String]) throws -> [(Int, HUDSourceMetalRenderer.Batch)] {
        guard let domain else { return [] }
        var result: [(Int, HUDSourceMetalRenderer.Batch)] = []
        var canvases: [HUDSourceID: HUDSourceID] = [:], orders: [HUDSourceID: Int] = [:], inheritedAlpha: [HUDSourceID: Float] = [:]
        for id in domain.scene.traversalIDs {
            guard let node = frame.nodes[id], node.activeInHierarchy else { continue }
            let components = domain.components[id] ?? [], parent = node.node.parentID
            let canvas = components.first { $0.kind == "Canvas" && $0.enabled }
            canvases[id] = canvas != nil ? id : parent.flatMap { canvases[$0] }
            orders[id] = canvas?["m_OverrideSorting"].flag() == true ? Int(canvas!["m_SortingOrder"].float()) : parent.flatMap { orders[$0] } ?? 0
            var alpha = parent.flatMap { inheritedAlpha[$0] } ?? 1
            for group in components where group.kind == "CanvasGroup" && group.enabled { alpha *= Float(group["m_Alpha"].float(1)) }
            inheritedAlpha[id] = alpha
            guard let canvasID = canvases[id], let canvasNode = frame.nodes[canvasID], let rect = node.rect,
                  let inverse = HUDSourceGeometry.inverse(canvasNode.worldMatrix) else { continue }
            let toCanvas = simd_mul(inverse, node.worldMatrix)
            for component in components where component.enabled && ["UIImage", "Image", "UIText"].contains(component.kind) {
                let localPositions: [SIMD4<Float>], uv: [SIMD2<Float>], indices: [UInt32]
                var normals: [SIMD3<Float>] = [], uv1: [SIMD2<Float>] = []
                var materialID = component["m_Material"].targetID
                var color = component["m_Color"].color
                let texture: String
                var key = [rect.origin.x, rect.origin.y, rect.size.x, rect.size.y] + HUDSourceGeometry.matrixElements(toCanvas)
                if component.kind == "UIText" {
                    guard let literal = text?.literal(on: id), !literal.isEmpty else { continue }
                    let sdfScale = simd_length(SIMD3(node.worldMatrix.columns.1.x, node.worldMatrix.columns.1.y, node.worldMatrix.columns.1.z))
                    do {
                        let mesh = try localText(on: id, rect: rect, sdfScale: sdfScale)
                        localPositions = mesh.positions; uv = mesh.uv; indices = mesh.indices
                        normals = mesh.normals; uv1 = mesh.uv2; materialID = mesh.materialID
                        color = mesh.color; texture = mesh.atlasID.rawValue; key.append(sdfScale)
                    } catch { diagnostics.append(node.node.path + ": " + String(describing: error)); continue }
                } else {
                    let mesh = try HUDSourceImageGeometry.build(image: component, sprite: sprites[component.id], rect: rect,
                        pivot: node.node.transform.rect?.pivot.simd ?? SIMD2(repeating: 0.5))
                    localPositions = mesh.positions; uv = mesh.uv; indices = mesh.indices
                    texture = sprites[component.id]?.textureID ?? "__white"
                }
                guard !indices.isEmpty else { continue }
                let name = "domain-ui/" + component.id.rawValue
                if geometryKeys[component.id] != key {
                    let positions = localPositions.map { p -> SIMD4<Float> in
                        let v: SIMD4<Double> = simd_mul(toCanvas, SIMD4<Double>(Double(p.x), Double(p.y), Double(p.z), Double(p.w)))
                        return SIMD4(Float(v.x), Float(v.y), Float(v.z), Float(v.w))
                    }
                    let normalMatrix = simd_double3x3(columns: (SIMD3(toCanvas.columns.0.x, toCanvas.columns.0.y, toCanvas.columns.0.z),
                        SIMD3(toCanvas.columns.1.x, toCanvas.columns.1.y, toCanvas.columns.1.z), SIMD3(toCanvas.columns.2.x, toCanvas.columns.2.y, toCanvas.columns.2.z))).inverse.transpose
                    let bakedNormals = normals.map { normal -> SIMD3<Float> in
                        let v: SIMD3<Double> = simd_normalize(simd_mul(normalMatrix, SIMD3<Double>(Double(normal.x), Double(normal.y), Double(normal.z))))
                        return SIMD3(Float(v.x), Float(v.y), Float(v.z))
                    }
                    try renderer.registerGeometry(named: name, positions: positions, uv: uv, indices: indices, normals: bakedNormals, uv1: uv1)
                    geometryKeys[component.id] = key
                }
                let base = materialID?.rawValue ?? "__ui_default"
                let maskable = components.contains { $0.kind == "UISoftMaskable" && $0.enabled }
                if maskable && expectsSoftMask && softMask == nil {
                    diagnostics.append("Unresolved original Domain soft mask: " + node.node.path); continue
                }
                guard let material = renderer.materialKey(named: base, clipRect: false, alphaClip: false,
                    softMask: maskable && softMask != nil) else {
                    diagnostics.append("Unresolved original Domain UI material: " + node.node.path); continue
                }
                for axis in 0..<4 { color[axis] = (min(1, max(0, color[axis])) * 255).rounded(.toNearestOrEven) / 255 }
                color = Self.canvasVertexColor(color, alwaysGamma: domain.components[canvasID]?.first(where: { $0.kind == "Canvas" })?["m_VertexColorAlwaysGammaSpace"].flag() ?? false)
                color.w *= alpha
                var batch = HUDSourceMetalRenderer.Batch(mesh: name, material: material,
                    world: HUDSourceGeometry.floatMatrix(canvasNode.worldMatrix), color: color, textureOverrides: ["_MainTex": texture])
                if maskable { softMask?.apply(to: &batch) }
                batch.uniformOverrides["_WatchWorldToLocalMatrix"] = watchWorldToLocal
                if let size = textureSizes[texture] { batch.uniformOverrides["mainTexTexelSize"] = [1 / size.x, 1 / size.y, size.x, size.y] }
                result.append((orders[id] ?? 0, batch))
            }
        }
        return result
    }
    private func nearestSoftMask(_ id: HUDSourceID, forceWalk: Bool = false) -> HUDSourceID? {
        if !forceWalk { return ancestry[id]?.softMask }
        var current: HUDSourceID? = id
        while let node = current {
            if let mask = document.components[node]?.first(where: { $0.kind == "UISoftMask" }) {
                // Native GetComponentInParent finds the closest component;
                // a disabled closest mask returns the base material.
                return mask.enabled ? node : nil
            }
            current = document.scene.node(node)?.parentID
        }
        return nil
    }
    private func softMask(on id: HUDSourceID, resolved: [HUDSourceID: HUDSourceResolvedNode],
                          worldRoot: simd_double4x4) throws -> SoftMask {
        try softMask(on: id, worldRoot: worldRoot, nodeAt: { resolved[$0] })
    }
    private func softMask(on id: HUDSourceID, worldRoot: simd_double4x4,
                          nodeAt: (HUDSourceID) -> HUDSourceResolvedNode?) throws -> SoftMask {
        guard let node = nodeAt(id), let rect = node.rect,
              let image = document.components[id]?.first(where: { $0.kind == "UIImage" }),
              let sprite = document.spriteByComponent[image.id],
              let textureID = sprite["texture"]["id"].string,
              let textureSize = textureSizes[textureID] else {
            throw HUDSourceError.invalid("Missing original UIImage/Sprite soft mask binding")
        }
        // Native _UpdateParam measures GetWorldCorners in the outermost Canvas,
        // builds [BR-BL, TL-BL, cross, BL], and uploads its inverse. Convert that
        // matrix into world space once, then into each batch's Canvas space.
        var outerCanvasID: HUDSourceID?, ancestor: HUDSourceID? = id
        while let current = ancestor {
            if document.component("Canvas", on: current) != nil { outerCanvasID = current }
            ancestor = document.scene.node(current)?.parentID
        }
        guard let outerCanvasID, let outerCanvas = nodeAt(outerCanvasID),
              let inverseOuter = HUDSourceGeometry.inverse(simd_mul(worldRoot, outerCanvas.worldMatrix)) else {
            throw HUDSourceError.invalid("Unresolved original outer Canvas for soft mask")
        }
        let toOuter = simd_mul(inverseOuter, simd_mul(worldRoot, node.worldMatrix))
        // HUDSourceRect.corners is BL,BR,TR,TL. Unity GetWorldCorners is BL,TL,TR,BR.
        let corners: [SIMD4<Double>] = [0, 3, 2, 1].map {
            let p = rect.corners[$0]; return simd_mul(toOuter, SIMD4<Double>(p.x, p.y, p.z, 1))
        }
        let x = corners[3] - corners[0], y = corners[1] - corners[0]
        let z = simd_cross(SIMD3(x.x, x.y, x.z), SIMD3(y.x, y.y, y.z))
        let basis = simd_double4x4(columns: (SIMD4(x.x, x.y, x.z, 0), SIMD4(y.x, y.y, y.z, 0),
            SIMD4(z.x, z.y, z.z, 0), corners[0]))
        guard let inverseBasis = HUDSourceGeometry.inverse(basis), textureSize.x > 0, textureSize.y > 0 else {
            throw HUDSourceError.invalid("Degenerate original soft mask geometry")
        }
        // The source uses Sprite.rect and image.mainTexture. The UIImage's own
        // color alpha is not a mask property: the map mask intentionally has 0.
        let sourceRect = sprite["raw_sprite"]["m_Rect"]
        let st = [Float(sourceRect["width"].float()) / textureSize.x,
            Float(sourceRect["height"].float()) / textureSize.y,
            Float(sourceRect["x"].float()) / textureSize.x, Float(sourceRect["y"].float()) / textureSize.y]
        var inner = [Float](repeating: 0, count: 4), innerUV = inner
        var sliced = false
        if Int(image["m_Type"].float()) == 1, let sourceSprite = sprites[image.id], sourceSprite.border != .zero {
            // All selected source Canvases have pixelPerfect=false; the native
            // GetPixelAdjustedRect therefore retains RectTransform.rect.
            guard document.component("Canvas", on: outerCanvasID)?["m_PixelPerfect"].flag() != true else {
                throw HUDSourceError.invalid("Unverified pixel-adjusted source soft mask")
            }
            var referencePPU = 100.0, current: HUDSourceID? = id
            while let ancestorID = current {
                if let scaler = document.component("CanvasScaler", on: ancestorID) {
                    referencePPU = scaler["m_ReferencePixelsPerUnit"].float(100); break
                }
                current = document.scene.node(ancestorID)?.parentID
            }
            let ppu = sourceSprite.pixelsPerUnit / referencePPU * image["m_PixelsPerUnitMultiplier"].float(1)
            guard ppu > 0 else { throw HUDSourceError.invalid("Invalid original sliced mask pixelsPerUnit") }
            var border = sourceSprite.border / ppu
            for axis in 0..<2 {
                let sum = border[axis] + border[axis + 2]
                if sum > rect.size[axis] && sum != 0 {
                    let ratio = rect.size[axis] / sum; border[axis] *= ratio; border[axis + 2] *= ratio
                }
            }
            let minimum = simd_mul(toOuter, SIMD4<Double>(rect.origin.x + border.x, rect.origin.y + border.y, 0, 1))
            let maximum = simd_mul(toOuter, SIMD4<Double>(rect.origin.x + rect.size.x - border.z,
                rect.origin.y + rect.size.y - border.w, 0, 1))
            let width = simd_length(SIMD3(x.x, x.y, x.z)), height = simd_length(SIMD3(y.x, y.y, y.z))
            inner = [Float((minimum.x - corners[0].x) / width), Float((minimum.y - corners[0].y) / height),
                Float((maximum.x - corners[0].x) / width), Float((maximum.y - corners[0].y) / height)]
            let uvSize = SIMD2(sourceSprite.outer.z - sourceSprite.outer.x, sourceSprite.outer.w - sourceSprite.outer.y)
            let uv = sourceSprite.inner
            let tiny = Double(Float.leastNonzeroMagnitude * 8)
            // Native normalization returns the original UV pair when either
            // dimension is approximately zero; it does not divide one axis.
            if abs(uvSize.x) < tiny || abs(uvSize.y) < tiny {
                innerUV = [Float(uv.x), Float(uv.y), Float(uv.z), Float(uv.w)]
            } else {
                innerUV = [Float((uv.x - sourceSprite.outer.x) / uvSize.x), Float((uv.y - sourceSprite.outer.y) / uvSize.y),
                    Float((uv.z - sourceSprite.outer.x) / uvSize.x), Float((uv.w - sourceSprite.outer.y) / uvSize.y)]
            }
            sliced = true
        }
        return SoftMask(worldToUnit: simd_mul(inverseBasis, inverseOuter), textureID: textureID,
            textureST: st, inner: inner, innerUV: innerUV, sliced: sliced)
    }
    /// The original PlayerSettings.m_ActiveColorSpace is Linear. Canvas keeps
    /// alpha unchanged and converts Color32 RGB unless its explicit gamma flag
    /// is set. Material colors are independent of this vertex-stream policy.
    static func canvasVertexColor(_ color: SIMD4<Float>, alwaysGamma: Bool) -> SIMD4<Float> {
        guard !alwaysGamma else { return color }
        var value = color
        for axis in 0..<3 {
            let c = color[axis]
            value[axis] = c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return value
    }

    /// `cut`: the rim meters' cut of a UIImage (`desktopCuts`), applied after the source geometry
    private func localImage(component: HUDSourceWatchComponent, sprite: HUDSourceImageGeometry.Sprite?,
                            spriteID: String?, rect: HUDSourceRect, pivot: SIMD2<Double>, fill: Double?,
                            desktopUV: Bool, cut: HUDSourceImageGeometry.HalfPlane? = nil,
                            forceRebuild: Bool) throws -> HUDSourceImageMesh {
        let key = ImageMeshKey(rect: rect, pivot: pivot, fill: fill, sprite: spriteID, desktopUV: desktopUV, cut: cut)
        if !forceRebuild, let cached = imageMeshes[component.id], cached.key == key {
            reusedImageMeshCount += 1
            return cached.mesh
        }
        var mesh: HUDSourceImageMesh
        if component.kind == "UIRawImage" || component.kind == "RawImage" {
            let r = component["m_UVRect"]
            let u = r["x"].float(), v = r["y"].float(), w = r["width"].float(1), h = r["height"].float(1)
            mesh = HUDSourceImageMesh()
            mesh.quad([rect.origin, SIMD2(rect.origin.x, rect.origin.y + rect.size.y), rect.origin + rect.size,
                       SIMD2(rect.origin.x + rect.size.x, rect.origin.y)],
                      [SIMD2(u, v), SIMD2(u, v + h), SIMD2(u + w, v + h), SIMD2(u + w, v)])
        } else {
            mesh = try HUDSourceImageGeometry.build(image: component, sprite: sprite, rect: rect,
                pivot: pivot, fillAmount: fill)
            if desktopUV {
                mesh.uv = mesh.positions.map { p in SIMD2((p.x - Float(rect.origin.x)) / Float(rect.size.x),
                                                         (p.y - Float(rect.origin.y)) / Float(rect.size.y)) }
            }
            if let cut { mesh = HUDSourceImageGeometry.clipped(mesh, keeping: cut) }
        }
        rebuiltImageMeshCount += 1
        // forceRebuild deliberately executes the original generator. The
        // verification path never compares cached bytes against themselves.
        imageMeshes[component.id] = CachedImageMesh(key: key, mesh: mesh)
        return mesh
    }

    private func localText(on id: HUDSourceID, rect: HUDSourceRect, sdfScale: Double,
                           literal replacement: String? = nil) throws -> HUDSourceTextGeometry.Mesh {
        let key = [rect.origin.x, rect.origin.y, rect.size.x, rect.size.y, sdfScale]
        let literal = replacement ?? text?.literal(on: id) ?? ""
        if let cached = textMeshes[id], cached.key == key, cached.literal == literal { return cached.mesh }
        guard let text else { throw HUDSourceError.invalid("Source text geometry is disabled for the desktop shell") }
        let mesh = try text.build(on: id, rect: rect, sdfScale: sdfScale, literal: replacement)
        textMeshes[id] = (key, literal, mesh); return mesh
    }
    /// `roots` and every node under them (the scene lists parents first).
    private static func subtrees(of roots: Set<HUDSourceID>, in scene: HUDSourceScene) -> Set<HUDSourceID> {
        var result = roots
        for id in scene.traversalIDs {
            if let parent = scene.node(id)?.parentID, result.contains(parent) { result.insert(id) }
        }
        return result
    }

    private func buttonAncestor(_ id: HUDSourceID, forceWalk: Bool = false) -> HUDSourceID? {
        if !forceWalk { return ancestry[id]?.button }
        var current: HUDSourceID? = id
        while let node = current {
            if buttonIDs.contains(node) { return node }
            current = document.scene.node(node)?.parentID
        }
        return nil
    }
    private func canReceiveInput(_ id: HUDSourceID, forceWalk: Bool = false) -> Bool {
        if !forceWalk { return ancestry[id]?.acceptsInput ?? true }
        var current: HUDSourceID? = id
        while let node = current {
            var stop = false
            for group in document.components[node] ?? [] where group.kind == "CanvasGroup" && group.enabled {
                if !group["m_BlocksRaycasts"].flag(true) || !group["m_Interactable"].flag(true) { return false }
                stop = stop || group["m_IgnoreParentGroups"].flag()
            }
            if stop { break }
            current = document.scene.node(node)?.parentID
        }
        return true
    }
    private func clipRect(_ ids: [HUDSourceID], resolved: [HUDSourceID: HUDSourceResolvedNode], inverseCanvas: simd_double4x4) -> [Float]? {
        clipRect(ids, inverseCanvas: inverseCanvas, nodeAt: { resolved[$0] })
    }
    private func clipRect(_ ids: [HUDSourceID], inverseCanvas: simd_double4x4,
                          nodeAt: (HUDSourceID) -> HUDSourceResolvedNode?) -> [Float]? {
        var low = SIMD2<Double>(repeating: -.infinity), high = SIMD2<Double>(repeating: .infinity), found = false
        for id in ids {
            guard let node = nodeAt(id), let rect = node.rect else { continue }
            let matrix = simd_mul(inverseCanvas, node.worldMatrix)
            let points = rect.corners.map { simd_mul(matrix, SIMD4($0.x, $0.y, $0.z, 1)) }
            let minimum = SIMD2(points.map(\.x).min()!, points.map(\.y).min()!)
            let maximum = SIMD2(points.map(\.x).max()!, points.map(\.y).max()!)
            let padding = document.component("RectMask2D", on: id)?["m_Padding"] ?? .null
            low = simd_max(low, minimum + SIMD2(padding["x"].float(), padding["y"].float()))
            high = simd_min(high, maximum - SIMD2(padding["z"].float(), padding["w"].float())); found = true
        }
        return found ? [Float(low.x), Float(low.y), Float(high.x), Float(high.y)] : nil
    }
    private func applyMaterialProperties(_ pose: HUDSourceWatchPose, on id: HUDSourceID, materialID: HUDSourceID?, to batch: inout HUDSourceMetalRenderer.Batch) {
        guard let properties = pose.properties[id], properties.keys.contains(where: { $0.hasPrefix("material.") }) else { return }
        var values: [String: [Float]] = [:]
        var animated: Set<String> = []
        if let materialID, let cached = sourceMaterialVectors[materialID] { values = cached }
        else if let materialID, let raw = materials[materialID]?["data"]["m_SavedProperties"] {
            for pair in raw["m_Colors"].array {
                guard pair.array.count == 2, let name = pair.array[0].string else { continue }
                let color = pair.array[1].color; values[name] = [color.x, color.y, color.z, color.w]
            }
            for pair in raw["m_TexEnvs"].array {
                guard pair.array.count == 2, let name = pair.array[0].string else { continue }
                let value = pair.array[1]; values[name + "_ST"] = [Float(value["m_Scale"]["x"].float(1)), Float(value["m_Scale"]["y"].float(1)), Float(value["m_Offset"]["x"].float()), Float(value["m_Offset"]["y"].float())]
            }
            sourceMaterialVectors[materialID] = values
        }
        for (attribute, value) in properties where attribute.hasPrefix("material.") {
            let property = String(attribute.dropFirst("material.".count))
            let parts = property.split(separator: ".")
            if parts.count == 2, let axis = ["x": 0, "y": 1, "z": 2, "w": 3, "r": 0, "g": 1, "b": 2, "a": 3][String(parts[1])] {
                let name = String(parts[0]); var vector = batch.uniformOverrides[name] ?? values[name] ?? [0, 0, 0, 0]
                vector[axis] = Float(value); batch.uniformOverrides[name] = vector; animated.insert(name)
            } else { batch.uniformOverrides[property] = [Float(value)]; animated.insert(property) }
        }
        // Compose all source channels before color conversion, so a second
        // channel cannot accidentally read an already-linearized partial value.
        for name in animated {
            guard let value = batch.uniformOverrides[name] else { continue }
            batch.uniformOverrides[name] = renderer.gpuMaterialValue(value, property: name, materialKey: batch.material)
        }
    }
    static func flatten(_ matrix: simd_double4x4) -> [Float] {
        (0..<4).flatMap { column in (0..<4).map { Float(matrix[column][$0]) } }
    }
}
