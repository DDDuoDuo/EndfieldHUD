#include "modules/operation_canvas.hpp"
#include <algorithm>
#include <array>
#include <cmath>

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
    flight_=Flight{from,now(),duration};
    nextFrame_=now()+frameInterval();
}

hud_terra_camera_t OperationCanvas::presentationCamera(double time) const {
    if (!flight_) return camera_;
    const auto& from=flight_->from;
    const auto t=d::easing::easeInOut.value(std::clamp((time-flight_->start)/flight_->duration,0.,1.));
    return {{std::lerp(from.center.x,camera_.center.x,t),std::lerp(from.center.y,camera_.center.y,t)},
            std::exp(std::lerp(std::log(from.zoom),std::log(camera_.zoom),t)),camera_.is_flat};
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

std::optional<double> OperationCanvas::nextWakeTime(double) const {
    if (!isActive() || transitioning()) return {};
    if (flight_ || fogChange_ || briefing_) return std::min(nextFrame_,foldDeadline_.value_or(nextFrame_));
    return foldDeadline_;
}

void OperationCanvas::wake(double time) {
    if (!isActive() || transitioning()) return;
    env().now=std::max(env().now,time);
    if (foldDeadline_ && time>=*foldDeadline_) rerender();
    if (time<nextFrame_) return;
    nextFrame_=time+frameInterval();
    if (briefing_) {
        if (!ownsFocus() || time>=briefing_->start+briefing_->end) finishBriefing();
        else drawBriefing(time);
        return;
    }
    if (!flight_ && !fogChange_) return;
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

void OperationCanvas::playPageEntrance(d::Point offset,double delay) {
    if (!state_ || briefing_ || ownsFocus()) { Canvas::playPageEntrance(offset,delay); return; }
    intro_.play(delay);
    if (intro_.active()) {
        d::motion::enter(*surface_,{},clock(),MapIntro::buildTime,delay+MapIntro::reveal);
        for (std::size_t i=0; i<markers_.size(); ++i)
            d::motion::enter(*markers_[i].layer,{0,12},clock(),.35,delay+MapIntro::marks+.018*double(std::min<std::size_t>(i,18)));
        if (panelLayer_) d::motion::enter(*panelLayer_,offset,clock(),.4,delay+MapIntro::marks);
        delay+=MapIntro::marks;
    }
    Canvas::playPageEntrance(offset,delay);
}

bool OperationCanvas::skipPresentation() {
    if (briefing_) { finishBriefing(); return true; }
    if (!intro_.skip()) return false;
    if (surface_) surface_->removeMotion(d::MotionSlot::enter);
    if (panelLayer_) panelLayer_->removeMotion(d::MotionSlot::enter);
    for (const auto& mark:markers_) mark.layer->removeMotion(d::MotionSlot::enter);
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

void OperationCanvas::hover(std::optional<std::size_t> next) {
    if (hover_==next || !outline_) return;
    if (hover_) {
        auto& layer=*markers_[*hover_].layer;
        layer.removeMotion(d::MotionSlot::effect);
        for (const auto channel:{d::Channel::scaleX,d::Channel::scaleY})
            d::motion::animate(layer,channel,1,.16,clock());
    }
    hover_=next;
    updateLocation();
    outline_->setHidden(true);
    if (!next) return;
    auto& layer=*markers_[*next].layer;
    for (const auto channel:{d::Channel::scaleX,d::Channel::scaleY})
        d::motion::animate(layer,channel,1.13,.2,clock(),d::easing::snap);
    if (country_) {
        constexpr std::array jump{0.,-7.,0.,-2.,0.};
        d::motion::keyframes(layer,d::Channel::translateY,jump,{},.5,clock());
        return;
    }
    const auto& surface=state_->resources().surface;
    const auto& sector=surface.sector_geometries[*next];
    std::vector<hud_point_t> edges;
    edges.reserve(sector.edges_len*2);
    for (std::size_t i=0; i<sector.edges_len; ++i) {
        const auto& edge=surface.sector_edges[sector.edges_offset+i];
        edges.push_back(edge.a); edges.push_back(edge.b);
    }
    std::vector<hud_terra_projection_t> points(edges.size());
    if (edges.empty() || hud_terra_project(camera_,edges.data(),edges.size(),points.data())!=HUD_STATUS_OK) return;
    d::PathBuilder path;
    bool visible=false;
    for (std::size_t i=0; i<points.size(); i+=2) {
        const auto a=points[i].point,b=points[i+1].point;
        if (points[i].depth_scale<=0 || points[i+1].depth_scale<=0 ||
            std::hypot(a.x-radius,a.y-radius)>radius || std::hypot(b.x-radius,b.y-radius)>radius) continue;
        path.move({a.x,a.y}).line({b.x,b.y}); visible=true;
    }
    if (!visible) return;
    d::StrokeStyle line;
    line.width=2;
    line.dash={3,2.5};
    outline_->setContent(d::shape("operation.outline.path",{0,0,radius*2,radius*2},path,{},env().palette.yellow(),line));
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
void OperationCanvas::willEndInteraction() { cancelDrag(); hover({}); }
void OperationCanvas::suspendInput() { willEndInteraction(); Canvas::suspendInput(); }
void OperationCanvas::willLeave() {
    const bool rebuild=flight_ || fogChange_ || briefing_ || foldDeadline_;
    if (foldDeadline_) { folded_=true; foldDeadline_.reset(); }
    briefing_.reset();
    flight_.reset();
    fogChange_.reset();
    skipPresentation();
    if (rebuild) deferRerender();
}
void OperationCanvas::didDeactivate() { willLeave(); }
void OperationCanvas::reduceMotionChanged() {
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
        if (!paused && !env().reduceMotion)
            d::motion::keyframes(wave,d::Channel::scaleY,levels,{},1.2,clock(),d::easing::easeInOut,
                                 std::max(1.,std::ceil(value.remaining()/1.2)),false,-i*.08);
    }
    d::motion::enter(bar,{0,-16},clock(),.3);
}
} // namespace endfield::modules
