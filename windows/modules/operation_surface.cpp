#include "modules/operation_canvas.hpp"
#include "modules/operation_player.hpp"
#include "modules/map_presentation.hpp"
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
constexpr hud_terra_camera_t overview{{600, 800}, MapIntro::overviewZoom, 0};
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
        if (home.isString()) if (const auto i=state_->sectorIndex(home.string()); i && state_->progress(*i).held) {
            // WorldMapCanvas.placeTerraCamera opens at the home centroid.
            // A later animated return still fits the whole sector.
            if (duration==0) camera_={state_->sector(*i).centroid,1.,0};
            else hud_terra_framing(state_->view(),*i,&camera_);
        }
        const auto initial = camera_;
        hud_terra_constrain(state_->view(), initial, nullptr, nullptr, &camera_);
        startFlight(previous,duration);
        return;
    }
    if (assignment_ && ownsFocus() && framedCountry_==country_) return;
    std::vector<hud_point_t> points;
    for (const auto& a : state_->assignments()) if (a["sector"].string() == state_->sectorID(*country_))
        points.push_back(world(*state_,a));
    hud_terra_country_framing(state_->view(), *country_, points.data(), points.size(), &camera_, &limit_);
    if (assignment_) {
        points.clear();
        for (const auto& op : assignment()["operations"].array()) points.push_back(world(*state_, op));
        hud_terra_assignment_framing(state_->view(), *country_, points.data(), points.size(), &camera_);
    }
    // As in TerraSurface.setCamera, clamp the fitted route to the same
    // country and floor as a pan. Opening a panel can hit either edge.
    const auto fitted=camera_;
    hud_terra_constrain(state_->view(),fitted,&limit_,nullptr,&camera_);
    startFlight(previous,assignment_ ? .7 : 1.);
}

namespace {
d::Color pinInk(MapPinStyle style) {
    const auto c=mapPinColor(style);
    return {c[0],c[1],c[2],c[3]};
}
}

