import AppKit
import QuartzCore

/// The map intro's cover (DESIGN §2, the demo's `boot`), shared by Map &
/// Operation's Terra map and OEM: the black cover, the CRT line, the hatched
/// loader (its stripes, brackets, plate, caption, ticks and count), the
/// signal's dropout, the hold and the end. It is built from the app's motion:
/// the CRT line is `HUDMotion.wipe` from the centre over `HUDDuration.bandIn`
/// with `HUDEasing.snap` (as `HUDBootLog` draws it) and the dropout is
/// `HUDDeploymentFlicker`. Step timings are `MapOperationDuration`'s, sizes
/// `MapOperationMetric.Intro`'s and colours `MapOperationPalette`'s. Every
/// track is a Core Animation track (no timer) whose key `owns` claims, and the
/// layers' model values hold the state the tracks end in.
///
/// The cover waits for the load's outcome (`Showing`): until then the plate
/// keeps its first line, the stripes run, and the count and the ticks repeat
/// the first part of their run. Loaded, the plate changes to its second line
/// (no earlier than `introCommence`), the count carries on to 100, and the
/// rest follows as it does from `introCommence` in a run loaded in time: the
/// cover fades from `introReveal` and the intro ends at `introEnd`, both later
/// by as much as the load was. The map's own build plays under the cover from
/// `Showing.buildStart`, with the shared scan line (`sweep`), fade (`fadeIn`)
/// and marks' entrance (`enterMark`).
enum MapIntro {
    static let key = "map.intro"
    typealias D = MapOperationDuration

    private typealias Layout = MapOperationMetric.Intro
    private typealias Palette = MapOperationPalette

    /// An intro track (the end of the HUD's open keeps these running, and a skip removes them).
    static func owns(_ name: String) -> Bool { name.hasPrefix(key) || name == HUDDeploymentFlicker.animationKey }

    /// How the cover starts.
    enum Form {
        /// The full opening: the disc goes black at once and the white CRT
        /// line opens before the loader comes in at `introLoader`.
        case opening
        /// In the map's place: no CRT line; the black comes in over
        /// `OEMRules.Scene.switchFade` (the cross-fade of OEM's own line), then
        /// the loader comes in as the opening's does at `introLoader`.
        case inPlace
        /// Under Reduce Motion: a still plate with no track. The count stands
        /// at the download's share (or 000), the failure line shows on
        /// failure, and the cover goes at once when loaded.
        case still
    }

    /// The lines one showing draws, built when it plays (so a language
    /// change between showings is followed).
    struct Texts {
        /// The plate's first line, its second once loaded, and the caption.
        let uplink: String, commence: String, caption: String
        /// Takes the second line's place when the load fails (nil: the map never fails).
        let failure: String?

        /// Map & Operation's lines.
        static var mapOperation: Texts {
            Texts(uplink: L10n.text("ESTABLISHING UPLINK", "正在建立连接"), commence: L10n.text("COMMENCE BRIEFING", "开始任务简报"),
                  caption: L10n.text("TERRA_CARTOGRAPHY / SURVEY NET", "泰拉测绘 / 勘测网络"), failure: nil)
        }

        /// OEM's lines: Talos-II's survey, with UPLINK FAILED for a failed load.
        static var oem: Texts {
            Texts(uplink: L10n.text("ESTABLISHING UPLINK", "正在建立连接"), commence: L10n.text("COMMENCE SURVEY", "开始勘测"),
                  caption: L10n.text("TALOS_II_CARTOGRAPHY / SURVEY NET", "塔卫二测绘 / 勘测网络"),
                  failure: L10n.text("UPLINK FAILED", "连接失败"))
        }
    }

    /// The first part of the count's run, which repeats while the cover waits
    /// (000 to 080, the ticks to four fifths), and the rest of it, played
    /// once the plate has changed (to 100).
    static let pass = D.introCommence - D.introLoader
    static let carry = D.introLoader + D.introFill - D.introCommence

