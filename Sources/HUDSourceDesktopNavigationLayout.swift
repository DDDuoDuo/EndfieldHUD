import Foundation
import CoreGraphics
import QuartzCore
import simd

/// Every desktop button icon is drawn in a 32-point box. Glyphs are sized
/// optically by their visible ink, not by their longest side or bounding box:
/// the bounding area is weighted by the square root of `coverage`, the share
/// of it that is painted. Sparse artwork (diamonds, rings, triangles) grows
/// and dense, filled artwork shrinks, so every icon of a side reads as one
/// size. A square at `referenceCoverage` takes 23 x 23; no glyph passes 28.
enum HUDSourceDesktopIconLayout {
    static let box: CGFloat = 32
    static let maximumSide: CGFloat = 28
    static let squareSide: CGFloat = 23
    /// The median painted share of the module artwork, which keeps its
    /// average glyph at the earlier 23 x 23 size.
    static let referenceCoverage: CGFloat = 0.56
    /// Coverage is measured on this many pixels per side of the glyph's bounds.
    private static let coverageSide = 64
    static func glyphSize(_ size: CGSize, coverage: CGFloat) -> CGSize {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return CGSize(width: 26, height: 26) }
        // An unmeasurable glyph (nothing painted) is sized by its bounds alone.
        let painted = coverage > 0 && coverage.isFinite ? min(1, coverage) : referenceCoverage
        let optical = squareSide * (referenceCoverage / painted).squareRoot().squareRoot()
        let scale = min(maximumSide / max(size.width, size.height), optical / (size.width * size.height).squareRoot())
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
    /// The glyph's frame in the 32-point box (top-down), centred.
    static func glyphFrame(_ size: CGSize, coverage: CGFloat) -> CGRect {
        let fitted = glyphSize(size, coverage: coverage)
        return CGRect(x: (box - fitted.width) / 2, y: (box - fitted.height) / 2, width: fitted.width, height: fitted.height)
    }
    /// A trimmed artwork's frame in the 32-point box, sized by its own ink.
    /// Artwork from `trimmed` was measured once when it was made.
    static func glyphFrame(_ image: CGImage) -> CGRect {
        glyphFrameCache.object(forKey: image)?.rectValue ?? measuredGlyphFrame(image)
    }
    private static func measuredGlyphFrame(_ image: CGImage) -> CGRect {
        glyphFrame(CGSize(width: image.width, height: image.height), coverage: coverage { context, bounds in
            context.interpolationQuality = .high
            context.draw(image, in: bounds)
        })
    }
    /// Each cached trimmed artwork's glyph frame, keyed by that image.
    private static let glyphFrameCache: NSCache<CGImage, NSValue> = {
        let cache = NSCache<CGImage, NSValue>(); cache.countLimit = trimmedCacheLimit; return cache
    }()
    /// The painted share (0...1) of what `draw` paints into its bounds.
    /// Stretching to a square keeps the share, so any aspect ratio measures alike.
    private static func coverage(_ draw: (CGContext, CGRect) -> Void) -> CGFloat {
        let side = coverageSide
        var alpha = [UInt8](repeating: 0, count: side * side)
        return alpha.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return 0 }
            draw(context, CGRect(x: 0, y: 0, width: side, height: side))
            let painted = raw.bindMemory(to: UInt8.self).reduce(0) { $0 + Int($1) }
            return CGFloat(painted) / CGFloat(side * side * 255)
        }
    }
    /// A stroked vector glyph's line width in the 32-point box (shortcut presets).
    static let strokeWidth: CGFloat = box / 17
    /// A vector glyph fitted to the 32-point box, made once per name and stroke.
    static func path(_ name: String, strokeWidth: CGFloat = 0, source: () -> CGPath) -> CGPath {
        let key = (name + ":" + String(describing: strokeWidth)) as NSString
        if let cached = pathCache.object(forKey: key) { return (cached as! CGPath) }
        let result = path(source(), strokeWidth: strokeWidth)
        pathCache.setObject(result, forKey: key)
        return result
    }
    private static let pathCache: NSCache<NSString, AnyObject> = {
        let cache = NSCache<NSString, AnyObject>(); cache.countLimit = trimmedCacheLimit; return cache
    }()
    /// `source` fitted to the 32-point box. A glyph drawn as a `strokeWidth`
    /// round-capped line is measured by that line, not by its filled area.
    static func path(_ source: CGPath, strokeWidth: CGFloat = 0) -> CGPath {
        let bounds = source.boundingBoxOfPath
        guard !bounds.isEmpty, bounds.width.isFinite, bounds.height.isFinite else { return source }
        // The line keeps its width in the box, so it is measured at the size the
        // bounds alone would take, over the bounds it paints.
        let line = strokeWidth > 0 ? strokeWidth / (glyphSize(bounds.size, coverage: referenceCoverage).width / bounds.width) : 0
        let measured = bounds.insetBy(dx: -line / 2, dy: -line / 2)
        let painted = coverage { context, square in
            context.concatenate(CGAffineTransform(a: square.width / measured.width, b: 0, c: 0, d: square.height / measured.height,
                tx: -measured.minX * square.width / measured.width, ty: -measured.minY * square.height / measured.height))
            context.addPath(source)
            if line > 0 {
                context.setLineWidth(line); context.setLineCap(.round); context.setLineJoin(.round); context.strokePath()
            } else {
                context.fillPath(using: .evenOdd)
            }
        }
        let scale = glyphSize(bounds.size, coverage: painted).width / bounds.width
        var transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
            tx: box / 2 - bounds.midX * scale, ty: box / 2 - bounds.midY * scale)
        return source.copy(using: &transform) ?? source
    }
    /// A tinted artwork trimmed to its visible bounds, made once per name and tint.
    static func trimmed(_ name: String, tint: CGColor, source: () -> CGImage?) -> CGImage? {
        let key = (name + ":" + (tint.components ?? []).map { String(describing: $0) }.joined(separator: ":")) as NSString
        if let cached = trimmedCache.object(forKey: key) { return (cached as! CGImage) }
        guard let artwork = source() else { return nil }
        let result = image(artwork)
        trimmedCache.setObject(result, forKey: key)
        glyphFrameCache.setObject(NSValue(rect: measuredGlyphFrame(result)), forKey: result)
        return result
    }
    private static let trimmedCacheLimit = 96
    private static let trimmedCache: NSCache<NSString, AnyObject> = {
        let cache = NSCache<NSString, AnyObject>(); cache.countLimit = trimmedCacheLimit; return cache
    }()
    /// Remove transparent padding once when artwork is bound. All icon images
    /// then fit the same visible box, irrespective of source canvas dimensions.
    static func image(_ source: CGImage) -> CGImage {
        let side = 96
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        return bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return source }
            let scale = CGFloat(side) / CGFloat(max(source.width, source.height))
            let size = CGSize(width: CGFloat(source.width) * scale, height: CGFloat(source.height) * scale)
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: (CGFloat(side) - size.width) / 2,
                y: (CGFloat(side) - size.height) / 2, width: size.width, height: size.height))
            let pixels = raw.bindMemory(to: UInt8.self)
            var minX = side, minY = side, maxX = -1, maxY = -1
            for y in 0..<side { for x in 0..<side where pixels[(y * side + x) * 4 + 3] > 8 {
                minX = min(minX, x); minY = min(minY, y); maxX = max(maxX, x); maxY = max(maxY, y)
            } }
            guard minX <= maxX, minY <= maxY, let image = context.makeImage() else { return source }
            return image.cropping(to: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)) ?? image
        }
    }
}

