import Foundation
import CoreGraphics

/// Where a clock stands on the Earth map: its name, its point and, for a
/// listed city, the city's id.
struct EarthPlace: Equatable {
    let name: String
    let latitude: Double
    let longitude: Double
    let cityID: String?

    /// The point in normalised world units (x 0...1 for longitude -180...180,
    /// y 0...1 from the north pole), as `MapPin` stores it.
    var world: CGPoint { CGPoint(x: WorldMapStore.wrappedX(Self.worldX(longitude)), y: Self.worldY(latitude)) }

    private typealias Turn = MapOperationRules.Earth

    /// World x of `longitude`, not wrapped (beyond 0...1 past ±180).
    static func worldX(_ longitude: Double) -> Double { (longitude + Turn.halfTurn) / Turn.fullTurn }
    /// World y of `latitude` (0 at the north pole, 1 at the south).
    static func worldY(_ latitude: Double) -> Double { (Turn.poleLatitude - latitude) / Turn.halfTurn }
    /// The longitude of world x (not wrapped) and the latitude of world y.
    static func longitude(worldX x: Double) -> Double { x * Turn.fullTurn - Turn.halfTurn }
    static func latitude(worldY y: Double) -> Double { Turn.poleLatitude - y * Turn.halfTurn }
    /// `longitude` brought within -180...180.
    static func wrapped(longitude: Double) -> Double {
        (longitude + Turn.fullTurn + Turn.halfTurn).truncatingRemainder(dividingBy: Turn.fullTurn) - Turn.halfTurn
    }
}

/// One clock of the Earth map (DESIGN §2 "Pins are time zones"): this
/// computer's clock, which follows its time zone, or a listed city's. A
/// clock is a pin of `map.json`; `pin` is nil only for this computer's clock
/// shown while the map file cannot be written (it has no pin).
struct EarthClock: Equatable {
    enum Source: Equatable { case system, city(String) }
    let pin: UUID?
    let source: Source
    /// Nil when this macOS does not know the stored zone (written by a newer one).
    let zone: TimeZone?
    let place: EarthPlace

    var isSystem: Bool { source == .system }
}

/// The Earth clocks' rules (the demo's `clockCity`, `hasClock`, `cityState`,
/// `utcOff`, `renderStrip` and the ADD CLOCK menu), pure and on the main
/// thread. `now` is always passed in, so the meeting window's preview and
/// the tests read the same time.
enum EarthClocks {
    typealias Rules = MapOperationRules.Earth

    enum State: Equatable {
        case work, awake, asleep

        var title: String {
            switch self {
            case .work: return L10n.text("WORK HOURS", "工作时间")
            case .awake: return L10n.text("AWAKE", "清醒")
            case .asleep: return L10n.text("ASLEEP", "睡眠")
            }
        }
    }

    /// Work 9 to 18, awake 7 to 23, else asleep (the demo's `cityState`).
    static func state(hour: Int) -> State {
        if Rules.workHours.contains(hour) { return .work }
        return Rules.awakeHours.contains(hour) ? .awake : .asleep
    }

    /// A zone's state at `date`.
    static func state(_ zone: TimeZone, at date: Date) -> State { state(hour: calendar(zone).component(.hour, from: date)) }

    /// A Gregorian calendar in `zone`.
    static func calendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    /// `UTC+8`, `UTC-3:30`, `UTC+5:45`, `UTC+0` (the demo's `utcOff`).
    static func offsetText(_ zone: TimeZone, at date: Date) -> String {
        let minutes = zone.secondsFromGMT(for: date) / 60, magnitude = abs(minutes)
        let rest = magnitude % 60
        return "UTC" + (minutes < 0 ? "-" : "+") + "\(magnitude / 60)" + (rest == 0 ? "" : ":" + HUDFormat.pad2(rest))
    }

    /// This computer's clock: its zone's listed city, else its `zone.tab`
    /// place named by the zone ID's last part, else (a zone in neither, such
    /// as `GMT`) the equator at its current offset's longitude.
    static func systemPlace(_ zone: TimeZone, cities: EarthCities, at date: Date) -> EarthPlace {
        if let city = cities.city(inZone: zone.identifier) { return place(of: city) }
        let name = zoneName(zone.identifier)
        if let known = cities.zone(named: zone.identifier) {
            return EarthPlace(name: name, latitude: known.latitude, longitude: known.longitude, cityID: nil)
        }
        return EarthPlace(name: name, latitude: 0, longitude: Double(zone.secondsFromGMT(for: date)) / Rules.secondsPerDegree, cityID: nil)
    }