    /// Starts the cover on `cover`, which fills `frame` in its superlayer,
    /// `delay` from now. It then waits for the load's outcome, given to the
    /// returned showing; `ended` runs once it has played to its end and gone.
    static func playCover(_ form: Form, on cover: CALayer, frame: CGRect, texts: Texts, delay: CFTimeInterval = 0,
                          env: HUDDesignEnvironment, ended: @escaping () -> Void) -> Showing {
        let ds = MapOperationMetric.demoScale, now = CACurrentMediaTime()
        // In the map's place the loader comes in once the black has: its steps
        // are the opening's, timed from a start `introLoader` before that.
        let start = form == .inPlace ? now + delay + OEMRules.Scene.switchFade - D.introLoader : now + delay
        let wait = start - now

        HUDMotion.perform {
            cover.sublayers?.forEach { $0.removeFromSuperlayer() }
            cover.isHidden = false; cover.opacity = form == .still ? 1 : 0
            cover.backgroundColor = HUDColor.black(1)
            cover.frame = frame
        }
        let centre = CGPoint(x: cover.bounds.midX, y: cover.bounds.midY)

        if form == .opening {
            // The CRT power-on line.
            let crt = HUDLayer.plain("map.intro.crt")
            HUDMotion.perform {
                crt.bounds = CGRect(x: 0, y: 0, width: Layout.crtWidth * ds, height: Layout.crtHeight * ds)
                crt.position = centre; crt.backgroundColor = HUDColor.white(1); crt.opacity = 0
                cover.addSublayer(crt)
            }
            HUDMotion.wipe(crt, from: .centerX, duration: HUDDuration.bandIn, timing: HUDEasing.snap, delay: wait, env: env, key: key)
            let flash = CAKeyframeAnimation(keyPath: "opacity")
            flash.values = [1, 1, 0]; flash.keyTimes = [0, NSNumber(value: Layout.crtShowShare), 1]; flash.duration = D.introCRT
            flash.beginTime = cover.convertTime(start, from: nil); flash.fillMode = .backwards
            crt.add(flash, forKey: key + ".fade")
        }

        // The hatched loader: shown by its own track, its signal (the content,
        // at full opacity, so the dropout has something to drop) flickers in.
        let loader = HUDLayer.plain("map.intro.loader"), signal = HUDLayer.plain("map.intro.signal")
        let size = CGSize(width: Layout.loader.width * ds, height: Layout.loader.height * ds)
        var parts: Showing.Parts?
        HUDMotion.perform {
            loader.bounds = CGRect(origin: .zero, size: size); loader.position = centre; loader.opacity = form == .still ? 1 : 0
            signal.frame = loader.bounds
            loader.addSublayer(signal)
            cover.addSublayer(loader)
            func scaled(_ rect: CGRect) -> CGRect { CGRect(x: rect.minX * ds, y: rect.minY * ds, width: rect.width * ds, height: rect.height * ds) }
            let bars = HUDLayer.plain("map.intro.bars")
            bars.frame = scaled(Layout.bars); bars.masksToBounds = true
            // The stripes at `stripeAngle`, `stripeWidth` wide every `stripePitch`, from top left to bottom right.
            let stripes = HUDLayer.shape("map.intro.stripes")
            stripes.anchorPoint = .zero
            stripes.frame = CGRect(x: -Layout.stripePitch * 2 * ds, y: 0, width: bars.bounds.width + Layout.stripePitch * 4 * ds, height: bars.bounds.height)
            stripes.path = HUDShape.hazardBands(size: stripes.bounds.size, period: Layout.stripePitch * ds, band: Layout.stripeWidth * ds,
                                                lean: 1 / tan(Layout.stripeAngle * .pi / 180))
            stripes.fillColor = Palette.introStripes
            bars.addSublayer(stripes)
            // The ends fade into the cover (the demo's `.bars::after`).
            let fade = HUDLayer.gradient("map.intro.barsFade")
            fade.frame = bars.bounds; fade.startPoint = CGPoint(x: 0, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 0.5)
            fade.colors = [HUDColor.black(1), HUDColor.black(0), HUDColor.black(0), HUDColor.black(1)]
            fade.locations = [0, Layout.barsFadeShare, 1 - Layout.barsFadeShare, 1].map { NSNumber(value: Double($0)) }
            bars.addSublayer(fade)
            signal.addSublayer(bars)
            for left in [true, false] {
                let bracket = HUDLayer.shape("map.intro.bracket")
                let w = Layout.bracketWidth * ds, h = Layout.bracketHeight * ds
                bracket.frame = CGRect(x: left ? Layout.bracketInset * ds : size.width - Layout.bracketInset * ds - w, y: 0, width: w, height: h)
                let path = CGMutablePath()
                path.addLines(between: left ? [CGPoint(x: w, y: 0), CGPoint(x: 0, y: 0), CGPoint(x: 0, y: h), CGPoint(x: w, y: h)]
                                            : [CGPoint(x: 0, y: 0), CGPoint(x: w, y: 0), CGPoint(x: w, y: h), CGPoint(x: 0, y: h)])
                bracket.path = path; bracket.fillColor = nil
                bracket.strokeColor = HUDColor.onDarkTag; bracket.lineWidth = Layout.bracketLine * ds
                signal.addSublayer(bracket)
            }
            let plate = HUDLayer.plain("map.intro.plate")
            plate.frame = scaled(Layout.plate); plate.borderWidth = Layout.plateBorder; plate.borderColor = Palette.introPlateBorder
            signal.addSublayer(plate)
            let style = HUDTextStyle(size: Layout.plateSize * ds, weight: .bold, color: HUDColor.onDarkTag, tracking: Layout.plateTracking,
                                     uppercase: true)
            // The first line shows until an outcome takes its place (`Showing`).
            let lines = ([texts.uplink, texts.commence] + (texts.failure.map { [$0] } ?? [])).enumerated().map { index, text in
                let line = HUDTextLayer(text, style: style, alignment: .center)
                line.lineFrame = CGRect(x: 0, y: (plate.bounds.height - style.size) / 2, width: plate.bounds.width, height: style.size)
                line.opacity = index == 0 ? 1 : 0
                plate.addSublayer(line)
                return line
            }
            // The ticks fill from the left as the count runs.
            let ticks = HUDLayer.shape("map.intro.ticks")
            ticks.frame = scaled(Layout.ticks)
            ticks.path = HUDShape.tickLadder(width: ticks.bounds.width, height: ticks.bounds.height, pitch: Layout.tickPitch * ds,
                                             tick: Layout.tickWidth * ds)
            ticks.fillColor = Palette.introTicks
            signal.addSublayer(ticks)
            var fill: (grow: CABasicAnimation, mask: CALayer)?
            if form != .still {
                HUDMotion.wipe(ticks, from: .left, duration: D.introFill, timing: HUDEasing.linear, env: env) { fill = ($0, $1) }
            }
            let captionStyle = HUDTextStyle(size: Layout.captionSize * ds, weight: .regular, color: HUDTheme.dark.steel,
                                            tracking: Layout.captionTracking, uppercase: true)
            let caption = HUDTextLayer(texts.caption, style: captionStyle)
            caption.lineFrame = CGRect(x: Layout.plate.minX * ds, y: Layout.caption * ds, width: Layout.plate.width * ds * Layout.captionShare,
                                       height: captionStyle.size)
            signal.addSublayer(caption)
            // The count: one drawn frame per step, swapped by Core Animation (no timer).
            let count = HUDLayer.plain("map.intro.count")
            // The theme colour on the always-dark cover (DESIGN §5).
            let countStyle = HUDTextStyle(size: Layout.countSize * ds, weight: .bold, color: HUDColor.yellow, tracking: Layout.captionTracking,
                                          tabular: true)
            let countSize = CGSize(width: ceil(HUDText.width("000", countStyle)), height: HUDText.metrics(countStyle).height)
            let frames = (0...Layout.countSteps).compactMap { step in
                countImage(String(format: "%03d", step * 100 / Layout.countSteps), style: countStyle, size: countSize, scale: env.renderScale)
            }
            count.frame = CGRect(origin: CGPoint(x: Layout.plate.maxX * ds - countSize.width, y: Layout.caption * ds), size: countSize)
            count.contents = frames.last; count.contentsGravity = .resize
            signal.addSublayer(count)
            env.applyScale(to: loader)
            parts = Showing.Parts(cover: cover, loader: loader, stripes: stripes, lines: lines, count: count, frames: frames,
                                  ticks: ticks, fill: fill)
        }
        let showing = Showing(form, start: start, parts: parts!, ended: ended)
        if form != .still { HUDDeploymentFlicker.apply(to: [signal], opening: true, delay: wait + D.introLoader) }
        return showing
    }

