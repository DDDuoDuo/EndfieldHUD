import AppKit
import QuartzCore

/// The Calendar's month grid rules, shared by the Calendar module and the
/// date pickers: the UI language's locale, its formatters, a month's length
/// and its 42 cells from the locale's first weekday.
enum HUDCalendarGrid {
    static var locale: Locale {
        switch L10n.resolvedLanguage {
        case .simplifiedChinese: return Locale(identifier: "zh_CN")
        case .traditionalChinese: return Locale(identifier: "zh_TW")
        case .japanese: return Locale(identifier: "ja_JP")
        case .korean: return Locale(identifier: "ko_KR")
        case .english, .system: return Locale(identifier: "en_US")
        }
    }

    static func formatter(_ template: String, zone: TimeZone, locale: Locale = locale) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = HUDCalendarDay.calendar(zone); formatter.timeZone = zone; formatter.locale = locale
        formatter.setLocalizedDateFormatFromTemplate(template)
        return formatter
    }

    /// The date templates the pickers format with: month symbols, a month's
    /// title, a day's VoiceOver name, weekday symbols.
    static let monthTemplate = "MMM", monthTitleTemplate = "yMMMM", dayNameTemplate = "yMMMMd", weekdayTemplate = "EEE"

    /// Makes the pickers' first opening cost what later ones do (a worker,
    /// with `locale` read on the main thread, where the language changes):
    /// the locale's date patterns load once, on the first formatter for a template.
    static func prepare(zone: TimeZone, locale: Locale) {
        for template in [monthTemplate, monthTitleTemplate, dayNameTemplate, weekdayTemplate] {
            _ = formatter(template, zone: zone, locale: locale).string(from: Date())
        }
    }

    /// The weekday row over a day grid (the Calendar's and the day picker's), its line as tall as its text.
    static let weekdaySize: CGFloat = 9.5
    /// The weekday row's and the day grid's tops under the month title row.
    static let weekdayTop: CGFloat = 39.5
    static let gridTop: CGFloat = 54
    static var weekdayStyle: HUDTextStyle { HUDTextStyle(size: weekdaySize, weight: .regular, color: HUDColor.steel, tracking: weekdayTracking) }
    private static let weekdayTracking: CGFloat = 0.1

    static func daysInMonth(_ day: HUDCalendarDay, zone: TimeZone) -> Int {
        guard let date = day.date(in: zone) else { return 28 }
        return HUDCalendarDay.calendar(zone).range(of: .day, in: .month, for: date)?.count ?? 28
    }

    /// The 42 cells of `month` (its day 1): trailing days of the previous month, the month, then the next.
    static func cells(month: HUDCalendarDay, zone: TimeZone) -> [(day: HUDCalendarDay, outside: Bool)] {
        let calendar = HUDCalendarDay.calendar(zone)
        guard let first = month.date(in: zone) else { return [] }
        let padding = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7
        return (0..<42).compactMap { index in
            guard let date = calendar.date(byAdding: .day, value: index - padding, to: first) else { return nil }
            let day = HUDCalendarDay(date, zone: zone)
            return (day, day.month != month.month || day.year != month.year)
        }
    }

    /// The years the pickers and the Calendar move between.
    static let years = 1900...9999
}

/// One day of the 42-cell grid (spec §3.17), also a month of the picker:
/// outside-month, weekend, event diamond, today (accent) and selected (inset
/// ring) states, restyled in place; hover lifts 1 px. A day picker's cells
/// change their day in place as its month steps (`show`).
final class HUDCalendarDayCell: HUDControl {
    struct State: Equatable { var outside = false, weekend = false, event = false, today = false, selected = false }
    var state: State { didSet { if state != oldValue { applyState() } } }
    private let brighten = HUDLayer.plain("calendar.day.brighten")
    private let text: HUDTextLayer
    private let fontSize: CGFloat
    private var diamond: CALayer?

