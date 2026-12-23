#pragma once
#include "modules/oem_data.hpp"
#include "core/data/json.hpp"
#include "native/oem_transport.hpp"
#include <array>
#include <chrono>
#include <functional>
#include <map>
#include <mutex>
#include <stop_token>

namespace endfield::modules::oem_detail {
namespace fs = std::filesystem;
using ehud::data::Json;
using Names = std::map<std::string, std::string, std::less<>>;
inline constexpr std::size_t imageLimit = 2u << 20;
inline std::string text(hud_str_t value) {
    return value.len ? std::string(reinterpret_cast<const char*>(value.data), value.len) : std::string{};
}
inline const std::uint8_t* bytes(std::string_view s) { return reinterpret_cast<const std::uint8_t*>(s.data()); }
std::string read(const fs::path& file, std::size_t limit);
std::string localizedName(const Names&, core::Language, std::string_view fallback);
std::string entryScript(std::string_view body);
std::string satelliteTables(std::string_view script);

struct ModelAsset { std::string url,hash; std::size_t size{}; };
struct Level {
    std::string area;
    ModelAsset metadata,terrain,landmark;
};
struct LayerCatalog {
    Names mainLevels;
    std::map<std::string,Level,std::less<>> levels;
};
struct Region {
    Names names;
    OEMView initial;
    std::vector<OEMArea> areas;
    std::map<std::string, Names, std::less<>> areaNames,areaShortNames;
    std::vector<OEMPoint> points;
    std::vector<OEMRoute> routes;
    std::vector<OEMLabel> labels;
    std::vector<std::vector<hud_point_t>> borders;
    std::vector<std::string> borderAreas;
};
struct Kind {
    Names names;
    bool bare{};
    struct Picture { std::string url,hash; } icon,subIcon;
    std::string category;
};
// The owner and all borrowed Rust views are published together, never mutated
// while a canvas is reading them. A failed refresh keeps the previous snapshot.
struct Release final {
    hud_oem_source_t source{};
    std::vector<Region> regions;
    std::map<std::string, Kind, std::less<>> kinds;
    std::map<std::string, Names, std::less<>> categories;
    std::vector<std::string> typeOrder;
    std::string channel, generatedAt, bundledScript, script, tables;
    LayerCatalog layers;
    bool overlaysComplete{true};
    Release() = default;
    Release(const Release&) = delete;
    Release& operator=(const Release&) = delete;
    ~Release() { hud_oem_source_free(&source); }
};

class Store final {
public:
    using Download = std::function<decltype(native::oem::get)>;
    Store(fs::path resources, fs::path cache, bool online, Download download = native::oem::get);
    const fs::path resources;
    const bool online;
    bool hasCache() const { return !cache_.empty(); }
    std::string cached(const std::string& key, std::size_t limit) const;
    void save(const std::string& key, const std::string& body, std::size_t limit);
    std::string modelFile(const ModelAsset&, std::size_t limit, std::stop_token);
    std::shared_ptr<const Release> open();
    std::shared_ptr<const Release> update(const std::shared_ptr<const Release>& current, std::stop_token);
private:
    fs::path cache_;
    const Download download_;
    std::mutex writing_;
    std::chrono::steady_clock::time_point nextLayerRequest_{};
    std::size_t bytesWritten_{};
    bool due(const std::string& key) const;
    void trim();
    std::string asset(const hud_oem_asset_t&, bool fetch, std::stop_token);
    std::shared_ptr<Release> load(std::string channel, bool fetch, std::stop_token);
};
}
