// Isolated OEM canvas + retained native scene. The only window is hidden.
// One simulated 60 Hz frame consumes four pointer samples (240 Hz).
#include "modules/oem_canvas.hpp"
#include "modules/map_canvas.hpp"
#include "modules/map_intro.hpp"
#include "native/hud_design_scene.hpp"
#include "native/hud_design_text_metrics.hpp"
#include "native/layer_image_source.hpp"
#include "tests/oem_model_fixture.hpp"
#include "tests/map_test_device.hpp"
#include "tools/snapshot_png.hpp"
#include <windows.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <iostream>
#include <optional>
#include <thread>
#include <vector>

namespace {
using namespace endfield;
using namespace native;
namespace d=modules::design;
using Clock=std::chrono::steady_clock;
namespace fs=std::filesystem;
constexpr auto centre=modules::MapCanvas::mapCenter;

void check(bool ok,const char* message) {
    if (!ok) throw std::runtime_error(message);
}
double cpu() {
    FILETIME created{},ended{},kernel{},user{};
    check(GetProcessTimes(GetCurrentProcess(),&created,&ended,&kernel,&user),"Process times");
    const auto ms=[](FILETIME t) { return (double(t.dwHighDateTime)*4294967296.+t.dwLowDateTime)*.0001; };
    return ms(user)+ms(kernel);
}
double ms(Clock::time_point start) {
    return std::chrono::duration<double,std::milli>(Clock::now()-start).count();
}
struct Window {
    HWND handle;
    Window(int width,int height):handle(CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP,L"STATIC",L"OEM offscreen",
        WS_POPUP,0,0,width,height,nullptr,nullptr,GetModuleHandleW(nullptr),nullptr)) {}
    ~Window() { if (handle) DestroyWindow(handle); }
};

