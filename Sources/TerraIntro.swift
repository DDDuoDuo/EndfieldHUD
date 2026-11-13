import AppKit
import QuartzCore

/// The Terra intro's motion (DESIGN §2, the demo's `boot`), built from the
/// app's motion: the CRT line is `HUDMotion.wipe` from the centre over
/// `HUDDuration.bandIn` with `HUDEasing.snap` (as `HUDBootLog` draws it), the
/// loader's signal drops out with `HUDDeploymentFlicker`, the relief builds
/// with a wipe from the bottom, and the marks enter on `HUDMotion.staggerDelay`.
/// Step timings are `MapOperationDuration`'s, sizes `MapOperationMetric.Intro`'s
/// and colours `MapOperationPalette`'s. Everything is a finite Core Animation
/// track whose key `owns` claims; the layers' model values hold the end state.
///
/// Two parts share one start (media time): the cover, which needs no map
/// data, and the build, which sizes the relief's wipe, the scan line and the
/// marks from the installed data. When the data arrives after the start, the
/// build is played then, its tracks resumed in phase.
enum TerraIntro {
    static let key = "terra.intro"
    typealias D = MapOperationDuration

    private typealias Layout = MapOperationMetric.Intro
    private typealias Palette = MapOperationPalette

    /// An intro track (the end of the HUD's open keeps these running, and a skip removes them).
    static func owns(_ name: String) -> Bool { name.hasPrefix(key) || name == HUDDeploymentFlicker.animationKey }