// TerraOperationTag. The hit rectangle and label follow the same bottom-left
// anchor. The cap and the lead stay at the world point while the label grows.
void OperationCanvas::buildTag(d::Page& page,Marker& marker,bool selected) {
    auto& plate=*marker.layer;
    const auto& id=plate.id();
    const auto& row=state_->score(*assignment_)["rows"].array()[marker.index];
    const auto status=row["status"].integer();
    const bool locked=status==HUD_OPERATION_LOCKED,late=status==HUD_OPERATION_OVERDUE,done=status==HUD_OPERATION_CLEARED;
    const auto dark=env().palette.onSurface(true);
    using Token=d::ThemeToken;
    constexpr double k=demoScale*.86,h=35*k;
    const auto band=locked ? text("LOCKED","未解锁") : late ? text("OVERDUE","已逾期") : text("OPERATION","OPERATION");
    const d::TextStyle key{6*k,d::FontWeight::bold,dark.token(locked ? Token::caption : Token::titleText),1,.1,true};
    const d::TextStyle code{16*k,d::FontWeight::bold,dark.token(locked ? Token::secondaryButtonHover : Token::field),1};
    const double w=std::ceil(std::max(26*k+env().text.width(band,key),37*k+env().text.width(marker.label,code)));
    marker.offset={19*demoScale,-25*demoScale-h};
    plate.setFrame({0,0,w,h});
    plate.setAnchorPoint({0,1});
    const auto cap=locked ? dark.token(Token::steel) : late ? d::fixed::red : pinInk(done ? MapPinStyle::green : MapPinStyle::yellow);
    auto& pill=page.makeLayer(id+".cap");
    pill.setFrame({-marker.offset.x-3*demoScale,-marker.offset.y-14*demoScale,6*demoScale,13*demoScale});
    pill.setAnimatable();
    marker.cap=&pill;
    const std::array tones{d::darkened(cap,.35),d::mixed(cap,d::white(1),.25),cap,d::darkened(cap,.35)};
    pill.setContent(d::gradient(id+".pill",d::localBounds(pill),tones,std::array{0.,.35,.65,1.},{0,.5},{1,.5}));
    pill.setMasksToBounds(true,3*demoScale);
    auto& lead=page.makeLayer(id+".lead");
    lead.setFrame({-marker.offset.x,-marker.offset.y-22*demoScale,22*demoScale,8*demoScale});
    d::PathBuilder path;
    path.move({0,8*demoScale}).line({8*demoScale,0}).line({22*demoScale,0});
    const auto leadInk=locked ? dark.token(Token::steel) : state_->sector(*country_).has_oval ? d::rgb(0xb9def8,.96) : d::fixed::nearBlack;
    lead.setContent(d::shape(id+".lead.path",d::localBounds(lead),path,{},leadInk,{demoScale}));
    plate.add(lead);plate.add(pill);

    auto node=d::frameNode(id+".tag",d::localBounds(plate));
    const d::Rect body{0,9*k,w,26*k};
    auto background=d::solid(id+".body",body,dark.token(locked ? Token::caption : Token::titleText));
    d::addShadow(background,{d::black(1),.45,10*k,{0,4*k},d::PathBuilder().rect({0,0,w,26*k})});
    // Keep one CoreGraphics ellipse in the retained tag. Expand the grid only
    // at the native geometry sink, never into thousands of JSON commands.
    constexpr double pitch=3*k;
    auto dots=d::shape(id+".dots",body,d::PathBuilder().ellipse({k/2,k/2,2*k,2*k}),d::black(.08));
    dots["shape"]["grid"]=Json::Array{std::ceil(w/pitch-.5),std::ceil(body.height/pitch-.5),pitch};
    d::addChildren(node,{std::move(background),std::move(dots),
        d::solid(id+".band",{0,0,w,9*k},locked ? dark.token(Token::separator) : late ? d::fixed::red : d::fixed::nearBlack)});
    plate.setContent(std::move(node));
    plate.add(d::makeText(page.builder(),id+".kind",band,key,{26*k,1.5*k,w-26*k+1,6*k}));
    plate.add(d::makeText(page.builder(),id+".label",marker.label,code,{27*k,14*k,w-27*k,16*k}));
    if (selected) {
        auto& selection=page.makeLayer(id+".selected");
        selection.setFrame({-12*demoScale-7*k,-4*demoScale,w+17*k+16*demoScale,h+8*demoScale});
        const auto bounds=d::localBounds(selection);
        auto marks=d::cornerMark(bounds,8*demoScale,2*demoScale,d::Corner::topLeft);
        marks.append(d::cornerMark(bounds,8*demoScale,2*demoScale,d::Corner::bottomRight));
        selection.setContent(d::shape(id+".corners",bounds,marks,env().palette.yellow()));
        plate.add(selection);
    }
    const auto share=row["progress"].number();
    if (!done && !late && share<=0) return;
    auto& badge=page.makeLayer(id+".badge");
    badge.setFrame({-7*k,7*k,26*k,30*k});
    const auto bounds=d::localBounds(badge);
    const double u=26*k/44;
    const auto hex=[&](double x,double y,double stem) {
        d::PathBuilder outline;
        outline.move({22*u,y*u}).line({(44-x)*u,stem*u}).line({(44-x)*u,(50-stem)*u})
            .line({22*u,(50-y)*u}).line({x*u,(50-stem)*u}).line({x*u,stem*u}).close();
        return outline;
    };
    const auto fill=late ? d::mixed(d::black(1),d::fixed::red,.18) : done ? env().palette.yellow() : d::white(1);
    const auto edge=late ? d::fixed::red : done ? d::fixed::nearBlack : dark.token(Token::ringField);
    badge.setContent(d::shape(id+".badge.outline",bounds,hex(3,2,13),fill,edge,{(done ? 1.5 : 3)*u}));
    if (late) badge.add(d::makeText(page.builder(),id+".warning","!",{20*u,d::FontWeight::black,d::fixed::red,1},
        {0,15*u,bounds.width,20*u},d::TextAlignment::center));
    else if (done) {
        const auto& cleared=assignment()["operations"].array()[marker.index]["clearedAt"];
        if (!cleared.isNull() && (options_.zone ? options_.zone() : calendarUTC()).day(cleared.number())<=due(assignment())) {
            d::PathBuilder glyph;
            glyph.rect({21*u,21*u,2*u,16*u});
            for (const auto p:std::array<d::Point,3>{{{22,12},{14,24},{30,24}}})
                glyph.move({p.x*u,p.y*u}).line({(p.x+4)*u,(p.y+7)*u}).line({(p.x-4)*u,(p.y+7)*u}).close();
            auto& sign=page.makeLayer(id+".onTime");
            sign.setFrame(bounds);
            sign.setContent(d::shape(id+".glyph",bounds,glyph,d::fixed::nearBlack));
            badge.add(sign);
        }
    } else {
        auto& level=page.makeLayer(id+".progress");
        level.setFrame(bounds);
        auto inner=d::shape(id+".level",bounds,hex(9,9,16.5),env().palette.yellow(),env().palette.accent().yellowLow,{u});
        d::addShapeMask(inner,d::PathBuilder().rect({0,(1-share)*50*u,bounds.width,share*50*u}));
        level.setContent(std::move(inner));badge.add(level);
    }
    plate.add(badge);
}

