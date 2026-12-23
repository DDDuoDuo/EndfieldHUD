#include "modules/operation_gpu.hpp"
#include "modules/hud_design_page.hpp"
#include "modules/map_state.hpp"
#include "native/map_d3d.hpp"
#include <algorithm>
#include <cmath>
#include <numbers>

namespace endfield::modules::operation_gpu {
namespace {
using Microsoft::WRL::ComPtr;
using View=ComPtr<ID3D11ShaderResourceView>;
using native::mapCheck;
using native::mapPS;
using native::mapVS;
using native::MapTarget;
constexpr double side=design::centreBackdropRadius*2;

template<class T>
View bufferView(ID3D11Device* device,DXGI_FORMAT format,const T* data,std::size_t count) {
    const auto buffer=native::mapBuffer(device,D3D11_BIND_SHADER_RESOURCE,data,count*sizeof(T));
    D3D11_SHADER_RESOURCE_VIEW_DESC desc{};
    desc.Format=format;
    desc.ViewDimension=D3D11_SRV_DIMENSION_BUFFER;
    desc.Buffer.NumElements=UINT(count);
    View result;
    mapCheck(device->CreateShaderResourceView(buffer.Get(),&desc,&result),"Create Operation buffer view");
    return result;
}

// Both scenes paint their entire background before adding geometry. All
// resources bound here belong to this HUD device and surface.
struct Pipeline {
    ComPtr<ID3D11RasterizerState> raster;
    ComPtr<ID3D11VertexShader> screen, vertex;
    ComPtr<ID3D11PixelShader> background, pixel;
    ComPtr<ID3D11Buffer> constants;

