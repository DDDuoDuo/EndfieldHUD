#pragma once
#include "modules/operation_state.hpp"
#include "native/map_pass.hpp"
#include <array>
#include <memory>
#include <optional>

namespace endfield::modules::operation_gpu {
using Vector=std::array<float,4>;

struct Survey {
    std::uint32_t pickable{},overdue{};
    Vector accent{};
    std::array<float,32> growth{};
    bool operator==(const Survey&) const=default;
};

// These values only affect the draw constants. Survey is the immutable
// illustration cache key, so an opening never invalidates that artwork.
struct Opening {
    float outlines{1}, player{1};
    std::array<float,32> emblems{};
    Opening() { emblems.fill(1); }
    bool operator==(const Opening&) const=default;
};

// The composited layer may outlive its page or be replayed after a device
// reset. Keep immutable assets and camera values here, never a canvas pointer.
struct Terrain final : native::MapPass {
    std::shared_ptr<const TerraResources> resources;
    hud_terra_camera_t camera{};
    std::optional<std::size_t> country,home;
    std::uint32_t held{}, cloudy{}, prior{};
    Survey survey;
    Opening opening;
    float dissolve{},countryAlpha{},tilt{};
    std::string keyText;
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
