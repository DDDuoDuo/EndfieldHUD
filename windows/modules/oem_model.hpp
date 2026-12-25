#pragma once
#include "core/localization.hpp"
#include <array>
#include <cstdint>
#include <map>
#include <memory>
#include <stop_token>
#include <string>
#include <string_view>
#include <vector>

namespace endfield::modules {
struct OEMVec3 { float x{},y{},z{}; };
inline OEMVec3 operator+(OEMVec3 a,OEMVec3 b) { return {a.x+b.x,a.y+b.y,a.z+b.z}; }
inline OEMVec3 operator-(OEMVec3 a,OEMVec3 b) { return {a.x-b.x,a.y-b.y,a.z-b.z}; }
inline OEMVec3 operator*(OEMVec3 a,float f) { return {a.x*f,a.y*f,a.z*f}; }
inline float dot(OEMVec3 a,OEMVec3 b) { return a.x*b.x+a.y*b.y+a.z*b.z; }
struct OEMVertex { OEMVec3 position,normal; float u{},v{}; std::uint32_t rgb{}; };
struct OEMTexture {
    unsigned width{},height{};
    std::vector<std::uint8_t> rgba;
    bool clamps{};
};
// The diorama uses the same vertex stream as the floor map. Contour
// vertices carry their local height in u and a packed auxiliary normal in rgb.
struct OEMOverviewStyle {
    enum class Kind { contour,building,plate,hull } kind{};
    struct Values {
        using Vector=std::array<float,4>;
        Vector colourA{},colourB{},picture{},axis{},contourA{},contourB{},contourC{},contourD{},look{};
    } values;
    OEMVec3 origin;
    int order{};
    bool additive{},writesDepth{},depthAlways{};
    unsigned cull{};
};
struct OEMMesh {
    std::vector<OEMVertex> vertices;
    std::vector<std::uint32_t> indices;
    std::uint32_t rgb{};
    float opacity{1};
    int texture{-1},floor{};
    std::string area;
    bool landmark{};
    std::string linkKind;
    bool mechanism{},skirt{};
    std::vector<int> tiers;
    std::shared_ptr<const OEMOverviewStyle> overviewStyle;
};
struct OEMModelLabel {
    std::string id,target,area;
    OEMVec3 position;
    int floor{};
    std::map<std::string,std::string,std::less<>> names;
    OEMVec3 bearing{};
    std::string text(core::Language) const;
};
// Shared by the 3D scene and the filter's link legend.
struct OEMLinkStyle {
    enum Mark : unsigned { none,triangle,circle,square };
    std::string_view kind;
    unsigned rgb;
    Mark mark;
    float gap;
};
inline constexpr OEMLinkStyle oemLinks[]={
    {"rope",0xfffc51,OEMLinkStyle::triangle,0}, {"lift",0xffa232,OEMLinkStyle::circle,0},
    {"waterLift",0xffe524,OEMLinkStyle::triangle,0}, {"launch",0xac9ce0,OEMLinkStyle::square,3},
    {"jumpMachine",0xd96248,OEMLinkStyle::square,3}, {"zipline",0xffc428,OEMLinkStyle::circle,3},
    {"mechanismPaths",0xa3f2ef,OEMLinkStyle::none,2}
};
inline const OEMLinkStyle* oemLinkStyle(std::string_view kind) {
    for (const auto& style:oemLinks) if (style.kind==kind) return &style;
    return nullptr;
}
struct OEMModelLink {
    std::string id,kind;
    std::vector<OEMVec3> positions;
    std::vector<int> floors;
    std::vector<OEMVec3> marks;
};
struct OEMPlace {
    std::size_t region{};
    std::string area,level;
    bool exact{};
};
class OEMHitIndex;
// Immutable after publication. Geometry and annotations share one coordinate
// space. Floor numbers are SDK tiers (0=M, 1=L1, -1=B1).
struct OEMModel {
    bool overview{};
    std::string region,area,level;
    OEMVec3 minimum,maximum,centre;
    std::vector<OEMMesh> meshes;
    std::vector<OEMTexture> textures;
    struct Point { OEMVec3 position; int tier; };
    std::map<std::string,Point,std::less<>> points;
    std::vector<OEMModelLabel> floorNames,labels,portals;
    struct FloorBox { OEMVec3 low,high; int tier; };
    std::vector<FloorBox> floorBoxes;
    std::vector<OEMVec3> fitPoints;
    bool areaStrip{};
    std::vector<int> tiers() const;
    std::vector<const OEMModelLabel*> shownNames(int tier,core::Language) const;
    std::vector<OEMModelLink> links;
    std::shared_ptr<const OEMHitIndex> hitIndex;
    void indexSurfaces(std::stop_token stop = {});
    float surfaceHeight(OEMVec3 flat,int tier) const;
    OEMVec3 scene(OEMVec3 game) const;
    OEMVec3 game(OEMVec3 scene) const;
};
}
