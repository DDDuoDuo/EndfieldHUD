#pragma once
#include "native/renderer.hpp"
#include <wincodec.h>
#include <wrl/client.h>
#include <algorithm>
#include <filesystem>
#include <stdexcept>

namespace endfield::tools {
inline void writePNG(const native::Readback& r,const std::filesystem::path& file,unsigned x0,unsigned y0,unsigned w,unsigned hgt,unsigned bg) {
    using Microsoft::WRL::ComPtr;
    const auto need=[](bool ok,const char* reason){if(!ok)throw std::runtime_error(reason);};
    need(x0<=r.width && y0<=r.height && w<=r.width-x0 && hgt<=r.height-y0 && bg<=255,"Invalid snapshot bounds");
    ComPtr<IWICImagingFactory> wic;need(SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory,nullptr,CLSCTX_INPROC_SERVER,IID_PPV_ARGS(wic.GetAddressOf()))),"WIC");
    std::vector<std::uint8_t> pixels(std::size_t(w)*hgt*4);
    for(unsigned y=0;y<hgt;++y) for(unsigned x=0;x<w;++x) {
        const auto* s=&r.pixels[std::size_t(y0+y)*r.rowBytes+std::size_t(x0+x)*4];auto* d=&pixels[(std::size_t(y)*w+x)*4];
        // Composite the premultiplied output over the Mac snapshot background.
        const unsigned a=s[3];for(int c=0;c<3;++c) d[c]=static_cast<std::uint8_t>(std::min(255u,s[c]+bg*(255-a)/255));d[3]=255;
    }
    ComPtr<IWICStream> stream;wic->CreateStream(stream.GetAddressOf());need(SUCCEEDED(stream->InitializeFromFilename(file.c_str(),GENERIC_WRITE)),"Snapshot file");
    ComPtr<IWICBitmapEncoder> encoder;wic->CreateEncoder(GUID_ContainerFormatPng,nullptr,encoder.GetAddressOf());encoder->Initialize(stream.Get(),WICBitmapEncoderNoCache);
    ComPtr<IWICBitmapFrameEncode> frame;encoder->CreateNewFrame(frame.GetAddressOf(),nullptr);frame->Initialize(nullptr);frame->SetSize(w,hgt);
    WICPixelFormatGUID format=GUID_WICPixelFormat32bppBGRA;frame->SetPixelFormat(&format);
    need(SUCCEEDED(frame->WritePixels(hgt,w*4,static_cast<UINT>(pixels.size()),pixels.data())),"Snapshot pixels");need(SUCCEEDED(frame->Commit()) && SUCCEEDED(encoder->Commit()),"Write snapshot");
}
}
