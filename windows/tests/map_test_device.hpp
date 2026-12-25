#pragma once
#include "native/renderer.hpp"
#include "native/dxgi_adapter.hpp"
#include "native/map_surface.hpp"
#include <algorithm>
#include <chrono>
#include <iostream>
#include <cstring>
#include <thread>
#include <vector>

namespace endfield::native {
// Borrow the renderer's existing immediate context only in a timestamp run.
// The default tests keep their original device flags and submission path.
inline std::shared_ptr<void> initializeMapProbe(Renderer& renderer,HWND window,unsigned width,unsigned height,
                                                const std::filesystem::path& shader,bool timestamps) {
    RendererOptions options{Driver::hardware,shader,RenderTarget::offscreenForTests,timestamps};
    if (timestamps) {
        try {
            renderer.initialize(window,width,height,options);
            return renderer.mediaDevice();
        } catch (const std::exception& e) {
            std::cerr<<"gpu_span_skipped=device_unavailable "<<e.what()<<'\n';
            renderer.reset();
            options.mediaVideo=false;
        }
    }
    renderer.initialize(window,width,height,options);
    return {};
}

// A pair brackets each frame's map uploads through its final HUD draw.
// Keep the disjoint query open for the phase, then read all timestamps
// after its normal drain. No per-frame query waits or new GPU devices.
class MapGpuTimer final {
    template<class T> using ComPtr=Microsoft::WRL::ComPtr<T>;
    ID3D11Device* device_{};
    ComPtr<ID3D11DeviceContext> context_;
    ComPtr<ID3D11Query> frequency_,sync_;
    std::vector<ComPtr<ID3D11Query>> stamps_;
    std::size_t used_{};
    bool running_{};
    const char* skipped_{};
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
    explicit MapGpuTimer(ID3D11Device* device=nullptr):device_(device) {
        if (device_) device_->GetImmediateContext(&context_);
    }
    bool enabled() const {return device_!=nullptr;}
    void finish() {
        if (!sync_) make(D3D11_QUERY_EVENT,sync_);
        context_->End(sync_.Get());
        (void)wait<BOOL>(sync_.Get());
    }
    void begin(std::size_t frames) {
        if (!device_) return;
        used_=0;
        skipped_=nullptr;
        try {
            if (!frequency_) make(D3D11_QUERY_TIMESTAMP_DISJOINT,frequency_);
            while (stamps_.size()<frames*2) {
                ComPtr<ID3D11Query> query;
                make(D3D11_QUERY_TIMESTAMP,query);
                stamps_.push_back(std::move(query));
            }
        } catch (const std::runtime_error&) {skipped_="queries_unavailable";return;}
        context_->Begin(frequency_.Get());
        running_=true;
    }
    void stamp() {
        if (running_) context_->End(stamps_.at(used_++).Get());
    }
    void end() {
        if (running_) context_->End(frequency_.Get());
        running_=false;
    }
    std::vector<double> milliseconds() {
        std::vector<double> samples;
        if (!device_ || skipped_) return samples;
        if (!used_ || used_%2) throw std::logic_error("Missing GPU timestamp");
        try {
            const auto clock=wait<D3D11_QUERY_DATA_TIMESTAMP_DISJOINT>(frequency_.Get());
            if (clock.Disjoint || !clock.Frequency) {skipped_="disjoint";return {};}
            for (std::size_t i=0;i<used_;i+=2) {
                const auto start=wait<UINT64>(stamps_[i].Get());
                const auto stop=wait<UINT64>(stamps_[i+1].Get());
                if (stop<start) {skipped_="invalid_timestamp";return {};}
                samples.push_back(double(stop-start)*1000/double(clock.Frequency));
            }
        } catch (const std::runtime_error&) {skipped_="read_failed";return {};}
        return samples;
    }
    void report(std::vector<double> samples,std::string_view prefix={}) const {
        if (!device_) return;
        if (skipped_) {std::cout<<' '<<prefix<<"gpu_span_skipped="<<skipped_;return;}
        const auto first=samples.front();
        std::sort(samples.begin(),samples.end());
        const auto n=samples.size();
        std::cout<<' '<<prefix<<"gpu_span_samples="<<n<<' '<<prefix<<"gpu_span_first_ms="<<first
                 <<' '<<prefix<<"gpu_span_p50_ms="<<samples[(n-1)/2]
                 <<' '<<prefix<<"gpu_span_p95_ms="<<samples[(n*95-1)/100]
                 <<' '<<prefix<<"gpu_span_max_ms="<<samples.back();
    }
};

// Owner-free harness. Uses the HUD adapter choice for measurements, WARP
// for deterministic pixel checks. Readbacks are outside all timed regions.
class MapTestDevice final {
    template<class T> using ComPtr=Microsoft::WRL::ComPtr<T>;
    ComPtr<ID3D11Device> device_;
    ComPtr<ID3D11DeviceContext> context_;
    std::unique_ptr<MapSurface> surface_;
    unsigned side_;
    MapGpuTimer timer_;
    bool warp_;
public:
    explicit MapTestDevice(unsigned side,bool warp=false):side_(side),warp_(warp) {
        constexpr D3D_FEATURE_LEVEL level=D3D_FEATURE_LEVEL_11_0;
        mapCheck(warp ? D3D11CreateDevice(nullptr,D3D_DRIVER_TYPE_WARP,nullptr,D3D11_CREATE_DEVICE_BGRA_SUPPORT,&level,1,
                     D3D11_SDK_VERSION,&device_,nullptr,&context_) :
                     createHardwareD3D11Device(D3D11_CREATE_DEVICE_BGRA_SUPPORT,&level,1,&device_,nullptr,&context_),"Create test device");
        surface_=std::make_unique<MapSurface>(device_.Get(),side);
        timer_=MapGpuTimer(device_.Get());
    }
    void render(const MapPass& pass) {surface_->draw(device_.Get(),context_.Get(),pass);}
    void finish() {timer_.finish();}
    void begin() {
        if (warp_) throw std::logic_error("GPU timing needs hardware");
        timer_.begin(1);
        timer_.stamp();
    }
    double elapsed() {
        timer_.stamp();
        timer_.end();
        const auto samples=timer_.milliseconds();
        if (samples.empty()) throw std::runtime_error("GPU timing unavailable");
        return samples.front()/1000;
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