void run(const fs::path& resources,const fs::path& shader,const fs::path& fixture,const fs::path& cache,bool motion,bool timestamps) {
    tests::cacheValleyModel(resources,cache,fixture);
    const auto dial=fixture/"dial";
    const bool overview=motion && fs::is_directory(dial) &&
        std::any_of(fs::directory_iterator(dial),fs::directory_iterator{},[](const auto& entry) {
            return entry.path().extension()==".bin" && entry.path().filename().string().starts_with("region01-");
        });
    if (overview) {
        namespace o=modules::oem_detail;
        o::Store store(resources,cache,true,tests::modelFixture(fixture));
        const auto release=store.open();
        check(release && o::loadModel(store,*release,release->source.default_region,"",{}),
              "No Valley overview in the supplied fixture");
    }
    // The original 1x run remains comparable with older benchmark reports.
    // Motion mode uses the same full-disc viewport as map_snapshot.
    constexpr auto frame=modules::MapCanvas::mapFrame;
    constexpr int margin=8, side=int((frame.width+2*margin)*2);
    const int width=motion?side:590,height=motion?side:510;
    const double scale=motion?2.:1.;
    const auto place=motion?core::Matrix4::scale(scale,scale)*core::Matrix4::translation(margin-frame.x,margin-frame.y)
                           :core::Matrix4{};
    Window window(width,height);
    check(window.handle && !IsWindowVisible(window.handle),"Expected hidden target");
    Renderer renderer;
    const auto lease=initializeMapProbe(renderer,window.handle,width,height,shader,timestamps);
    MapGpuTimer gpu(static_cast<ID3D11Device*>(lease.get()));
    renderer.setCamera(layerViewportProjection(width,height));
    LayerRasterizer raster;
    NativeDesignTextMeasurer measurer(raster);
    d::Context context(measurer,d::asciiUppercase);
    modules::OEMData data(resources,cache,false);
    modules::OEMCanvas canvas(context,data,raster,{},[](std::string_view){});
    LayerRasterOptions options;
    options.pixelsPerPoint=scale;
    options.memoryImages=&data.images();
    NativeDesignScene scene(raster,options,"bench.oem");
    scene.keepDeparted(true); // The host retains dismissed parts while this HUD session stays open.
    LayerComposition composition;
    struct Cleanup {
        Renderer& renderer;
        LayerComposition& composition;
        NativeDesignScene& scene;
        ~Cleanup() {
            try { composition.detach(renderer); scene.releaseResources(renderer); } catch (...) { renderer.reset(); }
        }
    } cleanup{renderer,composition,scene};
    double now=1;
    context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,now);
    d::Context::Appearance look;
    look.reduceMotion=!motion;
    context.apply(look,now);
    canvas.show(now);
    canvas.setActive(true,now);
    const auto wake=[&] {
        context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,now);
        context.advance(now);
        if (data.poll()) canvas.dataChanged();
        if (auto t=canvas.nextWakeTime(now);t && *t<=now) canvas.wake(now);
    };
    struct Frame {
        double elapsed{},input{},sync{},upload{},draw{};
        std::uint64_t rasters{};
    };
    const auto draw=[&](Frame* sample=nullptr) {
        const auto begin=Clock::now();
        scene.syncContent(canvas.root(),context.env().text,canvas.contentRevision(),scale,now);
        scene.updatePose({place,1,now,{},{}});
        const auto upload=Clock::now();
        gpu.stamp();
        scene.uploadAnimations(renderer);
        composition.setEntries(renderer,scene.entries());
        composition.present(renderer);
        const auto submit=Clock::now();
        renderer.draw(false);
        gpu.stamp();
        scene.collectRetired(renderer);
        if (sample) {
            sample->sync=std::chrono::duration<double,std::milli>(upload-begin).count();
            sample->upload=std::chrono::duration<double,std::milli>(submit-upload).count();
            sample->draw=ms(submit);
        }
    };
    const auto settle=[&] {
        const auto deadline=Clock::now()+std::chrono::seconds(30);
        do {
            now+=.3;
            wake();
            check(Clock::now()<deadline,"Map did not settle");
            if (data.busy()) std::this_thread::sleep_for(std::chrono::milliseconds(3));
        } while (data.busy() || canvas.nextWakeTime(now));
    };
    const auto press=[&](std::string_view id) {
        if (!canvas.performAccessibilityAction(id,now)) throw std::runtime_error("Cannot activate "+std::string(id));
        settle();
    };
    const auto measure=[&](std::string_view name,bool zoom) {
        settle();
        // A completed download can still have a compositor-only reveal.
        // Let it finish so the initial drag cannot be consumed as a skip.
        if (motion) { now+=modules::MapIntro::end; wake(); settle(); }
        draw();
        (void)renderer.readback();
        const auto surface=name.starts_with("3D")?"oem:scene":"oem:markers";
        const auto markers=data.images().mapBinding(surface);
        check(markers!=0,"Missing marker surface");
        const auto rasters=raster.stats();
        const auto uploads=renderer.stats();
        const auto before=scene.stats();
        const auto published=data.images().stats().publications;
        constexpr int frames=90;
        gpu.begin(frames);
        const auto start=Clock::now();
        const double work=cpu();
        std::vector<double> samples;
        Frame worst;
        double inputMs=0,syncMs=0;
        d::Point at=centre;
        if (!zoom) check(canvas.pointerDown(at,{at},now),"Drag did not start");
        for (int i=0;i<frames;++i) {
            Frame sample;
            const auto rasterCount=raster.stats().rasterizations;
            const auto begin=Clock::now();
            for (int j=0;j<4;++j) {
                now+=1./240;
                const auto phase=(4*i+j+1)*.017453292519943295;
                if (zoom) check(canvas.scroll(centre,{0,i<frames/2?-1.:1.},now),"Wheel was ignored");
                else {
                    at={centre.x+120*std::sin(phase),centre.y+65*std::sin(2*phase)};
                    canvas.pointerDragged(at,now);
                }
            }
            wake();
            sample.input=ms(begin);
            inputMs+=sample.input;
            const auto pose=Clock::now();
            draw(&sample);
            syncMs+=ms(pose);
            sample.elapsed=ms(begin);
            sample.rasters=raster.stats().rasterizations-rasterCount;
            if (sample.elapsed>worst.elapsed) worst=sample;
            samples.push_back(sample.elapsed);
        }
        gpu.end();
        (void)renderer.readback();
        check(data.images().stats().publications-published>=frames,"Camera did not publish every sampled frame");
        std::sort(samples.begin(),samples.end());
        std::cout<<name<<" samples="<<frames*4<<" frames="<<frames<<" frame_timing=cpu_submission"
                 <<" input_and_wake_ms/frame="<<inputMs/frames<<" scene_and_draw_ms/frame="<<syncMs/frames
                 <<" cpu_ms/frame="<<(cpu()-work)/frames<<" wall_ms/frame="<<ms(start)/frames
                 <<" p95_ms="<<samples[frames*95/100]<<" max_ms="<<samples.back()
                 <<" over25="<<std::count_if(samples.begin(),samples.end(),[](double duration){return duration>25;})
                 <<" worst_input="<<worst.input<<" worst_sync="<<worst.sync<<" worst_upload="<<worst.upload
                 <<" worst_draw="<<worst.draw<<" worst_rasters="<<worst.rasters
                 <<" emits="<<scene.stats().emits-before.emits
                 <<" group_switches="<<scene.stats().groupSwitches-before.groupSwitches
                 <<" loads="<<scene.stats().partsLoaded-before.partsLoaded
                 <<" surfaces="<<scene.stats().surfacesUpdated-before.surfacesUpdated
                 <<" rasterizations="<<raster.stats().rasterizations-rasters.rasterizations
                 <<" uploads="<<renderer.stats().textureUploads-uploads.textureUploads
                 <<" publications="<<data.images().stats().publications-published;
        gpu.report(gpu.milliseconds());
        // Include release, inertia, delayed regroup and the last resting draw.
        // Never hide that work in the unmeasured load between scenarios.
        int tail=0,slow=0;
        double longest=0,total=0;
        constexpr int limit=180;
        gpu.begin(limit);
        do {
            check(tail<limit,"OEM did not settle within 180 frames");
            const auto begin=Clock::now();
            if (!tail && !zoom) canvas.pointerUp(at,now);
            now+=1./60;
            wake();
            draw();
            const auto elapsed=ms(begin);
            longest=std::max(longest,elapsed);
            total+=elapsed;
            slow+=elapsed>25;
            ++tail;
            if (data.busy()) std::this_thread::sleep_for(std::chrono::milliseconds(3));
        } while (data.busy() || canvas.nextWakeTime(now));
        gpu.end();
        (void)renderer.readback();
        std::cout<<" release_frames="<<tail<<" release_ms/frame="<<total/tail
                 <<" release_max_ms="<<longest<<" release_over25="<<slow;
        gpu.report(gpu.milliseconds(),"release_");
        std::cout<<std::endl;
        check(markers==data.images().mapBinding(surface),"Camera motion replaced the marker surface");
        check(!data.busy() && !canvas.nextWakeTime(now),"Resting OEM still schedules frames");
    };
    settle();
    if (overview) {
        now+=modules::MapIntro::end;
        wake();
        press("oem.filter");
        press("oem.layer:overview");
        press("oem.filter");
        check(!data.modelError() && data.images().mapBinding("oem:scene"),"Failed to publish the overview");
        measure("3D overview orbit",false);
    }
    const auto& areas=data.areas(data.source()->default_region);
    const auto first=std::find_if(areas.begin(),areas.end(),[](const auto& a){return a.id=="VL_1";});
    check(first!=areas.end(),"Missing Valley area");
    press("oem.area:"+std::to_string(first-areas.begin()));
    check(!data.modelError() && data.images().stats().publications,"Failed to publish 3D scene");
    measure("3D orbit",false);
    measure("3D zoom",true);
    const auto sceneKey=data.images().mapBinding("oem:scene");
    const auto resume=[&] {
        const auto old=&canvas.page();
        canvas.setActive(false,now);
        check(!data.busy() && !canvas.nextWakeTime(now),"Inactive OEM still schedules work");
        now+=.25;
        canvas.setActive(true,now);
        settle();
        check(old==&canvas.page(),"Warm return rebuilt a settled OEM page");
        draw();
    };
    resume();
    check(sceneKey && sceneKey==data.images().mapBinding("oem:scene"),"Warm return lost the displayed area");
    press("oem.mapView:1");
    measure("2D pan",false);
    measure("2D zoom",true);
    resume();
    if (motion) {
        // Real control actions on the settled map. Include completion on
        // the GPU and all 60 Hz opportunities through the 0.5 s panel slide.
        const auto action=[&](std::string_view label,std::string_view id,std::optional<d::Point> click={}) {
            (void)renderer.waitForGpuIdle();
            const auto rasterCount=raster.stats().rasterizations;
            const auto before=scene.stats();
            Frame worst;
            int slow=0;
            double firstDraw=0;
            constexpr int frames=36;
            gpu.begin(frames);
            for (int i=0;i<frames;++i) {
                Frame sample;
                const auto paints=raster.stats().rasterizations;
                const auto begin=Clock::now();
                if (!i && click) {
                    canvas.pointerMoved(*click,false,now);
                    check(canvas.pointerDown(*click,{*click},now),"OEM press missed");
                    canvas.pointerUp(*click,now);
                } else if (!i) {
                    check(id.empty()?canvas.keyDown({d::key::escape},now):canvas.performAccessibilityAction(id,now),
                          "OEM control unavailable");
                }
                now+=1./60;
                wake();
                sample.input=ms(begin);
                draw(&sample);
                (void)renderer.waitForGpuIdle();
                sample.elapsed=ms(begin);
                sample.rasters=raster.stats().rasterizations-paints;
                if (!i) firstDraw=sample.elapsed;
                if (sample.elapsed>worst.elapsed) worst=sample;
                slow+=sample.elapsed>25;
            }
            gpu.end();
            std::cout<<label<<" frames="<<frames<<" first_gpu_complete_ms="<<firstDraw<<" max_gpu_complete_ms="<<worst.elapsed
                     <<" over25="<<slow<<" worst_input="<<worst.input<<" worst_sync="<<worst.sync
                     <<" worst_upload="<<worst.upload<<" worst_rasters="<<worst.rasters
                     <<" group_switches="<<scene.stats().groupSwitches-before.groupSwitches
                     <<" loads="<<scene.stats().partsLoaded-before.partsLoaded
                     <<" kept="<<scene.stats().partsKept-before.partsKept
                     <<" rasterizations="<<raster.stats().rasterizations-rasterCount;
            gpu.report(gpu.milliseconds());
            std::cout<<std::endl;
        };
        std::vector<d::AccessibilityItem> items;
        canvas.accessibilityItems(items);
        const auto point=std::find_if(items.begin(),items.end(),[](const auto& item){
            return item.id.starts_with("oem.point:") && !item.value.empty();
        });
        check(point!=items.end(),"No visible individual OEM point for the card");
        action("2D select",point->id);
        action("2D dismiss",{});
        action("2D filters","oem.filter");
        action("2D collection","oem.filter.section.collection");
        action("2D close filters","oem.filter");

        // Repeat through pointer hit testing. First restore the closed
        // category so the two openings start from identical filter states.
        const auto item=[&](std::string_view id) {
            std::vector<d::AccessibilityItem> current;
            canvas.accessibilityItems(current);
            for (const auto& entry:current) if (entry.id==id && !entry.offscreen) return entry;
            throw std::runtime_error("Missing OEM target "+std::string(id));
        };
        const auto click=[&](std::string_view name,const d::AccessibilityItem& target) {
            const auto& r=target.rect;
            const d::Point position{r.x+r.width/2,r.y+r.height/2};
            if (!target.id.starts_with("oem.point:")) {
                const auto* hit=canvas.control(position);
                check(hit && hit->id()==target.id,"OEM button is not hittable");
            }
            action(name,target.id,position);
        };
        constexpr auto collection="oem.filter.section.collection";
        click("2D filters reopen expanded",item("oem.filter"));
        check(item(collection).on,"The open collection did not survive closing the panel");
        click("2D collection collapse",item(collection));
        check(!item(collection).on,"The collection did not collapse");
        click("2D close filters collapsed",item("oem.filter"));
        click("2D filters repeat",item("oem.filter"));
        check(!item(collection).on,"Repeat filter opening did not start collapsed");
        click("2D collection repeat",item(collection));
        check(item(collection).on,"Repeat expansion missed the collection");
        click("2D close filters repeat",item("oem.filter"));

        // Clicking the same marker again turns the first goal into a
        // collected point. Exercise both directions of the in-place tick.
        constexpr auto tick="oem.card.collected";
        click("2D select repeat",*point);
        check(item(tick).on && item("oem.card.status").label==point->label,"Repeat marker press missed the goal");
        click("2D uncollect",item(tick));
        check(!item(tick).on,"The tick did not uncollect the marker");
        click("2D collect repeat",item(tick));
        check(item(tick).on,"The tick did not collect the marker");
        canvas.pointerMoved(std::nullopt,false,now);
        now+=.6;
        wake();
        draw();
        tools::writePNG(renderer.readback(),cache/"OEM-card.png",0,0,side,side,0);
    }
    canvas.setActive(false,now);
}
}

int main(int argc,char** argv) {
    const auto init=CoInitializeEx(nullptr,COINIT_MULTITHREADED);
    int status=0;
    try {
        const bool timestamps=argc>=6 && std::string_view(argv[argc-1])=="--gpu-timestamps";
        if (timestamps) --argc;
        const bool motion=argc==6 && std::string_view(argv[5])=="--motion-2x";
        check(SUCCEEDED(init) && (argc==5 || motion),
              "Expected Resources/OEM, hud.hlsl, OEM fixture, scratch cache [--motion-2x] [--gpu-timestamps]");
        run(argv[1],argv[2],argv[3],argv[4],motion,timestamps);
    } catch (const std::exception& e) { std::cerr<<"OEM pan: "<<e.what()<<std::endl; status=1; }
    if (SUCCEEDED(init)) CoUninitialize();
    return status;
}
