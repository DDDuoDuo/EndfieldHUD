#pragma once
#include "native/map_pass.hpp"
#include <d3d11.h>
#include <wrl/client.h>
#include <cstdint>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>

namespace endfield::native {
std::span<const std::uint8_t> mapShader(std::string_view entry);
inline void mapCheck(HRESULT result,const char* label) {
    if(FAILED(result)) throw std::runtime_error(std::string(label)+" ("+std::to_string(result)+")");
}

inline Microsoft::WRL::ComPtr<ID3D11VertexShader> mapVS(ID3D11Device* device,std::string_view entry) {
    const auto code=mapShader(entry);
    Microsoft::WRL::ComPtr<ID3D11VertexShader> value;
    mapCheck(device->CreateVertexShader(code.data(),code.size(),nullptr,&value),"Create map vertex shader");
    return value;
}
inline Microsoft::WRL::ComPtr<ID3D11PixelShader> mapPS(ID3D11Device* device,std::string_view entry) {
    const auto code=mapShader(entry);
    Microsoft::WRL::ComPtr<ID3D11PixelShader> value;
    mapCheck(device->CreatePixelShader(code.data(),code.size(),nullptr,&value),"Create map pixel shader");
    return value;
}

// Immutable mesh or material data when supplied, otherwise a reusable
// constant buffer updated on the renderer thread.
inline Microsoft::WRL::ComPtr<ID3D11Buffer> mapBuffer(ID3D11Device* device,UINT bindFlags,
                                                     const void* bytes,std::size_t size) {
    if (!size || size>UINT32_MAX) throw std::invalid_argument("Invalid map buffer size");
    D3D11_BUFFER_DESC desc{};
    desc.ByteWidth=UINT(size);
    desc.BindFlags=bindFlags;
    desc.Usage=bytes?D3D11_USAGE_IMMUTABLE:D3D11_USAGE_DEFAULT;
    D3D11_SUBRESOURCE_DATA init{bytes,0,0};
    Microsoft::WRL::ComPtr<ID3D11Buffer> value;
    mapCheck(device->CreateBuffer(&desc,bytes?&init:nullptr,&value),"Create map buffer");
    return value;
}
inline void mapConstants(ID3D11DeviceContext* context,UINT slot,ID3D11Buffer* buffer,const void* data=nullptr) {
    if (data) context->UpdateSubresource(buffer,0,nullptr,data,0,0);
    context->VSSetConstantBuffers(slot,1,&buffer);
    context->PSSetConstantBuffers(slot,1,&buffer);
}
// Packed four-byte pixels or one-byte cell IDs, immutable for this scene's lifetime.
inline Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> mapTexture(
        ID3D11Device* device,unsigned width,unsigned height,const void* data,
        DXGI_FORMAT format=DXGI_FORMAT_R8G8B8A8_UNORM) {
    D3D11_TEXTURE2D_DESC desc{};
    desc.Width=width;
    desc.Height=height;
    desc.ArraySize=desc.MipLevels=desc.SampleDesc.Count=1;
    desc.Format=format;
    desc.Usage=D3D11_USAGE_IMMUTABLE;
    desc.BindFlags=D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA init{data,(format==DXGI_FORMAT_R8_UINT || format==DXGI_FORMAT_R8_UNORM)?width:width*4,0};
    Microsoft::WRL::ComPtr<ID3D11Texture2D> texture;
    mapCheck(device->CreateTexture2D(&desc,&init,&texture),"Create map texture");
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> view;
    mapCheck(device->CreateShaderResourceView(texture.Get(),nullptr,&view),"Create map texture view");
    return view;
}
}
