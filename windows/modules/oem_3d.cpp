#include "modules/oem_3d.hpp"
#include "modules/map_canvas.hpp"
#include "modules/oem_model_internal.hpp"

#include <algorithm>
#include <cmath>
#include <limits>
#include <numbers>

namespace endfield::modules {
namespace {
using V = OEMVec3;
constexpr auto centre = MapCanvas::mapCenter;
constexpr auto disc = MapCanvas::mapFrame;
constexpr float degree = std::numbers::pi_v<float>/180;
constexpr float empty = -std::numeric_limits<float>::infinity();
bool finite(V a) { return std::isfinite(a.x) && std::isfinite(a.y) && std::isfinite(a.z); }
bool floorMesh(const OEMMesh& m) { return !m.landmark && !m.mechanism && m.linkKind.empty(); }
bool shows(const std::vector<int>& tiers,int floor) {
    return !floor || tiers.empty() || std::find(tiers.begin(),tiers.end(),floor)!=tiers.end();
}
}

OEMOrbit::Basis OEMOrbit::basis() const {
    const float x=std::sin(yaw), z=std::cos(yaw), h=std::sin(elevation), r=std::cos(elevation);
    return {{z,0,-x},{-x*h,r,-z*h},{x*r,h,z*r}};
}
core::Point OEMOrbit::project(V point) const {
    auto b=basis();
    const auto p=point-target;
    return {centre.x+dot(p,b.right)*scale,centre.y-dot(p,b.up)*scale};
}
float OEMOrbit::depth(V point) const { return dot(point-target,basis().eye); }
V OEMOrbit::unproject(core::Point point,float at) const {
    const auto b=basis();
    return target+b.right*(float(point.x-centre.x)/scale)-b.up*(float(point.y-centre.y)/scale)+b.eye*at;
}
OEMOrbit OEMOrbit::fit(const OEMModel& model,int tier,const OEMOrbit* keep) {
    OEMOrbit camera;
    camera.overview=model.overview;
    if (keep) {
        camera.yaw=keep->yaw;
        camera.elevation=keep->elevation;
    } else if (!model.overview) {
        V direction{.73f,.59f,1};
        if (model.level=="map01_lv003") direction={.0241f,.5f,1};
        if (model.level=="map02_lv002") direction={.8814f,.6245f,1};
        if (model.level=="map02_lv010") direction={-.3829f,.7359f,1};
        camera.yaw=std::atan2(direction.x,direction.z);
        camera.elevation=std::atan2(direction.y,std::hypot(direction.x,direction.z));
    }
    const auto b=camera.basis();
    V lo{-empty,-empty,-empty},hi{empty,empty,empty};
    const auto include=[&](V p) {
        if (!finite(p)) return;
        const V v{dot(p,b.right),dot(p,b.up),dot(p,b.eye)};
        lo={std::min(lo.x,v.x),std::min(lo.y,v.y),std::min(lo.z,v.z)};
        hi={std::max(hi.x,v.x),std::max(hi.y,v.y),std::max(hi.z,v.z)};
    };
    // OEMScene3D fits the top surfaces plus the exported silhouette
    // points and portal anchors. Floor picks use the selected slab boxes.
    if (tier && !model.floorBoxes.empty()) {
        for (const auto& box:model.floorBoxes) if (box.tier==tier) {
            for (int i=0;i<8;++i) include({i&1?box.high.x:box.low.x,i&2?box.high.y:box.low.y,i&4?box.high.z:box.low.z});
        }
    } else {
        for (const auto& mesh:model.meshes)
            if (floorMesh(mesh) && !mesh.skirt && (!model.overview || !mesh.area.empty()) && (!tier || mesh.floor==tier))
                for (const auto& vertex:mesh.vertices) include(vertex.position);
        if (!tier) for (const auto& point:model.fitPoints) include(point);
    }
    if (!finite(lo)) { include(model.minimum); include(model.maximum); }
    if (!finite(lo)) return camera;
    const auto mid=(lo+hi)*.5f;
    const auto span=hi-lo;
    // Layout.mapWindow: 40-wide strips plus one 6-unit row gap.
    const float left=model.areaStrip?50.f:4.f;
    const float right=model.tiers().size()>1?540.f:586.f;
    const float fit=(tier?.82f:.96f)*std::min((right-left)/std::max(.001f,span.x),342.f/std::max(.001f,span.y));
    camera.minimumScale=keep?keep->minimumScale:fit*(model.overview?1.f:.5f);
    camera.maximumScale=keep?keep->maximumScale:std::max(fit,model.overview?2.15f:32.f);
    camera.scale=std::clamp(fit,camera.minimumScale,camera.maximumScale);
    const float dx=((left+right)*.5f-float(centre.x))/camera.scale;
    const float dy=(303.f-float(centre.y))/camera.scale;
    camera.target=b.right*(mid.x-dx)+b.up*(mid.y+dy)+b.eye*mid.z;
    return camera;
}

void OEMOrbit::constrain(const OEMModel& model) {
    const auto lo=model.minimum, hi=model.maximum;
    if (!finite(target)) target=(lo+hi)*.5f;
    if (overview) {
        target={std::clamp(target.x,lo.x,hi.x),std::clamp(target.y,lo.y,hi.y),std::clamp(target.z,lo.z,hi.z)};
        return;
    }
    // Match the Mac's orthographic camera limits. Sliding along the view
    // leaves the user's chosen point exactly where it was on screen.
    const auto b=basis();
    float nearAt=empty,farAt=-empty;
    const auto slab=[&](float wanted,float axis,float low,float high) {
        if (std::abs(axis)<1e-6f) return low<=wanted && wanted<=high;
        auto a=(low-wanted)/axis,c=(high-wanted)/axis;
        if (a>c) std::swap(a,c);
        nearAt=std::max(nearAt,a);
        farAt=std::min(farAt,c);
        return nearAt<=farAt;
    };
    if (slab(target.x,b.eye.x,lo.x,hi.x) && slab(target.y,b.eye.y,lo.y,hi.y) &&
        slab(target.z,b.eye.z,lo.z,hi.z)) {
        target=target+b.eye*std::clamp(0.f,nearAt,farAt);
        return;
    }
    // Outside the projected box the closest point lies on one of its edges.
    const auto corner=[&](int i) { return V{i&1?hi.x:lo.x,i&2?hi.y:lo.y,i&4?hi.z:lo.z}; };
    const auto drawn=[&](V p) { return V{dot(p,b.right),dot(p,b.up),0}; };
    float best=-empty;
    V nearest=lo;
    for (int i=0;i<8;++i) for (int axis:{1,2,4}) {
        if (i&axis) continue;
        const auto start=corner(i),delta=corner(i|axis)-start;
        const auto a=drawn(start-target),v=drawn(delta);
        const float length=dot(v,v);
        const float f=length?std::clamp(-dot(a,v)/length,0.f,1.f):0;
        const auto gap=dot(a+v*f,a+v*f);
        if (gap<best) { best=gap; nearest=start+delta*f; }
    }
    target=nearest;
}
void OEMOrbit::pan(const OEMModel& model,core::Point pixels) {
    target=unproject({centre.x-pixels.x,centre.y-pixels.y});
    constrain(model);
}
void OEMOrbit::turn(const OEMModel& model,float angle,float tilt,V pivot) {
    const auto before=basis();
    const auto offset=target-pivot;
    yaw+=angle;
    if (overview) yaw=std::clamp(yaw,-50*degree,50*degree);
    elevation=std::clamp(elevation+tilt,(overview?-28.f:1.8f)*degree,(overview?28.f:83.1f)*degree);
    const auto after=basis();
    target=pivot+after.right*dot(offset,before.right)+after.up*dot(offset,before.up)+after.eye*dot(offset,before.eye);
    constrain(model);
}
void OEMOrbit::zoom(const OEMModel& model,double factor,V pivot) {
    if (!(factor>0) || !std::isfinite(factor)) return;
    const auto pinned=project(pivot);
    scale=std::clamp(float(scale*factor),minimumScale,maximumScale);
    target=target+(pivot-unproject(pinned,depth(pivot)));
    constrain(model);
}
OEMOrbit OEMOrbit::interpolate(const OEMOrbit& a,const OEMOrbit& b,double fraction) {
    if (fraction>=1) return b;
    const float f=float(std::clamp(fraction,0.,1.));
    const float t=f*f*(3-2*f);
    auto result=b;
    result.target=a.target+(b.target-a.target)*t;
    result.scale=a.scale+(b.scale-a.scale)*t;
    result.yaw=a.yaw+std::remainder(b.yaw-a.yaw,360*degree)*t;
    result.elevation=a.elevation+(b.elevation-a.elevation)*t;
    return result;
}

OEMFrame3D::OEMFrame3D(std::shared_ptr<const OEMModel> scene,OEMOrbit orbit,OEMStyle3D filters)
    : model(std::move(scene)),camera(orbit),style(std::move(filters)) {
    layers.reserve(model->meshes.size());
    for (const auto& mesh:model->meshes) {
        Layer layer=Layer::hidden;
        if ((mesh.landmark && style.hidesLandmarks) ||
            (!mesh.linkKind.empty() && style.hiddenLinks.contains(mesh.linkKind))) {
            layer=Layer::hidden;
        } else if (model->overview) {
            if (!style.floor || !mesh.floor || mesh.floor==style.floor)
                layer=mesh.opacity<1 ? Layer::overlay : Layer::solid;
        } else if (floorMesh(mesh)) {
            layer=style.floor && style.floor!=mesh.floor ? Layer::ghost : Layer::solid;
        } else if (shows(mesh.tiers,style.floor)) {
            layer=mesh.landmark ? Layer::landmark : !mesh.linkKind.empty() ? Layer::overlay : Layer::solid;
        }
        layers.push_back(layer);
    }
}

// The loader builds a compact bounding volume hierarchy once, off the HUD
// thread. As in the Mac's OEMSurface3D.sight, a camera ray answers a pick.
// A visibility query stops at the first blocker. Neither needs a GPU stall.
class OEMHitIndex {
    using Bounds=oem_detail::model::Bounds;
    struct Face { std::uint32_t mesh, first; };
    struct Node {
        Bounds box;
        std::uint32_t first{},count{},after{};
    };
    std::vector<Face> faces;
    std::vector<Node> nodes;
    static const OEMVertex& vertex(const OEMMesh& m,Face face,unsigned index) {
        return m.vertices[m.indices[face.first+index]];
    }
    void split(const OEMModel& scene,std::uint32_t begin,std::uint32_t end,unsigned depth,std::stop_token stop) {
        oem_detail::model::check(!stop.stop_requested());
        const auto index=nodes.size();
        Node node;
        for (auto i=begin;i<end;++i) {
            const auto& mesh=scene.meshes[faces[i].mesh];
            for (unsigned j=0;j<3;++j) node.box.include(vertex(mesh,faces[i],j).position);
        }
        nodes.emplace_back();
        if (end-begin<=12 || depth>=24) {
            node.first=begin;
            node.count=end-begin;
        } else {
            const auto extent=node.box.high-node.box.low;
            const auto axis=extent.x>=extent.y && extent.x>=extent.z ? &V::x : extent.y>=extent.z ? &V::y : &V::z;
            const float centre3=(node.box.low.*axis+node.box.high.*axis)*1.5f;
            const auto partition=std::partition(faces.begin()+begin,faces.begin()+end,[&](Face f) {
                const auto& mesh=scene.meshes[f.mesh];
                const auto sum=vertex(mesh,f,0).position+vertex(mesh,f,1).position+vertex(mesh,f,2).position;
                return sum.*axis < centre3;
            });
            auto mid=static_cast<std::uint32_t>(partition-faces.begin());
            if (mid==begin || mid==end) mid=begin+(end-begin)/2;
            split(scene,begin,mid,depth+1,stop);
            split(scene,mid,end,depth+1,stop);
        }
        node.after=static_cast<std::uint32_t>(nodes.size());
        nodes[index]=node;
    }
    static bool intersects(const Bounds& box,V origin,V direction,float closest) {
        float limit=-empty;
        const auto axis=[&](float x,float d,float low,float high) {
            if (std::abs(d)<1e-8f) return x>=low && x<=high;
            auto a=(low-x)/d,b=(high-x)/d;
            if (a>b) std::swap(a,b);
            closest=std::max(closest,a);
            limit=std::min(limit,b);
            return closest<=limit;
        };
        const auto lo=box.low,hi=box.high;
        return axis(origin.x,direction.x,lo.x,hi.x) && axis(origin.y,direction.y,lo.y,hi.y) &&
               axis(origin.z,direction.z,lo.z,hi.z);
    }

