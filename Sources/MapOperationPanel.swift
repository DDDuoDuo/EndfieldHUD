import AppKit
import QuartzCore

/// The side panel on the right of the disc (DESIGN §4; the demo's `#panel`,
/// `renderAsgPanel`, `renderOpPanel`, `renderForm` and `renderOpForm`): the
/// assignment panel (code, title, emblem, deadline bar, progress, the
/// operation rows with their branch lines, which always fit eight, + ADD
/// OPERATION, DELETE / EDIT / NEXT), the operation panel (four stars, the
/// deadline bar, the lock line, the checklist as `HUDTaskCard`s, the add row,
/// the focus length with Work Mode's picker, DELETE / EDIT / DEPLOY or NEXT)
/// and the three forms. Page content of the Map module, built in one pass
/// (`show`); edits change it in place (`update`): values in place, a list
/// whose shape changed (an operation or an item added or removed) rebuilt
/// alone. Its layers stand in box px under `layer`. The canvas owns the
/// content, the form's draft and every edit; the panel reports `Action`s.
final class MapOperationPanel {
    enum Content: Equatable {
        case assignment(UUID)
        case operation(UUID, in: UUID)
        case newAssignment
        case editAssignment(UUID)
        case editOperation(UUID, in: UUID)

        var assignment: UUID? {
            switch self {
            case .assignment(let id), .editAssignment(let id), .operation(_, let id), .editOperation(_, let id): return id
            case .newAssignment: return nil
            }
        }

        var operation: UUID? {
            switch self {
            case .operation(let id, _), .editOperation(let id, _): return id
            default: return nil
            }
        }

        var isForm: Bool {
            switch self {
            case .newAssignment, .editAssignment, .editOperation: return true
            case .assignment, .operation: return false
            }
        }

        /// Where Back, Esc, × and CANCEL go (the demo's `goUp` and `fcancel`):
        /// a form to its panel, an operation to its assignment, nil closes.
        var parent: Content? {
            switch self {
            case .assignment, .newAssignment: return nil
            case .operation(_, let assignment), .editAssignment(let assignment): return .assignment(assignment)
            case .editOperation(let id, let assignment): return .operation(id, in: assignment)
            }
        }
    }

    /// A form's values while it is open; the canvas keeps it across page rebuilds.
    struct Draft: Equatable {
        var title = ""
        var codename = ""
        var sector: String
        var deadline: HUDCalendarDay
        var operations: [String] = []
        var focus: TimeInterval = MapOperationRules.defaultFocus
    }

    enum Action {
        case back, openOperation(UUID), next(UUID), deploy(UUID), edit, delete
        case addOperation(String), toggle(Int?), removeItem(Int), addItem(String), focus(TimeInterval)
        case move(UUID, MapOperationAssignments.DropIntent)
        case submit, pickSector(HUDControl), pickDeadline(HUDControl), draft(Draft)
    }

    /// What the panel reads on each build and update.
    struct Context {
        let progress: MapOperationProgress
        let today: HUDCalendarDay
        let zone: TimeZone
        /// The store takes edits (not read-only, not archiving).
        let editable: Bool
        let redacted: Bool
        let emblem: (String) -> CGImage?
        let codes: MapOperationCodeTable?
        /// The operation whose focus session runs or is paused (its DEPLOY is off).
        let focused: UUID?
    }

    /// A progress bar: a track in `track` with a theme-colour fill from its
    /// left (anchored at the origin: its width is the share): the assignment
    /// panel's PROGRESS bar.
    static func progressBar(frame: CGRect, track color: CGColor) -> (track: CALayer, fill: CALayer) {
        let track = HUDLayer.plain("map.progress"), fill = HUDLayer.plain("map.progress.fill")
        HUDMotion.perform {
            track.frame = frame
            track.backgroundColor = color
            fill.anchorPoint = .zero
            fill.frame = CGRect(x: 0, y: 0, width: 0, height: frame.height)
            fill.backgroundColor = HUDColor.yellow
            track.addSublayer(fill)
        }
        return (track, fill)
    }

    // MARK: Pure rules

    /// The deadline bar's look (the demo's `dlBar`): cleared on time, cleared
    /// late, overdue, or the days left (TODAY on the deadline day).
    struct DeadlineLook: Equatable {
        enum Tone: Equatable { case due, onTime, late }
        let tone: Tone
        let date: String
        let note: String

        var fill: CGColor {
            switch tone {
            case .due: return HUDColor.orange
            case .onTime: return HUDColor.green
            case .late: return HUDColor.red
            }
        }
    }

    static func deadline(_ deadline: HUDCalendarDay, cleared: Date?, today: HUDCalendarDay, zone: TimeZone) -> DeadlineLook {
        let date = MapOperationFormat.date(deadline, zone: zone)
        if let cleared {
            let onTime = MapOperationAssignments.isOnTime(cleared, deadline: deadline, zone: zone)
            return DeadlineLook(tone: onTime ? .onTime : .late, date: date,
                                note: onTime ? L10n.text("ON SCHEDULE", "按时完成") : L10n.text("LATE", "逾期"))
        }
        let note = MapOperationFormat.remaining(deadline, today: today, due: { L10n.text("\($0) LEFT", "剩余\($0)") }, late: MapOperationFormat.late)
        return DeadlineLook(tone: today > deadline ? .late : .due, date: date, note: note)
    }

    /// The first open (active or overdue) operation after `operation` in list
    /// order, else the first open one (the demo's `nextOpOf`); with no
    /// operation, the assignment's first open one (its NEXT).
    static func next(after operation: UUID?, in assignment: MapAssignment, today: HUDCalendarDay) -> MapOperation? {
        let open = { (item: MapOperation) -> Bool in MapOperationAssignments.status(item, in: assignment, today: today).isOpen }
        let list = assignment.operations
        guard let operation, let index = list.firstIndex(where: { $0.id == operation }) else { return list.first(where: open) }
        return list[(index + 1)...].first(where: open) ?? list.first(where: open)
    }

    /// The moves VoiceOver offers on an operation row, since it cannot drag.
    enum RowMove: String, CaseIterable { case up, down, branch, unbranch }

    /// Each row's moves by the drag's own rule (`dropIntent`): up onto the
    /// row above, down onto the next row outside its own branch line, a
    /// little right into a branch line, nudged left out of one; only those
    /// `move` takes (it changes something).
    static func rowMoves(_ assignment: MapAssignment) -> [(id: UUID, move: RowMove, intent: MapOperationAssignments.DropIntent)] {
        assignment.operations.indices.flatMap { index in
            RowMove.allCases.compactMap { move in rowMove(move, at: index, in: assignment).map { (assignment.operations[index].id, move, $0) } }
        }
    }

    /// One row's `move`, or nil when the rule or `move` refuses it.
    static func rowMove(_ move: RowMove, at index: Int, in assignment: MapAssignment) -> MapOperationAssignments.DropIntent? {
        let list = assignment.operations
        guard list.indices.contains(index) else { return nil }
        let operation = list[index]
        let intent: MapOperationAssignments.DropIntent?
        switch move {
        case .up:
            intent = index > 0 ? MapOperationAssignments.dropIntent(source: index, hovered: index - 1, shift: 0, fraction: 0, in: list) : nil
        case .down:
            let below = list.indices.first { $0 > index && list[$0].under != operation.id }
            intent = below.flatMap { MapOperationAssignments.dropIntent(source: index, hovered: $0, shift: 0, fraction: 1, in: list) }
        case .branch:
            intent = MapOperationAssignments.dropIntent(source: index, hovered: nil, shift: MapOperationMetric.branchShift.nextUp, fraction: 0, in: list)
        case .unbranch:
            intent = operation.under == nil ? nil
                : MapOperationAssignments.dropIntent(source: index, hovered: nil, shift: -MapOperationMetric.unbranchShift.nextUp, fraction: 0, in: list)
        }
        guard let intent else { return nil }
        var moved = list
        return MapOperationAssignments.move(operation.id, relativeTo: intent.target, mode: intent.mode, in: &moved) ? intent : nil
    }

    /// A row move's VoiceOver name.
    static func label(_ move: RowMove, code: String) -> String {
        switch move {
        case .up: return L10n.text("Move \(code) up", "上移\(code)")
        case .down: return L10n.text("Move \(code) down", "下移\(code)")
        case .branch: return L10n.text("Make \(code) a branch", "将\(code)设为分支")
        case .unbranch: return L10n.text("Take \(code) out of its branch", "将\(code)移出分支")
        }
    }

    /// The panel's frame (box px): the demo's place on the disc, from the
    /// header's bottom, `Panel.height` tall.
    static var frame: CGRect {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale
        return CGRect(x: HUDCentreBackdrop.frame.minX + P.left * ds, y: HUDMetric.headerHeight + HUDMetric.rowGap,
                      width: P.width * ds, height: P.height)
    }

    /// The opaque part of the background (box px), without its transparent
    /// lead: the map neither hovers nor zooms under it.
    static var coveredFrame: CGRect {
        let frame = Self.frame, lead = MapOperationMetric.Panel.fade * MapOperationMetric.demoScale
        return CGRect(x: frame.minX + lead, y: frame.minY, width: frame.width - lead, height: frame.height)
    }

    /// The close button's frame in the panel; it stands in the transparent lead.
    private static var closeFrame: CGRect {
        typealias P = MapOperationMetric.Panel
        let side = P.close * ds
        return CGRect(x: x0 + P.closeOffset.x * ds, y: top + P.closeOffset.y * ds, width: side, height: side)
    }

    /// The close button's frame in box px.
    static var closeBoxFrame: CGRect { closeFrame.offsetBy(dx: frame.minX, dy: frame.minY) }

    /// Over the panel's opaque part or its close button (box px): the map
    /// neither hovers, zooms nor shows its cursor there.
    static func covers(_ point: CGPoint) -> Bool { coveredFrame.contains(point) || closeBoxFrame.contains(point) }

    /// The text styles the panels draw with, made on the main thread (they
    /// carry theme colours) for `prepare`.
    static var preparedStyles: [HUDTextStyle] {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale
        return [HUDType.segmented, HUDType.denseRowLabel, HUDType.denseRowCode, HUDType.label, HUDType.chip, HUDType.button,
                HUDType.field, HUDType.dropdownValue,
                HUDTextStyle(size: P.keySize * ds, weight: .regular, color: HUDColor.menuText),
                HUDTextStyle(size: P.codeSize * ds, weight: .medium, color: HUDColor.titleText),
                HUDTextStyle(size: P.titleSize * ds, weight: .bold, color: HUDColor.titleText),
                HUDTextStyle(size: P.sectionSize * ds, weight: .bold, color: HUDColor.segmentedText),
                HUDTextStyle(size: P.deadlineLabelSize * ds, weight: .bold, color: HUDColor.white(1)),
                HUDTextStyle(size: P.deadlineValueSize * ds, weight: .medium, color: HUDColor.titleText, tabular: true),
                HUDTextStyle(size: P.percentSize * ds, weight: .light, color: HUDColor.steel2, tabular: true),
                HUDTextStyle(size: P.progressSize * ds, weight: .light, color: HUDColor.titleText, tabular: true)]
            + HUDDayPicker.preparedStyles
    }

    /// What `prepare` measures each style with: Latin and the CJK scripts
    /// titles and checklists are often written in, so the fallback fonts
    /// and their glyphs load on the worker too.
    static let preparedSample = "OPERATION QR-1 100% COMPLETED 0/1 作战委托 作戦の確認 작전 의뢰"

    /// Makes the first panel of a session cost what later ones do (a worker,
    /// once the Terra page is built; the font cache is locked): the
    /// checklist cards' plates and text at the panel's width, the day picker's date
    /// patterns, and the fonts of `styles` at their size and at the backing
    /// scale. `accent` (`HUDTaskCard.accentStops`) and `locale`
    /// (`HUDCalendarGrid.locale`) are read on the main thread, as `styles` are.
    static func prepare(styles: [HUDTextStyle], accent: [CGColor], locale: Locale, width: CGFloat, language: String, scale: CGFloat) {
        HUDTaskCard.prepare(width: width, sideWidth: MapOperationMetric.Panel.checklistSide, accent: accent, scale: scale,
                            sample: preparedSample, language: language)
        // The deadline's day picker.
        HUDCalendarGrid.prepare(zone: .current, locale: locale)
        for style in styles {
            _ = HUDText.width(preparedSample, style, language: language)
            _ = HUDText.font(style, language: language, scale: scale)
        }
    }

    // MARK: State

