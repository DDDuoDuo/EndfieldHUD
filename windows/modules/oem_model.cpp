#include "modules/oem_model_internal.hpp"
#include "core/data/sha256.hpp"
#include <array>
#include <numbers>
#include <set>
#include <thread>

namespace endfield::modules {
namespace {
float squeezed(float y,std::string_view level) {
    if (level!="indie_dg007" || y<=300) return y;
    return y>=2140 ? y-1740 : 300+(y-300)/18.4f;
}
}
OEMVec3 OEMModel::scene(OEMVec3 p) const {
    return {p.x-centre.x,(squeezed(p.y,level)-centre.y)*1.6f,centre.z-p.z};
}
OEMVec3 OEMModel::game(OEMVec3 p) const {
    float y=p.y/1.6f+centre.y;
    if (level=="indie_dg007" && y>300) y=y>=400 ? y+1740 : 300+(y-300)*18.4f;
    return {p.x+centre.x,y,centre.z-p.z};
}
std::string OEMModelLabel::text(core::Language language) const {
    const auto cn=names.find("zh-CN");
    return oem_detail::localizedName(names,language,cn!=names.end()?cn->second:std::string{});
}
std::vector<int> OEMModel::tiers() const {
    std::set<int,std::greater<>> result{0};
    if (!overview) for (const auto& mesh:meshes)
        if (!mesh.mechanism && mesh.linkKind.empty() && !mesh.landmark) result.insert(mesh.floor);
    return {result.begin(),result.end()};
}
// OEMSceneName.shown: the all-floors view shows each floor name but only
// ground sites and portals. Sites take precedence over matching floors.
std::vector<const OEMModelLabel*> OEMModel::shownNames(int tier,core::Language language) const {
    std::set<std::string> sites;
    for (const auto& label:labels) if (label.floor==tier) sites.insert(label.text(language));
    std::vector<const OEMModelLabel*> result;
    for (const auto& name:floorNames)
        if ((!tier || name.floor==tier) && !sites.contains(name.text(language))) result.push_back(&name);
    for (const auto* list:{&labels,&portals})
        for (const auto& name:*list) if (name.floor==tier) result.push_back(&name);
    return result;
}
}

