import AppKit
import QuartzCore

/// The Earth page's one wall clock (DESIGN §2, §7): one `HUDClock` with its
/// own one-second timer, which every clock row's `HUDClock` subscribes to
/// through its `scheduleTimer`, so the rows make no timer of their own. It
/// runs while at least one row is subscribed; `onTick` follows the rows on
/// each second. Earth hidden, inactive or the HUD closed: no timer.
final class EarthClockTicker {
    /// A row's subscription, its `HUDClock`'s timer.
    private final class Subscription: HUDClockTimer {
        weak var ticker: EarthClockTicker?
        let id: Int
        init(ticker: EarthClockTicker, id: Int) { self.ticker = ticker; self.id = id }
        func invalidate() { ticker?.unsubscribe(id) }
    }

    private let clock: HUDClock
    private var actions: [(id: Int, action: () -> Void)] = []
    private var nextID = 0
    var onTick: (() -> Void)?
    var isRunning: Bool { clock.isActive }

    /// `scheduleTimer` is `HUDClock`'s (nil: its own one-second timer on the main run loop).
    init(now: @escaping () -> Date, scheduleTimer: HUDClock.ScheduleTimer? = nil) {
        clock = HUDClock(now: now, scheduleTimer: scheduleTimer)
        clock.onChange = { [weak self] _ in self?.tick() }
    }

    /// A row clock's `scheduleTimer`.
    func subscribe(_ action: @escaping () -> Void) -> HUDClockTimer {
        nextID += 1
        actions.append((nextID, action))
        if !clock.isActive { clock.setActive(true) }
        return Subscription(ticker: self, id: nextID)
    }

    private func unsubscribe(_ id: Int) {
        actions.removeAll { $0.id == id }
        if actions.isEmpty, clock.isActive { clock.setActive(false) }
    }

    /// One transaction for the second: the rows' readings and the minute's
    /// work are committed together, not once per row.
    private func tick() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for entry in actions { entry.action() }
        onTick?()
        CATransaction.commit()
    }

    /// Runs `body` with the ticker kept running, so rows that stop and start
    /// again inside it (a preview move re-reading every row) make no new timer.
    func holding(_ body: () -> Void) {
        let hold = subscribe {}
        body()
        hold.invalidate()
    }
}

/// One clock of the Earth page's column (the demo's `.cr`): the shared dense
/// row at the demo's height with the city's name, a second line
/// (`THIS COMPUTER / UTC+8 / WORK HOURS`), the time with small seconds on the
/// right and, shown with the pointer on the row, its × (which takes room
/// beside the time only then, so the second line keeps it). The notch is the
/// state: work hours, awake or asleep. Its `HUDClock` (the controller's, kept
/// for the clock across page builds, so a rebuild makes no formatter) reads
/// the shown time (now plus the meeting window's preview) in the clock's
/// zone, ticked by `EarthClockTicker`; a reading is written only while the
/// canvas swaps no page.
final class EarthClockRow {
    let clock: HUDClock
    let plate: HUDRowPlate
    /// Nil on the last clock (D8) and on this computer's clock without a pin.
    let remove: HUDIconButton?
    private(set) var model: EarthClock
    private let timeGroup = HUDLayer.plain("map.clock.time")
    /// Holds the × and shows it with the row's hover (the button keeps its own opacity for its enabled state).
    private let removeHost = HUDLayer.plain("map.clock.remove.host")
    private var removeShown: Bool
    private var hovered = false
    private let time = HUDTextLayer(style: EarthClockRow.timeStyle)
    private let seconds = HUDTextLayer(style: EarthClockRow.secondsStyle)
    private let env: HUDDesignEnvironment
    private let canWrite: () -> Bool
    private let system: () -> TimeZone
    private(set) var state: EarthClocks.State?
    private var subline: String

    static var timeStyle: HUDTextStyle {
        HUDTextStyle(size: MapOperationMetric.Earth.timeSize * MapOperationMetric.demoScale, weight: .light, color: HUDColor.ink, tabular: true)
    }
    static var secondsStyle: HUDTextStyle {
        HUDTextStyle(size: MapOperationMetric.Earth.secondsSize * MapOperationMetric.demoScale, weight: .regular, color: HUDColor.steel2, tabular: true)
    }
    /// The notch's colour for each state (the demo's `--c`).
    static func tone(_ state: EarthClocks.State?) -> CGColor {
        switch state {
        case .work?: return HUDColor.plateInk
        case .awake?: return HUDColor.steel
        default: return HUDColor.notch
        }
    }

    /// Laid out once, with its second line at `date` (the shown time) and the clock's last reading.
    init(model: EarthClock, clock: HUDClock, removable: Bool, width: CGFloat, at date: Date, system: @escaping () -> TimeZone,
         format: HUDClockFormat, canWrite: @escaping () -> Bool, env: HUDDesignEnvironment) {
        typealias E = MapOperationMetric.Earth
        let ds = MapOperationMetric.demoScale
        self.model = model; self.env = env; self.canWrite = canWrite; self.system = system; removeShown = removable
        let key = model.pin?.uuidString ?? EarthClocks.MenuEntry.systemID
        let line = Self.secondLine(model, zone: model.isSystem ? system() : model.zone, at: date)
        subline = line.text ?? ""; state = line.state
        plate = HUDRowPlate(id: "map.clock:" + key, title: Self.title(model), sublabel: line.text, variant: .dense, width: width,
                            height: E.rowHeight * ds, env: env)
        remove = removable ? HUDIconButton(id: "map.clock.remove:" + key, label: Self.removeLabel(model), icon: .x,
                                           style: .light, side: MapOperationMetric.List.deleteSide * ds,
                                           iconSize: MapOperationMetric.List.deleteIcon * ds, env: env) : nil
        self.clock = clock
        clock.setFormat(format)
        clock.onChange = { [weak self] reading in self?.show(reading) }
        if let state = line.state { plate.notchTone = Self.tone(state) }
        HUDMotion.perform {
            [time, seconds].forEach(timeGroup.addSublayer)
            if let remove {
                remove.layer.frame.origin = .zero
                removeHost.bounds = remove.layer.bounds; removeHost.opacity = 0
                removeHost.addSublayer(remove.layer)
            }
        }
        plate.onHoverChange = { [weak self] hovered in self?.hoverChanged(hovered) }
        if model.zone == nil { showUnknownTime(); return }
        if let reading = clock.reading {
            let parts = Self.split(reading.time)
            HUDMotion.perform { time.text = parts.main; seconds.text = parts.small; layOutTime() }
            plate.readout = parts.main
        }
        applyCluster()
    }

