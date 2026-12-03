import AppKit
import QuartzCore

/// Render context shared by a canvas and its components. Reduce Motion is the
/// system setting or the app's own (HUDRuntimeAppearance); tests inject it.
final class HUDDesignEnvironment {
    var renderScale: CGFloat
    private let reduceMotionProvider: () -> Bool

    init(renderScale: CGFloat = 2, reduceMotion: @escaping () -> Bool = { HUDRuntimeAppearance.reduceMotion }) {
        self.renderScale = renderScale
        reduceMotionProvider = reduceMotion
    }

    var reducesMotion: Bool { reduceMotionProvider() }

    /// Backing scale for one layer (text is oversampled for the tilted plane);
    /// `magnification` is a transform that enlarges the layer on screen.
    func scale(for layer: CALayer, magnification: CGFloat = 1) -> CGFloat {
        HUDRenderScale.contentScale(for: layer, baseScale: renderScale, magnification: magnification)
    }

    /// Applies the backing scale to a subtree; called when it is built or the
    /// scale changes. A `HUDSelfScaledLayer` inside it keeps its own scales.
    func applyScale(to layer: CALayer, magnification: CGFloat = 1) {
        if !(layer is CATransformLayer), !layer.isArtwork { layer.contentsScale = scale(for: layer, magnification: magnification) }
        for sublayer in layer.sublayers ?? [] where !(sublayer is HUDSelfScaledLayer) { applyScale(to: sublayer, magnification: magnification) }
        if let mask = layer.mask { applyScale(to: mask, magnification: magnification) }
    }
}

/// A subtree that sets its own backing scales (the Terra map draws its text
/// at the camera's magnification): a page's `applyScale` walk stops at it.
final class HUDSelfScaledLayer: HUDDecorativeContentLayer {}

private extension CALayer {
    /// Cached raster motifs (and hatch panels) carry the scale they were drawn at.
    var isArtwork: Bool { self is HUDHatchLayer || contents != nil && !(self is HUDTextLayer) }
}

/// The motion system (spec §1.9). Every animation is explicit, finite and keyed
/// "hud.*"; model values always hold the end state, so Reduce Motion simply
/// skips the animation and an interrupted one never leaves a layer mid-way.
enum HUDMotion {
    static func perform(_ changes: () -> Void) {
        CATransaction.begin(); CATransaction.setDisableActions(true); changes(); CATransaction.commit()
    }

    /// Moves `keyPath` to `value`, animating from what is on screen now:
    /// `shown` when the caller knows it (such as the model value of a layer
    /// with no animation on that key), which skips reading the presentation layer.
    static func animate(_ layer: CALayer, _ keyPath: String, to value: Any?, duration: CFTimeInterval,
                        timing: CAMediaTimingFunction = HUDEasing.standard, delay: CFTimeInterval = 0,
                        env: HUDDesignEnvironment, key: String? = nil, shown: Any? = nil) {
        let key = key ?? "hud." + keyPath
        // The start shown now is read only for a move (a set at once or under Reduce Motion needs none)
        let moves = duration > 0 && !env.reducesMotion
        let from = moves ? shown ?? (layer.presentation() ?? layer).value(forKeyPath: keyPath) : nil
        perform { layer.setValue(value, forKeyPath: keyPath) }
        layer.removeAnimation(forKey: key)
        guard moves, layer.superlayer != nil || layer.presentation() != nil else { return }
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from; animation.toValue = value
        animation.duration = duration; animation.timingFunction = timing
        if delay > 0 { animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay; animation.fillMode = .backwards }
        layer.add(animation, forKey: key)
    }