/// Reuse the authored finite ColorTint fades for desktop feedback. Profile
/// decoration and the quit background are separate from photographs, shadows,
/// and side-button faces; none of those need a new animation clock.
struct HUDSourceDesktopHoverFeedback {
    static let sideEdgeOpacity: Float = 0.18
    let sideEdgeIDs: Set<HUDSourceID>
    let profileButtonIDs: Set<HUDSourceID>
    let profileRootID: HUDSourceID?
    /// Its additive source image is replaced by a normal-alpha themed plate.
    /// The original root ColorTint still supplies the single finite fade.
    let profileHighlightNodeID: HUDSourceID?
    private let profileBinding: HUDSourceSelectableColor.Binding?
    private let profileDecorationAlpha: [HUDSourceID: Float]
    private let quitBindings: [(background: HUDSourceID, binding: HUDSourceSelectableColor.Binding)]

    init(document: HUDSourceWatchDocument, selectable: HUDSourceSelectableColor) {
        sideEdgeIDs = Set(document.scene.nodes.filter { node in
            node.path.hasSuffix("/HoverHint/NaviHint/Img")
                && document.buttons.contains { node.path.hasPrefix($0.path + "/") }
        }.map(\.id))
        let card = document.desktopProfileCard
        profileButtonIDs = card?.buttonIDs ?? []
        profileRootID = card?.scene.rootID
        profileBinding = selectable.bindings.first { $0.buttonNodeID == card?.scene.rootID }
        profileHighlightNodeID = profileBinding?.targetNodeID
        profileDecorationAlpha = Dictionary(uniqueKeysWithValues: (card?.scene.nodes ?? []).compactMap { node in
            guard node.path.contains("/PlayerInfo/DecoNode/"),
                  ["LeftLineImage", "RightLineImage", "LineImage", "LeftBottomImage"].contains(node.name),
                  let image = document.component("UIImage", on: node.id) else { return nil }
            return (node.id, image["m_Color"].color.w)
        })
        quitBindings = selectable.bindings.compactMap { binding in
            guard let node = document.scene.node(binding.buttonNodeID), node.name == "QuitBtn",
                  let background = document.scene.nodes.first(where: { $0.path == node.path + "/Bg" }) else { return nil }
            return (background.id, binding)
        }
    }