    var controls: [HUDControl] { [plate] + (remove.map { [$0] } ?? []) }

    /// The `HUDClock` of `model`, ticked by `ticker`: this computer's follows its zone.
    static func makeClock(_ model: EarthClock, ticker: EarthClockTicker, shown: @escaping () -> Date, system: @escaping () -> TimeZone) -> HUDClock {
        let zone = model.isSystem ? nil : model.zone
        return HUDClock(now: shown, timeZone: { zone ?? system() }, scheduleTimer: { [weak ticker] _, action in
            guard let ticker else { return EarthClockTicker.Idle() }
            return ticker.subscribe(action)
        })
    }

    /// A clock's name as drawn: in capitals, as the demo shows cities.
    static func title(_ clock: EarthClock) -> String { clock.place.name.uppercased() }

    /// The ×'s VoiceOver label.
    private static func removeLabel(_ clock: EarthClock) -> String { L10n.text("Remove clock: ", "移除时钟：") + title(clock) }

    /// The last clock has no × (D8): it leaves the row while this is the
    /// only clock, so the second line takes its room.
    func setRemovable(_ on: Bool) {
        guard let remove, removeShown != on else { return }
        removeShown = on
        remove.isEnabled = on
        HUDMotion.perform { removeHost.isHidden = !on }
        applyCluster()
    }

    /// The time, then the × while the row is hovered and has one.
    private var clusterLayers: [CALayer] { [timeGroup] + (remove != nil && removeShown && hovered ? [removeHost] : []) }

    /// The cluster; out of it, a row's × waits transparent at the row's
    /// right end (over the time), where VoiceOver finds it, and takes no
    /// room from the second line (D61).
    private func applyCluster() {
        plate.setCluster(clusterLayers)
        guard remove != nil, removeShown, !hovered else { return }
        let cluster = plate.cluster.bounds
        HUDMotion.perform {
            removeHost.position = CGPoint(x: cluster.maxX - HUDMetric.denseRowInset - removeHost.bounds.width / 2, y: cluster.midY)
            plate.cluster.addSublayer(removeHost)
        }
        env.applyScale(to: removeHost)
    }

    /// The ×, while the row is hovered (VoiceOver reaches it anyway, through
    /// the canvas): it joins the cluster and fades in, so the time moves
    /// aside for it; it leaves at once with the pointer, and the time moves back.
    private func hoverChanged(_ hovered: Bool) {
        guard remove != nil, hovered != self.hovered else { return }
        self.hovered = hovered
        if !hovered { HUDMotion.animate(removeHost, "opacity", to: Float(0), duration: 0, env: env) }
        applyCluster()
        if hovered { HUDMotion.animate(removeHost, "opacity", to: Float(1), duration: HUDDuration.hover, timing: HUDEasing.ease, env: env) }
    }

    /// The × is transparent: the canvas offers it to VoiceOver itself.
    var removeIsTransparent: Bool { remove != nil && removeShown && removeHost.opacity < 0.5 }

    /// Another resolution of the same clock (this computer's zone changed):
    /// the name, the ×'s label and the second line.
    func update(_ next: EarthClock, at date: Date) {
        model = next
        if plate.label != Self.title(next) { plate.setTitle(Self.title(next)); remove?.label = Self.removeLabel(next) }
        refresh(at: date)
    }

    /// The UI language changed and nothing else of the row's look did: the
    /// name, the second line and the ×'s label read again, and every text
    /// of the row is drawn and measured again in the new language's fonts,
    /// so the row is kept instead of built afresh.
    func relabel(_ next: EarthClock, at date: Date) {
        model = next
        plate.setTitle(Self.title(next))
        let line = Self.secondLine(next, zone: clockZone, at: date)
        subline = line.text ?? ""
        plate.setSublabel(line.text)
        if let state = line.state, self.state != state { self.state = state; plate.notchTone = Self.tone(state) }
        remove?.label = Self.removeLabel(next)
        HUDMotion.perform { layOutTime() }
        applyCluster()
        HUDTextLayer.redrawForLanguage(in: plate.layer)
    }

    /// The second line and the notch at `date` (the shown time): they change
    /// with the hour and the offset, so the minute work calls this.
    func refresh(at date: Date) {
        let line = Self.secondLine(model, zone: clockZone, at: date)
        if (line.text ?? "") != subline { subline = line.text ?? ""; plate.setSublabel(line.text) }
        if let next = line.state, state != next { state = next; plate.notchTone = Self.tone(next) }
    }

    /// `THIS COMPUTER / UTC+8 / WORK HOURS` (a city's without the first part)
    /// and the state, at `date`; a clock without a zone has no state.
    private static func secondLine(_ model: EarthClock, zone: TimeZone?, at date: Date) -> (text: String?, state: EarthClocks.State?) {
        let computer = L10n.text("THIS COMPUTER", "本机时区")
        guard let zone else { return (model.isSystem ? computer : nil, nil) }
        let state = EarthClocks.state(zone, at: date)
        let parts = (model.isSystem ? [computer] : []) + [EarthClocks.offsetText(zone, at: date), state.title]
        return (parts.dropFirst().reduce(parts[0]) { MapOperationFormat.joined($0, $1) }, state)
    }

    private var clockZone: TimeZone? { model.isSystem ? system() : model.zone }

    /// The time and its seconds (12-hour keeps AM / PM after them), in place.
    private func show(_ reading: HUDClockReading) {
        guard model.zone != nil, canWrite() else { return }
        let parts = Self.split(reading.time)
        guard time.text != parts.main || seconds.text != parts.small else { return }
        let widthChanged = time.text.count != parts.main.count || seconds.text.count != parts.small.count
        HUDMotion.perform {
            time.text = parts.main; seconds.text = parts.small
            if widthChanged { layOutTime() }
        }
        plate.readout = parts.main
        if widthChanged { applyCluster() }
    }

