#include "modules/oem_canvas.hpp"
#include "modules/oem_routes.hpp"
#include "modules/oem_markers.hpp"
#include "native/layer_raster.hpp"
#include "modules/oem_canvas_progress.hpp"
#include "modules/map_intro.hpp"
#include "native/layer_image_source.hpp"
#include "modules/hud_design_format.hpp"
#include "modules/hud_design_badges.hpp"
#include "modules/map_canvas.hpp"
#include "hud_terra_camera.h"

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <ctime>
#include <numbers>
#include <limits>
#include <map>
#include <unordered_map>

namespace endfield::modules {
namespace d = design;
namespace {
constexpr double floorGlide = .44, playerGlide = .9, switchFade = .2, dampingTime = .06;
constexpr float degree = std::numbers::pi_v<float>/180;
constexpr std::string_view modelImage = "oem:scene", routeImage="oem:route", markerImage="oem:markers";
std::string floorName(int tier) {
    return tier==0?"M":std::string(tier<0?"B":"L")+std::to_string(std::abs(tier));
}
constexpr auto centre = MapCanvas::mapCenter;
constexpr auto disc = MapCanvas::mapFrame;
// Both OEMOverview3D and OEMSurface3D use the same capped 3D drawable.
unsigned sceneSide(double density) {
    return unsigned(std::round(disc.width*std::min(1.6,density)));
}
constexpr double demoScale=disc.width/850;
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
d::Layer& plate(d::Page& page, d::Layer& parent, std::string id, d::Rect frame, const d::Palette& palette,
                d::ThemeToken edge=d::ThemeToken::ringMenu) {
    auto& layer = page.makeLayer(id);
    layer.setFrame(frame);
    layer.setAnimatable();
    layer.setContent(d::bordered(layer.id(),d::localBounds(layer),palette.token(d::ThemeToken::panel),
                                 palette.token(edge)));
    parent.add(layer);
    return layer;
}

// OEMSectionHeader and OEMFilterCell use the shared HUD control router,
// caret, colour transitions and button motion.
class FilterControl final:public d::Control {
    d::Layer &fill_,*caret_{};
    bool selected_;
    d::Color color() const {
        return selected_?palette().token(hovered()?d::ThemeToken::secondaryButtonHover:d::ThemeToken::secondaryButton):d::black(0);
    }
public:
    FilterControl(d::Builder& b,std::string id,std::string title,d::Size size,bool selected,bool header)
        : Control(b.env,id,std::move(title),b.layer(id)),fill_(b.layer(id+".fill")),selected_(selected) {
        layer().setBounds(size);
        layer().setAnimatable();
        fill_.setFrame(d::localBounds(layer()));
        layer().add(fill_);
        if (header) {
            caret_=&d::Dropdown::caretLayer(b,id+".caret",{9,6},{size.width-panelInset-4.5,size.height/2});
            caret_->setValue(d::Channel::rotation,selected?std::numbers::pi:0);
            layer().add(*caret_);
            // A header has no resting fill. As in the HUD's long menus,
            // give its full-width hover surface pixels only while showing.
            d::setTintedBackground(fill_,palette().foreground(1));
            fill_.setAnimatable(d::SurfaceRole::lazy);
            fill_.setValue(d::Channel::opacity,0);
        } else d::setTintedBackground(fill_,color());
        setTarget(d::localBounds(layer()));
    }
    d::Layer* caret() const {return caret_;}
    void hoverChanged() override {
        if (caret_) {
            d::motion::animate(fill_,d::Channel::opacity,hovered()?.06:0,d::duration::hover,clock(),d::easing::ease);
            d::Dropdown::renderCaret(*caret_,selected_,hovered(),clock());
        } else {
            d::motion::animateTint(fill_,color(),d::duration::hover,clock(),d::easing::ease);
            pressChanged();
        }
    }
    void pressChanged() override {
        if (!caret_) d::applyHoverMotion(*this,1,1,.965,nullptr);
    }
    void accessibilityItems(const d::Layer& root,std::vector<d::AccessibilityItem>& out) const override {
        auto item=accessibilityItem(root,d::AccessibilityRole::button);
        item.on=selected_;
        out.push_back(std::move(item));
    }
};
struct CategoryStyle { std::string_view key; d::Icon icon; };
constexpr CategoryStyle categories[]={
    {"collection",d::Icon::oemCollection},{"archives",d::Icon::oemArchives},
    {"exploration",d::Icon::oemExploration},{"natural",d::Icon::oemNatural},
    {"valuable",d::Icon::oemValuable},{"combat",d::Icon::oemCombat},
    {"npc",d::Icon::oemNpc},{"facility",d::Icon::oemFacility},
    {"mob",d::Icon::oemMob},{"boss",d::Icon::oemBoss}
};
auto categoryStyle(std::string_view key) {
    return std::find_if(std::begin(categories),std::end(categories),[key](auto c){return c.key==key;});
}
void layerSwatch(d::Page& page,d::Layer& host,const std::string& key) {
    const auto& id=host.id();
    const auto box=d::localBounds(host);
    if (key=="landmarks") {
        auto& icon=d::makeIcon(page.builder(),id+".glyph",d::Icon::oemLayerPreview,21.6,d::white(1));
        icon.setPosition({18,18});
        host.add(icon);
    } else if (key=="overview") {
        auto patch=d::solid(id,{7.2,7.2,21.6,21.6},d::white(.62));
        d::PathBuilder hatch;
        for (double x=-21.6;x<22;x+=14.4)
            hatch.move({x+3.7,0}).line({x+10.8,0}).line({x+32.4,21.6}).line({x+25.3,21.6}).close();
        patch["masksToBounds"]=true;
        d::addChildren(patch,{d::shape(id+".hatch",{0,0,21.6,21.6},hatch,d::white(1))});
        host.setContent(std::move(patch));
    } else {
        auto style=oemLinkStyle(key);
        const auto color=style?d::rgb(style->rgb):d::rgb(0xe4e4e4);
        const d::Point end{28.8,7.2};
        d::PathBuilder line,mark;
        line.move({7.2,28.8}).line(end);
        d::StrokeStyle stroke;
        stroke.width=2;
        if (style && style->gap) stroke.dash={4.,style->gap};
        auto node=d::frameNode(id,box);
        if (style && style->mark==OEMLinkStyle::circle) mark.ellipse({25.3,3.7,7,7});
        if (style && style->mark==OEMLinkStyle::square) mark.rect({26.05,4.45,5.5,5.5});
        if (style && style->mark==OEMLinkStyle::triangle) mark.move({24.8,11.2}).line({28.8,3.2}).line({32.8,11.2}).close();
        d::Json::Array parts;
        if (key=="rainbowBridge") {
            const std::array colors{d::rgb(0xff4040),d::rgb(0x40ff40),d::rgb(0x4040ff)};
            auto rainbow=d::gradient(id+".deck",box,colors,{},{.2,.8},{.8,.2});
            d::addShapeMask(rainbow,d::PathBuilder{}.move({6.5,28.1}).line({28.1,6.5}).line({29.5,7.9}).line({7.9,29.5}).close());
            parts.push_back(std::move(rainbow));
        } else parts.push_back(d::shape(id+".link",box,line,{},color,stroke));
        if (!mark.empty()) parts.push_back(d::shape(id+".mark",box,mark,color));
        d::addChildren(node,std::move(parts));
        host.setContent(std::move(node));
    }
}

// OEMPointsPainter separates a reusable marker from its floor or count
// badge. Reuse the HUD font resolver and path drawing only for those small
// independent pictures. The SDK icon itself is already a decoded texture.
struct MarkerIcons {
    OEMMarkerFrame::Icon icon,sub;
};
struct MarkerArt {
    native::LayerRasterizer& raster;
    struct Stamp { OEMMarkerFrame::Picture image; d::Point origin; };
    std::map<std::pair<std::string,bool>,Stamp> badges;
    std::map<std::array<bool,3>,OEMMarkerFrame::Picture> plates;
    d::Color accent;
    double density{};
    std::uint64_t font{};
    explicit MarkerArt(native::LayerRasterizer& source):raster(source){}

    void prepare(d::Color next,double scale) {
        if (accent==next && density==scale && font==raster.fontRevision()) return;
        plates.clear();
        badges.clear();
        accent=next;
        density=scale;
        font=raster.fontRevision();
    }
    OEMMarkerFrame::Picture paint(const d::Json& node) {
        native::LayerRasterOptions options;
        options.pixelsPerPoint=density;
        options.textContentsScale=true;
        // The immutable frame keeps the pixels for GPU replay. It has no
        // independent layer in the shared retained scene.
        const std::string key="oem.marker.art";
        auto image=raster.rasterize(key,1,node,options);
        raster.remove(key);
        return image;
    }
    OEMMarkerFrame::Picture plate(bool collected,bool goal,bool sub) {
        auto& cached=plates[{collected,goal,sub}];
        if (cached) return cached;
        const auto white=d::rgb(0xf8f8f8);
        const auto ring=goal?accent:white;
        d::Json::Array art;
        auto node=d::frameNode("oem.plate",{0,0,50,55});
        art.push_back(d::solid("oem.disc",{11,11,28,28},collected?accent:white,14));
        d::addShadow(art.back(),{d::black(1),1,10,{0,0},d::PathBuilder().ellipse({0,0,28,28})});
        art.push_back(d::bordered("oem.ring",{7,7,36,36},{},ring,2,18));
        if (goal) art.push_back(d::bordered("oem.halo",{3,3,44,44},{},white,2,22));
        const d::Rect pointer{20,goal && !sub?45.:43.,10,7};
        const auto tip=d::triangleDown(10,7);
        art.push_back(d::shape("oem.tip",pointer,tip,ring));
        d::addShadow(art.back(),{d::black(1),.7,4,{0,0},tip});
        d::addChildren(node,std::move(art));
        cached=paint(node);
        return cached;
    }
    Stamp badge(std::size_t count,bool bare,const std::string& floor,const d::TextServices& text) {
        const bool cluster=count>1;
        if (!cluster && !(floor.size()>1 && (floor[0]=='L' || floor[0]=='B'))) return {};
        const auto digits=cluster?std::to_string(count):floor;
        const auto key=std::make_pair(digits,bare);
        if (auto it=badges.find(key);it!=badges.end()) return it->second;
        auto ink=d::fixed::nearBlack,fill=d::withAlpha(accent,bare?.9:1);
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
            ink=basement || tier>=5 ? d::rgb(0xf8f8f8) : d::black(1);
        }
        const auto style=d::type::chip().sized(cluster?11.5:10.5).colored(ink);
        const double height=cluster?18:16;
        const double width=std::max(height,std::ceil(text.width(digits,style)+(cluster?8:6)));
        const double edge=cluster?(bare?23:24):23.2;
        const d::Point origin=bare && !cluster ? d::Point{-width/2,-25} : d::Point{edge-width,-edge};
        const d::Rect box{0,0,width,height};
        auto node=d::frameNode("oem.badge",box);
        d::TextBlock title(digits,style,d::TextAlignment::center);
        title.setLineFrame(box);
        d::addChildren(node,{d::solid("oem.pill",box,fill,height/2),d::textNode("oem.count",title,text)});
        Stamp value{paint(node),origin};
        if (badges.size()>=256) badges.clear();
        badges.emplace(key,value);
        return value;
    }
};
}

