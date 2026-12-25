#include "modules/oem_3d.hpp"
#include "modules/oem_routes.hpp"
#include "modules/oem_markers.hpp"
#include "native/layer_raster.hpp"
#include "native/layer_image_source.hpp"
#include "modules/map_canvas.hpp"
#include "native/map_d3d.hpp"

#include <algorithm>
#include <array>
#include <cstddef>
#include <cmath>
#include <set>
#include <numeric>
#include <bit>
#include <cstring>
#include <type_traits>
#include <unordered_map>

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
    float side; float padding[3];
};
struct Surface {
    enum Kind : unsigned { slab,mechanism,ghost,bridge,rainbow,landmark,overview,contour,building,plate,hull };
    unsigned rgb;
    Kind kind;
    unsigned textured;
    float opacity;
    OEMOverviewStyle::Values diorama;
};
static_assert(sizeof(Camera)==96 && sizeof(Surface)==160);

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
        Surface material{!mesh.rgb && mesh.texture>=0?0xffffffu:mesh.rgb,kind,unsigned(mesh.texture>=0),mesh.opacity,{}};
        if (const auto& look=mesh.overviewStyle) {
            material.kind=Surface::Kind(unsigned(Surface::contour)+unsigned(look->kind));
            material.diorama=look->values;
        }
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
        using enum OEMLinkStyle::Mark;
        std::vector<Segment> items;
        for (std::size_t i=0;i<scene.links.size();++i) {
            const auto& path=scene.links[i];
            const auto* s=oemLinkStyle(path.kind);
            if (!s) continue;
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
    std::vector<std::size_t> order;
    V sortedEye{};

    Geometry(ID3D11Device* device,const std::shared_ptr<const OEMModel>& scene)
        :model(scene),paths(device,*scene) {
        batches.reserve(scene->meshes.size());
        for (const auto& m:scene->meshes) batches.emplace_back(device,m,scene->overview);
        for (const auto& t:scene->textures) {
            if (!t.width || !t.height || t.rgba.size()!=std::size_t(t.width)*t.height*4)
                throw std::runtime_error("Invalid OEM texture");
            textures.push_back(mapTexture(device,t.width,t.height,t.rgba.data()));
        }
        if (scene->overview) {
            if (!scene->meshes.empty() && scene->meshes.front().overviewStyle) {
                order.resize(batches.size());
                std::iota(order.begin(),order.end(),std::size_t{});
            }
            return;
        }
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

// Both passes composite premultiplied artwork onto the same HUD surface.
struct MapStates {
    ComPtr<ID3D11SamplerState> clamp;
    ComPtr<ID3D11BlendState> over;
    ComPtr<ID3D11RasterizerState> bothFaces;
    explicit MapStates(ID3D11Device* device) {
        D3D11_RASTERIZER_DESC raster{};
        raster.FillMode=D3D11_FILL_SOLID;
        raster.CullMode=D3D11_CULL_NONE;
        raster.FrontCounterClockwise=TRUE;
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
        D3D11_SAMPLER_DESC sampler{};
        sampler.Filter=D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        sampler.AddressU=sampler.AddressV=sampler.AddressW=D3D11_TEXTURE_ADDRESS_CLAMP;
        sampler.MaxAnisotropy=1;
        sampler.ComparisonFunc=D3D11_COMPARISON_NEVER;
        mapCheck(device->CreateSamplerState(&sampler,&clamp),"OEM clamped sampler");
    }
};

// OEMSpriteAtlas: keep decoded pictures on the device, with the little
// DirectWrite badges separate from their icons. Only the instance buffer
// changes while a camera moves or a stack count changes to a known number.
struct MarkerRenderer : MapStates {
    using Box=std::array<float,4>;
    struct Instance {
        Box position,plate,plateBox,icon,sub,badge,badgeBox,look;
    };
    struct Entry { std::weak_ptr<const void> source; Box uv; };
    static constexpr UINT side=2048,gutter=2; // OEMRules.Scene.atlasMaximumSide and atlasGutter
    std::unordered_map<const void*,Entry> pictures;
    UINT x{},y{},shelf{},capacity{};
    ComPtr<ID3D11Texture2D> atlas;
    ComPtr<ID3D11ShaderResourceView> view;
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    ComPtr<ID3D11InputLayout> layout;
    ComPtr<ID3D11Buffer> instances,uniforms;
    std::vector<Instance> batch;

    explicit MarkerRenderer(ID3D11Device* device):MapStates(device) {
        D3D11_TEXTURE2D_DESC desc{};
        desc.Width=desc.Height=side;
        desc.ArraySize=desc.SampleDesc.Count=desc.MipLevels=1;
        desc.Format=DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.BindFlags=D3D11_BIND_SHADER_RESOURCE;
        mapCheck(device->CreateTexture2D(&desc,nullptr,&atlas),"Create OEM marker atlas");
        mapCheck(device->CreateShaderResourceView(atlas.Get(),nullptr,&view),"Sample OEM marker atlas");
        vs=mapVS(device,"OEMMarkerVS");
        ps=mapPS(device,"OEMMarkerPS");
        uniforms=mapBuffer(device,D3D11_BIND_CONSTANT_BUFFER,nullptr,2*sizeof(Box));
        static_assert(sizeof(Instance)==8*sizeof(Box));
        D3D11_INPUT_ELEMENT_DESC attributes[8]{};
        for (UINT i=0;i<std::size(attributes);++i)
            attributes[i]={"TEXCOORD",i,DXGI_FORMAT_R32G32B32A32_FLOAT,0,UINT(i*sizeof(Box)),D3D11_INPUT_PER_INSTANCE_DATA,1};
        const auto code=mapShader("OEMMarkerVS");
        mapCheck(device->CreateInputLayout(attributes,UINT(std::size(attributes)),code.data(),code.size(),&layout),"OEM marker layout");
    }
    template<class Image> bool place(ID3D11DeviceContext* ctx,const std::shared_ptr<const Image>& image,Box& uv) {
        if (!image) return true;
        if (auto found=pictures.find(image.get());found!=pictures.end() && !found->second.source.expired()) {
            uv=found->second.uv;
            return true;
        }
        UINT w,h;
        const std::uint8_t* pixels;
        if constexpr (std::is_same_v<Image,LayerMemoryImage>) {
            w=image->width();h=image->height();pixels=image->premultipliedBGRA().data();
        } else {
            w=image->width;h=image->height;pixels=image->straightRGBA.data();
        }
        if (x+w+gutter>side) { x=0;y+=shelf+gutter;shelf=0; }
        if (w+gutter>side || y+h+gutter>side) return false;
        const D3D11_BOX box{x,y,0,x+w,y+h,1};
        ctx->UpdateSubresource(atlas.Get(),0,&box,pixels,w*4,0);
        uv={float(x),float(y),float(w),float(h)};
        pictures[image.get()]={image,uv};
        x+=w+gutter;
        shelf=std::max(shelf,h);
        return true;
    }
    void submit(MapTarget& target) {
        if (batch.empty()) return;
        auto* ctx=target.context;
        if (batch.size()>capacity) {
            capacity=std::bit_ceil(UINT(batch.size()));
            D3D11_BUFFER_DESC desc{};
            desc.ByteWidth=UINT(capacity*sizeof(Instance));
            desc.Usage=D3D11_USAGE_DYNAMIC;
            desc.BindFlags=D3D11_BIND_VERTEX_BUFFER;
            desc.CPUAccessFlags=D3D11_CPU_ACCESS_WRITE;
            mapCheck(target.device->CreateBuffer(&desc,nullptr,instances.ReleaseAndGetAddressOf()),"Allocate OEM marker instances");
        }
        D3D11_MAPPED_SUBRESOURCE mapped{};
        mapCheck(ctx->Map(instances.Get(),0,D3D11_MAP_WRITE_DISCARD,0,&mapped),"Stream OEM marker positions");
        std::memcpy(mapped.pData,batch.data(),batch.size()*sizeof(Instance));
        ctx->Unmap(instances.Get(),0);
        const UINT stride=sizeof(Instance),offset=0;
        ctx->IASetVertexBuffers(0,1,instances.GetAddressOf(),&stride,&offset);
        ctx->PSSetShaderResources(0,1,view.GetAddressOf());
        ctx->DrawInstanced(4,UINT(batch.size()),0,0);
        ID3D11ShaderResourceView* empty=nullptr;
        ctx->PSSetShaderResources(0,1,&empty);
        batch.clear();
    }
    void draw(MapTarget& target,const OEMMarkerFrame& frame,const Camera* camera=nullptr) {
        auto* ctx=target.context;
        const D3D11_VIEWPORT viewport{0,0,float(target.side),float(target.side),0,1};
        ctx->RSSetViewports(1,&viewport);
        ctx->RSSetState(bothFaces.Get());
        ctx->OMSetRenderTargets(1,&target.color,camera?target.depth:nullptr);
        ctx->OMSetBlendState(over.Get(),nullptr,UINT32_MAX);
        ctx->IASetInputLayout(layout.Get());
        ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        ctx->VSSetShader(vs.Get(),nullptr,0);
        ctx->PSSetShader(ps.Get(),nullptr,0);
        ctx->PSSetSamplers(0,1,clamp.GetAddressOf());
        constexpr auto center=MapCanvas::mapCenter;
        constexpr auto diameter=float(MapCanvas::mapFrame.width);
        const Box constants[]={{float(frame.accent.r),float(frame.accent.g),float(frame.accent.b),1.f/side},
                               {2.f/diameter,diameter/float(target.side),camera?1.f:0.f,0}};
        mapConstants(ctx,3,uniforms.Get(),constants);
        batch.clear();
        batch.reserve(frame.visible.size());
        for (const auto& item:frame.visible) {
            const auto& m=item.symbol;
            Instance data{};
            const auto prepare=[&] {
                return place(ctx,m.plate,data.plate) && place(ctx,m.icon,data.icon) &&
                       place(ctx,m.sub,data.sub) && place(ctx,m.badge,data.badge);
            };
            if (!prepare()) {
                // Flush in paint order before reusing the bounded sheet.
                // A rare oversized source cannot drop the rest of the frame.
                submit(target);
                x=y=shelf=0;
                pictures.clear();
                if (!prepare()) continue;
            }
            data.position={float(item.center.x-center.x),float(item.center.y-center.y),
                           m.bare?1.f:0.f,m.goal?1.f:0.f};
            if (m.plate) {
                const auto b=m.plate->bounds;
                data.plateBox={float(b.x-25),float(b.y-25),float(b.width),float(b.height)};
            }
            if (m.badge) {
                const auto b=m.badge->bounds;
                data.badgeBox={float(m.badgeOrigin.x+b.x),float(m.badgeOrigin.y+b.y),float(b.width),float(b.height)};
            }
            // project() in oem_gpu.hlsl with OEMRules.Scene.iconPull. All
            // fragments of a sprite share this depth, including the badge.
            const float depth=camera && item.anchor
                ? .5f-(dot(*item.anchor-camera->centre,camera->eye)+1.6f)/(4*camera->span) : 0.f;
            data.look={m.grey?1.f:0.f,m.collected?(m.bare?.5f:.3f):1.f,m.progress,depth};
            batch.push_back(data);
        }
        submit(target);
        ctx->OMSetRenderTargets(0,nullptr,nullptr);
    }
};

struct SceneRenderer : MapStates {
    ComPtr<ID3D11VertexShader> terrainVS,shadowVS,linkVS;
    ComPtr<ID3D11PixelShader> terrainPS,linkPS;
    ComPtr<ID3D11InputLayout> terrain,links;
    ComPtr<ID3D11Buffer> uniforms;
    ComPtr<ID3D11SamplerState> repeat,compare;
    ComPtr<ID3D11DepthStencilState> solid,overlay,always;
    ComPtr<ID3D11BlendState> additive;
    ComPtr<ID3D11RasterizerState> frontCull,backCull;
    std::unique_ptr<Geometry> geometry;
    std::unique_ptr<MarkerRenderer> markers;

    explicit SceneRenderer(ID3D11Device* device):MapStates(device) {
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

        D3D11_DEPTH_STENCIL_DESC depth{};
        depth.DepthEnable=TRUE;
        depth.DepthFunc=D3D11_COMPARISON_LESS_EQUAL;
        depth.DepthWriteMask=D3D11_DEPTH_WRITE_MASK_ALL;
        mapCheck(device->CreateDepthStencilState(&depth,&solid),"OEM terrain depth");
        depth.DepthWriteMask=D3D11_DEPTH_WRITE_MASK_ZERO;
        mapCheck(device->CreateDepthStencilState(&depth,&overlay),"OEM overlay depth");
        depth.DepthEnable=FALSE;
        mapCheck(device->CreateDepthStencilState(&depth,&always),"OEM overview without depth");
        D3D11_BLEND_DESC blend{};
        over->GetDesc(&blend);
        auto& color=blend.RenderTarget[0];
        color.DestBlend=color.DestBlendAlpha=D3D11_BLEND_ONE;
        color.SrcBlendAlpha=D3D11_BLEND_ZERO;
        mapCheck(device->CreateBlendState(&blend,&additive),"OEM overview additive light");
        D3D11_RASTERIZER_DESC raster{};
        bothFaces->GetDesc(&raster);
        raster.CullMode=D3D11_CULL_FRONT;
        mapCheck(device->CreateRasterizerState(&raster,&frontCull),"OEM overview front cull");
        raster.CullMode=D3D11_CULL_BACK;
        mapCheck(device->CreateRasterizerState(&raster,&backCull),"OEM overview back cull");
        D3D11_SAMPLER_DESC sampler{};
        clamp->GetDesc(&sampler);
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
            (model.minimum+model.maximum)*.5f,model.centre.y,float(target.side),{}};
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
        const auto drawMesh=[&](std::size_t i) {
            const auto& batch=scene.batches[i];
            const auto tex=model.meshes[i].texture;
            if (tex>=0) {
                const auto slot=std::size_t(tex);
                ctx->PSSetShaderResources(0,1,scene.textures.at(slot).GetAddressOf());
                ctx->PSSetSamplers(0,1,(model.textures[slot].clamps?clamp:repeat).GetAddressOf());
            }
            mapConstants(ctx,1,frame.layers[i]==Layer::ghost?batch.ghost.Get():batch.style.Get());
            batch.draw(ctx);
        };
        if (!scene.order.empty()) {
            // OEMOverviewFrame sorts within each authored order, farthest
            // first. A pan or zoom preserves the order until the next orbit.
            if (scene.sortedEye.x!=b.eye.x || scene.sortedEye.y!=b.eye.y || scene.sortedEye.z!=b.eye.z) {
                scene.sortedEye=b.eye;
                std::sort(scene.order.begin(),scene.order.end(),[&](auto i,auto j) {
                    const auto& x=*model.meshes[i].overviewStyle;
                    const auto& y=*model.meshes[j].overviewStyle;
                    if (x.order!=y.order) return x.order<y.order;
                    const auto a=dot(x.origin,b.eye),z=dot(y.origin,b.eye);
                    return a!=z?a<z:i<j;
                });
            }
            for (auto i:scene.order) {
                if (frame.layers[i]==Layer::hidden || !scene.batches[i].count) continue;
                const auto& s=*model.meshes[i].overviewStyle;
                ctx->OMSetDepthStencilState((s.depthAlways?always:s.writesDepth?solid:overlay).Get(),0);
                ctx->OMSetBlendState((s.additive?additive:over).Get(),nullptr,UINT32_MAX);
                ctx->RSSetState((s.cull==1?frontCull:s.cull==2?backCull:bothFaces).Get());
                drawMesh(i);
            }
        } else for (auto layer:{Layer::solid,Layer::overlay,Layer::ghost,Layer::landmark}) {
            if (layer==Layer::overlay) ctx->OMSetDepthStencilState(overlay.Get(),0);
            for (std::size_t i=0;i<scene.batches.size();++i)
                if (frame.layers[i]==layer && scene.batches[i].count) drawMesh(i);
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
        if (frame.markers && !frame.markers->visible.empty()) {
            // Keep the solid floors' depth, without ever writing icon depth
            // over a neighbouring icon or reading GPU pixels back to the CPU.
            if (!markers) markers=std::make_unique<MarkerRenderer>(target.device);
            ctx->OMSetDepthStencilState(overlay.Get(),0);
            markers->draw(target,*frame.markers,&camera);
        }
        ctx->OMSetRenderTargets(0,nullptr,nullptr);
    }
};
struct RouteRenderer : MapStates {
    // Matches the RouteView constant buffer in oem_gpu.hlsl.
    struct View {
        float x,y,scale,unit;
        float card,hover,bands,casing;
        float red,green,blue,bubble;
    };
    ComPtr<ID3D11VertexShader> vs;
    ComPtr<ID3D11PixelShader> ps;
    ComPtr<ID3D11InputLayout> layout;
    ComPtr<ID3D11BlendState> maximum;
    ComPtr<ID3D11Buffer> uniforms,pieces;
    ComPtr<ID3D11ShaderResourceView> icon;
    std::shared_ptr<const OEMRoutePlan> plan;
    std::shared_ptr<const LayerMemoryImage> bubble;

    explicit RouteRenderer(ID3D11Device* device):MapStates(device) {
        vs=mapVS(device,"OEMRouteVS");
        ps=mapPS(device,"OEMRoutePS");
        uniforms=mapBuffer(device,D3D11_BIND_CONSTANT_BUFFER,nullptr,sizeof(View));
        using Piece=OEMRoutePlan::Piece;
        constexpr auto instance=D3D11_INPUT_PER_INSTANCE_DATA;
        constexpr D3D11_INPUT_ELEMENT_DESC desc[]={
            {"POSITION",0,DXGI_FORMAT_R32G32B32A32_FLOAT,0,offsetof(Piece,ax),instance,1},
            {"TEXCOORD",0,DXGI_FORMAT_R32G32B32A32_FLOAT,0,offsetof(Piece,prefix),instance,1},
            {"TEXCOORD",1,DXGI_FORMAT_R32G32_UINT,0,offsetof(Piece,symbol),instance,1}
        };
        const auto code=mapShader("OEMRouteVS");
        mapCheck(device->CreateInputLayout(desc,UINT(std::size(desc)),code.data(),code.size(),&layout),"OEM route layout");
        D3D11_BLEND_DESC blend{};
        over->GetDesc(&blend);
        auto& rt=blend.RenderTarget[0];
        // One continuous translucent casing, including at segment joins.
        rt.DestBlend=rt.DestBlendAlpha=D3D11_BLEND_ONE;
        rt.BlendOp=rt.BlendOpAlpha=D3D11_BLEND_OP_MAX;
        mapCheck(device->CreateBlendState(&blend,&maximum),"OEM route casing blend");
    }
    void draw(MapTarget& target,const OEMRouteFrame& frame) {
        if (plan!=frame.plan) {
            const auto& data=frame.plan->pieces;
            pieces=mapBuffer(target.device,D3D11_BIND_VERTEX_BUFFER,data.data(),sizeof(data.front())*data.size());
            plan=frame.plan;
        }
        if (bubble!=frame.bubble) {
            const auto& next=frame.bubble;
            icon.Reset();
            if (next) icon=mapTexture(target.device,next->width(),next->height(),next->premultipliedBGRA().data(),
                                      DXGI_FORMAT_B8G8R8A8_UNORM);
            bubble=next;
        }
        auto* ctx=target.context;
        const D3D11_VIEWPORT viewport{0,0,float(target.side),float(target.side),0,1};
        ctx->RSSetViewports(1,&viewport);
        ctx->RSSetState(bothFaces.Get());
        ctx->OMSetRenderTargets(1,&target.color,nullptr);
        ctx->IASetInputLayout(layout.Get());
        ctx->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
        const UINT stride=sizeof(OEMRoutePlan::Piece),offset=0;
        ctx->IASetVertexBuffers(0,1,pieces.GetAddressOf(),&stride,&offset);
        ctx->VSSetShader(vs.Get(),nullptr,0);
        ctx->PSSetShader(ps.Get(),nullptr,0);
        ctx->PSSetSamplers(0,1,clamp.GetAddressOf());
        ctx->PSSetShaderResources(0,1,icon.GetAddressOf());
        View view{float(frame.center.x),float(frame.center.y),float(frame.scale),2.f/float(target.side),
                  float(frame.elapsed[0]),float(frame.elapsed[1]),frame.bands?1.f:0.f,1.f,
                  float(frame.accent.r),float(frame.accent.g),float(frame.accent.b),bubble?1.f:0.f};
        ctx->OMSetBlendState(maximum.Get(),nullptr,UINT32_MAX);
        mapConstants(ctx,2,uniforms.Get(),&view);
        ctx->DrawInstanced(4,UINT(plan->strokes),0,0);
        view.casing=0;
        ctx->OMSetBlendState(over.Get(),nullptr,UINT32_MAX);
        mapConstants(ctx,2,uniforms.Get(),&view);
        ctx->DrawInstanced(4,UINT(plan->pieces.size()),0,0);
        ID3D11ShaderResourceView* empty=nullptr;
        ctx->PSSetShaderResources(0,1,&empty);
        ctx->OMSetRenderTargets(0,nullptr,nullptr);
    }
};
}

// OEMRouteScene and OEMRouteLayout. Resolve relations in file order, then
// include the related butterfly paths. Hover reuses what the card draws.
OEMRoutePlan::OEMRoutePlan(const std::vector<OEMRoute>& records,std::array<std::string,2> ids,double pixelScale)
    : points(std::move(ids)) {
    using Style=OEMRoute::Style;
    using Point=design::Point;
    const auto distance=[](Point a,Point b){return std::hypot(a.x-b.x,a.y-b.y);};
    std::set<const OEMRoute*> used;
    std::vector<Piece> dots;
    constexpr std::size_t maxSegments=32768;
    for (unsigned scene=0;scene<2;++scene) {
        const auto& id=points[scene];
        if (id.empty()) continue;
        std::vector<const OEMRoute*> selected;
        std::set<std::string> anchors;
        for (const auto& record:records) {
            if (record.anchor!=id && record.target!=id) continue;
            if (!record.target.empty()) anchors.insert(record.anchor);
            if (used.insert(&record).second) selected.push_back(&record);
        }
        if (!anchors.empty()) for (const auto& record:records) {
            const auto kind=record.lines.front().style;
            if ((kind==Style::branch || kind==Style::butterfly) && anchors.contains(record.anchor) &&
                used.insert(&record).second) selected.push_back(&record);
        }
        const auto first=pieces.size(),firstDot=dots.size();
        const auto dot=[&](Point at,Symbol symbol) {
            if (dots.size()-firstDot<256)
                dots.push_back({float(at.x),float(at.y),float(at.x),float(at.y),0,0,0,0,symbol,scene});
        };
        std::size_t lineCount=0;
        double timeline=0;
        for (const auto* record:selected) {
            const OEMRoute::Line* prior=nullptr;
            double start=timeline;
            for (const auto& line:record->lines) {
                if (++lineCount>64 || pieces.size()>=maxSegments) break;
                const auto& path=line.points;
                if (path.empty()) continue;
                const bool together=prior && (line.style==Style::unlock || (line.radial && prior->radial &&
                                              prior->points.front()==path.front()));
                if (!together) start=timeline;
                if (line.style==Style::branch) {
                    if (line.radial && !together) dot(path.front(),branchDot);
                    for (std::size_t i=line.radial?1:0;i<path.size() && dots.size()-firstDot<256;++i)
                        dot(path[i],memberDot);
                } else if (line.style==Style::relation) {
                    dot(record->target==id?path.front():path.back(),endDot);
                } else if (line.style==Style::unlock) {
                    dot(path.back(),bubble);
                    bubbles=true;
                }
                prior=&line;
                const auto begin=pieces.size();
                auto at=path.front();
                double length=0,mapLength=0;
                const auto append=[&](Point p) {
                    const double size=distance(at,p);
                    if (size>.0001 && pieces.size()<maxSegments) {
                        pieces.push_back({float(at.x),float(at.y),float(p.x),float(p.y),
                                          float(length),0,float(start),0,unsigned(line.style),scene});
                        length+=size;
                    }
                    at=p;
                };
                if (line.style==Style::trail) {
                    // Each cubic is tessellated only once. The curvature
                    // bounds the error, so straight runs need very few spans.
                    for (std::size_t i=1;i+2<path.size() && pieces.size()<maxSegments;i+=3) {
                        const auto a=at,b=path[i],c=path[i+1],d=path[i+2];
                        const auto turn=std::max(std::hypot(a.x-2*b.x+c.x,a.y-2*b.y+c.y),
                                                 std::hypot(b.x-2*c.x+d.x,b.y-2*c.y+d.y));
                        const auto steps=static_cast<int>(std::clamp(std::ceil(std::sqrt(12*turn)),1.,64.));
                        mapLength+=distance(a,d)/pixelScale;
                        for (int j=1;j<=steps;++j) {
                            const double t=double(j)/steps,u=1-t;
                            append({a.x*u*u*u+3*b.x*u*u*t+3*c.x*u*t*t+d.x*t*t*t,
                                    a.y*u*u*u+3*b.y*u*u*t+3*c.y*u*t*t+d.y*t*t*t});
                        }
                    }
                    bands|=length>0;
                } else {
                    for (std::size_t i=1;i<path.size();++i) append(path[i]);
                    mapLength=distance(path.front(),path.back())/pixelScale;
                }
                if (!(length>0)) continue;
                // OEMRules.Behavior.DrawIn in map units. A crate's three
                // helpers and the spokes from one branch start together.
                const auto k=std::sqrt(mapLength);
                const double time=line.style==Style::trail?std::min(1.2,.32+.080*k):
                                  line.style==Style::unlock?std::min(1.4,.5+.090*k):
                                  line.style==Style::relation?std::min(.76,.22+.052*k):
                                  std::min(.68,.16+.042*k);
                for (auto i=begin;i<pieces.size();++i) {
                    pieces[i].length=float(length);
                    pieces[i].duration=float(time);
                }
                timeline=std::max(timeline,start+time);
            }
        }
        if (timeline>9) for (auto i=first;i<pieces.size();++i) {
            pieces[i].begin*=float(9/timeline);
            pieces[i].duration*=float(9/timeline);
        }
        duration[scene]=std::min(timeline,9.);
    }
    strokes=pieces.size();
    pieces.insert(pieces.end(),dots.begin(),dots.end());
    if (!pieces.empty()) {
        float left=pieces.front().ax,right=left,top=pieces.front().ay,bottom=top;
        for (const auto& item:pieces) {
            left=std::min({left,item.ax,item.bx}); right=std::max({right,item.ax,item.bx});
            top=std::min({top,item.ay,item.by}); bottom=std::max({bottom,item.ay,item.by});
        }
        bounds={left,top,right-left,bottom-top};
    }
}

void OEMMarkerFrame::draw(native::MapTarget& target) const {
    if (!target.cache) target.cache=std::make_shared<MarkerRenderer>(target.device);
    static_cast<MarkerRenderer*>(target.cache.get())->draw(target,*this);
}

void OEMRouteFrame::draw(native::MapTarget& target) const {
    if (!plan || plan->pieces.empty()) return;
    if (!target.cache) target.cache=std::make_shared<RouteRenderer>(target.device);
    std::static_pointer_cast<RouteRenderer>(target.cache)->draw(target,*this);
}

void OEMFrame3D::draw(native::MapTarget& target) const {
    if (!target.cache) target.cache=std::make_shared<SceneRenderer>(target.device);
    std::static_pointer_cast<SceneRenderer>(target.cache)->draw(target,*this);
}
}