    /// Every original profile hit region opens the same desktop profile.
    /// Its root ColorTint also provides consistent feedback across those regions.
    func groupedButton(_ id: HUDSourceID?) -> HUDSourceID? {
        guard let id, profileButtonIDs.contains(id) else { return id }
        return profileRootID
    }

    func opacities(selectableTints: [HUDSourceID: SIMD4<Float>]) -> [HUDSourceID: Float] {
        func progress(_ binding: HUDSourceSelectableColor.Binding) -> Float {
            let normal = binding.colors.color(for: .normal).w
            let range = binding.colors.color(for: .highlighted).w - normal
            guard range > 0, let tint = selectableTints[binding.targetNodeID], tint.w.isFinite else { return 0 }
            return min(1, max(0, (tint.w - normal) / range))
        }
        var result: [HUDSourceID: Float] = [:]
        if let profileBinding {
            let amount = progress(profileBinding)
            for (id, alpha) in profileDecorationAlpha where alpha > 0 {
                // A restrained outline response, without restoring the broad
                // additive Light layers that wash out personal artwork.
                result[id] = 1 + max(0, 0.62 - alpha) / alpha * amount
            }
        }
        for (background, binding) in quitBindings {
            result[background] = 1 + 0.25 * progress(binding)
        }
        return result
    }
}

/// Arrange on HUD in the source shell: right-hand buttons drawn away from the
/// slot the layout gives them, in the plane of the list's scroll viewport
/// (source units, y up). Applied after layout and slant, so moving a tile
/// never repeats either; the offset follows the button's whole subtree.
enum HUDSourceDesktopTiles {
    enum Placement: Equatable {
        /// This far from its slot (a tile sliding to its new place).
        case offset(SIMD2<Double>)
        /// Held with its centre here (the dragged tile).
        case center(SIMD2<Double>)
    }

    /// A point of a node drawn by `world`, in the plane of `plane`.
    static func planePoint(_ local: SIMD2<Double>, world: simd_double4x4, plane: simd_double4x4) -> SIMD2<Double>? {
        guard let inverse = HUDSourceGeometry.inverse(plane) else { return nil }
        let point = inverse * (world * SIMD4(local.x, local.y, 0, 1))
        guard point.w != 0, point.x.isFinite, point.y.isFinite else { return nil }
        return SIMD2(point.x, point.y) / point.w
    }
    static func center(world: simd_double4x4, rect: HUDSourceRect, plane: simd_double4x4) -> SIMD2<Double>? {
        planePoint(rect.origin + rect.size / 2, world: world, plane: plane)
    }

    /// The scene translation (before the HUD's root scale and offset) that
    /// draws a button resting at `world` at `placement`.
    static func translation(_ placement: Placement, world: simd_double4x4, rect: HUDSourceRect,
                            plane: simd_double4x4) -> SIMD3<Double>? {
        let delta: SIMD2<Double>
        switch placement {
        case .offset(let offset): delta = offset
        case .center(let target):
            guard let rest = center(world: world, rect: rect, plane: plane) else { return nil }
            delta = target - rest
        }
        let moved = plane * SIMD4(delta.x, delta.y, 0, 0)
        let result = SIMD3(moved.x, moved.y, moved.z)
        return result.x.isFinite && result.y.isFinite && result.z.isFinite ? result : nil
    }

