#pragma once
#include "modules/operation_gpu.hpp"
#include "native/map_d3d.hpp"

namespace endfield::modules::operation_gpu {
// The ownership and cost/selection overlays change only on progress or theme
// changes. Sample these same world coordinates throughout pans and flights.
struct SurveyArt {
    Survey survey;
    std::uint32_t held;
    std::optional<std::size_t> home;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> view;
    SurveyArt(ID3D11Device*,const Terrain&);
};
Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> cloudField(ID3D11Device*,const hud_terra_surface_t&,std::uint32_t held);

// One prepainted sector in original Terra coordinates. Only the device cache
// holds a texture. The page never owns a D2D object or a resource snapshot.
struct CountryArt {
    std::size_t sector{};
    std::string keyText;
    Vector uv{};
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> view,clearing;
    CountryArt(ID3D11Device*,const Terrain&,double inverseEnlargement);
};
}