    /// - steps: the cell shows other days later (a day picker): it keeps its
    ///   target and is disabled while outside the month instead.
    init(id: String, label: String, text value: String, state: State, size: CGSize, fontSize: CGFloat = 14, steps: Bool = false,
         env: HUDDesignEnvironment) {
        self.state = state; self.fontSize = fontSize
        text = HUDTextLayer(value, style: Self.textStyle(size: fontSize, today: false, color: HUDColor.textOnDark), alignment: .center)
        super.init(id: id, label: label, env: env)
        let bounds = CGRect(origin: .zero, size: size)
        HUDMotion.perform {
            layer.bounds = bounds
            brighten.frame = bounds; brighten.backgroundColor = HUDColor.foreground(0.06); brighten.opacity = 0
            text.lineFrame = CGRect(x: 0, y: (size.height - fontSize) / 2, width: size.width, height: fontSize)
            layer.addSublayer(brighten); layer.addSublayer(text)
            if state.event && !state.outside {
                let mark = HUDBadge.diamond(size: 5)
                mark.position = CGPoint(x: size.width / 2, y: size.height - 5 - 2.5)
                layer.addSublayer(mark); diamond = mark
            }
        }
        applyState()
        if steps { setTarget(bounds); isEnabled = !state.outside } else if !state.outside { setTarget(bounds) }
    }

    /// Another day in place (a day picker's month step).
    func show(text value: String, label: String, state next: State) {
        HUDMotion.perform { text.text = value }
        self.label = label
        state = next
        isEnabled = !next.outside
    }

    var dayText: String { text.text }

    /// A cell's number (bold on today), at `size`.
    static func textStyle(size: CGFloat, today: Bool, color: CGColor) -> HUDTextStyle {
        HUDTextStyle(size: size, weight: today ? .bold : .regular, color: color, tabular: true)
    }

    private func applyState() {
        let today = state.today && !state.outside, selected = state.selected && !state.outside
        let color = state.outside ? HUDColor.tone(0x555555) : today ? HUDColor.nearBlack : state.weekend ? HUDColor.tone(0x9A9A9A) : HUDColor.tone(0xDDDDDD)
        HUDMotion.perform {
            text.textStyle = Self.textStyle(size: fontSize, today: today, color: color)
            layer.backgroundColor = state.outside ? HUDColor.tone(0x181818) : today ? HUDColor.yellow : HUDColor.tone(0x1F1F1F)
            layer.borderWidth = selected ? 2 : (today ? 0 : 1)
            layer.borderColor = selected ? (today ? HUDColor.nearBlack : HUDColor.tone(HUDColor.lightFaceHex)) : HUDColor.separator
        }
    }

    override func hoverChanged() {
        guard !state.outside else { return }
        let on = isHovered && isEnabled
        HUDMotion.animate(layer, "transform.translation.y", to: on ? -1 : 0, duration: HUDDuration.hover, env: env)
        HUDMotion.animate(brighten, "opacity", to: Float(on ? 1 : 0), duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
    }
    override var accessibilityRole: HUDAccessibilityItem.Role? { state.outside ? nil : .tab(selected: state.selected) }
}

/// The month title over the grid: it opens the month picker. Its text and a
/// small caret centre on its position; hover lifts it 1 px under a faint plate.
final class HUDCalendarMonthTitle: HUDControl {
    private let brighten = HUDLayer.plain("calendar.title.brighten")
    private let caret = HUDLayer.shape("calendar.title.caret")
    private let text = HUDTextLayer(style: HUDCalendarMonthTitle.textStyle)
    static var textStyle: HUDTextStyle { HUDTextStyle(size: 17, weight: .medium, color: HUDColor.textOnDark, tracking: 0.04) }

    init(id: String, text value: String, env: HUDDesignEnvironment) {
        super.init(id: id, label: value, env: env)
        HUDMotion.perform {
            let path = CGMutablePath()
            path.addLines(between: [CGPoint(x: 0, y: 0), CGPoint(x: 8, y: 0), CGPoint(x: 4, y: 4.5)]); path.closeSubpath()
            caret.path = path; caret.fillColor = HUDColor.steel
            brighten.backgroundColor = HUDColor.foreground(0.06); brighten.opacity = 0
            [brighten, text, caret].forEach(layer.addSublayer)
        }
        setText(value)
    }

    /// Another month's name in place; the title keeps its centre.
    func setText(_ value: String) {
        label = value
        let centre = layer.position
        HUDMotion.perform {
            text.text = value
            let textWidth = min(ceil(text.preferredWidth), 200)
            let bounds = CGRect(x: 0, y: 0, width: 10 + textWidth + 8 + 8 + 10, height: 28)
            layer.bounds = bounds
            layer.position = centre
            brighten.frame = bounds
            text.lineFrame = CGRect(x: 10, y: 14 - 8.5, width: textWidth + 1, height: 17)
            caret.frame = CGRect(x: 10 + textWidth + 8, y: 12, width: 8, height: 4.5)
        }
        setTarget(layer.bounds)
        env.applyScale(to: layer)
    }