    static func translated(_ node: HUDSourceResolvedNode, by translation: SIMD3<Double>) -> HUDSourceResolvedNode {
        HUDSourceResolvedNode(node: node.node, localMatrix: node.localMatrix,
            worldMatrix: HUDSourceGeometry.translation(translation) * node.worldMatrix,
            rect: node.rect, activeInHierarchy: node.activeInHierarchy)
    }

    /// The nodes a complete resolve moves: each translated button and
    /// everything under it (in `traversal`, parents first).
    static func movedNodes(_ nodes: [HUDSourceID: HUDSourceResolvedNode], by translations: [HUDSourceID: SIMD3<Double>],
                           traversal: [HUDSourceID]) -> [HUDSourceID: HUDSourceResolvedNode] {
        guard !translations.isEmpty else { return [:] }
        var moved: [HUDSourceID: HUDSourceResolvedNode] = [:], inherited: [HUDSourceID: SIMD3<Double>] = [:]
        for id in traversal {
            guard let node = nodes[id],
                  let translation = translations[id] ?? node.node.parentID.flatMap({ inherited[$0] }) else { continue }
            inherited[id] = translation
            moved[id] = translated(node, by: translation)
        }
        return moved
    }

    /// A drawn world (`worldRoot` applied) moved by `translation`, back at rest.
    static func restWorld(_ world: simd_double4x4, translation: SIMD3<Double>, worldRoot: simd_double4x4) -> simd_double4x4 {
        var rest = world
        for column in 0..<4 where world[column].w != 0 {
            rest[column] -= worldRoot * SIMD4(translation * world[column].w, 0)
        }
        return rest
    }

    /// `items` with the raised ones moved, in order, to just after the last
    /// item of their group, so they draw over the rest of the group only.
    static func raising<Item>(_ items: [Item], isRaised: (Item) -> Bool, inGroup: (Item) -> Bool) -> [Item] {
        guard let last = items.lastIndex(where: inGroup) else { return items }
        let raised = items.filter(isRaised)
        guard !raised.isEmpty else { return items }
        var result: [Item] = []
        result.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            if !isRaised(item) { result.append(item) }
            if index == last { result.append(contentsOf: raised) }
        }
        return result
    }
}

/// Arrange on HUD in the source shell: the dragged tile follows the pointer,
/// held where it was grabbed and kept inside the list; when the order changes
/// or the tile is dropped, each tile slides from where it is shown into its
/// slot, with the right-hand list's own slide timing (`HUDDuration.listSlide`,
/// `HUDEasing.listSlide`). Time-based and finite; nothing runs while idle.
struct HUDSourceDesktopArrangeMotion {
    struct Slide: Equatable {
        let from: SIMD2<Double>
        let start: Double
    }
    private(set) var lifted: HUDNavigationTarget?
    private var grab = SIMD2<Double>(0, 0)
    /// Where the dragged tile's centre is held.
    private(set) var liftedCenter: SIMD2<Double>?
    private(set) var slides: [HUDNavigationTarget: Slide] = [:]
    /// Drawn above the other tiles: the dragged tile, then while it settles.
    private(set) var raised: HUDNavigationTarget?

    var isActive: Bool { lifted != nil || !slides.isEmpty }
    /// A slide runs, or ended and still needs the frame that draws it at rest
    /// (`prune` forgets it). A held tile moves on pointer events only.
    var requiresFrames: Bool { !slides.isEmpty }

    /// `target`, shown with its centre at `shown`, is grabbed at `pointer`.
    mutating func lift(_ target: HUDNavigationTarget, shown: SIMD2<Double>, pointer: SIMD2<Double>) {
        lifted = target; raised = target; slides[target] = nil
        grab = pointer - shown; liftedCenter = shown
    }

    /// The dragged tile follows `pointer`, its centre kept within `bounds`.
    mutating func move(to pointer: SIMD2<Double>, within bounds: (min: SIMD2<Double>, max: SIMD2<Double>)?) {
        guard lifted != nil, pointer.x.isFinite, pointer.y.isFinite else { return }
        var center = pointer - grab
        if let bounds {
            let low = simd_min(bounds.min, bounds.max), high = simd_max(bounds.min, bounds.max)
            center = simd_clamp(center, low, high)
        }
        liftedCenter = center
    }