struct OEMCanvas::State {
    OEMData& data;
    MarkerArt art;
    OEMProgress progress;
    OEMLive live;
    MapIntro intro{core::Module::oem};
    std::optional<double> loaderAt;
    int openingDay{};
    static int today() {
        const auto now=std::time(nullptr);
        std::tm local{};
        localtime_s(&local,&now);
        return local.tm_year*366+local.tm_yday;
    }
    void syncLoader(double now) {
        if (!active) return;
        if (!intro.loading()) openingDay=today();
        if (intro.active() || !intro.loading()) loaderAt.reset();
        else if (!loaderAt) loaderAt=now+d::duration::entrance; // OEMRules.Scene.preparingDelay
        if (intro.failed() && !intro.active()) intro.showInPlace(switchFade);
    }
    bool followDecided{},following{},flatForPlayer{},threeD{},overview{},has3D{},modelFailed{},fadeMap{},floorPicked{};
    bool displayedLinked{},displayedSharing{},displayedAvailability{},displayedPending{},displayedRecording{};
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
    std::optional<double> frameAt,routeAt;
    std::shared_ptr<const OEMRoutePlan> routes;
    std::array<double,2> routeStart{};
    std::array<bool,2> routeCollected{};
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
    std::optional<OEMOrbit> beforeFloor;
    std::vector<int> tiers;
    struct Annotation { d::Rect box; std::string target; };
    std::vector<Annotation> portals;
    std::function<void(std::string_view)> open;
    std::string releaseID, regionID, floorID, areaID, markedArea, card;
    bool enteringCard{};
    std::size_t region{}, floor{}, pointCount{};
    std::map<std::string,OEMView> cameras;
    std::optional<double> saveAt, holdUntil, panelRemoval;
    struct SectionView {
        d::Layer *card{},*plate{},*caret{};
        std::vector<d::Layer*> cells;
    };
    struct SectionMotion {
        struct Sample { double y,height,angle; };
        std::map<std::string,Sample> shown;
        std::vector<double> opacity;
        std::string key;
        double offset{};
    } sectionMotion;
    std::optional<double> incomingAt;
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
    std::vector<hud_oem_marker_t> markerInput;
    std::string groupedCard;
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
    struct Label {
        d::Layer *layer{},*arrow{};
        OEMVec3 position,bearing;
        std::string target;
    };
    struct Mark {
        std::size_t identity{},group{},count{};
        OEMMarkerFrame::Symbol symbol;
        d::Point at;
        bool selected{},draw{};
        double lift() const {return count>1?2.5:5;}
    };
    struct Hit {
        std::size_t group, index;
        d::Point at;
        double radius;
        std::size_t slot{};
        unsigned paintOrder{};
    };
    std::vector<Hit> hits;
    struct Border { hud_rect_t rect; d::Layer* edge; };
    struct Name { hud_point_t at; bool sub; d::Layer* layer; };
    struct PageLayers {
        d::Page* page{};
        d::Layer *tiles{}, *markers{}, *panel{}, *scene{}, *loading{}, *player{}, *namesHost{};
        d::Layer* overviewVeil{};
        std::optional<double> playerAt;
        std::vector<Label> labels;
        std::vector<std::pair<std::string,d::Layer*>> controlIcons;
        std::map<std::string,SectionView> sections;
        std::unordered_map<std::string,MarkerIcons> icons;
        double plannedAt{-1},tileLevel{};
        hud_rect_t tileBounds{};
        bool tilesDirty{};
        d::Layer* markerSurface{};
        struct PointCard {
            d::Layer *body{}, *check{}, *picture{}, *brackets{};
            d::Layer *title{}, *detail{}, *area{}, *status{}, *regionCount{}, *areaCount{};
            d::Button* open{};
            d::Control* tick{};
            d::Readout* readout{};
            std::size_t index{};
            bool routed{};
        } card;
        d::Layer* hoverRing{};
        d::Layer* routes{};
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

