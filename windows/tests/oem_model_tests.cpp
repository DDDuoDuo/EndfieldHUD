#include "tests/oem_model_fixture.hpp"
#include <chrono>
#include <iostream>
#include <thread>

namespace {
namespace o=endfield::modules::oem_detail;
namespace site=endfield::native::oem;
namespace fs=std::filesystem;
using namespace std::chrono_literals;
using endfield::modules::OEMModel;
using endfield::modules::OEMData;
unsigned checks{};
void check(bool pass,std::string_view reason) {
    if (!pass) throw std::runtime_error(std::string(reason));
    ++checks;
}
template<class F> void rejected(F fn,std::string_view reason) {
    try { fn(); } catch (const std::exception&) { ++checks; return; }
    throw std::runtime_error(std::string(reason));
}
std::size_t region(const o::Release& release,std::string_view id) {
    for (std::size_t i=0;i<release.source.region_count;++i)
        if (o::text(release.source.regions[i].id)==id) return i;
    throw std::runtime_error("Missing region");
}
void drain(OEMData& data) {
    auto deadline=std::chrono::steady_clock::now()+20s;
    while (data.busy()) {
        data.poll();
        if (std::chrono::steady_clock::now()>deadline) throw std::runtime_error("Model job did not settle");
        std::this_thread::sleep_for(2ms);
    }
}
void paths() {
    OEMModel scene;
    const auto rows=o::Json::parse(R"([
        {"id":"1","kind":"launch","floors":[0],"positions":[[0,0,0],[10,0,0]],"apex":3},
        {"id":"2","kind":"jumpMachine","floors":[0],"positions":[[1,1,0]]},
        {"id":"3","kind":"zipline","floors":[0],"positions":[[0,0,0],[5,3,0]]},
        {"id":"4","kind":"bridge","floors":[0],"positions":[[0,0,0],[0,0,0],[10,0,0]]}
    ])");
    o::model::links(scene,rows,{{0,0}});
    check(scene.links.size()==4 && scene.links[0].marks.size()==2 && scene.links[0].positions.size()==25 &&
          std::abs(scene.links[0].positions[12].y-4.8f)<.001f,"Launch samples pass through the game-space apex");
    check(scene.links[1].positions.size()==17 && scene.links[1].marks.size()==1,"Single jump machine has a ring");
    check(scene.links[2].marks.size()==2 && std::abs(scene.links[2].positions[0].y-.4f)<.001f,"Zipline anchors are raised");
    check(scene.meshes.size()==2 && scene.meshes.back().vertices.size()==4 && scene.meshes.back().indices.size()==6 &&
          scene.meshes.front().indices.size()==24,"A deck skips coincident points and closes all four edges");
}

