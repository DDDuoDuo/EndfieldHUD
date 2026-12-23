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
#include <fstream>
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
void capture(const fs::path& shader,const fs::path& resources,const fs::path& archive,const fs::path& out,const fs::path& fixture) {
    if(!fs::create_directory(out)) throw std::runtime_error("Use a fresh output directory");
    Target target;
    if(!target.window || IsWindowVisible(target.window)) throw std::runtime_error("Expected a hidden target");
    Renderer renderer;
    renderer.initialize(target.window,side,side,{Driver::hardware,shader,RenderTarget::offscreenForTests});
    renderer.setCamera(layerViewportProjection(side,side));
    LayerRasterizer raster;
    NativeDesignTextMeasurer text(raster);
    d::Context context(text,nativeUppercase());
    double time=1;
    context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,time);
    d::Context::Appearance look;
    look.reduceMotion=true;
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
    const auto press=[&](d::Canvas& canvas,const char* id){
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
        canvas.show(time);
        canvas.setActive(true,time);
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
    // Switching out of a 3D scene deliberately transfers its orbit target.
    // Use independent pages, as the Mac reference does for these views.
    for (const bool model : {false,true}) {
        const auto progress=out/"flat.json";
        if(!model) std::ofstream(progress)<<R"({"version":1,"mapViews":{"Valley_4":"2d"}})";
        modules::OEMCanvas canvas(context,data,model ? fs::path{} : progress,[](std::string_view){});
        canvas.show(time);
        canvas.setActive(true,time);
        const auto shot=[&](const char* name){
            const auto limit=std::chrono::steady_clock::now()+std::chrono::seconds(25);
            do {
                if(std::chrono::steady_clock::now()>limit)throw std::runtime_error("OEM did not settle");
                time+=.3;
                context.update(d::geometry::baseUnit,scale/d::geometry::baseUnit,time);
                if(data.poll())canvas.dataChanged();
                if(auto wake=canvas.nextWakeTime(time);wake&&*wake<=time)canvas.wake(time);
                if(data.busy())std::this_thread::sleep_for(std::chrono::milliseconds(4));
            }while(data.busy()||canvas.nextWakeTime(time));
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
}
}
int wmain(int argc,wchar_t** argv) {
    if(argc!=6 || FAILED(CoInitializeEx(nullptr,COINIT_MULTITHREADED)))return 2;
    int result=0;
    try{capture(argv[1],argv[2],argv[3],argv[4],argv[5]);}
    catch(const std::exception& error){std::cerr<<error.what()<<'\n';result=1;}
    CoUninitialize();
    return result;
}
