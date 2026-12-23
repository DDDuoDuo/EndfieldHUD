#include "modules/oem_canvas.hpp"
#include "modules/oem_canvas_progress.hpp"
#include "modules/hud_design_format.hpp"
#include "modules/map_canvas.hpp"
#include "hud_terra_camera.h"

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <numbers>
#include <unordered_map>

namespace endfield::modules {
namespace d = design;
namespace {
constexpr auto centre = MapCanvas::mapCenter;
constexpr auto disc = MapCanvas::mapFrame;
constexpr auto input = MapCanvas::circleFrame;
constexpr d::Rect panel{24,132,500,480 - d::metric::rowGap - 132};
constexpr double panelInset = 12, panelSlide = .5, panelFade = .3, slideShare = 1.1;
constexpr double panMargin = 48, gesturePause = .18, saveMergeWindow = .3;
constexpr std::size_t accessibilityLimit = 64;
constexpr std::array<const char*,3> modes{"day","night","theme"};

std::string copy(hud_str_t str) {
    return str.len ? std::string(reinterpret_cast<const char*>(str.data),str.len) : std::string();
}
double distance2(d::Point p, d::Point q = centre) {
    return (p.x-q.x)*(p.x-q.x) + (p.y-q.y)*(p.y-q.y);
}
std::string website(core::Language language) {
    return language == core::Language::simplifiedChinese ? "https://opendfieldmap.cn/" : "https://opendfieldmap.org/";
}
// OEMPointLink: only numeric IDs in the site's 36-bit range have a public URL.
std::string pointURL(const std::string& id, core::Language language) {
    std::uint64_t value{};
    const auto end = id.data()+id.size();
    auto parsed = std::from_chars(id.data(), end, value);
    constexpr auto modulus = 1ULL << 36;
    if (parsed.ec != std::errc{} || parsed.ptr != end || value >= modulus) return {};
    auto remaining = (value * 25214903917ULL + 11) & (modulus - 1);
    constexpr std::string_view alphabet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    std::string token(7,'0');
    for (auto i = token.rbegin(); i != token.rend(); ++i) {
        *i = alphabet[remaining % alphabet.size()];
        remaining /= alphabet.size();
    }
    return (language == core::Language::simplifiedChinese ? website(language) : "https://oem.re/") + token;
}
void add(d::Page& page, d::Layer& parent, d::Control& control, d::Point origin) {
    control.layer().setOrigin(origin);
    parent.add(control.layer());
    page.add(control);
}
d::Layer& label(d::Page& page, d::Layer& parent, std::string id, std::string title, d::TextStyle style,
                d::Rect line, d::TextAlignment alignment = d::TextAlignment::left) {
    auto& layer = d::makeText(page.builder(),id,std::move(title),style,line,alignment);
    parent.add(layer);
    return layer;
}
d::Layer& plate(d::Page& page, d::Layer& parent, std::string id, d::Rect frame, const d::Palette& palette) {
    auto& layer = page.makeLayer(id);
    layer.setFrame(frame);
    layer.setAnimatable();
    layer.setContent(d::bordered(layer.id(),d::localBounds(layer),palette.token(d::ThemeToken::panel),
                                 palette.token(d::ThemeToken::ringMenu)));
    parent.add(layer);
    return layer;
}
}

struct OEMCanvas::State {
    OEMData& data;
    OEMProgress progress;
    std::function<void(std::string_view)> open;
    std::string releaseID, regionID, floorID, areaID, card;
    std::size_t region{}, floor{}, pointCount{};
    std::map<std::string,OEMView> cameras;
    std::optional<double> saveAt, holdUntil, panelRemoval;
    bool active{}, panelOpen{}, slideIn{}, loadError{}, warned{};
    struct Press { d::Point start; hud_point_t center; bool moved{}; };
    std::optional<Press> press;
    hud_terra_gestures_t gestures{};
    // Keep Rust's owned result until a zoom bucket, filter or release changes.
    hud_oem_clusters_t groups{};
    std::optional<double> groupLevel;
    std::optional<std::size_t> spread;
    std::vector<hud_oem_position_t> groupPositions;
    struct Tile { d::Layer* layer{}; d::ImageSource image; };
    struct Mark {
        d::Layer* layer{};
        d::Layer* count{};
        std::optional<d::ImageSource> icon;
        std::string kind;
        bool collected{}, goal{}, selected{};
    };
    struct Hit { std::size_t group; std::size_t index; d::Point at; double radius; };
    std::vector<Hit> hits;
    struct Border { hud_rect_t rect; d::Layer* edge; };
    struct Name { hud_point_t at; bool sub; d::Layer* layer; };
    struct PageLayers {
        d::Page* page{};
        d::Layer *tiles{}, *markers{}, *panel{};
        std::vector<d::Rect> chrome;
        std::vector<Tile> tilesShown;
        std::vector<Mark> marks;
        std::vector<Border> borders;
        std::vector<Name> names;
        bool hasSub{};
    } layers;

