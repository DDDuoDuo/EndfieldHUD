#pragma once

#include "core/scene.hpp"
#include "native/map_pass.hpp"
#include "modules/oem_model.hpp"
#include <memory>
#include <optional>
#include <set>

namespace endfield::modules {

// Orthographic in HUD box pixels, as in OEMOrbitCamera. Depth increases
// toward the eye. A point from the depth buffer can be used as a drag pivot.
struct OEMOrbit {
    OEMVec3 target;
    float yaw{}, elevation{}, scale{1};
    float minimumScale{}, maximumScale{};
    bool overview{};
    struct Basis { OEMVec3 right, up, eye; };
    Basis basis() const;
    core::Point project(OEMVec3) const;
    float depth(OEMVec3) const;
    OEMVec3 unproject(core::Point,float depth = 0) const;
    static OEMOrbit fit(const OEMModel&, int floor = 0, const OEMOrbit* keepDirection = nullptr);
    void pan(const OEMModel&,core::Point pixels);
    void turn(const OEMModel&,float angle,float tilt,OEMVec3 pivot);
    void zoom(const OEMModel&,double factor,OEMVec3 pivot);
    void constrain(const OEMModel&);
    static OEMOrbit interpolate(const OEMOrbit&,const OEMOrbit&,double fraction);
};

struct OEMStyle3D {
    int floor{};
    bool hidesLandmarks{};
    std::set<std::string> hiddenLinks;
};

struct OEMMarkerFrame;
// One immutable GPU submission and its exact picking state. No rendered
// pixels are copied to the CPU to determine the label visibility or pivot.
struct OEMFrame3D final : native::MapPass {
    enum class Layer { hidden, solid, overlay, ghost, landmark };
    OEMFrame3D(std::shared_ptr<const OEMModel>, OEMOrbit, OEMStyle3D);
    std::shared_ptr<const OEMModel> model;
    OEMOrbit camera;
    OEMStyle3D style;
    std::vector<Layer> layers;
    std::shared_ptr<const OEMMarkerFrame> markers;

    bool multisample() const noexcept override { return true; }
    void draw(native::MapTarget&) const override;
    OEMVec3 pivot(core::Point) const;
    bool visible(OEMVec3,float bias = 2) const;
    std::string area(core::Point) const;
};
}