void OperationCanvas::buildPin(d::Page& page,Marker& marker) {
    auto& plate=*marker.layer;
    const auto& id=plate.id();
    const auto& score=state_->score(marker.index);
    const auto& assignmentRow=state_->assignments()[marker.index];
    const auto tone=pinInk(score["status"].integer()==HUD_OPERATION_CLEARED ? MapPinStyle::green : MapPinStyle::yellow);
    const auto dark=env().palette.onSurface(true);
    constexpr double size=11*demoScale,h=22*demoScale,gap=6*demoScale;
    const auto title=env().recordingMode ? std::string{} : assignmentRow["title"].string();
    const auto percent=d::formatValue(d::ValueFormat::percent,100*score["progress"].number());
    const d::TextStyle codeStyle{size,d::FontWeight::bold,d::fixed::nearBlack,1};
    const d::TextStyle titleStyle{size,d::FontWeight::medium,dark.token(d::ThemeToken::textOnDark),1};
    const d::TextStyle countStyle{size,d::FontWeight::light,dark.token(d::ThemeToken::segmentedText),1,0,false,true};
    const auto chip=env().text.width(marker.label,codeStyle)+2*gap;
    const auto titleWidth=title.empty() ? 0. : std::min(160.,env().text.width(title,titleStyle))+gap;
    const auto valueWidth=env().text.width(percent,countStyle);
    const auto w=chip+titleWidth+gap+valueWidth+8*demoScale;
    constexpr double pin=2*MapSurfaceGeometry::unitScale;
    marker.offset={16*demoScale,-h/2};
    plate.setFrame({0,0,w,h});
    auto& pulse=page.makeLayer(id+".pulse");
    pulse.setAnimatable();
    pulse.setBounds({16*pin,16*pin});
    pulse.setPosition({-marker.offset.x,h/2});
    const auto ring=d::localBounds(pulse);
    pulse.setContent(d::shape(id+".ring",ring,d::PathBuilder().ellipse(ring),{},tone,{.55*pin}));
    pulse.setValue(d::Channel::opacity,.25);
    marker.pulse=&pulse;
    plate.add(pulse);
    auto node=d::frameNode(id+".plate",d::localBounds(plate));
    d::addChildren(node,{d::solid(id+".shadow",{-2,2,w,h},d::black(.6)),d::solid(id+".background",{0,0,w,h},d::withAlpha(d::fixed::nearBlack,.88)),
        d::solid(id+".chip",{0,0,chip,h},tone),
        d::bordered(id+".pin",{-marker.offset.x-4.6*pin,h/2-4.6*pin,9.2*pin,9.2*pin},d::black(.82),tone,1.2*pin,4.6*pin),
        d::solid(id+".dot",{-marker.offset.x-1.8*pin,h/2-1.8*pin,3.6*pin,3.6*pin},tone,1.8*pin)});
    plate.setContent(std::move(node));
    plate.add(d::makeText(page.builder(),id+".label",marker.label,codeStyle,{gap,(h-size)/2,chip-gap,size}));
    if (!title.empty()) plate.add(d::makeText(page.builder(),id+".title",title,titleStyle,{chip+gap,(h-size)/2,titleWidth-gap+1,size}));
    plate.add(d::makeText(page.builder(),id+".percent",percent,countStyle,{chip+titleWidth+gap,(h-size)/2,valueWidth+1,size}));
}

