import AppKit
import QuartzCore

/// The map's side of an operation's focus session (DESIGN §4, Focus timer):
/// the session itself is Work Mode's countdown (`WorkModeController`, so
/// System Focus, tracked work time and the Event Log follow as for any
/// countdown), owned by the operation that DEPLOY started (`WorkModeOwner`).
/// This reads the shared controller, starts and ends the map's own session
/// and reports changes; it never resets a session it does not own.
final class MapOperationFocus {
    let controller: WorkModeController
    /// Every change of the shared session (each displayed second while a
    /// viewer shows it); `finished` is the owner of a countdown that just
    /// ran out, nil otherwise.
    var onChange: ((_ finished: WorkModeOwner?) -> Void)?
    private var observer: UUID?
    /// A replace's idle step between ending one session and starting the
    /// next is not reported: the map applies the result once.
    private var applying = false
    private var last: WorkModeSnapshot

    init(controller: WorkModeController) {
        self.controller = controller
        last = controller.snapshot
        observer = controller.observe { [weak self] in self?.controllerChanged() }
    }

    deinit { if let observer { controller.removeObserver(observer) } }

    var snapshot: WorkModeSnapshot { controller.snapshot }
    /// The operation whose session runs or is paused; nil for the user's own
    /// session, a finished countdown or none.
    var session: WorkModeOwner? {
        let value = controller.snapshot
        return value.isActive ? value.owner : nil
    }

    /// DEPLOY: ends whatever session runs, is paused or finished and starts
    /// the operation's countdown with its own focus length, as one change for
    /// the map. The map asks first while another session runs or is paused
    /// (D34) and leaves the operation's own session as it is.
    func replaceAndDeploy(_ operation: MapOperation, code: String, sector: String) {
        applying = true
        controller.chooseCountdown(seconds: operation.focusSeconds, owner: WorkModeOwner(id: operation.id, code: code, sector: sector))
        controller.start()
        applying = false
        controllerChanged()
    }

    /// Ends the operation's running or paused session (a clear, END, a
    /// delete); anything else is left alone. Returns whether it ended.
    @discardableResult func end(_ operation: UUID) -> Bool { controller.reset(ifOwnedBy: operation) }

    /// The owning operation's current code and sector (a reorder, a branch,
    /// a new cycle's start), so Work Mode and the Event Log name it as the
    /// map does. Not reported back: the map's own edit pass shows it.
    func relabel(_ operation: UUID, code: String, sector: String) {
        applying = true
        controller.relabelOwner(operation, code: code, sector: sector)
        applying = false
        last = controller.snapshot
    }

    /// The bar shows the session (one-second updates while any viewer shows it).
    func setViewing(_ viewing: Bool, by viewer: AnyObject) { controller.setVisible(viewing, for: viewer) }

    private func controllerChanged() {
        guard !applying else { return }
        let value = controller.snapshot
        let finished = last.phase == .running && value.phase == .completed ? value.owner : nil
        last = value
        onChange?(finished)
    }
}

/// The focus bar at the top of the disc while an operation's session runs
/// (the demo's `#focus`): OPERATION, the code on its plate, the title and
/// the FOCUS LINK chip (PAUSED, or Work Mode's Focus warning); the time
/// left in Work Mode's digits with the demo's voice waveform beside them
/// (`MapOperationFocusWave`, D77: played by Core Animation, nothing per
/// frame), its bars in the theme colour up to the session's progress; the
/// current step with STEP COMPLETE and END. It stays on the dark map, so it
/// keeps the dark Theme's colours (the buttons follow Theme). Page content
/// of the Map module, built in one pass; a tick changes the digits and the
/// waveform's lit part in place.
final class MapOperationFocusBar {
    /// What the bar shows.
    struct Look: Equatable {
        var code: String
        var title: String
        var time: String
        var progress: CGFloat
        var paused: Bool
        /// `STEP 01/03  33%`.
        var stepKey: String
        /// The first unchecked item, or Mark as cleared.
        var stepText: String
        /// The step is a checklist item (user text, redacted in Recording mode).
        var stepIsItem: Bool
        var canStep: Bool
        var redacted: Bool
        /// Work Mode's Focus problem, shown as its warning button.
        var warning: WorkModeCanvas.FocusWarning?
    }

