#pragma once
#include "core/localization.hpp"
#include <cstdint>
#include <map>
#include <memory>
#include <stop_token>
#include <string>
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
struct OEMMesh {
    std::vector<OEMVertex> vertices;
    std::vector<std::uint32_t> indices;
    std::uint32_t rgb{};
    float opacity{1};
    int texture{-1},floor{};
    std::string area;
    bool landmark{};
    std::string linkKind;
    bool mechanism{};
    std::vector<int> tiers;
};
struct OEMModelLabel {
    std::string id,target,area;
    OEMVec3 position;
    int floor{};
    std::map<std::string,std::string,std::less<>> names;
    std::string text(core::Language) const;
};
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
    std::map<std::string,OEMVec3,std::less<>> points;
    std::vector<OEMModelLabel> labels,portals;
    std::vector<OEMModelLink> links;
    std::shared_ptr<const OEMHitIndex> hitIndex;
    void indexSurfaces(std::stop_token stop = {});
    OEMVec3 scene(OEMVec3 game) const;
    OEMVec3 game(OEMVec3 scene) const;
};
}
