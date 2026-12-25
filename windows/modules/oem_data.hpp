#pragma once
#include "core/localization.hpp"
#include "modules/hud_design_nodes.hpp"
#include "modules/oem_model.hpp"
#include "hud_oem.h"

#include <filesystem>
#include <map>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace endfield::native { class LayerImageSource; }

namespace endfield::modules {
struct OEMPoint {
    std::string id, kind, area, floor;
    hud_point_t position{}, plane{};
    std::optional<float> height;
    int tier{};
};
struct OEMLabel {
    std::string id;
    hud_point_t plane{};
    bool sub{};
    std::map<std::string,std::string,std::less<>> names;
    std::string text(core::Language) const;
};
struct OEMArea { std::string id; hud_rect_t bounds{}; };
struct OEMCategory { std::string id, title; std::vector<std::string> kinds; };
struct OEMRoute {
    enum class Style { relation,trail,unlock,butterfly,branch };
    struct Line { Style style; std::vector<design::Point> points; bool radial{}; };
    std::string anchor,target;
    std::vector<Line> lines;
};
struct OEMView { hud_point_t center{}; double zoom{}; };
struct OEMTile { hud_rect_t rect{}; design::ImageSource image; bool backing{}; };

// The UI thread only submits the visible work and drains completed results.
// Source, area and point references live until the next successful poll or idle().
class OEMData final {
public:
    OEMData(std::filesystem::path resources, std::filesystem::path cache, bool online);
    ~OEMData();
    OEMData(const OEMData&) = delete;
    OEMData& operator=(const OEMData&) = delete;

    // Read the installed channel on an incoming page. Only start() may
    // check the network, request artwork or begin a 3D download.
    void prepareRelease();
    void start();
    void idle();
    bool busy() const;
    bool poll();
    bool error() const;
    const hud_oem_source_t* source() const;
    native::LayerImageSource& images();
    void select(std::size_t region);
    // Empty selects the regional overview. A subregion or an interior's
    // level ID selects an SDK layer. Calls are idempotent while loading.
    std::shared_ptr<const OEMModel> model(std::size_t region, std::string_view area = {});
    bool modelAvailable(std::size_t region, std::string_view area = {}) const;
    bool modelError() const;
    void cancelModel();
    std::optional<OEMPlace> modelPlace(std::string_view mapID, std::string_view levelID, OEMVec3 game) const;
    const std::vector<OEMPoint>& points(std::size_t region) const;
    const std::vector<OEMArea>& areas(std::size_t region) const;
    const std::vector<OEMLabel>& labels(std::size_t region) const;
    const std::vector<std::vector<hud_point_t>>& borders(std::size_t region) const;
    OEMView initial(std::size_t region) const;
    std::string regionName(std::size_t region, core::Language) const;
    std::string areaName(std::size_t region, std::string_view area, core::Language,bool abbreviated=false) const;
    std::string kindName(std::string_view kind, core::Language, std::string* category=nullptr) const;
    std::vector<OEMCategory> categories(core::Language) const;
    const std::vector<OEMRoute>& routes(std::size_t region) const;
    bool bare(std::string_view kind) const;
    std::optional<design::ImageSource> icon(std::string_view kind,bool sub=false);
    std::vector<OEMTile> tiles(std::size_t region, std::size_t floor, std::uint32_t lighting,
                               bool dark, double zoom, hud_rect_t planeRect);

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
}
