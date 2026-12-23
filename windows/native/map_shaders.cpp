#include "native/map_d3d.hpp"
#include "native/oem_shaders.hpp"
#include "native/operation_shaders.hpp"
#include <d3dcompiler.h>
#include <mutex>

namespace endfield::native {
namespace {
template<class Entry,std::size_t Count,std::size_t Size>
std::span<const std::uint8_t> lookup(const Entry (&entries)[Count],const char (&source)[Size],std::string_view key) {
    for(std::size_t i=0;i<Count;++i) {
        const auto& e=entries[i];
        if(e.name!=key) continue;
        if(e.bytes) return {e.bytes,e.size};
        // The fallback only compiles an entry on first use. Blob storage
        // survives device suspension and window moves between adapters.
        static std::once_flag once[Count];
        static Microsoft::WRL::ComPtr<ID3DBlob> programs[Count];
        auto& code=programs[i];
        std::call_once(once[i],[&]{
            Microsoft::WRL::ComPtr<ID3DBlob> errors;
            HRESULT hr=D3DCompile(source,Size-1,nullptr,nullptr,nullptr,e.name.data(),e.profile.data(),
                D3DCOMPILE_IEEE_STRICTNESS | D3DCOMPILE_OPTIMIZATION_LEVEL3,0,&code,&errors);
            if(FAILED(hr) && errors) throw std::runtime_error(static_cast<const char*>(errors->GetBufferPointer()));
            mapCheck(hr,"Compile map program");
        });
        return {static_cast<const std::uint8_t*>(code->GetBufferPointer()),code->GetBufferSize()};
    }
    throw std::invalid_argument("Unknown map shader: "+std::string(key));
}
}
std::span<const std::uint8_t> mapShader(std::string_view key) {
    if(key.starts_with("OEM")) return lookup(oem_shaders::entries,oem_shaders::source,key);
    return lookup(operation_shaders::entries,operation_shaders::source,key);
}
}
