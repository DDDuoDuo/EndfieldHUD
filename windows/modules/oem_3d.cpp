#include "modules/oem_3d.hpp"
#include "modules/map_canvas.hpp"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <condition_variable>
#include <iterator>
#include <limits>
#include <mutex>
#include <numbers>
#include <string_view>
#include <thread>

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
    // Fit the selected floor's actual silhouette, excluding landmarks that
    // could otherwise push the playable floor outside the clear window.
    for (const auto& m:model.meshes)
        if (floorMesh(m) && (!model.overview || !m.area.empty()) && (!tier || m.floor==tier))
            for (const auto& vertex:m.vertices) include(vertex.position);
    if (!finite(lo)) { include(model.minimum); include(model.maximum); }
    if (!finite(lo)) return camera;
    const auto mid=(lo+hi)*.5f;
    const auto span=hi-lo;
    const float fit=.96f*std::min((model.overview?536.f:496.f)/std::max(.001f,span.x),342.f/std::max(.001f,span.y));
    camera.target=b.right*mid.x+b.up*mid.y+b.eye*mid.z;
    camera.minimumScale=keep?keep->minimumScale:fit*(model.overview?1.f:.5f);
    camera.maximumScale=keep?keep->maximumScale:std::max(fit,model.overview?2.15f:32.f);
    camera.scale=std::clamp(fit,camera.minimumScale,camera.maximumScale);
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

std::optional<std::size_t> OEMFrame3D::sample(core::Point p) const {
    if (!disc.contains(p) || !side) return {};
    const auto x=unsigned((p.x-disc.x)*side/disc.width), y=unsigned((p.y-disc.y)*side/disc.height);
    if (x>=side || y>=side) return {};
    return std::size_t(y)*side+x;
}
V OEMFrame3D::pivot(core::Point p) const {
    const auto at=sample(p);
    return camera.unproject(p,at && std::isfinite(depth[*at])?depth[*at]:0);
}
bool OEMFrame3D::visible(V point,float bias) const {
    const auto at=sample(camera.project(point));
    return at && depth[*at]<=camera.depth(point)+bias;
}
std::string OEMFrame3D::area(core::Point p) const {
    const auto at=sample(p);
    if (!at || !model || mesh[*at]>=model->meshes.size()) return {};
    return model->meshes[mesh[*at]].area;
}

namespace {
struct Job {
    std::shared_ptr<const OEMModel> model;
    OEMOrbit camera;
    OEMStyle3D style;
    bool moving;
    std::uint64_t generation;
};
V color(std::uint32_t rgb) { return {float((rgb>>16)&255),float((rgb>>8)&255),float(rgb&255)}; }
struct Vertex {
    V p,ink,light;
    float u,v,height,keyShare;
};

// Shared coverage and barycentric gradients for the orbit and light views.
struct Triangle {
    V a,b,c;
    float dx{},dy{},ex{},ey{};
    bool valid{};
    Triangle(V first,V second,V third):a(first),b(second),c(third) {
        auto u=b-a,v=c-a;
        const float det=u.x*v.y-v.x*u.y;
        valid=std::isfinite(det) && std::abs(det)>=.001f;
        if (valid) { dx=v.y/det; dy=-v.x/det; ex=-u.y/det; ey=u.x/det; }
    }
    template<class Pixel> void paint(unsigned side,Pixel pixel) const {
        if (!valid) return;
        const auto edge=[&](float f) { return int(std::clamp(f,0.f,float(side))); };
        const int x0=edge(std::min({a.x,b.x,c.x})),y0=edge(std::min({a.y,b.y,c.y}));
        const int x1=edge(std::max({a.x,b.x,c.x})+1),y1=edge(std::max({a.y,b.y,c.y})+1);
        if (x0>=x1 || y0>=y1) return;
        for (int y=y0;y<y1;++y) {
            const float xOffset=float(x0)+.5f-a.x,yOffset=float(y)+.5f-a.y;
            float s=xOffset*dx+yOffset*dy,t=xOffset*ex+yOffset*ey;
            auto at=std::size_t(y)*side+std::size_t(x0);
            for (int x=x0;x<x1;++x,++at,s+=dx,t+=ex) {
                if (s<-.00001f || t<-.00001f || s+t>1.00001f) continue;
                pixel(at,s,t,a.z+(b.z-a.z)*s+(c.z-a.z)*t);
            }
        }
    }
};

V unit(V p) { return p*(1/std::sqrt(dot(p,p))); }
const V keyDirection=unit({-550,670,460}),fillDirection=unit({450,260,-540});

// The light is fixed in scene coordinates. A drag, zoom, landmark switch
// or link change reuses this buffer. Only a different scene or tier casts
// again. The worker keeps at most one 2048-square depth map.
struct Shadows {
    static constexpr unsigned side=2048;
    std::weak_ptr<const OEMModel> model;
    int floor{};
    V right{},up{},centre3D{};
    float scale{},bias{};
    std::vector<float> depth;

