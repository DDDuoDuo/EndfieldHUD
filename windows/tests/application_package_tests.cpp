// EndfieldHUD.exe package -> module policy over an owned temporary package:
// a missing or damaged resource disables exactly the modules that read it
// (WINDOWS-MIGRATION.md section 10), the source shell is required, Notes gates
// the module set and the tray keeps Quit reachable.
#include "app/application_package.hpp"
#include "core/data/json.hpp"
#include "core/shell_packet.hpp"
#include <algorithm>
#include <chrono>
#include <fstream>
#include <iostream>
#include <random>
#include <stdexcept>
#include <string>
#include <vector>

namespace fs = std::filesystem;
namespace app = endfield::app;
namespace core = endfield::core;
using ehud::data::Json;
using M = core::Module;
namespace {
unsigned checks{};
void check(bool value, const std::string& why) { ++checks; if (!value) throw std::runtime_error(why); }
struct Temporary {
    fs::path root;
    Temporary() {
        std::random_device random;
        root = fs::weakly_canonical(fs::temp_directory_path()) /
               ("EndfieldHUD package contracts " + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()) + "-" + std::to_string(random()));
        check(fs::create_directory(root), "New owned temporary package");
    }
    ~Temporary() { std::error_code ignored; fs::remove_all(root, ignored); }
};
fs::path utf8(std::string_view value) { return fs::path(std::u8string(reinterpret_cast<const char8_t*>(value.data()), value.size())); }
void write(const fs::path& path, std::string_view bytes) { fs::create_directories(path.parent_path()); std::ofstream out(path, std::ios::binary); out << bytes; }
std::string sha(std::string_view bytes) { return core::packet::sha256(std::span(reinterpret_cast<const std::uint8_t*>(bytes.data()), bytes.size())); }

// One synthetic package with the production layout (cmake/modules/app.cmake).
struct Package {
    fs::path root;
    Json manifest = Json::Object{{"format", "EndfieldHUD.Windows.Resources"}, {"schema", 1},
                                 {"sourceCommit", "ca04f142185c7de40acd8523bdb563195d90a1d1"}, {"resources", Json::Object{}}};
    void file(const std::string& id, const std::string& path, const std::string& bytes) {
        write(root / utf8(path), bytes);
        manifest["resources"][id] = Json::Object{{"path", path}, {"kind", "file"},
            {"files", Json::Array{Json::Object{{"path", ""}, {"bytes", std::int64_t(bytes.size())}, {"sha256", sha(bytes)}}}}};
    }
    void directory(const std::string& id, const std::string& path, std::vector<std::pair<std::string, std::string>> files) {
        Json::Array listed;
        for (const auto& [name, bytes] : files) {
            write(root / utf8(path) / utf8(name), bytes);
            listed.push_back(Json::Object{{"path", name}, {"bytes", std::int64_t(bytes.size())}, {"sha256", sha(bytes)}});
        }
        manifest["resources"][id] = Json::Object{{"path", path}, {"kind", "directory"}, {"files", std::move(listed)}};
    }
    void save() const { write(root / "resources.json", manifest.encode()); }
    core::ResourceLocator open() const { save(); return core::ResourceLocator::open(root); }
};
Package production(const fs::path& root) {
    Package p{root};
    p.directory("shell.runtimeInput", "shell/runtime-input", {{"runtime-input.json", "{}"}, {"frames/top.bin", "top"}});
    p.file("shell.catalog", "shell/catalog.ehscene", "EHSCENE catalog");
    p.file("shell.shader", "shell/hud.hlsl", "float4 main() : SV_Target { return 1; }\n");
    p.file("shell.watchBlur", "shell/watch-blur.json", "{\"entrance\":[]}");
    p.file("shell.cursor", "shell/cursor.png", "PNG cursor");
    p.directory("common.notesFormat", "common/notes-format", {{"raster/wheel.png", "wheel"}});
    p.directory("common.applicationIcons", "common/application-icons", {{"manifest.json", "{}"}, {"endfield-app.png", "icon"}});
    p.directory("common.watchAppearance", "common/watch-appearance", {{"manifest.json", "{}"}});
    p.directory("map.oem", "oem", {{"channel.json", "{}"}, {"Atlos/satellite.json", "{}"}, {"OEMTypeNames.json", "{}"}});
    p.directory("map.geography", "map", {{"Terra.bin", "cells"}, {"TerraFog.bin", "fog"}, {"TerraEmblems.bin", "emblems"},
                                        {"OperationCodes.bin", "codes"}, {"TerraRelief.jpg", "relief"}});
    p.directory("orbipom", "orbipom/OrbiPom", {{"orbipom.js", "game"}});
    return p;
}
bool has(std::span<const M> list, M module) { return std::find(list.begin(), list.end(), module) != list.end(); }

