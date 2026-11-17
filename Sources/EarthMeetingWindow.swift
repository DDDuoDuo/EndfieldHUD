import AppKit
import QuartzCore

/// The Earth page's meeting window (the demo's `#tzs`, `renderStrip`,
/// `placeCur` and its drag): a dark plate at the bottom of the disc with
/// MEETING WINDOW, the overlap chip and, on the right, NOW or the preview
/// with its NOW button; under them this computer's day as 24 cells (hour
/// labels every three hours), one row per clock coloured by its state, the
/// overlap hours underlined in the theme colour with one box per continuous
/// run, and the cursor at the shown time. The control is the grid: a press
/// or drag previews another time (`onPreview` gets the clock reading under
/// the pointer, 0 to 24). The plate keeps the dark map's colours in both
/// Themes (D23). Cells change their colours in place; nothing runs per frame.
/// A language change keeps the window and relabels it (`relabel`).
final class EarthMeetingWindow: HUDControl {
    typealias E = MapOperationMetric.Earth
    let plate = HUDLayer.plain("map.meeting")
    let now: HUDButton
    var onPreview: ((Double) -> Void)?
    private let heading = HUDTextLayer(EarthMeetingWindow.title, style: EarthMeetingWindow.headingStyle)
    private let overlapChip: HUDChip
    private let previewChip: HUDChip
    private let grid = HUDLayer.plain("map.meeting.grid")
    private let hourLabels: [HUDTextLayer]
    private var rows: [(name: HUDTextLayer, cells: [CALayer])] = []
    private let underlines = HUDLayer.shape("map.meeting.overlap")
    private let boxes = HUDLayer.shape("map.meeting.runs")
    private let cursor = HUDLayer.plain("map.meeting.cursor")
    private var shownStates: [[EarthClocks.State?]] = []
    private var shownRuns: [Range<Int>]?
    private(set) var isPreviewing = false
    private(set) var cursorHour: Double = 0
    private(set) var previewTitle = ""
    private var dragging = false

    private static var ds: CGFloat { MapOperationMetric.demoScale }
    private static var title: String { L10n.text("MEETING WINDOW", "会议时间窗") }
    private static var nowTitle: String { L10n.text("NOW", "现在") }
    private static var headingStyle: HUDTextStyle {
        HUDTextStyle(size: E.meetingHeaderSize * ds, weight: .bold, color: HUDTheme.dark.menuText, tracking: E.meetingHeaderTracking, uppercase: true)
    }
    private static var hourStyle: HUDTextStyle {
        HUDTextStyle(size: E.meetingHourSize * ds, weight: .regular, color: HUDTheme.dark.steel, tabular: true)
    }
    private static var nameStyle: HUDTextStyle {
        HUDTextStyle(size: E.meetingNameSize * ds, weight: .bold, color: HUDTheme.dark.menuText, tracking: E.meetingNameTracking, uppercase: true)
    }
    /// The plate's frame on the disc (box px), as LOCATION measures its own: its height follows the rows.
    private static var origin: CGPoint {
        let disc = HUDCentreBackdrop.frame
        return CGPoint(x: disc.minX + E.meetingFrame.minX * ds, y: disc.minY + E.meetingFrame.minY * ds)
    }
    private static var width: CGFloat { E.meetingFrame.width * ds }
    private var inner: CGFloat { Self.width - 2 * E.meetingPadding.width * Self.ds }
    private var headerHeight: CGFloat { max(overlapChip.layer.bounds.height, now.layer.bounds.height) }
    private var cellWidth: CGFloat {
        (inner - E.meetingNameColumn * Self.ds - CGFloat(MapOperationRules.Earth.meetingHours) * E.meetingCellGap * Self.ds)
            / CGFloat(MapOperationRules.Earth.meetingHours)
    }