    var titleText: String { text.text }

    override func hoverChanged() {
        applyHoverMotion(lift: 1, pressScale: 0.97, brighten: brighten)
        HUDMotion.animate(caret, "fillColor", to: isHovered && isEnabled ? HUDColor.textOnDark : HUDColor.steel,
                          duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
    }
    override func pressChanged() { applyHoverMotion(lift: 1, pressScale: 0.97, brighten: brighten) }
    override var accessibilityRole: HUDAccessibilityItem.Role? { .popUp(label) }
}

/// The month picker (spec §3.17): a year stepper over a 4 × 3 month grid.
/// Today's month is the accent cell and the selected month carries the
/// selection ring, as in the day grid; stepping the year updates the cells
/// in place. The Calendar's title opens it as a pop-over; the day picker
/// shows it in place of its days.
enum HUDMonthPicker {
    static let width: CGFloat = 270
    static let gap: CGFloat = 4
    static let rowHeight: CGFloat = 32
    static var inner: CGFloat { width - 24 }
    static var contentHeight: CGFloat { 30 + 10 + 3 * rowHeight + 2 * gap }
    /// The month cells' names and the year over them.
    static let cellFontSize: CGFloat = 13
    static var yearStyle: HUDTextStyle { HUDTextStyle(size: 17, weight: .medium, color: HUDColor.textOnDark, tracking: 0.04, tabular: true) }

    /// The stepper and the grid in `container` (its origin at the content's
    /// top left); `selected` is the month with the ring. Returns the controls
    /// and `showYear`, which moves the grid to a year in place.
    static func build(in container: CALayer, idPrefix: String, selected: HUDCalendarDay, today: HUDCalendarDay, zone: TimeZone,
                      onPick: @escaping (HUDCalendarDay) -> Void, env: HUDDesignEnvironment) -> (controls: [HUDControl], showYear: (Int) -> Void) {
        var year = selected.year
        let previous = HUDIconButton(id: idPrefix + ".previousYear", label: L10n.text("Previous year", "上一年"), icon: .left, env: env)
        let next = HUDIconButton(id: idPrefix + ".nextYear", label: L10n.text("Next year", "下一年"), icon: .right, env: env)
        let yearText = HUDTextLayer(style: yearStyle, alignment: .center)
        let symbols = HUDCalendarGrid.formatter(HUDCalendarGrid.monthTemplate, zone: zone).shortStandaloneMonthSymbols ?? []
        let names = HUDCalendarGrid.formatter(HUDCalendarGrid.monthTitleTemplate, zone: zone)
        let cellWidth = (inner - 3 * gap) / 4
        let cells = (1...12).map { number -> HUDCalendarDayCell in
            let symbol = symbols.count == 12 ? symbols[number - 1].uppercased(with: Locale(identifier: "en_US_POSIX")) : String(number)
            let cell = HUDCalendarDayCell(id: idPrefix + ".month:" + String(format: "%02d", number), label: symbol, text: symbol,
                                          state: .init(), size: CGSize(width: cellWidth, height: rowHeight), fontSize: cellFontSize, env: env)
            cell.onActivate = { onPick(HUDCalendarDay(year: year, month: number, day: 1)) }
            return cell
        }
        let render = { [weak previous, weak next, weak yearText] in
            HUDMotion.perform { yearText?.text = String(year) }
            previous?.isEnabled = year > HUDCalendarGrid.years.lowerBound; next?.isEnabled = year < HUDCalendarGrid.years.upperBound
            for (index, cell) in cells.enumerated() {
                let number = index + 1, first = HUDCalendarDay(year: year, month: number, day: 1)
                cell.state = .init(today: today.year == year && today.month == number, selected: selected.year == year && selected.month == number)
                cell.label = first.date(in: zone).map(names.string) ?? first.string
            }
        }
        previous.onActivate = { year = max(HUDCalendarGrid.years.lowerBound, year - 1); render() }
        next.onActivate = { year = min(HUDCalendarGrid.years.upperBound, year + 1); render() }
        HUDMotion.perform {
            previous.layer.frame.origin = .zero
            next.layer.frame.origin = CGPoint(x: inner - 30, y: 0)
            yearText.lineFrame = CGRect(x: 30, y: 15 - 8.5, width: inner - 60, height: 17)
            for (index, cell) in cells.enumerated() {
                cell.layer.frame.origin = CGPoint(x: CGFloat(index % 4) * (cellWidth + gap), y: 40 + CGFloat(index / 4) * (rowHeight + gap))
            }
            ([previous.layer, yearText, next.layer] + cells.map(\.layer)).forEach(container.addSublayer)
        }
        render()
        return ([previous, next] + cells, { year = $0; render() })
    }

