import QuartzCore

/// The texts and colours the assignment list, the LOCATION block, the side
/// panel, its forms and the result popups share, each written once.
enum MapOperationFormat {
    /// Between a key and its value, and between a line's parts (the
    /// archived cycle's lines, the meeting window's chip, a clock plate's
    /// offset and date).
    static let gap = "  "

    /// Whole days from `day` to `later` (negative when `later` comes first),
    /// from the days' own numbers: no calendar is made, so the list can count
    /// every card's days on each edit and level change.
    static func days(from day: HUDCalendarDay, to later: HUDCalendarDay) -> Int { later.ordinal - day.ordinal }

    /// A day count as the strips and the deadline bar show it (`5D`); over
    /// `cap` it shows the cap and a plus (`99+D`).
    static func dayCount(_ days: Int, cap: Int? = nil) -> String {
        let shown = cap.map { days > $0 ? "\($0)+" : "\(days)" } ?? "\(days)"
        return L10n.text("\(shown)D", "\(shown)日")
    }

    /// What is left of a deadline (the demo's `fmtLeft`, days only: deadlines
    /// are dates, D2): `due` while it is ahead, `TODAY` on the day, `late`
    /// once past; the day count capped at `cap` (`dayCount`).
    static func remaining(_ deadline: HUDCalendarDay, today: HUDCalendarDay, cap: Int? = nil,
                          due: (String) -> String, late: (String) -> String) -> String {
        if today > deadline { return late(dayCount(days(from: deadline, to: today), cap: cap)) }
        let left = days(from: today, to: deadline)
        return left > 0 ? due(dayCount(left, cap: cap)) : L10n.text("TODAY", "今日")
    }

    /// `LATE 2D` (`逾期2日`).
    static func late(_ span: String) -> String { L10n.text("LATE \(span)", "逾期\(span)") }

    /// A deadline's date as the app writes dates (`2026.11.20`).
    static func date(_ day: HUDCalendarDay, zone: TimeZone) -> String {
        day.date(in: zone).map { HUDFormat.dotted($0, calendar: HUDCalendarDay.calendar(zone)) } ?? day.string
    }

    /// Two parts of one line, as the demo joins them (`QR / 02-05 OPS`). A
    /// worker passes the language it captured on the main thread.
    static func joined(_ first: String, _ second: String, language: AppLanguage? = nil) -> String {
        L10n.text("\(first) / \(second)", "\(first) / \(second)", language: language)
    }

    /// An assignment's status colour: the theme colour, red or green.
    static func tone(_ status: MapOperationAssignments.Status) -> CGColor {
        switch status {
        case .active: return HUDColor.yellow
        case .overdue: return HUDColor.red
        case .cleared: return HUDColor.green
        }
    }

    /// An operation's (the demo's `capCol`): as its assignment's, steel while locked.
    static func tone(_ status: MapOperationAssignments.OperationStatus) -> CGColor {
        switch status {
        case .active: return tone(MapOperationAssignments.Status.active)
        case .overdue: return tone(MapOperationAssignments.Status.overdue)
        case .cleared: return tone(MapOperationAssignments.Status.cleared)
        case .locked: return HUDColor.steel
        }
    }
}