void complete(const fs::path& root) {
    auto package = production(root);
    auto locator = package.open();
    check(locator.unlistedFiles().empty(), "A staged package lists every file it contains");
    const auto r = app::resolvePackagedResources(locator);
    check(r.shell && r.modules && r.unavailable.empty() && r.disabled.empty(), "A complete package enables the shell and every module");
    check(r.packet == root / "shell" / "runtime-input" && r.cache == root / "shell" / "catalog.ehscene" && r.shader == root / "shell" / "hud.hlsl" &&
          r.watchBlur == root / "shell" / "watch-blur.json" && r.cursor == root / "shell" / "cursor.png", "Shell resources resolve below the package");
    check(r.cachePin == sha("EHSCENE catalog"), "Pins come from the verified manifest");
    check(r.notesFormatAssets == root / "common" / "notes-format", "Notes resources");
    check(!has(r.disabled, M::fileShelf) && !has(r.disabled, M::archive), "The File Shelf and Archive need only the module set (no packaged resource)");
    check(r.settingsAssets == root / "common", "Settings reads its folders below the shared common root");
    check(r.residentIcons == root / "common" / "application-icons", "Per-module folders");
    check(r.mapGeography == root / "map" && r.oemAssets == root / "oem" && r.orbipomAssets == root / "orbipom", "Map and Minigame roots");
    const auto verified = locator.verifications();
    (void)app::resolvePackagedResources(locator);
    check(locator.verifications() == verified && verified == app::packagedResourceIDs().size(), "Each resource is hashed exactly once");
    write(root / "common" / "map-player" / "stray.bin", "unlisted");
    write(root / "leftover" / "old.png", "unlisted");
    const auto stray = locator.unlistedFiles();
    check(stray == std::vector<std::string>{"common/map-player/stray.bin", "leftover/old.png"}, "Unlisted files are reported by relative path");
}