    let layer = HUDLayer.plain("map.focus")
    private(set) var look: Look
    private(set) var isConcealed = false
    var onStep: (() -> Void)?
    var onEnd: (() -> Void)?
    var onWarning: (() -> Void)?
    /// The controls changed (concealed, shown, the warning button came or went).
    var onControlsChanged: (() -> Void)?

    private weak var page: HUDDesignPage?
    private let env: HUDDesignEnvironment
    private let key: HUDTextLayer
    private let plate = HUDLayer.plain("map.focus.plate")
    private let code: HUDTextLayer
    private let title: HUDTextLayer
    private let chip: HUDChip
    private let digits: HUDTextLayer
    private let wave: MapOperationFocusWave
    private let stepKey: HUDTextLayer
    private let stepText: HUDTextLayer
    private let step: HUDButton
    private let end: HUDButton
    private var warning: HUDIconButton?
    private var titleBar: CALayer?, stepBar: CALayer?
    private let stepLine: CGRect
    private static var ds: CGFloat { MapOperationMetric.demoScale }

    /// The bar's frame (box px): centred on the disc, `Focus.top` into the box.
    static var frame: CGRect {
        typealias F = MapOperationMetric.Focus
        let ds = Self.ds, width = F.width * ds
        let height = (F.topRowTop + F.plateHeight + F.midTop + F.midHeight + F.midBottom + F.bottomTop + F.bottomBottom) * ds
            + F.hairline + HUDButton.Size.small.height
        return CGRect(x: HUDCentreBackdrop.centre.x - width / 2, y: F.top, width: width, height: height)
    }

