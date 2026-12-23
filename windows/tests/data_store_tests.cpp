// ProfileStore load normalization against the Mac oracle. The decode cases of
// tests/fixtures/profile-state-source.json were produced by the unchanged Mac
// UserProfileStore(directory:) (windows/tools/profile_reference.sh): each input
// record is written to a temporary versioned root, reopened through
// ehud::data::ProfileStore and compared with the Mac result. Temporary
// directories only; no real profile is read.
#include "core/data/data_store.hpp"
#include "core/data/file_io.hpp"
#include <algorithm>
#include <cmath>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <limits>
#include <string>
#include <utility>
#include <vector>

using namespace ehud::data;
namespace fs = std::filesystem;
namespace {
unsigned checks{};
void check(bool value, const std::string& why) { ++checks; if (!value) throw std::runtime_error(why); }
void rejects(const std::function<void()>& operation, const std::string& why) {
    try { operation(); } catch (const StoreError& error) { check(error.code() == StoreErrorCode::invalid, why); return; }
    throw std::runtime_error(why + " (accepted)");
}
struct Temporary {
    // Canonical: validateRoot refuses symbolic links such as macOS /var.
    fs::path path = fs::canonical(fs::temp_directory_path()) / ("EndfieldHUD-data-store-" + makeUUID());
    Temporary() { check(fs::create_directory(path), "Create a new temporary data root"); }
    ~Temporary() { std::error_code ignored; fs::remove_all(path, ignored); }
};
void writeProfile(const fs::path& root, const Json& profile) {
    fs::create_directories(root / "Profile");
    const auto bytes = Json(Json::Object{{"version", 1}, {"profile", profile}}).encode();
    std::ofstream file(root / "Profile" / "profile.json", std::ios::binary);
    file.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    check(bool(file), "Write the synthetic profile record");
}
std::size_t scalarCount(std::string_view text) {
    std::size_t count{};
    for (const auto c : text) count += (static_cast<unsigned char>(c) & 0xC0) != 0x80;
    return count;
}
std::optional<std::string> optionalText(const Json& object, std::string_view key) {
    if (!object.contains(key) || object[key].isNull()) return std::nullopt;
    return object[key].string();
}

// Exact equality for every scalar, numeric and optional field. Text fields the
// Mac also truncates to a grapheme count (applied by the profile owner with ICU
// rules) must equal the Mac value, or extend it only when the trimmed text is
// longer than that limit (every oracle input uses single-scalar graphemes).
void matches(const Profile& actual, const Json& expected, const std::string& name) {
    const auto text = [&](std::string_view key, const std::string& value, std::size_t limit) {
        const auto mac = expected[key].string();
        check(value.starts_with(mac) && (value == mac || (scalarCount(value) > limit && scalarCount(mac) == limit)),
              name + ": " + std::string(key) + " normalizes like the Mac store");
    };
    text("name", actual.name, 20);
    text("tag", actual.tag, 10);
    text("introduction", actual.introduction, 150);
    check(actual.uid == expected["uid"].string(), name + ": uid");
    check(actual.awakeningDate == expected["awakeningDate"].number(), name + ": awakening date");
    check(actual.hasManualAwakeningDate == expected["hasManualAwakeningDate"].boolean() && actual.showsBirthday == expected["showsBirthday"].boolean(), name + ": flags");
    check(actual.permissionLevel == expected["permissionLevel"].integer() && actual.explorationLevel == expected["explorationLevel"].integer(), name + ": levels clamp");
    check(actual.operatorsCount == expected["operatorsCount"].integer() && actual.weaponsCount == expected["weaponsCount"].integer() &&
          actual.archivesCount == expected["archivesCount"].integer(), name + ": counts");
    check(actual.accumulatedWorkSeconds == expected["accumulatedWorkSeconds"].number(), name + ": lifetime work");
    check(actual.playerIDOverride == optionalText(expected, "playerIDOverride") && actual.gamePlayerID == optionalText(expected, "gamePlayerID"), name + ": player identity");
    check(actual.themeColorHex == optionalText(expected, "themeColorHex"), name + ": theme colour");
    check(actual.avatarFilename == optionalText(expected, "avatarFilename") && actual.backgroundFilename == optionalText(expected, "backgroundFilename"), name + ": images");
    for (const auto& [key, value] : {std::pair<const char*, double>{"avatarZoom", actual.avatarZoom}, {"avatarOffsetX", actual.avatarOffsetX},
             {"avatarOffsetY", actual.avatarOffsetY}, {"backgroundWidth", actual.backgroundWidth}, {"backgroundZoom", actual.backgroundZoom},
             {"backgroundOffsetX", actual.backgroundOffsetX}, {"backgroundOffsetY", actual.backgroundOffsetY}, {"thumbnailZoom", actual.thumbnailZoom},
             {"thumbnailOffsetX", actual.thumbnailOffsetX}, {"thumbnailOffsetY", actual.thumbnailOffsetY}})
        check(value == expected[key].number(), name + ": " + key + " clamps");
}

void oracle(const fs::path& fixture) {
    const auto bytes = detail::readFile(fixture, 32 * 1024 * 1024);
    check(bytes.has_value(), "Read the Mac profile oracle");
    const auto source = Json::parse(*bytes, 32 * 1024 * 1024);
    const auto& cases = source["decode"].array();
    check(cases.size() == 11, "Every Mac decode case is present");
    unsigned accepted{}, rejected{};
    for (const auto& item : cases) {
        const auto name = item["name"].string();
        Temporary root;
        writeProfile(root.path, item["input"]);
        if (item.contains("error")) {
            rejects([&] { ProfileStore store(root.path); }, name + ": the Mac rejects this record and so does the store");
            ++rejected;
            continue;
        }
        const ProfileStore store(root.path);
        auto expected = item["output"];
        const auto& input = item["input"];
        if (!input.contains("birthdayMonth")) {
            // The Mac derives a missing annual birthday from the awakening date
            // in the current time zone; this run's zone gives the reference.
            const auto unixSeconds = static_cast<std::time_t>(std::floor(input["awakeningDate"].number() + 978307200.0));
            std::tm local{};
#ifdef _WIN32
            localtime_s(&local, &unixSeconds);
#else
            localtime_r(&unixSeconds, &local);
#endif
            expected["birthdayMonth"] = local.tm_mon + 1;
            expected["birthdayDay"] = local.tm_mday;
        }
        check(store.value().birthdayMonth == expected["birthdayMonth"].integer() && store.value().birthdayDay == expected["birthdayDay"].integer(),
              name + ": annual birthday");
        matches(store.value(), expected, name);
        ++accepted;
    }
    check(accepted == 4 && rejected == 7, "Mac acceptance and rejection split is unchanged");
}

Json baseline() {
    return Json::Object{{"name", "Endministrator"}, {"tag", "0000"}, {"uid", "1000000000"}, {"awakeningDate", 721692800.0},
        {"permissionLevel", 60}, {"explorationLevel", 7}, {"operatorsCount", 24}, {"weaponsCount", 54}, {"archivesCount", 325},
        {"accumulatedWorkSeconds", 3600.0}, {"futureField", "kept"}};
}

void edges() {
    // Values the Mac store clamps that the former decoder rejected outright.
    auto record = baseline();
    record["permissionLevel"] = 5000; record["explorationLevel"] = -9; record["birthdayMonth"] = 4; record["birthdayDay"] = 31;
    record["themeColorHex"] = "\xEF\xAC\x80" "a#0b1\xE2\x80\x8B"; // U+FB00 "ff", "a#0b1", trailing ZERO WIDTH SPACE
    record["name"] = "\t\xE3\x80\x80" "Endmin\xE2\x80\x8B\n";    // tab, U+3000 ... U+200B LF
    record["tag"] = " 12#34 ";                                    // '#' survives trimming and is then rejected
    Temporary root;
    writeProfile(root.path, record);
    rejects([&] { ProfileStore store(root.path); }, "A tag with '#' stays invalid after trimming");
    record["tag"] = "\xC2\xA0" "12\xE2\x80\xA9";                 // U+00A0 ... U+2029
    record["playerIDOverride"] = "\xE2\x80\xA8 12\r\n3\x0B" "4 \t";
    record["gamePlayerID"] = nullptr; record["avatarZoom"] = nullptr; record["introduction"] = nullptr; record["showsBirthday"] = nullptr;
    writeProfile(root.path, record);
    ProfileStore store(root.path);
    const auto& value = store.value();
    check(value.permissionLevel == 60 && value.explorationLevel == 1, "Any Swift Int level clamps to 1...60 and 1...7");
    check(value.birthdayMonth == 4 && value.birthdayDay == 30, "The annual birthday clamps to its month");
    check(value.themeColorHex == std::optional<std::string>("FFA0B1"), "Theme hex is trimmed, loses '#' and uppercases (U+FB00 -> FF)");
    check(value.name == "Endmin" && value.tag == "12", "Name and tag trim Swift whitespacesAndNewlines including U+200B and U+3000");
    check(value.playerIDOverride == std::optional<std::string>("1234"), "The override drops line breaks, then trims Swift whitespaces");
    check(value.avatarZoom == 1 && value.introduction.empty() && !value.showsBirthday && !value.gamePlayerID, "Explicit null means the Mac decodeIfPresent default");
    // Loading never rewrites the original record; the next edit persists the
    // normalized values and keeps unknown fields.
    const auto before = detail::readFile(store.path(), 1024 * 1024);
    check(before && Json::parse(*before)["profile"]["permissionLevel"].integer() == 5000, "Loading leaves the Mac record unchanged on disk");
    auto edited = value;
    edited.introduction = "Edited";
    check(store.update(edited), "An edit after a normalized load saves");
    const ProfileStore restarted(root.path);
    check(restarted.value().permissionLevel == 60 && restarted.value().introduction == "Edited" && restarted.value().themeColorHex == value.themeColorHex,
          "Normalized values persist across restart");
    const auto after = Json::parse(*detail::readFile(store.path(), 1024 * 1024));
    check(after["profile"]["permissionLevel"].integer() == 60 && after["profile"]["futureField"].string() == "kept", "The saved record is normalized and keeps unknown fields");

    // Theme colour edge cases (UserProfile.normalizedThemeHex).
    const auto theme = [&](std::string input) {
        auto profile = value; profile.themeColorHex = std::move(input);
        return normalizedEditableProfile(profile).themeColorHex;
    };
    check(theme(" #fad41f\n") == std::optional<std::string>("FAD41F"), "Trimmed lowercase colour with '#'");
    check(theme("##F#A#D#4#1#F") == std::optional<std::string>("FAD41F"), "Every '#' is removed, not only a prefix");
    check(theme("\xEF\xAC\x80" "0000") == std::optional<std::string>("FF0000"), "U+FB00 uppercases to FF");
    check(!theme("FAD41") && !theme("FAD41F0") && !theme("FAD 41F") && !theme("xyz123") && !theme("\xEF\xBC\xA1" "BCDEF"), "Anything else drops the colour");
    // Geometry: non-finite values take the default, finite ones clamp.
    auto geometry = value;
    geometry.avatarOffsetX = std::nan(""); geometry.backgroundWidth = 1e9; geometry.thumbnailZoom = -INFINITY; geometry.backgroundOffsetY = -1e9;
    const auto normalized = normalizedEditableProfile(geometry);
    check(normalized.avatarOffsetX == 0 && normalized.backgroundWidth == 900 && normalized.thumbnailZoom == 1 && normalized.backgroundOffsetY == -250,
          "Geometry clamps and replaces non-finite values");
    auto blank = value; blank.playerIDOverride = " \xE3\x80\x80\n ";
    check(!normalizedEditableProfile(blank).playerIDOverride, "A blank override becomes nil");
}

// Issue #17's saved flags and the runtime account (Mac UserProfile
// autoName / autoAvatar / systemAccount): absent keys take the Mac defaults,
// loading writes nothing, both flags are always written, and the account is
// never written nor compared.
void accountFlags131() {
    const auto flags = [](const Json& record) {
        Temporary root; writeProfile(root.path, record);
        const auto before = detail::readFile(root.path / "Profile" / "profile.json", 1024 * 1024);
        const ProfileStore store(root.path);
        check(detail::readFile(store.path(), 1024 * 1024) == before, "Loading a record writes nothing back");
        return std::pair{store.value().autoName, store.value().autoAvatar};
    };
    auto record = baseline();
    check(flags(record) == std::pair{true, true}, "A 1.3.0 card with the default name follows the account");
    record["name"] = "Endmin";
    check(flags(record) == std::pair{false, true}, "A 1.3.0 card with a typed name keeps it; its picture still follows");
    record["name"] = " Endministrator ";
    check(flags(record) == std::pair{false, true}, "The default-name rule reads the name as stored, before trimming");
    record = baseline(); record["autoName"] = false; record["autoAvatar"] = false;
    check(flags(record) == std::pair{false, false}, "Saved flags are kept (also those an earlier Import from Mac wrote)");
    record["autoName"] = nullptr; record["autoAvatar"] = nullptr;
    check(flags(record) == std::pair{true, true}, "An explicit null means the Mac decodeIfPresent default");
    record["autoName"] = "yes";
    {
        Temporary root; writeProfile(root.path, record);
        rejects([&] { ProfileStore store(root.path); }, "A non-Boolean flag is invalid, as Bool decoding is on the Mac");
    }

    Temporary root; writeProfile(root.path, baseline());
    ProfileStore store(root.path);
    auto value = store.value();
    value.systemAccount.value = SystemAccount{"Ada Lovelace", "1001", "system-1"};
    check(value == store.value() && !store.update(value), "The runtime account is left out of equality: nothing to save");
    value.introduction = "Edited";
    check(store.update(value), "An edit saves");
    const auto bytes = *detail::readFile(store.path(), 1024 * 1024);
    const auto saved = Json::parse(bytes)["profile"];
    check(saved["autoName"].isBool() && saved["autoName"].boolean() && saved["autoAvatar"].isBool() && saved["autoAvatar"].boolean(),
          "Both flags are always written, defaults included");
    check(bytes.find("Ada Lovelace") == std::string::npos && bytes.find("1001") == std::string::npos && bytes.find("system-1") == std::string::npos
          && !saved.contains("systemAccount"), "The account is never written");
    check(!ProfileStore(root.path).value().systemAccount.value, "A reload has no account");

    // Shown values: chosen or synced, then the account, then the stored defaults.
    Profile p = store.value();
    p.systemAccount.value = SystemAccount{"Ada Lovelace", "1001", "system-1"};
    check(p.followsSystemName() && p.displayedName() == "Ada Lovelace" && p.displayedUID() == "1001" && p.avatarKey() == std::optional<std::string>("system-1"),
          "The default card shows the account's name, UID and picture");
    p.gamePlayerID = "778899";
    check(p.displayedUID() == "778899", "A game UID wins over the account's");
    p.playerIDOverride = "42";
    check(p.displayedUID() == "42", "The Player ID override wins over both");
    p.autoName = false;
    check(!p.followsSystemName() && p.displayedName() == "Endministrator", "A chosen default name is kept");
    p.autoName = true; p.name = "Kal'tsit";
    check(!p.followsSystemName() && p.displayedName() == "Kal'tsit", "Any other stored name wins");
    p.autoAvatar = false;
    check(!p.avatarKey(), "Restored default picture: the drawn portrait");
    p.autoAvatar = true; p.avatarFilename = "00000000-0000-4000-8000-000000000001.image";
    check(p.avatarKey() == p.avatarFilename, "A chosen picture wins");
    Profile none = store.value();
    check(none.displayedName() == "Endministrator" && none.displayedUID() == none.uid && !none.avatarKey(), "Without an account: the stored defaults");
    none.systemAccount.value = SystemAccount{std::nullopt, std::nullopt, std::nullopt};
    check(none.displayedName() == "Endministrator" && none.displayedUID() == none.uid, "An empty reading keeps the stored defaults");
}

// Settings record schema for the Windows battery-alert additions (no Mac
// oracle). displayMode and alertMetric are open string choices: "never"
// (Don't display) and "gpu" persist and reload verbatim, as does another
// build's unknown value (its readers fall back); a record without them (an
// older build) takes the Mac defaults; a wrong type is still invalid.
void settingsSchema() {
    Temporary root;
    {
        SettingsStore store(root.path);
        check(store.value() == Settings::defaults() && store.value().string("displayMode") == "whenChargingStarts" &&
              store.value().string("alertMetric") == "battery", "A new settings record starts from the Mac defaults");
        auto next = store.value();
        next.set("displayMode", "never");
        next.set("alertMetric", "gpu");
        check(store.update(next) && !store.update(next), "The Windows choices save once");
    }
    const auto written = detail::readFile(root.path / "settings.json", 1024 * 1024);
    check(written.has_value(), "The settings record is on disk");
    const auto envelope = Json::parse(*written);
    check(envelope["version"].integer() == 1 && envelope["settings"]["displayMode"].string() == "never" &&
          envelope["settings"]["alertMetric"].string() == "gpu", "The v1 record stores Don't display and GPU verbatim");
    {
        const SettingsStore reloaded(root.path);
        check(reloaded.value().string("displayMode") == "never" && reloaded.value().string("alertMetric") == "gpu",
              "Don't display and GPU round-trip across a restart");
    }
    const auto writeSettings = [&](const Json& settings) {
        const auto bytes = Json(Json::Object{{"version", 1}, {"settings", settings}}).encode();
        std::ofstream file(root.path / "settings.json", std::ios::binary | std::ios::trunc);
        file.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
        check(bool(file), "Write the synthetic settings record");
    };
    writeSettings(Json::Object{{"displayMode", "sometimes"}, {"alertMetric", "tpu"}});
    {
        const SettingsStore future(root.path);
        check(future.value().string("displayMode") == "sometimes" && future.value().string("alertMetric") == "tpu" &&
              future.value().string("theme") == "dark", "Another build's unknown choices load verbatim");
    }
    writeSettings(Json::Object{{"theme", "light"}});
    {
        const SettingsStore older(root.path);
        check(older.value().string("displayMode") == "whenChargingStarts" && older.value().string("alertMetric") == "battery" &&
              older.value().string("theme") == "light", "A record without them takes the Mac defaults");
    }
    writeSettings(Json::Object{{"displayMode", 3}});
    rejects([&] { SettingsStore invalid(root.path); }, "A non-string display method is still invalid");
}
// Mac 1.3.0 AppConfiguration keys (Sources/Models.swift:82-91, 228-232,
// 281-287), HUDModuleLayout (HUDNavigationTarget.swift:88-144),
// ProjectionSettings (ProjectionSettings.swift:31-41, 98-101) and decisions
// D2/D3. Hand-written records; no Mac oracle exists for these keys.
void settingsVersion130() {
    Temporary root;
    const auto writeSettings = [&](const Json& settings) {
        const auto bytes = Json(Json::Object{{"version", 1}, {"settings", settings}}).encode();
        std::ofstream file(root.path / "settings.json", std::ios::binary | std::ios::trunc);
        file.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
        check(bool(file), "Write the synthetic settings record");
    };
    const auto defaults = Settings::defaults();
    check(defaults.summonHotkeyEnabled() && !defaults.recordingMode() && defaults.dailyBootLog() && defaults.facilityAlerts() &&
          !defaults.fields.contains("hudModuleOrder") && !defaults.fields.contains("hudHiddenModules") && !defaults.dailyBootLogLastDay() &&
          defaults.moduleLayout().isDefault() && defaults.projection() == ProjectionSettings{} && defaults.orbipomBestScore() == 0,
          "The 1.3.0 defaults: hotkey on, recording off, boot log on, facility alerts on, default layout, pen 12/theme colour");
    // A Windows 1.2.0 record (no 1.3.0 keys) reads with the Mac defaults.
    writeSettings(Json::Object{{"theme", "light"}, {"storageVolume", "\\\\?\\Volume{1}\\"}});
    {
        const SettingsStore older(root.path);
        check(older.value().summonHotkeyEnabled() && older.value().dailyBootLog() && older.value().facilityAlerts() && !older.value().recordingMode() &&
              older.value().moduleLayout().isDefault(), "A Windows 1.2.0 record reads the 1.3.0 defaults");
    }
    // D2: windowsSummonHotkeyDisabled migrates (opposite polarity), never lives
    // in memory, and is written back as a mirror for Windows 1.2.0 readers.
    writeSettings(Json::Object{{"windowsSummonHotkeyDisabled", true}});
    {
        SettingsStore migrated(root.path);
        check(!migrated.value().summonHotkeyEnabled() && !migrated.value().fields.contains("windowsSummonHotkeyDisabled"), "A disabled Windows hotkey becomes summonHotkeyEnabled=false");
        auto next = migrated.value();next.set("recordingMode", true);
        check(migrated.update(next), "The migrated record saves");
    }
    {
        const auto envelope = Json::parse(*detail::readFile(root.path / "settings.json", 1024 * 1024));
        check(envelope["settings"]["windowsSummonHotkeyDisabled"] == Json(true) && envelope["settings"]["summonHotkeyEnabled"] == Json(false) &&
              envelope["settings"]["recordingMode"] == Json(true), "While off, the record mirrors windowsSummonHotkeyDisabled: true");
    }
    // A Windows 1.2.0-style reader (application_display.cpp at 1.2.0: on unless
    // windowsSummonHotkeyDisabled is true) sees the state this build saved.
    const auto legacyEnabled = [&] { const auto envelope = Json::parse(*detail::readFile(root.path / "settings.json", 1024 * 1024));
        const auto& disabled = envelope["settings"]["windowsSummonHotkeyDisabled"]; return !(disabled.isBool() && disabled.boolean()); };
    check(!legacyEnabled(), "Windows 1.2.0 reads the hotkey as off");
    {
        SettingsStore store(root.path);auto next = store.value();
        check(!next.fields.contains("windowsSummonHotkeyDisabled") && !next.summonHotkeyEnabled(), "The mirror reloads as the Mac key only");
        next.set("summonHotkeyEnabled", true);check(store.update(next), "Switch the hotkey back on");
        const auto envelope = Json::parse(*detail::readFile(root.path / "settings.json", 1024 * 1024));
        check(!envelope["settings"].contains("windowsSummonHotkeyDisabled") && envelope["settings"]["summonHotkeyEnabled"] == Json(true) && legacyEnabled(),
              "While on, the legacy key is removed and Windows 1.2.0 reads it as on");
        next.set("summonHotkeyEnabled", false);store.update(next);check(!legacyEnabled(), "Off again: mirrored again");
        check(store.markLaunched() && !legacyEnabled(), "The first-run marker write keeps the mirror");
    }
    writeSettings(Json::Object{{"windowsSummonHotkeyDisabled", true}, {"summonHotkeyEnabled", true}});
    check(SettingsStore(root.path).value().summonHotkeyEnabled(), "A saved summonHotkeyEnabled wins over a stale Windows key");
    writeSettings(Json::Object{{"windowsSummonHotkeyDisabled", false}});
    check(SettingsStore(root.path).value().summonHotkeyEnabled(), "An enabled Windows hotkey stays enabled");
    // D3: layout keys absent = default; string arrays validated; unknown names dropped on read.
    writeSettings(Json::Object{{"hudModuleOrder", Json::Array{"map", "notes", "map", "teleporter"}}, {"hudHiddenModules", Json::Array{"notes", "addApp"}}});
    {
        const SettingsStore store(root.path);
        const auto layout = store.value().moduleLayout();
        check(layout.order.size() == ModuleLayout::configurable.size() && layout.order[0] == "map" && layout.order[1] == "notes" && layout.order[2] == "fileShelf" &&
              layout.hidden == std::vector<std::string>{"notes"} && layout.visible().front() == "map" && layout.restorable("notes") == "map" &&
              layout.restorable("clock") == "clock", "Unknown/repeated names drop, missing modules append, Add App is not configurable");
        check(store.value().fields["hudModuleOrder"].array().size() == 4, "The stored arrays round-trip verbatim until the layout changes");
    }
    writeSettings(Json::Object{{"hudModuleOrder", "notes"}});
    rejects([&] { SettingsStore invalid(root.path); }, "A non-array module order is invalid");
    writeSettings(Json::Object{{"hudHiddenModules", Json::Array{1}}});
    rejects([&] { SettingsStore invalid(root.path); }, "A non-string hidden module is invalid");
    {
        Settings value = Settings::defaults();
        ModuleLayout layout;
        for (const auto name : ModuleLayout::configurable) check(layout.setHidden(name, true) == (name != ModuleLayout::configurable.back()), "Hiding stops at the last visible module");
        check(layout.visible() == std::vector<std::string>{"power"} && !layout.canSetHidden("power", true), "One module always stays visible");
        auto all = ModuleLayout::normalized({}, std::vector<std::string>(ModuleLayout::configurable.begin(), ModuleLayout::configurable.end()));
        check(all.hidden.size() + 1 == ModuleLayout::configurable.size() && !all.isHidden("notes"), "All hidden: the first of the order is shown again");
        layout = {};check(layout.move("power", -4) && layout.order.front() == "power" && !layout.move("power", 0) && layout.move("notes", 99) && layout.order.back() == "notes", "Moves clamp and report no-ops");
        value.setModuleLayout(layout);
        check(value.fields["hudModuleOrder"].array().size() == ModuleLayout::configurable.size() && !value.fields.contains("hudHiddenModules"), "A changed order is stored in full; no hidden key");
        layout.setHidden("reader", true);layout.setHidden("archive", true);value.setModuleLayout(layout);
        check(value.fields["hudHiddenModules"] == Json(Json::Array{"archive", "reader"}), "Hidden modules are stored in list order");
        value.setModuleLayout(ModuleLayout{});
        check(!value.fields.contains("hudModuleOrder") && !value.fields.contains("hudHiddenModules"), "The default layout leaves no keys behind");
    }
    // Display > Modules > Arrange on HUD (HUDModuleLayout.arranging(_:over:)).
    {
        check(!ModuleLayout::listsTarget("") && ModuleLayout::listsTarget("addApp") && ModuleLayout::listsTarget("map") &&
              !ModuleLayout::listsTarget("system") && !ModuleLayout::listsTarget("storage") && !ModuleLayout::listsTarget("clock"),
              "The right-hand list's tiles: modules, saved apps and Add App");
        ModuleLayout layout;
        const auto overModule = layout.arranging("map", std::string_view("fileShelf"));
        check(overModule && overModule->order[1] == "map" && overModule->order[2] == "fileShelf" && overModule->order.size() == ModuleLayout::configurable.size(),
              "Over another module the dragged module takes its place");
        const auto down = layout.arranging("notes", std::string_view("archive"));
        check(down && down->order[2] == "archive" && down->order[3] == "notes", "Dragged down it lands where the target was");
        const std::string first = "app.12345678-1234-1234-1234-ABCDEF012345";
        const std::string second = "app.12345678-1234-1234-1234-ABCDEF012346";
        const ModuleLayout::Shortcuts apps{{first,"Editor"},{second,"Music"}};
        const auto withApps = layout.resolved(apps);
        const auto overModuleApp = withApps.arranging(second, std::string_view("fileShelf"));
        check(overModuleApp && overModuleApp->order[1] == second && overModuleApp->order.back() == first,
              "An app can sit between built-in modules");
        const auto overApp = overModuleApp->arranging("map", second);
        check(overApp && overApp->order[1] == "map" && overApp->order[2] == second, "A module can take an app slot");
        auto saved = Settings::defaults();
        saved.setModuleLayout(*overApp);
        const auto reloaded = saved.moduleLayout();
        check(reloaded == *overApp && reloaded.resolved({{second,"Renamed"},{first,"Editor"}}) == reloaded,
              "Saved positions use identities, independent of names and store order");
        const auto removed = reloaded.resolved({{second,"Renamed"}});
        check(removed.order.back() == "power" && removed.order[2] == second && removed.resolved(apps).order.back() == first,
              "A removed shortcut disappears, a newly added one goes at the end");
        auto legacy = ModuleLayout::normalized({"volume","notes","hotkeys",first,first,"app.bad"}, {"volume",first,"notes"});
        check(legacy.order[0] == "notes" && legacy.order[1] == first && legacy.hidden == std::vector<std::string>{"notes"}
              && legacy.restorable("notes") == "fileShelf" && legacy.restorable("hotkeys") == "system",
              "Only a built-in module can be restored, including after migration");
        const auto overAdd = layout.arranging("map", std::string_view("addApp"));
        check(overAdd && overAdd->order.back() == "map", "Over Add App it goes after the last visible module");
        check(!layout.arranging("power", std::string_view("addApp")) && !layout.arranging("power", std::string_view("")),
              "Dropping the last tile on Add App or an empty slot changes nothing");
        check(!layout.arranging("map", std::nullopt) && !layout.arranging("map", std::string_view("map")) &&
              !layout.arranging("map", std::string_view("system")) && !layout.arranging("addApp", std::string_view("map")) &&
              !layout.arranging("clock", std::string_view("map")), "Nothing under the pointer, itself, a fixed module or no module: no change");
        layout.setHidden("power", true);layout.setHidden("archive", true);
        const auto pastHidden = layout.arranging("notes", std::string_view("addApp"));
        check(pastHidden && pastHidden->order[ModuleLayout::configurable.size()-2] == "notes" && pastHidden->order.back() == "power" && pastHidden->hidden == std::vector<std::string>{"archive", "power"},
              "After the last visible module, ahead of a hidden one; the hidden set is unchanged");
        check(!layout.arranging("archive", std::string_view("map")) && !layout.arranging("map", std::string_view("archive")),
              "Hidden modules never move or act as targets");
    }
    // Daily boot log: consumed once per local day; Restore Defaults keeps the day.
    {
        Settings value = Settings::defaults();
        check(value.consumeDailyBootLog("2026-10-22") && !value.consumeDailyBootLog("2026-10-22") && value.consumeDailyBootLog("2026-10-23") &&
              value.dailyBootLogLastDay() == std::optional<std::string>("2026-10-23"), "The boot log plays on the first open of each day");
        value.set("orbipom.bestScore.v1", std::int64_t{42});value.set("storageVolume", "C:");value.set("recordingMode", true);
        value.setProjection({0x22A6F2, 30, true, false});
        const auto restored = value.restoring(Settings::Scope::system).restoring(Settings::Scope::display);
        check(restored.dailyBootLogLastDay() == value.dailyBootLogLastDay() && restored.orbipomBestScore() == 42 && restored.string("storageVolume") == "C:" &&
              restored.projection() == value.projection() && !restored.recordingMode(), "System and Display Restores reset AppConfiguration and keep the keys outside it");
    }
    // Battery alert method: false shows as Don't display; any choice turns alerts back on.
    {
        Settings value = Settings::defaults();
        value.set("batteryAlertsEnabled", false);value.set("displayMode", "always");
        check(value.batteryAlertMethod() == "never", "batteryAlertsEnabled=false shows as Don't display");
        value.setBatteryAlertMethod("always");
        check(value.batteryAlertMethod() == "always" && value.boolean("batteryAlertsEnabled"), "Choosing a method turns battery alerts back on");
    }
    // projection.settings.v1 read rules.
    {
        check(decodeProjectionSettings(Json::Object{{"color", std::int64_t{0x1FFFA00}}, {"width", 200.}, {"erasing", true}}) == ProjectionSettings{0xFFFA00, 80, true, true},
              "Colour masked, width clamped to 80, background defaults to true");
        check(decodeProjectionSettings(Json::Object{{"color", "red"}, {"width", .2}, {"background", false}}) == ProjectionSettings{std::nullopt, 1, false, false},
              "A non-number colour keeps the theme colour; width clamps to 1");
        check(decodeProjectionSettings(Json("x")) == ProjectionSettings{}, "A non-dictionary takes every default");
        const ProjectionSettings pen{0xE5383B, 24, false, true};
        check(decodeProjectionSettings(encodeProjectionSettings(pen)) == pen && encodeProjectionSettings(pen)["color"].integer() == 0xE5383B, "The pen round-trips");
    }
    // Every 1.3.0 key survives a store round trip, and a Windows 1.2.0-style
    // reader (keys outside its defaults round-trip verbatim) keeps them.
    {
        writeSettings(Json::Object{});
        SettingsStore store(root.path);auto next = store.value();
        next.set("recordingMode", true);next.set("facilityAlerts", false);next.set("dailyBootLog", false);next.consumeDailyBootLog("2026-10-22");
        ModuleLayout layout;layout.move("map", 0);layout.setHidden("reader", true);next.setModuleLayout(layout);next.setProjection({0x8CE03C, 6, false, true});
        check(store.update(next), "Save every 1.3.0 key");
        const SettingsStore reloaded(root.path);
        check(reloaded.value() == next && reloaded.value().moduleLayout() == next.moduleLayout(), "Every 1.3.0 key reloads unchanged");
    }
}
// Mac 1.3.1 settings keys (Sources/Models.swift, HUDOverlayLayout.swift,
// HUDApplicationIcon.swift at 2c047e0). Hand-written records; the typed
// accessors read a missing or wrong-typed value as its default and only a save
// rewrites what the Mac's next save rewrites.
Json settingsFile(const fs::path& root) { return Json::parse(*detail::readFile(root / "settings.json", 1024 * 1024)); }
// A stand-in for String(prefix(n)) counting UTF-8 scalars (the owner passes
// the ICU grapheme rule; these strings have one scalar per Character).
std::string scalarPrefix(std::string_view text, std::size_t count) {
    std::size_t end = 0;
    for (std::size_t seen = 0; end < text.size() && seen < count; ++seen)
        do ++end; while (end < text.size() && (static_cast<unsigned char>(text[end]) & 0xC0) == 0x80);
    return std::string(text.substr(0, end));
}
// HUDSettingsScope and AppConfiguration.restoring / the controllers' isDefault
// (Mac Tests/SettingsTests.swift's scoped Restore and Mirror checks).
void restoreScopes131() {
    using S = Settings::Scope;
    // Every saved key belongs to exactly one of System, Display (HUD elements
    // inside it) or no Restore. The record is a JSON bag, so there is no
    // struct to count (the Mac Mirror check): the keys come from the code
    // instead. defaults() gives the keys always written, and every typed
    // setter is run with a value that writes its key, so a new default key or
    // a setter's new key fails here. Keys the Windows owners write by name
    // through set() alone are the only ones listed by hand.
    const auto defaults = Settings::defaults();
    Settings written = defaults;
    written.setChargeBarLength(.5);
    OverlayLayout placed;placed.showsSanity = false;placed.openModule = "map";written.setOverlayLayout(placed);
    auto hiddenModules = written.moduleLayout();hiddenModules.move(hiddenModules.order[0], 1);hiddenModules.setHidden("archive", true);written.setModuleLayout(hiddenModules);
    written.setProjection({0x22A6F2, 30, true, false});
    written.consumeDailyBootLog("2026-11-07");
    written.setBootLog(BootLogMode::everyOpen);
    written.setLowPowerVisualMode(LowPowerMode::onBattery);
    written.setBatteryAlertMethod("always");
    for (const auto key : {"windowsDisplayID", "windowsDisplayName", "windowsSummonShortcut", "storageVolume", "orbipom.bestScore.v1"}) written.set(key, "set by name");
    const auto listed = [](std::string_view key) { return std::count_if(scopedSettings.begin(), scopedSettings.end(), [&](const ScopedSetting& s) { return s.key == key; }); };
    for (const auto& [key, value] : written.fields.object()) check(listed(key) == 1, "Every written key is in exactly one scope row: " + key);
    check(scopedSettings.size() == written.fields.object().size(),
          "Every scope row is a key defaults(), a typed setter or a by-name Windows owner writes (no stale rows)");
    for (const auto scope : {S::system, S::display, S::hudElements}) check(defaults.isDefault(scope) && defaults.restoring(scope) == defaults, "The defaults are at the defaults in every scope");

    // Everything changed (Mac "everything"), plus the Windows-only keys.
    Settings everything = defaults;
    for (const auto& [key, value] : std::vector<std::pair<std::string, Json>>{{"displayMode", "never"}, {"displayDuration", 9}, {"accentHex", "6EDFE8"},
             {"theme", "light"}, {"scale", 1.2}, {"placement", "custom"}, {"customScreenID", 5}, {"customPositionX", .2}, {"customPositionY", .3},
             {"language", "english"}, {"hudScale", 1.5}, {"hudOffsetX", .1}, {"hudOffsetY", .1}, {"parallaxIntensity", .5}, {"perspectiveIntensity", .5}, {"levelHUD", true},
             {"backgroundDarkness", .2}, {"blurAmount", .1}, {"reduceMotion", true}, {"ambientAnimation", false}, {"closeOnFocusLost", false},
             {"openOnActiveDisplay", false}, {"hudDisplayUUID", makeUUID()}, {"hudDisplayName", "Fixture"}, {"launchAtLogin", false}, {"opensHUDAtLaunch", true},
             {"batteryAlertsEnabled", false}, {"lowPowerVisualMode", true}, {"applicationIcon", "babel"}, {"clockFormat", "twelveHour"},
             {"clockStyle", "dial"}, {"centerLogo", "custom"}, {"centerLogoRevision", makeUUID()}, {"alertMetric", "gpu"}, {"recordingMode", true},
             {"pointerStyle", "custom"}, {"pointerRevision", makeUUID()}, {"pointerClickX", .3}, {"pointerClickY", .7}, {"todoTextSize", 15},
             {"dailyBootLog", false}, {"facilityAlerts", false}, {"showsCloseHint", false}, {"summonShortcut", Json::Object{{"keyCode", 12}, {"modifiers", 3}}},
             {"summonHotkeyEnabled", false}, {"devicePopupEnabled", false}, {"windowsDisplayID", "DISPLAY-B"}, {"windowsDisplayName", "Studio"},
             {"windowsSummonShortcut", Json::Object{{"virtualKey", 0x77}, {"modifiers", 3}}}, {"storageVolume", "D:"}, {"orbipom.bestScore.v1", 71},
             {"dailyBootLogLastDay", "2026-11-07"}, {"clipboardHistorySize", 50}, {"nowPlayingFillsCover", true}, {"futurePrivatePreference", 42}})
        everything.set(key, value);
    everything.setChargeBarLength(.7);everything.setProjection({0x22A6F2, 30, true, false});
    everything.setBootLog(BootLogMode::everyOpen);everything.setLowPowerVisualMode(LowPowerMode::onBattery);
    auto modules = everything.moduleLayout();modules.move(modules.order[0], 1);everything.setModuleLayout(modules);
    auto overlay = everything.overlayLayout();overlay.showsSanity = false;overlay.showsChargeBadge = false;overlay.openModule = "hotkeys";overlay.title = {30, 4, 1.2};everything.setOverlayLayout(overlay);
    for (const auto scope : {S::system, S::display, S::hudElements}) check(!everything.isDefault(scope), "Each scope reports settings to restore");
    // Restoring a scope never touches a key outside it.
    for (const auto scope : {S::system, S::display, S::hudElements}) {
        const auto restored = everything.restoring(scope);
        for (const auto& [key, owner] : scopedSettings) {
            const bool inside = owner && (*owner == scope || (scope == S::display && *owner == S::hudElements));
            if (!inside) check(restored.fields[key] == std::as_const(everything.fields)[key], "A Restore keeps every key outside its scope: " + std::string(key));
        }
        check(restored.isDefault(scope) && restored.fields["futurePrivatePreference"] == Json(42), "A restored scope is at its defaults; an unknown key is kept");
    }
    auto keptOnly = defaults;
    for (const auto key : {"summonShortcut", "summonHotkeyEnabled", "devicePopupEnabled", "windowsSummonShortcut", "storageVolume", "projection.settings.v1",
                           "orbipom.bestScore.v1", "dailyBootLogLastDay", "clipboardHistorySize", "nowPlayingFillsCover", "futurePrivatePreference"}) keptOnly.set(key, std::as_const(everything.fields)[key]);
    check(everything.restoring(S::system).restoring(S::display) == keptOnly && keptOnly.clipboardHistorySize() == 50 && keptOnly.nowPlayingFillsCover(),
          "System and Display together restore every setting except the hotkey, the device popup, the clipboard history size, Now Playing's Fill cover and the keys outside AppConfiguration");
    const auto system = everything.restoring(S::system), display = everything.restoring(S::display), elements = everything.restoring(S::hudElements);
    check(system.string("language") == "system" && system.fields["windowsDisplayID"].isNull() && !system.fields.contains("windowsDisplayName") &&
          system.fields["hudDisplayUUID"].isNull() && system.moduleLayout() == everything.moduleLayout() && system.string("theme") == "light" &&
          !system.opensHUDAtLaunch() && display.opensHUDAtLaunch(),
          "System resets the System page (Open the HUD at launch too) and the Windows display, and keeps Modules and Display; Display keeps Open the HUD at launch");
    OverlayLayout openOnKept;openOnKept.openModule = "system";
    check(elements.overlayLayout() == openOnKept && elements.facilityAlerts() && elements.moduleLayout() == everything.moduleLayout() &&
          elements.string("theme") == "light" && elements.chargeBarLength() == std::optional(.7) && !elements.showsCloseHint() && elements.levelHUD() &&
          elements.restoring(S::display) == display, "HUD elements keeps Open on, Modules and the rest of Display; it is part of Display");
    check(!display.fields.contains("hudOverlayLayout") && !display.fields.contains("chargeBarLength") && display.moduleLayout().isDefault() &&
          !display.fields.contains("hudModuleOrder") && display.applicationIcon() == "endfield" && display.showsCloseHint() && !display.levelHUD() && display.facilityAlerts() &&
          display.bootLog() == BootLogMode::daily && !display.fields.contains("bootLogExtension") &&
          display.lowPowerVisualMode() == LowPowerMode::off && !display.fields.contains("lowPowerVisualModeExtension") &&
          display.pointerStyle() == "endfield" && !display.pointerRevision() && display.pointerClickX() == 0 && display.pointerClickY() == 0 &&
          display.todoTextSize() == 11 && system.todoTextSize() == 15 &&
          system.pointerStyle() == "custom" && system.pointerClickY() == .7 &&
          display.string("language") == "english" && display.string("windowsDisplayID") == "DISPLAY-B" &&
          display.fields["customScreenID"].isNull(), "Display resets Open on, Modules, HUD elements, the bar, the icon, Boot log, Low Power, the close hint, the pointer and the TODO text size; System stays");
    auto onlyOpenOn = defaults;OverlayLayout chosen;chosen.openModule = "map";onlyOpenOn.setOverlayLayout(chosen);
    check(onlyOpenOn.isDefault(S::hudElements) && !onlyOpenOn.isDefault(S::display), "Open on alone is a Display change, not a HUD elements change");

    // isDefault compares typed values, never JSON tokens.
    Temporary root;
    const auto bytes = std::string(R"({"version":1,"settings":{"hudScale":1.0,"backgroundDarkness":0.630,"blurAmount":7.5e-1,"displayDuration":3.00,)"
                                   R"("customPositionX":5E-1,"scale":1.0,"accentHex":"fad41f","applicationIcon":"endfield","language":"system",)"
                                   R"("hudModuleOrder":["notes","fileShelf","clipboard","archive","mediaAssembly","minigame","nowPlaying","volume",)"
                                   R"("projection","reader","workMode","calendar","map","oem","eventLog","profile","account","power"],"hudHiddenModules":[],)"
                                   R"("hudOverlayLayout":{"title":{"x":0.0,"y":-0,"size":1.00},"titleText":"  ","openModule":"addApp"}}})");
    std::ofstream(root.path / "settings.json", std::ios::binary).write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
    {
        const SettingsStore store(root.path);
        check(store.value().fields["hudScale"] != defaults.fields["hudScale"] && store.value().fields["backgroundDarkness"] != defaults.fields["backgroundDarkness"],
              "The saved tokens differ from the default tokens");
        check(store.value().isDefault(S::display) && store.value().isDefault(S::system) && store.value().isDefault(S::hudElements),
              "Numbers saved as 1.0, 0.630 or 7.5e-1, a lower-case accent, empty module lists and a default layout are at the defaults");
    }
    Settings battery = defaults;battery.set("applicationIcon", "battery");
    check(!battery.isDefault(S::display), "The watch read from \"battery\" is not the default icon");
    battery.set("applicationIcon", "watch");Settings saved = defaults;saved.set("applicationIcon", "battery");
    check(battery.restoring(S::display) == defaults && saved.restoring(S::display).string("applicationIcon") == "endfield", "Display restores the Endfield icon");
    Settings length = defaults;length.set("chargeBarLength", -2);
    check(length.isDefault(S::display), "An unusable length reads as nil, which is the default");
    // Values the readers show as the defaults compare as the defaults, as the
    // Mac decoders and AppConfiguration.normalized read them.
    Settings shown = defaults;
    for (const auto& [key, value] : std::vector<std::pair<std::string, Json>>{{"clockStyle", "futureStyle"}, {"centerLogo", "futureLogo"},
             {"alertMetric", "futureMetric"}, {"displayMode", "futureMode"}, {"accentHex", "fad41f"}, {"centerLogoRevision", "not a revision"},
             {"showsCloseHint", "on"}, {"levelHUD", "yes"}})
        shown.set(key, value);
    check(shown.isDefault(S::display), "Unknown choices read as the defaults, as do an invalid revision and a non-Boolean close hint");
    shown.set("clockStyle", "dial");check(!shown.isDefault(S::display), "A known choice that is not the default is a change");
    shown = defaults;shown.set("centerLogoRevision", "0f9e8d7c-6b5a-4938-a7b6-c5d4e3f2a1b0");
    check(!shown.isDefault(S::display), "A valid revision is a change");
    Settings monitor = defaults;monitor.set("hudDisplayUUID", "not a display");monitor.set("hudDisplayName", "Studio");
    check(monitor.isDefault(S::system), "An invalid display UUID is nil, and its name with it");
    monitor.set("hudDisplayUUID", "0f9e8d7c-6b5a-4938-a7b6-c5d4e3f2a1b0");
    check(!monitor.isDefault(S::system), "A valid display UUID is a change");
    monitor.set("hudDisplayUUID", nullptr);monitor.set("hudDisplayName", nullptr);check(monitor.isDefault(S::system), "No display is the default");
}
// HUDOverlayLayout: Stored decoding, normalization, the default removal.
void overlayLayout131(const std::function<void(const Json&)>& writeSettings, const fs::path& root) {
    using L = OverlayLayout;
    check(ModuleLayout::openable.size() == 23 && ModuleLayout::isOpenable("oem") && ModuleLayout::openable[0] == "system" && ModuleLayout::openable[5] == "activityMonitor" &&
          ModuleLayout::openable[6] == "notes" && ModuleLayout::openable.back() == "power" && !ModuleLayout::isOpenable("addApp") &&
          ModuleLayout::isModule("addApp") && !ModuleLayout::isOpenable("hotkeys") && ModuleLayout::fixed[2] == "volume" && !ModuleLayout::isModule("clock"),
          "Openable modules: the fixed six, then the configurable list; Add App is a module but never openable");
    const L defaults;
    check(Settings::defaults().overlayLayout() == defaults && defaults.isDefault() && !Settings::defaults().fields.contains("hudOverlayLayout") &&
          defaults.shownTitle() == "ENDFIELDHUD" && defaults.shownSubtitle() == "SYSTEM INTERFACE" && !defaults.openModule &&
          defaults.title == L::Placement{0, 0, 1} && defaults.showsTitle && defaults.showsSanity && defaults.showsChargeBadge, "The layout's defaults; no key");
    // cleanText: one line, trimmed, at most 24 Characters.
    check(L::cleanText("  Rhodes \n\n\t Island  \r\n") == "Rhodes Island" && L::cleanText(" \n \u3000") == "" &&
          L::cleanText("a\xE2\x80\xA8" "b\xC2\x85" "c") == "a b c" && L::cleanText("\xC2\xA0x\xC2\xA0") == "x",
          "Lines split on Swift newlines, trimmed of Swift whitespace, joined by one space");
    check(L::cleanText("ABCDEFGHIJKLMNOPQRSTUVWXYZ", scalarPrefix) == "ABCDEFGHIJKLMNOPQRSTUVWX" &&
          L::cleanText("ABCDEFGHIJKLMNOPQRSTUVWXYZ") == "ABCDEFGHIJKLMNOPQRSTUVWXYZ" &&
          L::cleanText("\xE7\xBB\x88\xE6\x9C\xAB\xE5\x9C\xB0\n\xE5\x9C\xB0", [](std::string_view t, std::size_t n) { return scalarPrefix(t, n == 24 ? 2 : n); }) == "\xE7\xBB\x88\xE6\x9C\xAB",
          "The 24-Character cut goes through the owner's prefix rule");
    // Decoding mirrors JSONDecoder: missing and null read as defaults.
    Settings value = Settings::defaults();
    const auto read = [&](const Json& stored) { value.set("hudOverlayLayout", stored); return value.overlayLayout(scalarPrefix); };
    auto expected = defaults;expected.title = {12, -8, 1};expected.sanity = {0, 0, 1.5};expected.showsSanity = false;expected.titleText = "Talos II";expected.openModule = "system";
    check(read(Json::Object{{"title", Json::Object{{"x", 12}, {"y", -8}}}, {"sanity", Json::Object{{"size", 1.5}, {"x", nullptr}}}, {"alerts", nullptr},
                             {"showsSanity", false}, {"showsTitle", nullptr}, {"titleText", " Talos II "}, {"openModule", "hotkeys"}, {"future", 7}}) == expected,
          "Missing and null fields read as defaults; unknown members are ignored; text is cleaned");
    check(read(Json::Object{{"title", Json::Object{{"x", 5000}, {"y", -4000}, {"size", .1}}}, {"alerts", Json::Object{{"size", 9}}}}).title == L::Placement{1000, -1000, .5} &&
          value.overlayLayout().alerts.size == 2, "Offsets clamp to 1000 and sizes to 0.5...2");
    check(!read(Json::Object{{"openModule", "addApp"}}).openModule && !read(Json::Object{{"openModule", "teleporter"}}).openModule &&
          read(Json::Object{{"openModule", "activityMonitor"}}).openModule == std::optional<std::string>("activityMonitor"),
          "Open on keeps an openable module; Add App and unknown names read as Last opened");
    check(!read(Json::Object{{"showsChargeBadge", false}}).showsChargeBadge && read(Json::Object{{"showsChargeBadge", nullptr}}).showsChargeBadge,
          "Show power bar reads from showsChargeBadge; missing or null shows the bar");
    for (const auto& bad : {Json(Json::Object{{"showsTitle", 1}}), Json(Json::Object{{"showsChargeBadge", "off"}}), Json(Json::Object{{"title", Json::Object{{"x", "4"}}}}), Json(Json::Object{{"sanity", 2}}),
                            Json(Json::Object{{"titleText", Json::Array{}}}), Json(Json::Object{{"openModule", 3}}), Json("layout"), Json(Json::Array{})}) {
        auto mixed = bad;if (mixed.isObject()) mixed["showsSanity"] = false;
        check(read(mixed) == defaults, "A wrong-typed field drops the whole layout to the defaults");
    }
    // Writing: normalized; removed while it holds the defaults.
    auto layout = defaults;layout.alerts = {-20, 30, 3};layout.subtitleText = "\n  RHODES  ";layout.openModule = "addApp";
    value.setOverlayLayout(layout);
    check(value.fields["hudOverlayLayout"] == Json(Json::Object{{"title", Json::Object{{"x", 0}, {"y", 0}, {"size", 1}}}, {"sanity", Json::Object{{"x", 0}, {"y", 0}, {"size", 1}}},
              {"alerts", Json::Object{{"x", -20}, {"y", 30}, {"size", 2}}}, {"showsTitle", true}, {"showsSanity", true}, {"showsChargeBadge", true}, {"titleText", ""}, {"subtitleText", "RHODES"}}),
          "Every field is written normalized, except a nil Open on");
    auto hidden = defaults;hidden.showsChargeBadge = false;value.setOverlayLayout(hidden);
    check(value.fields["hudOverlayLayout"]["showsChargeBadge"] == Json(false) && !value.overlayLayout().showsChargeBadge, "Show power bar off keeps a layout key");
    layout.openModule = "map";value.setOverlayLayout(layout);
    check(value.fields["hudOverlayLayout"]["openModule"] == Json("map"), "Open on is written when chosen");
    auto blank = defaults;blank.titleText = " \n ";blank.title.size = std::nan("");
    value.setOverlayLayout(blank);
    check(!value.fields.contains("hudOverlayLayout"), "A layout that normalizes to the defaults leaves no key");
    // A wrong-typed layout leaves the rest of settings.json loading; the
    // next save removes it (the Mac saves the defaults it read).
    writeSettings(Json::Object{{"theme", "light"}, {"hudOverlayLayout", Json::Object{{"showsSanity", "off"}}}});
    {
        SettingsStore store(root);
        check(store.value().string("theme") == "light" && store.value().overlayLayout() == defaults &&
              settingsFile(root)["settings"]["hudOverlayLayout"]["showsSanity"] == Json("off"), "A bad layout reads as the defaults and loads the record unchanged");
        auto next = store.value();next.set("recordingMode", true);
        check(store.update(next) && !settingsFile(root)["settings"].contains("hudOverlayLayout") && !store.value().fields.contains("hudOverlayLayout"),
              "The next save removes the unusable layout");
        next = store.value();auto placed = defaults;placed.sanity = {40, 10, 1.25};placed.showsTitle = false;next.setOverlayLayout(placed);
        check(store.update(next) && SettingsStore(root).value().overlayLayout() == placed, "A layout round-trips through the store");
    }
    // The store's Character rule cuts the text on every save, as the Mac
    // HUDOverlayLayout.save stores cleanText's 24 Characters.
    const std::string longTitle = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123";
    writeSettings(Json::Object{{"hudOverlayLayout", Json::Object{{"titleText", longTitle}, {"subtitleText", " Rhodes \n Island "}}}});
    {
        SettingsStore store(root, scalarPrefix);
        check(settingsFile(root)["settings"]["hudOverlayLayout"]["titleText"] == Json(longTitle), "Loading a long title writes nothing");
        auto next = store.value();next.set("recordingMode", true);
        check(store.update(next) && settingsFile(root)["settings"]["hudOverlayLayout"]["titleText"] == Json("ABCDEFGHIJKLMNOPQRSTUVWX") &&
              settingsFile(root)["settings"]["hudOverlayLayout"]["subtitleText"] == Json("Rhodes Island") &&
              store.value().overlayLayout().titleText == "ABCDEFGHIJKLMNOPQRSTUVWX", "The next save stores the title cut to 24 Characters");
    }
}
void settingsVersion131() {
    Temporary root;
    const auto writeSettings = [&](const Json& settings) {
        const auto bytes = Json(Json::Object{{"version", 1}, {"settings", settings}}).encode();
        std::ofstream file(root.path / "settings.json", std::ios::binary | std::ios::trunc);
        file.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
        check(bool(file), "Write the synthetic settings record");
    };
    // chargeBarLength: absent is the classic bar; finite > 0 reads min(1, v).
    {
        const auto defaults = Settings::defaults();
        check(!defaults.fields.contains("chargeBarLength") && !defaults.chargeBarLength() && defaults.showsCloseHint() &&
              defaults.fields["showsCloseHint"] == Json(true), "Defaults: the classic bar (no key) and the close hint on");
        Settings value = defaults;
        const auto read = [&](const Json& stored) { value.set("chargeBarLength", stored); return value.chargeBarLength(); };
        check(read(.5) == std::optional(.5) && read(1) == std::optional(1.) && read(7.25) == std::optional(1.) && !read(0) && !read(-.2) &&
              !read("0.5") && !read(true) && !read(nullptr), "A length reads min(1, v) when finite and above 0, otherwise nil");
        value.setChargeBarLength(.4);check(value.fields["chargeBarLength"] == Json(.4), "A length is written when set");
        value.setChargeBarLength(3);check(value.fields["chargeBarLength"] == Json(1), "A length is written normalized");
        for (const double bad : {0., -1., std::nan(""), std::numeric_limits<double>::infinity()}) {
            value.setChargeBarLength(.4);value.setChargeBarLength(bad);
            check(!value.fields.contains("chargeBarLength"), "A length that is not finite and above 0 removes the key");
        }
        value.setChargeBarLength(.4);value.setChargeBarLength(std::nullopt);
        check(!value.fields.contains("chargeBarLength"), "nil removes the key");
        value.set("showsCloseHint", false);check(!value.showsCloseHint(), "The close hint switches off");
        value.fields.erase("showsCloseHint");check(value.showsCloseHint(), "A missing close hint reads as on");
    }
    // A 1.3.0 record (no 1.3.1 keys) reads the defaults; a bad length loads
    // unchanged and the next save of any setting stores it normalized.
    writeSettings(Json::Object{{"theme", "light"}, {"chargeBarLength", 4}});
    {
        SettingsStore store(root.path);
        check(store.value().showsCloseHint() && store.value().chargeBarLength() == std::optional(1.) &&
              settingsFile(root.path)["settings"]["chargeBarLength"] == Json(4), "Loading reads the length as 1 and writes nothing");
        check(!store.update(store.value()), "An update that changes nothing writes nothing");
        auto next = store.value();next.set("recordingMode", true);
        check(store.update(next) && settingsFile(root.path)["settings"]["chargeBarLength"] == Json(1) &&
              store.value().fields["chargeBarLength"] == Json(1), "The next save stores the length normalized");
    }
    writeSettings(Json::Object{{"chargeBarLength", "wide"}, {"showsCloseHint", false}});
    {
        SettingsStore store(root.path);
        check(!store.value().chargeBarLength() && !store.value().showsCloseHint() && settingsFile(root.path)["settings"]["chargeBarLength"] == Json("wide"),
              "A wrong-typed length reads as the classic bar and the rest of the record loads");
        auto next = store.value();next.set("theme", "light");
        check(store.update(next) && !settingsFile(root.path)["settings"].contains("chargeBarLength") && !settingsFile(root.path)["settings"]["showsCloseHint"].boolean(),
              "The next save removes the unusable length and keeps the close hint off");
    }
    // A non-Boolean close hint reads as on and the record loads (its typed
    // reader handles it; validateSettings does not reject 1.3.1 keys). The
    // next save stores the Boolean read.
    writeSettings(Json::Object{{"showsCloseHint", "no"}, {"theme", "light"}});
    {
        SettingsStore store(root.path);
        check(store.value().showsCloseHint() && store.value().string("theme") == "light" && settingsFile(root.path)["settings"]["showsCloseHint"] == Json("no"),
              "A non-Boolean close hint reads as on, the record loads and nothing is written");
        check(!store.update(store.value()), "An update that changes nothing keeps the saved value");
        auto next = store.value();next.set("recordingMode", true);
        check(store.update(next) && settingsFile(root.path)["settings"]["showsCloseHint"] == Json(true) && store.value().fields["showsCloseHint"] == Json(true),
              "The next save stores the close hint as on");
    }
    // Display > Level HUD (levelHUD, Mac 229da501): off by default, absent or
    // non-Boolean reads as false, next save stores the Boolean, and applied tilt
    // intensities read as 0 while on without changing the stored values.
    {
        Settings value = Settings::defaults();
        check(!value.levelHUD() && value.fields["levelHUD"] == Json(false) && value.appliedParallaxIntensity() == 1 && value.appliedPerspectiveIntensity() == 1,
              "Level HUD defaults off and leaves both applied tilt intensities unchanged");
        value.set("parallaxIntensity", 1.4); value.set("perspectiveIntensity", .8); value.set("levelHUD", true);
        check(value.levelHUD() && value.appliedParallaxIntensity() == 0 && value.appliedPerspectiveIntensity() == 0 &&
              value.number("parallaxIntensity") == 1.4 && value.number("perspectiveIntensity") == .8,
              "Level HUD on zeroes applied tilt intensities while keeping stored values");
        value.fields.erase("levelHUD");
        check(!value.levelHUD() && value.appliedParallaxIntensity() == 1.4 && value.appliedPerspectiveIntensity() == .8,
              "A missing levelHUD reads as off");
    }
    // Now Playing's Fill cover (nowPlayingFillsCover, Mac af4924dc): off by
    // default; absent or non-Boolean reads as off.
    {
        Settings value = Settings::defaults();
        check(!value.nowPlayingFillsCover() && value.fields["nowPlayingFillsCover"] == Json(false), "Fill cover defaults off");
        value.set("nowPlayingFillsCover", true);
        check(value.nowPlayingFillsCover(), "Fill cover on");
        value.set("nowPlayingFillsCover", "yes");
        check(!value.nowPlayingFillsCover(), "A non-Boolean Fill cover reads as off");
        value.fields.erase("nowPlayingFillsCover");
        check(!value.nowPlayingFillsCover(), "A missing Fill cover reads as off");
    }
    {
        const auto defaults = Settings::defaults();
        check(defaults.volumeOnRim() && defaults.brightnessOnRim(), "Rim controls default on");
        auto legacy = defaults;
        legacy.fields.erase("volumeOnRim"); legacy.fields.erase("brightnessOnRim");
        check(legacy.volumeOnRim() && legacy.brightnessOnRim(), "Old settings keep both rim controls");
        legacy.set("volumeOnRim", "false"); legacy.set("brightnessOnRim", 0);
        check(legacy.volumeOnRim() && legacy.brightnessOnRim(), "Non-Boolean rim preferences use the default");
    }
    writeSettings(Json::Object{{"levelHUD", "yes"}, {"theme", "light"}});
    {
        SettingsStore store(root.path);
        check(!store.value().levelHUD() && store.value().string("theme") == "light" && settingsFile(root.path)["settings"]["levelHUD"] == Json("yes"),
              "A non-Boolean levelHUD reads as off, the record loads and nothing is written");
        check(!store.update(store.value()), "An update that changes nothing keeps the saved levelHUD token");
        auto next = store.value(); next.set("recordingMode", true);
        check(store.update(next) && settingsFile(root.path)["settings"]["levelHUD"] == Json(false) && store.value().fields["levelHUD"] == Json(false),
              "The next save normalizes levelHUD to its Boolean");
    }
    // Display > Pointer (Mac 59413264): the Endfield pointer clicking at its top
    // left by default; an unknown style reads as Endfield, a revision is
    // canonical or none, a click point is clamped to 0...1 and anything else
    // reads as 0, and the next save stores them as read.
    {
        Settings value = Settings::defaults();
        check(value.pointerStyle() == "endfield" && !value.pointerRevision() && value.pointerClickX() == 0 && value.pointerClickY() == 0,
              "The Endfield pointer clicks at its top left by default");
        value.set("pointerStyle", "futureStyle"); value.set("pointerRevision", "0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d");
        value.set("pointerClickX", 1.5); value.set("pointerClickY", "x");
        check(value.pointerStyle() == "endfield" && value.pointerRevision() == std::optional<std::string>("0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D") &&
              value.pointerClickX() == 1 && value.pointerClickY() == 0 && value.number("pointerClickY") == 0,
              "Unknown styles read as Endfield, revisions are canonical, click points are clamped and a non-number reads as 0");
        value.set("pointerRevision", "not a revision");
        check(!value.pointerRevision(), "A revision that is not a UUID is none");
    }
    writeSettings(Json::Object{{"pointerClickX", "x"}, {"pointerStyle", 7}, {"theme", "light"}});
    {
        SettingsStore store(root.path);
        check(store.value().pointerClickX() == 0 && store.value().pointerStyle() == "endfield" && store.value().string("theme") == "light",
              "Pointer values of another type read as the defaults and the record loads");
        auto next = store.value(); next.set("recordingMode", true);
        check(store.update(next) && settingsFile(root.path)["settings"]["pointerClickX"] == Json(0) && settingsFile(root.path)["settings"]["pointerStyle"] == Json("endfield"),
              "The next save stores the pointer as read");
    }
    // Display > TODO note text size (todoTextSize, Mac 0e14a7f9): 11, 13 or 15,
    // 11 by default; anything else reads and stores as 11.
    {
        Settings value = Settings::defaults();
        check(value.todoTextSize() == 11, "TODO notes use 11 pt by default");
        value.setTodoTextSize(15); check(value.todoTextSize() == 15, "A chosen TODO text size reads back");
        value.set("todoTextSize", 14); check(value.todoTextSize() == 11, "A size outside 11 / 13 / 15 reads as 11");
        value.setTodoTextSize(12); check(value.fields["todoTextSize"] == Json(11), "A size outside the choices stores 11");
    }
    // The Clipboard header's history size (clipboardHistorySize, Mac de76d32c):
    // 10 by default, one of 10 / 25 / 50 / 100; another type or number reads as
    // 10 and the record loads; the next save stores the size read.
    {
        Settings value = Settings::defaults();
        check(value.clipboardHistorySize() == 10, "The clipboard history keeps 10 records by default");
        value.setClipboardHistorySize(25);check(value.clipboardHistorySize() == 25, "A chosen size reads back");
        value.setClipboardHistorySize(30);check(value.clipboardHistorySize() == 10, "A size outside the choices stores 10");
    }
    writeSettings(Json::Object{{"clipboardHistorySize", "25"}, {"theme", "light"}});
    {
        SettingsStore store(root.path);
        check(store.value().clipboardHistorySize() == 10 && store.value().string("theme") == "light" &&
              settingsFile(root.path)["settings"]["clipboardHistorySize"] == Json("25"),
              "A history size that is not a number reads as 10, the record loads and nothing is written");
        auto next = store.value(); next.set("recordingMode", true);
        check(store.update(next) && settingsFile(root.path)["settings"]["clipboardHistorySize"] == Json(10), "The next save stores the size read");
        next = store.value(); next.setClipboardHistorySize(100);
        check(store.update(next) && SettingsStore(root.path).value().clipboardHistorySize() == 100, "A chosen size is saved and read back");
    }
    overlayLayout131(writeSettings, root.path);
    // applicationIcon: a saved "battery" reads as the watch, loads unchanged
    // and is stored as "watch" by the next save of any key.
    {
        Settings value = Settings::defaults();
        check(value.applicationIcon() == "endfield", "The default app icon");
        value.set("applicationIcon", "battery");check(value.applicationIcon() == "watch", "The retired battery icon reads as the watch");
        value.set("applicationIcon", "babel");check(value.applicationIcon() == "babel", "Other icons read as saved");
        value.fields.erase("applicationIcon");check(value.applicationIcon() == "endfield", "A missing icon reads as Endfield");
    }
    writeSettings(Json::Object{{"applicationIcon", "battery"}, {"theme", "light"}});
    {
        SettingsStore store(root.path);
        check(store.value().applicationIcon() == "watch" && store.value().string("applicationIcon") == "battery" &&
              settingsFile(root.path)["settings"]["applicationIcon"] == Json("battery"), "Loading reads the watch and rewrites nothing");
        check(!store.update(store.value()), "An update that changes nothing keeps \"battery\" on disk");
        auto next = store.value();next.set("closeOnFocusLost", false);
        check(store.update(next) && settingsFile(root.path)["settings"]["applicationIcon"] == Json("watch") && store.value().string("applicationIcon") == "watch",
              "The next update of any key stores \"watch\" in the file and in the store's value");
        const SettingsStore reloaded(root.path);
        check(reloaded.value().string("applicationIcon") == "watch" && !reloaded.value().boolean("closeOnFocusLost"), "The watch reloads");
    }
    // hudLastOpenedModule and hudOverlaySanityMigrated live beside the record
    // (like hasLaunched): saving them changes no setting.
    writeSettings(Json::Object{{"theme", "light"}});
    {
        SettingsStore store(root.path);
        const auto record = store.value();
        check(store.lastOpenedModule() == "map" && !store.sanityMigrated(), "The first open shows Map; the migration has not run");
        check(store.saveLastOpenedModule("calendar") && !store.saveLastOpenedModule("calendar") && store.lastOpenedModule() == "calendar" &&
              store.value() == record, "The last module is written only when it changes, beside the record");
        check(store.saveLastOpenedModule("addApp") && store.saveLastOpenedModule("hotkeys"), "Any module can be the last one");
        rejects([&] { store.saveLastOpenedModule("teleporter"); }, "A name that is not a module is refused");
        check(store.markSanityMigrated() && !store.markSanityMigrated() && store.sanityMigrated() && store.value() == record, "The migration flag is set once");
        const auto file = settingsFile(root.path);
        check(file["hudLastOpenedModule"] == Json("system") && file["hudOverlaySanityMigrated"] == Json(true) && !file["settings"].contains("hudLastOpenedModule") &&
              !file["settings"].contains("hudOverlaySanityMigrated") && file["settings"]["theme"] == Json("light"), "Both keys sit in the envelope, outside the record");
        auto next = store.value();next.set("theme", "dark");check(store.update(next), "A settings save");
        const SettingsStore reloaded(root.path);
        check(reloaded.lastOpenedModule() == "system" && reloaded.sanityMigrated() && reloaded.value().string("theme") == "dark", "A settings save keeps both keys");
    }
    // Saving one of them sets only that key (the Mac sets one defaults key):
    // the stored record is written back as stored, never through the save
    // transforms (no watch for "battery", no layout cut, no hotkey mirror,
    // no defaults added). The next ordinary save still applies them.
    {
        const auto longText = std::string(30, 'A');
        const Json record = Json::Object{{"applicationIcon", "battery"}, {"windowsSummonHotkeyDisabled", false}, {"hudScale", Json::parse("1.0")},
            {"hudOverlayLayout", Json::Object{{"titleText", longText}}}};
        writeSettings(record);
        SettingsStore store(root.path, scalarPrefix);
        check(store.saveLastOpenedModule("calendar") && store.markSanityMigrated() && store.markLaunched(), "Three keys beside the record");
        const auto file = settingsFile(root.path);
        check(file["settings"] == record && file["hudLastOpenedModule"] == Json("calendar") && file["hudOverlaySanityMigrated"] == Json(true) &&
              file["hasLaunched"] == Json(true), "Closing the HUD leaves the stored record exactly as it was");
        auto next = store.value();next.set("closeOnFocusLost", false);check(store.update(next), "An ordinary save");
        const auto saved = settingsFile(root.path);
        check(saved["settings"]["applicationIcon"] == Json("watch") && saved["hudLastOpenedModule"] == Json("calendar") && saved["hasLaunched"] == Json(true),
              "The next ordinary save stores the watch and keeps the keys beside it");
    }
    {   // No file yet: the first key beside the record writes the record as a first save does.
        Temporary fresh;
        SettingsStore store(fresh.path);
        check(store.saveLastOpenedModule("notes") && settingsFile(fresh.path)["settings"].isObject() && SettingsStore(fresh.path).lastOpenedModule() == "notes",
              "A first last-module save creates a loadable record");
    }
    for (const auto& stored : {Json("teleporter"), Json(4), Json(nullptr)}) {
        const auto bytes = Json(Json::Object{{"version", 1}, {"settings", Json::Object{}}, {"hudLastOpenedModule", stored}, {"hudOverlaySanityMigrated", "yes"}}).encode();
        std::ofstream(root.path / "settings.json", std::ios::binary | std::ios::trunc).write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
        SettingsStore store(root.path);
        check(store.lastOpenedModule() == "map" && store.sanityMigrated() && store.saveLastOpenedModule("map"), "An unknown last module reads as Map and saving Map replaces it; any migration value counts");
    }
    // ConfigurationStore.migrateHiddenSanity: once, the flag first; a hidden
    // 1.3.0 header turns Show Sanity off through an ordinary update (which
    // also stores the watch for a saved battery icon).
    writeSettings(Json::Object{{"applicationIcon", "battery"}, {"theme", "light"}});
    {
        SettingsStore store(root.path);
        int asked{};
        check(store.migrateHiddenSanity([&] { ++asked; return true; }) && asked == 1 && store.sanityMigrated() && !store.value().overlayLayout().showsSanity,
              "A hidden header turns Show Sanity off once");
        const auto file = settingsFile(root.path);
        check(file["hudOverlaySanityMigrated"] == Json(true) && file["settings"]["hudOverlayLayout"]["showsSanity"] == Json(false) &&
              file["settings"]["applicationIcon"] == Json("watch") && file["settings"]["theme"] == Json("light"), "The migration saves like any update");
        check(!store.migrateHiddenSanity([&] { ++asked; return true; }) && asked == 1, "The migration never runs twice");
        const SettingsStore reloaded(root.path);
        check(!reloaded.value().overlayLayout().showsSanity && reloaded.sanityMigrated(), "Show Sanity stays off after a restart");
    }
    writeSettings(Json::Object{{"applicationIcon", "battery"}, {"theme", "light"}});
    {
        SettingsStore store(root.path);
        const auto record = store.value();
        check(!store.migrateHiddenSanity([] { return false; }) && store.sanityMigrated() && store.value() == record &&
              settingsFile(root.path)["settings"]["applicationIcon"] == Json("battery"), "A shown header only sets the flag; the record is not saved");
        auto next = store.value();auto layout = next.overlayLayout();layout.showsSanity = false;next.setOverlayLayout(layout);check(store.update(next), "Hide the gauge later");
        check(!store.migrateHiddenSanity([] { return true; }), "A later launch never migrates again");
    }
    restoreScopes131();
    // Display > Boot log (Off / Daily / Every open) and Low Power visual mode
    // (Off / On / On battery), Mac 413338c3: legacy Booleans plus extension
    // keys written only for the new choices and read only while the Boolean
    // holds its fallback value, so an older build's change wins.
    {
        const auto defaults = Settings::defaults();
        check(defaults.bootLog() == BootLogMode::daily && !defaults.fields.contains("bootLogExtension") && defaults.dailyBootLog() &&
              defaults.lowPowerVisualMode() == LowPowerMode::off && !defaults.fields.contains("lowPowerVisualModeExtension") &&
              !defaults.boolean("lowPowerVisualMode"),
              "Defaults: Boot log Daily, Low Power Off, no extension keys");
        Settings value = defaults;
        value.setBootLog(BootLogMode::everyOpen);
        check(value.bootLog() == BootLogMode::everyOpen && value.boolean("dailyBootLog") && value.fields["bootLogExtension"] == Json("everyOpen") &&
              !value.isDefault(SettingsScope::display), "Every open writes dailyBootLog=true and bootLogExtension");
        value.setBootLog(BootLogMode::daily);
        check(value.bootLog() == BootLogMode::daily && value.boolean("dailyBootLog") && !value.fields.contains("bootLogExtension") &&
              value.isDefault(SettingsScope::display), "Daily clears bootLogExtension");
        value.setBootLog(BootLogMode::off);
        check(value.bootLog() == BootLogMode::off && !value.boolean("dailyBootLog") && !value.fields.contains("bootLogExtension") &&
              !value.isDefault(SettingsScope::display), "Off clears bootLogExtension and sets dailyBootLog=false");
        value.setLowPowerVisualMode(LowPowerMode::onBattery);
        check(value.lowPowerVisualMode() == LowPowerMode::onBattery && !value.boolean("lowPowerVisualMode") &&
              value.fields["lowPowerVisualModeExtension"] == Json("onBattery") && !value.isDefault(SettingsScope::display),
              "On battery writes lowPowerVisualMode=false and lowPowerVisualModeExtension");
        value.setLowPowerVisualMode(LowPowerMode::on);
        check(value.lowPowerVisualMode() == LowPowerMode::on && value.boolean("lowPowerVisualMode") &&
              !value.fields.contains("lowPowerVisualModeExtension"), "On clears lowPowerVisualModeExtension");
        value.setLowPowerVisualMode(LowPowerMode::off);
        check(value.lowPowerVisualMode() == LowPowerMode::off && !value.boolean("lowPowerVisualMode") &&
              !value.fields.contains("lowPowerVisualModeExtension"), "Off clears lowPowerVisualModeExtension");
        // Round-trip through SettingsStore.
        Temporary storeRoot;
        {
            SettingsStore store(storeRoot.path);
            auto next = store.value();
            next.setBootLog(BootLogMode::everyOpen);
            next.setLowPowerVisualMode(LowPowerMode::onBattery);
            check(store.update(next), "Save Every open and On battery");
        }
        {
            const SettingsStore reloaded(storeRoot.path);
            check(reloaded.value().bootLog() == BootLogMode::everyOpen && reloaded.value().lowPowerVisualMode() == LowPowerMode::onBattery,
                  "Every open and On battery round-trip through SettingsStore");
            const auto restored = reloaded.value().restoring(SettingsScope::display);
            check(restored.bootLog() == BootLogMode::daily && !restored.fields.contains("bootLogExtension") &&
                  restored.lowPowerVisualMode() == LowPowerMode::off && !restored.fields.contains("lowPowerVisualModeExtension") &&
                  restored.isDefault(SettingsScope::display), "Display Restore resets both choices and removes their extensions");
        }
        // Older build changed the Bool while leaving the extension key behind: older build wins; next save cleans up.
        writeSettings(Json::Object{{"dailyBootLog", false}, {"bootLogExtension", "everyOpen"},
                                   {"lowPowerVisualMode", true}, {"lowPowerVisualModeExtension", "onBattery"}});
        {
            SettingsStore store(root.path);
            check(store.value().bootLog() == BootLogMode::off && store.value().lowPowerVisualMode() == LowPowerMode::on &&
                  settingsFile(root.path)["settings"]["bootLogExtension"] == Json("everyOpen") &&
                  settingsFile(root.path)["settings"]["lowPowerVisualModeExtension"] == Json("onBattery"),
                  "An older build's Boolean change wins over a stale extension key, and load writes nothing");
            auto next = store.value(); next.set("recordingMode", true);
            check(store.update(next) && !settingsFile(root.path)["settings"].contains("bootLogExtension") &&
                  !settingsFile(root.path)["settings"].contains("lowPowerVisualModeExtension") &&
                  store.value().bootLog() == BootLogMode::off && store.value().lowPowerVisualMode() == LowPowerMode::on,
                  "The next save removes stale extension keys");
        }
        // Unknown or wrong-typed extension values fall back to the Boolean and read as defaults.
        writeSettings(Json::Object{{"dailyBootLog", true}, {"bootLogExtension", "future"},
                                   {"lowPowerVisualMode", false}, {"lowPowerVisualModeExtension", 7}});
        {
            SettingsStore store(root.path);
            check(store.value().bootLog() == BootLogMode::daily && store.value().lowPowerVisualMode() == LowPowerMode::off &&
                  store.value().isDefault(SettingsScope::display),
                  "Unknown or wrong-typed extension values fall back to the Boolean and compare as defaults");
        }
    }
}
}

int main(int argc, char** argv) {
    try {
        if (argc != 2) throw std::runtime_error("Usage: data_store_tests profile-state-source.json");
        oracle(argv[1]);
        edges();
        accountFlags131();
        settingsSchema();
        settingsVersion130();
        settingsVersion131();
        std::cout << checks << " profile store normalization checks passed; temporary roots only\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "Profile store normalization failed after " << checks << ": " << e.what() << '\n';
        return 1;
    }
}
