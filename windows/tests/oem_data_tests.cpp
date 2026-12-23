#include "modules/oem_data_source.hpp"
#include "core/data/data_store.hpp"
#include "core/data/sha256.hpp"
#include "native/layer_image_source.hpp"
#include "native/oem_transport.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <filesystem>
#include <iostream>
#include <set>
#include <stdexcept>
#include <thread>

namespace {
namespace modules = endfield::modules;
namespace o = modules::oem_detail;
namespace site = endfield::native::oem;
using endfield::core::Language;
using namespace std::chrono_literals;

unsigned checks{};
void check(bool passed, const char* reason) {
    if (!passed) throw std::runtime_error(reason);
    ++checks;
}

void drain(modules::OEMData& data) {
    auto deadline=std::chrono::steady_clock::now()+15s;
    while (data.busy()) {
        data.poll();
        if (std::chrono::steady_clock::now() > deadline) throw std::runtime_error("OEM jobs did not drain");
        std::this_thread::sleep_for(2ms);
    }
}

void website() {
    const std::string index=std::string(site::entryPrefix)+"1a_-7.js";
    check(o::entryScript("<script src=\""+index+"\"></script>")==index,"Read the site's hashed entry script");
    const auto css=std::string(site::entryPrefix)+"CH5hzSo-SkrV.css";
    check(o::entryScript(index+" "+css)==index && o::entryScript(css+" "+index)==index,
          "The stylesheet in the production deployment cannot hide its unique entry script");
    check(o::entryScript(index+" "+index).size()==index.size(), "Ignore repeated entries for the same script");
    check(o::entryScript(index+" "+std::string(site::entryPrefix)+"2.js").empty(),"Refuse an ambiguous deployment");
    check(!site::allowed("http://data.opendfieldmap.org/channels/stable.json")
          && !site::allowed("https://data.opendfieldmap.org.evil.test/path")
          && !site::allowed(std::string(site::dataHost)+"../private")
          && !site::allowed(std::string(site::dataHost)+"%2e%2e/script")
          && !site::allowed(std::string(site::satellitePrefix)+"area/script/1/0_3.webp?v=key"),
          "Reject untrusted URLs");
    check(site::allowed(std::string(site::satellitePrefix)+"Valley_4/night/1/-2_3.webp?v=abcXYZ"),
          "A real sparse night tile is allowed");
    auto source=R"(satellite:{Valley_4:"a1"};JSON.parse('{"Valley_4":{"0":{"light":{"0":[1,3]},"night":{"0":[1,3]}}}}'))";
    auto normalized=o::satelliteTables(source);
    const auto parsed=o::Json::parse(normalized);
    check(parsed["Valley_4"]["version"].string()=="a1" &&
          parsed["Valley_4"]["coverage"]["0"]["M"]["0"].array().size()==2,
          "Normalize matching daytime and night coverage for Rust");
    check(o::satelliteTables(R"(satellite:{Valley_4:"a1"};JSON.parse('{"Valley_4":{"0":{"light":{"0":[1,2]},"night":{"0":[1,3]}}}}'))").empty(),
          "Reject incomplete coverage");
}

void disk(const std::filesystem::path& root, const std::filesystem::path& build) {
    namespace fs=std::filesystem;
    struct Cache {
        fs::path path;
        std::string asset;
        ~Cache() {
            std::error_code error;
            for (auto name : {"channel.json","channel.json.lock","satellite.json","satellite.json.lock"})
                fs::remove(path/name,error);
            if (!asset.empty()) {
                fs::remove(path/asset,error);
                fs::remove(path/(asset+".lock"),error);
            }
            fs::remove(path,error);
        }
    };
    auto path=build/("oem-test-"+ehud::data::makeUUID());
    check(fs::create_directory(path), "Create an isolated map cache");
    Cache cleanup{path,{}};
    // Only the in-memory channel and label file can be returned by this store.
    std::string channel, labelURL, labels;
    unsigned attempts{};
    o::Store store(root,path,true,[&](std::string_view url,std::size_t,std::stop_token) {
        if (url.ends_with("/channels/stable.json")) return channel;
        if (url==labelURL) { ++attempts; return labels; }
        return std::string{};
    });
    auto packaged=store.open();
    check(packaged && !packaged->tables.empty() && !packaged->bundledScript.empty(), "Read the bundled deployment");
    auto script=std::string(site::entryPrefix)+"Fixture.js";
    auto tables=o::Json::parse(packaged->tables);
    tables["Valley_4"]["version"]="fixture1";
    o::Json record(o::Json::Object{{"script",script},{"bundled",packaged->bundledScript},{"tables",tables}});
    store.save("satellite.json",record.encode(),1<<20);
    check(store.open()->script==script, "Restore a different satellite deployment after reopening");
    record["tables"].erase("Valley_4");
    store.save("satellite.json",record.encode(),1<<20);
    check(store.open()->script==packaged->script,"Reject a cached update missing a region");
    store.save("channel.json","{}",1<<20);
    check(store.open()->channel==packaged->channel,"Ignore a damaged channel record");
    const auto pointer=o::Json::parse(packaged->channel);
    auto manifest=o::Json::parse(o::read(root/"data"/(pointer["manifest"]["sha256"].string()+".json"),1<<20));
    manifest["generatedAt"]="2000-01-01T01:00:00.000Z";
    store.save("channel.json",manifest.encode(),1<<20);
    check(store.open()->channel==packaged->channel,"Prefer a newer bundled release over an older cache");

    // A transient failure of one referenced overlay must preserve a working
    // channel. When no prior release exists, the base map can still open.
    store.save("channel.json",packaged->channel,1<<20);
    fs::last_write_time(path/"channel.json",fs::file_time_type::clock::now()-25h);
    manifest["generatedAt"]="2099-01-01T01:00:00.000Z";
    auto regions=manifest["regions"].array();
    auto& file=regions.front()["labels"];
    const auto payload=o::read(root/"data"/(file["sha256"].string()+".json"),1<<20)+" ";
    const auto digest=ehud::data::Sha256::hex(payload);
    cleanup.asset=digest+".json";
    file["sha256"]=digest;
    file["bytes"]=static_cast<std::int64_t>(payload.size());
    labelURL=std::string(site::dataHost)+file["path"].string().substr(1);
    manifest["regions"]=std::move(regions);
    channel=manifest.encode();
    check(store.update(packaged,{})==packaged && attempts==1 && store.cached("channel.json",1<<20)==packaged->channel,
          "A failed overlay leaves the working release and disk channel intact");
    auto partial=store.update({},{});
    check(partial && !partial->overlaysComplete && store.cached("channel.json",1<<20)==packaged->channel,
          "A partial fallback remains in memory only");
    labels=payload;
    auto recovered=store.update(partial,{});
    check(recovered && recovered->overlaysComplete && attempts==3 && !recovered->regions.front().labels.empty()
          && store.cached("channel.json",1<<20)==channel,"Retry the missing label even for the same channel");
}

void snapshot(const std::filesystem::path& root) {
    modules::OEMData data(root,{},false);
    check(!data.source() && !data.busy(),"Construction performs no work");
    data.start();
    data.start();
    drain(data);
    auto spec=data.source();
    check(spec && !data.error() && spec->region_count>=4,"Open and verify the packaged channel without a network");
    auto index=spec->default_region;
    const auto& r=spec->regions[index];
    check(o::text(r.id)=="Valley_4" && r.satellite, "The default region has satellite imagery");
    data.select(index);
    check(data.regionName(index,Language::english)=="Valley IV" && data.areaName(index,"VL_1",Language::english)=="The Hub",
          "Read the region and area names");
    check(data.areaName(index,"VL_1",Language::english,true)=="HB" &&
          data.areaName(index,"VL_2",Language::english,true)=="VP","Use the SDK's area abbreviations");
    check(!data.areas(index).empty() && data.kindName("aurylene",Language::english)=="Aurylene" && data.bare("crate_i"),
          "Load localized marker metadata and framing");
    const auto categories=data.categories(Language::english);
    const auto collection=std::find_if(categories.begin(),categories.end(),[](const auto& item){return item.id=="collection";});
    check(collection!=categories.end() && collection->title=="Collection" && !collection->kinds.empty() &&
          collection->kinds.front()=="aurylene","The panel uses OEM's localized category and type order");
    const auto& routes=data.routes(index);
    const auto unlock=std::find_if(routes.begin(),routes.end(),[](const auto& row){return row.anchor=="2100420431";});
    check(unlock!=routes.end() && unlock->lines.size()==3 && unlock->lines.front().style==modules::OEMRoute::Style::unlock &&
          std::abs(unlock->lines.front().points[0].x-224.5841*std::exp2(r.native_zoom))<.001 &&
          std::abs(unlock->lines.front().points[0].y-648.7693*std::exp2(r.native_zoom))<.001,
          "Locked Crate helpers project from [z,x] to the plane");
    const auto trail=std::find_if(routes.begin(),routes.end(),[](const auto& row){return row.anchor=="300001894";});
    check(trail!=routes.end() && trail->lines.front().style==modules::OEMRoute::Style::trail &&
          trail->lines.front().points.size()==7,"A three-knot Aurylene trail has two cubic segments");
    const auto& labels=data.labels(index);
    auto plateau=std::find_if(labels.begin(),labels.end(),[](const auto& l){ return l.id=="VL/PL"; });
    check(plateau!=labels.end() && plateau->sub && plateau->text(Language::english)=="Power Plateau"
          && plateau->plane.x==3744 && plateau->plane.y==2088, "Resolve a localized place label in image coordinates");
    const auto& rings=data.borders(index);
    check(!rings.empty() && rings.front().size()>=3 && rings.front()[0].x==3600 && rings.front()[0].y==3800,
          "Read the SDK border rings in the same coordinate system");
    auto camera=data.initial(index);
    check(camera.center.x==3000 && camera.center.y==5000 && camera.zoom==2, "Open at the SDK camera in plane coordinates");
    check(!data.points(index).empty() && data.points(spec->region_count).empty(), "The release publishes real point files");
    const auto& point=data.points(index).front();
    auto k=std::exp2(r.native_zoom);
    check(point.position.x*k==point.plane.x && -point.position.y*k==point.plane.y,
          "The Rust map projection and grouped point coordinates agree");
    auto bounds=hud_rect_t{camera.center.x,camera.center.y,1,1};
    hud_oem_tiles_t tiles{};
    auto status=hud_oem_tiles(spec,index,r.main_floor,HUD_OEM_THEME,true,camera.zoom,bounds,&tiles);
    bool night=status==HUD_STATUS_OK && tiles.view==HUD_OEM_DARK && tiles.len
        && o::text(tiles.tiles[0].url).find("/night/")!=std::string::npos && site::allowed(o::text(tiles.tiles[0].url));
    hud_oem_tiles_free(&tiles);
    check(night, "Follow Theme requests the current deployment's night tile");
    data.icon("aurylene");
    data.tiles(index,r.main_floor,HUD_OEM_THEME,true,camera.zoom,bounds);
    drain(data);
    auto icon=data.icon("aurylene");
    check(icon && data.images().acquire(icon->key,icon->revision),"A worker publishes the packaged icon in the shared image provider");
    const auto grey=data.icon("aurylene",modules::OEMInk::grey);
    check(grey && grey->key!=icon->key && data.icon("aurylene",modules::OEMInk::grey)==grey,
          "Off-floor ink is cached without changing the original picture");
    const auto greyImage=data.images().acquire(grey->key,grey->revision);
    const auto original=data.images().acquire(icon->key,icon->revision);
    check(greyImage && original && greyImage->width()==original->width() && greyImage->height()==original->height(),
          "Off-floor images preserve the source geometry");
    const auto monochrome=greyImage->premultipliedBGRA();
    const auto color=original->premultipliedBGRA();
    bool correct=true;
    for (std::size_t i=0;i<color.size();i+=4)
        correct&=monochrome[i]==monochrome[i+1] && monochrome[i]==monochrome[i+2] && monochrome[i+3]==color[i+3];
    check(correct,"Off-floor ink desaturates the icon and preserves alpha");
    auto ready=data.tiles(index,r.main_floor,HUD_OEM_THEME,true,camera.zoom,bounds);
    check(ready.size()==1 && ready.front().rect.width==800 && ready.front().rect.x==2400 &&
          ready.front().rect.y==4800, "Use the bundled floor beneath an uncached satellite tile");
    const auto& tile=ready.front().image;
    check(data.images().acquire(tile.key,tile.revision)!=nullptr, "The WIC decoder publishes an actual offline map tile");
    // At low zoom the packaged tiles and type images together can outgrow
    // the 64 MiB image LRU. Repeated polls must not request its evictions.
    const auto full=[&]{return data.tiles(index,r.main_floor,HUD_OEM_MAP,false,1,r.bounds);};
    full();
    drain(data);
    std::set<std::string> kinds;
    for (std::size_t i=0;i<spec->region_count;++i)
        for (const auto& p:data.points(i)) kinds.insert(p.kind);
    for (const auto& kind:kinds) data.icon(kind);
    drain(data);
    const auto before=data.images().stats();
    const auto retainedTiles=full();
    check(!retainedTiles.empty() && retainedTiles.size()<=64 && before.cachedBytes<=(64u<<20),
          "Bound the active floor and image cache");
    check(!data.busy() && full().size()==retainedTiles.size() && !data.busy(),
          "A stable viewport does not requeue evicted padding tiles");
    data.idle();
    check(!data.busy(),"Closing cancels pending image work");
    data.start();
    check(data.source()==spec && !data.busy(),"Reopen without reparsing or new requests");
    data.idle();
    // Simulate leaving between the worker finishing and the next UI poll.
    // If a slow machine is still loading, retry with a longer activation.
    modules::OEMData unpolled(root,{},false);
    for (auto delay=25ms; !unpolled.source() && delay<10s; delay*=2) {
        unpolled.start();
        std::this_thread::sleep_for(delay);
        unpolled.idle();
    }
    check(unpolled.source() && !unpolled.busy(), "Retain a completed release when closing before the first poll");
    auto retained=unpolled.source();
    unpolled.start();
    drain(unpolled);
    check(unpolled.source()==retained, "Reopen using the completed snapshot");
    unpolled.idle();
    modules::OEMData absent(root/"absent",{},false);
    absent.start();
    drain(absent);
    check(absent.error() && !absent.source(), "A missing bundle fails closed");
}
}
int main(int argc,char** argv) {
    try {
        check(argc==2 || argc==3, "Expected Resources/OEM and an optional isolated test directory");
        website();
        const auto root=std::filesystem::absolute(argv[1]).lexically_normal();
        snapshot(root);
        if (argc==3) disk(root,std::filesystem::absolute(argv[2]).lexically_normal());
        std::cout << "PASS " << checks << " isolated OEM service checks\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "OEM data after " << checks << " checks: " << e.what() << '\n';
        return 1;
    }
}