    /// `14:05:32` gives `14:05` and `32`; `02:05:32 PM` gives `02:05` and `32 PM`.
    static func split(_ time: String) -> (main: String, small: String) {
        let parts = HUDClockReadingParts(time)
        return (parts.hoursMinutes, parts.seconds.map(parts.withMeridiem) ?? parts.meridiem)
    }

    /// The minutes the HUD clock's reading shows, for the plates (`14:05`, `02:05 PM`).
    var minuteText: String? {
        guard model.zone != nil, let reading = clock.reading else { return nil }
        let parts = HUDClockReadingParts(reading.time)
        return parts.withMeridiem(parts.hoursMinutes)
    }

    var dateText: String? { model.zone == nil ? nil : clock.reading?.date.uppercased() }

    private func showUnknownTime() {
        HUDMotion.perform { time.text = "--:--"; seconds.text = ""; layOutTime() }
        plate.readout = time.text
        applyCluster()
    }

    private func layOutTime() {
        typealias E = MapOperationMetric.Earth
        let ds = MapOperationMetric.demoScale
        let size = E.timeSize * ds, small = E.secondsSize * ds
        let mainWidth = ceil(time.preferredWidth), smallWidth = seconds.text.isEmpty ? 0 : ceil(seconds.preferredWidth)
        let width = mainWidth + (smallWidth > 0 ? E.secondsGap * ds + smallWidth : 0)
        timeGroup.bounds = CGRect(x: 0, y: 0, width: width, height: size)
        time.lineFrame = CGRect(x: 0, y: 0, width: mainWidth + 1, height: size)
        // The seconds sit on the time's baseline.
        let baseline = HUDText.metrics(time.textStyle).baseline - HUDText.metrics(seconds.textStyle).baseline
        seconds.lineFrame = CGRect(x: mainWidth + E.secondsGap * ds, y: baseline, width: smallWidth + 1, height: small)
        env.applyScale(to: timeGroup)
    }

    var timeText: String { time.text }
}

extension EarthClockTicker {
    /// A row whose ticker went away subscribes to nothing.
    final class Idle: HUDClockTimer { func invalidate() {} }
}

/// The Earth page's clock column at the assignment list's place (the demo's
/// `#left` on Earth, `renderClocks`): CLOCKS and their count in the list's
/// header look, one `EarthClockRow` per clock, then ADD CLOCK. Page content
/// of the Map module; adding or removing a clock changes one row in place
/// and the rows below glide to their places. Its layers stand in box px.
final class EarthClockColumn {
    let layer = HUDLayer.plain("map.clocks")
    let add: HUDButton
    private(set) var rows: [EarthClockRow] = []
    private let countText: HUDTextLayer
    private let env: HUDDesignEnvironment
    private weak var page: HUDDesignPage?
    private let rowTop: CGFloat
    let rowWidth: CGFloat
    var onAdd: ((HUDButton) -> Void)?
    var onRemove: ((EarthClockRow) -> Void)?

    init(page: HUDDesignPage, env: HUDDesignEnvironment) {
        typealias L = MapOperationMetric.List
        self.page = page; self.env = env
        let ds = MapOperationMetric.demoScale, column = MapOperationListColumn.columnFrame
        let top = HUDMetric.headerHeight + HUDMetric.rowGap, row = L.headerHeight * ds
        rowWidth = column.width
        rowTop = top + row + L.headerGap * ds
        let title = HUDTextLayer(L10n.text("CLOCKS", "时钟"), style: MapOperationListColumn.titleStyle)
        countText = HUDTextLayer(style: MapOperationListColumn.countStyle)
        add = HUDButton(id: "map.addClock", title: L10n.text("ADD CLOCK", "添加时钟"), icon: .plus, kind: .secondary, size: .small, env: env)
        let header = HUDLayer.plain("map.clocks.header")
        HUDMotion.perform {
            layer.frame = CGRect(origin: .zero, size: HUDMetric.box)
            header.frame = CGRect(x: column.x, y: top, width: column.width, height: row)
            MapOperationListColumn.placeHeader(title: title, count: countText, leading: 0)
            [title, countText].forEach(header.addSublayer)
            layer.addSublayer(header)
        }
        add.place(at: CGPoint(x: column.x, y: rowTop))
        add.onActivate = { [weak self] in guard let self else { return }; self.onAdd?(self.add) }
        HUDMotion.perform { layer.addSublayer(add.layer) }
        page.add(add)
        page.stagger(header)
        env.applyScale(to: layer)
    }

    private var pitch: CGFloat { (MapOperationMetric.Earth.rowHeight + MapOperationMetric.Earth.rowGap) * MapOperationMetric.demoScale }

    private func origin(of index: Int) -> CGPoint { CGPoint(x: MapOperationListColumn.columnFrame.x, y: rowTop + CGFloat(index) * pitch) }

    private var addOrigin: CGPoint {
        let ds = MapOperationMetric.demoScale
        let bottom = rows.isEmpty ? rowTop : origin(of: rows.count - 1).y + MapOperationMetric.Earth.rowHeight * ds + MapOperationMetric.Earth.addGap * ds
        return CGPoint(x: MapOperationListColumn.columnFrame.x, y: bottom)
    }

    /// Adds `row` at the end, in place; the page's router takes its controls.
    func append(_ row: EarthClockRow, staggered: Bool) {
        HUDMotion.perform {
            row.plate.layer.frame.origin = origin(of: rows.count)
            layer.addSublayer(row.plate.layer)
        }
        env.applyScale(to: row.plate.layer)
        rows.append(row)
        page?.add(row.controls)
        if staggered { page?.stagger(row.plate.layer) }
        layOut(animated: !staggered)
    }

    /// Removes a row; those below and ADD CLOCK glide up (instant under Reduce Motion).
    func remove(_ row: EarthClockRow) {
        guard let index = rows.firstIndex(where: { $0 === row }) else { return }
        rows.remove(at: index)
        row.controls.forEach { $0.clearInteractionState(); page?.remove($0) }
        HUDMotion.perform { row.plate.layer.removeFromSuperlayer() }
        layOut(animated: true)
    }

