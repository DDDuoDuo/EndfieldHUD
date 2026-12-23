#pragma once
#include "core/localization.hpp"

namespace endfield::modules {
// TerraNames.sector. A sector ID is persisted, its display name always
// follows the current language, including in earlier timer events.
inline std::string operationSectorName(std::string_view id,core::Language language) {
    const auto text=[language](std::string_view en,std::string_view zh) {
        return core::localized(en,zh,language);
    };
    if (id == "victoria") return text("Victoria", "维多利亚");
    if (id == "laterano") return text("Laterano", "拉特兰");
    if (id == "kazdel") return text("Kazdel", "卡兹戴尔");
    if (id == "siracusa") return text("Siracusa", "叙拉古");
    if (id == "leithanien") return text("Leithanien", "莱塔尼亚");
    if (id == "kazimierz") return text("Kazimierz", "卡西米尔");
    if (id == "ursus") return text("Ursus", "乌萨斯");
    if (id == "yan") return text("Yan", "炎国");
    if (id == "higashi") return text("Higashi", "东国");
    if (id == "sami") return text("Sami", "萨米");
    if (id == "columbia") return text("Columbia", "哥伦比亚");
    if (id == "bolivar") return text("Bolívar", "玻利瓦尔");
    if (id == "kjerag") return text("Kjerag", "谢拉格");
    if (id == "minos") return text("Minos", "米诺斯");
    if (id == "siesta") return text("Siesta", "汐斯塔");
    if (id == "sargon") return text("Sargon", "萨尔贡");
    if (id == "iberia") return text("Iberia", "伊比利亚");
    if (id == "rim") return text("Rim Billiton", "雷姆必拓");
    if (id == "aegir") return text("Aegir", "阿戈尔");
    return std::string(id);
}
} // namespace endfield::modules
