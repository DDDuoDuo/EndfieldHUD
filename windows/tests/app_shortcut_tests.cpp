#include "modules/app_shortcut_model.hpp"
#include "native/app_shortcut_text.hpp"
#include "core/data/file_io.hpp"
#include <fstream>
#include <iostream>

namespace {
namespace m = endfield::modules;
using J = m::ShortcutJson;
unsigned checks{};
void check(bool ok, const char* why) { ++checks; if (!ok) throw std::runtime_error(why); }
template<class F> void rejects(m::ShortcutErrorCode code, F f, const char* why) {
    try { f(); } catch (const m::ShortcutError& e) { check(e.code() == code, why); return; }
    throw std::runtime_error(why);
}
std::string id(unsigned n) {
    char out[40]; std::snprintf(out, sizeof(out), "ABCDEF00-0000-4000-8000-%012u", n); return out;
}
struct Temp {
    std::filesystem::path root = std::filesystem::canonical(std::filesystem::temp_directory_path()) /
        ("Endfield-shortcut-test-" + ehud::data::makeUUID());
    ~Temp() { std::error_code error; std::filesystem::remove_all(root, error); }
};
void write(const std::filesystem::path& path, std::string_view bytes) {
    std::filesystem::create_directories(path.parent_path()); std::ofstream f(path, std::ios::binary);
    f << bytes; check(bool(f), "Write only owned synthetic shortcut fixture");
}
std::string read(const std::filesystem::path& path) { return *ehud::data::detail::readFile(path, m::shortcutMaximumBytes); }
J target(std::string key, std::string path = R"(C:\Synthetic\Application.exe)") {
    return J::Object{{"referencePlatform", "windows"}, {"windowsTarget", J::Object{
        {"kind", "executable"}, {"path", path}, {"applicationKey", key}, {"futureIdentity", "kept"}}}};
}
bool same(const J& a, const J& b) {
    if (a["referencePlatform"] != b["referencePlatform"]) return false;
    return a["referencePlatform"] == J("windows") ? a["windowsTarget"]["applicationKey"] == b["windowsTarget"]["applicationKey"] : a["lastKnownPath"] == b["lastKnownPath"];
}
void source(const J& oracle, const m::ShortcutTextRules& rules) {
    for (const auto& entry : oracle["names"].array()) {
        const auto s = entry["text"].string();
        check(rules.validName(s) == entry["valid"].boolean(), "Original Swift shortcut grapheme/control validation");
        check(rules.trimmed(s) == entry["trimmed"].string(), "Original Foundation shortcut name trimming");
    }
    for (const auto& entry : oracle["records"].array()) {
        const auto status = entry["result"].string();
        if (status == "accepted") {
            auto file = m::decodeShortcuts(entry["archive"], rules);
            check(m::decodeShortcuts(m::encodeShortcuts(file, rules), rules) == file, "Original accepted Mac archive round trip");
            for (const auto& item : file.items) check(!item.native(), "Mac bookmarks are never treated as executable Windows references");
        } else rejects(status == "newerVersion" ? m::ShortcutErrorCode::newerVersion : m::ShortcutErrorCode::invalidRecord,
            [&] { (void)m::decodeShortcuts(entry["archive"], rules); }, "Original rejected Mac archive stays rejected");
    }
    check(oracle["icons"].array().size() == 14, "Original fourteen icon IDs");
    for (const auto& icon : oracle["icons"].array()) check(m::validShortcutIcon(icon.string()), "Each original icon ID retained");
    check(!m::validShortcutIcon("future"), "Unknown icon does not silently become a different one");
}
void edits(const J& oracle, const m::ShortcutTextRules& rules) {
    auto file = m::decodeShortcuts(oracle["records"].array()[0]["archive"], rules);
    m::ShortcutCandidate candidate{"Application", {}, target("synthetic-identity")};
    check(m::saveShortcutDraft(file, candidate, candidate, " Application ", "star", {}, id(2), 700, rules, same) == id(2), "Native target is saved after verified inspection");
    check(file.items.size() == 2 && file.items[1].native() && file.items[1].name == "Application", "Save trims draft name and appends");
    auto native = m::encodeShortcuts(file, rules)["items"].array()[1];
    check(!native.contains("bookmark") && !native.contains("securityScoped") && !native.contains("lastKnownPath"), "No fabricated Mac access context in native record");
    auto before = file;
    rejects(m::ShortcutErrorCode::duplicate, [&] { m::saveShortcutDraft(file, candidate, candidate, "Duplicate", "star", {}, id(3), 701, rules, same); }, "Duplicate target rejected regardless of label");
    check(file == before, "Rejected duplicate leaves file model untouched");
    auto changed = candidate; changed.locator = target("replacement");
    rejects(m::ShortcutErrorCode::applicationChanged, [&] { m::saveShortcutDraft(file, candidate, changed, "New", "star", id(2), id(3), 701, rules, same); }, "Replaced candidate target rejected at save");
    check(file == before, "Stale draft rejection preserves metadata");
    m::saveShortcutDraft(file, candidate, candidate, "Edited", "brush", id(2), "ignored", 999, rules, same);
    check(file.items[1].createdAt == 700 && file.items[1].id == id(2) && file.items[1].name == "Edited", "Rename preserves identity and creation time");
    rejects(m::ShortcutErrorCode::invalidName, [&] { m::saveShortcutDraft(file, candidate, candidate, "\n", "star", {}, id(3), 701, rules, same); }, "Blank trimmed name rejected");
    rejects(m::ShortcutErrorCode::missing, [&] { m::saveShortcutDraft(file, candidate, candidate, "New", "star", id(99), id(3), 701, rules, same); }, "A disappeared edited shortcut is not recreated");
    check(!m::removeShortcut(file, id(99)) && m::removeShortcut(file, id(2)) && file.items.size() == 1, "Remove affects references only and missing remove is a no-op");
    auto mixed = native; mixed["bookmark"] = "AQIDBA==";
    rejects(m::ShortcutErrorCode::invalidRecord, [&] { m::decodeShortcuts(J::Object{{"version", 1}, {"items", J::Array{mixed}}}, rules); }, "Mixed Windows and Mac locator is rejected");
    auto packaged = candidate; packaged.locator = J::Object{{"referencePlatform", "windows"}, {"windowsTarget", J::Object{
        {"kind", "packagedApp"}, {"appUserModelID", "Synthetic.Package!App"}, {"applicationKey", "Synthetic.Package!App"}}}};
    m::saveShortcutDraft(file, packaged, packaged, "Packaged", "original", {}, id(3), 800, rules, same);
    check(file.items.back().native(), "Explicit packaged app identity can be retained without file path forgery");
    // Shell links keep their arguments key (NativeAppShortcutService tells two
    // links to one program apart by it); records saved before it still load.
    auto linkTarget = [](std::string key, std::string path, std::optional<std::string> args) {
        J::Object wt{{"kind", "shellLink"}, {"path", std::move(path)}, {"applicationKey", std::move(key)}, {"resolvedApplicationKey", "path:c:\\games\\launcher.exe"}};
        if (args) wt["argumentsKey"] = *args;
        return J::Object{{"referencePlatform", "windows"}, {"windowsTarget", std::move(wt)}};
    };
    m::ShortcutFile links;
    m::ShortcutCandidate endfield{"Endfield", {}, linkTarget("path:c:\\links\\endfield.lnk", R"(C:\Links\Endfield.lnk)", "--game=endfield")};
    m::ShortcutCandidate legacy{"Legacy", {}, linkTarget("path:c:\\links\\legacy.lnk", R"(C:\Links\Legacy.lnk)", std::nullopt)};
    m::saveShortcutDraft(links, endfield, endfield, "Endfield", "original", {}, id(11), 901, rules, same);
    m::saveShortcutDraft(links, legacy, legacy, "Legacy", "original", {}, id(12), 902, rules, same);
    const auto decodedLinks = m::decodeShortcuts(m::encodeShortcuts(links, rules), rules);
    check(decodedLinks.items.size() == 2 && decodedLinks.items[0].locator["windowsTarget"]["argumentsKey"] == J("--game=endfield") &&
          !decodedLinks.items[1].locator["windowsTarget"].contains("argumentsKey"),
          "A shell link's arguments key round-trips and a record without one still loads");
    auto withFolder = links;
    m::ShortcutCandidate folder{"Photos", {}, target("folder-key", R"(C:\Photos)"), true};
    folder.locator["windowsTarget"]["kind"] = "folder";
    m::saveShortcutDraft(withFolder, folder, folder, folder.name, "original", {}, id(13), 903, rules, same);
    const auto archive = m::encodeShortcuts(withFolder, rules);
    const auto& entries = archive["items"].array();
    check(entries.size() == 3 && !entries[0].contains("kind") && entries[2]["kind"] == J("folder")
          && m::decodeShortcuts(archive, rules).items.back().folder, "Folders round-trip without changing the app record format");
    rejects(m::ShortcutErrorCode::duplicateFolder, [&] {
        m::saveShortcutDraft(withFolder, folder, folder, "Other name", "original", {}, id(14), 904, rules, same);
    }, "The same folder under a different label is a duplicate");
    auto changedFolder = archive;
    auto edited = entries;
    edited[2]["windowsTarget"]["kind"] = "executable";
    changedFolder["items"] = std::move(edited);
    rejects(m::ShortcutErrorCode::invalidRecord, [&] { (void)m::decodeShortcuts(changedFolder, rules); },
            "The saved folder flag cannot route a folder to the app launcher");
    auto badArgs = m::encodeShortcuts(links, rules);
    auto badItems = badArgs["items"].array();
    badItems[0]["windowsTarget"]["argumentsKey"] = 42;
    badArgs["items"] = std::move(badItems);
    rejects(m::ShortcutErrorCode::invalidRecord, [&] { (void)m::decodeShortcuts(badArgs, rules); }, "Non-string argumentsKey is rejected");
}
// AppShortcutStore.move(id:to:) (Mac eebdf4c): a clamped index, one change,
// none for the same slot or an unknown shortcut.
void moves(const m::ShortcutTextRules& rules) {
    m::ShortcutFile file;
    for (unsigned n = 1; n <= 3; ++n) {
        m::ShortcutCandidate candidate{"App " + std::to_string(n), {}, target("move-" + std::to_string(n))};
        (void)m::saveShortcutDraft(file, candidate, candidate, candidate.name, "star", {}, id(n), 700 + n, rules, same);
    }
    const auto order = [&] { std::vector<std::string> ids; for (const auto& v : file.items) ids.push_back(v.id); return ids; };
    const auto before = file;
    check(!m::moveShortcut(file, id(2), 1) && file == before, "Moving to the same slot changes nothing");
    check(!m::moveShortcut(file, id(99), 0) && file == before, "Moving an unknown shortcut changes nothing");
    check(m::moveShortcut(file, id(1), 2) && order() == std::vector<std::string>{id(2), id(3), id(1)}, "A shortcut moves down to its slot");
    check(m::moveShortcut(file, id(1), -5) && order() == std::vector<std::string>{id(1), id(2), id(3)}, "An index above the list clamps to the top");
    check(m::moveShortcut(file, id(2), 40) && order() == std::vector<std::string>{id(1), id(3), id(2)}, "An index past the list clamps to the end");
    check(!m::moveShortcut(file, id(2), 40), "Past the end again: already there");
    check(file.items[2].name == "App 2" && file.items[2].createdAt == 702, "A move keeps every record as it was");
    const std::string lower = "abcdef00-0000-4000-8000-000000000003";
    check(m::moveShortcut(file, lower, 0) && order().front() == id(3), "The id is matched as a UUID, whatever its case");
}
void persistence(const J& oracle, const m::ShortcutTextRules& rules) {
    Temp temp; m::ShortcutRepository store(temp.root, rules);
    check(!std::filesystem::exists(temp.root), "Shortcut construction is IO-free");
    check(store.load().items.empty() && !std::filesystem::exists(temp.root), "Empty read creates no file");
    auto archive = oracle["records"].array()[0]["archive"];
    archive["futureRoot"] = J::parse("9007199254740993"); auto rows = archive["items"].array();
    rows[0]["createdAt"] = J::parse("800000000.000000000001"); rows[0]["futureItem"] = "unchanged"; archive["items"] = rows;
    auto file = m::decodeShortcuts(archive, rules); store.save(file);
    const auto saved = read(store.path()); m::ShortcutRepository reload(temp.root, rules); auto edited = reload.load();
    check(edited == file, "Persisted Mac metadata remains readable without resolving or opening its path");
    edited.items[0].name = "Edited"; reload.save(edited);
    const auto decoded = J::parse(read(store.path()));
    check(decoded["futureRoot"] == archive["futureRoot"] && decoded["items"].array()[0]["futureItem"] == J("unchanged") &&
        decoded["items"].array()[0]["createdAt"] == rows[0]["createdAt"] && decoded["items"].array()[0]["bookmark"] == rows[0]["bookmark"], "Unknown fields, numeric date token and opaque Mac bookmark survive rename");
    write(store.path(), saved); edited.items[0].name = "Conflict";
    rejects(m::ShortcutErrorCode::changedOnDisk, [&] { reload.save(edited); }, "External writes reject replacement atomically");
    check(read(store.path()) == saved, "Failed save preserves external file bytes");
    write(store.path(), "{\"version\":2,\"items\":[]}");
    rejects(m::ShortcutErrorCode::newerVersion, [&] { m::ShortcutRepository future(temp.root, rules); future.load(); }, "Future archive preserved without repair/write");
    check(read(store.path()) == "{\"version\":2,\"items\":[]}", "Future-version file remains byte-identical");
}
}
int main(int argc, char** argv) {
    try {
        check(argc == 2, "Expected source fixture path");
        const auto oracle = J::parse(read(std::filesystem::u8path(argv[1])));
        const auto rules = endfield::native::nativeShortcutTextRules();
        source(oracle, rules); edits(oracle, rules); moves(rules); persistence(oracle, rules);
        std::cout << "Shortcut model/store passed " << checks << " checks\n"; return 0;
    } catch (const std::exception& e) { std::cerr << "FAIL " << checks << ": " << e.what() << '\n'; return 1; }
}