    /// One showing of the cover, owned by the map that plays it. It takes
    /// the load's outcome and holds, weakly, the layers that outcome changes.
    /// Each outcome becomes tracks in phase with the ones it follows: a track
    /// that was open ends where the outcome takes over, and what takes over
    /// starts there without filling backwards, so it never covers what came
    /// before. An outcome before `introCommence` waits for it.
    final class Showing {
        /// The layers a showing changes, as built.
        struct Parts {
            let cover: CALayer, loader: CALayer, stripes: CALayer
            /// The plate's first line, its second and the failure line (if any).
            let lines: [CALayer]
            let count: CALayer
            /// The count's steps, 000 to 100 (`introFill` runs through all of them).
            let frames: [CGImage]
            let ticks: CAShapeLayer
            /// The ticks' grow and the mask it plays on (none in the still form).
            let fill: (grow: CABasicAnimation, mask: CALayer)?
        }

        /// What the count and the ticks do, at a phase of their `introFill` run:
        /// repeat the run's first part from it, stand at it, or carry on from it to the end.
        private enum Fill { case repeating(CFTimeInterval), standing(CFTimeInterval), carrying(CFTimeInterval) }

        let form: Form
        /// The media time the cover's steps are timed from: the opening's
        /// start, or `introLoader` before the loader comes in in the map's place.
        let start: CFTimeInterval
        /// The count's steps, 000 to 100.
        let frames: [CGImage]
        private weak var cover: CALayer?, loader: CALayer?, stripes: CALayer?, count: CALayer?, ticks: CAShapeLayer?, mask: CALayer?
        private weak var uplink: CALayer?, commenceLine: CALayer?, failureLine: CALayer?
        private let grow: CABasicAnimation?
        /// `start`, and when the cover's hold began, in the cover's time.
        private let base: CFTimeInterval, holdBegin: CFTimeInterval
        private let ended: () -> Void
        /// The plate's lines in order (0 the first, 1 the second, 2 the failure
        /// line), each from its time in seconds from `start`.
        private var plate: [(line: Int, from: CFTimeInterval)] = [(0, D.introLoader)]
        /// The fill's state since `from` (seconds from `start`), under the key its `segment` names.
        private var fill: (state: Fill, from: CFTimeInterval, segment: Int) = (.repeating(0), D.introLoader, 0)
        /// When the plate changed to its second line, in seconds from `start` (nil until loaded).
        private var commence: CFTimeInterval?
        private(set) var hasFailed = false