    let slideHost = HUDLayer.plain("map.panel.host")
    let layer = HUDLayer.plain("map.panel")
    private let background = HUDLayer.gradient("map.panel.background")
    private var body = HUDLayer.plain("map.panel.body")
    private let env: HUDDesignEnvironment
    private let canvasRegister: (HUDDesignTextField) -> Void
    private let unregister: (HUDDesignTextField) -> Void
    /// The text fields the panel's parts registered with the canvas; those a
    /// part dropped are let go (`pruneFields`), so none piles up there.
    private var fields: [HUDDesignTextField] = []
    private(set) var content: Content
    private(set) var controls: [HUDControl] = []
    var onAction: ((Action) -> Void)?
    /// The owner is cutting gestures short: a row's drop saves nothing.
    var isCancelling: () -> Bool = { false }
    /// Controls left or joined the panel outside a build (the canvas updates its page and router).
    var onControlsChanged: ((_ removed: [HUDControl], _ added: [HUDControl]) -> Void)?
    private(set) var draft: Draft?

    // The parts of the shown content that change in place.
    private var keyText: HUDTextLayer?
    private var titleText: HUDTextLayer?
    private var titleBar: CALayer?
    private var emblemLayer: CALayer?
    private var deadlineBar: MapOperationDeadlineBar?
    private var stars: MapOperationStars?
    private var progress: (count: HUDTextLayer, percent: HUDTextLayer, fill: CALayer, width: CGFloat)?
    private var sectionValue: HUDTextLayer?
    private var list: OperationList?
    private var checklist: Checklist?
    private var focus: MapOperationFocusPicker?
    private var focusValue: HUDTextLayer?
    private var actions: (delete: HUDButton?, edit: HUDButton?, main: HUDButton?)
    /// The operation NEXT opens.
    private(set) var nextTarget: UUID?
    /// The operation DEPLOY starts, while it is on.
    private(set) var deployTarget: UUID?
    private var lowerTop: CGFloat = 0
    private var lowerLayers: [CALayer] = []
    private var form: MapOperationForm?

    private static var ds: CGFloat { MapOperationMetric.demoScale }
    /// The longest focus length the shared picker takes, in whole minutes (`WorkModeDuration`'s cap).
    fileprivate static var widestFocus: TimeInterval { (WorkModeDuration.parse(WorkModeDuration.editText(.greatestFiniteMagnitude)) ?? 0) }
    private static var x0: CGFloat { MapOperationMetric.Panel.fade * ds }
    static var contentWidth: CGFloat { frame.width - x0 - MapOperationMetric.Panel.inset.width * ds }
    private static var top: CGFloat { MapOperationMetric.Panel.inset.height * ds }
    private static var actionTop: CGFloat { frame.height - HUDButton.Size.large.height }

    /// Builds the host and `content` in one pass. `animated` slides the panel
    /// in from the right as it fades in, its rows following one after another.
    init(content: Content, context: Context, draft: Draft?, env: HUDDesignEnvironment,
         register: @escaping (HUDDesignTextField) -> Void, unregister: @escaping (HUDDesignTextField) -> Void, animated: Bool) {
        typealias P = MapOperationMetric.Panel
        self.content = content; self.draft = draft; self.env = env; canvasRegister = register; self.unregister = unregister
        let frame = Self.frame
        HUDMotion.perform {
            Self.clipSlides(in: slideHost, to: HUDCentreBackdrop.frame)
            slideHost.addSublayer(layer)
            layer.frame = frame
            background.frame = layer.bounds
            background.startPoint = CGPoint(x: 0, y: 0.5); background.endPoint = CGPoint(x: 1, y: 0.5)
            background.colors = [HUDColor.panel.copy(alpha: 0)!, HUDColor.panel.copy(alpha: P.backgroundAlpha.lead)!,
                                 HUDColor.panel.copy(alpha: P.backgroundAlpha.end)!]
            background.locations = [0, NSNumber(value: Double(P.fade * Self.ds / frame.width)), 1]
            layer.addSublayer(background)
            body.frame = layer.bounds
            layer.addSublayer(body)
        }
        let rows = build(context)
        env.applyScale(to: layer)
        guard animated, !env.reducesMotion else { return }
        Self.slideIn(layer, side: 1, env: env)
        Self.staggerRows(rows, side: 1, env: env)
    }

    /// Another content in place (a row's operation, NEXT, EDIT, Back): the
    /// body is built again in one pass and its rows come in from the right.
    func show(_ next: Content, context: Context, draft: Draft?) {
        list?.cancelDrag()
        content = next; self.draft = draft
        let old = controls
        controls = []
        HUDMotion.perform { body.removeFromSuperlayer() }
        old.forEach { $0.clearInteractionState() }
        body = HUDLayer.plain("map.panel.body")
        HUDMotion.perform { body.frame = layer.bounds; layer.addSublayer(body) }
        let rows = build(context)
        env.applyScale(to: body)
        pruneFields()
        onControlsChanged?(old, controls)
        Self.staggerRows(rows, side: 1, env: env)
    }

    /// Slides out to the right as it fades; its controls leave at once.
    func dismiss(animated: Bool) {
        list?.cancelDrag()
        controls.forEach { $0.clearInteractionState() }
        fields.forEach(unregister)
        fields = []
        let host = slideHost
        guard animated else { HUDMotion.perform { host.removeFromSuperlayer() }; return }
        Self.slideOut(layer, side: 1, env: env) { HUDMotion.perform { host.removeFromSuperlayer() } }
    }

    // MARK: The panel's moves

    /// Clip the plate and its staggered rows together while they travel.
    /// Matching the host's bounds to its frame keeps controls in page coordinates.
    static func clipSlides(in host: CALayer, to disc: CGRect) {
        host.bounds = disc
        host.position = CGPoint(x: disc.midX, y: disc.midY)
        host.cornerRadius = disc.width / 2
        host.masksToBounds = true
    }

    /// The panel's moves, OEM's filter panel's too. `side` is the disc's edge
    /// the panel stands at: 1 the right (this panel), −1 the left.
    /// It slides in from `slideShare` of its width beyond `side` over
    /// `panelSlide` as it fades in over `panelFade` (the demo's `#panel.on`);
    /// a panel still sliding out turns round from where it shows.
    static func slideIn(_ layer: CALayer, side: CGFloat, env: HUDDesignEnvironment) {
        typealias D = MapOperationDuration
        let returning = layer.animation(forKey: "hud.transform.translation.x") != nil
        HUDMotion.animate(layer, "transform.translation.x", to: 0, duration: D.panelSlide, env: env,
                          shown: returning ? nil : side * layer.bounds.width * MapOperationMetric.Panel.slideShare)
        HUDMotion.animate(layer, "opacity", to: Float(1), duration: D.panelFade, timing: HUDEasing.ease, env: env, shown: returning ? nil : Float(0))
    }

    /// The way back out beyond `side` as it fades, from where it shows;
    /// `gone` runs once the slide has ended (at once under Reduce Motion),
    /// and also when a `slideIn` turns it round, which the caller tells apart.
    static func slideOut(_ layer: CALayer, side: CGFloat, env: HUDDesignEnvironment, gone: @escaping () -> Void) {
        typealias D = MapOperationDuration
        guard !env.reducesMotion else { gone(); return }
        CATransaction.begin()
        CATransaction.setCompletionBlock(gone)
        HUDMotion.animate(layer, "transform.translation.x", to: side * layer.bounds.width * MapOperationMetric.Panel.slideShare,
                          duration: D.panelSlide, env: env)
        HUDMotion.animate(layer, "opacity", to: Float(0), duration: D.panelFade, timing: HUDEasing.ease, env: env)
        CATransaction.commit()
    }

    /// The rows come in one after another, `rowStep` apart, from `rowShift` toward `side` (the demo's `.st-r`).
    static func staggerRows(_ rows: [CALayer], side: CGFloat, env: HUDDesignEnvironment) {
        typealias D = MapOperationDuration
        for (index, row) in rows.enumerated() {
            HUDMotion.enter(row, from: CGPoint(x: side * MapOperationMetric.Panel.rowShift * ds, y: 0), delay: Double(index) * D.rowStep, env: env)
        }
    }

    /// A block the panel covers steps aside as it opens and comes back as it
    /// closes, from where it shows (the demo's `body.pnl #left` and `#loc`):
    /// it fades over `listFade` while sliding `shift` box px over `listSlide`.
    static func stepAside(_ layer: CALayer, _ aside: Bool, shift: CGFloat, animated: Bool, env: HUDDesignEnvironment) {
        typealias D = MapOperationDuration
        HUDMotion.animate(layer, "opacity", to: Float(aside ? 0 : 1), duration: animated ? D.listFade : 0, timing: HUDEasing.ease, env: env)
        HUDMotion.animate(layer, "transform.translation.x", to: aside ? shift : 0, duration: animated ? D.listSlide : 0, env: env)
    }

    private func add(_ control: HUDControl) { controls.append(control) }

    private func register(_ field: HUDDesignTextField) {
        fields.append(field)
        canvasRegister(field)
    }

    /// The fields no longer under the panel (a body, a lower part, a picker
    /// or the form's operation fields built again) leave the canvas; one
    /// still being edited stays until a later pass.
    private func pruneFields() {
        let dropped = fields.filter { !$0.isEditing && !$0.layer.isAttached(under: layer) }
        guard !dropped.isEmpty else { return }
        fields.removeAll { field in dropped.contains { $0 === field } }
        dropped.forEach(unregister)
    }

    /// Controls left or joined (a control in both moved: it joins again at the end, in its new order).
    private func replace(_ removed: [HUDControl], with added: [HUDControl]) {
        controls.removeAll { control in removed.contains { $0 === control } }
        removed.filter { control in !added.contains { $0 === control } }.forEach { $0.clearInteractionState() }
        controls += added
        pruneFields()
        onControlsChanged?(removed, added)
    }

    private func emit(_ action: Action) { onAction?(action) }

    // MARK: Build

    /// Builds the content's layers into `body`; returns the rows to stagger.
    @discardableResult private func build(_ context: Context) -> [CALayer] {
        keyText = nil; titleText = nil; titleBar = nil; emblemLayer = nil; deadlineBar = nil; stars = nil; progress = nil
        sectionValue = nil; list = nil; checklist = nil; focus = nil; focusValue = nil; actions = (nil, nil, nil); form = nil
        lowerLayers = []
        let close = HUDIconButton(id: "map.panel.close", label: L10n.text("Close", "关闭"), icon: .x, style: .back,
                                  side: MapOperationMetric.Panel.close * Self.ds, iconSize: MapOperationMetric.Panel.closeIcon * Self.ds, env: env)
        close.onActivate = { [weak self] in self?.emit(.back) }
        HUDMotion.perform {
            close.layer.frame.origin = Self.closeFrame.origin
            body.addSublayer(close.layer)
        }
        add(close)
        switch content {
        case .assignment(let id):
            guard let assignment = context.progress.state.assignments.first(where: { $0.id == id }) else { return [] }
            return buildAssignment(assignment, context)
        case .operation(let id, let owner):
            guard let assignment = context.progress.state.assignments.first(where: { $0.id == owner }),
                  let operation = assignment.operations.first(where: { $0.id == id }) else { return [] }
            return buildOperation(operation, of: assignment, context)
        case .newAssignment, .editAssignment, .editOperation:
            return buildForm(context)
        }
    }

    /// The title block: KEY CODE over the title; returns its height.
    private func buildHeader(key: String, code: String, title: String, redacted: Bool, trailing: CGFloat) -> CGFloat {
        typealias P = MapOperationMetric.Panel
        let ds = Self.ds, width = Self.contentWidth - trailing
        let keyLine = HUDTextLayer(style: HUDType.label)
        keyLine.runs = Self.keyRuns(key: key, code: code)
        let titleStyle = HUDTextStyle(size: P.titleSize * ds, weight: .bold, color: HUDColor.titleText)
        let name = HUDTextLayer(title, style: titleStyle)
        let titleFrame = CGRect(x: Self.x0, y: Self.top + (P.codeSize + P.titleGap) * ds, width: width, height: P.titleSize * ds * P.titleLineHeight)
        HUDMotion.perform {
            keyLine.lineFrame = CGRect(x: Self.x0, y: Self.top, width: width, height: P.codeSize * ds)
            name.lineFrame = titleFrame
            body.addSublayer(keyLine)
            if redacted {
                let bar = HUDRedaction.bar(replacing: titleFrame, style: titleStyle, width: HUDRedaction.width(for: title), env: env)
                body.addSublayer(bar); titleBar = bar
            } else { body.addSublayer(name) }
        }
        keyText = keyLine; titleText = name
        return titleFrame.maxY - Self.top
    }

    private static func keyRuns(key: String, code: String) -> [HUDText.Run] {
        typealias P = MapOperationMetric.Panel
        let ds = Self.ds
        return [HUDText.Run(key + " ", HUDTextStyle(size: P.keySize * ds, weight: .regular, color: HUDColor.menuText, tracking: P.keyTracking, uppercase: true)),
                HUDText.Run(" " + code, HUDTextStyle(size: P.codeSize * ds, weight: .medium, color: HUDColor.titleText, tracking: P.codeTracking))]
    }

