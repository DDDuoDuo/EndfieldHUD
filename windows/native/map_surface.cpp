#include "native/map_surface.hpp"

namespace endfield::native {
MapSurface::MapSurface(ID3D11Device* device,unsigned side) : side_(side) {
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width=desc.Height=side;
    desc.SampleDesc.Count=desc.ArraySize=1;
    desc.Format=DXGI_FORMAT_R8G8B8A8_UNORM;
    desc.BindFlags=D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    desc.MiscFlags=D3D11_RESOURCE_MISC_GENERATE_MIPS;
    ComPtr<ID3D11Texture2D> color,depth;
    mapCheck(device->CreateTexture2D(&desc,nullptr,&color),"Create map colour target");
    mapCheck(device->CreateRenderTargetView(color.Get(),nullptr,&color_),"Create map target view");
    mapCheck(device->CreateShaderResourceView(color.Get(),nullptr,&view_),"Sample map colour");
    desc.MipLevels=1;
    desc.Format=DXGI_FORMAT_D32_FLOAT;
    desc.BindFlags=D3D11_BIND_DEPTH_STENCIL;
    desc.MiscFlags=0;
    mapCheck(device->CreateTexture2D(&desc,nullptr,&depth),"Create map depth");
    mapCheck(device->CreateDepthStencilView(depth.Get(),nullptr,&depth_),"Create map depth view");
}
void MapSurface::draw(ID3D11Device* device,ID3D11DeviceContext* context,const MapPass& pass,Cache* prepared) {
    // Only called by the render owner, before the HUD binds its draw state.
    // Release every binding, including the previous frame's map SRV.
    context->ClearState();
    struct End {ID3D11DeviceContext* context; ~End(){context->ClearState();}} end{context};
    const float transparent[4]{};
    context->ClearRenderTargetView(color_.Get(),transparent);
    context->ClearDepthStencilView(depth_.Get(),D3D11_CLEAR_DEPTH,1,0);
    auto& cache=prepared && prepared->kind==typeid(pass) ? *prepared : local_;
    if (cache.kind!=typeid(pass)) cache={typeid(pass),{}};
    MapTarget target{device,context,color_.Get(),depth_.Get(),side_,cache.resources};
    pass.draw(target);
    context->OMSetRenderTargets(0,nullptr,nullptr);
    context->GenerateMips(view_.Get());
}
}