    State(OEMData& value,native::LayerRasterizer& raster,std::filesystem::path path,std::function<void(std::string_view)> url)
        : data(value), art(raster), progress(std::move(path)), open(std::move(url)) {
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
        beforeFloor.reset();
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
        routes.reset();
        routeAt.reset();
        data.images().retire(routeImage);
        const auto& r = *current();
        regionID = copy(r.id);
        if (!cameras.contains(regionID)) cameras.emplace(regionID,data.initial(index));
        floor = r.main_floor;
        floorID = copy(r.floors[floor]);
        floorPicked=false;
        areaID.clear(); markedArea.clear(); interior.clear(); card.clear(); press.reset(); groupLevel.reset();
        has3D = !nearestArea().empty() || data.modelAvailable(region);
        flatForPlayer=false;
        fadeMap=true;
        if (active) data.select(region);
    }
    const Annotation* portalAt(d::Point point) const {
        for (const auto& portal:portals) if (portal.box.contains(point)) return &portal;
        return nullptr;
    }
    // OEMSurface3D.markerIndex tests floor visibility on hit candidates.
    // The GPU already performs per-pixel occlusion while the camera moves.
    bool pickable(const Hit& row) const {
        return !threeD || spread==row.group ||
               (frame && row.group<anchors.size() && frame->visible(anchors[row.group],1.6f));
    }
    std::optional<Hit> hit(d::Point point) const {
        if (portalAt(point)) return std::nullopt;
        // OEMPointsPainter.Hit: square targets, then nearest centre. At equal
        // distances prefer unfinished markers, then stacks, then paint order.
        std::optional<Hit> best;
        double closest{};
        for (const auto& row:hits) {
            if (std::abs(point.x-row.at.x)>row.radius || std::abs(point.y-row.at.y)>row.radius) continue;
            const auto distance=distance2(row.at,point);
            if ((best && distance>closest) || !pickable(row)) continue;
            if (best && distance==closest) {
                const auto& prior=layers.marks[best->slot];
                const auto& next=layers.marks[row.slot];
                if (prior.symbol.collected!=next.symbol.collected ? next.symbol.collected : prior.count>1 && next.count==1) continue;
            }
            best=row;
            closest=distance;
        }
        return best;
    }
};

OEMCanvas::OEMCanvas(d::Context& context, OEMData& data, native::LayerRasterizer& raster, std::filesystem::path progressFile,
                     std::function<void(std::string_view)> openURL)
    : Canvas(core::Module::oem,context), state_(std::make_unique<State>(data,raster,std::move(progressFile),std::move(openURL))) {}
OEMCanvas::~OEMCanvas() {
    state_->data.images().retire(markerImage);
    if (state_->saveAt) state_->progress.save();
}

void OEMCanvas::show(double time) {
    auto& s=*state_;
    if (!s.active) {
        // OEMCanvas.makeContent also requests the release while the previous
        // module leaves. idle() may have adopted a snapshot after its last
        // poll. Build from it now, before the page is attached for input.
        s.data.prepareRelease();
        s.data.poll();
        // The owner asks again on each frame. A relative delay would slide
        // indefinitely when the monitor refreshes faster than map updates.
        s.incomingAt.reset();
        if (!s.data.source() && !s.data.error()) s.incomingAt=time+s.frameInterval();
        if (s.installedSource!=s.data.source() || s.loadError!=s.data.error()) deferRerender();
    }
    Canvas::show(time);
}

void OEMCanvas::didActivate() {
    auto& s = *state_;
    s.incomingAt.reset();
    s.active = true;
    if (!s.followDecided) {
        s.following=s.live.sharing();
        s.followDecided=true;
    }
    s.data.start();
    if (s.current() && !s.regionID.empty()) s.data.select(s.region);
    dataChanged();
    s.syncLoader(now());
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
    s.incomingAt.reset();
    if (!s.active) return;
    s.active = false;
    s.loaderAt.reset();
    s.intro.skip();
    s.live.visibility(false,s.following && !env().recordingMode);
    // OEMSurface3D.deactivate stops work but keeps the shown area for a
    // return in this HUD session. A flight lands and inertia stops in place.
    // Invalidate only a page with transient UI or private location artwork.
    if (s.layers.player || s.panelRemoval || s.modelFailed) deferRerender();
    s.routeAt.reset();
    s.routes.reset();
    if (s.data.images().retire(routeImage)) deferRerender();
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
    if (!isShown() || swapPending()) { deferRerender(); return; }
    const auto* source = s.data.source();
    if (!s.active) {
        if (source!=s.installedSource || s.loadError!=s.data.error()) rerender();
        return;
    }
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
    s.layers.icons.clear();
    updateControlIcons();
    s.layers.tilesDirty=true;
    mapChanged();
}

void OEMCanvas::buildPage(d::Page& page) {
    auto& s = *state_;
    s.layers = {};
    s.routeAt.reset();
    s.layers.page = &page;
    s.hits.clear();
    s.panelRemoval.reset();
    s.loadError = s.data.error();
    s.displayedLinked=s.live.linked();
    s.displayedSharing=s.live.sharing();
    s.displayedAvailability=s.live.available();
    s.displayedPending=s.live.pending();
    s.displayedRecording=env().recordingMode;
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
    well.setAnimatable();
    // Composite the well, map, markers and place names through the shared
    // HUDCentreBackdrop ramp once. The interactive chrome stays outside.
    well.setPartRoot(true);
    well.setCentreBackdropMask(true);
    well.setMasksToBounds(true,d::centreBackdropRadius);
    d::setBackground(well,d::rgb(0x1f1f1f,.89));
    page.layer().add(well);
    if (!ready) {
        label(page,well,"oem.status",s.loadError?text("UPLINK FAILED","连接失败"):text("Loading","加载中"),
              d::type::ruleCounter(env().palette),{0,disc.height/2-8,disc.width,16},d::TextAlignment::center);
        s.intro.build(page,well,{},s.loadError?MapIntro::Outcome::failed:MapIntro::Outcome::loading,!s.active);
        s.syncLoader(now());
        return;
    }
    auto& picture=page.makeLayer("oem.picture");
    picture.setFrame(d::localBounds(well));
    picture.setAnimatable();
    well.add(picture);
    const auto host = [&](const char* id) {
        auto& layer = page.makeLayer(id);
        layer.setFrame({-disc.x,-disc.y,d::metric::boxWidth,d::metric::boxHeight});
        layer.setAnimatable();
        picture.add(layer);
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
    if (!s.threeD) {
        auto& route=page.makeLayer("oem.routes");
        route.setAnimatable();
        route.setFrame(disc);
        route.setPartRoot(true);
        host("oem.routeHost")->add(route);
        s.layers.routes=&route;
    }
    s.layers.markers = host("oem.markers");
    auto& pointsLayer=page.makeLayer("oem.points");
    pointsLayer.setFrame(disc);
    pointsLayer.setPartRoot(true);
    pointsLayer.setAnimatable();
    s.layers.markers->add(pointsLayer);
    s.layers.markerSurface=&pointsLayer;
    auto& ring=page.makeLayer("oem.hover");
    ring.setAnimatable();
    ring.setBounds({48,48});
    ring.setContent(d::bordered(ring.id(),d::localBounds(ring),{},d::rgb(0xf8f8f8),2,24));
    ring.setHidden(true);
    s.layers.hoverRing=&ring;
    host("oem.focus")->add(ring);
    auto& veil=page.makeLayer("oem.headerVeil");
    if (s.threeD && s.overview) {
        // The overview terrain already fades behind the header. Keep the
        // ordinary veil on the loading and failure backgrounds only.
        veil.setAnimatable();
        s.layers.overviewVeil=&veil;
    }
    picture.add(veil);
    s.layers.namesHost=host("oem.names");
    if (s.progress.names) {
        const auto placeName=[&](const std::string& id,const std::string& title,bool sub)->d::Layer& {
            auto& name = page.makeLayer(id);
            name.setAnimatable();
            // OEMLabel.Kind: site names are tracked and uppercase. Both
            // levels centre a single line or wrap onto two at OEM's width.
            const d::TextStyle style{sub?18.:15.,sub?d::FontWeight::bold:d::FontWeight::semibold,
                                     d::rgb(0xF5F0EB),1.15,sub?0.:.04,!sub};
            const double wrap=sub?153.6:140.8;
            const auto measured=env().text.width(title,style);
            const auto lines=measured>wrap?2.:1.;
            name.setBounds({measured>wrap?wrap:std::ceil(measured)+1,lines*style.size*style.lineHeight});
            for (bool shadow : {true,false}) {
                auto rect = d::localBounds(name);
                if (shadow) rect.y += 1.5;
                auto& line = label(page,name,id+(shadow?".shadow":".title"),title,
                    shadow ? style.colored(d::black(.85)) : style,rect,d::TextAlignment::center);
                d::editText(line,[](d::TextBlock& b) { b.maximumLines = 2; });
            }
            s.layers.namesHost->add(name);
            return name;
        };
        if (!s.threeD) {
            for (const auto& place:s.data.labels(s.region)) {
                const auto id="oem.name:"+std::to_string(s.layers.names.size());
                auto& name=placeName(id,place.text(env().language),place.sub);
                s.layers.names.push_back({place.plane,place.sub,&name});
                s.layers.hasSub |= place.sub;
            }
        } else if (s.model) {
            // Names are static for this page. Orbiting moves only their
            // anchors and the three chevrons that show a portal's bearing.
            for (const auto* info:s.model->shownNames(s.tier,env().language)) {
                if (s.layers.labels.size()>=96) break;
                const auto title=info->text(env().language);
                if (title.empty()) continue;
                const auto id="oem.annotation:"+std::to_string(s.layers.labels.size());
                auto& name=placeName(id,title,s.overview);
                name.setValue(d::Channel::opacity,0);
                d::Layer* arrow=nullptr;
                if (!s.overview && !info->target.empty()) {
                    arrow=&page.makeLayer(id+".bearing");
                    arrow->setAnimatable();
                    arrow->setBounds({24,12});
                    arrow->setPosition({name.bounds().width/2,-8});
                    for (int n=0;n<3;++n) {
                        auto& glyph=d::makeIcon(page.builder(),id+".arrow"+std::to_string(n),d::Icon::right,12,d::rgb(0xF5F0EB));
                        glyph.setOrigin({6.*n,0});
                        arrow->add(glyph);
                    }
                    name.add(*arrow);
                }
                s.layers.labels.push_back({&name,arrow,info->position,info->bearing,info->target});
            }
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
    constexpr auto gap=d::metric::rowGap;
    const auto left=panel.x+filter.preferredWidth()+gap;
    double right=d::metric::boxWidth-panel.x-gap;
    if ((s.displayedAvailability || s.displayedSharing) && !env().recordingMode) {
        auto& followButton=page.make<d::Button>("oem.follow",text("FOLLOW","跟随"),d::Icon::pin,
            s.following?d::Button::Kind::primary:d::Button::Kind::secondary,d::Button::Height::compact,true);
        right-=followButton.preferredWidth();
        followButton.place({right+gap,480});
        followButton.onActivate=[this] {
            if (!state_->live.sharing()) {
                state_->live.setSharing(true,*this);
                liveChanged();
            } else {
                follow(!state_->following);
                rerender();
            }
        };
        followButton.setEnabled(!s.live.pending());
        page.layer().add(followButton.layer()); page.add(followButton); page.stagger(followButton.layer());
        s.layers.chrome.push_back(followButton.layer().frame());
    } else if (!env().recordingMode) {
        const auto message=s.displayedLinked?text("No Endfield role on this account","此账号没有终末地角色"):
                                             text("Link an account","关联账号");
        d::Chip account(page.builder(),"oem.account",message,d::Chip::Variant::dark);
        auto& chip=account.layer();
        const auto size=chip.bounds();
        const double x=right+gap-size.width;
        const bool fits=x-gap-left>=credit.preferredWidth();
        if (fits) right=x-gap;
        chip.setOrigin({x,fits?480+(26-size.height)/2:452});
        page.layer().add(chip);
        page.stagger(chip);
        s.layers.chrome.push_back(chip.frame());
    }
    const auto width=credit.preferredWidth();
    const auto centered=std::round(centre.x-width/2);
    credit.place({centered>=left && centered+width<=right?centered:std::round((left+right-width)/2),480});
    credit.onActivate = [this] { if (state_->open) state_->open(website(env().language)); };
    credit.setEnabled(bool(s.open));
    page.layer().add(credit.layer()); page.add(credit); page.stagger(credit.layer());
    s.layers.chrome.push_back(credit.layer().frame());
    if (s.panelOpen) buildPanel(page);
    if (!s.card.empty()) {
        const auto& points = s.data.points(s.region);
        auto found = std::find_if(points.begin(),points.end(),[&](const auto& p) { return p.id==s.card; });
        if (found != points.end()) buildCard(page,std::size_t(found-points.begin()));
        else s.card.clear();
    }
    updateControlIcons();
    MapIntro::Targets intro;
    intro.picture=&picture;
    intro.view=s.threeD?s.modelKey:s.regionID;
    // Region tabs are the first stagger row and enter with the header.
    // Controls below the tabs follow the build's marks after a slow load.
    intro.controls=page.staggered().subspan(1);
    // Detailed 3D names share the terrain wipe (OEMSurface3D).
    // Only the flat map and OEMOverview3D fade their labels in later.
    intro.outlines={&areas};
    if (!s.threeD || s.overview) intro.outlines.push_back(s.layers.namesHost);
    if (s.layers.routes) intro.outlines.push_back(s.layers.routes->parent());
    intro.markers.push_back(s.layers.markers);
    if (s.layers.player) intro.markers.push_back(s.layers.player->parent());
    const auto outcome=s.threeD && s.modelFailed ? MapIntro::Outcome::failed :
                       s.threeD && !s.frame ? MapIntro::Outcome::loading : MapIntro::Outcome::loaded;
    s.intro.build(page,well,std::move(intro),outcome,!s.active && outcome==MapIntro::Outcome::loading);
    s.syncLoader(now());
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
        // Depth order matters only while a detailed tile and its fallback
        // overlap. Changing it in a single-level view rebuilds the disc.
        const bool mixed=std::any_of(images.begin(),images.end(),[&](const OEMTile& tile) {
            return tile.backing!=images.front().backing;
        });
        // Keep up to one perimeter row in the existing slots for a reverse
        // pan or zoom. Never grow the pool or pin decoded images to do it.
        constexpr unsigned maxHidden=8;
        unsigned hidden=0;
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
                if (entry.identity && ++hidden>maxHidden) {
                    tile.clearContent();
                    entry.identity=0;
                }
                continue;
            }
            const auto& image=images[slots[i]];
            entry.rect=image.rect;
            if (mixed) tile.setZPosition(image.backing?-1:0);
            if (entry.identity!=image.image.revision) {
                auto content=d::image(tile.id(),d::localBounds(tile),image.image,"resize");
                content["edgeAntialiasingMask"]=0;
                tile.setContent(std::move(content));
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
    if (s.layers.hovered && (s.press || s.holdUntil || s.following || s.spin || s.flight)) handlePointerMoved({});
    const auto& points = s.data.points(s.region);
    if (s.threeD && (!s.frame || s.overview)) {
        s.hits.clear();
        s.layers.markerSurface->setHidden(true);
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
        // A 2D zoom changes the grouping radius alone. Reuse the input
        // until a filter, region, release or active card invalidates it.
        auto& inputMarkers=s.markerInput;
        if (s.threeD || !s.groupLevel || s.groupedCard!=s.card) {
            s.groupedCard=s.card;
            std::unordered_map<std::string,std::uint32_t> kinds;
            inputMarkers.clear();
            inputMarkers.reserve(points.size());
            std::set<std::string> ends;
            if (!s.threeD && !s.card.empty()) {
                for (const auto& route:s.data.routes(s.region)) {
                    if (route.anchor==s.card && !route.target.empty()) ends.insert(route.target);
                    else if (route.target==s.card) ends.insert(route.anchor);
                }
            }
            for (const auto& point : points) {
                const bool extra=point.id==s.card || ends.contains(point.id);
                const bool stand=extra || s.progress.goals.contains(point.id);
                auto position=point.position;
                auto key=stand?'\x1e'+point.id:point.kind;
                if (s.threeD) {
                    const auto found=s.model->points.find(point.id);
                    if (found==s.model->points.end() || (s.tier && found->second.tier!=s.tier && !extra)) {
                        inputMarkers.push_back({position,0,0});
                        continue;
                    }
                    if (!stand) { key+='\x1f'; key+=std::to_string(found->second.tier); }
                    if (s.progress.stacks) {
                        const auto at=s.frame->camera.project(found->second.position);
                        position={at.x,-at.y};
                    }
                }
                const auto kind = kinds.try_emplace(key,std::uint32_t(kinds.size())).first->second;
                std::uint32_t flags = 0;
                if (!s.progress.hiddenTypes.contains(point.kind)) flags |= HUD_OEM_SHOWN;
                if (s.progress.collected.contains(point.id)) flags |= HUD_OEM_COLLECTED;
                if (s.data.bare(point.kind)) flags |= HUD_OEM_BARE;
                if (extra) flags |= HUD_OEM_EXTRA;
                inputMarkers.push_back({position,kind,flags});
            }
        }
        if (hud_oem_group(inputMarkers.data(),inputMarkers.size(),zoom,s.threeD?0.:s.current()->min_zoom,
                s.progress.stacks,s.progress.hidesCollected,&s.groups)==HUD_STATUS_OK && s.groups.len) {
            if (s.threeD) {
                s.anchors.reserve(s.groups.len);
                for (std::size_t i=0;i<s.groups.len;++i) {
                    const auto group=s.groups.groups[i];
                    OEMVec3 sum{};
                    for (std::size_t j=0;j<group.count;++j)
                        sum=sum+s.model->points.at(points[s.groups.members[group.start+j]].id).position;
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
        auto& mark=pool[slot];
        const auto i=mark.group;
        // Clip a partially visible sprite at the rim or a floor edge on
        // the GPU. The center must still be in sight for a click, as on Mac.
        mark.draw=distance2(at)<=(radius+markerReach)*(radius+markerReach);
        if (!mark.draw) return;
        if (!mark.symbol.bare) at.y-=16;
        mark.at=at;
        s.hits.push_back({i,mark.identity,at,mark.symbol.bare?25.:16.,slot});
    };
    // Within a bucket only projection and hit geometry change. An image
    // completion may replace icons but never requires repainting a badge.
    if (!refresh && !s.spread && !s.layers.spreadShown && !s.layers.icons.empty()) {
        for (std::size_t i=0;i<pool.size();++i) pose(i,position(pool[i].group));
        drawMarkers();
        return;
    }
    s.layers.spreadShown=s.spread.has_value();
    std::vector<State::Hit> rows;
    rows.reserve(covered.size());
    for (const auto i:covered) {
        const auto group=s.groups.groups[i];
        if (group.count && s.spread!=i) rows.push_back({i,s.groups.members[group.start],position(i),0});
    }
    // Reestablish Mac paint order after each split or merge, not just on
    // entry. Reusing the previous texture slots must not change stacking.
    for (auto& hit:rows) {
        const auto& point=points[hit.index];
        const auto group=s.groups.groups[hit.group];
        const auto* first=s.groups.members+group.start;
        const bool collected=!s.progress.collected.empty() &&
            std::all_of(first,first+group.count,[&](auto i){return s.progress.collected.contains(points[i].id);});
        hit.paintOrder=point.id==s.card?4u:s.progress.goals.contains(point.id)?3u:
                       collected?0u:group.count>1?2u:1u;
    }
    const auto eye=s.threeD?s.frame->camera.basis().eye:OEMVec3{};
    std::stable_sort(rows.begin(),rows.end(),[&](const auto& a,const auto& b){
        if (a.paintOrder!=b.paintOrder) return a.paintOrder<b.paintOrder;
        if (s.threeD) return dot(s.anchors[a.group],eye)<dot(s.anchors[b.group],eye);
        return a.at.y<b.at.y;
    });
    if (s.spread && *s.spread<total) {
        const auto group=s.groups.groups[*s.spread];
        const auto at=position(*s.spread);
        constexpr double turn=2*std::numbers::pi;
        // OEMPointsPainter.ringOffsets starts at twelve o'clock, preserving
        // a full marker width and a standard row gap between neighbours.
        const double width=(s.data.bare(points[s.groups.members[group.start]].kind)?50:36)+d::metric::rowGap;
        auto capacity=std::min<std::size_t>(group.count,8);
        double reach=std::max(width,width/(2*std::sin(std::numbers::pi/double(std::max<std::size_t>(capacity,2)))));
        for (std::size_t start=0;start<group.count && start<visibleLimit;) {
            const auto n=std::min(group.count-start,capacity);
            for (std::size_t j=0;j<n;++j) {
                const double angle=turn*(double(j)/double(n)-.25);
                rows.push_back({*s.spread,s.groups.members[group.start+start+j],
                                {at.x+reach*std::cos(angle),at.y+reach*std::sin(angle)},0});
            }
            start+=n;
            reach+=width;
            capacity=std::size_t(turn*reach/width);
        }
    }
    const auto density=d::layerContentsScale(env().text.boxScale,env().text.magnification);
    s.art.prepare(env().palette.yellow(),density);
    // Hold immutable images only for types in this working set. A change of
    // floor or region cannot leave hidden slots pinning evicted cache entries.
    const auto hovered=s.layers.hovered ? pool[*s.layers.hovered].identity : vacant;
    s.layers.hovered.reset();
    pool.clear();
    pool.reserve(rows.size());
    s.layers.icons.clear();
    for (const auto& hit:rows) {
        const auto& point=points[hit.index];
        const auto group=s.groups.groups[hit.group];
        const auto count=s.spread==hit.group?1:group.count;
        auto& mark=pool.emplace_back();
        mark.identity=hit.index;
        mark.group=hit.group;
        mark.count=count;
        mark.selected=point.id==s.card;
        auto& symbol=mark.symbol;
        symbol.bare=s.data.bare(point.kind);
        symbol.goal=count==1 && s.progress.goals.contains(point.id);
        const int tier=s.threeD?s.model->points.at(point.id).tier:0;
        symbol.grey=s.threeD?tier!=s.tier:true;
        std::size_t checked=0;
        for (std::size_t n=0;n<count;++n) {
            const auto& member=count==1?point:points[s.groups.members[group.start+n]];
            if (!s.threeD && (member.floor.empty() || member.floor==s.floorID)) symbol.grey=false;
            if (s.progress.collected.contains(member.id)) ++checked;
        }
        symbol.collected=checked==count;
        symbol.progress=count>1?float(checked)/float(count):0;
        auto [asset,inserted]=s.layers.icons.try_emplace(point.kind);
        if (inserted) {
            const auto image=[&](bool sub)->OEMMarkerFrame::Icon {
                const auto source=s.data.icon(point.kind,sub);
                return source?s.data.images().acquire(source->key,source->revision):nullptr;
            };
            asset->second={image(false),image(true)};
        }
        symbol.icon=asset->second.icon;
        symbol.sub=asset->second.sub;
        if (!symbol.bare) symbol.plate=s.art.plate(symbol.collected,symbol.goal,bool(symbol.sub));
        const auto stamp=s.art.badge(count,symbol.bare,s.threeD?floorName(tier):point.floor,env().text);
        symbol.badge=stamp.image;
        symbol.badgeOrigin=stamp.origin;
        if (hovered==hit.index) s.layers.hovered=pool.size()-1;
        pose(pool.size()-1,hit.at);
    }
    if (hovered!=vacant && !s.layers.hovered) s.layers.hoverRing->setHidden(true);
    drawMarkers();
}

void OEMCanvas::drawMarkers() {
    auto& s=*state_;
    if (s.threeD && (!s.frame || s.overview)) return;
    auto& layer=s.threeD?*s.layers.scene:*s.layers.markerSurface;
    auto frame=std::make_shared<OEMMarkerFrame>();
    frame->accent=s.art.accent;
    frame->visible.reserve(s.hits.size());
    const auto append=[&](const State::Mark& mark,double lift) {
        if (!mark.draw) return;
        auto& sprite=frame->visible.emplace_back();
        sprite.center={mark.at.x,mark.at.y-lift};
        sprite.symbol=mark.symbol;
        if (s.threeD && s.spread!=mark.group) sprite.anchor=s.anchors[mark.group];
    };
    const auto& marks=s.layers.marks;
    for (std::size_t i=0;i<marks.size();++i) if (s.layers.hovered!=i) append(marks[i],0);
    if (s.layers.hovered) {
        const auto& mark=marks[*s.layers.hovered];
        append(mark,mark.lift());
    }
    auto& images=s.data.images();
    const auto key=s.threeD?modelImage:markerImage;
    const auto binding=images.mapBinding(key);
    if (s.threeD) {
        // OEMRenderer3D renders geometry and markers in a single pass.
        auto scene=std::make_shared<OEMFrame3D>(*s.frame);
        scene->markers=std::move(frame);
        images.publishMap(key,++s.revision,sceneSide(s.art.density),std::move(scene));
    } else {
        layer.setHidden(frame->visible.empty());
        if (frame->visible.empty()) return;
        const auto side=std::min(images.limits().dimension,unsigned(std::ceil(disc.width*s.art.density)));
        images.publishMap(key,++s.revision,side,std::move(frame));
    }
    const auto current=images.mapBinding(key);
    if (!layer.content() || binding!=current) layer.setContent(d::image(layer.id(),d::localBounds(layer),
        {d::ImageSource::Kind::memory,std::string(key),{},current},"resize"));
}

// The line geometry and map binding are immutable over a draw-in. A route
// tick only submits the new camera and time, never relayouts the map.
void OEMCanvas::updateRoutes() {
    auto& s=*state_;
    auto& layers=s.layers;
    s.routeAt.reset();
    if (!layers.routes) {
        if (s.routes) { s.routes.reset(); s.data.images().retire(routeImage); }
        return;
    }
    auto& host=*layers.routes;
    const auto& points=s.data.points(s.region);
    std::array<std::string,2> ids{s.card,{}};
    if (layers.hovered) {
        const auto& mark=layers.marks[*layers.hovered];
        if (mark.count==1 && mark.identity<points.size()) ids[1]=points[mark.identity].id;
    }
    if (ids[0].empty() && ids[1].empty()) {
        s.routes.reset();
        host.setHidden(true);
        return;
    }
    if (!s.routes || s.routes->points!=ids) {
        auto plan=std::make_shared<OEMRoutePlan>(s.data.routes(s.region),ids,std::exp2(double(s.current()->native_zoom)));
        const auto previous=s.routeStart;
        for (unsigned i=0;i<2;++i) {
            s.routeStart[i]=now();
            s.routeCollected[i]=s.progress.collected.contains(ids[i]);
            // Opening the card for a hovered route carries its motion on.
            if (s.routes) for (unsigned j=0;j<2;++j)
                if (s.routes->points[j]==ids[i] && s.routes->duration[j]>0) s.routeStart[i]=previous[j];
        }
        s.routes=std::move(plan);
    }
    // A retained card may outlive a pan past its trail. Stop the ambient
    // band entirely until the camera intersects the route again.
    const auto& bounds=s.routes->bounds;
    const auto center=s.camera().center;
    const auto nearest=s.screen({std::clamp(center.x,bounds.x,bounds.x+bounds.width),
                                 std::clamp(center.y,bounds.y,bounds.y+bounds.height)});
    const auto reach=d::centreBackdropRadius+(s.routes->bubbles?24:6);
    const bool visible=!s.routes->pieces.empty() && distance2(nearest)<=reach*reach;
    host.setHidden(!visible);
    if (visible) drawRoutes(now());
}

void OEMCanvas::drawRoutes(double time) {
    auto& s=*state_;
    s.routeAt.reset();
    if (!s.routes || !s.layers.routes || s.layers.routes->hidden() || !s.active || s.routes->pieces.empty()) return;
    const auto& plan=*s.routes;
    auto pass=std::make_shared<OEMRouteFrame>();
    pass->plan=s.routes;
    pass->accent=env().palette.yellow();
    pass->center=s.camera().center;
    pass->scale=s.scale();
    pass->bands=plan.bands && !env().reduceMotion && !(s.lowPower && s.lowPower());
    bool drawing=false;
    for (unsigned i=0;i<2;++i) {
        if (plan.points[i].empty()) continue;
        const bool collected=s.progress.collected.contains(plan.points[i]);
        if (!collected && s.routeCollected[i]) s.routeStart[i]=time;
        s.routeCollected[i]=collected;
        auto elapsed=std::max(0.,time-s.routeStart[i]);
        if (collected || env().reduceMotion) {
            elapsed=std::max(elapsed,plan.duration[i]+.001);
            s.routeStart[i]=time-elapsed;
        }
        pass->elapsed[i]=elapsed;
        drawing|=elapsed<plan.duration[i];
    }
    if (plan.bubbles) {
        if (const auto image=s.data.icon("@unlock"))
            pass->bubble=s.data.images().acquire(image->key,image->revision);
    }
    auto& images=s.data.images();
    images.publishMap(routeImage,++s.revision,unsigned(disc.width),pass);
    auto& host=*s.layers.routes;
    if (!host.content()) host.setContent(d::image(host.id(),d::localBounds(host),
        {d::ImageSource::Kind::memory,std::string(routeImage),{},images.mapBinding(routeImage)},"resize"));
    if (drawing || pass->bands) s.routeAt=time+s.frameInterval();
}

void OEMCanvas::mapChanged() {
    if (!state_->layers.tiles || !state_->current()) return;
    auto& s=*state_;
    if (s.threeD) {
        updateMarkers();
        displayModel();
    } else {
        drawTiles();
        if (s.fadeMap && !env().reduceMotion && !s.layers.tilesShown.empty()) {
            s.layers.tiles->setValue(d::Channel::opacity,0);
            d::motion::animate(*s.layers.tiles,d::Channel::opacity,1,switchFade,clock());
        }
        if (!s.layers.tilesShown.empty()) s.fadeMap=false;
        updateMarkers();
    }
    updateRoutes();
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
    s.markedArea=area.id;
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
        // Keep the area strip's artwork while the filter covers it, with
        // no pointer, wheel or accessibility targets beneath the panel.
        const bool hidden=s.panelOpen && id=="oem.area";
        if (!hidden) s.layers.chrome.push_back(frame);
        auto& scroll = page.scrollArea(id+".scroll",frame);
        scroll.layer().setHidden(hidden);
        auto& control = page.make<d::SegmentedControl>(id,name,std::move(items),selected,
            double(spoken.size())*(frame.width+gap)-gap,false,spoken,true);
        control.layer().setFrame({0,0,frame.width,height});
        auto buttons = control.segments();
        for (std::size_t i=0; i<buttons.size(); ++i) {
            auto& row=buttons[i]->layer();
            row.setOrigin({0,double(i)*pitch});
            row.setPartRoot(true);
        }
        control.onReselect = onSelect;
        control.onChange = std::move(onSelect);
        scroll.content().add(control.layer());
        if (!hidden) page.add(buttons);
        scroll.setContentHeight(height);
        page.restoreOffset(scroll);
        if (selected>=0 && selected*pitch<scroll.offset()) scroll.setOffset(selected*pitch);
        if (selected>=0 && selected*pitch+30>scroll.offset()+frame.height) scroll.setOffset(selected*pitch+30-frame.height);
        if (hidden) scroll.layer().setAnimatable();
        else page.stagger(scroll.layer());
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
    std::vector<std::string> shortNames,names;
    int choice=-1;
    for (const auto& area : s.data.areas(s.region)) {
        if (area.id==s.markedArea) choice=int(names.size());
        auto name = s.data.areaName(s.region,area.id,env().language);
        shortNames.push_back(s.data.areaName(s.region,area.id,env().language,true));
        names.push_back(std::move(name));
    }
    strip("oem.area",text("Areas","区域"),4,std::move(shortNames),std::move(names),choice,
        [this](int i) { jumpTo(std::size_t(i)); });
}

void OEMCanvas::togglePanel() {
    auto& state = *state_;
    state.panelOpen = !state.panelOpen;
    state.slideIn = state.panelOpen;
    if (state.panelOpen) {
        state.spread.reset();
        if (!state.card.empty()) {
            state.card.clear();
            state.groupLevel.reset();
        }
    }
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
    body.setGroupsParts(true); // One composite for the sliding plate and its rows.
    s.layers.panel = &body;
    s.layers.chrome.push_back(panel);
    const bool entering=s.slideIn && !env().reduceMotion;
    if (entering) {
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
        if (key=="launch") return s.data.kindName("boing_mushroom",env().language);
        if (key=="jumpMachine") return s.data.kindName("bounce_device",env().language);
        if (key=="zipline") return s.data.kindName("zipline_pylon",env().language);
        if (key=="lift") return text("Lift","电梯");
        if (key=="waterLift") return text("Lift platforms","升降台");
        if (key=="bridge") return text("Bridge","桥梁");
        if (key=="rainbowBridge") return text("Hyphal Rainbow Bridge","菌丝彩虹桥");
        if (key=="mechanismPaths") return text("Mechanism paths","机关轨迹");
        return s.data.kindName(key,env().language);
    };
    // OEMFilterPanel lays out the region's types in the released order.
    // An eye affects its entire category across all regions. The 3D card
    // is always expanded and its Overview view is independent of its eye.
    constexpr double headerHeight=36,cellHeight=48;
    struct Section {
        std::string key,title;
        d::Icon icon;
        std::vector<std::string> all,local;
        bool open;
        double height() const {
            return 36+(open?double((local.size()+2)/3)*(48+d::metric::rowGap):0.);
        }
    };
    std::vector<Section> sections;
    if (!layers.empty()) {
        auto items=layers;
        std::erase(items,"overview");
        sections.push_back({"layer3d",text("3D Map","3D 地图"),d::Icon::oemLayerPreview,std::move(items),std::move(layers),true});
    }
    auto groups=s.data.categories(env().language);
    std::stable_sort(groups.begin(),groups.end(),[](const auto& a,const auto& b){
        return categoryStyle(a.id)<categoryStyle(b.id);
    });
    for (auto& group:groups) {
        std::vector<std::string> local;
        for (const auto& key:group.kinds) if (kinds.contains(key)) local.push_back(key);
        if (local.empty()) continue;
        const auto found=categoryStyle(group.id);
        sections.push_back({group.id,group.title,found==std::end(categories)?d::Icon::filter:found->icon,
                            std::move(group.kinds),std::move(local),s.progress.openSections.contains(group.id)});
    }
    double height=0;
    for (const auto& item:sections) height+=item.height()+gap;
    area.setContentHeight(std::max(0.,height-gap));
    const auto& palette=env().palette;
    const double cardWidth=area.contentWidth(),cellWidth=(cardWidth-4*gap)/3;
    // Consume the prior page's presentation values once. Subsequent
    // rebuilds must not replay a toggle or retain pointers to the old page.
    auto motion=std::move(s.sectionMotion);
    s.sectionMotion={};
    std::vector<d::Layer*> cards;
    double y=0;
    std::optional<d::Rect> reveal;
    for (const auto& section:sections) {
        const auto& key=section.key;
        const auto id="oem.filter.section."+key;
        const bool layer=key=="layer3d";
        const auto visible=[&](const std::string& item) {
            if (!layer) return !s.progress.hiddenTypes.contains(item);
            if (item=="overview") return s.overview;
            if (item=="landmarks") return !s.progress.hidesLandmarks;
            return !s.progress.hiddenLinks.contains(item);
        };
        auto& card=page.makeLayer(id+".card");
        card.setFrame({0,y,cardWidth,section.height()});
        card.setPartRoot(true);
        card.setAnimatable();
        auto& backing=page.makeLayer(id+".plate");
        backing.setAnimatable();
        backing.setAnchorPoint({0,0});
        backing.setFrame(d::localBounds(card));
        backing.setContent(d::bordered(backing.id(),d::localBounds(backing),palette.token(d::ThemeToken::control),
                                       palette.token(d::ThemeToken::ringField)));
        card.add(backing);
        area.content().add(card);
        const bool toggled=key==motion.key;
        const bool closing=toggled && !section.open && !motion.shown.empty();
        if (toggled && section.open) reveal=d::Rect{0,y,cardWidth,headerHeight+cellHeight+gap};
        if (entering) cards.push_back(&card);
        auto& header=page.make<FilterControl>(id,section.title,d::Size{cardWidth,headerHeight},section.open,true);
        add(page,card,header,{0,0});
        auto& view=s.layers.sections[key];
        view={&card,&backing,header.caret(),{}};
        if (const auto was=motion.shown.find(key);was!=motion.shown.end()) {
            const auto& sample=was->second;
            card.setValue(d::Channel::translateY,sample.y-y);
            backing.setValue(d::Channel::scaleY,sample.height/section.height());
            view.caret->setValue(d::Channel::rotation,sample.angle);
            d::motion::animate(card,d::Channel::translateY,0,d::duration::listSlide,clock(),d::easing::listSlide);
            d::motion::animate(backing,d::Channel::scaleY,1,d::duration::listSlide,clock(),d::easing::listSlide);
            d::Dropdown::renderCaret(*view.caret,section.open,false,clock());
        }
        y+=section.height()+gap;
        auto titleStyle=d::type::tab(palette);
        titleStyle.uppercase=true;
        auto& glyph=d::makeIcon(page.builder(),id+".glyph",section.icon,16,titleStyle.color);
        glyph.setPosition({28,headerHeight/2});
        header.layer().add(glyph);
        if (!layer) header.onActivate=[this,key,&area] {
            auto& state=*state_;
            auto& transition=state.sectionMotion;
            transition.key=key;
            if (!env().reduceMotion) {
                const auto time=now();
                transition.offset=area.offset()-area.content().presented(d::Channel::translateY,time);
                for (const auto& [name,entry]:state.layers.sections) {
                    transition.shown[name]={entry.card->frame().y+entry.card->presented(d::Channel::translateY,time),
                                            entry.plate->bounds().height*entry.plate->presented(d::Channel::scaleY,time),
                                            entry.caret->presented(d::Channel::rotation,time)};
                    if (name==key) for (auto* cell:entry.cells)
                        transition.opacity.push_back(cell->presented(d::Channel::opacity,time));
                }
            }
            auto& open=state.progress.openSections;
            if (!open.erase(key)) open.insert(key);
            scheduleSave();
            rerender();
        };
        const double eyeX=cardWidth-panelInset*2-9-30;
        std::size_t shown=0,items=0;
        for (const auto& item:section.local) {
            if (layer && item=="overview") continue;
            ++items;
            if (visible(item)) ++shown;
        }
        const bool all=shown && shown==items;
        auto& eye=page.make<d::IconButton>(id+".all",section.title,shown?d::Icon::eye:d::Icon::eyeoff,
                                         all?d::IconButton::Style::on:d::IconButton::Style::dark);
        eye.setOn(all);
        eye.setEnabled(!s.progress.readOnly);
        if (items) eye.onActivate=[this,keys=section.all,layer,all] { setFilters(keys,layer,!all); };
        add(page,card,eye,{eyeX,3});
        constexpr double textX=52;
        double titleWidth=eyeX-gap-textX;
        if (key=="archives") {
            auto& hub=page.make<d::Button>("oem.filter.intel",text("OEM Intel Hub","收集专题"),
                                           d::Icon::ext,d::Button::Kind::secondary,d::Button::Height::compact);
            titleWidth=std::max(0.,std::min(titleWidth-hub.preferredWidth()-gap,env().text.width(section.title,titleStyle)));
            hub.place({textX+titleWidth+gap,3});
            hub.onActivate=[this] {
                if (state_->open) state_->open(env().language==core::Language::simplifiedChinese?
                    "https://opendfieldmap.cn/intel/":"https://oem.re/intel");
            };
            card.add(hub.layer());
            page.add(hub);
        }
        label(page,header.layer(),id+".title",section.title,titleStyle,
              {textX,(headerHeight-titleStyle.size)/2,titleWidth,titleStyle.size});
        if (!section.open && !closing) continue;
        for (std::size_t i=0;i<section.local.size();++i) {
            const auto& item=section.local[i];
            const auto cellID=(layer?"oem.layer:":"oem.kind:")+item;
            const auto name=layer?layerTitle(item):s.data.kindName(item,env().language);
            const auto count=layer?Counts{}:kinds.at(item);
            const bool on=visible(item),complete=count.total && count.done==count.total;
            const auto digits=std::to_string(count.done)+"/"+std::to_string(count.total);
            auto& cell=page.make<FilterControl>(cellID,layer?name:name+" "+digits,d::Size{cellWidth,cellHeight},on,false);
            auto& host=cell.layer();
            // Expanding a section keeps its header and eye artwork resident.
            // Cells beyond the scroll window can wait until they approach it.
            host.setPartRoot(true);
            view.cells.push_back(&host);
            const d::Point origin{gap+double(i%3)*(cellWidth+gap),headerHeight+double(i/3)*(cellHeight+gap)};
            if (closing) {
                // Keep the outgoing picture, never its action or hit target.
                cell.setEnabled(false);
                host.setOrigin(origin);
                card.add(host);
                if (i<motion.opacity.size()) host.setValue(d::Channel::opacity,motion.opacity[i]);
                d::motion::animate(host,d::Channel::opacity,0,d::duration::leave,clock(),d::easing::ease);
            } else {
                add(page,card,cell,origin);
                cell.setEnabled(!s.progress.readOnly);
                cell.onActivate=[this,item,layer,on] { setFilters({item},layer,!on); };
            }
            if (on) {
                if (count.done) {
                    auto& progress=page.makeLayer(cellID+".progress");
                    progress.setFrame({0,0,cellWidth*double(count.done)/double(count.total),cellHeight});
                    d::setBackground(progress,d::withAlpha(complete?d::fixed::orange:palette.yellow(),complete?.7:.5));
                    host.add(progress);
                }
                auto& bar=page.makeLayer(cellID+".bar");
                bar.setFrame({0,0,3,cellHeight});
                d::setBackground(bar,complete?palette.yellow():palette.token(d::ThemeToken::textOnDark));
                host.add(bar);
            }
            auto& picture=page.makeLayer(cellID+".icon");
            picture.setFrame({4,6,36,36});
            if (palette.isLight()) {
                auto& well=page.makeLayer(cellID+".well");
                well.setFrame({4,6,36,36});
                d::setBackground(well,d::rgb(0x1f1f1f,.89));
                host.add(well);
            }
            host.add(picture);
            if (layer) layerSwatch(page,picture,item);
            else s.layers.controlIcons.emplace_back(item,&picture);
            const auto digitsStyle=d::type::readout().colored(complete?palette.foreground(1):palette.token(d::ThemeToken::caption));
            const auto w=cellWidth-50;
            const double nameHeight=style.size*(layer && env().text.width(name,style)>w?2:1);
            const double nameY=(cellHeight-nameHeight-(layer?0:4+digitsStyle.size))/2;
            auto& nameLine=label(page,host,cellID+".name",name,style,{46,nameY,w,nameHeight});
            if (layer) d::editText(nameLine,[](d::TextBlock& block){block.maximumLines=2;});
            else label(page,host,cellID+".count",digits,digitsStyle,{46,nameY+nameHeight+4,w,digitsStyle.size});
        }
        if (closing) {
            d::motion::after(card,now()+d::duration::leave,clock(),[outgoing=view.cells] {
                for (auto* cell:outgoing) cell->removeFromParent();
            });
        } else if (toggled && !env().reduceMotion) d::motion::stagger(view.cells,{},clock());
    }
    page.restoreOffset(area);
    if (reveal) area.reveal(*reveal);
    if (!motion.shown.empty()) {
        const auto offset=area.offset();
        area.setOffset(motion.offset);
        const auto correction=area.offset()-motion.offset;
        area.setOffset(offset,true);
        // A shorter list may have clamped the former scroll position.
        if (std::abs(correction)>.01) {
            const std::array<double,2> from{offset-motion.offset,0},times{0,1};
            d::motion::keyframes(area.content(),d::Channel::translateY,from,times,d::ScrollArea::glide,
                                 clock(),d::easing::standard,1,true);
        }
    }
    if (entering) {
        const auto clip=area.viewport(area.offset());
        std::erase_if(cards,[&](const auto* layer){
            const auto rect=layer->frame();
            return rect.y>=clip.y+clip.height || rect.y+rect.height<=clip.y;
        });
        d::motion::stagger(cards,{},clock());
    }
}

void OEMCanvas::updateControlIcons() {
    for (const auto& [key,picture]:state_->layers.controlIcons) {
        const auto image=state_->data.icon(key);
        if (image) picture->setContent(d::image(picture->id(),d::localBounds(*picture),*image));
        else picture->clearContent();
    }
}

void OEMCanvas::setFilters(const std::vector<std::string>& keys,bool layer,bool visible) {
    auto& state=*state_;
    for (const auto& key:keys) {
        if (layer && key=="overview") {
            follow(false);
            if (!visible) state.progress.overviews.erase(state.regionID);
            else state.progress.overviews.insert(state.regionID);
            state.card.clear();
        } else if (layer && key=="landmarks") {
            state.progress.hidesLandmarks=!visible;
        } else {
            auto& hidden=layer?state.progress.hiddenLinks:state.progress.hiddenTypes;
            if (visible) hidden.erase(key);
            else hidden.insert(key);
        }
    }
    if (layer) requestFrame();
    changeFilters();
}

void OEMCanvas::changeFilters() {
    state_->groupLevel.reset();
    scheduleSave();
    rerender();
}

std::string OEMCanvas::pointStatus(const std::string& id) const {
    if (state_->progress.collected.contains(id)) return text("Collected","已收集");
    if (state_->progress.goals.contains(id)) return text("Next goal","下一个目标");
    return text("Not collected","未收集");
}

// Keep one card with its page. Moving to a different point or changing
// collection state does not invalidate the map, its clip, or its strips.
void OEMCanvas::buildCard(d::Page& page,std::size_t index) {
    auto& s=*state_;
    const auto& point=s.data.points(s.region)[index];
    auto& view=s.layers.card;
    view.index=index;
    auto at=s.screen(point.plane);
    auto floor=point.floor.empty()?s.floorID:point.floor;
    if (s.model && s.frame) {
        if (auto it=s.model->points.find(point.id);it!=s.model->points.end()) {
            at=s.frame->camera.project(it->second.position);
            floor=floorName(it->second.tier);
        }
    }
    const auto& palette=env().palette;
    const auto titleStyle=d::type::toastTitle(palette);
    const auto caption=palette.token(d::ThemeToken::caption);
    const auto detail=d::type::labelCJK(palette).colored(caption);
    const bool done=s.progress.collected.contains(point.id);
    const bool goal=s.progress.goals.contains(point.id);
    std::string category;
    const auto name=s.data.kindName(point.kind,env().language,&category);
    const auto area=s.data.areaName(s.region,point.area,env().language);
    constexpr double inset=12,width=232,side=36,left=2*inset+side,lineWidth=width-left-inset;
    constexpr double gap=d::metric::rowGap/2;
    const bool wraps=env().text.width(name,titleStyle)*.8>lineWidth;
    const double titleHeight=titleStyle.size*titleStyle.lineHeight*(wraps?2:1);
    double top=inset+2+titleHeight+d::metric::rowGap;
    const double bottom=top+(area.empty()?4:5)*(detail.size+gap)-gap;
    if (!view.open) {
        view.open=&page.make<d::Button>("oem.card.open",text("Open in OEM","在 OEM 中打开"),d::Icon::ext,
                                       d::Button::Kind::secondary,d::Button::Height::compact);
        view.open->onActivate=[this] {
            const auto link=pointURL(state_->card,env().language);
            if (state_->open && !link.empty()) state_->open(link);
        };
    }
    auto& open=*view.open;
    open.setEnabled(s.open && !pointURL(point.id,env().language).empty());
    open.place({inset,std::max(inset+side,bottom)+inset},width-2*inset);
    const d::Rect bounds{at.x<centre.x?306.:52.,132,width,open.layer().frame().y+open.layer().bounds().height+inset};

    if (!view.body) {
        view.body=&plate(page,page.layer(),"oem.card",bounds,palette,d::ThemeToken::ringField);
        view.body->setPartRoot(true);
        auto& box=page.makeLayer("oem.card.collected");
        box.setFrame({inset,inset,side,side});
        view.body->add(box);
        view.tick=&page.builder().controls.make<d::Control>(env(),"oem.card.collected",text("Collected","已收集"),box);
        view.tick->setTarget(d::localBounds(box));
        view.tick->setEnabled(!s.progress.readOnly);
        if (!view.tick->enabled()) box.setValue(d::Channel::opacity,d::fixed::disabledOpacity);
        view.tick->onActivate=[this] {activatePoint(state_->layers.card.index,true);};
        constexpr d::Rect inner{4,4,side-8,side-8};
        if (palette.isLight()) {
            auto& well=page.makeLayer("oem.tick.well");
            well.setFrame(inner);
            d::setBackground(well,d::rgb(0x1f1f1f,.89));
            box.add(well);
        }
        view.check=&d::makeIcon(page.builder(),"oem.tick.check",d::Icon::check,inner.width,d::white(1));
        view.check->setPosition({side/2,side/2});
        view.check->setAnimatable();
        box.add(*view.check);
        view.picture=&page.makeLayer("oem.tick.icon");
        view.picture->setFrame(inner);
        view.picture->setValue(d::Channel::opacity,.8);
        box.add(*view.picture);
        view.brackets=&page.makeLayer("oem.tick.brackets");
        view.brackets->setFrame(d::localBounds(box));
        d::PathBuilder corners;
        for (auto c:{d::topLeft,d::topRight,d::bottomLeft,d::bottomRight})
            corners.append(d::cornerMark(d::localBounds(box),8,1.5,c));
        d::setTintedPath(*view.brackets,corners,done?palette.accentInk():caption);
        box.add(*view.brackets);
    } else {
        std::erase(s.layers.chrome,view.body->frame());
        view.body->setFrame(bounds);
        d::setBorder(*view.body,palette.token(d::ThemeToken::panel),palette.token(d::ThemeToken::ringField));
    }
    s.layers.chrome.push_back(bounds);
    std::erase_if(s.layers.controlIcons,[&](const auto& item){return item.second==view.picture;});
    s.layers.controlIcons.emplace_back(point.kind,view.picture);

    // OEMPointTick keeps the artwork visible. Only the check changes sides
    // of the artwork, and the existing HUD tick and brackets animate together.
    const auto duration=view.routed && !s.enteringCard?d::duration::hover:0;
    view.check->setTint(done?palette.yellow():caption);
    view.check->setZPosition(done?1:0);
    d::motion::animateTint(*view.brackets,done?palette.accentInk():caption,duration,clock(),d::easing::ease);
    for (auto channel:{d::Channel::scaleX,d::Channel::scaleY})
        d::motion::animate(*view.check,channel,done?.8:1.,duration,clock(),d::easing::ease);

    auto& card=*view.body;
    const auto line=[&](d::Layer*& layer,std::string_view id,std::string value,d::TextStyle style,
                        d::Rect row,double minScale=1,int lines=1) {
        if (!layer) {
            layer=&page.makeLayer(id);
            card.add(*layer);
        }
        d::TextBlock block(std::move(value),style);
        block.setLineFrame(row);
        block.minimumScale=minScale;
        block.maximumLines=lines;
        layer->setText(std::move(block));
    };
    const auto next=[&] {
        const d::Rect row{left,top,lineWidth,detail.size};
        top+=detail.size+gap;
        return row;
    };
    line(view.title,"oem.card.title",name,titleStyle,{left,inset+2,lineWidth,titleHeight},wraps?1:.8,wraps?2:1);
    if (!category.empty()) category+=" / ";
    line(view.detail,"oem.card.detail",category+text("Floor {0}","楼层 {0}",std::array<std::string_view,1>{floor}),detail,next());
    if (!area.empty()) line(view.area,"oem.card.area",area,detail,next());
    if (view.area) view.area->setHidden(area.empty());
    const auto status=pointStatus(point.id);
    line(view.status,"oem.card.status.text",status,goal?detail.colored(palette.accentInk()):detail,next());
    if (!view.readout) view.readout=&page.builder().controls.make<d::Readout>(env(),"oem.card.status",name,status,*view.status);
    else { view.readout->label=name; view.readout->value=status; }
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
    const auto count=[&](d::Layer*& layer,std::string_view id,std::string_view en,std::string_view zh,
                         std::size_t value,std::size_t available) {
        const auto current=std::to_string(value),maximum=std::to_string(available);
        line(layer,id,text(en,zh,std::array<std::string_view,2>{current,maximum}),detail,next(),.8);
    };
    count(view.regionCount,"oem.card.region.count","Region {0}/{1}","主区域 {0}/{1}",n,total);
    count(view.areaCount,"oem.card.area.count","Area {0}/{1}","子区域 {0}/{1}",local,areaTotal);
    if (!open.layer().parent()) card.add(open.layer());
    if (!view.routed) {
        page.add(*view.tick);
        page.add(*view.readout);
        page.add(open);
        view.routed=true;
    }
    if (s.enteringCard) {
        card.setValue(d::Channel::opacity,1);
        card.setValue(d::Channel::translateX,0);
        d::motion::enter(card,{(at.x<centre.x?12.:-12.)*demoScale,0},clock(),.4);
    }
    s.enteringCard=false;
}

// Mac removes the card's controls immediately and folds only its artwork.
// Do not rebuild the map or its strips for this gesture.
void OEMCanvas::closeCard() {
    auto& s=*state_;
    auto& view=s.layers.card;
    if (!view.routed || !s.layers.page) return;
    auto* card=view.body;
    view.routed=false;
    for (auto* control:std::array<d::Control*,3>{view.tick,view.readout,view.open}) {
        control->clearInteractionState();
        s.layers.page->remove(*control);
    }
    refreshRouter();
    std::erase(s.layers.chrome,card->frame());
    std::erase_if(s.layers.controlIcons,[&](const auto& item){return item.second==view.picture;});
    s.card.clear();
    s.groupLevel.reset();
    updateMarkers();
    updateRoutes();
    constexpr double duration=.32;
    const double shift=(card->frame().x<centre.x?-26.:26.)*demoScale;
    const auto alpha=card->presented(d::Channel::opacity,now());
    const auto x=card->presented(d::Channel::translateX,now());
    card->removeMotion(d::MotionSlot::enter);
    card->setValue(d::Channel::opacity,alpha);
    card->setValue(d::Channel::translateX,x);
    d::motion::animate(*card,d::Channel::opacity,0,duration,clock());
    d::motion::animate(*card,d::Channel::translateX,shift,duration,clock());
}

void OEMCanvas::activatePoint(std::size_t index,bool tick) {
    auto& s=*state_;
    const auto& points=s.data.points(s.region);
    if (index>=points.size()) return;
    const auto& point=points[index];
    auto& p=s.progress;
    s.enteringCard=s.card!=point.id;
    if (!p.readOnly) {
        p.hiddenTypes.erase(point.kind);
        // A marker cycles goal -> collected -> neutral. The tick alone
        // always means collect or uncollect, including on a neutral point.
        if (p.goals.erase(point.id)) p.collected.insert(point.id);
        else if (!p.collected.erase(point.id) && p.goals.size()+p.collected.size()<OEMProgress::pointLimit)
            (tick?p.collected:p.goals).insert(point.id);
    }
    s.card=point.id;
    const auto floor=s.floor;
    if (!s.threeD && !tick) {
        const auto& region=*s.current();
        for (std::size_t i=0;i<region.floor_count;++i) {
            if (copy(region.floors[i])!=point.floor) continue;
            s.floor=i;
            s.floorID=point.floor;
            break;
        }
    }
    const bool replace=s.panelOpen || s.panelRemoval || floor!=s.floor || !s.layers.page || swapPending();
    s.panelOpen=false;
    if (replace) { changeFilters(); return; }
    s.groupLevel.reset();
    scheduleSave();
    handlePointerMoved({});
    updateMarkers();
    updateRoutes();
    buildCard(*s.layers.page,index);
    updateControlIcons();
    refreshRouter();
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
    if (!s.active || s.intro.active() || !s.current() || s.regionID.empty() || distance2(point)>input.width*input.width*.25) return false;
    return std::none_of(s.layers.chrome.begin(),s.layers.chrome.end(),[&](auto rect) { return rect.contains(point); });
}
bool OEMCanvas::cameraFramePending() const noexcept { return state_->frameAt.has_value(); }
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
    layers.hovered=next;
    drawMarkers();
    updateRoutes();
    auto& ring=*layers.hoverRing;
    ring.setHidden(true);
    if (!next) return;
    auto& mark=layers.marks[*next];
    const bool group=mark.count>1;
    if (mark.symbol.goal || mark.symbol.bare) return;
    ring.setPosition({mark.at.x,mark.at.y-mark.lift()});
    ring.setValue(d::Channel::scaleX,group?26./24:1);
    ring.setValue(d::Channel::scaleY,group?26./24:1);
    ring.setValue(d::Channel::opacity,group?.6:.4);
    ring.setHidden(false);
}
bool OEMCanvas::interceptPointerDown(d::Point point,const d::PointerInput&) {
    if (distance2(point)>input.width*input.width*.25) return false;
    return skipIntro() || (state_->panelRemoval && panel.contains(point));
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
        } else if (!s.frameAt && s.overview) displayModel();
        else if (!s.frameAt && s.needsRegroup()) updateMarkers();
    }
    if (press.moved && !s.threeD) requestFrame(); // final tile plan after throttled drag
    if (!press.moved && onTerrain(point)) {
        if (const auto* portal=s.portalAt(press.start)) enterArea(portal->target);
        else if (const auto hit=s.hit(press.start)) activateMarker(hit->group,hit->index);
        else if (!s.card.empty()) closeCard();
        else if (s.spread) { s.spread.reset(); updateMarkers(); }
        else if (s.panelOpen) togglePanel();
        else if (s.frame && s.overview) enterArea(s.frame->area(point));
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
    if (distance2(point)<=input.width*input.width*.25 && skipIntro()) return true;
    if (!onTerrain(point)) return false;
    hud_terra_gestures_t values{};
    if (delta.y && hud_terra_gesture_factors(-delta.y/12,0,&values)==HUD_STATUS_OK)
        zoom(point,values.wheel_factor);
    return true;
}
bool OEMCanvas::handleMagnify(d::Point point,double magnification) {
    if (distance2(point)<=input.width*input.width*.25 && skipIntro()) return true;
    if (!onTerrain(point)) return false;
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
        const auto it = std::find_if(areas.begin(),areas.end(),[&](const auto& a) { return a.id==s.markedArea; });
        auto i = std::size_t(it-areas.begin());
        if (key.virtualKey==0xDB) i = (i+areas.size()-1)%areas.size();
        else i = it==areas.end()?0:(i+1)%areas.size();
        jumpTo(i);
        return true;
    }
    case d::key::escape:
        if (!s.card.empty()) closeCard();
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
    if (s.incomingAt) return s.incomingAt;
    auto first = s.holdUntil;
    if (s.frameAt && (!first || *s.frameAt<*first)) first=s.frameAt;
    for (auto at : {s.saveAt,s.panelRemoval,s.routeAt,s.loaderAt}) if (at && (!first || *at<*first)) first=at;
    return first;
}
void OEMCanvas::wake(double time) {
    auto& s = *state_;
    if (s.incomingAt) {
        if (s.data.poll()) dataChanged();
        if (s.data.source() || s.data.error()) s.incomingAt.reset();
        else s.incomingAt=time+s.frameInterval();
        return;
    }
    if (s.saveAt && time>=*s.saveAt) save();
    if (s.loaderAt && time>=*s.loaderAt) {
        s.loaderAt.reset();
        if (s.active && s.intro.loading() && !s.intro.active()) s.intro.showInPlace(switchFade);
    }
    if (s.holdUntil && time>=*s.holdUntil) {
        s.holdUntil.reset();
        if (!s.threeD) requestFrame();
        else if (!s.frameAt && s.active && !swapPending()) {
            if (s.overview) displayModel();
            else if (s.needsRegroup()) updateMarkers();
        }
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
                s.frame=std::make_shared<OEMFrame3D>(s.model,s.orbit,
                    OEMStyle3D{s.tier,s.progress.hidesLandmarks,s.progress.hiddenLinks});
                if (s.intro.loading()) {
                    s.intro.loaded();
                    s.syncLoader(time);
                }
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
    if (s.routeAt && time>=*s.routeAt && s.active) {
        if (swapPending()) s.routeAt=time+s.frameInterval();
        else drawRoutes(time);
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
    if (!s.card.empty()) for (auto& item:out) if (item.id=="oem.card.collected") {
        item.role=d::AccessibilityRole::toggle;
        item.on=s.progress.collected.contains(s.card);
    }
    // A category eye is a toggle, unlike an ordinary HUD icon button.
    if (s.panelOpen && s.layers.page) for (auto& item:out) {
        if (!item.id.starts_with("oem.filter.section.") || !item.id.ends_with(".all")) continue;
        if (auto* eye=dynamic_cast<d::IconButton*>(s.layers.page->builder().controls.find(item.id))) {
            item.on=eye->isOn();
            item.role=d::AccessibilityRole::toggle;
        }
    }
    const auto& points = s.data.points(s.region);
    std::size_t n = 0;
    for (const auto& hit : s.hits) {
        if (!onTerrain(hit.at) || hit.index>=points.size() || !s.pickable(hit)) continue;
        const auto& p = points[hit.index];
        d::AccessibilityItem item;
        item.id = "oem.point:"+p.id;
        item.label = s.data.kindName(p.kind,env().language);
        const auto count = s.groups.groups[hit.group].count;
        if (s.spread!=hit.group && count>1) item.label += " "+std::to_string(count);
        else item.value = pointStatus(p.id);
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
        if (hit.index<points.size() && id==points[hit.index].id && onTerrain(hit.at) && s.pickable(hit)) {
            activateMarker(hit.group,hit.index);
            return true;
        }
    }
    return false;
}
} // namespace endfield::modules

namespace endfield::modules {
void OEMCanvas::playEntrance(d::Point offset,double time,double delay) {
    auto& s=*state_;
    const bool opening=!env().reduceMotion && s.intro.loading() && s.openingDay!=State::today();
    if (opening) {
        s.loaderAt.reset();
        s.intro.play(time+delay,offset);
    }
    Canvas::playEntrance(offset,time,delay+(opening?MapIntro::marks:0));
}
void OEMCanvas::playPageEntrance(d::Point offset,double delay) {
    const auto& s=*state_;
    if (!s.intro.opening()) Canvas::playPageEntrance(offset,delay);
    else if (auto* tabs=s.layers.page->tabs)
        d::motion::enter(tabs->layer(),offset,clock(),d::duration::entrance,delay);
}
bool OEMCanvas::skipIntro() {
    auto& intro=state_->intro;
    const bool waiting=intro.holdsHeader();
    if (!intro.skip(true)) return false;
    if (waiting && isActive()) Canvas::playEntrance({},now(),0);
    return true;
}
bool OEMCanvas::interceptKey(const d::KeyInput&) { return skipIntro(); }
void OEMCanvas::reduceMotionChanged() {
    auto& s=*state_;
    if (s.active && s.routes) drawRoutes(now());
    if (s.intro.active() && (s.intro.loading() || s.intro.failed())) s.intro.showInPlace(switchFade);
    else if (env().reduceMotion) s.intro.skip();
    if (!env().reduceMotion) return;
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
        // Return through the same level transform used for the scene's points.
        const auto game=s.model->game(s.orbit.target);
        hud_oem_projection_t request{};
        request.region=s.region;
        request.space=HUD_OEM_GAME_TO_MAP;
        request.position={game.x,game.z};
        request.subregion={reinterpret_cast<const std::uint8_t*>(s.areaID.data()),s.areaID.size()};
        request.level_id={reinterpret_cast<const std::uint8_t*>(s.model->level.data()),s.model->level.size()};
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
    if (!s.model->overview && !s.model->area.empty()) s.markedArea=s.areaID=s.model->area;
    s.tiers=s.model->tiers();
    const auto previous=s.orbits.find(key);
    s.orbit=previous==s.orbits.end()?OEMOrbit::fit(*s.model):previous->second;
    if (s.following) {
        if (const auto player=s.playerScene()) s.orbit.target=*player;
    } else if (s.floorPicked && !s.overview) {
        s.floorPicked=false;
        for (int tier:s.tiers) if (floorName(tier)==s.floorID) {
            if (tier) s.beforeFloor=s.orbit;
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
    if (s.layers.overviewVeil) s.layers.overviewVeil->setHidden(bool(s.frame));
    if (!s.frame || !s.model) return;
    auto& frame=*s.frame;
    auto& layer=*s.layers.scene;
    if (s.overview) {
        // A monitor change resizes even a resting scene. Rebind only if
        // publishMap actually replaced the surface, as in drawMarkers.
        auto& images=s.data.images();
        const auto side=sceneSide(d::layerContentsScale(env().text.boxScale,env().text.magnification));
        const auto binding=images.mapBinding(modelImage);
        const auto prior=images.bindMap(modelImage,binding);
        if (!prior || prior->side!=side || prior->pass!=s.frame)
            images.publishMap(modelImage,++s.revision,side,s.frame);
        const auto current=images.mapBinding(modelImage);
        if (!layer.content() || binding!=current) layer.setContent(d::image(layer.id(),d::localBounds(layer),
            {d::ImageSource::Kind::memory,std::string(modelImage),{},current},"resize"));
    }
    if (s.fadeMap && !env().reduceMotion) {
        layer.setValue(d::Channel::opacity,0);
        d::motion::animate(layer,d::Channel::opacity,1,switchFade,clock());
    }
    s.fadeMap=false;
    s.portals.clear();
    const auto basis=frame.camera.basis();
    for (const auto& name:s.layers.labels) {
        const auto point=frame.camera.project(name.position);
        auto& item=*name.layer;
        const auto box=item.bounds();
        // OEMSceneName: names sit above solid floors and do not occlude
        // one another. Keep text density unchanged at the edge of the disc.
        const double reach=d::centreBackdropRadius+(s.overview?0:box.width/2+24);
        const bool resting=!(s.press && s.press->moved) && !s.holdUntil;
        const bool visible=(!s.overview || resting) && distance2(point)<=reach*reach;
        item.setValue(d::Channel::opacity,visible?1:0);
        if (!visible) continue;
        item.setPosition(point);
        if (name.arrow) name.arrow->setValue(d::Channel::rotation,
            std::atan2(-dot(name.bearing,basis.up),dot(name.bearing,basis.right)));
        if (!name.target.empty()) {
            const double halfWidth=std::max(box.width/2,name.arrow?12.:0.);
            const double extra=name.arrow?20.:0.;
            s.portals.push_back({{point.x-halfWidth,point.y-box.height/2-extra,halfWidth*2,box.height+extra},name.target});
        }
    }
}

void OEMCanvas::chooseTier(int tier,bool reset) {
    auto& s=*state_;
    if (!s.model || (!reset && tier==s.tier)) return;
    follow(false);
    if (!s.tier && tier) s.beforeFloor=s.orbit;
    s.tier=tier;
    s.spin.reset();
    s.floorID=floorName(tier);
    s.floor=s.current()->main_floor;
    for (std::size_t i=0;i<s.current()->floor_count;++i)
        if (copy(s.current()->floors[i])==s.floorID) s.floor=i;
    s.card.clear();
    s.groupLevel.reset();
    const auto goal=!tier && !reset && s.beforeFloor?*s.beforeFloor:OEMOrbit::fit(*s.model,tier,reset?nullptr:&s.orbit);
    if (!tier) s.beforeFloor.reset();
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
    const bool rebuild=s.displayedLinked!=s.live.linked() || s.displayedSharing!=s.live.sharing() || s.displayedPending!=s.live.pending() ||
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
                request.level_id={reinterpret_cast<const std::uint8_t*>(place->level.data()),place->level.size()};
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
