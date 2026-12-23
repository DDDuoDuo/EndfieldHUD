// Manual diagnostic only. All requests use the anonymous OEM transport.
// The second argument must be a new directory on the Windows project drive.
#include "modules/oem_model_internal.hpp"
#include "core/data/file_io.hpp"
#include "core/data/sha256.hpp"
#include "native/now_playing_image.hpp"

#include <iostream>

namespace {
namespace o=endfield::modules::oem_detail;
namespace site=endfield::native::oem;
namespace fs=std::filesystem;
using ehud::data::Sha256;
using o::Json;
using Snapshot=std::shared_ptr<const o::Release>;
constexpr std::size_t manifestLimit=16u<<20;

void require(bool ok,std::string_view message) {
    if (!ok) throw std::runtime_error(std::string(message));
}
struct PublicFiles {
    std::string channel,manifest,entry,script;
    unsigned downloads{};
    std::string fetch(std::string_view url,std::size_t cap,std::stop_token stop) {
        auto body=site::get(url,cap,stop);
        ++downloads;
        if (body.empty()) std::cerr<<"GET failed "<<url<<'\n';
        if (url.ends_with("/channels/stable.json")) channel=body;
        if (url.find("/manifest.json")!=url.npos) manifest=body;
        if (url==site::homepage) entry=o::entryScript(body);
        if (url.starts_with(site::entryPrefix)) script=body;
        return body;
    }
    void verifyChannel(const Snapshot& snapshot,const fs::path& resources) const {
        require(!channel.empty(),"The stable channel was unavailable");
        const auto pointer=Json::parse(channel,manifestLimit);
        auto body=channel;
        if (pointer.contains("manifest")) {
            auto hash=pointer["manifest"]["sha256"].string();
            require(hash.size()==64 && hash.find_first_not_of("0123456789abcdef")==hash.npos,"Invalid channel digest");
            body=manifest.empty()?o::read(resources/"data"/(hash+".json"),manifestLimit):manifest;
            require(body.size()==std::size_t(pointer["manifest"]["bytes"].integer()) && Sha256::hex(body)==hash,
                    "Public manifest length or hash mismatch");
        }
        const auto doc=Json::parse(body,manifestLimit);
        std::cout<<"Stable "<<doc["releaseId"].string()<<" ("<<body.size()<<" bytes), active "
                 <<o::text(snapshot->source.release)<<" after "<<downloads<<" requests\n";
        require(snapshot->channel==channel && o::text(snapshot->source.release)==doc["releaseId"].string(),
                "Loader retained its older release instead of the verified stable one");
        require(snapshot->overlaysComplete && !snapshot->layers.levels.empty() && !snapshot->regions.empty(),
                "Active release is incomplete");
        std::cout<<snapshot->regions.size()<<" regions and "<<snapshot->layers.levels.size()<<" SDK levels\n";
    }
    void verifyWebsite(const Snapshot& snapshot) const {
        require(!entry.empty(),"Website deployment could not be identified");
        std::cout<<"Website "<<entry<<"\nActive "<<snapshot->script<<'\n';
        auto tables=o::satelliteTables(script.empty()?site::get(entry,8u<<20,{}):script);
        require(!tables.empty(),"No complete satellite tables in the public entry script");
        require(snapshot->script==entry && Json::parse(snapshot->tables)==Json::parse(tables),
                "Active satellite coverage differs from the website");
    }
};

void tile(const o::Release& release,bool night) {
    const auto index=release.source.default_region;
    auto v=release.regions.at(index).initial;
    const auto& r=release.source.regions[index];
    struct Plan { hud_oem_tiles_t value{}; ~Plan(){hud_oem_tiles_free(&value);} } plan;
    auto& tiles=plan.value;
    auto result=hud_oem_tiles(&release.source,index,r.main_floor,HUD_OEM_THEME,night,v.zoom,
                              {v.center.x-400,v.center.y-400,800,800},&tiles);
    require(result==HUD_STATUS_OK && tiles.len && tiles.view==(night?HUD_OEM_DARK:HUD_OEM_LIGHT),
            "Theme did not select the expected satellite layer");
    auto url=o::text(tiles.tiles[0].url);
    require(url.starts_with(site::satellitePrefix) && site::allowed(url),"Unexpected tile address");
    auto payload=site::get(url,o::imageLimit,{});
    auto decoded=endfield::native::decodeNowPlayingImage({o::bytes(payload),payload.size()});
    std::cout<<(night?"Night ":"Day ")<<url<<" "<<payload.size()<<" bytes ("
             <<decoded.nativeWidth<<"x"<<decoded.nativeHeight<<")\n";
    require(decoded.image && decoded.nativeWidth && decoded.nativeHeight,"Satellite tile download or decoding failed");
}

void model(o::Store& store,const o::Release& release,std::size_t index,std::string_view selection) {
    auto scene=o::loadModel(store,release,index,selection,{});
    require(scene && !scene->meshes.empty() && scene->overview==selection.empty(),"Missing model geometry");
    std::cout<<(scene->overview?"Overview ":"Area ")<<scene->region<<' '<<scene->level
             <<" meshes "<<scene->meshes.size()<<", textures "<<scene->textures.size()<<'\n';
}

void probe(const fs::path& resources,const fs::path& cache) {
    require((cache.root_name()==L"D:" || cache.root_name()==L"d:") && cache!=cache.root_path(),
            "Use a fresh diagnostic directory on D");
    ehud::data::detail::validateRoot(cache);
    require(fs::create_directory(cache),"Refusing to reuse a pre-existing directory");
    PublicFiles files;
    o::Store service(resources,cache,true,[&](auto u,auto n,auto stop){return files.fetch(u,n,stop);});
    auto bundled=service.open();
    require(bool(bundled),"Missing bundled OEM release");
    std::cout<<"Bundled "<<o::text(bundled->source.release)<<'\n';
    auto live=service.update(bundled,{});
    require(bool(live),"Missing public release");
    unsigned failures{};
    auto test=[&](std::string_view name,auto action){
        try { action(); std::cout<<"PASS "<<name<<'\n'; }
        catch (const std::exception& e) { ++failures; std::cerr<<"FAIL "<<name<<" - "<<e.what()<<'\n'; }
    };
    test("stable channel",[&]{files.verifyChannel(live,resources);});
    test("website tables",[&]{files.verifyWebsite(live);});
    test("day tile",[&]{tile(*live,false);});
    test("night tile",[&]{tile(*live,true);});
    auto index=live->source.default_region;
    auto& areas=live->regions.at(index).areaNames;
    auto first=std::find_if(areas.begin(),areas.end(),[&](const auto& pair){return o::available(*live,index,pair.first);});
    require(first!=areas.end(),"No SDK areas in the default region");
    o::Store online(resources,cache,true);
    test("SDK layer",[&]{model(online,*live,index,first->first);});
    test("website overview",[&]{model(online,*live,index,"");});
    o::Store offline(resources,cache,false);
    auto saved=offline.open();
    test("offline channel and coverage",[&]{
        require(saved && saved->channel==files.channel && saved->script==files.entry &&
                Json::parse(saved->tables)==Json::parse(live->tables) && saved->overlaysComplete,
                "Offline reopen did not retain the active catalog and satellite tables");
    });
    if (saved) {
        test("offline SDK layer",[&]{model(offline,*saved,index,first->first);});
        test("offline overview",[&]{model(offline,*saved,index,"");});
    }
    require(failures==0,"One or more OEM checks failed");
}
}
int main(int argc,char** argv) {
    try {
        std::cout<<std::unitbuf;
        require(argc==3,"Expected Resources/OEM and a new diagnostic cache directory");
        probe(fs::absolute(argv[1]).lexically_normal(),fs::absolute(argv[2]).lexically_normal());
        return 0;
    } catch(const std::exception& e) {
        std::cerr<<"OEM public probe - "<<e.what()<<'\n';
        return 1;
    }
}