    Pipeline(ID3D11Device* device,std::string_view bg,std::string_view vs,std::string_view ps,std::size_t size)
        :screen(mapVS(device,"OpScreen")),vertex(mapVS(device,vs)),
         background(mapPS(device,bg)),pixel(mapPS(device,ps)),
         constants(native::mapBuffer(device,D3D11_BIND_CONSTANT_BUFFER,nullptr,size)) {
        D3D11_RASTERIZER_DESC r{};
        r.FillMode=D3D11_FILL_SOLID;
        r.CullMode=D3D11_CULL_NONE;
        r.DepthClipEnable=TRUE;
        mapCheck(device->CreateRasterizerState(&r,&raster),"Create Operation rasterizer");
    }
    void begin(MapTarget& t,unsigned slot,const void* data) const {
        auto* c=t.context;
        const D3D11_VIEWPORT viewport{0,0,float(t.side),float(t.side),0,1};
        c->RSSetViewports(1,&viewport);
        c->RSSetState(raster.Get());
        c->IASetInputLayout(nullptr);
        c->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        c->OMSetBlendState(nullptr,nullptr,UINT32_MAX);
        c->OMSetDepthStencilState(nullptr,0);
        c->OMSetRenderTargets(1,&t.color,nullptr);
        native::mapConstants(c,slot,constants.Get(),data);
        c->VSSetShader(screen.Get(),nullptr,0);
        c->PSSetShader(background.Get(),nullptr,0);
        c->Draw(3,0);
        c->VSSetShader(vertex.Get(),nullptr,0);
        c->PSSetShader(pixel.Get(),nullptr,0);
    }
};

struct Badge { std::array<int,4> rect{},crop{}; };
struct TerraConstants {
    Vector corners{},view{},world{},clouds{},slab{};
    std::array<unsigned,4> masks{},counts{};
    std::array<Vector,32> colors{};
    std::array<Badge,32> badges{};
};
static_assert(sizeof(TerraConstants)==(7+32*3)*16);

struct TerraLayers : Pipeline {
    std::weak_ptr<const TerraResources> source;
    View relief,owners,fog,symbols;
    ComPtr<ID3D11BlendState> shadow;
    TerraConstants fixed;
    TerraLayers(ID3D11Device* device,const std::shared_ptr<const TerraResources>& resources)
        :Pipeline(device,"OpTerra","OpEmblem","OpEmblemColor",sizeof(TerraConstants)),source(resources) {
        const auto& image=resources->relief;
        const auto& surface=resources->surface;
        const auto& grid=surface.hover;
        const auto& grain=surface.fog;
        const auto& atlas=surface.emblems;
        const auto& map=surface.map;
        if (map.sectors_len>fixed.colors.size() || image.rgba.empty()) throw std::runtime_error("Invalid Terra surface");
        relief=native::mapTexture(device,image.width,image.height,image.rgba.data());
        owners=native::mapTexture(device,grid.columns,grid.rows,grid.owners,DXGI_FORMAT_R8_UINT);
        std::vector<std::array<std::uint8_t,4>> planes(grain.pixel_count);
        for (std::size_t i=0;i<planes.size();++i)
            planes[i]={grain.noise[i],grain.light[i],grain.fine[i],grain.delay[i]};
        fog=native::mapTexture(device,grain.width,grain.height,planes.data());
        symbols=bufferView(device,DXGI_FORMAT_R8_UNORM,atlas.mask_data,atlas.mask_data_len);
        fixed.world={float(map.world_size.width),float(map.world_size.height),float(1./grid.step),
                     float(design::metric::headerHeight-design::centreBackdropCentre.y+side*.5)};
        fixed.clouds={float(grain.origin.x),float(grain.origin.y),float(1./grain.step),float(side)};
        fixed.counts={unsigned(map.sectors_len),atlas.side};
        const auto id=[](hud_str_t value) { return std::string_view(reinterpret_cast<const char*>(value.data),value.len); };
        for (std::size_t i=0;i<map.sectors_len;++i) {
            const auto& sector=map.sectors[i];
            const auto color=sector.colour;
            fixed.colors[i]={float(color.red),float(color.green),float(color.blue)};
            for (const auto& entry:std::span(atlas.emblems,atlas.emblems_len)) if (id(entry.id)==id(sector.id)) {
                fixed.badges[i].rect[3]=int(entry.mask-atlas.mask_data);
                fixed.badges[i].crop={entry.x,entry.y,entry.width,entry.height};
                break;
            }
        }
        // Preserve the radial alpha already in the target. Multiplying
        // emblem ink by it also clips shadow edges extending past the disc.
        D3D11_BLEND_DESC blend{};
        auto& target=blend.RenderTarget[0];
        target.BlendEnable=TRUE;
        target.SrcBlend=D3D11_BLEND_DEST_ALPHA;
        target.DestBlend=D3D11_BLEND_INV_SRC_ALPHA;
        target.BlendOp=target.BlendOpAlpha=D3D11_BLEND_OP_ADD;
        target.SrcBlendAlpha=D3D11_BLEND_ZERO;
        target.DestBlendAlpha=D3D11_BLEND_ONE;
        target.RenderTargetWriteMask=D3D11_COLOR_WRITE_ENABLE_ALL;
        mapCheck(device->CreateBlendState(&blend,&shadow),"Create Terra emblem blend state");
    }
};

// The four points already contain the Rust tilt and country transform.
// The inverse width of a row is its homogeneous weight, linear in screen y.
void projectTerrain(TerraConstants& out,const Terrain& frame,unsigned outputSide) {
    const auto& resources=*frame.resources;
    hud_point_t disc[]={{0,0},{side,0},{0,side},{side,side}},corners[4]{};
    if (hud_terra_unproject(frame.camera,disc,4,corners)!=HUD_STATUS_OK)
        throw std::runtime_error("Terra projection failed");
    if (frame.country) {
        if (hud_terra_country_points(resources.view,*frame.country,corners,4,1,disc)!=HUD_STATUS_OK)
            throw std::runtime_error("Terra country projection failed");
        const auto& sector=resources.surface.map.sectors[*frame.country];
        const double inverseEnlargement=(disc[1].x-disc[0].x)/(corners[1].x-corners[0].x);
        out.slab={float(sector.bounds.y),float(sector.bounds.height),float(5*inverseEnlargement),float(sector.has_oval)};
        std::copy_n(disc,4,corners);
    }
    const double width=corners[1].x-corners[0].x;
    const double weight=width/(corners[3].x-corners[2].x);
    if (!(weight>0) || !std::isfinite(weight)) throw std::runtime_error("Invalid Terra perspective");
    out.corners={float(corners[0].x),float(corners[0].y),float(corners[2].x*weight),float(corners[2].y*weight)};
    out.view={float(width),float(weight),1.f/float(outputSide),frame.dissolve};
    out.masks={frame.held,frame.cloudy,frame.prior,frame.country ? 1u<<*frame.country : 0u};
    if (frame.country) return;
    const auto scale=outputSide/side;
    for (std::size_t i=0;i<resources.surface.map.sectors_len;++i) {
        hud_terra_projection_t p{};
        if (hud_terra_project(frame.camera,&resources.surface.map.sectors[i].label,1,&p)!=HUD_STATUS_OK || p.depth_scale<=0) continue;
        if (p.point.y+design::centreBackdropCentre.y-side*.5<design::metric::headerHeight+16 ||
            std::hypot(p.point.x-side*.5,p.point.y-side*.5)>MapSurfaceGeometry::radius) continue;
        const bool held=!frame.held || (frame.held & (1u<<i));
        auto& badge=out.badges[i];
        if (!badge.crop[2]) continue;
        const int length=int(std::round((held ? 54 : 38)*std::clamp(frame.camera.zoom*p.depth_scale,.5,1.)*scale));
        badge.rect[0]=int(std::round(p.point.x*scale))-length/2;
        badge.rect[1]=int(std::round((p.point.y-16)*scale))-length;
        badge.rect[2]=length;
        out.colors[i][3]=held ? 1.f : 170.f/255;
    }
}

struct BriefingConstants {
    Vector across,up,forward,sector,accent;
    std::array<Vector,3> sites;
    float radius;
    unsigned tileCount;
    float padding[2]{};
};
static_assert(sizeof(BriefingConstants)==9*16);

// One roof and two wall triangles per face, shared across every instance.
// The sign of the last component distinguishes walls from roofs.
template<std::size_t N>
void appendPrism(std::vector<Vector>& vertices) {
    std::array<Vector,N> corners{};
    for (std::size_t i=0;i<N;++i) {
        const double angle=(2.*double(i)+1)*std::numbers::pi/double(N);
        corners[i]={float(std::cos(angle)),float(std::sin(angle)),1,1};
    }
    for (std::size_t i=0;i<N;++i) {
        auto a=corners[i],b=corners[(i+1)%N];
        vertices.insert(vertices.end(),{{0,0,1,1},a,b});
        a[3]=b[3]=-float(.63+.32*std::sin(2.*double(i)*std::numbers::pi/double(N)+.7));
        auto lowA=a,lowB=b;
        lowA[2]=lowB[2]=0;
        vertices.insert(vertices.end(),{a,b,lowA,lowA,lowB,b});
    }
}

struct BriefingLayers : Pipeline {
    std::weak_ptr<const std::vector<Tile>> source;
    View geometry;
    BriefingLayers(ID3D11Device* device,const std::shared_ptr<const std::vector<Tile>>& tiles)
        :Pipeline(device,"OpGrid","OpBriefing","OpRelief",sizeof(BriefingConstants)),source(tiles) {
        std::vector<Vector> data;
        data.reserve(54+36+tiles->size());
        appendPrism<6>(data);
        appendPrism<4>(data);
        for (const auto& tile:*tiles)
            data.push_back({float(tile.x),float(tile.y),float(tile.height),float(.7*std::hypot(tile.x,tile.y))});
        geometry=bufferView(device,DXGI_FORMAT_R32G32B32A32_FLOAT,data.data(),data.size());
    }
};
} // namespace

void Terrain::draw(MapTarget& t) const {
    auto* layers=static_cast<TerraLayers*>(t.cache.get());
    if (!layers || layers->source.lock()!=resources) {
        t.cache=std::make_shared<TerraLayers>(t.device,resources);
        layers=static_cast<TerraLayers*>(t.cache.get());
    }
    auto values=layers->fixed;
    projectTerrain(values,*this,t.side);
    ID3D11ShaderResourceView* inputs[]{layers->relief.Get(),layers->owners.Get(),layers->fog.Get(),layers->symbols.Get()};
    t.context->PSSetShaderResources(0,4,inputs);
    layers->begin(t,0,&values);
    if (!country) {
        t.context->OMSetBlendState(layers->shadow.Get(),nullptr,UINT32_MAX);
        t.context->DrawInstanced(6,2*values.counts[0],0,0);
    }
    ID3D11ShaderResourceView* empty[4]{};
    t.context->PSSetShaderResources(0,4,empty);
}

void Briefing::draw(MapTarget& t) const {
    auto* layers=static_cast<BriefingLayers*>(t.cache.get());
    if (!layers || layers->source.lock()!=tiles) {
        t.cache=std::make_shared<BriefingLayers>(t.device,tiles);
        layers=static_cast<BriefingLayers*>(t.cache.get());
    }
    BriefingConstants values{across,up,forward,sector,accent,sites,radius,unsigned(tiles->size())};
    values.accent[3]=1.f/float(t.side);
    layers->begin(t,1,&values);
    t.context->OMSetRenderTargets(1,&t.color,t.depth);
    auto* buffer=layers->geometry.Get();
    t.context->VSSetShaderResources(4,1,&buffer);
    t.context->DrawInstanced(54,values.tileCount+3*siteCount,0,0);
    buffer=nullptr;
    t.context->VSSetShaderResources(4,1,&buffer);
}
} // namespace endfield::modules::operation_gpu