    /// A section line (KEY value, a rule to the right edge) at `y`; returns its value text.
    private func sectionLine(key: String, value: String, y: CGFloat, trailing: CGFloat = 0, height: CGFloat? = nil, in parent: CALayer? = nil) -> HUDTextLayer {
        typealias P = MapOperationMetric.Panel
        let ds = Self.ds, size = P.sectionSize * ds, lineHeight = height ?? size
        let keyStyle = HUDTextStyle(size: size, weight: .bold, color: HUDColor.segmentedText, tracking: P.sectionTracking, uppercase: true)
        let keyLayer = HUDTextLayer(key, style: keyStyle)
        let valueLayer = HUDTextLayer(value, style: keyStyle.colored(HUDColor.accentInk))
        let rule = HUDLayer.plain("map.panel.rule")
        HUDMotion.perform {
            let keyWidth = ceil(keyLayer.preferredWidth), gap = P.sectionGap * ds, mid = y + (lineHeight - size) / 2
            keyLayer.lineFrame = CGRect(x: Self.x0, y: mid, width: keyWidth + 1, height: size)
            // Room for the widest value a line shows (a count, a share, a focus length), so the rule never moves.
            let widest = ["00/00", "100%", WorkModeCanvas.durationTitle(MapOperationPanel.widestFocus)].map { HUDText.width($0, keyStyle) }.max() ?? 0
            valueLayer.lineFrame = CGRect(x: Self.x0 + keyWidth + gap, y: mid, width: ceil(widest) + 2, height: size)
            let ruleX = valueLayer.lineFrame.maxX + gap
            rule.frame = CGRect(x: ruleX, y: y + lineHeight / 2, width: max(0, Self.x0 + Self.contentWidth - trailing - ruleX), height: 1)
            rule.backgroundColor = HUDColor.foreground(P.sectionRuleAlpha)
            [keyLayer, valueLayer, rule].forEach((parent ?? body).addSublayer)
        }
        return valueLayer
    }

    /// DELETE, EDIT and the main button along the panel's bottom (the demo's `.acts`).
    private func buildActions(main: HUDButton, editable: Bool, deleteTitle: String? = L10n.text("DELETE", "删除"),
                              editTitle: String = L10n.text("EDIT", "编辑")) {
        typealias P = MapOperationMetric.Panel
        let ds = Self.ds, gap = P.rowGap * ds, top = Self.actionTop
        var x: CGFloat = 0
        var delete: HUDButton?
        if let deleteTitle {
            let button = HUDButton(id: "map.panel.delete", title: deleteTitle, kind: .danger, size: .large, env: env)
            button.place(at: CGPoint(x: x, y: top), width: P.deleteWidth * ds)
            button.isEnabled = editable
            button.onActivate = { [weak self] in self?.emit(.delete) }
            x = button.layer.frame.maxX + gap
            delete = button
        }
        let edit = HUDButton(id: "map.panel.edit", title: editTitle, kind: .light, size: .large, env: env)
        edit.place(at: CGPoint(x: x, y: top), width: P.editWidth * ds)
        edit.onActivate = { [weak self] in self?.emit(.edit) }
        x = edit.layer.frame.maxX + gap
        main.place(at: CGPoint(x: x, y: top), width: Self.frame.width - x)
        HUDMotion.perform { ([delete?.layer, edit.layer, main.layer].compactMap { $0 }).forEach(body.addSublayer) }
        if let delete { add(delete) }
        add(edit); add(main)
        actions = (delete, edit, main)
    }

    // MARK: Assignment panel

    private func buildAssignment(_ assignment: MapAssignment, _ context: Context) -> [CALayer] {
        typealias P = MapOperationMetric.Panel
        let ds = Self.ds, side = P.headerEmblem * ds
        var y = Self.top + buildHeader(key: L10n.text("ASSIGNMENT", "作战委托"), code: assignment.code, title: assignment.title,
                                       redacted: context.redacted, trailing: side + P.headerGap * ds)
        let emblem = HUDLayer.plain("map.panel.emblem")
        HUDMotion.perform {
            emblem.frame = CGRect(x: Self.x0 + Self.contentWidth - side, y: Self.top, width: side, height: side)
            emblem.contentsGravity = .resizeAspect
            emblem.contents = context.emblem(assignment.sector)
            body.addSublayer(emblem)
        }
        emblemLayer = emblem
        y += P.deadlineGap * ds
        let bar = MapOperationDeadlineBar(frame: CGRect(x: Self.x0, y: y, width: Self.contentWidth, height: P.deadlineHeight * ds), env: env)
        HUDMotion.perform { body.addSublayer(bar.layer) }
        deadlineBar = bar; add(bar.readout)
        y += P.deadlineHeight * ds + P.sectionTop * ds
        // PROGRESS 02/05 with the percentage on the same line (D14), its bar under it.
        let lineHeight = P.progressSize * ds
        let percent = HUDTextLayer(style: HUDTextStyle(size: lineHeight, weight: .light, color: HUDColor.titleText, tabular: true), alignment: .right)
        let percentWidth = ceil(HUDText.width("100%", percent.textStyle)) + 2
        let count = sectionLine(key: L10n.text("PROGRESS", "进度"), value: "", y: y, trailing: percentWidth + P.sectionGap * ds, height: lineHeight)
        let (track, fill) = Self.progressBar(frame: CGRect(x: Self.x0, y: y + lineHeight + P.progressBarGap * ds, width: Self.contentWidth,
                                                           height: P.progressBar * ds), track: HUDColor.separator)
        HUDMotion.perform {
            percent.lineFrame = CGRect(x: Self.x0 + Self.contentWidth - percentWidth, y: y, width: percentWidth, height: lineHeight)
            body.addSublayer(percent); body.addSublayer(track)
        }
        progress = (count, percent, fill, Self.contentWidth)
        y = track.frame.maxY + P.sectionTop * ds
        sectionValue = sectionLine(key: L10n.text("OPERATIONS", "作战"), value: "", y: y)
        y += (P.sectionSize + P.sectionGap) * ds
        lowerTop = y
        let next = HUDButton(id: "map.panel.next", title: L10n.text("NEXT", "下一项"), kind: .primary, size: .large, env: env)
        next.onActivate = { [weak self] in
            guard let self, let id = self.nextTarget else { return }
            self.emit(.next(id))
        }
        buildActions(main: next, editable: context.editable)
        let rows = buildOperationList(assignment, context)
        updateAssignment(assignment, context)
        return rows
    }

    /// The operation rows and the add row under `lowerTop`; returns the rows.
    private func buildOperationList(_ assignment: MapAssignment, _ context: Context) -> [CALayer] {
        let made = OperationList(assignment: assignment, context: context, top: lowerTop, x: Self.x0, width: Self.contentWidth,
                                 env: env, register: { [weak self] in self?.register($0) })
        made.onOpen = { [weak self] id in self?.emit(.openOperation(id)) }
        made.onAdd = { [weak self] text in self?.emit(.addOperation(text)) }
        made.onMove = { [weak self] id, intent in self?.emit(.move(id, intent)) }
        made.isCancelling = { [weak self] in self?.isCancelling() ?? true }
        HUDMotion.perform { body.addSublayer(made.layer) }
        list = made
        made.controls.forEach(add)
        return made.rowLayers
    }

    private func updateAssignment(_ assignment: MapAssignment, _ context: Context) {
        let status = MapOperationAssignments.status(assignment, today: context.today)
        let cleared = assignment.operations.filter(MapOperationAssignments.isCleared).count
        let share = MapOperationAssignments.progress(assignment)
        HUDMotion.perform {
            keyText?.runs = Self.keyRuns(key: L10n.text("ASSIGNMENT", "作战委托"), code: assignment.code)
            if !context.redacted { titleText?.text = assignment.title }
            progress?.count.text = HUDFormat.pad2(cleared) + "/" + HUDFormat.pad2(assignment.operations.count)
            progress?.percent.text = HUDFormat.percent(share)
            if let progress { progress.fill.bounds.size.width = progress.width * CGFloat(share) }
            sectionValue?.text = HUDFormat.pad2(assignment.operations.count) + "/" + HUDFormat.pad2(MapOperationRules.maximumOperations)
            emblemLayer?.contents = context.emblem(assignment.sector)
        }
        deadlineBar?.set(Self.deadline(assignment.deadline, cleared: status == .cleared ? assignment.cleared : nil, today: context.today, zone: context.zone))
        let next = Self.next(after: nil, in: assignment, today: context.today)
        let labels = MapOperationAssignments.labels(assignment)
        nextTarget = next?.id
        actions.main?.detail = next.flatMap { labels[$0.id] }
        actions.main?.isEnabled = status != .cleared && next != nil
        actions.delete?.isEnabled = context.editable
        // Recording mode (D25): the form would show the saved title.
        actions.edit?.isEnabled = context.editable && !context.redacted
    }

    // MARK: Operation panel

    private func buildOperation(_ operation: MapOperation, of assignment: MapAssignment, _ context: Context) -> [CALayer] {
        typealias P = MapOperationMetric.Panel
        let ds = Self.ds
        let shown = MapOperationStars(env: env)
        let labels = MapOperationAssignments.labels(assignment)
        var y = Self.top + buildHeader(key: L10n.text("OPERATION", "OPERATION"), code: labels[operation.id] ?? assignment.code, title: operation.title,
                                       redacted: context.redacted, trailing: shown.layer.bounds.width + P.headerGap * ds)
        HUDMotion.perform {
            shown.layer.frame.origin = CGPoint(x: Self.x0 + Self.contentWidth - shown.layer.bounds.width, y: Self.top)
            body.addSublayer(shown.layer)
        }
        stars = shown; add(shown.readout)
        y += P.deadlineGap * ds
        let bar = MapOperationDeadlineBar(frame: CGRect(x: Self.x0, y: y, width: Self.contentWidth, height: P.deadlineHeight * ds), env: env)
        HUDMotion.perform { body.addSublayer(bar.layer) }
        deadlineBar = bar; add(bar.readout)
        lowerTop = y + P.deadlineHeight * ds
        let status = MapOperationAssignments.status(operation, in: assignment, today: context.today)
        buildActions(main: operationMain(cleared: status == .cleared), editable: context.editable)
        let rows = buildLower(operation, of: assignment, context)
        updateOperation(operation, of: assignment, context)
        return rows
    }

    /// The lock line, the checklist, its add row, FOCUS BLOCK and the picker
    /// under `lowerTop`; built again whole when the checklist's length or
    /// the lock changes. Returns the rows to stagger.
    /// NEXT once the operation is cleared (owner: cleared operations show
    /// NEXT instead of DEPLOY), else DEPLOY, which starts the operation's
    /// focus session (off while it is locked or its session runs).
    /// One button for both: a check that clears the operation (or reopens
    /// it) changes its title in place (`operationMainTitle`; the button lays
    /// itself out), so no control is built and the page's controls stay.
    private func operationMain(cleared: Bool) -> HUDButton {
        let main = HUDButton(id: "map.panel.main", title: Self.operationMainTitle(cleared: cleared), kind: .primary, size: .large, env: env)
        main.onActivate = { [weak self] in
            guard let self else { return }
            if let id = self.nextTarget { self.emit(.next(id)) } else if let id = self.deployTarget { self.emit(.deploy(id)) }
        }
        return main
    }

    private static func operationMainTitle(cleared: Bool) -> String {
        cleared ? L10n.text("NEXT", "下一项") : L10n.text("DEPLOY", "开始行动")
    }

    @discardableResult private func buildLower(_ operation: MapOperation, of assignment: MapAssignment, _ context: Context) -> [CALayer] {
        typealias P = MapOperationMetric.Panel
        let ds = Self.ds
        let removed = (checklist?.controls ?? []) + (focus?.controls ?? [])
        HUDMotion.perform { lowerLayers.forEach { $0.removeFromSuperlayer() } }
        lowerLayers = []
        let container = HUDLayer.plain("map.panel.lower")
        HUDMotion.perform { container.frame = body.bounds; body.addSublayer(container) }
        lowerLayers.append(container)
        var y = lowerTop
        let status = MapOperationAssignments.status(operation, in: assignment, today: context.today)
        var rows: [CALayer] = []
        if status == .locked, let previous = MapOperationAssignments.predecessor(of: operation, in: assignment.operations) {
            y += P.deadlineGap * ds
            let code = MapOperationAssignments.label(of: previous.id, in: assignment)
            let chip = HUDChip(L10n.text("CLEAR FIRST", "需先完成") + " " + code, variant: .outline, icon: .lock, env: env)
            HUDMotion.perform {
                chip.layer.frame.origin = CGPoint(x: Self.x0, y: y + (P.lockHeight * ds - chip.layer.bounds.height) / 2)
                container.addSublayer(chip.layer)
            }
            rows.append(chip.layer)
            y += P.lockHeight * ds
        }
        y += P.sectionTop * ds
        let sectionTop = y
        y += (P.sectionSize + P.sectionGap) * ds
        let made = Checklist(operation: operation, locked: status == .locked, context: context, top: y, x: Self.x0, width: Self.contentWidth,
                             env: env, register: { [weak self] in self?.register($0) })
        made.onToggle = { [weak self] item in self?.emit(.toggle(item)) }
        made.onRemove = { [weak self] item in self?.emit(.removeItem(item)) }
        made.onAdd = { [weak self] text in self?.emit(.addItem(text)) }
        HUDMotion.perform { container.addSublayer(made.layer) }
        rows += made.rowLayers
        checklist = made
        y = made.bottom + P.sectionTop * ds
        sectionValue = sectionLine(key: L10n.text("CHECKLIST", "检查项"), value: "", y: sectionTop, in: container)
        focusValue = sectionLine(key: L10n.text("FOCUS BLOCK", "专注时长"), value: "", y: y, in: container)
        y += (P.sectionSize + P.sectionGap) * ds
        let picker = MapOperationFocusPicker(id: "map.panel.focus", selected: operation.focusSeconds, origin: CGPoint(x: Self.x0, y: y), width: Self.contentWidth,
                                 env: env, register: { [weak self] in self?.register($0) })
        picker.onPick = { [weak self] seconds in self?.emit(.focus(seconds)) }
        picker.onControlsChanged = { [weak self] removed, added in self?.replace(removed, with: added) }
        picker.setEnabled(context.editable && status != .cleared)
        HUDMotion.perform { container.addSublayer(picker.layer) }
        focus = picker
        rows.append(picker.layer)
        let added = made.controls + picker.controls
        if removed.isEmpty { added.forEach(add) } else { replace(removed, with: added) }
        env.applyScale(to: container)
        return rows
    }