    V project(V point) const {
        const auto p=point-centre3D;
        return {side*.5f+dot(p,right)*scale,side*.5f-dot(p,up)*scale,dot(p,keyDirection)};
    }
    bool prepare(const Job& job,const std::atomic<std::uint64_t>& generation) {
        if (model.lock()==job.model && floor==job.style.floor) return true;
        model.reset();
        floor=job.style.floor;
        const auto& scene=*job.model;
        right=unit({keyDirection.z,0,-keyDirection.x});
        up={right.z*keyDirection.y,keyDirection.z*right.x-keyDirection.x*right.z,-right.x*keyDirection.y};
        const auto span=scene.maximum-scene.minimum;
        const auto size=std::max({span.x,span.y,span.z,.001f});
        centre3D=(scene.maximum+scene.minimum)*.5f;
        scale=side/(1.6f*size);
        bias=.00006f*std::max(1.f,4*size-25);
        depth.assign(std::size_t(side)*side,empty);
        std::vector<V> positions;
        for (const auto& mesh:scene.meshes) {
            if (!floorMesh(mesh) || (floor && floor!=mesh.floor)) continue;
            positions.clear();
            positions.reserve(mesh.vertices.size());
            for (const auto& vertex:mesh.vertices) positions.push_back(project(vertex.position));
            for (std::size_t i=2;i<mesh.indices.size();i+=3) {
                if (i%3072==2 && generation!=job.generation) return false;
                const auto a=mesh.indices[i-2],b=mesh.indices[i-1],c=mesh.indices[i];
                if (a>=positions.size() || b>=positions.size() || c>=positions.size()) continue;
                Triangle(positions[a],positions[b],positions[c]).paint(side,[&](std::size_t at,float,float,float z) {
                    depth[at]=std::max(depth[at],z);
                });
            }
        }
        model=job.model;
        return true;
    }

    float occlusion(V p,float dzdx,float dzdy,std::size_t seed,bool moving) const {
        if (!finite(p) || p.x<2 || p.y<2 || p.x>=side-2 || p.y>=side-2) return 0;
        // A Vogel disc of five depth comparisons, rotated per pixel. Cache
        // its orientations and use one comparison while the view moves.
        static const auto discTaps=[] {
            std::array<std::array<core::Point,5>,16> result{};
            for (std::size_t i=0;i<result.size();++i)
                for (std::size_t j=0;j<result[i].size();++j) {
                    const auto r=std::sqrt((double(j)+.5)/5);
                    const auto a=double(i)*std::numbers::pi/8+double(j)*2.399963229728653;
                    result[i][j]={r*std::cos(a),r*std::sin(a)};
                }
            return result;
        }();
        const auto& samples=discTaps[((std::uint32_t(seed)*2654435769u)>>28)];
        const unsigned count=moving?1:5;
        float blocked=0;
        for (unsigned i=0;i<count;++i) {
            const auto x=unsigned(p.x+float(samples[i].x)),y=unsigned(p.y+float(samples[i].y));
            const auto cmp=p.z+bias+dzdx*(float(x)+.5f-p.x)+dzdy*(float(y)+.5f-p.y);
            blocked+=float(depth[y*side+x]>cmp);
        }
        return .76f*blocked/float(count);
    }
};
std::uint8_t byte(float c) { return std::uint8_t(std::clamp(c,0.f,255.f)+.5f); }

// A CPU renderer shares the design layer's image provider and therefore its
// circular mask, highlights and transition clock. Geometry is projected
// once per vertex. Orthographic interpolation is affine in screen space.
class Raster {
    OEMFrame3D& frame;
    const Job& job;
    const OEMOrbit::Basis view;
    const float scale,half;
    const std::atomic<std::uint64_t>& generation;
    const Shadows* shadow;
    std::vector<Vertex> vertices;