    /// Every row's place, the count and ADD CLOCK; rows that moved glide.
    private func layOut(animated: Bool) {
        HUDMotion.perform { countText.text = HUDFormat.pad2(rows.count) }
        for (index, row) in rows.enumerated() { HUDMotion.glide(row.plate.layer, to: origin(of: index), animated: animated, env: env, key: Self.slideKey) }
        HUDMotion.glide(add.layer, to: addOrigin, animated: animated, env: env, key: Self.slideKey)
    }

    private static let slideKey = "map.clock.slide"

    func setCanAdd(_ value: Bool) { if add.isEnabled != value { add.isEnabled = value } }

    /// Over a row, its × or ADD CLOCK (empty column space passes to the map). Box px.
    func covers(_ point: CGPoint) -> Bool {
        (rows.map(\.plate.layer) + [add.layer]).contains { $0.frame.contains(point) }
    }

    func row(for pin: UUID?) -> EarthClockRow? { rows.first { $0.model.pin == pin } }
    var countTextForVerification: String { countText.text }
}

/// A clock plate beside an Earth pin (the demo's `.city .cl`, `fillCity`):
/// the city's name and its state chip, the time without seconds (it
/// changes once a minute, D50), then the offset and the local date, on the
/// near-black pin plate with its hard shadow, painted on the maps' loader
/// queue (`WorldMapSurface.loaderQueue`). Every theme-dependent colour (the
/// work chip is the theme colour) is resolved on the main thread into the look first.
enum EarthClockPlate {
    struct Look: Equatable {
        let name: String
        let time: String
        let state: String
        let chip: Chip
        let detail: String
        let language: String
        let scale: CGFloat
    }

    /// The demo's plain `.chip` on the always-dark map (field fill, segmented
    /// text, ring-field edge in the dark Theme's colours, D23): the plates'
    /// AWAKE chip and the meeting window's NO OVERLAP.
    static var plainChip: HUDChip.Variant {
        .custom(fill: HUDTheme.dark.field, text: HUDTheme.dark.segmentedText, ring: HUDTheme.dark.ringField)
    }

    /// The plates' ASLEEP chip: the dark chip with the plain chip's ring (the
    /// demo's `.chip.k` keeps `.chip`'s ring), so it reads as a chip on the
    /// near-black plate.
    static var asleepChip: HUDChip.Variant {
        let dark = HUDChip.Variant.dark.colors
        return .custom(fill: dark.fill, text: dark.text, ring: HUDTheme.dark.ringField)
    }

    /// The state chip's colours (HUDChip's: the work chip is the theme colour's `.yellow`).
    struct Chip: Equatable {
        let fill: CGColor
        let text: CGColor
        let ring: CGColor?

        static func of(_ state: EarthClocks.State) -> Chip {
            let variant: HUDChip.Variant
            switch state {
            case .work: variant = .yellow
            case .awake: variant = EarthClockPlate.plainChip
            case .asleep: variant = EarthClockPlate.asleepChip
            }
            let colors = variant.colors
            return Chip(fill: colors.fill, text: colors.text, ring: colors.ring)
        }
    }

    /// Paints the plate (any thread); its rect is the plate's with its hard
    /// shadow, so the rect's origin lies left of the plate's top left (by the
    /// shadow's reach). Nil when out of memory.
    static func picture(_ look: Look) -> TerraMarkPicture? {
        typealias E = MapOperationMetric.Earth
        let ds = MapOperationMetric.demoScale, dark = HUDTheme.dark
        let nameStyle = HUDTextStyle(size: E.plateNameSize * ds, weight: .bold, color: dark.titleText, tracking: E.plateNameTracking, uppercase: true)
        let chipStyle = HUDTextStyle(size: E.plateChipSize * ds, weight: .bold, color: look.chip.text, tracking: HUDType.chip.tracking, uppercase: true)
        let timeStyle = HUDTextStyle(size: E.plateTimeSize * ds, weight: .light, color: dark.titleText, tabular: true)
        let detailStyle = HUDTextStyle(size: E.plateSmallSize * ds, weight: .regular, color: dark.segmentedText, tracking: E.plateSmallTracking,
                                       uppercase: true, tabular: true)
        let pad = E.platePadding * ds, chipHeight = E.plateChipHeight * ds, chipPad = E.plateChipPadding * ds
        let nameWidth = HUDText.width(look.name, nameStyle, language: look.language)
        let chipWidth = HUDText.width(look.state, chipStyle, language: look.language) + 2 * chipPad
        let timeWidth = HUDText.width(look.time, timeStyle, language: look.language)
        let detailWidth = HUDText.width(look.detail, detailStyle, language: look.language)
        let lineGap = E.plateLineGap * ds, firstLine = max(nameStyle.size, chipHeight)
        let width = ceil(max(nameWidth + E.plateChipGap * ds + chipWidth, timeWidth, detailWidth) + 2 * pad)
        let height = ceil(firstLine + lineGap + timeStyle.size + lineGap + detailStyle.size + 2 * pad)
        guard let backed = TerraPinPlate.backing(CGRect(x: 0, y: 0, width: width, height: height), scale: look.scale) else { return nil }
        let ctx = backed.ctx, rect = backed.rect
        HUDArtwork.draw(look.name, style: nameStyle, in: CGRect(x: pad, y: pad + (firstLine - nameStyle.size) / 2, width: nameWidth + 1, height: nameStyle.size),
                        ctx: ctx, language: look.language)
        let chip = CGRect(x: pad + nameWidth + E.plateChipGap * ds, y: pad + (firstLine - chipHeight) / 2, width: chipWidth, height: chipHeight)
        ctx.setFillColor(look.chip.fill); ctx.fill(chip)
        if let ring = look.chip.ring {
            ctx.setStrokeColor(ring); ctx.setLineWidth(E.ringWidth); ctx.stroke(chip.insetBy(dx: E.ringWidth / 2, dy: E.ringWidth / 2))
        }
        HUDArtwork.draw(look.state, style: chipStyle, in: CGRect(x: chip.minX + chipPad, y: chip.midY - chipStyle.size / 2, width: chipWidth, height: chipStyle.size),
                        ctx: ctx, language: look.language)
        let timeTop = pad + firstLine + lineGap
        HUDArtwork.draw(look.time, style: timeStyle, in: CGRect(x: pad, y: timeTop, width: timeWidth + 1, height: timeStyle.size), ctx: ctx, language: look.language)
        HUDArtwork.draw(look.detail, style: detailStyle, in: CGRect(x: pad, y: timeTop + timeStyle.size + lineGap, width: detailWidth + 1, height: detailStyle.size),
                        ctx: ctx, language: look.language)
        return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
    }
}