    init(env: HUDDesignEnvironment) {
        overlapChip = HUDChip(L10n.text("NO OVERLAP", "无重叠"), variant: EarthClockPlate.plainChip, env: env)
        previewChip = HUDChip(L10n.text("NOW", "现在"), variant: .dark, env: env)
        now = HUDButton(id: "map.meeting.now", title: Self.nowTitle, kind: .secondary, size: .small, staysOnDark: true, env: env)
        let step = MapOperationRules.Earth.hourLabelStep
        hourLabels = stride(from: 0, to: MapOperationRules.Earth.meetingHours, by: step).map {
            HUDTextLayer(HUDFormat.pad2($0), style: EarthMeetingWindow.hourStyle, alignment: .center)
        }
        super.init(id: "map.meeting", label: Self.title, env: env, layer: HUDLayer.plain("map.meeting.control"))
        now.place(at: .zero)
        HUDMotion.perform {
            plate.backgroundColor = MapOperationPalette.Earth.meetingPlate
            plate.borderWidth = E.ringWidth; plate.borderColor = MapOperationPalette.Earth.meetingRing
            [heading, overlapChip.layer, previewChip.layer, now.layer, grid].forEach(plate.addSublayer)
            hourLabels.forEach(grid.addSublayer)
            underlines.fillColor = HUDColor.yellow
            boxes.fillColor = HUDColor.yellow.copy(alpha: MapOperationPalette.Earth.overlapFill)
            boxes.strokeColor = HUDColor.yellow.copy(alpha: MapOperationPalette.Earth.overlapRing); boxes.lineWidth = E.ringWidth
            cursor.backgroundColor = HUDColor.yellow
            [underlines, boxes, cursor].forEach(grid.addSublayer)
            now.layer.isHidden = true
            plate.addSublayer(layer)
        }
        layOut()
        layOutHeader()
    }

    /// The control's own layer covers the grid; the plate holds it.
    override func contains(_ point: CGPoint) -> Bool { layer.bounds.contains(point) }

    /// The clocks' names and the day's states: rows come and go in place,
    /// and only cells whose state or overlap changed are coloured again.
    func update(names: [String], grid next: EarthClocks.Grid) {
        let ds = Self.ds, scale = env.renderScale
        if rows.count != names.count {
            HUDMotion.perform {
                while rows.count > names.count { let row = rows.removeLast(); row.name.removeFromSuperlayer(); row.cells.forEach { $0.removeFromSuperlayer() } }
                while rows.count < names.count {
                    let name = HUDTextLayer(style: Self.nameStyle)
                    let cells = (0..<MapOperationRules.Earth.meetingHours).map { _ in HUDLayer.plain("map.meeting.cell") }
                    grid.insertSublayer(name, below: underlines)
                    cells.forEach { grid.insertSublayer($0, below: underlines) }
                    rows.append((name, cells))
                }
            }
            shownStates = []
            layOut()
        }
        let hatch = HUDArtwork.hatch(.light, size: CGSize(width: cellWidth, height: E.meetingRowHeight * ds), scale: scale, light: false)
        HUDMotion.perform {
            for (index, row) in rows.enumerated() {
                if row.name.text != names[index] { row.name.text = names[index] }
                let states = index < next.states.count ? next.states[index] : []
                for (hour, cell) in row.cells.enumerated() {
                    let state = hour < states.count ? states[hour] : nil
                    if index < shownStates.count, hour < shownStates[index].count, shownStates[index][hour] == state, cell.backgroundColor != nil { continue }
                    switch state {
                    case .work?: cell.backgroundColor = HUDColor.plate; cell.contents = nil
                    case .awake?: cell.backgroundColor = HUDTheme.dark.secondaryButtonHover; cell.contents = nil
                    case .asleep?: cell.backgroundColor = HUDColor.microTagBlack; cell.contents = hatch
                    case nil: cell.backgroundColor = HUDTheme.dark.field; cell.contents = nil
                    }
                }
            }
        }
        shownStates = next.states
        let title = EarthClocks.overlapTitle(next)
        overlapChip.setVariant(next.longest == nil ? EarthClockPlate.plainChip : .yellow)
        if title != overlapTitle { overlapTitle = title; overlapChip.setTitle(title) }
        if shownRuns != next.runs { shownRuns = next.runs; drawOverlap(next) }
        layOutHeader()
        env.applyScale(to: plate)
    }