    /// A layer glides so its frame's origin lands at `origin`, from where it
    /// shows, as the app's lists make room (`HUDDuration.listSlide`): Map &
    /// Operation's operation rows and Earth's clock rows. `animated` false (a
    /// staggered entrance) or Reduce Motion moves it at once; a layer that
    /// already rests there is left alone.
    static func glide(_ layer: CALayer, to origin: CGPoint, animated: Bool = true, env: HUDDesignEnvironment, key: String? = nil) {
        let rest = CGPoint(x: origin.x + layer.bounds.width * layer.anchorPoint.x, y: origin.y + layer.bounds.height * layer.anchorPoint.y)
        guard layer.position != rest else { return }
        animate(layer, "position", to: NSValue(point: rest), duration: animated ? HUDDuration.listSlide : 0, timing: HUDEasing.listSlide,
                env: env, key: key)
    }

    /// stIn(dx, dy): fades in (opaque at 60 %) while sliding from `offset` to rest.
    /// A negative `delay` resumes an entrance that began that long ago (enter,
    /// wipe and grow): a page rebuilt mid-entrance carries on in phase.
    static func enter(_ layer: CALayer, from offset: CGPoint, duration: CFTimeInterval = HUDDuration.entrance,
                      delay: CFTimeInterval = 0, timing: CAMediaTimingFunction = HUDEasing.standard,
                      env: HUDDesignEnvironment, key: String = "hud.enter") {
        layer.removeAnimation(forKey: key)
        guard !env.reducesMotion else { return }
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = [0, layer.opacity, layer.opacity]; opacity.keyTimes = [0, 0.6, 1]
        var animations: [CAAnimation] = [opacity]
        for (axis, distance) in [("x", offset.x), ("y", offset.y)] where distance != 0 {
            let move = CABasicAnimation(keyPath: "transform.translation." + axis)
            move.fromValue = distance; move.toValue = 0; move.isAdditive = true; move.timingFunction = timing
            animations.append(move)
        }
        let group = CAAnimationGroup()
        group.animations = animations; group.duration = duration; group.timingFunction = timing
        if delay != 0 { group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay; group.fillMode = .backwards }
        layer.add(group, forKey: key)
    }

    /// Cross-fades a layer's next contents (a cover or poster arriving) with
    /// what it shows now, in one ease-in-out fade. Nothing under Reduce Motion.
    /// Finite, so the close and a module leave let it finish (crossFadeKey).
    static func crossFade(_ layer: CALayer, duration: CFTimeInterval, env: HUDDesignEnvironment) {
        guard !env.reducesMotion else { return }
        let fade = CATransition()
        fade.type = .fade; fade.duration = duration; fade.timingFunction = HUDEasing.easeInOut
        layer.add(fade, forKey: crossFadeKey)
    }

    /// The key every contents cross-fade plays under (Core Animation files
    /// any transition under kCATransition, whatever key it is added with).
    static let crossFadeKey = kCATransition

    /// The list stagger: 36 ms apart after 60 ms, index capped at 14 (spec §1.10).
    static func staggerDelay(_ index: Int) -> CFTimeInterval {
        HUDDuration.staggerBase + Double(min(max(0, index), HUDDuration.staggerCap)) * HUDDuration.staggerStep
    }

    /// `delay` holds the whole stagger back (the HUD's open waits for the centre to show).
    static func stagger(_ layers: [CALayer], from offset: CGPoint, delay: CFTimeInterval = 0, env: HUDDesignEnvironment) {
        for (index, layer) in layers.enumerated() { enter(layer, from: offset, delay: delay + staggerDelay(index), env: env) }
    }

    /// The keys a module entrance adds (enter, wipe and its fade, grow), which
    /// the end of the HUD's open keeps running instead of cutting them off.
    static let entranceKeys: Set<String> = ["hud.enter", "hud.wipe", "hud.wipe.fade", "hud.grow"]

    /// Ends every entrance track in a subtree at once (`entranceKeys`, a
    /// wipe's mask included), so what waited to enter shows at rest.
    static func removeEntrance(in layer: CALayer) {
        for key in layer.animationKeys() ?? [] where entranceKeys.contains(key) { layer.removeAnimation(forKey: key) }
        removeWipe(layer)
        layer.sublayers?.forEach { removeEntrance(in: $0) }
    }