namespace endfield::modules::oem_detail {
using ehud::data::Sha256;
namespace site=native::oem;
using namespace model;
namespace {
bool digits(std::string_view s) { return !s.empty() && s.find_first_not_of("0123456789")==s.npos; }
bool levelID(std::string_view s) {
    if (s.size()<4 || !digits(s.substr(s.size()-3))) return false;
    s.remove_suffix(3);
    return s=="map01_lv" || s=="map02_lv" || s=="indie_dg" || s=="base01_lv" || s=="dung01_wrdg";
}
bool areaID(std::string_view s) {
    if (s.size()<4 || s.size()>32 || !digits(s.substr(3))) return false;
    auto prefix=s.substr(0,3);
    return prefix=="VL_" || prefix=="WL_" || prefix=="DJ_" || prefix=="ES_";
}
ModelAsset reference(const Json& row,std::string base,bool metadata=false) {
    auto path=row["path"].string(), hash=row["sha256"].string();
    auto size=count(row["bytes"],metadata ? metadataLimit : binaryLimit);
    check(size && hash.size()==64 && hash.find_first_not_of("0123456789abcdef")==hash.npos);
    if (path.starts_with('/')) path.erase(0,1);
    auto url=std::string(site::dataHost)+path;
    auto filename=base+(metadata?".json":"-"+hash.substr(0,12)+".bin");
    check(site::allowed(url) && path.starts_with("map/") && path.ends_with("/layers/"+filename));
    return {std::move(url),std::move(hash),size};
}
std::string normalizedID(std::string_view id) {
    constexpr std::string_view space=" \t\r\n";
    auto start=id.find_first_not_of(space);
    if (start==id.npos) return {};
    auto result=std::string(id.substr(start,id.find_last_not_of(space)-start+1));
    for (auto& c:result) if (c>='A' && c<='Z') c=static_cast<char>(c+('a'-'A'));
    return result;
}
bool inside(const std::vector<hud_point_t>& ring,hud_point_t p) {
    bool hit=false;
    for (std::size_t i=0,j=ring.size()-1;i<ring.size();j=i++) {
        auto a=ring[i],b=ring[j];
        if ((a.y>p.y)!=(b.y>p.y) && p.x<(b.x-a.x)*(p.y-a.y)/(b.y-a.y)+a.x) hit=!hit;
    }
    return hit;
}
std::string_view mainOrLevel(const LayerCatalog& catalog,std::string_view id) {
    auto main=catalog.mainLevels.find(id);
    return main==catalog.mainLevels.end()?id:std::string_view(main->second);
}
}

LayerCatalog layerCatalog(const Json& raw) {
    LayerCatalog catalog;
    check(raw["version"].integer()==2 && raw["levels"].object().size()<=20000);
    for (const auto& [area,id]:raw["regions"].object()) {
        check(areaID(area) && levelID(id.string()));
        catalog.mainLevels.emplace(area,id.string());
    }
    check(!catalog.mainLevels.empty());
    for (const auto& [id,row]:raw["levels"].object()) {
        auto area=row["subregion"].string();
        check(levelID(id) && catalog.mainLevels.contains(area));
        Level item{area,reference(row["metadata"],id,true),reference(row["terrain"],id),{}};
        if (!row["landmark"].isNull()) item.landmark=reference(row["landmark"],id+"-landmarks");
        catalog.levels.emplace(id,std::move(item));
    }
    for (const auto& [area,id]:catalog.mainLevels) check(catalog.levels.at(id).area==area);
    return catalog;
}

bool available(const Release& r,std::size_t index,std::string_view selection) {
    if (index>=r.regions.size()) return false;
    const auto& areas=r.regions[index].areaNames;
    if (selection.empty()) {
        auto id=text(r.source.regions[index].id);
        return (id=="Wuling" || id=="Valley_4" || id=="Dijiang") &&
            std::any_of(areas.begin(),areas.end(),[&](const auto& area){return r.layers.mainLevels.contains(area.first);});
    }
    auto item=r.layers.levels.find(mainOrLevel(r.layers,selection));
    return item!=r.layers.levels.end() && areas.contains(item->second.area);
}

std::optional<OEMPlace> resolvePlace(const Release& r,std::string_view mapID,std::string_view level,OEMVec3 game) {
    static const Names maps{{"map01","Valley_4"},{"map02","Wuling"},{"base01","Dijiang"},{"dung01","Weekraid_1"}};
    std::string map,id;
    for (auto value:{normalizedID(level),normalizedID(mapID)}) {
        if (value.empty() || value==map || value==id) continue;
        if (maps.contains(value) && map.empty()) map=value;
        else if (levelID(value) && id.empty()) id=value;
        else return {};
    }
    if (map=="base01" || map=="dung01") {
        const auto only=map=="base01"?"base01_lv001":"dung01_wrdg001";
        if (!id.empty() && id!=only) return {};
        id=only;
    }
    if (!id.empty()) {
        auto found=r.layers.levels.find(id);
        if (found==r.layers.levels.end()) return {};
        for (std::size_t i=0;i<r.regions.size();++i) {
            if (!map.empty() && maps.at(map)!=text(r.source.regions[i].id)) continue;
            if (r.regions[i].areaNames.contains(found->second.area)) return OEMPlace{i,found->second.area,id,true};
        }
    } else if (!map.empty()) {
        hud_oem_projection_t input{0,{},{bytes(map),map.size()},{},{game.x,game.z},HUD_OEM_LOCATE_LIVE};
        hud_oem_position_t point{};
        if (hud_oem_project(&r.source,&input,1,&point)!=HUD_STATUS_OK || point.region>=r.regions.size()) return {};
        input={point.region,{},{},{},point.position,HUD_OEM_MAP_TO_PLANE};
        if (hud_oem_project(&r.source,&input,1,&point)!=HUD_STATUS_OK) return {};
        auto& region=r.regions[point.region];
        for (std::size_t i=0;i<region.borders.size();++i) {
            const auto& area=region.borderAreas[i];
            if (r.layers.mainLevels.contains(area) && inside(region.borders[i],point.position))
                return OEMPlace{point.region,area,r.layers.mainLevels.at(area),false};
        }
    }
    return {};
}

// One worker owns all layer reads. OEM's SDK pins full SHA-256 values and
// lengths, while overview packs publish a 12-character digest in their name.
std::string Store::modelFile(const ModelAsset& file,std::size_t limit,std::stop_token stop) {
    check(!stop.stop_requested() && site::allowed(file.url) && limit<=binaryLimit && file.size<=limit);
    const auto cap=file.size?file.size:limit;
    const auto key=Sha256::hex(file.url+"#"+file.hash)+".layer";
    auto valid=[&](const std::string& body) {
        return !body.empty() && body.size()<=cap && (!file.size || file.size==body.size()) &&
            (file.hash.empty() || Sha256::hex(body).starts_with(file.hash));
    };
    auto body=cached(key,cap);
    if (valid(body)) return body;
    check(online && !stop.stop_requested());
    using namespace std::chrono;
    // Only actual HTTP calls need pacing. Offline fixture transports do no IO
    // outside the isolated fixture tree.
    if (download_.target<decltype(&site::get)>()) {
        while (steady_clock::now()<nextLayerRequest_) {
            check(!stop.stop_requested());
            std::this_thread::sleep_for(milliseconds(10));
        }
        nextLayerRequest_=steady_clock::now()+milliseconds(250);
    }
    body=download_(file.url,cap,stop);
    check(valid(body) && !stop.stop_requested());
    if (!file.hash.empty()) save(key,body,limit);
    return body;
}

void model::normals(OEMMesh& mesh) {
    auto& v=mesh.vertices;
    for (std::size_t i=0;i<mesh.indices.size();i+=3) {
        auto& a=v[mesh.indices[i]];
        auto& b=v[mesh.indices[i+1]];
        auto& c=v[mesh.indices[i+2]];
        const auto n=cross(b.position-a.position,c.position-a.position);
        a.normal=a.normal+n; b.normal=b.normal+n; c.normal=c.normal+n;
    }
    for (auto& vertex:v) vertex.normal=normalized(vertex.normal);
}

namespace {
struct Budget {
    std::size_t vertices{},indices{};
    void add(std::size_t v,std::size_t i) {
        vertices+=v; indices+=i;
        check(vertices<=2000000 && indices<=6000000);
    }
};
OEMMesh part(Reader& file,const Json& row,Budget& budget) {
    const auto positions=count(row["positions"],6000000), indices=count(row["indices"],6000000);
    const auto indexType=row["indexType"].isNull()?"u32":row["indexType"].string();
    check((indexType=="u16" || indexType=="u32") && positions%3==0 && indices%3==0);
    const bool narrow=indexType=="u16";
    check(positions*4+indices*(narrow?2:4)<=file.bytes.size()-file.cursor);
    budget.add(positions/3,indices);
    OEMMesh mesh;
    mesh.vertices.resize(positions/3);
    for (auto& v:mesh.vertices) {
        OEMVec3 p{bounded(file.read<float>()),bounded(file.read<float>()),bounded(file.read<float>())};
        v.position=p;
    }
    mesh.indices.resize(indices);
    for (std::size_t i=0;i<indices;i+=3) {
        // Mirroring z reverses winding.
        mesh.indices[i]=file.index(narrow,mesh.vertices.size());
        mesh.indices[i+2]=file.index(narrow,mesh.vertices.size());
        mesh.indices[i+1]=file.index(narrow,mesh.vertices.size());
    }
    file.align(4);
    return mesh;
}
std::uint32_t ramp(float t,float shade) {
    constexpr std::uint32_t low=0x9b72ac,mid=0x567fba,high=0xdfad65;
    const auto a=t<=.52f?low:mid, b=t<=.52f?mid:high;
    t=std::clamp(t<=.52f?t/.52f:(t-.52f)/.48f,0.f,1.f);
    t=t*t*(3-2*t);
    std::uint32_t rgb{};
    for (auto shift:{0,8,16}) {
        auto linear=[&](unsigned color) { return std::pow((float((color>>shift)&255)/255.f+.055f)/1.055f,2.4f); };
        auto value=(1.055f*std::pow(std::lerp(linear(a),linear(b),t)*shade,1.f/2.4f)-.055f)*255;
        rgb|=static_cast<std::uint32_t>(std::lround(std::clamp(value,0.f,255.f)))<<shift;
    }
    return rgb;
}

}

// Unpaired edges carry the walls of bridge decks and floor skirts. The
// metre-long minimum only applies to floor geometry.
OEMMesh model::sides(const OEMMesh& mesh,std::size_t& remaining) {
    const bool deck=!mesh.linkKind.empty();
    struct Edge { std::uint32_t a,b; std::uint64_t key; };
    std::vector<Edge> edges;
    for (std::size_t i=0;i<mesh.indices.size();++i) {
        auto a=mesh.indices[i],b=mesh.indices[i%3==2?i-2:i+1];
        auto d=mesh.vertices[a].position-mesh.vertices[b].position;
        d.y/=1.6f;
        if (deck || dot(d,d)>=1) edges.push_back({a,b,(std::uint64_t(std::min(a,b))<<32)|std::max(a,b)});
    }
    std::sort(edges.begin(),edges.end(),[](const Edge& a,const Edge& b){return a.key<b.key;});
    OEMMesh walls;
    walls.floor=mesh.floor;
    walls.skirt=true;
    walls.area=mesh.area;
    walls.rgb=mesh.rgb;
    walls.tiers=mesh.tiers;
    walls.linkKind=mesh.linkKind;
    walls.opacity=mesh.opacity;
    for (std::size_t i=0;i<edges.size();++i) {
        const auto& e=edges[i];
        if ((i && edges[i-1].key==e.key) || (i+1<edges.size() && edges[i+1].key==e.key)) continue;
        check(remaining>0);
        --remaining;
        auto base=static_cast<std::uint32_t>(walls.vertices.size());
        const auto& a=mesh.vertices[e.a];
        const auto& b=mesh.vertices[e.b];
        auto n=normalized(cross(b.position-a.position,{0,1,0}));
        for (auto v:{a,b}) {
            v.normal=n;
            v.rgb=(v.rgb&0xfefefe)>>1;
            walls.vertices.push_back(v);
            v.position.y-=deck?.8f:1.25f;
            v.rgb=(v.rgb&0xfefefe)>>1;
            walls.vertices.push_back(v);
        }
        walls.indices.insert(walls.indices.end(),{base,base+1,base+2,base+2,base+1,base+3});
    }
    return walls;
}

namespace {
void wheel(OEMMesh& mesh,OEMVec3 centre,const Json& spec,OEMModelLink& path) {
    const auto axis=vec(spec["axis"]);
    const auto radius=number(spec["radius"]),half=number(spec["halfWidth"]);
    check(dot(axis,axis)>0 && radius>0 && half>=0);
    auto z=normalized(axis);
    auto x=normalized(cross(std::abs(z.y)<.99f?OEMVec3{0,1,0}:OEMVec3{1,0,0},z));
    auto y=cross(z,x);
    auto place=[&](OEMVec3 v) {
        auto p=x*v.x+y*v.y+z*v.z;
        return centre+OEMVec3{p.x,p.y,-p.z};
    };
    auto add=[&](OEMVec3 v) { mesh.vertices.push_back({place(v),{}}); };
    constexpr float turn=2*std::numbers::pi_v<float>;
    for (int i=0;i<=64;++i) {
        float angle=turn*float(i)/64;
        path.positions.push_back(place({radius*std::cos(angle),radius*std::sin(angle),0}));
    }
    float tube=std::max(.16f,radius*.033f);
    for (float side:{-half,half}) {
        auto start=static_cast<std::uint32_t>(mesh.vertices.size());
        for (unsigned k=0;k<6;++k) for (unsigned i=0;i<48;++i) {
            float u=turn*i/48,v=turn*k/6,r=radius+tube*std::cos(v);
            add({r*std::cos(u),r*std::sin(u),side+tube*std::sin(v)});
            auto a=start+k*48+i,b=start+k*48+(i+1)%48;
            auto c=start+((k+1)%6)*48+i,d=start+((k+1)%6)*48+(i+1)%48;
            mesh.indices.insert(mesh.indices.end(),{a,c,b,b,c,d});
        }
    }
    auto box=[&](float angle,float reach,float length,float height,float width) {
        auto start=static_cast<std::uint32_t>(mesh.vertices.size());
        for (float k:{-width,width}) for (float j:{-height,height}) for (float i:{-length,length})
            add({(reach+i)*std::cos(angle)-j*std::sin(angle),(reach+i)*std::sin(angle)+j*std::cos(angle),k});
        for (auto i:{0,1,2,2,1,3,4,6,5,6,7,5,0,4,1,1,4,5,2,3,6,3,7,6,0,2,4,2,6,4,1,5,3,3,5,7})
            mesh.indices.push_back(start+std::uint32_t(i));
    };
    box(0,0,tube,tube,half+tube);
    for (int i=0;i<8;++i) {
        box(turn*i/8,radius/2,radius/2,tube/2,tube/2);
        box(turn*i/8,radius,tube/2,radius*.07f,half);
    }
    mesh.landmark=true;
    mesh.rgb=0xffffff;
    mesh.opacity=.48f;
}

// SDK moving bodies are shown at their starting pose, as in OEMSceneBuilder.
void mechanism(OEMModel& model,const Json& row,const Json& rocks,const Floors& floors,Budget& budget) {
    OEMMesh mesh;
    mesh.area=model.area;
    mesh.mechanism=true;
    for (auto& tier:items(row["floors"])) mesh.tiers.push_back(floors.at(tier.integer()));
    if (!mesh.tiers.empty()) mesh.floor=mesh.tiers.front();
    OEMModelLink path;
    path.kind="mechanismPaths";
    path.id=row["id"].string();
    path.floors=mesh.tiers;
    auto kind=row["kind"].string();
    if (kind=="wheel") {
        wheel(mesh,model.scene(vec(row["center"])),row,path);
        budget.add(mesh.vertices.size(),mesh.indices.size());
    } else {
        bool lotus=kind=="lotus";
        if (!lotus && kind!="rock" && kind!="board") return;
        const auto& body=row["body"];
        const auto& data=lotus?row:rocks[body["model"].string()];
        const auto& pos=items(data["vertices"],6000000);
        const auto& indices=items(data["indices"],6000000);
        check(!pos.empty() && pos.size()%3==0 && indices.size()%3==0);
        budget.add(pos.size()/3,indices.size());
        for (auto& p:items(row["path"])) path.positions.push_back(model.scene(vec(p)));
        auto origin=path.positions.at(0);
        auto scale=lotus?OEMVec3{1,1.6f,1}:vec(body["scale"]);
        auto r=lotus?OEMVec3{}:vec(body["rotation"])*(std::numbers::pi_v<float>/180);
        auto rotate=[&](OEMVec3 p) {
            auto x=p.x*std::cos(r.z)-p.y*std::sin(r.z),y=p.x*std::sin(r.z)+p.y*std::cos(r.z);
            auto z=y*std::sin(r.x)+p.z*std::cos(r.x);
            return OEMVec3{x*std::cos(r.y)+z*std::sin(r.y),y*std::cos(r.x)-p.z*std::sin(r.x),
                           x*std::sin(r.y)-z*std::cos(r.y)};
        };
        float top=-100000;
        for (std::size_t i=0;i<pos.size();i+=3) {
            auto y=number(pos[i+1]);
            top=std::max(top,y);
            auto p=rotate({number(pos[i])*scale.x,y*scale.y,number(pos[i+2])*scale.z});
            mesh.vertices.push_back({origin+p,{}});
        }
        if (!lotus) {
            auto lift=rotate({0,top*scale.y,0}).y*.6f;
            for (auto& v:mesh.vertices) v.position.y+=lift;
        }
        for (auto& i:indices) mesh.indices.push_back(static_cast<std::uint32_t>(count(i,mesh.vertices.size()-1)));
        for (std::size_t i=0;i<mesh.indices.size();i+=3) std::swap(mesh.indices[i+1],mesh.indices[i+2]);
        mesh.rgb=lotus?0x83e2ca:kind=="board"?0xb7cad6:0xc2b4a5;
    }
    normals(mesh);
    model.meshes.push_back(std::move(mesh));
    if (path.positions.size()>1) model.links.push_back(std::move(path));
}

Names sceneNames(const Json& row) {
    Names names;
    if (row["names"].isObject()) {
        check(row["names"].object().size()<=32);
        for (auto& [lang,value]:row["names"].object()) {
            auto name=value.string();
            check(name.size()<=1024);
            name.erase(name.find_last_not_of(" \t\r\n")+1);
            name.erase(0,name.find_first_not_of(" \t\r\n"));
            if (!name.empty()) names.emplace(lang,std::move(name));
        }
    }
    return names;
}
void annotations(OEMModel& model,const Region& region,const Json& sdk,const Json& extra,const Floors& floors,Budget& budget) {
    auto field=[&](std::string_view name)->const Json& { return sdk.contains(name)?sdk[name]:extra[name]; };
    for (const auto& item:items(field("mechanisms"))) mechanism(model,item,field("rockModels"),floors,budget);
    const auto& points=sdk["points"].object();
    check(points.size()<=20000);
    for (auto& [id,p]:points) {
        check(id.size()<=32 && digits(id) && floors.contains(p["floor"].integer()));
        model.points.emplace(id,OEMModel::Point{model.scene(vec(p["position"])),floors.at(p["floor"].integer())});
    }
    for (bool portal:{false,true}) {
        auto& list=portal?model.portals:model.labels;
        for (const auto& row:items(field(portal?"portals":"labels"))) {
            OEMModelLabel label;
            label.id=row["id"].string();
            label.floor=floors.at(row["floor"].integer());
            auto position=vec(row["position"]);
            if (portal) model.fitPoints.push_back(model.scene(position));
            position.y+=1.4f;
            label.position=model.scene(position);
            label.names=sceneNames(row);
            if (portal) {
                label.target=row["target"].string();
                check(levelID(label.target));
                if (row["subregion"].isString()) label.area=row["subregion"].string();
                const auto& bearing=items(row["bearing"],2);
                check(bearing.size()==2);
                label.bearing={number(bearing[1]),0,number(bearing[0])};
                if (label.names.empty()) {
                    auto found=region.areaNames.find(label.area);
                    if (found!=region.areaNames.end()) label.names=found->second;
                }
            }
            list.push_back(std::move(label));
        }
    }
    links(model,field("connections"),floors);
}

// Landmark styles refer to disjoint index ranges in the base mesh. Keep
// unstyled triangles and remap just the vertices each draw actually uses.
void landmarkDraws(OEMModel& model,OEMMesh mesh,const Json& styles) {
    if (items(styles).empty()) {
        if (!mesh.indices.empty()) model.meshes.push_back(std::move(mesh));
        return;
    }
    std::vector<std::uint32_t> remap(mesh.vertices.size(),0xffffffffu);
    std::size_t cursor{};
    auto draw=[&](std::size_t end,std::uint32_t colour,float opacity) {
        if (end==cursor) return;
        OEMMesh piece;
        piece.area=mesh.area;
        piece.rgb=colour;
        piece.opacity=opacity;
        piece.landmark=true;
        for (std::size_t i=cursor;i<end;++i) {
            auto at=mesh.indices[i];
            if (remap[at]==0xffffffffu) {
                remap[at]=static_cast<std::uint32_t>(piece.vertices.size());
                piece.vertices.push_back(mesh.vertices[at]);
            }
            piece.indices.push_back(remap[at]);
        }
        for (;cursor<end;++cursor) remap[mesh.indices[cursor]]=0xffffffffu;
        model.meshes.push_back(std::move(piece));
    };
    for (auto& style:styles.array()) {
        auto start=count(style["start"],mesh.indices.size()),size=count(style["count"],mesh.indices.size());
        auto rgb=style.contains("color")?static_cast<std::uint32_t>(count(style["color"],0xffffff)):mesh.rgb;
        auto opacity=style.contains("opacity")?number(style["opacity"]):mesh.opacity;
        check(opacity>=0 && opacity<=1 && cursor<=start && start%3==0 && size>0 && size%3==0 && size<=mesh.indices.size()-start);
        draw(start,mesh.rgb,mesh.opacity);
        draw(start+size,rgb,opacity);
    }
    draw(mesh.indices.size(),mesh.rgb,mesh.opacity);
}

void buildLevel(Store& store,OEMModel& model,const Region& region,const Level& files,std::stop_token stop) {
    const auto root=Json::parse(store.modelFile(files.metadata,metadataLimit,stop),metadataLimit);
    check(root["version"].integer()==2 && root["regionKey"].string()==model.region &&
          root["level"].string()==model.level && root["subregion"].string()==model.area &&
          root["landmark"].isNull()==files.landmark.url.empty());
    Json details;
    auto annotationsFile=read(store.resources/"Atlos"/(model.level+".json"),metadataLimit);
    if (!annotationsFile.empty()) {
        const auto raw=Json::parse(annotationsFile,metadataLimit);
        if (raw["terrain"].isString() && raw["terrain"].string()==files.terrain.hash) details=raw;
    }
    const auto& extra=details;
    Floors floors{{0,0}};
    for (const auto& row:items(root["floors"])) {
        auto tier=row["number"].integer();
        check(tier>=-100 && tier<=100 && floors.emplace(row["id"].integer(),static_cast<int>(tier)).second);
    }
    const auto terrain=store.modelFile(files.terrain,binaryLimit,stop);
    Reader reader{terrain};
    Bounds bounds;
    Budget budget;
    std::set<std::int64_t> seen;
    std::vector<OEMMesh> batches;
    std::map<std::int64_t,Bounds> slabs;
    for (const auto& row:items(root["batches"])) {
        auto id=row["id"].integer();
        check(!stop.stop_requested() && seen.insert(id).second);
        auto mesh=part(reader,row,budget);
        mesh.floor=floors.at(id);
        mesh.area=model.area;
        auto& slab=slabs[id];
        for (auto& v:mesh.vertices) {
            bounds.include(v.position);
            slab.include(v.position);
        }
        mesh.rgb=id?0x567fba:0x4c72a8;
        batches.push_back(std::move(mesh));
    }
    check(reader.cursor==terrain.size() && seen.size()+(seen.contains(0)?0:1)==floors.size());
    auto low=bounds.low,high=bounds.high;
    check(high.x-low.x>=1 && high.z-low.z>=1);
    model.centre=(low+high)*.5f;
    model.centre.y=(squeezed(low.y,model.level)+squeezed(high.y,model.level))*.5f;
    model.minimum=model.scene({low.x,low.y,high.z});
    model.maximum=model.scene({high.x,high.y,low.z});
    const auto& elevation=root.contains("elevation")?root["elevation"]:extra["elevation"];
    if (!elevation.isNull()) {
        check(elevation.array().size()==2);
        low.y=number(elevation.array()[0]); high.y=number(elevation.array()[1]);
        check(high.y>low.y);
    }
    std::size_t remaining=(4000000-budget.vertices)/4;
    for (auto& mesh:batches) {
        check(!stop.stop_requested());
        for (auto& v:mesh.vertices) {
            auto t=high.y>low.y?(v.position.y-low.y)/(high.y-low.y):.52f;
            v.rgb=ramp(t,mesh.rgb==0x567fba?1.f:.9f);
            v.position=model.scene(v.position);
        }
        normals(mesh);
        auto walls=sides(mesh,remaining);
        model.meshes.push_back(std::move(mesh));
        if (!walls.indices.empty()) model.meshes.push_back(std::move(walls));
    }
    if (!files.landmark.url.empty()) {
        const auto binary=store.modelFile(files.landmark,binaryLimit,stop);
        Reader input{binary};
        const auto& landmark=root["landmark"];
        if (model.area!="WL_2" && model.area!="WL_4" && model.area!="WL_10") {
            const auto& fit=landmark.contains("fitPoints")?landmark["fitPoints"]:extra["landmark"]["fitPoints"];
            for (const auto& point:items(fit)) model.fitPoints.push_back(model.scene(vec(point)));
        }
        auto add=[&](const Json& row,bool rotor) {
            auto mesh=part(input,row,budget);
            mesh.area=model.area;
            mesh.landmark=true;
            mesh.rgb=0xffffff;
            mesh.opacity=.48f;
            if (rotor) {
                auto pivot=model.scene(vec(row["pivot"])),axis=vec(row["axis"]);
                check(dot(axis,axis)>0);
                auto stretch=axis.x==0 && axis.z==0?1.6f:1.f;
                for (auto& v:mesh.vertices) v.position=pivot+OEMVec3{v.position.x,v.position.y*stretch,-v.position.z};
            } else for (auto& v:mesh.vertices) v.position=model.scene(v.position);
            normals(mesh);
            landmarkDraws(model,std::move(mesh),row["styles"]);
        };
        add(landmark,false);
        for (const auto& rotor:items(landmark["rotors"])) add(rotor,true);
        check(input.cursor==binary.size());
    }
    for (const auto& row:items(root["floors"])) {
        const auto id=row["id"].integer();
        const auto found=slabs.find(id);
        if (found==slabs.end() || found->second.low.x>found->second.high.x) continue;
        const auto& box=found->second;
        const auto minimum=model.scene({box.low.x,box.low.y,box.high.z});
        const auto maximum=model.scene({box.high.x,box.high.y,box.low.z});
        model.floorBoxes.push_back({minimum,maximum,floors.at(id)});
        auto names=sceneNames(row);
        if (names.empty()) continue;
        const auto anchor=(minimum+maximum)*.5f;
        model.floorNames.push_back({std::to_string(id),{},{},anchor,floors.at(id),std::move(names)});
    }
    annotations(model,region,root,extra,floors,budget);
}

// OEMScene3D.place uses current channel locations, including points moved
// since the 3D export. Only the level knows its own floor assignment.
void placePoints(OEMModel& model,const Release& release,std::size_t region) {
    const bool alone=std::none_of(model.portals.begin(),model.portals.end(),
                                  [&](const auto& p){return p.area==model.area;});
    decltype(model.points) listed;
    listed.swap(model.points);
    // Only the opened level can disambiguate a city's regional coordinates
    // from its interior's local coordinates. Project that level in one batch.
    const hud_str_t area{bytes(model.area),model.area.size()},level{bytes(model.level),model.level.size()};
    std::vector<const OEMPoint*> points;
    std::vector<hud_oem_projection_t> input;
    for (const auto& point:release.regions[region].points) {
        if (point.area!=model.area || (!alone && !listed.contains(point.id))) continue;
        points.push_back(&point);
        input.push_back({region,area,{},level,point.position,HUD_OEM_MAP_TO_GAME});
    }
    if (points.empty()) return;
    std::vector<hud_oem_position_t> output(points.size());
    check(hud_oem_project(&release.source,input.data(),input.size(),output.data())==HUD_STATUS_OK);
    for (std::size_t i=0;i<points.size();++i) {
        const auto& point=*points[i];
        const auto game=output[i].position;
        const auto found=listed.find(point.id);
        const int tier=found==listed.end()?point.tier:found->second.tier;
        auto anchor=model.scene({float(game.x),point.height.value_or(model.centre.y),float(game.y)});
        if (!point.height) anchor.y=found==listed.end()?model.surfaceHeight(anchor,tier):found->second.position.y;
        if (std::isfinite(anchor.x) && std::isfinite(anchor.y) && std::isfinite(anchor.z))
            model.points.emplace(point.id,OEMModel::Point{anchor,tier});
    }
}
}

std::shared_ptr<const OEMModel> loadModel(Store& store,const Release& release,std::size_t region,
                                          std::string_view selection,std::stop_token stop) {
    check(available(release,region,selection) && !stop.stop_requested());
    auto value=std::make_shared<OEMModel>();
    value->region=text(release.source.regions[region].id);
    value->overview=selection.empty();
    value->areaStrip=release.regions.at(region).areas.size()>1;
    if (value->overview) overview(store,release,*value,stop);
    else {
        value->level=mainOrLevel(release.layers,selection);
        const auto& files=release.layers.levels.at(value->level);
        value->area=files.area;
        buildLevel(store,*value,release.regions.at(region),files,stop);
    }
    check(!stop.stop_requested() && !value->meshes.empty());
    value->indexSurfaces(stop);
    if (!value->overview) placePoints(*value,release,region);
    return value;
}
}