    /// The dragged tile is let go; it slides from where it is shown into
    /// `slot` (its centre at rest), or is there at once.
    mutating func drop(slot: SIMD2<Double>?, at time: Double, reduceMotion: Bool) {
        guard let target = lifted else { return }
        let shown = liftedCenter
        lifted = nil; liftedCenter = nil
        if !reduceMotion, let shown, let slot { start(target, from: shown - slot, at: time) }
        if slides[target] == nil, raised == target { raised = nil }
    }

    /// The order changed: `target`, shown at `shown`, now rests at `slot`.
    /// A tile already sliding continues from where it is shown.
    mutating func retarget(_ target: HUDNavigationTarget, shown: SIMD2<Double>, slot: SIMD2<Double>,
                           at time: Double, reduceMotion: Bool) {
        guard target != lifted else { return }
        if reduceMotion { slides[target] = nil } else { start(target, from: shown - slot, at: time) }
        if slides[target] == nil, raised == target { raised = nil }
    }

    /// How far `target` is drawn from its slot at `time` (nil at its slot).
    func offset(for target: HUDNavigationTarget, at time: Double, reduceMotion: Bool) -> SIMD2<Double>? {
        guard !reduceMotion, let slide = slides[target] else { return nil }
        let progress = max(0, time - slide.start) / HUDDuration.listSlide
        guard progress < 1 else { return nil }
        return slide.from * (1 - HUDSourceScalarCurve.ease(progress, HUDEasing.listSlide))
    }

    /// Where `target` is shown, given its slot.
    func shown(_ target: HUDNavigationTarget, slot: SIMD2<Double>, at time: Double, reduceMotion: Bool) -> SIMD2<Double> {
        if target == lifted, let liftedCenter { return liftedCenter }
        return slot + (offset(for: target, at: time, reduceMotion: reduceMotion) ?? SIMD2(0, 0))
    }

    /// Forgets finished slides (and Reduce Motion ends every one at once).
    mutating func prune(at time: Double, reduceMotion: Bool) {
        slides = reduceMotion ? [:] : slides.filter { time - $0.value.start < HUDDuration.listSlide }
        if let raised, raised != lifted, slides[raised] == nil { self.raised = nil }
    }

    private mutating func start(_ target: HUDNavigationTarget, from: SIMD2<Double>, at time: Double) {
        slides[target] = from.x.isFinite && from.y.isFinite && simd_length(from) > 1e-6 && time.isFinite
            ? Slide(from: from, start: time) : nil
    }
}

/// Finite scroll response on the Watch's existing clock. The closed-form
/// spring is independent of frame cadence and returns an exact settled value.
struct HUDSourceDesktopScrollMotion {
    static let gestureEdgeTravel = 240.0
    static let wheelEdgeTravel = 180.0

    private static func edgeLimit(travel: Double, hiddenLength: Double) -> Double {
        // Source units stay perceptible even when a short list overflows by
        // only the viewport's 1.5-unit inset. The floor keeps division bounded.
        travel / max(1, hiddenLength)
    }

    /// The layout writer shares the motion model's bounds. A smaller second
    /// clamp would discard the visible rebound after row recycling.
    static func presentationPosition(_ position: Double, hiddenLength: Double) -> Double {
        let limit = hiddenLength > 0 ? edgeLimit(travel: gestureEdgeTravel, hiddenLength: hiddenLength) : 0
        return min(1 + limit, max(-limit, position))
    }

    private(set) var position: Double = 1
    private(set) var target: Double = 1
    private var velocity: Double = 0
    private var lastTime: Double?
    private var edgeLimit: Double = 0
    private var epsilon: Double = 0.0001
    enum Phase { case none, began, changed, ended, cancelled }
    private(set) var isGestureActive = false
    private(set) var ownsMomentum = false
    private var suppressesMomentum = false
    private var rawPosition: Double = 1
    var acceptsGestureContinuation: Bool { isGestureActive || ownsMomentum }
    var requiresFrames: Bool { isGestureActive || isAnimating }
    func canScroll(_ direction: Int) -> Bool { direction < 0 ? target < 1 - 1e-9 : target > 1e-9 }
    var isAnimating: Bool { !isGestureActive && (abs(position - target) > epsilon || abs(velocity) > epsilon * 18) }