    init(page: HUDDesignPage, look: Look, env: HUDDesignEnvironment) {
        typealias F = MapOperationMetric.Focus
        let ds = Self.ds, dark = HUDTheme.dark, frame = Self.frame
        self.page = page; self.look = look; self.env = env
        let keyStyle = HUDTextStyle(size: F.keySize * ds, weight: .bold, color: dark.description, tracking: F.keyTracking, uppercase: true)
        key = HUDTextLayer(L10n.text("OPERATION", "OPERATION"), style: keyStyle)
        code = HUDTextLayer(style: HUDTextStyle(size: F.plateSize * ds, weight: .bold, color: HUDColor.nearBlack, tracking: F.plateTracking), alignment: .center)
        // The title is the user's text: shown as typed, as on the panel and the cards.
        var titleStyle = keyStyle
        titleStyle.uppercase = false
        title = HUDTextLayer(style: titleStyle)
        chip = HUDChip(L10n.text("FOCUS LINK", "专注连接"), variant: .yellow, env: env)
        digits = HUDTextLayer(style: HUDTextStyle(size: F.digitsSize * ds, weight: .medium, color: HUDColor.white(1), tabular: true))
        stepKey = HUDTextLayer(style: HUDTextStyle(size: F.stepKeySize * ds, weight: .bold, color: HUDColor.yellow, tracking: F.stepKeyTracking, uppercase: true))
        stepText = HUDTextLayer(style: HUDTextStyle(size: F.stepSize * ds, weight: .medium, color: dark.textOnDark))
        step = HUDButton(id: "map.focus.step", title: L10n.text("STEP COMPLETE", "完成步骤"), icon: .check, kind: .primary, size: .small, env: env)
        end = HUDButton(id: "map.focus.end", title: L10n.text("END", "结束"), kind: .secondary, size: .small, env: env)
        step.place(at: .zero); end.place(at: .zero)
        let inset = F.inset * ds
        // The middle row: the two marks, the digits, the waveform.
        let midTop = (F.topRowTop + F.plateHeight + F.midTop) * ds, midHeight = F.midHeight * ds
        let markSize = CGSize(width: F.mark.width * ds, height: F.mark.height * ds)
        let digitsLeft = inset + CGFloat(F.markCount) * (markSize.width + F.markGap * ds)
        let barLeft = inset + F.digitsWidth * ds + F.midGap * ds
        wave = MapOperationFocusWave(frame: CGRect(x: barLeft, y: midTop, width: frame.width - inset - barLeft, height: midHeight), env: env)
        // The bottom row under its rule.
        let ruleY = midTop + midHeight + F.midBottom * ds
        let rowTop = ruleY + F.hairline + F.bottomTop * ds, buttonHeight = HUDButton.Size.small.height
        let stepHeight = F.stepSize * ds * F.stepLineHeight
        stepLine = CGRect(x: inset, y: rowTop + (buttonHeight - stepHeight) / 2, width: 0, height: stepHeight)
        HUDMotion.perform {
            layer.frame = frame
            layer.backgroundColor = MapOperationPalette.focusPlate
            layer.borderWidth = F.hairline; layer.borderColor = dark.separator
            layer.shadowColor = MapOperationPalette.focusShadow; layer.shadowOpacity = 1
            layer.shadowOffset = F.shadowOffset; layer.shadowRadius = F.shadowRadius
            layer.shadowPath = CGPath(rect: CGRect(origin: .zero, size: frame.size), transform: nil)
            plate.backgroundColor = dark.titleText
            plate.addSublayer(code)
            for index in 0..<F.markCount {
                let mark = HUDLayer.plain("map.focus.mark")
                mark.frame = CGRect(x: inset + CGFloat(index) * (markSize.width + F.markGap * ds), y: midTop + (midHeight - markSize.height) / 2,
                                    width: markSize.width, height: markSize.height)
                mark.borderWidth = F.markRing; mark.borderColor = dark.description
                var skew = CATransform3DIdentity; skew.m21 = tan(-F.markSkew * .pi / 180)
                mark.transform = skew
                layer.addSublayer(mark)
            }
            digits.lineFrame = CGRect(x: digitsLeft, y: midTop + (midHeight - F.digitsSize * ds) / 2, width: barLeft - digitsLeft, height: F.digitsSize * ds)
            let rule = HUDLayer.plain("map.focus.rule")
            rule.frame = CGRect(x: 0, y: ruleY, width: frame.width, height: F.hairline)
            rule.backgroundColor = HUDColor.notch
            end.layer.frame.origin = CGPoint(x: frame.width - inset - end.layer.bounds.width, y: rowTop)
            step.layer.frame.origin = CGPoint(x: end.layer.frame.minX - F.bottomGap * ds - step.layer.bounds.width, y: rowTop)
            [key, plate, title, chip.layer, digits, wave.layer, rule, stepKey, stepText, step.layer, end.layer].forEach(layer.addSublayer)
        }
        step.onActivate = { [weak self] in self?.onStep?() }
        end.onActivate = { [weak self] in self?.onEnd?() }
        end.label = L10n.text("End the focus session", "结束专注")
        // The warning button joins the page as it is made (`updateWarning`).
        apply(look, force: true)
        page.add([step, end])
        env.applyScale(to: layer)
    }

    /// STEP COMPLETE, END and the Focus warning button while shown.
    var controls: [HUDControl] { isConcealed ? [] : allControls }
    /// Every control the bar has, shown or concealed.
    private var allControls: [HUDControl] { [step, end] + (warning.map { [$0] } ?? []) }

    /// The top row for VoiceOver: OPERATION and the code, the title (or
    /// Redacted in Recording mode) and PAUSED while Work Mode pauses it.
    var summary: String {
        var parts = [key.text + " " + look.code]
        if !look.title.isEmpty { parts.append(look.redacted ? L10n.text("Redacted", "已隐藏") : look.title) }
        if look.paused { parts.append(L10n.text("PAUSED", "已暂停")) }
        return parts.joined(separator: ", ")
    }
    /// The top row's rect in the bar (VoiceOver's frame for `summary`).
    var topRow: CGRect {
        typealias F = MapOperationMetric.Focus
        return CGRect(x: 0, y: F.topRowTop * Self.ds, width: layer.bounds.width, height: F.plateHeight * Self.ds)
    }

