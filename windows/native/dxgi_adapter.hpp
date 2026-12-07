#pragma once
#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_6.h>
#include <wrl/client.h>

namespace endfield::native {

// Returns the preferred hardware adapter: on hybrid systems, the first
// non-software adapter ordered by DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE through
// IDXGIFactory6; otherwise the first non-software adapter from EnumAdapters1.
// Returns null if no hardware adapter is found.
inline Microsoft::WRL::ComPtr<IDXGIAdapter1> preferredHardwareAdapter(IDXGIFactory1* existingFactory = nullptr) noexcept {
    using Microsoft::WRL::ComPtr;
    ComPtr<IDXGIFactory1> created;
    IDXGIFactory1* factory = existingFactory;
    if (!factory) {
        if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&created))) || !created) return {};
        factory = created.Get();
    }
    const auto isHardware = [](IDXGIAdapter1* candidate) noexcept {
        DXGI_ADAPTER_DESC1 desc{};
        return candidate && SUCCEEDED(candidate->GetDesc1(&desc)) && (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0;
    };
    ComPtr<IDXGIFactory6> factory6;
    if (SUCCEEDED(factory->QueryInterface(IID_PPV_ARGS(&factory6))) && factory6) {
        for (UINT index = 0;; ++index) {
            ComPtr<IDXGIAdapter1> adapter;
            const HRESULT hr = factory6->EnumAdapterByGpuPreference(index, DXGI_GPU_PREFERENCE_HIGH_PERFORMANCE, IID_PPV_ARGS(&adapter));
            if (FAILED(hr)) break;
            if (isHardware(adapter.Get())) return adapter;
        }
    }
    for (UINT index = 0;; ++index) {
        ComPtr<IDXGIAdapter1> adapter;
        const HRESULT hr = factory->EnumAdapters1(index, &adapter);
        if (FAILED(hr)) break;
        if (isHardware(adapter.Get())) return adapter;
    }
    return {};
}

// Creates a hardware D3D11 device on preferredHardwareAdapter(). Passing an
// explicit IDXGIAdapter requires D3D_DRIVER_TYPE_UNKNOWN.
inline HRESULT createHardwareD3D11Device(UINT flags, const D3D_FEATURE_LEVEL* levels, UINT levelCount,
    ID3D11Device** device, D3D_FEATURE_LEVEL* featureLevel, ID3D11DeviceContext** context) noexcept {
    const auto adapter = preferredHardwareAdapter();
    if (adapter) {
        return D3D11CreateDevice(adapter.Get(), D3D_DRIVER_TYPE_UNKNOWN, nullptr, flags,
            levels, levelCount, D3D11_SDK_VERSION, device, featureLevel, context);
    }
    return D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
        levels, levelCount, D3D11_SDK_VERSION, device, featureLevel, context);
}

} // namespace endfield::native
#endif
