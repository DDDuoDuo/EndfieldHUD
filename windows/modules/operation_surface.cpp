#include "modules/operation_canvas.hpp"
#include "modules/map_state.hpp"
#include "modules/hud_design_format.hpp"
#include "native/layer_image_source.hpp"
#include <algorithm>
#include <cmath>

namespace endfield::modules {
namespace d = design;
namespace {
constexpr d::Point center = d::centreBackdropCentre;
constexpr double radius = d::centreBackdropRadius, side = radius * 2;
constexpr d::Rect disc{center.x-radius, center.y-radius, side, side};
constexpr hud_terra_camera_t overview{{600, 800}, .62, 0};
hud_point_t local(d::Point p) { return {p.x-disc.x, p.y-disc.y}; }

hud_point_t world(const OperationState& state, const OperationState::Json& op) {
    const auto& point = op["operations"].isArray()
        ? (op["pin"].isNull() ? op["operations"].array().front()["position"] : op["pin"])
        : op["position"];
    const auto size = state.map().world_size;
    return {point["x"].number()*size.width, point["y"].number()*size.height};
}
} // namespace

void OperationCanvas::frame(double duration) {
    const auto previous=presentationCamera(now());
    if (!country_) {
        camera_ = overview;
        const auto& home = state_->progress()["home"];
        if (home.isString()) if (const auto i = state_->sectorIndex(home.string()))
            hud_terra_framing(state_->view(), *i, &camera_);
        const auto initial = camera_;
        hud_terra_constrain(state_->view(), initial, nullptr, nullptr, &camera_);
        startFlight(previous,duration);
        return;
    }
    std::vector<hud_point_t> points;
    for (const auto& a : state_->assignments()) if (a["sector"].string() == state_->sectorID(*country_))
        points.push_back(world(*state_,a));
    hud_terra_country_framing(state_->view(), *country_, points.data(), points.size(), &camera_, &limit_);
    if (assignment_) {
        points.clear();
        for (const auto& op : assignment()["operations"].array()) points.push_back(world(*state_, op));
        hud_terra_assignment_framing(state_->view(), *country_, points.data(), points.size(), &camera_);
    }
    startFlight(previous,assignment_ ? .7 : 1.);
}

void OperationCanvas::buildSurface(d::Page& page) {
    auto& surface = page.makeLayer("operation.surface");
    surface.setFrame(disc);
    surface.setAnimatable();
    surface_ = &surface;
    page.layer().add(surface);
    hover_.reset();
    outline_=&page.makeLayer("operation.outline");
    outline_->setFrame(disc);
    outline_->setAnimatable();
    outline_->setHidden(true);
    page.layer().add(*outline_);
    route_ = nullptr;
    if (assignment_) {
        route_ = &page.makeLayer("operation.route");
        route_->setFrame(disc);
        page.layer().add(*route_);
    }
    places_.clear();
    const auto place=[&](hud_str_t raw,hud_point_t point,bool city) {
        const std::string id(reinterpret_cast<const char*>(raw.data),raw.len);
        const auto name=[&]() -> std::string {
            if (id=="lungmen") return text("Lungmen","龙门");
            if (id=="tara") return text("Tara","塔拉");
            if (id=="icefield") return text("Infy Icefield","因菲冰原");
            if (id=="foehn") return text("Foehn Hotlands","焚风热土");
            if (id=="clariside") return text("Sea of Clariside","克拉利赛德海");
            if (id=="unknown") return text("Unknown Area","未知区域");
            return id;
        };
        if (country_) {
            const auto stored=point;
            if (hud_terra_country_points(state_->view(),*country_,&stored,1,0,&point)!=HUD_STATUS_OK) return;
        }
        auto& label=d::makeText(page.builder(),"operation.place."+id,name(),
            d::type::chip().sized(city ? 10. : 11.).colored(d::white(city ? .93 : .62)),
            {0,0,136,16},d::TextAlignment::center);
        label.setAnimatable();
        page.layer().add(label);
        places_.push_back({point,&label,city});
    };
    const auto& map=state_->map();
    if (!country_) for (std::size_t i=0; i<map.geography_len; ++i)
        place(map.geography[i].id,map.geography[i].position,false);
    for (std::size_t i=0; i<map.cities_len; ++i) {
        const auto& city=map.cities[i];
        if (!country_ || city.sector==*country_) place(city.id,city.position,true);
    }
    markers_.clear();
    const auto marker = [&](std::size_t index, hud_point_t point, std::string name, bool active) {
        const auto id = "operation.marker." + std::to_string(index);
        const auto stored = point;
        if (country_) {
            if (hud_terra_country_points(state_->view(), *country_, &stored, 1, 0, &point)!=HUD_STATUS_OK) return;
        }
        auto& plate = page.makeLayer(id);
        auto style = d::type::chip().sized(country_ ? 12. : 10.).colored(active ? env().palette.yellow() : d::fixed::onDarkTag);
        auto& label = d::makeText(page.builder(), id+".label", name, style, {0, 2, 100, 14}, d::TextAlignment::center);
        const auto width = std::clamp(std::ceil(d::preferredWidth(d::textOf(label), env().text))+10, 36., 128.);
        d::setLine(label, {0,2,width,14});
        plate.setFrame({0,0,width,18});
        plate.setAnimatable();
        plate.setContent(d::solid(id+".plate", {0,0,width,18}, d::black(.78)));
        if (country_) {
            const auto& score=assignment_ ? state_->score(*assignment_)["rows"].array()[index] : state_->score(index);
            const auto status=score["status"].integer();
            const auto color=status==HUD_OPERATION_CLEARED ? d::fixed::green :
                status==HUD_OPERATION_LOCKED ? d::fixed::steel2 :
                status==HUD_OPERATION_OVERDUE ? d::fixed::red : env().palette.yellow();
            auto& cap=page.makeLayer(id+".cap");
            cap.setFrame({width/2-3,-12,6,13});
            d::setBackground(cap,color,3);
            plate.add(cap);
            auto& bar=page.makeLayer(id+".progress");
            bar.setFrame({0,18,width,2});
            d::setBackground(bar,d::black(.7));
            plate.add(bar);
            const auto progress=score["progress"].number();
            if (progress>0) {
                auto& lit=page.makeLayer(id+".progress.fill");
                lit.setFrame({0,0,width*progress,2});
                d::setBackground(lit,color);
                bar.add(lit);
            }
            if (assignment_ && active) {
                auto& rim=page.makeLayer(id+".selected");
                rim.setFrame({-3,-3,width+6,26});
                rim.setContent(d::bordered(id+".selected.border",{0,0,width+6,26},{},color,1.5));
                plate.add(rim);
            }
        }
        plate.add(label);
        page.layer().add(plate);
        markers_.push_back({index,point,stored,&plate,std::move(name)});
    };
    if (!country_) {
        for (std::size_t i=0; i<state_->map().sectors_len; ++i) {
            const auto progress = state_->progress(i);
            marker(i, state_->sector(i).label, sectorName(i), unlocking_ ? progress.can_unlock : progress.held);
        }
    } else if (assignment_) {
        const auto& ops = assignment()["operations"].array();
        const auto& rows = state_->score(*assignment_)["rows"].array();
        for (std::size_t i=0; i<ops.size(); ++i)
            marker(i, world(*state_,ops[i]), rows[i]["label"].string(), operation_ == i);
    } else {
        const auto& assignments = state_->assignments();
        for (std::size_t i=0; i<assignments.size(); ++i) {
            const auto& a = assignments[i];
            if (a["sector"].string()==state_->sectorID(*country_))
                marker(i, world(*state_,a), env().recordingMode ? "••" : a["code"].string(), true);
        }
    }
    if (heldMask() && !assignment_ && edit_==Edit::none && !unlocking_) {
        // MapOperationLocation lives on the map, independently of the list.
        // Update only its text and three stat chips when the sector changes.
        constexpr double top=disc.y+500*demoScale,right=disc.x+758*demoScale;
        const auto dark=env().palette.onSurface(true);
        auto& block=page.makeLayer("map.location");
        block.setFrame(d::metric::box);
        block.add(d::makeText(page.builder(),"map.location.key",text("LOCATION","LOCATION"),
            {8*demoScale,d::FontWeight::regular,country_ ? d::fixed::notch : dark.token(d::ThemeToken::segmentedText),1,.14,true},
            {center.x,top,right-center.x,8*demoScale},d::TextAlignment::right));
        auto& group=page.makeLayer("map.location.nameGroup");
        group.setAnimatable();
        location_.nameGroup=&group;
        const d::TextStyle style{30*demoScale,d::FontWeight::black,
            country_ ? d::fixed::nearBlack : dark.token(d::ThemeToken::titleText),1,.04,true};
        if (!country_) {
            location_.shadow=&d::makeText(page.builder(),"map.location.shadow","",style.colored(d::black(.6)),{});
            group.add(*location_.shadow);
        }
        location_.name=&d::makeText(page.builder(),"map.location.name","",style,{});
        location_.symbol=&page.makeLayer("map.location.emblem");
        location_.symbol->setFrame({0,0,30*demoScale,30*demoScale});
        group.add(*location_.symbol);
        group.add(*location_.name);block.add(group);
        for (std::size_t i=0;i<location_.chips.size();++i) {
            auto& chip=page.own<d::Chip>("map.location.chip."+std::to_string(i),"",d::Chip::Variant::dark);
            location_.chips[i]=&chip;
            block.add(chip.layer());
        }
        if ((heldMask()&(heldMask()-1))!=0) {
            auto& button=page.make<d::Button>("map.location.next",text("QUICK SWITCH","快速切换"),d::Icon::play,
                d::Button::Kind::secondary,d::Button::Height::compact);
            button.place({right-button.preferredWidth(),top+52*demoScale+18});
            button.onActivate=[this]{switchLocation();};
            block.add(button.layer());page.add(button);
        }
        page.layer().add(block);page.stagger(block);
    }
    drawSurface();
}

std::optional<std::size_t> OperationCanvas::nearestHeld() const {
    if (country_) return country_;
    std::optional<std::size_t> result;
    double best{};
    for (std::size_t i=0;i<state_->map().sectors_len;++i) {
        if (!state_->progress(i).held) continue;
        const auto point=state_->sector(i).centroid;
        const auto distance=std::hypot(point.x-camera_.center.x,point.y-camera_.center.y);
        if (!result || distance<best) { result=i; best=distance; }
    }
    return result;
}

void OperationCanvas::switchLocation(int direction) {
    const auto nearest=nearestHeld();
    if (!nearest) return;
    const auto& owned=state_->progress()["unlocked"].array();
    const auto current=state_->sectorID(*nearest);
    std::size_t at=0;
    while (at<owned.size() && owned[at].string()!=current) ++at;
    for (std::size_t i=1; i<owned.size(); ++i) {
        const auto offset=direction<0 ? owned.size()-i : i;
        const auto index=state_->sectorIndex(owned[(at+offset)%owned.size()].string());
        if (!index) continue;
        if (!apply({{"verb","home"},{"sector",state_->sectorID(*index)}})) return;
        country_=index;
        assignment_.reset(); operation_.reset();
        frame(); rerender();
        return;
    }
}

void OperationCanvas::updateLocation() {
    if (!location_.nameGroup) return;
    const auto current=hover_ && !country_ ? hover_ : nearestHeld();
    if (!current || current==location_.shown) return;
    const bool changed=location_.shown.has_value();
    location_.shown=current;
    const auto sector=state_->sectorID(*current);
    const auto name=sectorName(*current);
    constexpr double top=disc.y+500*demoScale,right=disc.x+758*demoScale;
    const auto width=std::ceil(env().text.width(name,d::textOf(*location_.name).style()));
    const double groupWidth=width+36*demoScale;
    location_.nameGroup->setFrame({right-groupWidth,top+12*demoScale,groupWidth,30*demoScale});
    for (auto* layer:{location_.name,location_.shadow}) if (layer) {
        d::editText(*layer,[&](d::TextBlock& b){
            b.setText(name);
            b.setLineFrame({36*demoScale,layer==location_.shadow ? 2*demoScale : 0.,width+1,30*demoScale});
        });
    }
    if (const auto source=emblem(sector))
        location_.symbol->setContent(d::image("map.location.symbol",d::localBounds(*location_.symbol),*source,
            "resizeAspect",country_ ? d::fixed::nearBlack : d::white(1)));
    else location_.symbol->clearContent();
    using Variant=d::Chip::Variant;
    auto& chips=location_.chips;
    const auto progress=state_->progress(*current);
    std::int64_t total=0,overdue=0;
    if (progress.held) {
        for (std::size_t i=0;i<state_->assignments().size();++i) if (state_->assignments()[i]["sector"].string()==sector) {
            ++total;
            if (state_->score(i)["status"].integer()==HUD_OPERATION_OVERDUE) ++overdue;
        }
        const auto surveyed=std::lround(progress.surveyed*100);
        if (surveyed>=100) chips[0]->setVariant(Variant::custom,std::pair{d::fixed::green,d::fixed::nearBlack});
        else chips[0]->setVariant(Variant::yellow);
        chips[0]->setTitle(text("SURVEYED","已勘测")+" "+std::to_string(surveyed)+"%");
        chips[1]->setTitle(text("OPERATIONS","作战")+" "+d::format::pad2(total));
        if (overdue) {
            chips[2]->setVariant(Variant::custom,std::pair{d::fixed::red,d::white(1)});
            chips[2]->setTitle(text("OVERDUE","已逾期")+" "+d::format::pad2(overdue));
        }
    } else {
        chips[0]->setVariant(Variant::dark);
        chips[0]->setTitle(text("LOCKED","未解锁"));
        chips[1]->setTitle(text("COST","消耗")+" "+std::to_string(state_->sector(*current).cost));
    }
    chips[2]->layer().setHidden(!overdue);
    double x=right;
    for (auto it=chips.rbegin();it!=chips.rend();++it) {
        auto& layer=(*it)->layer();
        if (layer.hidden()) continue;
        x-=layer.bounds().width;
        layer.setOrigin({x,top+47*demoScale});
        x-=4*demoScale;
    }
    if (changed) d::motion::wipe(*location_.nameGroup,d::WipeOrigin::left,d::duration::titleWipe,clock());
}

void OperationCanvas::drawSurface() {
    const auto shown=presentationCamera(now());
    if (options_.images) {
        const auto cloudy=showFog_ ? ~heldMask() : 0u;
        const auto prior=fogChange_ ? (fogChange_->shown ? ~fogChange_->held : 0u) : cloudy;
        const auto dissolve=fogChange_ && prior!=cloudy ? float((now()-fogChange_->start)/2.) : 1.f;
        const RasterKey key{shown.center.x,shown.center.y,shown.zoom,country_,heldMask(),cloudy,prior,dissolve,shown.is_flat!=0};
        const bool changed=painted_!=key || !options_.images->acquireMap("operation.terra",revision_);
        if (changed) {
            auto pass=std::make_shared<operation_gpu::Terrain>();
            pass->resources=state_->resourceHandle();
            pass->camera=shown;
            pass->country=country_;
            pass->held=key.held;
            pass->cloudy=cloudy;
            pass->prior=prior;
            pass->dissolve=dissolve;
            options_.images->publishMap("operation.terra",++revision_,unsigned(side),std::move(pass));
            painted_=key;
        }
        if (changed || !surface_->content())
            surface_->setContent(d::image("operation.terra", {0,0,side,side},
                {d::ImageSource::Kind::memory,"operation.terra",{},options_.images->mapBinding("operation.terra")},"resize"));
    }
    for (const auto& place:places_) {
        hud_terra_projection_t projection{};
        hud_terra_project(shown,&place.world,1,&projection);
        const auto p=d::Point{disc.x+projection.point.x,disc.y+projection.point.y};
        place.layer->setHidden(projection.depth_scale<=0 || !terrain(p) || (place.city && shown.zoom<.8));
        if (!place.layer->hidden()) place.layer->setPosition(p);
    }
    labels_.clear(); pins_.clear(); tags_.clear();
    for (auto& marker : markers_) {
        hud_terra_projection_t projected{};
        hud_terra_project(shown, &marker.world, 1, &projected);
        const auto p = projected.point;
        auto& layer = *marker.layer;
        const auto width = layer.frame().width;
        const auto box = d::Point{disc.x+p.x,disc.y+p.y};
        const bool moving=markDrag_ && &marker==&markers_[markDrag_->marker];
        layer.setHidden(projected.depth_scale<=0 || (!moving && (!terrain(box) || box.y<d::metric::headerHeight+16)));
        layer.setOrigin({box.x-width/2,box.y-(country_ ? 9 : 18)});
        if (assignment_) tags_.push_back({marker.world, {-width/2,-9,width,18}});
        else if (country_) pins_.push_back({marker.world, 12, {-width/2,-9,width,18}});
        else if (!layer.hidden()) {
            const double scale = std::clamp(shown.zoom,.3,3.4)*projected.depth_scale;
            labels_.push_back({marker.index,marker.world,{width/scale,18/scale}});
        }
    }
    updateLocation();
    if (route_) {
        const auto& rows=state_->score(*assignment_)["rows"].array();
        d::PathBuilder path;
        bool visible=false;
        const auto point = [&](std::size_t i) {
            const auto r = markers_[i].layer->frame();
            return d::Point{r.x+r.width/2-disc.x,r.y+r.height/2-disc.y};
        };
        for (std::size_t i=0; i<markers_.size(); ++i) {
            const auto& previous = rows[markers_[i].index]["predecessor"];
            if (previous.isNull() || markers_[i].layer->hidden()) continue;
            const auto before = std::size_t(previous.integer());
            if (before>=markers_.size() || markers_[before].layer->hidden()) continue;
            path.move(point(before)).line(point(i));
            visible=true;
        }
        route_->setHidden(!visible);
        if (visible) {
            d::StrokeStyle stroke;
            stroke.width=1.5; stroke.dash={3,2.5};
            route_->setContent(d::shape("operation.route.path",{0,0,side,side},path,{},env().palette.yellow(),stroke));
        }
    }
}

d::Rect OperationCanvas::hitBounds() const {
    constexpr double r = MapSurfaceGeometry::radius;
    return {center.x-r,center.y-r,2*r,2*r};
}

bool OperationCanvas::terrain(d::Point p) const {
    if (!state_ || archiving_ || edit_ != Edit::none || p.y < d::metric::headerHeight) return false;
    if (panel_.width && p.x>=panel_.x && p.x<panel_.x+panel_.width && p.y>=panel_.y && p.y<panel_.y+panel_.height) return false;
    return std::hypot(p.x-center.x,p.y-center.y) <= MapSurfaceGeometry::radius;
}

std::optional<std::size_t> OperationCanvas::pick(hud_point_t p) const {
    std::size_t index{};
    const auto shown=presentationCamera(now());
    const auto status=assignment_ ? hud_terra_pick_tag(shown,p,tags_.data(),tags_.size(),&index)
        : country_ ? hud_terra_pick_pin(shown,p,pins_.data(),pins_.size(),&index)
                   : hud_terra_pick_sector(state_->view(),shown,p,labels_.data(),labels_.size(),&index);
    if (status!=HUD_STATUS_OK || index>=markers_.size() || (country_ && markers_[index].layer->hidden())) return {};
    return index;
}

bool OperationCanvas::handlePointerDown(d::Point p,const d::PointerInput& input) {
    if (!terrain(p)) return false;
    land();
    hover({});
    const auto start=local(p);
    const auto hit=pick(start);
    if (input.clickCount<2) {
        pressedCountry_=country_;
        pressedAssignment_=assignment_;
    } else {
        if (pressedCountry_!=country_ || pressedAssignment_!=assignment_) return true;
        if (country_ && !hit) { back(); return true; }
    }
    hud_point_t at{};
    if (hud_terra_unproject(camera_,&start,1,&at)!=HUD_STATUS_OK || !std::isfinite(at.x)) return false;
    if (country_ && hit && !ownsFocus() && !state_->readOnly()) {
        hud_point_t press{};
        if (hud_terra_country_points(state_->view(),*country_,&at,1,1,&press)!=HUD_STATUS_OK) return false;
        const auto origin=markers_[*hit].stored;
        markDrag_=MarkDrag{*hit,start,press,origin,origin,false};
    } else drag_=hud_terra_drag_t{start,at,camera_,0};
    return true;
}

void OperationCanvas::handlePointerDragged(d::Point p) {
    if (!std::isfinite(p.x+p.y)) return;
    if (markDrag_) {
        auto& held=*markDrag_;
        const auto at=local(p);
        hud_terra_gestures_t gesture{};
        if (hud_terra_gesture_factors(0,0,&gesture)!=HUD_STATUS_OK ||
            (!held.moved && std::abs(at.x-held.start.x)+std::abs(at.y-held.start.y)<=gesture.drag_threshold)) return;
        hud_point_t enlarged{},stored{},accepted{};
        if (hud_terra_unproject(camera_,&at,1,&enlarged)!=HUD_STATUS_OK || !std::isfinite(enlarged.x) ||
            hud_terra_country_points(state_->view(),*country_,&enlarged,1,1,&stored)!=HUD_STATUS_OK) return;
        const hud_point_t requested{stored.x-held.press.x,stored.y-held.press.y};
        if (hud_terra_clearing_clamp(state_->view(),*country_,held.origin,requested,&accepted)!=HUD_STATUS_OK) return;
        held.current={held.origin.x+accepted.x,held.origin.y+accepted.y};
        auto& marker=markers_[held.marker];
        if (hud_terra_country_points(state_->view(),*country_,&held.current,1,0,&marker.world)!=HUD_STATUS_OK) return;
        held.moved=true;
        drawSurface();
        return;
    }
    if (!drag_) return;
    hud_terra_camera_t next{};
    if (hud_terra_drag_step(state_->view(),camera_,limit(),local(p),&*drag_,&next)==HUD_STATUS_OK && drag_->moved) {
        camera_=next;
        drawSurface();
    }
}

void OperationCanvas::cancelDrag() {
    const bool refresh=(drag_ && drag_->moved) || (markDrag_ && markDrag_->moved);
    if (markDrag_ && country_) {
        auto& marker=markers_[markDrag_->marker];
        hud_terra_country_points(state_->view(),*country_,&marker.stored,1,0,&marker.world);
    }
    markDrag_.reset();
    drag_.reset();
    if (refresh) drawSurface();
}

void OperationCanvas::handlePointerUp(d::Point p) {
    if (markDrag_) {
        const auto held=*markDrag_;
        auto& marker=markers_[held.marker];
        if (!held.moved) {
            markDrag_.reset();
            if (terrain(p)) select(marker.index);
            return;
        }
        // Only release writes. The preview, Escape and loss of capture
        // never mutate a saved assignment or its route.
        const auto& a=assignment_ ? assignment() : state_->assignments().at(marker.index);
        Json::Object c{{"verb","moveMark"},{"assignment",a["id"]},
                       {"point",Json::Object{{"x",held.current.x},{"y",held.current.y}}}};
        if (assignment_) c["operation"]=a["operations"].array().at(marker.index)["id"];
        if (!apply(std::move(c))) { cancelDrag(); return; }
        markDrag_.reset();
        rerender();
        return;
    }
    if (!drag_) return;
    const auto press=*drag_;
    drag_.reset();
    if (press.moved) { drawSurface(); return; }
    if (terrain(p)) if (const auto index=pick(press.start)) select(markers_[*index].index);
}

void OperationCanvas::zoom(d::Point p, double factor) {
    if (drag_ || markDrag_) return;
    land();
    hover({});
    hud_terra_camera_t next{};
    if (factor>0 && hud_terra_zoom(state_->view(),camera_,limit(),local(p),factor,&next)==HUD_STATUS_OK) {
        camera_ = next;
        drawSurface();
    }
}

bool OperationCanvas::handleScroll(d::Point p, d::Point delta) {
    if (!terrain(p)) return false;
    if (briefingActive() || skipPresentation()) return true;
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(-delta.y/12,0,&gesture)==HUD_STATUS_OK) zoom(p,gesture.wheel_factor);
    return true;
}
bool OperationCanvas::handleMagnify(d::Point p, double amount) {
    if (!terrain(p)) return false;
    if (briefingActive() || skipPresentation()) return true;
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(0,amount,&gesture)==HUD_STATUS_OK) zoom(p,gesture.pinch_factor);
    return true;
}