        fileprivate init(_ form: Form, start: CFTimeInterval, parts: Parts, ended: @escaping () -> Void) {
            self.form = form; self.start = start; self.ended = ended
            frames = parts.frames
            cover = parts.cover; loader = parts.loader; stripes = parts.stripes; count = parts.count; ticks = parts.ticks
            mask = parts.fill?.mask; grow = parts.fill?.grow
            uplink = parts.lines.first; commenceLine = parts.lines.dropFirst().first; failureLine = parts.lines.dropFirst(2).first
            base = parts.cover.convertTime(start, from: nil)
            let now = CACurrentMediaTime()
            holdBegin = parts.cover.convertTime(form == .inPlace ? start + D.introLoader - OEMRules.Scene.switchFade : now, from: nil)
            guard form != .still else { showStill(phase: 0); return }
            HUDMotion.perform {
                holdCover(until: nil)
                showLoader(until: nil)
                runStripes(until: nil)
                placeFill(fill.state, from: fill.from, until: nil, segment: fill.segment)
            }
        }

        /// The cover is up and still this showing's (a newer one has not replaced it).
        var isShown: Bool {
            guard let cover, let loader else { return false }
            return !cover.isHidden && loader.superlayer === cover
        }

        var isLoaded: Bool { commence != nil }

        /// The start the map's build is timed from once loaded: the build
        /// plays as in a run loaded in time from it (later than `start` by as
        /// much as the load was). None in the still form, which builds nothing.
        var buildStart: CFTimeInterval? { commence.map { start + ($0 - D.introCommence) } }

        /// The view is ready at `time`: the plate changes to its second line,
        /// the count and the ticks carry on to their end over `carry`, and
        /// the cover fades and ends as from `introCommence` in a run loaded in
        /// time. In the still form the cover goes at once. Each outcome's
        /// model values and tracks land in one commit.
        func loaded(at time: CFTimeInterval = CACurrentMediaTime()) {
            guard isShown, commence == nil else { return }
            guard form != .still else { finish(); return }
            let change = changeTime(time), late = change - D.introCommence
            commence = change
            HUDMotion.perform {
                showPlate(1, from: change)
                changeFill(to: .carrying(phase(at: change)), at: change)
                holdCover(until: late + D.introReveal)
                showLoader(until: late + D.introReveal)
                runStripes(until: late + D.introReveal)
                markEnd(at: late + D.introEnd)
            }
        }

