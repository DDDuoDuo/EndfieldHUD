#include "modules/oem_model_internal.hpp"
#include "core/data/sha256.hpp"
#include "native/now_playing_image.hpp"

#include <array>
#include <bit>
#include <numbers>
#include <set>

namespace endfield::modules::oem_detail {
namespace {
using namespace model;
namespace site=native::oem;
using Table=std::map<std::string,const Json*,std::less<>>;
struct Packed {
    std::string id;
    std::array<std::size_t,11> sizes{};
    std::size_t narrow{};
    std::vector<std::size_t> groups;
    OEMMesh mesh;
};
using Pack=std::map<std::string,Packed,std::less<>>;

float half(std::uint16_t bits) {
    const auto e=(bits>>10)&31, f=bits&1023;
    check(e!=31);
    float n=std::ldexp(static_cast<float>(e?f+1024:f),e?e-25:-24);
    return (bits&0x8000)?-n:n;
}
OEMVec3 octNormal(OEMVec3 v) {
    auto bits=std::bit_cast<std::uint32_t>(v.x);
    if (!(bits&0x40000000u)) return {bounded(v.x),bounded(v.y),bounded(v.z)};
    auto unpack=[](unsigned x) { return (int(x&1023)-((x&512)?1024:0))/511.f; };
    const float x=unpack(bits),y=unpack(bits>>10),z=1-std::abs(x)-std::abs(y);
    return normalized(z>=0?OEMVec3{x,y,z}:OEMVec3{std::copysign(1-std::abs(y),x),std::copysign(1-std::abs(x),y),z});
}

// Atlos v2 stores the same attribute of every mesh together. The narrow
// mask selects half floats or u16 indices, each array naturally aligned.
Pack decodePack(const Json& root,std::string_view body,unsigned slots,std::stop_token stop) {
    Pack result;
    std::vector<Packed*> order;
    std::size_t vertices{},indices{};
    for (const auto& row:items(root["entries"],1024)) {
        const auto& fields=row.array();
        check(fields.size()==5);
        auto id=fields[0].string();
        auto [pos,inserted]=result.try_emplace(id);
        check(inserted && id.size()<=256 && fields[2].array().size()==slots);
        auto& packed=pos->second;
        order.push_back(&packed);
        packed.id=id;
        packed.narrow=count(fields[4],(1u<<slots)-1);
        for (unsigned i=0;i<slots;++i) {
            const auto& n=fields[2].array()[i];
            if (n.isNull()) check(!(packed.narrow&(std::size_t{1}<<i)));
            else packed.sizes[i]=count(n,12000000);
        }
        auto n=packed.sizes[0]/3;
        check(n && n*3==packed.sizes[0] && (!packed.sizes[1] || packed.sizes[1]==n*3));
        for (unsigned i=2;i<slots;++i) if (i!=6) check(packed.sizes[i]%n==0 && packed.sizes[i]/n<=4);
        std::size_t sum{};
        for (const auto& sub:items(fields[3],64)) {
            auto size=count(sub["indexCount"],3000000);
            check(size%3==0);
            sum+=size;
            packed.groups.push_back(size);
        }
        vertices+=n;
        indices+=sum;
        check(sum && sum==packed.sizes[6] && vertices<=1000000 && indices<=3000000);
        packed.mesh.vertices.resize(n);
    }
    Reader reader{body};
    for (unsigned slot=0;slot<slots;++slot) for (auto* item:order) {
        const auto size=item->sizes[slot];
        if (!size) continue;
        const auto narrow=(item->narrow&(std::size_t{1}<<slot))!=0;
        auto& mesh=item->mesh;
        reader.align(narrow?2:4);
        check(!stop.stop_requested() && size*(narrow?2:4)<=body.size()-reader.cursor);
        if (slot==6) {
            mesh.indices.resize(size);
            for (auto& index:mesh.indices) index=reader.index(narrow,mesh.vertices.size());
            continue;
        }
        auto next=[&] { return narrow?half(reader.read<std::uint16_t>()):reader.read<float>(); };
        for (auto& v:mesh.vertices) {
            if (!slot) v.position={bounded(next()),bounded(next()),bounded(next())};
            else if (slot==1) {
                OEMVec3 n{next(),next(),next()};
                v.normal=narrow?n:octNormal(n);
            } else {
                auto width=size/mesh.vertices.size();
                for (std::size_t j=0;j<width;++j) {
                    auto value=bounded(next());
                    if (slot==2 && j==0) v.u=value;
                    if (slot==2 && j==1) v.v=value;
                }
            }
        }
    }
    check(reader.cursor==body.size());
    for (auto* p:order) if (!p->sizes[1]) normals(p->mesh);
    return result;
}

// Column-major affine transforms, using the site's Unity-to-scene conversion.
struct Transform {
    OEMVec3 x{1,0,0},y{0,1,0},z{0,0,1},origin{};
    OEMVec3 vector(OEMVec3 v) const { return x*v.x+y*v.y+z*v.z; }
    OEMVec3 point(OEMVec3 v) const { return vector(v)+origin; }
    OEMVec3 normal(OEMVec3 v) const {
        const auto a=cross(y,z),b=cross(z,x),c=cross(x,y);
        return normalized((a*v.x+b*v.y+c*v.z)*(dot(a,x)<0?-1.f:1.f));
    }
    Transform operator*(const Transform& child) const {
        return {vector(child.x),vector(child.y),vector(child.z),point(child.origin)};
    }
};
Transform local(const Json& node) {
    const auto& q=node["localRotation"].array();
    check(q.size()==4);
    float x=-number(q[0]),y=-number(q[1]),z=number(q[2]),w=number(q[3]);
    float len=x*x+y*y+z*z+w*w;
    check(len>0);
    float f=2/len;
    auto s=vec(node["localScale"]),p=vec(node["localPosition"]);
    check(std::max({std::abs(s.x),std::abs(s.y),std::abs(s.z)})<=10000);
    return {OEMVec3{1-f*(y*y+z*z),f*(x*y+z*w),f*(x*z-y*w)}*s.x,
            OEMVec3{f*(x*y-z*w),1-f*(x*x+z*z),f*(y*z+x*w)}*s.y,
            OEMVec3{f*(x*z+y*w),f*(y*z-x*w),1-f*(x*x+y*y)}*s.z,{p.x,p.y,-p.z}};
}
struct Bundle {
    const Json* root{};
    std::map<std::string,std::vector<const Json*>,std::less<>> children;
    explicit Bundle(const Json& bundle) {
        auto rootID=bundle["rootPathId"].string();
        std::set<std::string> seen;
        for (auto& row:items(bundle["nodes"],16384)) {
            auto id=row["pathId"].string();
            check(seen.emplace(id).second);
            if (id==rootID) root=&row;
            else children[row["parentPathId"].string()].push_back(&row);
        }
        check(root!=nullptr);
    }
    Transform path(std::initializer_list<std::string_view> names,Transform parent={}) const {
        auto* at=root;
        for (auto name:names) {
            auto& list=children.at((*at)["pathId"].string());
            auto found=std::find_if(list.begin(),list.end(),[&](auto* node){return (*node)["name"].string()==name;});
            check(found!=list.end());
            at=*found;
            parent=parent*local(*at);
        }
        return parent;
    }
};
Packed primitive(bool plane) {
    Packed p;
    for (unsigned i=0;i<4;++i) {
        const float x=(i&1)?1.f:-1.f,y=(i&2)?-1.f:1.f;
        auto at=plane?OEMVec3{5*x,0,-5*y}:OEMVec3{x*.5f,y*.5f,0};
        p.mesh.vertices.push_back({at,plane?OEMVec3{0,1,0}:OEMVec3{0,0,1},x*.5f+.5f,y*.5f+.5f});
    }
    p.mesh.indices={0,2,1,2,3,1};
    p.groups={6};
    return p;
}
std::uint32_t colour(const Json& item) {
    if (!item.isArray()) return 0xffffff;
    auto& c=item.array();
    check(c.size()==4);
    std::uint32_t result{};
    for (int i=0;i<3;++i)
        result=(result<<8)|std::uint32_t(std::lround(std::clamp(number(c[i]),0.f,1.f)*255));
    return result;
}

struct Material {
    bool contour{},outline{};
    float opacity{1},sx{1},sy{1},ox{},oy{};
    std::uint32_t rgb{0xffffff};
    std::string texture;
};
std::optional<Material> material(const std::string& name,const Json& row) {
    if (!row.isObject() || row["shader"].string().find("MinimapTerrain")==std::string::npos ||
        name=="M_DecoCross" || name=="M_terrain_backGround" || name=="M_map_bg_dot" ||
        name=="M_Region02_fog" || name=="M_mountainGlow") return {};
    Material result;
    bool building{};
    for (auto& key:items(row["keywords"])) {
        result.contour|=key.string()=="_USE_CONTOUR";
        result.outline|=key.string()=="_USE_OUTLINE";
        building|=key.string()=="_USE_BUILDING";
    }
    const auto& floats=row["floats"];
    if (!(building || result.outline || result.contour) || !floats["_Alpha"].isNumber()) return {};
    if (floats["_SrcBlend"].integer()!=1 || (floats["_DstBlend"].integer()!=1 &&
        (result.outline || floats["_DstBlend"].integer()!=10))) return {};
    result.opacity=std::clamp(number(floats["_Alpha"]),0.f,1.f);
    if (!result.opacity) return {};
    if (building) result.rgb=colour(row["colors"]["_InnerColor"]);
    if (result.outline) result.rgb=colour(row["colors"]["_OutlineColor"]);
    if (!building) {
        const auto& info=row["textures"][result.contour?"_ContourRamp":"_BuildingTex"];
        if (info.isObject() && info["tex"].isString()) {
            result.texture=info["tex"].string();
            auto& scale=info["scale"].array();
            auto& offset=info["offset"].array();
            check(scale.size()==2 && offset.size()==2);
            result.sx=number(scale[0]); result.sy=number(scale[1]);
            result.ox=number(offset[0]); result.oy=number(offset[1]);
        }
    }
    return result;
}

struct Scene {
    Store& store;
    const Release& release;
    OEMModel& out;
    const Json& file;
    const Pack& pack;
    std::stop_token stop;
    std::map<std::string,int,std::less<>> loaded;
    std::size_t textureBytes{},vertices{},indices{};
    Bounds bounds;