    /// The bar's digits on screen (tests).
    var timeForTesting: String { digits.text }
    var digitsLayer: CALayer { digits }
    var waveForTesting: MapOperationFocusWave { wave }
    var stepButtonForTesting: HUDButton { step }
    var endButtonForTesting: HUDButton { end }
    var warningForTesting: HUDIconButton? { warning }

    /// A tick or an edit: what changed, in place.
    func update(_ next: Look) { apply(next, force: false) }

    private func apply(_ next: Look, force: Bool) {
        let old = look
        look = next
        if force || next.time != old.time { HUDMotion.perform { digits.text = next.time } }
        if force || next.progress != old.progress { wave.setProgress(next.progress) }
        if force || next.code != old.code || next.title != old.title || next.paused != old.paused || next.redacted != old.redacted
            || next.warning != old.warning {
            layOutTop(next)
        }
        if force || next.stepKey != old.stepKey || next.stepText != old.stepText || next.stepIsItem != old.stepIsItem || next.redacted != old.redacted {
            layOutStep(next)
        }
        if force || next.canStep != old.canStep { step.isEnabled = next.canStep }
    }

    /// OPERATION, the code plate, the title (capped) and the chip or the
    /// warning button at the right.
    private func layOutTop(_ look: Look) {
        typealias F = MapOperationMetric.Focus
        let ds = Self.ds, inset = F.inset * ds, gap = F.topGap * ds, rowTop = F.topRowTop * ds, rowHeight = F.plateHeight * ds
        let width = layer.bounds.width
        chip.setTitle(look.paused ? L10n.text("PAUSED", "已暂停") : L10n.text("FOCUS LINK", "专注连接"))
        updateWarning(look)
        let trailing = warning.map { $0.layer.bounds.width } ?? chip.layer.bounds.width
        let keyWidth = ceil(key.preferredWidth)
        let codeWidth = ceil(HUDText.width(look.code, code.textStyle)) + 2 * F.platePadding * ds
        let titleLeft = inset + keyWidth + gap + codeWidth + gap
        let titleWidth = max(0, min(F.titleWidth * ds, width - inset - trailing - gap - titleLeft))
        let keyHeight = F.keySize * ds
        let titleFrame = CGRect(x: titleLeft, y: rowTop + (rowHeight - keyHeight) / 2, width: titleWidth, height: keyHeight)
        HUDMotion.perform {
            key.lineFrame = CGRect(x: inset, y: rowTop + (rowHeight - keyHeight) / 2, width: keyWidth + 1, height: keyHeight)
            plate.frame = CGRect(x: inset + keyWidth + gap, y: rowTop, width: codeWidth, height: rowHeight)
            code.text = look.code
            code.lineFrame = CGRect(x: 0, y: (rowHeight - F.plateSize * ds) / 2, width: codeWidth, height: F.plateSize * ds)
            title.text = look.title
            title.lineFrame = titleFrame
            titleBar?.removeFromSuperlayer(); titleBar = nil
            title.isHidden = look.redacted
            if look.redacted {
                let bar = HUDRedaction.bar(replacing: titleFrame, style: title.textStyle, width: min(titleWidth, HUDRedaction.width(for: look.title)), env: env)
                layer.addSublayer(bar); titleBar = bar
            }
            chip.layer.isHidden = warning != nil
            chip.layer.frame.origin = CGPoint(x: width - inset - chip.layer.bounds.width, y: rowTop + (rowHeight - chip.layer.bounds.height) / 2)
            if let warning {
                warning.layer.frame.origin = CGPoint(x: width - inset - warning.layer.bounds.width, y: rowTop + (rowHeight - warning.layer.bounds.height) / 2)
            }
        }
    }