    private func updateOperation(_ operation: MapOperation, of assignment: MapAssignment, _ context: Context) {
        let status = MapOperationAssignments.status(operation, in: assignment, today: context.today)
        let labels = MapOperationAssignments.labels(assignment)
        let share = MapOperationAssignments.progress(operation)
        HUDMotion.perform {
            keyText?.runs = Self.keyRuns(key: L10n.text("OPERATION", "OPERATION"), code: labels[operation.id] ?? assignment.code)
            if !context.redacted { titleText?.text = operation.title }
            sectionValue?.text = HUDFormat.percent(share)
            focusValue?.text = WorkModeCanvas.durationTitle(operation.focusSeconds)
        }
        stars?.set(MapOperationAssignments.stars(operation, deadline: assignment.deadline, zone: context.zone))
        deadlineBar?.set(Self.deadline(assignment.deadline, cleared: status == .cleared ? operation.clearedAt : nil, today: context.today, zone: context.zone))
        focus?.select(operation.focusSeconds)
        focus?.setEnabled(context.editable && status != .cleared)
        // A check that clears it (or reopens it) turns DEPLOY into NEXT and back in place.
        actions.main?.title = Self.operationMainTitle(cleared: status == .cleared)
        if status == .cleared {
            let next = Self.next(after: operation.id, in: assignment, today: context.today)
            nextTarget = next?.id
            deployTarget = nil
            actions.main?.detail = next.flatMap { labels[$0.id] }
            actions.main?.isEnabled = next != nil
        } else {
            // DEPLOY saves nothing, so it stays on while the store takes no edits (D32).
            nextTarget = nil
            let deployable = status.isOpen && context.focused != operation.id
            deployTarget = deployable ? operation.id : nil
            actions.main?.detail = WorkModeCanvas.durationTitle(operation.focusSeconds)
            actions.main?.isEnabled = deployable
        }
        actions.delete?.isEnabled = context.editable
        // Recording mode (D25): the form would show the saved title.
        actions.edit?.isEnabled = context.editable && !context.redacted
    }

    // MARK: Forms

    private func buildForm(_ context: Context) -> [CALayer] {
        guard let draft else { return [] }
        let made = MapOperationForm(content: content, draft: draft, context: context, top: Self.top, x: Self.x0, width: Self.contentWidth,
                        bottom: Self.actionTop, env: env, register: { [weak self] in self?.register($0) })
        made.onDraft = { [weak self] next in self?.draft = next; self?.emit(.draft(next)) }
        made.onSubmit = { [weak self] in self?.emit(.submit) }
        made.onPickSector = { [weak self] control in self?.emit(.pickSector(control)) }
        made.onPickDeadline = { [weak self] control in self?.emit(.pickDeadline(control)) }
        made.onControlsChanged = { [weak self] removed, added in self?.replace(removed, with: added) }
        HUDMotion.perform { body.addSublayer(made.layer) }
        form = made
        made.controls.forEach(add)
        let submit = HUDButton(id: "map.form.submit", title: content == .newAssignment ? L10n.text("ESTABLISH", "建立委托") : L10n.text("SAVE", "保存"),
                               kind: .primary, size: .large, env: env)
        submit.isEnabled = context.editable
        submit.onActivate = { [weak self] in self?.emit(.submit) }
        buildActions(main: submit, editable: context.editable, deleteTitle: nil, editTitle: L10n.text("CANCEL", "取消"))
        actions.edit?.onActivate = { [weak self] in self?.emit(.back) }
        return made.rowLayers
    }

    // MARK: Updates

    /// The model changed (an edit, a reload): values change in place; a list
    /// whose shape changed is built again alone. Returns false when the
    /// shown assignment or operation is gone (the canvas closes the panel).
    @discardableResult func update(_ context: Context) -> Bool {
        let assignments = context.progress.state.assignments
        switch content {
        case .assignment(let id):
            guard let assignment = assignments.first(where: { $0.id == id }) else { return false }
            if let change = list?.update(assignment, context), !change.removed.isEmpty || !change.added.isEmpty {
                replace(change.removed, with: change.added)
            }
            updateAssignment(assignment, context)
        case .operation(let id, let owner):
            guard let assignment = assignments.first(where: { $0.id == owner }),
                  let operation = assignment.operations.first(where: { $0.id == id }) else { return false }
            let locked = MapOperationAssignments.status(operation, in: assignment, today: context.today) == .locked
            if let checklist, !checklist.update(operation, locked: locked, context: context) { buildLower(operation, of: assignment, context) }
            updateOperation(operation, of: assignment, context)
        case .editAssignment(let id):
            guard assignments.contains(where: { $0.id == id }) else { return false }
            form?.setEditable(context.editable); actions.main?.isEnabled = context.editable
        case .editOperation(let id, let owner):
            guard assignments.first(where: { $0.id == owner })?.operations.contains(where: { $0.id == id }) == true else { return false }
            form?.setEditable(context.editable); actions.main?.isEnabled = context.editable
        case .newAssignment:
            form?.setEditable(context.editable); actions.main?.isEnabled = context.editable
        }
        return true
    }

    /// The wheel over the new assignment form's operation fields scrolls them. Box px.
    func scroll(at point: CGPoint, by delta: CGFloat) -> Bool {
        guard let area = form?.operationScroll else { return false }
        let local = area.layer.convert(point, from: layer.superlayer)
        guard area.layer.bounds.contains(local) else { return false }
        area.scroll(by: delta)
        return true
    }

    /// A sector or a deadline picked for the open form.
    func setSector(_ id: String, name: String) { form?.setSector(id, name: name) }
    func setDeadline(_ day: HUDCalendarDay, zone: TimeZone) { form?.setDeadline(day, zone: zone) }
    /// ESTABLISH or SAVE without a title.
    func refuseTitle() { form?.refuseTitle() }
    /// A new assignment's code, worked out for `title` off the main thread.
    func setCode(_ code: String, for title: String) { form?.setCode(code, for: title) }
    /// The shown code when it was made from `title`.
    func code(for title: String) -> String? { form.flatMap { $0.codeTitle == title && !$0.code.isEmpty ? $0.code : nil } }

    var shownCode: String { form?.code ?? "" }
    var operationRowCount: Int { list?.rows.count ?? 0 }
    /// The rows' grips a drag can lift now.
    var dragGrips: [HUDDragGrip] { list?.dragGrips ?? [] }
    /// A row is lifted by its grip.
    var isDraggingRow: Bool { list?.isDragging ?? false }
    /// Puts a lifted row back without saving (Esc during a drag); false when none is lifted.
    func cancelRowDrag() -> Bool { list?.cancelDrag() ?? false }
    /// The shown rows' operations, top to bottom (box px frames in the panel's layer).
    var operationRowFrames: [(id: UUID, frame: CGRect)] { list?.rows.map { ($0.id, $0.plate.layer.frame) } ?? [] }
    /// Where a lifted row would land now (the slot the other rows left
    /// for it, nil without a drop), and whether the ring and the corner line show.
    var dropMarksForTesting: (landing: CGRect?, ring: Bool) { list?.marksForTesting ?? (nil, false) }
    func operationRow(_ id: UUID) -> HUDRowPlate? { list?.rows.first { $0.id == id }?.plate }
    func operationGrip(_ id: UUID) -> HUDDragGrip? { list?.rows.first { $0.id == id }?.grip }
    var addOperationField: HUDDesignTextField? { list?.addField }
    var addItemField: HUDDesignTextField? { checklist?.addField }
    var taskCards: [HUDTaskCard] { checklist?.cards ?? [] }
    var mainButton: HUDButton? { actions.main }
    var deleteButton: HUDButton? { actions.delete }
    var editButton: HUDButton? { actions.edit }
    var starsShown: [Bool] { stars?.lit ?? [] }
    var deadlineShown: DeadlineLook? { deadlineBar?.look }
    var formForTesting: MapOperationForm? { form }
    var focusPicker: MapOperationFocusPicker? { focus }
    /// The bottom of the list or the add row, and the action bar's top (box px in the panel), for the layout check.
    var listBottom: CGFloat { list?.bottom ?? 0 }
    var actionBarTop: CGFloat { Self.actionTop }
}

// MARK: - Parts

/// The deadline bar (the demo's `.dl`): DEADLINE on its status colour, the
/// date and the note in a box ringed in that colour. VoiceOver reads it as text.
final class MapOperationDeadlineBar {
    let layer = HUDLayer.plain("map.panel.deadline")
    let readout: HUDReadout
    private let label = HUDLayer.plain("map.panel.deadline.label")
    private let labelText: HUDTextLayer
    private let ring = HUDLayer.plain("map.panel.deadline.ring")
    private let date: HUDTextLayer
    private let note: HUDTextLayer
    private(set) var look: MapOperationPanel.DeadlineLook?

    init(frame: CGRect, env: HUDDesignEnvironment) {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale
        labelText = HUDTextLayer(L10n.text("DEADLINE", "截止时间"),
                                 style: HUDTextStyle(size: P.deadlineLabelSize * ds, weight: .bold, color: HUDColor.white(1), tracking: P.deadlineLabelTracking, uppercase: true))
        let valueStyle = HUDTextStyle(size: P.deadlineValueSize * ds, weight: .medium, color: HUDColor.titleText, tabular: true)
        date = HUDTextLayer(style: valueStyle)
        note = HUDTextLayer(style: valueStyle, alignment: .right)
        readout = HUDReadout(id: "map.panel.deadline", label: L10n.text("DEADLINE", "截止时间"), frame: CGRect(origin: .zero, size: frame.size), env: env)
        HUDMotion.perform {
            layer.frame = frame
            let padding = P.deadlineLabelPadding * ds, size = P.deadlineLabelSize * ds
            let labelWidth = ceil(labelText.preferredWidth) + 2 * padding
            label.frame = CGRect(x: 0, y: 0, width: labelWidth, height: frame.height)
            labelText.lineFrame = CGRect(x: padding, y: (frame.height - size) / 2, width: labelWidth - padding, height: size)
            label.addSublayer(labelText)
            ring.frame = CGRect(x: labelWidth, y: 0, width: frame.width - labelWidth, height: frame.height)
            ring.borderWidth = P.deadlineRing * ds
            let valueSize = P.deadlineValueSize * ds, inner = ring.bounds.insetBy(dx: padding, dy: 0)
            date.lineFrame = CGRect(x: inner.minX, y: (frame.height - valueSize) / 2, width: inner.width / 2, height: valueSize)
            note.lineFrame = CGRect(x: inner.midX, y: (frame.height - valueSize) / 2, width: inner.width / 2, height: valueSize)
            [date, note].forEach(ring.addSublayer)
            [label, ring, readout.layer].forEach(layer.addSublayer)
        }
    }

    func set(_ next: MapOperationPanel.DeadlineLook) {
        guard next != look else { return }
        look = next
        HUDMotion.perform {
            label.backgroundColor = next.fill
            // The demo's label text: near-black on the green, white on the orange and the red.
            labelText.color = next.tone == .onTime ? HUDColor.nearBlack : HUDColor.white(1)
            ring.borderColor = next.fill
            date.text = next.date
            note.text = next.note
            note.color = HUDColor.legible(next.fill)
        }
        readout.value = L10n.text("\(next.date), \(next.note)", "\(next.date)，\(next.note)")
    }
}