        /// The load failed at `time`: the failure line takes the second line's
        /// place and the cover stays, still moving (the count and the ticks
        /// repeat again from where they stand). A later `loaded` replaces it.
        func failed(at time: CFTimeInterval = CACurrentMediaTime()) {
            guard isShown, commence == nil, !hasFailed, failureLine != nil else { return }
            hasFailed = true
            let change = changeTime(time)
            HUDMotion.perform {
                showPlate(2, from: change)
                if form != .still, case .standing(let phase) = fill.state { changeFill(to: .repeating(phase), at: change) }
            }
        }

        /// The share (0 to 1) of a download that is in: the count and the
        /// ticks stand where the run's first part stands at that share (000
        /// to 080) until the outcome. Ignored once failed or loaded.
        func share(_ value: Double) {
            guard isShown, commence == nil, !hasFailed, value.isFinite else { return }
            let phase = min(max(value, 0), 1) * pass
            guard form != .still else { showStill(phase: phase); return }
            // The same share again (the page syncs on every change) leaves the tracks as they are.
            if case .standing(let current) = fill.state, current == phase { return }
            HUDMotion.perform { changeFill(to: .standing(phase), at: CACurrentMediaTime() - start) }
        }

        /// An outcome at `time` changes the plate then, but no earlier than
        /// `introCommence` (seconds from `start`).
        private func changeTime(_ time: CFTimeInterval) -> CFTimeInterval { max(time - start, D.introCommence) }

        private func at(_ time: CFTimeInterval) -> CFTimeInterval { base + time }

        /// The cover stays black until `reveal` (seconds from `start`; nil:
        /// until the outcome), then fades to the model's 0 over `introCoverFade`.
        /// In the map's place it first comes in over `switchFade`, eased as that cross-fade is.
        private func holdCover(until reveal: CFTimeInterval?) {
            guard let cover else { return }
            let comesIn = form == .inPlace ? OEMRules.Scene.switchFade : 0
            let track: CAAnimation
            if let reveal {
                let time = at(reveal), total = max(0.001, time - holdBegin + D.introCoverFade)
                let hold = CAKeyframeAnimation(keyPath: "opacity")
                hold.values = (comesIn > 0 ? [0] : []) + [1, 1, 0]
                hold.keyTimes = ((comesIn > 0 ? [0] : []) + [comesIn, max(0, time - holdBegin), total]).map { NSNumber(value: $0 / total) }
                if comesIn > 0 { hold.timingFunctions = [HUDEasing.easeInOut, HUDEasing.linear, HUDEasing.linear] }
                hold.duration = total
                track = hold
            } else if comesIn > 0 {
                let enter = keep("opacity", at: 1)
                enter.fromValue = 0; enter.duration = comesIn; enter.timingFunction = HUDEasing.easeInOut
                track = enter
            } else { track = keep("opacity", at: 1) }
            track.beginTime = holdBegin
            cover.add(track, forKey: key)
        }

        /// The loader shows from `introLoader` until `reveal` (seconds from
        /// `start`; nil: until the outcome).
        private func showLoader(until reveal: CFTimeInterval?) {
            guard let loader else { return }
            guard let reveal else {
                let show = keep("opacity", at: 1)
                show.beginTime = at(D.introLoader)
                loader.add(show, forKey: key)
                return
            }
            let show = CAKeyframeAnimation(keyPath: "opacity")
            show.values = [0, 1, 1]
            show.keyTimes = [0, NSNumber(value: D.introLoader / reveal), 1]
            show.calculationMode = .discrete
            show.duration = reveal; show.beginTime = at(0); show.fillMode = .both
            loader.add(show, forKey: key)
        }

        /// The stripes travel two pitches per `introStripeTravel` until
        /// `reveal` (seconds from `start`; nil: until the outcome).
        private func runStripes(until reveal: CFTimeInterval?) {
            guard let stripes else { return }
            let travel = CABasicAnimation(keyPath: "transform.translation.x")
            travel.fromValue = 0; travel.toValue = Layout.stripePitch * 2 * MapOperationMetric.demoScale; travel.duration = D.introStripeTravel
            travel.repeatCount = reveal.map { Float($0 / D.introStripeTravel) } ?? .infinity; travel.beginTime = at(0)
            stripes.add(travel, forKey: key)
        }