    mutating func reset(to value: Double, at time: Double) {
        position = min(1, max(0, value.isFinite ? value : 1)); target = position
        velocity = 0; lastTime = time.isFinite ? time : nil
        rawPosition = position; isGestureActive = false; ownsMomentum = false; suppressesMomentum = false
    }
    mutating func scroll(by delta: Double, hiddenLength: Double, at time: Double, reduceMotion: Bool) {
        guard delta.isFinite, hiddenLength.isFinite, hiddenLength > 0, time.isFinite else { return }
        _ = advance(at: time)
        isGestureActive = false; ownsMomentum = false; suppressesMomentum = false
        // Give both edges more visible travel while keeping short lists and
        // very large collections bounded in normalized and source units.
        edgeLimit = Self.edgeLimit(travel: Self.wheelEdgeTravel, hiddenLength: hiddenLength)
        epsilon = min(0.0001, 0.25 / hiddenLength)
        let requested = target + delta
        target = min(1, max(0, requested))
        if reduceMotion { position = target; velocity = 0; return }
        let overflow = requested - target
        if overflow != 0 {
            position += min(edgeLimit * 0.5, max(-edgeLimit * 0.5, overflow * 0.55))
            position = min(1 + edgeLimit, max(-edgeLimit, position))
        }
    }
    /// Precise input follows the finger with the same bounded rubber-band
    /// formula as the native strip. Only release/edge rebound uses our clock.
    mutating func gesture(by delta: Double, hiddenLength: Double, at time: Double,
                          phase: Phase, momentum: Phase, reduceMotion: Bool) {
        guard delta.isFinite, hiddenLength.isFinite, hiddenLength > 0, time.isFinite else { return }
        if phase == .none && momentum == .none {
            scroll(by: delta, hiddenLength: hiddenLength, at: time, reduceMotion: reduceMotion); return
        }
        let isMomentum = momentum != .none
        let ended = isMomentum ? momentum == .ended : phase == .ended
        if phase == .cancelled || momentum == .cancelled { reset(to: position, at: time); return }
        if phase == .began && !isMomentum { ownsMomentum = false; suppressesMomentum = false }
        if isMomentum && suppressesMomentum {
            if ended { ownsMomentum = false; suppressesMomentum = false }
            return
        }
        edgeLimit = Self.edgeLimit(travel: Self.gestureEdgeTravel, hiddenLength: hiddenLength)
        epsilon = min(0.0001, 0.25 / hiddenLength)
        if !isGestureActive {
            _ = advance(at: time)
            let bound = min(1, max(0, position)), excess = position - bound
            rawPosition = bound + excess / max(0.001, 1 - abs(excess) / edgeLimit)
            isGestureActive = true; velocity = 0
        }
        ownsMomentum = true; lastTime = time
        let rawLimit = 10_000 / max(1, hiddenLength)
        rawPosition = min(1 + rawLimit, max(-rawLimit, rawPosition + delta))
        target = min(1, max(0, rawPosition))
        let excess = rawPosition - target
        position = reduceMotion ? target : target + excess / (1 + abs(excess) / edgeLimit)
        let beyond = position < 0 || position > 1
        if ended || (isMomentum && beyond) {
            isGestureActive = false; rawPosition = target
            if beyond { suppressesMomentum = !isMomentum || !ended }
        }
        if isMomentum && ended { ownsMomentum = false; suppressesMomentum = false }
    }
    @discardableResult mutating func advance(at time: Double) -> Double {
        guard time.isFinite else { return position }
        defer { lastTime = time }
        guard let lastTime, time > lastTime, isAnimating else { return position }
        let dt = min(2, time - lastTime), decay = 11.0, frequency = 15.0
        let offset = position - target, b = (velocity + decay * offset) / frequency
        let e = exp(-decay * dt), c = cos(frequency * dt), s = sin(frequency * dt)
        position = target + e * (offset * c + b * s)
        velocity = e * ((b * frequency - decay * offset) * c - (offset * frequency + decay * b) * s)
        position = min(1 + edgeLimit, max(-edgeLimit, position))
        if !isAnimating || dt >= 1 { position = target; velocity = 0 }
        return position
    }
}