/// The operation's four hex stars (DESIGN §4 "Stars", the demo's
/// `starBadge`): lit ones on the accent gradient with near-black inner
/// lines, unlit ones on Theme tokens. Their paths are built once.
final class MapOperationStars {
    let layer = HUDLayer.plain("map.panel.stars")
    let readout: HUDReadout
    private var hexes: [(lit: CALayer, unlit: CALayer)] = []
    private(set) var lit: [Bool] = []

    private static func path(_ points: [CGPoint], scale: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }); path.closeSubpath()
        return path
    }

    private static func lines(scale: CGFloat) -> CGPath {
        typealias P = MapOperationMetric.Panel
        let path = CGMutablePath()
        path.addPath(Self.path(P.starInner, scale: scale))
        for (from, to) in P.starSpokes {
            path.move(to: CGPoint(x: from.x * scale, y: from.y * scale)); path.addLine(to: CGPoint(x: to.x * scale, y: to.y * scale))
        }
        return path
    }

    init(env: HUDDesignEnvironment) {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale
        let size = CGSize(width: P.star.width * ds, height: P.star.height * ds), scale = size.height / P.starBox.height
        let gap = P.starGap * ds
        let count = MapOperationRules.starCount
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(count) * size.width + CGFloat(count - 1) * gap, height: size.height)
        readout = HUDReadout(id: "map.panel.stars", label: L10n.text("Stars", "星级"), frame: bounds, env: env)
        let outline = Self.path(P.starOutline, scale: scale), inner = Self.lines(scale: scale)
        let ring = P.starRing * scale
        HUDMotion.perform {
            layer.bounds = bounds
            for index in 0..<count {
                let frame = CGRect(x: CGFloat(index) * (size.width + gap) + (size.width - P.starBox.width * scale) / 2, y: 0,
                                   width: P.starBox.width * scale, height: size.height)
                let on = HUDLayer.plain("map.panel.star.on"), off = HUDLayer.plain("map.panel.star.off")
                on.frame = frame; off.frame = frame
                let gradient = HUDLayer.gradient("map.panel.star.fill"), mask = HUDLayer.shape("map.panel.star.mask")
                gradient.frame = on.bounds
                gradient.colors = HUDColor.primaryButton
                mask.path = outline; mask.fillColor = HUDColor.black(1)
                gradient.mask = mask
                let onLines = HUDLayer.shape("map.panel.star.lines")
                onLines.path = inner; onLines.fillColor = nil; onLines.strokeColor = HUDColor.nearBlack; onLines.lineWidth = ring
                [gradient, onLines].forEach(on.addSublayer)
                let offFill = HUDLayer.shape("map.panel.star.plate"), offLines = HUDLayer.shape("map.panel.star.lines")
                offFill.path = outline; offFill.fillColor = HUDColor.control; offFill.strokeColor = HUDColor.ringField; offFill.lineWidth = ring
                offLines.path = inner; offLines.fillColor = nil; offLines.strokeColor = HUDColor.ringField; offLines.lineWidth = ring
                [offFill, offLines].forEach(off.addSublayer)
                [off, on].forEach(layer.addSublayer)
                hexes.append((on, off))
            }
            layer.addSublayer(readout.layer)
        }
        set(Array(repeating: false, count: count))
    }

    func set(_ next: [Bool]) {
        guard next != lit else { return }
        lit = next
        HUDMotion.perform {
            for (index, hex) in hexes.enumerated() {
                let on = next.indices.contains(index) && next[index]
                hex.lit.isHidden = !on; hex.unlit.isHidden = on
            }
        }
        let count = next.filter { $0 }.count, total = MapOperationRules.starCount
        readout.value = L10n.text("\(count) of \(total) stars", "\(count)/\(total) 星")
    }
}

/// The assignment panel's operation rows (`HUDRowPlate` dense, D13): code,
/// title and percentage, the status notch, branch rows indented with the
/// grey corner line; each row's press goes through one `HUDDragGrip` over
/// it: a press opens the operation, a drag moves it (the demo's
/// `opRowDrag`: up before, down after, a little right into a branch line,
/// onto the lower part of its parent or nudged left out of one). Then
/// + ADD OPERATION (Return or + adds) or `8 OPERATIONS MAX`. An edit that
/// adds, removes or moves operations keeps the rows it can (by operation,
/// while its indent stays), builds the new ones and lays them out again;
/// after a drop they glide to their places.
private final class OperationList {
    struct Row {
        let id: UUID
        var branch: Bool
        let plate: HUDRowPlate
        let grip: HUDDragGrip
        let code: HUDTextLayer
        let percent: HUDTextLayer
    }

    let layer = HUDLayer.plain("map.panel.operations")
    private(set) var rows: [Row] = []
    private(set) var addField: HUDDesignTextField?
    private var addButton: HUDIconButton?
    private var limitNote: HUDTextLayer?
    private let corners = HUDLayer.shape("map.panel.branches")
    private(set) var bottom: CGFloat = 0
    private var shape: [String] = []
    private let top: CGFloat, x: CGFloat, width: CGFloat
    private let env: HUDDesignEnvironment
    private let register: (HUDDesignTextField) -> Void
    var onOpen: ((UUID) -> Void)?
    var onAdd: ((String) -> Void)?
    /// A drop asks to move an operation; the owner saves it (the model's
    /// change lays the rows out again) or refuses it (the row goes back).
    var onMove: ((UUID, MapOperationAssignments.DropIntent) -> Void)?
    /// The owner is cutting gestures short (a swap, a leave, the HUD's close): a drop saves nothing.
    var isCancelling: () -> Bool = { false }
    /// The shown operations in row order (`dropIntent` reads them), and whether the store takes edits.
    private var shown: [MapOperation] = []
    private var editable = false
    /// The row held by its grip: its lift, where the press began (list px),
    /// its resting notch tone and the drop it would make now.
    private var drag: (id: UUID, reorder: HUDListReorder<UUID>, start: CGPoint, tone: CGColor?, intent: MapOperationAssignments.DropIntent?)?
    /// A drop's move is being saved: the layout that follows glides the rows.
    private var landing = false
    /// Where a drag would land: the other rows make room for it there
    /// (`showDrop`), a row it would join as a branch shows the ring, and the
    /// lifted row the grey corner line while it would land as a branch.
    private let dropRing = HUDLayer.plain("map.panel.drop.ring")
    private let dropCorner = HUDLayer.shape("map.panel.drop.corner")
    /// The slot the lifted row would land in (nil without a drop).
    private var landingSlot: CGRect?
    var isDragging: Bool { drag != nil }
    /// The grips a drag can lift now (the open hand shows over them).
    var dragGrips: [HUDDragGrip] { editable && rows.count > 1 ? rows.map(\.grip) : [] }
    var marksForTesting: (landing: CGRect?, ring: Bool) { (landingSlot, !dropRing.isHidden && !dropCorner.isHidden) }
    private var pitch: CGFloat { HUDMetric.denseRowHeight + MapOperationMetric.Panel.rowGap * MapOperationMetric.demoScale }

    var controls: [HUDControl] { rows.flatMap { [$0.plate, $0.grip] as [HUDControl] } + ([addField, addButton] as [HUDControl?]).compactMap { $0 } }
    var rowLayers: [CALayer] { rows.map(\.plate.layer) + (addField.map { [$0.layer] } ?? []) }

    /// What makes the list's layout: the order, the branches, whether + ADD OPERATION shows.
    private static func shape(_ assignment: MapAssignment, addable: Bool) -> [String] {
        assignment.operations.map { $0.id.uuidString + ($0.under?.uuidString ?? "") } + ["\(addable)"]
    }

    private static func addable(_ assignment: MapAssignment, _ context: MapOperationPanel.Context) -> Bool {
        context.progress.canAddOperation(to: assignment.id) && context.editable
    }

    init(assignment: MapAssignment, context: MapOperationPanel.Context, top: CGFloat, x: CGFloat, width: CGFloat, env: HUDDesignEnvironment,
         register: @escaping (HUDDesignTextField) -> Void) {
        self.top = top; self.x = x; self.width = width; self.env = env; self.register = register
        let ds = MapOperationMetric.demoScale
        HUDMotion.perform {
            corners.fillColor = nil; corners.strokeColor = HUDColor.steel; corners.lineWidth = MapOperationMetric.Panel.cornerLineWidth
            layer.addSublayer(corners)
            dropRing.borderColor = HUDColor.muted; dropRing.borderWidth = MapOperationMetric.Drag.ringWidth * ds
            dropCorner.fillColor = nil; dropCorner.strokeColor = HUDColor.steel; dropCorner.lineWidth = MapOperationMetric.Panel.cornerLineWidth
            dropCorner.anchorPoint = .zero
            dropCorner.path = Self.cornerPath(height: HUDMetric.denseRowHeight, more: false)
            // Over the lifted row, which stands over the others.
            for mark in [dropRing, dropCorner] {
                mark.isHidden = true; mark.zPosition = MapOperationMetric.Drag.liftDepth * 2
                layer.addSublayer(mark)
            }
        }
        _ = update(assignment, context)
    }

    /// A row's width: branch rows stand `branchIndent` in.
    private func rowWidth(branch: Bool) -> CGFloat {
        width - (branch ? MapOperationMetric.Panel.branchIndent * MapOperationMetric.demoScale : 0)
    }

    private func makeRow(_ operation: MapOperation, code codeText: String, branch: Bool, context: MapOperationPanel.Context) -> Row {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale, height = HUDMetric.denseRowHeight
        let plate = HUDRowPlate(id: "map.panel.op:" + operation.id.uuidString, title: context.redacted ? "" : operation.title, variant: .dense,
                                width: rowWidth(branch: branch), env: env)
        let code = HUDTextLayer(style: HUDType.denseRowCode)
        let percentStyle = HUDTextStyle(size: P.percentSize * ds, weight: .light, color: HUDColor.steel2, tabular: true)
        let percentBox = HUDLayer.plain("map.panel.op.percent")
        let percent = HUDTextLayer(style: percentStyle, alignment: .right)
        HUDMotion.perform {
            percentBox.bounds = CGRect(x: 0, y: 0, width: ceil(HUDText.width("100%", percentStyle)) + 1, height: percentStyle.size)
            percent.lineFrame = percentBox.bounds
            percentBox.addSublayer(percent)
            plate.layer.addSublayer(code)
            layer.addSublayer(plate.layer)
        }
        plate.setCluster([percentBox])
        Self.placeCode(codeText, code, plate)
        if context.redacted {
            let bar = HUDRedaction.bar(replacing: plate.titleFrame, style: HUDType.denseRowLabel, width: HUDRedaction.width(for: operation.title), env: env)
            HUDMotion.perform { plate.layer.addSublayer(bar) }
        }
        // One grip over the row: a press opens the operation, its dots beside the notch.
        let dots = HUDDragGrip.dotsSize
        let grip = HUDDragGrip(id: "map.panel.grip:" + operation.id.uuidString, label: context.redacted ? L10n.text("Redacted", "已隐藏") : operation.title,
                               size: plate.layer.bounds.size,
                               dotsAt: CGPoint(x: (HUDMetric.denseRowInset - dots.width) / 2 + HUDMetric.denseRowNotch.width / 2,
                                               y: (height - dots.height) / 2), env: env)
        let id = operation.id
        grip.onActivate = { [weak self] in self?.onOpen?(id) }
        grip.onDrag = { [weak self, weak grip] phase, point in
            guard let self, let grip else { return }
            self.dragRow(id, phase, at: self.layer.convert(point, from: grip.layer))
        }
        HUDMotion.perform { grip.layer.frame.origin = .zero; plate.layer.addSublayer(grip.layer) }
        env.applyScale(to: plate.layer)
        return Row(id: id, branch: branch, plate: plate, grip: grip, code: code, percent: percent)
    }

    /// A row's code and the title after it: at least `Panel.codeWidth`, and
    /// `Panel.codeGap` past a longer code (the demo's `.orow .cd` min-width),
    /// so a drop that relabels a row moves only its title.
    private static func placeCode(_ text: String, _ code: HUDTextLayer, _ plate: HUDRowPlate) {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale, style = HUDType.denseRowCode
        let width = ceil(HUDText.width(text, style))
        HUDMotion.perform {
            code.text = text
            code.lineFrame = CGRect(x: HUDMetric.denseRowInset, y: (HUDMetric.denseRowHeight - style.size) / 2, width: width + 1, height: style.size)
        }
        plate.titleInset = max(P.codeWidth * ds, width + P.codeGap * ds)
    }

    /// The grey corner line of a branch row, in the row's own px: from the
    /// gap above to its middle, and on down to the next row while more of its branch line follows.
    @discardableResult private static func cornerPath(height: CGFloat, more: Bool, into path: CGMutablePath = CGMutablePath(), at origin: CGPoint = .zero) -> CGMutablePath {
        let ds = MapOperationMetric.demoScale, line = MapOperationMetric.Panel.cornerLine
        let left = origin.x + line.minX * ds, middle = origin.y + height / 2
        path.move(to: CGPoint(x: left, y: origin.y + line.minY * ds)); path.addLine(to: CGPoint(x: left, y: middle))
        path.addLine(to: CGPoint(x: left + line.width * ds, y: middle))
        if more { path.move(to: CGPoint(x: left, y: middle)); path.addLine(to: CGPoint(x: left, y: origin.y + height - line.minY * ds)) }
        return path
    }