void offline(const fs::path& resources) {
    const auto path=std::string(site::overviewPrefix);
    check(site::allowed(path+"atlos-wuling.json") && site::allowed(path+"region01-8ae85e82c68c.bin")
        && site::allowed(path+"textures/"+std::string(64,'a')+".webp"),"Accept pinned overview paths");
    check(!site::allowed(path+"../scripts.js") && !site::allowed(path+"region01-deadbeef.bin") &&
        !site::allowed(path+"textures/"+std::string(64,'g')+".webp"),"Reject arbitrary CDN requests");
    auto bad=o::Json::parse(o::read(resources/"Atlos"/"layers.json",1<<20));
    bad["levels"]["map01_lv001"]["terrain"]["path"]="/map/../../model.bin";
    rejected([&]{ o::layerCatalog(bad); },"Reject altered SDK paths");
    OEMModel squeeze;
    squeeze.level="indie_dg007";
    auto p=squeeze.scene({12,2140,6});
    check(p.y==640 && p.z==-6 && squeeze.game(p).y==2140,"Marker Stone squeeze and game orientation");
    OEMData data(resources,{},false);
    data.start();
    drain(data);
    auto* source=data.source();
    check(source && data.modelAvailable(source->default_region,"VL_1"),"Recognize the SDK catalog on bundled releases");
    auto valley=source->default_region;
    check(data.modelAvailable(valley) && !data.modelAvailable(valley,"WL_1"),"Only matching areas are selectable");
    auto interior=data.modelPlace(" MAP02 ","INDIE_DG007",{});
    check(interior && interior->exact && interior->area=="WL_4" && data.modelAvailable(interior->region,interior->level),
          "Resolve interiors directly by SDK level");
    auto ship=data.modelPlace("base01","",{});
    check(ship && ship->level=="base01_lv001" && !data.modelPlace("map01",ship->level,{}),
          "Resolve single-level maps and reject mismatched readings");
    check(!data.model(valley,"VL_1") && data.busy(),"An area request starts asynchronously");
    data.cancelModel();
    drain(data);
    check(!data.modelError(),"Cancelling suppresses stale results");
    data.model(valley);
    drain(data);
    check(data.modelError() && data.source()==source && !data.error(),"An uncached model leaves the 2D map open offline");
    data.idle();
}
void geometry(const OEMModel& model) {
    check(model.maximum.x>model.minimum.x && model.maximum.z>model.minimum.z && !model.meshes.empty(),
          "Finite, non-empty scene bounds");
    for (const auto& mesh:model.meshes) {
        check(mesh.indices.size()%3==0 && std::all_of(mesh.indices.begin(),mesh.indices.end(),
            [&](auto i){return i<mesh.vertices.size();}),"Indices address a complete triangle mesh");
        check(std::all_of(mesh.vertices.begin(),mesh.vertices.end(),[](auto& v) {
            auto p=v.position,n=v.normal;
            return std::isfinite(p.x+p.y+p.z+n.x+n.y+n.z+v.u+v.v);
        }),"Scene values are finite");
        check(mesh.texture<0 || std::size_t(mesh.texture)<model.textures.size(),"Texture references resolve");
    }
    for (const auto& image:model.textures)
        check(image.width && image.height && image.rgba.size()==4ull*image.width*image.height,"Decoded texture extent");
}
void fixtures(const fs::path& resources,const fs::path& directory) {
    auto files=endfield::tests::modelFixture(directory);
    o::Store store(resources,{},true,files);
    auto release=store.open();
    check(release && release->layers.levels.size()==22,"Load the full Mac layer catalog");
    for (auto id:{"map01_lv001","map02_lv002","map02_lv003","map02_lv010","map02_lv011",
                 "indie_dg016","dung01_wrdg001","base01_lv001"}) {
        std::cout<<"SDK "<<id<<'\n';
        auto place=o::resolvePlace(*release,"",id,{});
        check(place.has_value(),"Resolve a fixture's region");
        auto area=o::loadModel(store,*release,place->region,id,{});
        check(!area->overview && area->level==id && !area->points.empty(),"Decoded SDK area with point placement");
        geometry(*area);
        const bool alone=std::none_of(area->portals.begin(),area->portals.end(),
            [&](const auto& portal){return portal.area==area->area;});
        for (const auto& point:release->regions[place->region].points) {
            if (point.area!=area->area) continue;
            const auto found=area->points.find(point.id);
            check(found!=area->points.end() || !alone,"An unambiguous channel point is visible in the level");
            if (found==area->points.end()) continue;
            const auto ground=area->game(found->second.position);
            // The open city uses Wuling's chart. Its interior shares WL_2
            // but uses the subregion transform, as do the other local scenes.
            const auto chart=area->level=="map02_lv002"?hud_str_t{}:hud_str_t{o::bytes(point.area),point.area.size()};
            hud_oem_projection_t request{place->region,chart,{},{},point.position,HUD_OEM_MAP_TO_GAME};
            hud_oem_position_t expected{};
            check(hud_oem_project(&release->source,&request,1,&expected)==HUD_STATUS_OK,"Project the reference chart");
            check(std::abs(ground.x-expected.position.x)<.005 && std::abs(ground.z-expected.position.y)<.005 &&
                  (!point.height || std::abs(ground.y-*point.height)<.005),
                  "3D points track current channel coordinates and elevation");
        }
        if (area->level=="map02_lv002") {
            check(std::any_of(area->links.begin(),area->links.end(),[](auto& link){
                return link.kind=="mechanismPaths" && link.positions.size()>1;
            }),"Display mechanism paths without moving resting bodies");
            check(std::any_of(area->meshes.begin(),area->meshes.end(),[](auto& mesh){
                return mesh.mechanism && !mesh.tiers.empty();
            }),"Mechanisms retain their floor visibility");
        }
        if (area->level=="map01_lv001") {
            auto v=area->game(area->points.at("2100000031").position);
            check(std::abs(v.x+380.614f)<.001f && std::abs(v.y-107.561f)<.001f &&
                std::abs(v.z+398.66f)<.001f,"Area placement round-trips a known point");
            check(!area->portals.empty() && !area->labels.empty() && !area->links.empty(),"Matching Atlos annotations");
            using endfield::core::Language;
            check(area->tiers()==std::vector<int>{2,1,0,-1,-2},"Floor strip orders M between L1 and B1");
            check(area->points.at("2100010280").tier==2,"Use the 3D level's own floor for markers");
            const auto shown=area->shownNames(0,Language::english);
            check(std::any_of(shown.begin(),shown.end(),[](const auto* name) {
                return name->target=="map01_lv002" && name->text(Language::english)=="Valley Pass" &&
                       name->bearing.x<0 && name->bearing.z<0;
            }),"An unnamed portal takes the area title and its own arrow direction");
            check(std::any_of(shown.begin(),shown.end(),[](const auto* name) {
                return name->floor==-1 && name->text(Language::english)=="Lab Passageway";
            }),"The main view includes named floors alongside ground labels");
            const auto picked=area->shownNames(2,Language::english);
            check(!picked.empty() && std::all_of(picked.begin(),picked.end(),[](const auto* name) {
                return name->floor==2;
            }),"A picked floor shows only that tier's labels");
            check(std::any_of(area->meshes.begin(),area->meshes.end(),[](auto& mesh){return mesh.landmark;}),
                  "SDK landmark parts");
        }
    }
    for (std::string_view id:{"Valley_4","Wuling","Dijiang"}) {
        std::cout<<"Overview "<<id<<'\n';
        auto scene=o::loadModel(store,*release,region(*release,id),"",{});
        geometry(*scene);
        check(scene->overview && !scene->labels.empty() && (id=="Dijiang" || !scene->textures.empty()),"Diorama draws the mounted model");
        if (id=="Wuling")
            check(std::any_of(scene->textures.begin(),scene->textures.end(),[](auto& t){return t.clamps;}),
                  "Wuling uses sampler.wrapU for the contour ramp");
    }
    auto valley=release->source.default_region;
    for (auto pattern:{".bin",".webp"}) {
        o::Store damaged(resources,{},true,[&](std::string_view url,std::size_t cap,std::stop_token stop) {
            auto body=files(url,cap,stop);
            if (!body.empty() && url.ends_with(pattern)) body.back()^=1;
            return body;
        });
        auto selection=std::string_view(pattern)==".bin"?"VL_1":"";
        rejected([&]{ o::loadModel(damaged,*release,valley,selection,{}); },"Reject corrupted mesh and texture payloads");
    }
}
}
int main(int argc,char** argv) {
    try {
        check(argc==2 || argc==3,"Expected Resources/OEM and optional Tests/Fixtures/OEM");
        auto resources=fs::absolute(argv[1]).lexically_normal();
        paths();
        offline(resources);
        if (argc==3) fixtures(resources,argv[2]);
        std::cout<<"PASS "<<checks<<" isolated OEM model checks\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr<<"OEM model after "<<checks<<" checks: "<<e.what()<<'\n';
        return 1;
    }
}