    /// The Calendar's pop-over: SELECT MONTH over the stepper and the grid.
    static func popover(selected: HUDCalendarDay, today: HUDCalendarDay, zone: TimeZone, onPick: @escaping (HUDCalendarDay) -> Void,
                        env: HUDDesignEnvironment) -> (HUDPopover, [HUDControl]) {
        let lines = HUDModuleTitle("SELECT MONTH", "选择月份").lines()
        let popover = HUDPopover(title: lines.title, subtitle: lines.subtitle.isEmpty ? nil : lines.subtitle, width: width,
                                 contentHeight: contentHeight, env: env)
        return (popover, build(in: popover.content, idPrefix: "calendar", selected: selected, today: today, zone: zone, onPick: onPick, env: env).controls)
    }
}

/// A date pop-over (Map & Operation's deadline): previous and next month
/// buttons around the month title, the weekday symbols and the 42 day cells
/// of the Calendar's grid. Pressing the title swaps the days for the month
/// picker in place; a month picked there shows its days again. A day picked
/// calls `onPick`. The month picker is built on the first press of the
/// title (`onControlsChanged` hands the owner every control then) and kept;
/// the hidden half takes no input (the router skips hidden layers).
enum HUDDayPicker {
    static let rowHeight: CGFloat = 28
    /// The day numbers (the Calendar's are larger in its taller cells).
    static let dayFontSize: CGFloat = 12.5
    static var contentHeight: CGFloat { HUDCalendarGrid.gridTop + 6 * (rowHeight + HUDMonthPicker.gap) - HUDMonthPicker.gap }

    /// The text styles the picker draws with (its month half too), for an
    /// owner's warm-up: made on the main thread, where theme colours are read.
    static var preparedStyles: [HUDTextStyle] {
        [HUDPopover.headingStyle, HUDType.labelCJK, HUDCalendarMonthTitle.textStyle, HUDMonthPicker.yearStyle, HUDCalendarGrid.weekdayStyle]
            + [dayFontSize, HUDMonthPicker.cellFontSize].flatMap { size in
                [false, true].map { HUDCalendarDayCell.textStyle(size: size, today: $0, color: HUDColor.textOnDark) }
            }
    }