    V project(V point) const {
        const auto p=point-job.camera.target;
        return {half+dot(p,view.right)*scale,half-dot(p,view.up)*scale,dot(p,view.eye)};
    }
    void store(std::size_t pixel,float z,V c,float alpha,std::uint32_t index,bool writesDepth=true) {
        if (alpha<=.02f || z<frame.depth[pixel]) return;
        const bool solid=alpha>.97f;
        auto* out=&frame.pixels[pixel*4];
        if (alpha<1) {
            const float dst=float(out[3])*(1-alpha)/255;
            const float total=alpha+dst;
            c=(c*alpha+V{float(out[0]),float(out[1]),float(out[2])}*dst)*(1/total);
            alpha=total;
        }
        out[0]=byte(c.x); out[1]=byte(c.y); out[2]=byte(c.z); out[3]=byte(alpha*255);
        if (writesDepth && (solid || !std::isfinite(frame.depth[pixel]))) {
            frame.depth[pixel]=z;
            frame.mesh[pixel]=index;
        }
    }
    static unsigned coord(float f,unsigned length,bool clamps) {
        if (!std::isfinite(f)) return 0;
        const auto unit=clamps?std::clamp(f,0.f,1.f):f-std::floor(f);
        return std::min(length-1,unsigned(unit*float(length)));
    }
    void triangle(const Vertex& a,const Vertex& b,const Vertex& c,const OEMTexture* texture,
                  float opacity,std::uint32_t index,bool receives,bool bridge,bool writesDepth) {
        const Triangle drawn(a.p,b.p,c.p);
        if (!drawn.valid) return;
        const auto inkU=b.ink-a.ink,inkV=c.ink-a.ink;
        const auto lightU=b.light-a.light,lightV=c.light-a.light;
        const Triangle lit(a.light,b.light,c.light);
        const auto slopeX=lightU.z*lit.dx+lightV.z*lit.ex,slopeY=lightU.z*lit.dy+lightV.z*lit.ey;
        const auto dh=b.height-a.height,dv=c.height-a.height;
        const auto perPixel=std::abs(dh*drawn.dx+dv*drawn.ex)+std::abs(dh*drawn.dy+dv*drawn.ey);
        const float contourWidth=std::clamp(perPixel,.22f,1.25f);
        const float strength=perPixel<=.06f || job.moving ? 0.f :
            .3f*std::clamp((8-perPixel)/5,0.f,1.f)*std::clamp((perPixel-.06f)/.28f,0.f,1.f);
        drawn.paint(frame.side,[&](std::size_t pixel,float s,float t,float z) {
            if (bridge) z+=.05f;
            if (z<frame.depth[pixel]) return;
            V ink=a.ink+inkU*s+inkV*t;
            if (receives && lit.valid) {
                const float share=a.keyShare+(b.keyShare-a.keyShare)*s+(c.keyShare-a.keyShare)*t;
                const auto shade=shadow->occlusion(a.light+lightU*s+lightV*t,slopeX,slopeY,pixel,job.moving);
                ink=ink*std::sqrt(std::max(0.f,1-share*shade));
            }
            if (strength>0) {
                const float distance=std::abs(std::remainder(a.height+dh*s+dv*t,12.f));
                ink=ink*(1-strength*std::max(0.f,1-distance/contourWidth));
            }
            auto alpha=opacity;
            const float u=a.u+(b.u-a.u)*s+(c.u-a.u)*t,v=a.v+(b.v-a.v)*s+(c.v-a.v)*t;
            if (texture) {
                const auto tx=coord(u,texture->width,texture->clamps),ty=coord(v,texture->height,texture->clamps);
                const auto* texel=&texture->rgba[(std::size_t(ty)*texture->width+tx)*4];
                ink={ink.x*texel[0]/255,ink.y*texel[1]/255,ink.z*texel[2]/255};
                alpha*=float(texel[3])/255;
            } else if (bridge) {
                const auto blur=std::clamp((1/scale-.25f)/.55f,0.f,1.f);
                const float stripe=std::abs(std::remainder((u+v)*.70710678f,1.45f))<.1595f?.87f:.12f;
                alpha=stripe+(.44f-stripe)*blur;
            }
            store(pixel,z,ink,alpha,index,writesDepth);
        });
    }
    void draw(const OEMMesh& part,std::uint32_t index,bool faded=false) {
        const OEMTexture* texture=nullptr;
        if (part.texture>=0 && std::size_t(part.texture)<job.model->textures.size()) {
            const auto& image=job.model->textures[std::size_t(part.texture)];
            if (image.width && image.height && image.rgba.size()/4/image.width>=image.height) texture=&image;
        }
        const bool bridge=!part.linkKind.empty(),rainbow=part.linkKind=="rainbowBridge";
        const bool receives=shadow && !bridge && !part.landmark && !faded;
        const bool contours=shadow && floorMesh(part) && !job.moving;
        const bool writesDepth=job.model->overview || (!faded && !bridge && !part.landmark);
        vertices.clear();
        vertices.reserve(part.vertices.size());
        for (const auto& v:part.vertices) {
            auto rgb=v.rgb?v.rgb:part.rgb;
            auto ink=color(texture && !rgb?0xffffff:rgb);
            float keyShare=0;
            if (bridge) {
                ink=color(0xe4e4e4);
                if (rainbow) {
                    const auto wave=.042f*v.position.x+.03f*v.position.z+.10f*std::sin(.072f*v.position.z);
                    const auto hue=wave*2*std::numbers::pi_v<float>;
                    ink={165+80*std::sin(hue),165+80*std::sin(hue+2.0944f),165+80*std::sin(hue+4.1888f)};
                }
            } else if (!job.model->overview && !part.landmark) {
                const float key=2.36f*std::max(0.f,dot(v.normal,keyDirection));
                const float fill=.43f*std::max(0.f,dot(v.normal,fillDirection));
                const float hemisphere=.94f*(.6f+.34f*std::clamp(v.normal.y,-1.f,1.f));
                const float total=hemisphere+key+fill;
                keyShare=key/total;
                ink=ink*std::sqrt(total/std::numbers::pi_v<float>);
            }
            const auto light=receives?shadow->project(v.position+v.normal*.36f):V{};
            const float h=contours?job.model->game(v.position).y:0.f;
            vertices.push_back({project(v.position),ink,light,
                                bridge?v.position.x:v.u,bridge?v.position.z:v.v,h,keyShare});
        }
        for (std::size_t i=2;i<part.indices.size();i+=3) {
            if (i%3072==2 && generation!=job.generation) return;
            const auto a=part.indices[i-2],b=part.indices[i-1],c=part.indices[i];
            if (a>=vertices.size() || b>=vertices.size() || c>=vertices.size()) continue;
            triangle(vertices[a],vertices[b],vertices[c],texture,faded?.13f:part.opacity,index,receives,bridge,writesDepth);
        }
    }
    void link(const OEMModelLink& line) {
        if (job.style.hiddenLinks.contains(line.kind) || !shows(line.floors,job.style.floor)) return;
        enum class End { none,triangle,circle,square };
        struct Style { std::string_view kind; unsigned rgb; End mark; float gap; };
        static constexpr Style styles[]={
            {"rope",0xfffc51,End::triangle,0}, {"lift",0xffa232,End::circle,0},
            {"waterLift",0xffe524,End::triangle,0}, {"launch",0xac9ce0,End::square,3},
            {"jumpMachine",0xd96248,End::square,3}, {"zipline",0xffc428,End::circle,3},
            {"mechanismPaths",0xa3f2ef,End::none,2}
        };
        const auto* style=std::find_if(std::begin(styles),std::end(styles),
                                      [&](const Style& s) { return s.kind==line.kind; });
        if (style==std::end(styles)) return; // Bridges have their own deck geometry.
        const V ink=color(style->rgb);
        const float ratio=float(frame.side)/float(disc.width);
        auto mark=[&](V p,float radius,End shape) {
            if (!finite(p) || p.x<-radius || p.y<-radius || p.x>=float(frame.side)+radius || p.y>=float(frame.side)+radius) return;
            const int x0=std::max(0,int(p.x-radius)),x1=std::min(int(frame.side)-1,int(p.x+radius));
            const int y0=std::max(0,int(p.y-radius)),y1=std::min(int(frame.side)-1,int(p.y+radius));
            for (int y=y0;y<=y1;++y) for (int x=x0;x<=x1;++x) {
                const float dx=std::abs(float(x)+.5f-p.x),dy=float(y)+.5f-p.y;
                float distance=std::max(dx,std::abs(dy));
                if (shape==End::circle) distance=std::sqrt(dx*dx+dy*dy);
                if (shape==End::triangle) distance=std::max(dy,1.8f*dx-dy);
                const auto coverage=std::clamp(radius+.5f-distance,0.f,1.f);
                if (coverage<.15f) continue;
                const auto at=std::size_t(y)*frame.side+std::size_t(x);
                store(at,p.z+.35f,ink,coverage,frame.mesh[at],false);
            }
        };
        float travelled=0;
        for (std::size_t i=1;i<line.positions.size();++i) {
            const auto a=project(line.positions[i-1]),b=project(line.positions[i]),d=b-a;
            const auto length=std::hypot(d.x,d.y);
            if (!std::isfinite(length) || length<.001f) continue;
            const auto steps=int(std::min(std::ceil(length),float(frame.side)*4));
            for (int j=0;j<=steps;++j) {
                const float t=float(j)/float(steps);
                if (style->gap && std::fmod((travelled+t*length)/ratio,4+style->gap)>=4) continue;
                mark(a+d*t,ratio*(style->gap?1.1f:1.f),End::circle);
            }
            travelled+=length;
        }
        if (style->mark==End::none) return;
        const float size=style->mark==End::triangle?8.f:style->mark==End::circle?7.f:5.5f;
        for (const auto& point:line.marks) mark(project(point),ratio*size*.5f,style->mark);
    }
public:
    Raster(OEMFrame3D& target,const Job& request,const std::atomic<std::uint64_t>& epoch,
           const Shadows* lighting)
        : frame(target),job(request),view(job.camera.basis()),scale(job.camera.scale*float(target.side)/float(disc.width)),
          half(float(target.side)/2),generation(epoch),shadow(lighting) {}
    bool render() {
        const auto count=std::size_t(frame.side)*frame.side;
        frame.pixels.resize(count*4);
        frame.depth.assign(count,empty);
        frame.mesh.assign(count,std::numeric_limits<std::uint32_t>::max());
        const auto& meshes=job.model->meshes;
        // Slabs and mechanism bodies populate depth. Decks and lines,
        // ghost floors and landmark overlays only test it, in that order.
        const bool overview=job.model->overview;
        for (int pass=0;pass<(overview?2:4);++pass) {
            for (std::size_t i=0;i<meshes.size();++i) {
                if (generation!=job.generation) return false;
                const auto& m=meshes[i];
                if ((m.landmark && job.style.hidesLandmarks) ||
                    (!m.linkKind.empty() && job.style.hiddenLinks.contains(m.linkKind))) continue;
                if (overview) {
                    if (job.style.floor && m.floor && m.floor!=job.style.floor) continue;
                    if ((m.opacity<1)==(pass==1)) draw(m,std::uint32_t(i));
                    continue;
                }
                const bool slab=floorMesh(m);
                if (!slab && !shows(m.tiers,job.style.floor)) continue;
                const bool faded=slab && job.style.floor && job.style.floor!=m.floor;
                const int layer=faded?2:m.landmark?3:!m.linkKind.empty()?1:0;
                if (pass==layer) draw(m,std::uint32_t(i),faded);
            }
            if (pass==1) for (const auto& path:job.model->links) link(path);
        }
        return true;
    }
};
}

