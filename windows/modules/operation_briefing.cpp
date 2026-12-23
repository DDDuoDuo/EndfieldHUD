#include "modules/operation_canvas.hpp"
#include "native/layer_image_source.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>

namespace endfield::modules {
namespace d=design;
namespace {
// MapOperationBriefingTimeline: an 850-unit perspective camera moving
// between the wide shot, checklist sites and final survey. The native scene
// retains text at display resolution over the independently rendered relief.
constexpr double side=2*d::centreBackdropRadius;
constexpr int resolution=430;
struct Vec { double x,y,z; };
struct Camera {
    Vec target;
    double distance,yaw,pitch;
    Camera blend(Camera other,double fraction) const {
        const auto t=d::easing::easeInOut.value(std::clamp(fraction,0.,1.));
        return {{std::lerp(target.x,other.target.x,t),std::lerp(target.y,other.target.y,t),std::lerp(target.z,other.target.z,t)},
                std::lerp(distance,other.distance,t),yaw+t*std::remainder(other.yaw-yaw,2*std::numbers::pi),
                std::lerp(pitch,other.pitch,t)};
    }
};

template<class Scene>
Camera cameraAt(const Scene& scene,double t) {
    constexpr Camera wide{{0,0,0},1.5,-.32,.66};
    if (t<scene.opening) {
        auto opening=wide;
        opening.yaw+=.2*t/scene.opening;
        return opening;
    }
    auto prior=wide;
    prior.yaw+=.2;
    for (std::size_t i=0; i<scene.sites.size(); ++i) {
        const auto& site=scene.sites[i];
        const Camera shot{{site.x,site.y,site.height+.04},.49,.26+double(i)*.78,.65};
        const auto along=(t-scene.opening-double(i)*scene.shot)/.8;
        if (along<scene.shot/.8) {
            auto pose=prior.blend(shot,along);
            pose.yaw+=std::max(0.,along-1)*.035;
            return pose;
        }
        prior=shot;
        prior.yaw+=(scene.shot/.8-1)*.035;
    }
    auto overview=wide;
    overview.yaw+=.45;
    overview.distance*=1.05;
    auto pose=prior.blend(overview,(t-scene.overview)/.7);
    pose.yaw+=std::max(0.,t-scene.overview-.7)*.06;
    return pose;
}

// Render the extruded map cells and site buildings with a depth buffer.
// Screen z is reciprocal depth, linear across a projected triangle.
struct Relief {
    Camera camera;
    double sn,cs,sp,cp;
    std::vector<std::uint8_t> pixels;
    std::vector<float> depth;
    explicit Relief(Camera pose):camera(pose),sn(std::sin(pose.yaw)),cs(std::cos(pose.yaw)),
        sp(std::sin(pose.pitch)),cp(std::cos(pose.pitch)),pixels(resolution*resolution*4),depth(resolution*resolution) {}

