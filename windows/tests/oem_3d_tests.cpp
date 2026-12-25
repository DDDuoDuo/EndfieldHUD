#include "modules/oem_3d.hpp"
#include "modules/oem_routes.hpp"
#include "modules/oem_markers.hpp"
#include "native/layer_image_source.hpp"
#include "tests/oem_model_fixture.hpp"

#include "tests/map_test_device.hpp"
#include "modules/map_canvas.hpp"
#include <iostream>
#include <numbers>
#include <cmath>

namespace {
using namespace endfield::modules;
using endfield::native::MapTestDevice;
constexpr unsigned side=unsigned(MapCanvas::mapFrame.width);

void check(bool ok,const char* name) {
    if (!ok) throw std::runtime_error(name);
}

std::size_t pixelAt(endfield::core::Point point) {
    const auto p=MapCanvas::local(point);
    return (std::size_t(p.y)*side+std::size_t(p.x))*4;
}

void picking(MapTestDevice& painter) {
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
    scene->indexSurfaces();
    auto camera=OEMOrbit::fit(*scene);
    const endfield::core::Point middle{295,304};
    OEMFrame3D frame(scene,camera,{});
    painter.render(frame);
    const auto image=painter.read();
    check(frame.area(middle)=="front","Pick the front area");
    const auto pixel=pixelAt(middle);
    check(image[pixel]==128 && image[pixel+1]==79 &&
          image[pixel+2]==216,"Use the model texture");
    check(!frame.visible({0,0,-4}) && frame.visible({0,0,4}),"Hide labels behind nearer floors");
    const auto pivot=frame.pivot(middle);
    check(std::abs(pivot.z-4)<.01f,"Unproject the visible floor for a turn");
    camera.turn(*scene,.2f,.1f,pivot);
    camera.zoom(*scene,1.5,pivot);
    const auto after=camera.project(pivot);
    check(std::hypot(after.x-middle.x,after.y-middle.y)<.001,"Keep the pivot under the pointer");
    auto sample=OEMOrbit::interpolate(frame.camera,camera,.5);
    check(sample.yaw>frame.camera.yaw && sample.yaw<camera.yaw,"A floor change interpolates the orbit");
    OEMStyle3D style;
    style.floor=-1;
    OEMFrame3D back(scene,frame.camera,style);
    painter.render(back);
    check(back.area(middle)=="back" && painter.read()[pixel]==0x11,"Hidden tiers do not draw or capture picks");
    painter.render(frame);
    check(painter.read()==image,"Replay the original camera and tier without stale pixels");
}

void overviewMaterials(MapTestDevice& painter) {
    auto scene=std::make_shared<OEMModel>();
    scene->overview=true;
    scene->minimum={-5,-5,-1};
    scene->maximum={5,5,1};
    scene->textures.push_back({1,1,{255,0,0,255},true});
    // Deliberately insert the light before the dark terrain it belongs on.
    for (const bool light:{true,false}) {
        auto& mesh=scene->meshes.emplace_back();
        mesh.area="level";
        mesh.texture=0;
        mesh.vertices={{{-5,-5,0},{0,0,1},.5f},{{5,-5,0},{0,0,1},.5f},{{0,5,0},{0,0,1},.5f}};
        mesh.indices={0,1,2};
        auto s=std::make_shared<OEMOverviewStyle>();
        s->order=light?6:0;
        s->kind=light?OEMOverviewStyle::Kind::plate:OEMOverviewStyle::Kind::contour;
        s->additive=light;
        auto& values=s->values;
        values.colourA=light?std::array<float,4>{0,.3f,0,1}:std::array<float,4>{.5f,.5f,.5f,1};
        values.axis={0,0,1,0};
        values.contourA={1,.8f,.1f,24};
        values.contourB={0,1,0,0};
        values.contourC={1,1,1,.4f};
        values.look={light?.5f:.75f,1,0,0};
        mesh.overviewStyle=s;
    }
    painter.render(OEMFrame3D(scene,OEMOrbit::fit(*scene),{}));
    const auto frame=painter.read();
    const auto at=pixelAt({295,304});
    check(std::abs(frame[at]-38)<=1 && std::abs(frame[at+1]-76)<=2 &&
          std::abs(frame[at+2]-38)<=1 && std::abs(frame[at+3]-191)<=1,
          "Contour ramps only tint height lines and additive plates preserve coverage");
}

void levelLayers(MapTestDevice& painter) {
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
    scene->indexSurfaces();
    check(scene->surfaceHeight({0,3,0},1)==0 && scene->surfaceHeight({0,3,0},2)==6 &&
          scene->surfaceHeight({0,3,0},-1)==6 && scene->surfaceHeight({30,3,30},1)==3,
          "Channel-only points use their own tier, then the highest floor, then the flat anchor");
    OEMFrame3D all(scene,camera,{});
    painter.render(all);
    const auto shaded=painter.read();
    OEMStyle3D style;
    style.floor=1;
    OEMFrame3D first(scene,camera,style);
    painter.render(first);
    const auto top=painter.read();
    // Key light (-550,670,460) casts the platform's shadow onto this
    // off-centre sample of the ground, clear of the platform itself.
    const auto at=pixelAt(camera.project({6*550.f/670,0,-6*460.f/670}));
    check(top[at]>shaded[at]+15,"Ghost slabs stop casting shadows");
    const auto middle=camera.project({});
    check(all.area(middle)=="platform" && first.area(middle)=="floor","Ghost slabs do not capture picks");

    // A 50-point icon beneath a 40-point platform remains visible around
    // its edge. The hidden anchor must not become interactive.
    endfield::native::LayerImageSource images;
    const std::uint8_t red[]={255,0,0,255};
    auto marks=std::make_shared<OEMMarkerFrame>();
    auto& icon=marks->visible.emplace_back();
    icon.center=middle;
    icon.symbol.bare=true;
    icon.symbol.icon=images.publish("red",1,1,1,red);
    icon.anchor=OEMVec3{};
    auto marked=all;
    marked.markers=marks;
    painter.render(marked);
    const auto clipped=painter.read();
    const auto center=pixelAt(middle),rim=pixelAt({middle.x+23,middle.y});
    check(!all.visible(*icon.anchor,1.6f) && clipped[center]==shaded[center] &&
          clipped[rim]==255 && clipped[rim+1]==0,"Solid floors clip only occluded sprite pixels");
    icon.anchor.reset();
    painter.render(marked);
    check(painter.read()[center]==255,"A spread ring always appears over the floor");
    style.hiddenLinks.insert(path.kind);
    OEMFrame3D hidden(scene,camera,style);
    painter.render(hidden);
    check(painter.read()!=top && hidden.area(middle)==first.area(middle),"Mechanism paths only affect colour");
    painter.render(all);
    check(painter.read()==shaded,"Switching back restores the original shadow map");
}

void markerSprites(MapTestDevice& renderer) {
    endfield::native::LayerImageSource images;
    const std::uint8_t red[]={255,0,0,255}, blue[]={0,0,255,255};
    OEMMarkerFrame pass;
    const auto pixel=pixelAt(MapCanvas::mapCenter);
    OEMMarkerFrame::Symbol symbol;
    symbol.bare=true;
    symbol.icon=images.publish("red",1,1,1,red);
    pass.visible.push_back({MapCanvas::mapCenter,symbol});
    symbol.icon=images.publish("blue",1,1,1,blue);
    pass.visible.push_back({MapCanvas::mapCenter,symbol});
    renderer.render(pass);
    const auto overlap=renderer.read();
    check(overlap[pixel]==0 && overlap[pixel+2]==255,"Marker draw order and source channels");
    pass.visible.pop_back();
    auto& item=pass.visible.front();
    item.symbol.grey=true;
    item.symbol.collected=true;
    renderer.render(pass);
    const auto faded=renderer.read();
    check(faded[pixel]==faded[pixel+1] && faded[pixel+1]==faded[pixel+2] &&
          std::abs(int(faded[pixel+3])-128)<=1,"Off-floor ink desaturates before collected opacity");
    item.symbol.collected=false;
    item.symbol.goal=true;
    item.center.x+=60;
    renderer.render(pass);
    const auto moved=renderer.read();
    const auto other=pixelAt(item.center);
    check(moved[pixel+3]==0 && moved[other]==0 && moved[other+1]==255 && moved[other+2]==255,
          "Moved goal uses the same original icon, inverted, with no stale pixels");
}

void animatedRoutes(MapTestDevice& renderer) {
    using Style=OEMRoute::Style;
    const std::vector<OEMRoute> records{
        {"ore","",{{Style::trail,{{-90,0},{-30,0},{30,0},{90,0}}}}},
        {"chest","",{{Style::unlock,{{0,-80},{-60,-150}}},
                     {Style::unlock,{{0,-80},{60,-150}}},
                     {Style::unlock,{{0,-80},{0,-160}}}}}
    };
    OEMRouteFrame pass;
    pass.scale=1;
    pass.plan=std::make_shared<OEMRoutePlan>(records,std::array<std::string,2>{"ore","chest"},16);
    check(pass.plan->strokes==4 && pass.plan->pieces.size()==7 && pass.plan->bands && pass.plan->bubbles,
          "Only one stage for the three helpers and the trail");
    for (std::size_t i=1;i<=3;++i) check(pass.plan->pieces[i].begin==0,"Helpers draw together");
    const auto center=pixelAt({295,304});
    renderer.render(pass);
    check(renderer.read()[center+3]==0,"A route starts with the line hidden");
    pass.elapsed[0]=pass.plan->duration[0]*.1;
    renderer.render(pass);
    auto early=renderer.read();
    check(early[pixelAt({217,304})+3]>180 && early[center+3]==0,"The trail draws in from its origin");
    pass.elapsed[0]=pass.plan->duration[0]+1.55*.5;
    renderer.render(pass);
    const auto still=renderer.read();
    check(still[center]>220 && still[center+1]>190,"A settled trail without idle motion is yellow");
    pass.bands=true;
    renderer.render(pass);
    const auto moving=renderer.read();
    check(moving[center]>160 && moving[center+1]<70,"The idle band crosses the middle at half a cycle");
    pass.elapsed[0]+=1.55*.25;
    renderer.render(pass);
    check(renderer.read()[center+1]>190,"The band moves on without changing geometry");
}

void packaged(MapTestDevice& renderer,const std::filesystem::path& resources,const std::filesystem::path& fixture) {
    namespace o=oem_detail;
    o::Store store(resources,{},true,endfield::tests::modelFixture(fixture));
    auto release=store.open();
    check(bool(release),"Open the packaged channel");
    for (std::string_view selection:{"VL_1",""}) {
        auto scene=o::loadModel(store,*release,release->source.default_region,selection,{});
        check(scene && !scene->meshes.empty() && scene->overview==selection.empty(),"Decode level and overview");
        auto camera=OEMOrbit::fit(*scene);
        check(camera.scale>0 && std::isfinite(camera.scale),"Fit SDK geometry");
        renderer.render(OEMFrame3D(scene,camera,{}));
        const auto frame=renderer.read();
        std::size_t painted=0;
        for (std::size_t i=3;i<frame.size();i+=4) if (frame[i]) ++painted;
        check(painted>256,"The packaged model produces a nonempty depth-tested image");
        const auto target=camera.target;
        camera.turn(*scene,-.34f,.17f,target);
        renderer.render(OEMFrame3D(scene,camera,{}));
        check(renderer.read()!=frame,
              "Orbiting real model geometry changes its visibility");
    }
}
}

int main(int argc,char** argv) {
    try {
        MapTestDevice renderer(side,true); // WARP also exercises this on a GPU-less CI host.
        picking(renderer);
        overviewMaterials(renderer);
        levelLayers(renderer);
        markerSprites(renderer);
        animatedRoutes(renderer);
        if (argc==3) packaged(renderer,argv[1],argv[2]);
        std::cout << "OEM 3D checks passed\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "OEM 3D: " << error.what() << '\n';
        return 1;
    }
}