// Damage one resource at a time: only its modules are disabled.
void isolation(const fs::path& base) {
    struct Case { const char* id; const char* damage; std::vector<M> disabled; bool modules{true}, shell{true}, tray{true}; };
    const std::vector<Case> cases{
        {"common.watchAppearance", "common/watch-appearance/manifest.json", {M::minigame, M::system, M::display, M::about}},
        {"common.applicationIcons", "common/application-icons/endfield-app.png", {M::minigame, M::system, M::display, M::about}, true, true, false},
        {"map.oem", "oem/Atlos/satellite.json", {M::oem}},
        {"map.geography", "map/Terra.bin", {M::map}},
        {"orbipom", "orbipom/OrbiPom/orbipom.js", {M::minigame}},
        {"shell.cursor", "shell/cursor.png", {}},
        {"common.notesFormat", "common/notes-format/raster/wheel.png", {}, false},
        {"shell.catalog", "shell/catalog.ehscene", {}, false, false},
        {"shell.runtimeInput", "shell/runtime-input/frames/top.bin", {}, false, false},
    };
    unsigned index{};
    for (const auto& c : cases) {
        const auto root = base / ("damage-" + std::to_string(index++));
        auto package = production(root);
        package.save();
        write(root / utf8(c.damage), "damaged bytes of another size");
        auto locator = core::ResourceLocator::open(root);
        const auto r = app::resolvePackagedResources(locator);
        const std::string what = std::string(" (") + c.id + ")";
        check(r.unavailable == std::vector<std::string>{c.id}, "Only the damaged resource is unavailable" + what);
        check(r.shell == c.shell && r.modules == c.modules, "Shell/module gate" + what);
        check(r.residentIcons.empty() != c.tray, "Tray icon follows only its own resource" + what);
        if (!c.modules) {
            check(r.disabled.size() == app::packagedModules().size() && r.notesFormatAssets.empty() && r.settingsAssets.empty() &&
                  r.mapGeography.empty() && r.oemAssets.empty() && r.orbipomAssets.empty(), "Without Notes no module starts" + what);
            check(!c.shell || !r.residentIcons.empty(), "Without Notes the tray still carries Quit" + what);
            continue;
        }
        auto expected = c.disabled;
        std::vector<M> ordered;
        for (const auto m : app::packagedModules()) if (has(expected, m)) ordered.push_back(m);
        check(r.disabled == ordered, "Exactly the modules that read the resource are disabled" + what);
        check(r.notesFormatAssets == root / "common" / "notes-format", "Notes stays available" + what);
        check(r.settingsAssets.empty() == has(c.disabled, M::system), "Settings" + what);
        // File Shelf, Archive, Storage and Activity Monitor are design canvases with
        // no packaged resource: no damage outside Notes and the shell turns them off.
        check(!has(r.disabled, M::fileShelf) && !has(r.disabled, M::archive) && !has(r.disabled, M::storage) && !has(r.disabled, M::activityMonitor), "File Shelf, Archive, Storage and Activity need only the module set" + what);
        check(r.mapGeography.empty() == has(c.disabled, M::map) && r.oemAssets.empty() == has(c.disabled, M::oem), "Terra and OEM fail independently" + what);
        check(r.orbipomAssets.empty() == has(c.disabled, M::minigame), "Minigame" + what);
        check(r.cursor.empty() == (std::string_view(c.id) == "shell.cursor"), "Cursor is optional" + what);
    }
}

void policy(const fs::path& base) {
    // A resource whose owner-opened file is not part of it is unusable.
    {
        const auto root = base / "no-manifest";
        auto package = production(root);
        package.directory("common.watchAppearance", "common/watch-appearance", {{"other.json", "{}"}});
        auto locator = package.open();
        const auto r = app::resolvePackagedResources(locator);
        check(r.unavailable == std::vector<std::string>{"common.watchAppearance"} && r.disabled == std::vector<M>{M::minigame, M::system, M::display, M::about},
              "Settings without its appearance manifest is disabled");
    }
    // Optional external inputs absent from the package (no Map/Minigame build inputs).
    {
        const auto root = base / "optional";
        auto package = production(root);
        package.manifest["resources"].erase("map.geography");
        package.manifest["resources"].erase("orbipom");
        auto locator = package.open();
        const auto r = app::resolvePackagedResources(locator);
        check(r.modules && r.disabled == std::vector<M>{M::map, M::minigame}, "Absent optional inputs disable only Map and Minigame");
    }
    check(!app::packagedResourceRequired("map.geography") && !app::packagedResourceRequired("orbipom") && !app::packagedResourceRequired("map.oem") &&
          app::packagedResourceRequired("shell.runtimeInput"), "Only external Map/Minigame inputs are optional");
    const auto ids = app::packagedResourceIDs();
    check(std::adjacent_find(ids.begin(), ids.end()) == ids.end() && ids.size() == 11, "Every packaged resource id is listed once");
    check(app::packagedModules().size() == 19 && has(app::packagedModules(), M::oem) && has(app::packagedModules(), M::volume) && !has(app::packagedModules(), M::hotkeys) && !has(app::packagedModules(), M::nowPlaying),
          "Audio is provided once, Hotkeys is part of System and Now Playing is unavailable");
}
} // namespace

int main() {
    try {
        Temporary temp;
        complete(temp.root / "complete");
        isolation(temp.root);
        policy(temp.root);
        std::cout << "EndfieldHUD package policy: " << checks << " checks passed\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "EndfieldHUD package policy failed after " << checks << ": " << e.what() << '\n';
        return 1;
    }
}