    /// Work Mode's Focus warning button takes the chip's place while a Focus problem is reported.
    private func updateWarning(_ look: Look) {
        let before = controls
        if let shown = look.warning {
            if let warning { warning.label = shown.label }
            else {
                let button = WorkModeCanvas.focusWarningButton(id: "map.focus.warning", warning: shown, env: env)
                button.onActivate = { [weak self] in self?.onWarning?() }
                HUDMotion.perform { layer.addSublayer(button.layer) }
                env.applyScale(to: button.layer)
                warning = button
                if !isConcealed { page?.add(button) }
            }
        } else if let shown = warning {
            warning = nil
            shown.clearInteractionState()
            page?.remove(shown)
            HUDMotion.perform { shown.layer.removeFromSuperlayer() }
        }
        if controls.map(ObjectIdentifier.init) != before.map(ObjectIdentifier.init) { onControlsChanged?() }
    }

    /// The step key and its text (a redaction bar for an item in Recording
    /// mode), up to STEP COMPLETE; the buttons' labels follow.
    private func layOutStep(_ look: Look) {
        typealias F = MapOperationMetric.Focus
        let ds = Self.ds
        HUDMotion.perform { stepKey.text = look.stepKey }
        let keyWidth = ceil(stepKey.preferredWidth)
        let textLeft = stepLine.minX + keyWidth + F.stepGap * ds
        let textFrame = CGRect(x: textLeft, y: stepLine.minY, width: max(0, step.layer.frame.minX - F.bottomGap * ds - textLeft), height: stepLine.height)
        let hidden = look.redacted && look.stepIsItem
        HUDMotion.perform {
            stepKey.lineFrame = CGRect(x: stepLine.minX, y: stepLine.minY + (stepLine.height - F.stepKeySize * ds) / 2, width: keyWidth + 1, height: F.stepKeySize * ds)
            stepText.text = look.stepText
            stepText.lineFrame = textFrame
            stepText.isHidden = hidden
            stepBar?.removeFromSuperlayer(); stepBar = nil
            if hidden {
                let bar = HUDRedaction.bar(replacing: textFrame, style: stepText.textStyle, width: min(textFrame.width, HUDRedaction.width(for: look.stepText)), env: env)
                layer.addSublayer(bar); stepBar = bar
            }
        }
        step.label = L10n.text("Complete step: \(hidden ? look.stepKey : look.stepText)", "完成步骤：\(hidden ? look.stepKey : look.stepText)")
    }

    /// The waveform plays while the countdown runs on screen (the canvas
    /// says when: shown, not under a panel, the module active, not paused,
    /// ambient motion on); otherwise it stands still. Never under Reduce Motion.
    func setWaving(_ on: Bool) { wave.setPlaying(on) }

    /// The wipe from the left as it comes in (the demo's `wipeIn`; none under Reduce Motion).
    func playEntrance() {
        HUDMotion.wipe(layer, from: .left, duration: HUDDuration.titleWipe, fadeFrom: 0, env: env)
    }

    /// Hidden under an open panel: it fades out and its controls leave the
    /// page at once (they come back with it), as the list does.
    func setConcealed(_ concealed: Bool, animated: Bool) {
        guard concealed != isConcealed else { return }
        isConcealed = concealed
        for control in allControls {
            if concealed { control.clearInteractionState(); page?.remove(control) }
            else if page?.controls.contains(where: { $0 === control }) == false { page?.add(control) }
        }
        HUDMotion.animate(layer, "opacity", to: Float(concealed ? 0 : 1), duration: animated ? MapOperationDuration.listFade : 0,
                          timing: HUDEasing.ease, env: env)
        onControlsChanged?()
    }