    /// Slot `index`'s frame (list px): branch rows stand `branchIndent` in and narrower.
    private func slotFrame(_ index: Int, branch: Bool) -> CGRect {
        let indent = branch ? MapOperationMetric.Panel.branchIndent * MapOperationMetric.demoScale : 0
        return CGRect(x: x + indent, y: top + CGFloat(index) * pitch, width: rowWidth(branch: branch), height: HUDMetric.denseRowHeight)
    }

    /// The grey corner lines of the branch rows of `operations`, each in its slot.
    private func cornersPath(_ operations: [MapOperation]) -> CGPath {
        let path = CGMutablePath()
        for (index, operation) in operations.enumerated() where operation.under != nil {
            let more = operations[(index + 1)...].contains { $0.under == operation.under }
            Self.cornerPath(height: HUDMetric.denseRowHeight, more: more, into: path, at: slotFrame(index, branch: true).origin)
        }
        return path
    }

    /// The rows of `operations`, the corner lines and the add row (or the
    /// limit line) at their places; the rows in `gliding` move there from
    /// where they show (after a drop, or back after a drop that saved nothing).
    private func layOut(_ operations: [MapOperation], gliding: Set<UUID> = []) {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale
        HUDMotion.perform {
            for (index, row) in rows.prefix(operations.count).enumerated() {
                let rowLayer = row.plate.layer, origin = slotFrame(index, branch: row.branch).origin
                if gliding.contains(row.id), rowLayer.frame.origin != origin { HUDMotion.glide(rowLayer, to: origin, env: env) } else { rowLayer.frame.origin = origin }
            }
            corners.path = cornersPath(operations)
            let y = top + CGFloat(min(rows.count, operations.count)) * pitch
            let rowHeight = P.addRowHeight * ds
            addField?.layer.frame.origin = CGPoint(x: x, y: y)
            addButton?.layer.frame.origin = CGPoint(x: x + width - rowHeight, y: y)
            limitNote?.lineFrame = CGRect(x: x, y: y + (rowHeight - P.sectionSize * ds) / 2, width: width, height: P.sectionSize * ds)
            bottom = addField != nil || limitNote != nil ? y + rowHeight : y - P.rowGap * ds
            layer.frame = CGRect(x: 0, y: 0, width: x + width, height: bottom)
        }
    }

    /// + ADD OPERATION while there is room, else the limit line at eight.
    private func buildAddRow(_ assignment: MapAssignment, addable: Bool) {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale, rowHeight = P.addRowHeight * ds, gap = P.rowGap * ds
        HUDMotion.perform { [addField?.layer, addButton?.layer, limitNote].compactMap { $0 }.forEach { $0.removeFromSuperlayer() } }
        addField = nil; addButton = nil; limitNote = nil
        if addable {
            var options = HUDDesignTextField.Options()
            options.maximumLength = MapOperationRules.maximumTitleLength
            let field = HUDDesignTextField(id: "map.panel.addOperation", label: L10n.text("ADD OPERATION", "添加作战"), text: "",
                                           placeholder: L10n.text("ADD OPERATION", "添加作战"), size: CGSize(width: width - rowHeight - gap, height: rowHeight),
                                           options: options, env: env)
            let plus = HUDIconButton(id: "map.panel.addOperation.plus", label: L10n.text("ADD OPERATION", "添加作战"), icon: .plus,
                                     side: rowHeight, iconSize: P.percentSize * ds, env: env)
            // Return or + adds; a commit alone (a click elsewhere, a swap) only keeps the text.
            field.onReturn = { [weak self, weak field] in self?.submit(field) }
            plus.onActivate = { [weak self, weak field] in self?.submit(field) }
            register(field)
            HUDMotion.perform { layer.addSublayer(field.layer); layer.addSublayer(plus.layer) }
            env.applyScale(to: field.layer); env.applyScale(to: plus.layer)
            addField = field; addButton = plus
        } else if assignment.operations.count >= MapOperationRules.maximumOperations {
            let note = HUDTextLayer(L10n.text("\(MapOperationRules.maximumOperations) OPERATIONS MAX", "最多\(MapOperationRules.maximumOperations)个作战"),
                                    style: HUDTextStyle(size: P.sectionSize * ds, weight: .bold, color: HUDColor.description, tracking: P.keyTracking, uppercase: true))
            HUDMotion.perform { layer.addSublayer(note) }
            env.applyScale(to: note)
            limitNote = note
        }
    }

    private func submit(_ field: HUDDesignTextField?) {
        guard let field else { return }
        let text = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { field.setInvalid(true, shake: true); return }
        let count = shown.count
        onAdd?(text)
        // Taken (the model's change came back through `update`): the row is empty for the next one.
        if shown.count > count { addField?.setText("") }
    }

    /// The list for `assignment`: values in place; when the shape changed,
    /// the rows kept, built and dropped, and the add row, laid out again.
    /// Returns the controls that left and joined.
    func update(_ assignment: MapAssignment, _ context: MapOperationPanel.Context) -> (removed: [HUDControl], added: [HUDControl]) {
        let addable = Self.addable(assignment, context)
        let next = Self.shape(assignment, addable: addable)
        // The model changed under a drag (another edit, a reload): the row goes back first.
        if !landing { cancelDrag() }
        let glide = landing
        landing = false
        shown = assignment.operations
        editable = context.editable
        var removed: [HUDControl] = [], added: [HUDControl] = []
        let labels = MapOperationAssignments.labels(assignment)
        if next != shape {
            let before = controls
            var kept: [UUID: Row] = [:], staying: Set<UUID> = []
            for row in rows { kept[row.id] = row }
            rows = assignment.operations.map { operation in
                let branch = operation.under != nil
                guard var row = kept[operation.id] else { return makeRow(operation, code: labels[operation.id] ?? assignment.code, branch: branch, context: context) }
                kept[operation.id] = nil; staying.insert(row.id)
                // Into or out of a branch line: the row narrows or widens in place.
                if row.branch != branch {
                    row.branch = branch
                    row.plate.setWidth(rowWidth(branch: branch))
                    row.grip.setSize(row.plate.layer.bounds.size)
                }
                return row
            }
            HUDMotion.perform { kept.values.forEach { $0.plate.layer.removeFromSuperlayer() } }
            if shape.last != next.last || (assignment.operations.count >= MapOperationRules.maximumOperations) != (limitNote != nil) || shape.isEmpty {
                buildAddRow(assignment, addable: addable)
            }
            shape = next
            layOut(assignment.operations, gliding: glide ? staying : [])
            // Every control leaves and joins again in the new order (the
            // page's order is what VoiceOver reads); the owner clears only the ones that left.
            removed = before; added = controls
        }
        for (row, operation) in zip(rows, assignment.operations) {
            let status = MapOperationAssignments.status(operation, in: assignment, today: context.today)
            let code = labels[operation.id] ?? assignment.code
            if row.code.text != code { Self.placeCode(code, row.code, row.plate) }
            HUDMotion.perform { row.percent.text = HUDFormat.percent(MapOperationAssignments.progress(operation)) }
            if !context.redacted, row.plate.label != operation.title { row.plate.setTitle(operation.title); row.grip.label = operation.title }
            row.plate.notchTone = MapOperationFormat.tone(status)
        }
        return (removed, added)
    }

    // MARK: Row drag

    private func dragRow(_ id: UUID, _ phase: HUDDragGrip.Phase, at point: CGPoint) {
        switch phase {
        case .began:
            guard drag == nil, editable, rows.count > 1, let row = rows.first(where: { $0.id == id }),
                  let lifted = HUDListReorder(lifting: id, order: rows.map(\.id), layer: row.plate.layer, grabY: point.y, top: top, pitch: pitch, env: env)
            else { return }
            drag = (id, lifted, point, row.plate.notchTone, nil)
            let shadow = MapOperationMetric.Drag.lifted, ds = MapOperationMetric.demoScale
            HUDMotion.perform {
                let plate = row.plate.layer
                plate.zPosition = MapOperationMetric.Drag.liftDepth
                plate.shadowColor = HUDColor.black(1); plate.shadowOpacity = shadow.alpha
                plate.shadowOffset = CGSize(width: 0, height: shadow.drop * ds); plate.shadowRadius = shadow.blur * ds / 2
                plate.shadowPath = CGPath(rect: plate.bounds, transform: nil)
                plate.opacity = MapOperationMetric.Drag.liftedOpacity
            }
            row.plate.notchTone = HUDColor.accentInk
        case .moved:
            guard var current = drag, current.id == id, let index = rows.firstIndex(where: { $0.id == id }) else { return }
            let ds = MapOperationMetric.demoScale, range = MapOperationMetric.Drag.horizontal
            let plate = rows[index].plate.layer
            current.reorder.moveFreely(to: point, from: current.start, horizontal: (range.lowerBound * ds)...(range.upperBound * ds),
                                       list: layer, root: layer, layer: plate)
            let next = intent(dragging: index, current.reorder, previous: current.intent)
            // The other rows move only when the drop changes (a slot crossed, the branch edge).
            if next != current.intent {
                current.intent = next
                showDrop(next, dragging: id)
            }
            drag = current
            if !dropCorner.isHidden { HUDMotion.perform { dropCorner.position = plate.frame.origin } }
        case .ended:
            guard let current = drag, current.id == id else { return }
            drag = nil
            hideMarks()
            guard let row = rows.first(where: { $0.id == id }) else { return }
            settle(row, tone: current.tone)
            // Cut short (a swap, a leave, the HUD's close): back at once, nothing saved.
            guard !isCancelling() else { snapBack(current.reorder); return }
            if let intent = current.intent {
                landing = true
                onMove?(id, intent)
                // Saved: the model's change laid the rows out (`update`); the
                // others already stand there and the dropped row glides into its slot.
                guard landing else { return }
                landing = false
            }
            // Nowhere to go, refused or unchanged: every row glides back to its place.
            current.reorder.drop(row.plate.layer, env: env)
            layOut(shown, gliding: Set(rows.map(\.id)).subtracting([id]))
        }
    }

    private func plateLayer(_ id: UUID) -> CALayer? { rows.first { $0.id == id }?.plate.layer }

    /// The lifted look goes; the notch takes its resting tone again.
    private func settle(_ row: Row, tone: CGColor?) {
        let plate = row.plate.layer
        HUDMotion.perform { plate.shadowOpacity = 0; plate.shadowPath = nil; plate.opacity = 1; plate.zPosition = 0 }
        HUDMotion.animate(plate, "transform.scale", to: 1, duration: HUDDuration.listSlide, timing: HUDEasing.listSlide, env: env,
                          shown: plate.value(forKeyPath: "transform.scale"))
        row.plate.notchTone = tone
    }

    /// The drop the lifted row makes now (the demo's rule, `dropIntent`):
    /// the row in the slot it is nearest, other than its own, and how far
    /// down that row its middle is, so the same move does the same for every
    /// place the row was grabbed; `previous` keeps a branch edge steady.
    /// The middle is where the pointer puts it (`pointerTop`), not where the
    /// list's ends stop the row, so a branch taken above its parent in the
    /// first slot still lands before that parent.
    private func intent(dragging index: Int, _ reorder: HUDListReorder<UUID>,
                        previous: MapOperationAssignments.DropIntent?) -> MapOperationAssignments.DropIntent? {
        let plate = rows[index].plate.layer, slot = reorder.nearestSlot, height = HUDMetric.denseRowHeight
        let middle = reorder.pointerTop + plate.bounds.height / 2
        let fraction = (middle - reorder.slotY(slot)) / height
        return MapOperationAssignments.dropIntent(source: index, hovered: slot == index ? nil : slot, shift: reorder.shift / MapOperationMetric.demoScale,
                                                  fraction: fraction, in: shown, previous: previous)
    }

