#include "tests/hud_design_oracle.hpp"
#include "modules/oem_canvas.hpp"
#include "modules/map_intro.hpp"
#include "modules/oem_canvas_progress.hpp"
#include "modules/oem_markers.hpp"
#include "native/layer_image_source.hpp"
#include "native/layer_raster.hpp"

#include <chrono>
#include <iostream>
#include <thread>
#include <objbase.h>

namespace {
namespace m = endfield::modules;
namespace d = m::design;
using endfield::core::Language;
using namespace std::chrono_literals;

void check(bool ok,const std::string& what) {
    if (!ok) throw std::runtime_error(what);
}

const d::Layer* findLayer(const d::Layer& node,std::string_view suffix) {
    if (node.id().ends_with(suffix)) return &node;
    for (const auto* child : node.children())
        if (const auto* found = findLayer(*child,suffix)) return found;
    return nullptr;
}

void loaderStates() {
    using C=d::Channel;
    using Outcome=m::MapIntro::Outcome;
    endfield::tests::design_oracle::FakeMeasurer text;
    d::Context context{text,d::asciiUppercase};
    context.update(d::geometry::baseUnit,2/d::geometry::baseUnit,1);
    d::Page page(context,"waiting");
    m::MapIntro intro(endfield::core::Module::oem);
    intro.build(page,page.layer(),{},Outcome::loading);
    intro.showInPlace(.2);
    const auto* cover=findLayer(page.layer(),"map.intro.cover");
    const auto* crt=findLayer(page.layer(),"map.intro.crt");
    check(cover && crt && cover->presented(C::opacity,1.1)>.1 && cover->presented(C::opacity,1.1)<.9 &&
          cover->presented(C::opacity,1.3)==1 && crt->presented(C::opacity,1.1)==0 &&
          !intro.holdsEntrance() && !intro.skip(true),"A slow in-place load fades in without CRT or blocking controls");
    context.update(d::geometry::baseUnit,2/d::geometry::baseUnit,4);
    d::Page failed(context,"failed");
    intro.build(failed,failed.layer(),{},Outcome::failed);
    const auto* failure=findLayer(failed.layer(),"map.intro.failed");
    check(failure && failure->presented(C::opacity,4)==1 && !intro.skip(true),
          "A late failure keeps its loader visible and controls available");
    d::Page recovered(context,"recovered");
    intro.build(recovered,recovered.layer(),{},Outcome::loaded);
    check(intro.active() && !intro.holdsEntrance() && intro.skip(true) && !intro.active(),
          "Recovery plays a skippable build without holding controls again");
    d::Page delayed(context,"delayed");
    auto& filter=delayed.makeLayer("filter");
    delayed.stagger(filter);
    m::MapIntro::Targets targets;
    targets.controls=delayed.staggered();
    intro.build(delayed,delayed.layer(),targets,Outcome::loading);
    intro.play(4);
    context.update(d::geometry::baseUnit,2/d::geometry::baseUnit,8);
    check(!intro.holdsHeader() && intro.holdsEntrance() && filter.presented(C::opacity,8)==0,
          "The header appears before the waiting map controls on a slow first load");
    intro.loaded();
    check(filter.presented(C::opacity,9.5)==0 && filter.presented(C::opacity,10.8)==1,
          "Controls follow the build marks when a late 3D frame arrives");
    intro.skip();
    d::Context::Appearance reduced;
    reduced.reduceMotion=true;
    context.apply(reduced,11);
    d::Page still(context,"still");
    intro.build(still,still.layer(),{},Outcome::loading);
    intro.showInPlace(.2);
    const auto* host=findLayer(still.layer(),"map.intro.host");
    check(host && host->presented(C::opacity,11)==1 && !intro.skip(true),"The still cover cannot be skipped before a frame");
    intro.loaded();
    check(!intro.active() && host->presented(C::opacity,11)==0,"Reduce Motion uncovers the first frame without a scan");
}

struct Fixture {
    endfield::tests::design_oracle::FakeMeasurer text;
    d::Context context{text,d::asciiUppercase};
    endfield::native::LayerRasterizer raster;
    m::OEMData data;
    std::string opened;
    m::OEMCanvas canvas;
    double now{1};
    Fixture(const std::filesystem::path& resources,const std::filesystem::path& file)
        : data(resources,{},false), canvas(context,data,raster,file,[this](std::string_view url) { opened=url; }) {
        context.update(d::geometry::baseUnit,2/d::geometry::baseUnit,now);
        appearance(Language::english,false);
        canvas.setActive(true,now);
        canvas.playEntrance({},now);
        check(layer("map.intro.cover").parent()->parent()==&layer("oem.disc") &&
              layer("oem.disc").centreBackdropMask(),"The OEM loader is inside the masked disc");
        check(!canvas.keyDown({d::key::leftWindows},now) && !canvas.keyDown({d::key::browserBack},now),
              "Windows and system commands pass through during the survey intro");
        check(canvas.interceptKey({d::key::escape}) && !canvas.interceptKey({d::key::escape}),
              "Skip the shared survey intro once");
        using C=d::Channel;
        check(layer("map.intro.host").presented(C::opacity,now+.8)==1 &&
              layer("map.intro.stripes").presented(C::translateX,now+.8)>0,
              "Skipping before the first frame leaves the moving survey loader in place");
        appearance(Language::english);
        check(layer("map.intro.host").presented(C::opacity,now)==1 &&
              layer("map.intro.cover").presented(C::opacity,now)==1 &&
              layer("map.intro.stripes").presented(C::translateX,now+.8)==0 &&
              layer("map.intro.count.000").presented(C::opacity,now+.8)==1 &&
              layer("map.intro.ticks").presented(C::opacity,now+.8)==0,
              "Reduce Motion retains a static loader while the SDK is still loading");
        drain();
        check(data.source() && !data.error(),"Open the packaged SDK without networking");
        check(item("oem.mapView:0").on && findLayer(canvas.root(),"oem.scene"),
              "The 3D view is the initial selection wherever the SDK advertises it");
        press("oem.filter");
        check(!item("oem.filter.borders").enabled && !item("oem.filter.share").enabled,
              "3D excludes 2D boundaries, sharing requires an account");
        press("oem.layer:overview");
        key(d::key::escape);
        press("oem.mapView:1");
        drain();
        check(findLayer(canvas.root(),"oem.tile:0"),"Show real packaged map imagery on switching to 2D");
    }
    void drain() {
        const auto limit = std::chrono::steady_clock::now()+20s;
        while (data.busy()) {
            if (data.poll()) canvas.dataChanged();
            check(std::chrono::steady_clock::now()<limit,"Offline image jobs timed out");
            std::this_thread::sleep_for(2ms);
        }

    }
    void appearance(Language lang,bool reduced=true) {
        d::Context::Appearance a;
        a.language = lang;
        a.reduceMotion = reduced;
        context.apply(a,now);
        canvas.show(now);
    }
    void press(const std::string& id) {
        check(canvas.performAccessibilityAction(id,now),"Activate "+id);
    }
    void key(std::uint32_t code) {
        check(canvas.keyDown({code},now),"Map key "+std::to_string(code));
    }
    std::vector<d::AccessibilityItem> items() const {
        std::vector<d::AccessibilityItem> out;
        canvas.accessibilityItems(out);
        return out;
    }
    d::AccessibilityItem item(const std::string& id) const {
        for (const auto& entry : items()) if (entry.id==id) return entry;
        throw std::runtime_error("Missing item "+id);
    }
    const d::Layer& layer(std::string_view suffix) const {
        const auto* result = findLayer(canvas.root(),suffix);
        if (!result) throw std::runtime_error("Missing layer "+std::string(suffix));
        return *result;
    }
};

void playerProjection(const hud_oem_source_t& source) {
    m::hypergryph::MapPosition reading{"fixture-role","map01","map01_lv001",14,8,25,true,1000};
    const auto first=m::projectPlayer(source,reading,{},false);
    check(first && first->regionID=="Valley_4" && first->x==14 && first->z==25 &&
          first->height==8 && first->online,"Project a reading into Valley IV");
    reading.observedAt+=2;
    reading.x+=4;
    const auto moved=m::projectPlayer(source,reading,first,false);
    check(moved && moved->glides && moved->plane.x!=first->plane.x && std::abs(std::abs(moved->heading)-90)<.001,
          "A walk updates the marker heading using projected coordinates");
    reading.observedAt+=2;
    reading.z+=1000;
    const auto jump=m::projectPlayer(source,reading,moved,true);
    check(jump && !jump->glides && !jump->online && jump->heading==moved->heading,"Do not turn after a teleport or a stopped feed");
    reading.mapID="base01";
    reading.levelID="base01_lv001";
    const auto ship=m::projectPlayer(source,reading,{},false);
    check(ship && ship->regionID=="Dijiang" && ship->x==-reading.z && ship->z==reading.x,
          "The ship chart's quarter turn is applied once in 3D");
    reading.mapID="unknown";
    reading.levelID.clear();
    check(!m::projectPlayer(source,reading,ship,false),"Unknown maps leave no visible arrow");
}

void incomingRelease(const std::filesystem::path& resources) {
    endfield::tests::design_oracle::FakeMeasurer text;
    d::Context context{text,d::asciiUppercase};
    endfield::native::LayerRasterizer raster;
    m::OEMData data(resources,{},false);
    m::OEMCanvas canvas(context,data,raster);
    double now=1;
    context.update(d::geometry::baseUnit,2/d::geometry::baseUnit,now);
    canvas.show(now);
    check(findLayer(canvas.root(),"map.intro.cover"),"Prepare the survey on the detached page");
    const auto limit=std::chrono::steady_clock::now()+20s;
    while (!data.source()) {
        const auto due=canvas.nextWakeTime(now);
        check(due && *due>now && std::chrono::steady_clock::now()<limit,"The incoming release finishes");
        check(due==canvas.nextWakeTime(now+1./240),"A fast monitor cannot postpone a detached map poll");
        now=*due;
        context.advance(now);
        canvas.wake(now);
        std::this_thread::sleep_for(2ms);
    }
    check(!canvas.isActive() && !data.busy() && !canvas.nextWakeTime(now) &&
          data.images().stats().publications==0 && findLayer(canvas.root(),"oem.area:0"),
          "Build the installed map controls without fetching tiles, models or live data");
    canvas.prepareToLeave(now);
    canvas.show(now+=.2);
    const auto before=context.pagesBuilt();
    canvas.setActive(true,now+=.13);
    check(context.pagesBuilt()==before && canvas.isActive(),"Attachment keeps the prepared incoming page");
    canvas.setActive(false,now);
}

void locationFlow(const std::filesystem::path& resources) {
    namespace h=m::hypergryph;
    struct Queue final : h::AccountWorkQueue {
        std::function<void()> drain;
        void run(std::function<void()> work,std::function<void(std::exception_ptr)> done) override {
            drain=[work,done]{work();done({});};
        }
    } queue;
    struct File final : h::AccountCacheFile {
        std::string bytes;
        std::optional<std::string> read() override {return bytes;}
        bool exists() override {return true;}
        void write(const std::string& data) override {bytes=data;}
    } file;
    struct Transport final : h::HttpTransport {
        std::vector<h::HttpRequest> calls;
        std::function<void(h::HttpOutcome)> reply;
        h::RequestHandle start(h::HttpRequest r,std::function<void(h::HttpOutcome)> done) override {
            calls.push_back(std::move(r));reply=std::move(done);return {};
        }
        void post(std::function<void()> callback) override {callback();}
        void respond(std::string json) {auto callback=std::move(reply);callback({{},200,std::move(json)});}
    } transport;
    h::AccountCache cache;
    const h::Role role{h::Region::mainland,h::Game::endfield,"11","22","33"};
    auto& record=cache.records["mainland"];
    record.linked=true;record.roles={role};record.selectedRoleID=role.id();
    file.bytes=h::encodeCacheBytes(cache);
    h::MemoryCredentialVault vault;
    vault.save({"SYNTHETIC-C","synthetic-t","synthetic-d"},role.region);
    h::AccountControllerOptions options;
    options.now=[]{return 800000000.;};
    unsigned settings{};
    options.onEvent=[&](std::string_view name){check(name=="settings","Only a settings event");++settings;};
    h::HypergryphAccountClient client(transport,options.now);
    h::HypergryphAccountController account(client,vault,queue,&file,nullptr,nullptr,nullptr,options);
    account.setShowsHeaderGauge(false);
    account.setVisible(true,false);
    Fixture f(resources,{});
    f.canvas.setLive({[&]{return &account;},&f.data});
    f.canvas.liveChanged();
    f.press("oem.filter");
    const auto share="oem.filter.share";
    f.press(share);
    auto& overlay=f.context.overlay();
    check(overlay.isConfirming() && !f.item(share).on && !queue.drain,"Consent precedes any vault access");
    overlay.decide(d::ConfirmState::Decision::cancel);
    check(transport.calls.empty() && !account.nextWakeTime(),"Cancelling consent schedules nothing");
    f.press(share);
    overlay.decide(d::ConfirmState::Decision::confirm);
    check(bool(queue.drain),"Confirmed policy requests credentials");
    queue.drain();
    check(transport.calls.size()==1 && transport.calls.back().path==h::mapPolicyPath,"Single role agreement");
    transport.respond(R"({"code":0})");
    f.canvas.liveChanged();
    check(f.item(share).on && settings==1,"Share only after acknowledgement");
    account.tick();
    check(transport.calls.size()==2 && transport.calls.back().path==h::mapPositionPath,"First location read");
    transport.respond(R"({"code":0,"data":{"pos":{"x":11,"y":2,"z":3},"isOnline":true,"mapId":"map01","levelId":"map01_lv001"}})");
    f.canvas.liveChanged();
    check(account.mapPosition() && file.bytes.find("map01_lv001")==std::string::npos,"Only a transient reading");
    f.press(share);
    check(!account.mapPosition() && !account.nextWakeTime() && settings==2,"Stopping removes the position immediately");
    f.press(share);
    check(!overlay.isConfirming() && f.item(share).on && transport.calls.size()==2,"Agreed roles reuse consent");
    f.canvas.setActive(false,f.now);
    check(account.nextWakeTime().has_value(),"Newly enabled sharing defaults to Follow across a close");
    account.setMapRecording(true);
    check(!account.nextWakeTime(),"Recording ends the hidden Follow window");
}

void panPacing(Fixture& f) {
    const auto wake=[&] {
        f.context.update(d::geometry::baseUnit,2/d::geometry::baseUnit,f.now);
        f.canvas.wake(f.now);
    };
    f.now+=1;
    wake(); // settle the preceding preference write
    const auto& tile=f.layer("oem.tile:0");
    const auto start=tile.position();
    auto& images=f.data.images();
    endfield::native::LayerRasterOptions options;
    options.memoryImages=&images;
    const auto tilePixels=f.raster.rasterize("test.oem.tile",1,tile.content().value(),options,
        endfield::native::LayerRasterRetention::releasable);
    check(tilePixels->bounds==d::localBounds(tile) && tilePixels->width==500 && tilePixels->height==500,
          "Neighbouring tiles meet without transparent padding in the mip chain");
    f.raster.remove("test.oem.tile");
    const auto binding=images.mapBinding("oem:markers");
    const auto frame=images.bindMap("oem:markers",binding);
    const auto pass=frame?std::dynamic_pointer_cast<const m::OEMMarkerFrame>(frame->pass):nullptr;
    check(pass && !pass->visible.empty(),"The 2D map batches visible markers");
    const auto paints=f.raster.stats().rasterizations;
    const auto centre=d::Point{295,304};
    check(f.canvas.pointerDown(centre,{centre},f.now),"Begin fast pan");
    const auto step=[&](double dx) {
        f.now+=1./240;
        f.canvas.pointerDragged({centre.x+dx,centre.y},f.now);
    };
    for (double x:{6.,12.,18.,24.}) step(x);
    check(tile.position()==start && frame->pass==pass && f.canvas.nextWakeTime(f.now).has_value(),
          "Four pointer samples wait for one frame");
    wake();
    check(std::abs(tile.position().x-start.x-24)<.01,"The latest pan sample reaches the tile");
    check(images.mapBinding("oem:markers")==binding && frame->pass!=pass &&
          f.raster.stats().rasterizations==paints,"A pan updates marker instances without repainting their artwork");
    f.canvas.setLive({{},&f.data,[]{return true;}});
    step(12);
    const auto due=f.canvas.nextWakeTime(f.now);
    check(due && *due>f.now+1./120,"Low power mode waits for its 30 Hz frame");
    wake();
    check(std::abs(tile.position().x-start.x-24)<.01,"An early wake leaves the last frame intact");
    step(0);
    f.canvas.pointerUp(centre,f.now);
    f.now=*due+.01;
    wake();
    check(std::abs(tile.position().x-start.x)<.01 && !f.canvas.nextWakeTime(f.now),
          "Release presents the final position and stops the map clock");
    f.canvas.setLive({});
}

void exercise(Fixture& f) {
    playerProjection(*f.data.source());
    check(f.item("oem.mapView:1").on,"Switch to the main floor in 2D");
    check(f.layer("oem.disc").groupsParts() && !f.item("oem.area:0").on,
          "The 2D map uses the shared disc and leaves the inferred 3D area unselected");
    check(findLayer(f.canvas.root(),"oem.account.chip.text"),"Show the unlinked account hint");
    panPacing(f);
    f.press("oem.credit");
    check(f.opened=="https://opendfieldmap.org/","Use the international attribution link");
    f.press("oem.mapView:2");
    check(f.item("oem.mapView:2").on,"Switch to satellite");
    f.press("oem.filter");
    check(f.item("oem.filter.lighting").value=="Follow Theme","Default lighting follows appearance");
    check(f.layer("oem.area.scroll").hidden() && !f.canvas.performAccessibilityAction("oem.area:1",f.now),
          "The covered area strip keeps its artwork but takes no input");
    const std::string collection="oem.filter.section.collection";
    check(!f.item(collection).on && !findLayer(f.canvas.root(),"oem.kind:aurylene"),"Category cards start collapsed");
    check(f.layer("oem.panel").groupsParts() && f.layer(collection+".fill").role()==d::SurfaceRole::lazy &&
          f.layer(collection+".fill").value(d::Channel::opacity)==0,"The filter fades as one, without painting hidden hover plates");
    f.press(collection);
    f.drain();
    check(f.item(collection).on && f.item("oem.kind:aurylene").on && f.layer("oem.kind:aurylene").partRoot() &&
          f.layer("oem.kind:aurylene.icon").content(),
          "Collection opens into cells with resolved marker pictures");
    f.press("oem.kind:aurylene");
    check(!f.item("oem.kind:aurylene").on && !f.item(collection+".all").on,"One hidden type clears the category eye");
    f.press(collection+".all");
    check(f.item("oem.kind:aurylene").on && f.item(collection+".all").on,"A partial eye restores all types");
    f.press(collection+".all");
    check(!f.item("oem.kind:aurylene").on && !f.item("oem.kind:crate_i").on,"A full eye hides all types");
    f.press(collection+".all");
    f.press(collection);
    for (auto lang : {Language::english,Language::simplifiedChinese,Language::traditionalChinese,
                       Language::japanese,Language::korean}) {
        f.appearance(lang);
        const auto stacks = f.item("oem.filter.stacks").rect;
        const auto borders = f.item("oem.filter.borders").rect;
        const auto names = f.item("oem.filter.names").rect;
        const auto hidden = f.item("oem.filter.hideCollected").rect;
        const auto lighting = f.item("oem.filter.lighting").rect;
        check(stacks.x+stacks.width<=borders.x && borders.x+borders.width<=names.x &&
              names.x+names.width<=lighting.x && lighting.x+lighting.width<=524.01,"Localized switches fit");
        check(std::abs(hidden.x-borders.x)<.01 && hidden.y>borders.y,"Bottom and border switches align");
        f.press("oem.filter.lighting");
        f.press("oem.lighting:day");
        check(std::abs(f.item("oem.filter.lighting").rect.x-lighting.x)<.01,"A shorter title keeps the column");
        f.press("oem.filter.lighting");
        f.press("oem.lighting:night");
    }
    f.appearance(Language::english);
    check(f.item("oem.filter.lighting").value=="Night","Night selection survives a language change");
    f.press("oem.filter.borders");
    check(f.item("oem.filter.borders").on && findLayer(f.canvas.root(),"oem.border:0"),"Draw SDK border shapes");
    f.press("oem.filter.names");
    check(!f.item("oem.filter.names").on && !findLayer(f.canvas.root(),"oem.name:0"),"Hide place names");
    f.press("oem.filter.hideCollected");
    f.key(d::key::escape);
    check(!findLayer(f.canvas.root(),"oem.panelMask"),"Escape removes the panel under Reduce Motion");

    auto centre = d::Point{295,304};
    check(f.canvas.scroll(centre,{0,-12},f.now) && f.canvas.inputLocked(),"Wheel locks the HUD camera");
    f.now += .3;
    f.canvas.wake(f.now);
    check(!f.canvas.inputLocked(),"Wheel lock expires");
    check(f.canvas.pointerDown(centre,{centre},f.now),"Begin a drag");
    f.canvas.pointerDragged({325,314},f.now);
    f.canvas.pointerUp({325,314},f.now);
    check(!f.canvas.inputLocked(),"Drag released");
    f.key(d::key::right);
    f.key(0xBD);

    bool selected = false;
    for (const auto& entry : f.items()) {
        if (!entry.id.starts_with("oem.point:") || entry.value.empty()) continue;
        f.press(entry.id);
        const auto& card=f.layer("oem.card");
        const auto button=f.layer("oem.card.open").frame();
        check(card.frame().width==232 && card.frame().y==132 && button.x==12 && button.width==208 &&
              button.y+button.height+12==card.bounds().height,"The card fits its localized lines and open button");
        const auto tick=f.item("oem.card.collected");
        check(tick.role==d::AccessibilityRole::toggle && !tick.on && tick.rect.width==36 &&
              f.layer("oem.tick.icon").bounds()==d::Size{28,28} && f.item("oem.card.status").value=="Next goal",
              "The selected point shows a bracketed artwork toggle and a separate goal readout");
        const auto selectedPage=f.context.pagesBuilt();
        f.key(d::key::space);
        check(f.item("oem.card.collected").on && f.item("oem.card.status").value=="Collected",
              "Space advances the card and point together");
        f.press("oem.card.collected");
        check(!f.item("oem.card.collected").on && f.item("oem.card.status").value=="Not collected",
              "The tick uncollects without making a new goal");
        f.press("oem.card.collected");
        check(f.item("oem.card.collected").on && f.context.pagesBuilt()==selectedPage && &card==&f.layer("oem.card"),
              "The tick collects directly from neutral and keeps the same card and map");
        f.appearance(Language::english,false);
        const auto pages=f.context.pagesBuilt();
        f.key(d::key::escape);
        check(f.context.pagesBuilt()==pages && f.layer("oem.card").value(d::Channel::opacity)==0 &&
              !f.canvas.performAccessibilityAction("oem.card.collected",f.now) &&
              !f.canvas.performAccessibilityAction("oem.card.open",f.now),"A folding card leaves no actions and keeps the map");
        f.now+=.33;
        f.context.advance(f.now);
        check(f.layer("oem.card").presented(d::Channel::opacity,f.now)==0 &&
              !f.canvas.performAccessibilityAction("oem.card.status",f.now),
              "Escape leaves the folded artwork invisible and outside the router");
        f.appearance(Language::english);
        selected = true;
        break;
    }
    check(selected,"The bundled map publishes individual point actions");
    f.press("oem.region:1");
    check(f.item("oem.region:1").on,"Switch region");
    f.appearance(Language::english,false);
    f.canvas.playEntrance({},f.now);
    check(!f.canvas.scroll({-800,300},{0,36},f.now) && !f.canvas.magnify({-800,300},.1,f.now),
          "A gesture outside OEM passes through to the navigation list");
    check(!f.canvas.interceptKey({d::key::escape}),"An already loaded map does not reopen the survey loader");
    f.press("oem.filter");
    const auto& mask=f.layer("oem.panelMask");
    check(mask.masksToBounds() && mask.maskCornerRadius()==mask.bounds().width*.5 &&
          &mask==f.layer("oem.panel").parent(),"Live sliding filter has a fixed circular clip");
    f.now+=.6;
    f.press(collection);
    const auto& plate=f.layer(collection+".plate");
    const auto& caret=f.layer(collection+".caret");
    check(f.layer("oem.kind:aurylene").partRoot() &&
          f.layer("oem.kind:aurylene").presented(d::Channel::opacity,f.now)==0,
          "The cell waits for its own stagger before showing");
    check(plate.presented(d::Channel::scaleY,f.now)<1 && plate.presented(d::Channel::scaleY,f.now+.3)==1 &&
          caret.presented(d::Channel::rotation,f.now)<.01 && caret.presented(d::Channel::rotation,f.now+.3)>3,
          "Opening a category grows its plate and turns its caret");
    f.now+=.08;
    const auto angle=caret.presented(d::Channel::rotation,f.now);
    const auto height=plate.bounds().height*plate.presented(d::Channel::scaleY,f.now);
    f.press(collection);
    const auto& closing=f.layer(collection+".plate");
    check(std::abs(closing.bounds().height*closing.presented(d::Channel::scaleY,f.now)-height)<.01 &&
          std::abs(f.layer(collection+".caret").presented(d::Channel::rotation,f.now)-angle)<.01,
          "A reversed expansion starts from the current plate and caret");
    for (const auto& entry:f.items())
        check(!entry.id.starts_with("oem.kind:"),"Closing cells stop receiving actions before their fade finishes");
    f.now+=.4;
    f.press("oem.filter");
    f.now += .6;
    f.canvas.wake(f.now);
    check(!findLayer(f.canvas.root(),"oem.panelMask"),"Release the sliding panel when the exit ends");
    f.canvas.setActive(false,f.now);
    check(!f.data.busy(),"Leave cancels image work");
}
}

