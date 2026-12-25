#include "modules/operation_canvas.hpp"
#include "modules/map_state.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <numbers>

namespace endfield::modules {
namespace d=design;
namespace {
constexpr auto middle=d::centreBackdropCentre;
constexpr double radius=d::centreBackdropRadius;
hud_point_t surfacePoint(d::Point p) { return {p.x-middle.x+radius,p.y-middle.y+radius}; }
}

// Transform both ends of a one-unit segment. The new scale preserves the
// size on screen at the first frame of a flight into an enlarged country.
void OperationCanvas::startFlight(hud_terra_camera_t from,double duration) {
    flight_.reset();
    const auto previous=framedCountry_;
    if (framedCountry_!=country_) {
        hud_point_t a[]{from.center,{from.center.x+1,from.center.y}}, b[2]{};
        const auto remap=[&](std::size_t index,std::uint8_t reduce) {
            if (hud_terra_country_points(state_->view(),index,a,2,reduce,b)!=HUD_STATUS_OK) return;
            const auto factor=b[1].x-b[0].x;
            if (factor>0) from.zoom/=factor;
            from.center=a[0]=b[0]; a[1]={a[0].x+1,a[0].y};
        };
        if (framedCountry_) remap(*framedCountry_,1);
        if (country_) remap(*country_,0);
        framedCountry_=country_;
    }
    if (duration<=0 || env().reduceMotion || !isActive() ||
        (from.center.x==camera_.center.x && from.center.y==camera_.center.y && from.zoom==camera_.zoom)) return;
    flight_=Flight{from,now(),duration,previous};
    nextFrame_=now()+frameInterval();
}

hud_terra_camera_t OperationCanvas::presentationCamera(double time) const {
    if (!flight_) return camera_;
    const auto& from=flight_->from;
    const auto t=d::easing::easeInOut.value(std::clamp((time-flight_->start)/flight_->duration,0.,1.));
    // Core Animation interpolates the affine scale and translation of the
    // world layer. The world centre is the inverse of that same transform.
    const auto zoom=std::lerp(from.zoom,camera_.zoom,t);
    const auto mix=[&](double a,double b) { return std::lerp(a*from.zoom,b*camera_.zoom,t)/zoom; };
    return {{mix(from.center.x,camera_.center.x),mix(from.center.y,camera_.center.y)},zoom,camera_.is_flat};
}

void OperationCanvas::land() {
    if (!flight_) return;
    flight_.reset();
    drawSurface();
}

void OperationCanvas::changeFog() {
    if (env().reduceMotion) return;
    fogChange_=FogChange{heldMask(),showFog_,now()};
    nextFrame_=now()+frameInterval();
}

// Keep every gesture delta in the camera but project the terrain, labels
// and routes only once at the next camera tick, like the OEM map.
void OperationCanvas::requestCameraFrame() {
    if (!isActive() || transitioning()) { drawSurface(); return; }
    if (cameraPending_) return;
    cameraPending_=true;
    nextFrame_=std::max(nextFrame_,now());
}

std::optional<double> OperationCanvas::nextWakeTime(double) const {
    if (!isActive() || transitioning()) return {};
    auto wake=foldDeadline_;
    if (cameraPending_ || flight_ || fogChange_ || briefing_) wake=std::min(nextFrame_,wake.value_or(nextFrame_));
    if (introFrame_) wake=std::min(*introFrame_,wake.value_or(*introFrame_));
    return wake;
}

void OperationCanvas::wake(double time) {
    if (!isActive() || transitioning()) return;
    env().now=std::max(env().now,time);
    if (foldDeadline_ && time>=*foldDeadline_) rerender();
    if (introFrame_ && time>=*introFrame_) {
        if (intro_.active()) introFrame_=time+frameInterval();
        else introFrame_.reset();
        drawTerrain(presentationCamera(now()));
    }
    if (time<nextFrame_) return;
    const auto interval=frameInterval();
    nextFrame_=(cameraPending_ && time-nextFrame_<interval ? nextFrame_ : time)+interval;
    if (briefing_) {
        if (!ownsFocus() || time>=briefing_->start+briefing_->end) finishBriefing();
        else drawBriefing(time);
        return;
    }
    if (!cameraPending_ && !flight_ && !fogChange_) return;
    if (flight_ && time>=flight_->start+flight_->duration) flight_.reset();
    if (fogChange_ && time>=fogChange_->start+2.) fogChange_.reset();
    drawSurface();
}

void OperationCanvas::toggleList() {
    if (foldDeadline_) return;
    if (!folded_ && panelLayer_ && !env().reduceMotion) {
        foldDeadline_=now()+.32;
        d::motion::animate(*panelLayer_,d::Channel::translateX,-panel_.width,.32,clock(),d::easing::listSlide);
        d::motion::animate(*panelLayer_,d::Channel::opacity,0.,.3,clock());
        return;
    }
    folded_=!folded_;
    rerender();
}

void OperationCanvas::playEntrance(d::Point offset,double time,double delay) {
    const bool opening=state_ && !briefing_ && !ownsFocus() && !env().reduceMotion;
    Canvas::playEntrance(offset,time,delay+(opening?MapIntro::marks:0));
    if (opening) {
        intro_.play(time+delay);
        // The CRT, loader and scan need only retained compositor tracks.
        // Update GPU constants only while the baked-in layers fade in.
        introFrame_=time+delay+MapIntro::outlines;
        drawTerrain(presentationCamera(now()));
    }
}

bool OperationCanvas::skipPresentation() {
    if (briefing_) { finishBriefing(); return true; }
    const bool waiting=intro_.holdsEntrance();
    const bool skipped=intro_.skip();
    if (introFrame_) {
        introFrame_.reset();
        drawTerrain(presentationCamera(now()));
    }
    if (!skipped) return false;
    if (waiting && isActive()) Canvas::playEntrance({},now(),0);
    return true;
}

bool OperationCanvas::interceptPointerDown(d::Point p,const d::PointerInput&) {
    if (std::hypot(p.x-middle.x,p.y-middle.y)>radius) return false;
    if (archiving_) return true;
    if (foldDeadline_ && p.x<panel_.width && p.y>=panel_.y) return true;
    return skipPresentation();
}
bool OperationCanvas::interceptKey(const d::KeyInput& k) {
    if (skipPresentation()) return true;
    if (archiving_) return true;
    if (k.virtualKey==d::key::escape && rowDrag_) { suspendInput(); return true; }
    if (k.virtualKey==d::key::escape && (drag_ || markDrag_)) { cancelDrag(); return true; }
    return false;
}

bool OperationCanvas::handleRightPointerDown(d::Point p) {
    if (skipPresentation()) return true;
    if (!terrain(p) || country_) return false;
    land();
    const auto sector=pick(surfacePoint(p));
    if (!sector) return false;
    const auto progress=state_->progress(*sector);
    std::vector<d::Menu::Item> options;
    d::Menu::Item item;
    item.id="sector"; item.title=sectorName(*sector)+"    "+std::to_string(std::lround(progress.surveyed*100))+"%";
    item.enabled=false;
    options.push_back(item);
    item.id="open"; item.title=progress.held ? text("Open this sector","进入该区域")
        : heldMask() ? text("Unlock","解锁")+"    "+std::to_string(state_->sector(*sector).cost) : text("Start","开始");
    item.enabled=progress.held || progress.can_unlock || !heldMask();
    options.push_back(item);
    if (progress.held && !env().recordingMode && !state_->readOnly() && !unlocking_ && state_->assignments().size()<64) {
        item.id="create"; item.title=text("New assignment here","在此建立委托"); item.separatorBefore=true;
        options.push_back(item);
    }
    openMenu("map.sector",std::move(options),d::Rect{p.x,p.y,1,1},nullptr,150.,
        [this,index=*sector](const d::Menu::Item& chosen) {
            select(index);
            if (chosen.id=="create" && country_==index) begin(Edit::create);
        });
    return true;
}

// TerraSurface.updatePulses. The rings have their own compositor channels:
// no camera invalidation, map draw, or application timer for an idle pulse.
void OperationCanvas::updatePulses(bool stop) {
    const bool run=!stop && isActive() && !briefing_ && !env().reduceMotion && !(options_.lowPower && options_.lowPower());
    auto remaining=run ? MapSurfaceGeometry::pulsingPinLimit : 0u;
    const auto pulse=[&](d::Layer& layer,bool ground,bool selected,double delay) {
        layer.removeMotion(d::MotionSlot::effect);
        if (!remaining) {
            layer.setValue(d::Channel::opacity,ground ? 0 : selected ? .65 : .25);
            return;
        }
        --remaining;
        layer.setValue(d::Channel::opacity,0);
        const std::array growth=ground ? std::array{.3,1.7} : std::array{.65,2.7};
        const std::array alpha=ground ? std::array{0.,.95,0.} : std::array{.05,.65,0.};
        const auto curve=ground ? d::easing::standard : d::easing::easeOut;
        const double duration=ground ? 2.4 : 1.7;
        constexpr double loop=std::numeric_limits<double>::infinity();
        for (auto c:{d::Channel::scaleX,d::Channel::scaleY})
            d::motion::keyframes(layer,c,growth,{},duration,clock(),curve,loop,false,delay);
        d::motion::keyframes(layer,d::Channel::opacity,alpha,std::array{0.,.12,1.},duration,clock(),curve,loop,false,delay);
    };
    if (player_.waves[0]) {
        pulse(*player_.waves[0],true,false,0);
        pulse(*player_.waves[1],true,false,1.2);
    }
    if (!country_ || assignment_) return;
    if (hover_ && markers_[*hover_].pulse) pulse(*markers_[*hover_].pulse,false,true,0);
    for (std::size_t i=markers_.size();i-- > 0;) if (i!=hover_ && markers_[i].pulse)
        pulse(*markers_[i].pulse,false,false,0);
}

void OperationCanvas::hover(std::optional<std::size_t> next) {
    if (hover_==next || !outline_) return;
    if (country_ && hover_) {
        auto& layer=*markers_[*hover_].layer;
        layer.removeMotion(d::MotionSlot::effect);
        for (const auto channel:{d::Channel::scaleX,d::Channel::scaleY})
            d::motion::animate(layer,channel,1,.16,clock());
    }
    hover_=next;
    updateLocation();
    outline_->setHidden(true);
    if (country_ && !assignment_ && markers_.size()>MapSurfaceGeometry::pulsingPinLimit-2) updatePulses();
    if (!next) return;
    if (country_) {
        auto& layer=*markers_[*next].layer;
        for (const auto channel:{d::Channel::scaleX,d::Channel::scaleY})
            d::motion::animate(layer,channel,assignment_ ? .94/.86 : 1.13,.2,clock(),d::easing::snap);
        if (auto* cap=markers_[*next].cap) {
            constexpr std::array jump{0.,-5*demoScale,0.},times{0.,.4,1.};
            d::motion::keyframes(*cap,d::Channel::translateY,jump,times,.5,clock());
        }
        return;
    }
    // The outline texture holds the home block at rest. Project just the
    // hovered sector here, once per changed hover, so moving the pointer
    // neither rebuilds the world texture nor resubmits the terrain pass.
    const bool picking=unlocking_ || !heldMask();
    if (picking ? !(survey_.pickable&(1u<<*next)) : (showFog_ && !state_->progress(*next).held)) return;
    if (!picking && state_->progress()["home"].string()==state_->sectorID(*next)) return;
    const auto& surface=state_->resources().surface;
    const auto& sector=surface.sector_geometries[*next];
    const auto& source=state_->sector(*next);
    const auto& map=surface.map;
    const auto lift=picking ? 0. : 6.6;
    std::vector<hud_point_t> world;
    const unsigned corners=sector.has_oval ? 64u : 6u;
    const auto polygons=sector.has_oval ? 1u : source.cells_len;
    world.reserve(std::size_t(corners)*polygons+2*sector.edges_len);
    for (unsigned n=0;n<polygons;++n) {
        const auto origin=sector.has_oval ? sector.oval.centre : map.cells[map.sector_cells[source.cells_offset+n]].position;
        const auto rx=sector.has_oval ? sector.oval.radii.width : map.cell_radius*1.06;
        const auto ry=sector.has_oval ? sector.oval.radii.height : map.cell_radius*1.06;
        for (unsigned k=0;k<corners;++k) {
            const auto angle=(k-.5)*2*std::numbers::pi/corners;
            world.push_back({origin.x+std::cos(angle)*rx,origin.y+std::sin(angle)*ry-lift});
        }
    }
    for (std::size_t i=0; i<sector.edges_len; ++i) {
        const auto& edge=surface.sector_edges[sector.edges_offset+i];
        world.push_back({edge.a.x,edge.a.y-lift});world.push_back({edge.b.x,edge.b.y-lift});
    }
    std::vector<hud_terra_projection_t> points(world.size());
    if (world.empty() || hud_terra_project(camera_,world.data(),world.size(),points.data())!=HUD_STATUS_OK) return;
    const auto at=[&](std::size_t i){return d::Point{points[i].point.x,points[i].point.y};};
    d::PathBuilder wash,path;
    for (std::size_t i=0;i<polygons;++i) {
        wash.move(at(i*corners));
        for (unsigned k=1;k<corners;++k) wash.line(at(i*corners+k));
        wash.close();
    }
    if (sector.has_oval) path=wash;
    else for (std::size_t i=std::size_t(polygons)*corners;i<points.size();i+=2) path.move(at(i)).line(at(i+1));
    const auto c=sector.colour;
    const d::Color tone{c.red/255.,c.green/255.,c.blue/255.,1};
    const auto fill=d::withAlpha(d::darkened(tone,picking ? .3 : .28),.3);
    const auto ink=picking ? env().palette.yellow() : d::withAlpha(d::mixed(tone,d::white(1),.2),.92);
    d::StrokeStyle line;
    line.width=(picking ? 2. : 1.6)*camera_.zoom*demoScale;
    line.cap="round";
    const auto bounds=d::localBounds(*outline_);
    auto block=d::frameNode("operation.hover",bounds);
    Json::Array layers;
    if (!picking) layers.push_back(d::shape("operation.hover.side",{0,3.3*camera_.zoom*demoScale,bounds.width,bounds.height},
        wash,d::withAlpha(d::darkened(tone,.64),1-std::pow(.8,5))));
    layers.push_back(d::shape("operation.hover.wash",bounds,wash,fill));
    layers.push_back(d::shape("operation.hover.contour",bounds,path,{},ink,line));
    d::addChildren(block,std::move(layers));
    outline_->setContent(std::move(block));
    outline_->setHidden(false);
    d::motion::enter(*outline_,{},clock(),.16);
}

void OperationCanvas::handlePointerMoved(std::optional<d::Point> p) {
    if (drag_ || markDrag_ || briefing_ || flight_ || transitioning()) return;
    hover(p && !intro_.active() && terrain(*p) ? pick(surfacePoint(*p)) : std::nullopt);
}
std::optional<d::Cursor> OperationCanvas::cursor(std::optional<d::Point> p) const {
    if (drag_ || markDrag_) return d::Cursor::closedHand;
    if (!grips_.empty()) if (auto grip=d::DragGrip::cursor(rowDrag_.has_value(),grips_,p,root())) return grip;
    if (p && !briefing_ && !intro_.active() && terrain(*p)) return d::Cursor::openHand;
    return {};
}
void OperationCanvas::willEndInteraction() {
    cancelDrag();
    if (cameraPending_) drawSurface();
    hover({});
}
void OperationCanvas::suspendInput() { willEndInteraction(); Canvas::suspendInput(); }
void OperationCanvas::willLeave() {
    updatePulses(true);
    const bool rebuild=cameraPending_ || flight_ || fogChange_ || briefing_ || foldDeadline_;
    cameraPending_=false;
    if (foldDeadline_) { folded_=true; foldDeadline_.reset(); }
    briefing_.reset();
    flight_.reset();
    fogChange_.reset();
    intro_.skip();
    if (introFrame_) {
        introFrame_.reset();
        drawTerrain(camera_);
    }
    if (rebuild) deferRerender();
}
void OperationCanvas::didDeactivate() { willLeave(); }
void OperationCanvas::reduceMotionChanged() {
    updatePulses();
    if (!env().reduceMotion) return;
    skipPresentation();
    if (foldDeadline_) rerender();
    if (fogChange_ || flight_) {
        fogChange_.reset(); flight_.reset();
        if (isActive()) drawSurface(); else deferRerender();
    }
}

void OperationCanvas::buildFocusBar(d::Page& page) {
    auto* work=ownedTimer();
    if (!work) return;
    const auto value=work->snapshot(now());
    auto& bar=page.makeLayer("map.focus.bar");
    bar.setFrame({35,8,520,68});
    bar.setContent(d::solid("map.focus.plate",{0,0,520,68},d::black(.93)));
    bar.setAnimatable();
    page.layer().add(bar);
    const auto title=d::type::chip().sized(12).colored(env().palette.yellow());
    bar.add(d::makeText(page.builder(),"map.focus.code",focus_->label,title,{12,6,118,16}));
    clock_=&d::makeText(page.builder(),"map.focus.clock",value.timeText(),title.sized(25),{12,26,128,30});
    bar.add(*clock_);
    const auto icon=[&](const char* id,std::string label,d::Icon glyph,double x) -> d::IconButton& {
        auto& button=page.make<d::IconButton>(id,label,glyph);
        button.layer().setPosition({x,34});
        bar.add(button.layer()); page.add(button);
        return button;
    };
    const auto paused=value.phase==WorkModePhase::paused;
    auto& pause=icon("map.focus.pause",paused ? text("Resume","继续") : text("Pause","暂停"),paused ? d::Icon::play : d::Icon::pause,158);
    pause.onActivate=[this]{
        if (auto* owned=ownedTimer()) {
            if (owned->snapshot(now()).phase==WorkModePhase::paused) owned->resume(now());
            else owned->pause(now());
            rerender();
        }
    };
    auto& done=page.make<d::Button>("map.focus.step",text("STEP COMPLETE","完成步骤"),d::Icon::check,
                                   d::Button::Kind::primary,d::Button::Height::compact);
    done.place({261,21},206);
    done.onActivate=[this] {
        if (!ownsFocus()) return;
        for (const auto& a:state_->assignments()) for (const auto& op:a["operations"].array()) {
            if (op["id"].string()!=focus_->id) continue;
            Json::Object change{{"verb","toggle"},{"assignment",a["id"]},{"operation",op["id"]}};
            const auto& items=op["checklist"].array();
            if (!items.empty()) {
                const auto first=std::find_if(items.begin(),items.end(),[](const Json& item){return !item["done"].boolean();});
                if (first==items.end()) return;
                change["item"]=int(first-items.begin());
            }
            if (apply(std::move(change))) rerender();
            return;
        }
    };
    bar.add(done.layer()); page.add(done);
    auto& stop=icon("map.focus.end",text("END","结束"),d::Icon::x,492);
    stop.onActivate=[this]{ endFocus(); rerender(); };
    for (int i=0; i<10; ++i) {
        auto& wave=page.makeLayer("map.wave."+std::to_string(i));
        wave.setFrame({184.+i*7,24,3,20});
        wave.setContent(d::solid(wave.id()+".bar",{0,0,3,20},env().palette.yellow()));
        wave.setAnimatable(); bar.add(wave);
        constexpr std::array levels{.3,1.1,.5,1.3,.45,.3};
        if (!paused && !env().reduceMotion && !(options_.lowPower && options_.lowPower()))
            d::motion::keyframes(wave,d::Channel::scaleY,levels,{},1.2,clock(),d::easing::easeInOut,
                                 std::max(1.,std::ceil(value.remaining()/1.2)),false,-i*.08);
    }
    d::motion::enter(bar,{0,-16},clock(),.3);
}
} // namespace endfield::modules
