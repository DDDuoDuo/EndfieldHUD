#include "modules/oem_3d.hpp"
#include "tests/oem_model_fixture.hpp"

#include <chrono>
#include <iostream>
#include <numbers>
#include <thread>

namespace {
using namespace endfield::modules;
using namespace std::chrono_literals;

void check(bool ok,const char* name) {
    if (!ok) throw std::runtime_error(name);
}

std::unique_ptr<OEMFrame3D> render(OEMRenderer3D& painter,std::shared_ptr<const OEMModel> scene,
                                   const OEMOrbit& camera,OEMStyle3D style={},bool moving=false) {
    painter.submit(scene,camera,style,moving);
    const auto timeout=std::chrono::steady_clock::now()+15s;
    while (std::chrono::steady_clock::now()<timeout) {
        if (auto frame=painter.poll()) {
            check(frame->model==scene,"Late work from another model cannot replace the chosen scene");
            return frame;
        }
        std::this_thread::sleep_for(2ms);
    }
    throw std::runtime_error("3D frame did not land");
}

void picking() {
    // Two intersecting screen silhouettes at different depths. Paint the
    // farther one last to catch painter's-order rendering without a z buffer.
    auto scene=std::make_shared<OEMModel>();
    scene->minimum={-10,-10,-10};
    scene->maximum={10,10,10};
    scene->overview=true;
    for (const int z:{4,-4}) {
        auto& mesh=scene->meshes.emplace_back();
        mesh.vertices={{{-5,-5,float(z)},{0,1,0}},{{5,-5,float(z)},{0,1,0}},{{0,5,float(z)},{0,1,0}}};
        mesh.indices={0,1,2};
        mesh.area=z>0?"front":"back";
        mesh.floor=z>0?1:-1;
        mesh.rgb=z>0?0xffffff:0x112233;
        if (z>0) mesh.texture=0;
    }
    scene->textures.push_back({1,1,{128,79,216,255},true});
    OEMRenderer3D painter;
    auto camera=OEMOrbit::fit(*scene);
    const endfield::core::Point middle{295,304};
    auto frame=render(painter,scene,camera);
    check(frame->side==860 && frame->area(middle)=="front","Pick the front area");
    const auto pixel=frame->sample(middle).value();
    check(frame->pixels[pixel*4]==128 && frame->pixels[pixel*4+1]==79 &&
          frame->pixels[pixel*4+2]==216,"Use the model texture");
    check(!frame->visible({0,0,-4}) && frame->visible({0,0,4}),"Hide labels behind nearer floors");
    const auto pivot=frame->pivot(middle);
    check(std::abs(pivot.z-4)<.01f,"Unproject the visible floor for a turn");
    camera.turn(*scene,.2f,.1f,pivot);
    camera.zoom(*scene,1.5,pivot);
    const auto after=camera.project(pivot);
    check(std::hypot(after.x-middle.x,after.y-middle.y)<.001,"Keep the pivot under the pointer");
    auto sample=OEMOrbit::interpolate(frame->camera,camera,.5);
    check(sample.yaw>frame->camera.yaw && sample.yaw<camera.yaw,"A floor change interpolates the orbit");
    OEMStyle3D style;
    style.floor=-1;
    auto back=render(painter,scene,frame->camera,style,true);
    check(back->side==430 && back->area(middle)=="back","Moving resolution and floor visibility");
    painter.submit(scene,camera,{},false);
    painter.cancel();
    check(!painter.poll(),"Cancel retires outstanding frames");
}

void levelLayers() {
    auto scene=std::make_shared<OEMModel>();
    scene->minimum={-20,0,-20};
    scene->maximum={20,6,20};
    for (int floor:{1,2}) {
        const float r=floor==1?20.f:2.f,y=floor==1?0.f:6.f;
        auto& m=scene->meshes.emplace_back();
        m.vertices={{{-r,y,-r},{0,1,0}},{{r,y,-r},{0,1,0}},{{r,y,r},{0,1,0}},{{-r,y,r},{0,1,0}}};
        m.indices={0,1,2,0,2,3};
        m.area=floor==1?"floor":"platform";
        m.floor=floor;
        m.rgb=0xb0bfc0;
    }
    auto& path=scene->links.emplace_back();
    path.kind="mechanismPaths";
    path.positions={{-10,1,12},{10,1,12}};
    path.floors={1};
    OEMOrbit camera;
    camera.elevation=std::numbers::pi_v<float>/2;
    camera.scale=10;
    OEMRenderer3D painter;
    auto all=render(painter,scene,camera);
    OEMStyle3D style;
    style.floor=1;
    auto first=render(painter,scene,camera,style);
    // Key light (-550,670,460) casts the platform's shadow onto this
    // off-centre sample of the ground, clear of the platform itself.
    const auto at=all->sample(camera.project({6*550.f/670,0,-6*460.f/670})).value();
    check(first->pixels[at*4]>all->pixels[at*4]+15,"Ghost slabs stop casting shadows");
    const auto middle=camera.project({});
    check(all->area(middle)=="platform" && first->area(middle)=="floor","Ghost slabs do not capture picks");
    style.hiddenLinks.insert(path.kind);
    auto hidden=render(painter,scene,camera,style);
    check(hidden->pixels!=first->pixels && hidden->depth==first->depth,"Mechanism paths only affect colour");
}

void packaged(const std::filesystem::path& resources,const std::filesystem::path& fixture) {
    namespace o=oem_detail;
    o::Store store(resources,{},true,endfield::tests::modelFixture(fixture));
    auto release=store.open();
    check(bool(release),"Open the packaged channel");
    OEMRenderer3D renderer;
    for (std::string_view selection:{"VL_1",""}) {
        auto scene=o::loadModel(store,*release,release->source.default_region,selection,{});
        check(scene && !scene->meshes.empty() && scene->overview==selection.empty(),"Decode level and overview");
        auto camera=OEMOrbit::fit(*scene);
        check(camera.scale>0 && std::isfinite(camera.scale),"Fit SDK geometry");
        auto frame=render(renderer,scene,camera);
        std::size_t painted=0;
        for (std::size_t i=0;i<frame->depth.size();++i)
            if (std::isfinite(frame->depth[i]) && frame->pixels[i*4+3]) ++painted;
        check(painted>256,"The packaged model produces a nonempty depth-tested image");
        const auto target=camera.target;
        camera.turn(*scene,-.34f,.17f,target);
        auto turned=render(renderer,scene,camera);
        check(turned->depth!=frame->depth && turned->pixels!=frame->pixels,
              "Orbiting real model geometry changes its visibility");
    }
}
}

int main(int argc,char** argv) {
    try {
        picking();
        levelLayers();
        if (argc==3) packaged(argv[1],argv[2]);
        std::cout << "OEM 3D checks passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "OEM 3D: " << error.what() << '\n';
        return 1;
    }
}