    int texture(const Material& style) {
        if (style.texture.empty()) return -1;
        auto [it,inserted]=loaded.try_emplace(style.texture,-1);
        if (!inserted) return it->second;
        const auto& item=file["textures"][style.texture];
        auto name=item["file"].string();
        auto url=std::string(site::overviewPrefix)+"textures/"+name;
        check(name.size()==69 && site::allowed(url));
        auto body=store.modelFile({url,name.substr(0,64)},1u<<20,stop);
        auto decoded=native::decodeNowPlayingImage({bytes(body),body.size()});
        check(decoded.image && std::uint64_t(decoded.nativeWidth)*decoded.nativeHeight<=4096u*4096u);
        const auto& src=*decoded.image;
        // Outline textures are masks, while the colour ramp uses all channels.
        // Keep decoded straight RGBA inside the same 10 MiB per-scene budget.
        unsigned step=1;
        while (!style.contour && std::max(src.width,src.height)/step>256) step*=2;
        OEMTexture image;
        image.width=std::max(1u,src.width/step);
        image.height=std::max(1u,src.height/step);
        // Wuling and Dijiang use Unity sampler metadata. Valley IV uses
        // the older boolean. The two named ramps clamp when neither exists.
        if (item.contains("sampler")) image.clamps=count(item["sampler"]["wrapU"],32767)==1;
        else if (item.contains("clamp")) image.clamps=item["clamp"].boolean();
        else image.clamps=style.texture=="T_contour_ramp" || style.texture=="map_building_light_hover";
        textureBytes+=std::size_t(image.width)*image.height*4;
        check(textureBytes<=(10u<<20));
        image.rgba.reserve(std::size_t(image.width)*image.height*4);
        bool srgb=true;
        if (item.contains("srgb")) srgb=item["srgb"].boolean();
        else {
            auto key=style.texture;
            for (auto& c:key) if (c>='A' && c<='Z') c=static_cast<char>(c+'a'-'A');
            for (auto pattern:{"ramp","bloom","mask","noise","flow","stencil","deco_ring","watch_ring","plus_fx"})
                if (key.find(pattern)!=key.npos) { srgb=false; break; }
        }
        for (unsigned y=0;y<image.height;++y) for (unsigned x=0;x<image.width;++x) {
            auto offset=(std::size_t(y*step)*src.width+x*step)*4;
            const auto* pixel=src.straightRGBA.data()+offset;
            if (style.contour) image.rgba.insert(image.rgba.end(),pixel,pixel+4);
            else {
                const auto a=pixel[3]/255.f, red=pixel[0]/255.f;
                const auto value=!srgb?red:red<.04045f?red/12.92f:std::pow((red+.055f)/1.055f,2.4f);
                auto alpha=static_cast<std::uint8_t>(std::lround(255*a*a*value));
                image.rgba.insert(image.rgba.end(),{255,255,255,alpha});
            }
        }
        it->second=static_cast<int>(out.textures.size());
        out.textures.push_back(std::move(image));
        return it->second;
    }
    void add(const Packed& packed,const Transform& world,const Json::Array& names,
             const std::string& area,bool mirror=false) {
        if (names.empty()) return;
        const auto& source=packed.mesh;
        std::size_t begin{};
        for (std::size_t i=0;i<packed.groups.size();++i) {
            const auto size=packed.groups[i],start=begin;
            begin+=size;
            const auto& name=names[std::min(i,names.size()-1)].string();
            auto style=material(name,file["materials"][name]);
            if (!size || !style) continue;
            indices+=size;
            vertices+=source.vertices.size();
            check(indices<=3000000 && vertices<=1000000 && !stop.stop_requested());
            OEMMesh mesh;
            mesh.area=area;
            mesh.texture=texture(*style);
            mesh.rgb=style->rgb;
            mesh.opacity=style->opacity;
            mesh.indices.assign(source.indices.data()+start,source.indices.data()+begin);
            mesh.vertices.reserve(source.vertices.size());
            for (auto v:source.vertices) {
                if (style->contour) {
                    v.u=v.position.y;
                    v.v=.5f;
                } else if (mirror) {
                    v.u=1-v.u;
                    v.v=1-v.v;
                }
                v.u=v.u*style->sx+style->ox;
                v.v=1-(v.v*style->sy+style->oy);
                v.normal=world.normal(v.normal);
                v.position=world.point(v.position);
                bounded(v.position.x); bounded(v.position.y); bounded(v.position.z);
                bounds.include(v.position);
                mesh.vertices.push_back(v);
            }
            out.meshes.push_back(std::move(mesh));
        }
    }