    /// The cursor at the shown time's clock reading and the right-hand chip;
    /// NOW shows while previewing. `titles` are the chip's titles, longest
    /// first (`EarthClocks.previewTitles`): it shows the first that leaves
    /// the overlap chip its gap (the last, shortest one otherwise).
    func setCursor(hour: Double, titles: [String], previewing: Bool) {
        cursorHour = hour; previewTitle = titles.first ?? ""
        let changed = previewing != isPreviewing
        isPreviewing = previewing
        HUDMotion.perform { cursor.frame.origin.x = x(ofHour: hour) - E.cursorWidth * Self.ds / 2 }
        if titles == previewTitles, !changed { return }
        previewTitles = titles
        if changed {
            previewChip.setVariant(previewing ? .yellow : .dark)
            HUDMotion.perform { now.layer.isHidden = !previewing }
        }
        layOutHeader()
    }
    private var previewTitles: [String] = []
    /// The title the preview chip shows now (one of `previewTitles`).
    private(set) var shownPreviewTitle = ""

    /// The UI language changed: the heading, NOW and the control's name read
    /// again and every text is drawn in the new language's fonts; the
    /// controller then sets the names and the chips. The cells stay.
    func relabel() {
        label = Self.title
        now.title = Self.nowTitle
        HUDMotion.perform { heading.text = Self.title }
        HUDTextLayer.redrawForLanguage(in: plate)
        layOutHeader()
    }

    /// A grid x for clock reading `hour` (the demo's `colX`).
    private func x(ofHour hour: Double) -> CGFloat {
        let name = E.meetingNameColumn * Self.ds
        return name + (inner - name) * CGFloat(hour) / CGFloat(MapOperationRules.Earth.meetingHours)
    }

    private func hour(atX x: CGFloat) -> Double {
        let name = E.meetingNameColumn * Self.ds
        return Double((x - name) / max(1, inner - name)) * Double(MapOperationRules.Earth.meetingHours)
    }

    private func cellFrame(row: Int, hour: Int) -> CGRect {
        let ds = Self.ds, gap = E.meetingCellGap * ds
        return CGRect(x: E.meetingNameColumn * ds + gap + CGFloat(hour) * (cellWidth + gap),
                      y: (E.meetingHourRow + E.meetingCellGap) * ds + CGFloat(row) * (E.meetingRowHeight + E.meetingCellGap) * ds,
                      width: cellWidth, height: E.meetingRowHeight * ds)
    }

    private var gridHeight: CGFloat {
        let ds = Self.ds
        return (E.meetingHourRow + E.meetingCellGap) * ds + CGFloat(rows.count) * (E.meetingRowHeight + E.meetingCellGap) * ds
    }

    /// The plate, the grid's rows and the hour labels.
    private func layOut() {
        let ds = Self.ds, pad = E.meetingPadding
        let gridTop = pad.height * ds + headerHeight + E.meetingHeaderGap * ds
        HUDMotion.perform {
            plate.frame = CGRect(origin: Self.origin, size: CGSize(width: Self.width, height: gridTop + gridHeight + pad.height * ds))
            grid.frame = CGRect(x: pad.width * ds, y: gridTop, width: inner, height: gridHeight)
            layer.frame = grid.frame
            for (index, label) in hourLabels.enumerated() {
                let hour = index * MapOperationRules.Earth.hourLabelStep, cell = cellFrame(row: 0, hour: hour)
                label.lineFrame = CGRect(x: cell.minX, y: 0, width: cell.width, height: E.meetingHourRow * ds)
            }
            for (index, row) in rows.enumerated() {
                let first = cellFrame(row: index, hour: 0)
                row.name.lineFrame = CGRect(x: 0, y: first.minY + (first.height - Self.nameStyle.size) / 2, width: E.meetingNameColumn * ds, height: Self.nameStyle.size)
                for (hour, cell) in row.cells.enumerated() { cell.frame = cellFrame(row: index, hour: hour) }
            }
            underlines.frame = grid.bounds; boxes.frame = grid.bounds
            cursor.frame = CGRect(x: x(ofHour: cursorHour) - E.cursorWidth * ds / 2, y: 0, width: E.cursorWidth * ds, height: gridHeight)
        }
        setTarget(CGRect(origin: .zero, size: grid.bounds.size))
        // The overlap is drawn again for the new rows.
        shownRuns = nil
    }

