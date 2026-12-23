#include "modules/oem_canvas.hpp"
#include "modules/oem_canvas_progress.hpp"
#include "modules/map_intro.hpp"
#include "native/layer_image_source.hpp"
#include "modules/hud_design_format.hpp"
#include "modules/map_canvas.hpp"
#include "hud_terra_camera.h"

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <numbers>
#include <limits>
#include <unordered_map>

namespace endfield::modules {
namespace d = design;
namespace {
constexpr double floorGlide = .44, playerGlide = .9, switchFade = .2, dampingTime = .06;
constexpr float degree = std::numbers::pi_v<float>/180;
constexpr std::string_view modelImage = "oem:scene";
std::string floorName(int tier) {
    return tier==0?"M":std::string(tier<0?"B":"L")+std::to_string(std::abs(tier));
}
constexpr auto centre = MapCanvas::mapCenter;
constexpr auto disc = MapCanvas::mapFrame;
constexpr auto input = MapCanvas::circleFrame;
constexpr d::Rect panel{24,132,500,480 - d::metric::rowGap - 132};
constexpr double panelInset = 12, panelSlide = .5, panelFade = .3, slideShare = 1.1;
constexpr double panMargin = 48, gesturePause = .18, saveMergeWindow = .3;
constexpr std::size_t accessibilityLimit = 64;
constexpr double tileGestureRefresh = .12, markerPadding = .125, markerReach = 64;

// OEMRules.Points.padding + reach. Cover the full zoom bucket when zooming
// out, so a fractional wheel step never needs to rebuild the same bucket.
double paddedRadius(double zoom,double minZoom) {
    constexpr auto radius=d::centreBackdropRadius;
    const auto lowest=std::max(minZoom,std::floor(zoom+.5)-.5);
    return std::max(radius*(1+2*markerPadding)+markerReach,radius*std::exp2(zoom-lowest));
}

// Preserve the artwork on its own layer as neighbours enter or leave the
// viewport. Claim all surviving rows first, then recycle only vacant slots.
// The input order may change even when all tiles are identical (centre-first
// loading). A hidden animatable slot is a pose change, not a new raster.
constexpr auto vacant = std::numeric_limits<std::size_t>::max();
template<class Entries,class Rows,class Key>
std::vector<std::size_t> matchLayers(const Entries& pool,const Rows& rows,Key key) {
    std::vector<std::size_t> slots(std::max(pool.size(),rows.size()),vacant);
    std::unordered_map<std::uint64_t,std::size_t> available;
    available.reserve(pool.size());
    for (std::size_t i=0;i<pool.size();++i) available.emplace(pool[i].identity,i);
    std::vector<std::size_t> missing;
    for (std::size_t i=0;i<rows.size();++i) {
        const auto found=available.find(key(rows[i]));
        if (found!=available.end() && slots[found->second]==vacant) slots[found->second]=i;
        else missing.push_back(i);
    }
    std::size_t next=0;
    for (const auto i:missing) {
        while (slots[next]!=vacant) ++next;
        slots[next]=i;
    }
    return slots;
}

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

// OEMPointsPainter.draw and badgeRect. Keep the count, pill and image in one
// fixed surface. Static text children can change the oversampling split when
// a group is culled, forcing a whole batch to be loaded on the next update.
struct MarkerLook {
    std::size_t count{};
    bool bare{},collected{},goal{};
    std::string floor;
    bool operator==(const MarkerLook&) const = default;
};
d::Json markerSprite(const d::Layer& layer,const MarkerLook& look,
                     const std::optional<d::ImageSource>& icon,const d::TextServices& text,d::Color accent) {
    const auto& id=layer.id();
    auto node=d::frameNode(id,d::localBounds(layer));
    d::Json::Array art;
    const auto white=d::rgb(0xf8f8f8);
    if (!look.bare) {
        const auto ring=look.goal?accent:white;
        art.push_back(d::solid(id+".disc",{11,11,28,28},look.collected?accent:white,14));
        art.push_back(d::bordered(id+".ring",{7,7,36,36},{},ring,2,18));
        if (look.goal) art.push_back(d::bordered(id+".halo",{3,3,44,44},{},white,2,22));
        const d::Rect pointer{20,look.goal?45.:43.,10,7};
        art.push_back(d::shape(id+".tip",pointer,d::triangleDown(10,7),ring));
    }
    if (icon) {
        auto image=d::image(id+".image",look.bare?d::localBounds(layer):d::Rect{9,9,32,32},
                            *icon,look.bare?"resizeAspect":"resizeAspectFill");
        if (!look.bare) image["masksToBounds"]=true;
        art.push_back(std::move(image));
    } else art.push_back(d::solid(id+".pin",{19,19,12,12},d::fixed::counterBackground,6));
    const bool cluster=look.count>1;
    if (cluster || (look.floor.size()>1 && (look.floor[0]=='L' || look.floor[0]=='B'))) {
        const auto digits=cluster?std::to_string(look.count):look.floor;
        auto ink=d::fixed::nearBlack, fill=d::withAlpha(accent,look.bare?.9:1);
        if (!cluster) {
            // OEMRules.FloorBadge: high and underground ramps saturate at
            // their last tier. The SDK's main floor has no badge.
            constexpr std::array<d::Hex,6> upper{0xFDFF95,0xFFE524,0xFF8B38,0xEC7740,0xD96248,0xBD1D20};
            constexpr std::array<d::Hex,4> lower{0x3262C9,0x1D48BD,0x3427BC,0x431DBE};
            std::size_t tier=1;
            std::from_chars(digits.data()+1,digits.data()+digits.size(),tier);
            const bool basement=digits[0]=='B';
            fill=d::rgb(basement?lower[std::clamp(tier,std::size_t(1),lower.size())-1]:
                                  upper[std::clamp(tier,std::size_t(1),upper.size())-1]);
            ink=basement || tier>=5 ? white : d::black(1);
        }
        const auto style=d::type::chip().sized(cluster?11.5:10.5).colored(ink);
        const double height=cluster?18:16;
        const auto width=std::max(height,std::ceil(text.width(digits,style)+(cluster?8:6)));
        const double edge=cluster?(look.bare?23:24):23.2;
        const d::Rect box=look.bare && !cluster ? d::Rect{25-width/2,0,width,height} :
                                                 d::Rect{25+edge-width,25-edge,width,height};
        art.push_back(d::solid(id+".pill",box,fill,height/2));
        d::TextBlock title(digits,style,d::TextAlignment::center);
        title.setLineFrame(box);
        art.push_back(d::textNode(id+".count",title,text));
    }
    d::addChildren(node,std::move(art));
    return node;
}
}

struct OEMCanvas::State {
    OEMData& data;
    OEMProgress progress;
    OEMLive live;
    MapIntro intro;
    bool followDecided{},following{},flatForPlayer{},threeD{},overview{},has3D{},modelFailed{},fadeMap{},floorPicked{};
    bool displayedSharing{},displayedAvailability{},displayedPending{},displayedRecording{};
    const hud_oem_source_t* installedSource{}; // identity only, never dereferenced
    OEMVec3 direction{0,0,-1};
    std::optional<OEMPlayer> player;
    std::optional<OEMPlace> playerPlace,estimate;
    double sampledAt{-1};
    std::shared_ptr<const OEMModel> model;
    std::string modelKey, interior;
    std::shared_ptr<const OEMFrame3D> frame;
    std::function<bool()> lowPower;
    double frameInterval() const { return lowPower && lowPower() ? 1./30 : 1./60; }
    double lastFrameAt{-1};
    std::uint64_t revision{};
    std::optional<double> frameAt;
    int tier{};
    OEMOrbit orbit;
    struct Flight { OEMOrbit from,to; double start; };
    std::optional<Flight> flight;
    struct Spin {
        double time{};
        float yaw{},tilt{};
        OEMVec3 pivot{};
        bool decayed(double elapsed) {
            const auto decay=float(std::exp(-std::max(0.,elapsed)/dampingTime));
            yaw*=decay;
            tilt*=decay;
            return std::hypot(yaw,tilt)*dampingTime*d::centreBackdropRadius<.25;
        }
    };
    std::optional<Spin> spin;
    std::map<std::string,OEMOrbit> orbits;
    std::vector<int> tiers;
    struct Annotation { d::Point at; std::string target; };
    std::vector<Annotation> portals;
    std::function<void(std::string_view)> open;
    std::string releaseID, regionID, floorID, areaID, card;
    std::size_t region{}, floor{}, pointCount{};
    std::map<std::string,OEMView> cameras;
    std::optional<double> saveAt, holdUntil, panelRemoval;
    bool active{}, panelOpen{}, slideIn{}, loadError{}, warned{}, resumeFrame{};
    struct Press {
        d::Point start{};
        hud_point_t center{};
        bool moved{},pan{};
        OEMOrbit orbit{};
        OEMVec3 pivot{};
        Spin speed{};
    };
    std::optional<Press> press;
    hud_terra_gestures_t gestures{};
    // Keep Rust's owned result until a zoom bucket, filter or release changes.
    hud_oem_clusters_t groups{};
    std::optional<double> groupLevel;
    std::optional<std::size_t> spread;
    std::vector<hud_oem_position_t> groupPositions;
    std::vector<OEMVec3> anchors;
    OEMOrbit groupedAt;
    bool needsRegroup() const {
        if (!threeD || !frame || !groupLevel) return false;
        const auto& next=frame->camera;
        return groupedAt.scale!=next.scale || groupedAt.yaw!=next.yaw || groupedAt.elevation!=next.elevation;
    }
    struct Tile { d::Layer* layer{}; std::uint64_t identity{}; hud_rect_t rect{}; };
    struct Label { d::Layer* layer{}; std::uint64_t identity{}; bool player{}; };
    struct Mark {
        d::Layer* layer{};
        MarkerLook look;
        std::size_t identity{}, group{vacant};
        std::optional<d::ImageSource> icon;
        std::string kind;
        bool selected{};
    };
    struct Hit {
        std::size_t group, index;
        d::Point at;
        double radius;
        std::size_t slot{};
    };
    std::vector<Hit> hits;
    struct Border { hud_rect_t rect; d::Layer* edge; };
    struct Name { hud_point_t at; bool sub; d::Layer* layer; };
    struct PageLayers {
        d::Page* page{};
        d::Layer *tiles{}, *markers{}, *panel{}, *scene{}, *loading{}, *player{}, *namesHost{};
        std::optional<double> playerAt;
        std::vector<Label> labels;
        std::unordered_map<std::string,std::optional<d::ImageSource>> icons;
        double plannedAt{-1},tileLevel{};
        hud_rect_t tileBounds{};
        bool tilesDirty{};
        d::Layer* markerBatch{};
        d::Layer* hoverRing{};
        std::optional<std::size_t> hovered;
        std::vector<d::Rect> chrome;
        std::vector<Tile> tilesShown;
        std::vector<Mark> marks;
        std::vector<std::size_t> covered;
        bool spreadShown{};
        hud_point_t coverageCenter{};
        double coverageRadius{};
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
    void dropPlayer() {
        player.reset();
        estimate.reset();
        playerPlace.reset();
        sampledAt=-1;
        if (following) flight.reset();
    }
    void dropScene() {
        lastFrameAt=-1;
        resumeFrame=false;
        frame.reset();
        anchors.clear();
        model.reset();
        modelKey.clear();
        tiers.clear();
        portals.clear();
        frameAt.reset();
        flight.reset();
        spin.reset();
        press.reset();
        modelFailed=false;
        groupLevel.reset();
        tier=0;
        data.images().retire(modelImage);
    }
    std::string nearestArea() const {
        const auto center=camera().center;
        std::string nearest;
        double best=std::numeric_limits<double>::infinity();
        for (const auto& a:data.areas(region)) {
            if (!data.modelAvailable(region,a.id)) continue;
            const auto r=a.bounds;
            const auto x=std::clamp(center.x,r.x,r.x+r.width);
            const auto y=std::clamp(center.y,r.y,r.y+r.height);
            const auto distance=std::hypot(x-center.x,y-center.y);
            if (distance<best) { best=distance; nearest=a.id; }
        }
        return nearest;
    }
    std::optional<OEMVec3> playerScene() const {
        if (!player || !playerPlace || !model || model->overview || playerPlace->level!=model->level) return {};
        return model->scene({float(player->x),float(player->height),float(player->z)});
    }
    OEMVec3 pivot(d::Point point) const {
        if (following) if (auto p=playerScene()) return *p;
        if (!frame || overview) return orbit.target;
        return frame->pivot(point);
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
        floorPicked=false;
        areaID.clear(); interior.clear(); card.clear(); press.reset(); groupLevel.reset();
        has3D = !nearestArea().empty() || data.modelAvailable(region);
        flatForPlayer=false;
        fadeMap=true;
        if (active) data.select(region);
    }
    std::optional<Hit> hit(d::Point point) const {
        // OEMPointsPainter.Hit: square targets, then nearest centre. At equal
        // distances prefer unfinished markers, then stacks, then paint order.
        std::optional<Hit> best;
        double closest{};
        for (const auto& row:hits) {
            if (std::abs(point.x-row.at.x)>row.radius || std::abs(point.y-row.at.y)>row.radius) continue;
            const auto distance=distance2(row.at,point);
            if (best && distance>closest) continue;
            if (best && distance==closest) {
                const auto& prior=layers.marks[best->slot].look;
                const auto& next=layers.marks[row.slot].look;
                if (prior.collected!=next.collected ? next.collected : prior.count>1 && next.count==1) continue;
            }
            best=row;
            closest=distance;
        }
        return best;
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
    if (!s.followDecided) {
        s.following=s.live.sharing();
        s.followDecided=true;
    }
    s.data.start();
    if (s.current() && !s.regionID.empty()) s.data.select(s.region);
    dataChanged();
    liveChanged();
    if (s.resumeFrame && s.threeD && s.model) requestFrame();
    s.resumeFrame=false;
    if (s.progress.readOnly && !s.warned) {
        s.warned = true;
        toast(d::Icon::warn,"Notice","提示",text("Read only","只读"));
    }
}
void OEMCanvas::willLeave() {
    auto& s = *state_;
    if (!s.active) return;
    s.active = false;
    s.intro.skip();
    s.live.visibility(false,s.following && !env().recordingMode);
    // OEMSurface3D.deactivate stops work but keeps the shown area for a
    // return in this HUD session. A flight lands and inertia stops in place.
    // Invalidate only a page with transient UI or private location artwork.
    if (s.layers.player || s.panelRemoval || s.modelFailed) deferRerender();
    s.resumeFrame=s.frameAt || s.flight;
    if (s.flight) s.orbit=s.flight->to;
    s.flight.reset();
    s.spin.reset();
    s.frameAt.reset();
    s.lastFrameAt=-1;
    s.dropPlayer();
    s.modelFailed=false;
    s.press.reset();
    s.holdUntil.reset();
    s.panelRemoval.reset();
    s.data.idle();
    save();
}
void OEMCanvas::didDeactivate() { willLeave(); }
void OEMCanvas::resetSession() {
    auto& s=*state_;
    if (!isActive() && s.model) {
        s.dropScene();
        deferRerender();
    }
    Canvas::resetSession();
}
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
    if (source!=s.installedSource) {
        rerender(); // bind the new release and reproject the account's last reading once
        return;
    }
    if (s.threeD && s.current() && !s.regionID.empty() && !s.model && !s.modelFailed &&
        (s.data.modelError() || s.data.model(s.region,s.overview?"":s.interior.empty()?s.areaID:s.interior))) {
        rerender();
        return;
    }
    if (s.installedSource!=source || s.regionID.empty() || s.releaseID != copy(source->release) || !s.current() ||
        s.pointCount != s.data.points(s.region).size() || s.loadError != s.data.error()) {
        rerender();
        return;
    }
    // Hidden slots can survive a pan longer than the image LRU. Never leave
    // an evicted memory descriptor in the emitted tree.
    for (auto& mark:s.layers.marks) {
        if (mark.icon && !s.data.images().acquire(mark.icon->key,mark.icon->revision)) {
            mark.layer->clearContent();
            mark.icon.reset();
            mark.kind.clear();
        }
    }
    s.layers.icons.clear();
    s.layers.tilesDirty=true;
    mapChanged();
}

void OEMCanvas::buildPage(d::Page& page) {
    auto& s = *state_;
    s.layers = {};
    s.layers.page = &page;
    s.hits.clear();
    s.panelRemoval.reset();
    s.loadError = s.data.error();
    s.displayedSharing=s.live.sharing();
    s.displayedAvailability=s.live.available();
    s.displayedPending=s.live.pending();
    s.displayedRecording=env().recordingMode;
    const auto intro=[&] {
        s.intro.build(page,env(),text("ESTABLISHING UPLINK","正在建立连接"),
                      text("COMMENCE SURVEY","开始勘测"),text("TALOS_II_CARTOGRAPHY / SURVEY NET","塔卫二测绘 / 勘测网络"));
    };
    auto* source = s.data.source();
    const bool ready = source && source->region_count;
    std::vector<d::Control*> actions;
    if (ready) {
        const auto release = copy(source->release);
        if (source!=s.installedSource || s.regionID.empty() || s.releaseID != release || !s.current()) {
            s.installedSource=source;
            s.dropScene();
            s.releaseID = release;
            auto next = source->default_region;
            for (std::size_t i=0; i<source->region_count; ++i)
                if (copy(source->regions[i].id) == s.regionID) next = i;
            s.setRegion(next);
            if (s.active && !env().recordingMode && s.live.sharing()) {
                s.sampledAt=-1;
                s.player=s.live.player();
                locate();
            }
        }
        const auto count = s.data.points(s.region).size();
        if (count != s.pointCount) s.groupLevel.reset();
        s.pointCount = count;
        syncModel();
        if (s.current()->satellite || s.has3D) {
            std::vector<std::string> keys,labels;
            std::vector<std::optional<d::Icon>> icons;
            const auto option=[&](const char* key,std::string value,d::Icon icon) {
                keys.emplace_back(key);
                labels.push_back(std::move(value));
                icons.push_back(icon);
            };
            if (s.has3D) option("3d",text("3D Map","3D 地图"),d::Icon::oemLayerPreview);
            option("2d",text("2D Map","2D 地图"),d::Icon::oemLayer);
            if (s.current()->satellite) option("satellite",text("Satellite","卫星"),d::Icon::oemSatellite);
            const auto current=s.threeD?"3d":s.satellite()?"satellite":"2d";
            const auto index=std::find(keys.begin(),keys.end(),current)-keys.begin();
            auto& view = page.make<d::SegmentedControl>("oem.mapView",text("Map view","地图视图"),
                std::move(labels),int(index),90*double(keys.size()),false,std::vector<std::string>{},true,std::move(icons),true);
            view.onReselect = [this](int) {
                if (state_->threeD) chooseTier(0,true);
                else selectView("2d");
            };
            view.onChange = [this,keys](int i) { selectView(keys[std::size_t(i)]); };
            actions.push_back(&view);
            page.add(view.segments());
        }
    } else { s.installedSource=nullptr; s.regionID.clear(); }
    header().setStaysOnDark(true);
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
        intro();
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
    if (s.threeD) {
        auto& scene=page.makeLayer("oem.scene");
        scene.setFrame(disc);
        scene.setPartRoot(true);
        scene.setAnimatable();
        s.layers.tiles->add(scene);
        s.layers.scene=&scene;
        s.layers.loading=&label(page,*s.layers.tiles,"oem.model.loading",
            s.modelFailed?text("UPLINK FAILED","连接失败"):text("Loading","加载中"),d::type::ruleCounter(env().palette),
            {0,centre.y-8,d::metric::boxWidth,16},d::TextAlignment::center);
    }
    auto& areas = *host("oem.areas");
    if (!s.threeD && s.progress.borders) {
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
    s.layers.markers = host("oem.markers");
    auto& ring=page.makeLayer("oem.hover");
    ring.setAnimatable();
    ring.setBounds({48,48});
    ring.setContent(d::bordered(ring.id(),d::localBounds(ring),{},d::rgb(0xf8f8f8),2,24));
    ring.setHidden(true);
    s.layers.hoverRing=&ring;
    host("oem.focus")->add(ring);
    auto& veil=page.makeLayer("oem.headerVeil");
    well.add(veil);
    s.layers.namesHost=host("oem.names");
    if (!s.threeD && s.progress.names) {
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
            s.layers.namesHost->add(name);
            s.layers.names.push_back({place.plane,place.sub,&name});
            s.layers.hasSub |= place.sub;
        }
    }
    if (s.player && !env().recordingMode) {
        auto& player=page.makeLayer("oem.player");
        player.setBounds({52,52});
        player.setAnimatable();
        auto node=d::frameNode(player.id(),d::localBounds(player));
        d::PathBuilder arrow;
        arrow.move({26,6}).line({42,42}).line({26,34}).line({10,42}).close();
        d::addChildren(node,{d::solid("halo",{0,0,52,52},d::white(.17),26),
            d::shape("arrow",d::localBounds(player),arrow,env().palette.yellow(),d::fixed::nearBlack,{2,10,"round","round",{}})});
        player.setContent(std::move(node));
        s.layers.player=&player;
        host("oem.playerHost")->add(player);
    }
    const auto logo=[](std::string_view id)->std::optional<d::Icon> {
        if (id=="Valley_4") return d::Icon::oemValleyIV;
        if (id=="Wuling") return d::Icon::oemWuling;
        if (id=="Dijiang") return d::Icon::oemDijiang;
        if (id=="Weekraid_1") return d::Icon::oemEtchspace;
        return {};
    };
    constexpr double logoSize=18;
    std::vector<d::Tabs::Title> titles;
    for (std::size_t i=0; i<source->region_count; ++i)
        titles.push_back({s.data.regionName(i,env().language),logo(copy(source->regions[i].id))});
    const double tabWidth = (d::metric::boxWidth-56)/double(titles.size());
    const bool compact = std::any_of(titles.begin(),titles.end(),[&](const auto& t) {
        const auto style=d::type::tab(env().palette).weighted(d::FontWeight::bold);
        return env().text.width(t.text,style)+(t.icon?logoSize+d::Tabs::iconGap:0)>tabWidth;
    });
    auto& tabs = page.makeTabs("oem.region",std::move(titles),int(s.region),d::metric::boxWidth,true,compact,true,logoSize);
    // WorldMapCanvas.headerScrim with the denser MapOperationMetric shoulder.
    constexpr double demoScale=disc.width/850;
    const auto bottom=d::metric::headerHeight+tabs.layer().bounds().height-disc.y;
    const auto height=bottom+142*demoScale;
    const std::array<double,3> stops{0,(bottom-35*demoScale)/height,1};
    const std::array<d::Color,3> colors{{{.04,.04,.04,1},{.04,.04,.04,.88},{.04,.04,.04,0}}};
    veil.setFrame({0,0,disc.width,height});
    veil.setContent(d::gradient(veil.id(),d::localBounds(veil),colors,stops,{.5,0},{.5,1}));
    mapChanged();
    tabs.onSelect = [this](int index,double) { chooseRegion(std::size_t(index)); };
    tabs.layer().setOrigin({0,d::metric::headerHeight});
    page.layer().add(tabs.layer()); page.add(tabs.controls()); page.tabs = &tabs;
    page.stagger(tabs.layer());
    s.layers.chrome.push_back({0,0,d::metric::boxWidth,d::metric::headerHeight+tabs.layer().bounds().height});
    buildStrips(page);
    auto& filter = page.make<d::Button>("oem.filter",text("FILTERS","筛选"),d::Icon::filter,
        s.panelOpen ? d::Button::Kind::primary : d::Button::Kind::secondary,d::Button::Height::compact,true);
    filter.place({panel.x,480});
    filter.onActivate = [this] { togglePanel(); };
    page.layer().add(filter.layer()); page.add(filter); page.stagger(filter.layer());
    s.layers.chrome.push_back(filter.layer().frame());
    auto& credit = page.make<d::Button>("oem.credit","Powered by Open Endfield Map",d::Icon::ext,
                                       d::Button::Kind::secondary,d::Button::Height::compact,true);
    credit.place({centre.x-credit.preferredWidth()/2,480});
    credit.onActivate = [this] { if (state_->open) state_->open(website(env().language)); };
    credit.setEnabled(bool(s.open));
    page.layer().add(credit.layer()); page.add(credit); page.stagger(credit.layer());
    s.layers.chrome.push_back(credit.layer().frame());
    if (s.live.sharing() && !env().recordingMode) {
        auto& followButton=page.make<d::Button>("oem.follow",text("FOLLOW","跟随"),d::Icon::pin,
            s.following?d::Button::Kind::primary:d::Button::Kind::secondary,d::Button::Height::compact,true);
        followButton.place({d::metric::boxWidth-panel.x-followButton.preferredWidth(),480});
        followButton.onActivate=[this]{ follow(!state_->following); rerender(); };
        followButton.setEnabled(bool(s.player) || s.following);
        page.layer().add(followButton.layer()); page.add(followButton);
        s.layers.chrome.push_back(followButton.layer().frame());
    }
    if (s.panelOpen) buildPanel(page);
    if (!s.card.empty()) {
        const auto& points = s.data.points(s.region);
        auto found = std::find_if(points.begin(),points.end(),[&](const auto& p) { return p.id==s.card; });
        if (found != points.end()) buildCard(page,*found);
        else s.card.clear();
    }
    intro();
}

void OEMCanvas::drawTiles() {
    auto& s = *state_;
    const auto k = s.scale(), half = d::centreBackdropRadius/k;
    const auto& camera = s.camera();
    auto& pool = s.layers.tilesShown;
    // Installed tiles move with the camera. Replan only once the viewport
    // leaves the padding or crosses a native zoom, at most every 120ms in
    // a gesture. Loader completions install against that same plan.
    const bool gesture=s.press || s.holdUntil;
    auto& bounds=s.layers.tileBounds;
    const double level=std::floor(camera.zoom+.5);
    const auto x=camera.center.x,y=camera.center.y;
    const bool outside=x-half<bounds.x || x+half>bounds.x+bounds.width ||
                       y-half<bounds.y || y+half>bounds.y+bounds.height;
    const bool replan=s.layers.plannedAt<0 || ((outside || level!=s.layers.tileLevel) &&
        (!gesture || now()-s.layers.plannedAt>=tileGestureRefresh));
    if (replan || s.layers.tilesDirty) {
        if (replan) {
            s.layers.plannedAt=now();
            s.layers.tileLevel=level;
            const auto r=paddedRadius(camera.zoom,s.current()->min_zoom)/k;
            bounds={x-r,y-r,2*r,2*r};
        }
        s.layers.tilesDirty=false;
        auto mode = HUD_OEM_MAP;
        if (s.satellite()) mode = s.progress.lighting=="night" ? HUD_OEM_NIGHT :
                                  s.progress.lighting=="day" ? HUD_OEM_DAY : HUD_OEM_THEME;
        const auto images = s.data.tiles(s.region,s.floor,mode,!env().palette.isLight(),s.layers.tileLevel,bounds);
        const auto slots=matchLayers(pool,images,[](const OEMTile& row){return row.image.revision;});
        for (std::size_t i=0;i<slots.size();++i) {
            if (i==pool.size()) {
                auto& tile = s.layers.page->makeLayer("oem.tile:"+std::to_string(i));
                tile.setAnimatable();
                tile.setPartRoot(true);
                tile.setAnchorPoint({0,0});
                // Keep the native 500-pixel image at every monitor density.
                // A 4x HUD must not expand each tile to a 2000-pixel raster.
                const double side=500/d::layerContentsScale(env().text.boxScale,env().text.magnification);
                tile.setBounds({side,side});
                s.layers.tiles->add(tile);
                pool.push_back({&tile});
            }
            auto& entry=pool[i];
            auto& tile=*entry.layer;
            tile.setHidden(slots[i]==vacant);
            if (slots[i]==vacant) {
                if (entry.identity) {
                    tile.clearContent();
                    entry.identity=0;
                }
                continue;
            }
            const auto& image=images[slots[i]];
            entry.rect=image.rect;
            tile.setZPosition(image.backing?-1:0);
            if (entry.identity!=image.image.revision) {
                tile.setContent(d::image(tile.id(),d::localBounds(tile),image.image,"resize"));
                entry.identity=image.image.revision;
            }
        }
    }
    for (const auto& entry:pool) {
        auto& tile=*entry.layer;
        if (tile.hidden()) continue;
        tile.setPosition(s.screen({entry.rect.x,entry.rect.y}));
        tile.setValue(d::Channel::scaleX,k*entry.rect.width/tile.bounds().width);
        tile.setValue(d::Channel::scaleY,k*entry.rect.height/tile.bounds().height);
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
        name.layer->setValue(d::Channel::opacity,visible?1:0);
        if (visible) name.layer->setPosition(at);
    }
}

// Rust owns marker grouping and the conversion from OEM map to plane space.
// Panning and fractional zooms within a grouping level only move layers.
void OEMCanvas::updateMarkers() {
    auto& s = *state_;
    if (s.layers.hovered) handlePointerMoved({});
    const auto& points = s.data.points(s.region);
    if (s.threeD && (!s.frame || s.overview)) {
        s.hits.clear();
        for (auto& mark:s.layers.marks) mark.layer->setHidden(true);
        return;
    }
    // OEMSurface3D.settle: pan and Follow do not change marker spacing.
    // Keep each stack anchored in world space throughout a turn or zoom.
    // Regroup once on settling, with Rust's threshold in HUD pixels.
    if (s.needsRegroup()) {
        s.spread.reset();
        if (!s.spin && !s.flight && !s.holdUntil && !(s.press && s.press->moved)) s.groupLevel.reset();
    }
    const auto zoom = s.threeD?0.:s.camera().zoom;
    const auto level = std::floor(zoom+.5);
    if (s.groupLevel != level) {
        s.spread.reset();
        hud_oem_clusters_free(&s.groups);
        s.groupPositions.clear();
        s.anchors.clear();
        std::unordered_map<std::string,std::uint32_t> kinds;
        std::vector<hud_oem_marker_t> inputMarkers;
        inputMarkers.reserve(points.size());
        for (const auto& point : points) {
            const auto key=s.threeD ? point.kind+'\x1f'+point.floor : point.kind;
            const auto kind = kinds.try_emplace(key,std::uint32_t(kinds.size())).first->second;
            std::uint32_t flags = 0;
            if (!s.progress.hiddenTypes.contains(point.kind)) flags |= HUD_OEM_SHOWN;
            if (s.progress.collected.contains(point.id)) flags |= HUD_OEM_COLLECTED;
            if (s.data.bare(point.kind)) flags |= HUD_OEM_BARE;
            if (point.id == s.card) flags |= HUD_OEM_EXTRA;
            auto position=point.position;
            if (s.threeD) {
                const auto found=s.model->points.find(point.id);
                if (found==s.model->points.end() || (s.tier && !point.floor.empty() && point.floor!=s.floorID &&
                    !(flags&HUD_OEM_EXTRA))) flags=0;
                else {
                    const auto at=s.frame->camera.project(found->second);
                    position={at.x,-at.y};
                }
            }
            inputMarkers.push_back({position,kind,flags});
        }
        if (hud_oem_group(inputMarkers.data(),inputMarkers.size(),zoom,s.threeD?0.:s.current()->min_zoom,
                s.progress.stacks,s.progress.hidesCollected,&s.groups)==HUD_STATUS_OK && s.groups.len) {
            if (s.threeD) {
                s.anchors.reserve(s.groups.len);
                for (std::size_t i=0;i<s.groups.len;++i) {
                    const auto group=s.groups.groups[i];
                    OEMVec3 sum{};
                    for (std::size_t j=0;j<group.count;++j)
                        sum=sum+s.model->points.at(points[s.groups.members[group.start+j]].id);
                    s.anchors.push_back(sum*(1.f/float(group.count)));
                }
            } else {
                s.groupPositions.resize(s.groups.len);
                std::vector<hud_oem_projection_t> requests(s.groups.len);
                for (std::size_t i=0; i<s.groups.len; ++i) {
                    requests[i].region = s.region;
                    requests[i].space = HUD_OEM_MAP_TO_PLANE;
                    requests[i].position = s.groups.groups[i].position;
                }
                if (hud_oem_project(s.data.source(),requests.data(),requests.size(),s.groupPositions.data()) != HUD_STATUS_OK)
                    s.groupPositions.clear();
            }
        }
        if (s.threeD) s.groupedAt=s.frame->camera;
        s.groupLevel = level;
        s.layers.covered.clear();
    }
    const auto total=s.threeD?s.anchors.size():s.groupPositions.size();
    const auto center=s.camera().center;
    const auto scale=s.scale();
    const auto position=[&](std::size_t i) {
        if (s.threeD) return s.frame->camera.project(s.anchors[i]);
        const auto p=s.groupPositions[i].position;
        return d::Point{centre.x+(p.x-center.x)*scale,centre.y+(p.y-center.y)*scale};
    };
    // Keep a padded working set in world coordinates until the disc runs
    // beyond it. Rebuilding it on every step would still churn the entire
    // retained scene as points crossed the *outer* edge of the padding.
    constexpr double radius=d::centreBackdropRadius;
    const double padded=paddedRadius(zoom,s.current()->min_zoom);
    constexpr std::size_t visibleLimit = 768;
    auto& covered=s.layers.covered;
    const auto old=s.layers.coverageCenter;
    const bool refresh=covered.empty() || (s.threeD ? total>visibleLimit :
        std::hypot(center.x-old.x,center.y-old.y)+radius/scale>s.layers.coverageRadius);
    if (refresh) {
        covered.clear();
        const bool keepAll=s.threeD && total<=visibleLimit;
        for (std::size_t i=0; i<total; ++i)
            if (keepAll || distance2(position(i))<=padded*padded) covered.push_back(i);
        s.layers.coverageCenter=center;
        s.layers.coverageRadius=padded/scale;
        if (covered.size()>visibleLimit) {
            // Dense views retain the nearest points. The next refresh is due
            // at the actual coverage limit, not the original padded radius.
            auto middle=covered.begin()+visibleLimit;
            std::nth_element(covered.begin(),middle,covered.end(),[&](auto a,auto b) {
                return distance2(position(a))<distance2(position(b));
            });
            s.layers.coverageRadius=std::sqrt(distance2(position(*middle)))/scale;
            covered.resize(visibleLimit);
            std::sort(covered.begin(),covered.end());
        }
    }
    auto& pool=s.layers.marks;
    s.hits.clear();
    const auto pose=[&](std::size_t slot,d::Point at) {
        const auto& mark=pool[slot];
        const auto i=mark.group;
        const bool visible=distance2(at)<=radius*radius && (!s.threeD || s.frame->visible(s.anchors[i]));
        mark.layer->setHidden(!visible);
        if (!visible) return;
        if (!mark.look.bare) at.y-=16;
        mark.layer->setPosition(at);
        s.hits.push_back({i,mark.identity,at,mark.look.bare?25.:16.,slot});
    };
    // The common camera path only projects positions and visibility. Avoid
    // hashing point ids, looking up artwork and touching the text engine.
    if (!refresh && !s.spread && !s.layers.spreadShown && !s.layers.icons.empty()) {
        for (std::size_t i=0;i<pool.size();++i)
            if (pool[i].group!=vacant) pose(i,position(pool[i].group));
        return;
    }
    s.layers.spreadShown=s.spread.has_value();
    std::vector<State::Hit> rows;
    rows.reserve(covered.size());
    for (const auto i:covered) {
        const auto group = s.groups.groups[i];
        if (group.count && s.spread!=i) rows.push_back({i,s.groups.members[group.start],position(i),0});
    }
    if (s.spread && *s.spread<total) {
        const auto group = s.groups.groups[*s.spread];
        const auto at = position(*s.spread);
        constexpr double turn = 2*std::numbers::pi;
        std::size_t start = 0;
        for (std::size_t ring=1; start<group.count && start<visibleLimit; ++ring) {
            const auto n = std::min(group.count-start,ring*8);
            for (std::size_t j=0; j<n; ++j) {
                const double angle = turn*double(j)/double(n), r = 50*double(ring);
                rows.push_back({*s.spread,s.groups.members[group.start+start+j],
                                {at.x+r*std::cos(angle),at.y+r*std::sin(angle)},0});
            }
            start += n;
        }
    }
    const auto slots=matchLayers(pool,rows,[](const State::Hit& hit){return hit.index;});
    for (std::size_t used=0;used<slots.size();++used) {
        if (slots[used]==vacant) {
            pool[used].group=vacant;
            pool[used].layer->setHidden(true);
            continue;
        }
        auto hit=rows[slots[used]];
        const auto& point = points[hit.index];
        const auto count = s.spread == hit.group ? 1 : s.groups.groups[hit.group].count;
        const bool bare = s.data.bare(point.kind);
        const auto group=s.groups.groups[hit.group];
        const auto all=[&](const auto& matches) {
            if (count==1) return matches(point);
            const auto first=s.groups.members+group.start;
            return std::all_of(first,first+count,[&](std::size_t index){return matches(points[index]);});
        };
        const bool collected=!s.progress.collected.empty() &&
            all([&](const OEMPoint& p){return s.progress.collected.contains(p.id);});
        const bool offFloor=!s.threeD && all([&](const OEMPoint& p){return !p.floor.empty() && p.floor!=s.floorID;});
        const bool goal=count==1 && s.progress.goals.contains(point.id);
        const MarkerLook look{count,bare,collected,goal,count==1?point.floor:std::string{}};
        if (used==pool.size()) {
            const auto id = "oem.marker:"+std::to_string(used);
            auto& layer = s.layers.page->makeLayer(id);
            layer.setAnimatable();
            layer.setBounds({50,50});
            // Split dense marker grids into independently retained parts.
            // A single native raster part has a hard 4096-node budget.
            if (used%96==0) {
                auto& batch=s.layers.page->makeLayer("oem.markerBatch:"+std::to_string(used/96));
                batch.setFrame({0,0,d::metric::boxWidth,d::metric::boxHeight});
                batch.setPartRoot(true);
                s.layers.markers->add(batch);
                s.layers.markerBatch=&batch;
            }
            s.layers.markerBatch->add(layer);
            pool.emplace_back().layer = &layer;
        }
        auto& mark = pool[used];
        mark.identity=hit.index;
        auto& layer = *mark.layer;
        mark.group=hit.group;
        const double fade=collected?(bare?.5:.3):1;
        layer.setValue(d::Channel::opacity,offFloor && !(bare && goal)?fade*.42:fade);
        auto [asset,inserted]=s.layers.icons.try_emplace(point.kind);
        if (inserted) asset->second=s.data.icon(point.kind);
        const auto& icon=asset->second;
        mark.selected=s.card==point.id;
        if (mark.kind!=point.kind || mark.icon!=icon || mark.look!=look) {
            layer.setContent(markerSprite(layer,look,icon,env().text,env().palette.yellow()));
            mark.icon=icon;
            mark.kind=point.kind;
            mark.look=look;
        }
        pose(used,hit.at);
    }
}

void OEMCanvas::mapChanged() {
    if (!state_->layers.tiles || !state_->current()) return;
    auto& s=*state_;
    if (s.threeD) displayModel();
    else {
        drawTiles();
        if (s.fadeMap && !env().reduceMotion && !s.layers.tilesShown.empty()) {
            s.layers.tiles->setValue(d::Channel::opacity,0);
            d::motion::animate(*s.layers.tiles,d::Channel::opacity,1,switchFade,clock());
        }
        if (!s.layers.tilesShown.empty()) s.fadeMap=false;
    }
    updateMarkers();
    updatePlayer();
}

void OEMCanvas::chooseRegion(std::size_t index) {
    auto& s = *state_;
    if (!s.data.source() || index>=s.data.source()->region_count || index==s.region) return;
    follow(false);
    s.setRegion(index);
    rerender();
}
void OEMCanvas::chooseFloor(std::size_t index) {
    auto& s = *state_;
    if (!s.current() || index>=s.current()->floor_count || index==s.floor) return;
    follow(false);
    s.floorPicked=true;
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
    if (s.threeD && s.data.modelAvailable(s.region,area.id)) {
        enterArea(area.id);
        return;
    }
    follow(false);
    if (s.threeD) {
        s.progress.views[s.regionID]="2d";
        scheduleSave();
    }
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
            double(spoken.size())*(frame.width+gap)-gap,false,spoken,true);
        control.layer().setFrame({0,0,frame.width,height});
        auto buttons = control.segments();
        for (std::size_t i=0; i<buttons.size(); ++i) buttons[i]->layer().setOrigin({0,double(i)*pitch});
        control.onReselect = onSelect;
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
    int selectedFloor=int(s.floor);
    if (s.threeD) {
        for (int tier:s.tiers) {
            if (tier==s.tier) selectedFloor=int(floors.size());
            floors.push_back(floorName(tier));
        }
    } else {
        for (std::size_t i=0;i<region.floor_count;++i) floors.push_back(copy(region.floors[i]));
    }
    for (const auto& name:floors) spoken.push_back(text("Floor","楼层")+" "+name);
    strip("oem.floor",text("Floor","楼层"),546,std::move(floors),std::move(spoken),selectedFloor,[this](int i) {
        if (state_->threeD) chooseTier(state_->tiers.at(std::size_t(i)));
        else chooseFloor(std::size_t(i));
    });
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
    lighting.setEnabled(s.current()->satellite);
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
        if (member==&OEMProgress::borders && s.threeD) control.setEnabled(false);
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