/// The Earth page's clocks for `WorldMapCanvas` (DESIGN §2 "Pins are time
/// zones", §7; the demo's Earth panels): it resolves the store's pins to
/// clocks once the city data has landed (adding this computer's clock to an
/// empty list), builds the column, the meeting window and the LOCATION block
/// with each Earth page, and keeps them, the pins' places and plates, and
/// day and night up to date: each row ticks with the one `EarthClockTicker`
/// while Earth is shown and active; once a minute (and on each preview
/// move) the second lines, the night, the meeting window's cursor and
/// chips and one plate job follow. Adding or removing a clock changes one
/// row in place. Nothing writes into the page while the canvas swaps one.
final class EarthClockController {
    /// Where the clocks read the time (tests and renders fix it).
    struct Time {
        var now: () -> Date = Date.init
        var system: () -> TimeZone = { .autoupdatingCurrent }
        var scheduleTimer: HUDClock.ScheduleTimer? = nil
        static let live = Time()
    }

    private unowned let canvas: HUDDesignCanvas
    private let surface: WorldMapSurface
    private let storeAvailable: Bool
    private let notice: String?
    let time: Time
    let ticker: EarthClockTicker
    private(set) var clocks: [EarthClock] = []
    /// The meeting window's preview: an offset from now in quarter hours.
    private(set) var preview: TimeInterval = 0
    /// The day of this computer's clock the preview was made on (D60).
    private var previewDay: Date?
    private(set) var column: EarthClockColumn?
    private(set) var meeting: EarthMeetingWindow?
    private(set) var location: MapOperationLocation?
    private(set) var isActive = false
    private var shownMinute: Int?
    /// The meeting window's day and each clock's offset its cells were read with.
    private var gridBasis: (day: Date, offsets: [Int])?
    /// This computer's clock could not be written: it shows from memory.
    private var defaultRefused = false
    private var zoneStale = false
    private var plateGeneration = 0
    private(set) var platesPainting = false
    private var platesPending = false
    /// Plate jobs started (tests and the benchmark count them).
    private(set) var plateJobs = 0
    /// Each clock's `HUDClock` (by pin, or `MenuEntry.systemID`), kept across
    /// page builds; a removed clock's goes with it.
    private var hudClocks: [String: HUDClock] = [:]
    /// The last meeting grid and what it was read for, kept across page builds.
    private var lastGrid: (basis: String, grid: EarthClocks.Grid)?
    /// What the shown rows and meeting window were built for: the Theme,
    /// theme colour, scale and time format, and the UI language.
    private var builtStyle: String?
    private var builtLanguage: AppLanguage?
    private var observer: NSObjectProtocol?
    /// The clock count changed (the header's counter).
    var onCountChanged: (() -> Void)?

    init(canvas: HUDDesignCanvas, surface: WorldMapSurface, storeAvailable: Bool, notice: String?, time: Time) {
        self.canvas = canvas; self.surface = surface; self.storeAvailable = storeAvailable; self.notice = notice; self.time = time
        ticker = EarthClockTicker(now: time.now, scheduleTimer: time.scheduleTimer)
        ticker.onTick = { [weak self] in self?.tick() }
        // No polling: this computer's zone changes through the notification (the demo checked each second).
        observer = NotificationCenter.default.addObserver(forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.systemZoneChanged()
        }
    }

    deinit {
        observer.map(NotificationCenter.default.removeObserver)
        column?.rows.forEach { $0.clock.setActive(false) }
    }

    /// The time the page shows: now plus the preview.
    var shownTime: Date { time.now().addingTimeInterval(preview) }
    /// The timers the Earth page runs: the ticker's one, or none.
    var timerCount: Int { ticker.isRunning ? 1 : 0 }
    var clockCount: Int { surface.cities == nil ? surface.pins.count : clocks.count }
    private var calendar: Calendar { EarthClocks.calendar(time.system()) }
    private var canWrite: Bool { !canvas.isTransitioning }

    // MARK: Page

