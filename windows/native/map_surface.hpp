#pragma once
#include "native/map_d3d.hpp"
#include <typeindex>

namespace endfield::native {
// Same-device render target, sampled directly by the HUD's encoded-sRGB
// input path. The command and GPU cache have separate lifetimes.
class MapSurface final {
    template<class T> using ComPtr=Microsoft::WRL::ComPtr<T>;
    ComPtr<ID3D11RenderTargetView> color_;
    ComPtr<ID3D11DepthStencilView> depth_;
    ComPtr<ID3D11ShaderResourceView> view_;
    ComPtr<ID3D11Texture2D> samples_,resolved_;
    unsigned side_;
public:
    MapSurface(ID3D11Device* device,unsigned side,bool multisample=false);
    bool multisampled() const noexcept { return samples_.Get()!=nullptr; }
    ID3D11ShaderResourceView* view() const {return view_.Get();}
    // Preparations can outlive one surface, but never their D3D device.
    struct Cache {
        std::type_index kind{typeid(void)};
        std::shared_ptr<void> resources;
    };
    void draw(ID3D11Device*,ID3D11DeviceContext*,const MapPass&,Cache* prepared=nullptr);
private:
    Cache local_;
};
}
