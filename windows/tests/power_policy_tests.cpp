// Source: windows/tools/charge_indicator_reference.sh (unchanged DisplayPolicy,
// OverlayGeometry, AppConfiguration.normalized, SystemEventRecorder battery
// section, DeviceBatteryProvider, BatteryCapacityReading and the AppDelegate
// battery bodies against an inert overlay stand-in). Synthetic values only.
#include "modules/charge_overlay.hpp"
#include "modules/power_policy.hpp"
#include <cmath>
#include <fstream>
#include <functional>
#include <iostream>
#include <map>
#include <sstream>

using namespace endfield;
using namespace endfield::modules;
using ehud::data::Json;

namespace {
unsigned checks{};
void check(bool value, const std::string& message) {
    ++checks;
    if (!value) throw std::runtime_error(message);
}
void near(double actual, double expected, double tolerance, const std::string& message) {
    check(std::abs(actual - expected) <= tolerance, message + " (actual " + std::to_string(actual) + ", source " + std::to_string(expected) + ")");
}
double number(const Json& value) {
    if (value.isString()) {
        const auto s = value.string();
        return s == "nan" ? NAN : s == "inf" ? INFINITY : s == "-inf" ? -INFINITY : std::stod(s);
    }
    return value.number();
}
BatteryReading battery(const Json& d) {
    BatteryReading r;
    if (!d["percentage"].isNull()) r.percentage = static_cast<unsigned>(d["percentage"].number());
    r.pluggedIn = d["pluggedIn"].boolean(); r.charging = d["charging"].boolean();
    r.fullyCharged = d["fullyCharged"].boolean(); r.present = d["hasBattery"].boolean();
    if (!d["capacity"].isNull())
        r.capacity = BatteryReading::Capacity{static_cast<unsigned>(d["capacity"]["current"].number()),
                                              static_cast<unsigned>(d["capacity"]["maximum"].number()), d["capacity"]["unit"].string()};
    return r;
}
// The delegate rows pin Mac v1.2.0's AppDelegate.updateMenu; 1.3.0 changed
// only its texts (SHELL-84, AppDelegate.swift:589-596): " · " -> " — " and the
// no-battery row. Applied to the expected strings, nothing else differs.
std::string macMenu130(std::string text) {
    for (const auto& [from, to] : {std::pair<std::string_view, std::string_view>{"No internal battery · Preview available", "No internal battery — preview available"},
                                   {"无内置电池 · 可预览效果", "无内置电池，可预览效果"}, {" · ", " — "}})
        for (std::size_t at = text.find(from); at != std::string::npos; at = text.find(from, at + to.size())) text.replace(at, from.size(), to);
    return text;
}
std::string describe(const BatteryReading& s) {
    return "p=" + (s.percentage ? std::to_string(*s.percentage) : std::string("nil")) + ",b=" + (s.present ? "1" : "0") +
           ",a=" + (s.pluggedIn ? "1" : "0") + ",c=" + (s.charging ? "1" : "0") + ",f=" + (s.fullyCharged ? "1" : "0");
}
std::string decimal(double value) {
    // Swift "\(Double)" for the fixture's 0.0 / 3.0 durations.
    std::ostringstream out;
    out << value;
    auto text = out.str();
    if (text.find('.') == std::string::npos) text += ".0";
    return text;
}

struct Fixture {
    Json root;
    std::map<std::string, BatteryReading> snapshots;
    explicit Fixture(Json value) : root(std::move(value)) {
        for (const auto& row : root["snapshots"].array()) snapshots[row["name"].string()] = battery(row);
        check(snapshots.size() == 7, "Seven named source snapshots");
    }
    const BatteryReading& snapshot(const std::string& name) const { return snapshots.at(name); }
};

void policy(const Fixture& f) {
    unsigned compared{};
    for (const auto& row : f.root["policy"].array()) {
        std::optional<BatteryReading> previous;
        if (row["previous"].string() != "nil") previous = f.snapshot(row["previous"].string());
        // Mac 1.3.0 DisplayMode.never hides every case; Windows' presenter hides before the policy (neverMode).
        const auto action = row["mode"].string() == "never" ? ChargeDisplayAction::hide
            : chargeDisplayAction(f.snapshot(row["snapshot"].string()), previous, row["mode"].string() == "always", ChargeMetric::battery);
        check(chargeDisplayActionKey(action) == row["action"].string(),
              "DisplayPolicy " + row["mode"].string() + " " + row["previous"].string() + " -> " + row["snapshot"].string());
        ++compared;
    }
    check(compared == 3 * 7 * 8, "All source display-policy cases compared (always, power changes, never)");
    // Mac a5e8ddf0: DisplayPolicy reading dimension across all six metrics.
    // While no battery reading is in, Always shows for non-Battery readings and
    // hides for Battery; Power changes still needs a current battery reading.
    constexpr std::array allMetrics{ChargeMetric::battery, ChargeMetric::ram, ChargeMetric::cpu, ChargeMetric::network, ChargeMetric::disk, ChargeMetric::gpu};
    const BatteryReading absent;
    const auto& battery = f.snapshot("battery19");
    const auto& plugged = f.snapshot("connected49");
    for (const auto metric : allMetrics) {
        const auto expectedAlwaysNoBattery = chargeMetricRequiresTelemetry(metric) ? ChargeDisplayAction::showPersistent : ChargeDisplayAction::hide;
        for (const std::optional<BatteryReading>& prev : std::array<std::optional<BatteryReading>, 3>{std::nullopt, absent, battery}) {
            check(chargeDisplayAction(absent, prev, true, metric) == expectedAlwaysNoBattery,
                  "Always without a battery shows non-Battery readings and hides Battery");
            check(chargeDisplayAction(absent, prev, false, metric) == ChargeDisplayAction::hide,
                  "Power changes without a battery always hides regardless of reading");
            check(chargeDisplayAction(battery, prev, true, metric) == ChargeDisplayAction::showPersistent,
                  "Always with a battery shows every reading");
        }
        check(chargeDisplayAction(plugged, battery, false, metric) == ChargeDisplayAction::showTransient &&
              chargeDisplayAction(battery, battery, false, metric) == ChargeDisplayAction::keepCurrent &&
              chargeDisplayAction(battery, std::nullopt, false, metric) == ChargeDisplayAction::hide,
              "Power changes with a battery is unchanged for every reading");
    }
}

// The fixture is in source bottom-left desktop points. y' = -y maps it to the
// Windows y-down virtual desktop; at one pixel per point the values are exact.
core::Rect flipped(const std::vector<double>& r) { return {r[0], -(r[1] + r[3]), r[2], r[3]}; }
std::vector<double> numbers(const Json& value) {
    std::vector<double> out;
    for (const auto& item : value.array()) out.push_back(number(item));
    return out;
}
void geometry(const Fixture& f) {
    unsigned clamps{}, anchors{}, normalized{};
    for (const auto& row : f.root["geometry"].array()) {
        const auto kind = row["kind"].string();
        const auto screen = flipped(numbers(row["screen"]));
        const auto expected = numbers(kind == "normalize" ? row["position"] : row["anchor"]);
        const auto label = kind + " " + row["screen"].encode();
        if (kind == "clamp") {
            const auto p = numbers(row["point"]);
            const auto a = chargeClampedAnchor({p[0], -p[1]}, screen, number(row["scale"]), row["editing"].boolean(), 1);
            near(a.x, expected[0], 1e-9, label + " clamped x");
            near(-a.y, expected[1], 1e-9, label + " clamped y");
            ++clamps;
        } else if (kind == "anchor") {
            ChargeAlertSettings settings;
            settings.customPlacement = row["placement"].string() == "custom";
            const auto position = numbers(row["position"]);
            settings.customX = position[0]; settings.customY = position[1];
            settings.customScreenID = 7;
            settings.scale = number(row["scale"]);
            const auto a = chargeAnchor(settings, screen, row["editing"].boolean(), 1);
            near(a.x, expected[0], 1e-9, label + " anchor x");
            near(-a.y, expected[1], 1e-9, label + " anchor y");
            ++anchors;
        } else {
            const auto p = numbers(row["point"]);
            const auto position = chargeNormalizedPosition({p[0], -p[1]}, ChargeWorkArea{9, screen, 1});
            near(position.x, expected[0], 1e-12, label + " normalized x");
            near(position.y, expected[1], 1e-12, label + " normalized y");
            check(row["screenID"].isNull() ? !position.screenID : position.screenID == 9u, label + " screen identity");
            ++normalized;
        }
    }
    check(clamps == 336 && anchors == 240 && normalized == 15, "All source geometry cases compared");
    // Pixel density: Mac point margins scale by the monitor's pixels per point.
    const core::Rect work{0, 0, 2880, 1800};
    const auto top = chargeAnchor(ChargeAlertSettings{}, work, false, 2);
    check(top.x == 1440 && top.y == 60, "Top-center anchor at 200% keeps 30-point margin");
    const auto layout = chargePanelLayout({1440, 60}, 1, ChargeIndicatorMetrics::classicBarWidth, work, 2);
    check(layout.window == layout.indicator && layout.indicator.width == 600 && layout.indicator.height == 168 &&
          layout.indicator.x == 1140 && layout.indicator.y == -24 && !layout.strip, "The classic bar's canvas is centred on the anchor");
    // A full-length bar: its canvas adds the shadow margins past both edges;
    // the panel is cut at the display's sides, the bar keeps its place.
    const double full = chargeBarWidth(1, work, 1, 2);
    const auto wide = chargePanelLayout({1440, 60}, 1, full, work, 2);
    check(full == 1440 && wide.indicator.width == (1440 + 36) * 2 && wide.indicator.x == -36 && wide.window.x == 0 && wide.window.width == 2880 &&
          wide.window.height == 168, "A full-length bar's panel is cut at the display's sides");
    const core::Rect strip{1000, 200, 300, 80};
    const auto both = chargePanelLayout({1440, 60}, 1, ChargeIndicatorMetrics::classicBarWidth, work, 2, strip);
    check(both.strip == strip && both.window.x == 1000 && both.window.y == -24 && both.window.width == 740 && both.window.height == 304,
          "While editing the panel holds the bar's canvas and the strip");
}

// OverlayGeometry at 1.3.1: the bar's Length, its canvas, the clamp by the
// bar's own width and the bar editor (source bottom-left points, flipped).
std::optional<double> optionalNumber(const Json& value) {
    if (value.isNull()) return std::nullopt;
    return number(value);
}
void barGeometry(const Fixture& f) {
    const auto& bar = f.root["bar"];
    check(number(bar["classicBarWidth"]) == ChargeIndicatorMetrics::classicBarWidth && number(bar["minimumBarWidth"]) == ChargeIndicatorMetrics::minimumBarWidth &&
          number(bar["barMargin"]) == ChargeIndicatorMetrics::barMargin && numbers(bar["scaleRange"]) == std::vector<double>{ChargeIndicatorMetrics::minimumScale, ChargeIndicatorMetrics::maximumScale} &&
          number(bar["editorStripScale"]) == chargeEditorStripScale, "Bar constants: 264, 200, 18, Size 65 to 160 %, strip at 70 %");
    std::map<std::string, unsigned> compared;
    for (const auto& row : bar["rows"].array()) {
        const auto kind = row["kind"].string();
        const auto label = kind + " " + row.encode().substr(0, 160);
        auto settings = [&] {
            ChargeAlertSettings s;
            s.scale = number(row["scale"]);
            s.length = optionalNumber(row["length"]);
            if (row.contains("placement")) {
                s.customPlacement = row["placement"].string() == "custom";
                const auto position = numbers(row["position"]);
                s.customX = position[0]; s.customY = position[1];
                s.customScreenID = 7;
            }
            return s;
        };
        if (kind == "width") {
            const auto screen = flipped(numbers(row["screen"]));
            const auto s = settings();
            const double width = chargeBarWidth(s.length, screen, s.scale, 1);
            near(width, number(row["barWidth"]), 1e-9, label + " bar width");
            near(ChargeIndicatorMetrics::canvasWidthFor(width), number(row["canvasWidth"]), 1e-9, label + " canvas width");
            const auto range = chargeLengthRange(screen, s.scale, 1);
            const auto expected = numbers(row["lengthRange"]);
            near(range.minimum, expected[0], 1e-12, label + " length range minimum");
            near(range.maximum, expected[1], 0, label + " length range maximum");
            near(chargeLength(s, screen, 1), number(row["lengthOf"]), 1e-12, label + " length of the bar");
            const auto normalized = s.normalized().length;
            check(normalized.has_value() == !row["normalizedLength"].isNull() && (!normalized || *normalized == number(row["normalizedLength"])),
                  label + " normalized length");
        } else if (kind == "clamp") {
            const auto screen = flipped(numbers(row["screen"]));
            const auto p = numbers(row["point"]);
            const auto a = chargeClampedAnchor({p[0], -p[1]}, settings(), screen, row["editing"].boolean(), 1);
            const auto expected = numbers(row["anchor"]);
            near(a.x, expected[0], 1e-9, label + " clamped x");
            near(-a.y, expected[1], 1e-9, label + " clamped y");
        } else if (kind == "editorAnchor") {
            const auto screen = flipped(numbers(row["screen"]));
            const auto draft = numbers(row["draft"]);
            const auto a = chargeEditorAnchor({draft[0], -draft[1]}, row["moved"].boolean(), settings(), screen, 1);
            const auto expected = numbers(row["anchor"]), reach = numbers(row["reach"]);
            near(a.x, expected[0], 1e-9, label + " editor anchor x");
            near(-a.y, expected[1], 1e-9, label + " editor anchor y");
            const auto mine = chargeEditorReach(a, screen, 1);
            near(-mine.maximum, reach[0], 1e-9, label + " editor reach low");
            near(-mine.minimum, reach[1], 1e-9, label + " editor reach high");
        } else if (kind == "reach") {
            const auto screen = flipped(numbers(row["screen"]));
            const auto p = numbers(row["anchor"]);
            const auto mine = chargeEditorReach({p[0], -p[1]}, screen, 1);
            const auto reach = numbers(row["reach"]);
            near(-mine.maximum, reach[0], 1e-9, label + " reach low");
            near(-mine.minimum, reach[1], 1e-9, label + " reach high");
        } else if (kind == "panel") {
            const auto frame = chargePanelFrame(flipped(numbers(row["bar"])), flipped(numbers(row["screen"])));
            const auto expected = flipped(numbers(row["frame"]));
            check(frame == expected, label + " panel frame");
        } else if (kind == "draftLength") {
            const auto draft = chargeDraftLength(number(row["reported"]), optionalNumber(row["shown"]));
            check(draft.has_value() == !row["draft"].isNull() && (!draft || std::abs(*draft - number(row["draft"])) < 1e-15), label + " draft length");
        } else if (kind == "stripSize") {
            const auto size = numbers(row["size"]), room = numbers(row["room"]);
            const auto mine = chargeEditorStripSize({size[0], size[1]}, 1);
            near(mine.width, room[0], 1e-9, label + " strip room width");
            near(mine.height, room[1], 1e-9, label + " strip room height");
        } else check(false, "Unknown bar geometry row " + kind);
        ++compared[kind];
    }
    check(compared["width"] == 5 * 11 * 7 && compared["clamp"] == 4 * 6 * 3 * 3 * 2 && compared["editorAnchor"] == 4 * 2 * 3 * 3 * 2 * 2 &&
          compared["reach"] == 12 && compared["panel"] == 4 && compared["draftLength"] == 4 && compared["stripSize"] == 2,
          "Every source bar geometry case compared");
    // Pixel density: the bar's points scale by the monitor's pixels per point.
    const core::Rect work{0, 0, 2880, 1800};
    check(chargeBarWidth(0.5, work, 1, 2) == 720 && chargeBarWidth(0.05, work, 1.6, 2) == 200 && chargeBarWidth(std::nullopt, work, 1, 2) == 264,
          "Length is a share of the display in points (200-point minimum, classic without a length)");
    const auto range = chargeLengthRange(work, 1.6, 2);
    check(std::abs(range.minimum - 200 * 1.6 / 1440) < 1e-12 && range.maximum == 1, "The 200-point minimum at Size 160 % is 320 screen points");
    const auto room = chargeEditorStripSize({554, 112}, 2);
    check(std::abs(room.width - 554 * 0.7 * 2) < 1e-9 && std::abs(room.height - 120 * 0.7 * 2) < 1e-9, "The 0.7 strip and its bubble room in pixels");
    const auto stripFrame = chargeEditorStripFrame({1440, 60}, 1, 264, room, work, 2);
    // The reach covers the anchor the largest Size's 30-point margin clamps to (96 px).
    check(std::abs(stripFrame.y - (96 + 19 * 1.6 * 2 + 20)) < 1e-9 && std::abs(stripFrame.x - (1440 - room.width / 2)) < 1e-9,
          "The strip sits 10 points below the reach of the largest Size, centred on the bar");
    const auto low = chargeEditorStripFrame({1440, 1760}, 1, 264, room, work, 2);
    check(std::abs(low.y + low.height - (1704 - 19 * 1.6 * 2 - 20)) < 1e-9, "Near the bottom edge the strip flips above the bar");
}

void normalization(const Fixture& f) {
    for (const auto& row : f.root["normalization"].array()) {
        ChargeAlertSettings settings;
        settings.displayDuration = number(row["duration"]);
        settings.scale = number(row["scale"]);
        settings.accentHex = row["accent"].string();
        settings.customX = settings.scale; settings.customY = -settings.scale;
        const auto n = settings.normalized();
        const auto label = "normalization " + row["accent"].string();
        near(n.displayDuration, number(row["normalizedDuration"]), 0, label + " duration");
        near(n.scale, number(row["normalizedScale"]), 0, label + " scale");
        check(n.accentHex == row["normalizedAccent"].string(), label + " accent");
        const auto position = numbers(row["position"]);
        near(n.customX, position[0], 0, label + " position x");
        near(n.customY, position[1], 0, label + " position y");
        const auto rgb = numbers(row["accentRGB"]);
        const auto accent = n.accent();
        for (std::size_t i = 0; i < 3; ++i) near(accent[i], rgb[i], 1e-12, label + " accent color");
    }
    // Persisted-settings reader: tolerant decoding with source fallbacks.
    Json fields = Json::Object{{"displayMode", "always"}, {"displayDuration", 120}, {"accentHex", "#3fa9f5"}, {"theme", "light"},
                               {"scale", 0.1}, {"placement", "custom"}, {"customScreenID", 42}, {"customPositionX", 2},
                               {"customPositionY", 0.25}, {"alertMetric", "network"}, {"batteryAlertsEnabled", false},
                               {"devicePopupEnabled", false}, {"reduceMotion", true}, {"lowPowerVisualMode", true}, {"chargeBarLength", 1.5}};
    const auto s = ChargeAlertSettings::fromSettings(fields);
    check(s.length == 1.0 && !ChargeAlertSettings::fromSettings(Json::Object{}).length &&
          !ChargeAlertSettings::fromSettings(Json::Object{{"chargeBarLength", 0}}).length &&
          !ChargeAlertSettings::fromSettings(Json::Object{{"chargeBarLength", "long"}}).length &&
          ChargeAlertSettings::fromSettings(Json::Object{{"chargeBarLength", 0.37}}).length == 0.37, "chargeBarLength: absent is classic, else normalized");
    check(s.alwaysMode && s.displayDuration == 60 && s.accentHex == "3FA9F5" && s.theme == ChargeTheme::light && s.scale == 0.65 &&
          s.customPlacement && s.customScreenID == 42u && s.customX == 1 && s.customY == 0.25 && s.metric == ChargeMetric::network &&
          !s.alertsEnabled && !s.devicePopupEnabled && s.reduceMotion && s.lowPowerVisualMode, "Saved alert settings round trip");
    // "tpu": a metric this build does not know (another build's).
    Json invalid = Json::Object{{"displayMode", 3}, {"alertMetric", "tpu"}, {"customScreenID", -1}, {"scale", "large"}};
    const auto d = ChargeAlertSettings::fromSettings(invalid);
    check(!d.alwaysMode && !d.neverMode && d.metric == ChargeMetric::battery && !d.customScreenID && d.scale == 1 && d.alertsEnabled &&
          d.devicePopupEnabled, "Invalid saved alert settings fall back like the source decoder");
    // Windows additions: displayMode "never" (Don't display) and alertMetric "gpu".
    const auto windows = ChargeAlertSettings::fromSettings(Json::Object{{"displayMode", "never"}, {"alertMetric", "gpu"}});
    check(windows.neverMode && !windows.alwaysMode && windows.metric == ChargeMetric::gpu, "Don't display and the GPU reading are read back");
    for (const auto* mode : {"whenChargingStarts", "sometimes", "Never", ""}) {
        const auto other = ChargeAlertSettings::fromSettings(Json::Object{{"displayMode", mode}});
        check(!other.neverMode && !other.alwaysMode, std::string("displayMode \"") + mode + "\" reads as Power changes");
    }
    check(!ChargeAlertSettings::fromSettings(Json::Object{{"displayMode", "always"}}).neverMode &&
          !ChargeAlertSettings::fromSettings(Json::Object{}).neverMode, "Always and an absent method never mean Don't display");
    check(chargeDisplayModePowerChanges == "whenChargingStarts" && chargeDisplayModeAlways == "always" && chargeDisplayModeNever == "never",
          "Saved display method values (the Mac's raw values plus never)");
    ChargeAlertSettings both;
    both.alwaysMode = both.neverMode = true;
    check(both.normalized().alwaysMode && !both.normalized().neverMode, "A programmatic conflict keeps always mode");
}

void recorder(const Fixture& f) {
    PowerEventRecorder recorder;
    unsigned events{};
    for (const auto& row : f.root["recorder"].array()) {
        const auto actual = recorder.receive(f.snapshot(row["snapshot"].string()));
        const auto& expected = row["events"].array();
        check(actual.size() == expected.size(), "Recorder events for " + row["snapshot"].string());
        for (std::size_t i = 0; i < actual.size(); ++i) {
            const auto kind = actual[i].kind == EventKind::powerConnected ? "powerConnected"
                            : actual[i].kind == EventKind::powerDisconnected ? "powerDisconnected" : "batteryStateChanged";
            check(kind == expected[i]["kind"].string(), "Recorder kind for " + row["snapshot"].string());
            EventMetadata metadata;
            for (const auto& [key, value] : expected[i]["metadata"].object()) metadata.emplace(key, value.string());
            check(actual[i].metadata == metadata, "Allowlisted recorder metadata for " + row["snapshot"].string());
            ++events;
        }
    }
    check(events >= 8, "Source recorder transitions compared");
}

void devices(const Fixture& f) {
    static_assert(accessoryBatteryCapability == AccessoryBatteryCapability::notProvided);
    for (const auto& row : f.root["devices"].array()) {
        const auto actual = deviceBatteryReadings(f.snapshot(row["snapshot"].string()), core::Language::english);
        const auto& expected = row["readings"].array();
        check(actual.size() == 1 && expected.size() == 1, "One host reading, no invented accessories");
        const auto& e = expected[0];
        const auto availability = actual[0].availability == DeviceBatteryAvailability::available ? "available"
                                : actual[0].availability == DeviceBatteryAvailability::unavailable ? "unavailable" : "noBattery";
        check(actual[0].id == e["id"].string() && actual[0].host && e["kind"].string() == "mac" && availability == e["availability"].string(),
              "Device reading " + row["snapshot"].string());
        check(e["percentage"].isNull() ? !actual[0].percentage : actual[0].percentage == static_cast<unsigned>(e["percentage"].number()),
              "Device percentage " + row["snapshot"].string());
        // The source label is "This Mac"; Windows names the same host row neutrally.
        check(e["name"].string() == "This Mac" && actual[0].name == "This PC", "Neutral Windows host label");
    }
    BatteryReading invalid; invalid.present = true; invalid.percentage = 101;
    check(deviceBatteryReadings(invalid, core::Language::english)[0].availability == DeviceBatteryAvailability::unavailable,
          "Out-of-range percentage stays unavailable");
    for (auto language : {core::Language::simplifiedChinese, core::Language::traditionalChinese, core::Language::japanese, core::Language::korean})
        check(!deviceHostName(language).empty() && deviceHostName(language) != "This PC", "Localized host label");
}

void capacities(const Fixture& f) {
    unsigned compared{};
    for (const auto& row : f.root["capacities"].array()) {
        const auto& p = row["properties"];
        auto value = [&](const char* key) -> std::optional<double> {
            if (!p.contains(key)) return std::nullopt;
            const auto text = p[key].string();
            if (text == "true" || text == "false") return std::nullopt; // CFBoolean is not a capacity
            return std::stod(text);
        };
        std::optional<unsigned> percentage;
        if (!row["percentage"].isNull()) {
            const double v = row["percentage"].number();
            if (v >= 0) percentage = static_cast<unsigned>(v);
        }
        // BatteryCapacityReading.fromRegistry: raw pair, legacy pair, explicit percent.
        auto result = batteryCapacityPair(value("AppleRawCurrentCapacity"), value("AppleRawMaxCapacity"), "mAh");
        if (!result) result = batteryCapacityPair(value("CurrentCapacity"), value("MaxCapacity"), "mAh");
        if (!result) result = batteryCapacityPercent(percentage);
        const auto label = "capacity " + p.encode() + " " + row["percentage"].encode();
        if (row["result"].isNull()) check(!result, label + " stays unavailable");
        else {
            check(result.has_value(), label + " exists");
            check(result->current == static_cast<unsigned>(row["result"]["current"].number()) &&
                  result->maximum == static_cast<unsigned>(row["result"]["maximum"].number()) && result->unit == row["result"]["unit"].string(),
                  label + " pair");
        }
        ++compared;
    }
    check(compared == 55, "All source capacity rules compared");
    check(batteryCapacityPair(41'500, 52'000, "mWh") == BatteryReading::Capacity{41'500, 52'000, "mWh"} &&
          !batteryCapacityPair(52'001, 52'000, "mWh") && !batteryCapacityPair(1, 0xFFFFFFFFu, "mWh"),
          "Windows mWh pairs follow the same rules; unknown sentinels are rejected");
}

// AppDelegate battery bodies: the same inert overlay stand-in the oracle used.
class RecordingPresenter final : public ChargeAlertPresenter {
public:
    std::vector<std::string> log;
    bool isVisible{}, isPersistent{}, isEditing{}, isSystem{}, isProjection{};
    bool visible() const override { return isVisible; }
    bool persistent() const override { return isPersistent; }
    bool editingPosition() const override { return isEditing; }
    bool systemOverlayActive() const override { return isSystem; }
    bool projectionActive() const override { return isProjection; }
    void update(const BatteryReading& s, bool preview, double) override {
        log.push_back("update(" + describe(s) + ",preview=" + (preview ? "1" : "0") + ")");
    }
    void show(bool persistent, double duration, bool replay, double) override {
        if (isEditing || isSystem || isProjection) { log.push_back("show-ignored"); return; }
        log.push_back(std::string("show(persistent=") + (persistent ? "1" : "0") + ",duration=" + decimal(duration) +
                      ",replay=" + (replay ? "1" : "0") + ")");
        isVisible = true; isPersistent = persistent;
    }
    void hide(bool, double) override { log.push_back("hide"); isPersistent = false; isVisible = false; }
};

void delegate(const Fixture& f) {
    unsigned rows{};
    for (const auto& run : f.root["delegate"].array()) {
        const auto name = run["name"].string();
        RecordingPresenter presenter;
        std::optional<PowerAlertCoordinator> owner(std::in_place, presenter);
        auto& coordinator = *owner;
        const auto language = name == "menuChinese" ? core::Language::simplifiedChinese : core::Language::english;
        for (const auto& row : run["rows"].array()) {
            const auto step = row["step"].string();
            const auto before = presenter.log.size();
            std::vector<std::string> extra;
            if (step.starts_with("receive:")) coordinator.receive(f.snapshot(step.substr(8)), 0);
            else if (step == "dismissed") { presenter.isVisible = false; presenter.isPersistent = false; }
            else if (step == "preview") coordinator.preview(0);
            else if (step == "always" || step == "disable") {
                // The oracle assigns the stored configuration before any
                // reading (no configurationChanged): start from that setting.
                check(rows == 0 || before == 0, name + " configures before readings");
                ChargeAlertSettings settings;
                if (step == "always") settings.alwaysMode = true; else settings.alertsEnabled = false;
                owner.emplace(presenter, settings);
            }
            else if (step == "hudOpen") presenter.isSystem = true;
            else if (step == "hudClosed") presenter.isSystem = false;
            else if (step == "edit") presenter.isEditing = true;
            else if (step == "editDone") { presenter.isEditing = false; coordinator.presentLatestSnapshot(0); }
            else if (step == "suspend") {
                // The oracle's stand-in only sets the flag. AppDelegate.suspend
                // also hides the alert without animation and drops a preview.
                coordinator.suspend(PowerSuspension::system, 0);
                extra.push_back("hide");
            } else if (step == "resume") check(coordinator.resume(PowerSuspension::system, std::nullopt, 0), name + " resume");
            else throw std::runtime_error("Unknown delegate step " + step);
            std::vector<std::string> calls(presenter.log.begin() + static_cast<std::ptrdiff_t>(before), presenter.log.end());
            std::vector<std::string> expected;
            for (const auto& call : row["calls"].array()) expected.push_back(call.string());
            expected.insert(expected.end(), extra.begin(), extra.end());
            std::string joined;
            for (const auto& c : calls) joined += c + ";";
            check(calls == expected, name + " " + step + " calls: " + joined);
            check(presenter.isVisible == row["visible"].boolean() && presenter.isPersistent == row["persistent"].boolean(),
                  name + " " + step + " visibility");
            const auto preview = coordinator.previewSnapshot() ? describe(*coordinator.previewSnapshot()) : std::string("nil");
            check(preview == row["preview"].string(), name + " " + step + " preview ownership");
            const auto menu = coordinator.snapshot() ? powerTrayDescription(*coordinator.snapshot(), language) : std::string();
            check(menu == macMenu130(row["menu"].string()), name + " " + step + " tray status: " + menu);
            check(macMenu130(row["tooltip"].string()) == (menu.empty() ? std::string() : powerTrayTooltip(*coordinator.snapshot(), language)),
                  name + " " + step + " tray tooltip");
            ++rows;
        }
    }
    check(rows >= 60, "All AppDelegate battery rows compared");
    // Multi-reason wake: presentation resumes only after the last reason clears.
    RecordingPresenter presenter;
    PowerAlertCoordinator coordinator(presenter);
    coordinator.receive(f.snapshot("battery19"), 0);
    coordinator.suspend(PowerSuspension::system, 1);
    coordinator.suspend(PowerSuspension::display, 1);
    check(!coordinator.resume(PowerSuspension::session, std::nullopt, 2), "Unmatched wake is ignored");
    check(!coordinator.resume(PowerSuspension::system, f.snapshot("connected49"), 2) && coordinator.suspended(),
          "Display still asleep keeps presentation suspended");
    presenter.log.clear();
    check(coordinator.resume(PowerSuspension::display, std::nullopt, 3) && presenter.log.size() == 2 &&
          presenter.log[1] == "show(persistent=0,duration=3.0,replay=1)", "A plug change during sleep shows exactly once");
    presenter.log.clear();
    check(!coordinator.resume(PowerSuspension::display, std::nullopt, 4) && presenter.log.empty(), "Duplicate wake is inert");
    coordinator.terminate(5);
    presenter.log.clear();
    coordinator.receive(f.snapshot("battery19"), 6);
    coordinator.preview(6);
    check(presenter.log.empty(), "Termination stops presentation");
}

void tray() {
    BatteryReading charging; charging.present = charging.pluggedIn = charging.charging = true; charging.percentage = 63;
    for (auto language : {core::Language::english, core::Language::simplifiedChinese, core::Language::traditionalChinese,
                          core::Language::japanese, core::Language::korean}) {
        check(powerTrayDescription(charging, language).starts_with("63% — ") && !powerPreviewMenuTitle(language).empty(),
              "Localized tray status and preview item");
    }
    // Every user-visible Power string has its own catalog translation.
    BatteryReading none, plugged, battery;
    plugged.present = plugged.pluggedIn = true; plugged.percentage = 50;
    battery.present = true; battery.percentage = 50;
    for (auto language : {core::Language::simplifiedChinese, core::Language::traditionalChinese, core::Language::japanese,
                          core::Language::korean}) {
        const auto english = core::Language::english;
        check(powerTrayDescription(none, language) != powerTrayDescription(none, english) &&
              powerPreviewMenuTitle(language) != powerPreviewMenuTitle(english) &&
              chargeModeTitle(plugged, language) != chargeModeTitle(plugged, english) &&
              chargeModeTitle(battery, language) != chargeModeTitle(battery, english) &&
              chargePowerState(charging, language) != chargePowerState(charging, english) &&
              chargePowerState(plugged, language) != chargePowerState(plugged, english) &&
              chargePowerState(battery, language) != chargePowerState(battery, english),
              "Five-language Power strings never fall back to English");
    }
    const auto demo = chargeDemoReading();
    check(demo.percentage == 75u && demo.present && demo.pluggedIn && demo.charging && demo.capacity &&
          demo.capacity->unit == "mAh", "Source demo snapshot");
}

// Windows "Don't display" (displayMode never): no automatic presentation on
// any AppDelegate path; the explicit tray preview and Edit position remain.
void dontDisplay(const Fixture& f) {
    const auto shows = [](const RecordingPresenter& p, std::size_t from) {
        unsigned n{};
        for (std::size_t i = from; i < p.log.size(); ++i) n += p.log[i].starts_with("show(");
        return n;
    };
    ChargeAlertSettings never;
    never.neverMode = true;
    RecordingPresenter presenter;
    PowerAlertCoordinator coordinator(presenter, never);
    coordinator.receive(f.snapshot("battery19"), 0);
    coordinator.receive(f.snapshot("connected49"), 1);
    coordinator.receive(f.snapshot("battery19"), 2);
    check(shows(presenter, 0) == 0 && !presenter.isVisible, "Don't display: plugging in and unplugging present nothing");
    // The HUD opening and closing (onSystemClosed -> presentLatestSnapshot).
    presenter.isSystem = true;
    coordinator.receive(f.snapshot("connected49"), 3);
    presenter.isSystem = false;
    coordinator.presentLatestSnapshot(4);
    check(shows(presenter, 0) == 0 && !presenter.isVisible, "Don't display: closing the HUD presents nothing");
    // Projection ending, position editing ending.
    presenter.isProjection = true;
    coordinator.receive(f.snapshot("battery19"), 5);
    presenter.isProjection = false;
    coordinator.presentLatestSnapshot(6);
    presenter.isEditing = true;
    coordinator.receive(f.snapshot("connected49"), 7);
    presenter.isEditing = false;
    coordinator.presentLatestSnapshot(8);
    check(shows(presenter, 0) == 0 && !presenter.isVisible, "Don't display: Projection or the editor ending presents nothing");
    // A plug change during sleep is not shown on wake.
    coordinator.suspend(PowerSuspension::system, 9);
    check(coordinator.resume(PowerSuspension::system, f.snapshot("battery19"), 10) && shows(presenter, 0) == 0 && !presenter.isVisible,
          "Don't display: a plug change during sleep presents nothing on wake");
    // The explicit tray preview still presents, transiently; a plug change
    // then dismisses it instead of replaying an alert.
    auto before = presenter.log.size();
    coordinator.preview(11);
    check(shows(presenter, before) == 1 && presenter.isVisible && !presenter.isPersistent && coordinator.previewSnapshot(),
          "Don't display: the tray preview still presents on request");
    before = presenter.log.size();
    coordinator.receive(f.snapshot("connected49"), 12);
    check(shows(presenter, before) == 0 && !presenter.isVisible && !coordinator.previewSnapshot(), "Don't display: a plug change ends the preview silently");
    // Switching methods: always -> Don't display hides the persistent alert;
    // back to Power changes re-baselines, and the next plug change presents.
    ChargeAlertSettings always;
    always.alwaysMode = true;
    coordinator.setSettings(always, 13);
    check(presenter.isVisible && presenter.isPersistent, "Always presents persistently");
    before = presenter.log.size();
    coordinator.setSettings(never, 14);
    check(shows(presenter, before) == 0 && !presenter.isVisible && !presenter.isPersistent, "Choosing Don't display hides the persistent alert at once");
    coordinator.receive(f.snapshot("battery19"), 15);
    check(shows(presenter, before) == 0 && !presenter.isVisible, "and it stays hidden");
    coordinator.setSettings({}, 16);
    check(shows(presenter, before) == 0 && !presenter.isVisible, "Leaving Don't display re-baselines without an alert");
    coordinator.receive(f.snapshot("connected49"), 17);
    check(shows(presenter, before) == 1 && presenter.isVisible, "Power changes present again after leaving Don't display");
    // Over the real presentation state: no window, deadline or telemetry.
    ChargeOverlayState state;
    const std::vector<ChargeWorkArea> screens{{11, {0, 0, 1440, 900}, 1}};
    state.setScreens(screens, 0);
    auto gpuNever = never;
    gpuNever.metric = ChargeMetric::gpu;
    state.setSettings(gpuNever);
    PowerAlertCoordinator owner(state, gpuNever);
    double t = 20;
    for (const auto* name : {"battery19", "connected49", "battery19", "connected49"}) {
        owner.receive(f.snapshot(name), t);
        (void)state.advance(t += 1);
        check(!state.windowVisible() && !state.nextDeadline() && !state.requiresFrames(t) && !state.telemetryDemand(),
              std::string("Don't display: no window, deadline, frames or GPU sampling after ") + name);
    }
    owner.preview(t);
    check(state.windowVisible() && state.previewContent() && state.telemetryDemand(), "The explicit preview shows the GPU reading and samples it");
    check(state.beginPositionEditing(chargeDemoReading(), t + 5) && state.windowVisible(), "Edit position still shows the bar to place");
    state.discardPosition(t + 6);
    owner.presentLatestSnapshot(t + 6);
    check(!state.windowVisible(), "Finishing the edit presents nothing");
}

// Mac a5e8ddf0: floating bar on a PC without a battery, and a laptop whose
// battery reading drops out.
void desktopWithoutBattery(const Fixture& f) {
    const BatteryReading unavailable;
    // Desktop: Always + CPU/RAM/GPU/Network/Disk shows persistently; preview
    // replays the live bar instead of the 75% demo; Battery hides.
    {
        RecordingPresenter presenter;
        ChargeAlertSettings desktop;
        desktop.alwaysMode = true;
        desktop.metric = ChargeMetric::cpu;
        PowerAlertCoordinator coordinator(presenter, desktop);
        coordinator.receive(unavailable, 0);
        check(!coordinator.hasBattery() && presenter.isVisible && presenter.isPersistent && !coordinator.previewSnapshot(),
              "Always with CPU shows the bar on a PC without a battery");
        auto before = presenter.log.size();
        coordinator.preview(1);
        check(presenter.isVisible && presenter.isPersistent && !coordinator.previewSnapshot() &&
              presenter.log.size() == before + 2 &&
              presenter.log[before] == "update(" + describe(unavailable) + ",preview=0)" &&
              presenter.log[before + 1] == "show(persistent=1,duration=3.0,replay=1)",
              "Preview replays the live CPU bar, not the 75% charging demo");
        // Switching to another telemetry reading under Always updates in place without hiding.
        auto gpu = desktop;
        gpu.metric = ChargeMetric::gpu;
        before = presenter.log.size();
        coordinator.setSettings(gpu, 2);
        check(presenter.isVisible && presenter.isPersistent && presenter.log.size() == before + 1 &&
              presenter.log[before] == "update(" + describe(unavailable) + ",preview=0)",
              "Switching CPU -> GPU under Always without a battery updates in place");
        // Alerts off: preview falls back to transient 75% demo.
        auto alertsOff = gpu;
        alertsOff.alertsEnabled = false;
        coordinator.setSettings(alertsOff, 3);
        check(!presenter.isVisible, "Alerts off hides the desktop bar");
        before = presenter.log.size();
        coordinator.preview(4);
        check(presenter.isVisible && !presenter.isPersistent && coordinator.previewSnapshot() == chargeDemoReading() &&
              presenter.log[before] == "update(" + describe(chargeDemoReading()) + ",preview=1)",
              "Alerts off: preview falls back to the transient 75% charging demo");
        // Back to Always + GPU, then switching to Battery hides the bar.
        coordinator.setSettings(gpu, 5);
        check(presenter.isVisible && presenter.isPersistent && !coordinator.previewSnapshot(),
              "Switching back to Always + GPU shows the live desktop bar again");
        auto batteryReading = desktop;
        batteryReading.metric = ChargeMetric::battery;
        coordinator.setSettings(batteryReading, 6);
        check(!presenter.isVisible && !presenter.isPersistent,
              "Always with the Battery reading stays hidden on a PC without a battery");
        // Preview under Always + Battery on a desktop shows the 75% demo transiently.
        before = presenter.log.size();
        coordinator.preview(7);
        check(presenter.isVisible && !presenter.isPersistent && coordinator.previewSnapshot() == chargeDemoReading(),
              "Always + Battery on a desktop: preview shows the transient 75% demo");
        // Switching back to CPU from Battery under Always reveals the persistent bar.
        coordinator.setSettings(desktop, 8);
        check(presenter.isVisible && presenter.isPersistent && !coordinator.previewSnapshot(),
              "Switching Battery -> CPU under Always shows the bar on a desktop");
        // Power changes and Don't display stay hidden on a desktop even for CPU.
        ChargeAlertSettings powerChanges;
        powerChanges.metric = ChargeMetric::cpu;
        coordinator.setSettings(powerChanges, 9);
        coordinator.receive(unavailable, 10);
        check(!presenter.isVisible, "Power changes with CPU stays hidden on a desktop");
        ChargeAlertSettings never;
        never.neverMode = true;
        never.metric = ChargeMetric::cpu;
        coordinator.setSettings(never, 11);
        coordinator.receive(unavailable, 12);
        check(!presenter.isVisible, "Don't display with CPU stays hidden on a desktop");
    }
    // Laptop whose battery reading drops out: keeps Always's CPU bar and stays hasBattery.
    {
        RecordingPresenter presenter;
        ChargeAlertSettings alwaysCpu;
        alwaysCpu.alwaysMode = true;
        alwaysCpu.metric = ChargeMetric::cpu;
        PowerAlertCoordinator coordinator(presenter, alwaysCpu);
        coordinator.receive(f.snapshot("battery19"), 0);
        check(coordinator.hasBattery() && presenter.isVisible && presenter.isPersistent,
              "Always shows the CPU bar on a laptop");
        coordinator.receive(unavailable, 1);
        check(coordinator.hasBattery() && presenter.isVisible && presenter.isPersistent,
              "A laptop whose battery reading drops out keeps the CPU bar and keeps hasBattery");
        // Switching to Battery while dropped hides the bar, while hasBattery stays true.
        auto alwaysBattery = alwaysCpu;
        alwaysBattery.metric = ChargeMetric::battery;
        coordinator.setSettings(alwaysBattery, 2);
        check(coordinator.hasBattery() && !presenter.isVisible,
              "Dropped battery reading hides the Battery bar while hasBattery stays true");
    }
    // Over real ChargeOverlayState: desktop Always + RAM/CPU/Network/Disk/GPU
    // shows persistently and demands telemetry.
    for (const auto metric : {ChargeMetric::ram, ChargeMetric::cpu, ChargeMetric::network, ChargeMetric::disk, ChargeMetric::gpu}) {
        ChargeOverlayState state;
        const std::vector<ChargeWorkArea> screens{{11, {0, 0, 1440, 900}, 1}};
        state.setScreens(screens, 0);
        ChargeAlertSettings always;
        always.alwaysMode = true;
        always.metric = metric;
        state.setSettings(always);
        PowerAlertCoordinator owner(state, always);
        owner.receive(unavailable, 0);
        check(state.windowVisible() && state.persistent() && !state.previewContent() && state.telemetryDemand(),
              "Desktop Always shows non-Battery metric persistently and demands telemetry");
    }
}

// OverlayController presentation rules on the explicit clock.
void overlay() {
    ChargeOverlayState s;
    BatteryReading r; r.present = r.pluggedIn = true; r.percentage = 49;
    s.update(r, false, 0);
    const auto revision = s.contentRevision();
    s.update(r, false, 0);
    check(s.contentRevision() == revision, "Identical reading is not a content event");
    check(!s.nextDeadline() && !s.windowVisible() && !s.requiresFrames(0), "Closed alert owns no deadline, frame or window");
    s.show(false, 3, true, 10);
    check(s.windowVisible() && s.visible() && s.stage() == ChargeStage::circle && s.nextDeadline() == 10.20 && s.requiresFrames(10.1),
          "Show orders the panel front and starts the source entrance");
    auto e = s.advance(11.5);
    check(e.presentationCompleted && s.stage() == ChargeStage::compact && s.nextDeadline() && std::abs(*s.nextDeadline() - 14.5) < 1e-9,
          "Dismissal deadline starts after the 1.5 s entrance completes");
    check(!s.requiresFrames(12), "Settled compact indicator requests no frames");
    s.show(false, 3, false, 12);
    check(std::abs(*s.nextDeadline() - 15) < 1e-9 && s.stage() == ChargeStage::compact, "Non-replay show only restarts the deadline");
    e = s.advance(15);
    check(e.dismissed && s.visible() && s.windowVisible() && s.requiresFrames(15.1), "Deadline starts the animated exit");
    e = s.advance(15.64);
    check(e.windowHidden && !s.windowVisible() && !s.visible() && !s.nextDeadline(), "Exit orders the panel out when its fade completes");
    // Duration clamp and persistent mode.
    s.show(false, 0.2, true, 20);
    check(s.requestedDuration() == 1, "Duration below one second is clamped");
    s.show(true, NAN, true, 20.1);
    check(s.requestedDuration() == 5 && s.persistent(), "Non-finite duration uses the source five seconds");
    s.advance(30);
    check(s.visible() && !s.nextDeadline(), "Persistent alert has no dismissal deadline");
    // Replaying while exiting cancels the exit completion.
    s.hide(true, 31);
    s.show(false, 2, true, 31.2);
    s.advance(31.7);
    check(s.windowVisible() && s.visible(), "A replay during exit keeps the panel");
    // HUD open: hide without animation first, then show is refused.
    s.hide(false, 40);
    check(!s.windowVisible() && !s.visible() && !s.nextDeadline(), "Unanimated hide releases the panel immediately");
    s.setSystemOverlayActive(true);
    s.show(false, 3, true, 41);
    check(!s.visible(), "No alert while the HUD is open");
    s.setSystemOverlayActive(false);
    s.setProjectionActive(true);
    s.show(false, 3, true, 41);
    check(!s.visible(), "No alert while projecting");
    s.setProjectionActive(false);
    // Reduce Motion: compact immediately, no frames.
    s.setReduceMotion(true);
    s.show(false, 3, true, 50);
    e = s.advance(50);
    check(e.presentationCompleted && s.stage() == ChargeStage::compact && !s.requiresFrames(50) && s.nextDeadline() == 53.0,
          "Reduce Motion presents the compact alert without animation");
    // Telemetry demand follows the panel only for non-battery metrics.
    auto settings = s.settings();
    check(!s.telemetryDemand(), "Battery metric needs no Activity sampler");
    settings.metric = ChargeMetric::cpu;
    s.setSettings(settings);
    check(s.telemetryDemand(), "CPU metric attaches while visible");
    s.hide(false, 51);
    check(!s.telemetryDemand(), "Hidden alert releases telemetry");
}

void editing() {
    ChargeOverlayState s;
    ChargeAlertSettings settings;
    settings.customPlacement = true;
    settings.customScreenID = 77;
    settings.customX = 0.25; settings.customY = 0.5;
    s.setSettings(settings);
    // Two monitors: a 200% internal panel and a 100% external one to its right.
    const std::vector<ChargeWorkArea> screens{{11, {0, 0, 2880, 1760}, 2}, {22, {2880, 0, 1920, 1040}, 1}};
    s.setScreens(screens, 0);
    check(s.selectedScreen()->id == 11, "Disconnected saved screen falls back to the preferred internal display");
    const auto anchor = *s.anchor();
    check(anchor.x == 720 && anchor.y == 880, "Saved fractions place the anchor (y from the bottom)");
    s.show(false, 3, true, 0);
    BatteryReading demo = chargeDemoReading();
    check(s.beginPositionEditing(demo, 1) && s.editingPosition() && s.windowVisible() && s.persistent() &&
          s.stage() == ChargeStage::compact && !s.nextDeadline() && s.previewContent(), "Editor shows the compact preview without deadlines");
    s.hide(true, 2);
    s.show(false, 3, true, 2);
    check(s.editingPosition() && s.windowVisible() && !s.nextDeadline(), "Alerts cannot interrupt position editing");
    // The drafts start from the saved bar; the Length slider shows the classic
    // bar's share from the rounded-up share of the 200-point minimum.
    check(*s.draftAnchor() == anchor && !s.draftMoved() && s.barSettings().scale == 1 && !s.barSettings().length,
          "The editor starts where the bar is, with the saved Size and Length");
    check(*s.lengthSlider() == ChargeLengthSlider{14, 18}, "Length 14 to 100 % on a 1440-point display, showing the classic 18 %");
    // The strip: below the bar, spaced for the largest Size.
    check(s.layout() && !s.layout()->strip, "No strip until the panel installs one");
    s.setEditorStrip(design::Size{554, 112});
    const auto first = *s.layout();
    check(first.strip && std::abs(first.strip->y - (anchor.y + 19 * 1.6 * 2 + 20)) < 1e-9 && first.window == first.indicator,
          "The strip sits below the bar at its fixed place while the bar keeps its own window");
    s.setDraftScale(1.6);
    const auto larger = *s.layout();
    check(s.barSettings().scale == 1.6 && larger.strip->y == first.strip->y && larger.indicator.width == 300 * 1.6 * 2,
          "A Size change never moves the strip vertically");
    check(*s.lengthSlider() == ChargeLengthSlider{23, 29}, "The Length range follows the Size (320 screen points at 160 %)");
    s.setDraftScale(0.65);
    check(s.layout()->indicator.width == 300 * 0.65 * 2 && s.layout()->strip == first.strip, "Size changes resize the bar beside a still strip");
    // A press or release on Length without movement keeps the classic bar.
    check(!s.setDraftLength(s.lengthSlider()->value) && !s.barSettings().length, "Length unchanged keeps the classic bar");
    check(s.setDraftLength(50) && s.barSettings().length == 0.5 && s.place(2)->barWidth == 1440 * 0.5 / 0.65,
          "Length is a share of the display at the draft Size");
    // A configuration pushed while editing does not overwrite the drafts.
    auto pushed = settings;
    pushed.scale = 1.2; pushed.length = 1.0;
    s.setSettings(pushed);
    check(s.barSettings().scale == 0.65 && s.barSettings().length == 0.5, "Drafts survive a pushed configuration");
    // Confirm without a drag keeps the placement and saves Size and Length.
    const auto kept = s.confirmPosition(3);
    check(kept && !kept->position && kept->scale == 0.65 && kept->length == 0.5, "Confirm without a drag keeps the placement");
    check(!s.editingPosition() && !s.windowVisible() && !s.visible() && s.barSettings().scale == 1.2, "Confirm closes the editor without animation");
    // A drag onto another monitor retargets the draft (clamped for the drafts).
    check(s.beginPositionEditing(demo, 4) && s.barSettings().scale == 1.2 && s.barSettings().length == 1.0, "Editing restarts from the saved bar");
    const auto revision = s.contentRevision();
    check(s.moveDraft({3500, 500}, {3500, 500}) && s.selectedScreen()->id == 22 && s.draftMoved(), "Dragging onto another monitor retargets the draft");
    check(s.contentRevision() != revision, "A new display refits the bar's content for its width and density");
    check(s.draftAnchor()->x == 2880 + 960 && s.draftAnchor()->y == 500, "A full-length bar is pinned to the display's centre");
    check(*s.lengthSlider() == ChargeLengthSlider{13, 100}, "The Length range follows the new display");
    const auto sameDisplay = s.contentRevision();
    check(!s.moveDraft({4790, 1030}, {4790, 1030}) && s.contentRevision() == sameDisplay, "A drag on the same display keeps the Length range and content");
    check(s.draftAnchor()->y == 1040 - 36, "Clamped by the bar's margins of the target screen (no room reserved below)");
    const auto confirmed = s.confirmPosition(5);
    check(confirmed && confirmed->position && confirmed->position->screenID == 22u && std::abs(confirmed->position->x - 0.5) < 1e-12 &&
          std::abs(confirmed->position->y - 36.0 / 1040) < 1e-12 && confirmed->scale == 1.2 && confirmed->length == 1.0,
          "Confirm after a drag returns the normalized position with Size and Length");
    check(s.beginPositionEditing(demo, 6), "Editing restarts");
    s.moveDraft({100, 100}, {100, 100});
    s.discardPosition(7);
    check(!s.editingPosition() && !s.windowVisible(), "Discard closes without a position");
    s.setSystemOverlayActive(true);
    check(!s.beginPositionEditing(demo, 8) && !s.editingPosition(), "The HUD must close before editing");
    // The strip is placed once when the editor opens and stays fixed there
    // through Size/Length changes, position drags, and cross-monitor drags.
    {
        ChargeOverlayState t;
        auto left = settings;
        left.customX = 0; left.customScreenID = 11;
        t.setSettings(left);
        t.setScreens(screens, 0);
        check(t.beginPositionEditing(demo, 1), "Editing at the left edge");
        t.setEditorStrip(design::Size{554, 112});
        const auto before = *t.layout()->strip;
        t.setDraftScale(1.6);
        check(*t.layout()->strip == before && t.layout()->indicator.x == 0, "The strip stays fixed when Size grows at the left edge");
        check(t.setDraftLength(50) && *t.layout()->strip == before, "The strip stays fixed when Length changes");
        (void)t.moveDraft({1200, 400}, {1200, 400});
        check(*t.layout()->strip == before, "The strip stays fixed when the bar is dragged on the same monitor");
        check(t.moveDraft({3500, 500}, {3500, 500}) && t.selectedScreen()->id == 22 && *t.layout()->strip == before && t.stripPixelsPerPoint() == 2,
              "Dragging the bar to another monitor keeps the strip fixed on the monitor where it opened");
        // Only the loss of its display moves the strip: beside the bar, on the bar's display.
        t.setScreens(screens, 0);
        check(*t.layout()->strip == before, "A display change that keeps the strip's display leaves it in place");
        const std::vector<ChargeWorkArea> barOnly{screens[1]};
        t.setScreens(barOnly, 0);
        const auto moved = *t.layout()->strip;
        check(moved != before && moved.x >= barOnly[0].bounds.x && moved.y >= barOnly[0].bounds.y && t.stripPixelsPerPoint() == barOnly[0].pixelsPerPoint,
              "Unplugging the strip's display places it again beside the bar on the bar's display");
        t.setDraftScale(1.2);
        check(*t.layout()->strip == moved, "Once placed again it stays fixed");
        // A resolution or scale change on the strip's display places it again there (owner, 2026-12-08).
        const auto inside = [](const core::Rect& r, const core::Rect& b) { return r.x >= b.x && r.y >= b.y && r.x + r.width <= b.x + b.width && r.y + r.height <= b.y + b.height; };
        auto resized = barOnly;
        resized[0].bounds = {2880, 0, 1280, 400};
        t.setScreens(resized, 0);
        const auto refit = *t.layout()->strip;
        check(!inside(moved, resized[0].bounds) && inside(refit, resized[0].bounds),
              "A lower resolution on the strip's display places it again inside the smaller area");
        auto rescaled = resized;
        rescaled[0].pixelsPerPoint = 2;
        t.setScreens(rescaled, 0);
        check(t.stripPixelsPerPoint() == 2 && std::abs(t.layout()->strip->width - 2 * refit.width) < 1e-9 && inside(*t.layout()->strip, rescaled[0].bounds),
              "A scale change on the strip's display places it again at the new scale");
    }
    // Unplugging the bar's display drops the bar back onto the strip's
    // display, here right under the strip; the strip is placed again beside
    // it (owner, 2026-12-08).
    {
        ChargeOverlayState t;
        auto left = settings;
        left.customX = 0; left.customScreenID = 11;
        t.setSettings(left);
        const std::vector<ChargeWorkArea> sideBySide{screens[0], {33, {-1920, 0, 1920, 1760}, 1}};
        t.setScreens(sideBySide, 0);
        check(t.beginPositionEditing(demo, 1), "Editing beside a display on the left");
        t.setEditorStrip(design::Size{554, 112});
        const auto before = *t.layout()->strip;
        const core::Point underStrip{-100, before.y + before.height / 2};
        check(t.moveDraft(underStrip, underStrip) && t.selectedScreen()->id == 33 && *t.layout()->strip == before,
              "Dragging the bar onto the display on the left keeps the strip");
        const auto covers = [](const core::Rect& r, core::Point p) { return p.x >= r.x && p.x < r.x + r.width && p.y >= r.y && p.y < r.y + r.height; };
        const std::vector<ChargeWorkArea> stripOnly{screens[0]};
        check(t.setScreens(stripOnly, 0) && t.selectedScreen()->id == 11, "Unplugging the bar's display places the strip again");
        const auto centre = *t.anchor();
        check(covers(before, centre) && *t.layout()->strip != before && !covers(*t.layout()->strip, centre),
              "The bar that fell back under the strip gets the strip beside it");
    }
    // OverlayController.show: reposition() before the entrance, so a saved
    // Length is the bar's width before the circle starts to grow.
    {
        ChargeOverlayState t;
        ChargeAlertSettings stretched;
        stretched.length = 0.5;
        t.setSettings(stretched);
        const std::vector<ChargeWorkArea> single{{11, {0, 0, 1440, 900}, 1}};
        t.setScreens(single, 0);
        t.show(false, 3, false, 10);
        // The panel places the window on its first frame.
        check(t.place(10.01)->barWidth == 720, "The bar is as long as the saved Length on a 1440-point display");
        const auto growing = t.sample(10 + ChargeIndicatorMetrics::entranceCircle / 2);
        check(growing.bodyScale > 0.01 && growing.bodyScale < 0.99, "The first alert with a saved Length plays the circle's grow");
        check(growing.center.x == ChargeIndicatorMetrics::canvasWidthFor(720) / 2, "The entrance plays at the saved Length's width");
    }
}

void lowPowerVisualMode(const Fixture& f) {
    using M = ehud::data::LowPowerMode;
    const BatteryReading absent;
    const auto& discharging = f.snapshot("battery19");
    const auto& plugged = f.snapshot("connected49");
    // Pure effectiveLowPower rule: Off -> false, On -> true, On battery -> runsOnBattery.
    check(!effectiveLowPower(M::off, discharging) && !effectiveLowPower(M::off, std::nullopt), "Off is always inactive");
    check(effectiveLowPower(M::on, plugged) && effectiveLowPower(M::on, absent) && effectiveLowPower(M::on, std::nullopt), "On is always active");
    check(!effectiveLowPower(M::onBattery, std::nullopt) && !effectiveLowPower(M::onBattery, absent) &&
          !effectiveLowPower(M::onBattery, plugged) && effectiveLowPower(M::onBattery, discharging),
          "On battery activates only when a battery is present and unplugged");
    // Desktop without a battery: On battery acts as Off.
    LowPowerState desktop;
    check(!desktop.hasBattery() && !desktop.active(M::onBattery) && !desktop.active(M::off) && desktop.active(M::on),
          "Before any reading, On battery is off");
    desktop.receive(absent);
    check(!desktop.hasBattery() && !desktop.active(M::onBattery) && desktop.active(M::on),
          "On a desktop with no battery, On battery stays off");
    // Laptop with battery: follows plugged / unplugged and ignores a later no-battery dropout.
    LowPowerState laptop;
    laptop.receive(plugged);
    check(laptop.hasBattery() && !laptop.active(M::onBattery), "Plugged-in laptop keeps On battery off");
    laptop.receive(absent);
    check(laptop.hasBattery() && !laptop.active(M::onBattery) && laptop.battery() == plugged,
          "Dropout while plugged in keeps the plugged-in power state");
    laptop.receive(discharging);
    check(laptop.active(M::onBattery), "Unplugging activates On battery immediately");
    laptop.receive(absent);
    check(laptop.active(M::onBattery) && laptop.battery() == discharging,
          "Dropout while on battery keeps Low Power active until a real battery reading arrives");
    laptop.receive(plugged);
    check(!laptop.active(M::onBattery), "Plugging back in turns On battery off");
}
} // namespace

int main(int argc, char** argv) {
    try {
        check(argc == 2, "Pass charge-indicator-source.json");
        std::ifstream input(argv[1], std::ios::binary);
        std::stringstream bytes;
        bytes << input.rdbuf();
        Fixture fixture{Json::parse(bytes.str(), 64 * 1024 * 1024)};
        check(fixture.root["liveServices"].boolean() == false, "Detached oracle");
        policy(fixture);
        geometry(fixture);
        barGeometry(fixture);
        normalization(fixture);
        recorder(fixture);
        devices(fixture);
        capacities(fixture);
        delegate(fixture);
        tray();
        dontDisplay(fixture);
        desktopWithoutBattery(fixture);
        lowPowerVisualMode(fixture);
        overlay();
        editing();
        std::cout << "Power policy: " << checks << " original-source checks passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "Power policy after " << checks << " checks: " << error.what() << '\n';
        return 1;
    }
}
