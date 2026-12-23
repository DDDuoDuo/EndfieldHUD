#pragma once

#include "modules/oem_data.hpp"
#include "native/map_pass.hpp"
#include <array>

namespace endfield::native { class LayerMemoryImage; }

namespace endfield::modules {
// Immutable geometry in plane units. The vertex shader expands the strokes
// and dots in screen units, retaining their thickness through camera changes.
struct OEMRoutePlan {
    enum Symbol : unsigned { relation,trail,unlock,butterfly,branch,endDot,memberDot,branchDot,bubble };
    struct Piece {
        float ax,ay,bx,by;
        float prefix,length,begin,duration;
        unsigned symbol,scene;
    };
    std::vector<Piece> pieces;
    // The selected point and the hovered point have independent draw-ins.
    std::array<std::string,2> points;
    std::array<double,2> duration{};
    design::Rect bounds{};
    std::size_t strokes{};
    bool bubbles{},bands{};
    OEMRoutePlan(const std::vector<OEMRoute>& records,std::array<std::string,2> ids,double pixelScale);
};

struct OEMRouteFrame final : native::MapPass {
    std::shared_ptr<const OEMRoutePlan> plan;
    std::shared_ptr<const native::LayerMemoryImage> bubble;
    design::Color accent;
    hud_point_t center{};
    double scale{};
    std::array<double,2> elapsed{};
    bool bands{};
    void draw(native::MapTarget&) const override;
};
}