bool OperationCanvas::handleKey(const d::KeyInput& k) {
    if (!state_ || k.commandModifiers()) return false;
    const bool previous=k.character==U'q' || k.character==U'Q';
    const bool cycle=previous || k.character==U'e' || k.character==U'E';
    if (edit_ != Edit::none) return cycle; // A tab shortcut must never discard a draft.
    if (markDrag_ || drag_ || rowDrag_) return true;
    if (k.virtualKey==d::key::escape && ownsFocus()) return true;
    // The open country owns Q / E, including its assignment panel. On
    // the world map the shared canvas continues to cycle the list tabs.
    if (country_ && cycle) {
        if (!transitioning()) switchLocation(previous ? -1 : 1);
        return true;
    }
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(0,0,&gesture)!=HUD_STATUS_OK) return false;
    double zoomFactor=0;
    const auto step = gesture.key_pan_step;
    hud_point_t delta{};
    switch (k.virtualKey) {
    case d::key::left: delta.x = step; break;
    case d::key::right: delta.x = -step; break;
    case d::key::up: delta.y = step; break;
    case d::key::down: delta.y = -step; break;
    case 0xBB: case 0x6B: zoomFactor=gesture.key_zoom_step; break;
    case 0xBD: case 0x6D: zoomFactor=1/gesture.key_zoom_step; break;
    default: return false;
    }
    land();
    hover({});
    if (zoomFactor) { zoom(center,zoomFactor); return true; }
    hud_terra_camera_t next{};
    if (hud_terra_pan(state_->view(),camera_,limit(),delta,&next)==HUD_STATUS_OK) { camera_=next; drawSurface(); }
    return true;
}

