// Same box, dark palette, screen scale and black backing as TerraSurfacePreview.
// Supply the synthetic assignment archive written by the Mac fixture.
#include "modules/operation_canvas.hpp"
#include "modules/oem_canvas.hpp"
#include "modules/map_canvas.hpp"
#include "native/hud_design_scene.hpp"
#include "native/hud_design_text_metrics.hpp"
#include "native/layer_image_source.hpp"
#include "tools/snapshot_png.hpp"
#include "tests/oem_model_fixture.hpp"
#include "tests/map_test_device.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <fstream>
#include <initializer_list>
#include <numbers>
#include <vector>
#include <iostream>
#include <thread>

namespace {
using namespace endfield;
using namespace native;
namespace d=modules::design;
namespace fs=std::filesystem;
constexpr auto frame=modules::MapCanvas::mapFrame;
constexpr double scale=2, margin=8;
constexpr unsigned side=unsigned((frame.width+2*margin)*scale);

struct Target {
    HWND window=CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP,L"STATIC",L"",WS_POPUP,0,0,side,side,
                                nullptr,nullptr,GetModuleHandleW(nullptr),nullptr);
    ~Target(){if(window)DestroyWindow(window);}
};
// Retain one native scene through all the gestures. The UI clock advances
// by 1/60 per frame, with the same four pointer samples as the OEM probe.
// The GPU fence is measured separately from submission. There is no PNG
// readback, file I/O or frame pacing inside the measured interval.
void profileMotion(modules::OperationCanvas& canvas,d::Context& context,LayerImageSource& images,
                   LayerRasterizer& raster,Renderer& renderer,const core::Matrix4& place,const fs::path& out,double now,
                   bool batch,MapGpuTimer& gpu) {
    const auto device=renderer.deviceInfo();
    if(device.software) throw std::runtime_error("Operation motion requires hardware D3D11");
    std::cout<<"Operation adapter="<<device.name<<" side="<<side<<" scale="<<scale
             <<" simulated_hz=60 pointer_hz=240 gpu_completion_per_frame="<<!batch<<std::endl;
    LayerRasterOptions options;
    options.memoryImages=&images;
    options.pixelsPerPoint=scale;
    NativeDesignScene scene(raster,options,"motion.");
    scene.keepDeparted(true); // DesignOwnerCore retains the previous page until HUD close.
    LayerComposition composition;
    std::ofstream csv(out/(batch?"submission.csv":"motion.csv"));
    csv.exceptions(std::ios::failbit|std::ios::badbit);
    csv<<"phase,frame,input_wake_ms,sync_pose_ms,upload_ms,draw_ms,gpu_wait_ms,total_ms,rasters,uploads,publications,emits,loads,groups,draw_calls";
    if (gpu.enabled()) csv<<",gpu_span_ms";
    csv<<'\n';
    using Clock=std::chrono::steady_clock;
    const auto ms=[](auto start,auto end){return std::chrono::duration<double,std::milli>(end-start).count();};
    const auto cpu=[] {
        FILETIME created{},ended{},kernel{},user{};
        if(!GetProcessTimes(GetCurrentProcess(),&created,&ended,&kernel,&user)) throw std::runtime_error("Process times");
        const auto ticks=[](FILETIME t){return double(t.dwHighDateTime)*4294967296.+t.dwLowDateTime;};
        return (ticks(kernel)+ticks(user))*.0001;
    };
    struct Sample {
        double input,sync,upload,draw,wait,total;
        std::uint64_t rasters,uploads,publications,emits,loads,groups,calls;
    };
    const auto measure=[&](const char* name,int count,auto input) {
        std::vector<Sample> frames;
        frames.reserve(count);
        const auto before=renderer.stats();
        const auto painted=raster.stats();
        const auto source=images.stats();
        const auto native=scene.stats();
        gpu.begin(count);
        const double work=cpu();
        const auto phaseStart=Clock::now();
        for(int i=0;i<count;++i) {
            const auto stats=renderer.stats();
            const auto art=raster.stats();
            const auto commands=images.stats();
            const auto parts=scene.stats();
            const auto start=Clock::now();
            input(i);
            now+=1./60;
            context.advance(now);
            if(const auto wake=canvas.nextWakeTime(now);wake && *wake<=now)canvas.wake(now);
            const auto synced=Clock::now();
            scene.syncContent(canvas.root(),context.env().text,canvas.contentRevision(),scale,now);
            scene.updatePose({place,1,now,{},{}});
            const auto uploaded=Clock::now();
            gpu.stamp();
            scene.uploadAnimations(renderer);
            composition.setEntries(renderer,scene.entries());
            composition.present(renderer);
            const auto drawn=Clock::now();
            renderer.draw(false);
            gpu.stamp();
            scene.collectRetired(renderer);
            const auto submitted=Clock::now();
            const auto waited=batch?0.:renderer.waitForGpuIdle();
            const auto end=Clock::now();
            const auto result=renderer.stats();
            const auto changed=scene.stats();
            frames.push_back({ms(start,synced),ms(synced,uploaded),ms(uploaded,drawn),ms(drawn,submitted),waited,ms(start,end),
                raster.stats().rasterizations-art.rasterizations,result.textureUploads-stats.textureUploads,
                images.stats().publications-commands.publications,changed.emits-parts.emits,changed.partsLoaded-parts.partsLoaded,
                changed.groupSwitches-parts.groupSwitches,result.drawCalls-stats.drawCalls});
        }
        // The continuous run drains once per gesture. Its row times are
        // submission costs, and only the whole gesture includes completion.
        gpu.end();
        if (batch) (void)renderer.waitForGpuIdle();
        const auto completed=ms(phaseStart,Clock::now())/count;
        const auto process=(cpu()-work)/count;
        const auto after=renderer.stats();
        auto timings=gpu.milliseconds();
        std::vector<double> totals;
        double submit=0,wait=0;
        int index=0,overTick=0,over25=0;
        for(const auto& s:frames) {
            totals.push_back(s.total);
            submit+=s.input+s.sync+s.upload+s.draw;
            wait+=s.wait;
            overTick+=s.total>1000./60;
            over25+=s.total>25;
            csv<<name<<','<<index<<','<<s.input<<','<<s.sync<<','<<s.upload<<','<<s.draw<<','<<s.wait<<','<<s.total
               <<','<<s.rasters<<','<<s.uploads<<','<<s.publications<<','<<s.emits<<','<<s.loads<<','<<s.groups<<','<<s.calls;
            if (gpu.enabled()) {
                csv<<',';
                if (!timings.empty()) csv<<timings.at(index);
            }
            csv<<'\n';
            ++index;
        }
        csv.flush();
        const auto worst=std::max_element(totals.begin(),totals.end())-totals.begin();
        std::sort(totals.begin(),totals.end());
        std::cout<<"Operation "<<name<<" frames="<<count<<" completed_ms/frame="<<completed
                 <<" process_cpu_incl_wait_ms/frame="<<process
                 <<" submit_ms/frame="<<submit/count<<" gpu_wait_ms/frame="<<wait/count
                 <<" first_ms="<<frames.front().total<<" p50_ms="<<totals[(count-1)/2]<<" p95_ms="<<totals[(count*95-1)/100]
                 <<" max_ms="<<totals.back()<<" worst_index="<<worst<<" over_60hz="<<overTick<<" over25="<<over25
                 <<" emits="<<scene.stats().emits-native.emits<<" loads="<<scene.stats().partsLoaded-native.partsLoaded
                 <<" groups="<<scene.stats().groupSwitches-native.groupSwitches
                 <<" rasters="<<raster.stats().rasterizations-painted.rasterizations
                 <<" uploads="<<after.textureUploads-before.textureUploads<<" publications="<<images.stats().publications-source.publications
                 <<" draws="<<after.drawCalls-before.drawCalls
                 <<" entries="<<raster.stats().entries<<"/"<<LayerRasterizer::maximumEntries;
        gpu.report(std::move(timings));
        std::cout<<std::endl;
    };
    const auto click=[&](const char* name,const char* id) {
        // Locate the control in the supplied archive before timing. Send
        // the click through the same hit testing and drag grips as the HUD.
        std::vector<d::AccessibilityItem> items;
        canvas.accessibilityItems(items);
        for(const auto& item:items) if(item.id==id && !item.offscreen) {
            const auto r=item.rect;
            const d::Point p{r.x+r.width*.35,r.y+r.height*.5};
            auto* control=canvas.control(p);
            if(!control || control->id()!=id) continue;
            measure(name,66,[&](int i) {
                if(i)return;
                canvas.pointerMoved(p,false,now);
                if(!canvas.pointerDown(p,{p},now))throw std::runtime_error(id);
                canvas.pointerUp(p,now);
            });
            return;
        }
        throw std::runtime_error(std::string("Expected visible fixture control ")+id);
    };
    const auto move=[&](const char* name,d::Point origin,bool zoom) {
        const auto initial=canvas.camera();
        bool moved=false;
        measure(name,90,[&](int i) {
            if(!zoom && !i && !canvas.pointerDown(origin,{origin},now))throw std::runtime_error("Drag did not start");
            for(int j=1;j<=4;++j) {
                const double phase=(4*i+j)*std::numbers::pi/180;
                const double time=now+j/240.;
                if(zoom) {
                    if(!canvas.scroll(origin,{0,-std::cos(phase)},time)) throw std::runtime_error("Wheel ignored");
                } else {
                    const d::Point p{origin.x+120*std::sin(phase),origin.y+65*std::sin(2*phase)};
                    canvas.pointerDragged(p,time);
                    canvas.pointerMoved(p,true,time);
                    if(i==89 && j==4) {
                        if(!moved)throw std::runtime_error("Drag did not move the map");
                        canvas.pointerUp(p,time);
                    }
                }
                const auto current=canvas.camera();
                moved|=zoom ? current.zoom!=initial.zoom :
                    current.center.x!=initial.center.x || current.center.y!=initial.center.y;
            }
        });
        if(!moved || canvas.inputLocked()) throw std::runtime_error("Incomplete camera motion");
    };
    measure("cold-open",1,[&](int) {
        canvas.show(now);
        canvas.setActive(true,now);
        if(!canvas.ready())throw std::runtime_error("Operation fixture failed to open");
        canvas.playEntrance({},now);
    });
    measure("intro",216,[](int){});
    move("overview-pan",modules::MapCanvas::mapCenter,false);
    move("overview-zoom",modules::MapCanvas::mapCenter,true);
    click("select-assignment","map.assignment:0");
    move("assignment-pan",{62,400},false);
    move("assignment-zoom",{180,300},true);
    click("select-operation","map.op:1");
    measure("rest",60,[](int){});
    click("back-to-assignment","map.panel.close");
    click("back-to-list","map.panel.close");
    click("repeat-assignment","map.assignment:0");
    click("repeat-operation","map.op:1");
    canvas.setActive(false,now);
    composition.detach(renderer);
    scene.releaseResources(renderer);
}