    /// The overlap: each overlap cell's underline and one box per continuous run (D57).
    private func drawOverlap(_ grid: EarthClocks.Grid) {
        let ds = Self.ds, line = E.meetingOverlapLine * ds
        let under = CGMutablePath(), runs = CGMutablePath()
        for row in rows.indices {
            for hour in grid.overlap.indices where grid.overlap[hour] {
                let cell = cellFrame(row: row, hour: hour)
                under.addRect(CGRect(x: cell.minX, y: cell.maxY - line, width: cell.width, height: line))
            }
        }
        let top = (E.meetingHourRow + E.meetingCellGap) * ds
        for run in grid.runs where !rows.isEmpty {
            let left = cellFrame(row: 0, hour: run.lowerBound).minX, right = cellFrame(row: 0, hour: run.upperBound - 1).maxX
            runs.addRect(CGRect(x: left, y: top, width: right - left, height: gridHeight - top))
        }
        HUDMotion.perform { underlines.path = under; boxes.path = runs }
    }

    /// MEETING WINDOW and the overlap chip on the left, the preview chip and
    /// NOW on the right; the preview chip takes the longest of its titles
    /// that keeps the chip gap to the overlap chip.
    private func layOutHeader() {
        let ds = Self.ds, pad = E.meetingPadding, height = headerHeight, gap = E.meetingChipGap * ds
        HUDMotion.perform {
            let size = Self.headingStyle.size, width = ceil(heading.preferredWidth)
            heading.lineFrame = CGRect(x: pad.width * ds, y: pad.height * ds + (height - size) / 2, width: width + 1, height: size)
            overlapChip.layer.frame.origin = CGPoint(x: heading.lineFrame.maxX + gap,
                                                     y: pad.height * ds + (height - overlapChip.layer.bounds.height) / 2)
            var right = Self.width - pad.width * ds
            if !now.layer.isHidden {
                right -= now.layer.bounds.width
                now.layer.frame.origin = CGPoint(x: right, y: pad.height * ds + (height - now.layer.bounds.height) / 2)
                right -= gap
            }
            let room = right - overlapChip.layer.frame.maxX - gap
            for (index, title) in previewTitles.enumerated() {
                if shownPreviewTitle != title { shownPreviewTitle = title; previewChip.setTitle(title) }
                if previewChip.layer.bounds.width <= room || index == previewTitles.count - 1 { break }
            }
            previewChip.layer.frame.origin = CGPoint(x: right - previewChip.layer.bounds.width, y: pad.height * ds + (height - previewChip.layer.bounds.height) / 2)
        }
    }

    // MARK: Input

    override func pointerDown(at point: CGPoint) -> Bool {
        guard isEnabled else { return false }
        dragging = true
        onPreview?(hour(atX: point.x))
        return true
    }

    override func pointerDragged(to point: CGPoint) {
        guard dragging else { return }
        onPreview?(hour(atX: point.x))
    }

    override func pointerUp(at point: CGPoint) { endDrag() }

    /// A press or drag in progress ends where it is (the canvas's `suspendInput`).
    override func clearInteractionState() {
        super.clearInteractionState()
        endDrag()
    }

    private func endDrag() { dragging = false }

    /// Over the plate (box px): presses there are not map presses.
    func covers(_ point: CGPoint) -> Bool { plate.frame.contains(point) }

    /// The slider reads the shown time and the overlap (`NOW  14:05, OVERLAP 09:00-17:00`).
    override var accessibilityRole: HUDAccessibilityItem.Role? {
        .slider(value: cursorHour, minimum: 0, maximum: Double(MapOperationRules.Earth.meetingHours),
                step: MapOperationRules.Earth.previewStep / MapOperationRules.Earth.secondsPerHour,
                description: [previewTitle, overlapTitle].filter { !$0.isEmpty }.joined(separator: ", "))
    }

    /// The overlap chip's title.
    private(set) var overlapTitle = ""
    var cellColoursForVerification: [[CGColor?]] { rows.map { $0.cells.map(\.backgroundColor) } }
    var rowCount: Int { rows.count }
    var cursorX: CGFloat { cursor.frame.midX }
    func gridX(ofHour hour: Double) -> CGFloat { x(ofHour: hour) }
}