        /// Line `index` shows from `time` (seconds from `start`): each line's
        /// track keeps the plate's whole history from the loader's start, and
        /// its model value is what shows after it.
        private func showPlate(_ index: Int, from time: CFTimeInterval) {
            plate.append((index, time))
            let span = time - D.introLoader
            for (line, layer) in [uplink, commenceLine, failureLine].enumerated() {
                guard let layer else { continue }
                let shown = plate.map { $0.line == line }
                HUDMotion.perform { layer.opacity = shown.last == true ? 1 : 0 }
                guard form != .still, span > 0 else { continue }
                let track = CAKeyframeAnimation(keyPath: "opacity")
                track.values = shown.map { $0 ? 1 : 0 }
                track.keyTimes = plate.map { NSNumber(value: ($0.from - D.introLoader) / span) }
                track.calculationMode = .discrete
                track.duration = span; track.beginTime = at(D.introLoader); track.fillMode = .backwards
                layer.add(track, forKey: key)
            }
        }

        /// Where the fill stands at `time` (seconds from `start`), in its run.
        private func phase(at time: CFTimeInterval) -> CFTimeInterval {
            switch fill.state {
            case .standing(let phase): return phase
            case .carrying: return D.introFill
            case .repeating(let offset):
                let run = max(0, time - fill.from) + offset
                // A pass that ends at `time` stands at its end (080), not at the next one's start.
                return run - pass * max(0, (run / pass - 1).rounded(.up))
            }
        }

        /// The fill so far ends at `time` (seconds from `start`) and `next` takes over there.
        private func changeFill(to next: Fill, at time: CFTimeInterval) {
            placeFill(fill.state, from: fill.from, until: time, segment: fill.segment)
            fill = (next, time, fill.segment + 1)
            placeFill(next, from: time, until: nil, segment: fill.segment)
        }

        /// The count's and the ticks' tracks for `state` from `from` until
        /// `until` (seconds from `start`; nil: until the next change): each
        /// the whole run (the count's 11 steps, the ticks' grow) in a group
        /// that repeats, stands or carries it on.
        private func placeFill(_ state: Fill, from: CFTimeInterval, until: CFTimeInterval?, segment: Int) {
            let counting = CAKeyframeAnimation(keyPath: "contents")
            counting.values = frames; counting.calculationMode = .discrete; counting.duration = D.introFill
            let name = key + ".fill.\(segment)"
            let runs: [(CALayer?, CAAnimation?)] = [(count, counting), (mask, grow)]
            for (layer, run) in runs {
                guard let layer, let run else { continue }
                if let until, until <= from { layer.removeAnimation(forKey: name); continue }
                let inner = run.copy() as! CAAnimation, group = CAAnimationGroup()
                switch state {
                case .repeating(let offset):
                    group.duration = pass; group.timeOffset = offset
                    if let until { group.repeatDuration = until - from } else { group.repeatCount = .infinity }
                case .standing(let phase):
                    inner.speed = 0; inner.timeOffset = phase
                    group.duration = until.map { $0 - from } ?? pass
                    if until == nil { group.repeatCount = .infinity }
                case .carrying(let phase):
                    let speed = (D.introFill - phase) / carry
                    inner.speed = Float(speed); inner.beginTime = -phase / speed
                    group.duration = carry
                }
                group.animations = [inner]
                group.beginTime = at(from)
                // The first pass fills back to the cover's start (the loader is
                // not shown then); later ones start where they start.
                if segment == 0 { group.fillMode = .backwards }
                layer.add(group, forKey: name)
            }
        }

        /// The still form's count and ticks at `phase` of their run.
        private func showStill(phase: CFTimeInterval) {
            guard let count, let ticks else { return }
            let step = min(frames.count - 1, Int(phase / D.introFill * Double(frames.count)))
            let ds = MapOperationMetric.demoScale
            HUDMotion.perform {
                count.contents = frames.indices.contains(step) ? frames[step] : nil
                ticks.path = HUDShape.tickLadder(width: ticks.bounds.width * phase / D.introFill, height: ticks.bounds.height,
                                                 pitch: Layout.tickPitch * ds, tick: Layout.tickWidth * ds)
            }
        }