    void place(const Bundle& group,const Json& node,const Transform& parent,const std::string& area,
               bool ground=false,unsigned depth=0) {
        check(depth<=64 && !stop.stop_requested());
        if (!node["active"].boolean()) return;
        const auto world=parent*local(node);
        const auto& mesh=node["mesh"];
        const auto& renderer=node["renderer"];
        if (mesh.isObject() && renderer.isObject() && (!renderer.contains("enabled") || renderer["enabled"].boolean())
            && node["name"].string()!="Equipring") {
            const auto& names=items(renderer["materials"],16);
            auto kind=mesh["kind"].string();
            if (kind=="asset") {
                auto source=pack.find(mesh["sourcePathId"].string());
                if (source!=pack.end()) add(source->second,world,names,area);
            } else if (kind=="plane" || kind=="quad")
                add(primitive(kind=="plane"),world,names,area,ground && kind=="plane");
        }
        auto children=group.children.find(node["pathId"].string());
        if (children!=group.children.end())
            for (auto* child:children->second) place(group,*child,world,area,ground,depth+1);
    }

    void assemble() {
        Table bundles;
        std::size_t nodes{};
        for (auto& row:items(file["scene"]["bundles"],256)) {
            nodes+=items(row["nodes"],16384).size();
            check(nodes<=16384 && bundles.emplace(row["rootName"].string(),&row).second);
        }
        const Region* region=nullptr;
        for (std::size_t i=0;i<release.regions.size();++i)
            if (text(release.source.regions[i].id)==out.region) region=&release.regions[i];
        check(region!=nullptr);
        std::map<std::string,Bounds,std::less<>> anchors;
        Bundle panel(*bundles.at("RegionMap3DPanel"));
        if (out.region=="Dijiang") {
            const auto& hull=pack.at(file["hull"]["mesh"].string());
            check(!(hull.narrow&3));
            float angle=14.f*std::numbers::pi_v<float>/180;
            Transform turn;
            turn.x={std::cos(angle),0,-std::sin(angle)};
            turn.z={std::sin(angle),0,std::cos(angle)};
            add(hull,panel.path({"RegionRoot","ZoomRoot"})*turn,Json::Array{"M_building"},"DJ_1");
            anchors.emplace("base01_lv001",bounds);
        } else {
            const bool wuling=out.region=="Wuling";
            const auto mount=wuling?"Region02":"Region01";
            const auto frame=panel.path({"RegionRoot","ZoomRoot","MoveRoot",mount});
            Bundle main(*bundles.at(mount));
            place(main,*main.root,frame,{});
            auto root=frame*local(*main.root);
            auto buildings=main.path({"ModelNode","Buildings"},root);
            auto grounds=main.path({"ModelNode","BuildingGround"},root);
            for (const auto& [name,json]:bundles) {
                if (!name.starts_with(wuling?"map02_":"map01_")) continue;
                bool ground=name.ends_with("_ground");
                if (!ground && !name.ends_with("_building")) continue;
                auto level=name.substr(0,name.rfind('_'));
                if (level.substr(6).starts_with("indie_")) level.erase(0,6);
                auto fileRef=release.layers.levels.find(level);
                if (fileRef==release.layers.levels.end()) continue;
                Bundle bundle(*json);
                auto first=out.meshes.size();
                place(bundle,*bundle.root,ground?grounds:buildings,fileRef->second.area,ground);
                // Prefer the centre of a level's ground plate over the centre
                // of its white model, which may be high above the footprint.
                if (out.meshes.size()!=first && (ground || !anchors.contains(level))) {
                    Bounds box;
                    for (std::size_t i=first;i<out.meshes.size();++i)
                        for (auto& v:out.meshes[i].vertices) box.include(v.position);
                    anchors[level]=box;
                }
            }
        }
        for (auto& [level,box]:anchors) {
            const auto& area=release.layers.levels.at(level).area;
            auto names=region->areaNames.find(area);
            if (names!=region->areaNames.end())
                out.labels.push_back({level,level,area,(box.low+box.high)*.5f,0,names->second});
        }
        check(!out.meshes.empty() && bounds.high.x>bounds.low.x && bounds.high.z>bounds.low.z);
        out.minimum=bounds.low;
        out.maximum=bounds.high;
    }
};
}

void overview(Store& store,const Release& release,OEMModel& output,std::stop_token stop) {
    const auto valley=output.region=="Valley_4",wuling=output.region=="Wuling";
    const auto name=valley?"atlos-valley.json":wuling?"atlos-wuling.json":"atlos-dijiang.json";
    auto uri=std::string(site::overviewPrefix)+name;
    auto json=store.modelFile({uri,{}},metadataLimit,stop);
    const auto file=Json::parse(json,metadataLimit);
    check(file["packVersion"].integer()==2 && file["textures"].object().size()<=512 &&
          file["materials"].object().size()<=1024);
    const auto binary=file["binary"].string();
    check(binary.starts_with(valley?"region01-":wuling?"region02-":"dijiang-"));
    const auto url=std::string(site::overviewPrefix)+binary;
    check(site::allowed(url));
    auto body=store.modelFile({url,binary.substr(binary.size()-16,12)},binaryLimit,stop);
    auto pack=decodePack(file,body,valley?7u:11u,stop);
    Scene scene{store,release,output,file,pack,stop,{},0,0,0,{}};
    scene.assemble();
    // The scene descriptor itself has no digest. Cache it only once its
    // versioned pack, texture references and complete hierarchy validated.
    store.save(ehud::data::Sha256::hex(uri+"#")+".layer",json,metadataLimit);
}
}