    /// The Earth page's clock pieces, into `well`; the rows tick once active.
    func build(on page: HUDDesignPage, well: CALayer) {
        stopRows()
        dropExpiredPreview()
        resolve()
        addDefaultClock()
        let env = canvas.env
        let made = EarthClockColumn(page: page, env: env)
        made.onAdd = { [weak self] anchor in self?.openCityMenu(anchor) }
        // A page built again in the same Theme, theme colour, scale and time
        // format (the TERRA / EARTH switch, a cities landing, a language
        // change) takes over the last page's rows and meeting window instead
        // of building them; in another language they are relabelled in place.
        let style = "\(HUDColor.paletteGeneration)|\(env.renderScale)|\(HUDRuntimeAppearance.configuration.clockFormat)"
        let language = L10n.resolvedLanguage
        let relabels = language != builtLanguage
        let kept = style == builtStyle ? Dictionary(uniqueKeysWithValues: (column?.rows ?? []).map { (Self.key(of: $0.model), $0) }) : [:]
        column = made
        for clock in clocks {
            if let row = kept[Self.key(of: clock)], relabels || row.model == clock {
                if relabels { row.relabel(clock, at: shownTime) }
                made.append(row, staggered: true)
            } else { made.append(makeRow(clock), staggered: true) }
        }
        let shown = Set(made.rows.map { Self.key(of: $0.model) })
        hudClocks = hudClocks.filter { shown.contains($0.key) }
        let window: EarthMeetingWindow
        let reused = style == builtStyle && meeting != nil
        if reused, let meeting {
            window = meeting
            // The names and the chips read again with the next refresh.
            if relabels { window.relabel(); gridBasis = nil }
        } else {
            window = EarthMeetingWindow(env: env)
            window.onPreview = { [weak self] hour in self?.previewHour(hour) }
            window.now.onActivate = { [weak self] in self?.setPreview(0) }
            gridBasis = nil
        }
        builtStyle = style; builtLanguage = language
        page.add(window); page.add(window.now)
        meeting = window
        let block = MapOperationLocation(page: page, env: env, countryView: false, showsSwitch: false, showsEmblem: false)
        block.update(MapOperationLocation.Look(sector: "earth", name: L10n.text("EARTH", "地球"), chips: []), emblem: nil, animated: false)
        location = block
        HUDMotion.perform { [made.layer, window.plate, block.layer].forEach(well.addSublayer) }
        env.applyScale(to: window.plate)
        page.stagger(window.plate)
        shownMinute = nil
        listChanged(router: false)
        if isActive { startRows() }
        guard canWrite else { return }
        shownMinute = minute(of: shownTime)
        let parts = minuteParts
        // The page's own pass stays short: a kept meeting window reads the
        // time now and the night (mapped again after the TERRA / EARTH
        // switch) comes on the next turn; a new one (a Theme, theme colour,
        // scale or time format change) gets its cells on the next turn and
        // the night now. The plates come now, only while active: otherwise
        // `setActive` asks for them once the rows read the time.
        let now = reused ? [parts[1], parts[2]] : [parts[0], parts[2]], next = reused ? parts[0] : parts[1]
        now.forEach { $0() }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, window === self.meeting, self.canWrite else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            next()
            CATransaction.commit()
        }
    }

    /// The clocks of the saved pins (this computer's from memory when it
    /// cannot be written), and their places for the surface.
    private func resolve() {
        guard let cities = surface.cities else { clocks = []; return }
        let system = time.system(), date = shownTime
        clocks = surface.pins.compactMap { EarthClocks.clock(for: $0, cities: cities, system: system, at: date) }
        if clocks.isEmpty, !storeAvailable || defaultRefused {
            clocks = [EarthClock(pin: nil, source: .system, zone: system, place: EarthClocks.systemPlace(system, cities: cities, at: date))]
        }
        applyPinPlaces()
    }

    /// The surface places each pin at its clock's place (this computer's moves with its zone).
    private func applyPinPlaces() {
        var places: [UUID: CGPoint] = [:]
        for clock in clocks { if let pin = clock.pin { places[pin] = clock.place.world } }
        surface.pinPoint = { pin in places[pin.id] ?? CGPoint(x: pin.x, y: pin.y) }
    }

    /// An empty list gets this computer's clock (once the city data has
    /// landed, not during a swap); a refused write is tried once per canvas.
    private func addDefaultClock() {
        guard storeAvailable, !defaultRefused, clocks.isEmpty, canWrite, let cities = surface.cities else { return }
        // This computer's clock shown from memory gives way to the saved one.
        hudClocks[EarthClocks.MenuEntry.systemID] = nil
        let system = time.system()
        let place = EarthClocks.systemPlace(system, cities: cities, at: shownTime)
        if surface.addClock(zone: MapPin.systemZone, city: nil, at: place.world, select: false) == nil { defaultRefused = true }
        resolve()
    }

    /// A clock's key: its pin, or `MenuEntry.systemID` for this computer's clock shown from memory.
    private static func key(of clock: EarthClock) -> String { clock.pin?.uuidString ?? EarthClocks.MenuEntry.systemID }

    private func makeRow(_ clock: EarthClock) -> EarthClockRow {
        let key = Self.key(of: clock)
        let hud = hudClocks[key] ?? EarthClockRow.makeClock(clock, ticker: ticker, shown: { [weak self] in self?.shownTime ?? Date() }, system: time.system)
        hudClocks[key] = hud
        let row = EarthClockRow(model: clock, clock: hud, removable: clock.pin != nil, width: column?.rowWidth ?? 0, at: shownTime, system: time.system,
                                format: HUDRuntimeAppearance.configuration.clockFormat,
                                canWrite: { [weak self] in self?.canWrite ?? false }, env: canvas.env)
        row.remove?.onActivate = { [weak self, weak row] in if let self, let row { self.removeClock(row) } }
        return row
    }

    // MARK: Lifecycle

    /// Earth shown and the module active: the rows tick; otherwise no timer runs.
    func setActive(_ value: Bool) {
        guard value != isActive else { return }
        isActive = value
        guard value else {
            meeting?.clearInteractionState()
            stopRows()
            platesPending = false
            return
        }
        dropExpiredPreview()
        startRows()
        // The minute's work runs here once (the rows' restart queues none):
        // a zone change while Earth was hidden runs it once the rows read the time again,
        // so the plates are painted once, never first with the readings from when Earth was last shown.
        if zoneStale { systemZoneChanged(); return }
        // A page built this minute already shows it: only the plates, which need the rows' readings, follow.
        if minute(of: shownTime) != shownMinute { refreshMinute() } else { requestPlates() }
    }

    /// Earth left (the TERRA / EARTH switch's wipe ended): its night and plates go.
    func leave() {
        setActive(false)
        platesPending = false
        plateGeneration += 1
        surface.releaseNight()
    }

    /// A press on the meeting window ends (a sub-page swap, the HUD's close).
    func suspendInput() { meeting?.clearInteractionState() }

    /// The rows read the time again and the ticker starts. The ticker's
    /// first reading ticks inside this; its minute work is left to the
    /// caller (`build`, `setActive`), which runs it once itself.
    private func startRows() {
        guard column != nil else { return }
        let format = HUDRuntimeAppearance.configuration.clockFormat
        startingRows = true
        defer { startingRows = false }
        column?.rows.forEach { $0.clock.setFormat(format); $0.clock.setActive(true) }
    }
    private var startingRows = false

    private func stopRows() { column?.rows.forEach { $0.clock.setActive(false) } }

    /// The city data landed: the next page resolves the clocks.
    var hasCities: Bool { surface.cities != nil }

    // MARK: Time

    /// Each second, after the rows: when the shown minute changed, the minute
    /// work runs on the next run-loop turns, one part a turn (the night; the
    /// second lines and the meeting window; the plate job), so no turn holds
    /// the main thread for the second and the minute together.
    private func tick() {
        guard isActive, canWrite, !startingRows else { return }
        // D60: a new day of this computer returns a preview to NOW.
        if previewExpired { setPreview(0); return }
        guard minute(of: shownTime) != shownMinute, !minuteQueued else { return }
        shownMinute = minute(of: shownTime)
        minuteQueued = true
        runLater(minuteParts)
    }
    private var minuteQueued = false

    /// Runs `parts` one a run-loop turn, each in one transaction, while the page shows and takes no swap.
    private func runLater(_ parts: [() -> Void]) {
        guard let first = parts.first else { minuteQueued = false; return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // A dropped chain leaves the minute undone, so the next activation or tick runs it again.
            guard self.isActive, self.canWrite else { self.minuteQueued = false; self.shownMinute = nil; return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            first()
            CATransaction.commit()
            self.runLater(Array(parts.dropFirst()))
        }
    }

    private func minute(of date: Date) -> Int { Int((date.timeIntervalSinceReferenceDate / 60).rounded(.down)) }

    /// The second lines, the night, the meeting window and one plate job, at the shown time.
    private func refreshMinute() {
        guard canWrite else { return }
        shownMinute = minute(of: shownTime)
        minuteParts.forEach { $0() }
    }

    /// The minute's work in its parts, each reading the shown time when it runs.
    private var minuteParts: [() -> Void] {
        [{ [weak self] in
            guard let self else { return }
            // The same minute's night is already mapped (a page built again).
            let night = EarthNight(at: self.shownTime)
            if self.surface.night != night { self.surface.setNight(night) }
         },
         { [weak self] in
            guard let self else { return }
            let shown = self.shownTime
            self.column?.rows.forEach { $0.refresh(at: shown) }
            self.refreshMeeting()
         },
         { [weak self] in self?.requestPlates() }]
    }

    /// The cursor and the chips; the cells when this computer's day or a clock's offset changed.
    private func refreshMeeting() {
        guard let meeting else { return }
        let now = time.now(), calendar = self.calendar, system = time.system()
        let zoned = clocks.compactMap { clock in (clock.isSystem ? system : clock.zone).map { (clock, $0) } }
        let offsets = zoned.map { $0.1.secondsFromGMT(for: now) }
        let day = calendar.startOfDay(for: now)
        if gridBasis?.day != day || gridBasis?.offsets != offsets || meeting.rowCount != zoned.count {
            // A rebuilt page reads the same day's grid again from the last one.
            let basis = "\(day.timeIntervalSinceReferenceDate)|" + zoned.map { $0.1.identifier + ":\($0.1.secondsFromGMT(for: now))" }.joined(separator: ",")
            let grid = lastGrid?.basis == basis ? lastGrid!.grid : EarthClocks.meetingGrid(zones: zoned.map(\.1), now: now, calendar: calendar)
            lastGrid = (basis, grid)
            meeting.update(names: zoned.map { EarthClockRow.title($0.0) }, grid: grid)
            gridBasis = (grid.day, offsets)
        }
        let shown = shownTime
        meeting.setCursor(hour: EarthClocks.cursor(at: shown, calendar: calendar),
                          titles: EarthClocks.previewTitles(offset: preview, shown: shown, calendar: calendar,
                                                                        format: HUDRuntimeAppearance.configuration.clockFormat),
                          previewing: preview != 0)
    }

    /// A press or drag on the meeting window at clock reading `hour` of today.
    private func previewHour(_ hour: Double) {
        guard canWrite else { return }
        setPreview(EarthClocks.previewOffset(forHour: hour, now: time.now(), calendar: calendar))
    }

    /// A preview made on an earlier day of this computer's clock, or one
    /// whose shown time has since passed into another day as now moved on (D60).
    private var previewExpired: Bool {
        guard preview != 0, let previewDay else { return false }
        let calendar = self.calendar
        return !calendar.isDate(time.now(), inSameDayAs: previewDay) || !calendar.isDate(shownTime, inSameDayAs: previewDay)
    }

    /// Before the rows read the time again (a page build, an activation):
    /// a preview from an earlier day returns to NOW, as a tick returns it while shown.
    private func dropExpiredPreview() {
        guard previewExpired else { return }
        preview = 0; previewDay = nil
    }

    /// Previews another time (0 is NOW): every row reads it at once, then the minute work.
    func setPreview(_ value: TimeInterval) {
        guard value != preview, canWrite else { return }
        preview = value
        previewDay = value == 0 ? nil : calendar.startOfDay(for: time.now())
        // One commit for every row's reading and the minute's work.
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if isActive {
            // HUDClock reads again only on a tick or when made active: the
            // rows stop and start inside one hold, so no timer is made.
            ticker.holding { column?.rows.forEach { $0.clock.setActive(false); $0.clock.setActive(true) } }
        }
        refreshMinute()
        CATransaction.commit()
    }

    // MARK: Clocks

    /// ADD CLOCK: the city menu beside the column (the demo's `#ctx` at its right, level with its top).
    private func openCityMenu(_ anchor: HUDButton) {
        guard canWrite else { return }
        guard storeAvailable else { canvas.toast(icon: .warn, "Notice", "提示", detail: notice ?? L10n.text("Map", "地图")); return }
        guard let cities = surface.cities else { return }
        let entries = EarthClocks.menuEntries(clocks: clocks, cities: cities, system: time.system(), at: time.now())
        let items = entries.map { HUDMenu.Item(id: $0.id, title: $0.name.uppercased(), language: HUDTextLanguage.tag(), detail: $0.offset) }
        let ds = MapOperationMetric.demoScale, column = MapOperationListColumn.columnFrame
        let point = CGPoint(x: column.x + column.width + MapOperationMetric.Earth.menuGap * ds, y: HUDMetric.headerHeight + HUDMetric.rowGap)
        canvas.openMenu(id: "map.cities", items: items, anchorRect: CGRect(origin: point, size: .zero), anchor: anchor) { [weak self] item in
            self?.addClock(item.id)
        }
    }

    /// A picked city (or this computer's clock): its pin, selected so it is
    /// found, one new row at the end, the meeting window's row and the counter.
    func addClock(_ id: String) {
        guard canWrite, let cities = surface.cities, clocks.count < MapOperationRules.Earth.maximumClocks else { return }
        let system = time.system(), now = time.now()
        let systemPoint = EarthClocks.systemPlace(system, cities: cities, at: now).world
        let added: MapPin?
        if id == EarthClocks.MenuEntry.systemID {
            guard !clocks.contains(where: \.isSystem) else { return }
            added = surface.addClock(zone: MapPin.systemZone, city: nil, at: systemPoint, select: true)
        } else {
            guard let city = cities.city(id: id), !EarthClocks.isListed(id, in: clocks) else { return }
            // This computer's clock shown from memory (its write was refused)
            // is saved first, so the city joins it instead of replacing it.
            if clocks.contains(where: { $0.pin == nil }) {
                guard surface.addClock(zone: MapPin.systemZone, city: nil, at: systemPoint, select: false) != nil else { return }
                defaultRefused = false
            }
            added = surface.addClock(zone: city.zone, city: city.id, at: EarthClocks.place(of: city).world, select: true)
        }
        // The saved list replaces this computer's clock shown from memory.
        if clocks.contains(where: { $0.pin == nil }) { canvas.rerender(); return }
        guard let pin = added else { return }
        guard let clock = EarthClocks.clock(for: pin, cities: cities, system: system, at: shownTime), let column else { return }
        clocks.append(clock)
        let row = makeRow(clock)
        column.append(row, staggered: false)
        if isActive { row.clock.setFormat(HUDRuntimeAppearance.configuration.clockFormat); row.clock.setActive(true) }
        listChanged(router: true)
    }

    /// A row's ×: the clock and its pin go at once, with a toast (D53).
    private func removeClock(_ row: EarthClockRow) {
        guard canWrite, clocks.count > 1, let pin = row.model.pin else { return }
        let name = EarthClockRow.title(row.model)
        guard surface.removePin(id: pin) else { return }
        canvas.toast(icon: .trash, "CLOCK REMOVED", "时钟已移除", detail: name)
        row.clock.setActive(false)
        hudClocks[pin.uuidString] = nil
        clocks.removeAll { $0.pin == pin }
        column?.remove(row)
        listChanged(router: true)
    }

    /// After a clock came or went: the places, the ×s, ADD CLOCK, the
    /// meeting window's rows, the plates and the counter.
    private func listChanged(router: Bool) {
        applyPinPlaces()
        column?.rows.forEach { $0.setRemovable(clocks.count > 1) }
        // The menu has a row while a city is not on the list or this computer's clock is gone.
        let offered = surface.cities.map { cities in
            !clocks.contains(where: \.isSystem) || cities.cities.contains { !EarthClocks.isListed($0.id, in: clocks) }
        } ?? false
        column?.setCanAdd(offered && clocks.count < MapOperationRules.Earth.maximumClocks)
        if router {
            refreshMeeting()
            requestPlates()
            canvas.refreshRouter()
            canvas.context.onInputStateChange?()
        }
        onCountChanged?()
    }

    /// This computer's zone changed: its clock (name, second line, pin,
    /// plate) and the whole meeting window follow while Earth shows; else on the next show.
    private func systemZoneChanged() {
        guard isActive, canWrite, column != nil else { zoneStale = true; return }
        zoneStale = false
        resolve()
        for row in column?.rows ?? [] where row.model.isSystem {
            if let clock = clocks.first(where: { $0.pin == row.model.pin }) { row.update(clock, at: shownTime) }
        }
        surface.placePins()
        gridBasis = nil
        refreshMinute()
        listChanged(router: false)
    }

    // MARK: Plates

    /// One plate job at a time on the maps' loader queue; a request while
    /// one paints runs once it lands. Texts and colours are read here first.
    /// Only while Earth shows and is active (the rows read the time then):
    /// nothing paints or lands on a hidden Earth (D56) or a closed HUD.
    private func requestPlates() {
        guard isActive, canWrite else { return }
        guard !platesPainting else { platesPending = true; return }
        let shown = shownTime, scale = canvas.env.renderScale, language = HUDTextLanguage.tag(), system = time.system()
        var looks: [(UUID, EarthClockPlate.Look)] = []
        for row in column?.rows ?? [] {
            guard let pin = row.model.pin, let zone = row.model.isSystem ? system : row.model.zone,
                  let minutes = row.minuteText, let date = row.dateText else { continue }
            let state = EarthClocks.state(zone, at: shown)
            looks.append((pin, EarthClockPlate.Look(name: EarthClockRow.title(row.model), time: minutes, state: state.title, chip: .of(state),
                                                    detail: EarthClocks.offsetText(zone, at: shown) + MapOperationFormat.gap + date, language: language, scale: scale)))
        }
        guard !looks.isEmpty else { return }
        plateGeneration += 1
        let generation = plateGeneration
        platesPainting = true
        plateJobs += 1
        WorldMapSurface.loaderQueue.async { [weak self] in
            var pictures: [UUID: TerraMarkPicture] = [:]
            for (pin, look) in looks { pictures[pin] = EarthClockPlate.picture(look) }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.platesPainting = false
                if generation == self.plateGeneration, self.isActive, self.canWrite, self.column != nil { self.surface.setPlates(pictures) }
                if self.platesPending { self.platesPending = false; self.requestPlates() }
            }
        }
    }

    // MARK: Hit-testing and accessibility

    /// Over the column's rows and ADD CLOCK, or the meeting window (box px).
    func covers(_ point: CGPoint) -> Bool { column?.covers(point) == true || meeting?.covers(point) == true }

    /// The ×s VoiceOver cannot see while they are transparent.
    func accessibilityItems(in root: CALayer) -> [HUDAccessibilityItem] {
        (column?.rows ?? []).compactMap { row in
            guard row.removeIsTransparent, let remove = row.remove else { return nil }
            return HUDAccessibilityItem(id: remove.id, label: remove.label, role: .button, rect: remove.rect(in: root))
        }
    }

    /// A pin's city and time for VoiceOver (`TOKYO, 14:05`).
    func spoken(_ pin: MapPin) -> String? {
        guard let row = column?.row(for: pin.id) else { return nil }
        return EarthClockRow.title(row.model) + ", " + row.timeText
    }
}
