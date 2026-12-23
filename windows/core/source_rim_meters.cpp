#include "core/source_rim_meters.hpp"
#include "modules/hud_design_tokens.hpp"
#include <algorithm>
#include <cmath>
#include <numbers>
#include <limits>

namespace endfield::core::source {
namespace {
namespace design=endfield::modules::design;
// HUDSourceRimMeters, sprite deco_inring01_1. These are in pixels about
// the sprite rect's centre, before the rail's own (possibly mirrored) pose.
constexpr Point artCentre{808.83,-474.13};
constexpr double artRadius=964.44,artHalfWidth=9.16;
constexpr std::array artEnds{135.654,163.694};
constexpr std::array<std::string_view,2> volumeRails{"LeftLine01 (6)","LeftLine01 (5)"};
constexpr std::array<std::string_view,1> brightnessRails{"LeftLine01 (2)"};

double unwrap(double angle,double around)noexcept{
    constexpr double turn=2*std::numbers::pi;
    return angle-turn*std::round((angle-around)/turn);
}

bool resolveMeter(RimMeters::Meter& meter,std::span<const std::string_view> names,
                  std::span<const ResolvedNode> nodes,const Node& ring,const MountedLayoutDocument& document){
    double reference{},low=std::numeric_limits<double>::infinity(),high=-low,lowY{},highY{};
    for(const auto name:names){
        const auto it=std::find_if(nodes.begin(),nodes.end(),[&](const ResolvedNode& n){
            return n.node->name==name&&n.node->parent==ring.id;
        });
        if(it==nodes.end()||it->node->children.size()!=1)return false;
        auto& rail=meter.rails.emplace_back();
        rail.index=static_cast<std::size_t>(it-nodes.begin());
        rail.id=it->node->id;
        rail.local=it->localMatrix;
        const auto& a=rail.local.values;
        const auto scale=std::sqrt(std::abs(a[0]*a[5]-a[1]*a[4]));
        if(!rail.local.finite()||!(scale>0&&std::isfinite(scale)))return false;
        const auto place=[&](Point p){return Point{a[0]*p.x+a[4]*p.y+a[12],a[1]*p.x+a[5]*p.y+a[13]};};
        rail.centre=place(artCentre);
        rail.radius=artRadius*scale;
        rail.halfWidth=artHalfWidth*scale;
        for(const auto& id:{rail.id,it->node->children.front()}){
            const auto* image=document.component("UIImage",id);
            if(image&&(*image)["m_Type"].isNumber()&&(*image)["m_Type"].number()==3)rail.filled.push_back(id);
        }
        for(std::size_t k=0;k<artEnds.size();++k){
            const auto angle=artEnds[k]*std::numbers::pi/180;
            const auto point=place({artCentre.x+artRadius*std::cos(angle),artCentre.y+artRadius*std::sin(angle)});
            const double end=std::atan2(point.y,point.x);
            if(meter.rails.size()==1&&k==0)reference=end;
            const double projected=unwrap(end,reference);
            if(projected<low){low=projected;lowY=point.y;}
            if(projected>high){high=projected;highY=point.y;}
            (k==0?rail.startAngle:rail.endAngle)=end;
        }
    }
    if(!(high>low))return false;
    // The lower end is zero. This gives the two sides opposite turns.
    meter.zero=lowY<highY?low:high;
    meter.full=lowY<highY?high:low;
    for(auto& rail:meter.rails){
        rail.startAngle=unwrap(rail.startAngle,meter.angle(.5));
        rail.endAngle=unwrap(rail.endAngle,meter.angle(.5));
        if(rail.startAngle>rail.endAngle)std::swap(rail.startAngle,rail.endAngle);
        rail.startFraction=std::clamp((rail.startAngle-meter.zero)/(meter.full-meter.zero),0.,1.);
        rail.endFraction=std::clamp((rail.endAngle-meter.zero)/(meter.full-meter.zero),0.,1.);
        if(rail.startFraction>rail.endFraction)std::swap(rail.startFraction,rail.endFraction);
    }
    return true;
}
}

std::optional<RimMeters> RimMeters::resolve(const SceneDefinition& scene,const MountedLayoutDocument& document){
    const auto nodes=scene.nodes();
    const auto ring=std::find_if(nodes.begin(),nodes.end(),[](const Node& n){
        return n.path.ends_with("MiddleDecoNode/MiddleRing01");
    });
    if(ring==nodes.end())return {};
    // The authored WatchPanel_PC has scale zero. Never invert its world.
    const auto local=SourceLayout(scene).resolve();
    RimMeters result;
    result.ring_=static_cast<std::size_t>(ring-nodes.begin());
    const auto& r=local[result.ring_].localMatrix.values;
    result.ringScale_=std::hypot(r[0],r[1],r[2]);
    if(!(result.ringScale_>0&&std::isfinite(result.ringScale_))||
       !resolveMeter(result.meters_[0],volumeRails,local,*ring,document)||
       !resolveMeter(result.meters_[1],brightnessRails,local,*ring,document))return {};
    return result;
}
double RimMeters::fraction(RimKind kind,Point p)const noexcept{
    const auto& m=meter(kind);
    const auto angle=unwrap(std::atan2(p.y,p.x),m.angle(.5));
    return std::clamp((angle-m.zero)/(m.full-m.zero),0.,1.);
}
std::optional<RimKind> RimMeters::hit(Point p,double margin)const noexcept{
    const double distance=std::hypot(p.x,p.y);
    if(!(distance>0))return {};
    const double angle=std::atan2(p.y,p.x),stretch=margin/distance;
    for(const auto kind:rimKinds){
        const auto& m=meter(kind);
        const auto around=unwrap(angle,m.angle(.5));
        for(const auto& rail:m.rails){
            if(around>=rail.startAngle-stretch&&around<=rail.endAngle+stretch&&
               std::abs(std::hypot(p.x-rail.centre.x,p.y-rail.centre.y)-rail.radius)<=rail.halfWidth+margin)return kind;
        }
    }
    return {};
}
RimOverrides RimMeters::overrides(const RimReadings& readings)const{
    RimOverrides out;
    for(const auto kind:rimKinds)if(const auto& reading=readings[kind]){
        const auto& m=meter(kind);
        const double value=share(reading->percent);
        for(const auto& rail:m.rails){
            for(const auto& id:rail.filled)out.properties[id]["m_FillAmount"]=1;
            if(value<=rail.startFraction){
                out.properties[rail.id]["m_Color.a"]=0;
                continue;
            }
            if(value<rail.endFraction){
                // Pull the zero-facing normal back into the rail's rect space.
                const auto angle=m.angle(value);
                const Point normal{m.turn()*std::sin(angle),-m.turn()*std::cos(angle)};
                const auto& a=rail.local.values;
                const double x=a[0]*normal.x+a[1]*normal.y,y=a[4]*normal.x+a[5]*normal.y;
                const double length=std::hypot(x,y);
                out.cuts.emplace(rail.id,ImageHalfPlane{{x/length,y/length},-(a[12]*normal.x+a[13]*normal.y)/length});
            }
            if(reading->dimmed)out.properties[rail.id]["m_Color.a"]=design::fixed::disabledOpacity;
        }
    }
    return out;
}
RimMeters::Cue RimMeters::cue(RimKind kind,double percent)const noexcept{
    const auto& m=meter(kind);
    const double value=share(percent),angle=m.angle(value);
    const double x=std::cos(angle),y=std::sin(angle);
    const auto it=std::find_if(m.rails.begin(),m.rails.end(),[&](const auto& r){return value<=r.endFraction;});
    const auto& rail=it==m.rails.end()?m.rails.back():*it;
    const auto c=rail.centre;
    const double projection=x*c.x+y*c.y;
    const double reach=projection+std::sqrt(std::max(0.,projection*projection-(c.x*c.x+c.y*c.y)+rail.radius*rail.radius));
    return {{reach*x,reach*y},{-m.turn()*y,m.turn()*x},{-x,-y},rail.index};
}
double RimMeters::arcLength(RimKind kind)const noexcept{
    const auto& m=meter(kind);
    const auto mid=cue(kind,SliderRange::percent().maximum/2).point;
    return std::abs(m.full-m.zero)*std::hypot(mid.x,mid.y);
}
float RimMeters::tickOpacity(double distance)noexcept{
    constexpr auto levels=design::metric::rimTickOpacity;
    constexpr auto count=double(levels.size());
    const auto d=std::abs(distance);
    if(!(d>=.5&&d<count+.5))return 0;
    if(d<1)return static_cast<float>(levels.front()*(d-.5)/.5);
    if(d>=count)return static_cast<float>(levels.back()*(count+.5-d)/.5);
    const auto i=static_cast<std::size_t>(d);
    return static_cast<float>(std::lerp(levels[i-1],levels[i],d-static_cast<double>(i)));
}
Rect RimMeters::bounds(RimKind kind,double margin)const noexcept{
    constexpr auto range=SliderRange::percent();
    double halfWidth{};
    for(const auto& rail:meter(kind).rails)halfWidth=std::max(halfWidth,rail.halfWidth);
    const double reach=halfWidth+margin;
    double left=INFINITY,bottom=INFINITY,right=-INFINITY,top=-INFINITY;
    for(double v=range.minimum;v<=range.maximum;v+=range.step){
        const auto c=cue(kind,v);
        const auto past=v==range.minimum?-margin:v==range.maximum?margin:0.;
        for(double across:{-reach,reach})for(double extra:{0.,past}){
            const auto x=c.point.x+across*c.inward.x+extra*c.along.x;
            const auto y=c.point.y+across*c.inward.y+extra*c.along.y;
            left=std::min(left,x);right=std::max(right,x);bottom=std::min(bottom,y);top=std::max(top,y);
        }
    }
    return {left,bottom,right-left,top-bottom};
}
} // namespace endfield::core::source