    /// The finite exits: a module or sub-page leave, the confirm bar's bandOut.
    static let exitKeys: Set<String> = ["module.leave", "hud.page.leave", "hud.header.leave", "hud.bandOut"]

    /// A module's own one-shot motions, often still playing when the HUD
    /// closes: the copy flash, the Work Mode ring's arc and marker, a Reader
    /// page turn, the Archive seal bars, a Profile value change and a lyric
    /// step. Loops (blink, scan, sheen, pulse) are never listed here.
    static let moduleMotionKeys: Set<String> = [
        "hud.flash", "hud.strokeEnd", "hud.workMode.marker", "hud.reader.turn", "hud.seal", "hud.valueChange",
        "hud.lyric.position.y", "hud.lyric.opacity", "hud.lyric.transform.scale"]

    /// What the HUD's close keeps under the module and the centre overlay:
    /// entrances and exits already playing, a pop, a cover or poster
    /// cross-fade, a module's own one-shot motions, and the finite fades and
    /// rises of the dim, the confirm bar and a toast leaving, and the finite
    /// fades and side slides of a list folding out (Map & Operation's tabs and
    /// cards). They all end inside the close instead of jumping to their end
    /// state at its start.
    static let closeKeys: Set<String> = entranceKeys.union(exitKeys).union(moduleMotionKeys).union([
        "hud.pop", crossFadeKey, "hud.opacity", "hud.transform.translation.x", "hud.transform.translation.y",
        "hud.filters.confirmBlur.inputRadius", "hud.filters.confirmDim.inputEV"])

    /// The leave: .13 s to transparent while moving −0.6 × the new direction.
    /// Holds its end state; the caller removes the layer when the swap happens.
    static func leave(_ layer: CALayer, toward offset: CGPoint, env: HUDDesignEnvironment, key: String = "hud.leave") {
        guard !env.reducesMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = (layer.presentation() ?? layer).opacity; fade.toValue = 0
        var animations: [CAAnimation] = [fade]
        for (axis, distance) in [("x", -0.6 * offset.x), ("y", -0.6 * offset.y)] where distance != 0 {
            let move = CABasicAnimation(keyPath: "transform.translation." + axis)
            move.fromValue = 0; move.toValue = distance; move.isAdditive = true
            animations.append(move)
        }
        let group = CAAnimationGroup()
        group.animations = animations; group.duration = HUDDuration.leave; group.timingFunction = HUDEasing.ease
        group.fillMode = .forwards; group.isRemovedOnCompletion = false
        layer.add(group, forKey: key)
    }

    /// The HUD close's fade: as long as the opening's `reveal` (the whole close
    /// when shorter), timed to end exactly when the close of `length` ends.
    static func closingFade(ending length: CFTimeInterval, reveal: CFTimeInterval) -> (delay: CFTimeInterval, duration: CFTimeInterval) {
        let length = length.isFinite ? max(0, length) : 0
        let duration = min(reveal.isFinite ? max(0, reveal) : 0, length)
        return (length - duration, duration)
    }

    /// Keeps a layer transparent until the caller removes `key` (a page that
    /// has left and must not return before its entrance). Not motion, so it
    /// also applies with Reduce Motion.
    static func hold(_ layer: CALayer, key: String) {
        let hold = CABasicAnimation(keyPath: "opacity")
        hold.fromValue = 0; hold.toValue = 0; hold.duration = 1
        hold.fillMode = .forwards; hold.isRemovedOnCompletion = false
        layer.add(hold, forKey: key)
    }

    enum WipeOrigin { case left, top, bottom, centerX }