// TerraSurface.fitGrowth. Grow names and emblems in five-percent steps
// on the reference camera. Badge size is fixed. Compute once per page so
// panning or zooming only updates the parent transforms.
void OperationCanvas::buildLabels(d::Page& page, d::Layer& plane) {
    using Variant=d::Chip::Variant;
    using Token=d::ThemeToken;
    const auto& map=state_->map();
    const auto dark=env().palette.onSurface(true);
    struct Label {
        d::Layer* badge{};
        d::TextStyle style;
        double shadow{},emblem{},badgeScale{},nameWidth{};
        using Parts=std::array<d::Rect,3>;
        std::array<Parts,9> steps{};
        int step{8};
    };
    const auto count=std::min(survey_.growth.size(),map.sectors_len+map.cities_len);
    std::vector<Label> labels(count);
    for (std::size_t i=0;i<count;++i) {
        auto& info=labels[i];
        const bool city=i>=map.sectors_len;
        const auto* town=city ? &map.cities[i-map.sectors_len] : nullptr;
        const auto index=city ? town->sector : i;
        const auto& sector=map.sectors[index];
        const auto progress=state_->progress(index);
        const bool picking=(survey_.pickable&(1u<<index))!=0;
        const bool locked=!picking && !progress.held;
        const bool large=!city && !locked;
        const auto anchor=city ? town->position : sector.label;
        const auto name=city ? (std::string_view(reinterpret_cast<const char*>(town->id.data),town->id.len)=="tara" ?
            text("Tara","塔拉") : text("Lungmen","龙门")) : sectorName(index);
        const auto id="operation.marker."+std::to_string(i);
        auto& plate=page.makeLayer(id);
        plate.setAnimatable();
        plate.setAnchorPoint({.5,1});
        markers_.push_back({index,anchor,anchor,&plate,name});
        plane.add(plate);
        auto& badge=page.makeLayer(id+".badge");
        info.badge=&badge;
        std::string code(reinterpret_cast<const char*>(sector.code.data),sector.code.len);
        code+=city ? "_CITY" : sector.has_oval ? "_UNDERSEA" : "_SECTOR";
        auto& tag=page.own<d::Chip>(id+".code",code,Variant::dark);
        if (sector.has_oval) tag.setVariant(Variant::custom,std::pair{d::rgb(0x16466e),d::rgb(0xd6ebfa)});
        tag.layer().setOrigin({0,0});
        badge.add(tag.layer());
        auto width=tag.layer().bounds().width;
        if (!city) {
            const auto title=picking ? text("COST","消耗")+" "+std::to_string(sector.cost) :
                locked ? text("LOCKED","未解锁") :
                text("SURVEYED","已勘测")+" "+d::formatValue(d::ValueFormat::percent,progress.surveyed*100);
            auto& status=page.own<d::Chip>(id+".status",title,Variant::yellow);
            if (locked) status.setVariant(Variant::custom,std::pair{dark.token(Token::ringField),dark.token(Token::description)});
            else if (progress.surveyed>=1) status.setVariant(Variant::custom,std::pair{d::fixed::green,d::fixed::nearBlack});
            status.layer().setOrigin({width,0});
            width+=status.layer().bounds().width;
            badge.add(status.layer());
        }
        const auto size=tag.layer().bounds().height;
        info.badgeScale=(city ? 10 : 12)*demoScale/size;
        badge.setFrame({0,0,width,size});
        badge.setAnchorPoint({.5,1});
        for (auto channel:{d::Channel::scaleX,d::Channel::scaleY}) badge.setValue(channel,info.badgeScale);
        info.style={(city ? 12 : large ? 19 : 13)*demoScale,large || city ? d::FontWeight::black : d::FontWeight::bold,
                    locked ? dark.token(Token::tabText) : d::white(1),1,.02,true};
        info.nameWidth=env().text.width(name,info.style);
        info.shadow=(large ? 3 : 2)*demoScale;
        info.emblem=(city ? 32 : large ? 54 : 38)*demoScale;
        hud_terra_projection_t projection{};
        hud_terra_project(overview,&anchor,1,&projection);
        const double scale=overview.zoom*projection.depth_scale;
        for (int step=0;step<=8;++step) {
            const double k=1+.05*step;
            const auto part=[&](double bottom,double w,double h) {
                return d::Rect{projection.point.x-scale*w/2,projection.point.y-scale*(bottom+h),w*scale,h*scale};
            };
            const double baseline=(city ? 15 : 17)*demoScale;
            info.steps[step]={part(baseline+k*(info.style.size-2*demoScale),k*info.emblem,k*info.emblem),
                part(baseline,k*(info.nameWidth+info.shadow),k*info.style.size),
                part(0,width*info.badgeScale,size*info.badgeScale)};
        }
    }
    const auto overlap=[](const Label::Parts& a,const Label::Parts& b,double pad){
        for (auto r:a) for (auto q:b)
            if (r.x+pad+r.width>q.x && q.x+pad+q.width>r.x && r.y+pad+r.height>q.y && q.y+pad+q.height>r.y) return true;
        return false;
    };
    bool changed;
    bool first=true;
    do {
        changed=false;
        for (std::size_t i=0;i<count;++i) for (std::size_t j=i+1;j<count;++j) {
            auto& a=labels[i];auto& b=labels[j];
            const auto gap=overlap(a.steps[0],b.steps[0],2*demoScale) ? 0. : 2*demoScale;
            if (first) {
                int shared=8;
                while (shared && overlap(a.steps[shared],b.steps[shared],gap)) --shared;
                a.step=std::min(a.step,shared);b.step=std::min(b.step,shared);
                changed=true;
            } else if ((a.step || b.step) && overlap(a.steps[a.step],b.steps[b.step],gap)) {
                if (a.step>=b.step) --a.step;else --b.step;
                changed=true;
            }
        }
        first=false;
    } while (changed);
    for (std::size_t i=0;i<count;++i) {
        auto& marker=markers_[i];
        auto& plate=*marker.layer;
        const auto& info=labels[i];
        const double k=1+.05*info.step;
        survey_.growth[i]=float(k);
        const double y=(info.emblem-2*demoScale)*k;
        const double size=info.style.size*k;
        const double height=y+size+5*demoScale+info.badge->bounds().height*info.badgeScale;
        const double width=std::max({(info.nameWidth+info.shadow)*k,info.emblem*k,info.badge->bounds().width*info.badgeScale});
        plate.setFrame({0,0,width,height});
        info.badge->setPosition({width/2,height});
        plate.add(*info.badge);
        const auto style=info.style.sized(size);
        const double shadow=info.shadow*k;
        const auto& id=plate.id();
        plate.add(d::makeText(page.builder(),id+".shadow",marker.label,style.colored(d::black(1)),
            {-shadow,y+shadow,width+1,size},d::TextAlignment::center));
        plate.add(d::makeText(page.builder(),id+".name",marker.label,style,{0,y,width+1,size},d::TextAlignment::center));
    }
}