void OperationCanvas::accessibilityItems(std::vector<d::AccessibilityItem>& out) const {
    if (briefing_) {
        d::AccessibilityItem item;
        item.id="map.briefing";
        item.label=text("Skip briefing","跳过简报");
        item.rect=hitBounds();
        out.push_back(std::move(item));
        return;
    }
    Canvas::accessibilityItems(out);
    if (!state_ || !isActive() || transitioning() || edit_!=Edit::none) return;
    // Zoom remains available to accessibility clients as well as the
    // wheel and keyboard, without a second toolbar over Terra.
    const std::array<std::pair<const char*,std::string>,3> tools{{
        {"operation.zoomIn",text("Zoom in","放大")},{"operation.zoomOut",text("Zoom out","缩小")},
        {"operation.reset",text("Reset view","重置视图")}}};
    for (const auto& [id,label]:tools) {
        d::AccessibilityItem item;
        item.id=id;item.label=label;item.rect=hitBounds();
        out.push_back(std::move(item));
    }
    const auto prefix=assignment_ ? "operation.tag:" : country_ ? "operation.pin:" : "operation.sector:";
    for (const auto& marker : markers_) {
        if (marker.layer->hidden()) continue;
        d::AccessibilityItem item;
        item.id=prefix+std::to_string(marker.index);
        item.label=marker.label;
        item.rect=marker.layer->frame();
        out.push_back(std::move(item));
    }
}
bool OperationCanvas::accessibilityAction(std::string_view id) {
    if (archiving_) return true;
    if (briefing_) { if (id=="map.briefing") finishBriefing(); return true; }
    skipPresentation();
    if (!state_ || !isActive() || transitioning() || edit_!=Edit::none) return false;
    if (id=="operation.zoomIn" || id=="operation.zoomOut") {
        zoom(center,id=="operation.zoomIn" ? 1.5 : 1/1.5);
        return true;
    }
    if (id=="operation.reset") { frame();drawSurface();return true; }
    const auto prefix=assignment_ ? "operation.tag:" : country_ ? "operation.pin:" : "operation.sector:";
    for (const auto& marker : markers_) if (id==prefix+std::to_string(marker.index)) {
        const auto index=marker.index;
        cancelDrag();
        select(index);
        return true;
    }
    return false;
}
} // namespace endfield::modules
