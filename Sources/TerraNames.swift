import Foundation

/// Display names of the Terra map's sectors, cities and geography, by the IDs
/// in `Terra.bin`, through the app's catalog in its five languages. Every ID
/// the bundled data holds is named here (the core suite checks it), so the
/// map shows no unnamed label.
enum TerraNames {
    static func sector(_ id: String) -> String? {
        switch id {
        case "victoria": return L10n.text("Victoria", "维多利亚")
        case "laterano": return L10n.text("Laterano", "拉特兰")
        case "kazdel": return L10n.text("Kazdel", "卡兹戴尔")
        case "siracusa": return L10n.text("Siracusa", "叙拉古")
        case "leithanien": return L10n.text("Leithanien", "莱塔尼亚")
        case "kazimierz": return L10n.text("Kazimierz", "卡西米尔")
        case "ursus": return L10n.text("Ursus", "乌萨斯")
        case "yan": return L10n.text("Yan", "炎国")
        case "higashi": return L10n.text("Higashi", "东国")
        case "sami": return L10n.text("Sami", "萨米")
        case "columbia": return L10n.text("Columbia", "哥伦比亚")
        case "bolivar": return L10n.text("Bolívar", "玻利瓦尔")
        case "kjerag": return L10n.text("Kjerag", "谢拉格")
        case "minos": return L10n.text("Minos", "米诺斯")
        case "siesta": return L10n.text("Siesta", "汐斯塔")
        case "sargon": return L10n.text("Sargon", "萨尔贡")
        case "iberia": return L10n.text("Iberia", "伊比利亚")
        case "rim": return L10n.text("Rim Billiton", "雷姆必拓")
        case "aegir": return L10n.text("Aegir", "阿戈尔")
        default: return nil
        }
    }

    static func city(_ id: String) -> String? {
        switch id {
        case "lungmen": return L10n.text("Lungmen", "龙门")
        case "tara": return L10n.text("Tara", "塔拉")
        default: return nil
        }
    }

    static func place(_ id: String) -> String? {
        switch id {
        case "icefield": return L10n.text("Infy Icefield", "因菲冰原")
        case "foehn": return L10n.text("Foehn Hotlands", "焚风热土")
        case "clariside": return L10n.text("Sea of Clariside", "克拉利赛德海")
        case "unknown": return L10n.text("Unknown Area", "未知区域")
        default: return nil
        }
    }

    /// The tag under a sector's name: `VIC_SECTOR`, or `AEG_UNDERSEA` for the sea.
    static func tag(_ sector: TerraSector) -> String { sector.code + (sector.kind == .sea ? "_UNDERSEA" : "_SECTOR") }
    /// The tag under a city's name: its nation's code with `_CITY`.
    static func cityTag(_ sector: TerraSector) -> String { sector.code + "_CITY" }
}