    /// A zone ID's place name: its last part with spaces (`America/New_York` gives `New York`).
    static func zoneName(_ id: String) -> String {
        id.split(separator: "/").last.map { $0.replacingOccurrences(of: "_", with: " ") } ?? id
    }

    static func place(of city: EarthCities.City) -> EarthPlace {
        EarthPlace(name: EarthCityNames.name(city.id) ?? city.id, latitude: city.latitude, longitude: city.longitude, cityID: city.id)
    }

    /// The clock a saved pin stands for; nil for a pin without a zone (a
    /// free pin of an older build, which the store clears). A city id the
    /// data no longer has keeps its stored zone and place, named by its zone.
    static func clock(for pin: MapPin, cities: EarthCities, system: TimeZone, at date: Date) -> EarthClock? {
        guard let zoneID = pin.zone else { return nil }
        if zoneID == MapPin.systemZone {
            return EarthClock(pin: pin.id, source: .system, zone: system, place: systemPlace(system, cities: cities, at: date))
        }
        let zone = TimeZone(identifier: zoneID)
        if let id = pin.city, let city = cities.city(id: id) {
            return EarthClock(pin: pin.id, source: .city(id), zone: zone, place: place(of: city))
        }
        return EarthClock(pin: pin.id, source: .city(pin.city ?? ""), zone: zone,
                          place: EarthPlace(name: zoneName(zoneID), latitude: EarthPlace.latitude(worldY: pin.y),
                                            longitude: EarthPlace.longitude(worldX: pin.x), cityID: nil))
    }

    /// A city is on the list when any clock resolves to it, this computer's
    /// clock included (DESIGN §2; the demo's `hasClock`).
    static func isListed(_ cityID: String, in clocks: [EarthClock]) -> Bool {
        clocks.contains { $0.place.cityID == cityID || $0.source == .city(cityID) }
    }

    /// One row of ADD CLOCK's menu: `system` or a city id, its name and its offset now.
    struct MenuEntry: Equatable {
        static let systemID = "system"
        let id: String
        let name: String
        let offset: String
    }

    /// THIS COMPUTER when its clock is gone, then every listed city not on
    /// the list, by its UTC offset now and then by its English name, so the
    /// order is the same in every language (the demo's ADD CLOCK menu).
    static func menuEntries(clocks: [EarthClock], cities: EarthCities, system: TimeZone, at date: Date) -> [MenuEntry] {
        var entries: [MenuEntry] = []
        if !clocks.contains(where: \.isSystem) {
            entries.append(MenuEntry(id: MenuEntry.systemID, name: L10n.text("THIS COMPUTER", "本机时区"), offset: offsetText(system, at: date)))
        }
        let rest = cities.cities.filter { !isListed($0.id, in: clocks) }.compactMap { city -> (EarthCities.City, TimeZone, Int, String)? in
            guard let zone = TimeZone(identifier: city.zone) else { return nil }
            return (city, zone, zone.secondsFromGMT(for: date), englishName(city.id))
        }.sorted { ($0.2, $0.3) < ($1.2, $1.3) }
        entries += rest.map { MenuEntry(id: $0.0.id, name: EarthCityNames.name($0.0.id) ?? $0.0.id, offset: offsetText($0.1, at: date)) }
        return entries
    }

    /// A city's English name, the menu's sort key in every language.
    static func englishName(_ id: String) -> String { EarthCityNames.name(id, language: .english) ?? id }

    /// The meeting window (the demo's `renderStrip`), on this computer's day.
    struct Grid: Equatable {
        /// This computer's day the grid shows (its start).
        let day: Date
        /// Cell h: the instant this computer's clock reads h:00 that day; nil
        /// for the hour a spring-forward day skips.
        let hours: [Date?]
        /// Per clock with a zone (in order), each cell's state.
        let states: [[State?]]
        /// Hours where every clock is in work hours.
        let overlap: [Bool]
        /// The continuous overlap runs.
        let runs: [Range<Int>]

        /// The longest run, the earliest on a tie (the OVERLAP chip).
        var longest: Range<Int>? { runs.max { $0.count < $1.count || ($0.count == $1.count && $0.lowerBound > $1.lowerBound) } }
    }

