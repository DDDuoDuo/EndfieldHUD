import Foundation

/// The Earth map's clock cities and time-zone places
/// (`Resources/WorldMap/EarthCities.bin`, DESIGN §2 "Pins are time zones"):
/// the cities ADD CLOCK offers, at least one for every UTC offset in use;
/// every zone of the tz database's `zone.tab` with its point, for this
/// computer's clock when its zone has no listed city; and the other
/// spellings of a zone (`Asia/Calcutta` for `Asia/Kolkata`), so this
/// computer's zone finds its city in any spelling. The file is made by a
/// local generator that is not published; `init(data:)` defines its layout:
/// `magic`, a little-endian UInt16 city count, then per city its id and
/// zone (each a UInt8 length and ASCII), and its latitude and longitude
/// (Float32); a UInt16 zone count, then per zone its id, latitude,
/// longitude and its city's index + 1 (UInt16, 0 for none); a UInt16 alias
/// count, then per alias its spelling and its zone's index (UInt16).
struct EarthCities {
    static let resourcePath = "WorldMap/EarthCities.bin"
    static let magic = Data("EHUDCTZ1".utf8)
    static let maximumBytes = 64 * 1024
    /// The longest id, zone or spelling a file may hold.
    private static let maximumText = 64

    struct City: Equatable {
        let id: String
        let zone: String
        let latitude: Double
        let longitude: Double
    }

    struct Zone: Equatable {
        let id: String
        let latitude: Double
        let longitude: Double
        /// The zone's city (the first listed city in it), by index into `cities`.
        let city: Int?
    }

    let cities: [City]
    let zones: [Zone]
    private let cityIndex: [String: Int]
    /// Every zone ID and alias spelling, to its index into `zones`.
    private let zoneIndex: [String: Int]

    /// Reads and decodes the bundled file. Never on the main thread.
    static func load() throws -> EarthCities {
        try EarthCities(data: WorldMapBinaryReader.bundledData(resourcePath, bytes: magic.count...maximumBytes))
    }

    init(data: Data) throws {
        let invalid = WorldMapResourceError.invalidData
        guard (Self.magic.count...Self.maximumBytes).contains(data.count), data.prefix(Self.magic.count) == Self.magic else { throw invalid }
        var reader = WorldMapBinaryReader(data: data, offset: Self.magic.count, failure: invalid)
        func text() throws -> String {
            let value = try reader.string(length: Int(try reader.byte()), maximum: Self.maximumText)
            guard value.allSatisfy(\.isASCII) else { throw invalid }
            return value
        }
        func point() throws -> (Double, Double) {
            let latitude = Double(try reader.float32()), longitude = Double(try reader.float32())
            guard latitude.isFinite, longitude.isFinite, abs(latitude) <= MapOperationRules.Earth.poleLatitude,
                  abs(longitude) <= MapOperationRules.Earth.halfTurn else { throw invalid }
            return (latitude, longitude)
        }
        var cities: [City] = []
        for _ in 0..<Int(try reader.uint16()) {
            let id = try text(), zone = try text(), (latitude, longitude) = try point()
            cities.append(City(id: id, zone: zone, latitude: latitude, longitude: longitude))
        }
        var zones: [Zone] = []
        for _ in 0..<Int(try reader.uint16()) {
            let id = try text(), (latitude, longitude) = try point(), city = Int(try reader.uint16())
            guard city <= cities.count else { throw invalid }
            zones.append(Zone(id: id, latitude: latitude, longitude: longitude, city: city == 0 ? nil : city - 1))
        }
        var zoneIndex: [String: Int] = [:]
        for (index, zone) in zones.enumerated() where zoneIndex.updateValue(index, forKey: zone.id) != nil { throw invalid }
        for _ in 0..<Int(try reader.uint16()) {
            let spelling = try text(), index = Int(try reader.uint16())
            guard index < zones.count, zoneIndex.updateValue(index, forKey: spelling) == nil else { throw invalid }
        }
        var cityIndex: [String: Int] = [:]
        for (index, city) in cities.enumerated() where cityIndex.updateValue(index, forKey: city.id) != nil { throw invalid }
        guard !cities.isEmpty, reader.offset == data.count else { throw invalid }
        self.cities = cities; self.zones = zones; self.cityIndex = cityIndex; self.zoneIndex = zoneIndex
    }

    func city(id: String) -> City? { cityIndex[id].map { cities[$0] } }

    /// A zone by its ID or another spelling of it; nil when the file does not know it.
    func zone(named id: String) -> Zone? { zoneIndex[id].map { zones[$0] } }

    /// The listed city a zone stands for (Beijing for `Asia/Shanghai` or `Asia/Chongqing`).
    func city(inZone id: String) -> City? { zone(named: id)?.city.map { cities[$0] } }
}