    static func popover(selected: HUDCalendarDay, today: HUDCalendarDay, zone: TimeZone, onPick: @escaping (HUDCalendarDay) -> Void,
                        onControlsChanged: @escaping ([HUDControl]) -> Void, env: HUDDesignEnvironment) -> (HUDPopover, [HUDControl]) {
        let lines = HUDModuleTitle("SELECT A DAY", "选择日期").lines()
        let inner = HUDMonthPicker.inner, gap = HUDMonthPicker.gap
        let popover = HUDPopover(title: lines.title, subtitle: lines.subtitle.isEmpty ? nil : lines.subtitle, width: HUDMonthPicker.width,
                                 contentHeight: contentHeight, env: env)
        let days = HUDLayer.plain("datePicker.days"), months = HUDLayer.plain("datePicker.months")
        var month = HUDCalendarDay(year: selected.year, month: selected.month, day: 1)
        let names = HUDCalendarGrid.formatter(HUDCalendarGrid.dayNameTemplate, zone: zone)
        let titles = HUDCalendarGrid.formatter(HUDCalendarGrid.monthTitleTemplate, zone: zone)
        let calendar = HUDCalendarDay.calendar(zone)
        let previous = HUDIconButton(id: "datePicker.previousMonth", label: L10n.text("Previous month", "上个月"), icon: .left, env: env)
        let next = HUDIconButton(id: "datePicker.nextMonth", label: L10n.text("Next month", "下个月"), icon: .right, env: env)
        let title = HUDCalendarMonthTitle(id: "datePicker.month", text: "", env: env)
        let cellWidth = (inner - 6 * gap) / 7
        let cells = (0..<42).map { index in
            HUDCalendarDayCell(id: "datePicker.day:\(index)", label: "", text: "", state: .init(outside: true),
                               size: CGSize(width: cellWidth, height: rowHeight), fontSize: dayFontSize, steps: true, env: env)
        }
        var cellDays = [HUDCalendarDay](repeating: month, count: 42)
        let show = { [weak previous, weak next, weak title] in
            HUDMotion.perform { days.isHidden = false; months.isHidden = true }
            title?.setText(month.date(in: zone).map(titles.string) ?? month.string)
            previous?.isEnabled = month.year > HUDCalendarGrid.years.lowerBound || month.month > 1
            next?.isEnabled = month.year < HUDCalendarGrid.years.upperBound || month.month < 12
            for (index, cell) in HUDCalendarGrid.cells(month: month, zone: zone).enumerated() where index < cells.count {
                let weekday = cell.day.date(in: zone).map { calendar.component(.weekday, from: $0) } ?? 2
                cellDays[index] = cell.day
                cells[index].show(text: String(cell.day.day), label: cell.day.date(in: zone).map(names.string) ?? cell.day.string,
                                  state: .init(outside: cell.outside, weekend: weekday == 1 || weekday == 7, today: cell.day == today,
                                               selected: cell.day == selected))
            }
        }
        func step(_ by: Int) {
            guard let date = month.date(in: zone), let target = calendar.date(byAdding: .month, value: by, to: date) else { return }
            let day = HUDCalendarDay(target, zone: zone)
            guard HUDCalendarGrid.years.contains(day.year) else { return }
            month = HUDCalendarDay(year: day.year, month: day.month, day: 1)
            show()
        }
        previous.onActivate = { step(-1) }
        next.onActivate = { step(1) }
        for (index, cell) in cells.enumerated() { cell.onActivate = { onPick(cellDays[index]) } }
        let dayControls: [HUDControl] = [previous, title, next] + cells
        var showYear: ((Int) -> Void)?
        // The grid opens on the shown month's year; built on the first press.
        title.onActivate = {
            if showYear == nil {
                let grid = HUDMonthPicker.build(in: months, idPrefix: "datePicker", selected: selected, today: today, zone: zone, onPick: { first in
                    month = first
                    show()
                }, env: env)
                env.applyScale(to: months)
                showYear = grid.showYear
                onControlsChanged(dayControls + grid.controls)
            }
            showYear?(month.year)
            HUDMotion.perform { days.isHidden = true; months.isHidden = false }
        }
        let symbols = HUDCalendarGrid.formatter(HUDCalendarGrid.weekdayTemplate, zone: zone).shortStandaloneWeekdaySymbols ?? []
        let weekdayStyle = HUDCalendarGrid.weekdayStyle
        HUDMotion.perform {
            days.frame = CGRect(x: 0, y: 0, width: inner, height: contentHeight)
            months.frame = days.frame
            previous.layer.frame.origin = .zero
            next.layer.frame.origin = CGPoint(x: inner - 30, y: 0)
            title.layer.position = CGPoint(x: inner / 2, y: 15)
            [previous.layer, title.layer, next.layer].forEach(days.addSublayer)
            if symbols.count == 7 {
                for index in 0..<7 {
                    let symbol = symbols[(index + calendar.firstWeekday - 1) % 7].uppercased(with: Locale(identifier: "en_US_POSIX"))
                    let label = HUDTextLayer(symbol, style: weekdayStyle, alignment: .center)
                    label.lineFrame = CGRect(x: CGFloat(index) * (cellWidth + gap), y: HUDCalendarGrid.weekdayTop, width: cellWidth, height: HUDCalendarGrid.weekdaySize)
                    days.addSublayer(label)
                }
            }
            for (index, cell) in cells.enumerated() {
                cell.layer.frame.origin = CGPoint(x: CGFloat(index % 7) * (cellWidth + gap), y: HUDCalendarGrid.gridTop + CGFloat(index / 7) * (rowHeight + gap))
                days.addSublayer(cell.layer)
            }
            popover.content.addSublayer(days); popover.content.addSublayer(months)
        }
        show()
        env.applyScale(to: popover.layer)
        return (popover, dayControls)
    }
}
