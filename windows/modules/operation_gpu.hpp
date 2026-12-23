#pragma once
#include "modules/operation_state.hpp"
#include "native/map_pass.hpp"
#include <array>
#include <memory>
#include <optional>

namespace endfield::modules::operation_gpu {
using Vector=std::array<float,4>;

// The composited layer may outlive its page or be replayed after a device
// reset. Keep immutable assets and camera values here, never a canvas pointer.
struct Terrain final : native::MapPass {
    std::shared_ptr<const TerraResources> resources;
    hud_terra_camera_t camera{};
    std::optional<std::size_t> country;
    std::uint32_t held{}, cloudy{}, prior{};
    float dissolve{};
    void draw(native::MapTarget&) const override;
};

struct Tile { double x,y,height; };
struct Briefing final : native::MapPass {
    std::shared_ptr<const std::vector<Tile>> tiles;
    Vector across{}, up{}, forward{}, sector{}, accent{};
    std::array<Vector,3> sites{};
    float radius{};
    unsigned siteCount{};
    void draw(native::MapTarget&) const override;
};
} // namespace endfield::modules::operation_gpu