/// Recycles the authored right-hand button rows rather than cloning the source
/// scene for every saved application. Logical entries remain unlimited; draw,
/// animation and hit-test work stays bounded by the original nine-row pool.
struct HUDSourceDesktopNavigationLayout {
    struct Row {
        let id: HUDSourceID
        let buttons: [HUDSourceID]
        let anchored: HUDSourceVector2
        let size: HUDSourceVector2
    }
    struct Sample {
        let assignments: [HUDSourceID: Int]
        let logicalRows: [HUDSourceID: Int]
        let contentHeight: Double
    }

    let rows: [Row]
    let contentID: HUDSourceID
    let entryCount: Int
    let viewportHeight: Double
    private let originalContentSize: HUDSourceVector2
    private let rowStep: Double
    private let rowScale: Double
    private let columns: Int
    private let captionIDs: [HUDSourceID: HUDSourceID]

    init(document: HUDSourceWatchDocument, entryCount: Int) throws {
        let scene = document.scene
        let buttons = document.buttons.filter { $0.path.contains("/RightBottomNode/") }
        captionIDs = Dictionary(uniqueKeysWithValues: buttons.compactMap { button in
            button.label.map { (button.nodeID, $0.nodeID) }
        })
        var rowIDs: [HUDSourceID] = []
        var byRow: [HUDSourceID: [HUDSourceID]] = [:]
        for button in buttons {
            guard let parent = scene.node(button.nodeID)?.parentID else { continue }
            if byRow[parent] == nil { rowIDs.append(parent) }
            byRow[parent, default: []].append(button.nodeID)
        }
        let rows = rowIDs.compactMap { id -> Row? in
            guard let rect = scene.node(id)?.transform.rect else { return nil }
            return Row(id: id, buttons: byRow[id] ?? [], anchored: rect.anchoredPosition, size: rect.sizeDelta)
        }
        // A shortcut can itself contain a nested source scroll control. Bind
        // the scroll rect whose content actually owns the shared row pool.
        var rowAncestors = Set<HUDSourceID>()
        var ancestor = rows.first.map(\.id)
        while let id = ancestor {
            rowAncestors.insert(id); ancestor = scene.node(id)?.parentID
        }
        guard rows.count > 1, let first = rows.first, let last = rows.last,
              first.buttons.count > 0, rows.allSatisfy({ $0.buttons.count == first.buttons.count }),
              let scrollID = scene.traversalIDs.first(where: {
                  guard let content = document.component("UIScrollRect", on: $0)?["m_Content"].targetID else { return false }
                  return rowAncestors.contains(content)
              }), let scroll = document.component("UIScrollRect", on: scrollID),
              let contentID = scroll["m_Content"].targetID,
              let size = scene.node(contentID)?.transform.rect?.sizeDelta,
              let viewport = scene.node(scrollID)?.transform.rect?.sizeDelta,
              let rowParent = scene.node(first.id)?.parentID,
              let parent = scene.node(rowParent) else {
            throw HUDSourceError.invalid("Missing desktop source navigation row pool")
        }
        // One logical grid, independent of the recycled physical slot. The
        // authored X offsets are a finite preview of the curve, not a pattern
        // to repeat every nine rows: wrapping from -139 back to 214 leaks into
        // Y/Z when the source slant writer replaces world X under a tilted HUD.
        // Keep the source's average pitch; the live slant still supplies its
        // complete curved X placement at the current scroll/gyro position.
        let step = (first.anchored.y - last.anchored.y) / Double(rows.count - 1)
        guard step > 0, parent.transform.localScale.y > 0, viewport.y > 0 else {
            throw HUDSourceError.invalid("Invalid desktop source navigation extent")
        }
        self.rows = rows; self.contentID = contentID; self.entryCount = max(0, entryCount)
        self.originalContentSize = size; self.viewportHeight = viewport.y
        self.rowStep = step
        self.rowScale = parent.transform.localScale.y
        self.columns = first.buttons.count
    }