    /// The session ended: the controls leave at once, the waveform stands
    /// still and the bar fades out (one hidden under a panel goes at once).
    func dismiss(animated: Bool) {
        allControls.forEach { $0.clearInteractionState(); page?.remove($0) }
        wave.setPlaying(false)
        let host = layer
        guard animated, !env.reducesMotion, !isConcealed else { HUDMotion.perform { host.removeFromSuperlayer() }; return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { HUDMotion.perform { host.removeFromSuperlayer() } }
        HUDMotion.animate(host, "opacity", to: Float(0), duration: MapOperationDuration.listFade, timing: HUDEasing.ease, env: env)
        CATransaction.commit()
    }

    /// Over the bar (box px): presses there are not map presses.
    func covers(_ point: CGPoint) -> Bool { !isConcealed && layer.frame.contains(point) }
}

/// The focus bar's voice waveform beside the digits (the demo's `#wave` and
/// `waveLoop`, index.src.html:2019-2025): thin bars on a middle line, tall
/// under a soft hump that sways left and right and down to a dotted line
/// beyond it, the bars up to the session's progress in the theme colour and
/// the rest white. Core Animation plays it (D77), so the app does nothing
/// per frame: each colour is one replicator whose single bar loops through
/// precomputed heights (the demo's carrier and noise), every copy delayed so
/// neighbours show the carrier's next phase and other noise, and the hump is
/// the bars' animated mask, clipping them as the demo's envelope scales
/// them. A tick moves the lit part's edge once a second; each replicator
/// makes only its own columns (the lit one's bar stands at its last column,
/// its time shifted so every column keeps its phase). Still (paused, off
/// screen, Reduce Motion, ambient motion off) the hump stands in the middle
/// over one frame of the loop: each column's height at the loop's start,
/// scaled by the envelope as the demo's are, drawn once as a shape per
/// colour in place of the replicators.
final class MapOperationFocusWave {
    let layer = HUDLayer.plain("map.focus.wave")
    private let hump = CAShapeLayer()
    /// The theme-colour bars up to the progress, and the white ones after it.
    private let lit = HUDLayer.plain("map.focus.wave.lit"), rest = HUDLayer.plain("map.focus.wave.rest")
    private let copies: [CAReplicatorLayer]
    private let bars: [CALayer]
    /// The still frame, one shape per colour (the same bars, clipped as the copies are).
    private let stills: [CAShapeLayer]
    /// The still frame's bar heights (box px), from the left.
    let stillHeightsForTesting: [CGFloat]
    /// One column's pitch (box px) and how many there are; the bars' width.
    private let pitch: CGFloat, columns: Int, barWidth: CGFloat
    private let swayReach: CGFloat
    private let env: HUDDesignEnvironment
    private static let loopKey = "map.focus.wave"
    private typealias F = MapOperationMetric.Focus

    init(frame: CGRect, env: HUDDesignEnvironment) {
        self.env = env
        let canvas = F.waveCanvas, unitX = frame.width / canvas.width, unitY = frame.height / canvas.height
        let pitch = F.waveStep * unitX, columns = Int(ceil(canvas.width / F.waveStep)), barWidth = F.waveBar * unitX
        self.pitch = pitch; self.columns = columns; self.barWidth = barWidth
        swayReach = F.waveSway * unitX
        let reach = Self.reach * unitY
        copies = [CAReplicatorLayer(), CAReplicatorLayer()]
        bars = [HUDLayer.plain("map.focus.wave.bar"), HUDLayer.plain("map.focus.wave.bar")]
        stills = [CAShapeLayer(), CAShapeLayer()]
        // The still frame: column c shows the height its copy has at the loop's
        // start (it runs its delay behind the rightmost), times the envelope.
        let loop = Self.barLoop.duration, delay = Self.columnDelay
        let heights = (0..<columns).map { c -> CGFloat in
            let behind = Double(columns - 1 - c) * delay
            let at = (loop - behind.truncatingRemainder(dividingBy: loop)).truncatingRemainder(dividingBy: loop)
            let x = CGFloat(c) * pitch + barWidth / 2, dx = (x - frame.width / 2) / unitX / F.waveSpread
            return max(F.waveFloor, Self.heights[Int(at / MapOperationDuration.waveFrame) % Self.heights.count] * Self.reach * exp(-dx * dx)) * unitY
        }
        stillHeightsForTesting = heights
        let still = CGMutablePath()
        for (c, height) in heights.enumerated() {
            still.addRect(CGRect(x: CGFloat(c) * pitch, y: (frame.height - height) / 2, width: barWidth, height: height))
        }
        HUDMotion.perform {
            layer.frame = frame
            layer.mask = hump
            hump.frame = CGRect(x: -swayReach, y: 0, width: frame.width + 2 * swayReach, height: frame.height)
            hump.path = Self.humpPath(size: hump.bounds.size, unitX: unitX, unitY: unitY)
            hump.fillColor = HUDColor.black(1)
            for (index, (clip, colour)) in [(lit, MapOperationPalette.focusWaveLit), (rest, MapOperationPalette.focusWave)].enumerated() {
                let copy = copies[index], bar = bars[index]
                clip.masksToBounds = true
                copy.name = "map.focus.wave.copies"
                copy.frame = CGRect(origin: .zero, size: frame.size)
                // The first bar stands at the right: the delayed copies carry the carrier leftwards, as the demo's.
                copy.instanceTransform = CATransform3DMakeTranslation(-pitch, 0, 0)
                copy.instanceDelay = Self.columnDelay
                bar.bounds = CGRect(x: 0, y: 0, width: barWidth, height: reach)
                bar.position = CGPoint(x: column(columns - 1), y: frame.height / 2)
                bar.backgroundColor = colour
                copy.isHidden = true
                let shape = stills[index]
                shape.frame = CGRect(origin: .zero, size: frame.size)
                shape.path = still
                shape.fillColor = colour
                copy.addSublayer(bar); clip.addSublayer(copy); clip.addSublayer(shape); layer.addSublayer(clip)
            }
        }
        setProgress(0)
    }