    State(OEMData& value,std::filesystem::path path,std::function<void(std::string_view)> url)
        : data(value), progress(std::move(path)), open(std::move(url)) {
        hud_terra_gesture_factors(0,0,&gestures);
    }
    ~State() { hud_oem_clusters_free(&groups); }
    const hud_oem_region_t* current() const {
        auto* source = data.source();
        return source && region < source->region_count ? &source->regions[region] : nullptr;
    }
    const OEMView& camera() const { return cameras.at(regionID); }
    double scale() const { return std::exp2(camera().zoom - double(current()->native_zoom)); }
    d::Point screen(hud_point_t p) const {
        auto k = scale();
        return {centre.x+(p.x-camera().center.x)*k,centre.y+(p.y-camera().center.y)*k};
    }
    bool satellite() const {
        auto it = progress.views.find(regionID);
        return current() && current()->satellite && floor == current()->main_floor &&
               it != progress.views.end() && it->second == "satellite";
    }
    void setRegion(std::size_t index) {
        region = index;
        const auto& r = *current();
        regionID = copy(r.id);
        if (!cameras.contains(regionID)) cameras.emplace(regionID,data.initial(index));
        floor = r.main_floor;
        floorID = copy(r.floors[floor]);
        areaID.clear(); card.clear(); press.reset(); groupLevel.reset();
        if (active) data.select(region);
    }
    std::optional<Hit> hit(d::Point point) const {
        for (auto i=hits.rbegin(); i!=hits.rend(); ++i)
            if (distance2(i->at,point) <= i->radius*i->radius) return *i;
        return {};
    }
};

OEMCanvas::OEMCanvas(d::Context& context, OEMData& data, std::filesystem::path progressFile,
                     std::function<void(std::string_view)> openURL)
    : Canvas(core::Module::oem,context), state_(std::make_unique<State>(data,std::move(progressFile),std::move(openURL))) {}
OEMCanvas::~OEMCanvas() {
    if (state_->saveAt) state_->progress.save();
}

void OEMCanvas::didActivate() {
    auto& s = *state_;
    s.active = true;
    s.data.start();
    if (s.current() && !s.regionID.empty()) s.data.select(s.region);
    dataChanged();
    if (s.progress.readOnly && !s.warned) {
        s.warned = true;
        toast(d::Icon::warn,"Notice","提示",text("Read only","只读"));
    }
}
void OEMCanvas::willLeave() {
    auto& s = *state_;
    if (!s.active) return;
    s.active = false;
    s.press.reset();
    s.holdUntil.reset();
    s.panelRemoval.reset();
    s.data.idle();
    save();
}
void OEMCanvas::didDeactivate() { willLeave(); }
void OEMCanvas::scheduleSave() {
    if (!state_->progress.readOnly) state_->saveAt = now() + saveMergeWindow;
}
void OEMCanvas::save() {
    if (!state_->saveAt) return;
    state_->saveAt.reset();
    if (!state_->progress.save() && state_->active && !state_->warned) {
        state_->warned = true;
        toast(d::Icon::warn,"Notice","提示",text("Read only","只读"));
    }
}

void OEMCanvas::dataChanged() {
    auto& s = *state_;
    if (!s.active || swapPending()) { deferRerender(); return; }
    const auto* source = s.data.source();
    if (!source || !source->region_count) {
        if (s.loadError != s.data.error() || !s.regionID.empty()) rerender();
        return;
    }
    if (s.regionID.empty() || s.releaseID != copy(source->release) || !s.current() ||
        s.pointCount != s.data.points(s.region).size() || s.loadError != s.data.error()) {
        rerender();
        return;
    }
    mapChanged();
}

void OEMCanvas::buildPage(d::Page& page) {
    auto& s = *state_;
    s.layers = {};
    s.layers.page = &page;
    s.hits.clear();
    s.panelRemoval.reset();
    s.loadError = s.data.error();
    auto* source = s.data.source();
    const bool ready = source && source->region_count;
    std::vector<d::Control*> actions;
    if (ready) {
        const auto release = copy(source->release);
        if (s.regionID.empty() || s.releaseID != release || !s.current()) {
            s.releaseID = release;
            auto next = source->default_region;
            for (std::size_t i=0; i<source->region_count; ++i)
                if (copy(source->regions[i].id) == s.regionID) next = i;
            s.setRegion(next);
        }
        const auto count = s.data.points(s.region).size();
        if (count != s.pointCount) s.groupLevel.reset();
        s.pointCount = count;
        if (s.current()->satellite) {
            auto& view = page.make<d::SegmentedControl>("oem.mapView",text("Map view","地图视图"),
                std::vector<std::string>{text("2D Map","2D 地图"),text("Satellite","卫星")},s.satellite()?1:0,180);
            view.onReselect = [this](int) { state_->progress.views[state_->regionID] = "2d"; scheduleSave(); rerender(); };
            view.onChange = [this](int index) {
                auto& state = *state_;
                state.progress.views[state.regionID] = index==1 ? "satellite" : "2d";
                scheduleSave();
                if (index==1 && state.floor != state.current()->main_floor) chooseFloor(state.current()->main_floor);
                else rerender();
            };
            actions.push_back(&view);
            page.add(view.segments());
        }
    } else s.regionID.clear();
    header().configure({"OPEN ENDFIELD MAP"},"MOD-17",title("OEM","OEM"),
        ready ? d::format::pad2(std::int64_t(source->region_count)) : "--",false,actions);

    auto& well = page.makeLayer("oem.disc");
    well.setFrame(disc);
    well.setMasksToBounds(true,d::centreBackdropRadius);
    d::setBackground(well,d::rgb(0x1f1f1f,.89));
    page.layer().add(well);
    page.stagger(well);
    if (!ready) {
        label(page,page.layer(),"oem.status",s.loadError?text("UPLINK FAILED","连接失败"):text("Loading","加载中"),
              d::type::ruleCounter(env().palette),{0,centre.y-8,d::metric::boxWidth,16},d::TextAlignment::center);
        return;
    }
    const auto host = [&](const char* id) {
        auto& layer = page.makeLayer(id);
        layer.setFrame({-disc.x,-disc.y,d::metric::boxWidth,d::metric::boxHeight});
        layer.setAnimatable();
        well.add(layer);
        return &layer;
    };
    s.layers.tiles = host("oem.tiles");
    auto& areas = *host("oem.areas");
    if (s.progress.borders) {
        for (const auto& ring : s.data.borders(s.region)) {
            if (ring.size()<3) continue;
            auto lo = ring.front(), hi = lo;
            for (const auto p : ring) {
                lo.x = std::min(lo.x,p.x); lo.y = std::min(lo.y,p.y);
                hi.x = std::max(hi.x,p.x); hi.y = std::max(hi.y,p.y);
            }
            const hud_rect_t rect{lo.x,lo.y,hi.x-lo.x,hi.y-lo.y};
            if (rect.width<=0 || rect.height<=0) continue;
            auto& edge = page.makeLayer("oem.border:"+std::to_string(s.layers.borders.size()));
            edge.setAnimatable();
            // Cache the actual SDK ring once. Its raster never grows with
            // the camera, including when a region spans many screen widths.
            const double unit = 512/std::max(rect.width,rect.height);
            edge.setBounds({rect.width*unit,rect.height*unit});
            d::PathBuilder shape;
            shape.move({(ring.front().x-lo.x)*unit,(ring.front().y-lo.y)*unit});
            for (std::size_t i=1; i<ring.size(); ++i)
                shape.line({(ring[i].x-lo.x)*unit,(ring[i].y-lo.y)*unit});
            shape.close();
            auto stroke = env().palette.yellow(), fill = stroke;
            stroke.a = .8; fill.a = .12;
            edge.setContent(d::shape(edge.id(),d::localBounds(edge),shape,fill,stroke,{2,10,"round","round",{5,3}}));
            areas.add(edge);
            s.layers.borders.push_back({rect,&edge});
        }
    }
    if (s.progress.names) {
        for (const auto& place : s.data.labels(s.region)) {
            const auto id = "oem.name:"+std::to_string(s.layers.names.size());
            auto& name = page.makeLayer(id);
            name.setAnimatable();
            const double size = place.sub?18:15, width = place.sub?153.6:140.8;
            const auto style = d::type::labelCJK(env().palette).sized(size).colored(d::rgb(0xF5F0EB));
            name.setBounds({width,2*size*style.lineHeight});
            const auto title = place.text(env().language);
            for (bool shadow : {true,false}) {
                auto rect = d::localBounds(name);
                if (shadow) rect.y += 1.5;
                auto& line = label(page,name,id+(shadow?".shadow":".title"),title,
                    shadow ? style.colored(d::black(.85)) : style,rect,d::TextAlignment::center);
                d::editText(line,[](d::TextBlock& b) { b.maximumLines = 2; });
            }
            areas.add(name);
            s.layers.names.push_back({place.plane,place.sub,&name});
            s.layers.hasSub |= place.sub;
        }
    }
    s.layers.markers = host("oem.markers");
    auto& veil = page.makeLayer("oem.headerVeil");
    const std::array<d::Color,3> colors{
        env().palette.isLight()?d::white(.94):d::black(.94),
        env().palette.isLight()?d::white(.82):d::black(.82),d::clear};
    const std::array<double,3> stops{0,.78,1};
    veil.setFrame({0,0,disc.width,d::metric::headerHeight-disc.y+80});
    veil.setContent(d::gradient(veil.id(),d::localBounds(veil),colors,stops,{.5,0},{.5,1}));
    well.add(veil);
    mapChanged();

    std::vector<d::Tabs::Title> titles;
    for (std::size_t i=0; i<source->region_count; ++i)
        titles.push_back({s.data.regionName(i,env().language),{}});
    const double tabWidth = (d::metric::boxWidth-56)/double(titles.size());
    const bool compact = std::any_of(titles.begin(),titles.end(),[&](const auto& t) {
        return env().text.width(t.text,d::type::tab(env().palette))+16 > tabWidth;
    });
    auto& tabs = page.makeTabs("oem.region",std::move(titles),int(s.region),d::metric::boxWidth,true,compact);
    tabs.onSelect = [this](int index,double) { chooseRegion(std::size_t(index)); };
    tabs.layer().setOrigin({0,d::metric::headerHeight});
    page.layer().add(tabs.layer()); page.add(tabs.controls()); page.tabs = &tabs;
    page.stagger(tabs.layer());
    s.layers.chrome.push_back({0,0,d::metric::boxWidth,d::metric::headerHeight+tabs.layer().bounds().height});
    buildStrips(page);
    auto& filter = page.make<d::Button>("oem.filter",text("FILTERS","筛选"),d::Icon::eye,
        s.panelOpen ? d::Button::Kind::primary : d::Button::Kind::secondary,d::Button::Height::compact);
    filter.place({panel.x,480});
    filter.onActivate = [this] { togglePanel(); };
    page.layer().add(filter.layer()); page.add(filter); page.stagger(filter.layer());
    s.layers.chrome.push_back(filter.layer().frame());
    auto& credit = page.make<d::Button>("oem.credit","Powered by Open Endfield Map",d::Icon::ext,
                                       d::Button::Kind::secondary,d::Button::Height::compact);
    credit.place({centre.x-credit.preferredWidth()/2,480});
    credit.onActivate = [this] { if (state_->open) state_->open(website(env().language)); };
    credit.setEnabled(bool(s.open));
    page.layer().add(credit.layer()); page.add(credit); page.stagger(credit.layer());
    s.layers.chrome.push_back(credit.layer().frame());
    if (s.panelOpen) buildPanel(page);
    if (!s.card.empty()) {
        const auto& points = s.data.points(s.region);
        auto found = std::find_if(points.begin(),points.end(),[&](const auto& p) { return p.id==s.card; });
        if (found != points.end()) buildCard(page,*found);
        else s.card.clear();
    }
}

void OEMCanvas::drawTiles() {
    auto& s = *state_;
    const auto k = s.scale(), half = d::centreBackdropRadius/k;
    const auto& camera = s.camera();
    auto mode = HUD_OEM_MAP;
    if (s.satellite()) mode = s.progress.lighting=="night" ? HUD_OEM_NIGHT :
                              s.progress.lighting=="day" ? HUD_OEM_DAY : HUD_OEM_THEME;
    auto images = s.data.tiles(s.region,s.floor,mode,!env().palette.isLight(),camera.zoom,
        {camera.center.x-half,camera.center.y-half,2*half,2*half});
    auto& pool = s.layers.tilesShown;
    std::size_t used = 0;
    for (const auto& image : images) {
        if (used == pool.size()) {
            auto& tile = s.layers.page->makeLayer("oem.tile:"+std::to_string(used));
            tile.setAnimatable();
            tile.setAnchorPoint({0,0});
            // Pose the same raster at changing zooms. Never rasterize a
            // world-sized texture when the image is stretched beyond native.
            tile.setBounds({500,500});
            s.layers.tiles->add(tile);
            pool.push_back({&tile,{}});
        }
        auto& entry = pool[used++];
        auto& tile = *entry.layer;
        tile.setHidden(false);
        tile.setPosition(s.screen({image.rect.x,image.rect.y}));
        tile.setValue(d::Channel::scaleX,k*image.rect.width/tile.bounds().width);
        tile.setValue(d::Channel::scaleY,k*image.rect.height/tile.bounds().height);
        if (entry.image != image.image) {
            tile.setContent(d::image(tile.id(),d::localBounds(tile),image.image,"resize"));
            entry.image = image.image;
        }
    }
    for (; used<pool.size(); ++used) {
        auto& tile = pool[used];
        tile.layer->setHidden(true);
        tile.layer->clearContent();
        tile.image = {};
    }
    for (const auto& area : s.layers.borders) {
        const auto rect = area.rect;
        const auto at = s.screen({rect.x+rect.width*.5,rect.y+rect.height*.5});
        area.edge->setPosition(at);
        area.edge->setValue(d::Channel::scaleX,rect.width*k/area.edge->bounds().width);
        area.edge->setValue(d::Channel::scaleY,rect.height*k/area.edge->bounds().height);
    }
    const bool sub = s.layers.hasSub && camera.zoom<=.25;
    for (const auto& name : s.layers.names) {
        const auto at = s.screen(name.at);
        const auto radius = d::centreBackdropRadius+name.layer->bounds().width*.5;
        const bool visible = name.sub==sub && distance2(at)<=radius*radius;
        name.layer->setHidden(!visible);
        if (visible) name.layer->setPosition(at);
    }
}

// Rust owns marker grouping and the conversion from OEM map to plane space.
// Panning and fractional zooms within a grouping level only move layers.
void OEMCanvas::updateMarkers() {
    auto& s = *state_;
    const auto& points = s.data.points(s.region);
    const auto zoom = s.camera().zoom;
    const auto level = std::floor(zoom+.5);
    if (s.groupLevel != level) {
        s.spread.reset();
        hud_oem_clusters_free(&s.groups);
        s.groupPositions.clear();
        std::unordered_map<std::string,std::uint32_t> kinds;
        std::vector<hud_oem_marker_t> inputMarkers;
        inputMarkers.reserve(points.size());
        for (const auto& point : points) {
            const auto kind = kinds.try_emplace(point.kind,std::uint32_t(kinds.size())).first->second;
            std::uint32_t flags = 0;
            if (!s.progress.hiddenTypes.contains(point.kind)) flags |= HUD_OEM_SHOWN;
            if (s.progress.collected.contains(point.id)) flags |= HUD_OEM_COLLECTED;
            if (s.data.bare(point.kind)) flags |= HUD_OEM_BARE;
            if (point.id == s.card) flags |= HUD_OEM_EXTRA;
            inputMarkers.push_back({point.position,kind,flags});
        }
        if (hud_oem_group(inputMarkers.data(),inputMarkers.size(),zoom,s.current()->min_zoom,
                s.progress.stacks,s.progress.hidesCollected,&s.groups)==HUD_STATUS_OK && s.groups.len) {
            std::vector<hud_oem_projection_t> requests(s.groups.len);
            for (std::size_t i=0; i<s.groups.len; ++i) {
                requests[i].region = s.region;
                requests[i].space = HUD_OEM_MAP_TO_PLANE;
                requests[i].position = s.groups.groups[i].position;
            }
            s.groupPositions.resize(requests.size());
            if (hud_oem_project(s.data.source(),requests.data(),requests.size(),s.groupPositions.data()) != HUD_STATUS_OK)
                s.groupPositions.clear();
        }
        s.groupLevel = level;
    }
    auto& hits = s.hits;
    hits.clear();
    for (std::size_t i=0; i<s.groupPositions.size(); ++i) {
        const auto at = s.screen(s.groupPositions[i].position);
        if (distance2(at) > d::centreBackdropRadius*d::centreBackdropRadius) continue;
        const auto group = s.groups.groups[i];
        if (group.count && s.spread != i) hits.push_back({i,s.groups.members[group.start],at,0});
    }
    // Bound the native surface working set at busy, low zooms. Prefer points
    // nearest the centre; the wider set is always available on zoom and pan.
    constexpr std::size_t visibleLimit = 512;
    if (hits.size()>visibleLimit) {
        auto middle = hits.begin()+visibleLimit;
        std::nth_element(hits.begin(),middle,hits.end(),[](const auto& a,const auto& b) {
            return distance2(a.at) < distance2(b.at);
        });
        hits.resize(visibleLimit);
        std::sort(hits.begin(),hits.end(),[](const auto& a,const auto& b) { return a.group<b.group; });
    }
    if (s.spread && *s.spread<s.groupPositions.size()) {
        const auto group = s.groups.groups[*s.spread];
        const auto at = s.screen(s.groupPositions[*s.spread].position);
        constexpr double turn = 2*std::numbers::pi;
        std::size_t start = 0;
        for (std::size_t ring=1; start<group.count && start<visibleLimit; ++ring) {
            const auto n = std::min(group.count-start,ring*8);
            for (std::size_t j=0; j<n; ++j) {
                const double angle = turn*double(j)/double(n), r = 50*double(ring);
                hits.push_back({*s.spread,s.groups.members[group.start+start+j],
                                {at.x+r*std::cos(angle),at.y+r*std::sin(angle)},0});
            }
            start += n;
        }
    }
    auto& pool = s.layers.marks;
    std::size_t used = 0;
    for (auto& hit : hits) {
        const auto& point = points[hit.index];
        const auto count = s.spread == hit.group ? 1 : s.groups.groups[hit.group].count;
        const bool bare = s.data.bare(point.kind);
        const bool collected = s.progress.collected.contains(point.id);
        const bool goal = s.progress.goals.contains(point.id);
        const bool selected = s.card==point.id;
        hit.radius = bare ? 25 : 18;
        if (!bare) hit.at.y -= 16;
        if (used==pool.size()) {
            const auto id = "oem.marker:"+std::to_string(used);
            auto& layer = s.layers.page->makeLayer(id);
            layer.setAnimatable();
            layer.setBounds({50,50});
            s.layers.markers->add(layer);
            auto& textLayer = label(*s.layers.page,layer,id+".count","",d::type::chip().colored(d::fixed::onDarkTag),
                                    {26,0,24,12},d::TextAlignment::center);
            pool.emplace_back().layer = &layer;
            pool.back().count = &textLayer;
        }
        auto& mark = pool[used++];
        auto& layer = *mark.layer;
        layer.setPosition(hit.at);
        layer.setHidden(false);
        layer.setValue(d::Channel::opacity,point.floor.empty() || point.floor==s.floorID ? 1 : .42);
        const auto icon = s.data.icon(point.kind);
        if (mark.kind!=point.kind || mark.icon!=icon || mark.collected!=collected ||
            mark.goal!=goal || mark.selected!=selected) {
            const auto& id = layer.id();
            auto node = d::frameNode(id,d::localBounds(layer));
            d::Json::Array art;
            if (!bare || !icon || goal || selected || collected) {
                const auto fill = collected || goal || selected ? env().palette.yellow() : d::fixed::lightFace;
                art.push_back(d::bordered(id+".disc",{7,7,36,36},fill,d::fixed::nearBlack,2,18));
            }
            if (icon) {
                art.push_back(d::image(id+".image",bare?d::localBounds(layer):d::Rect{9,9,32,32},*icon));
            } else art.push_back(d::solid(id+".pin",{19,19,12,12},d::fixed::counterBackground,6));
            if (collected) art.push_back(d::solid(id+".done",{6,6,11,11},d::fixed::green,5.5));
            if (goal) art.push_back(d::solid(id+".goal",{6,6,11,11},env().palette.yellow(),5.5));
            d::addChildren(node,std::move(art));
            layer.setContent(std::move(node));
            mark.icon = icon; mark.kind = point.kind;
            mark.collected = collected; mark.goal = goal; mark.selected = selected;
        }
        mark.count->setHidden(count<2);
        if (count>1) {
            const auto digits = std::to_string(count);
            if (d::textOf(*mark.count).text()!=digits)
                d::editText(*mark.count,[&](d::TextBlock& b) { b.setText(digits); });
        }
    }
    for (; used<pool.size(); ++used) pool[used].layer->setHidden(true);
}

void OEMCanvas::mapChanged() {
    if (!state_->layers.tiles || !state_->current()) return;
    drawTiles();
    updateMarkers();
}

void OEMCanvas::chooseRegion(std::size_t index) {
    auto& s = *state_;
    if (!s.data.source() || index>=s.data.source()->region_count || index==s.region) return;
    s.setRegion(index);
    rerender();
}
void OEMCanvas::chooseFloor(std::size_t index) {
    auto& s = *state_;
    if (!s.current() || index>=s.current()->floor_count || index==s.floor) return;
    s.floor = index;
    s.floorID = copy(s.current()->floors[index]);
    s.card.clear();
    s.groupLevel.reset();
    rerender();
}
void OEMCanvas::jumpTo(std::size_t index) {
    auto& s = *state_;
    const auto& areas = s.data.areas(s.region);
    if (index>=areas.size()) return;
    const auto& area = areas[index];
    const auto rect = area.bounds;
    s.areaID = area.id;
    s.cameras[s.regionID] = {{rect.x+rect.width*.5,rect.y+rect.height*.5},
                            std::clamp(1.,s.current()->min_zoom,s.current()->max_zoom)};
    s.spread.reset();
    rerender();
}
void OEMCanvas::buildStrips(d::Page& page) {
    auto& s = *state_;
    const auto strip = [&](const std::string& id,const std::string& name,double x,std::vector<std::string> items,
                           std::vector<std::string> spoken,int selected,std::function<void(int)> onSelect) {
        if (items.size()<2) return;
        constexpr double pitch=34, gap=4;
        const double height = pitch*double(items.size())-gap;
        const d::Rect frame{x,132,40,std::min(height,8*pitch-gap)};
        s.layers.chrome.push_back(frame);
        auto& scroll = page.scrollArea(id+".scroll",frame);
        auto& control = page.make<d::SegmentedControl>(id,name,std::move(items),selected,
            double(spoken.size())*(frame.width+gap)-gap,false,spoken);
        control.layer().setFrame({0,0,frame.width,height});
        auto buttons = control.segments();
        for (std::size_t i=0; i<buttons.size(); ++i) buttons[i]->layer().setOrigin({0,double(i)*pitch});
        control.onChange = std::move(onSelect);
        scroll.content().add(control.layer()); page.add(buttons);
        scroll.setContentHeight(height);
        page.restoreOffset(scroll);
        if (selected>=0 && selected*pitch<scroll.offset()) scroll.setOffset(selected*pitch);
        if (selected>=0 && selected*pitch+30>scroll.offset()+frame.height) scroll.setOffset(selected*pitch+30-frame.height);
        page.stagger(scroll.layer());
    };
    std::vector<std::string> floors,spoken;
    const auto& region = *s.current();
    for (std::size_t i=0; i<region.floor_count; ++i) {
        const auto name = copy(region.floors[i]);
        floors.push_back(name);
        spoken.push_back(text("Floor","楼层")+" "+name);
    }
    strip("oem.floor",text("Floor","楼层"),546,std::move(floors),std::move(spoken),int(s.floor),
        [this](int i) { chooseFloor(std::size_t(i)); });
    if (s.panelOpen) return;
    std::vector<std::string> shortNames,names;
    int choice=-1;
    for (const auto& area : s.data.areas(s.region)) {
        if (area.id==s.areaID) choice=int(names.size());
        auto name = s.data.areaName(s.region,area.id,env().language);
        shortNames.push_back(env().characters.prefix(name,2));
        names.push_back(std::move(name));
    }
    strip("oem.area",text("Areas","区域"),4,std::move(shortNames),std::move(names),choice,
        [this](int i) { jumpTo(std::size_t(i)); });
}

void OEMCanvas::togglePanel() {
    auto& state = *state_;
    state.panelOpen = !state.panelOpen;
    state.slideIn = state.panelOpen;
    if (!state.panelOpen && !env().reduceMotion && state.layers.panel) {
        d::motion::animate(*state.layers.panel,d::Channel::translateX,-panel.width*slideShare,panelSlide,clock());
        d::motion::animate(*state.layers.panel,d::Channel::opacity,0,panelFade,clock());
        state.panelRemoval = now()+panelSlide;
    } else rerender();
}

void OEMCanvas::buildPanel(d::Page& page) {
    auto& s = *state_;
    // Clip the moving panel to the fixed ring, including both slide endpoints.
    auto& mask = page.makeLayer("oem.panelMask");
    mask.setFrame(input);
    mask.setMasksToBounds(true,input.width*.5);
    page.layer().add(mask);
    auto& body = plate(page,mask,"oem.panel",{panel.x-input.x,panel.y-input.y,panel.width,panel.height},env().palette);
    s.layers.panel = &body;
    s.layers.chrome.push_back(panel);
    if (s.slideIn && !env().reduceMotion) {
        body.setValue(d::Channel::translateX,-panel.width*slideShare);
        body.setValue(d::Channel::opacity,0);
        d::motion::animate(body,d::Channel::translateX,0,panelSlide,clock());
        d::motion::animate(body,d::Channel::opacity,1,panelFade,clock());
    }
    s.slideIn = false;

    // OEMFilterPanel measures all translated choices before placing the four
    // fields. Keep the bottom switch on the second column's leading edge.
    constexpr auto gap = d::metric::rowGap;
    constexpr double width = panel.width-2*panelInset;
    constexpr double bottom = panel.height-panelInset-d::Toggle::size.height;
    constexpr double top = bottom-gap-d::Toggle::size.height;
    const auto style = d::type::dropdownValue(env().palette);
    const double labelTop = top-gap-style.size;
    std::array<std::string,3> values{text("Day","日景"),text("Night","夜景"),text("Follow Theme","跟随主题")};
    const auto measure = [&](const std::string& value) { return env().text.width(value,style); };
    const auto widest = std::max_element(values.begin(),values.end(),[&](const auto& a,const auto& b) {
        return measure(a)<measure(b);
    });
    auto& lighting = page.make<d::Dropdown>("oem.filter.lighting",text("Satellite","卫星"),*widest,
                                            std::nullopt,d::Dropdown::Height::compact);
    for (std::size_t i=0; i<modes.size(); ++i)
        if (s.progress.lighting==modes[i]) lighting.setValue(values[i]);
    lighting.onActivate = [this,&lighting,values] {
        std::vector<d::Menu::Item> items;
        for (std::size_t i=0; i<modes.size(); ++i)
            items.push_back({modes[i],values[i],{},state_->progress.lighting==modes[i],false,false,true,{}});
        openMenu("oem.lighting",std::move(items),lighting,std::nullopt,[this](const auto& item) {
            state_->progress.lighting = item.id;
            scheduleSave();
            rerender();
        });
    };
    const double field = std::max(lighting.layer().bounds().width,std::ceil(measure(lighting.label)));
    const double column = (width-field)/3;
    const auto caption = [&](d::Control& control,double x,double y,double w) {
        auto& line = label(page,body,control.id()+".caption",control.label,style,{x,y,w,style.size});
        d::editText(line,[](d::TextBlock& block) { block.minimumScale = .75; });
    };
    caption(lighting,panelInset+3*column,labelTop,field);
    add(page,body,lighting,{panelInset+3*column,top});
    const auto toggle = [&](std::string id,std::string title,bool OEMProgress::*member,int index) {
        auto& control = page.make<d::Toggle>(std::move(id),std::move(title),s.progress.*member);
        control.onChange = [this,member](bool checked) {
            state_->progress.*member = checked;
            changeFilters();
        };
        if (index>=0) {
            double x = panelInset+index*column;
            caption(control,x,labelTop,column-gap);
            add(page,body,control,{x,top});
        } else {
            caption(control,panelInset,bottom+(d::Toggle::size.height-style.size)*.5,column-gap);
            add(page,body,control,{panelInset+column,bottom});
        }
    };
    toggle("oem.filter.stacks",text("Stack markers","点位聚合"),&OEMProgress::stacks,0);
    toggle("oem.filter.borders",text("Area borders","地区边界显示"),&OEMProgress::borders,1);
    toggle("oem.filter.names",text("Place names","地区名称显示"),&OEMProgress::names,2);
    toggle("oem.filter.hideCollected",text("Hide collected","隐藏已收集"),&OEMProgress::hidesCollected,-1);

    constexpr double separator = 14;
    auto& line = page.makeLayer("oem.panel.separator");
    line.setFrame({panelInset,labelTop-separator*.5,width,1});
    d::setBackground(line,env().palette.token(d::ThemeToken::separator));
    body.add(line);
    auto& area = page.scrollArea("oem.types",{panelInset,panelInset,width,labelTop-separator-panelInset},&body);
    struct Counts { std::size_t done{},total{}; };
    std::map<std::string,Counts> kinds;
    for (const auto& point : s.data.points(s.region)) {
        auto& count = kinds[point.kind];
        ++count.total;
        if (s.progress.collected.contains(point.id)) ++count.done;
    }
    constexpr double pitch = d::metric::rowHeight+gap;
    area.setContentHeight(std::max(0.,pitch*double((kinds.size()+1)/2)-gap));
    const double cell = (area.contentWidth()-gap)/2;
    std::size_t i = 0;
    for (const auto& [kind,count] : kinds) {
        const auto title = s.data.kindName(kind,env().language);
        const auto total = std::to_string(count.done)+" / "+std::to_string(count.total);
        auto& row = page.make<d::RowPlate>("oem.kindRow:"+kind,title,total,d::RowPlate::Variant::standard,"",cell);
        auto& show = page.make<d::IconButton>("oem.kind:"+kind,title+" "+total,d::Icon::eye);
        const bool shown = !s.progress.hiddenTypes.contains(kind);
        show.setOn(shown);
        if (!shown) show.setIcon(d::Icon::eyeoff);
        show.onActivate = [this,key=kind] {
            auto& hidden = state_->progress.hiddenTypes;
            if (!hidden.erase(key)) hidden.insert(key);
            changeFilters();
        };
        row.setCluster({&show.layer()});
        add(page,area.content(),row,{double(i%2)*(cell+gap),double(i/2)*pitch});
        page.add(show);
        ++i;
    }
    page.restoreOffset(area);
}

void OEMCanvas::changeFilters() {
    state_->groupLevel.reset();
    scheduleSave();
    rerender();
}

void OEMCanvas::buildCard(d::Page& page, const OEMPoint& point) {
    auto& s = *state_;
    const auto at = s.screen(point.plane);
    const d::Rect bounds{at.x<centre.x ? 306. : 52.,132,232,176};
    s.layers.chrome.push_back(bounds);
    auto& card = plate(page,page.layer(),"oem.card",bounds,env().palette);
    const bool done = s.progress.collected.contains(point.id);
    const bool goal = s.progress.goals.contains(point.id);
    auto& tick = page.make<d::IconButton>("oem.card.collected",text("Collected","已收集"),d::Icon::check);
    tick.setOn(done);
    tick.setEnabled(!s.progress.readOnly);
    tick.onActivate = [this,id=point.id] {
        auto& p = state_->progress;
        p.goals.erase(id);
        if (!p.collected.erase(id)) p.collected.insert(id);
        changeFilters();
    };
    add(page,card,tick,{12,12});
    auto& close = page.make<d::IconButton>("oem.card.close",text("Close","关闭"),d::Icon::x);
    close.onActivate = [this] {
        state_->card.clear();
        state_->groupLevel.reset();
        rerender();
    };
    add(page,card,close,{190,12});
    label(page,card,"oem.card.title",s.data.kindName(point.kind,env().language),d::type::dropdownValue(env().palette),
          {48,19,136,16});
    const auto detail = d::type::labelCJK(env().palette);
    const auto status = done?text("Collected","已收集"):goal?text("Next goal","下一个目标"):text("Not collected","未收集");
    const auto floor = point.floor.empty()?s.floorID:point.floor;
    label(page,card,"oem.card.detail",text("Floor","楼层")+" "+floor+" / "+status,detail,{12,48,208,16});
    std::size_t n = 0, total = 0, local = 0, areaTotal = 0;
    for (const auto& p : s.data.points(s.region)) {
        if (p.kind!=point.kind) continue;
        const bool collected = s.progress.collected.contains(p.id);
        ++total;
        if (collected) ++n;
        if (p.area==point.area) {
            ++areaTotal;
            if (collected) ++local;
        }
    }
    const auto count = [&](std::string id,std::string name,double top,std::size_t value,std::size_t available) {
        label(page,card,"oem.card."+id,std::move(name),detail,{12,top,126,16});
        label(page,card,"oem.card."+id+".count",std::to_string(value)+" / "+std::to_string(available),detail,
              {138,top,82,16},d::TextAlignment::right);
    };
    count("region",s.data.regionName(s.region,env().language),72,n,total);
    if (!point.area.empty()) count("area",s.data.areaName(s.region,point.area,env().language),94,local,areaTotal);
    auto& open = page.make<d::Button>("oem.card.open",text("Open in OEM","在 OEM 中打开"),d::Icon::ext,
                                      d::Button::Kind::secondary,d::Button::Height::compact);
    auto link = pointURL(point.id,env().language);
    open.setEnabled(s.open && !link.empty());
    open.onActivate = [this,link] { if (state_->open && !link.empty()) state_->open(link); };
    open.place({12,132},208);
    card.add(open.layer()); page.add(open);
}

void OEMCanvas::activatePoint(std::size_t index) {
    auto& s = *state_;
    const auto& points = s.data.points(s.region);
    if (index>=points.size()) return;
    const auto& id = points[index].id;
    auto& p = s.progress;
    if (!p.readOnly) {
        p.hiddenTypes.erase(points[index].kind);
        if (p.goals.erase(id)) p.collected.insert(id);
        else if (!p.collected.erase(id) && p.goals.size()+p.collected.size()<OEMProgress::pointLimit)
            p.goals.insert(id);
    }
    s.card = id;
    const auto& region = *s.current();
    for (std::size_t i=0; i<region.floor_count; ++i) {
        if (copy(region.floors[i])==points[index].floor) {
            s.floor = i;
            s.floorID = points[index].floor;
            break;
        }
    }
    changeFilters();
}

// A group click never edits progress. Ask the core where this group first
// parts. Coincident markers still open into a selectable ring at max zoom.
void OEMCanvas::activateMarker(std::size_t groupIndex,std::size_t index) {
    auto& s = *state_;
    const auto group = s.groups.groups[groupIndex];
    if (group.count==1 || s.spread==groupIndex) {
        activatePoint(index);
        return;
    }
    const auto& points = s.data.points(s.region);
    std::vector<hud_oem_marker_t> markers;
    markers.reserve(group.count);
    for (std::size_t i=0; i<group.count; ++i) {
        const auto& point = points[s.groups.members[group.start+i]];
        std::uint32_t flags = HUD_OEM_SHOWN;
        if (s.data.bare(point.kind)) flags |= HUD_OEM_BARE;
        markers.push_back({point.position,0,flags});
    }
    const auto& region = *s.current();
    const auto at = s.groupPositions[groupIndex].position;
    auto& camera = s.cameras[s.regionID];
    s.card.clear();
    for (double level=std::floor(camera.zoom+.5)+1; level<=std::floor(region.max_zoom+.5); ++level) {
        hud_oem_clusters_t test{};
        const auto candidate = std::min(level,region.max_zoom);
        const auto status = hud_oem_group(markers.data(),markers.size(),candidate,region.min_zoom,
                                          s.progress.stacks,0,&test);
        const bool split = status==HUD_STATUS_OK && test.len>1;
        hud_oem_clusters_free(&test);
        if (split) {
            camera = {at,candidate};
            rerender();
            return;
        }
    }
    s.spread = groupIndex;
    rerender();
}

d::Rect OEMCanvas::hitBounds() const {
    const auto box = Canvas::hitBounds();
    const double x = std::min(box.x,input.x), y = std::min(box.y,input.y);
    return {x,y,std::max(box.x+box.width,input.x+input.width)-x,
                std::max(box.y+box.height,input.y+input.height)-y};
}
bool OEMCanvas::onTerrain(d::Point point) const {
    const auto& s = *state_;
    if (!s.active || !s.current() || s.regionID.empty() || distance2(point)>input.width*input.width*.25) return false;
    return std::none_of(s.layers.chrome.begin(),s.layers.chrome.end(),[&](auto rect) { return rect.contains(point); });
}
bool OEMCanvas::inputLocked() const { return Canvas::inputLocked() || state_->press || state_->holdUntil; }
std::optional<d::Cursor> OEMCanvas::cursor(std::optional<d::Point> point) const {
    if (state_->press) return d::Cursor::closedHand;
    if (point && onTerrain(*point)) return d::Cursor::openHand;
    return std::nullopt;
}
bool OEMCanvas::interceptPointerDown(d::Point point,const d::PointerInput&) {
    return state_->panelRemoval && panel.contains(point);
}
bool OEMCanvas::handlePointerDown(d::Point point,const d::PointerInput&) {
    if (!onTerrain(point)) return false;
    auto& s = *state_;
    s.holdUntil.reset();
    s.press = State::Press{point,s.camera().center};
    if (context().onLockParallax) context().onLockParallax();
    return true;
}
void OEMCanvas::handlePointerDragged(d::Point point) {
    auto& s = *state_;
    if (!s.press || !s.current()) return;
    auto& press = *s.press;
    const auto threshold = s.gestures.drag_threshold;
    if (!press.moved && distance2(point,press.start)<threshold*threshold) return;
    press.moved = true;
    const auto k = s.scale();
    s.cameras[s.regionID].center = {press.center.x-(point.x-press.start.x)/k,
                                    press.center.y-(point.y-press.start.y)/k};
    moved();
}
void OEMCanvas::handlePointerUp(d::Point point) {
    auto& s = *state_;
    if (!s.press) return;
    auto press = *s.press;
    s.press.reset();
    if (!press.moved && onTerrain(point)) {
        if (const auto hit = s.hit(press.start)) activateMarker(hit->group,hit->index);
        else if (s.spread || !s.card.empty()) {
            s.spread.reset(); s.card.clear(); s.groupLevel.reset();
            rerender();
        } else if (s.panelOpen) togglePanel();
    }
    if (context().onInputStateChange) context().onInputStateChange();
}
void OEMCanvas::moved() {
    auto& s = *state_;
    auto& center = s.cameras[s.regionID].center;
    const auto bounds = s.current()->bounds;
    const auto margin = panMargin/s.scale();
    center.x = std::clamp(center.x,bounds.x-margin,bounds.x+bounds.width+margin);
    center.y = std::clamp(center.y,bounds.y-margin,bounds.y+bounds.height+margin);
    if (!s.press) {
        if (!s.holdUntil && context().onLockParallax) context().onLockParallax();
        s.holdUntil = now()+gesturePause;
    }
    s.spread.reset();
    mapChanged();
}
void OEMCanvas::zoom(d::Point at,double factor) {
    auto& s = *state_;
    if (!s.current() || s.press || !std::isfinite(factor) || factor<=0) return;
    auto& camera = s.cameras[s.regionID];
    const auto oldScale = s.scale();
    camera.zoom = std::clamp(camera.zoom+std::log2(factor),s.current()->min_zoom,s.current()->max_zoom);
    const auto delta = 1/oldScale-1/s.scale();
    camera.center.x += (at.x-centre.x)*delta;
    camera.center.y += (at.y-centre.y)*delta;
    moved();
}
bool OEMCanvas::handleScroll(d::Point point,d::Point delta) {
    if (!onTerrain(point)) return false;
    hud_terra_gestures_t values{};
    if (delta.y && hud_terra_gesture_factors(-delta.y/12,0,&values)==HUD_STATUS_OK)
        zoom(point,values.wheel_factor);
    return true;
}
bool OEMCanvas::handleMagnify(d::Point point,double magnification) {
    if (!onTerrain(point)) return false;
    hud_terra_gestures_t values{};
    if (magnification && hud_terra_gesture_factors(0,magnification,&values)==HUD_STATUS_OK)
        zoom(point,values.pinch_factor);
    return true;
}
bool OEMCanvas::handleKey(const d::KeyInput& key) {
    auto& s = *state_;
    if (key.commandModifiers() || !s.current() || s.regionID.empty() || s.press) return false;
    const auto step = s.gestures.key_pan_step/s.scale();
    auto& center = s.cameras[s.regionID].center;
    switch (key.virtualKey) {
    case d::key::left:  center.x -= step; break;
    case d::key::right: center.x += step; break;
    case d::key::up:    center.y -= step; break;
    case d::key::down:  center.y += step; break;
    case 0xBB: case 0x6B: zoom(centre,s.gestures.key_zoom_step); return true;
    case 0xBD: case 0x6D: zoom(centre,1/s.gestures.key_zoom_step); return true;
    case 0xDB: case 0xDD: {
        const auto& areas = s.data.areas(s.region);
        if (areas.empty()) return false;
        const auto it = std::find_if(areas.begin(),areas.end(),[&](const auto& a) { return a.id==s.areaID; });
        auto i = std::size_t(it-areas.begin());
        if (key.virtualKey==0xDB) i = (i+areas.size()-1)%areas.size();
        else i = it==areas.end()?0:(i+1)%areas.size();
        jumpTo(i);
        return true;
    }
    case d::key::escape:
        if (!s.card.empty()) { s.card.clear(); s.groupLevel.reset(); rerender(); }
        else if (s.spread) { s.spread.reset(); updateMarkers(); }
        else if (s.panelOpen) togglePanel();
        else return false;
        return true;
    case d::key::space: {
        if (s.card.empty()) return false;
        const auto& points = s.data.points(s.region);
        const auto found = std::find_if(points.begin(),points.end(),[&](const auto& p) { return p.id==s.card; });
        if (found!=points.end() && !key.repeat) activatePoint(std::size_t(found-points.begin()));
        return true;
    }
    default: return false;
    }
    moved();
    return true;
}

std::optional<double> OEMCanvas::nextWakeTime(double) const {
    const auto& s = *state_;
    auto first = s.holdUntil;
    for (auto at : {s.saveAt,s.panelRemoval}) if (at && (!first || *at<*first)) first=at;
    return first;
}
void OEMCanvas::wake(double time) {
    auto& s = *state_;
    if (s.saveAt && time>=*s.saveAt) save();
    if (s.holdUntil && time>=*s.holdUntil) {
        s.holdUntil.reset();
        if (context().onInputStateChange) context().onInputStateChange();
    }
    if (s.panelRemoval && time>=*s.panelRemoval) {
        s.panelRemoval.reset();
        rerender();
    }
}
void OEMCanvas::accessibilityItems(std::vector<d::AccessibilityItem>& out) const {
    Canvas::accessibilityItems(out);
    const auto& s = *state_;
    if (!s.active || transitioning() || !s.current()) return;
    const auto& points = s.data.points(s.region);
    std::size_t n = 0;
    for (const auto& hit : s.hits) {
        if (!onTerrain(hit.at) || hit.index>=points.size()) continue;
        const auto& p = points[hit.index];
        d::AccessibilityItem item;
        item.id = "oem.point:"+p.id;
        item.label = s.data.kindName(p.kind,env().language);
        const auto count = s.groups.groups[hit.group].count;
        if (s.spread!=hit.group && count>1) item.label += " "+std::to_string(count);
        else if (s.progress.collected.contains(p.id)) item.value = text("Collected","已收集");
        else if (s.progress.goals.contains(p.id)) item.value = text("Next goal","下一个目标");
        else item.value = text("Not collected","未收集");
        const auto r = hit.radius;
        item.rect = {hit.at.x-r,hit.at.y-r,2*r,2*r};
        out.push_back(std::move(item));
        if (++n>=accessibilityLimit) break;
    }
}
bool OEMCanvas::accessibilityAction(std::string_view id) {
    auto& s = *state_;
    if (!id.starts_with("oem.point:") || !s.active || !s.current() || transitioning()) return false;
    id.remove_prefix(10);
    const auto& points = s.data.points(s.region);
    for (const auto& hit : s.hits) {
        if (hit.index<points.size() && id==points[hit.index].id && onTerrain(hit.at)) {
            activateMarker(hit.group,hit.index);
            return true;
        }
    }
    return false;
}
} // namespace endfield::modules