    func sample(normalizedPosition: Double) -> Sample {
        let count = entryCount / columns + (entryCount % columns == 0 ? 0 : 1)
        let lastRowY = rows[0].anchored.y - Double(max(0, count - 1)) * rowStep
        let contentHeight = max(viewportHeight,
            originalContentSize.y + (rows.last!.anchored.y - lastRowY) * rowScale)
        let normalized = normalizedPosition.isFinite ? min(1, max(0, normalizedPosition)) : 1
        let offset = (1 - normalized) * max(0, contentHeight - viewportHeight)
        let firstRow = min(max(0, count - rows.count), max(0, Int(offset / (rowStep * rowScale)) - 1))
        var assignments: [HUDSourceID: Int] = [:], logicalRows: [HUDSourceID: Int] = [:]
        assignments.reserveCapacity(min(entryCount, rows.count * columns))
        logicalRows.reserveCapacity(min(count, rows.count))
        for logicalRow in firstRow..<min(count, firstRow + rows.count) {
            let row = rows[logicalRow % rows.count]
            logicalRows[row.id] = logicalRow
            for (column, button) in row.buttons.enumerated() {
                let index = logicalRow * columns + column
                if index < entryCount { assignments[button] = index }
            }
        }
        return Sample(assignments: assignments, logicalRows: logicalRows, contentHeight: contentHeight)
    }

    /// The scroll positions whose sample still binds `index` to a pooled
    /// button (nil when it is past the list). The sampled rows run from one
    /// above the viewport's top, so the slot keeps a button from just above
    /// the viewport down to the last row of the pool.
    func positions(binding index: Int) -> ClosedRange<Double>? {
        guard index >= 0, index < entryCount else { return nil }
        let count = entryCount / columns + (entryCount % columns == 0 ? 0 : 1)
        let hidden = max(0, sample(normalizedPosition: 1).contentHeight - viewportHeight)
        let unit = rowStep * rowScale
        guard hidden > 0, unit > 0 else { return 0...1 }
        let row = index / columns, poolRows = rows.count
        // firstRow <= row while the offset is under (row + 2) rows; the last
        // pool row reaches it from an offset of (row - poolRows + 2) rows. The
        // margin keeps rounding on the way back to a position inside.
        let margin = 1e-6
        let highest = row >= count - poolRows ? hidden : (Double(row + 2) - margin) * unit
        let lowest = row - poolRows + 1 <= 0 ? 0 : (Double(row - poolRows + 2) + margin) * unit
        let top = 1 - max(0, min(hidden, lowest)) / hidden, bottom = 1 - max(0, min(hidden, highest)) / hidden
        return min(top, bottom)...max(top, bottom)
    }

    func apply(to pose: inout HUDSourceWatchPose, normalizedPosition: Double) {
        let sample = sample(normalizedPosition: normalizedPosition)
        var content = pose.transforms[contentID] ?? HUDSourceTransformOverride()
        content.sizeDelta = HUDSourceVector2(originalContentSize.x, sample.contentHeight)
        pose.transforms[contentID] = content
        for row in rows {
            var transform = pose.transforms[row.id] ?? HUDSourceTransformOverride()
            let logical = sample.logicalRows[row.id]
            transform.active = logical != nil
            if let logical {
                // Position every logical row from the same pre-slant origin.
                // Preserve authored/deployment depth, not a previous layout's
                // stronger local X/Y overrides.
                let depth = transform.positionComponents[2] ?? transform.localPosition?.z
                    ?? transform.anchoredPosition3D?.z ?? 0
                transform.anchoredPosition3D = HUDSourceVector3(rows[0].anchored.x,
                    rows[0].anchored.y - Double(logical) * rowStep, depth)
                transform.localPosition = nil
                transform.positionComponents.removeValue(forKey: 0)
                transform.positionComponents.removeValue(forKey: 1)
                // A lone Add App keeps column one. Otherwise the source's
                // center-aligned HorizontalLayoutGroup centers it across both
                // columns in slots 1–8, but left-aligns it in slot 9.
                let occupied = min(columns, entryCount - logical * columns)
                let width = row.size.x * Double(occupied) / Double(columns)
                transform.sizeDelta = HUDSourceVector2(width, row.size.y)
                transform.pivot = HUDSourceVector2(row.size.x / (2 * width), 0.5)
            }
            pose.transforms[row.id] = transform
            for button in row.buttons {
                var item = pose.transforms[button] ?? HUDSourceTransformOverride()
                item.active = sample.assignments[button] != nil
                pose.transforms[button] = item
                // Some game slots (notably BackPack) hide their own caption.
                // Recycled desktop slots must always display the saved name,
                // while their parent still controls visibility and scrolling.
                if let caption = captionIDs[button] {
                    var text = pose.transforms[caption] ?? HUDSourceTransformOverride()
                    text.active = item.active; pose.transforms[caption] = text
                }
            }
        }
    }
}