/// The clock cities' names in the app's five languages, by the ids of
/// `EarthCities.bin` (the core suite checks every id is named), in the UI's
/// language or in `language`. Their callers put them in capitals, as the
/// demo shows them (`EarthClockRow.title`, the ADD CLOCK menu).
enum EarthCityNames {
    static func name(_ id: String, language: AppLanguage? = nil) -> String? {
        switch id {
        case "pago-pago": return L10n.text("Pago Pago", "帕果帕果", language: language)
        case "honolulu": return L10n.text("Honolulu", "檀香山", language: language)
        case "taiohae": return L10n.text("Taiohae", "泰奥哈埃", language: language)
        case "rikitea": return L10n.text("Rikitea", "里基泰阿", language: language)
        case "anchorage": return L10n.text("Anchorage", "安克雷奇", language: language)
        case "los-angeles": return L10n.text("Los Angeles", "洛杉矶", language: language)
        case "vancouver": return L10n.text("Vancouver", "温哥华", language: language)
        case "denver": return L10n.text("Denver", "丹佛", language: language)
        case "chicago": return L10n.text("Chicago", "芝加哥", language: language)
        case "mexico-city": return L10n.text("Mexico City", "墨西哥城", language: language)
        case "new-york": return L10n.text("New York", "纽约", language: language)
        case "toronto": return L10n.text("Toronto", "多伦多", language: language)
        case "bogota": return L10n.text("Bogotá", "波哥大", language: language)
        case "lima": return L10n.text("Lima", "利马", language: language)
        case "caracas": return L10n.text("Caracas", "加拉加斯", language: language)
        case "santiago": return L10n.text("Santiago", "圣地亚哥", language: language)
        case "st-johns": return L10n.text("St. John's", "圣约翰斯", language: language)
        case "sao-paulo": return L10n.text("São Paulo", "圣保罗", language: language)
        case "buenos-aires": return L10n.text("Buenos Aires", "布宜诺斯艾利斯", language: language)
        case "nuuk": return L10n.text("Nuuk", "努克", language: language)
        case "fernando-de-noronha": return L10n.text("Fernando de Noronha", "费尔南多迪诺罗尼亚", language: language)
        case "praia": return L10n.text("Praia", "普拉亚", language: language)
        case "london": return L10n.text("London", "伦敦", language: language)
        case "lisbon": return L10n.text("Lisbon", "里斯本", language: language)
        case "reykjavik": return L10n.text("Reykjavík", "雷克雅未克", language: language)
        case "paris": return L10n.text("Paris", "巴黎", language: language)
        case "berlin": return L10n.text("Berlin", "柏林", language: language)
        case "madrid": return L10n.text("Madrid", "马德里", language: language)
        case "rome": return L10n.text("Rome", "罗马", language: language)
        case "lagos": return L10n.text("Lagos", "拉各斯", language: language)
        case "cairo": return L10n.text("Cairo", "开罗", language: language)
        case "athens": return L10n.text("Athens", "雅典", language: language)
        case "kyiv": return L10n.text("Kyiv", "基辅", language: language)
        case "johannesburg": return L10n.text("Johannesburg", "约翰内斯堡", language: language)
        case "moscow": return L10n.text("Moscow", "莫斯科", language: language)
        case "istanbul": return L10n.text("Istanbul", "伊斯坦布尔", language: language)
        case "riyadh": return L10n.text("Riyadh", "利雅得", language: language)
        case "nairobi": return L10n.text("Nairobi", "内罗毕", language: language)
        case "tehran": return L10n.text("Tehran", "德黑兰", language: language)
        case "dubai": return L10n.text("Dubai", "迪拜", language: language)
        case "kabul": return L10n.text("Kabul", "喀布尔", language: language)
        case "karachi": return L10n.text("Karachi", "卡拉奇", language: language)
        case "new-delhi": return L10n.text("New Delhi", "新德里", language: language)
        case "mumbai": return L10n.text("Mumbai", "孟买", language: language)
        case "colombo": return L10n.text("Colombo", "科伦坡", language: language)
        case "kathmandu": return L10n.text("Kathmandu", "加德满都", language: language)
        case "dhaka": return L10n.text("Dhaka", "达卡", language: language)
        case "yangon": return L10n.text("Yangon", "仰光", language: language)
        case "bangkok": return L10n.text("Bangkok", "曼谷", language: language)
        case "jakarta": return L10n.text("Jakarta", "雅加达", language: language)
        case "ho-chi-minh-city": return L10n.text("Ho Chi Minh City", "胡志明市", language: language)
        case "beijing": return L10n.text("Beijing", "北京", language: language)
        case "shanghai": return L10n.text("Shanghai", "上海", language: language)
        case "hong-kong": return L10n.text("Hong Kong", "香港", language: language)
        case "taipei": return L10n.text("Taipei", "台北", language: language)
        case "singapore": return L10n.text("Singapore", "新加坡", language: language)
        case "manila": return L10n.text("Manila", "马尼拉", language: language)
        case "perth": return L10n.text("Perth", "珀斯", language: language)
        case "eucla": return L10n.text("Eucla", "尤克拉", language: language)
        case "tokyo": return L10n.text("Tokyo", "东京", language: language)
        case "seoul": return L10n.text("Seoul", "首尔", language: language)
        case "darwin": return L10n.text("Darwin", "达尔文", language: language)
        case "adelaide": return L10n.text("Adelaide", "阿德莱德", language: language)
        case "brisbane": return L10n.text("Brisbane", "布里斯班", language: language)
        case "sydney": return L10n.text("Sydney", "悉尼", language: language)
        case "lord-howe-island": return L10n.text("Lord Howe Island", "豪勋爵岛", language: language)
        case "noumea": return L10n.text("Nouméa", "努美阿", language: language)
        case "auckland": return L10n.text("Auckland", "奥克兰", language: language)
        case "suva": return L10n.text("Suva", "苏瓦", language: language)
        case "waitangi": return L10n.text("Waitangi", "怀唐伊", language: language)
        case "nukualofa": return L10n.text("Nuku'alofa", "努库阿洛法", language: language)
        case "apia": return L10n.text("Apia", "阿皮亚", language: language)
        case "kiritimati": return L10n.text("Kiritimati", "基里蒂马蒂", language: language)
        default: return nil
        }
    }
}