    /// clip-path wipes (flick, menuIn, tabOn, bandIn, the Terra relief's
    /// build): a temporary mask grows from `origin`; the mask is removed when it finishes, so a settled layer
    /// never pays for offscreen masking.
    static func wipe(_ layer: CALayer, from origin: WipeOrigin, duration: CFTimeInterval,
                     timing: CAMediaTimingFunction = HUDEasing.standard, delay: CFTimeInterval = 0,
                     fadeFrom: Float? = nil, env: HUDDesignEnvironment, key: String = "hud.wipe") {
        removeWipe(layer, key: key)
        guard !env.reducesMotion else { return }
        let (mask, grow) = maskWipe(layer, from: origin, duration: duration, timing: timing)
        let begin = delay != 0 ? layer.convertTime(CACurrentMediaTime(), from: nil) + delay : 0
        if delay != 0 { grow.beginTime = begin; grow.fillMode = .backwards }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak layer, weak mask] in
            guard let layer, let mask, layer.mask === mask else { return }
            perform { layer.mask = nil }
        }
        mask.add(grow, forKey: key)
        if let fadeFrom {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = fadeFrom * layer.opacity; fade.toValue = layer.opacity
            fade.duration = duration; fade.timingFunction = timing
            if delay != 0 { fade.beginTime = begin; fade.fillMode = .backwards }
            layer.add(fade, forKey: key + ".fade")
        }
        CATransaction.commit()
    }

    /// A wipe whose grow the caller places (the map intro's ticks, which
    /// repeat, stand still and carry on): the mask is put on `layer` as
    /// `wipe` puts it and stays until `removeWipe` or the layer's next wipe,
    /// and `place` gets the grow (from nothing to the whole layer over
    /// `duration` with `timing`, not yet added) with the mask, to add it to
    /// the mask inside the caller's own groups and keys.
    static func wipe(_ layer: CALayer, from origin: WipeOrigin, duration: CFTimeInterval,
                     timing: CAMediaTimingFunction = HUDEasing.standard, env: HUDDesignEnvironment,
                     placing place: (_ grow: CABasicAnimation, _ mask: CALayer) -> Void) {
        removeWipe(layer)
        guard !env.reducesMotion else { return }
        let (mask, grow) = maskWipe(layer, from: origin, duration: duration, timing: timing)
        place(grow, mask)
    }

    /// A wipe's mask, put on `layer`, and its grow (not yet added).
    private static func maskWipe(_ layer: CALayer, from origin: WipeOrigin, duration: CFTimeInterval,
                                 timing: CAMediaTimingFunction) -> (mask: CALayer, grow: CABasicAnimation) {
        let anchor: CGPoint
        switch origin {
        case .left: anchor = CGPoint(x: 0, y: 0.5)
        case .top: anchor = CGPoint(x: 0.5, y: 0)
        case .bottom: anchor = CGPoint(x: 0.5, y: 1)
        case .centerX: anchor = CGPoint(x: 0.5, y: 0.5)
        }
        let mask = wipeMask(over: layer, anchor: anchor)
        layer.mask = mask
        let grow = CABasicAnimation(keyPath: wipeAxis(origin))
        grow.fromValue = 0; grow.toValue = 1; grow.duration = duration; grow.timingFunction = timing
        return (mask, grow)
    }

    /// Stops every animation in a subtree, its masks' too (a map surface
    /// going inactive: nothing animates while it is hidden).
    static func removeAnimations(in layer: CALayer) {
        layer.removeAllAnimations()
        if let mask = layer.mask { removeAnimations(in: mask) }
        layer.sublayers?.forEach { removeAnimations(in: $0) }
    }

    /// The other side of a `wipe` from `origin` (not `.centerX`) over the
    /// same bounds, `duration` and `timing`: `layer` keeps only the part the
    /// wipe has not reached yet (its mask shrinks toward the far side), so a
    /// layer under the wiped one never shows through it. The mask stays at
    /// nothing when it ends: the caller hides the layer, and `removeWipe` or
    /// the layer's next `wipe` takes it off.
    static func wipeAway(_ layer: CALayer, from origin: WipeOrigin, duration: CFTimeInterval,
                         timing: CAMediaTimingFunction = HUDEasing.standard, env: HUDDesignEnvironment, key: String = "hud.wipe") {
        guard !env.reducesMotion else { return }
        let anchor: CGPoint
        switch origin {
        case .left: anchor = CGPoint(x: 1, y: 0.5)
        case .top: anchor = CGPoint(x: 0.5, y: 1)
        case .bottom: anchor = CGPoint(x: 0.5, y: 0)
        case .centerX: preconditionFailure("A wipe from the centre leaves two sides")
        }
        let mask = wipeMask(over: layer, anchor: anchor), axis = wipeAxis(origin)
        perform { mask.setValue(0, forKeyPath: axis); layer.mask = mask }
        let shrink = CABasicAnimation(keyPath: axis)
        shrink.fromValue = 1; shrink.toValue = 0; shrink.duration = duration; shrink.timingFunction = timing
        mask.add(shrink, forKey: key)
    }

    /// A wipe's mask: the layer's size, anchored at `anchor` (unit point).
    private static func wipeMask(over layer: CALayer, anchor: CGPoint) -> CALayer {
        let mask = HUDLayer.plain("hud.wipe.mask")
        mask.backgroundColor = HUDColor.black(1)
        let bounds = layer.bounds
        mask.anchorPoint = anchor
        mask.bounds = CGRect(origin: .zero, size: bounds.size)
        mask.position = CGPoint(x: bounds.minX + bounds.width * anchor.x, y: bounds.minY + bounds.height * anchor.y)
        return mask
    }

    private static func wipeAxis(_ origin: WipeOrigin) -> String {
        origin == .top || origin == .bottom ? "transform.scale.y" : "transform.scale.x"
    }

    static func removeWipe(_ layer: CALayer, key: String = "hud.wipe") {
        layer.removeAnimation(forKey: key + ".fade")
        if layer.mask?.name == "hud.wipe.mask" { perform { layer.mask = nil } }
    }

    /// ruleIn: scaleX(0) → none. The layer's anchor sets the origin (left or centre).
    static func grow(_ layer: CALayer, duration: CFTimeInterval, delay: CFTimeInterval = 0,
                     timing: CAMediaTimingFunction = HUDEasing.standard, env: HUDDesignEnvironment, key: String = "hud.grow") {
        layer.removeAnimation(forKey: key)
        guard !env.reducesMotion else { return }
        let grow = CABasicAnimation(keyPath: "transform.scale.x")
        grow.fromValue = 0; grow.toValue = 1; grow.duration = duration; grow.timingFunction = timing
        if delay != 0 { grow.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay; grow.fillMode = .backwards }
        layer.add(grow, forKey: key)
    }

    /// pop: scale(.4) rotate(−12°), transparent → rest.
    static func pop(_ layer: CALayer, duration: CFTimeInterval = HUDDuration.pop, delay: CFTimeInterval = 0, env: HUDDesignEnvironment) {
        layer.removeAnimation(forKey: "hud.pop")
        guard !env.reducesMotion else { return }
        let group = popGroup(duration: duration, opacity: layer.opacity)
        if delay > 0 { group.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay; group.fillMode = .backwards }
        layer.add(group, forKey: "hud.pop")
    }

    /// `pop` for each layer in turn on the list stagger (`staggerDelay`), with
    /// one animation built for layers at the same opacity (Core Animation
    /// copies it as each layer takes it, replacing a pop still playing). The
    /// layers share one time space (siblings in one tree, as a sector's dots).
    static func popStaggered(_ layers: [CALayer], duration: CFTimeInterval = HUDDuration.pop, env: HUDDesignEnvironment) {
        guard !env.reducesMotion else { layers.forEach { $0.removeAnimation(forKey: "hud.pop") }; return }
        guard let first = layers.first else { return }
        let now = first.convertTime(CACurrentMediaTime(), from: nil)
        var opacity = first.opacity, group = popGroup(duration: duration, opacity: opacity)
        group.fillMode = .backwards
        for (index, layer) in layers.enumerated() {
            if layer.opacity != opacity {
                opacity = layer.opacity; group = popGroup(duration: duration, opacity: opacity); group.fillMode = .backwards
            }
            group.beginTime = now + staggerDelay(index)
            layer.add(group, forKey: "hud.pop")
        }
    }

    private static func popGroup(duration: CFTimeInterval, opacity: Float) -> CAAnimationGroup {
        let scale = CABasicAnimation(keyPath: "transform.scale"); scale.fromValue = 0.4; scale.toValue = 1
        let rotate = CABasicAnimation(keyPath: "transform.rotation.z")
        rotate.fromValue = -12 * CGFloat.pi / 180; rotate.toValue = 0; rotate.isAdditive = true
        let fade = CABasicAnimation(keyPath: "opacity"); fade.fromValue = 0; fade.toValue = opacity
        let group = CAAnimationGroup()
        group.animations = [scale, rotate, fade]; group.duration = duration; group.timingFunction = HUDEasing.snap
        return group
    }
}

