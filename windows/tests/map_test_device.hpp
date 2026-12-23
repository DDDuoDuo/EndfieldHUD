#pragma once
#include "native/dxgi_adapter.hpp"
#include "native/map_surface.hpp"
#include <chrono>
#include <cstring>
#include <thread>
#include <vector>

namespace endfield::native {
// Owner-free harness. Uses the HUD adapter choice for measurements, WARP
// for deterministic pixel checks. Readbacks are outside all timed regions.
class MapTestDevice final {
    template<class T> using ComPtr=Microsoft::WRL::ComPtr<T>;
    ComPtr<ID3D11Device> device_;
    ComPtr<ID3D11DeviceContext> context_;
    std::unique_ptr<MapSurface> surface_;
    unsigned side_;
    ComPtr<ID3D11Query> start_,stop_,frequency_,sync_;
    void make(D3D11_QUERY kind,ComPtr<ID3D11Query>& query) {
        D3D11_QUERY_DESC desc{kind,0};
        mapCheck(device_->CreateQuery(&desc,&query),"Create map timer");
    }
    template<class T> T wait(ID3D11Query* query) {
        const auto limit=std::chrono::steady_clock::now()+std::chrono::seconds(15);
        T result{};
        for(;;) {
            const auto hr=context_->GetData(query,&result,sizeof(T),0);
            if(hr==S_OK) return result;
            mapCheck(hr,"Read map timer");
            if(std::chrono::steady_clock::now()>=limit) throw std::runtime_error("GPU timer timeout");
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    }
public:
    explicit MapTestDevice(unsigned side,bool warp=false):side_(side) {
        constexpr D3D_FEATURE_LEVEL level=D3D_FEATURE_LEVEL_11_0;
        mapCheck(warp ? D3D11CreateDevice(nullptr,D3D_DRIVER_TYPE_WARP,nullptr,D3D11_CREATE_DEVICE_BGRA_SUPPORT,&level,1,
                     D3D11_SDK_VERSION,&device_,nullptr,&context_) :
                     createHardwareD3D11Device(D3D11_CREATE_DEVICE_BGRA_SUPPORT,&level,1,&device_,nullptr,&context_),"Create test device");
        surface_=std::make_unique<MapSurface>(device_.Get(),side);
        make(D3D11_QUERY_EVENT,sync_);
        if(!warp) {
            make(D3D11_QUERY_TIMESTAMP_DISJOINT,frequency_);
            make(D3D11_QUERY_TIMESTAMP,start_);
            make(D3D11_QUERY_TIMESTAMP,stop_);
        }
    }
    void render(const MapPass& pass) {surface_->draw(device_.Get(),context_.Get(),pass);}
    void finish() {context_->End(sync_.Get());(void)wait<BOOL>(sync_.Get());}
    void begin() {
        if(!frequency_) throw std::logic_error("GPU timing needs hardware");
        context_->Begin(frequency_.Get());
        context_->End(start_.Get());
    }
    double elapsed() {
        context_->End(stop_.Get());
        context_->End(frequency_.Get());
        const auto times=wait<D3D11_QUERY_DATA_TIMESTAMP_DISJOINT>(frequency_.Get());
        if(times.Disjoint || !times.Frequency) throw std::runtime_error("Disjoint GPU timing");
        return double(wait<UINT64>(stop_.Get())-wait<UINT64>(start_.Get()))/double(times.Frequency);
    }
    std::vector<std::uint8_t> read() {
        ComPtr<ID3D11Resource> resource;
        surface_->view()->GetResource(&resource);
        D3D11_TEXTURE2D_DESC desc{};
        desc.Width=desc.Height=side_;
        desc.MipLevels=desc.SampleDesc.Count=desc.ArraySize=1;
        desc.Format=DXGI_FORMAT_R8G8B8A8_UNORM;
        desc.Usage=D3D11_USAGE_STAGING;
        desc.CPUAccessFlags=D3D11_CPU_ACCESS_READ;
        ComPtr<ID3D11Texture2D> pixels;
        mapCheck(device_->CreateTexture2D(&desc,nullptr,&pixels),"Create test staging texture");
        context_->CopySubresourceRegion(pixels.Get(),0,0,0,0,resource.Get(),0,nullptr);
        D3D11_MAPPED_SUBRESOURCE data{};
        std::vector<std::uint8_t> result(side_*side_*4);
        mapCheck(context_->Map(pixels.Get(),0,D3D11_MAP_READ,0,&data),"Read map pixels");
        for(unsigned y=0;y<side_;++y) std::memcpy(result.data()+y*side_*4,
            static_cast<std::uint8_t*>(data.pData)+y*data.RowPitch,side_*4);
        context_->Unmap(pixels.Get(),0);
        return result;
    }
};
}