void OperationCanvas::buildSurface(d::Page& page) {
    // WorldMapCanvas masks the complete stack once. Fading the terrain and
    // tags independently lets bright country outlines show through the tags.
    auto& well=page.makeLayer("operation.disc");
    well.setFrame(disc);
    well.setAnimatable();
    well.setPartRoot(true);
    well.setCentreBackdropMask(true);
    well.setMasksToBounds(true,radius);
    // TerraSurface.setWell supplies the background of the masked group
    // even when the country artwork covers the centre of the disc.
    d::setTintedBackground(well,country_ ? d::rgb(0xdfe1e3) : d::rgb(0x1f1f1f,.89));
    page.layer().add(well);
    auto& plane=page.makeLayer("operation.plane");
    plane.setFrame({-disc.x,-disc.y,d::metric::boxWidth,d::metric::boxHeight});
    well.add(plane);
    auto& surface = page.makeLayer("operation.surface");
    surface.setPartRoot(true);
    surface.setFrame(disc);
    surface.setAnimatable();
    surface_ = &surface;
    plane.add(surface);
    player_={};
    const auto& home=state_->progress()["home"];
    if (!unlocking_ && !briefing_ && home.isString()) if (const auto index=state_->sectorIndex(home.string())) {
        auto spot=state_->sector(*index).home;
        spot.y+=state_->map().cell_radius*.45;
        player_.world=spot;
        if (country_==index) hud_terra_country_points(state_->view(),*index,&spot,1,0,&player_.world);
        // WorldMapPinMarker: keep the halo, pulse, tinted beam and arrow
        // together on the pin plane. Depth scales that plane once.
        constexpr double k=MapSurfaceGeometry::unitScale*1.2;
        constexpr d::Point pin{24*k,24*k};
        player_.mark=&page.makeLayer("operation.player");
        player_.mark->setBounds({48*k,48*k});
        player_.mark->setAnimatable();
        if (country_) plane.add(*player_.mark);
        for (std::size_t i=0;i<player_.waves.size();++i) {
            auto& wave=page.makeLayer("operation.player.wave."+std::to_string(i));
            wave.setAnimatable();
            wave.setBounds({68*demoScale,34*demoScale});
            wave.setPosition(pin);
            const auto frame=d::localBounds(wave);
            wave.setContent(d::shape(wave.id()+".ring",frame,d::PathBuilder().ellipse(frame),{},pinInk(MapPinStyle::yellow),{2*demoScale}));
            wave.setValue(d::Channel::opacity,0);
            player_.mark->add(wave);
            player_.waves[i]=&wave;
        }
        // The captured RGBA assets already carry the Mac material tint.
        // Blend them over the other marks in their actual stacking order.
        const auto artwork=[&](const char* key,unsigned width,unsigned height,std::span<const std::uint8_t> rgba,
                               d::Rect rect,double opacity) {
            if (!options_.images || (!options_.images->acquire(key,1) &&
                !options_.images->publish(key,1,width,height,rgba))) return;
            auto& image=page.makeLayer(key);
            image.setAnimatable();
            image.setFrame({pin.x+rect.x*k,pin.y+rect.y*k,rect.width*k,rect.height*k});
            image.setValue(d::Channel::opacity,opacity);
            image.setContent(d::image(key,d::localBounds(image),{d::ImageSource::Kind::memory,key,{},1},"resize"));
            player_.mark->add(image);
        };
        artwork("operation.player.halo",191,208,operation_player::halo,{-24,-26,48,52},.149);
        auto& ring=page.makeLayer("operation.player.pulse");
        ring.setFrame({pin.x-9*k,pin.y-9*k,18*k,18*k});
        auto yellow=pinInk(MapPinStyle::yellow);
        yellow.a=.65;
        ring.setContent(d::shape(ring.id()+".ring",d::localBounds(ring),d::PathBuilder().ellipse({k,k,16*k,16*k}),{},yellow,{.55*k}));
        player_.mark->add(ring);
        artwork("operation.player.beam",256,256,operation_player::beam,{-3,-106,6,102},.72);
        constexpr double glyphWidth=24.*90/92;
        artwork("operation.player.glyph",90,92,operation_player::glyph,{-.44578593*glyphWidth,-12,glyphWidth,24},1);
    }
    hover_.reset();
    outline_=&page.makeLayer("operation.outline");
    outline_->setFrame(disc);
    outline_->setMasksToBounds(true,radius);
    outline_->setAnimatable();
    outline_->setHidden(true);
    plane.add(*outline_);
    auto* markerPlane=&plane;
    route_ = nullptr;
    if (assignment_) {
        auto& window=page.makeLayer("operation.routeDisc");
        window.setFrame(disc);
        window.setAnimatable();
        window.setMasksToBounds(true,radius);
        window.setPartRoot(true);
        markerPlane=&window;
        plane.add(window);
        route_=&page.makeLayer("operation.route");
        route_->setAnimatable();
        route_->setAnchorPoint({0,0});
        window.add(*route_);
    }
    places_.clear();
    const auto place=[&](hud_str_t raw,hud_point_t point) {
        const std::string id(reinterpret_cast<const char*>(raw.data),raw.len);
        const auto name=[&]() -> std::string {
            if (id=="icefield") return text("Infy Icefield","因菲冰原");
            if (id=="foehn") return text("Foehn Hotlands","焚风热土");
            if (id=="clariside") return text("Sea of Clariside","克拉利赛德海");
            if (id=="unknown") return text("Unknown Area","未知区域");
            return id;
        };
        const double size=id=="unknown" ? 28. : id=="clariside" ? 22. : 24.;
        const auto ink=id=="unknown" ? d::rgb(0xf44a4c,.96) : id=="clariside" ? d::rgb(0xb9def8,.96) : d::white(.94);
        const d::TextStyle style{size,d::FontWeight::black,ink,1,.3,true};
        const auto title=name();
        const auto key="operation.place."+id;
        auto& label=page.makeLayer(key);
        label.setFrame({0,0,env().text.width(title,style)+1,size});
        label.add(d::makeText(page.builder(),key+".shadow",title,style.colored(d::black(.55)),{-2,2,label.bounds().width,size},d::TextAlignment::center));
        label.add(d::makeText(page.builder(),key+".title",title,style,d::localBounds(label),d::TextAlignment::center));
        label.setAnimatable();
        plane.add(label);
        places_.push_back({point,&label});
    };
    const auto& map=state_->map();
    const auto accent=env().palette.yellow();
    survey_={};
    survey_.accent={float(accent.r),float(accent.g),float(accent.b),1};
    if (!heldMask()) survey_.pickable=map.all_sectors_mask;
    else if (unlocking_) for (std::size_t i=0;i<map.sectors_len;++i) {
        if (state_->progress(i).can_unlock) survey_.pickable|=1u<<i;
    }
    for (std::size_t i=0;i<state_->assignments().size();++i)
        if (state_->score(i)["status"].integer()==HUD_OPERATION_OVERDUE)
            if (const auto sector=state_->sectorIndex(state_->assignments()[i]["sector"].string())) survey_.overdue|=1u<<*sector;
    if (!country_) for (std::size_t i=0; i<map.geography_len; ++i)
        place(map.geography[i].id,map.geography[i].position);
    markers_.clear();
    const auto marker = [&](std::size_t index, hud_point_t point, std::string name, bool active) {
        const auto id = "operation.marker." + std::to_string(index);
        const auto stored = point;
        if (country_) {
            if (hud_terra_country_points(state_->view(), *country_, &stored, 1, 0, &point)!=HUD_STATUS_OK) return;
        }
        auto& plate = page.makeLayer(id);
        plate.setAnimatable();
        auto& mark=markers_.emplace_back(Marker{index,point,stored,&plate,std::move(name)});
        if (assignment_) buildTag(page,mark,active);
        else buildPin(page,mark);
        markerPlane->add(plate);
    };
    if (!country_) {
        buildLabels(page,plane);
        if (player_.mark) plane.add(*player_.mark);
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
        page.layer().add(block);
        location_.block=&block;
    }
    drawSurface();

    MapIntro::Targets intro;
    intro.picture=surface_;
    intro.outlines.push_back(outline_);
    for (auto& label:places_) intro.outlines.push_back(label.layer);
    const bool playerVisible=player_.mark && !player_.mark->hidden();
    if (playerVisible && country_) intro.markers.push_back(player_.mark);
    for (auto& mark:markers_) if (!mark.layer->hidden()) intro.markers.push_back(mark.layer);
    if (playerVisible && !country_) intro.markers.push_back(player_.mark);
    const auto size=map.world_size;
    for (std::size_t i=0;i<intro.projected.size();++i) {
        const double fraction=1-double(i)/double(intro.projected.size()-1);
        const double y=size.height*fraction;
        const hud_point_t ends[]{{-MapIntro::overrun,y},{size.width+MapIntro::overrun,y}};
        hud_terra_projection_t p[2]{};
        hud_terra_project(camera_,ends,2,p);
        const double depth=p[0].depth_scale;
        auto& line=intro.projected[i];
        if (depth>0) line={(p[0].point.x+p[1].point.x)/2,p[0].point.y,p[1].point.x-p[0].point.x,
                          MapIntro::scanHeight*camera_.zoom*demoScale*depth*depth};
        else line={radius,side*fraction,side,MapIntro::scanHeight};
    }
    intro_.build(page,well,std::move(intro),MapIntro::Outcome::loaded,!isActive());
    if (introFrame_) drawTerrain(presentationCamera(now()));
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
    if (const auto source=emblem(sector,country_.has_value()))
        location_.symbol->setContent(d::image("map.location.symbol",d::localBounds(*location_.symbol),*source,
            "resizeAspect"));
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

void OperationCanvas::drawTerrain(hud_terra_camera_t shown) {
    if (options_.images) {
        const auto cloudy=showFog_ ? ~heldMask() : 0u;
        const auto prior=fogChange_ ? (fogChange_->shown ? ~fogChange_->held : 0u) : cloudy;
        const auto dissolve=fogChange_ && prior!=cloudy ? float((now()-fogChange_->start)/2.) : 1.f;
        auto art=country_;
        float countryAlpha=country_ ? 1.f : 0.f;
        float tilt=shown.is_flat ? 0.f : 1.f;
        if (flight_ && bool(flight_->previous)!=bool(country_)) {
            const auto elapsed=std::max(0.,now()-flight_->start);
            const auto fade=float(d::easing::ease.value(std::min(1.,elapsed/.7)));
            const auto travel=float(d::easing::easeInOut.value(std::min(1.,elapsed/flight_->duration)));
            countryAlpha=country_ ? fade : 1-fade;
            tilt=country_ ? 1-travel : travel;
            if (!country_ && countryAlpha>0) art=flight_->previous;
        }
        const auto& home=state_->progress()["home"];
        const auto player=!unlocking_ && home.isString() ? state_->sectorIndex(home.string()) : std::nullopt;
        operation_gpu::Opening opening;
        if (introFrame_) {
            // Emblems in the terrain pass follow the label stagger. The
            // complete player now follows its own compositor track.
            const auto alpha=[&](const d::Layer& layer) {
                const auto full=layer.value(d::Channel::opacity);
                return full>0 ? float(layer.presented(d::Channel::opacity,now())/full) : 0.f;
            };
            opening.outlines=alpha(*outline_);
            if (!country_) for (std::size_t i=0;i<markers_.size();++i)
                opening.emblems[i]=alpha(*markers_[i].layer);
        }
        const RasterKey key{shown.center.x,shown.center.y,shown.zoom,art,player,heldMask(),cloudy,prior,dissolve,
                            countryAlpha,tilt,shown.is_flat!=0,env().language,survey_,opening};
        const bool changed=painted_!=key || !options_.images->acquireMap("operation.terra",revision_);
        if (changed) {
            auto pass=std::make_shared<operation_gpu::Terrain>();
            pass->resources=state_->resourceHandle();
            pass->camera=shown;
            pass->country=art;
            pass->home=key.home;
            pass->countryAlpha=countryAlpha;
            pass->tilt=tilt;
            if (art) pass->keyText=text("authorisation key","授权密钥");
            pass->held=key.held;
            pass->survey=survey_;
            pass->opening=opening;
            pass->cloudy=cloudy;
            pass->prior=prior;
            pass->dissolve=dissolve;
            options_.images->publishMap("operation.terra",++revision_,unsigned(side),std::move(pass));
            painted_=key;
        }
        // A camera update replaces the pass behind the same binding.
        // Reattach the image only on a fresh page or after retirement.
        const auto binding=options_.images->mapBinding("operation.terra");
        const auto& node=surface_->content();
        if (!node || (*node)["contents"]["revision"].integer()!=std::int64_t(binding))
            surface_->setContent(d::image("operation.terra", {0,0,side,side},
                {d::ImageSource::Kind::memory,"operation.terra",{},binding},"resize"));
    }
}

void OperationCanvas::drawSurface() {
    cameraPending_=false;
    const auto shown=presentationCamera(now());
    drawTerrain(shown);
    if (player_.mark) {
        hud_terra_projection_t p{};
        hud_terra_project(shown,&player_.world,1,&p);
        player_.mark->setHidden(p.depth_scale<=0);
        if (!player_.mark->hidden()) {
            player_.mark->setPosition({disc.x+p.point.x,disc.y+p.point.y});
            player_.mark->setValue(d::Channel::scaleX,p.depth_scale);
            player_.mark->setValue(d::Channel::scaleY,p.depth_scale);
        }
    }
    for (const auto& place:places_) {
        // TerraSurface.places lies on the tilted ground. Project the
        // baseline and its vertical tangent instead of counter-tilting it
        // like the floating badges. The common disc clips long names even
        // when their midpoint falls beyond the rim.
        const auto height=place.layer->bounds().height;
        const auto point=place.world;
        const hud_point_t samples[]{point,{point.x,point.y-height/2},{point.x,point.y+height/2}};
        hud_terra_projection_t p[3]{};
        hud_terra_project(shown,samples,3,p);
        place.layer->setHidden(p[0].depth_scale<=0 || p[1].depth_scale<=0 || p[2].depth_scale<=0);
        if (place.layer->hidden()) continue;
        const auto scale=shown.zoom*p[0].depth_scale*demoScale;
        place.layer->setPosition({disc.x+p[0].point.x+scale/2,disc.y+p[0].point.y});
        place.layer->setBaseTransform({scale,0,(p[2].point.x-p[1].point.x)/height,
                                             (p[2].point.y-p[1].point.y)/height,0,0});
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
        // The interactive circle is smaller than the visible disc. A tag
        // pointing inward still shows when its anchor is outside the hit area.
        const double reach=country_ && !assignment_ ? MapSurfaceGeometry::radius : radius;
        const bool outside=std::hypot(p.x-radius,p.y-radius)>reach || box.y<d::metric::headerHeight+16;
        layer.setHidden(projected.depth_scale<=0 || (!moving && outside));
        if (!country_) {
            if (!layer.hidden()) {
                layer.setPosition(box);
                const auto scale=std::clamp(shown.zoom,.3,3.4)*projected.depth_scale;
                layer.setValue(d::Channel::scaleX,scale);
                layer.setValue(d::Channel::scaleY,scale);
                labels_.push_back({marker.index,marker.world,{layer.bounds().width,layer.bounds().height}});
            }
            continue;
        }
        const auto anchor=assignment_ ? d::Point{p.x,p.y} : box;
        layer.setOrigin({anchor.x+marker.offset.x,anchor.y+marker.offset.y});
        const hud_rect_t hit{marker.offset.x,marker.offset.y,width,layer.bounds().height};
        if (assignment_) tags_.push_back({marker.world,hit});
        else pins_.push_back({marker.world,2*MapSurfaceGeometry::pinHitRadius(MapPinStyle::yellow),hit});
    }
    updateLocation();
    if (route_ && !markers_.empty()) {
        if (!route_->content()) buildRoute();
        hud_terra_projection_t origin{};
        hud_terra_project(shown,&routeOrigin_,1,&origin);
        route_->setPosition({origin.point.x,origin.point.y});
        const double scale=shown.zoom*demoScale/routeScale_;
        route_->setValue(d::Channel::scaleX,scale);
        route_->setValue(d::Channel::scaleY,scale);
    }
}

// TerraRoute lives in the flat country plane. Keep the whole path, even
// when both endpoints are outside the disc. Only a moved tag or a new
// page changes the ink. Zoom and translation are compositor transforms.
void OperationCanvas::buildRoute() {
    constexpr double halfSquare=1.6;
    const auto& rows=state_->score(*assignment_)["rows"].array();
    const auto first=markers_.front().world;
    double left=first.x,top=first.y,right=first.x,bottom=first.y;
    for (const auto& marker:markers_) {
        left=std::min(left,marker.world.x-halfSquare);
        top=std::min(top,marker.world.y-halfSquare);
        right=std::max(right,marker.world.x+halfSquare);
        bottom=std::max(bottom,marker.world.y+halfSquare);
    }
    routeOrigin_={left,top};
    const double scale=std::min(camera_.zoom*demoScale,side/std::max(right-left,bottom-top));
    routeScale_=scale;
    const double half=halfSquare*scale;
    std::array<d::PathBuilder,3> paths;
    std::array<d::PathBuilder,2> squares;
    const auto point=[&](const Marker& marker) {
        return d::Point{(marker.world.x-left)*scale,(marker.world.y-top)*scale};
    };
    const auto cleared=[&](const Marker& marker) {return rows[marker.index]["status"].integer()==HUD_OPERATION_CLEARED;};
    for (const auto& marker:markers_) {
        const auto p=point(marker);
        const bool done=cleared(marker);
        squares[done ? 0 : 1].rect({p.x-half,p.y-half,2*half,2*half});
        const auto& previous=rows[marker.index]["predecessor"];
        if (previous.isNull()) continue;
        const auto before=std::find_if(markers_.begin(),markers_.end(),[&](const Marker& m) {
            return m.index==std::size_t(previous.integer());
        });
        if (before==markers_.end()) continue;
        paths[!cleared(*before) ? 2 : done ? 0 : 1].move(point(*before)).line(p);
    }
    const auto ink=state_->sector(*country_).has_oval ? d::rgb(0xb9def8,.96) : d::white(.94);
    const std::array colors{env().palette.yellow(),ink,d::withAlpha(ink,ink.a*.5)};
    const d::Rect bounds{0,0,std::ceil((right-left)*scale),std::ceil((bottom-top)*scale)};
    route_->setBounds({bounds.width,bounds.height});
    auto node=d::frameNode("operation.route.ink",bounds);
    Json::Array children;
    for (std::size_t i=0;i<paths.size();++i) if (!paths[i].empty()) {
        d::StrokeStyle stroke;
        stroke.width=(i==2 ? 1. : 1.3)*scale;stroke.cap="round";
        if (i==2) stroke.dash={2.4*scale,1.8*scale};
        children.push_back(d::shape("operation.route."+std::to_string(i),bounds,paths[i],{},colors[i],stroke));
    }
    for (std::size_t i=0;i<squares.size();++i) if (!squares[i].empty())
        children.push_back(d::shape("operation.square."+std::to_string(i),bounds,squares[i],colors[i]));
    d::addChildren(node,std::move(children));
    route_->setContent(std::move(node));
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
        if (route_) route_->clearContent();
        drawSurface();
        return;
    }
    if (!drag_) return;
    hud_terra_camera_t next{};
    if (hud_terra_drag_step(state_->view(),camera_,limit(),local(p),&*drag_,&next)==HUD_STATUS_OK && drag_->moved) {
        camera_=next;
        requestCameraFrame();
    }
}

