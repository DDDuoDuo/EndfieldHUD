#pragma once
#include "modules/oem_data_source.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <stdexcept>

namespace endfield::modules::oem_detail {
LayerCatalog layerCatalog(const Json&);
std::optional<OEMPlace> resolvePlace(const Release&, std::string_view mapID, std::string_view levelID, OEMVec3);
bool available(const Release&, std::size_t region, std::string_view selection);
std::shared_ptr<const OEMModel> loadModel(Store&, const Release&, std::size_t region, std::string_view selection, std::stop_token);
void overview(Store&, const Release&, OEMModel&, std::stop_token);

namespace model {
constexpr std::size_t binaryLimit=16u<<20, metadataLimit=4u<<20;
inline void check(bool valid) {
    if (!valid) throw std::runtime_error("Invalid OEM 3D resource");
}
inline float bounded(float n) { check(std::isfinite(n) && std::abs(n)<=100000); return n; }
inline float number(const Json& value) { return bounded(static_cast<float>(value.number())); }
inline std::size_t count(const Json& n,std::size_t cap) {
    auto i=n.integer();
    check(i>=0 && static_cast<std::uint64_t>(i)<=cap);
    return static_cast<std::size_t>(i);
}
inline const Json::Array& items(const Json& array, std::size_t cap=20000) {
    static const Json::Array empty;
    if (array.isNull()) return empty;
    check(array.array().size()<=cap);
    return array.array();
}
inline OEMVec3 vec(const Json& position) {
    const auto& v=position.array();
    check(v.size()==3);
    return {number(v[0]),number(v[1]),number(v[2])};
}
inline OEMVec3 cross(OEMVec3 a,OEMVec3 b) { return {a.y*b.z-b.y*a.z,a.z*b.x-b.z*a.x,a.x*b.y-b.x*a.y}; }
inline OEMVec3 normalized(OEMVec3 n) {
    auto length=std::sqrt(dot(n,n));
    return length>0 ? n*(1.f/length) : OEMVec3{0,1,0};
}
void normals(OEMMesh&);
using Floors=std::map<std::int64_t,int>;
OEMMesh sides(const OEMMesh&,std::size_t& remaining);
void links(OEMModel&,const Json&,const Floors&);
struct Bounds {
    OEMVec3 low{1e9f,1e9f,1e9f},high{-1e9f,-1e9f,-1e9f};
    void include(OEMVec3 p) {
        low={std::min(low.x,p.x),std::min(low.y,p.y),std::min(low.z,p.z)};
        high={std::max(high.x,p.x),std::max(high.y,p.y),std::max(high.z,p.z)};
    }
};
// Both binary formats are little-endian and may be unaligned.
struct Reader {
    std::string_view bytes;
    std::size_t cursor{};
    template<class T> T read() {
        check(sizeof(T)<=bytes.size()-cursor);
        T value;
        std::memcpy(&value,bytes.data()+cursor,sizeof(T));
        cursor+=sizeof(T);
        return value;
    }
    void align(std::size_t size) { while (cursor%size) check(read<std::uint8_t>()==0); }
    std::uint32_t index(bool narrow, std::size_t vertices) {
        auto i=narrow ? read<std::uint16_t>() : read<std::uint32_t>();
        check(i<vertices);
        return i;
    }
};
}
}
