#pragma once
#include "modules/hud_design_tokens.hpp"
#include "modules/oem_model.hpp"
#include <optional>
#include "native/map_pass.hpp"
#include <vector>

namespace endfield::native {
class LayerMemoryImage;
struct LayerRasterImage;
}

namespace endfield::modules {
// The artwork is shared by every instance and across camera frames. Positions
// are in the same unscaled HUD coordinates as the hit tests, after projection.
struct OEMMarkerFrame final : native::MapPass {
    using Icon=std::shared_ptr<const native::LayerMemoryImage>;
    using Picture=std::shared_ptr<const native::LayerRasterImage>;
    struct Symbol {
        Picture plate,badge;
        Icon icon,sub;
        design::Point badgeOrigin;
        float progress{};
        bool bare{},collected{},goal{},grey{};
    };
    struct Instance {
        design::Point center;
        Symbol symbol;
        // Flat-map points and spread-ring members sit above all floors.
        std::optional<OEMVec3> anchor;
    };
    std::vector<Instance> visible;
    design::Color accent;
    void draw(native::MapTarget&) const override;
};
}
