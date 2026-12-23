#include "modules/oem_3d.hpp"
#include "tests/oem_model_fixture.hpp"
#include "tests/map_test_device.hpp"
#include <chrono>
#include <iostream>

using namespace endfield::modules;
using Clock = std::chrono::steady_clock;
static double processTime() {
    FILETIME a{},b{},kernel{},user{};
    if (!GetProcessTimes(GetCurrentProcess(),&a,&b,&kernel,&user)) throw std::runtime_error("Process clock");
    auto seconds=[](FILETIME f){return (double(f.dwHighDateTime)*4294967296.0+f.dwLowDateTime)*1e-7;};
    return seconds(kernel)+seconds(user);
}
int main(int argc,char** argv) try {
    if(argc!=3) return 2;
    oem_detail::Store store(argv[1],{},true,endfield::tests::modelFixture(argv[2]));
    auto release=store.open();
    if (!release) return 3;
    for (std::string_view selection:{"VL_1",""}) {
        auto scene=oem_detail::loadModel(store,*release,release->source.default_region,selection,{});
        if(!scene || scene->meshes.empty()) return 4;
        auto camera=OEMOrbit::fit(*scene);
        // A single orbit can finish within one or two GetProcessTimes
        // ticks. Repeat the same camera path before sampling CPU time.
        constexpr int orbit=120, repeats=32, frames=orbit*repeats;
        const auto target=camera.target;
        endfield::native::MapTestDevice renderer(860);
        auto frame=[&](int index) {
            camera.turn(*scene,.015f,index%60<30?.003f:-.003f,target);
            renderer.render(OEMFrame3D(scene,camera,{}));
        };
        for(int i=0;i<5;i++) frame(i);
        renderer.finish();
        const auto initial=camera;
        renderer.begin();
        const auto start=Clock::now();
        const double cpu=processTime();
        for(int run=0;run<repeats;++run) {
            camera=initial;
            for(int i=0;i<orbit;i++) frame(i);
        }
        const auto gpu=renderer.elapsed();
        const double cpuMs=(processTime()-cpu)*1000/frames;
        const double duration=std::chrono::duration<double,std::milli>(Clock::now()-start).count();
        std::cout<<(selection.empty()?"Overview":"Area")<<" meshes="<<scene->meshes.size()<<" frames="<<frames
                 <<" cpu_ms/frame="<<cpuMs
                 <<" gpu_ms/frame="<<gpu*1000/frames
                 <<" elapsed_ms/frame="<<duration/frames<<std::endl;
    }
    return 0;
} catch(const std::exception& e) { std::cerr<<e.what()<<std::endl; return 1; }
