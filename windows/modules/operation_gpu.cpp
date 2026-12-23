#include "modules/operation_gpu.hpp"
#include "modules/operation_country.hpp"
#include "modules/hud_design_page.hpp"
#include "modules/map_presentation.hpp"
#include "modules/operation_player.hpp"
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
    Vector corners{},view{},world{},clouds{},countryUV{},transition{},player{},warp{};
    std::array<unsigned,4> masks{},counts{};
    std::array<Vector,32> colors{};
    std::array<Badge,32> badges{};
};
static_assert(sizeof(TerraConstants)==(10+32*3)*16);

struct TerraLayers : Pipeline {
    std::weak_ptr<const TerraResources> source;
    View relief,owners,fog,symbols,halo,beam,glyph,warp,edge;
    std::optional<SurveyArt> survey;
    struct Cloud { std::uint32_t mask{}; View field; };
    std::array<Cloud,2> fogCache{};
    ID3D11ShaderResourceView* density(ID3D11Device* device,const Terrain& frame,std::uint32_t mask) {
        if (!mask) return nullptr;
        if (fogCache[0].mask!=mask) {
            if (fogCache[1].mask!=mask)
                fogCache[1]={mask,cloudField(device,frame.resources->surface,~mask)};
            std::swap(fogCache[0],fogCache[1]);
        }
        return fogCache[0].field.Get();
    }
    ComPtr<ID3D11SamplerState> sampling;
    std::array<std::unique_ptr<CountryArt>,2> countries;
    CountryArt& country(ID3D11Device* device,const Terrain& frame,double inverse) {
        // Match TerraCountryCache. Switching Q / E between the same two
        // countries should only rebind a view, never repaint their paths.
        const auto matches=[&](const auto& entry) { return entry && entry->sector==frame.country && entry->keyText==frame.keyText; };
        if (!matches(countries[0])) {
            if (!matches(countries[1])) countries[1]=std::make_unique<CountryArt>(device,frame,inverse);
            std::swap(countries[0],countries[1]);
        }
        return *countries[0];
    }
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
        D3D11_SAMPLER_DESC sampler{};
        sampler.AddressU=sampler.AddressV=sampler.AddressW=D3D11_TEXTURE_ADDRESS_BORDER;
        sampler.Filter=D3D11_FILTER_MIN_MAG_LINEAR_MIP_POINT;
        sampler.ComparisonFunc=D3D11_COMPARISON_NEVER;
        sampler.MaxLOD=D3D11_FLOAT32_MAX;
        mapCheck(device->CreateSamplerState(&sampler,&sampling),"Create Terra sampler");
        relief=native::mapTexture(device,image.width,image.height,image.rgba.data());
        owners=native::mapTexture(device,grid.columns,grid.rows,grid.owners,DXGI_FORMAT_R8_UINT);
        std::vector<std::array<std::uint8_t,4>> planes(grain.pixel_count);
        for (std::size_t i=0;i<planes.size();++i)
            planes[i]={grain.noise[i],grain.light[i],grain.fine[i],grain.delay[i]};
        fog=native::mapTexture(device,grain.width,grain.height,planes.data());
        symbols=bufferView(device,DXGI_FORMAT_R8_UNORM,atlas.mask_data,atlas.mask_data_len);
        // Original WorldMapPinArtwork pixels, straight RGBA8 in top-left order.
        static_assert(sizeof(operation_player::halo)==191*208*4 && sizeof(operation_player::beam)==256*256*4 &&
                      sizeof(operation_player::glyph)==90*92*4);
        halo=native::mapTexture(device,191,208,operation_player::halo);
        beam=native::mapTexture(device,256,256,operation_player::beam);
        glyph=native::mapTexture(device,90,92,operation_player::glyph);
        std::vector<std::array<std::int8_t,2>> offsets(grain.pixel_count);
        for (std::size_t i=0;i<offsets.size();++i) offsets[i]={grain.warp_x[i],grain.warp_y[i]};
        warp=bufferView(device,DXGI_FORMAT_R8G8_SINT,offsets.data(),offsets.size());
        fixed.world={float(map.world_size.width),float(map.world_size.height),float(1./grid.step),
                     float(design::metric::headerHeight-design::centreBackdropCentre.y+side*.5)};
        fixed.clouds={float(grain.origin.x),float(grain.origin.y),float(1./grain.step),float(side)};
        const auto& cut=surface.edge;
        std::vector<std::array<std::uint8_t,4>> cells(cut.squares_len);
        for (std::size_t i=0;i<cells.size();++i) {
            const auto tile=cut.squares[i];
            const auto strength=tile==1 ? 0. : tile==2 ? .3 : tile==3 ? .24 : .3*std::pow(std::clamp(1.-cut.outward[i]/6.5,0.,1.),1.4);
            cells[i]={std::uint8_t(tile==1 ? 0 : tile==3 ? 153 : 255),std::uint8_t(std::round(strength*30)*8.5),0,0};
        }
        edge=native::mapTexture(device,cut.columns,cut.rows,cells.data());
        fixed.warp={0,0,float(cut.origin.x),float(cut.origin.y)};
        fixed.counts={unsigned(std::min(fixed.badges.size(),map.sectors_len+map.cities_len)),atlas.side};
        const auto id=[](hud_str_t value) { return std::string_view(reinterpret_cast<const char*>(value.data),value.len); };
        for (std::size_t i=0;i<fixed.counts[0];++i) {
            const auto label=i<map.sectors_len ? map.sectors[i].id : map.cities[i-map.sectors_len].id;
            for (const auto& entry:std::span(atlas.emblems,atlas.emblems_len)) if (id(entry.id)==id(label)) {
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
double projectTerrain(TerraConstants& out,const Terrain& frame,unsigned outputSide) {
    const auto& resources=*frame.resources;
    hud_point_t disc[]={{0,0},{side,0},{0,side},{side,side}},corners[4]{};
    auto camera=frame.camera;
    camera.is_flat=frame.tilt==0;
    if (hud_terra_unproject(camera,disc,4,corners)!=HUD_STATUS_OK)
        throw std::runtime_error("Terra projection failed");
    if (frame.tilt>0 && frame.tilt<1) {
        hud_point_t flat[4]{};
        camera.is_flat=1;
        if (hud_terra_unproject(camera,disc,4,flat)!=HUD_STATUS_OK)
            throw std::runtime_error("Terra flat projection failed");
        for (std::size_t i=0;i<4;++i) {
            corners[i].x=std::lerp(flat[i].x,corners[i].x,double(frame.tilt));
            corners[i].y=std::lerp(flat[i].y,corners[i].y,double(frame.tilt));
        }
    }
    double inverse=1;
    if (frame.country) {
        if (hud_terra_country_points(resources.view,*frame.country,corners,4,1,disc)!=HUD_STATUS_OK)
            throw std::runtime_error("Terra country projection failed");
        inverse=(disc[1].x-disc[0].x)/(corners[1].x-corners[0].x);
        if (frame.camera.is_flat) std::copy_n(disc,4,corners);
    }
    if (frame.home) {
        auto home=resources.surface.map.sectors[*frame.home].home;
        home.y+=resources.surface.map.cell_radius*.45;
        if (frame.home==frame.country && frame.camera.is_flat) {
            const auto stored=home;
            if (hud_terra_country_points(resources.view,*frame.home,&stored,1,0,&home)!=HUD_STATUS_OK)
                throw std::runtime_error("Terra home point");
        }
        hud_terra_projection_t p{};
        if (hud_terra_project(frame.camera,&home,1,&p)==HUD_STATUS_OK && p.depth_scale>0) {
            // WorldMapPinArtwork.playerGlyphAxis is the alpha centroid of
            // glyph.rgba's solid pixels. Centre that axis over the beam.
            out.player={float(p.point.x),float(p.point.y),float(MapSurfaceGeometry::unitScale*1.2*p.depth_scale),.44578593f};
        }
    }
    out.transition={frame.countryAlpha,float(5*inverse),float(inverse),0};
    if (frame.country) {
        const auto c=resources.surface.map.sectors[*frame.country].centroid;
        out.warp[0]=float(c.x);out.warp[1]=float(c.y);
    }
    const double width=corners[1].x-corners[0].x;
    const double weight=width/(corners[3].x-corners[2].x);
    if (!(weight>0) || !std::isfinite(weight)) throw std::runtime_error("Invalid Terra perspective");
    out.corners={float(corners[0].x),float(corners[0].y),float(corners[2].x*weight),float(corners[2].y*weight)};
    out.view={float(width),float(weight),1.f/float(outputSide),frame.dissolve};
    out.masks={frame.held,frame.cloudy,frame.prior,frame.country ? 1u<<*frame.country : 0u};
    if (frame.countryAlpha>=1) return inverse;
    const auto scale=outputSide/side;
    const auto& map=resources.surface.map;
    for (std::size_t i=0;i<out.counts[0];++i) {
        const auto* town=i<map.sectors_len ? nullptr : &map.cities[i-map.sectors_len];
        const auto sector=town ? town->sector : i;
        const auto anchor=town ? town->position : map.sectors[i].label;
        hud_terra_projection_t p{};
        if (hud_terra_project(frame.camera,&anchor,1,&p)!=HUD_STATUS_OK || p.depth_scale<=0) continue;
        if (p.point.y+design::centreBackdropCentre.y-side*.5<design::metric::headerHeight+16 ||
            std::hypot(p.point.x-side*.5,p.point.y-side*.5)>side*.5) continue;
        auto& badge=out.badges[i];
        if (!badge.crop[2]) continue;
        const bool active=((frame.held|frame.survey.pickable)&(1u<<sector))!=0;
        const double ds=(side/850.)*std::clamp(frame.camera.zoom,.3,3.4)*p.depth_scale*scale;
        const double k=ds*std::max(1.f,frame.survey.growth[i]);
        const double emblem=(town ? 32 : active ? 54 : 38)*k;
        const double title=(town ? 12 : active ? 19 : 13)*k;
        const double y=p.point.y*scale-((town ? 15 : 17)*ds+title-2*k+emblem);
        badge.rect[0]=int(std::round(p.point.x*scale+emblem*(24./225-.5)));
        badge.rect[1]=int(std::round(y+emblem*12/225));
        badge.rect[2]=std::max(1,int(std::round(emblem*192/225)));
        out.colors[i][3]=active ? 1.f : 216.f/255;
    }
    return inverse;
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
    const auto inverse=projectTerrain(values,*this,t.side);
    ID3D11ShaderResourceView *art=nullptr,*clearing=nullptr;
    if (country) {
        auto& entry=layers->country(t.device,*this,inverse);
        values.countryUV=entry.uv;
        art=entry.view.Get();
        clearing=entry.clearing.Get();
    }
    ID3D11ShaderResourceView *outline=nullptr,*cloud=nullptr,*previous=nullptr;
    if (countryAlpha<1) {
        auto& overlay=layers->survey;
        if (!overlay || overlay->held!=held || overlay->home!=home || overlay->survey!=survey)
            overlay.emplace(t.device,*this);
        outline=overlay->view.Get();
        cloud=layers->density(t.device,*this,cloudy);
        previous=prior==cloudy ? cloud : layers->density(t.device,*this,prior);
    }
    ID3D11ShaderResourceView* inputs[]{layers->relief.Get(),layers->owners.Get(),layers->fog.Get(),layers->symbols.Get(),art,
        layers->halo.Get(),layers->beam.Get(),layers->glyph.Get(),layers->warp.Get(),clearing,outline,cloud,previous,layers->edge.Get()};
    auto* sampler=layers->sampling.Get();
    t.context->PSSetSamplers(0,1,&sampler);
    t.context->PSSetShaderResources(0,UINT(std::size(inputs)),inputs);
    layers->begin(t,0,&values);
    if (countryAlpha<1) {
        t.context->OMSetBlendState(layers->shadow.Get(),nullptr,UINT32_MAX);
        t.context->DrawInstanced(6,2*values.counts[0],0,0);
    }
    ID3D11ShaderResourceView* empty[std::size(inputs)]{};
    t.context->PSSetShaderResources(0,UINT(std::size(empty)),empty);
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
