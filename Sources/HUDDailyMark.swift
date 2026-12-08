import Foundation

/// Something the HUD does once a calendar day (the boot log's day mark, which
/// Daily consumes and Every open marks, spec §3.28; OEM's opening): the day
/// it was last used, kept as one date string and nothing else, in the user's
/// defaults under its own key. Tests,
/// renders, benchmarks and diagnostic runs keep theirs in memory (`memory`),
/// on a day of their own, so they never read the real date or write the user's.
final class HUDDailyMark {
    private let read: () -> String?
    private let write: (String) -> Void
    private let now: () -> Date

    /// Kept in `defaults` under `key`, on the days `now` gives (today's date
    /// in the app; a test's own on its scratch defaults).
    convenience init(key: String, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.init(read: { defaults.string(forKey: key) }, write: { defaults.set($0, forKey: key) }, now: now)
    }

    private init(read: @escaping () -> String?, write: @escaping (String) -> Void, now: @escaping () -> Date) {
        self.read = read; self.write = write; self.now = now
    }

    /// Kept in memory only, on the days `now` gives (one fixed day unless a test turns it).
    static func memory(now: @escaping () -> Date = { Date(timeIntervalSinceReferenceDate: 0) }) -> HUDDailyMark {
        var stored: String?
        return HUDDailyMark(read: { stored }, write: { stored = $0 }, now: now)
    }

    /// The calendar day of `date` in the user's calendar and time zone, as a mark keeps it.
    static func day(of date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The mark was used today.
    var isUsedToday: Bool { read() == Self.day(of: now()) }

    /// Marks today as used.
    func use() {
        let today = Self.day(of: now())
        if read() != today { write(today) }
    }

    /// Uses today's mark: true when it had not been used yet today.
    func consume() -> Bool {
        guard !isUsedToday else { return false }
        use()
        return true
    }
}