    /// The other rows make room where `intent` lands, worked out by the
    /// model's own move (a drop after a row with a branch line opens the gap
    /// below that line): each glides to its slot, the corner lines follow,
    /// the ring stands on a row the dragged one would join as a branch, and
    /// the lifted row shows the corner line while it would land as a branch.
    /// Without a drop the rows go back to their places.
    private func showDrop(_ intent: MapOperationAssignments.DropIntent?, dragging id: UUID) {
        var preview = shown
        if let intent { _ = MapOperationAssignments.move(id, relativeTo: intent.target, mode: intent.mode, in: &preview) }
        let target = intent?.mode == .branch ? intent.flatMap { intent in rows.first { $0.id == intent.target } } : nil
        let slot = preview.firstIndex { $0.id == id }
        let branch = slot.map { preview[$0].under != nil } ?? false
        HUDMotion.perform {
            for (index, operation) in preview.enumerated() where operation.id != id {
                guard let row = rows.first(where: { $0.id == operation.id }) else { continue }
                let origin = slotFrame(index, branch: row.branch).origin
                if row.plate.layer.frame.origin != origin { HUDMotion.glide(row.plate.layer, to: origin, env: env) }
            }
            corners.path = cornersPath(preview)
            landingSlot = intent == nil ? nil : slot.map { slotFrame($0, branch: branch) }
            dropCorner.isHidden = !branch
            if let target, let goal = preview.firstIndex(where: { $0.id == target.id }) {
                let frame = slotFrame(goal, branch: target.branch), ringed = target.plate.layer.presentation() ?? target.plate.layer
                let shown = CGPoint(x: ringed.position.x + ringed.bounds.width * (0.5 - ringed.anchorPoint.x),
                                    y: ringed.position.y + ringed.bounds.height * (0.5 - ringed.anchorPoint.y))
                let wasHidden = dropRing.isHidden
                dropRing.isHidden = false
                dropRing.bounds = CGRect(origin: .zero, size: frame.size)
                // With the row it rings, from where that row shows.
                HUDMotion.animate(dropRing, "position", to: NSValue(point: CGPoint(x: frame.midX, y: frame.midY)), duration: HUDDuration.listSlide,
                                  timing: HUDEasing.listSlide, env: env, shown: wasHidden ? NSValue(point: shown) : nil)
            } else {
                dropRing.isHidden = true
            }
        }
    }

    private func hideMarks() {
        landingSlot = nil
        HUDMotion.perform { dropRing.isHidden = true; dropCorner.isHidden = true }
    }

    /// Every row back at once in the shown order (a drag cut short or the model changed under it).
    private func snapBack(_ reorder: HUDListReorder<UUID>) {
        reorder.cancel(restoring: rows.map(\.id), layers: plateLayer)
        for row in rows { row.plate.layer.removeAnimation(forKey: "hud.position") }
        layOut(shown)
    }

    /// A lifted row goes back at once and nothing is saved (the model
    /// changed under it, Esc, or the panel shows something else).
    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        hideMarks()
        if let row = rows.first(where: { $0.id == current.id }) { settle(row, tone: current.tone) }
        snapBack(current.reorder)
        return true
    }

}

/// The operation panel's checklist (DESIGN §4): up to three `HUDTaskCard`s at
/// the panel's width (toggle checks, × removes), or one "Mark as cleared"
/// card without a ×, and the add-item row (Return or + adds) while there is room.
private final class Checklist {
    let layer = HUDLayer.plain("map.panel.checklist")
    private(set) var cards: [HUDTaskCard] = []
    private(set) var controls: [HUDControl] = []
    private(set) var rowLayers: [CALayer] = []
    private(set) var addField: HUDDesignTextField?
    private(set) var bottom: CGFloat = 0
    private let shape: [String]
    var onToggle: ((Int?) -> Void)?
    var onRemove: ((Int) -> Void)?
    var onAdd: ((String) -> Void)?

    private static func shape(_ operation: MapOperation, locked: Bool, addable: Bool, editable: Bool, redacted: Bool) -> [String] {
        operation.checklist.map(\.text) + ["\(locked)|\(addable)|\(editable)|\(redacted)"]
    }

    init(operation: MapOperation, locked: Bool, context: MapOperationPanel.Context, top: CGFloat, x: CGFloat, width: CGFloat,
         env: HUDDesignEnvironment, register: (HUDDesignTextField) -> Void) {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale
        let owner = context.progress.state.assignments.first { $0.operations.contains { $0.id == operation.id } }
        let addable = context.editable && owner.map { context.progress.canAddChecklistItem(to: operation.id, in: $0.id) } ?? false
        shape = Self.shape(operation, locked: locked, addable: addable, editable: context.editable, redacted: context.redacted)
        let items: [(title: String, done: Bool, index: Int?)] = operation.checklist.isEmpty
            ? [(L10n.text("Mark as cleared", "标记为完成"), operation.markedCleared, nil)]
            : operation.checklist.enumerated().map { ($0.element.text, $0.element.done, $0.offset) }
        var y = top
        for item in items {
            let card = HUDTaskCard(id: "map.panel.item:" + (item.index.map(String.init) ?? "mark"), title: item.title, done: item.done,
                                   redacted: context.redacted && item.index != nil, width: width, sideWidth: P.checklistSide,
                                   deletable: item.index != nil && !locked && context.editable, env: env)
            let index = item.index
            card.onToggle = { [weak self] _ in self?.onToggle?(index) }
            if let index { card.onDelete = { [weak self] in self?.onRemove?(index) } }
            card.action.isEnabled = !locked && context.editable
            HUDMotion.perform { card.layer.frame.origin = CGPoint(x: x, y: y); layer.addSublayer(card.layer) }
            cards.append(card)
            controls += card.controls
            rowLayers.append(card.layer)
            y += HUDTaskCard.height + HUDMetric.rowGap
        }
        bottom = y - HUDMetric.rowGap
        if addable && !locked {
            let rowHeight = P.addRowHeight * ds, gap = P.rowGap * ds
            var options = HUDDesignTextField.Options()
            options.maximumLength = MapOperationRules.maximumItemLength
            let field = HUDDesignTextField(id: "map.panel.addItem", label: L10n.text("Add a checklist item", "添加检查项"), text: "",
                                           placeholder: L10n.text("Add a checklist item", "添加检查项"),
                                           size: CGSize(width: width - rowHeight - gap, height: rowHeight), options: options, env: env)
            let plus = HUDIconButton(id: "map.panel.addItem.plus", label: L10n.text("Add a checklist item", "添加检查项"), icon: .plus,
                                     side: rowHeight, iconSize: P.percentSize * ds, env: env)
            field.onReturn = { [weak self, weak field] in self?.submit(field) }
            plus.onActivate = { [weak self, weak field] in self?.submit(field) }
            register(field)
            HUDMotion.perform {
                field.layer.frame.origin = CGPoint(x: x, y: y)
                plus.layer.frame.origin = CGPoint(x: x + width - rowHeight, y: y)
                layer.addSublayer(field.layer); layer.addSublayer(plus.layer)
            }
            addField = field
            controls += [field, plus]
            rowLayers.append(field.layer)
            bottom = y + rowHeight
        }
        HUDMotion.perform { layer.frame = CGRect(x: 0, y: 0, width: x + width, height: bottom) }
    }

    private func submit(_ field: HUDDesignTextField?) {
        guard let field else { return }
        let text = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { field.setInvalid(true, shake: true); return }
        onAdd?(text)
    }

    /// Done states in place (a card flips as it does in Notes); false when
    /// the items, the lock or the room changed (the panel builds the lower part again).
    func update(_ operation: MapOperation, locked: Bool, context: MapOperationPanel.Context) -> Bool {
        let owner = context.progress.state.assignments.first { $0.operations.contains { $0.id == operation.id } }
        let addable = context.editable && owner.map { context.progress.canAddChecklistItem(to: operation.id, in: $0.id) } ?? false
        guard Self.shape(operation, locked: locked, addable: addable, editable: context.editable, redacted: context.redacted) == shape else { return false }
        let done = operation.checklist.isEmpty ? [operation.markedCleared] : operation.checklist.map(\.done)
        for (card, value) in zip(cards, done) where card.isDone != value { card.setDone(value, animated: true) }
        return true
    }
}

/// The focus length (DESIGN §4): Work Mode's shared picker, 15 / 25 / 50 and
/// Custom; Custom swaps in the custom field, which takes minutes or minutes
/// and seconds; an entry it cannot read shakes.
final class MapOperationFocusPicker {
    let layer = HUDLayer.plain("map.panel.focus")
    private(set) var controls: [HUDControl] = []
    private let id: String
    private let width: CGFloat
    private let env: HUDDesignEnvironment
    private let register: (HUDDesignTextField) -> Void
    private(set) var selected: TimeInterval
    private var segments: HUDSegmentedControl?
    private(set) var customField: HUDDesignTextField?
    private var enabled = true
    var onPick: ((TimeInterval) -> Void)?
    var onControlsChanged: ((_ removed: [HUDControl], _ added: [HUDControl]) -> Void)?

    init(id: String, selected: TimeInterval, origin: CGPoint, width: CGFloat, env: HUDDesignEnvironment, register: @escaping (HUDDesignTextField) -> Void) {
        self.id = id; self.selected = selected; self.width = width; self.env = env; self.register = register
        HUDMotion.perform { layer.frame = CGRect(origin: origin, size: CGSize(width: width, height: HUDSegmentedControl.height)) }
        showSegments()
    }

    private func showSegments() {
        let made = HUDDurationPicker.segments(id: id, label: L10n.text("FOCUS BLOCK", "专注时长"), presets: MapOperationRules.focusPresets,
                                              selected: selected, width: width, env: env,
                                              onPreset: { [weak self] index in self?.pick(MapOperationRules.focusPresets[index]) },
                                              onCustom: { [weak self] in self?.openCustom() })
        HUDMotion.perform { made.layer.frame.origin = .zero; layer.addSublayer(made.layer) }
        made.segments.forEach { $0.isEnabled = enabled }
        segments = made
        swapControls(to: [made] + made.segments)
    }

    private func swapControls(to next: [HUDControl]) {
        let removed = controls
        controls = next
        onControlsChanged?(removed, next)
    }

    private func pick(_ seconds: TimeInterval) {
        selected = seconds
        onPick?(seconds)
    }

    private func openCustom() {
        guard enabled else { return }
        let field = HUDDurationPicker.customField(id: id + ".custom", label: L10n.text("Custom focus length: minutes and seconds", "自定义专注时长：分和秒"),
                                                  width: width, env: env,
                                                  onCommit: { [weak self] text in self?.commitCustom(text) },
                                                  onCancel: { [weak self] in self?.closeCustom() })
        field.setText(WorkModeDuration.editText(selected))
        register(field)
        HUDMotion.perform { segments?.layer.removeFromSuperlayer(); field.layer.frame.origin = .zero; layer.addSublayer(field.layer) }
        segments = nil
        customField = field
        swapControls(to: [field])
        field.beginEditing()
    }

    private func commitCustom(_ text: String) {
        guard let seconds = WorkModeDuration.parse(text), MapOperationText.isFocusLength(seconds) else {
            customField?.setInvalid(true, shake: true); return
        }
        closeCustom()
        pick(seconds)
    }

    private func closeCustom() {
        guard let field = customField else { return }
        customField = nil
        HUDMotion.perform { field.layer.removeFromSuperlayer() }
        showSegments()
    }

    /// The model's length in place.
    func select(_ seconds: TimeInterval) {
        selected = seconds
        segments?.select(MapOperationRules.focusPresets.firstIndex(of: seconds) ?? MapOperationRules.focusPresets.count, notify: false)
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        segments?.segments.forEach { $0.isEnabled = on }
        customField?.isEnabled = on
    }
}

/// The forms (the demo's `renderForm` and `renderOpForm`): a new
/// assignment (TITLE, SECTOR and CODENAME side by side, DEADLINE, the
/// operations one per field with the note), an assignment's edit (the
/// sector shown, not changed) and an operation's edit (TITLE and the focus
/// length). The code of a new assignment follows its title as it is typed.
final class MapOperationForm {
    let layer = HUDLayer.plain("map.form")
    private(set) var controls: [HUDControl] = []
    private(set) var rowLayers: [CALayer] = []
    private(set) var draft: MapOperationPanel.Draft
    private let content: MapOperationPanel.Content
    private let env: HUDDesignEnvironment
    private let register: (HUDDesignTextField) -> Void
    private let codes: MapOperationCodeTable?
    private let x: CGFloat, width: CGFloat
    private(set) var titleField: HUDDesignTextField?
    private(set) var codenameField: HUDDesignTextField?
    private(set) var sectorDropdown: HUDDropdown?
    private(set) var deadlineDropdown: HUDDropdown?
    private(set) var operationFields: [HUDDesignTextField] = []
    private(set) var operationScroll: HUDScrollArea?
    private var keyLine: HUDTextLayer?
    private(set) var focus: MapOperationFocusPicker?
    private(set) var code = ""
    /// The title `code` was made from.
    private(set) var codeTitle = ""
    /// The store takes edits (`setEditable`): the operation fields laid out again follow it.
    private var editable: Bool
    var onDraft: ((MapOperationPanel.Draft) -> Void)?
    var onSubmit: (() -> Void)?
    var onPickSector: ((HUDControl) -> Void)?
    var onPickDeadline: ((HUDControl) -> Void)?
    var onControlsChanged: ((_ removed: [HUDControl], _ added: [HUDControl]) -> Void)?