    /// A column's middle (box px, from the left).
    private func column(_ index: Int) -> CGFloat { CGFloat(index) * pitch + barWidth / 2 }

    /// The lit part's edge, between the last bar left of `progress` and the
    /// next (the demo colours a bar by x / width < progress). The white bars
    /// are the first copies from the right; the lit ones start at the last
    /// lit column, delayed by the columns to its right.
    func setProgress(_ progress: CGFloat) {
        let litColumns = min(columns, Int(ceil(min(1, max(0, progress)) * layer.bounds.width / pitch)))
        let edge = litColumns == 0 ? 0 : min(layer.bounds.width, CGFloat(litColumns) * pitch - (pitch - barWidth) / 2)
        let size = layer.bounds.size
        HUDMotion.perform {
            lit.frame = CGRect(x: 0, y: 0, width: edge, height: size.height)
            rest.frame = CGRect(x: edge, y: 0, width: size.width - edge, height: size.height)
            copies[1].frame.origin = CGPoint(x: -edge, y: 0)
            stills[1].frame.origin = CGPoint(x: -edge, y: 0)
            copies[0].instanceCount = litColumns
            copies[0].timeOffset = -Double(columns - litColumns) * Self.columnDelay
            copies[1].instanceCount = columns - litColumns
            if litColumns > 0 { bars[0].position.x = column(litColumns - 1) }
        }
    }

    /// Plays the loops (`on`, never under Reduce Motion) or stops them; a
    /// HUD's close that took them leaves `isPlaying` false, so they come back.
    func setPlaying(_ on: Bool) {
        let play = on && !env.reducesMotion
        // Shown by what is asked, not by the loops (a close that took them leaves the bars, not the still frame).
        HUDMotion.perform {
            copies.forEach { $0.isHidden = !play }
            stills.forEach { $0.isHidden = play }
        }
        guard play != isPlaying else { return }
        guard play else {
            bars.forEach { $0.removeAnimation(forKey: Self.loopKey) }
            hump.removeAnimation(forKey: Self.loopKey)
            return
        }
        // Begun whole loops ago, so even the last column, delayed most, already
        // plays; both from the same moment, without the lit copies' shift.
        let loop = Self.barLoop.duration, ahead = ceil(Double(columns) * Self.columnDelay / loop) * loop
        for (bar, copy) in zip(bars, copies) {
            let animation = Self.barLoop.copy() as! CAKeyframeAnimation
            animation.beginTime = bar.convertTime(CACurrentMediaTime(), from: nil) - copy.timeOffset - ahead
            bar.add(animation, forKey: Self.loopKey)
        }
        let sway = CABasicAnimation(keyPath: "position.x")
        let middle = hump.position.x
        sway.fromValue = middle - swayReach; sway.toValue = middle + swayReach
        sway.duration = MapOperationDuration.waveSway / 2; sway.autoreverses = true; sway.repeatCount = .infinity
        sway.timingFunction = HUDEasing.easeInOut
        // From the middle, moving right (the demo's 350 + 150 sin(ph × 0.4) from ph = 0).
        sway.timeOffset = sway.duration / 2
        hump.add(sway, forKey: Self.loopKey)
    }