struct OEMRenderer3D::Impl {
    std::mutex mutex;
    std::condition_variable condition;
    std::optional<Job> pending;
    std::unique_ptr<OEMFrame3D> ready;
    std::unique_ptr<Shadows> shadows;
    std::atomic<std::uint64_t> generation{};
    bool drawing{};
    std::jthread worker;
    void run(std::stop_token stop) {
        std::unique_lock lock(mutex);
        while (!stop.stop_requested()) {
            condition.wait(lock,[&] { return pending || stop.stop_requested(); });
            if (stop.stop_requested()) break;
            Job job=std::move(*pending);
            pending.reset();
            drawing=true;
            auto light=std::move(shadows);
            lock.unlock();
            std::unique_ptr<OEMFrame3D> frame;
            try {
                frame=std::make_unique<OEMFrame3D>();
                frame->model=job.model;
                frame->camera=job.camera;
                frame->side=job.moving?430:860;
                if (job.model->overview) light.reset();
                else if (!light) light=std::make_unique<Shadows>();
                if ((light && !light->prepare(job,generation)) ||
                    !Raster(*frame,job,generation,light.get()).render()) frame.reset();
            } catch (const std::exception&) { frame.reset(); }
            lock.lock();
            if (generation==job.generation && frame) {
                ready=std::move(frame);
                shadows=std::move(light);
            }
            drawing=false;
        }
    }
    ~Impl() {
        if (!worker.joinable()) return;
        {
            std::lock_guard lock(mutex);
            worker.request_stop();
            ++generation;
        }
        condition.notify_one();
    }
};
OEMRenderer3D::OEMRenderer3D():impl_(std::make_unique<Impl>()) {}
OEMRenderer3D::~OEMRenderer3D()=default;
void OEMRenderer3D::submit(std::shared_ptr<const OEMModel> model,const OEMOrbit& camera,
                           const OEMStyle3D& style,bool moving) {
    if (!model) return;
    auto& i=*impl_;
    std::lock_guard lock(i.mutex);
    if (!i.worker.joinable()) i.worker=std::jthread([&i](std::stop_token stop) { i.run(stop); });
    i.pending=Job{std::move(model),camera,style,moving,i.generation.load()};
    i.condition.notify_one();
}
std::unique_ptr<OEMFrame3D> OEMRenderer3D::poll() {
    std::lock_guard lock(impl_->mutex);
    return std::move(impl_->ready);
}
bool OEMRenderer3D::busy() const {
    std::lock_guard lock(impl_->mutex);
    return impl_->pending || impl_->drawing || impl_->ready;
}
void OEMRenderer3D::cancel() {
    std::lock_guard lock(impl_->mutex);
    ++impl_->generation;
    impl_->pending.reset();
    impl_->ready.reset();
    impl_->shadows.reset();
}
}