    /// Each cell's state is read `meetingSample` into its hour, at the
    /// instant this computer's clock reads that hour (a repeated hour's first).
    static func meetingGrid(zones: [TimeZone], now: Date, calendar: Calendar) -> Grid {
        let day = calendar.startOfDay(for: now)
        let hours: [Date?] = (0..<Rules.meetingHours).map { hour in
            guard let instant = calendar.nextDate(after: day.addingTimeInterval(-1), matching: DateComponents(hour: hour, minute: 0, second: 0),
                                                  matchingPolicy: .strict, repeatedTimePolicy: .first, direction: .forward),
                  calendar.isDate(instant, inSameDayAs: day) else { return nil }
            return instant
        }
        let calendars = zones.map(Self.calendar)
        let states: [[State?]] = calendars.map { zoned in
            hours.map { $0.map { state(hour: zoned.component(.hour, from: $0.addingTimeInterval(Rules.meetingSample))) } }
        }
        let overlap = hours.indices.map { index in !states.isEmpty && states.allSatisfy { $0[index] == .work } }
        var runs: [Range<Int>] = [], start: Int?
        for index in 0...overlap.count {
            let on = index < overlap.count && overlap[index]
            if on, start == nil { start = index }
            if !on, let first = start { runs.append(first..<index); start = nil }
        }
        return Grid(day: day, hours: hours, states: states, overlap: overlap, runs: runs)
    }

    /// `OVERLAP 09:00-11:00` for the longest run, or `NO OVERLAP`.
    static func overlapTitle(_ grid: Grid) -> String {
        guard let run = grid.longest else { return L10n.text("NO OVERLAP", "无重叠") }
        return L10n.text("OVERLAP", "重叠") + " " + HUDFormat.pad2(run.lowerBound) + ":00-" + HUDFormat.pad2(run.upperBound) + ":00"
    }

    /// The cursor: the shown time's reading on this computer's clock, in hours (0 to 24).
    static func cursor(at date: Date, calendar: Calendar) -> Double {
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        return Double(parts.hour ?? 0) + Double(parts.minute ?? 0) / 60 + Double(parts.second ?? 0) / Rules.secondsPerHour
    }

    /// The preview for a pointer at clock reading `hour` of `now`'s day: the
    /// offset from now in quarter hours (the demo's `prevH`), within the day.
    /// Near the grid's ends the step is taken towards today, so the shown
    /// time never leaves `now`'s day (D60) and the cursor stays at that end.
    static func previewOffset(forHour hour: Double, now: Date, calendar: Calendar) -> TimeInterval {
        let reading = min(Double(Rules.meetingHours), max(0, hour)), day = calendar.startOfDay(for: now)
        let next = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        let whole = Int(reading.rounded(.down))
        let target: Date
        if whole >= Rules.meetingHours {
            target = next
        } else {
            let base = calendar.date(bySettingHour: whole, minute: 0, second: 0, of: day) ?? day
            target = base.addingTimeInterval((reading - Double(whole)) * Rules.secondsPerHour)
        }
        let first = (day.timeIntervalSince(now) / Rules.previewStep).rounded(.up)
        let last = (next.timeIntervalSince(now) / Rules.previewStep).rounded(.up) - 1
        let steps = (target.timeIntervalSince(now) / Rules.previewStep).rounded()
        return min(last, max(first, steps)) * Rules.previewStep
    }

    /// The meeting window's right-hand chip, longest first: `PREVIEW +2.75H`
    /// (the demo's offset text) or `NOW`, then the shown time on this
    /// computer's clock; a preview also without `PREVIEW` (`+12.75H  00:20`)
    /// for a header too narrow for both chips (English with a long overlap).
    /// The time follows the HUD's clock format as the rows do (`02:05 PM`).
    static func previewTitles(offset: TimeInterval, shown: Date, calendar: Calendar, format: HUDClockFormat) -> [String] {
        let time = minuteText(shown, calendar: calendar, format: format)
        guard offset != 0 else { return [L10n.text("NOW", "现在") + MapOperationFormat.gap + time] }
        let hours = offset / Rules.secondsPerHour
        let amount = hours == hours.rounded() ? String(Int(hours)) : String(format: "%g", hours)
        let short = (hours > 0 ? "+" : "") + amount + "H" + MapOperationFormat.gap + time
        return [L10n.text("PREVIEW", "预览") + " " + short, short]
    }

