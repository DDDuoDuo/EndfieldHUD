#include "modules/operation_canvas.hpp"
#include "native/layer_image_source.hpp"
#include <algorithm>
#include <cmath>
#include <numbers>

namespace endfield::modules {
namespace d=design;
namespace {
// MapOperationBriefingTimeline: an 850-unit perspective camera moving
// between the wide shot, checklist sites and final survey. The native scene
// retains text at display resolution over the independently rendered relief.
constexpr double side=2*d::centreBackdropRadius;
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

// Keep HUD labels and GPU geometry locked to one projection. These are the
// homogeneous clip-space rows, with screen y growing down only at display.
void projectCamera(operation_gpu::Briefing& frame,const Camera& camera) {
    constexpr double lens=2.*760/850;
    const double sn=std::sin(camera.yaw),cs=std::cos(camera.yaw);
    const double sp=std::sin(camera.pitch),cp=std::cos(camera.pitch);
    const auto axis=[&](double x,double y,double z,double offset=0.) {
        const auto p=camera.target;
        return operation_gpu::Vector{float(x),float(y),float(z),float(offset-x*p.x-y*p.y-z*p.z)};
    };
    frame.across=axis(lens*cs,-lens*sn,0);
    frame.up=axis(-lens*sn*sp,-lens*cs*sp,lens*cp);
    frame.forward=axis(-sn*cp,-cs*cp,-sp,camera.distance);
}
Vec project(const operation_gpu::Briefing& frame,Vec p) {
    const auto dot=[&](const operation_gpu::Vector& row) { return p.x*row[0]+p.y*row[1]+p.z*row[2]+row[3]; };
    const auto z=dot(frame.forward);
    if (z<.005) return {};
    return {(1+dot(frame.across)/z)*side*.5,(1-dot(frame.up)/z)*side*.5,z};
}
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
    auto tiles=std::make_shared<std::vector<Briefing::Tile>>();
    tiles->reserve(sector.cells_len);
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
        tiles->push_back({(point.x-size.x-size.width*.5)/span,(point.y-size.y-size.height*.5)/span,height});
    }
    // A checklist site lands on the nearest real hex to each of three
    // targets, spread across the sector and starting at the operation.
    const auto& spot=operation()["position"];
    for (std::size_t i=0;i<b.items.size();++i) {
        const auto x=i ? (i==1 ? .22 : -.23) : (spot["x"].number()*map.world_size.width-size.x-size.width*.5)/span;
        const auto y=i ? (i==1 ? .16 : -.17) : (spot["y"].number()*map.world_size.height-size.y-size.height*.5)/span;
        const auto distance=[&](const Briefing::Tile& tile){return std::hypot(tile.x-x,tile.y-y);};
        b.sites.push_back(*std::min_element(tiles->begin(),tiles->end(),[&](auto a,auto c){return distance(a)<distance(c);}));
    }
    b.tiles=std::move(tiles);
    nextFrame_=now()+frameInterval();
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
    auto frame=std::make_shared<operation_gpu::Briefing>();
    projectCamera(*frame,cameraAt(b,t));
    frame->tiles=b.tiles;
    frame->radius=float(b.radius*1.002);
    const auto color=state_->sector(*country_).colour;
    frame->sector={.22f+.003f*color.red,.22f+.003f*color.green,.22f+.003f*color.blue,
                   float(std::clamp((t-.15)/1.5,0.,1.))};
    const auto ink=env().palette.yellow();
    frame->accent={float(ink.r),float(ink.g),float(ink.b)};
    for (std::size_t i=0;i<b.sites.size();++i) {
        const auto& site=b.sites[i];
        const auto visible=std::clamp((t-b.opening-double(i)*b.shot-.6)/.75,0.,1.);
        auto& tag=*b.tags[i];
        tag.setHidden(visible==0);
        if (!visible) continue;
        const double height=.095*visible;
        frame->sites.at(i)={float(site.x),float(site.y),float(site.height),float(visible)};
        frame->siteCount=unsigned(i+1);
        const auto pos=project(*frame,{site.x,site.y,site.height+height*1.4+.012});
        tag.setHidden(pos.z<=0 || std::hypot(pos.x-side*.5,pos.y-side*.5)>side*.38);
        tag.setPosition({std::clamp(pos.x,215.,645.),std::clamp(pos.y-26.,180.,630.)});
        tag.setValue(d::Channel::opacity,visible);
    }
    options_.images->publishMap("operation.briefing",++briefingRevision_,unsigned(side),std::move(frame));
    b.scene->setContent(d::image("operation.briefing",{0,0,side,side},
                                 {d::ImageSource::Kind::memory,"operation.briefing",{},options_.images->mapBinding("operation.briefing")},"resize"));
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
