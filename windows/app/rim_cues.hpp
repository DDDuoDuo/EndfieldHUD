#pragma once
#include "native/layer_scene.hpp"
#include "modules/hud_design_tokens.hpp"

namespace endfield::app {
struct RimCueFrame;
// One retained, projected layer scene. The thumb and the visible tick slots
// never change artwork when readings, camera, opacity or emphasis change.
class RimCues final {
public:
    explicit RimCues(native::LayerRasterizer& rasterizer):scene_(rasterizer){}
    void update(const RimCueFrame&);
    native::LayerScene* scene()noexcept{return scene_.report().surfaces?&scene_:nullptr;}
private:
    // One slot per level on each side plus a spare for fractional spacing.
    static constexpr auto tickSlots=2*modules::design::metric::rimTickOpacity.size()+1;
    native::LayerScene scene_;
    std::array<native::LayerPlacement,2*(tickSlots+1)> placements_{};
    bool shown_{};
    void prepare();
};
} // namespace endfield::app
