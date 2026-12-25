// Isolated OEM canvas + retained native scene. The only window is hidden.
// One simulated 60 Hz frame consumes four pointer samples (240 Hz).
#include "modules/oem_canvas.hpp"
#include "modules/map_canvas.hpp"
#include "modules/map_intro.hpp"
#include "native/hud_design_scene.hpp"
#include "native/hud_design_text_metrics.hpp"
#include "native/layer_image_source.hpp"
#include "tests/oem_model_fixture.hpp"
#include "tools/snapshot_png.hpp"
#include <windows.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <iostream>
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

void run(const fs::path& resources,const fs::path& shader,const fs::path& fixture,const fs::path& cache,bool motion) {
    tests::cacheValleyModel(resources,cache,fixture);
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
    renderer.initialize(window.handle,width,height,{Driver::hardware,shader,RenderTarget::offscreenForTests});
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
        scene.uploadAnimations(renderer);
        composition.setEntries(renderer,scene.entries());
        composition.present(renderer);
        const auto submit=Clock::now();
        renderer.draw(false);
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
        const auto start=Clock::now();
        const double work=cpu();
        constexpr int frames=90;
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
        // Include release, inertia, delayed regroup and the last resting draw.
        // Never hide that work in the unmeasured load between scenarios.
        int tail=0,slow=0;
        double longest=0,total=0;
        do {
            check(tail<180,"OEM did not settle within 180 frames");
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
        (void)renderer.readback();
        std::cout<<" release_frames="<<tail<<" release_ms/frame="<<total/tail
                 <<" release_max_ms="<<longest<<" release_over25="<<slow<<std::endl;
        check(markers==data.images().mapBinding(surface),"Camera motion replaced the marker surface");
        check(!data.busy() && !canvas.nextWakeTime(now),"Resting OEM still schedules frames");
    };
    settle();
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
        const auto action=[&](std::string_view label,std::string_view id) {
            (void)renderer.waitForGpuIdle();
            const auto rasterCount=raster.stats().rasterizations;
            const auto before=scene.stats();
            Frame worst;
            int slow=0;
            double firstDraw=0;
            for (int i=0;i<36;++i) {
                Frame sample;
                const auto paints=raster.stats().rasterizations;
                const auto begin=Clock::now();
                if (!i) check(id.empty()?canvas.keyDown({d::key::escape},now):canvas.performAccessibilityAction(id,now),
                              "OEM control unavailable");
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
            std::cout<<label<<" frames=36 first_gpu_complete_ms="<<firstDraw<<" max_gpu_complete_ms="<<worst.elapsed
                     <<" over25="<<slow<<" worst_input="<<worst.input<<" worst_sync="<<worst.sync
                     <<" worst_upload="<<worst.upload<<" worst_rasters="<<worst.rasters
                     <<" group_switches="<<scene.stats().groupSwitches-before.groupSwitches
                     <<" loads="<<scene.stats().partsLoaded-before.partsLoaded
                     <<" rasterizations="<<raster.stats().rasterizations-rasterCount<<std::endl;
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

        // Reopen the same point after all the measurements. The second
        // activation collects it, so this also captures the foreground tick.
        check(canvas.performAccessibilityAction(point->id,now),"Reopen point for card snapshot");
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
        const bool motion=argc==6 && std::string_view(argv[5])=="--motion-2x";
        check(SUCCEEDED(init) && (argc==5 || motion),
              "Expected Resources/OEM, hud.hlsl, OEM fixture, scratch cache and optional --motion-2x");
        run(argv[1],argv[2],argv[3],argv[4],motion);
    } catch (const std::exception& e) { std::cerr<<"OEM pan: "<<e.what()<<std::endl; status=1; }
    if (SUCCEEDED(init)) CoUninitialize();
    return status;
}
