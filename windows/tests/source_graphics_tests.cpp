#include "native/renderer.hpp"
#include "native/source_graphics.hpp"
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <d3d11.h>
#include <d3dcompiler.h>
#include <wrl/client.h>
#include <array>
#include <atomic>
#include <cstdlib>
#include <new>
#include <cmath>
#include <iostream>
#include <span>
namespace { std::atomic<bool> countAllocations{}; std::atomic<std::size_t> allocations{}; }
void* operator new(std::size_t size) {
    if (countAllocations.load(std::memory_order_relaxed)) allocations.fetch_add(1, std::memory_order_relaxed);
    if (void* value=std::malloc(size?size:1)) return value;
    throw std::bad_alloc();
}
void* operator new[](std::size_t size) { return ::operator new(size); }
void operator delete(void* value) noexcept { std::free(value); }
void operator delete[](void* value) noexcept { std::free(value); }
#if defined(__cpp_sized_deallocation)
void operator delete(void* value, std::size_t) noexcept { std::free(value); }
void operator delete[](void* value, std::size_t) noexcept { std::free(value); }
#endif

using namespace endfield::native;
using Microsoft::WRL::ComPtr;
namespace {
unsigned checks{};
void check(bool value, const char* message) { ++checks; if (!value) throw std::runtime_error(message); }
template<class F> void rejects(F f, const char* message) { bool rejected{}; try { f(); } catch(const std::exception&) { rejected=true; } check(rejected,message); }
template<class T, std::size_t N> std::span<const std::uint8_t> bytes(const std::array<T,N>& values) {
    return {reinterpret_cast<const std::uint8_t*>(values.data()),sizeof(T)*N};
}
ComPtr<ID3DBlob> compile(const char* entry, const char* target) {
    constexpr char text[]=R"(
struct Vertex { float4 position : TEXCOORD0; float4 color : TEXCOORD1; };
struct Interpolated { float4 position : SV_Position; float4 color : TEXCOORD0; };
cbuffer Fixture : register(b0) { float4 tint; };
Interpolated vs(Vertex v) { Interpolated o; o.position=v.position; o.color=v.color; return o; }
float4 ps(Interpolated i) : SV_Target { return i.color*tint; }
Texture2D<float4> painted : register(t0);
cbuffer Animation : register(b1) { float4 effectTime; };
float4 pulse(Interpolated i) : SV_Target { return painted.Load(int3(0,0,0))*float4(effectTime.xxx,i.color.a); }
)";
    ComPtr<ID3DBlob> code,error;
    const auto result=D3DCompile(text,sizeof(text)-1,nullptr,nullptr,nullptr,entry,target,D3DCOMPILE_ENABLE_STRICTNESS|D3DCOMPILE_WARNINGS_ARE_ERRORS,0,&code,&error);
    if(FAILED(result)) throw std::runtime_error(error?static_cast<const char*>(error->GetBufferPointer()):"Synthetic source shader compilation failed");
    return code;
}
void run(const std::filesystem::path& shader) {
    struct Window {
        HWND value{CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP|WS_EX_TOOLWINDOW,L"STATIC",L"Source graphics fixture",WS_POPUP,0,0,32,32,nullptr,nullptr,GetModuleHandleW(nullptr),nullptr)};
        ~Window(){ if(value) DestroyWindow(value); }
    } window;
    check(window.value!=nullptr && !IsWindowVisible(window.value),"Owned fixture stays hidden");
    Renderer renderer;
    RendererOptions options{Driver::warpForTests,shader,RenderTarget::offscreenForTests};
    options.mediaVideo=true; // borrow the same device for a pipeline query
    renderer.initialize(window.value,32,32,options);
    auto& source=renderer.sourceGraphics();
    auto vs=compile("vs","vs_5_0"),ps=compile("ps","ps_5_0");
    SourcePipeline pipeline;
    pipeline.vertexBytecode={static_cast<const std::uint8_t*>(vs->GetBufferPointer()),vs->GetBufferSize()};
    pipeline.fragmentBytecode={static_cast<const std::uint8_t*>(ps->GetBufferPointer()),ps->GetBufferSize()};
    pipeline.attributes={{0,4,0},{1,4,16}};
    source.setPipeline("fixture",pipeline);
    const std::array<float,32> quad{-1,1,.5f,1,1,0,0,1, 1,1,.5f,1,1,0,0,1,
                                    1,-1,.5f,1,1,0,0,1, -1,-1,.5f,1,1,0,0,1};
    const std::array<std::uint32_t,6> indices{0,1,2,0,2,3};
    const std::array<float,4> tint{1,1,1,1};
    const std::string meshID="original-watch-geometry-with-a-realistic-long-identity-retained-across-animation-frames";
    const std::string uniformID="original-watch-material-constant-with-a-realistic-long-identity-retained-across-animation-frames";
    source.setMesh(meshID,1,32,bytes(quad),indices);
    source.setUniform(uniformID,bytes(tint));
    SourceDraw draw{meshID,"fixture",0,6,0,{{SourceStage::fragment,0,uniformID}}, {}};
    source.setDraws(std::span(&draw,1));
    renderer.draw(false);
    auto image=renderer.readback();
    check(image.pixels[(16*32+16)*4+2]==255 && image.pixels[(16*32+16)*4+3]==255,"Original source pipeline renders retained vertex colors");
    const auto beforeGate=source.stats();const auto nativeBeforeGate=renderer.stats();
    check(renderer.sourcePassEnabled()&&renderer.stats().sourcePassEnabled,"Existing HUD source pass starts enabled");
    allocations=0;countAllocations=true;
    bool gateChanged{},gateEqual{};
    try{gateChanged=renderer.setSourcePassEnabled(false);gateEqual=renderer.setSourcePassEnabled(false);}
    catch(...){countAllocations=false;throw;}countAllocations=false;
    check(gateChanged&&!gateEqual&&allocations==0&&!renderer.stats().sourcePassEnabled,"Source gate changes once and equality allocates nothing");
    renderer.draw(false);image=renderer.readback();
    check(image.pixels[(16*32+16)*4+3]==0&&source.stats().frames==beforeGate.frames,"Disabled source-only frame clears old pixels without executing source passes");
    check(source.active()&&source.stats().draws==beforeGate.draws&&source.stats().payloadBytes==beforeGate.payloadBytes,"Suspension retains original ordered source draws and resource bytes");
    check(renderer.setSourcePassEnabled(true)&&!renderer.setSourcePassEnabled(true),"Restoration is an equal-safe presentation event");
    renderer.draw(false);image=renderer.readback();
    check(image.pixels[(16*32+16)*4+2]==255&&image.pixels[(16*32+16)*4+3]==255&&source.stats().frames==beforeGate.frames+1,"Restoring the gate draws the same retained source again");
    check(source.stats().geometryUploads==beforeGate.geometryUploads&&source.stats().textureUploads==beforeGate.textureUploads&&source.stats().uniformUploads==beforeGate.uniformUploads&&source.stats().uniformAllocations==beforeGate.uniformAllocations&&source.stats().pipelines==beforeGate.pipelines&&renderer.stats().meshUploads==nativeBeforeGate.meshUploads&&renderer.stats().textureUploads==nativeBeforeGate.textureUploads,"Toggling the source pass uploads no geometry, textures, constants or pipelines");
    const auto before=source.stats();
    rejects([&] {source.setMesh(meshID,2,32,bytes(quad),std::span(indices).first(3));},"A shorter replacement cannot invalidate an active draw");
    rejects([&] {source.setMesh(meshID,2,16,bytes(quad),indices);},"A smaller stride cannot invalidate the active vertex layout");
    check(source.stats().geometryUploads==before.geometryUploads && source.stats().payloadBytes==before.payloadBytes,"Rejected replacements preserve resources and accounting");
    source.setMesh(meshID,1,32,bytes(quad),indices);
    source.setUniform(uniformID,bytes(tint));
    {
        const auto lease=renderer.mediaDevice();
        auto* device=static_cast<ID3D11Device*>(lease.get());
        ComPtr<ID3D11DeviceContext> context;device->GetImmediateContext(&context);
        const D3D11_QUERY_DESC description{D3D11_QUERY_PIPELINE_STATISTICS,0};
        ComPtr<ID3D11Query> query;
        check(SUCCEEDED(device->CreateQuery(&description,&query)),"Measure source shader submissions");
        const auto primitives=[&](unsigned frames){
            context->Begin(query.Get());
            for(unsigned n=0;n<frames;++n)renderer.draw(false);
            context->End(query.Get());
            image=renderer.readback();
            D3D11_QUERY_DATA_PIPELINE_STATISTICS result{};
            HRESULT status=S_FALSE;
            for(unsigned poll=0;poll<100 && status==S_FALSE;++poll){
                status=context->GetData(query.Get(),&result,sizeof(result),0);
                if(status==S_FALSE)Sleep(1);
            }
            check(status==S_OK,"Read the finished source pass query");
            return result.IAPrimitives;
        };
        const auto original=image.pixels;
        check(primitives(20)==0 && image.pixels==original,"Twenty unchanged presentations reuse the GPU color attachment without drawing triangles");
        check(source.releaseTargets()>0 && primitives(2)==2 && image.pixels==original,
              "Recreating the shell target draws its two triangles only once");
        renderer.resize(48,24);
        check(primitives(1)==2 && image.pixels[(12*48+24)*4+2]==255,"A new extent refreshes the retained color");
        renderer.resize(32,32);
        check(primitives(1)==2 && image.pixels==original,"Returning to the old size also refreshes the shell");
        std::cout<<"HUD material pass: 0 triangles for 20 unchanged frames, 2 on target recreation\n";
    }
    check(source.stats().geometryUploads==before.geometryUploads && source.stats().uniformUploads==before.uniformUploads && source.stats().textureUploads==before.textureUploads,"Unchanged frames do not recreate or upload GPU data");
    const std::array<float,4> dim{.25f,1,1,1};
    source.setUniform(uniformID,bytes(dim));
    renderer.draw(false); image=renderer.readback();
    check(std::abs(int(image.pixels[(16*32+16)*4+2])-137)<=1,"Original sRGB attachment encodes linear shader results exactly once");
    check(source.stats().uniformAllocations==before.uniformAllocations && source.stats().uniformUploads==before.uniformUploads+1,"Changed shader constants reuse their native allocation");
    auto moved=quad;moved[4]=.5f;moved[12]=.5f;moved[20]=.5f;moved[28]=.5f;const auto geometryBefore=source.stats();
    auto animatedTint=dim;
    allocations=0; countAllocations=true;
    try {
        for(unsigned revision=2;revision<22;++revision) {
            animatedTint[0]=revision%2==0?.5f:.25f;
            source.setMesh(meshID,revision,32,bytes(moved),indices);
            source.setUniform(uniformID,bytes(animatedTint));
            renderer.draw(false);
        }
    } catch(...) { countAllocations=false; throw; }
    countAllocations=false;
    check(allocations==0,"Animated original geometry and constants retain long resource identities without C++ heap allocation");
    check(source.stats().uniformAllocations==geometryBefore.uniformAllocations &&
          source.stats().uniformUploads==geometryBefore.uniformUploads+20,
          "Changing constants during geometry animation reuse GPU capacity");
    check(source.stats().meshBufferAllocations==geometryBefore.meshBufferAllocations&&source.stats().indexUploads==geometryBefore.indexUploads&&
          source.stats().vertexUploads==geometryBefore.vertexUploads+20,"Repeated source vertex updates retain GPU capacity and do not reupload unchanged indices");
    renderer.draw(false);image=renderer.readback();check(std::abs(int(image.pixels[(16*32+16)*4+2])-99)<=1,"Retained dynamic vertices preserve original color math and sRGB encoding");
    source.setMesh(meshID,22,32,bytes(quad),indices);
    renderer.draw(false);image=renderer.readback();
    check(std::abs(int(image.pixels[(16*32+16)*4+2])-137)<=1,"A mesh-only change refreshes the retained color");
    {
        auto pulse=compile("pulse","ps_5_0");
        auto animated=pipeline;
        animated.fragmentBytecode={static_cast<const std::uint8_t*>(pulse->GetBufferPointer()),pulse->GetBufferSize()};
        source.setPipeline("animated",animated);
        const std::array<std::uint8_t,4> green{0,255,0,255}, blue{0,0,255,255};
        SourceTexture texture;texture.pixelFormat="rgba8Unorm";texture.mips={{1,1,4,bytes(green)}};
        source.setTexture("paint",1,texture);
        source.setUniform("time",bytes(tint));
        SourceDraw motion{meshID,"animated",0,6,0,{{SourceStage::fragment,1,"time"}},{{SourceStage::fragment,0,0,"paint","painted"}}};
        source.setDraws(std::span(&motion,1));
        allocations=0;countAllocations=true;
        try{
            for(unsigned i=0;i<32;++i){source.setDraws({});source.setDraws(std::span(&motion,1));}
        }catch(...){countAllocations=false;throw;}
        countAllocations=false;
        check(allocations==0,"Visibility changes reuse the shader bindings of the installed pass");
        auto invalid=motion;
        invalid.uniforms.push_back(motion.uniforms.front());
        rejects([&]{source.setDraws(std::span(&invalid,1));},"Duplicate constant slots are rejected");
        invalid=motion;
        invalid.textures.push_back(motion.textures.front());invalid.textures.back().slot=1;
        rejects([&]{source.setDraws(std::span(&invalid,1));},"Duplicate sampler slots are rejected");
        invalid.textures.back().samplerSlot=1;invalid.textures.back().slot=0;
        rejects([&]{source.setDraws(std::span(&invalid,1));},"Duplicate texture slots are rejected without changing the active pass");
        renderer.draw(false);image=renderer.readback();
        check(image.pixels[(16*32+16)*4+1]==255,"The animated pipeline samples its original texture");
        source.setUniform("time",bytes(dim));
        renderer.draw(false);image=renderer.readback();
        check(std::abs(int(image.pixels[(16*32+16)*4+1])-137)<=1,"A time-only shader update invalidates the retained pass");
        texture.mips.front().bytes=bytes(blue);
        source.setTexture("paint",2,texture);
        renderer.draw(false);image=renderer.readback();
        check(std::abs(int(image.pixels[(16*32+16)*4])-137)<=1,"A texture-only change refreshes the shell");
        source.setDraws(std::span(&draw,1));
        renderer.draw(false);image=renderer.readback();
        check(std::abs(int(image.pixels[(16*32+16)*4+2])-137)<=1,"A draw-list change alone restores the earlier material");
    }
    source.setDraws({});const auto beforeShrink=source.stats();source.setMesh(meshID,23,32,bytes(quad),std::span(indices).first(3));
    check(source.stats().meshBufferAllocations==beforeShrink.meshBufferAllocations&&source.stats().indexUploads==beforeShrink.indexUploads+1,"Smaller triangle count reuses retained index capacity after explicit draw transaction");
    auto triangleDraw=draw;triangleDraw.indexCount=3;source.setDraws(std::span(&triangleDraw,1));
    source.setDraws({});source.setMesh(meshID,24,32,bytes(quad),indices);source.setDraws(std::span(&draw,1));
    const std::array<Vertex,4> nativeQuad{{
        {{-1,1,.5f},{0,0},{1,1,1,1}},{{1,1,.5f},{1,0},{1,1,1,1}},
        {{1,-1,.5f},{1,1},{1,1,1,1}},{{-1,-1,.5f},{0,1},{1,1,1,1}}}};
    renderer.setMesh("native-caption",1,{nativeQuad,indices});
    DrawObject overlay;overlay.sourceID="caption";overlay.meshID="native-caption";
    overlay.linearTint={0,0,1,1};overlay.opacity=.5f;
    overlay.masks={{endfield::core::Matrix4{}, {-1,-1,1,2}}};
    renderer.setDrawList(std::span(&overlay,1));renderer.draw(false);image=renderer.readback();
    auto pixel=[&](unsigned x,unsigned channel){return int(image.pixels[(16*32+x)*4+channel]);};
    check(std::abs(pixel(8,0)-128)<=1 && std::abs(pixel(8,2)-68)<=1 && pixel(8,3)==255,
          "Native caption surface composites over original shader output in encoded space");
    check(pixel(24,0)==0 && std::abs(pixel(24,2)-137)<=1 && pixel(24,3)==255,
          "Transparent native surface preserves original source pixels");
    const auto mixedGate=source.stats();renderer.setSourcePassEnabled(false);renderer.draw(false);image=renderer.readback();
    check(std::abs(pixel(8,0)-128)<=1&&pixel(8,2)==0&&std::abs(pixel(8,3)-128)<=1&&pixel(24,3)==0,"Disabled source leaves native content and its original alpha intact");
    check(source.stats().frames==mixedGate.frames,"Native-only draws do not increment original source frame statistics");
    renderer.setSourcePassEnabled(true);renderer.draw(false);image=renderer.readback();
    check(pixel(24,3)==255&&std::abs(pixel(24,2)-137)<=1,"Source resumes underneath existing native content without republishing either list");
    const auto composed=image.pixels;
    check(renderer.suspendDevice() && renderer.deviceSuspended(),"The parked HUD drops its source attachment");
    renderer.draw(false);image=renderer.readback();
    check(image.pixels==composed,"A resumed device rebuilds the same shell underneath its native overlay");
    renderer.clearResources(); renderer.draw(false); image=renderer.readback();
    check(source.stats().payloadBytes==0 && !source.active(),"Scene teardown releases all original resources");
    check(image.pixels[(16*32+16)*4+3]==0,"Source teardown does not leave old content visible");
    renderer.setSourcePassEnabled(false);renderer.reset();check(renderer.sourcePassEnabled()&&renderer.stats().sourcePassEnabled,"Reset restores the default source gate");
    renderer.initialize(window.value,32,32,{Driver::warpForTests,shader,RenderTarget::offscreenForTests});check(renderer.sourcePassEnabled(),"Reinitialization preserves default HUD source behavior");
}
}
int wmain(int argc,wchar_t**argv) {
    try {check(argc==2,"Pass native/hud.hlsl");run(argv[1]);std::cout<<"Passed "<<checks<<" original graphics contracts\n";return 0;}
    catch(const std::exception&e){std::cerr<<e.what()<<'\n';return 1;}
}
