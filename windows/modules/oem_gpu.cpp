#include "modules/oem_3d.hpp"
#include "modules/map_canvas.hpp"
#include "native/map_d3d.hpp"

#include <algorithm>
#include <array>
#include <cstddef>

namespace endfield::modules {
namespace {
using Microsoft::WRL::ComPtr;
using namespace native;
using V=OEMVec3;
using Layer=OEMFrame3D::Layer;
constexpr unsigned shadowSide=2048;

// Constant-buffer layouts match Camera and Surface in oem_gpu.hlsl.
struct Camera {
    V target; float scale;
    V right; float pixel;
    V up; float span;
    V eye; float ground;
    V centre; float seaLevel;
};
struct Surface {
    enum Kind : unsigned { slab,mechanism,ghost,bridge,rainbow,landmark,overview };
    unsigned rgb;
    Kind kind;
    unsigned textured;
    float opacity;
};
static_assert(sizeof(Camera)==80 && sizeof(Surface)==16);

struct Batch {
    ComPtr<ID3D11Buffer> vertices,indices,style,ghost;
    UINT count{};

    Batch(ID3D11Device* device,const OEMMesh& mesh,bool overview) {
        if (mesh.indices.empty() || mesh.vertices.empty()) return;
        count=UINT(mesh.indices.size());
        vertices=mapBuffer(device,D3D11_BIND_VERTEX_BUFFER,mesh.vertices.data(),mesh.vertices.size()*sizeof(OEMVertex));
        indices=mapBuffer(device,D3D11_BIND_INDEX_BUFFER,mesh.indices.data(),mesh.indices.size()*sizeof(std::uint32_t));
        const auto kind=overview?Surface::overview:mesh.landmark?Surface::landmark:
            mesh.linkKind=="rainbowBridge"?Surface::rainbow:!mesh.linkKind.empty()?Surface::bridge:
            mesh.mechanism?Surface::mechanism:Surface::slab;
        Surface material{!mesh.rgb && mesh.texture>=0?0xffffffu:mesh.rgb,kind,unsigned(mesh.texture>=0),mesh.opacity};
        style=mapBuffer(device,D3D11_BIND_CONSTANT_BUFFER,&material,sizeof(material));
        if (kind==Surface::slab) {
            material.kind=Surface::ghost;
            material.opacity=.13f;
            ghost=mapBuffer(device,D3D11_BIND_CONSTANT_BUFFER,&material,sizeof(material));
        }
    }
    void draw(ID3D11DeviceContext* context) const {
        const UINT stride=sizeof(OEMVertex),offset=0;
        context->IASetVertexBuffers(0,1,vertices.GetAddressOf(),&stride,&offset);
        context->IASetIndexBuffer(indices.Get(),DXGI_FORMAT_R32_UINT,0);
        context->DrawIndexed(count,0,0);
    }
};

struct Segment {
    V a,b;
    unsigned colour,shape;
    float gap,radius;
};
struct PathDraw { std::size_t path; UINT first,count; };
struct Paths {
    ComPtr<ID3D11Buffer> instances;
    std::vector<PathDraw> ranges;
    Paths(ID3D11Device* device,const OEMModel& scene) {
        enum Mark : unsigned { none,triangle,circle,square };
        struct Style { std::string_view kind; unsigned rgb; Mark mark; float gap; };
        static constexpr Style styles[]={
            {"rope",0xfffc51,triangle,0}, {"lift",0xffa232,circle,0},
            {"waterLift",0xffe524,triangle,0}, {"launch",0xac9ce0,square,3},
            {"jumpMachine",0xd96248,square,3}, {"zipline",0xffc428,circle,3},
            {"mechanismPaths",0xa3f2ef,none,2}
        };
        std::vector<Segment> items;
        for (std::size_t i=0;i<scene.links.size();++i) {
            const auto& path=scene.links[i];
            const auto* s=std::find_if(std::begin(styles),std::end(styles),[&](const Style& style){return style.kind==path.kind;});
            if (s==std::end(styles)) continue;
            const auto first=UINT(items.size());
            for (std::size_t j=1;j<path.positions.size();++j)
                items.push_back({path.positions[j-1],path.positions[j],s->rgb,none,s->gap,s->gap?1.1f:1.f});
            if (s->mark!=none) {
                float radius=s->mark==triangle?4.f:s->mark==circle?3.5f:2.75f;
                for (auto p:path.marks) items.push_back({p,p,s->rgb,s->mark,0,radius});
            }
            ranges.push_back({i,first,UINT(items.size())-first});
        }
        if (!items.empty()) instances=mapBuffer(device,D3D11_BIND_VERTEX_BUFFER,items.data(),items.size()*sizeof(Segment));
    }
    void draw(ID3D11DeviceContext* context,const OEMFrame3D& frame) const {
        const UINT stride=sizeof(Segment),offset=0;
        context->IASetVertexBuffers(0,1,instances.GetAddressOf(),&stride,&offset);
        context->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        const auto tier=frame.style.floor;
        for (const auto& draw:ranges) {
            const auto& path=frame.model->links[draw.path];
            if (frame.style.hiddenLinks.contains(path.kind) || (tier && !path.floors.empty() &&
                std::find(path.floors.begin(),path.floors.end(),tier)==path.floors.end())) continue;
            context->DrawInstanced(4,draw.count,0,draw.first);
        }
    }
};

// Scene-constant resources. Switching models retires the previous buffers
// together; the device's shaders, states and input layouts survive the swap.
struct Geometry {
    std::weak_ptr<const OEMModel> model;
    std::vector<Batch> batches;
    std::vector<ComPtr<ID3D11ShaderResourceView>> textures;
    Paths paths;
    ComPtr<ID3D11DepthStencilView> sunDepth;
    ComPtr<ID3D11ShaderResourceView> shadow;
    std::optional<int> shadowFloor;