    var isPlaying: Bool { hump.animation(forKey: Self.loopKey) != nil }
    /// The loops on the waveform now: the two bars' and the hump's (tests).
    var loopCount: Int { (bars + [hump]).filter { $0.animation(forKey: Self.loopKey) != nil }.count }
    var litWidthForTesting: CGFloat { lit.bounds.width }
    /// The still frame shows in place of the replicated bars.
    var showsStillForTesting: Bool { stills.allSatisfy { !$0.isHidden } && copies.allSatisfy(\.isHidden) }
    /// The copies each colour makes (lit, white).
    var instancesForTesting: (lit: Int, rest: Int, columns: Int) { (copies[0].instanceCount, copies[1].instanceCount, columns) }

    /// The tallest bar (canvas units): the carrier's crest plus the noise at its largest.
    private static var reach: CGFloat { (F.waveCarrier + 0.5) * F.wavePeak + 0.5 * F.waveNoise }
    /// The carrier's angular speed, and the delay between neighbouring
    /// copies: one column's phase plus a whole turn, so neighbours stand far
    /// apart in the loop and show unrelated noise, as the demo's per-frame hash.
    private static var carrierSpeed: Double { 2 * .pi * Double(F.waveCycles) / (Double(F.waveFrames) * MapOperationDuration.waveFrame) }
    private static var columnDelay: Double { (Double(F.waveColumnPhase) + 2 * .pi) / carrierSpeed }

    /// One bar's heights over a loop (scale of `reach`): |carrier + noise| × peak + noise × `waveNoise`, at least `waveFloor`.
    private static let heights: [CGFloat] = {
        var random = SeededRandom(seed: F.waveSeed)
        return (0..<F.waveFrames).map { frame in
            let phase = 2 * Double.pi * Double(F.waveCycles) * Double(frame) / Double(F.waveFrames)
            let noise = CGFloat(random.next()) - 0.5
            let height = abs((F.waveCarrier * CGFloat(sin(phase)) + noise) * F.wavePeak + noise * F.waveNoise)
            return max(F.waveFloor, height) / reach
        }
    }()
    /// The loop through `heights`, back to the first.
    private static let barLoop: CAKeyframeAnimation = {
        let loop = CAKeyframeAnimation(keyPath: "transform.scale.y")
        loop.values = (heights + [heights[0]]).map { NSNumber(value: Double($0)) }
        loop.duration = Double(F.waveFrames) * MapOperationDuration.waveFrame
        loop.repeatCount = .infinity
        loop.timingFunction = HUDEasing.linear
        return loop
    }()

    /// The hump (canvas units scaled by `unitX`, `unitY`): the demo's
    /// envelope exp(−(dx / spread)²) times the tallest bar, centred, never
    /// thinner than the floor, across the hump layer's width.
    private static func humpPath(size: CGSize, unitX: CGFloat, unitY: CGFloat) -> CGPath {
        let path = CGMutablePath(), middle = size.height / 2, count = F.waveHumpSamples
        var top: [CGPoint] = []
        for index in 0...count {
            let x = size.width * CGFloat(index) / CGFloat(count), dx = (x - size.width / 2) / unitX / F.waveSpread
            let half = max(F.waveFloor, exp(-dx * dx) * reach) / 2 * unitY
            top.append(CGPoint(x: x, y: middle - half))
        }
        path.addLines(between: top + top.reversed().map { CGPoint(x: $0.x, y: 2 * middle - $0.y) })
        path.closeSubpath()
        return path
    }
}