    /// `date`'s hour and minute in `calendar`'s time zone, from the reading
    /// `HUDClock` writes in `format` (`14:05`, or `02:05 PM`), as the rows'
    /// and plates' minutes are.
    static func minuteText(_ date: Date, calendar: Calendar, format: HUDClockFormat) -> String {
        let pattern = HUDClock.timePattern(format)
        if minuteFormatter.dateFormat != pattern { minuteFormatter.dateFormat = pattern }
        minuteFormatter.timeZone = calendar.timeZone
        let parts = HUDClockReadingParts(minuteFormatter.string(from: date))
        return parts.withMeridiem(parts.hoursMinutes)
    }

    /// The meeting window's one formatter (main thread), set up as `HUDClock`'s.
    private static let minuteFormatter: DateFormatter = {
        let formatter = DateFormatter()
        HUDClock.prepare(formatter)
        return formatter
    }()
}

/// Day and night over the Earth map (the demo's `sunPos` and `drawNight`):
/// the sun's declination and subsolar longitude (no equation of time,
/// FEASIBILITY §2.8), the terminator and the night bands at the twilight
/// angles of `MapOperationRules.Earth.nightBandDegrees`, in normalised world
/// units (`EarthPlace.world`).
struct EarthNight: Equatable {
    typealias Rules = MapOperationRules.Earth
    let declination: Double
    let subsolarLongitude: Double

    init(at date: Date) {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let parts = utc.dateComponents([.year, .hour, .minute], from: date)
        // Days since the last day of the year before, as the demo's `Date.UTC(year, 0, 0)`.
        let start = utc.date(from: DateComponents(year: parts.year, month: 1, day: 1))?.addingTimeInterval(-Rules.secondsPerDay) ?? date
        let days = date.timeIntervalSince(start) / Rules.secondsPerDay
        declination = -Rules.axialTilt * cos(2 * .pi / Rules.daysPerYear * (days + Rules.solsticeLeadDays))
        let hours = Double(parts.hour ?? 0) + Double(parts.minute ?? 0) / 60
        subsolarLongitude = EarthPlace.wrapped(longitude: (Rules.noonHour - hours) * Rules.degreesPerHour)
    }

    init(declination: Double, subsolarLongitude: Double) {
        self.declination = declination; self.subsolarLongitude = subsolarLongitude
    }

    /// The latitude of a band's edge at `longitude`: the terminator (band 0)
    /// moved `band` degrees away from the sun's hemisphere, within the poles.
    func latitude(longitude: Double, band: Double) -> Double {
        let tilt = tan(declination * .pi / 180)
        let safe = abs(tilt) < Rules.minimumTilt ? (tilt < 0 ? -Rules.minimumTilt : Rules.minimumTilt) : tilt
        let hour = (longitude - subsolarLongitude) * .pi / 180
        var latitude = atan(-cos(hour) / safe) * 180 / .pi
        latitude += declination > 0 ? -band : band
        return min(Rules.poleLatitude, max(-Rules.poleLatitude, latitude))
    }

    /// The pole in darkness (normalised y): the south one while the sun is north.
    var darkPole: Double { declination > 0 ? 1 : 0 }

    /// The sun's point.
    var sun: CGPoint { EarthPlace(name: "", latitude: declination, longitude: subsolarLongitude, cityID: nil).world }

    /// A band's edge from `west` to `east` longitude (they may pass ±180),
    /// every `step` degrees, in world x unwrapped (`EarthPlace.worldX`).
    func edge(band: Double, west: Double, east: Double, step: Double) -> [CGPoint] {
        guard west < east, step > 0 else { return [] }
        var points: [CGPoint] = [], longitude = west
        while true {
            points.append(CGPoint(x: EarthPlace.worldX(longitude), y: EarthPlace.worldY(latitude(longitude: longitude, band: band))))
            if longitude >= east { break }
            longitude = min(east, longitude + step)
        }
        return points
    }

    /// A band's edge over adjoining longitude spans, west to east, each
    /// sampled at its own step (an empty span adds nothing).
    func edge(band: Double, spans: [(west: Double, east: Double, step: Double)]) -> [CGPoint] {
        var points: [CGPoint] = []
        for span in spans {
            let part = edge(band: band, west: span.west, east: span.east, step: span.step)
            points += points.last != nil && points.last == part.first ? part.dropFirst() : part[...]
        }
        return points
    }

    /// An edge closed to the dark pole and back.
    func outline(_ edge: [CGPoint]) -> [CGPoint] {
        guard let first = edge.first, let last = edge.last else { return [] }
        return edge + [CGPoint(x: last.x, y: darkPole), CGPoint(x: first.x, y: darkPole)]
    }
}