    Geometry(ID3D11Device* device,const std::shared_ptr<const OEMModel>& scene)
        :model(scene),paths(device,*scene) {
        batches.reserve(scene->meshes.size());
        for (const auto& m:scene->meshes) batches.emplace_back(device,m,scene->overview);
        for (const auto& t:scene->textures) {
            if (!t.width || !t.height || t.rgba.size()!=std::size_t(t.width)*t.height*4)
                throw std::runtime_error("Invalid OEM texture");
            textures.push_back(mapTexture(device,t.width,t.height,t.rgba.data()));
        }
        if (scene->overview) return;
        D3D11_TEXTURE2D_DESC desc{};
        desc.Width=desc.Height=shadowSide;
        desc.ArraySize=desc.SampleDesc.Count=desc.MipLevels=1;
        desc.Format=DXGI_FORMAT_R32_TYPELESS;
        desc.BindFlags=D3D11_BIND_DEPTH_STENCIL|D3D11_BIND_SHADER_RESOURCE;
        ComPtr<ID3D11Texture2D> texture;
        mapCheck(device->CreateTexture2D(&desc,nullptr,&texture),"Create OEM shadow depth");
        D3D11_DEPTH_STENCIL_VIEW_DESC dsv{};
        dsv.Format=DXGI_FORMAT_D32_FLOAT;
        dsv.ViewDimension=D3D11_DSV_DIMENSION_TEXTURE2D;
        mapCheck(device->CreateDepthStencilView(texture.Get(),&dsv,&sunDepth),"Create OEM shadow target");
        D3D11_SHADER_RESOURCE_VIEW_DESC srv{};
        srv.Format=DXGI_FORMAT_R32_FLOAT;
        srv.ViewDimension=D3D11_SRV_DIMENSION_TEXTURE2D;
        srv.Texture2D.MipLevels=1;
        mapCheck(device->CreateShaderResourceView(texture.Get(),&srv,&shadow),"Create OEM shadow sampler view");
    }
};

struct SceneRenderer {
    ComPtr<ID3D11VertexShader> terrainVS,shadowVS,linkVS;
    ComPtr<ID3D11PixelShader> terrainPS,linkPS;
    ComPtr<ID3D11InputLayout> terrain,links;
    ComPtr<ID3D11Buffer> uniforms;
    ComPtr<ID3D11SamplerState> clamp,repeat,compare;
    ComPtr<ID3D11BlendState> over;
    ComPtr<ID3D11DepthStencilState> solid,overlay;
    ComPtr<ID3D11RasterizerState> bothFaces;
    std::unique_ptr<Geometry> geometry;