    auto& sharing=page.make<d::Toggle>("oem.filter.share",text("Share live location","共享实时位置"),s.live.sharing());
    const double shareLeft=panelInset+width-d::Toggle::size.width;
    caption(sharing,panelInset+2*column,bottom+(d::Toggle::size.height-style.size)*.5,
            shareLeft-panelInset-2*column-gap);
    sharing.setEnabled(!env().recordingMode && !s.live.pending() && (s.live.available() || s.live.sharing()));
    sharing.onChange=[this,&sharing](bool on) {
        state_->live.setSharing(on,*this);
        // Consent is asynchronous. Until it succeeds the switch stays off.
        sharing.setOn(state_->live.sharing(),false);
        liveChanged();
    };
    add(page,body,sharing,{shareLeft,bottom});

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
    std::vector<std::string> layers;
    if (s.threeD) {
        if (s.data.modelAvailable(s.region)) layers.emplace_back("overview");
        if (s.model && !s.overview) {
            layers.emplace_back("landmarks");
            for (const auto& link:s.model->links)
                if (std::find(layers.begin(),layers.end(),link.kind)==layers.end()) layers.push_back(link.kind);
        }
    }
    const auto layerTitle=[&](const std::string& key) {
        if (key=="overview") return text("Overview","白模预览");
        if (key=="landmarks") return text("Landmarks","地标");
        if (key=="lift") return text("Lift","电梯");
        if (key=="waterLift") return text("Lift platforms","升降台");
        if (key=="bridge") return text("Bridge","桥梁");
        if (key=="rainbowBridge") return text("Hyphal Rainbow Bridge","菌丝彩虹桥");
        if (key=="mechanismPaths") return text("Mechanism paths","机关轨迹");
        return s.data.kindName(key,env().language);
    };
    constexpr double pitch = d::metric::rowHeight+gap;
    const auto layerRows=(layers.size()+1)/2;
    area.setContentHeight(std::max(0.,pitch*double(layerRows+(kinds.size()+1)/2)-gap));
    const double cell=(area.contentWidth()-gap)/2;
    std::size_t i=0;
    const auto row=[&](std::string id,const std::string& title,std::optional<std::string> detail,bool shown,
                       std::function<void()> activate) {
        auto& plate=page.make<d::RowPlate>(id+".row",title,detail,d::RowPlate::Variant::standard,"",cell);
        auto& show=page.make<d::IconButton>(id,detail?title+" "+*detail:title,shown?d::Icon::eye:d::Icon::eyeoff);
        show.setOn(shown);
        show.onActivate=std::move(activate);
        plate.setCluster({&show.layer()});
        add(page,area.content(),plate,{double(i%2)*(cell+gap),double(i/2)*pitch});
        page.add(show);
        ++i;
    };
    for (const auto& key:layers) {
        const bool shown=key=="overview"?s.overview:key=="landmarks"?!s.progress.hidesLandmarks:
                          !s.progress.hiddenLinks.contains(key);
        row("oem.layer:"+key,layerTitle(key),text("3D Map","3D 地图"),shown,[this,key,shown] {
            auto& state=*state_;
            if (key=="overview") {
                follow(false);
                if (shown) state.progress.overviews.erase(state.regionID);
                else state.progress.overviews.insert(state.regionID);
                state.card.clear();
            } else {
                if (key=="landmarks") state.progress.hidesLandmarks=shown;
                else if (shown) state.progress.hiddenLinks.insert(key);
                else state.progress.hiddenLinks.erase(key);
                requestFrame();
            }
            changeFilters();
        });
    }
    i=layerRows*2;
    for (const auto& [kind,count]:kinds) {
        row("oem.kind:"+kind,s.data.kindName(kind,env().language),
            std::to_string(count.done)+" / "+std::to_string(count.total),
            !s.progress.hiddenTypes.contains(kind),[this,key=kind] {
                auto& hidden=state_->progress.hiddenTypes;
                if (!hidden.erase(key)) hidden.insert(key);
                changeFilters();
            });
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
    auto at=s.screen(point.plane);
    if (s.model && s.frame)
        if (auto it=s.model->points.find(point.id);it!=s.model->points.end()) at=s.frame->camera.project(it->second);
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
    if (s.threeD) { changeFilters(); return; }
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
    if (s.threeD) {
        s.spread=groupIndex;
        s.card.clear();
        rerender();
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
void OEMCanvas::handlePointerMoved(std::optional<d::Point> point) {
    if (swapPending()) return;
    auto& s=*state_;
    auto& layers=s.layers;
    if (!layers.hoverRing) return;
    std::optional<std::size_t> next;
    if (point && !s.press && !s.holdUntil && !s.flight && !s.spin && onTerrain(*point))
        if (const auto hit=s.hit(*point);hit && !layers.marks[hit->slot].selected) next=hit->slot;
    if (layers.hovered==next) return;
    if (layers.hovered) layers.marks[*layers.hovered].layer->setValue(d::Channel::translateY,0);
    layers.hovered=next;
    auto& ring=*layers.hoverRing;
    ring.setHidden(true);
    if (!next) return;
    auto& mark=layers.marks[*next];
    const bool group=mark.look.count>1;
    const double lift=group?2.5:5;
    mark.layer->setValue(d::Channel::translateY,-lift);
    if (mark.look.goal || mark.look.bare) return;
    auto p=mark.layer->position();
    ring.setPosition({p.x,p.y-lift});
    ring.setValue(d::Channel::scaleX,group?26./24:1);
    ring.setValue(d::Channel::scaleY,group?26./24:1);
    ring.setValue(d::Channel::opacity,group?.6:.4);
    ring.setHidden(false);
}
bool OEMCanvas::interceptPointerDown(d::Point point,const d::PointerInput&) {
    if (distance2(point)>input.width*input.width*.25) return false;
    return state_->intro.skip() || (state_->panelRemoval && panel.contains(point));
}
bool OEMCanvas::handlePointerDown(d::Point point,const d::PointerInput& event) {
    if (!onTerrain(point)) return false;
    auto& s = *state_;
    s.holdUntil.reset();
    if (s.threeD && !s.frame) return false;
    handlePointerMoved({});
    s.press = State::Press{point,s.camera().center};
    if (s.threeD) {
        s.flight.reset();
        s.press->orbit=s.orbit;
        s.spin.reset();
        s.press->pivot=s.pivot(point);
        s.press->speed={now(),0,0,s.press->pivot};
        s.press->pan=event.shift;
    }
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
    if (s.threeD && s.model) {
        const auto previous=s.orbit;
        s.orbit=press.orbit;
        const auto x=point.x-press.start.x,y=point.y-press.start.y;
        if (press.pan) {
            follow(false);
            s.orbit.pan(*s.model,{x,y});
        } else {
            constexpr float rate=360*degree/float(disc.height);
            s.orbit.turn(*s.model,-float(x)*(s.overview?.35f*degree:rate),
                         float(y)*(s.overview?.25f*degree:rate),press.pivot);
            const auto span=float(std::max(s.frameInterval(),now()-press.speed.time));
            press.speed={now(),(s.orbit.yaw-previous.yaw)/span,
                         (s.orbit.elevation-previous.elevation)/span,press.pivot};
        }
        requestFrame();
        return;
    }
    follow(false);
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
    if (press.moved && s.threeD) {
        if (!env().reduceMotion && !press.pan && !press.speed.decayed(now()-press.speed.time)) {
            s.spin=press.speed;
            s.spin->time=now();
            requestFrame();
        } else if (!s.frameAt && s.needsRegroup()) updateMarkers();
    }
    if (press.moved && !s.threeD) requestFrame(); // final tile plan after throttled drag
    if (!press.moved && onTerrain(point)) {
        if (const auto hit = s.hit(press.start)) activateMarker(hit->group,hit->index);
        else if (s.spread || !s.card.empty()) {
            s.spread.reset(); s.card.clear(); s.groupLevel.reset();
            rerender();
        } else if (s.panelOpen) togglePanel();
        else if (s.frame) {
            auto target=s.overview?s.frame->area(point):std::string{};
            for (const auto& label:s.portals) {
                if (std::abs(label.at.x-point.x)<66 && std::abs(label.at.y-point.y)<12) {
                    target=label.target;
                    break;
                }
            }
            enterArea(target);
        }
    }
    if (context().onInputStateChange) context().onInputStateChange();
}
void OEMCanvas::moved() {
    auto& s = *state_;
    if (s.threeD) {
        s.spin.reset();
        if (!s.holdUntil && context().onLockParallax) context().onLockParallax();
        s.holdUntil=now()+gesturePause;
        requestFrame();
        return;
    }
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
    requestFrame();
}
void OEMCanvas::zoom(d::Point at,double factor) {
    auto& s = *state_;
    if (!s.current() || s.press || !std::isfinite(factor) || factor<=0) return;
    if (s.threeD) {
        if (!s.model) return;
        s.flight.reset();
        s.orbit.zoom(*s.model,factor,s.pivot(at));
        moved();
        return;
    }
    if (s.following) at=centre;
    auto& camera = s.cameras[s.regionID];
    const auto oldScale = s.scale();
    const auto target=std::clamp(camera.zoom+std::log2(factor),s.current()->min_zoom,s.current()->max_zoom);
    if (camera.zoom==target) return;
    camera.zoom=target;
    const auto delta = 1/oldScale-1/s.scale();
    camera.center.x += (at.x-centre.x)*delta;
    camera.center.y += (at.y-centre.y)*delta;
    moved();
}
bool OEMCanvas::handleScroll(d::Point point,d::Point delta) {
    if (!onTerrain(point)) return false;
    if (state_->intro.skip()) return true;
    hud_terra_gestures_t values{};
    if (delta.y && hud_terra_gesture_factors(-delta.y/12,0,&values)==HUD_STATUS_OK)
        zoom(point,values.wheel_factor);
    return true;
}
bool OEMCanvas::handleMagnify(d::Point point,double magnification) {
    if (!onTerrain(point)) return false;
    if (state_->intro.skip()) return true;
    hud_terra_gestures_t values{};
    if (magnification && hud_terra_gesture_factors(0,magnification,&values)==HUD_STATUS_OK)
        zoom(point,values.pinch_factor);
    return true;
}
bool OEMCanvas::handleKey(const d::KeyInput& key) {
    auto& s = *state_;
    if (key.commandModifiers() || !s.current() || s.regionID.empty() || s.press) return false;
    if (key.virtualKey>=d::key::left && key.virtualKey<=d::key::down) {
        if (s.threeD) {
            if (!s.model) return false;
            s.flight.reset();
            const auto x=int(key.virtualKey==d::key::right)-int(key.virtualKey==d::key::left);
            const auto y=int(key.virtualKey==d::key::down)-int(key.virtualKey==d::key::up);
            if (key.shift) s.orbit.turn(*s.model,float(x)*15*degree,-float(y)*5*degree,s.pivot(centre));
            else {
                follow(false);
                s.orbit.pan(*s.model,{-s.gestures.key_pan_step*x,-s.gestures.key_pan_step*y});
            }
            moved();
            return true;
        }
        follow(false);
    }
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
    if (s.frameAt && (!first || *s.frameAt<*first)) first=s.frameAt;
    for (auto at : {s.saveAt,s.panelRemoval}) if (at && (!first || *at<*first)) first=at;
    return first;
}
void OEMCanvas::wake(double time) {
    auto& s = *state_;
    if (s.saveAt && time>=*s.saveAt) save();
    if (s.holdUntil && time>=*s.holdUntil) {
        s.holdUntil.reset();
        if (!s.threeD) requestFrame();
        else if (!s.frameAt && s.active && !swapPending() && s.needsRegroup()) updateMarkers();
        if (context().onInputStateChange) context().onInputStateChange();
    }
    if (s.frameAt && time>=*s.frameAt && s.active) {
        if (swapPending()) {
            s.frameAt=time+s.frameInterval();
            return;
        }
        const double scheduled=*s.frameAt;
        s.frameAt.reset();
        if (s.threeD && s.model) {
            if (s.spin) {
                auto& spin=*s.spin;
                const auto old=spin;
                const bool done=spin.decayed(time-spin.time);
                spin.time=time;
                s.orbit.turn(*s.model,(old.yaw-spin.yaw)*float(dampingTime),
                             (old.tilt-spin.tilt)*float(dampingTime),spin.pivot);
                if (done) s.spin.reset();
            }
            if (s.flight) {
                const auto progress=(time-s.flight->start)/(s.following?playerGlide:floorGlide);
                s.orbit=OEMOrbit::interpolate(s.flight->from,s.flight->to,progress);
                if (progress>=1) s.flight.reset();
            }
            // Coalesce rapid pointer events into one retained draw, with matching
            // label and pick positions. A resting camera requests no more ticks.
            s.orbits[s.modelKey]=s.orbit;
            try {
                auto next=std::make_shared<OEMFrame3D>(s.model,s.orbit,
                    OEMStyle3D{s.tier,s.progress.hidesLandmarks,s.progress.hiddenLinks});
                s.data.images().publishMap(modelImage,++s.revision,unsigned(disc.width),next);
                s.frame=std::move(next);
            } catch (const std::exception&) {
                s.modelFailed=true;
                rerender();
                return;
            }
        }
        mapChanged();
        const auto interval=s.frameInterval();
        s.lastFrameAt=time-scheduled>=interval ? time : scheduled;
        if (s.flight || s.spin) s.frameAt=s.lastFrameAt+interval;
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

namespace endfield::modules {
void OEMCanvas::playPageEntrance(d::Point offset,double delay) {
    state_->intro.play(delay);
    Canvas::playPageEntrance(offset,delay);
}
bool OEMCanvas::interceptKey(const d::KeyInput&) { return state_->intro.skip(); }
void OEMCanvas::reduceMotionChanged() {
    if (!env().reduceMotion) return;
    auto& s=*state_;
    s.intro.skip();
    if (s.spin) { s.spin.reset(); requestFrame(); }
    if (s.flight) {
        s.orbit=s.flight->to;
        s.flight.reset();
        requestFrame();
    }
    if (s.active && s.layers.player) updatePlayer();
    if (s.panelRemoval) rerender();
}

void OEMCanvas::selectView(std::string key) {
    auto& s=*state_;
    if (s.threeD && s.model && !s.overview && key!="3d") {
        // Carry the orbit's centre back through the SDK transform. The
        // interiors have their own transform, so name the current area.
        const auto game=s.model->game(s.orbit.target);
        hud_oem_projection_t request{};
        request.region=s.region;
        request.space=HUD_OEM_GAME_TO_MAP;
        request.position={game.x,game.z};
        request.subregion={reinterpret_cast<const std::uint8_t*>(s.areaID.data()),s.areaID.size()};
        hud_oem_position_t value{};
        if (hud_oem_project(s.data.source(),&request,1,&value)==HUD_STATUS_OK) {
            request.space=HUD_OEM_MAP_TO_PLANE;
            request.position=value.position;
            if (hud_oem_project(s.data.source(),&request,1,&value)==HUD_STATUS_OK)
                s.cameras[s.regionID].center=value.position;
        }
    }
    if (key=="3d" && s.flatForPlayer) follow(false);
    if (key=="3d" && !s.following) {
        s.areaID=s.nearestArea();
        s.interior.clear();
    }
    s.flatForPlayer=false;
    s.progress.views[s.regionID]=key;
    s.card.clear();
    s.fadeMap=true;
    s.groupLevel.reset();
    if (key=="satellite") {
        s.floor=s.current()->main_floor;
        s.floorID=copy(s.current()->floors[s.floor]);
    }
    scheduleSave();
    rerender();
}

void OEMCanvas::syncModel() {
    auto& s=*state_;
    const auto selected=s.progress.views.find(s.regionID);
    s.threeD=s.has3D && !s.flatForPlayer && (selected==s.progress.views.end() || selected->second=="3d");
    if (!s.threeD) {
        if (!s.modelKey.empty()) { s.dropScene(); s.data.cancelModel(); }
        return;
    }
    if (s.areaID.empty() || !s.data.modelAvailable(s.region,s.areaID)) s.areaID=s.nearestArea();
    s.overview=s.data.modelAvailable(s.region) && ((!s.following && s.progress.overviews.contains(s.regionID)) || s.areaID.empty());
    const auto selection=s.overview?std::string{}:s.interior.empty()?s.areaID:s.interior;
    const auto key=s.releaseID+"/"+s.regionID+"/"+selection;
    if (s.modelKey!=key) {
        s.dropScene();
        s.modelKey=key;
        s.fadeMap=true;
    }
    if (!s.active || s.model) return;
    s.model=s.data.model(s.region,selection);
    s.modelFailed=s.data.modelError();
    if (!s.model) return;
    if (!s.model->overview && !s.model->area.empty()) s.areaID=s.model->area;
    std::set<int,std::greater<>> tiers;
    if (!s.overview) for (const auto& mesh:s.model->meshes) if (mesh.floor) tiers.insert(mesh.floor);
    s.tiers={0};
    s.tiers.insert(s.tiers.end(),tiers.begin(),tiers.end());
    const auto previous=s.orbits.find(key);
    s.orbit=previous==s.orbits.end()?OEMOrbit::fit(*s.model):previous->second;
    if (s.following) {
        if (const auto player=s.playerScene()) s.orbit.target=*player;
    } else if (s.floorPicked && !s.overview) {
        s.floorPicked=false;
        for (int tier:s.tiers) if (floorName(tier)==s.floorID) {
            s.tier=tier;
            s.orbit=OEMOrbit::fit(*s.model,tier,&s.orbit);
            break;
        }
    }
    requestFrame();
}

void OEMCanvas::requestFrame() {
    auto& s=*state_;
    if ((s.threeD && !s.model) || !s.active || s.frameAt) return;
    s.frameAt=std::max(now(),s.lastFrameAt+s.frameInterval());
}
void OEMCanvas::displayModel() {
    auto& s=*state_;
    if (!s.layers.scene || !s.layers.loading) return;
    s.layers.loading->setHidden(bool(s.frame));
    if (!s.frame || !s.model) return;
    auto& frame=*s.frame;
    const auto& model=*s.model;
    auto& layer=*s.layers.scene;
    if (!layer.content()) layer.setContent(d::image(layer.id(),d::localBounds(layer),
        {d::ImageSource::Kind::memory,std::string(modelImage),{},s.data.images().mapBinding(modelImage)},"resize"));
    if (s.fadeMap && !env().reduceMotion) {
        layer.setValue(d::Channel::opacity,0);
        d::motion::animate(layer,d::Channel::opacity,1,switchFade,clock());
    }
    s.fadeMap=false;
    s.portals.clear();
    struct Projected { std::size_t id; const OEMModelLabel* info; d::Point point; bool portal,visible; };
    std::vector<Projected> rows;
    std::size_t ordinal=0;
    const bool keepAll=model.portals.size()+(s.progress.names?model.labels.size():0)<=96;
    const auto annotate=[&](const OEMModelLabel& info,bool portal) {
        const auto id=++ordinal;
        if (rows.size()>=96 || (s.tier && info.floor && info.floor!=s.tier)) return;
        const auto point=frame.camera.project(info.position);
        const bool visible=distance2(point)<=d::centreBackdropRadius*d::centreBackdropRadius &&
            (portal || s.overview || frame.visible(info.position,8)) &&
            std::none_of(rows.begin(),rows.end(),[&](const Projected& prior){
                return prior.visible && std::abs(prior.point.x-point.x)<134 && std::abs(prior.point.y-point.y)<22;
            });
        if (visible || keepAll) rows.push_back({id,&info,point,portal,visible});
    };
    for (const auto& portal:model.portals) annotate(portal,true);
    if (s.progress.names) for (const auto& name:model.labels) annotate(name,false);
    auto& pool=s.layers.labels;
    const auto slots=matchLayers(pool,rows,[](const Projected& row){return row.id;});
    for (std::size_t i=0;i<slots.size();++i) {
        if (i==pool.size()) {
            auto& page=*s.layers.page;
            auto& item=page.makeLayer("oem.annotation:"+std::to_string(i));
            item.setAnimatable();
            item.setBounds({132,20});
            label(page,item,item.id()+".title","",d::type::labelCJK(env().palette).colored(d::fixed::onDarkTag),
                  {4,2,124,16},d::TextAlignment::center);
            s.layers.namesHost->add(item);
            pool.push_back({&item});
        }
        auto& entry=pool[i];
        auto& item=*entry.layer;
        // Keep the title's text density constant even while occluded.
        item.setValue(d::Channel::opacity,slots[i]!=vacant && rows[slots[i]].visible?1:0);
        if (slots[i]==vacant) continue;
        const auto& row=rows[slots[i]];
        const auto& info=*row.info;
        item.setPosition(row.point);
        const bool hasPlayer=s.overview && s.playerPlace && s.playerPlace->region==s.region &&
            s.playerPlace->area==info.area && !env().recordingMode;
        if (entry.identity!=row.id || entry.player!=hasPlayer) {
            d::setBackground(item,hasPlayer?env().palette.yellow():d::black(.62));
            auto value=info.text(env().language);
            if (row.portal) value+=" ›";
            const auto ink=hasPlayer?d::fixed::nearBlack:d::fixed::onDarkTag;
            d::editText(*item.children().front(),[&](d::TextBlock& block){block.setText(value); block.setColor(ink);});
            entry.identity=row.id;
            entry.player=hasPlayer;
        }
        const auto& target=info.target.empty()?info.area:info.target;
        if (row.visible && (row.portal || s.overview) && !target.empty()) s.portals.push_back({row.point,target});
    }
}

void OEMCanvas::chooseTier(int tier,bool reset) {
    auto& s=*state_;
    if (!s.model) return;
    follow(false);
    s.tier=tier;
    s.spin.reset();
    s.floorID=floorName(tier);
    s.floor=s.current()->main_floor;
    for (std::size_t i=0;i<s.current()->floor_count;++i)
        if (copy(s.current()->floors[i])==s.floorID) s.floor=i;
    s.card.clear();
    s.groupLevel.reset();
    const auto goal=OEMOrbit::fit(*s.model,tier,reset?nullptr:&s.orbit);
    if (env().reduceMotion) {
        s.flight.reset();
        s.orbit=goal;
    } else s.flight=State::Flight{s.orbit,goal,now()};
    requestFrame();
    rerender();
}
void OEMCanvas::enterArea(std::string target) {
    auto& s=*state_;
    if (target.empty() || !s.data.modelAvailable(s.region,target)) return;
    follow(false);
    s.progress.overviews.erase(s.regionID);
    const auto& areas=s.data.areas(s.region);
    auto found=std::find_if(areas.begin(),areas.end(),[&](const auto& a){return a.id==target;});
    if (found!=areas.end()) {
        s.areaID=target;
        s.interior.clear();
    } else s.interior=target;
    s.card.clear();
    scheduleSave();
    rerender();
}
void OEMCanvas::setLive(OEMLiveHooks hooks) {
    state_->lowPower=std::move(hooks.lowPower);
    state_->live.bind(std::move(hooks),state_->progress,[this]{
        state_->following=state_->live.sharing();
        scheduleSave();
    });
}
void OEMCanvas::recordingModeChanged() {
    auto& s=*state_;
    if (env().recordingMode) {
        s.dropPlayer();
        s.live.visibility(false,false);
    }
    if (s.active) liveChanged();
    else Canvas::recordingModeChanged();
}
void OEMCanvas::liveChanged() {
    auto& s=*state_;
    s.live.sync();
    const bool failed=s.live.takeFailure();
    if (!s.active) return;
    if (failed && !swapPending()) toast(d::Icon::warn,"Live location could not start","无法开始共享位置");
    const auto region=s.regionID, area=s.areaID, interior=s.interior;
    const auto floor=s.floor;
    const bool hadPlayer=bool(s.player),flat=s.flatForPlayer,following=s.following;
    if (!s.live.sharing() || env().recordingMode) {
        if (!s.live.sharing()) { s.following=false; s.flatForPlayer=false; }
        s.dropPlayer();
    } else {
        s.player=s.live.player();
        if (!s.player) s.dropPlayer();
        else locate();
    }
    s.live.visibility(!env().recordingMode,s.following && !env().recordingMode);
    // An unchanged role's position is not a page change. In particular,
    // do not interrupt a lighting menu, a filter scroll or a drag.
    const bool rebuild=s.displayedSharing!=s.live.sharing() || s.displayedPending!=s.live.pending() ||
        s.displayedAvailability!=s.live.available() || hadPlayer!=bool(s.player) ||
        flat!=s.flatForPlayer || following!=s.following || region!=s.regionID || floor!=s.floor ||
        area!=s.areaID || interior!=s.interior || bool(s.layers.player)!=(s.player && !env().recordingMode);
    if (rebuild || s.displayedRecording!=env().recordingMode) rerender();
    else if ((s.following && !s.threeD) || (s.threeD && s.overview)) mapChanged();
    else updatePlayer();
}
void OEMCanvas::follow(bool value) {
    auto& s=*state_;
    if (s.following==value) return;
    s.following=value;
    if (value) {
        s.spin.reset();
        locate();
    } else s.flight.reset();
    s.live.visibility(s.active && !env().recordingMode,s.following && !env().recordingMode);
}
void OEMCanvas::locate() {
    auto& s=*state_;
    if (!s.player || !s.data.source()) return;
    const auto& p=*s.player;
    const bool fresh=s.sampledAt!=p.observedAt;
    if (fresh) {
        const auto place=s.data.modelPlace(p.mapID,p.levelID,{float(p.x),float(p.height),float(p.z)});
        if (!place || place->exact || (s.estimate && s.estimate->level==place->level &&
            s.estimate->region==place->region)) s.playerPlace=place;
        s.estimate=place;
        s.sampledAt=p.observedAt;
        // A compass step in the 2D chart is not necessarily the same step
        // in the mesh. The ship, in particular, has a quarter-turn transform.
        const auto angle=p.heading*double(degree);
        s.direction={float(std::sin(angle)),0,-float(std::cos(angle))};
        if (place) {
            const auto area=hud_str_t{reinterpret_cast<const std::uint8_t*>(place->area.data()),place->area.size()};
            const auto region=place->region;
            std::array<hud_oem_projection_t,2> requests{};
            std::array<hud_oem_position_t,2> out{};
            for (auto& request:requests) {
                request.region=region;
                request.subregion=area;
                request.space=HUD_OEM_PLANE_TO_MAP;
                request.position=p.plane;
            }
            requests[1].position.x+=std::sin(angle);
            requests[1].position.y-=std::cos(angle);
            const auto project=[&] {
                return hud_oem_project(s.data.source(),requests.data(),requests.size(),out.data())==HUD_STATUS_OK;
            };
            if (project()) {
                for (std::size_t j=0;j<requests.size();++j) {
                    requests[j].space=HUD_OEM_MAP_TO_GAME;
                    requests[j].position=out[j].position;
                }
                if (project()) {
                    const auto x=out[1].position.x-out[0].position.x, z=out[1].position.y-out[0].position.y;
                    const auto length=std::hypot(x,z);
                    if (length>0) s.direction={float(x/length),0,-float(z/length)};
                }
            }
        }
    }
    if (!s.following || s.press || s.spin) return;
    const auto& source=*s.data.source();
    for (std::size_t i=0;i<source.region_count;++i) {
        if (copy(source.regions[i].id)!=p.regionID) continue;
        if (s.regionID!=p.regionID) s.setRegion(i);
        const auto& r=source.regions[i];
        for (std::size_t j=0;j<r.floor_count;++j)
            if (copy(r.floors[j])==p.floorID) { s.floor=j; s.floorID=p.floorID; break; }
        s.cameras[s.regionID].center=p.plane;
        s.flatForPlayer=!s.playerPlace;
        if (s.playerPlace) {
            const auto& place=*s.playerPlace;
            s.areaID=place.area;
            s.interior=s.data.modelAvailable(i,place.level)?place.level:std::string{};
            s.tier=0;
            if (auto target=s.playerScene()) {
                auto next=s.orbit;
                next.target=*target;
                // A duplicate or stationary sample must not restart a flight.
                const auto prior=s.flight ? s.flight->to.target : s.orbit.target;
                const auto delta=next.target-prior;
                if (delta.x==0 && delta.y==0 && delta.z==0) break;
                if (env().reduceMotion || (fresh && !p.glides)) {
                    s.flight.reset();
                    s.orbit=next;
                } else s.flight=State::Flight{s.orbit,next,now()};
                requestFrame();
            }
        }
        break;
    }
}

void OEMCanvas::updatePlayer() {
    auto& s=*state_;
    if (!s.layers.player) return;
    auto& layer=*s.layers.player;
    const bool wasVisible=!layer.hidden() && s.layers.playerAt.has_value();
    layer.setHidden(true);
    if (!s.player || s.player->regionID!=s.regionID || env().recordingMode) return;
    auto point=s.screen(s.player->plane);
    double angle=s.player->heading*double(degree);
    if (s.threeD) {
        const auto scene=s.playerScene();
        if (!s.frame || !scene) return;
        const auto& camera=s.frame->camera;
        point=camera.project(*scene);
        const auto next=camera.project(*scene+s.direction);
        angle=std::atan2(next.x-point.x,point.y-next.y);
        // In Follow the moving camera already performs the glide. Keep
        // the arrow pinned through the current frame.
        if (s.following && wasVisible && distance2(layer.position())<.01 &&
            (s.flight || distance2(s.orbit.project(*scene))<.01)) point=centre;
    }
    layer.setValue(d::Channel::opacity,s.player->online?1:.55);
    const bool fresh=s.layers.playerAt!=s.player->observedAt;
    const auto previous=layer.position();
    if (fresh && wasVisible && s.player->glides && !env().reduceMotion) {
        // A new reading can move the arrow without reprojecting any
        // geometry. Tile refreshes and camera frames leave this track alone.
        const auto motionClock=clock();
        const auto glide=[&](d::Channel channel,double from,double to) {
            layer.setValue(channel,from);
            d::motion::animate(layer,channel,to,playerGlide,motionClock);
        };
        if (!s.following && distance2(previous,point)>=4) {
            glide(d::Channel::translateX,previous.x-point.x,0);
            glide(d::Channel::translateY,previous.y-point.y,0);
        }
        const auto turn=std::remainder(layer.presented(d::Channel::rotation,motionClock.now)-angle,2*std::numbers::pi);
        glide(d::Channel::rotation,angle+turn,angle);
    } else {
        if (fresh || env().reduceMotion || s.following) {
            layer.setValue(d::Channel::translateX,0);
            layer.setValue(d::Channel::translateY,0);
        }
        if (fresh || env().reduceMotion || layer.value(d::Channel::rotation)!=angle)
            layer.setValue(d::Channel::rotation,angle);
    }
    s.layers.playerAt=s.player->observedAt;
    layer.setPosition(point);
    layer.setHidden(false);
}
}