    init(content: MapOperationPanel.Content, draft: MapOperationPanel.Draft, context: MapOperationPanel.Context, top: CGFloat, x: CGFloat,
         width: CGFloat, bottom: CGFloat, env: HUDDesignEnvironment, register: @escaping (HUDDesignTextField) -> Void) {
        typealias P = MapOperationMetric.Panel
        self.content = content; self.draft = draft; self.env = env; self.register = register; self.x = x; self.width = width
        codes = context.codes
        editable = context.editable
        let ds = MapOperationMetric.demoScale
        let assignment = content.assignment.flatMap { id in context.progress.state.assignments.first { $0.id == id } }
        HUDMotion.perform { layer.frame = CGRect(x: 0, y: 0, width: x + width, height: bottom) }
        // The title block: ASSIGNMENT and the code (live for a new one), NEW or EDIT.
        let key: String, shownCode: String
        switch content {
        case .editOperation(let id, _):
            key = L10n.text("OPERATION", "OPERATION")
            shownCode = assignment.flatMap { MapOperationAssignments.labels($0)[id] } ?? ""
        case .editAssignment:
            key = L10n.text("ASSIGNMENT", "作战委托"); shownCode = assignment?.code ?? ""
        default:
            key = L10n.text("ASSIGNMENT", "作战委托"); shownCode = ""
        }
        let keyText = HUDTextLayer(style: HUDType.label), name = HUDTextLayer(content == .newAssignment ? L10n.text("NEW", "新建") : L10n.text("EDIT", "编辑"),
                                                         style: HUDTextStyle(size: P.titleSize * ds, weight: .bold, color: HUDColor.titleText))
        HUDMotion.perform {
            keyText.lineFrame = CGRect(x: x, y: top, width: width, height: P.codeSize * ds)
            name.lineFrame = CGRect(x: x, y: top + (P.codeSize + P.titleGap) * ds, width: width, height: P.titleSize * ds * P.titleLineHeight)
            layer.addSublayer(keyText); layer.addSublayer(name)
        }
        keyLine = keyText
        var y = name.lineFrame.maxY + P.fieldGap * ds
        func label(_ text: String, at origin: CGPoint, width: CGFloat) {
            let size = P.fieldLabelSize * ds
            let line = HUDTextLayer(text, style: HUDTextStyle(size: size, weight: .bold, color: HUDColor.caption, tracking: P.fieldLabelTracking, uppercase: true))
            HUDMotion.perform { line.lineFrame = CGRect(x: origin.x, y: origin.y, width: width, height: size); layer.addSublayer(line) }
        }
        let labelStep = (P.fieldLabelSize + P.fieldLabelGap) * ds, fieldHeight = P.fieldHeight
        func field(_ id: String, title: String, text: String, at origin: CGPoint, width: CGFloat, options: HUDDesignTextField.Options) -> HUDDesignTextField {
            let made = HUDDesignTextField(id: id, label: title, text: text, size: CGSize(width: width, height: fieldHeight), options: options, env: env)
            register(made)
            made.isEnabled = context.editable
            HUDMotion.perform { made.layer.frame.origin = origin; layer.addSublayer(made.layer) }
            controls.append(made)
            return made
        }
        // TITLE
        label(L10n.text("TITLE", "标题"), at: CGPoint(x: x, y: y), width: width)
        var titleOptions = HUDDesignTextField.Options()
        titleOptions.maximumLength = MapOperationRules.maximumTitleLength
        let title = field("map.form.title", title: L10n.text("TITLE", "标题"), text: draft.title, at: CGPoint(x: x, y: y + labelStep), width: width,
                          options: titleOptions)
        // The committed text only: an input method's composition never reaches the draft or the code.
        title.onChange = { [weak self, weak title] _ in if let title { self?.titleChanged(title.text) } }
        title.onCommit = { [weak self] text in self?.titleChanged(text) }
        title.onReturn = { [weak self] in self?.onSubmit?() }
        titleField = title
        rowLayers.append(title.layer)
        y += labelStep + fieldHeight + P.fieldGap * ds
        if content == .newAssignment || content.operation == nil {
            // SECTOR and CODENAME side by side.
            let half = (width - P.pairGap * ds) / 2
            label(L10n.text("SECTOR", "区域"), at: CGPoint(x: x, y: y), width: half)
            label(L10n.text("CODENAME", "行动名"), at: CGPoint(x: x + half + P.pairGap * ds, y: y), width: half)
            let sector = HUDDropdown(id: "map.form.sector", label: L10n.text("SECTOR", "区域"), value: TerraNames.sector(draft.sector) ?? draft.sector,
                                     size: .small, width: half, env: env)
            sector.isEnabled = content == .newAssignment && context.editable
            sector.onActivate = { [weak self, weak sector] in if let sector { self?.onPickSector?(sector) } }
            HUDMotion.perform { sector.layer.frame.origin = CGPoint(x: x, y: y + labelStep); layer.addSublayer(sector.layer) }
            controls.append(sector)
            sectorDropdown = sector
            var codenameOptions = HUDDesignTextField.Options()
            codenameOptions.filter = MapOperationText.codename
            let codename = field("map.form.codename", title: L10n.text("CODENAME", "行动名"), text: draft.codename,
                                 at: CGPoint(x: x + half + P.pairGap * ds, y: y + labelStep), width: half, options: codenameOptions)
            codename.onChange = { [weak self, weak codename] _ in if let codename { self?.change { $0.codename = codename.text } } }
            codename.onCommit = { [weak self] text in self?.change { $0.codename = text } }
            codename.onReturn = { [weak self] in self?.onSubmit?() }
            codenameField = codename
            rowLayers.append(sector.layer)
            y += labelStep + fieldHeight + P.fieldGap * ds
            // DEADLINE
            label(L10n.text("DEADLINE", "截止时间"), at: CGPoint(x: x, y: y), width: width)
            let deadline = HUDDropdown(id: "map.form.deadline", label: L10n.text("DEADLINE", "截止时间"),
                                       value: MapOperationFormat.date(draft.deadline, zone: context.zone), size: .small, width: width, env: env)
            deadline.isEnabled = context.editable
            deadline.onActivate = { [weak self, weak deadline] in if let deadline { self?.onPickDeadline?(deadline) } }
            HUDMotion.perform { deadline.layer.frame.origin = CGPoint(x: x, y: y + labelStep); layer.addSublayer(deadline.layer) }
            controls.append(deadline)
            deadlineDropdown = deadline
            rowLayers.append(deadline.layer)
            y += labelStep + fieldHeight + P.fieldGap * ds
        }
        if content == .newAssignment {
            // OPERATIONS: one field per operation and an empty one while there is room.
            label(L10n.text("OPERATIONS (ONE PER LINE, UP TO \(MapOperationRules.maximumOperations))",
                            "作战（每行一项，最多\(MapOperationRules.maximumOperations)项）"), at: CGPoint(x: x, y: y), width: width)
            y += labelStep
            let scroll = HUDScrollArea(frame: CGRect(x: x, y: y, width: width, height: bottom - P.fieldGap * ds - y))
            HUDMotion.perform { layer.addSublayer(scroll.layer) }
            operationScroll = scroll
            rowLayers.append(scroll.layer)
            layOutOperations()
        } else if case .editOperation = content {
            label(L10n.text("FOCUS BLOCK", "专注时长"), at: CGPoint(x: x, y: y), width: width)
            let picker = MapOperationFocusPicker(id: "map.form.focus", selected: draft.focus, origin: CGPoint(x: x, y: y + labelStep), width: width, env: env,
                                     register: register)
            picker.onPick = { [weak self] seconds in self?.change { $0.focus = seconds } }
            picker.onControlsChanged = { [weak self] removed, added in self?.swap(removed, added) }
            picker.setEnabled(context.editable)
            HUDMotion.perform { layer.addSublayer(picker.layer) }
            focus = picker
            controls += picker.controls
            rowLayers.append(picker.layer)
        }
        code = content == .newAssignment ? Self.code(draft.title, codes: codes) : shownCode
        codeTitle = draft.title
        HUDMotion.perform { keyText.runs = Self.runs(key: key, code: code) }
    }

    /// Glyphs, the same in every language: the code line while the title
    /// makes no code, and the empty operation field's placeholder.
    private static let noCode = "--", addPlaceholder = "+"

    private static func runs(key: String, code: String) -> [HUDText.Run] {
        typealias P = MapOperationMetric.Panel
        let ds = MapOperationMetric.demoScale
        return [HUDText.Run(key + " ", HUDTextStyle(size: P.keySize * ds, weight: .regular, color: HUDColor.menuText, tracking: P.keyTracking, uppercase: true)),
                HUDText.Run(" " + (code.isEmpty ? noCode : code), HUDTextStyle(size: P.codeSize * ds, weight: .medium, color: HUDColor.titleText))]
    }

    /// The new assignment's code from its title, `--` while it makes none.
    static func code(_ title: String, codes: MapOperationCodeTable?) -> String {
        guard let codes, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return MapOperationCode.make(title: title, table: codes)
    }

    private func change(_ body: (inout MapOperationPanel.Draft) -> Void) {
        body(&draft)
        onDraft?(draft)
    }

    /// The draft follows the title; a new assignment's code follows it from the canvas (`setCode`).
    private func titleChanged(_ text: String) { change { $0.title = text } }

    /// The code worked out for `title` (off the main thread: the tokenizer
    /// reads its word data on its first use, about 8 ms).
    func setCode(_ next: String, for title: String) {
        codeTitle = title
        guard content == .newAssignment, next != code else { return }
        code = next
        HUDMotion.perform { keyLine?.runs = Self.runs(key: L10n.text("ASSIGNMENT", "作战委托"), code: next) }
    }

    /// The operation fields from the draft, and an empty one while there is room.
    private func layOutOperations() {
        typealias P = MapOperationMetric.Panel
        guard let scroll = operationScroll else { return }
        let ds = MapOperationMetric.demoScale, height = P.fieldHeight, gap = P.operationFieldGap * ds
        let removed = operationFields
        HUDMotion.perform { removed.forEach { $0.layer.removeFromSuperlayer() } }
        var texts = draft.operations
        if texts.count < MapOperationRules.maximumOperations { texts.append("") }
        var options = HUDDesignTextField.Options()
        options.maximumLength = MapOperationRules.maximumTitleLength
        var fields: [HUDDesignTextField] = []
        var y: CGFloat = 0
        for (index, text) in texts.enumerated() {
            let field = HUDDesignTextField(id: "map.form.operation:\(index)", label: L10n.text("OPERATIONS", "作战") + " " + HUDFormat.pad2(index + 1),
                                           text: text, placeholder: text.isEmpty ? Self.addPlaceholder : "", size: CGSize(width: width, height: height),
                                           options: options, env: env)
            field.isEnabled = editable
            register(field)
            field.onCommit = { [weak self] value in self?.operationCommitted(index, value) }
            field.onReturn = { [weak self] in self?.operationReturned(index) }
            HUDMotion.perform { field.layer.frame.origin = CGPoint(x: 0, y: y); scroll.content.addSublayer(field.layer) }
            fields.append(field)
            y += height + gap
        }
        scroll.setContentHeight(y - gap)
        operationFields = fields
        env.applyScale(to: scroll.layer)
        swap(removed, fields)
    }

    private func swap(_ removed: [HUDControl], _ added: [HUDControl]) {
        controls.removeAll { control in removed.contains { $0 === control } }
        controls += added
        onControlsChanged?(removed, added)
    }

    /// A field's committed text goes into the draft (a commit also comes
    /// from a click elsewhere, a swap or the HUD's close, so the fields stay as
    /// they are; Return lays them out again).
    private func operationCommitted(_ index: Int, _ value: String) {
        let text = MapOperationText.sanitized(value, limit: MapOperationRules.maximumTitleLength)
        var list = draft.operations
        if index < list.count {
            if text.isEmpty { list.remove(at: index) } else { list[index] = text }
        } else if !text.isEmpty { list.append(text) }
        guard list != draft.operations else { return }
        change { $0.operations = list }
    }

    /// Return in an operation field (after its commit): an emptied field
    /// leaves, a filled last one brings a new empty one, and the next field edits.
    private func operationReturned(_ index: Int) {
        layOutOperations()
        let next = min(index + 1, operationFields.count - 1)
        if operationFields.indices.contains(next) { operationFields[next].beginEditing() }
    }

    func setSector(_ id: String, name: String) {
        change { $0.sector = id }
        sectorDropdown?.setValue(name)
    }

    func setDeadline(_ day: HUDCalendarDay, zone: TimeZone) {
        change { $0.deadline = day }
        deadlineDropdown?.setValue(MapOperationFormat.date(day, zone: zone))
    }

    func refuseTitle() {
        titleField?.setInvalid(true, shake: true)
        titleField?.beginEditing()
    }

    func setEditable(_ on: Bool) {
        editable = on
        ([titleField, codenameField] + operationFields).compactMap { $0 }.forEach { $0.isEnabled = on }
        deadlineDropdown?.isEnabled = on
        sectorDropdown?.isEnabled = on && content == .newAssignment
        focus?.setEnabled(on)
    }
}
