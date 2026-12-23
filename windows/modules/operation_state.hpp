#pragma once
#include "hud_operation.h"
#include "modules/calendar_model.hpp"
#include "modules/work_mode.hpp"
#include "modules/artwork_scaling.hpp"
#include <filesystem>
#include <functional>
#include <future>
#include <string>
#include <vector>

namespace endfield::native { class LayerImageSource; }
namespace endfield::modules {
class ArchiveState;
struct TerraResources;
struct OperationOptions {
    std::filesystem::path resources; // WorldMap
    std::filesystem::path dataRoot;  // empty for memory-only use
    std::function<void(std::optional<std::string>)> countdownCompletion;
    std::function<bool()> hudVisible;
    std::function<CalendarTimeZone()> zone;
    std::function<WorkModeController*()> workMode;
    native::LayerImageSource* images{};
    std::function<ArchiveState*()> archive;
    std::function<bool()> lowPower;
    // Only immutable packaged assets may be prepared off the owner thread.
    std::shared_future<std::shared_ptr<const TerraResources>> preparedTerra;
};

// The immutable geometry and projection grids are shared by the levels of
// the disc. Keep ownership on the allocating side of the C boundary.
struct TerraResources {
    hud_terra_surface_t surface{};
    hud_terra_view_t* view{};
    std::string codes;
    ProfileImage relief;
    explicit TerraResources(const std::filesystem::path&);
    ~TerraResources();
    TerraResources(const TerraResources&) = delete;
    TerraResources& operator=(const TerraResources&) = delete;
};

class OperationState final {
public:
    using Json = ehud::data::Json;
    static constexpr std::size_t maximumBytes = 1024 * 1024;
    explicit OperationState(const OperationOptions&, std::shared_ptr<const TerraResources> = {});
    std::shared_ptr<const TerraResources> resourceHandle() const noexcept { return resources_; }
    const TerraResources& resources() const noexcept { return *resources_; }
    const hud_terra_map_t& map() const noexcept { return resources_->surface.map; }
    const hud_terra_view_t* view() const noexcept { return resources_->view; }
    const hud_terra_sector_t& sector(std::size_t index) const { return map().sectors[index]; }
    std::string sectorID(std::size_t index) const;
    std::optional<std::size_t> sectorIndex(std::string_view id) const;
    const hud_operation_sector_t& progress(std::size_t index) const { return progress_.at(index); }
    std::uint32_t heldMask() const noexcept { return mask_; }
    bool readOnly() const noexcept { return failed_; }
    const Json& progress() const { return document_["archive"]["progress"]; }
    const Json::Array& assignments() const { return document_["archive"]["assignments"].array(); }
    const Json& score(std::size_t a) const { return document_["scores"].array().at(a); }
    CalendarDay today() const;
    bool apply(Json::Object command);
    bool refreshDate();

private:
    std::shared_ptr<const TerraResources> resources_;
    std::function<CalendarTimeZone()> zone_;
    std::filesystem::path path_;
    std::optional<std::string> onDisk_;
    std::string current_;
    std::uint32_t mask_{};
    std::vector<hud_operation_sector_t> progress_;
    Json document_;
    CalendarDay date_;
    bool failed_{};
    bool update(Json command, bool loading);
};
} // namespace endfield::modules