    Vec project(Vec p) const {
        const auto x=p.x-camera.target.x,y=p.y-camera.target.y,z=p.z-camera.target.z;
        const double along=x*sn+y*cs;
        const auto distance=camera.distance-along*cp-z*sp;
        if (distance<.005) return {};
        const auto scale=760.*resolution/850./distance;
        return {resolution*.5+(x*cs-y*sn)*scale,resolution*.5+(along*sp-z*cp)*scale,1./distance};
    }
    void triangle(Vec a,Vec b,Vec c,d::Color color) {
        if (a.z<=0 || b.z<=0 || c.z<=0) return;
        const auto dx=b.x-a.x,dy=b.y-a.y,ex=c.x-a.x,ey=c.y-a.y;
        const auto det=dx*ey-dy*ex;
        if (std::abs(det)<.001) return;
        const int left=std::max(0,int(std::floor(std::min({a.x,b.x,c.x}))));
        const int right=std::min(resolution-1,int(std::ceil(std::max({a.x,b.x,c.x}))));
        const int top=std::max(0,int(std::floor(std::min({a.y,b.y,c.y}))));
        const int bottom=std::min(resolution-1,int(std::ceil(std::max({a.y,b.y,c.y}))));
        for (int y=top;y<=bottom;++y) for (int x=left;x<=right;++x) {
            const auto u=((x+.5-a.x)*ey-(y+.5-a.y)*ex)/det;
            const auto v=((y+.5-a.y)*dx-(x+.5-a.x)*dy)/det;
            if (u<0 || v<0 || u+v>1) continue;
            const auto i=y*resolution+x;
            const float z=float(a.z+(b.z-a.z)*u+(c.z-a.z)*v);
            if (depth[i]>=z) continue;
            depth[i]=z;
            pixels[4*i]=std::uint8_t(255*color.r);
            pixels[4*i+1]=std::uint8_t(255*color.g);
            pixels[4*i+2]=std::uint8_t(255*color.b);
        }
    }
    template<std::size_t N>
    void prism(Vec base,double r,double height,d::Color roof,d::Color wall) {
        const auto top=project({base.x,base.y,base.z+height});
        std::array<Vec,N> upper,lower;
        for (std::size_t i=0;i<N;++i) {
            const auto a=(2.*double(i)+1)*std::numbers::pi/double(N);
            const double x=base.x+r*std::cos(a),y=base.y+r*std::sin(a);
            upper[i]=project({x,y,base.z+height});
            lower[i]=project({x,y,base.z});
        }
        for (std::size_t i=0;i<N;++i) {
            const auto j=(i+1)%N;
            const auto light=.63+.32*std::sin(2.*double(i)*std::numbers::pi/double(N)+.7);
            const d::Color shade{wall.r*light,wall.g*light,wall.b*light};
            triangle(top,upper[i],upper[j],roof);
            triangle(upper[i],upper[j],lower[i],shade);
            triangle(lower[i],lower[j],upper[j],shade);
        }
    }
    void finish() {
        const auto mid=resolution*.5;
        for (int y=0;y<resolution;++y) for(int x=0;x<resolution;++x) {
            const auto i=y*resolution+x;
            const double dx=x-mid,dy=y-mid,r=std::sqrt(dx*dx+dy*dy)/mid;
            if (r>=1) continue;
            if (!depth[i]) {
                const int level=(x%18==0 || y%18==0) ? 17 : 5;
                pixels[i*4]=std::uint8_t(level); pixels[i*4+1]=pixels[i*4+2]=std::uint8_t(level+1);
            }
            pixels[i*4+3]=std::uint8_t(255.*std::clamp((1-r)*7.,0.,1.));
        }
    }
};
} // namespace

void OperationCanvas::beginBriefing() {
    if (env().reduceMotion || !country_ || !options_.images) return;
    const auto& sector=state_->sector(*country_);
    const auto& map=state_->map();
    const auto& size=sector.bounds;
    const auto span=std::max(size.width,size.height);
    if (!sector.cells_len || !(span>0)) return;
    const auto& row=state_->score(*assignment_)["rows"].array().at(*operation_);
    const auto& timing=row["briefing"];
    auto& b=briefing_.emplace();
    b.start=now(); b.opening=timing["opening"].number(); b.shot=timing["shot"].number();
    b.overview=timing["overview"].number(); b.end=timing["end"].number();
    const auto safe=[this](const Json& value) { return env().recordingMode ? text("REDACTED","已隐藏") : value.string(); };
    for (const auto& item:operation()["checklist"].array()) b.items.push_back(safe(item["text"]));
    if (b.items.empty()) b.items.push_back(safe(operation()["title"]));
    b.radius=map.cell_radius/span;
    const auto& relief=state_->resources().relief;
    for (std::size_t i=0;i<sector.cells_len;++i) {
        const auto& cell=map.cells[map.sector_cells[sector.cells_offset+i]];
        const auto point=cell.position;
        double height=.025;
        if (!relief.rgba.empty()) {
            const auto x=unsigned(std::clamp(point.x/map.world_size.width,0.,1.)*(relief.width-1));
            const auto y=unsigned(std::clamp(point.y/map.world_size.height,0.,1.)*(relief.height-1));
            height+=.045*relief.rgba[4*(y*relief.width+x)+1]/255.;
        }
        b.tiles.push_back({(point.x-size.x-size.width*.5)/span,(point.y-size.y-size.height*.5)/span,height});
    }
    // A checklist site lands on the nearest real hex to each of three
    // targets, spread across the sector and starting at the operation.
    const auto& spot=operation()["position"];
    for (std::size_t i=0;i<b.items.size();++i) {
        const auto x=i ? (i==1 ? .22 : -.23) : (spot["x"].number()*map.world_size.width-size.x-size.width*.5)/span;
        const auto y=i ? (i==1 ? .16 : -.17) : (spot["y"].number()*map.world_size.height-size.y-size.height*.5)/span;
        const auto distance=[&](const Briefing::Tile& tile){return std::hypot(tile.x-x,tile.y-y);};
        b.sites.push_back(*std::min_element(b.tiles.begin(),b.tiles.end(),[&](auto a,auto c){return distance(a)<distance(c);}));
    }
    nextFrame_=now()+1./30;
    flight_.reset(); fogChange_.reset();
}

void OperationCanvas::buildBriefing(d::Page& page) {
    auto& b=*briefing_;
    b.tags.clear();
    auto& root=page.makeLayer("map.briefing");
    root.setFrame({d::centreBackdropCentre.x-side/2,d::centreBackdropCentre.y-side/2,side,side});
    root.setAnimatable();
    b.root=&root;
    page.layer().add(root);
    auto& picture=page.makeLayer("map.briefing.scene");
    picture.setFrame({0,0,side,side}); picture.setAnimatable();
    root.add(picture); b.scene=&picture;
    const auto ink=env().palette.yellow();
    const auto chip=d::type::chip().colored(ink);
    const auto title=env().recordingMode ? text("REDACTED","已隐藏") : assignment()["title"].string();
    b.headline=&d::makeText(page.builder(),"map.briefing.title",text("OPERATION","OPERATION")+"   "+focus_->label,
        chip.sized(31),{130,188,600,46},d::TextAlignment::center);
    b.headline->setAnimatable();
    root.add(*b.headline);
    auto& subtitle=d::makeText(page.builder(),"map.briefing.project",title,chip.sized(17).colored(d::white(1)),
        {135,239,590,30},d::TextAlignment::center);
    subtitle.setAnimatable(); root.add(subtitle);
    for (auto* item:{b.headline,&subtitle}) {
        d::motion::wipe(*item,d::WipeOrigin::left,.42,clock(),d::easing::easeOut,b.start-now());
        d::motion::animate(*item,d::Channel::opacity,0.,.38,clock(),d::easing::easeIn,b.start+b.opening-.38-now());
    }
    b.timer=&d::makeText(page.builder(),"map.briefing.timer","",chip.sized(17),{193,668,474,26},d::TextAlignment::center);
    root.add(*b.timer);
    for (std::size_t i=0;i<b.items.size();++i) {
        const auto id="map.briefing.site."+std::to_string(i);
        auto& plate=page.makeLayer(id);
        plate.setFrame({0,0,252,30});
        plate.setContent(d::bordered(id+".plate",{0,0,252,30},d::black(.93),ink));
        plate.setAnimatable();
        plate.add(d::makeText(page.builder(),id+".label",std::to_string(i+1)+"   /   "+b.items[i],
                              chip.sized(12),{9,5,234,20}));
        root.add(plate); b.tags.push_back(&plate);
    }
    d::motion::enter(root,{},clock(),.35,b.start-now());
    drawBriefing(now());
}

void OperationCanvas::drawBriefing(double time) {
    auto& b=*briefing_;
    const auto t=std::max(0.,time-b.start);
    const auto camera=cameraAt(b,t);
    Relief relief(camera);
    const auto color=state_->sector(*country_).colour;
    const auto reveal=std::clamp((t-.15)/1.5,0.,1.);
    for (const auto& tile:b.tiles) {
        const auto share=std::clamp((reveal-.7*std::hypot(tile.x,tile.y))/.48,0.,1.);
        if (share<=0) continue;
        const auto light=.55+tile.height*5;
        const d::Color roof{(.22+.003*color.red)*light,(.22+.003*color.green)*light,(.22+.003*color.blue)*light};
        relief.prism<6>({tile.x,tile.y,-.075},b.radius*1.002,share*(tile.height+.075),roof,roof);
    }
    for (std::size_t i=0;i<b.sites.size();++i) {
        const auto& site=b.sites[i];
        const auto visible=std::clamp((t-b.opening-double(i)*b.shot-.6)/.75,0.,1.);
        auto& tag=*b.tags[i];
        tag.setHidden(visible==0);
        if (!visible) continue;
        const double height=.095*visible;
        const auto accent=env().palette.yellow();
        relief.prism<4>({site.x,site.y,site.height},.021,height,d::white(.97),d::rgb(0xBDBDBD));
        relief.prism<4>({site.x,site.y,site.height+height},.03,.008,accent,d::rgb(0x777777));
        relief.prism<4>({site.x,site.y,site.height+height+.008},.003,height*.4,accent,accent);
        const auto pos=relief.project({site.x,site.y,site.height+height*1.4+.012});
        tag.setHidden(pos.z<=0 || std::hypot(pos.x-resolution*.5,pos.y-resolution*.5)>resolution*.38);
        tag.setPosition({std::clamp(pos.x*side/resolution,215.,645.),std::clamp(pos.y*side/resolution-26.,180.,630.)});
        tag.setValue(d::Channel::opacity,visible);
    }
    relief.finish();
    options_.images->publish("operation.briefing",++briefingRevision_,resolution,resolution,relief.pixels);
    b.scene->setContent(d::image("operation.briefing",{0,0,side,side},
                                 {d::ImageSource::Kind::memory,"operation.briefing",{},briefingRevision_},"resize"));
    if (auto* owned=ownedTimer()) {
        const auto value=text("FOCUS TIME","专注时间")+"   /   "+owned->snapshot(time).timeText();
        if (d::textOf(*b.timer).text()!=value) d::editText(*b.timer,[&](d::TextBlock& block){block.setText(value);});
    }
    b.root->setValue(d::Channel::opacity,std::clamp((b.end-t)/.38,0.,1.));
}

void OperationCanvas::finishBriefing() {
    if (!briefing_) return;
    briefing_.reset();
    if (isActive() && !transitioning()) rerender();
    else deferRerender();
}
} // namespace endfield::modules
