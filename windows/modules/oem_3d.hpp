#pragma once

#include "core/scene.hpp"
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

struct OEMFrame3D {
    std::shared_ptr<const OEMModel> model;
    OEMOrbit camera;
    unsigned side{};
    std::vector<std::uint8_t> pixels; // straight RGBA, relinquished after publication
    std::vector<float> depth;
    std::vector<std::uint32_t> mesh;
    std::optional<std::size_t> sample(core::Point) const;
    OEMVec3 pivot(core::Point) const;
    bool visible(OEMVec3,float bias = 2) const;
    std::string area(core::Point) const;
};

// The worker only sees immutable scene data. The design owner thread alone
// publishes a completed image and its matching depth and picking buffers.
class OEMRenderer3D final {
public:
    OEMRenderer3D();
    ~OEMRenderer3D();
    void submit(std::shared_ptr<const OEMModel>,const OEMOrbit&,const OEMStyle3D&,bool moving);
    std::unique_ptr<OEMFrame3D> poll();
    bool busy() const;
    void cancel();

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
}