int main(int argc,char** argv) {
    try {
        check(SUCCEEDED(CoInitializeEx(nullptr,COINIT_MULTITHREADED)),"Initialize test COM");
        struct Uninitialize { ~Uninitialize(){CoUninitialize();} } apartment;
        check(argc>=2,"Expected Resources/OEM and an optional scratch directory");
        std::filesystem::path file;
        if (argc>=3) {
            const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
            file = std::filesystem::path(argv[2])/("oem-test-"+std::to_string(stamp)+".json");
            check(!std::filesystem::exists(file),"Use an isolated archive");
        }
        {
            loaderStates();
            incomingRelease(argv[1]);
            locationFlow(argv[1]);
            Fixture f(argv[1],file);
            exercise(f);
        }
        if (!file.empty()) {
            m::OEMProgress p(file);
            check(!p.readOnly && p.lighting=="night" && p.borders && !p.names && p.hidesCollected &&
                  p.views.at("Valley_4")=="satellite" && p.overviews.contains("Valley_4") && p.collected.size()==1 && p.goals.empty(),
                  "Round trip display choices and marker progress");
            p.agreedRoles={{"global","fixture-role","fixture-server"}};
            p.sharesLiveLocation=true;
            check(p.save(),"Save the consent associated with this test role");
            const m::OEMProgress copy(file);
            check(copy.sharesLiveLocation && copy.agreedRoles==p.agreedRoles,
                  "The role and its consent survive a reload");
            std::ifstream saved(file);
            const std::string bytes((std::istreambuf_iterator<char>(saved)),{});
            saved.close();
            check(bytes.find("observedAt")==std::string::npos && bytes.find("plane")==std::string::npos &&
                  bytes.find("levelID")==std::string::npos,"The archive omits the transient position");
            std::ofstream(file) << R"({"version":42,"collected":[]})";
            m::OEMProgress future(file);
            check(future.readOnly && !future.save(),"Never replace a future-format archive");
            std::filesystem::remove(file);
        }
        std::cout << "OEM canvas checks passed\n";
    } catch (const std::exception& e) {
        std::cerr << "OEM canvas: " << e.what() << '\n';
        return 1;
    }
}