    // Overview outlines may be alpha masks, so their transparent regions
    // must let taps reach the area behind them.
    static bool covered(const OEMModel& scene,const OEMMesh& mesh,Face face,float u,float v) {
        if (mesh.texture<0 || std::size_t(mesh.texture)>=scene.textures.size()) return mesh.opacity>.02f;
        const auto& tex=scene.textures[std::size_t(mesh.texture)];
        if (!tex.width || !tex.height) return false;
        const auto coord=[&](float OEMVertex::*field,unsigned count) {
            const auto t=vertex(mesh,face,0).*field*(1-u-v)+vertex(mesh,face,1).*field*u+vertex(mesh,face,2).*field*v;
            return std::min(count-1,unsigned((tex.clamps?std::clamp(t,0.f,1.f):t-std::floor(t))*float(count)));
        };
        const auto offset=std::size_t(coord(&OEMVertex::v,tex.height))*tex.width+coord(&OEMVertex::u,tex.width);
        return offset<tex.rgba.size()/4 && tex.rgba[offset*4+3]*mesh.opacity>255*.02f;
    }
public:
    explicit OEMHitIndex(const OEMModel& scene,std::stop_token stop) {
        for (std::size_t i=0;i<scene.meshes.size();++i) {
            const auto& m=scene.meshes[i];
            if (!scene.overview && (m.landmark || !m.linkKind.empty())) continue;
            for (std::uint32_t j=0;j+2<m.indices.size();j+=3) faces.push_back({std::uint32_t(i),j});
        }
        if (!faces.empty()) split(scene,0,static_cast<std::uint32_t>(faces.size()),0,stop);
    }
    struct Hit { const OEMMesh* mesh{}; float depth{empty}; };
    Hit trace(const OEMModel& scene,V origin,V dir,float beyond,auto accepts) const {
        using oem_detail::model::cross;
        Hit hit{nullptr,beyond};
        for (std::size_t i=0;i<nodes.size();) {
            const auto& node=nodes[i++];
            if (!intersects(node.box,origin,dir,hit.depth)) { i=node.after; continue; }
            for (auto j=node.first;j<node.first+node.count;++j) {
                const auto f=faces[j];
                if (!accepts(f.mesh)) continue;
                const auto& mesh=scene.meshes[f.mesh];
                const auto a=vertex(mesh,f,0).position;
                const auto b=vertex(mesh,f,1).position-a,c=vertex(mesh,f,2).position-a;
                const auto p=cross(dir,c);
                const float det=dot(b,p);
                if (std::abs(det)<1e-9f) continue;
                const auto t=origin-a;
                const float u=dot(t,p)/det;
                if (u<0 || u>1) continue;
                const auto q=cross(t,b);
                const float v=dot(dir,q)/det;
                if (v<0 || u+v>1) continue;
                const float z=dot(c,q)/det;
                if (z<=hit.depth || (scene.overview && !covered(scene,mesh,f,u,v))) continue;
                hit={&mesh,z};
                if (beyond!=empty) return hit;
            }
        }
        return hit;
    }
    Hit query(const OEMFrame3D& frame,V origin,float beyond=empty) const {
        return trace(*frame.model,origin,frame.camera.basis().eye,beyond,[&](auto index){
            const auto layer=frame.layers[index];
            return layer==OEMFrame3D::Layer::solid || (frame.model->overview && layer==OEMFrame3D::Layer::overlay);
        });
    }
};
float OEMModel::surfaceHeight(OEMVec3 flat,int tier) const {
    if (hitIndex) for (bool anyFloor:{false,true}) {
        const auto hit=hitIndex->trace(*this,flat,{0,1,0},empty,[&](auto index){
            const auto& mesh=meshes[index];
            return floorMesh(mesh) && !mesh.skirt && (anyFloor || mesh.floor==tier);
        });
        if (hit.mesh) return flat.y+hit.depth;
    }
    return flat.y;
}
void OEMModel::indexSurfaces(std::stop_token stop) { hitIndex=std::make_shared<OEMHitIndex>(*this,stop); }

V OEMFrame3D::pivot(core::Point point) const {
    auto origin=camera.unproject(point);
    if (model->hitIndex && disc.contains(point)) {
        const auto hit=model->hitIndex->query(*this,origin);
        if (hit.mesh) return camera.unproject(point,hit.depth);
    }
    return origin;
}
bool OEMFrame3D::visible(V point,float bias) const {
    return disc.contains(camera.project(point)) &&
           (!model->hitIndex || !model->hitIndex->query(*this,point,bias).mesh);
}
std::string OEMFrame3D::area(core::Point point) const {
    if (model->hitIndex && disc.contains(point)) {
        const auto hit=model->hitIndex->query(*this,camera.unproject(point));
        if (hit.mesh) return hit.mesh->area;
    }
    return {};
}
}