void OperationCanvas::cancelDrag() {
    const bool refresh=(drag_ && drag_->moved) || (markDrag_ && markDrag_->moved);
    if (markDrag_ && country_) {
        auto& marker=markers_[markDrag_->marker];
        hud_terra_country_points(state_->view(),*country_,&marker.stored,1,0,&marker.world);
        if (route_) route_->clearContent();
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

void OperationCanvas::zoom(d::Point p, double factor, bool continuous) {
    if (drag_ || markDrag_) return;
    land();
    hover({});
    hud_terra_camera_t next{};
    if (factor>0 && hud_terra_zoom(state_->view(),camera_,limit(),local(p),factor,&next)==HUD_STATUS_OK) {
        camera_ = next;
        if (continuous) requestCameraFrame();
        else drawSurface();
    }
}

bool OperationCanvas::handleScroll(d::Point p, d::Point delta) {
    if (!terrain(p)) return false;
    if (briefingActive() || skipPresentation()) return true;
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(-delta.y/12,0,&gesture)==HUD_STATUS_OK) zoom(p,gesture.wheel_factor,true);
    return true;
}
bool OperationCanvas::handleMagnify(d::Point p, double amount) {
    if (!terrain(p)) return false;
    if (briefingActive() || skipPresentation()) return true;
    hud_terra_gestures_t gesture{};
    if (hud_terra_gesture_factors(0,amount,&gesture)==HUD_STATUS_OK) zoom(p,gesture.pinch_factor,true);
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
        if (marker.layer->hidden() || (!country_ && &marker!=&markers_[marker.index])) continue;
        d::AccessibilityItem item;
        item.id=prefix+std::to_string(marker.index);
        item.label=marker.label;
        item.rect=marker.layer->frame();
        if (assignment_) { item.rect.x+=disc.x; item.rect.y+=disc.y; }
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