    explicit SceneRenderer(ID3D11Device* device) {
        terrainVS=mapVS(device,"OEMTerrainVS");
        shadowVS=mapVS(device,"OEMShadowVS");
        terrainPS=mapPS(device,"OEMTerrainPS");
        linkVS=mapVS(device,"OEMLinkVS");
        linkPS=mapPS(device,"OEMLinkPS");
        uniforms=mapBuffer(device,D3D11_BIND_CONSTANT_BUFFER,nullptr,sizeof(Camera));
        constexpr auto vertex=D3D11_INPUT_PER_VERTEX_DATA,instance=D3D11_INPUT_PER_INSTANCE_DATA;
        constexpr D3D11_INPUT_ELEMENT_DESC meshDesc[]={
            {"POSITION",0,DXGI_FORMAT_R32G32B32_FLOAT,0,offsetof(OEMVertex,position),vertex,0},
            {"NORMAL",0,DXGI_FORMAT_R32G32B32_FLOAT,0,offsetof(OEMVertex,normal),vertex,0},
            {"TEXCOORD",0,DXGI_FORMAT_R32G32_FLOAT,0,offsetof(OEMVertex,u),vertex,0},
            {"COLOR",0,DXGI_FORMAT_R32_UINT,0,offsetof(OEMVertex,rgb),vertex,0}
        };
        constexpr D3D11_INPUT_ELEMENT_DESC lineDesc[]={
            {"POSITION",0,DXGI_FORMAT_R32G32B32_FLOAT,0,offsetof(Segment,a),instance,1},
            {"POSITION",1,DXGI_FORMAT_R32G32B32_FLOAT,0,offsetof(Segment,b),instance,1},
            {"COLOR",0,DXGI_FORMAT_R32_UINT,0,offsetof(Segment,colour),instance,1},
            {"TEXCOORD",0,DXGI_FORMAT_R32_UINT,0,offsetof(Segment,shape),instance,1},
            {"TEXCOORD",1,DXGI_FORMAT_R32_FLOAT,0,offsetof(Segment,gap),instance,1},
            {"TEXCOORD",2,DXGI_FORMAT_R32_FLOAT,0,offsetof(Segment,radius),instance,1}
        };
        auto code=mapShader("OEMTerrainVS");
        mapCheck(device->CreateInputLayout(meshDesc,UINT(std::size(meshDesc)),code.data(),code.size(),&terrain),"OEM terrain layout");
        code=mapShader("OEMLinkVS");
        mapCheck(device->CreateInputLayout(lineDesc,UINT(std::size(lineDesc)),code.data(),code.size(),&links),"OEM link layout");

        D3D11_RASTERIZER_DESC raster{};
        raster.FillMode=D3D11_FILL_SOLID;
        raster.CullMode=D3D11_CULL_NONE;
        raster.DepthClipEnable=TRUE;
        mapCheck(device->CreateRasterizerState(&raster,&bothFaces),"OEM two-sided geometry");
        D3D11_BLEND_DESC blend{};
        auto& rt=blend.RenderTarget[0];
        rt.BlendEnable=TRUE;
        rt.SrcBlend=rt.SrcBlendAlpha=D3D11_BLEND_ONE;
        rt.DestBlend=rt.DestBlendAlpha=D3D11_BLEND_INV_SRC_ALPHA;
        rt.BlendOp=rt.BlendOpAlpha=D3D11_BLEND_OP_ADD;
        rt.RenderTargetWriteMask=D3D11_COLOR_WRITE_ENABLE_ALL;
        mapCheck(device->CreateBlendState(&blend,&over),"OEM premultiplied blend");
        D3D11_DEPTH_STENCIL_DESC depth{};
        depth.DepthEnable=TRUE;
        depth.DepthFunc=D3D11_COMPARISON_LESS_EQUAL;
        depth.DepthWriteMask=D3D11_DEPTH_WRITE_MASK_ALL;
        mapCheck(device->CreateDepthStencilState(&depth,&solid),"OEM terrain depth");
        depth.DepthWriteMask=D3D11_DEPTH_WRITE_MASK_ZERO;
        mapCheck(device->CreateDepthStencilState(&depth,&overlay),"OEM overlay depth");
        D3D11_SAMPLER_DESC sampler{};
        sampler.Filter=D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        sampler.AddressU=sampler.AddressV=sampler.AddressW=D3D11_TEXTURE_ADDRESS_CLAMP;
        sampler.MaxAnisotropy=1;
        sampler.ComparisonFunc=D3D11_COMPARISON_NEVER;
        mapCheck(device->CreateSamplerState(&sampler,&clamp),"OEM clamped sampler");
        sampler.Filter=D3D11_FILTER_COMPARISON_MIN_MAG_LINEAR_MIP_POINT;
        sampler.ComparisonFunc=D3D11_COMPARISON_LESS_EQUAL;
        mapCheck(device->CreateSamplerState(&sampler,&compare),"OEM shadow filter");
        sampler.Filter=D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        sampler.AddressU=sampler.AddressV=sampler.AddressW=D3D11_TEXTURE_ADDRESS_WRAP;
        sampler.ComparisonFunc=D3D11_COMPARISON_NEVER;
        mapCheck(device->CreateSamplerState(&sampler,&repeat),"OEM repeating sampler");
    }

