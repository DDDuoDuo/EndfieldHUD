#include "modules/oem_model_internal.hpp"
#include <array>
#include <numbers>
#include <set>

namespace endfield::modules::oem_detail::model {
namespace {
struct Flight {
    OEMVec3 a,b;
    float apex;
    bool matches(const Flight& other) const {
        auto near=[](OEMVec3 x,OEMVec3 y) { return dot(x-y,x-y)<=.15f*.15f; };
        return std::abs(apex-other.apex)<=.15f && ((near(a,other.a) && near(b,other.b)) ||
                                                   (near(a,other.b) && near(b,other.a)));
    }
};
struct Group {
    std::vector<Flight> flights;
    std::set<std::array<float,3>> zipEnds;
};

// Flight endpoints are given in game metres. The height squeeze is applied
// after sampling the parabola, just as it is for floor and marker positions.
void line(const OEMModel& scene,OEMModelLink& link,const Json& row,Group& group) {
    std::vector<OEMVec3> raw;
    for (const auto& point:items(row["positions"])) {
        auto p=vec(point);
        if (link.kind=="zipline") p.y+=.25f;
        raw.push_back(p);
        if (link.kind!="zipline" || group.zipEnds.insert({p.x,p.y,p.z}).second)
            link.marks.push_back(scene.scene(p));
    }
    if (link.kind=="jumpMachine" && raw.size()==1) {
        auto centre=scene.scene(raw.front());
        for (int i=0;i<=16;++i) {
            float angle=float(i)*std::numbers::pi_v<float>/8;
            link.positions.push_back(centre+OEMVec3{6*std::cos(angle),.75f,6*std::sin(angle)});
        }
    } else if ((link.kind=="launch" || link.kind=="jumpMachine") && raw.size()==2) {
        const auto a=raw[0],b=raw[1];
        float top=std::max(a.y,b.y)+3;
        if (!row["apex"].isNull()) {
            top=number(row["apex"]);
            Flight arc{a,b,top};
            for (auto& prior:group.flights) if (prior.matches(arc)) return;
            group.flights.push_back(arc);
        }
        float k=std::sqrt(std::max(0.f,top-a.y))+std::sqrt(std::max(0.f,top-b.y));
        for (int i=0;i<=24;++i) {
            auto t=float(i)/24;
            auto point=a+(b-a)*t;
            point.y+=k*k*t*(1-t);
            link.positions.push_back(scene.scene(point));
        }
    } else for (auto& p:raw) link.positions.push_back(scene.scene(p));
}

// OEM's centre-line decks are 3.2 units wide, with mitred joins capped at
// twice the half width. Near-vertical segments have no horizontal footprint.
void deck(OEMMesh& bridge,const std::vector<OEMVec3>& line) {
    std::vector<OEMVec3> points,directions;
    for (auto p:line) {
        if (!points.empty()) {
            auto d=p-points.back();
            float length=std::hypot(d.x,d.z);
            if (length<.0001f) continue;
            directions.push_back({-d.z/length,0,d.x/length});
        }
        points.push_back(p);
    }
    if (points.size()<2) return;
    float along{};
    for (std::size_t i=0;i<points.size();++i) {
        auto before=directions[i?i-1:0],after=directions[std::min(i,directions.size()-1)];
        auto join=before+after;
        auto side=dot(join,join)<1e-6f?after:normalized(join);
        auto offset=side*(1.6f/std::max(.5f,dot(side,after)));
        auto p=points[i];
        if (i) along+=std::sqrt(dot(p-points[i-1],p-points[i-1]));
        bridge.vertices.push_back({p-offset,{},along,0});
        bridge.vertices.push_back({p+offset,{},along,3.2f});
        if (i) {
            auto k=static_cast<std::uint32_t>(2*i);
            bridge.indices.insert(bridge.indices.end(),{k-2,k-1,k,k,k-1,k+1});
        }
    }
}
void surface(OEMMesh& mesh,const Json& shape,const std::vector<OEMVec3>& points,bool closed) {
    for (auto p:points) mesh.vertices.push_back({p,{},p.x,p.z});
    const auto& indices=items(shape["indices"],6000000);
    check(!indices.empty() && indices.size()%3==0);
    auto index=[&](std::size_t i) {return static_cast<std::uint32_t>(count(indices[i],points.size()-1));};
    for (std::size_t i=0;i<indices.size();i+=3) {
        auto a=index(i),b=index(i+1),c=index(i+2);
        if (closed) {
            auto up=cross(points[b]-points[a],points[c]-points[a]).y;
            if (!up) continue;
            if (up<0) std::swap(b,c);
        }
        mesh.indices.insert(mesh.indices.end(),{a,b,c});
    }
}
void bridge(OEMModel& scene,const OEMModelLink& link,const Json& shape,std::size_t& remaining) {
    OEMMesh top;
    top.area=scene.area;
    top.linkKind=link.kind;
    top.tiers=link.floors;
    top.floor=link.floors.front();
    top.rgb=0xe4e4e4;
    top.opacity=.66f;
    bool closed=shape.contains("deck") && shape["deck"].boolean();
    if (shape.isNull()) deck(top,link.positions);
    else {
        check(link.kind=="bridge");
        surface(top,shape,link.positions,closed);
    }
    if (top.indices.empty()) return;
    auto used=top.indices.size()*(closed?2:1);
    check(used<=remaining);
    remaining-=used;
    if (closed || shape.isNull()) {
        auto limit=remaining/6;
        auto walls=sides(top,limit);
        remaining-=walls.indices.size();
        if (!walls.indices.empty()) scene.meshes.push_back(std::move(walls));
    }
    if (closed) {
        const auto count=static_cast<std::uint32_t>(top.vertices.size());
        const auto size=top.indices.size();
        for (std::uint32_t i=0;i<count;++i) {
            auto v=top.vertices[i];
            auto game=scene.game(v.position);
            game.y-=.5f;
            v.position=scene.scene(game);
            top.vertices.push_back(v);
        }
        for (std::size_t i=0;i<size;i+=3) {
            auto a=top.indices[i],b=top.indices[i+1],c=top.indices[i+2];
            top.indices.insert(top.indices.end(),{count+a,count+c,count+b});
        }
    }
    normals(top);
    scene.meshes.push_back(std::move(top));
}
}

void links(OEMModel& scene,const Json& rows,const Floors& floors) {
    static constexpr std::string_view kinds[]={"rope","lift","waterLift","launch","jumpMachine","zipline","bridge","rainbowBridge"};
    std::size_t remaining=6000000;
    std::map<std::pair<std::string,std::vector<int>>,Group> groups;
    for (const auto& row:items(rows)) {
        OEMModelLink link;
        link.id=row["id"].string();
        link.kind=row["kind"].string();
        if (std::find(std::begin(kinds),std::end(kinds),link.kind)==std::end(kinds)) continue;
        for (auto& id:items(row["floors"])) link.floors.push_back(floors.at(id.integer()));
        check(!link.floors.empty() && link.floors.size()<=items(row["positions"]).size());
        if (link.kind=="bridge" || link.kind=="rainbowBridge") {
            for (const auto& p:row["positions"].array()) link.positions.push_back(scene.scene(vec(p)));
            bridge(scene,link,row["surface"],remaining);
        } else {
            check(row["surface"].isNull());
            auto tiers=link.floors;
            std::sort(tiers.begin(),tiers.end());
            tiers.erase(std::unique(tiers.begin(),tiers.end()),tiers.end());
            line(scene,link,row,groups[{link.kind,std::move(tiers)}]);
        }
        scene.links.push_back(std::move(link));
    }
}
}
