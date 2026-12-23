#pragma once
#include "core/slider_range.hpp"
#include "core/source_image_geometry.hpp"

namespace endfield::core::source {
enum class RimKind { volume,brightness };
inline constexpr std::array rimKinds{RimKind::volume,RimKind::brightness};
struct RimReading {
    double percent{};
    bool dimmed{};
    bool operator==(const RimReading&)const=default;
};
struct RimReadings {
    std::optional<RimReading> volume,brightness;
    const auto& operator[](RimKind kind)const noexcept{return kind==RimKind::volume?volume:brightness;}
    auto& operator[](RimKind kind)noexcept{return kind==RimKind::volume?volume:brightness;}
    bool operator==(const RimReadings&)const=default;
};
struct RimOverrides {
    decltype(Pose::properties) properties;
    std::map<std::string,ImageHalfPlane,std::less<>> cuts;
    bool operator==(const RimOverrides&)const=default;
};

// HUDSourceRimMeters. Ring space is local to MiddleRing01, with +Y up.
// Only the three named rails become meters. A missing reading restores
// the unmodified source animation on that side.
class RimMeters final {
public:
    struct Cue {
        Point point,along,inward;
        std::size_t rail{}; // original scene index for inherited alpha
    };
    struct Rail {
        std::size_t index{};
        std::string id;
        std::vector<std::string> filled;
        Matrix4 local;
        Point centre;
        double radius{},halfWidth{},startAngle{},endAngle{},startFraction{},endFraction{};
    };
    struct Meter {
        std::vector<Rail> rails;
        double zero{},full{};
        double angle(double fraction)const noexcept{return zero+fraction*(full-zero);}
        double turn()const noexcept{return full>zero?1.:-1.;}
    };
    static std::optional<RimMeters> resolve(const SceneDefinition&,const MountedLayoutDocument&);
    static double share(double percent)noexcept{
        return std::isfinite(percent)?SliderRange::percent().fraction(percent):0;
    }
    static double percent(double share)noexcept{
        constexpr auto range=SliderRange::percent();
        return std::isfinite(share)?range.clamp(range.minimum+share*(range.maximum-range.minimum)):range.minimum;
    }
    std::size_t ringIndex()const noexcept{return ring_;}
    double unitsPerPoint(double pixelsPerUnit)const noexcept{return 1/(pixelsPerUnit*ringScale_);}
    const Meter& meter(RimKind kind)const noexcept{return meters_[static_cast<unsigned>(kind)];}
    double fraction(RimKind,Point)const noexcept;
    std::optional<RimKind> hit(Point,double margin)const noexcept;
    RimOverrides overrides(const RimReadings&)const;
    Cue cue(RimKind,double percent)const noexcept;
    double arcLength(RimKind)const noexcept;
    static float tickOpacity(double distance)noexcept;
    Rect bounds(RimKind,double margin)const noexcept;
private:
    std::size_t ring_{};
    double ringScale_{};
    std::array<Meter,2> meters_;
};
} // namespace endfield::core::source