/// Shell positions of the modules (spec Appendix A, stage px). The direction of
/// a module switch points from the previous module's place to the new one's.
enum HUDShellPosition {
    static let discCentre = CGPoint(x: 975, y: 575)
    static let travel: CGFloat = 44

    static func position(_ module: HUDModule) -> CGPoint {
        switch module {
        case .system: return CGPoint(x: 417, y: 396)
        case .display: return CGPoint(x: 376, y: 520)
        case .hotkeys: return CGPoint(x: 357, y: 655)
        case .about: return CGPoint(x: 380, y: 784)
        case .notes: return CGPoint(x: 1444, y: 416)
        case .fileShelf: return CGPoint(x: 1550, y: 413)
        case .clipboard: return CGPoint(x: 1485, y: 520)
        case .archive: return CGPoint(x: 1592, y: 515)
        case .mediaAssembly: return CGPoint(x: 1485, y: 621)
        case .minigame: return CGPoint(x: 1593, y: 616)
        case .nowPlaying: return CGPoint(x: 1442, y: 730)
        case .volume: return CGPoint(x: 1552, y: 725)
        case .projection: return CGPoint(x: 1381, y: 837)
        case .reader: return CGPoint(x: 1490, y: 833)
        case .workMode: return CGPoint(x: 1330, y: 945)
        case .calendar: return CGPoint(x: 1440, y: 945)
        case .map: return CGPoint(x: 1290, y: 1050)
        case .eventLog: return CGPoint(x: 1400, y: 1050)
        case .profile: return CGPoint(x: 540, y: 900)
        case .account: return CGPoint(x: 1360, y: 1150)
        case .power: return CGPoint(x: 960, y: 805)
        case .addApp: return CGPoint(x: 1320, y: 1250)
        // OEM: the second column of the last row, beside Add App; its own
        // point, so a switch from Map travels
        case .oem: return CGPoint(x: 1430, y: 1250)
        case .storage: return CGPoint(x: 837, y: 906)
        case .activityMonitor: return CGPoint(x: 1100, y: 900)
        }
    }

    /// normalize(B − A) × 44; the first module of a session starts from the disc centre.
    static func entranceOffset(from previous: HUDModule?, to next: HUDModule) -> CGPoint {
        offset(from: previous.map(position) ?? discCentre, to: position(next))
    }

    static func offset(from a: CGPoint, to b: CGPoint) -> CGPoint {
        let dx = b.x - a.x, dy = b.y - a.y, length = hypot(dx, dy)
        guard length > 0.001 else { return .zero }
        return CGPoint(x: dx / length * travel, y: dy / length * travel)
    }

    /// Inside a module: forward from the right, back from the left, or vertical.
    static func subpageOffset(dx: CGFloat, dy: CGFloat = 0) -> CGPoint {
        offset(from: .zero, to: CGPoint(x: dx, y: dy))
    }
}