        /// A still track marks the end at `time` (seconds from `start`): when
        /// it completes with no newer hold on the cover, the cover goes.
        private func markEnd(at time: CFTimeInterval) {
            guard let cover else { return }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak cover, ended] in
                guard let cover, cover.animation(forKey: key) == nil else { return }
                MapIntro.hide(cover)
                ended()
            }
            // A still track that only marks the end (opacity belongs to the hold).
            let end = CABasicAnimation(keyPath: "zPosition")
            end.fromValue = cover.zPosition; end.toValue = cover.zPosition
            end.duration = max(0.001, start + time - CACurrentMediaTime())
            cover.add(end, forKey: key + ".end")
            CATransaction.commit()
        }

        /// The cover goes and its owner hears that the intro is over.
        private func finish() {
            if let cover { MapIntro.hide(cover) }
            ended()
        }
    }

    /// The cover hides and lets go of its layers.
    static func hide(_ cover: CALayer) {
        HUDMotion.perform { cover.isHidden = true; cover.sublayers?.forEach { $0.removeFromSuperlayer() } }
    }

    /// A track that keeps `keyPath` at `value` until it is replaced or removed
    /// (the cover's open wait).
    private static func keep(_ keyPath: String, at value: Any) -> CABasicAnimation {
        let keep = CABasicAnimation(keyPath: keyPath)
        keep.fromValue = value; keep.toValue = value
        keep.fillMode = .forwards; keep.isRemovedOnCompletion = false
        return keep
    }

    /// The scan line sweeps up `rect` (in its superlayer) over `introBuild`
    /// from `start + introReveal`, `height` high and running `overrun` past
    /// each side, fading over its last part; it hides again when its sweep
    /// ends (or is removed).
    static func sweep(_ scan: CAGradientLayer, over rect: CGRect, height: CGFloat, overrun: CGFloat, start: CFTimeInterval) {
        HUDMotion.perform {
            scan.isHidden = false; scan.opacity = 0
            scan.startPoint = CGPoint(x: 0, y: 0.5); scan.endPoint = CGPoint(x: 1, y: 0.5)
            scan.colors = [HUDColor.white(0), Palette.introScan, HUDColor.white(0)]
            scan.bounds = CGRect(x: 0, y: 0, width: rect.width + 2 * overrun, height: height)
            scan.position = CGPoint(x: rect.midX, y: rect.minY)
        }
        let sweep = CABasicAnimation(keyPath: "position.y")
        sweep.fromValue = rect.maxY; sweep.toValue = rect.minY
        let shine = CAKeyframeAnimation(keyPath: "opacity")
        shine.values = [1, 1, 0]; shine.keyTimes = [0, NSNumber(value: Layout.scanFadeShare), 1]
        let track = CAAnimationGroup(); track.animations = [sweep, shine]
        track.duration = D.introBuild; track.timingFunction = HUDEasing.standard
        track.beginTime = scan.convertTime(start, from: nil) + D.introReveal; track.fillMode = .backwards
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak scan] in
            guard let scan, scan.animation(forKey: key) == nil else { return }
            HUDMotion.perform { scan.isHidden = true }
        }
        scan.add(track, forKey: key)
        CATransaction.commit()
    }

    /// A layer fades in over `introOutlineFade` from `start + introOutlines`
    /// (the outlines and names that come in with the build).
    static func fadeIn(_ layer: CALayer, start: CFTimeInterval) {
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0; fadeIn.toValue = layer.opacity
        fadeIn.duration = D.introOutlineFade; fadeIn.beginTime = layer.convertTime(start, from: nil) + D.introOutlines
        fadeIn.fillMode = .backwards
        layer.add(fadeIn, forKey: key)
    }

    /// A mark enters as the build reaches the marks: it fades in to its
    /// opacity over `HUDDuration.entrance` from `start + introMarks`, `index`
    /// steps of the list stagger (`HUDMotion.staggerDelay`) after the first.
    static func enterMark(_ mark: CALayer, start: CFTimeInterval, index: Int) {
        let enter = CABasicAnimation(keyPath: "opacity")
        enter.fromValue = 0; enter.toValue = mark.opacity
        enter.duration = HUDDuration.entrance; enter.timingFunction = HUDEasing.standard
        enter.beginTime = mark.convertTime(start, from: nil) + D.introMarks + HUDMotion.staggerDelay(index); enter.fillMode = .backwards
        mark.add(enter, forKey: key)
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
        HUDArtwork.image("map.intro.count.\(text).\(HUDColor.paletteGeneration)", size: size, scale: scale) { context, size in
            HUDArtwork.draw(text, style: style, in: CGRect(origin: .zero, size: size), ctx: context)
        }
    }
}