void capture(const fs::path& shader,const fs::path& resources,const fs::path& archive,const fs::path& out,
             const fs::path& fixture,bool intro,bool motion,bool batch,bool timestamps) {
    if(!fs::create_directory(out)) throw std::runtime_error("Use a fresh output directory");
    Target target;
    if(!target.window || IsWindowVisible(target.window)) throw std::runtime_error("Expected a hidden target");
    Renderer renderer;
    const auto lease=initializeMapProbe(renderer,target.window,side,side,shader,timestamps);
    MapGpuTimer gpu(static_cast<ID3D11Device*>(lease.get()));
    renderer.setCamera(layerViewportProjection(side,side));
    LayerRasterizer raster;
    NativeDesignTextMeasurer text(raster);
    d::Context context(text,nativeUppercase());
    double time=1;
    context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,time);
    d::Context::Appearance look;
    look.reduceMotion=!motion;
    context.apply(look,time);
    const auto place=core::Matrix4::scale(scale,scale)*core::Matrix4::translation(margin-frame.x,margin-frame.y);
    const auto shoot=[&](d::Canvas& canvas, LayerImageSource& images,const char* filename){
        LayerRasterOptions options;
        options.memoryImages=&images;
        options.pixelsPerPoint=scale;
        NativeDesignScene scene(raster,options,"snapshot.");
        LayerComposition composition;
        scene.syncContent(canvas.root(),context.env().text,canvas.contentRevision(),scale,time);
        scene.updatePose({place,1,time,{},{}});
        scene.uploadAnimations(renderer);
        composition.setEntries(renderer,scene.entries());
        composition.present(renderer);
        renderer.draw(false);
        tools::writePNG(renderer.readback(),out/filename,0,0,side,side,0);
        composition.detach(renderer);
        scene.releaseResources(renderer);
        std::cout<<filename<<std::endl;
    };
    // Keep the UI clock fixed while the offline fixture loads. Each phase
    // samples the real canvas and the native renderer, including its mask.
    // TerraSurfacePreview names its halfway wipe 1.77 s but uses the
    // inverse standard timing curve, including its Float control points.
    constexpr auto ease=d::easing::standard;
    constexpr core::CubicTiming inverse{float(ease.y1),float(ease.x1),float(ease.y2),float(ease.x2)};
    constexpr double commence=1.15;
    const auto middle=modules::MapIntro::reveal+inverse.value(.5)*modules::MapIntro::buildTime;
    const auto phases=[&](d::Canvas& canvas,LayerImageSource& images,const char* prefix,
                          std::initializer_list<int> moments,double shift=0.) {
        const auto start=time-shift;
        for (int ms:moments) {
            time=start+(ms==1770?middle:ms==620?middle-commence:ms/1000.);
            context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,time);
            if(const auto wake=canvas.nextWakeTime(time);wake && *wake<=time)canvas.wake(time);
            const auto path=std::string(prefix)+"-"+std::to_string(ms)+".png";
            shoot(canvas,images,path.c_str());
        }
    };
    const auto press=[&](d::Canvas& canvas,const std::string& id){
        if(!canvas.performAccessibilityAction(id,time)) throw std::runtime_error(id);
    };
    {
        fs::create_directory(out/"WorldMap");
        fs::copy_file(archive,out/"WorldMap"/"operations.json");
        LayerImageSource images({32,40,24*1024*1024,1024});
        modules::WorkModeController work;
        modules::OperationOptions cfg;
        cfg.resources=resources/"WorldMap";
        cfg.dataRoot=out;
        cfg.images=&images;
        cfg.workMode=[&]{return &work;};
        modules::OperationCanvas canvas(context,cfg);
        if(motion) return profileMotion(canvas,context,images,raster,renderer,place,out,time,batch,gpu);
        canvas.show(time);
        canvas.setActive(true,time);
        if(intro) {
            look.reduceMotion=false;
            context.apply(look,time);
            canvas.playEntrance({},time);
            phases(canvas,images,"Terra",{100,140,300,550,800,900,1250,1320,1500,1600,1800,1960,2000,2200,
                                         2400,2600,2800,2850,3150,3700});
            look.reduceMotion=true;
            context.apply(look,time+=.3);
        }
        const auto shot=[&](const char* name){
            time+=2;
            context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,time);
            canvas.wake(time);
            shoot(canvas,images,name);
        };
        shot("overview.png");
        press(canvas,"map.assignment:0");
        shot("P1.png");
        look.language=core::Language::simplifiedChinese;
        context.apply(look,time);
        canvas.rerender();
        shot("P2.png");
        look.language=core::Language::english;
        context.apply(look,time);
        canvas.rerender();
        press(canvas,"map.op:1");
        shot("P3.png");
        canvas.setActive(false,time);
    }
    tests::cacheValleyModel(resources/"OEM",out/"tiles",fixture);
    modules::OEMData data(resources/"OEM",out/"tiles",false);
    const auto settle=[&](modules::OEMCanvas& canvas,bool freeze){
        const auto limit=std::chrono::steady_clock::now()+std::chrono::seconds(25);
        do {
            if(std::chrono::steady_clock::now()>limit)throw std::runtime_error("OEM did not settle");
            if(!freeze)time+=.3;
            context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,time);
            if(data.poll())canvas.dataChanged();
            if(auto wake=canvas.nextWakeTime(time);wake&&*wake<=time)canvas.wake(time);
            if(data.busy())std::this_thread::sleep_for(std::chrono::milliseconds(4));
        }while(data.busy()||(!freeze && canvas.nextWakeTime(time)));
    };
    // Switching out of a 3D scene deliberately transfers its orbit target.
    // Use independent pages, as the Mac reference does for these views.
    for (const bool model : {false,true}) {
        const auto progress=out/"flat.json";
        if(!model) std::ofstream(progress)<<R"({"version":1,"mapViews":{"Valley_4":"2d"}})";
        modules::OEMCanvas canvas(context,data,raster,model ? fs::path{} : progress,[](std::string_view){});
        canvas.show(time);
        canvas.setActive(true,time);
        if(intro && !model) {
            look.reduceMotion=false;
            context.apply(look,time);
            canvas.playEntrance({},time);
            settle(canvas,true);
            phases(canvas,data.images(),"OEM",{100,140,200,300,800,900,1250,1320,1400,1770,1800,1960,2200,
                                              2600,2800,2850,3150,3700});
            look.reduceMotion=true;
            context.apply(look,time+=.3);
        }
        const auto shot=[&](const char* name){
            settle(canvas,false);
            shoot(canvas,data.images(),name);
        };
        if(model) {
            shot("V1.png");
            if(data.modelError() || !data.images().mapBinding("oem:scene")) throw std::runtime_error("Missing 3D scene");
        } else {
            shot("O1.png");
            press(canvas,"oem.filter");
            press(canvas,"oem.filter.section.collection");
            shot("O5.png");
        }
        canvas.setActive(false,time);
    }
    if(!intro)return;

    // TerraSurfacePreview.renderOEMOpening uses Wuling's default 2D camera,
    // Wuling City (WL_2), the regional overview, and the Old Dam (WL_11).
    namespace o=modules::oem_detail;
    const auto* source=data.source();
    std::size_t region=0;
    while(source && region<source->region_count && o::text(source->regions[region].id)!="Wuling")++region;
    if(!source || region==source->region_count)throw std::runtime_error("Missing Wuling");
    const auto& areas=data.areas(region);
    o::Store store(resources/"OEM",out/"tiles",true,tests::modelFixture(fixture));
    const auto release=store.open();
    if(!release)throw std::runtime_error("No offline OEM release");
    look.reduceMotion=false;
    context.apply(look,time);
    enum class Opening { flat,failed,city,overview,delayed };
    // Run failure before caching the dam so it follows the real offline path.
    for(auto view:{Opening::flat,Opening::failed,Opening::city,Opening::overview,Opening::delayed}) {
        const bool flat=view==Opening::flat,overview=view==Opening::overview,city=view==Opening::city;
        const std::string_view area=flat || overview ? "" : city ? "WL_2" : "WL_11";
        if(!flat && view!=Opening::failed) {
            const auto folder=fixture/(overview?"dial":"layer");
            const auto prefix=overview?"region02-":city?"map02_lv002-":"map02_lv011-";
            if(!fs::is_directory(folder) || std::none_of(fs::directory_iterator(folder),fs::directory_iterator{},
                [&](const auto& entry){return entry.path().extension()==".bin" && entry.path().filename().string().starts_with(prefix);})) {
                std::cout<<"Skipping optional Wuling fixture "<<prefix<<"*.bin"<<std::endl;
                continue;
            }
            if(!o::loadModel(store,*release,region,area,{}))throw std::runtime_error("Missing Wuling model");
        }
        fs::path progress;
        if(overview) {
            progress=out/"overview.json";
            std::ofstream(progress)<<R"({"version":1,"overviews":["Wuling"]})";
        }
        modules::OEMCanvas canvas(context,data,raster,progress,[](std::string_view){});
        canvas.show(time);
        press(canvas,"oem.region:"+std::to_string(region));
        if(!area.empty()) {
            const auto row=std::find_if(areas.begin(),areas.end(),[&](const auto& a){return a.id==area;});
            if(row==areas.end())throw std::runtime_error("Missing Wuling area");
            press(canvas,"oem.area:"+std::to_string(row-areas.begin()));
        }
        // Select 2D before any model result is polled so no orbit is transferred.
        canvas.playEntrance({},time);
        canvas.setActive(true,time);
        if(flat)press(canvas,"oem.mapView:1");
        if(view==Opening::delayed) {
            // Defer polling until the UI has spent six seconds waiting for the first frame.
            phases(canvas,data.images(),"OEM-held",{3460,3710,3960,4210,4250,6000});
        } else if(city || overview) {
            // Mac references 05/06 have a cold 3D load. Their header and tabs
            // finish during the wait. Only the map wipe follows the first frame.
            time+=4;
            context.advance(time);
        }
        settle(canvas,true);
        if(flat)phases(canvas,data.images(),"OEM-Wuling",{200,900,1400,1770,2200});
        else if(view==Opening::failed) {
            if(!data.modelError())throw std::runtime_error("Expected offline Old Dam failure");
            phases(canvas,data.images(),"OEM-failed",{4000});
        } else {
            if(data.modelError() || !data.images().mapBinding("oem:scene"))throw std::runtime_error("Missing Wuling frame");
            // The late build starts at delivery minus the 1.15 s commence cue.
            if(view==Opening::delayed)phases(canvas,data.images(),"OEM-delayed",{250,620,1050,2350});
            else phases(canvas,data.images(),city?"OEM-city":"OEM-overview",{1770,2200},commence);
        }
        canvas.setActive(false,time);
    }
}
}
int wmain(int argc,wchar_t** argv) {
    const bool timestamps=argc==8 && std::wstring_view(argv[7])==L"--gpu-timestamps";
    if(timestamps) --argc;
    const bool intro=argc==7 && std::wstring_view(argv[6])==L"--intro";
    const bool batch=argc==7 && std::wstring_view(argv[6])==L"--motion-batch";
    const bool motion=batch || (argc==7 && std::wstring_view(argv[6])==L"--motion");
    if((timestamps && !motion) || (argc!=6 && !intro && !motion) || FAILED(CoInitializeEx(nullptr,COINIT_MULTITHREADED)))return 2;
    int result=0;
    try{capture(argv[1],argv[2],argv[3],argv[4],argv[5],intro,motion,batch,timestamps);}
    catch(const std::exception& error){std::cerr<<error.what()<<'\n';result=1;}
    CoUninitialize();
    return result;
}
