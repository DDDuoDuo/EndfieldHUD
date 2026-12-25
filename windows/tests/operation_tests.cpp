// Exercise the actual Rust archive and camera through Windows' design canvas.
// CTest runs in the build directory. Each test uses a fresh subdirectory.
#include "modules/operation_canvas.hpp"
#include "modules/operation_names.hpp"
#include "modules/archive_repository.hpp"
#include "native/archive_text_rules.hpp"
#include "native/layer_image_source.hpp"
#include "tests/map_test_device.hpp"
#include "core/data/data_store.hpp"
#include "core/data/file_io.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <iostream>

namespace {
namespace d = endfield::modules::design;
namespace m = endfield::modules;
namespace fs = std::filesystem;
using Json = ehud::data::Json;

void check(bool ok, const char* what) {
    if (!ok) throw std::runtime_error(what);
}
struct Scratch {
    fs::path root = fs::current_path() / ("operation-test-"+ehud::data::makeUUID());
    Scratch() {
        check(fs::create_directory(root),"New isolated Operation root");
    }
    ~Scratch() { std::error_code ignored; fs::remove_all(root,ignored); }
};

struct Metrics final : d::TextMeasurer {
    double width(std::span<const d::TextRun> runs,d::TextRegion) override {
        double w{};
        for (const auto& run : runs) w+=double(d::portableCharacterRules().count(run.text))*run.style.size*.6;
        return std::ceil(w);
    }
    d::LineMetrics metrics(const d::TextStyle& s,d::TextRegion,double) override {
        return {s.size*s.lineHeight,s.size*.8,s.size*.2};
    }
};

constexpr unsigned side=unsigned(d::centreBackdropRadius*2);
using endfield::native::MapPass;
using endfield::native::MapTestDevice;
const d::Layer* findLayer(const d::Layer& layer,std::string_view suffix) {
    if (layer.id().ends_with(suffix)) return &layer;
    for (const auto* child:layer.children()) if (const auto* result=findLayer(*child,suffix)) return result;
    return nullptr;
}
std::shared_ptr<const MapPass> command(const m::OperationCanvas& canvas,const endfield::native::LayerImageSource& images) {
    const auto* layer=findLayer(canvas.root(),canvas.briefingActive() ? "map.briefing.scene" : "operation.surface");
    check(layer && layer->animatable() && layer->content() && layer->children().empty(),"Dedicated map image layer");
    const auto& source=(*layer->content())["contents"];
    const auto frame=images.bindMap(source["memoryImage"].string(),std::uint64_t(source["revision"].integer()));
    const auto stats=images.stats();
    const auto allEmblems=stats.liveImages*102*102*4;
    constexpr auto playerBytes=(90*92+191*208+256*256)*4;
    const auto player=stats.liveImages>=3 && stats.liveBytes+3*102*102*4==allEmblems+playerBytes;
    check(frame && frame->pass && frame->side==side && (stats.liveBytes==allEmblems || player),
          "Only emblem thumbnails and the three player images use CPU pixels, terrain and DEPLOY stay on the GPU");
    return frame->pass;
}
std::vector<std::uint8_t> picture(MapTestDevice& device,const MapPass& pass) {
    device.render(pass);
    const auto pixels=device.read();
    check(pixels.size()==side*side*4 && !pixels[3] && pixels[(side/2*side+side/2)*4+3]==255,
          "Disc has a clear corner and opaque centre");
    std::size_t lit{};
    for (std::size_t i=0;i<pixels.size();i+=4) {
        for (unsigned c=0;c<3;++c) check(pixels[i+c]<=pixels[i+3]+1,"Premultiplied colour within the disc");
        lit+=pixels[i]>30 || pixels[i+1]>30 || pixels[i+2]>30;
    }
    check(lit>1000,"Visible terrain geometry");
    return pixels;
}

void branchPreview() {
    std::array<std::uint8_t,3> parents{UINT8_MAX,UINT8_MAX,UINT8_MAX};
    hud_operation_drag_t drag{};
    const auto preview=[&](std::size_t from,std::size_t over,double x){
        check(hud_operation_preview_drag(parents.data(),parents.size(),from,over,x,.5,&drag)==HUD_STATUS_OK,"Rust drag preview");
    };
    preview(2,2,23.);
    check(drag.mode==HUD_DROP_BRANCH && drag.target==1 && drag.branch,"Pull right enters branch");
    preview(2,2,18.);
    check(drag.mode==HUD_DROP_BRANCH && drag.target==1,"Small reversal holds branch");
    preview(2,2,13.);
    check(drag.mode==HUD_DROP_NONE && !drag.branch,"Reverse beyond release restores main line");
    parents[1]=0;
    preview(1,1,-17.);
    check(drag.mode==HUD_DROP_AFTER && !drag.branch,"Pull left leaves parent");
    preview(1,1,-11.);
    check(drag.mode==HUD_DROP_AFTER && !drag.branch,"Small reversal holds unbranch");
    drag={};
    preview(0,1,30.);
    check(drag.mode==HUD_DROP_NONE,"Cannot join own descendant");
    preview(0,2,30.);
    check(drag.mode==HUD_DROP_BRANCH && drag.slots[2]==0 && drag.slots[0]==1 && drag.slots[1]==2,
          "Preview moves a parent and its children together");
}

void exercise(m::OperationOptions options) {
    Metrics metrics;
    d::Context context(metrics,d::asciiUppercase);
    auto appearance = context.appearance();
    appearance.reduceMotion=true;
    context.apply(appearance,1);
    endfield::native::LayerImageSource images({5,8,24*1024*1024,1024});
    m::WorkModeController work;
    std::vector<std::string> finished;
    options.images=&images;
    options.workMode=[&]{return &work;};
    options.countdownCompletion=[&](std::optional<std::string> label){finished.push_back(label.value_or(""));};
    m::OperationCanvas canvas(context,options);
    canvas.show(1); canvas.setActive(true,1);
    check(canvas.ready() && !canvas.heldMask(),"Fresh Terra");
    MapTestDevice device(side,true);
    const auto overview=command(canvas,images);
    const auto before=picture(device,*overview);
    const auto overviewFrame=std::dynamic_pointer_cast<const m::operation_gpu::Terrain>(overview);
    check(overviewFrame && overviewFrame->survey.pickable==overviewFrame->resources->surface.map.all_sectors_mask &&
          !overviewFrame->home && findLayer(canvas.root(),"operation.marker.0.status") &&
          findLayer(canvas.root(),"operation.marker.0.name"),"Start shows sector names, cost chips and all pick outlines");
    const auto* icefield=findLayer(canvas.root(),"operation.place.icefield");
    check(icefield && !icefield->hidden() && std::abs(icefield->baseTransform().c)>.001,
          "Ground names follow the tilted projection");
    auto noEmblems=*overviewFrame;
    noEmblems.opening.emblems.fill(0);
    check(picture(device,noEmblems)!=before,"The filtered mask array draws the country emblems");
    std::size_t lightCloud{};
    for (std::size_t i=0;i<before.size();i+=4)
        lightCloud+=before[i]>165 && before[i+1]>165 && before[i+2]>165;
    check(lightCloud>1000,"Terra cloud field covers locked land over the dark relief");
    double time=2;
    const auto click=[&](const char* id){check(canvas.performAccessibilityAction(id,time),id);};
    const double zoom=canvas.camera().zoom;
    click("operation.zoomIn");
    check(canvas.camera().zoom>zoom,"Zoom through Rust");
    check(before!=picture(device,*command(canvas,images)),"Terra shader follows the Rust camera");
    check(before==picture(device,*overview),"Retained terrain command reproduces its original camera");
    click("operation.reset");
    check(std::abs(canvas.camera().zoom-zoom)<1.e-9,"Overview reset");
    click("operation.sector:0");
    check(context.overlay().isConfirming() && !canvas.heldMask(),"First sector asks before committing");
    context.overlay().decide(d::ConfirmState::Decision::confirm);
    check(canvas.heldMask()==1,"First sector committed");
    const auto* emblem=findLayer(canvas.root(),"map.location.emblem");
    const auto* quiet=findLayer(canvas.root(),"operation.player.wave.0");
    const auto* arrow=findLayer(canvas.root(),"operation.player.glyph");
    check(arrow && quiet && arrow->parent()==quiet->parent() && arrow->content() &&
          (*arrow->content())["contents"]["memoryImage"].string()=="operation.player.glyph",
          "The arrow follows the player plane independently from terrain and badges");
    const auto* beam=findLayer(canvas.root(),"operation.player.beam");
    const auto* halo=findLayer(canvas.root(),"operation.player.halo");
    check(beam && halo && beam->parent()==arrow->parent() && halo->parent()==arrow->parent() &&
          beam->value(d::Channel::opacity)==.72 && halo->value(d::Channel::opacity)==.149 &&
          std::abs(beam->position().x-arrow->frame().x-arrow->bounds().width*.44578593)<.001 &&
          std::abs(beam->bounds().height/beam->bounds().width-17)<.001,
          "The tinted beam shares the player's axis, pose and opacity track with its halo and glyph");
    check(quiet && !quiet->animating(10),"Reduce Motion keeps the player ground rings at rest");
    const auto homePass=std::dynamic_pointer_cast<const m::operation_gpu::Terrain>(command(canvas,images));
    check(homePass && homePass->home==0 && !homePass->survey.pickable && picture(device,*homePass)!=before,
          "Holding a sector replaces the pick outlines and updates the fog field");
    check(before==picture(device,*overview),"A retained overview rebuilds its original survey and clouds after unlock");
    check(findLayer(canvas.root(),"map.location.name") && findLayer(canvas.root(),"map.location.chip.0")
          && emblem && emblem->content(),"LOCATION includes the held sector, stats and emblem");
    click("map.new");
    click("map.pickDate");
    click("map.date.next");
    click("map.date:15");
    check(canvas.setAccessibilityText("map.title","集成测试",2),"Assignment input");
    click("map.save");
    check(canvas.camera().is_flat,"Country view");
    const auto country=std::dynamic_pointer_cast<const m::operation_gpu::Terrain>(command(canvas,images));
    check(country && country->country && country->home && country->countryAlpha==1 && country->tilt==0,
          "Reduced motion lands at the full country plate with the home player");
    const auto* well=findLayer(canvas.root(),"operation.disc");
    check(well && well->content() && well->centreBackdropMask() && well->groupsParts(),
          "The country keeps its painted well to composite labels, terrain and route under the same rim");
    const auto terrain=picture(device,*country);
    std::size_t mist{},relief{};
    for (std::size_t i=0;i<terrain.size();i+=4) if (terrain[i+3]==255) {
        mist+=terrain[i]>170 && terrain[i+1]>170 && terrain[i+2]>170;
        relief+=terrain[i]<115 && terrain[i+1]<115 && terrain[i+2]<115;
    }
    check(mist>1000 && relief>1000 && terrain==picture(device,*country),
          "Country art contains the light mist and dark slab, stable across GPU replays");
    const auto* mask=findLayer(canvas.root(),"map.panel.host");
    check(mask && mask->masksToBounds() && mask->maskCornerRadius()==side/2 && mask->bounds().width==side &&
          mask->bounds().height==side,"Assignment sheet slides inside the fixed Terra disc");
    const auto checkHeader=[&] {
        const auto* key=findLayer(canvas.root(),"map.name.key");
        const auto* title=findLayer(canvas.root(),"map.name");
        check(key && title && key->parent() && key->parent()==title->parent() &&
              key->parent()->parent()==findLayer(canvas.root(),"map.panel") && !key->parent()->masksToBounds(),
              "The fixed panel title leaves room for the code above its line box");
    };
    checkHeader();
    click("map.next");
    checkHeader();
    click("map.addItem");
    check(!findLayer(canvas.root(),"map.save") && canvas.setAccessibilityText("map.item","Read notes",2),
          "An empty add leaves the checklist open for inline input");
    click("map.addItem");
    const auto* remove=findLayer(canvas.root(),"map.item:0:delete");
    check(remove && !remove->hidden(),"Added checklist row has a delete action");
    click("map.preset:3");
    const auto* field=findLayer(canvas.root(),"map.duration");
    const auto* picker=findLayer(canvas.root(),"map.preset");
    check(field && picker && !field->hidden() && picker->hidden() && field->frame().y==picker->frame().y &&
          findLayer(canvas.root(),"map.item:0:toggle") && !findLayer(canvas.root(),"map.save"),"Custom replaces the focus row in place");
    check(canvas.setAccessibilityText("map.duration","0",2) && !field->hidden(),"Invalid custom duration stays open");
    check(canvas.setAccessibilityText("map.duration","24:59",2),"Custom focus duration");
    check(!canvas.setAccessibilityText("map.duration","10",2),"Custom duration committed on closing the field");
    click("map.focus");
    check(canvas.ownsFocus() && work.snapshot(2).active() && work.snapshot(2).duration==1499,"Shared custom focus starts");
    check(work.snapshot(2).operation.ends_with("-1") && !work.snapshot(2).sector.empty(),"Event log carries the operation code");
    check(canvas.focusDeadline(2).has_value(),"Focus has a deadline");
    work.pause(2.1);
    check(canvas.ownsFocus() && !canvas.focusDeadline(2.1),"Paused focus keeps ownership");
    work.resume(2.2);
    work.setSuspended(true,2.3);
    work.setSuspended(false,2.4);
    check(canvas.ownsFocus(),"Resuming the same session keeps ownership");

    // Work Mode can reset and restart the very same preset between two
    // map wakes. A stale operation action cannot end that timer.
    const auto duration=work.snapshot(2.4).duration;
    work.reset(2.5);
    work.start(2.6);
    check(work.snapshot(2.6).operation.empty() && work.snapshot(2.6).sector.empty(),"No label leaks into a standalone timer");
    check(!canvas.ownsFocus() && work.snapshot(2.6).duration==duration,"New owner, same duration");
    time=2.7;
    const auto* deploy=findLayer(canvas.root(),"map.focus");
    check(deploy && deploy->value(d::Channel::opacity)==d::fixed::disabledOpacity,
          "The currently focused operation has a disabled DEPLOY action");
    click("map.focus");
    check(work.snapshot(time).active() && !canvas.ownsFocus() && !context.overlay().isConfirming(),
          "The disabled action leaves the replacement session running");
    work.reset(2.8);
    time=3;
    canvas.wakeFocus(time);
    click("map.focus");
    canvas.setActive(false,4);
    work.wake(1503); // The Work Mode owner may wake first.
    check(canvas.ownsFocus() && canvas.wakeFocus(1503) && !canvas.ownsFocus(),"Hidden focus completes");
    check(!canvas.wakeFocus(1504) && finished.size()==1 && !finished.front().empty(),"One completion");
    canvas.setActive(true,1504);
    time=1505;
    click("map.focus");
    work.pause(time);
    click("map.item:0:toggle");
    check(!canvas.ownsFocus() && work.snapshot(time).phase==m::WorkModePhase::idle,
          "Clearing a focused operation ends its paused timer");
    check(!canvas.performAccessibilityAction("map.focus",time),"Cleared operation cannot deploy");

    d::KeyInput back;
    back.virtualKey=d::key::escape;
    check(canvas.keyDown(back,time),"Return to the assignment");
    check(canvas.setAccessibilityText("map.title","Next step",time),"Inline second operation input");
    click("map.addOperation");
    const auto moveUp=[&] {
        std::vector<d::AccessibilityItem> items;
        canvas.accessibilityItems(items);
        for (const auto& item:items) if (item.id=="map.op:1") {
            check(std::abs(item.rect.height-d::metric::denseRowHeight)<1e-6,"Operation uses the 30 px dense plate");
            const d::Point start{item.rect.x+item.rect.width/2,item.rect.y+item.rect.height/2};
            const d::Point end{start.x,start.y-item.rect.height-3*860./850};
            check(canvas.pointerDown(start,{},time),"Grip hit");
            canvas.pointerDragged(end,time);
            canvas.pointerUp(end,time);
            return;
        }
        throw std::runtime_error("Second operation must be in view");
    };
    moveUp();
    const auto firstTitle=[&]{
        const auto saved=ehud::data::detail::readFile(options.dataRoot/"WorldMap"/"operations.json",m::OperationState::maximumBytes);
        return std::string(Json::parse(*saved)["assignments"].array()[0]["operations"].array()[0]["title"].string());
    };
    check(firstTitle()=="Next step","Drag changed the durable operation order");
    moveUp();
    check(firstTitle()=="集成测试","Reverse drag restores the order");
    click("map.op:1");
    click("map.focus");
    check(canvas.ownsFocus(),"Second operation owns focus");
    click("map.delete");
    check(context.overlay().decide(d::ConfirmState::Decision::confirm),"Confirm removing the focused operation");
    check(!canvas.ownsFocus() && !work.snapshot(time).active() && finished.size()==1,
          "Deleting the owner ends its timer without a spurious completion");
    canvas.setActive(false,1506);
}

// A second host session reopens the real saved archive. Sample the native
// controller at deterministic times, without creating a window or a timer.
void motionAndMarkers(m::OperationOptions options,bool benchmark) {
    Metrics metrics;
    d::Context context(metrics,d::asciiUppercase);
    endfield::native::LayerImageSource images({5,8,24*1024*1024,1024});
    m::WorkModeController work;
    options.images=&images;
    options.workMode=[&]{return &work;};
    bool lowPower=false;
    options.lowPower=[&] { return lowPower; };
    m::OperationCanvas canvas(context,options);
    double t=10;
    const auto click=[&](const char* id){check(canvas.performAccessibilityAction(id,t),id);};
    const auto advance=[&](double by){t+=by;canvas.wake(t);};
    // Use the same presentation samples on both backends. At 34 ms
    // between samples, even a 30 Hz animation renders every sample.
    const auto play=[&](const char* name,int frames) {
        constexpr double step=.034;
        MapTestDevice device(side);
        auto previous=command(canvas,images);
        const auto frame=[&] {
            advance(step);
            auto pass=command(canvas,images);
            check(pass!=previous,"Benchmark command advanced");
            device.render(*pass);
            previous=std::move(pass);
        };
        for (int i=0;i<3;++i) frame();
        device.finish();
        std::vector<double> samples;
        samples.reserve(frames);
        double sum{};
        device.begin();
        for (int i=0;i<frames;++i) {
            const auto start=std::chrono::steady_clock::now();
            frame();
            const auto ms=std::chrono::duration<double,std::milli>(std::chrono::steady_clock::now()-start).count();
            samples.push_back(ms);
            sum+=ms;
        }
        const double gpuMs=device.elapsed()*1000/frames;
        std::sort(samples.begin(),samples.end());
        std::cout<<"Operation "<<name<<" samples="<<frames<<" mean_ms="<<sum/frames
                 <<" p95_ms="<<samples[(frames*95-1)/100]<<" gpu_batch_ms_per_frame="<<gpuMs<<'\n';
    };
    const auto file=options.dataRoot/"WorldMap"/"operations.json";
    const auto saved=[&] {
        const auto bytes=ehud::data::detail::readFile(file,m::OperationState::maximumBytes);
        check(bool(bytes),"Operation archive exists");
        return Json::parse(*bytes);
    };
    const auto marker=[&](const char* id) {
        std::vector<d::AccessibilityItem> items;
        canvas.accessibilityItems(items);
        for (const auto& item:items) if (item.id==id)
            return d::Point{item.rect.x+.5*item.rect.width,item.rect.y+.5*item.rect.height};
        throw std::runtime_error(id);
    };
    const auto drag=[&](const char* id,d::Point delta) {
        const auto p=marker(id);
        const d::Point end{p.x+delta.x,p.y+delta.y};
        check(canvas.handlePointerDown(p,{}) && canvas.inputLocked(),"Marker press holds input");
        canvas.handlePointerDragged(end);
        return end;
    };
    canvas.show(t); canvas.setActive(true,t);
    check(canvas.ready() && canvas.heldMask()==1,"Motion session loaded");
    check(canvas.camera().zoom==1.,"The initial home view uses WorldMapCanvas home zoom");
    canvas.playEntrance({},t);
    check(canvas.introActive(),"Operation entrance starts its survey loader");
    {
        const auto layer=[&](const char* id)->const d::Layer& {
            const auto* item=findLayer(canvas.root(),id);
            if (!item) throw std::runtime_error(id);
            return *item;
        };
        const auto& disc=layer("operation.disc");
        const auto& host=layer("map.intro.host");
        const auto& cover=layer("map.intro.cover");
        const auto& flash=layer("map.intro.crt");
        const auto& scan=layer("map.intro.scan");
        const auto& terrain=layer("operation.surface");
        using C=d::Channel;
        check(cover.parent()==&host && scan.parent()==&host && host.parent()==&disc &&
              terrain.parent()->parent()==&disc && disc.centreBackdropMask() && disc.masksToBounds() &&
              disc.maskCornerRadius()==d::centreBackdropRadius,"The black cover and scan follow the disc's radial ramp");
        check(flash.wipeOrigin==d::WipeOrigin::centerX && flash.presented(C::wipe,t+.05)>0 &&
              flash.presented(C::wipe,t+.05)<1 && flash.presented(C::opacity,t+.51)==0,
              "The horizontal line opens from the centre, then fades out");
        check(layer("map.intro.stripes").presented(C::translateX,t+.8)>0 &&
              layer("map.intro.count.040").presented(C::opacity,t+.8)==1 &&
              layer("map.intro.commence").presented(C::opacity,t+1.2)==1,
              "The moving signal, discrete count and commence line keep the reference timing");
        const auto& loader=layer("map.intro.loader");
        check(loader.presented(C::opacity,t+.3)==0 && loader.presented(C::opacity,t+1.5)==1 &&
              loader.presented(C::opacity,t+1.8)==0 && cover.presented(C::opacity,t+1.8)>0,
              "The completed survey plate leaves before the cover finishes fading");
        check(terrain.wipeOrigin==d::WipeOrigin::bottom && terrain.presented(C::wipe,t+1.5)<=0 &&
              terrain.presented(C::wipe,t+3)==1 && scan.presented(C::translateY,t+1.7)>scan.presented(C::translateY,t+2.1),
              "The reveal follows the scan line up the map");
        check(layer("map.list.header").presented(C::opacity,t+2.6)==0 &&
              layer("map.location").presented(C::opacity,t+2.8)==0,"The list follows the marks and LOCATION follows the cards");
    }
    check(!canvas.scroll({-800,300},{0,36},t) && !canvas.magnify({-800,300},.1,t) && canvas.introActive(),
          "A gesture over the navigation list leaves the Operation intro alone");
    d::KeyInput escape;
    escape.virtualKey=d::key::escape;
    check(!canvas.keyDown({d::key::leftWindows},t) && canvas.introActive(),"The Windows key leaves the opening visible");
    check(canvas.keyDown(escape,t) && !canvas.introActive(),"Escape skips the intro");
    click("operation.sector:0");
    const auto cadence=[&](double hz) {
        const auto next=canvas.nextWakeTime(t);
        check(next && std::abs((*next-t)*hz-1.)<1.e-5,"Mac motion cadence");
    };
    cadence(60);
    if (benchmark) play("flight",24);
    else {
        lowPower=true; advance(.4); cadence(30); lowPower=false;
        const auto midway=std::dynamic_pointer_cast<const m::operation_gpu::Terrain>(command(canvas,images));
        check(midway && midway->countryAlpha>0 && midway->countryAlpha<1 && midway->tilt>0 && midway->tilt<1,
              "Opening flight untilts and fades the country rather than cutting immediately");
    }
    check(canvas.nextWakeTime(t).has_value(),"Country camera in flight");
    advance(.7);
    check(!canvas.nextWakeTime(t),"Country camera at rest");
    const auto* wave=findLayer(canvas.root(),"operation.player.wave.0");
    const auto* pulse=findLayer(canvas.root(),"operation.marker.0.pulse");
    const auto retained=command(canvas,images);
    check(wave && pulse && wave->animating(t+3) && pulse->animating(t+3),
          "Player waves and assignment pulses use retained compositor tracks");
    canvas.wake(t);
    check(command(canvas,images)==retained && !canvas.nextWakeTime(t),
          "Idle pulses neither submit a map command nor schedule a camera tick");
    click("map.list.fold");
    advance(.4);
    check(!canvas.nextWakeTime(t),"Fold animation settles");
    // Rust and the Windows JSON reader may differ at the last decimal
    // place. Compare the actual coordinates, with sub-pixel tolerance.
    const auto point=[](const Json& fileValue,bool pin) -> const Json& {
        const auto& entry=fileValue["assignments"].array()[0];
        return pin && entry["pin"].isObject() ? entry["pin"] : entry["operations"].array()[0]["position"];
    };
    const auto distance=[&](const Json& a,const Json& b,bool pin) {
        const auto& pa=point(a,pin);
        const auto& pb=point(b,pin);
        return std::hypot(pa["x"].number()-pb["x"].number(),pa["y"].number()-pb["y"].number());
    };
    const auto original=saved();
    const auto terrain=command(canvas,images);
    const auto cancelled=drag("operation.pin:0",{26,11});
    check(terrain==command(canvas,images),"Moving a marker reuses the terrain");
    check(canvas.keyDown(escape,t),"Escape cancels a pin drag");
    canvas.handlePointerUp(cancelled);
    check(saved()==original && !canvas.inputLocked(),"Cancelled pin never persisted");
    const auto end=drag("operation.pin:0",{12,9});
    check(saved()==original,"Pin preview leaves archive unchanged");
    canvas.handlePointerUp(end);
    const auto moved=saved();
    check(moved["assignments"].array()[0]["pin"].isObject() && distance(moved,original,true)>1.e-8,"Pin moved");
    check(distance(moved,original,false)<1.e-12,"Pin did not move its tag");

    click("operation.pin:0");
    advance(1);
    const auto* path=findLayer(canvas.root(),"operation.route");
    check(path && path->animatable() && path->content(),"The assignment route is a retained surface");
    const auto ink=path->contentRevision();
    const auto priorZoom=canvas.camera().zoom;
    const auto beforeWheel=images.stats().publications;
    check(canvas.handleScroll(d::centreBackdropCentre,{0,1}) && path->contentRevision()==ink,
          "Moving the camera keeps the route artwork");
    if (canvas.camera().zoom!=priorZoom) canvas.handleScroll(d::centreBackdropCentre,{0,-1});
    check(canvas.cameraFramePending() && images.stats().publications==beforeWheel,
          "Wheel samples accumulate without publishing intermediate map images");
    advance(.04);
    check(!canvas.cameraFramePending() && images.stats().publications<=beforeWheel+1,
          "One camera tick consumes the whole wheel burst");
    (void)drag("operation.tag:0",{-12,6});
    const auto* route=findLayer(canvas.root(),"operation.route");
    check(route && route->content() && (*route->content())["bounds"].array()[2].number()<860 &&
          !(*route->content())["children"].array().empty(),"A dragged tag keeps a tightly cropped route and its endpoint square");
    canvas.suspendInput();
    check(saved()==moved && !canvas.inputLocked(),"Losing capture discards a tag preview");
    const auto tag=drag("operation.tag:0",{21,-6});
    canvas.handlePointerUp(tag);
    const auto tagged=saved();
    check(distance(tagged,moved,true)<1.e-12,"Tag did not move its pin");
    check(distance(tagged,moved,false)>1.e-8,"Tag moved");
    click("operation.tag:0");
    click("map.item:0:toggle");
    click("map.focus");
    check(canvas.briefingActive() && canvas.ownsFocus(),"Deployment begins immediately with the focus session");
    cadence(60);
    if (benchmark) play("deploy",110);
    else {
        MapTestDevice device(side,true);
        lowPower=true;
        advance(1.4);
        cadence(30);
        const auto wide=picture(device,*command(canvas,images));
        lowPower=false;
        advance(2.5);
        cadence(60);
        check(wide!=picture(device,*command(canvas,images)),"DEPLOY camera and site reveal advance");
    }
    check(!canvas.keyDown({d::key::rightWindows},t) && canvas.briefingActive(),"The Windows key leaves DEPLOY visible");
    check(canvas.keyDown(escape,t) && !canvas.briefingActive() && canvas.ownsFocus(),"Skip keeps the countdown running");
    check(canvas.keyDown(escape,t) && canvas.ownsFocus(),"Escape leaves focus and its checklist open");
    click("map.focus.pause");
    check(work.snapshot(t).phase==m::WorkModePhase::paused,"Focus bar pauses Work Mode");
    click("map.focus.pause");
    click("map.focus.end");
    click("map.focus");
    advance(8.);
    check(!canvas.briefingActive() && canvas.ownsFocus(),"Briefing lands on its own");
    click("map.focus.step");
    check(!canvas.ownsFocus() && !work.snapshot(t).active(),"Last step ends focus");
    canvas.setActive(false,t);
}

void multiDraft(m::OperationOptions options) {
    Scratch scratch;
    const auto source=options.dataRoot/"WorldMap"/"operations.json";
    auto seed=Json::parse(*ehud::data::detail::readFile(source,m::OperationState::maximumBytes));
    auto resources=std::make_shared<m::TerraResources>(options.resources);
    m::OperationState first(options,resources);
    seed["assignments"]=Json::Array{};
    seed["progress"]["unlocked"]=Json::Array{first.sectorID(0),first.sectorID(1)};
    options.dataRoot=scratch.root;
    const auto file=options.dataRoot/"WorldMap"/"operations.json";
    ehud::data::detail::replaceFile(file,{},seed.encode(),m::OperationState::maximumBytes);
    Metrics metrics;
    d::Context context(metrics,d::asciiUppercase);
    auto appearance=context.appearance(); appearance.reduceMotion=true; context.apply(appearance,1);
    m::OperationCanvas canvas(context,options);
    canvas.show(1); canvas.setActive(true,1);
    const auto click=[&](const std::string& id){check(canvas.performAccessibilityAction(id,2),id.c_str());};
    const auto type=[&](const std::string& id,const std::string& title) {
        check(canvas.setAccessibilityText(id,title,2),id.c_str());
    };
    click("map.new");
    type("map.title","Research project");
    type("map.codename","RS");
    d::KeyInput key;
    key.character=U'q';
    check(canvas.keyDown(key,2),"Q cannot change sectors during creation");
    click("map.form.sector");
    click("map.form.sectors:"+first.sectorID(1));
    for (int i=0;i<8;++i) {
        type("map.form.operation:"+std::to_string(i),"Task "+std::to_string(i+1));
        if (i!=7) click("map.form.addOperation");
    }
    check(!canvas.performAccessibilityAction("map.form.addOperation",2),"No ninth field");
    check(ehud::data::detail::readFile(file,m::OperationState::maximumBytes)==seed.encode(),"Draft saved only on confirmation");
    click("map.save");
    m::OperationState saved(options,resources);
    check(saved.assignments().size()==1,"One assignment created");
    const auto& assignment=saved.assignments().front();
    check(assignment["sector"].string()==first.sectorID(1),"Draft targets the chosen held sector");
    const auto& tasks=assignment["operations"].array();
    check(tasks.size()==8,"All operation fields committed");
    for (std::size_t i=0;i<tasks.size();++i)
        check(tasks[i]["title"].string()=="Task "+std::to_string(i+1) && tasks[i]["position"].isObject(),"Title order and placement");
    click("map.rename");
    type("map.title","Edited");
    type("map.codename","RD");
    click("map.save");
    m::OperationState edited(options,resources);
    check(edited.assignments().front()["codename"].string()=="RD" && edited.assignments().front()["code"]==assignment["code"],
          "Rename edits codename and preserves assignment code");
    check(findLayer(canvas.root(),"map.limit") && !findLayer(canvas.root(),"map.addOperation"),
          "Eight rows replace the add field with the limit note");
    click("map.next");
    check(findLayer(canvas.root(),"operation.marker.0.selected") && findLayer(canvas.root(),"operation.marker.1.kind") &&
          findLayer(canvas.root(),"operation.marker.1.cap") && !findLayer(canvas.root(),"map.move"),
          "Tag selection, label bands and raised caps stay on the map while sorting uses the assignment grip");
    click("map.rename");
    const auto* tag=findLayer(canvas.root(),"operation.marker.0");
    check(tag && !tag->hidden() && findLayer(canvas.root(),"map.points") && findLayer(canvas.root(),"map.form.focus.label"),
          "Editing preserves the assignment map and its survey header");
    type("map.title","Do not persist");
    click("map.preset:2");
    click("map.cancel");
    m::OperationState cancelled(options,resources);
    check(cancelled.assignments()==edited.assignments(),"Cancelling a title and focus change leaves the operation intact");
    click("map.rename");
    type("map.title","Edited operation");
    click("map.preset:0");
    click("map.save");
    m::OperationState renamed(options,resources);
    const auto& changed=renamed.assignments().front()["operations"].array().front();
    check(changed["title"].string()=="Edited operation" && changed["focusSeconds"].number()==900 && changed["id"]==tasks.front()["id"],
          "The operation editor applies title and focus together without changing identity");
    check(canvas.keyDown(key,2),"Previous held sector from an assignment");
    m::OperationState previous(options,resources);
    check(previous.progress()["home"].string()==first.sectorID(0),"Q cycles in unlock order");
    key.character=U'e';
    check(canvas.keyDown(key,2),"Next held sector");
    click("map.assignment:0");
    using Language=endfield::core::Language;
    check(m::operationSectorName("yan",Language::japanese)=="炎" && m::operationSectorName("yan",Language::korean)=="염국" &&
          m::operationSectorName("victoria",Language::traditionalChinese)=="維多利亞" &&
          m::operationSectorName("new_sector",Language::english)=="new_sector","Localized sector names and ID fallback");
    canvas.setActive(false,3);
}

// Seed a fully unlocked cycle in a different temporary directory, exercise
// failure, retry and real SQLite persistence without selecting a document.
void cycle(m::OperationOptions options) {
    Scratch scratch;
    const auto source=options.dataRoot/"WorldMap"/"operations.json";
    const auto bytes=ehud::data::detail::readFile(source,m::OperationState::maximumBytes);
    auto seed=Json::parse(*bytes);
    auto resources=std::make_shared<m::TerraResources>(options.resources);
    m::OperationState first(options,resources);
    Json::Array unlocked;
    for (std::size_t i=0;i<first.map().sectors_len;++i) unlocked.push_back(first.sectorID(i));
    seed["progress"]["unlocked"]=std::move(unlocked);
    options.dataRoot=scratch.root;
    const auto file=options.dataRoot/"WorldMap"/"operations.json";
    ehud::data::detail::replaceFile(file,{},seed.encode(),m::OperationState::maximumBytes);
    const auto rules=endfield::native::nativeArchiveTextRules();
    auto repository=std::make_shared<m::ArchiveSQLiteRepository>(scratch.root/"Archive",rules);
    bool accept=false;
    std::function<void()> pending;
    m::ArchiveExecutor executor{[&](auto work,auto done){
        if (!accept) return false;
        pending=[work,done] {
            std::exception_ptr failure;
            try { work(); } catch (...) { failure=std::current_exception(); }
            done(failure);
        };
        return true;
    }};
    m::ArchiveState archive(repository,executor,rules);
    options.archive=[&]{return &archive;};
    Metrics metrics;
    d::Context context(metrics,d::asciiUppercase);
    auto appearance=context.appearance(); appearance.reduceMotion=true;
    context.apply(appearance,1);
    m::OperationCanvas canvas(context,options);
    canvas.show(1); canvas.setActive(true,1);
    const auto decision=[&](d::ConfirmState::Decision value) {
        check(canvas.performAccessibilityAction("map.points",2),"Cycle button");
        check(context.overlay().decide(value),"Cycle must confirm");
    };
    decision(d::ConfirmState::Decision::cancel);
    check(!archive.busy() && ehud::data::detail::readFile(file,m::OperationState::maximumBytes)==seed.encode(),"Cancel does not save");
    decision(d::ConfirmState::Decision::confirm);
    m::OperationState retry(options,resources);
    const auto id=retry.progress()["archiveDocumentID"].string();
    check(retry.assignments().size()==1 && retry.progress()["cycle"].integer()==1,"Queue failure kept the cycle");
    accept=true;
    decision(d::ConfirmState::Decision::confirm);
    check(archive.busy() && canvas.heldMask()!=0 && bool(pending),"No reset before journal commit");
    pending();
    check(!archive.busy() && !canvas.heldMask(),"New cycle starts after persistence");
    m::OperationState result(options,resources);
    check(result.progress()["cycle"].integer()==2 && result.assignments().empty(),"Only cleared assignments left for Archive");
    const auto entry=repository->entry(id);
    check(entry && entry->body.find("集成测试")!=std::string::npos && entry->body.find("[x] Read notes")!=std::string::npos,
          "Journal contains the localized title and checklist");
    check(entry->categoryID && *entry->categoryID==result.progress()["archiveCategoryID"].string() && !repository->selection(),
          "Archive category persisted without switching selection");
    // Another canvas may still hold the prepared snapshot. A second commit
    // must observe the newer file and leave the saved cycle alone.
    check(!retry.apply({{"verb","commitCycle"},{"document",id},{"category",*entry->categoryID}}) && retry.readOnly(),
          "Stale cycle commit refused");
    for (const bool conflict:{false,true}) {
        auto proposed=*entry;
        if (conflict) proposed.body+="\nChanged outside Operation";
        std::optional<std::string> received;
        pending={};
        archive.saveDocument(std::move(proposed),"Operations",[&](auto category){received=std::move(category);});
        check(bool(pending),"Journal retry queued");
        pending();
        check(conflict ? !received : received==entry->categoryID,"Retry accepts identical text and preserves conflicting text");
        check(repository->summaries().size()==1 && repository->entry(id)->body==entry->body,"No duplicates and no journal overwrite");
    }
    canvas.setActive(false,3);
}

void reopen(m::OperationOptions options) {
    options.preparedTerra = std::async(std::launch::async, [root=options.resources] {
        return std::make_shared<const m::TerraResources>(root);
    }).share();
    options.resources.clear(); // A second disk decode would fail.
    m::OperationState state(options);
    const auto resources=options.preparedTerra.get();
    check(resources && state.resourceHandle()==resources,"First activation reuses the off-thread Terra decode");
    check(state.heldMask()==1 && state.assignments().size()==1,"Reopen held sector and assignment");
    const auto& a=state.assignments()[0];
    check(a["title"].string()=="集成测试","Preserve UTF-8");
    check(state.score(0)["status"].integer()==HUD_OPERATION_CLEARED,"Cleared checklist persisted");
    const auto op=a["operations"].array()[0]["id"].string();
    Json::Object toggle{{"verb","toggle"},{"assignment",a["id"]},{"operation",op},{"item",0}};
    m::OperationState concurrent(options,resources);
    check(state.apply(toggle) && state.score(0)["progress"].number()==0,"Reopen checklist");
    check(!concurrent.apply(toggle) && concurrent.readOnly(),"Stale compare-and-replace refused");
    const auto path=options.dataRoot/"WorldMap"/"operations.json";
    const auto saved=ehud::data::detail::readFile(path,state.maximumBytes);
    ehud::data::detail::replaceFile(path,saved,"{",state.maximumBytes);
    bool rejected{};
    try { m::OperationState bad(options,resources); }
    catch (const std::exception&) { rejected=true; }
    check(rejected && ehud::data::detail::readFile(path,state.maximumBytes)=="{","Corrupt input untouched");
}
} // namespace

int main(int argc,char** argv) try {
    const bool benchmark=argc==3 && std::string_view(argv[2])=="--benchmark";
    check(argc==2 || benchmark,"Expected WorldMap resource folder [--benchmark]");
    Scratch scratch;
    m::OperationOptions options;
    options.resources=argv[1]; options.dataRoot=scratch.root;
    branchPreview();
    exercise(options);
    motionAndMarkers(options,benchmark);
    multiDraft(options);
    cycle(options);
    reopen(options);
    std::cout<<"Operation integration passed\n";
    return 0;
} catch (const std::exception& error) {
    std::cerr<<"Operation: "<<error.what()<<'\n';
    return 1;
}