    void draw(MapTarget& target,const OEMFrame3D& frame) {
        const auto& model=*frame.model;
        if (!geometry || geometry->model.lock()!=frame.model) {
            geometry.reset();
            geometry=std::make_unique<Geometry>(target.device,frame.model);
        }
        auto& scene=*geometry;
        const auto b=frame.camera.basis();
        const auto delta=model.maximum-model.minimum;
        constexpr auto pixel=2.f/float(MapCanvas::mapFrame.width);
        const Camera camera{frame.camera.target,frame.camera.scale*pixel,b.right,pixel,
            b.up,std::max({delta.x,delta.y,delta.z,1.f}),b.eye,model.minimum.y,
            (model.minimum+model.maximum)*.5f,model.centre.y};
        auto* ctx=target.context;
        const auto viewport=[&](unsigned side) {
            const D3D11_VIEWPORT rect{0,0,float(side),float(side),0,1};
            ctx->RSSetViewports(1,&rect);
        };
        const auto meshes=[&] {
            ctx->IASetInputLayout(terrain.Get());
            ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            ctx->VSSetShader(terrainVS.Get(),nullptr,0);
            ctx->PSSetShader(terrainPS.Get(),nullptr,0);
        };
        mapConstants(ctx,0,uniforms.Get(),&camera);
        ctx->RSSetState(bothFaces.Get());
        ctx->OMSetDepthStencilState(solid.Get(),0);
        if (scene.sunDepth && scene.shadowFloor!=frame.style.floor) {
            // Only the selected floor affects the shadow, never the orbit.
            viewport(shadowSide);
            ctx->OMSetRenderTargets(0,nullptr,scene.sunDepth.Get());
            ctx->ClearDepthStencilView(scene.sunDepth.Get(),D3D11_CLEAR_DEPTH,1,0);
            ctx->IASetInputLayout(terrain.Get());
            ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
            ctx->VSSetShader(shadowVS.Get(),nullptr,0);
            ctx->PSSetShader(nullptr,nullptr,0);
            for (std::size_t i=0;i<scene.batches.size();++i)
                if (frame.layers[i]==Layer::solid && scene.batches[i].ghost) scene.batches[i].draw(ctx);
            scene.shadowFloor=frame.style.floor;
        }
        viewport(target.side);
        ctx->OMSetRenderTargets(1,&target.color,target.depth);
        ctx->OMSetBlendState(over.Get(),nullptr,UINT32_MAX);
        ctx->PSSetShaderResources(1,1,scene.shadow.GetAddressOf());
        ctx->PSSetSamplers(1,1,compare.GetAddressOf());
        meshes();
        for (auto layer:{Layer::solid,Layer::overlay,Layer::ghost,Layer::landmark}) {
            if (layer==Layer::overlay) ctx->OMSetDepthStencilState(overlay.Get(),0);
            for (std::size_t i=0;i<scene.batches.size();++i) {
                const auto& batch=scene.batches[i];
                if (frame.layers[i]!=layer || !batch.count) continue;
                const int tex=model.meshes[i].texture;
                if (tex>=0) {
                    const auto slot=std::size_t(tex);
                    ctx->PSSetShaderResources(0,1,scene.textures.at(slot).GetAddressOf());
                    ctx->PSSetSamplers(0,1,(model.textures[slot].clamps?clamp:repeat).GetAddressOf());
                }
                mapConstants(ctx,1,layer==Layer::ghost?batch.ghost.Get():batch.style.Get());
                batch.draw(ctx);
            }
            if (layer==Layer::overlay && scene.paths.instances) {
                ctx->IASetInputLayout(links.Get());
                ctx->VSSetShader(linkVS.Get(),nullptr,0);
                ctx->PSSetShader(linkPS.Get(),nullptr,0);
                scene.paths.draw(ctx,frame);
                meshes();
            }
        }
        ID3D11ShaderResourceView* clearViews[2]{};
        ctx->PSSetShaderResources(0,2,clearViews);
        ctx->OMSetRenderTargets(0,nullptr,nullptr);
    }
};
}

void OEMFrame3D::draw(native::MapTarget& target) const {
    if (!target.cache) target.cache=std::make_shared<SceneRenderer>(target.device);
    std::static_pointer_cast<SceneRenderer>(target.cache)->draw(target,*this);
}
}