    /// The cover, the CRT line, the loader and the intro's end, from `start`.
    static func playCover(on surface: TerraSurface, cover: CALayer, start: CFTimeInterval) {
        let env = surface.introTargets.env, ds = MapOperationMetric.demoScale
        let side = TerraProjection.side, centre = CGPoint(x: side / 2, y: side / 2)
        let delay = start - CACurrentMediaTime()
        let base = cover.convertTime(start, from: nil)
        func at(_ time: CFTimeInterval) -> CFTimeInterval { base + time }

        HUDMotion.perform {
            cover.sublayers?.forEach { $0.removeFromSuperlayer() }
            cover.isHidden = false; cover.opacity = 0
            cover.backgroundColor = HUDColor.black(1)
            cover.frame = surface.layer.bounds
        }
        // The cover stays black until the relief starts building, then fades.
        hold(cover, until: at(D.introReveal), fade: D.introCoverFade)

        // The CRT power-on line.
        let crt = HUDLayer.plain("terra.intro.crt")
        HUDMotion.perform {
            crt.bounds = CGRect(x: 0, y: 0, width: Layout.crtWidth * ds, height: Layout.crtHeight * ds)
            crt.position = centre; crt.backgroundColor = HUDColor.white(1); crt.opacity = 0
            cover.addSublayer(crt)
        }
        HUDMotion.wipe(crt, from: .centerX, duration: HUDDuration.bandIn, timing: HUDEasing.snap, delay: delay, env: env, key: key)
        let flash = CAKeyframeAnimation(keyPath: "opacity")
        flash.values = [1, 1, 0]; flash.keyTimes = [0, NSNumber(value: Layout.crtShowShare), 1]; flash.duration = D.introCRT
        flash.beginTime = at(0); flash.fillMode = .backwards
        crt.add(flash, forKey: key + ".fade")

        // The hatched loader: shown by its own track, its signal (the content,
        // at full opacity, so the dropout has something to drop) flickers in.
        let loader = HUDLayer.plain("terra.intro.loader"), signal = HUDLayer.plain("terra.intro.signal")
        let size = CGSize(width: Layout.loader.width * ds, height: Layout.loader.height * ds)
        HUDMotion.perform {
            loader.bounds = CGRect(origin: .zero, size: size); loader.position = centre; loader.opacity = 0
            signal.frame = loader.bounds
            loader.addSublayer(signal)
            cover.addSublayer(loader)
            func scaled(_ rect: CGRect) -> CGRect { CGRect(x: rect.minX * ds, y: rect.minY * ds, width: rect.width * ds, height: rect.height * ds) }
            let bars = HUDLayer.plain("terra.intro.bars")
            bars.frame = scaled(Layout.bars); bars.masksToBounds = true
            // The stripes at `stripeAngle`, `stripeWidth` wide every `stripePitch`, from top left to bottom right.
            let stripes = HUDLayer.shape("terra.intro.stripes")
            stripes.anchorPoint = .zero
            stripes.frame = CGRect(x: -Layout.stripePitch * 2 * ds, y: 0, width: bars.bounds.width + Layout.stripePitch * 4 * ds, height: bars.bounds.height)
            stripes.path = HUDShape.hazardBands(size: stripes.bounds.size, period: Layout.stripePitch * ds, band: Layout.stripeWidth * ds,
                                                lean: 1 / tan(Layout.stripeAngle * .pi / 180))
            stripes.fillColor = Palette.introStripes
            bars.addSublayer(stripes)
            // The ends fade into the cover (the demo's `.bars::after`).
            let fade = HUDLayer.gradient("terra.intro.barsFade")
            fade.frame = bars.bounds; fade.startPoint = CGPoint(x: 0, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 0.5)
            fade.colors = [HUDColor.black(1), HUDColor.black(0), HUDColor.black(0), HUDColor.black(1)]
            fade.locations = [0, Layout.barsFadeShare, 1 - Layout.barsFadeShare, 1].map { NSNumber(value: Double($0)) }
            bars.addSublayer(fade)
            let travel = CABasicAnimation(keyPath: "transform.translation.x")
            travel.fromValue = 0; travel.toValue = Layout.stripePitch * 2 * ds; travel.duration = D.introStripeTravel
            travel.repeatCount = Float(D.introReveal / D.introStripeTravel); travel.beginTime = at(0)
            stripes.add(travel, forKey: key)
            signal.addSublayer(bars)
            for left in [true, false] {
                let bracket = HUDLayer.shape("terra.intro.bracket")
                let w = Layout.bracketWidth * ds, h = Layout.bracketHeight * ds
                bracket.frame = CGRect(x: left ? Layout.bracketInset * ds : size.width - Layout.bracketInset * ds - w, y: 0, width: w, height: h)
                let path = CGMutablePath()
                path.addLines(between: left ? [CGPoint(x: w, y: 0), CGPoint(x: 0, y: 0), CGPoint(x: 0, y: h), CGPoint(x: w, y: h)]
                                            : [CGPoint(x: 0, y: 0), CGPoint(x: w, y: 0), CGPoint(x: w, y: h), CGPoint(x: 0, y: h)])
                bracket.path = path; bracket.fillColor = nil
                bracket.strokeColor = HUDColor.onDarkTag; bracket.lineWidth = Layout.bracketLine * ds
                signal.addSublayer(bracket)
            }
            let plate = HUDLayer.plain("terra.intro.plate")
            plate.frame = scaled(Layout.plate); plate.borderWidth = Layout.plateBorder; plate.borderColor = Palette.introPlateBorder
            signal.addSublayer(plate)
            let style = HUDTextStyle(size: Layout.plateSize * ds, weight: .bold, color: HUDColor.onDarkTag, tracking: Layout.plateTracking,
                                     uppercase: true)
            for (index, text) in [L10n.text("ESTABLISHING UPLINK", "正在建立连接"), L10n.text("COMMENCE BRIEFING", "开始任务简报")].enumerated() {
                let line = HUDTextLayer(text, style: style, alignment: .center)
                line.lineFrame = CGRect(x: 0, y: (plate.bounds.height - style.size) / 2, width: plate.bounds.width, height: style.size)
                plate.addSublayer(line)
                // The first line until the second takes over.
                let show = CAKeyframeAnimation(keyPath: "opacity")
                let switchAt = (D.introCommence - D.introLoader) / (D.introReveal - D.introLoader)
                show.values = index == 0 ? [1, 1, 0, 0] : [0, 0, 1, 1]
                show.keyTimes = [0, NSNumber(value: switchAt), NSNumber(value: switchAt), 1]
                show.calculationMode = .discrete
                show.duration = D.introReveal - D.introLoader; show.beginTime = at(D.introLoader); show.fillMode = .both
                show.isRemovedOnCompletion = true
                line.add(show, forKey: key)
                line.opacity = Float(index)
            }
            // The ticks fill from the left as the count runs.
            let ticks = HUDLayer.shape("terra.intro.ticks")
            ticks.frame = scaled(Layout.ticks)
            ticks.path = HUDShape.tickLadder(width: ticks.bounds.width, height: ticks.bounds.height, pitch: Layout.tickPitch * ds,
                                             tick: Layout.tickWidth * ds)
            ticks.fillColor = Palette.introTicks
            signal.addSublayer(ticks)
            HUDMotion.wipe(ticks, from: .left, duration: D.introFill, timing: HUDEasing.linear, delay: delay + D.introLoader, env: env, key: key)
            let captionStyle = HUDTextStyle(size: Layout.captionSize * ds, weight: .regular, color: HUDTheme.dark.steel,
                                            tracking: Layout.captionTracking, uppercase: true)
            let caption = HUDTextLayer(L10n.text("TERRA_CARTOGRAPHY / SURVEY NET", "泰拉测绘 / 勘测网络"), style: captionStyle)
            caption.lineFrame = CGRect(x: Layout.plate.minX * ds, y: Layout.caption * ds, width: Layout.plate.width * ds * Layout.captionShare,
                                       height: captionStyle.size)
            signal.addSublayer(caption)
            // The count: one drawn frame per step, swapped by Core Animation (no timer).
            let count = HUDLayer.plain("terra.intro.count")
            // The theme colour on the always-dark cover (DESIGN §5).
            let countStyle = HUDTextStyle(size: Layout.countSize * ds, weight: .bold, color: HUDColor.yellow, tracking: Layout.captionTracking,
                                          tabular: true)
            let countSize = CGSize(width: ceil(HUDText.width("000", countStyle)), height: HUDText.metrics(countStyle).height)
            let frames = (0...Layout.countSteps).map { step in
                countImage(String(format: "%03d", step * 100 / Layout.countSteps), style: countStyle, size: countSize, scale: env.renderScale)
            }
            count.frame = CGRect(origin: CGPoint(x: Layout.plate.maxX * ds - countSize.width, y: Layout.caption * ds), size: countSize)
            count.contents = frames.last ?? nil; count.contentsGravity = .resize
            let counting = CAKeyframeAnimation(keyPath: "contents")
            counting.values = frames.compactMap { $0 }; counting.calculationMode = .discrete
            counting.duration = D.introFill; counting.beginTime = at(D.introLoader); counting.fillMode = .backwards
            count.add(counting, forKey: key)
            signal.addSublayer(count)
            env.applyScale(to: loader)
        }
        let loaderShow = CAKeyframeAnimation(keyPath: "opacity")
        loaderShow.values = [0, 1, 1]
        loaderShow.keyTimes = [0, NSNumber(value: D.introLoader / D.introReveal), 1]
        loaderShow.calculationMode = .discrete
        loaderShow.duration = D.introReveal; loaderShow.beginTime = at(0); loaderShow.fillMode = .both
        loader.add(loaderShow, forKey: key)
        HUDDeploymentFlicker.apply(to: [signal], opening: true, delay: delay + D.introLoader)

        // The cover and the scan line leave the tree once the intro has played.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak cover, weak surface] in
            guard let cover, cover.animation(forKey: key) == nil else { return }
            HUDMotion.perform { cover.isHidden = true; cover.sublayers?.forEach { $0.removeFromSuperlayer() } }
            surface?.introEnded()
        }
        // A still track that only marks the intro's end (opacity belongs to the hold above).
        let end = CABasicAnimation(keyPath: "zPosition")
        end.fromValue = cover.zPosition; end.toValue = cover.zPosition; end.duration = max(0.001, delay + D.introEnd)
        cover.add(end, forKey: key + ".end")
        CATransaction.commit()
    }

    /// The relief builds from the bottom under a scan line, the outlines,
    /// the raised blocks and the ground's names fade in, then the marks enter
    /// one after another, all from `start` (in the past when the data came late).
    static func playBuild(on surface: TerraSurface, start: CFTimeInterval) {
        let targets = surface.introTargets, env = targets.env
        let delay = start - CACurrentMediaTime()
        HUDMotion.wipe(targets.relief, from: .bottom, duration: D.introBuild, delay: delay + D.introReveal, env: env, key: key)
        let world = targets.world, scanLayer = targets.scan
        let base = scanLayer.convertTime(start, from: nil)
        func at(_ time: CFTimeInterval) -> CFTimeInterval { base + time }
        HUDMotion.perform {
            scanLayer.isHidden = false; scanLayer.opacity = 0
            scanLayer.startPoint = CGPoint(x: 0, y: 0.5); scanLayer.endPoint = CGPoint(x: 1, y: 0.5)
            scanLayer.colors = [HUDColor.white(0), Palette.introScan, HUDColor.white(0)]
            scanLayer.bounds = CGRect(x: 0, y: 0, width: world.width + 2 * Layout.scanOverrun, height: Layout.scanHeight)
            scanLayer.position = CGPoint(x: world.midX, y: world.minY)
        }
        let sweep = CABasicAnimation(keyPath: "position.y")
        sweep.fromValue = world.maxY; sweep.toValue = world.minY
        let shine = CAKeyframeAnimation(keyPath: "opacity")
        shine.values = [1, 1, 0]; shine.keyTimes = [0, NSNumber(value: Layout.scanFadeShare), 1]
        let scan = CAAnimationGroup(); scan.animations = [sweep, shine]
        scan.duration = D.introBuild; scan.timingFunction = HUDEasing.standard
        scan.beginTime = at(D.introReveal); scan.fillMode = .backwards
        // The scan line hides again when its sweep ends (or is removed).
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak scanLayer] in
            guard let scanLayer, scanLayer.animation(forKey: key) == nil else { return }
            HUDMotion.perform { scanLayer.isHidden = true }
        }
        scanLayer.add(scan, forKey: key)
        CATransaction.commit()

        for layer in targets.overlays { fadeIn(overlay: layer, start: start) }
        for (index, mark) in targets.marks.enumerated() {
            let enter = CABasicAnimation(keyPath: "opacity")
            enter.fromValue = 0; enter.toValue = mark.opacity
            enter.duration = HUDDuration.entrance; enter.timingFunction = HUDEasing.standard
            enter.beginTime = at(D.introMarks + HUDMotion.staggerDelay(index)); enter.fillMode = .backwards
            mark.add(enter, forKey: key)
        }
    }

    /// The outlines' fade-in from `start`: the overlays at the build, and a
    /// raised block whose paint lands while it still waits.
    static func fadeIn(overlay layer: CALayer, start: CFTimeInterval) {
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0; fadeIn.toValue = layer.opacity
        fadeIn.duration = D.introOutlineFade; fadeIn.beginTime = layer.convertTime(start, from: nil) + D.introOutlines
        fadeIn.fillMode = .backwards
        layer.add(fadeIn, forKey: key)
    }

    /// The outlines have not begun to fade in yet.
    static func overlaysWait(start: CFTimeInterval) -> Bool { CACurrentMediaTime() < start + D.introOutlines }

    /// Opaque until `time`, then a fade of `fade` to the model's 0.
    private static func hold(_ layer: CALayer, until time: CFTimeInterval, fade: CFTimeInterval) {
        let start = layer.convertTime(CACurrentMediaTime(), from: nil)
        let total = max(0.001, time - start + fade)
        let show = CAKeyframeAnimation(keyPath: "opacity")
        show.values = [1, 1, 0]; show.keyTimes = [0, NSNumber(value: max(0, time - start) / total), 1]
        show.duration = total; show.beginTime = start
        layer.add(show, forKey: key)
    }

    /// Removes the intro's tracks from `layers` and their sublayers.
    static func remove(from layers: [CALayer]) {
        func strip(_ item: CALayer) {
            for name in item.animationKeys() ?? [] where owns(name) { item.removeAnimation(forKey: name) }
            item.sublayers?.forEach(strip)
        }
        layers.forEach(strip)
    }

    /// One step of the count, drawn as the HUD's other raster text is (`HUDArtwork.draw`).
    private static func countImage(_ text: String, style: HUDTextStyle, size: CGSize, scale: CGFloat) -> CGImage? {
        HUDArtwork.image("terra.intro.count.\(text).\(HUDColor.paletteGeneration)", size: size, scale: scale) { context, size in
            HUDArtwork.draw(text, style: style, in: CGRect(origin: .zero, size: size), ctx: context)
        }
    }
}
