// Hidden offscreen benchmark and module coverage over the production owner.
// Linked only into watch_session_preview (hud_application_verification); the
// production EndfieldHUD.exe never contains this harness. Every input is an
// explicit synthetic fixture in a new temporary data root; nothing is shown.
#include "app/application_impl.hpp"
#include "tools/snapshot_png.hpp"
#include "app/process_diagnostics.hpp"
#include "core/source_layout.hpp"
#include "core/source_native_labels.hpp"
#include "app/areas/calendar_reminder_module.hpp"
#include "native/display_center_logo.hpp"
#include "native/activity_gpu.hpp"
#include "modules/map_canvas.hpp"
#include "native/module_scene.hpp" // NativeModuleSurface: coverage projection probes
#include "modules/hud_design_controls.hpp"
#include "modules/notes_canvas.hpp"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <iterator>
#include <map>
#include <set>
#include <thread>
#include <psapi.h>
#include <uiautomation.h>
#include <wrl/client.h>

namespace endfield::app {
namespace {
struct Snapshot {
    gpu::RendererStats renderer;gpu::SourceGraphicsStats graphics;gpu::LayerRasterStats raster;
    source::SourceWatchFrameStats frame;WatchSessionStats session;
};
Json counters(const Snapshot&a,const Snapshot&b){return Json::Object{
    {"sourceGeometryUploads",std::int64_t(b.graphics.geometryUploads-a.graphics.geometryUploads)},
    {"sourceUniformUploads",std::int64_t(b.graphics.uniformUploads-a.graphics.uniformUploads)},
    {"sourceTextureUploads",std::int64_t(b.graphics.textureUploads-a.graphics.textureUploads)},
    {"sourceMeshAllocations",std::int64_t(b.graphics.meshBufferAllocations-a.graphics.meshBufferAllocations)},
    {"nativeTextureUploads",std::int64_t(b.renderer.textureUploads-a.renderer.textureUploads)},
    {"nativeMeshUploads",std::int64_t(b.renderer.meshUploads-a.renderer.meshUploads)},
    {"nativeObjectUploads",std::int64_t(b.renderer.objectUploads-a.renderer.objectUploads)},
    {"nativeObjectAllocations",std::int64_t(b.renderer.objectBufferAllocations-a.renderer.objectBufferAllocations)},
    {"localRasterizations",std::int64_t(b.raster.rasterizations-a.raster.rasterizations)},
    {"textLayouts",std::int64_t(b.raster.textLayoutsCreated-a.raster.textLayoutsCreated)},
    {"fullPoses",std::int64_t(b.session.fullPoses-a.session.fullPoses)},
    {"worldOnlyFrames",std::int64_t(b.frame.worldOnlyFrames-a.frame.worldOnlyFrames)},
    {"layoutBuilds",std::int64_t(b.frame.layoutBuilds-a.frame.layoutBuilds)},
    {"localImageBuilds",std::int64_t(b.frame.localImageBuilds-a.frame.localImageBuilds)}};}
// The centre's contrast backdrop (SystemHUDView.moduleContrast, SHELL-27) as
// the owned target shows it. A grid over its disc (box px around `centre`,
// `radius` = 220 design units, through the centre's design plane `plane`
// into target pixels) compares the frame with the backdrop (`on`) to the
// same frame without it (`off`). Each premultiplied target pixel is first
// composed over a mid grey desktop (encoded .5, as the transparent window is
// composed), then the ink's alpha is recovered in encoded sRGB, where Core
// Animation blends: black ink gives base x (1 - a), white ink a + base x
// (1 - a). Each sample joins a bin of a tenth of the radius (10 and 11 lie
// just outside the disc). Module content drawn above the backdrop hides it
// (alpha 0 there), so a bin's median reads the uncovered majority. The Mac's
// ramp is .58 at the centre, .40 at 60 % of the radius and 0 at the rim.
struct ContrastReading{std::array<double,12> median{},expected{},baseAlpha{};std::array<std::size_t,12> samples{};Json bins;};
double contrastRamp(double r){return r<=.6?.58+(.40-.58)*r/.6:r<1?.40*(1-(r-.6)/.4):0.;}
double medianOf(std::vector<double>&v){if(v.empty())return 0;std::nth_element(v.begin(),v.begin()+static_cast<std::ptrdiff_t>(v.size()/2),v.end());return v[v.size()/2];}
ContrastReading readContrast(const gpu::Readback&on,const gpu::Readback&off,const core::Projection&plane,core::Point centre,double radius,bool white){
    need(!on.pixels.empty()&&on.width==off.width&&on.height==off.height&&on.rowBytes==off.rowBytes&&on.pixels.size()==off.pixels.size(),"The contrast readbacks share one target");
    const auto shown=[](const gpu::Readback&image,std::size_t at){const auto*p=image.pixels.data()+at;return (.0722*p[0]+.7152*p[1]+.2126*p[2])/255.+.5*(1-p[3]/255.);}; // over the grey desktop
    std::array<std::vector<double>,12> bins,bases;constexpr int steps=192; // about 200 samples in the innermost bin
    for(int y=0;y<=steps;++y)for(int x=0;x<=steps;++x){
        const double u=2.4*x/steps-1.2,v=2.4*y/steps-1.2,r=std::hypot(u,v);if(r>=1.2)continue;
        const auto p=plane.project({centre.x+u*radius,centre.y+v*radius});if(!p||!(p->x>=0)||!(p->y>=0)||p->x>=on.width||p->y>=on.height)continue;
        const auto at=static_cast<std::size_t>(std::floor(p->y))*on.rowBytes+static_cast<std::size_t>(std::floor(p->x))*4;
        const double base=std::min(shown(off,at),1.),ink=std::min(shown(on,at),1.);
        if(white?base>.98:base<.02)continue;
        const auto bin=std::min<std::size_t>(11,static_cast<std::size_t>(r*10));
        bins[bin].push_back(white?(ink-base)/(1-base):1-ink/base);bases[bin].push_back(off.pixels[at+3]/255.);}
    ContrastReading reading;Json::Array rows;
    for(std::size_t n=0;n<bins.size();++n){reading.samples[n]=bins[n].size();reading.expected[n]=contrastRamp((static_cast<double>(n)+.5)/10);
        reading.median[n]=medianOf(bins[n]);reading.baseAlpha[n]=medianOf(bases[n]);
        rows.push_back(Json::Object{{"radius",static_cast<double>(n)/10},{"samples",std::int64_t(reading.samples[n])},{"alpha",reading.median[n]},{"expected",reading.expected[n]},{"baseAlpha",reading.baseAlpha[n]}});}
    reading.bins=std::move(rows);return reading;}
// The traced host never spins on a past wake: an owner that keeps reporting
// a wake already due (one that waits for a frame or an event that does not
// come) has the host's deadline wake fire about 2,000 times a second, with
// frames between them or without (alongside 165 Hz frames about 160 a
// second). Between frames the deadline wakes stay within a small burst and
// rate, and in each second, whatever its frames, within twice the fastest
// owner cadence (Now Playing's 30 Hz display); the traces peak at a few a
// second, and the closed HUD past its grace stays under 20 a second
// (run_idle_trace.cmake). The most wakes in any one second is reported.
class WakeSpinCheck {
    static constexpr double burst=50,rate=100,perSecond=60;
    std::uint64_t frames_{},wakes_{},secondFrames_{},secondWakes_{},peak_{};double since_{},second_{};bool started_{};
public:
    // After each traced pump; throws when a stretch's deadline wakes passed the bound.
    void sample(const OverlayHostStats&s,double now){
        if(!started_){started_=true;frames_=secondFrames_=s.frames;wakes_=secondWakes_=s.externalWakes;since_=second_=now;return;}
        const bool frameless=s.frames==frames_;const auto wakes=s.externalWakes-wakes_,inSecond=s.externalWakes-secondWakes_;
        if(frameless&&double(wakes)>burst+rate*(now-since_)){
            std::cout<<"Traced host deadline wakes: "<<wakes<<" in "<<now-since_<<" s without a frame\n";
            need(false,"No owner's past wake spins the host while no frame runs");}
        if(double(inSecond)>perSecond*std::max(1.,now-second_)){
            std::cout<<"Traced host deadline wakes: "<<inSecond<<" in "<<now-second_<<" s with "<<s.frames-secondFrames_<<" frames\n";
            need(false,"No owner's past wake spins the host in any second, with frames or without");}
        if(!frameless||now-since_>=1){frames_=s.frames;wakes_=s.externalWakes;since_=now;}
        if(now-second_>=1){peak_=std::max(peak_,inSecond);secondFrames_=s.frames;secondWakes_=s.externalWakes;second_=now;}
    }
    std::uint64_t peak()const{return peak_;}
};
}

// watch_session_preview --startup-trace: the production owner with the module
// coverage inputs, hidden on the synthetic clock. After the post-launch idle
// work settled (a user summons after launch), the first opening (cold) and a
// second one (warm) run through the production lifecycle at 60 Hz; each
// present() is timed (CPU wall time; GPU submission included, no vsync
// wait), utility completions are delivered between frames as the message
// loop would, and the report is the production trace (numbers only).
int Application::Impl::runStartupTrace(){
    if(!startupTrace)throw std::logic_error("Startup trace requires its output");
    double t=hostTime(args.benchmarkEpoch+10);
    const auto settle=[&](double at){
        if(utility&&(utility->stats().completed||(longWork&&longWork->stats().completed)))utilityCompleted();
        if(lifecycleOpening&&!closing&&session->phase()==core::VisibilityPhase::visible){const auto token=*lifecycleOpening;lifecycleOpening.reset();traceOpened(at);perform(lifecycle.didOpen(token),at);}
        if(lifecycleClosing&&session->phase()==core::VisibilityPhase::concealed){const auto token=*lifecycleClosing;lifecycleClosing.reset();concealed(at);perform(lifecycle.didClose(token),at);}
    };
    // Production selects Map at construction (OverlayController.lastSystemModule)
    // so the first opening shows it without a module transition, and applies
    // the loaded preference record before any opening.
    if(notes&&notes->selected()!=core::Module::map){notes->select(core::Module::map,hostTime(t));t+=1;}
    configurationPending=true;applyConfiguration(t);
    // The launch prewarm, then the run idles: queued post-launch work finishes.
    if(!args.startupTraceWithoutPrewarm)prewarm();
    if(utility){utility->waitIdle();if(longWork)longWork->waitIdle();utilityCompleted();}
    while(artworkPrewarmAt)prewarmNextPage(t);
    for(unsigned opening=0;opening<2;++opening){
        perform(opening?lifecycle.reopen():lifecycle.toggle(),t);
        for(unsigned frame=0;frame<150&&lifecycle.phase()!=core::SystemOverlayPhase::open;++frame){t=hostTime(t+1./60);
            const auto begin=Clock::now();present(t,true);startupTrace->frame(begin,Clock::now());settle(t);}
        need(lifecycle.phase()==core::SystemOverlayPhase::open,"Traced opening completes");
        for(unsigned frame=0;frame<30;++frame){t=hostTime(t+1./60);present(t,true);settle(t);}
        perform(lifecycle.toggle(),t);
        for(unsigned frame=0;frame<150&&lifecycle.phase()!=core::SystemOverlayPhase::closed;++frame){t=hostTime(t+1./60);present(t,true);settle(t);}
        need(lifecycle.phase()==core::SystemOverlayPhase::closed,"Traced closing completes");
        t+=2;
    }
    need(startupTrace->complete(),"Both traced openings completed");
    writeStartupTrace();
    // Read back only in this synthetic, offscreen harness, after all
    // measured openings. Capture the actual shell and all its owners.
    if(GetEnvironmentVariableW(L"EHUD_TRACE_MAPS",nullptr,0)){
        perform(lifecycle.reopen(),t);
        for(auto m:{core::Module::map,core::Module::oem}){
            if (notes->selected()!=m) selectModule(m,t);
            for(unsigned frame=1;frame<=270;++frame){
                t=hostTime(t+1./60);
                present(t,true);
                settle(t);
                if(frame%12 && frame!=1)continue;
                const auto shot=renderer.readback();
                const auto name=std::string(core::moduleIdentifier(m))+"-"+std::to_string(frame)+".png";
                tools::writePNG(shot,args.startupTrace.parent_path()/name,0,0,shot.width,shot.height,64);
            }
        }
    }else if(GetEnvironmentVariableW(L"EHUD_TRACE_SELECTIONS",nullptr,0)){
        perform(lifecycle.reopen(),t);
        for(unsigned frame=0;frame<90;++frame){t=hostTime(t+1./60);present(t,true);settle(t);}
        for(int pass=0;pass<2;++pass)for(auto m:{core::Module::notes,core::Module::calendar,core::Module::profile,core::Module::addApp,
            core::Module::display,core::Module::system,core::Module::oem,core::Module::map}){
            double first=0,peak=0,sum=0;
            for(unsigned frame=0;frame<36;++frame){
                t=hostTime(t+1./60);
                const auto rasters=rasterizer.stats().rasterizations;
                const auto uploads=renderer.stats().textureUploads;
                auto start=Clock::now();
                if(!frame)selectModule(m,t);
                present(t,true);settle(t);
                const auto cost=std::chrono::duration<double,std::milli>(Clock::now()-start).count();
                if(cost>1000./60)std::cout<<"late "<<core::moduleIdentifier(m)<<" "<<pass<<" "<<frame<<" "<<cost
                    <<" rasters="<<rasterizer.stats().rasterizations-rasters<<" uploads="<<renderer.stats().textureUploads-uploads<<"\n";
                if(!frame)first=cost;
                peak=std::max(peak,cost);sum+=cost;
            }
            std::cout<<"select "<<core::moduleIdentifier(m)<<" "<<pass<<" "<<first<<" "<<peak<<" "<<sum<<"\n";
        }
    }
    std::cout<<"Wrote hidden startup trace\n";
    shutdownVisible();
    return 0;
}

// watch_session_preview --contention-trace: the opened HUD paced at 60 Hz on
// a high-resolution waitable timer (as the live frame clock), on the hardware
// GPU, in alternating blocks at normal priority and with PresentationPriority
// raised. Per frame: how late the thread woke for its tick (CPU scheduling),
// the CPU time of present() and the wait until the GPU finished it (GPU
// scheduling; the offscreen target has no vblank). Run it while
// tools/application_contention_stress loads the CPU and GPU like a game.
int Application::Impl::runContentionTrace(){
    need(!args.warp,"The contention trace measures the hardware GPU");
    double t=hostTime(args.benchmarkEpoch+10);
    settings.ambientEnabled=true;session->setSettings(settings,t);session->pointerMove(core::Point{-10,20},t);
    open(t);for(unsigned frame=0;frame<120;++frame){t=hostTime(t+1./60);present(t,true);}
    need(session->phase()==core::VisibilityPhase::visible,"The traced HUD finished opening");
    const auto timer=CreateWaitableTimerExW(nullptr,nullptr,CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,TIMER_ALL_ACCESS);
    need(timer!=nullptr,"High-resolution frame timer");
    struct Series{std::vector<double>late,cpu,gpu,total;};
    std::array<Series,2> series; // 0 normal priority, 1 raised
    LARGE_INTEGER frequency{};QueryPerformanceFrequency(&frequency);
    const auto clock=[&]{LARGE_INTEGER v{};QueryPerformanceCounter(&v);return double(v.QuadPart)/double(frequency.QuadPart);};
    Json raisedReport;
    // Alternating blocks cancel slow drift of the external load.
    for(unsigned block=0;block<8;++block){
        const bool raised=block%2==1;auto&out=series[raised];
        if(raised){presentationPriority.raise(&renderer);const auto&r=presentationPriority.report();
            raisedReport=Json::Object{{"processRaised",r.processRaised},{"previousPriorityClass",std::int64_t(r.previousClass)},{"mmcssGamesTask",r.threadRegistered},
                {"powerThrottlingOff",r.powerThrottlingOff},{"gpuSchedulingClassHigh",r.gpuSchedulingRaised},{"gpuSchedulingStatus",std::int64_t(r.gpuSchedulingStatus)},{"gpuThreadPriority7",r.gpuThreadRaised},{"gpuThreadPriorityResult",std::int64_t(r.gpuThreadResult)}};}
        else presentationPriority.restore();
        double next=clock();
        for(unsigned frame=0;frame<150;++frame){
            next+=1./60;const double wait=next-clock();
            if(wait>0){LARGE_INTEGER due{};due.QuadPart=-static_cast<LONGLONG>(wait*1e7);SetWaitableTimerEx(timer,&due,0,nullptr,nullptr,nullptr,0);WaitForSingleObject(timer,INFINITE);}
            const double woke=clock();
            t=hostTime(t+1./60);present(t,true);const double prepared=clock();
            const double gpu=renderer.waitForGpuIdle();const double done=clock();
            if(frame<10)continue; // the first frames after a priority change settle
            out.late.push_back(std::max(0.,(woke-next)*1000));out.cpu.push_back((prepared-woke)*1000);out.gpu.push_back(gpu);out.total.push_back((done-next)*1000);
            if(done>next+1./60)next=done; // no catch-up burst, as the live clock
        }
    }
    presentationPriority.restore();CloseHandle(timer);
    const auto stats=[](std::vector<double> v){std::sort(v.begin(),v.end());double sum{};for(const auto x:v)sum+=x;
        const auto at=[&](double q){return v.empty()?0.:v[std::min(v.size()-1,static_cast<std::size_t>(q*double(v.size()-1)+.5))];};
        return Json::Object{{"samples",std::int64_t(v.size())},{"mean",v.empty()?0.:sum/double(v.size())},{"p50",at(.5)},{"p95",at(.95)},{"p99",at(.99)},{"max",v.empty()?0.:v.back()}};};
    // A frame that finished after its 60 Hz tick (wake + CPU + GPU) is a dropped frame.
    const auto phase=[&](const Series&x){std::int64_t over{};for(const auto v:x.total)over+=v>1000./60;
        return Json::Object{{"wakeLatenessMilliseconds",stats(x.late)},{"cpuFrameMilliseconds",stats(x.cpu)},{"gpuCompletionMilliseconds",stats(x.gpu)},{"tickToGpuDoneMilliseconds",stats(x.total)},{"framesOverOneTick",over}};};
    const auto info=renderer.deviceInfo();
    Json report=Json::Object{{"scope","Hidden HUD frames paced at 60 Hz; wake lateness, CPU present() and GPU completion per frame; alternating 150-frame blocks"},
        {"device",info.name},{"logicalWidth",metrics.width},{"logicalHeight",metrics.height},{"scale",metrics.scale},
        {"normalPriority",phase(series[0])},{"raisedPriority",phase(series[1])},{"raisedReport",raisedReport}};
    const std::size_t bound=4*1024*1024;ehud::data::detail::replaceFile(args.contentionTrace,std::nullopt,report.encode(),bound);
    std::cout<<"Wrote hidden contention trace\n";
    shutdownVisible();
    return 0;
}

// watch_session_preview --memory-trace: the production owner with the module
// coverage inputs, hidden on the synthetic clock, measured where a user
// would look: after construction, at launch idle (after the launch prewarm
// and post-launch work), after the cold first opening, after visiting every
// presented module once (one row per visit with its deltas), once closed and
// after ten more open/close cycles. Hardware GPU unless --warp; synthetic
// providers (no audio, media sessions, clipboard, accounts or installed apps).
int Application::Impl::runMemoryTrace(){
    if(!memoryTrace)throw std::logic_error("Memory trace requires its output");
    double t=hostTime(args.benchmarkEpoch+10);
    const auto settle=[&](double at){
        if(utility&&(utility->stats().completed||(longWork&&longWork->stats().completed)))utilityCompleted();
        if(lifecycleOpening&&!closing&&session->phase()==core::VisibilityPhase::visible){const auto token=*lifecycleOpening;lifecycleOpening.reset();perform(lifecycle.didOpen(token),at);}
        if(lifecycleClosing&&session->phase()==core::VisibilityPhase::concealed){const auto token=*lifecycleClosing;lifecycleClosing.reset();concealed(at);perform(lifecycle.didClose(token),at);}
    };
    // CPU time of each traced frame (the module visits report their slowest
    // frame and the frame that follows the end of the switch).
    double frameMax{},frameTotal{},afterSwitch{};unsigned frameCount{},afterSwitchFrames{};bool wasSwitching{};
    const auto frames=[&](unsigned count){for(unsigned n=0;n<count;++n){t=hostTime(t+1./60);const auto begin=Clock::now();present(t,true);const double ms=milliseconds(begin);
        frameMax=std::max(frameMax,ms);frameTotal+=ms;++frameCount;const bool switching=notes&&notes->modulePresentation().transitioning;
        // The frame that ends the switch (its group release and driver trim) and the two after it.
        if(wasSwitching&&!switching)afterSwitchFrames=3;if(afterSwitchFrames){afterSwitch=std::max(afterSwitch,ms);--afterSwitchFrames;}
        wasSwitching=switching;settle(t);}};
    const auto idle=[&]{if(utility){utility->waitIdle();if(longWork)longWork->waitIdle();utilityCompleted();}};
    const auto until=[&](core::SystemOverlayPhase phase,const char*what){for(unsigned n=0;n<240&&lifecycle.phase()!=phase;++n)frames(1);need(lifecycle.phase()==phase,what);};
    // The closed HUD presents nothing; the production waitable timer still
    // delivers the owners' deadlines (e.g. the Reader's departure release).
    const auto deadlines=[&](double seconds){for(const double end=t+seconds;t<end;){t=hostTime(t+.1);onDeadline(t);settle(t);}};
    // Production selects Map at construction and applies the preference record.
    if(notes&&notes->selected()!=core::Module::map){notes->select(core::Module::map,hostTime(t));t+=1;}
    configurationPending=true;applyConfiguration(t);
    prewarm();idle();
    recordMemory("launch-idle",true);
    perform(lifecycle.toggle(),t);until(core::SystemOverlayPhase::open,"Traced opening completes");frames(30);idle();frames(2);
    recordMemory("first-opening",true);
    // Every presented module, as a user visits them: one row of deltas each.
    std::vector<core::Module> modules;
    for(unsigned n=0;n<core::moduleCount;++n){const auto module=static_cast<core::Module>(n);
        if(auto*owner=registry.presenter(module);owner&&registry.enabled(*owner))modules.push_back(module);}
    const auto sample=[&]{struct Sample{ProcessDiagnostics process;gpu::LayerRasterStats raster;gpu::RendererStats rendered;std::uint32_t pool;};return Sample{captureProcessDiagnostics(false),rasterizer.stats(),renderer.stats(),countPoolWorkers()};};
    const auto gpuBytes=[](const ProcessDiagnostics&d){std::uint64_t sum{};for(const auto&a:d.adapters)sum+=a.localUsage+a.nonLocalUsage;return sum;};
    const auto delta=[](auto after,auto before){return Json(static_cast<std::int64_t>(after)-static_cast<std::int64_t>(before));};
    for(const auto module:modules){
        const auto before=sample();frameMax=frameTotal=afterSwitch=0;frameCount=0;
        selectModule(module,t);frames(45);idle();frames(5);
        const auto after=sample();auto*owner=registry.presenter(module);
        memoryTrace->visit(Json::Object{{"module",std::string(core::moduleIdentifier(module))},{"owner",owner?std::string(owner->name()):std::string()},
            {"privateBytes",Json(static_cast<std::int64_t>(after.process.memory.privateBytes))},
            {"privateBytesDelta",delta(after.process.memory.privateBytes,before.process.memory.privateBytes)},
            {"heapCommittedDelta",delta(after.process.heaps.committed,before.process.heaps.committed)},
            {"rasterEntriesDelta",delta(after.raster.entries,before.raster.entries)},{"rasterBytesDelta",delta(after.raster.resourceBytes,before.raster.resourceBytes)},
            {"rendererBytesDelta",delta(after.rendered.resourceBytes,before.rendered.resourceBytes)},
            {"gpuUsageDelta",delta(gpuBytes(after.process),gpuBytes(before.process))},
            {"threadsDelta",delta(after.process.memory.threads,before.process.memory.threads)},{"threads",Json(static_cast<std::int64_t>(after.process.memory.threads))},
            {"poolWorkersDelta",delta(after.pool,before.pool)},{"poolWorkers",Json(static_cast<std::int64_t>(after.pool))},
            {"handlesDelta",delta(after.process.memory.handles,before.process.memory.handles)},
            {"maxFrameCPUMilliseconds",frameMax},{"meanFrameCPUMilliseconds",frameCount?frameTotal/frameCount:0.},{"switchEndFrameCPUMilliseconds",afterSwitch}});
    }
    recordMemory("after-use",true);
    perform(lifecycle.toggle(),t);until(core::SystemOverlayPhase::closed,"Traced closing completes");deadlines(3);idle();
    recordMemory("closed",true);
    for(unsigned cycle=0;cycle<10;++cycle){
        perform(lifecycle.toggle(),t);until(core::SystemOverlayPhase::open,"Traced reopening completes");frames(10);
        perform(lifecycle.toggle(),t);until(core::SystemOverlayPhase::closed,"Traced reclosing completes");deadlines(1);
    }
    deadlines(2);idle();
    recordMemory("after-cycles",true);
    writeMemoryTrace();std::cout<<"Wrote hidden memory trace\n";
    shutdownVisible();
    return 0;
}

// watch_session_preview --idle-trace: the production owner with the module
// coverage inputs, hidden, on the REAL clock. Frames come from the production
// scheduling - OverlayHost's message pump, waitable timer, source frame gate
// and display pacing at the traced refresh (its never-shown window is
// presented for scheduling only) - and render offscreen on the hardware GPU
// (no swap chain, compositor or backdrop: those exist only on a desktop).
// Each window of idleTraceSeconds records what the section 9 idle gates
// measure (wake-ups = context switches, CPU of one core) per thread, plus the
// frames, their cadence, their CPU per stage and owner, the uploads they made
// and what demanded them: closed after launch, open idle with the ambient
// animation on and off, and closed again after a close.
int Application::Impl::runIdleTrace(){
    if(args.idleTrace.empty())throw std::logic_error("Idle trace requires its output");
    const double seconds=args.idleTraceSeconds;
    need(std::isfinite(seconds)&&seconds>=1&&seconds<=600,"Idle trace windows are 1...600 seconds");
    const auto clock=[&]{const double t=hostTime(OverlayHost::clockNow());hiddenClock=std::max(hiddenClock,t);return t;};
    // The frame stages and owner costs of every traced frame (LiveProbe),
    // without the live diagnostic script.
    diagnosticFinished=true;probe.enabled=true;
    // What asked for finite (display-paced) frames: counted after every
    // traced frame whose demand was finite, per requesting owner.
    std::map<std::string,unsigned,std::less<>> finiteRequests;
    const auto requesters=[&](double at,const auto&visit){
        registry.forEach([&](ModuleOwner&o){if(o.requiresFrames(hostTime(at)))visit(o.name());},"trace");
        if(mediaBroker&&mediaBroker->requiresFrames())visit("media");
        if(chrome&&chrome->styleTransitionActive())visit("clock style");
        if(session->demand(at).finiteAnimation)visit("source shell");
    };
    WakeSpinCheck spins;
    const auto pump=[&](double duration,const std::function<bool()>&until){
        const double end=OverlayHost::clockNow()+duration;
        for(;;){const double left=end-OverlayHost::clockNow();if(left<=0||(until&&until()))return;
            const auto frames=host.stats().frames;
            need(host.pumpOnce(static_cast<std::uint32_t>(std::ceil(left*1000))),"The traced host stopped");
            spins.sample(host.stats(),OverlayHost::clockNow());
            if(host.stats().frames!=frames&&session->phase()==core::VisibilityPhase::visible){const auto at=clock();
                if(demand(at).finiteAnimation)requesters(at,[&](std::string_view name){++finiteRequests[std::string(name)];});}}
    };
    // Production selects Map at construction and applies the preference
    // record; the launch prewarm and the post-launch work finish first.
    double t=clock();
    if(notes&&notes->selected()!=core::Module::map)notes->select(core::Module::map,t);
    configuration.set("ambientAnimation",true);configurationPending=true;applyConfiguration(t);
    prewarm();if(utility){utility->waitIdle();if(longWork)longWork->waitIdle();utilityCompleted();}
    // The closed HUD's graphics are released after the grace (production
    // host deadline, ten minutes; the trace may shorten it): the closed
    // windows and the first opening follow a close of closedFor seconds,
    // just past the grace unless the trace asks for a shorter close (a
    // closed HUD that still keeps its device, and a warm opening).
    const double grace=closedGraphicsGrace(),closedFor=args.idleTraceClosedSeconds.value_or(grace+1);const bool releaseExpected=closedFor>grace;
    need(std::isfinite(closedFor)&&closedFor>=1&&(!releaseExpected||closedFor>=grace+.5),"The traced close is past the grace by half a second, or within it");
    const auto deviceAlive=[&]{const auto s=renderer.stats();return std::int64_t(s.devicesCreated-std::min(s.devicesCreated,s.devicesDestroyed));};
    pump(closedFor,{});
    Json::Array windows;
    const auto measure=[&](const char*name){
        const auto snapshot=[&]{return Snapshot{renderer.stats(),renderer.sourceGraphicsStats(),rasterizer.stats(),session->frameStats(),session->stats()};};
        std::map<std::string,std::uint64_t,std::less<>> drawUploads;
        renderer.forEachDrawUpload([&](std::string_view id,std::uint64_t uploads){drawUploads[std::string(id)]=uploads;});
        const auto beforeHost=host.stats();const auto before=snapshot();const auto beforeThreads=captureThreadActivity();const auto beforeCPU=processUsage().cpuSeconds;
        probe.timings={};probe.owners={};probe.ownerCount=0;finiteRequests.clear();
        const double start=OverlayHost::clockNow();pump(seconds,{});const double elapsed=OverlayHost::clockNow()-start;
        const auto afterThreads=captureThreadActivity();const auto afterCPU=processUsage().cpuSeconds;const auto after=snapshot();const auto afterHost=host.stats();
        const auto frames=afterHost.frames-beforeHost.frames;
        constexpr std::array stageNames{"frame","backdrop","sourcePose","materials","nativeLabels","notesPose","publication","draw","pointer","key","message","editTransition","prepare"};
        Json::Object stages;
        for(unsigned n=0;n<LiveProbe::count;++n){const auto&s=probe.timings[n];if(!s.calls)continue;
            stages[stageNames[n]]=Json::Object{{"calls",std::int64_t(s.calls)},{"meanMS",s.total/double(s.calls)},{"maxMS",s.maximum},{"percentOfOneCore",s.total/10/elapsed}};}
        std::array<std::size_t,64>order{};for(std::size_t n=0;n<probe.ownerCount;++n)order[n]=n;
        std::sort(order.begin(),order.begin()+probe.ownerCount,[&](std::size_t a,std::size_t b){return probe.owners[a].update.total+probe.owners[a].upload.total>probe.owners[b].update.total+probe.owners[b].upload.total;});
        Json::Array owners;
        for(std::size_t n=0;n<probe.ownerCount&&n<10;++n){const auto&o=probe.owners[order[n]];
            owners.push_back(Json::Object{{"owner",std::string(o.name)},{"updateMeanMS",o.update.calls?o.update.total/double(o.update.calls):0.},{"uploadMeanMS",o.upload.calls?o.upload.total/double(o.upload.calls):0.},
                {"percentOfOneCore",(o.update.total+o.upload.total)/10/elapsed}});}
        // What asks for frames at the end of the window.
        const auto at=clock();const auto wanted=demand(at);Json::Array requesting;
        requesters(at,[&](std::string_view owner){requesting.push_back(std::string(owner));});
        Json::Object finiteFrames;for(const auto&[owner,count]:finiteRequests)finiteFrames[owner]=std::int64_t(count);
        // The published draws whose constants changed most often in the window.
        std::vector<std::pair<std::uint64_t,std::string>> changedDraws;
        renderer.forEachDrawUpload([&](std::string_view id,std::uint64_t uploads){const auto found=drawUploads.find(id);
            const auto delta=uploads-(found==drawUploads.end()?0:std::min(uploads,found->second));if(delta)changedDraws.emplace_back(delta,std::string(id));});
        std::sort(changedDraws.begin(),changedDraws.end(),std::greater<>());
        Json::Array changing;for(std::size_t n=0;n<changedDraws.size()&&n<12;++n)changing.push_back(Json::Object{{"draw",changedDraws[n].second},{"uploads",std::int64_t(changedDraws[n].first)}});
        const char*phases[]{"concealed","opening","visible","closing"};
        windows.push_back(Json::Object{{"window",name},{"seconds",elapsed},
            {"cpuPercentOfOneCore",(afterCPU-beforeCPU)*100/elapsed},
            {"activity",threadActivityJSON(beforeThreads,afterThreads,elapsed,12)},
            {"frames",Json::Object{{"count",std::int64_t(frames)},{"perSecond",double(frames)/elapsed},{"displayPaced",std::int64_t(afterHost.pacedFrames-beforeHost.pacedFrames)},
                {"timerWakesPerSecond",double(afterHost.timerWakes-beforeHost.timerWakes)/elapsed},
                {"deadlineWakesPerSecond",double(afterHost.externalWakes-beforeHost.externalWakes)/elapsed},
                {"frameTimerWakes",std::int64_t((afterHost.timerWakes-beforeHost.timerWakes)-std::min(afterHost.timerWakes-beforeHost.timerWakes,afterHost.externalWakes-beforeHost.externalWakes))},
                {"frameRequests",std::int64_t(afterHost.frameRequests-beforeHost.frameRequests)},
                {"timerArmedAtEnd",afterHost.timerArmed},{"framePendingAtEnd",afterHost.framePending},
                {"drawMeanMS",frames?(after.renderer.drawSeconds-before.renderer.drawSeconds)*1000/double(frames):0.},
                {"nativePassMeanMS",frames?(after.renderer.nativePassSeconds-before.renderer.nativePassSeconds)*1000/double(frames):0.},
                {"drawListMeanMS",frames?(after.renderer.drawListSeconds-before.renderer.drawListSeconds)*1000/double(frames):0.},
                {"sourcePassMeanMS",frames?(after.graphics.renderSeconds-before.graphics.renderSeconds)*1000/double(frames):0.},
                {"sourceUploadMeanMS",frames?(after.graphics.uploadSeconds-before.graphics.uploadSeconds)*1000/double(frames):0.},
                {"drawCallsPerFrame",frames?double(after.renderer.drawCalls-before.renderer.drawCalls)/double(frames):0.},
                {"nativeGroupRenders",std::int64_t(after.renderer.nativeGroupRenders-before.renderer.nativeGroupRenders)},
                {"sourceFrames",std::int64_t(after.graphics.frames-before.graphics.frames)}}},
            {"stages",std::move(stages)},{"owners",std::move(owners)},{"uploads",counters(before,after)},{"changingDraws",std::move(changing)},
            {"graphics",Json::Object{{"deviceSuspended",after.renderer.deviceSuspended},{"suspendedCopyBytes",std::int64_t(after.renderer.suspendedCopyBytes)},
                {"deviceSuspensions",std::int64_t(after.renderer.deviceSuspensions)},{"deviceResumes",std::int64_t(after.renderer.deviceResumes)},
                // Device objects alive (an outside holder keeps a suspended one alive) and the media holders.
                {"devicesAlive",deviceAlive()},{"mediaDeviceLent",after.renderer.mediaDeviceLent},{"mediaTargets",std::int64_t(after.renderer.mediaTargets)},
                {"notesVideoDeviceHeld",mediaBroker?mediaBroker->videoStats().deviceHeld:false},{"releaseRefused",idleGraphicsRefused},
                {"privateBytes",std::int64_t(processUsage().privateBytes)}}},
            {"demand",Json::Object{{"phase",phases[static_cast<unsigned>(wanted.phase)]},{"finiteAnimation",wanted.finiteAnimation},{"ambientEnabled",wanted.ambientEnabled},
                {"lowPower",wanted.lowPower},{"reduceMotion",wanted.reduceMotion},{"requesting",std::move(requesting)},{"finiteFramesBy",std::move(finiteFrames)}}}});
        std::cout<<"Idle trace window "<<name<<": "<<double(frames)/elapsed<<" frames/s, "<<(afterCPU-beforeCPU)*100/elapsed<<"% of one core\n";
    };
    const auto opened=[&]{return lifecycle.phase()==core::SystemOverlayPhase::open;};
    const auto closed=[&]{return lifecycle.phase()==core::SystemOverlayPhase::closed&&session->phase()==core::VisibilityPhase::concealed;};
    const auto ambient=[&](bool on){configuration.set("ambientAnimation",on);configurationPending=true;applyConfiguration(clock());host.setFrameDemand(demand(clock()));host.invalidate();};
    // A summon: the opening's first frame is drawn, then the window shows
    // (showOpening shows the offscreen window in this trace too), so the
    // window never composites what was presented before it (as
    // OverlayController orders the panel front with the entrance's first
    // pose committed): the last frame of the previous close, whose canvas is
    // still opaque (its fade waits past the exit), or the HUD a lock or
    // sleep hid. Its pose is the entrance's first: the session opening, the
    // canvas at 0 (the frame time the design density recorded). Under Reduce
    // Motion the first frame is the stable HUD.
    const auto drawn=[&]{const auto s=renderer.stats();return s.nativePasses+s.nativePassesSkipped;};
    const auto summon=[&]{const auto before=drawn();std::optional<std::uint64_t>atFrame;bool shownAtFrame{};
        openingFrameForTest=[&]{atFrame=drawn();shownAtFrame=host.stats().visible;};
        try{perform(lifecycle.toggle(),clock());}catch(...){openingFrameForTest={};throw;}openingFrameForTest={};
        const bool first=atFrame&&*atFrame>before&&!shownAtFrame&&host.stats().visible&&session->phase()!=core::VisibilityPhase::concealed&&(settings.reduceMotion||
            (session->phase()==core::VisibilityPhase::opening&&(!designOverlay||(designDensityFrameTime&&canvasOpacity(*designDensityFrameTime)<.01))));
        if(!first)std::cout<<"Idle trace summon: frames drawn before the show +"<<(atFrame?*atFrame-before:0)<<", shown at that frame "<<shownAtFrame<<", shown "<<host.stats().visible
                           <<", session "<<static_cast<unsigned>(session->phase())<<", first pose canvas "<<(designDensityFrameTime?canvasOpacity(*designDensityFrameTime):-1.)<<"\n";
        need(first,"A summon draws the opening's first pose, then shows the window");};
    const auto openHUD=[&]{summon();host.setFrameDemand(demand(clock()));pump(10,opened);need(opened(),"The traced HUD opened");};
    // Each close's frames and the group targets its canvas fade takes (the
    // HUD close's every native layer fading with it: Mac 5b2a9d3).
    Json::Array closes;
    const auto closeHUD=[&]{const auto before=renderer.stats();const auto frames=host.stats().frames;std::size_t peak=before.nativeGroupBytes;
        perform(lifecycle.toggle(),clock());host.setFrameDemand(demand(clock()));host.invalidate();
        pump(10,[&]{peak=std::max(peak,renderer.stats().nativeGroupBytes);return closed();});need(closed(),"The traced HUD closed");
        const auto after=renderer.stats();
        closes.push_back(Json::Object{{"frames",std::int64_t(host.stats().frames-frames)},{"groupRenders",std::int64_t(after.nativeGroupRenders-before.nativeGroupRenders)},
            {"groupTargetAllocations",std::int64_t(after.nativeGroupTargetAllocations-before.nativeGroupTargetAllocations)},
            {"groupBytesPeak",std::int64_t(peak)},{"groupBytesAfter",std::int64_t(after.nativeGroupBytes)}});};
    // An opening as the summon hotkey asks for it (OverlayController toggle):
    // the time to the window shown (its first pose drawn), to its first host
    // frame and to the open phase.
    struct Opening {double shown{},firstFrame{-1},opened{},resume{};std::uint64_t resumes{};};
    const auto timedOpening=[&]{const auto before=renderer.stats();const auto frames=host.stats().frames;const auto at=OverlayHost::clockNow();Opening o;
        summon();o.shown=OverlayHost::clockNow()-at;host.setFrameDemand(demand(clock()));
        pump(10,[&]{if(o.firstFrame<0&&host.stats().frames!=frames)o.firstFrame=OverlayHost::clockNow()-at;return opened();});
        need(opened(),"The traced HUD opened");const auto after=renderer.stats();
        o.opened=OverlayHost::clockNow()-at;o.resume=after.deviceResumeSeconds-before.deviceResumeSeconds;o.resumes=after.deviceResumes-before.deviceResumes;return o;};
    measure("closed-after-launch");
    // The opening after that close: a released device comes back first
    // (prepared on a worker at the opening, Renderer::resumeDevice), then
    // the first frame; within the grace it is a warm opening.
    const auto first=timedOpening();
    need(first.resumes==(releaseExpected?1u:0u),releaseExpected?"The opening after a long close creates the device again":"An opening within the grace keeps the device");
    pump(2,{});measure("open-idle-ambient-on");
    ambient(false);pump(2,{});measure("open-idle-ambient-off");
    ambient(true);pump(1,{});
    closeHUD();pump(closedFor,{});measure("closed");
    // The reopening after that close (of closedFor seconds and the closed
    // window): past the grace it creates the device again, within the grace
    // it is as warm as a quick reopening.
    need(renderer.deviceSuspended()==releaseExpected&&(!releaseExpected||deviceAlive()==0),
         releaseExpected?"After the grace the closed HUD's device is released and destroyed (no media owner keeps it)":"Within the grace the closed HUD keeps its device");
    const auto reopening=timedOpening();
    need(reopening.resumes==(releaseExpected?1u:0u),releaseExpected?"The reopening after a long close creates the device again":"A reopening within the grace keeps the device");
    Json::Object anticipated,refusal,discard;
    if(releaseExpected){
        closeHUD();pump(closedFor,{});need(renderer.deviceSuspended(),"The device is released again after the grace");
        // The tray icon pointed at: the device is created on a worker while
        // the menu is used (a few hundred milliseconds), then the opening.
        prepareGraphics(true);need(renderer.devicePrepared()&&preparedGraphicsUntil.has_value(),"Pointing at the tray icon prepares the released device");
        pump(.35,{});const auto early=timedOpening();
        need(early.resumes==1&&!preparedGraphicsUntil,"The anticipated opening takes the prepared device");
        anticipated=Json::Object{{"shownSeconds",early.shown},{"firstFrameSeconds",early.firstFrame},{"openedSeconds",early.opened},{"deviceResumeSeconds",early.resume},{"anticipationSeconds",.35}};
        // A media owner still holding the device at the deadline (a movie
        // playing, an edit pass) refuses the release; it follows shortly
        // after the owner lets go. (Same-device media exists with the shared
        // media stack.)
        closeHUD();
        if(mediaBroker){auto lease=renderer.mediaDevice();pump(grace+1,{});
            need(!renderer.deviceSuspended()&&idleGraphicsRefused&&renderer.stats().mediaDeviceLent,"A media owner holding the device refuses the release");
            const auto letGo=OverlayHost::clockNow();lease.reset();scheduleDeadline(); // the owner's event ends with the host's scheduling
            pump(std::min(closedGraphicsRelease,grace)+1.5,[&]{return renderer.deviceSuspended();});
            need(renderer.deviceSuspended()&&deviceAlive()==0,"Once the media owner let go the device is released");
            refusal=Json::Object{{"refusedAtGrace",true},{"releasedSecondsAfterLetGo",OverlayHost::clockNow()-letGo}};}
        else{pump(grace+1,{});need(renderer.deviceSuspended(),"The closed HUD's device is released again after the grace");}
        // The tray icon pointed at without an opening: the prepared device
        // is discarded, so no device stays alive in the closed HUD.
        const auto discards=renderer.stats().preparedDeviceDiscards;prepareGraphics(true);need(renderer.devicePrepared(),"Pointing at the tray icon prepares the device");
        pump(preparedGraphicsLifetime+1,[&]{return !renderer.devicePrepared();});
        need(!renderer.devicePrepared()&&renderer.stats().preparedDeviceDiscards==discards+1&&renderer.deviceSuspended()&&deviceAlive()==0,"An anticipated device no opening took is discarded");
        discard=Json::Object{{"discarded",true},{"lifetimeSeconds",preparedGraphicsLifetime}};
        openHUD();
    }
    // A reopening within the grace keeps the device and the presentation.
    closeHUD();pump(1,{});
    const auto warm=timedOpening();
    need(warm.resumes==0,"A reopening within the grace keeps the device");
    closeHUD();pump(1,{});
    const auto stats=host.stats();
    const Json report=Json::Object{{"schema",2},
        {"scope","EndfieldHUD hidden idle trace: wake-ups, CPU and frames per window on the real clock through the production frame scheduling; numbers, owner and system module names only"},
        {"device",renderer.deviceInfo().name},{"warp",args.warp},{"refreshHz",stats.refreshRate},{"logicalWidth",metrics.width},{"logicalHeight",metrics.height},
        {"closedGraphicsGraceSeconds",grace},{"productionClosedGraphicsGraceSeconds",closedGraphicsGraceSeconds},{"closedSeconds",closedFor},{"releaseExpected",releaseExpected},
        {"sharedMedia",bool(mediaBroker)},
        {"openingSeconds",first.opened},{"openingShownSeconds",first.shown},{"openingFirstFrameSeconds",first.firstFrame},{"openingDeviceResumeSeconds",first.resume},
        {"deviceResume",Json::Object{{"resumes",std::int64_t(renderer.stats().deviceResumes)},{"deviceSeconds",renderer.stats().deviceCreateSeconds},{"programSeconds",renderer.stats().pipelineCreateSeconds},
            {"resourceSeconds",renderer.stats().resourceRestoreSeconds},{"sourceSeconds",renderer.stats().sourceRestoreSeconds}}},
        {"reopeningAfterClose",Json::Object{{"closedSeconds",closedFor+seconds},{"shownSeconds",reopening.shown},{"firstFrameSeconds",reopening.firstFrame},{"openedSeconds",reopening.opened},{"deviceResumeSeconds",reopening.resume},{"deviceResumes",std::int64_t(reopening.resumes)}}},
        {"anticipatedOpening",std::move(anticipated)},{"mediaRefusal",std::move(refusal)},{"anticipationDiscard",std::move(discard)},
        {"quickReopeningShownSeconds",warm.shown},{"quickReopeningFirstFrameSeconds",warm.firstFrame},{"windows",std::move(windows)},{"closes",std::move(closes)}};
    const std::size_t bound=8*1024*1024;ehud::data::detail::replaceFile(args.idleTrace,std::nullopt,report.encode(bound),bound);
    std::cout<<"Wrote hidden idle trace\n";
    // After the report (its numbers stay those of the windows above), the
    // close and opening ends on the same real scheduling (the HUD is closed).
    using P=core::SystemOverlayPhase;
    const auto reduceMotion=[&](bool on){configuration.set("reduceMotion",on);configurationPending=true;applyConfiguration(clock());};
    // A normal close ends on its frames, before its transition deadline.
    openHUD();
    {const auto at=OverlayHost::clockNow();closeHUD();const auto elapsed=OverlayHost::clockNow()-at;
     std::cout<<"Idle trace normal close: "<<elapsed<<" s (transition deadline "<<closingTransitionBound<<" s)\n";
     need(elapsed<closingTransitionBound,"A normal close ends on its frames before its transition deadline");}
    // The Windows key with motion on: the HUD has the keyboard, so the key
    // reaches it first and is not taken; its release opens Start, which takes
    // the foreground (WM_KILLFOCUS, WM_ACTIVATEAPP), and Close when focus is
    // lost closes the HUD on its frames, before the transition deadline. The
    // hidden run ignores activation changes (visibleMode) and its window
    // never has the keyboard, so the trace asks the focus-loss close
    // WM_ACTIVATEAPP asks in production.
    const auto windowsKeyFocusLoss=[&]{const auto window=static_cast<HWND>(host.hwnd());
        need(!onKey({KeyKind::down,VK_LWIN})&&!onKey({KeyKind::up,VK_LWIN})&&opened(),"The Windows key passes through the open HUD and changes nothing");
        SendMessageW(window,WM_ACTIVATEAPP,FALSE,0);
        need(closeForFocusLoss(clock()),"Start taking the foreground asks the focus-loss close");};
    const bool focusLossOriginal=configuration.boolean("closeOnFocusLost");
    configuration.set("closeOnFocusLost",true);configurationPending=true;applyConfiguration(clock());
    openHUD();
    {const auto at=OverlayHost::clockNow();windowsKeyFocusLoss();need(lifecycle.phase()==P::closing||closed(),"Start taking the foreground starts the close");
     host.setFrameDemand(demand(clock()));host.invalidate();pump(closingTransitionBound+1,closed);const auto elapsed=OverlayHost::clockNow()-at;
     std::cout<<"Idle trace Windows key close: "<<elapsed<<" s (transition deadline "<<closingTransitionBound<<" s)\n";
     need(closed()&&!host.stats().visible&&elapsed<closingTransitionBound,"The Windows key's focus loss closes the HUD on its frames before the transition deadline");
     SendMessageW(static_cast<HWND>(host.hwnd()),WM_ACTIVATEAPP,TRUE,0);}
    // A press on our tray icon over the open HUD: Explorer takes the
    // foreground at the press (WM_ACTIVATEAPP FALSE), then the icon's menu's
    // owner takes it back (TRUE). As on the Mac, whose status item menu never
    // deactivates the app, the close waits for the menu (trayFocusLossAt)
    // and the menu's activation claims it. The trace asks the focus-loss
    // close WM_ACTIVATEAPP asks in production (above), and has no tray icon
    // of its own: a tray over a stand-in platform answers whether the
    // deactivation is a press on its icon (TrayController::iconPressed) and
    // runs a stand-in menu through the production routing (onAppMessage).
    const auto activateApplication=[&](bool active){SendMessageW(static_cast<HWND>(host.hwnd()),WM_ACTIVATEAPP,active?TRUE:FALSE,0);};
    const auto holdCheck=[&](bool value,const char*why){need(value,why);};
    bool iconPressed{};unsigned pressQueries{};std::function<void()>duringPress,inMenu;
    unsigned menuOpens{},focusReturns{};
    const auto withTray=[&](const std::function<void()>&body){need(!tray,"The idle trace has no tray of its own");
        const auto reset=[&]{tray.reset();iconPressed=false;duringPress={};inMenu={};menuOpens=0;focusReturns=0;};
        tray=std::make_unique<gpu::TrayController>(static_cast<HWND>(host.hwnd()),trayMessage,RegisterWindowMessageW(L"TaskbarCreated"),gpu::TrayPlatform{
            [](DWORD,NOTIFYICONDATAW&){return true;},[](HWND,int,UINT,UINT){return true;},[](HWND,int){},
            [&](HWND,POINT,const std::vector<gpu::TrayMenuItem>&){++menuOpens;if(inMenu)inMenu();return gpu::TrayAction::none;},[]{return DWORD{};},
            [&](HWND){++focusReturns;return false;},
            [&](HWND){++pressQueries;if(duringPress)duringPress();return iconPressed;}});
        try{need(tray->start(LoadIconW(nullptr,IDI_APPLICATION),L"Idle trace"),"The trace's tray starts");tray->setMenu({{gpu::TrayAction::openOverlay,L"Open overlay"}});body();}
        catch(...){reset();throw;}
        reset();};
    // The icon's menu (WM_CONTEXTMENU right click, or NIN_KEYSELECT keyboard):
    // its owner takes the foreground when Windows lets it (granted), then its
    // modal loop dispatches this thread's messages, never the host's pump,
    // until the menu is dismissed after the given seconds or the HUD's close
    // starts. True when the close started inside it.
    const auto openTrayMenu=[&](bool granted,double seconds,UINT event=WM_CONTEXTMENU){bool closedInMenu{};
        inMenu=[&]{if(granted)activateApplication(true);const auto until=clock()+seconds;MSG message{};
            while(opened()&&clock()<until){
                if(!PeekMessageW(&message,nullptr,0,0,PM_REMOVE)){(void)MsgWaitForMultipleObjectsEx(0,nullptr,10,QS_ALLINPUT,MWMO_INPUTAVAILABLE);continue;}
                if(message.message==WM_QUIT){PostQuitMessage(static_cast<int>(message.wParam));break;}
                TranslateMessage(&message);DispatchMessageW(&message);}
            closedInMenu=!opened();};
        (void)onAppMessage(NativeMessage{host.hwnd(),trayMessage,0,MAKELPARAM(event,1)});inMenu={};return closedInMenu;};
    withTray([&]{iconPressed=true;openHUD();
    {activateApplication(false);const auto at=clock();
     holdCheck(!applicationActive&&!closeForFocusLoss(at)&&opened()&&trayFocusLossAt==at+trayPressGrace,"A press on the tray icon over the open HUD waits for its menu instead of closing it");
     pump(at+trayPressGrace-.05-clock(),{});holdCheck(opened()&&trayFocusLossAt.has_value(),"The HUD stays open while the press waits for its menu");
     activateApplication(true);holdCheck(applicationActive&&!trayFocusLossAt,"The menu's activation claims the press");
     pump(.3,{});holdCheck(opened(),"A press the menu claimed closes nothing after the wait");}
    // Through the icon's menu: its owner takes the foreground, the menu
    // stays up past the wait and is dismissed; the HUD stays open.
    {activateApplication(false);holdCheck(!closeForFocusLoss(clock())&&trayFocusLossAt.has_value(),"A press on the tray icon waits for its menu");
     holdCheck(!openTrayMenu(true,trayPressGrace+.3)&&opened()&&applicationActive&&!trayFocusLossAt,"The open HUD stays open through a menu whose owner took the foreground");
     pump(.3,{});holdCheck(opened(),"Nothing closes after that menu");}
    // A press no menu claims (dragged off the icon, held past the wait): the
    // close follows at the end of the wait (a host deadline), on its frames.
    {activateApplication(false);const auto at=OverlayHost::clockNow();
     holdCheck(!closeForFocusLoss(clock())&&opened()&&trayFocusLossAt.has_value(),"A press on the tray icon waits for its menu");
     pump(trayPressGrace+1,[&]{return !opened();});const auto started=OverlayHost::clockNow()-at;
     holdCheck((lifecycle.phase()==P::closing||closed())&&started>=trayPressGrace-.02,"A press no menu claimed starts the close at the end of the wait, not before");
     host.setFrameDemand(demand(clock()));host.invalidate();pump(closingTransitionBound+1,closed);const auto elapsed=OverlayHost::clockNow()-at;
     std::cout<<"Idle trace unclaimed tray press close: "<<elapsed<<" s (wait "<<trayPressGrace<<" s, transition deadline "<<closingTransitionBound<<" s)\n";
     holdCheck(closed()&&!host.stats().visible&&!trayFocusLossAt&&elapsed-trayPressGrace<closingTransitionBound,"A press no menu claimed closes the HUD on its frames before the transition deadline");
     activateApplication(true);}
    // A menu whose owner was refused the foreground: no activation claims
    // the press, and that menu (which then ignores clicks outside it) may
    // stay up for as long as the user leaves it. The host's deadline never
    // comes inside its loop; the HUD's close starts there at the end of the
    // wait.
    openHUD();
    {activateApplication(false);const auto at=OverlayHost::clockNow();
     holdCheck(!closeForFocusLoss(clock())&&trayFocusLossAt.has_value(),"A press on the tray icon waits for its menu");
     const bool closedInMenu=openTrayMenu(false,trayPressGrace+1);const auto started=OverlayHost::clockNow()-at;
     holdCheck(closedInMenu&&!trayFocusLossAt&&started>=trayPressGrace-.02,"A menu refused the foreground starts the HUD's close inside its loop at the end of the press's wait");
     host.setFrameDemand(demand(clock()));host.invalidate();pump(closingTransitionBound+1,closed);
     holdCheck(closed()&&!host.stats().visible,"The HUD closes after a menu refused the foreground");activateApplication(true);}
    // Asking the shell dispatched the menu's activation (the application is
    // active again when the tray answers): nothing waits and nothing closes.
    openHUD();
    {activateApplication(false);duringPress=[&]{activateApplication(true);};const auto queries=pressQueries;
     holdCheck(!closeForFocusLoss(clock())&&pressQueries==queries+1&&applicationActive&&opened()&&!trayFocusLossAt,"A press the menu claimed while the shell was asked waits for nothing");
     duringPress={};pump(trayPressGrace+.3,{});holdCheck(opened(),"Nothing closes after it");}
    // Close when focus lost off: the shell is not asked and nothing closes.
    {configuration.set("closeOnFocusLost",false);configurationPending=true;applyConfiguration(clock());activateApplication(false);const auto queries=pressQueries;
     holdCheck(!closeForFocusLoss(clock())&&pressQueries==queries&&opened()&&!trayFocusLossAt,"With Close when focus lost off the tray is not asked about a press and nothing waits");
     pump(trayPressGrace+.3,{});holdCheck(opened(),"With Close when focus lost off nothing closes after a press on the tray icon");
     activateApplication(true);configuration.set("closeOnFocusLost",true);configurationPending=true;applyConfiguration(clock());}
    // Keyboard select (NIN_KEYSELECT) still opens the tray menu.
    {const auto menus=menuOpens;activateApplication(false);holdCheck(!closeForFocusLoss(clock())&&trayFocusLossAt.has_value(),"A keyboard tray activation waits for its menu");
     holdCheck(!openTrayMenu(true,.1,NIN_KEYSELECT)&&menuOpens==menus+1&&opened()&&applicationActive&&!trayFocusLossAt,"Keyboard select (NIN_KEYSELECT) keeps the tray menu");
     pump(.2,{});holdCheck(opened(),"Nothing closes after keyboard select menu");}
    // Left click (NIN_SELECT) over the open HUD skips trayFocusLossAt, opens no
    // menu, and toggles the HUD closed; a second left click while closed opens
    // it without returning focus or tripping Close when focus lost.
    {const auto menus=menuOpens,returns=focusReturns;activateApplication(false);
     holdCheck(!closeForFocusLoss(clock())&&trayFocusLossAt.has_value(),"Mouse-down on the tray icon arms the press wait before NIN_SELECT");
     (void)onAppMessage(NativeMessage{host.hwnd(),trayMessage,0,MAKELPARAM(NIN_SELECT,1)});
     holdCheck(menuOpens==menus&&focusReturns==returns&&!trayFocusLossAt&&(lifecycle.phase()==P::closing||closed()),
         "Left click (NIN_SELECT) over the open HUD skips the press wait, opens no menu, and toggles the HUD closed");
     host.setFrameDemand(demand(clock()));host.invalidate();pump(closingTransitionBound+1,closed);need(closed(),"Left click closed the HUD");
     (void)onAppMessage(NativeMessage{host.hwnd(),trayMessage,0,MAKELPARAM(NIN_SELECT,1)});
     holdCheck(menuOpens==menus&&focusReturns==returns&&!trayFocusLossAt&&lifecycle.phase()==P::opening,
         "Left click (NIN_SELECT) while closed opens the HUD without opening the menu or returning focus");
     activateApplication(true);host.setFrameDemand(demand(clock()));pump(10,opened);need(opened(),"Left click opened the HUD");
     pump(.3,{});holdCheck(opened()&&!trayFocusLossAt,"The left-click opened HUD stays open with Close when focus lost on");}
    // A deactivation that is no press on the icon closes the HUD at once.
    {iconPressed=false;activateApplication(false);
     holdCheck(closeForFocusLoss(clock())&&!trayFocusLossAt&&(lifecycle.phase()==P::closing||closed()),"A deactivation that is no press on the tray icon closes the HUD at once");
     host.setFrameDemand(demand(clock()));host.invalidate();pump(closingTransitionBound+1,closed);need(closed(),"The traced HUD closed");activateApplication(true);}});
    // Reduce Motion (the preference, or Windows "Animation effects" off):
    // the close conceals the source at once and, as on the Mac
    // (HUDSourceWatchAnimation.close calls its completion), finishes there
    // without a frame - the window hides and the lifecycle closes, so the
    // next summon opens the HUD again.
    // ENDFIELDHUD_MEMORY_TRACE's lifecycle rows on the transitions below,
    // kept in memory (never written): where each lands and what it records.
    memoryTrace=std::make_unique<MemoryTrace>(fs::path{});memoryTraceRows=true;
    const auto row=[&](std::string_view stage)->std::optional<std::size_t>{const auto&rows=memoryTrace->rows();
        for(std::size_t n=0;n<rows.size();++n)if(const auto&name=rows[n]["stage"];name.isString()&&name.string()==stage)return n;return std::nullopt;};
    const auto traced=[&](std::string_view stage,std::string_view field)->const Json&{static const Json none;const auto n=row(stage);return n?memoryTrace->rows()[*n]["scheduling"][field]:none;};
    const auto tracedIs=[&](std::string_view stage,std::string_view field,std::string_view value){const auto&v=traced(stage,field);return v.isString()&&v.string()==value;};
    const auto tracedTrue=[&](std::string_view stage,std::string_view field){const auto&v=traced(stage,field);return v.isBool()&&v.boolean();};
    reduceMotion(true);openHUD();
    {const auto framesBefore=host.stats().frames;perform(lifecycle.toggle(),clock());const auto after=host.stats();
     need(closed()&&concealedBroadcast&&!lifecycleClosing&&!transitionDeadline&&!after.visible&&!after.topmost&&!after.framePending&&after.frames==framesBefore,
          "A Reduce Motion close hides the HUD and completes the lifecycle's close without a frame");
     // C11: inside that request the hidden HUD's deactivation already ran
     // (overlayConcealed): no owner takes input, the overlay is reset and the
     // module plays no close leave (none under Reduce Motion) or departing screen.
     {bool capturing=false;registry.forEach([&](ModuleOwner&o){capturing=capturing||o.capturesPointer()||o.capturesKeys()||o.pointerLocked();},"reduce motion close");
      need(!capturing&&designOverlay&&!designOverlay->context().overlay().capturesInput()&&notes&&!notes->modulePresentation().departing&&notes->modulePresentation().current.opacity==1,
           "Inside the Reduce Motion close's request no owner takes input, the overlay is reset and no module leave plays");}
     pump(.3,{});need(host.stats().frames==framesBefore&&!host.stats().framePending,"The closed Reduce Motion HUD presents nothing afterwards");
     need(row("close-1")&&row("closed-1")&&*row("close-1")<*row("closed-1")&&tracedIs("close-1","lifecycle","closing")&&tracedIs("close-1","session","visible")&&
          tracedTrue("close-1","closePending")&&tracedTrue("close-1","reduceMotion")&&traced("close-1","host")["visible"].isBool()&&traced("close-1","host")["visible"].boolean(),
          "The memory trace's close row records the request, before the Reduce Motion close finishes");}
    openHUD();need(opened(),"A summon after a Reduce Motion close opens the HUD again");
    {const auto framesBefore=host.stats().frames;(void)onKey({KeyKind::down,VK_ESCAPE});
     need(closed()&&!host.stats().visible&&host.stats().frames==framesBefore,"Escape closes the Reduce Motion HUD without a frame");}
    // A tray press's wait ends with the HUD it held: Escape's close (hidden
    // inside the request under Reduce Motion) ends it, and so does an opening.
    withTray([&]{iconPressed=true;openHUD();
     activateApplication(false);holdCheck(!closeForFocusLoss(clock())&&trayFocusLossAt.has_value(),"A press on the tray icon waits for its menu");
     (void)onKey({KeyKind::down,VK_ESCAPE});holdCheck(closed()&&!trayFocusLossAt,"The HUD's close ends a tray press's wait");activateApplication(true);
     trayFocusLossAt=clock()+trayPressGrace;summon();holdCheck(!trayFocusLossAt,"An opening ends a tray press's wait left from before");
     host.setFrameDemand(demand(clock()));pump(10,opened);need(opened(),"The traced HUD opened");closeHUD();});
    // The Windows key under Reduce Motion (the preference here; Windows
    // "Animation effects" off sets the same flag): Start's focus loss closes
    // inside WM_ACTIVATEAPP, without a frame, and the next summon opens again.
    openHUD();
    {const auto framesBefore=host.stats().frames;windowsKeyFocusLoss();const auto s=host.stats();
     need(closed()&&concealedBroadcast&&!lifecycleClosing&&!transitionDeadline&&!s.visible&&!s.topmost&&!s.framePending&&s.frames==framesBefore,
          "The Windows key's focus loss closes the Reduce Motion HUD without a frame");
     SendMessageW(static_cast<HWND>(host.hwnd()),WM_ACTIVATEAPP,TRUE,0);
     openHUD();need(opened(),"A summon after the Windows key's close opens the Reduce Motion HUD again");
     closeHUD();}
    configuration.set("closeOnFocusLost",focusLossOriginal);configurationPending=true;applyConfiguration(clock());
    // The other closes a user reaches, each through Impl::close: inside the
    // request the window hides, leaves the topmost band and the lifecycle
    // closes, with no frame (the hidden run never launches an application,
    // opens Windows Settings or registers a chord).
    const auto closedWithoutFrame=[&](std::uint64_t frames){const auto s=host.stats();
        return closed()&&concealedBroadcast&&!lifecycleClosing&&!transitionDeadline&&!s.visible&&!s.topmost&&!s.framePending&&s.frames==frames;};
    // A shortcut recording in System (its record button; the
    // recording holds the chord, so the hotkey cannot close the HUD), then a
    // press outside the displayed circle: the close ends the recording
    // (SettingsCanvas::didDeactivate) and hides the HUD without a frame.
    if(settingsUI){openHUD();selectModule(core::Module::system,clock());auto&systemPage=settingsUI->canvas(core::Module::system);
     pump(3,[&]{return systemPage.isActive()&&!systemPage.transitioning();});
     need(systemPage.performAccessibilityAction("capture",clock())&&settingsUI->controller().capturingShortcut(),"The System page's record button starts a shortcut recording");
     const core::Point side{2,metrics.height*.5};const auto framesBefore=host.stats().frames;
     need(backgroundPressCloses(side),"A press on the side of the screen during a recording is a background press");
     (void)onPointer({PointerKind::down,PointerButton::left,side.x,side.y});(void)onPointer({PointerKind::up,PointerButton::left,side.x,side.y});
     need(closedWithoutFrame(framesBefore)&&!settingsUI->controller().capturingShortcut(),
          "A press outside the circle during a shortcut recording ends it and closes the Reduce Motion HUD without a frame");}
    // The summon hotkey (WM_HOTKEY and the low-level hook's message reach
    // trayAction) closes; the next press opens again.
    openHUD();
    {const auto framesBefore=host.stats().frames;trayAction(gpu::TrayAction::openOverlay,true,clock());
     need(closedWithoutFrame(framesBefore),"The summon hotkey closes the Reduce Motion HUD without a frame");
     trayAction(gpu::TrayAction::openOverlay,true,clock());need(lifecycle.phase()==P::opening,"The next summon hotkey press opens the HUD again");
     host.show(false);host.setFrameDemand(demand(clock()));pump(10,opened);need(opened(),"The traced HUD opened");}
    // A press outside the displayed circle (SystemHUDView.mouseDown); its release changes nothing.
    {const core::Point side{2,metrics.height*.5};need(backgroundPressCloses(side),"A press on the side of the screen is a background press");
     const auto framesBefore=host.stats().frames;(void)onPointer({PointerKind::down,PointerButton::left,side.x,side.y});
     need(closedWithoutFrame(framesBefore),"A press outside the displayed circle closes the Reduce Motion HUD without a frame");
     (void)onPointer({PointerKind::up,PointerButton::left,side.x,side.y});need(closedWithoutFrame(framesBefore),"Its release changes nothing");}
    // An area's close (App Shortcut's launch: its overlayConcealed starts the launch).
    if(areaHost){openHUD();const auto framesBefore=host.stats().frames;areaHost->closeOverlay();
     need(closedWithoutFrame(framesBefore),"An area's close (App Shortcut's launch) finishes under Reduce Motion without a frame");}
    // The hand-offs that open once the HUD is hidden: Storage Settings and a
    // link. The request (a canvas event) hides the HUD; the Shell opens from
    // the posted notice after it, never inside the event.
    if(storageFixture){openHUD();const auto framesBefore=host.stats().frames;const auto before=storageFixture->settingsRequests;openStorageSettingsAfterClose(clock());
     need(closedWithoutFrame(framesBefore)&&pendingStorageSettings&&afterCloseQueued&&storageFixture->settingsRequests==before,"Storage Settings closes the Reduce Motion HUD without a frame and opens nothing inside the request");
     pump(1,[&]{return !pendingStorageSettings;});
     need(closedWithoutFrame(framesBefore)&&!pendingStorageSettings&&!afterCloseQueued&&storageFixture->settingsRequests==before+1,"Windows Settings opens once, after the request");}
    {openHUD();const auto framesBefore=host.stats().frames;const auto links=linkRequests;openAfterClose("https://github.com/DDDuoDuo/EndfieldHUD",clock());
     need(closedWithoutFrame(framesBefore)&&pendingLink&&afterCloseQueued&&linkRequests==links,"A Settings link closes the Reduce Motion HUD without a frame and opens nothing inside the request");
     pump(1,[&]{return !pendingLink;});
     need(closedWithoutFrame(framesBefore)&&!pendingLink&&!afterCloseQueued&&linkRequests==links+1,"The browser opens once, after the request");}
    // Projection (openProjection, the page's button) under Reduce Motion
    // with no display left: the hand-off ends inside the click, the HUD
    // closes without a frame and no Projection stays active (charge alerts
    // show again, OverlayController.cancelProjection).
    openHUD();
    {const auto framesBefore=host.stats().frames;
     projectionDisplayForTest=[](std::uintptr_t){return std::optional<gpu::DisplayDescriptor>{};};
     const bool projectionPage=std::exchange(args.projection,true);openProjection(clock());args.projection=projectionPage;projectionDisplayForTest={};
     auto*power=powerArea();
     need(power&&!power->projectionActive()&&!projectionHandoff.active()&&closedWithoutFrame(framesBefore),
          "Projection with no display left ends its hand-off: the Reduce Motion HUD closes without a frame and no Projection stays active");}
    // Projection's hand-off closes the HUD, then takes the window over in
    // finishConcealment. The workspace needs the visible HUD (--projection),
    // so this hand-off only carries a summon queued during the close
    // (projectionActionMessage's external action), which reopens the HUD;
    // without a display the hand-off ends with the HUD closed.
    // The queued summon reopens on the module the HUD left, over a module
    // chosen under Open on (OverlayController.returnFromProjection).
    // (With Close when focus lost on, for the tray press during the hand-off.)
    configuration.set("closeOnFocusLost",true);configurationPending=true;applyConfiguration(clock());
    openHUD();
    {const auto window=static_cast<HWND>(host.hwnd());RECT placed{};need(GetWindowRect(window,&placed)!=FALSE,"The traced window has its place");
     const auto left=lifecycle.viewModule().value_or(core::Module::map);auto layout=configuration.overlayLayout();const auto chosenBefore=layout.openModule;
     layout.openModule=std::string(core::moduleIdentifier(left==core::Module::calendar?core::Module::notes:core::Module::calendar));configuration.setOverlayLayout(layout);
     const auto framesBefore=host.stats().frames;
     const auto command=projectionHandoff.open({session->phase()==core::VisibilityPhase::visible,quitRequested,pendingClose,false},{hudDisplay,previousApplication});
     need(command&&command->action==ProjectionHandoff::Action::closeHUD,"Projection's hand-off closes the HUD first");
     // Preview Charging from the tray during the hand-off does nothing (Mac
     // OverlayController.show guards isProjectionActive): no deferred action
     // closes Projection for it, and the hand-off goes on as it was.
     {const auto phase=projectionHandoff.phase();const auto generation=projectionHandoff.generation();
      trayAction(gpu::TrayAction::previewCharging,false,clock());
      need(!projectionTrayAction&&projectionHandoff.phase()==phase&&projectionHandoff.generation()==generation,
           "Preview Charging from the tray during Projection's hand-off leaves Projection and its deferred tray action untouched");}
     // A press on the tray icon during the hand-off waits for nothing and
     // the tray is not asked: Projection is exempt from Close when focus lost.
     withTray([&]{iconPressed=true;const auto phase=projectionHandoff.phase();activateApplication(false);const auto queries=pressQueries;
      holdCheck(!closeForFocusLoss(clock())&&pressQueries==queries&&!trayFocusLossAt&&projectionHandoff.phase()==phase,"A press on the tray icon during Projection's hand-off waits for nothing and the tray is not asked");
      activateApplication(true);});
     (void)projectionHandoff.external(static_cast<std::uint64_t>(gpu::TrayAction::openOverlay));projectionCommand(*command,clock());
     const bool reopened=lifecycle.phase()==P::opening;
     need(!projectionHandoff.active()&&!lifecycleClosing&&host.stats().frames==framesBefore&&(reopened||closedWithoutFrame(framesBefore)),
          "Projection's hand-off with a summon queued finishes the Reduce Motion close without a frame and goes on");
     // The hand-off placed the window on its display: the trace's own place back.
     need(host.place(placed.left,placed.top,placed.right-placed.left,placed.bottom-placed.top),"The traced window returns to its place");
     if(reopened){host.show(false);host.setFrameDemand(demand(clock()));pump(10,opened);need(opened(),"The summon queued during Projection's hand-off opens the HUD");
         need(lifecycle.viewModule()==restorableModule(left),"The summon queued during Projection's hand-off reopens on the module left, not the chosen one");}
     else openHUD();
     layout.openModule=chosenBefore;configuration.setOverlayLayout(layout);
     closeHUD();}
    configuration.set("closeOnFocusLost",focusLossOriginal);configurationPending=true;applyConfiguration(clock());
    // A fresh memory trace for the rows read below: the transition deadlines
    // by index, and the close rows (at most eight closes).
    memoryTrace=std::make_unique<MemoryTrace>(fs::path{});
    reduceMotion(false);
    // OverlayController.transitionDeadline: an opening and a close no frame
    // finishes (the window kept hidden under them, so the host's frame gate
    // stays shut) end on the host's deadline wake. Escape during that opening
    // waits for it, then closes. (The summon still draws the opening's first
    // pose before it shows the window; that is not a host frame.)
    {const auto framesBefore=host.stats().frames;const auto wakesBefore=host.stats().externalWakes;const auto at=OverlayHost::clockNow();
     perform(lifecycle.toggle(),clock());host.hide();(void)onKey({KeyKind::down,VK_ESCAPE});
     need(lifecycle.phase()==P::opening&&lifecycle.state().closeAfterOpening()&&transitionDeadline.has_value(),"Escape during an opening waits for it");
     pump(openingTransitionBound+1,[&]{return lifecycle.phase()!=P::opening;});const auto openedAfter=OverlayHost::clockNow()-at;
     need(lifecycle.phase()==P::closing&&closing&&openedAfter>=openingTransitionBound-.05&&host.stats().frames==framesBefore,
          "The transition deadline finishes an opening no frame finished, and the close queued during it starts");
     pump(closingTransitionBound+1,closed);const auto ended=OverlayHost::clockNow()-at;
     std::cout<<"Idle trace frameless transitions: opening ended at "<<openedAfter<<" s, close at "<<ended<<" s (closed "<<closed()<<", concealed "<<concealedBroadcast
              <<", closing "<<lifecycleClosing.has_value()<<", deadline "<<transitionDeadline.has_value()<<", visible "<<host.stats().visible<<", frames +"<<host.stats().frames-framesBefore<<")\n";
     need(closed()&&concealedBroadcast&&!lifecycleClosing&&!transitionDeadline&&!host.stats().visible&&host.stats().frames==framesBefore,
          "The transition deadline finishes a close no frame finished: the window hides and the lifecycle closes");
     need(tracedIs("transition-deadline-1","lifecycle","opening")&&tracedTrue("transition-deadline-1","closeAfterOpening")&&tracedIs("transition-deadline-2","lifecycle","closing")&&
          traced("transition-deadline-2","host")["frames"].isNumber()&&traced("transition-deadline-2","host")["frames"].integer()==std::int64_t(framesBefore),
          "The memory trace records the expired opening and close deadlines");
     // When each deadline expired, from the start of its own transition, on
     // the host time of the wake (the rows' clock in this hidden trace). The pumps return later:
     // after the expiry's work (the queued close runs inside the opening's;
     // the snapshots of this memory trace).
     const auto since=[&](std::string_view stage,std::string_view field){const auto&v=traced(stage,field);return v.isNumber()?v.number():-1.;};
     const double openingExpired=since("transition-deadline-1","secondsSinceOpening"),closeExpired=since("transition-deadline-2","secondsSinceClose");
     std::cout<<"Idle trace frameless transition deadlines: the opening expired "<<openingExpired<<" s after it started, the close "<<closeExpired<<" s after it started\n";
     need(openingExpired>=openingTransitionBound-.001&&openingExpired<openingTransitionBound+.5&&closeExpired>=closingTransitionBound-.001&&closeExpired<closingTransitionBound+.5,
          "The opening and the close no frame finished end on their own transition deadlines");
     // No owner wake spins while no frame can present: an owner's wake that
     // waits for a frame is handed to the host once.
     const auto wakes=host.stats().externalWakes-wakesBefore;
     std::cout<<"Idle trace frameless transitions: "<<wakes<<" deadline wakes\n";
     need(wakes<=20,"No owner wake spins while a frameless opening and close wait for their deadlines");}
    // A conceal dispatched inside an opening's first frame (present()'s
    // backdrop COM calls run nested messages: the display turned off, sleep,
    // a session end) hides the HUD before the summon would show the window:
    // it stays hidden over the concealed session, and the next summon opens.
    {openingFrameForTest=[&]{suspend(Suspension::display,clock());};
     try{perform(lifecycle.toggle(),clock());}catch(...){openingFrameForTest={};throw;}openingFrameForTest={};
     const auto after=host.stats();
     std::cout<<"Idle trace conceal inside an opening's first frame: closed "<<closed()<<", visible "<<after.visible<<", frame pending "<<after.framePending<<"\n";
     need(closed()&&!after.visible&&!after.topmost&&!after.framePending,"A conceal inside an opening's first frame leaves the window hidden");
     resume(Suspension::display,clock());pump(.3,{});
     need(!host.stats().visible&&host.stats().frames==after.frames,"The HUD concealed inside its opening presents nothing afterwards");
     openHUD();closeHUD();}
    // A Calendar owner a failure disabled (a synthetic one here) cannot
    // re-arm its midnight wake: the host wakes for that midnight once. The
    // registry never enables a failed owner again, so this stays the last
    // scenario before the Quit (run_idle_trace.cmake passes --calendar).
    need(calendarModuleOwner&&registry.contains(*calendarModuleOwner),"The idle trace runs the Calendar owner");
    {const bool isolating=registry.isolating();registry.setIsolation(true);
     (void)registry.guard(*calendarModuleOwner,[]{throw std::runtime_error("Synthetic Calendar failure");},"idle trace");registry.setIsolation(isolating);
     need(!registry.guard(*calendarModuleOwner,[]{},"idle trace"),"The synthetic failure disables the Calendar owner");
     const auto wakesBefore=host.stats().externalWakes;calendarNextWake=now();scheduleDeadline();pump(1,{});
     const auto wakes=host.stats().externalWakes-wakesBefore;
     std::cout<<"Idle trace disabled Calendar midnight: "<<wakes<<" deadline wakes\n";
     need(!calendarNextWake&&wakes<=20,"A disabled Calendar owner's midnight does not spin the host");}
    // The bottom-left Quit button answered on the confirm bar under Reduce
    // Motion (--idle-trace-quit-button): the bar accepts at once and the run
    // ends inside the key press, without a frame.
    if(args.idleTraceQuit==1){
        reduceMotion(true);openHUD();pump(.5,{});
        need(designOverlay&&!quitButtons.empty(),"The traced HUD has its Quit button and the confirm bar");
        const auto framesBefore=host.stats().frames;
        const auto activation=session->activate(*quitButtons.begin(),clock());need(activation&&activation->action==quitAction,"The Quit button is a source button");
        activate(*activation);need(quitPromptOpen&&designOverlay->context().overlay().capturesInput()&&lifecycle.phase()==P::open&&!quitRequested,"The Quit button asks on the confirm bar");
        need(onKey({KeyKind::down,VK_RETURN}),"The confirm bar takes Return");
        const auto after=host.stats();
        need(stopping&&quitRequested&&lifecycle.phase()==P::closed&&!after.visible&&!after.topmost&&after.frames==framesBefore,
             "Quit on the confirm bar under Reduce Motion closes the HUD and stops without a frame");
        shutdownVisible();
        return 0;
    }
    // A lock during an accepted Quit's close (--idle-trace-quit-locked):
    // suspend's forced close hides the HUD and the quit still runs, as on
    // the Mac (forceCloseSystemOverlay, then onQuitAfterSystemClose).
    if(args.idleTraceQuit==2){
        reduceMotion(false);openHUD();
        perform(lifecycle.requestQuit(),clock());need(quitRequested&&lifecycle.phase()==P::closing&&closing&&!stopping,"The accepted Quit's close plays");
        suspend(Suspension::session,clock());
        need(stopping&&lifecycle.phase()==P::closed&&!host.stats().visible&&!host.stats().topmost,"A lock during an accepted Quit's close hides the HUD and quits");
        // OPEN-6: a quit inside the close conceals first (forceConceal's
        // overlayConcealed broadcast), so what the close kept drawing (the
        // shown canvases, a departing screen, menus leaving with their
        // module, Now Playing's presentation) has ended before the quit, and
        // no owner takes input.
        {bool still=false;registry.forEach([&](ModuleOwner&o){still=still||o.capturesPointer()||o.pointerLocked()||o.capturesKeys()||o.capturesWheel();},"quit check");
         need(concealedBroadcast&&!closing&&!still,"A quit inside the close conceals every owner first and leaves none taking input");}
        shutdownVisible();
        return 0;
    }
    // The tray's Quit (its menu item over the open HUD) under Reduce Motion
    // ends the run without a frame, and the menu hands no foreground back.
    reduceMotion(true);openHUD();
    {const auto framesBefore=host.stats().frames;trayAction(gpu::TrayAction::quit,false,clock());
     need(stopping&&lifecycle.phase()==P::closed&&!host.stats().visible&&host.stats().frames==framesBefore&&!trayReturnsFocus(false),"Quit under Reduce Motion closes the HUD and stops without a frame");
     const auto request="close-"+std::to_string(memoryTrace->closes);
     need(row(request)&&row("quit-1")&&*row(request)<*row("quit-1")&&tracedIs(request,"lifecycle","closing")&&tracedTrue(request,"terminating"),
          "The memory trace records Quit's close request, then the quit");}
    std::cout<<"Idle trace peak deadline wakes in a second: "<<spins.peak()<<"\n";
    shutdownVisible();
    return 0;
}

// watch_session_preview --animation-trace: the production owner with the
// module coverage inputs, hidden, on the REAL clock through the production
// frame scheduling (as --idle-trace: offscreen hardware renderer, finite
// motion on a simulated display, the laptop's 165 Hz by default). Every frame of
// the openings and closings is recorded: its interval, the main thread's busy
// time (thread cycles), present()'s stages and owners, and what it uploaded,
// rasterized or rendered. Openings: the session's first (after the launch
// prewarm), four warm reopenings, one after the closed HUD's graphics were
// released (the grace, --idle-trace-grace) and one after that; with
// --animation-trace-modules also two reopenings on each of the listed modules.
// Numbers and owner/module names only.
int Application::Impl::runAnimationTrace(){
    if(args.animationTrace.empty())throw std::logic_error("Animation trace requires its output");
    const auto clock=[&]{const double t=hostTime(OverlayHost::clockNow());hiddenClock=std::max(hiddenClock,t);return t;};
    diagnosticFinished=true;probe.enabled=true;
    // Main-thread busy time: thread cycles, calibrated against the QPC clock.
    const auto cycles=[]{ULONG64 c{};QueryThreadCycleTime(GetCurrentThread(),&c);return double(c);};
    double cyclesPerMS{};{const double s=OverlayHost::clockNow();const double c0=cycles();while(OverlayHost::clockNow()-s<.05){}cyclesPerMS=(cycles()-c0)/((OverlayHost::clockNow()-s)*1000);}
    const auto pageFaults=[]{PROCESS_MEMORY_COUNTERS m{};m.cb=sizeof m;return GetProcessMemoryInfo(GetCurrentProcess(),&m,sizeof m)?std::int64_t(m.PageFaultCount):std::int64_t{};};
    const auto snapshot=[&]{return Snapshot{renderer.stats(),renderer.sourceGraphicsStats(),rasterizer.stats(),session->frameStats(),session->stats()};};
    // RC 139's design density, alongside: measured on every frame's live
    // centre plane from the launch prewarm's first-pose measurement (the
    // hysteresis path RC 139 took). The settled HUD must hold exactly it.
    std::optional<double> rc139Density;
    const auto density=[&]{return designOverlay?designOverlay->context().boxScale():0.;};
    WakeSpinCheck spins;
    const auto pump=[&](double duration,const std::function<bool()>&until,const std::function<void()>&onFrame,
                        HANDLE inputClock=nullptr){
        const double end=OverlayHost::clockNow()+duration;
        for(;;){const double left=end-OverlayHost::clockNow();if(left<=0||(until&&until()))return;
            const auto frames=host.stats().frames;
            need(host.pumpOnce(static_cast<std::uint32_t>(std::ceil(left*1000)),inputClock),"The traced host stopped");
            spins.sample(host.stats(),OverlayHost::clockNow());
            if(host.stats().frames==frames)continue;
            if(rc139Density&&chromePlan&&chromePlan->projection().center&&session->phase()!=core::VisibilityPhase::concealed)
                rc139Density=tools::designDensity(core::source::designBoxWorld(*chromePlan->projection().center),metrics.scale,*rc139Density);
            if(onFrame)onFrame();}
    };
    // Production selects Map at construction and applies the preference
    // record; the launch prewarm and the post-launch work finish first.
    double t=clock();
    if(notes&&notes->selected()!=core::Module::map)notes->select(core::Module::map,t);
    // With --animation-trace-dpi, the launch order of production: runVisible
    // derives the density before the preference record exists, then the
    // record applies a non-default HUD scale and offset.
    double launchStartDefault{},launchStart{},firstRawDefault{},firstRaw{};
    const auto firstPoseRaw=[&]{const auto c=chromePlan->clipCenter({0,0,metrics.width,metrics.height},settings.hudOffset,settings.hudScale,contentScale,false,0);
        return c?core::source::planeScale(core::source::designBoxWorld(*c),{modules::design::metric::boxWidth/2,modules::design::metric::boxHeight/2})*metrics.scale:0.;};
    if(args.animationTraceDpi){holdDesignDensity();
        if(chromePlan&&metrics.width>0)if(const auto first=chromePlan->clipCenter({0,0,metrics.width,metrics.height},settings.hudOffset,settings.hudScale,contentScale,false,0))
            launchStartDefault=tools::designDensity(core::source::designBoxWorld(*first),metrics.scale,2);
        firstRawDefault=firstPoseRaw();
        configuration.set("hudScale",1.8);configuration.set("hudOffsetX",.1);configuration.set("hudOffsetY",-.08);}
    configuration.set("ambientAnimation",true);if(args.animationTraceLaunchOpen==2)configuration.set("reduceMotion",true);configurationPending=true;applyConfiguration(t);
    // --animation-trace-launch open|open-reduced: the HUD opens at launch, before
    // any prewarm (first run, --settings, a device-loss reopen).
    if(!args.animationTraceLaunchOpen)prewarm();
    if(utility){utility->waitIdle();if(longWork)longWork->waitIdle();utilityCompleted();}
    launchStart=designDensityStart.value_or(0.);if(args.animationTraceDpi)firstRaw=firstPoseRaw();
    // RC 139's launch prewarm measured the held first pose from 2 (the overlay's
    // initial density); without a prewarm its first opening measured live from 2.
    if(args.animationTraceLaunchOpen)rc139Density=2.;
    else if(chromePlan&&chromePlan->projection().center)rc139Density=tools::designDensity(core::source::designBoxWorld(*chromePlan->projection().center),metrics.scale,2);
    need(!args.animationTraceDpi||args.animationTraceLaunchOpen||launchStart==rc139Density.value_or(-1),"The launch start is the prewarm's first-pose measurement under the applied preference record");
    double replayMS{};{const auto begin=Clock::now();(void)replayDesignDensity(2,false);replayMS=milliseconds(begin);}
    // clipCenter resolves only the centre's ancestry with only its curves: it
    // equals the full pose (WatchAnimation::pose) through the full layout.
    if(chromePlan&&animation&&camera&&chromeBindings&&metrics.width>0){
        const core::Rect viewport{0,0,metrics.width,metrics.height};const auto pixels=chromePlan->restingPointsPerUnit(viewport);need(pixels.has_value(),"The resting centre is measurable");
        const double unit=source::desktopBaseDesignScale(viewport)*contentScale / *pixels;const source::SourceLayout layout(animation->scene());const auto centre=layout.nodeIndex(chromeBindings->centerNodeID);need(centre.has_value(),"The centre node exists");
        const auto frame=camera->desktopFrame({viewport.width,viewport.height},camera->rootRotation(),settings.hudOffset,settings.hudScale);
        for(const bool exit:{false,true})for(unsigned k=0;k<=12;++k){const double at=(exit?chromePlan->exitSeconds():chromePlan->entranceSeconds())*k/12;
            const auto pose=exit?animation->pose(animation->entrance().lastKeyTime,{},at,frame.layout.canvasSize):animation->pose(at,{},{},frame.layout.canvasSize);
            const auto world=frame.worldRoot*layout.resolve({},pose.transforms)[*centre].worldMatrix;std::array<core::Point,4> quad{};bool projected=true;
            const std::array<source::Vec3,4> local{source::Vec3{-500*unit,320*unit,0},source::Vec3{500*unit,320*unit,0},source::Vec3{500*unit,-320*unit,0},source::Vec3{-500*unit,-320*unit,0}};
            for(unsigned n=0;n<4;++n){const auto p=source::projectNativePoint(local[n],world,frame.projection*frame.view,viewport);if(!p){projected=false;break;}quad[n]=*p;}
            const auto fast=chromePlan->clipCenter(viewport,settings.hudOffset,settings.hudScale,contentScale,exit,at);need(projected==fast.has_value(),"clipCenter projects as the full layout does");
            if(fast){const auto full=source::nativeProjectiveTextTransform(quad,{1000,640});for(unsigned n=0;n<16;++n)need(std::abs(full.values[n]-fast->values[n])<=1e-9*std::max(1.,std::abs(full.values[n])),"clipCenter equals the full pose and layout");}}}
    pump(2,{},{});
    // Count late frames against the scheduled cadence. Keep the raw
    // display refresh count separately so older traces remain comparable.
    const double refreshMS=1000./args.idleTraceRefreshRate;
    DisplayPacing pacing; pacing.setRefreshPeriod(refreshMS/1000.);
    FrameWakePlan plan; core::FrameDemand openingDemand;
    openingDemand.phase=core::VisibilityPhase::opening;
    openingDemand.presented=openingDemand.onScreen=true;
    openingDemand.lowPower=settings.lowPower;
    plan.refresh(openingDemand,true);
    const double period=1000.*pacing.interval(plan).value();
    constexpr std::array stageIds{LiveProbe::prepare,LiveProbe::backdrop,LiveProbe::sourcePose,LiveProbe::materials,LiveProbe::nativeLabels,LiveProbe::notesPose,LiveProbe::publication,LiveProbe::draw,LiveProbe::message};
    constexpr std::array stageNames{"prepare","backdrop","sourcePose","materials","nativeLabels","notesPose","publication","draw","message"};
    const auto quantile=[](std::vector<double> v,double p){if(v.empty())return 0.;std::sort(v.begin(),v.end());return v[std::min(v.size()-1,static_cast<std::size_t>(std::ceil(p*double(v.size()))-1))];};
    const auto opened=[&]{return lifecycle.phase()==core::SystemOverlayPhase::open;};
    const auto closed=[&]{return lifecycle.phase()==core::SystemOverlayPhase::closed&&session->phase()==core::VisibilityPhase::concealed;};
    Json::Array segments;
    // One opening or closing as the summon hotkey asks for it, recorded until
    // it completes (and `tail` seconds more, outside the statistics).
    const auto segment=[&](const std::string&name,bool opening,double tail){
        auto priorMaterials=materialPresentation->stats();
        auto previous=snapshot();const auto first=previous;auto timings=probe.timings;auto owners=probe.owners;std::size_t ownerCount=probe.ownerCount;
        const double densityBefore=density();std::int64_t densitySteps{};double densityAt=densityBefore;
        // Between the summon and the first frame: plane resolutions, rasterizations.
        const auto resolvesBefore=designDensityResolves;const double resolveMSBefore=designDensityResolveMilliseconds;std::int64_t firstResolves=-1,firstRasterizations=-1;
        const double start=OverlayHost::clockNow();double at=start,busyAt=cycles();std::int64_t faultsAt=pageFaults();
        perform(lifecycle.toggle(),clock());if(opening)host.show(false);host.setFrameDemand(demand(clock()));host.invalidate();
        const double requestMS=(OverlayHost::clockNow()-start)*1000;
        densityAt=density(); // a summon's display placement may derive it before the first frame, not after
        double doneAt=-1;Json::Array rows;std::vector<double>intervals,busy,present;
        const auto finished=[&]{return opening?opened():closed();};
        pump(10,[&]{return doneAt>=0&&OverlayHost::clockNow()-doneAt>=tail;},[&]{
            const double now=OverlayHost::clockNow();const double c=cycles();const auto f=pageFaults();const auto next=snapshot();
            Json::Object stages;for(std::size_t n=0;n<stageIds.size();++n){const double ms=probe.timings[stageIds[n]].total-timings[stageIds[n]].total;if(ms>=.05)stages[stageNames[n]]=ms;}
            std::vector<std::pair<double,std::string>> spent;
            for(std::size_t n=0;n<probe.ownerCount;++n){const auto&o=probe.owners[n];double ms=o.update.total+o.upload.total;if(n<ownerCount)ms-=owners[n].update.total+owners[n].upload.total;if(ms>=.1)spent.emplace_back(ms,std::string(o.name));}
            std::sort(spent.begin(),spent.end(),std::greater<>());Json::Object byOwner;for(std::size_t n=0;n<spent.size()&&n<6;++n)byOwner[spent[n].second]=spent[n].first;
            const double interval=(now-at)*1000,cpu=(c-busyAt)/cyclesPerMS,presentMS=probe.timings[LiveProbe::frame].total-timings[LiveProbe::frame].total;
            const bool after=doneAt>=0;
            if(!after){intervals.push_back(interval);busy.push_back(cpu);present.push_back(presentMS);}
            const auto&a=previous;const auto&b=next;
            if(firstResolves<0){firstResolves=std::int64_t(designDensityResolves-resolvesBefore);firstRasterizations=std::int64_t(b.raster.rasterizations-first.raster.rasterizations);}
            const auto currentMaterials=materialPresentation->stats();
            rows.push_back(Json::Object{{"atMS",(now-start)*1000},{"intervalMS",interval},{"busyMS",cpu},{"presentMS",presentMS},{"afterDone",after},{"stages",std::move(stages)},{"owners",std::move(byOwner)},
                {"materialRebuilds",std::int64_t(currentMaterials.structuralCommits-priorMaterials.structuralCommits)},
                {"geometryChanges",std::int64_t(currentMaterials.geometryUpdates-priorMaterials.geometryUpdates)},
                {"sourceUploadMS",1000*(b.graphics.uploadSeconds-a.graphics.uploadSeconds)},
                {"sourceMeshes",std::int64_t(b.graphics.geometryUploads-a.graphics.geometryUploads)},
                {"sourceUniforms",std::int64_t(b.graphics.uniformUploads-a.graphics.uniformUploads)},
                {"textureUploads",std::int64_t(b.renderer.textureUploads-a.renderer.textureUploads)},{"textureUploadMS",(b.renderer.textureUploadSeconds-a.renderer.textureUploadSeconds)*1000},
                {"meshUploads",std::int64_t(b.renderer.meshUploads-a.renderer.meshUploads)},{"nativeGroupRenders",std::int64_t(b.renderer.nativeGroupRenders-a.renderer.nativeGroupRenders)},
                {"groupTargetAllocations",std::int64_t(b.renderer.nativeGroupTargetAllocations-a.renderer.nativeGroupTargetAllocations)},{"groupBytes",std::int64_t(b.renderer.nativeGroupBytes)},
                {"drawListMS",(b.renderer.drawListSeconds-a.renderer.drawListSeconds)*1000},{"parkedRestores",std::int64_t(b.renderer.parkedRestores-a.renderer.parkedRestores)},
                {"rasterizations",std::int64_t(b.raster.rasterizations-a.raster.rasterizations)},{"textLayouts",std::int64_t(b.raster.textLayoutsCreated-a.raster.textLayoutsCreated)},
                {"layoutBuilds",std::int64_t(b.frame.layoutBuilds-a.frame.layoutBuilds)},{"localImageBuilds",std::int64_t(b.frame.localImageBuilds-a.frame.localImageBuilds)},
                {"sourcePoses",std::int64_t(b.session.fullPoses-a.session.fullPoses)},{"pageFaults",f-faultsAt},
                {"designDensity",designOverlay?designOverlay->context().boxScale():0.}});
            // (The concealment may derive the next opening's density: nothing shows then.)
            if(session->phase()!=core::VisibilityPhase::concealed){densitySteps+=density()!=densityAt;densityAt=density();}
            at=now;busyAt=c;faultsAt=f;priorMaterials=currentMaterials;previous=next;timings=probe.timings;owners=probe.owners;ownerCount=probe.ownerCount;
            if(finished()&&doneAt<0)doneAt=now;
        });
        if(!opening)pump(.05,{},{}); // the concealment's own work after the last frame
        need(finished(),opening?"The traced HUD opened":"The traced HUD closed");
        // The design density never steps while the HUD opens or closes, and
        // the settled HUD holds exactly the density RC 139 settled at.
        need(densitySteps==0,"The design density holds through the opening or closing");
        if(opening&&rc139Density)need(density()==*rc139Density,"The settled design density is RC 139's");
        double dropped=0;std::int64_t late{};for(const double i:intervals){dropped+=std::max(0.,std::round(i/refreshMS)-1);late+=i>1.5*period;}
        const auto last=snapshot();
        std::cout<<"Animation trace "<<name<<": "<<intervals.size()<<" frames, first "<<(intervals.empty()?0.:intervals.front())<<" ms, p95 "<<quantile(intervals,.95)<<" ms, max "<<quantile(intervals,1)<<" ms, late "<<late<<"\n";
        segments.push_back(Json::Object{{"segment",name},{"requestMS",requestMS},{"frames",std::int64_t(intervals.size())},{"durationMS",(doneAt>0?doneAt-start:0)*1000},
            {"firstFrameMS",intervals.empty()?0.:intervals.front()},{"intervalP50",quantile(intervals,.5)},{"intervalP95",quantile(intervals,.95)},{"intervalP99",quantile(intervals,.99)},{"intervalMax",quantile(intervals,1)},
            {"busyP50",quantile(busy,.5)},{"busyP95",quantile(busy,.95)},{"busyMax",quantile(busy,1)},{"presentP95",quantile(present,.95)},
            {"lateFrames",late},{"droppedRefreshes",dropped},
            {"textureUploads",std::int64_t(last.renderer.textureUploads-first.renderer.textureUploads)},{"rasterizations",std::int64_t(last.raster.rasterizations-first.raster.rasterizations)},
            {"deviceResumes",std::int64_t(last.renderer.deviceResumes-first.renderer.deviceResumes)},
            {"deviceCreateMS",1000*(last.renderer.deviceCreateSeconds-first.renderer.deviceCreateSeconds)},
            {"pipelineCreateMS",1000*(last.renderer.pipelineCreateSeconds-first.renderer.pipelineCreateSeconds)},
            {"resourceRestoreMS",1000*(last.renderer.resourceRestoreSeconds-first.renderer.resourceRestoreSeconds)},
            {"sourceRestoreMS",1000*(last.renderer.sourceRestoreSeconds-first.renderer.sourceRestoreSeconds)},
            {"deviceResumeMS",1000*(last.renderer.deviceResumeSeconds-first.renderer.deviceResumeSeconds)},
            {"densityBefore",densityBefore},{"density",density()},{"rc139Density",rc139Density.value_or(0.)},{"densitySteps",densitySteps},
            {"planeResolvesToFirstFrame",firstResolves},{"rasterizationsToFirstFrame",firstRasterizations},{"planeResolveMilliseconds",designDensityResolveMilliseconds-resolveMSBefore},{"rows",std::move(rows)}});
    };
    const auto cycle=[&](const std::string&name){segment(name+"-open",true,.25);pump(1,{},{});segment(name+"-close",false,0);};
    if(args.animationTraceLaunchOpen){
        need(!designDensityStart,"An opening before any prewarm starts from 2 (no first-pose start is latched)");
        // With --animation-trace-dpi the launch opening lands on another display (the
        // summon's placement), so a start measured on the creation display would show.
        if(args.animationTraceDpi)placementForTest=[&]{host.setTestDpi(args.animationTraceDpi>=144?96:192);};
        try{segment("launch-open",true,.25);}catch(...){placementForTest={};throw;}placementForTest={};
        // (Reduce Motion goes off while open so the closing animates in this hidden run.)
        if(args.animationTraceLaunchOpen==2){configuration.set("reduceMotion",false);configurationPending=true;applyConfiguration(clock());}
        pump(1,{},{});segment("launch-close",false,0);pump(1.5,{},{});
        if(args.animationTraceDpi){host.setTestDpi(args.animationTraceDpi);pump(.5,{},{});}}
    cycle("first");
    for(unsigned n=0;n<4;++n){pump(1.5,{},{});cycle("warm-"+std::to_string(n));}
    // A close that cuts the deploy short: the retract starts where RC 139's
    // measurement had stepped to, and the next opening settles at its density.
    std::optional<double> cutRecorded,cutLive;std::int64_t cutSteps{};
    if(args.animationTraceDpi){pump(1.5,{},{});
        double cutAt=density();
        const auto step=[&]{if(session->phase()!=core::VisibilityPhase::concealed){cutSteps+=density()!=cutAt;cutAt=density();}};
        perform(lifecycle.toggle(),clock());host.show(false);host.setFrameDemand(demand(clock()));host.invalidate();cutAt=density();pump(.3,{},step);
        need(lifecycle.phase()==core::SystemOverlayPhase::opening,"The traced deploy is still running");
        perform(lifecycle.close(true),clock());step();
        // close() records where RC 139's live measurement had stepped to (the retract starts there).
        need(designDensityAtClose.has_value(),"The cut close records the deploy's density");cutRecorded=designDensityAtClose;cutLive=rc139Density;
        std::cout<<"Animation trace cut: recorded "<<*cutRecorded<<", RC 139 live "<<cutLive.value_or(0)<<"\n";
        need(!cutLive||*cutRecorded==*cutLive,"The cut close records RC 139's live density");
        host.setFrameDemand(demand(clock()));host.invalidate();pump(10,closed,step);need(closed(),"The cut deploy closed");
        need(cutSteps==0,"The design density holds through the cut deploy and its retract");
        pump(1.5,{},{});cycle("after-cut");}
    pump(closedGraphicsGrace()+1.5,{},{});need(renderer.deviceSuspended(),"The closed HUD's graphics are released after the grace");
    cycle("released");pump(1.5,{},{});cycle("after-released");
    // The display's DPI changes while the HUD is closed (a move to another
    // display): the next openings deploy at the new settled density, no step.
    if(args.animationTraceDpi){pump(1,{},{});const unsigned other=args.animationTraceDpi>=144?96:192;const double before=density();host.setTestDpi(other);pump(.5,{},{});
        std::cout<<"Animation trace: DPI "<<args.animationTraceDpi<<" -> "<<other<<" while closed, density "<<before<<" -> "<<density()<<"\n";
        cycle("dpi-changed-0");pump(1.5,{},{});cycle("dpi-changed-1");
        // The summon places the HUD on another display (its DPI changes inside
        // openPresentation, as targetDisplay's SetWindowPos would): back to a
        // display whose planes are cached, the summon resolves none.
        const auto placed=[&](const char*name,unsigned dpi){pump(1.5,{},{});placementForTest=[&,dpi]{host.setTestDpi(dpi);};
            try{cycle(name);}catch(...){placementForTest={};throw;}placementForTest={};
            // The opening is the second-to-last segment (its closing follows).
            const auto&opening=segments[segments.size()-2];std::cout<<"Animation trace "<<name<<": "<<opening["planeResolvesToFirstFrame"].integer()<<" plane resolutions, "
                <<opening["rasterizationsToFirstFrame"].integer()<<" rasterizations, request "<<opening["requestMS"].number()<<" ms, first frame "<<opening["firstFrameMS"].number()<<" ms\n";
            return opening["planeResolvesToFirstFrame"].integer();};
        need(placed("placed-cached",args.animationTraceDpi)==0,"A summon onto a cached display resolves no density planes");
        // A display never seen: its planes are resolved once on the summon (the cost is reported).
        (void)placed("placed-new",120);
        // Settings changed while closed, applied by the opening's first frame
        // (a forced close during "Keep this UI scale?"): the HUD scale and
        // offset, then Reduce Motion turned on (that opening collapses; Reduce
        // Motion goes off again while open so the closing animates).
        pump(1,{},{});configuration.set("hudScale",1.);configuration.set("hudOffsetX",0.);configuration.set("hudOffsetY",0.);configurationPending=true;cycle("rescaled-while-closed");
        pump(1,{},{});configuration.set("reduceMotion",true);configurationPending=true;segment("reduced-while-closed-open",true,.25);
        configuration.set("reduceMotion",false);configurationPending=true;applyConfiguration(clock());pump(1,{},{});segment("reduced-while-closed-close",false,0);
        // Reduce Motion (no deploy or retract plays): the held density is one step
        // on the deployed plane (DesktopChromeProjectionPlan::clipCenter at the
        // entrance's end), where RC 139's first visible frame stepped on the
        // live settled plane. Both agree from every start on both displays.
        for(const unsigned dpi:{args.animationTraceDpi,120u}){pump(1,{},{});host.setTestDpi(dpi);pump(.5,{},{});
            segment("reduce-check-"+std::to_string(dpi)+"-open",true,.25);
            const auto settled=chromePlan->clipCenter({0,0,metrics.width,metrics.height},settings.hudOffset,settings.hudScale,contentScale,false,chromePlan->entranceSeconds());
            need(settled&&chromePlan->projection().center,"Both settled planes exist");
            for(const double start:{1.,1.5,2.,2.5,3.})need(tools::designDensity(core::source::designBoxWorld(*settled),metrics.scale,start)==
                tools::designDensity(core::source::designBoxWorld(*chromePlan->projection().center),metrics.scale,start),"Reduce Motion's settled step is RC 139's");
            pump(1,{},{});segment("reduce-check-"+std::to_string(dpi)+"-close",false,0);}}
    // Optional paced input in the complete offscreen shell, including
    // chrome, module routing, publication and the production frame clock.
    Json::Array mapWindows;
    if(GetEnvironmentVariableW(L"EHUD_TRACE_MAP_MOTION",nullptr,0)){
        need(operation&&oem&&oemData,"Map timing needs both offline fixtures");
        std::unique_ptr<void,decltype(&CloseHandle)> wheelClock(
            CreateWaitableTimerExW(nullptr,nullptr,CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,TIMER_MODIFY_STATE|SYNCHRONIZE),CloseHandle);
        need(bool(wheelClock),"Create high-resolution map input clock");
        segment("motion-open",true,.25);
        const std::array<std::uint32_t,1> self{GetCurrentProcessId()};
        const auto gpuReading=[&]{
            return std::async(std::launch::async,[&]{return gpu::readWindowsActivityGPU(self);}).get();
        };
        const auto window=[&](std::string name,modules::design::Canvas* canvas){
            constexpr auto centre=modules::MapCanvas::mapCenter;
            const auto gpuBefore=gpuReading();
            const auto before=snapshot();
            const auto cpu=processUsage().cpuSeconds;
            const auto start=OverlayHost::clockNow();
            double previous=start;
            std::vector<double> intervals;
            if(canvas){
                need(canvas->isActive()&&!canvas->inputLocked(),"Gesture requires a settled active canvas");
                constexpr unsigned frames=90;
                const auto viewport=gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*
                    core::Matrix4::scale(metrics.scale,metrics.scale);
                const auto box=core::source::designBoxWorld(*chromePlan->projection().center);
                const auto point=core::Projection::viewport(viewport*box,metrics.pixelWidth,metrics.pixelHeight).project(centre);
                need(point.has_value(),"Map centre must project into the HUD");
                const auto recordFrame=[&]{
                    const auto at=OverlayHost::clockNow();
                    intervals.push_back(1000*(at-previous));
                    previous=at;
                };
                // Pace four wheel samples per tick independently of rendering.
                // A slow draw must not slow the input stream or hide missed frames.
                for(unsigned n=0;n<frames;++n){
                    clock();
                    const double steps=(n<frames/2?1.:-1.)/48;
                    for(int j=0;j<4;++j)
                        need(onWheel({point->x/metrics.scale,point->y/metrics.scale,steps,false,0,1}),"Map wheel input rejected");
                    const double until=start+(n+1)*period/1000.;
                    const double left=until-OverlayHost::clockNow();
                    if(left<=0)continue;
                    LARGE_INTEGER due{};
                    due.QuadPart=-static_cast<LONGLONG>(std::ceil(left*1e7));
                    need(SetWaitableTimer(wheelClock.get(),&due,0,nullptr,nullptr,FALSE)!=FALSE,"Schedule map input");
                    pump(until-OverlayHost::clockNow(),{},recordFrame,wheelClock.get());
                }
                need(!intervals.empty(),"No presentation during map gesture");
            } else pump(2,{},{});
            const double elapsed=OverlayHost::clockNow()-start;
            const double cpuTime=processUsage().cpuSeconds-cpu;
            const auto next=snapshot();
            const auto gpuAfter=gpuReading();
            std::optional<double> percent;
            if(gpuBefore&&gpuAfter) percent=modules::activityGPUPercent(*gpuAfter,*gpuBefore,self);
            Json::Object row{{"window",name},{"seconds",elapsed},{"cpuPercentOfOneCore",100*cpuTime/elapsed},
                {"gpuPercent",percent?Json(*percent):Json{}},{"rasters",std::int64_t(next.raster.rasterizations-before.raster.rasterizations)},
                {"uploads",std::int64_t(next.renderer.textureUploads-before.renderer.textureUploads)},
                {"draws",std::int64_t(next.renderer.drawCalls-before.renderer.drawCalls)}};
            if(canvas){
                row["frames"]=int(intervals.size());
                row["p95MS"]=quantile(intervals,.95);
                row["maxMS"]=quantile(intervals,1);
                row["over25"]=int(std::count_if(intervals.begin(),intervals.end(),[](double v){return v>25;}));
            }
            mapWindows.emplace_back(std::move(row));
        };
        for(const auto m:{core::Module::map,core::Module::oem}){
            if(notes->selected()!=m){perform(lifecycle.selectModule(m),clock());refresh(clock());}
            pump(4.5,{},{});
            const bool terra=m==core::Module::map;
            modules::design::Canvas* page=terra?static_cast<modules::design::Canvas*>(operation):oem;
            if(!terra){
                need(oem->performAccessibilityAction("oem.mapView:1",clock()),"Open the offline 2D map");
                refresh(clock());pump(2,{},{});
            }
            const auto& images=terra?*operationImages:oemData->images();
            const auto published=images.stats().publications;
            window(terra?"Operation zoom":"OEM 2D zoom",page);
            const auto updates=images.stats().publications-published;
            mapWindows.back()["publications"]=std::int64_t(updates);
            std::cout<<core::moduleIdentifier(m)<<" paced map publications "<<updates<<std::endl;
            need(updates>0,"Paced gesture never updated the map");
            pump(1,{},{});window(terra?"Operation idle":"OEM idle",nullptr);
        }
        segment("motion-close",false,0);
        pump(1,{},{});window("closed",nullptr);
        gpu::releaseWindowsActivityGPU();
    }
    // Each module: opened on Map, switched to it, closed, then two traced reopenings on it.
    if(args.animationTraceModules)for(const auto module:{core::Module::clipboard,core::Module::eventLog,core::Module::notes,core::Module::volume,core::Module::workMode,core::Module::system,
            core::Module::archive,core::Module::calendar,core::Module::activityMonitor,core::Module::storage,core::Module::fileShelf,core::Module::power,core::Module::profile,core::Module::nowPlaying}){
        const std::string id(core::moduleIdentifier(module));
        const auto toggle=[&](const std::function<bool()>&until){perform(lifecycle.toggle(),clock());host.show(false);host.setFrameDemand(demand(clock()));host.invalidate();pump(10,until,{});};
        pump(1,{},{});toggle(opened);
        perform(lifecycle.selectModule(module),clock());host.setFrameDemand(demand(clock()));host.invalidate();pump(1.5,{},{});
        const bool selected=notes&&notes->selected()==module;
        toggle(closed);need(closed(),"The traced HUD closed");
        if(!selected){std::cout<<"Animation trace: "<<id<<" not selectable\n";continue;}
        for(unsigned n=0;n<2;++n){pump(1.5,{},{});cycle("module-"+id+"-"+std::to_string(n));}
    }
    const Json report=Json::Object{{"schema",1},
        {"scope","EndfieldHUD hidden animation trace: every frame of the openings and closings on the real clock through the production frame scheduling; numbers, owner and module names only"},
        {"mapWindows",std::move(mapWindows)},{"device",renderer.deviceInfo().name},{"refreshHz",args.idleTraceRefreshRate},{"motionHz",1000./period},{"closedGraphicsGraceSeconds",closedGraphicsGrace()},{"cyclesPerMillisecond",cyclesPerMS},
        {"logicalWidth",metrics.width},{"logicalHeight",metrics.height},{"dpiScale",metrics.scale},{"contentScale",contentScale},{"densityReplayMilliseconds",replayMS},{"launchStartUnderDefaults",launchStartDefault},{"launchStart",launchStart},{"cutRecorded",cutRecorded.value_or(0.)},{"cutLive",cutLive.value_or(0.)},{"cutSteps",cutSteps},{"firstPoseRawUnderDefaults",firstRawDefault},{"firstPoseRaw",firstRaw},{"densityPlaneResolves",std::int64_t(designDensityResolves)},{"densityPlaneResolveMilliseconds",designDensityResolveMilliseconds},{"segments",std::move(segments)}};
    const std::size_t bound=32*1024*1024;ehud::data::detail::replaceFile(args.animationTrace,std::nullopt,report.encode(bound),bound);
    std::cout<<"Wrote hidden animation trace\n"<<"Animation trace peak deadline wakes in a second: "<<spins.peak()<<"\n";
    shutdownVisible();
    return 0;
}

// The top layer (SystemHUDView topPlane, Mac b58f2e0) as last composed:
// every entry is drawn, after every floating entry (the pinned notes) and
// every HUD element, and before every area's modal card.
bool Application::Impl::composedOnTopLayer(std::span<const gpu::LayerCompositionEntry> entries){
    const auto at=[&](const gpu::LayerCompositionEntry&e)->std::optional<std::size_t>{
        for(std::size_t n=0;n<ordered.size();++n)if(ordered[n].scene==e.scene)return n;
        return std::nullopt;};
    if(entries.empty())return false;
    std::size_t first=ordered.size(),last=0;
    for(const auto&e:entries){const auto n=at(e);if(!n)return false;first=std::min(first,*n);last=std::max(last,*n);}
    bool inOrder=true;
    registry.forEach([&](ModuleOwner&o){
        for(const auto&e:o.floatingEntries())if(const auto n=at(e);n&&*n>=first)inOrder=false;
        for(const auto&e:o.elementEntries())if(const auto n=at(e);n&&*n>=first)inOrder=false;
        if(&o!=designOverlay.get()&&&o!=facilityOwner)for(const auto&e:o.modalEntries())if(const auto n=at(e);n&&*n<=last)inOrder=false;
    },"verify");
    return inOrder;
}

int Application::Impl::runHiddenVerification(){
    if(args.mode!=ApplicationMode::hiddenBenchmark)throw std::logic_error("Hidden verification requires the hidden benchmark mode");
    // Suites measured on a hardware GPU (--hardware-gpu-only) skip themselves
    // on a software adapter: the Basic Render Driver D3D falls back to when
    // the machine has no GPU driver (a hosted CI runner), or --warp. Their
    // real-clock bounds and frame budgets cannot hold there. The adapter is
    // named either way, so a log shows what the suite ran on.
    if(args.hardwareGpuOnly){
        const auto device=renderer.deviceInfo();
        std::cout<<"Render adapter: "<<device.name<<std::hex<<std::uppercase<<" (vendor 0x"<<device.vendorID<<", device 0x"<<device.deviceID<<")"<<std::dec<<std::nouppercase<<std::endl;
        if(device.software){std::cout<<"Hardware GPU suite skipped: the render adapter is "<<device.name<<" (software)"<<std::endl;hardwareGpuSkipped=true;return 0;}}
    if(!args.idleTrace.empty())return runIdleTrace();
    if(!args.animationTrace.empty())return runAnimationTrace();
    if(!args.startupTrace.empty())return runStartupTrace();
    if(!args.contentionTrace.empty())return runContentionTrace();
    if(!args.memoryTrace.empty())return runMemoryTrace();
    const auto start=args.benchmarkEpoch;const auto deviceInfo=renderer.deviceInfo();unsigned lifecycleChecks{};
        auto snapshot=[&]{return Snapshot{renderer.stats(),renderer.sourceGraphics().stats(),rasterizer.stats(),session->frameStats(),session->stats()};};Json::Array rows,images;
        if(!args.snapshots.empty()){need(fs::create_directory(args.snapshots),"Cannot create new snapshot directory");ehud::data::detail::validateRoot(args.snapshots);}
        auto saveTarget=[&](const char*name,double time){if(args.snapshots.empty())return;const auto image=renderer.readback();const auto file=std::string(name)+".raw-bgra.bin";
            const std::string bytes(reinterpret_cast<const char*>(image.pixels.data()),image.pixels.size());
            ehud::data::detail::replaceFile(args.snapshots/file,std::nullopt,bytes,128*1024*1024);
            images.push_back(Json::Object{{"state",name},{"file",file},{"width",int(image.width)},{"height",int(image.height)},{"rowBytes",int(image.rowBytes)},{"bytes",std::int64_t(bytes.size())},{"sha256",packet::sha256(image.pixels)},{"time",time},{"canvasOpacity",canvasOpacity(time)},{"encoding","BGRA8 encoded-sRGB owned target; original blend output retains emissive RGB beyond alpha"}});};
        auto measure=[&](const char*name,unsigned count,auto&&step){const auto before=snapshot();const auto processBefore=processUsage();double cpu=0,maximum=0;for(unsigned i=0;i<count;++i){const auto begin=Clock::now();step(i);const double ms=milliseconds(begin);cpu+=ms;maximum=std::max(maximum,ms);}const auto processAfter=processUsage();auto result=counters(before,snapshot());result["processCPUSeconds"]=processAfter.cpuSeconds-processBefore.cpuSeconds;result["processMemoryBefore"]=memoryJSON(processBefore);result["processMemoryAfter"]=memoryJSON(processAfter);result["name"]=name;result["samples"]=int(count);result["cpuMilliseconds"]=cpu;result["meanCPUMilliseconds"]=cpu/count;result["maxCPUMilliseconds"]=maximum;rows.push_back(std::move(result));};
        auto at=[&](double elapsed){return start+elapsed;};
        open(at(0));measure("opening",61,[&](unsigned i){present(at(i/60.),true);});
        settings.ambientEnabled=false;session->setSettings(settings,at(2));session->pointerMove({},at(2));present(at(3),true);saveTarget("stable",at(3));
        measure("forced-stable-idle",120,[&](unsigned i){present(at(4+i/60.),true);});
        need(!session->demand(at(6)).finiteAnimation&&!session->demand(at(6)).ambientEnabled,"Stable ambient-off session requested animation");
        session->pointerMove(core::Point{-10,20},at(7));present(at(7),true);
        measure("changing-pointer-outside-controls",120,[&](unsigned i){session->pointerMove(core::Point{-10,20.+i*4},at(8+i/60.));present(at(8+i/60.),true);});
        saveTarget("tilted",at(8+119/60.));
        session->pointerMove({},at(11));present(at(12),true);const double scrollBefore=session->scrollPosition();need(session->scrollDirection(1,true,at(12)),"Top-position navigation did not accept downward scroll");
        measure("navigation-scroll",90,[&](unsigned i){present(at(12+i/60.),true);});
        const double scrollAfter=session->scrollPosition();need(scrollAfter<scrollBefore-1e-6,"Navigation scroll benchmark did not move downward");
        close(at(14));measure("closing",31,[&](unsigned i){present(at(14+i/60.),true);});
        measure("concealed",120,[&](unsigned i){need(!session->sample(at(15+i/60.)),"Concealed session emitted geometry");need(!session->demand(at(15+i/60.)).presented,"Concealed session requested presentation");});
        // SystemHUDView.moduleContrast (SHELL-27, 1.3.1 item 16): the centre's
        // radial contrast backdrop renders as on the Mac. The close above ends
        // as a real one does (concealed(): the backdrop's scene is parked),
        // then one opening (17...19.95 s, before the coverage opening at 20 s)
        // on Power: the backdrop is one part and one surface right below the
        // module entries, it covers HUDModuleContent.viewportFrame (280, 100,
        // 440 x 440) on the centre plane, and the readback with it over the
        // same frame without it shows the Mac's ramp: in the ring Power leaves
        // uncovered (from 30 % of the radius out; Power's opaque centre is
        // drawn above it) on the shown frame, and over the whole disc, centre
        // included, drawn without the modules, black (dark) and white (the
        // Light theme setting), with nothing outside the disc. It fades out
        // behind Now Playing and back on Power.
        Json contrastReport;
        if(moduleContrast&&notes){namespace d=modules::design;auto&c=*moduleContrast;
            const auto frames=[&](double from,double to){for(double t=from;t<to+1e-9;t+=1/60.)present(at(t),true);};
            const auto opacity=[&](double t){return d::samplePlacement(c.ramp,c.root,hostTime(at(t))).opacity;};
            const auto original=notes->selected();
            concealed(at(16.9));const auto parks=c.scene.stats().parks;
            need(parks>=1&&!c.posed,"A concealed HUD parks the contrast backdrop");
            open(at(17));frames(17,18.2);
            selectModule(core::Module::power,at(18.2));frames(18.2,18.8);
            need(notes->selected()==core::Module::power&&chromePlan&&chromePlan->projection().center,"The contrast probe shows Power on the open HUD");
            need(c.posed&&c.dark==true&&c.visible,"The reopened HUD poses the dark contrast backdrop again");
            const auto stats=c.scene.stats();
            need(stats.parts==1&&stats.surfaces==1,("The contrast backdrop is one part and one surface ("+std::to_string(stats.parts)+" parts, "+std::to_string(stats.surfaces)+" surfaces)").c_str());
            const auto entries=c.scene.entries();bool below=!entries.empty()&&moduleEntryBegin>=entries.size()&&moduleEntryBegin<=ordered.size();
            for(std::size_t n=0;below&&n<entries.size();++n)below=ordered[moduleEntryBegin-entries.size()+n].scene==entries[n].scene;
            need(below,"The contrast backdrop's entries sit right below the module entries");
            // The sampled surface corners through designBoxWorld against the
            // viewport frame's design corners through the centre, in target px.
            const auto&center=*chromePlan->projection().center;
            const auto viewport=gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale);
            const auto boxPlane=core::Projection::viewport(viewport*source::designBoxWorld(center),metrics.pixelWidth,metrics.pixelHeight);
            const auto designPlane=core::Projection::viewport(viewport*center,metrics.pixelWidth,metrics.pixelHeight);
            const auto pose=d::samplePlacement(c.ramp,c.root,hostTime(at(18.8)));const auto size=c.ramp.bounds();double cornerError=0;
            for(unsigned n=0;n<4;++n){const double u=n&1,v=n>>1;
                const auto shown=boxPlane.project(pose.world.apply({u*size.width,v*size.height})),expected=designPlane.project({280+440*u,100+440*v});
                need(shown&&expected,"The contrast backdrop's corners project onto the target");cornerError=std::max(cornerError,std::hypot(shown->x-expected->x,shown->y-expected->y));}
            need(cornerError<.5,("The contrast backdrop covers the module viewport frame (280, 100, 440 x 440) on the centre plane (corner off by "+std::to_string(cornerError)+" px)").c_str());
            need(pose.visible&&opacity(18.8)==1,"The contrast backdrop shows at full opacity on Power");
            // Readbacks of the shown frame: with it, then without it (its opacity
            // 0 for one frame). Power's opaque centre covers the inner disc there.
            const core::Point disc{295,305};const double radius=220/d::geometry::baseUnit;
            present(at(18.81),true);const auto on=renderer.readback();saveTarget("contrast-on",at(18.81));
            c.ramp.setValue(d::Channel::opacity,0);present(at(18.82),true);const auto off=renderer.readback();saveTarget("contrast-off",at(18.82));
            c.ramp.setValue(d::Channel::opacity,1);
            // The whole disc, its centre included: one frame time drawn only up to
            // the module entries, with the backdrop and without it. The next
            // present publishes the full list again (published cleared).
            const auto bare=[&](double t,bool shown){c.ramp.setValue(d::Channel::opacity,shown?1.:0.);present(at(t),true);
                composition.setEntries(renderer,std::span<const gpu::LayerCompositionEntry>(ordered).first(moduleEntryBegin));composition.present(renderer);renderer.draw(false);
                auto image=renderer.readback();published.clear();c.ramp.setValue(d::Channel::opacity,1);return image;};
            const auto bareOn=bare(18.83,true),bareOff=bare(18.83,false);saveTarget("contrast-bare",at(18.83));
            // Light through the theme setting, as the app applies it (theme ->
            // watchAppearance.dark -> the ramp's white ink), then the saved theme.
            const auto theme=configuration.string("theme");
            configuration.set("theme","light");configurationPending=true;applyConfiguration(at(18.84));present(at(18.84),true);
            need(c.dark==false,"The Light theme repaints the contrast backdrop white");
            const auto lightOn=bare(18.85,true),lightOff=bare(18.85,false);
            configuration.set("theme",theme);configurationPending=true;applyConfiguration(at(18.86));present(at(18.86),true);
            need(c.dark==watchAppearance.dark,"The saved theme repaints the contrast backdrop again");
            const auto dark=readContrast(on,off,boxPlane,disc,radius,false),darkBare=readContrast(bareOn,bareOff,boxPlane,disc,radius,false),white=readContrast(lightOn,lightOff,boxPlane,disc,radius,true);
            // Now Playing hides it after the .13 s linear fade; Power shows it again.
            selectModule(core::Module::nowPlaying,at(18.87));frames(18.87,19.07);
            const auto hidden=opacity(19.07);const bool hiddenSelected=notes->selected()==core::Module::nowPlaying;
            selectModule(core::Module::power,at(19.07));frames(19.07,19.27);const auto reshown=opacity(19.27);
            selectModule(original,at(19.27));frames(19.27,19.42);
            close(at(19.42));frames(19.42,19.95);
            need(session->phase()==core::VisibilityPhase::concealed,"The contrast probe's HUD closed before the coverage opening");
            const auto edge=boxPlane.project({disc.x+radius,disc.y}),middle=boxPlane.project(disc);need(edge&&middle,"The contrast disc projects onto the target");
            contrastReport=Json::Object{{"module","power"},{"driver",args.warp?"WARP":"hardware"},{"sourcePassEnabled",renderer.stats().sourcePassEnabled},{"parks",std::int64_t(parks)},
                {"parts",std::int64_t(stats.parts)},{"surfaces",std::int64_t(stats.surfaces)},{"entries",std::int64_t(entries.size())},{"cornerErrorPixels",cornerError},
                {"radiusPixels",std::hypot(edge->x-middle->x,edge->y-middle->y)},{"opacityPower",1.},{"opacityNowPlaying",double(hidden)},{"opacityReselected",double(reshown)},
                {"centreRatio",1-darkBare.median[0]},{"dark",dark.bins},{"darkWithoutModules",darkBare.bins},{"lightWithoutModules",white.bins}};
            // Shown frame: the ring Power leaves uncovered (30 % of the radius
            // out). Without the modules: every bin, the centre's .58 included.
            for(const auto*reading:{&dark,&darkBare,&white})for(std::size_t n=reading==&dark?3:0;n<reading->median.size();++n){
                const auto miss=std::abs(reading->median[n]-reading->expected[n]);
                need(reading->samples[n]>=100&&miss<=(n<10?.04:.01),("The "+std::string(reading==&white?"Light":reading==&dark?"dark":"dark (without the modules)")+" contrast backdrop's readback at "+std::to_string(n*10)+" % of its radius shows the Mac ramp (alpha "+
                    std::to_string(reading->median[n])+" for "+std::to_string(reading->expected[n])+", "+std::to_string(reading->samples[n])+" samples)").c_str());}
            need(hiddenSelected&&hidden==0,"The contrast backdrop fades out behind Now Playing");
            need(reshown==1,"The contrast backdrop fades back in on Power");
        }
        unsigned coverageOpening{},coverageButtons{};Json::Array coverageResults;
        if(args.coverage){
            settings.ambientEnabled=true;session->setSettings(settings,at(20));session->setScrollPosition(1,at(20));open(at(20));
            // Deliberately non-cadence samples: live first paint need not occur
            // at time zero or an exact 60 Hz fraction. No global input is sent.
            for(const double elapsed:{0.,.000001,.00013,.0037,.0091,.0173,.0239,.0371,.0613,.0977,.1331,.1719,.2197,.2713,.3337,.4191,.5373,.6817,.8193,1.}){
                try{present(at(20+elapsed),true);}catch(const std::exception&e){throw std::runtime_error("Hidden irregular opening at "+std::to_string(elapsed)+": "+e.what());}++coverageOpening;
            }
            session->setInputEnabled(true,at(21));environment.pointerLocked=true;session->setEnvironment(environment,at(21));present(at(21.5),true);const auto*sample=session->currentFrame();need(sample!=nullptr,"Coverage has no stable source frame");
            std::vector<std::pair<std::string,core::Point>> points;std::set<std::string,std::less<>> seen;
            for(const auto&hit:sample->sourceFrame->hits){
                if(!session->actions().contains(hit.buttonID)||seen.contains(hit.buttonID))continue;
                const core::Point center{hit.rect.origin[0]+hit.rect.size[0]*.5,hit.rect.origin[1]+hit.rect.size[1]*.5};
                const auto p=source::projectNativePoint({center.x,center.y,0},hit.world,sample->camera.projection*sample->camera.view,{0,0,metrics.width,metrics.height});
                if(!p)continue;const auto winner=sample->sourceFrame->buttonAt(*p,sample->camera.projection*sample->camera.view,{0,0,metrics.width,metrics.height});
                if(winner&&*winner==hit.buttonID){seen.insert(hit.buttonID);points.emplace_back(hit.buttonID,*p);}
            }
            need(!points.empty(),"Coverage found no actual visible source hit targets");
            for(std::size_t index=0;index<points.size();++index){const auto time=at(22+static_cast<double>(index));const auto&[id,point]=points[index];
                try{session->pointerMove(point,time);present(time,true);present(time+.0713,true);present(time+.2501,true);session->pointerDown(point,time+.3);present(time+.30001,true);present(time+.4713,true);(void)session->pointerUp(point,time+.6);present(time+.8001,true);}
                catch(const std::exception&e){throw std::runtime_error("Hidden hovered/pressed source button "+id+": "+e.what());}coverageResults.push_back(Json::Object{{"sourceHitButton",id},{"hoveredAfterRelease",session->hovered()?std::string(*session->hovered()):std::string{}}});++coverageButtons;
            }
            const auto finish=at(23+static_cast<double>(points.size()));session->pointerMove({},finish);close(finish);present(finish+.7,true);
        }
        Json::Array moduleResults,areaModuleResults,areaPresentedModules,pageVisibility,areaTimings;Json displayAdaptation,scrollArrow,recordingToggle,actionTiming;
        double minigameShowFrameMs=-1,minigameShowWorstMs=-1; // the first showing of the minigame (its canvas, page and VM boot)
        // Module areas (app/module_owner.hpp): coverage steps and their checks.
        struct AreaCounts{unsigned steps{},checks{};};std::map<std::string,AreaCounts,std::less<>> areaCounts;
        double areaLatest{};
        const auto areaFor=[&](const ModuleOwner*owner)->ExternalModule*{for(auto&area:externalModules)if(area.owner.get()==owner)return &area;return nullptr;};
        const auto runArea=[&](ExternalModule&area,std::optional<core::Module> module,unsigned cycle,double begin){
            if(!registry.enabled(*area.owner))return;
            // Coverage steps run on the one host time (ModuleRegistry::hostTime).
            auto&counts=areaCounts[area.name];double last=hostTime(std::max(begin,areaLatest));
            ModuleCoverage step;step.module=module;step.cycle=cycle;step.time=last;
            // A host frame: the shared design deadlines due by then (sub-page
            // swaps, toasts; the overlay owner runs the Context's), then the draw.
            step.present=[&](double at){need(at>=last,"Area coverage presents on a non-decreasing clock");last=at;
                if(designOverlay)if(const auto wake=designOverlay->nextWakeTime(at);wake&&*wake<=at)(void)designOverlay->deadline(at);present(at,true);};
            step.drain=[&]{drainUtility(last);};
            step.project=[&,module](core::Point local,double width,double height)->std::optional<core::Point>{
                if(!module||!notes||!chromePlan||!chromePlan->projection().center||!(width>0)||!(height>0))return std::nullopt;
                gpu::LayerScene probeGeometry(rasterizer);probeGeometry.load(Json::Object{{"bounds",Json::Array{0,0,width,height}},{"children",Json::Array{}}},{});gpu::NativeModuleSurface probePlane(probeGeometry,*module);
                const auto ps=chromeSettings(*module);probePlane.update(*chromePlan->projection().center,ps,notes->modulePresentation().current,1);
                const auto plane=core::Projection::viewport(gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale)*probePlane.pose().contentWorld,metrics.pixelWidth,metrics.pixelHeight);
                const auto screen=plane.project(local);if(!screen)return std::nullopt;return core::Point{screen->x/metrics.scale,screen->y/metrics.scale};};
            step.check=[&](bool value,std::string_view why){++counts.checks;if(!value)throw std::runtime_error(std::string(why));};
            step.message=[&](std::uint32_t id,std::uintptr_t wParam,std::intptr_t lParam){
                const NativeMessage m{host.hwnd(),id,wParam,lParam};
                return registry.first(ModuleRegistry::Chain::message,[&](ModuleOwner&o,const ModuleRouting&){return o.message(m,hostTime(last));},"message")!=nullptr;};
            step.timing=[&](Json row){areaTimings.push_back(std::move(row));};
            step.drawsOnTop=[&](std::span<const gpu::LayerCompositionEntry> entries){return composedOnTopLayer(entries);};
            ++counts.steps;
            try{area.owner->coverage(step);}catch(const std::exception&e){throw std::runtime_error("Module area "+area.name+" coverage: "+e.what());}
            areaLatest=std::max(areaLatest,last);
        };
        if(args.moduleCoverage){
            double time=at(100);
            // Host integration checks (counted in hostIntegrationChecks) and the
            // UI Automation helpers they share.
            const auto hostCheck=[&](bool value,const std::string&why){need(value,why.c_str());++hostChecks;};
            // Build-time hud.hlsl bytecode (native/renderer.shaders.cmake) replaced the launch-time compilation.
            if(gpu::Renderer::shadersEmbedded())hostCheck(renderer.stats().embeddedShaders,"The renderer creates its programs from the build-time hud.hlsl bytecode");
            // The launch prewarm (run here while concealed, as after launch) poses
            // the first opening offscreen and leaves the HUD concealed and hidden.
            hostCheck(!prewarmed&&session->phase()==core::VisibilityPhase::concealed,"The HUD is concealed before the launch prewarm");
            prewarm();
            hostCheck(prewarmed&&session->phase()==core::VisibilityPhase::concealed&&!session->currentFrame()&&!host.stats().visible&&!IsWindowVisible(static_cast<HWND>(host.hwnd())),
                "The launch prewarm poses the first opening offscreen and conceals the HUD again");
            if(operation&&mapModuleOwner&&registry.enabled(*mapModuleOwner))
                hostCheck(!operation->isActive()&&!operation->ownsFocus(),"Prewarming cannot start an Operation");
            if(oem&&oemData)hostCheck(!oem->isActive()&&!oemData->busy(),"Prewarming requests no OEM tiles");
            // An Archive that is not the first opening's module builds nothing at
            // the launch prewarm or in the opening's frames (no rasters attributed
            // to it): its view is built when Archive is first shown.
            const auto archiveRasters=[&]{std::size_t entries{};rasterizer.forEachEntry([&](const gpu::LayerRasterEntryUsage&e){if(e.owner=="archive")++entries;});return entries;};
            const bool archiveLater=archive&&archiveModuleOwner&&registry.enabled(*archiveModuleOwner)&&notes->selected()!=core::Module::archive;
            if(archiveLater)hostCheck(archiveRasters()==0,"The launch prewarm builds no Archive artwork while another module opens first");
            open(time);present(time+1,true);time+=2;
            if(archiveLater)hostCheck(archiveRasters()==0,"The first opening on another module builds no Archive artwork");
            // Before any module is shown (every owner receives these real host
            // calls). The ONE host time (ModuleRegistry::hostTime): an owner whose
            // deadline() dispatches a nested event with a later time (a
            // capture-lost or activation message inside a live call, an
            // owner reading the clock) is followed by the host's later
            // calls with the earlier wake sample. No owner may then receive
            // a time earlier than one it already saw (the live RCs died with
            // "Event persistence requires finite monotonic owner time" and
            // "Projection controls require a finite monotonic owner clock").
            {
                struct ClockProbe final:ModuleOwner{
                    std::string id;ModuleRouting route;mutable double latest{-1};mutable unsigned calls{},regressions{};
                    std::function<void(double)>nestedDeadline,nestedMessage;std::uint32_t consumes{};
                    explicit ClockProbe(std::string n):id(std::move(n)){route.message=0;}
                    void see(double t)const{++calls;if(!std::isfinite(t)||t<latest)++regressions;latest=std::max(latest,t);}
                    std::string_view name()const noexcept override{return id;}
                    ModuleRouting routing()const noexcept override{return route;}
                    void setAppearance(const ModuleAppearance&,double t)override{see(t);}
                    void setOverlayVisible(bool,double t)override{see(t);}
                    void overlayClosing(double t)override{see(t);}
                    void update(const ModuleFrame&f)override{see(f.time);}
                    bool requiresFrames(double t)const override{see(t);return false;}
                    std::optional<double>nextWakeTime(double t)const override{see(t);return std::nullopt;}
                    bool deadline(double t)override{see(t);if(auto f=std::exchange(nestedDeadline,{}))f(t);return false;}
                    bool message(const NativeMessage&m,double t)override{see(t);if(auto f=std::exchange(nestedMessage,{}))f(t);return consumes&&m.message==consumes;}
                    void focus(bool,double t)override{see(t);}
                    bool hostEvent(const HostEvent&,double t)override{see(t);return false;}
                };
                ClockProbe first("hostClockProbeFirst"),second("hostClockProbeSecond");registry.add(first);registry.add(second);
                // The wake: the earlier owner's deadline dispatches a later host event.
                const double wake=hostTime(time);
                first.nestedDeadline=[&](double t){broadcast(HostEvent::Kind::settingsChanged,t+.25);};
                onDeadline(wake);
                hostCheck(first.regressions==0&&second.regressions==0&&second.calls>=2&&second.latest>=wake+.25,
                    "After a nested later event inside an owner's deadline, every later owner and the host's own calls receive the same or a later time");
                // A WM_APP notice: the first owner in the message chain dispatches a
                // later deadline, the second consumes the notice afterwards.
                const auto id=areaHost?areaHost->registerMessage():std::uint32_t(WM_APP+0x3fff);second.consumes=id;
                first.nestedMessage=[&](double t){onDeadline(t+.5);};
                const auto latest=second.latest;
                (void)onAppMessage(NativeMessage{host.hwnd(),id,0,0});
                hostCheck(first.regressions==0&&second.regressions==0&&second.latest>=latest+.5,
                    "A message routed after a nested later deadline is handed the later host time");
                // The registry's own clamps (frame demand, wake scheduling, broadcasts).
                (void)registry.requiresFrames(wake);(void)registry.nextWakeTime(wake);(void)registry.broadcast({HostEvent::Kind::settingsChanged,0},wake);
                hostCheck(first.regressions==0&&second.regressions==0,"Frame demand, wake scheduling and broadcasts never hand an earlier time");
                registry.remove(first);registry.remove(second);
                time=std::max(time,hostTime(time))+.5;
            }
            using Microsoft::WRL::ComPtr;
            const auto textProperty=[&](IUnknown*element,PROPERTYID id)->std::string{
                ComPtr<IRawElementProviderSimple>simple;std::string out;if(!element||FAILED(element->QueryInterface(IID_PPV_ARGS(&simple))))return out;
                VARIANT v;VariantInit(&v);if(SUCCEEDED(simple->GetPropertyValue(id,&v))&&v.vt==VT_BSTR&&v.bstrVal)out=narrow(v.bstrVal);VariantClear(&v);return out;};
            const auto controlPeer=[&](ModuleOwner& owner,std::string_view id)->ComPtr<IRawElementProviderFragment>{
                for(std::size_t n=0;n<owner.automationCount();++n){
                    ComPtr<IRawElementProviderFragment> peer;
                    if(SUCCEEDED(owner.automationChild(n,&peer))&&peer&&textProperty(peer.Get(),UIA_AutomationIdPropertyId)==id)return peer;
                }
                return nullptr;
            };
            const auto rangePeer=[&](ModuleOwner& owner,std::string_view id){
                auto peer=controlPeer(owner,id);
                ComPtr<IRawElementProviderSimple> simple;
                ComPtr<IUnknown> pattern;
                ComPtr<IRangeValueProvider> range;
                if(peer&&SUCCEEDED(peer.As(&simple))&&SUCCEEDED(simple->GetPatternProvider(UIA_RangeValuePatternId,&pattern))&&pattern)
                    (void)pattern.As(&range);
                return range;
            };
            // Reader, Map, Calendar and the minigame: their peers press like a click.
            const auto peerProbe=[&](core::Module module,ModuleOwner*owner,std::initializer_list<std::pair<std::string_view,std::function<bool()>>>presses){
                if(!owner||!registry.enabled(*owner))return;
                selectModule(module,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                HudAutomation probe(host.hwnd(),automationSource());(void)probe.refresh();
                hostCheck(owner->automationCount()>0,"A local module lists its projected UI Automation peers under the HUD root");
                for(const auto&[id,after]:presses){
                    auto peer=controlPeer(*owner,id);
                    ComPtr<IInvokeProvider>invoke;
                    hostCheck(peer&&SUCCEEDED(peer.As(&invoke))&&invoke->Invoke()==S_OK&&after(),"A local module's peer "+std::string(id)+" presses like its click");
                    // A press that swaps the page (Calendar's month) re-lists the peers
                    // once the swap lands on the shared design deadlines: frames for .5 s.
                    for(unsigned frame=0;frame<=30;++frame){const double t=time+double(frame)/60;
                        if(designOverlay)if(const auto wake=designOverlay->nextWakeTime(t);wake&&*wake<=t)(void)designOverlay->deadline(t);present(t,true);}
                    time+=.5;(void)probe.refresh();}
                probe.disconnectOwners();hostCheck(owner->automationCount()==0,"Concealing disconnects the local module's peers");probe.shutdown();};
            std::vector modules{core::Module::notes,core::Module::fileShelf,core::Module::clipboard,core::Module::volume,core::Module::eventLog,core::Module::workMode,core::Module::power};if(archive)modules.push_back(core::Module::archive);if(storage)modules.push_back(core::Module::storage);if(activity)modules.push_back(core::Module::activityMonitor);if(reader)modules.push_back(core::Module::reader);if(calendar)modules.push_back(core::Module::calendar);if(operation)modules.push_back(core::Module::map);if(oem)modules.push_back(core::Module::oem);if(!args.orbipomAssets.empty())modules.push_back(core::Module::minigame);if(settingsUI)modules.insert(modules.end(),{core::Module::system,core::Module::display,core::Module::about});
            // Every HUD module an area presents joins the same combined cycles.
            std::vector<core::Module> areaModules;
            for(unsigned n=0;n<core::moduleCount;++n){const auto module=static_cast<core::Module>(n);
                if(std::find(modules.begin(),modules.end(),module)==modules.end()&&areaFor(registry.presenter(module))){areaModules.push_back(module);areaPresentedModules.push_back(std::string(core::moduleIdentifier(module)));}}
            modules.insert(modules.end(),areaModules.begin(),areaModules.end());
            std::optional<gpu::LayerRasterStats> retainedCycle;
            for(unsigned cycle=0;cycle<3;++cycle)for(const auto module:modules){
                std::size_t scrollChanges{},peakEntries{},peakBytes{};
                try{selectModule(module,time);for(unsigned frame=0;frame<40;++frame){const auto f0=Clock::now();present(time+double(frame)/60,true);
                    if(module==core::Module::minigame&&cycle==0){const double ms=milliseconds(f0);if(frame==0)minigameShowFrameMs=ms;minigameShowWorstMs=std::max(minigameShowWorstMs,ms);}}
                    if(module==core::Module::minigame&&game){
                        // OrbiPomHUDVerification (Mac 1.3.0): showing the game starts the
                        // original session on its clock; only the visible module's tick
                        // (the owner's deadline) advances it; manual pause stops it.
                        const auto tick=[&](double t){(void)gameModuleOwner->deadline(t);present(t,true);};
                        need(gameSession&&game->isActive(),"Minigame shares the selected design module surface");
                        if(cycle==0){
                            // The first game's VM boots off this thread; the canvas starts it on its next tick.
                            for(unsigned n=0;game->booting()&&!gameSession->prepare()&&n<10000;++n)std::this_thread::sleep_for(std::chrono::milliseconds(1));tick(time+.68);
                            need(gameSession->hasRuntime()&&gameSession->snapshot().isPlaying()&&!gameSession->error()&&game->hasFrameTimer()&&!gameSession->manuallyPaused(),
                                 "Showing the minigame starts the bundled unchanged engine on its clock");
                            need(gameSession->bestScore()==71&&gameSession->snapshot().highScore==71,"Original best-score key loads from the isolated shared preferences");
                            const auto began=gameSession->snapshot().simulationTime;
                            for(unsigned n=0;n<30;++n)tick(time+.72+double(n)/60);
                            need(gameSession->snapshot().simulationTime>began,"Only the visible minigame's tick advances original physics");
                            game->perform("pause");
                            const auto stopped=gameSession->snapshot().simulationTime;
                            tick(time+1.5);tick(time+1.7);
                            need(gameSession->manuallyPaused()&&!game->hasFrameTimer()&&gameSession->snapshot().simulationTime==stopped,"Manual pause advances no game steps");
                            // Display's Restore (the broadest scope) after a Display change: it saves at once and keeps the unscoped keys.
                            auto&settingsController=settingsUI->controller();auto changed=settingsController.configuration();changed.set("dailyBootLog",!changed.dailyBootLog());
                            settingsController.update(changed,time+1.7);need(!settingsController.isDefault(ehud::data::SettingsScope::display),"A Display change enables Display's Restore");
                            const auto hotkey=settingsController.committed().fields["windowsSummonShortcut"];
                            settingsController.restoreDefaults(ehud::data::SettingsScope::display);need(settingsSaves->flush(),"Isolated settings reset saves through the shared executor");
                            const ehud::data::SettingsStore verified(args.dataRoot);
                            need(settingsController.isDefault(ehud::data::SettingsScope::display)&&verified.value().isDefault(ehud::data::SettingsScope::display),"Display's Restore saves the Display defaults");
                            need(verified.value().fields["orbipom.bestScore.v1"].integer()==71&&gameSession->bestScore()==71,"Settings reset preserves saved game progress and the live session");
                            need(verified.value().fields["windowsSummonShortcut"]==hotkey,"Settings reset leaves the hotkey alone");
                        }else need(gameSession->manuallyPaused()&&!game->hasFrameTimer(),"Returning to Minigame preserves manual pause");
                    }
                    if(module==core::Module::map&&operation){
                        need(operation->isActive()&&operation->ready()&&operationImages->stats().publications,
                             "Operation opens the bundled Terra surface");
                        const auto zoom=operation->camera().zoom;
                        need(operation->performAccessibilityAction("operation.zoomIn",time+.7)&&operation->camera().zoom>zoom,
                             "The Operation zoom control moves the Rust camera");
                        present(time+.75,true);
                        need(operation->performAccessibilityAction("operation.reset",time+.8)&&std::abs(operation->camera().zoom-zoom)<1e-9,
                             "Operation resets to the original camera");
                        present(time+.9,true);
                        const auto before=operationImages->stats().publications;
                        for(unsigned n=0;n<12;++n)present(time+1+double(n)/60,true);
                        need(before==operationImages->stats().publications,"Settled frames reuse the Terra surface");
                    }
                    if(module==core::Module::oem&&oem){
                        const auto stop=Clock::now()+std::chrono::seconds(10);
                        while(oemData->busy()&&!oemData->source()&&Clock::now()<stop){
                            std::this_thread::sleep_for(std::chrono::milliseconds(5));
                            oemModuleOwner->deadline(time+.7);
                        }
                        present(time+.75,true);
                        need(oem->isActive()&&oemData->source()&&oemData->source()->region_count,
                             "OEM loads the packaged regions in the offline host");
                        need(oem->performAccessibilityAction("oem.filter",time+.8),"OEM opens its filter controls");
                        present(time+1.1,true);
                        need(oem->performAccessibilityAction("oem.filter",time+1.15),"OEM closes its filter controls");
                        present(time+1.45,true);
                    }
                    if(module==core::Module::reader&&reader){
                        const auto drainReader=[&]{for(unsigned n=0;n<8;++n){utility->waitIdle();utility->drain();readerOwner->queueCapacityAvailable();}present(readerTime,true);};
                        readerTime=time+.7;drainReader();need(readerOwner->state().active()&&readerOwner->state().loaded(),"Reader loads only its isolated library on selection");
                        // Mac 1.3.0 ReaderCanvas controls through the design canvas's own actions (BatchSixHUDVerification).
                        auto&canvas=reader->canvas();
                        // Tab and page swaps land on the Context's shared deadlines.
                        const auto frames=[&](double t0,unsigned count){for(unsigned frame=0;frame<count;++frame){const double t=t0+double(frame)/60;(void)designOverlay->deadline(t);present(t,true);}};
                        const auto press=[&](std::string_view id,double t){readerTime=t;if(!canvas.performAccessibilityAction(id,t)){std::string shown;for(const auto*c:static_cast<endfield::modules::design::Canvas&>(canvas).page().controls())shown+=" "+c->id();throw std::runtime_error("Reader control "+std::string(id)+" presses like its click (tab "+std::to_string(int(canvas.tab()))+(canvas.transitioning()?", swapping":"")+";"+shown+")");}present(t+.001,true);};
                        if(cycle<2){
                            // The only file opened in this hidden path is generated here.
                            const auto fixture=args.dataRoot/(cycle?"Reader fixture.pdf":"Reader fixture.txt");std::string text;
                            if(cycle)text=ownedReaderPDF();else for(unsigned n=0;n<500;++n)text+="EndfieldHUD 阅读器 · Temporary isolated sample " +std::to_string(n)+".\n";
                            ehud::data::detail::replaceFile(fixture,std::nullopt,text,128*1024);
                            press("readerTabs:0",time+.72);frames(time+.73,12);
                            press("chooseFile",time+.94);auto action=reader->takeImportAction();
                            need(action&&action->kind==endfield::tools::ReaderImportAction::Kind::chooseLocal,"Reader Choose file queues the existing native-picker route without opening a dialog in hidden coverage");
                            importReaderReference(action->generation,utf8(fixture),{},time+.95);readerTime=time+.96;drainReader();
                            // The import switches to the Reading tab (handle(.imported)).
                            frames(time+.97,20);
                            need(canvas.tab()==modules::ReaderCanvas::Tab::reading,"An import lands on the Reading tab");
                        }
                        need(readerOwner->state().book()&&readerOwner->state().current()&&!readerOwner->state().error(),"Real TXT/PDF rendering publishes only the owned generated document");
                        need(readerOwner->state().current()->illustration==(cycle!=0),"Shared Reader provider replaces TXT with the generated PDF and retains it across module switches");
                        need(readerOwner->state().library().preferences.fontName=="Georgia","A fresh Reader library keeps the Mac default face (ReaderPreferences)");
                        if(canvas.tab()!=modules::ReaderCanvas::Tab::reading){press("readerTabs:2",time+1.);frames(time+1.001,20);}
                        press("bookmark",time+1.02);readerTime=time+1.03;drainReader();
                        const auto marks=readerOwner->state().book()->bookmarks.size();need(marks==(cycle==2?0u:1u),"The bookmark control persists through the shared Reader owner");
                        present(time+1.5,true);const auto before=rasterizer.stats();const auto accepted=utility->stats().accepted;
                        frames(time+1.6,12);
                        const auto after=rasterizer.stats();need(before.rasterizations==after.rasterizations&&before.textLayoutsCreated==after.textLayoutsCreated&&utility->stats().accepted==accepted,"Settled Reader frames reuse page pixels and never enqueue provider work");
                    }
                    if(module==core::Module::activityMonitor&&activity&&activity->canvas()){auto&canvas=*activity->canvas();
                        need(activity->state().appSnapshot().items.size()==18,"Activity coverage retains only its synthetic app catalog");
                        need(canvas.perform("activity:apps",time+.7),"The Activity Apps tab is routed");present(time+1,true);
                        need(canvas.isShowingApps(),"The Apps page follows the tab");
                        need(canvas.perform("activity:sort:memory",time+1.01),"The Activity RAM sort is routed");present(time+1.3,true);
                        need(activity->state().sortKey()==endfield::modules::ActivitySort::memory&&canvas.sortKey()==endfield::modules::ActivitySort::memory,"The RAM sort reaches the shared readings");
                        const auto retained=rasterizer.stats();for(unsigned frame=0;frame<12;++frame)present(time+1.35+double(frame)/60,true);
                        need(rasterizer.stats().rasterizations==retained.rasterizations,"Settled Activity frames (the rows' re-stagger included) rasterize nothing");
                        double overviewAt=time+1.55;
                        // 1.3.1 (20) item 11: the RAM list scrolled hard downward past its end
                        // (wheel detents, a trackpad's small fractions, page scrolling) while
                        // apps exit and appear keeps the module and stops at the list's end.
                        if(cycle==0){
                            auto&provider=activity->providerState();const auto fixture=provider.appSnapshot();
                            const auto apps=[&](std::size_t count,double stamp){auto value=fixture;value.timestamp=stamp;value.items.clear();
                                for(std::size_t n=0;n<count;++n){auto item=fixture.items[n%fixture.items.size()];item.identity.id="coverage.drag."+std::to_string(n);item.identity.name="Drag "+std::to_string(n);item.identity.processIDs={std::uint32_t(40000+n)};item.memoryBytes=std::uint64_t(4096+n)*1048576;value.items.push_back(std::move(item));}
                                return value;};
                            const auto target=static_cast<tools::DesignModuleOwner&>(*activityModuleOwner).core().clientRect({292,320,0,0});need(target.has_value(),"Activity's app list projects");
                            const auto area=[&]{return canvas.appList();};
                            const auto atEnd=[&]{const auto*a=area();return a&&a->maximumOffset()>0&&a->offset()==a->maximumOffset();};
                            double drag=time+1.56;(void)designOverlay->deadline(drag);(void)activityModuleOwner->deadline(drag);present(drag,true);
                            need(canvas.page().scrollAreas().size()==1&&canvas.appList()==canvas.page().scrollAreas().front().get(),("The Apps page is the shown page before the drag (page areas "+std::to_string(canvas.page().scrollAreas().size())+", swapping "+std::to_string(canvas.transitioning())+", list "+std::to_string(canvas.appList()!=nullptr)+", active "+std::to_string(canvas.isActive())+")").c_str());
                            const auto turn=[&](double steps,std::uint32_t lines){drag+=.001;need(activityModuleOwner->wheel({target->x,target->y,steps,false,0,lines},drag),"Activity takes the wheel over its app list");(void)designOverlay->deadline(drag);(void)activityModuleOwner->deadline(drag);present(drag,true);};
                            const auto publish=[&](std::size_t count,double stamp){provider.receiveApps(apps(count,stamp));drag+=.001;(void)designOverlay->deadline(drag);(void)activityModuleOwner->deadline(drag);present(drag,true);};
                            // Mac 08cd96a: the rows that fill an emptied table stagger in from below,
                            // from the sample's own (caught-up) time.
                            publish(0,fixture.timestamp+.5);publish(5,fixture.timestamp+.6);
                            {const std::function<const modules::design::Layer*(const modules::design::Layer&)>fifthRow=[&](const modules::design::Layer&l)->const modules::design::Layer*{
                                 if(l.id().ends_with("activity.app.4"))return &l;for(const auto*child:l.children())if(const auto*hit=fifthRow(*child))return hit;return nullptr;};
                             const auto*fifth=fifthRow(canvas.root());
                             need(fifth&&!fifth->hidden()&&fifth->animating(drag)&&fifth->presented(modules::design::Channel::opacity,drag)<.05&&fifth->animating(drag+.3)&&!fifth->animating(drag+1.1),
                                 "Rows that fill an emptied Activity table stagger in: the fifth is still below .05 on the next frame and settles within the entrance");}
                            publish(200,fixture.timestamp+1);
                            for(unsigned n=0;n<40;++n)turn(-1,3);
                            for(unsigned n=0;n<30;++n)turn(-.12,3);
                            for(unsigned n=0;n<40;++n)turn(-1,UINT32_MAX);
                            const auto where=[&]{const auto*a=area();return std::string(" (offset ")+std::to_string(a?a->offset():-1)+" of "+std::to_string(a?a->maximumOffset():-1)+", content "+std::to_string(a?a->contentHeight():-1)+", apps "+std::to_string(activity->state().appSnapshot().items.size())+", page areas "+std::to_string(canvas.page().scrollAreas().size())+", apps page "+std::to_string(canvas.isShowingApps())+")";};
                            need(atEnd(),("A long RAM list scrolled past its end stops at its last row"+where()).c_str());
                            publish(5,fixture.timestamp+2);
                            for(unsigned n=0;n<10;++n)turn(-1,3);
                            need(area()&&area()->offset()==0,"Apps that exit while the list is at its end bring the offset back within the shorter list");
                            publish(endfield::modules::ActivityState::maximumApps,fixture.timestamp+3);
                            for(unsigned n=0;n<80;++n)turn(n%2?-1.:-3.,n%2?UINT32_MAX:3);
                            need(atEnd(),("More apps appearing mid-scroll still scroll to the end"+where()).c_str());
                            for(unsigned n=0;n<12;++n)turn(40,3);need(area()&&area()->offset()==0,"Scrolling back up returns to the top");
                            provider.receiveApps(fixture);drag+=.001;(void)designOverlay->deadline(drag);(void)activityModuleOwner->deadline(drag);present(drag,true);
                            need(area()&&area()->offset()==0&&canvas.isShowingApps()&&activity->canvas()==&canvas,"The Activity module survives the drag and returns to the top of its own readings");
                            overviewAt=std::max(overviewAt,drag+.01);
                        }
                        need(canvas.perform("activity:overview",overviewAt),"The Overview tab is routed");present(std::max(time+1.9,overviewAt+.02),true);
                    }
                    if(module==core::Module::storage&&storage&&storage->canvas()){auto&canvas=*storage->canvas();
                        need(storageFixture!=nullptr,"Hidden Storage must never retain OS capacity/scanner callbacks");
                        const auto drain=[&]{utility->waitIdle();utilityCompleted();};
                        drain();present(time+.7,true);
                        need(storage->controller().active()&&storage->controller().snapshot().capacity&&storage->controller().snapshot().capacity->volumeName=="Synthetic startup volume"&&!storage->controller().snapshot().isLoading,"Storage activation publishes only the injected capacity snapshot");
                        need(storageFixture->detailScans.load()==(cycle?1u:0u),"Storage activation and frames never launch a folder scan");
                        const auto reads=storageFixture->capacityReads.load();need(canvas.perform("storage:refresh",time+.74),"Refresh is routed");drain();present(time+.8,true);need(storageFixture->capacityReads.load()==reads+1,"Manual refresh uses the shared executor once");
                        if(!cycle){need(storage->requestDetails(false,time+.82),"Explicit isolated model probe can request details without inventing a UI button");drain();need(storageFixture->detailScans.load()==1&&!storage->controller().details().isLoading&&storage->controller().details().categories.size()==1,"Explicit details request uses only its synthetic bounded callback");}
                        need(canvas.nextWakeTime(time+.85).has_value(),"Visible Storage shares the original 60-second deadline");storageModuleOwner->setOverlayVisible(false,time+.9);need(!canvas.nextWakeTime(time+.9)&&!storage->controller().active(),"Hidden Storage removes its capacity deadline");
                        const auto hiddenReads=storageFixture->capacityReads.load();(void)storageModuleOwner->deadline(time+.92);need(storageFixture->capacityReads.load()==hiddenReads,"Hidden deadline dispatch never queries a provider");storageModuleOwner->setOverlayVisible(true,time+.94);present(time+.94,true);
                        const auto cached=storageFixture->capacityReads.load();for(unsigned frame=0;frame<20;++frame)present(time+1+double(frame)/60,true);need(storageFixture->capacityReads.load()==cached,"Warm Storage frames do not poll capacity");
                    }
                    if(module==core::Module::calendar&&calendar){
                        // The hidden path owns a NEW parser-validated root and
                        // synthetic notifications. All repository work and
                        // scheduling run through the existing app FIFO.
                        need(flushCalendar(),"Calendar initial load settles through the shared executor");present(time+.7,true);
                        need(calendarState->loaded()&&calendarState->active()&&!calendarState->error(),"Calendar activates its isolated lazy repository");
                        if(!cycle){
                            // HUDCalendarCanvas.perform("add") with a generated title in its
                            // shared design field: the draft saves through the app FIFO.
                            calendar->titleField().setText("C");calendar->perform("add");
                            need(flushCalendar(),"Calendar durable event and reminder receipts settle on the shared FIFO");present(time+1.22,true);
                            need(calendarState->events().size()==1&&calendarState->events()[0].title=="C"&&calendar->titleField().text().empty(),"Calendar saves its generated draft and clears the fields only after persistence success");
                            need(fs::is_regular_file(args.dataRoot/"Calendar"/"calendar.json")&&!calendarFixture->pending.empty(),"Calendar writes only the explicit temporary store and synthetic reminder plan");
                        }
                        present(time+1.4,true);const auto beforeRaster=rasterizer.stats();const auto beforeGPU=renderer.stats();const auto accepted=utility->stats().accepted;
                        for(unsigned n=0;n<12;++n)present(time+1.41+double(n)/60,true);
                        need(rasterizer.stats().rasterizations==beforeRaster.rasterizations&&rasterizer.stats().textLayoutsCreated==beforeRaster.textLayoutsCreated&&renderer.stats().textureUploads==beforeGPU.textureUploads&&utility->stats().accepted==accepted,"Settled Calendar frames reuse resources and schedule no reminder or file work");
                        need(!calendarModuleOwner->requiresFrames(time+1.7),"Calendar's transitions become idle on the shared frame clock");
                    }
                    if(module==core::Module::archive&&archive){
                        // Hidden-only barrier for the real shared async database.
                        // No native service/IME/file picker is activated by it.
                        utility->waitIdle();utility->drain();archiveService->queueCapacityAvailable();present(time+.7,true);
                        need(archiveService->state().active()&&!archiveService->state().error(),"Archive source activation loads its isolated database");
                        if(!cycle){
                            // The redesigned canvas (BatchSix testEditor): New files a
                            // document at once and opens the editor; the title and the
                            // body take generated text (UIA SetValue and typed
                            // characters: no text service in hidden runs); the writes
                            // drain through the shared utility executor.
                            auto& canvas=archive->canvas();
                            need(canvas.displayedPage().kind==modules::ArchiveCanvas::PageKind::list,"Archive opens on its list page");
                            need(canvas.performAccessibilityAction("new",time+.72),"Archive New is an accessible control");present(time+.73,true);
                            utility->waitIdle();utility->drain();archiveService->queueCapacityAvailable();present(time+1.1,true);
                            need(archiveService->state().selected().has_value()&&canvas.displayedPage().kind==modules::ArchiveCanvas::PageKind::editor,"New creates an Uncategorized document and opens it without a category menu");
                            // The editor page lands on the Context's shared deadlines (the sub-page swap).
                            double editorAt=time+1.1;for(unsigned n=0;n<40&&canvas.transitioning();++n){editorAt+=1./60;(void)designOverlay->deadline(editorAt);present(editorAt,true);}
                            need(!canvas.transitioning(),"The Archive editor page lands");
                            need(canvas.setAccessibilityText("title","A",editorAt+.02),"The Archive title takes generated text");
                            need(canvas.performAccessibilityAction("body",editorAt+.03)&&canvas.bodyArea()&&canvas.bodyArea()->isFocused(),"The Archive body takes the focus");
                            need(archive->key({app::KeyKind::character,'B'},editorAt+.04),"The Archive body accepts generated plain text");
                            need(archive->finishEditing(editorAt+.06),"Hidden Archive editors commit without a native text manager");need(archiveService->flush(),"Archive fixture writes finish through the shared utility executor");
                            present(editorAt+.2,true);need(archiveService->state().selected()->title=="A"&&archiveService->state().selected()->body=="B","Archive persisted state retains the generated title and body");
                        }
                    }
                    if(module==core::Module::clipboard&&clipboardCanvas){
                        // The design owner projects the box; the wheel scrolls the cards (12 px a line).
                        const auto target=static_cast<tools::DesignModuleOwner&>(*clipboardModuleOwner).core().clientRect({295,300,0,0});need(target.has_value(),"Clipboard scroll target projects");
                        const auto offset=[&]{const auto areas=clipboardCanvas->page().scrollAreas();return areas.empty()?0.:areas.front()->offset();};
                        for(unsigned step=0;step<24;++step){const double atTime=time+.7+double(step)*.04;const auto previous=offset();need(clipboardModuleOwner->wheel({target->x,target->y,step<12?-1.:1.,false,0,3},atTime),"Clipboard consumes the projected wheel input");present(atTime,true);scrollChanges+=offset()!=previous;const auto usage=rasterizer.stats();peakEntries=std::max(peakEntries,usage.entries);peakBytes=std::max(peakBytes,usage.resourceBytes);}
                        need(scrollChanges>=12&&offset()==0,"Clipboard moves through cards and returns to the top");
                    }
                    // Reader peers in the first cycle, with the plain-text book: a
                    // PDF page rendered late in the run leaves Windows.Data.Pdf's
                    // own D3D device to an idle timer, which still runs at process
                    // exit (README checkpoint 124, "Found while integrating").
                    if(module==core::Module::reader&&reader&&cycle==0)
                        peerProbe(core::Module::reader,readerModuleOwner.get(),{{"settings",[&]{return reader->capturesPointer();}},{"settings",[&]{return !reader->capturesPointer();}}});
                    if(module==core::Module::workMode&&workMode&&workModeCanvas&&cycle==0){
                        // The custom duration field (a design text field): the I-beam over
                        // it while it edits, through the owner and the host's WM_SETCURSOR
                        // route; the source cursor beside it and once it closes.
                        double workStart=time+.66;present(workStart,true);
                        auto&owner=static_cast<tools::DesignModuleOwner&>(*workModeModuleOwner);
                        // A click on the Custom preset segment through the owner's own pointer route.
                        const endfield::modules::design::Control*customPreset{};
                        for(const auto*c:workModeCanvas->page().controls())if(c->id()=="workMode.preset:3")customPreset=c;
                        const auto preset=customPreset?owner.core().clientRect(customPreset->rect(workModeCanvas->root())):std::nullopt;
                        need(bool(preset),"Work Mode shows its Custom preset");
                        const double px=preset->x+preset->width/2,py=preset->y+preset->height/2;
                        need(workModeModuleOwner->pointer({PointerKind::down,PointerButton::left,px,py},workStart+.002),"The Custom preset takes the press");
                        (void)workModeModuleOwner->pointer({PointerKind::up,PointerButton::left,px,py},workStart+.004);
                        for(unsigned n=1;n<=6;++n)present(workStart+.005+double(n)/60,true);
                        auto&custom=workModeCanvas->customField();
                        need(workModeCanvas->editingCustom()&&custom.editing(),"Work Mode opens its custom duration field");
                        const auto field=owner.core().clientRect(custom.rect(workModeCanvas->root()));
                        const auto beside=owner.core().clientRect({20,240,0,0});
                        const core::Point center=field?core::Point{field->x+field->width/2,field->y+field->height/2}:core::Point{};
                        hostCheck(field&&workModeModuleOwner->cursorAt(center)==std::optional(ModuleCursor::text),"Work Mode answers the I-beam over its open duration field");
                        // A pinned Notes card above the field would rightly keep the source cursor.
                        if(field&&!notes->covers(center))hostCheck(cursorAt(center)==ModuleCursor::text,"The host's cursor route shows the I-beam over the open duration field");
                        hostCheck(beside&&!workModeModuleOwner->cursorAt({beside->x,beside->y})&&cursorAt({beside->x,beside->y})==ModuleCursor::source,"The source cursor stays beside the open field");
                        custom.endEditing(false);present(workStart+.13,true);
                        hostCheck(!custom.editing()&&!workModeModuleOwner->cursorAt(center)&&cursorAt(center)==ModuleCursor::source,"Closing the field restores the source cursor");
                        // Reopened through the Custom segment, the field is an Edit peer under
                        // the HUD root; SetValue commits it (MODS-734).
                        // A direct canvas call is no owner entry point: the context's editor host
                        // follows this owner first (as DesignOwnerCore's UIA invoke does), so the
                        // rebuilt field registers with Work Mode's editors, not the last owner's.
                        owner.core().bindEditorHost();
                        need(workModeCanvas->performAccessibilityAction("workMode.preset:3",workStart+.131)&&workModeCanvas->editingCustom(),"Work Mode reopens its custom duration field through the Custom segment");
                        present(workStart+.135,true);
                        {HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                         ComPtr<IRawElementProviderFragment>editor;
                         for(std::size_t n=0;n<workModeModuleOwner->automationCount()&&!editor;++n){ComPtr<IRawElementProviderFragment>f;
                             if(SUCCEEDED(workModeModuleOwner->automationChild(n,&f))&&f&&textProperty(f.Get(),UIA_AutomationIdPropertyId)=="workMode.custom")editor=f;}
                         ComPtr<IRawElementProviderSimple>simple;ComPtr<IUnknown>pattern;ComPtr<IValueProvider>value;VARIANT type;VariantInit(&type);
                         const bool edit=editor&&SUCCEEDED(editor.As(&simple))&&SUCCEEDED(simple->GetPropertyValue(UIA_ControlTypePropertyId,&type))&&type.vt==VT_I4&&type.lVal==UIA_EditControlTypeId;
                         VariantClear(&type);
                         hostCheck(edit&&SUCCEEDED(simple->GetPatternProvider(UIA_ValuePatternId,&pattern))&&pattern&&SUCCEEDED(pattern.As(&value))&&value->SetValue(L"0:07")==S_OK,
                             "Work Mode's custom duration field is an Edit peer whose value commits");
                         uia.disconnectOwners();uia.shutdown();}
                        present(workStart+.14,true);
                        need(!workModeCanvas->editingCustom()&&workMode->snapshot(workStart+.14).duration==7,"A committed custom duration sets the countdown (Custom 0:07)");
                        workStart+=.2;
                        // Drive the host's one Work Mode controller through its accessible
                        // controls so areas observing it (Personal Profile lifetime hours)
                        // receive real checkpoints in hidden coverage.
                        // Frames run the shared design deadlines first (the page swap lands on one).
                        const auto frame=[&](double t){if(const auto wake=designOverlay->nextWakeTime(t);wake&&*wake<=t)onDeadline(t);present(t,true);};
                        frame(workStart);
                        need(workModeCanvas->performAccessibilityAction("workMode.kind:1",workStart),"Work Mode switches to the stopwatch through its mode tab");
                        for(unsigned n=1;n<=24;++n)frame(workStart+double(n)/60);
                        need(workModeCanvas->performAccessibilityAction("workMode.primary",workStart+.4),"Work Mode starts the stopwatch through its accessible primary button");
                        for(unsigned n=1;n<=30;++n)frame(workStart+.4+double(n)/60);
                        const double stop=workStart+1;
                        need(workModeCanvas->performAccessibilityAction("workMode.primary",stop)&&workMode->snapshot(stop).phase==endfield::modules::WorkModePhase::paused&&workMode->trackedWorkSeconds(stop)>0,"The stopwatch pauses with tracked time");
                        present(stop+.01,true);
                    }
                    if(auto*area=areaFor(registry.presenter(module)))runArea(*area,module,cycle,time+.7);
                }
                catch(const std::exception&e){const auto usage=rasterizer.stats();const auto&shown=notes->modulePresentation();
                    throw std::runtime_error("Combined isolated module "+std::string(core::moduleIdentifier(module))+" cycle="+std::to_string(cycle)+" selected="+std::string(core::moduleIdentifier(notes->selected()))+
                        " current="+std::string(core::moduleIdentifier(shown.current.module))+" transitioning="+std::to_string(shown.transitioning)+" pending="+(pendingModule?std::string(core::moduleIdentifier(*pendingModule)):std::string("none"))+
                        " visible="+std::to_string(session->phase()!=core::VisibilityPhase::concealed)+" entries="+std::to_string(usage.entries)+" bytes="+std::to_string(usage.resourceBytes)+": "+e.what());}
                const bool areaModule=std::find(areaModules.begin(),areaModules.end(),module)!=areaModules.end();
                const auto usage=rasterizer.stats();(areaModule?areaModuleResults:moduleResults).push_back(Json::Object{{"module",std::string(core::moduleIdentifier(module))},{"cycle",int(cycle)},{"rasterEntries",std::int64_t(usage.entries)},{"rasterBytes",std::int64_t(usage.resourceBytes)},{"scrollChanges",std::int64_t(scrollChanges)},{"scrollPeakEntries",std::int64_t(peakEntries)},{"scrollPeakBytes",std::int64_t(peakBytes)}});
                if(module==modules.back()){
                    if(retainedCycle&&!(usage.entries==retainedCycle->entries&&usage.resourceBytes==retainedCycle->resourceBytes)){
                        // Name the growth: every module step's usage of the last two cycles.
                        std::string steps;for(const auto&row:moduleResults)if(row["cycle"].integer()+1>=int(cycle))steps+=" "+row["module"].string()+"@"+std::to_string(row["cycle"].integer())+"="+std::to_string(row["rasterEntries"].integer())+"/"+std::to_string(row["rasterBytes"].integer());
                        need(false,("Repeated combined module cycles retain no extra raster resources (entries "+std::to_string(retainedCycle->entries)+"->"+std::to_string(usage.entries)+", bytes "+
                            std::to_string(retainedCycle->resourceBytes)+"->"+std::to_string(usage.resourceBytes)+";"+steps+")").c_str());}
                    // Reader intentionally adds a second (PDF) book on cycle1.
                    // Compare after that fixed input set has been exercised;
                    // the extra book changes library/control text legitimately.
                    if(!reader||cycle>0)retainedCycle=usage;
                    // Once per cycle every area also receives a module-less step.
                    for(auto&area:externalModules)runArea(area,std::nullopt,cycle,time+1.9);
                }time=std::max(time,areaLatest);time+=2;
            }
            // Module self-repair (1.3.1): an owner the registry disabled comes
            // back, rebuilt through its construction, when its module is opened
            // again, at most moduleRepairLimit times per run; each failure and
            // rebuild leaves a record, and a rebuild leaks no canvas, raster
            // entry or registry slot. The throw is injected here with the
            // registry's isolation on, as production isolates owners.
            if(activity&&activityModuleOwner){
                if(!failureLog){failureLog=std::make_unique<ModuleFailureLog>(args.dataRoot/"Diagnostics"/"module-failures.txt");registry.setFailureObserver([this](const ModuleFailure&f){recordModuleFailure(f);});}
                const auto settleOn=[&](core::Module module,double seconds){selectModule(module,time);const unsigned n=unsigned(std::ceil(seconds*30));for(unsigned f=0;f<n;++f){time+=1./30;(void)designOverlay->deadline(time);present(time,true);}};
                const auto fail=[&]{const bool isolating=registry.isolating();registry.setIsolation(true);
                    (void)registry.guard(*activityModuleOwner,[]{throw std::runtime_error("Synthetic Activity failure");},"frame");registry.setIsolation(isolating);
                    need(!registry.enabled(*activityModuleOwner)&&!registry.presenter(core::Module::activityMonitor),"The injected throw disables Activity's owner");};
                const auto drawn=[&]{auto*owner=registry.presenter(core::Module::activityMonitor);return owner&&!owner->entries(core::Module::activityMonitor).empty()&&activity->canvas()&&activity->canvas()->isActive();};
                const auto repairs=[&]{for(auto&r:moduleRepairs)if(r.module==core::Module::activityMonitor)return &r;need(false,"Activity is listed for repair");return (ModuleRepair*)nullptr;};
                settleOn(core::Module::storage,.3);settleOn(core::Module::activityMonitor,1);
                need(drawn(),"Activity draws before the injected failure");
                const auto canvases=designOverlay->context().canvases().size();const auto entries=rasterizer.stats().entries;const auto slots=registry.size();const auto routes=utility->stats();
                for(unsigned round=1;round<=moduleRepairLimit;++round){
                    fail();settleOn(core::Module::storage,.3);settleOn(core::Module::activityMonitor,1);
                    {auto*shown=registry.presenter(core::Module::activityMonitor);
                     const auto state="(rebuild "+std::to_string(round)+": rebuilds "+std::to_string(repairs()->rebuilds)+", enabled "+std::to_string(activityModuleOwner&&registry.enabled(*activityModuleOwner))+", presenter "+std::to_string(shown!=nullptr)+
                        ", entries "+std::to_string(shown?shown->entries(core::Module::activityMonitor).size():0)+", canvas "+std::to_string(activity->canvas()!=nullptr)+", active "+std::to_string(activity->canvas()&&activity->canvas()->isActive())+", selected "+std::string(core::moduleIdentifier(notes->selected()))+")";
                     need(registry.enabled(*activityModuleOwner)&&drawn()&&repairs()->rebuilds==round,("Reopened, the disabled Activity is rebuilt and draws its content "+state).c_str());}
                    need(activity->state().appSnapshot().items.size()==18,"A rebuild keeps the module's readings (its data service stays)");
                    need(designOverlay->context().canvases().size()==canvases&&registry.size()==slots,"A rebuild leaves no extra canvas or registry slot");
                    need(rasterizer.stats().entries<=entries,("A rebuild holds no more raster entries than the owner it replaced ("+std::to_string(rasterizer.stats().entries)+" of "+std::to_string(entries)+")").c_str());
                    need(utility->stats().pending==routes.pending,"A rebuild leaves no queued work behind");}
                fail();settleOn(core::Module::storage,.3);settleOn(core::Module::activityMonitor,.5);
                need(!registry.enabled(*activityModuleOwner)&&!registry.presenter(core::Module::activityMonitor)&&repairs()->capped&&repairs()->rebuilds==moduleRepairLimit,"Past the cap the failing Activity stays off (no rebuild loop)");
                settleOn(core::Module::storage,.3);settleOn(core::Module::activityMonitor,.3);
                need(repairs()->rebuilds==moduleRepairLimit,"Reopening past the cap rebuilds nothing more");
                {const auto text=ehud::data::detail::readFile(failureLog->path(),ModuleFailureLog::maximumBytes).value_or(std::string());
                 const auto count=[&](std::string_view what){std::size_t n{};for(auto at=text.find(what);at!=std::string::npos;at=text.find(what,at+1))++n;return n;};
                 need(count("message: Synthetic Activity failure\n")==moduleRepairLimit+1&&count("message: rebuilt after a failure (")==moduleRepairLimit&&count("message: stopped: rebuilt ")==1&&count("operation: repair\n")==moduleRepairLimit+1,
                     "module-failures.txt records every failure, every rebuild and the stop at the cap");}
                // Coverage only: lift the cap once so the checks below find Activity as before.
                repairs()->rebuilds=0;repairs()->capped=false;settleOn(core::Module::storage,.3);settleOn(core::Module::activityMonitor,1);
                need(registry.enabled(*activityModuleOwner)&&drawn(),"Activity runs again for the remaining coverage");
                time+=1;
            }
            // RC 140 report (not reproduced): starting a Work Mode countdown or
            // switching an Event Log tab hid Work Mode, Event Log, Personal ID,
            // Account binding, the sanity wallet and Power. After both triggers,
            // through the owners' pointer route, every module still has its
            // enabled owner and visible draws (at least half of those before the
            // triggers), and the shell's sanity wallet, red power button, ID card and
            // clock are hit-tested where they are drawn. Run before and after the
            // Recording mode switches below.
            std::map<core::Module,std::size_t> pagesBefore;
            const auto checkPages=[&](const char*pass){
                if(!workModeCanvas||!eventLogCanvas||!workModeModuleOwner||!eventLogModuleOwner)return;
                const auto began=Clock::now();
                const auto frames=[&](double seconds){const unsigned n=unsigned(std::ceil(seconds*15));for(unsigned f=1;f<=n;++f){const double t=time+double(f)/15;
                    if(designOverlay)if(const auto wake=designOverlay->nextWakeTime(t);wake&&*wake<=t)(void)designOverlay->deadline(t);present(t,true);}time+=double(n)/15+.001;};
                // A design control pressed and released through its owner (DesignOwnerCore::pointer).
                const auto click=[&](const std::unique_ptr<ModuleOwner>&owner,endfield::modules::design::Canvas&canvas,std::string_view id){
                    const endfield::modules::design::Control*control{};for(const auto*c:canvas.page().controls())if(c->id()==id)control=c;
                    need(control!=nullptr,("The "+std::string(id)+" control is on its page").c_str());
                    const auto r=static_cast<tools::DesignModuleOwner&>(*owner).core().clientRect(control->rect(canvas.root()));need(r.has_value(),"The control projects");
                    const double x=r->x+r->width/2,y=r->y+r->height/2;
                    need(owner->pointer({PointerKind::down,PointerButton::left,x,y},time+.001),("The "+std::string(id)+" press reaches its owner").c_str());
                    (void)owner->pointer({PointerKind::up,PointerButton::left,x,y},time+.003);time+=.004;};
                // Each module's visible draws before the first triggers (the second pass reuses them).
                const auto visibleDraws=[&](core::Module m){std::size_t n{};if(auto*o=registry.presenter(m))for(const auto&e:o->entries(m))if(e.scene)for(const auto&d:e.scene->draws())n+=d.opacity>.01f;return n;};
                if(pagesBefore.empty())for(const auto module:modules){selectModule(module,time);frames(.4);pagesBefore[module]=visibleDraws(module);}
                using Phase=endfield::modules::WorkModePhase;
                selectModule(core::Module::workMode,time);frames(.5);
                if(workMode->snapshot(time).phase!=Phase::idle){click(workModeModuleOwner,*workModeCanvas,"workMode.reset");frames(.2);}
                if(workMode->snapshot(time).kind!=endfield::modules::WorkModeKind::countdown){click(workModeModuleOwner,*workModeCanvas,"workMode.kind:0");frames(.5);}
                click(workModeModuleOwner,*workModeCanvas,"workMode.preset:1");frames(.2);
                click(workModeModuleOwner,*workModeCanvas,"workMode.primary");
                need(workMode->snapshot(time).phase==Phase::running&&workMode->snapshot(time).kind==endfield::modules::WorkModeKind::countdown,"The Work Mode countdown starts through its owner");
                frames(.3);
                selectModule(core::Module::eventLog,time);frames(.5);
                click(eventLogModuleOwner,*eventLogCanvas,"eventLog.filter:1");frames(.5);
                need(!eventLogCanvas->transitioning()&&eventLogCanvas->filter()==endfield::modules::EventLogFilter(1),"The Event Log tab switch lands");
                // Event Log lists fewer rows on that tab: its own expectation is the landed page.
                const auto tabDraws=visibleDraws(core::Module::eventLog);need(tabDraws>0,"The Event Log tab shows its page");
                std::string parts;std::vector<core::Point>wallet;
                for(const auto module:modules){
                    const std::string id(core::moduleIdentifier(module));
                    selectModule(module,time);frames(.4);
                    need(registry.presenter(module)!=nullptr,("After a countdown and a tab switch "+id+" keeps its enabled owner").c_str());
                    const auto draws=visibleDraws(module);
                    const std::size_t expected=module==core::Module::eventLog?tabDraws:pagesBefore[module];
                    if(expected>0)need(draws*2>=expected,("After a countdown and a tab switch "+id+" keeps its visible draws ("+std::to_string(expected)+" -> "+std::to_string(draws)+")").c_str());
                    // The shell parts: what takes a press across a grid (owners, the clock, source buttons), and pixels drawn there.
                    const auto*sample=session->currentFrame();need(sample&&sample->sourceFrame,"The shell has a source frame");
                    const auto vp=sample->camera.projection*sample->camera.view;const core::Rect viewport{0,0,metrics.width,metrics.height};
                    std::map<std::string,std::vector<core::Point>>hits;
                    for(unsigned gy=0;gy<30;++gy)for(unsigned gx=0;gx<48;++gx){const core::Point p{(gx+.5)*metrics.width/48,(gy+.5)*metrics.height/30};
                        if(auto*o=registry.first(ModuleRegistry::Chain::pointer,[&](ModuleOwner&owner,const ModuleRouting&){return owner.covers(p);},"page probe")){if(o->name()=="account"&&(module!=core::Module::account||std::find(wallet.begin(),wallet.end(),p)!=wallet.end()))hits["wallet"].push_back(p);continue;}
                        if(clockPoint(p)){hits["clock"].push_back(p);continue;}
                        const auto button=sample->sourceFrame->buttonAt(p,vp,viewport);if(!button)continue;
                        if(quitButtons.contains(*button)){hits["power"].push_back(p);continue;}
                        const auto action=session->actions().find(*button);if(action==session->actions().end())continue;
                        for(const auto&entry:contentCatalog->entries())if(entry.action==action->second&&entry.target=="profile")hits["idCard"].push_back(p);}
                    // On Account the page is the account owner's too: the wallet where it was on the other modules.
                    if(module!=core::Module::account)wallet=hits["wallet"];
                    const auto image=renderer.readback();
                    for(const char*part:{"wallet","power","idCard","clock"}){const auto&points=hits[part];
                        need(!points.empty(),("After a countdown and a tab switch on "+id+" the shell's "+part+" is hit-tested").c_str());
                        // Drawn: a bright pixel (any channel >= 96) beside a point that hits it.
                        bool drawn=false;for(const auto&p:points){const int cx=int(p.x*metrics.scale),cy=int(p.y*metrics.scale);
                            for(int y=std::max(0,cy-6);y<=std::min(int(image.height)-1,cy+6)&&!drawn;++y)for(int x=std::max(0,cx-6);x<=std::min(int(image.width)-1,cx+6)&&!drawn;++x){
                                const auto*q=&image.pixels[std::size_t(y)*image.rowBytes+std::size_t(x)*4];drawn=std::max({q[0],q[1],q[2]})>=96;}
                            if(drawn)break;}
                        need(drawn,("After a countdown and a tab switch on "+id+" the shell's "+part+" is drawn").c_str());}
                    parts+=" "+id+"="+std::to_string(draws);
                }
                // Back to the state the coverage found: the first tab, Work Mode idle.
                selectModule(core::Module::eventLog,time);frames(.4);click(eventLogModuleOwner,*eventLogCanvas,"eventLog.filter:0");frames(.5);
                selectModule(core::Module::workMode,time);frames(.4);click(workModeModuleOwner,*workModeCanvas,"workMode.reset");frames(.2);
                need(workMode->snapshot(time).phase==Phase::idle,"The countdown resets");
                pageVisibility.push_back(Json::Object{{"pass",std::string(pass)},{"milliseconds",milliseconds(began)},{"visibleDraws",parts}});
                time+=1;};
            checkPages("built");
            // Recording mode switched from Settings > Display once every module
            // has been built (rc139: "a freeze when turning on and off recording
            // mode"). Each switch is timed on this thread from the toggle's press
            // through the frame that applies it and the frames that follow.
            if(settingsUI&&designOverlay){
                selectModule(core::Module::display,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                auto&display=settingsUI->canvas(core::Module::display);Json::Array toggles;
                for(const char*id:{"recording","recording","recording","recording","bootLog","bootLog"}){
                    const bool recordingBefore=configuration.recordingMode();
                    const auto raster0=rasterizer.stats();const auto pages0=designOverlay->context().pagesBuilt();
                    const auto t0=Clock::now();
                    const bool pressed=display.performAccessibilityAction(id,time);
                    const double pressMs=milliseconds(t0);
                    const auto t1=Clock::now();present(time,true);const double frameMs=milliseconds(t1);
                    const auto pages1=designOverlay->context().pagesBuilt();const auto raster1=rasterizer.stats();
                    double settleMax=0;for(unsigned frame=1;frame<=60;++frame){const double t=time+double(frame)/60;if(const auto wake=designOverlay->nextWakeTime(t);wake&&*wake<=t)(void)designOverlay->deadline(t);const auto f0=Clock::now();present(t,true);settleMax=std::max(settleMax,milliseconds(f0));}
                    need(pressed,"The Display switch presses like its click");
                    if(std::string_view(id)=="recording"){need(configuration.recordingMode()!=recordingBefore,"The Recording mode switch changes the preference");
                        // The work bound (rc139 froze ~100-150 ms: every built canvas re-rendered and
                        // the shown page rasterized whole): one page, its changed surfaces, the toast.
                        hostCheck(pages1-pages0<=1&&raster1.rasterizations-raster0.rasterizations<=48,"A Recording mode switch builds only the shown page and rasterizes only what changed ("+
                            std::to_string(pages1-pages0)+" pages, "+std::to_string(raster1.rasterizations-raster0.rasterizations)+" rasterizations)");}
                    toggles.push_back(Json::Object{{"switch",std::string(id)},{"recording",configuration.recordingMode()},{"pressMs",pressMs},{"frameMs",frameMs},{"settleMaxFrameMs",settleMax},
                        {"pagesBuilt",std::int64_t(pages1-pages0)},{"rasterizations",std::int64_t(raster1.rasterizations-raster0.rasterizations)},{"textLayouts",std::int64_t(raster1.textLayoutsCreated-raster0.textLayoutsCreated)},
                        {"settleRasterizations",std::int64_t(rasterizer.stats().rasterizations-raster1.rasterizations)}});
                    time+=2;
                }
                recordingToggle=std::move(toggles);
            }
            checkPages("afterRecording");
            // 24 synthetic files beside this run's own Shelf data root (never a user file).
            const auto syntheticShelfFiles=[&]{
                const auto folder=args.shelfDataRoot.parent_path()/"freeze-probe-files";std::filesystem::create_directories(folder);
                std::vector<std::string> paths;
                for(unsigned n=1;n<=24;++n){char name[32];std::snprintf(name,sizeof name,"Synthetic %02u.txt",n);const auto file=folder/name;
                    {std::ofstream out(file,std::ios::binary);out<<"Synthetic freeze probe file "<<n<<"\n";}
                    const auto utf8=file.u8string();paths.emplace_back(reinterpret_cast<const char*>(utf8.data()),utf8.size());}
                return paths;};
            // Action timing (the owner's "slight freeze" on Work Mode start/pause
            // and Shelf selection, and the other in-place changes of a shown
            // canvas): with every module built, each action runs through the path
            // a click takes (the canvas's pointer calls in box px, which the owner
            // makes after unprojecting), the owner's key route or the accessible
            // invoke, on this thread. Timed: the action itself and the frame that
            // applies it (scene sync and rasterization), then the worst frame of
            // the following second (staged sub-page swaps land at 130 ms). Counted:
            // pages built (Context::pagesBuilt), rasterizations and text layouts,
            // for the action's frame and for the whole second.
            if(designOverlay){
                namespace dz=modules::design;
                auto&designContext=designOverlay->context();
                const auto frameAt=[&](double t){if(const auto wake=designOverlay->nextWakeTime(t);wake&&*wake<=t)onDeadline(t);present(t,true);};
                const auto canvasOf=[&](core::Module m)->dz::Canvas*{for(auto*c:designContext.canvases())if(c->module()==m)return c;return nullptr;};
                const auto findIn=[](dz::Canvas&c,std::string_view id)->dz::Control*{
                    for(auto*x:c.page().controls())if(x->id()==id)return x;
                    if(c.showsHeader())for(auto*x:c.header().controls())if(x->id()==id)return x;
                    return nullptr;};
                // The owner a press reaches binds the Context's editor host first (its text fields).
                const auto bindOwner=[&](core::Module m,double t){auto*o=registry.presenter(m);if(!o)return;
                    if(auto*design=dynamic_cast<tools::DesignModuleOwner*>(o)){design->core().bindEditorHost();return;}
                    (void)o->pointer({PointerKind::move,PointerButton::none,metrics.width/2,metrics.height/2},hostTime(t));};
                const auto press=[&](core::Module m,std::string_view id,bool toggle,double t)->bool{
                    auto*c=canvasOf(m);if(!c)return false;auto*x=findIn(*c,id);if(!x||!x->enabled())return false;
                    const auto r=x->rect(c->root());const dz::Point p{r.x+r.width/2,r.y+r.height/2};
                    bindOwner(m,t);
                    // Scrolled out of view or drawn transparent (Clipboard's row actions until
                    // hovered): the accessible invoke, the call its click makes.
                    if(!dz::isVisible(x->layer(),c->root())||!dz::isUnclipped(x->layer(),p,c->root()))return c->performAccessibilityAction(id,t);
                    dz::PointerInput input;input.point=p;input.control=toggle;
                    c->pointerMoved(p,false,t);const bool down=c->pointerDown(p,input,t);c->pointerMoved(p,true,t);c->pointerUp(p,t);c->pointerMoved(p,false,t);
                    return down;};
                const auto keyTo=[&](core::Module m,std::uint32_t virtualKey,bool shift,double t)->bool{
                    auto*c=canvasOf(m);if(!c)return false;bindOwner(m,t);
                    if(auto*design=dynamic_cast<tools::DesignModuleOwner*>(registry.presenter(m)))return design->core().key({KeyKind::down,virtualKey},shift?4u:0u,t);
                    dz::KeyInput k;k.virtualKey=virtualKey;k.shift=shift;return c->keyDown(k,t);};
                const auto showModule=[&](core::Module m)->dz::Canvas*{auto*o=registry.presenter(m);if(!o||!registry.enabled(*o))return nullptr;
                    selectModule(m,time);for(unsigned f=0;f<30;++f)frameAt(time+double(f)/45);time+=1;
                    auto*c=canvasOf(m);return c&&c->isActive()&&!c->transitioning()?c:nullptr;};
                const auto settleFor=[&](unsigned frames){for(unsigned f=1;f<=frames;++f)frameAt(time+double(f)/30);time+=double(frames)/30+.05;drainUtility(time);frameAt(time);time+=.05;};
                Json::Array timings;
                // Work bounds over the action's second (pages built, rasterizations): see
                // the measurement in the commit that set them. The old code builds the
                // same pages with new layer ids, so every part rasterizes again: Work
                // Mode's 47-63 surfaces, the Shelf's 213-259.
                // Work Mode (rc140: the whole page, 47-63 surfaces, 45-78 ms): the state label
                // and dot, the primary button, the tab lock, the custom field or the presets,
                // a lap row and the custom toast rasterize again, at most 16 measured.
                // The Shelf (rc140: 213-259 surfaces, 230-300 ms): the card (14 surfaces), the
                // tiles whose selection changed, the drop ring; at most 34 measured.
                const std::map<std::string,std::pair<std::int64_t,std::int64_t>,std::less<>> bounds{
                    {"workMode.preset30",{1,24}},{"workMode.start",{1,24}},{"workMode.pause",{1,24}},{"workMode.resume",{1,24}},{"workMode.reset",{1,24}},
                    {"workMode.customOpen",{1,24}},{"workMode.customCommit",{1,24}},{"workMode.lap",{1,24}},
                    {"fileShelf.selectOne",{1,48}},{"fileShelf.selectAnother",{1,48}},{"fileShelf.ctrlToggle",{1,48}},{"fileShelf.shiftExtend",{0,48}},
                    {"fileShelf.selectFromMany",{1,48}},{"fileShelf.deselect",{1,48}},
                    // Add, remove and Clear lay the tiles out again (the Mac's pages): loose bounds.
                    {"fileShelf.addOne",{1,200}},{"fileShelf.removeOne",{1,160}},{"fileShelf.removeThree",{1,160}},{"fileShelf.clear",{1,64}},
                    // Group b4. Calendar (rc140: a selection to or from today loaded the whole month
                    // part, 191-193 surfaces, 68-80 ms): the two cells and the events column, at most
                    // 20 measured. Reopened pop-overs and menus, rows back in a list (rc140: the month
                    // picker 61, How to play 16 large, the Font menu 456, Home 90, All 92): their kept
                    // scenes, nothing rasterized. The Font menu's first opening: the rows near its
                    // list only (48 measured). The reveal: the revealed text, the field and the button.
                    {"calendar.daySelect",{1,24}},{"calendar.daySelectAgain",{1,24}},{"calendar.todayButton",{1,24}},{"calendar.dayOffToday",{1,24}},
                    {"calendar.arrowRight",{1,24}},{"calendar.plateOpen",{1,32}},{"calendar.plateClose",{1,32}},{"calendar.monthPickerAgain",{0,4}},{"calendar.todayAfterMonths",{1,24}},
                    {"eventLog.filterAll",{1,40}},{"eventLog.home",{0,8}},{"reader.fontMenu",{0,64}},{"reader.fontMenuAgain",{0,4}},
                    {"minigame.rulesAgain",{0,4}},{"archive.unlockReveal",{0,40}},
                    // Group b3. Settings (rc140: every built Settings canvas, 4, rebuilt per
                    // click, 8 for a language): the shown page only, once; a language once,
                    // in it. Personal ID: the inline editor joins the card as its own part
                    // (rc140: the card's 66 surfaces); a commit or the date kind loads the
                    // card, one part so that it fades as one image (59-73 surfaces), built
                    // once.
                    {"display.themeSwatch",{2,48}},{"display.themeSwatchBack",{2,48}},{"display.appIconTile",{1,8}},
                    {"system.languagePick",{1,512}},{"system.languageBack",{1,512}},{"system.languageResolved",{1,512}},{"system.languageResolvedBack",{1,512}},
                    {"profile.fieldCommit",{1,96}},{"profile.fieldBegin",{0,8}},{"profile.dateKind",{1,80}},{"profile.dateKindBack",{1,80}}};
                // The most rasterizations on one frame after the action's (deterministic counts):
                // later work comes a tile per frame (the other layout's tiles; an add at most 14
                // measured, a selection 9), or as the page a Clear builds once its tiles faded
                // (22), never as a burst moved off the click (every tile of a layout at once).
                const std::map<std::string,std::int64_t,std::less<>> frameBounds{
                    {"fileShelf.addOne",24},{"fileShelf.selectOne",16},{"fileShelf.selectAnother",16},{"fileShelf.ctrlToggle",16},{"fileShelf.shiftExtend",16},
                    {"fileShelf.selectFromMany",16},{"fileShelf.deselect",16},{"fileShelf.removeOne",16},{"fileShelf.removeThree",16},{"fileShelf.clear",48}};
                const bool enforceBounds=true;
                const auto timeAction=[&](core::Module m,const char*name,const std::function<bool(double)>&act){
                    drainUtility(time);frameAt(time);time+=.05;
                    const auto raster0=rasterizer.stats();const auto pages0=designContext.pagesBuilt();
                    const auto t0=Clock::now();const bool done=act(time);const double actionMs=milliseconds(t0);
                    const auto t1=Clock::now();frameAt(time);const double frameMs=milliseconds(t1);
                    const auto pages1=designContext.pagesBuilt();const auto raster1=rasterizer.stats();
                    double settleMax=0;std::int64_t settleRasterMax=0;
                    const auto settleFrame=[&](double t){const auto r0=rasterizer.stats().rasterizations;const auto f0=Clock::now();frameAt(t);
                        settleMax=std::max(settleMax,milliseconds(f0));settleRasterMax=std::max(settleRasterMax,std::int64_t(rasterizer.stats().rasterizations-r0));};
                    for(unsigned f=1;f<=15;++f)settleFrame(time+double(f)/15);
                    // Completions of the action's utility work (saves) arrive as the message loop would deliver them.
                    time+=1;drainUtility(time);settleFrame(time+.01);
                    const auto pages2=designContext.pagesBuilt();const auto raster2=rasterizer.stats();
                    // Work Mode, the Shelf and every bounded action carry the regression bounds:
                    // they must run (a bound over an action that did nothing passes vacuously).
                    const auto key=std::string(core::moduleIdentifier(m))+"."+name;
                    if(m==core::Module::workMode||m==core::Module::fileShelf||bounds.contains(key))need(done,("The timed action "+key+" ran").c_str());
                    timings.push_back(Json::Object{{"module",std::string(core::moduleIdentifier(m))},{"action",std::string(name)},{"ran",done},
                        {"actionMs",actionMs},{"frameMs",frameMs},{"clickFrameMs",actionMs+frameMs},{"settleMaxFrameMs",settleMax},{"settleMaxFrameRasterizations",settleRasterMax},
                        {"pagesBuilt",std::int64_t(pages1-pages0)},{"rasterizations",std::int64_t(raster1.rasterizations-raster0.rasterizations)},
                        {"textLayouts",std::int64_t(raster1.textLayoutsCreated-raster0.textLayoutsCreated)},
                        {"secondPagesBuilt",std::int64_t(pages2-pages0)},{"secondRasterizations",std::int64_t(raster2.rasterizations-raster0.rasterizations)},
                        {"secondTextLayouts",std::int64_t(raster2.textLayoutsCreated-raster0.textLayoutsCreated)}});
                    if(const auto bound=bounds.find(key);bound!=bounds.end()){
                        // A bound holds only for an action that ran (a renamed control or a broken setup does nothing, within any bound).
                        hostCheck(done,"The timed action "+key+" ran");
                        const auto pages=std::int64_t(pages2-pages0),rasters=std::int64_t(raster2.rasterizations-raster0.rasterizations);
                        const bool within=pages<=bound->second.first&&rasters<=bound->second.second;
                        timings.back()["withinBound"]=within;
                        if(enforceBounds)hostCheck(within,"The timed action "+key+" stays within its work bound ("+std::to_string(pages)+" of "+std::to_string(bound->second.first)+
                            " pages, "+std::to_string(rasters)+" of "+std::to_string(bound->second.second)+" rasterizations)");
                    }
                    if(const auto bound=frameBounds.find(key);bound!=frameBounds.end()){
                        const bool within=settleRasterMax<=bound->second;timings.back()["settleWithinBound"]=within;
                        if(enforceBounds)hostCheck(within,"The timed action "+key+" spreads its later work over frames ("+std::to_string(settleRasterMax)+" of "+std::to_string(bound->second)+" rasterizations on one frame)");
                    }
                    time+=.1;};
                // Group b2's work bounds (Media Assembly; timed below by timeDetailed and
                // timeWindow, and by the area): the second after each action (pages
                // built, rasterizations). Like `bounds`, each holds only for an action
                // that ran (b2Bound), and a skip of one fails.
                // rc140 (new page ids on every rebuild): Media Assembly's import start, close
                // and overwrite each rasterized the whole panel again, twice for close and
                // more around an overwrite's reload.
                // Measured with kept ids: 29, 47, 94 and 73 rasterizations, 150 for the first
                // Stickers visit, at most 2 pages each. 18 of close's and overwrite's are the
                // confirm bar leaving; the rest is the stage's own picture, export gauge and
                // empty state and the header, which the Mac redraws too (no panel part changes).
                const std::map<std::string,std::pair<std::int64_t,std::int64_t>,std::less<>> b2Bounds{
                    {"mediaAssembly.importShelf",{2,36}},{"mediaAssembly.closeConfirm",{2,56}},{"mediaAssembly.overwriteConfirm",{2,110}},
                    {"mediaAssembly.overwriteFinish",{2,88}},{"mediaAssembly.stickersFirstVisit",{2,170}}};
                const auto skip=[&](core::Module m,const char*name,std::string reason={}){timings.push_back(Json::Object{{"module",std::string(core::moduleIdentifier(m))},{"action",std::string(name)},{"skipped",true}});
                    if(!reason.empty())timings.back()["reason"]=reason;
                    const auto key=std::string(core::moduleIdentifier(m))+"."+name;hostCheck(!bounds.contains(key)&&!b2Bounds.contains(key),"The timed action "+key+" ran (skipped"+(reason.empty()?std::string():": "+reason)+")");};
                // Work Mode: the host's one controller, left by the cycles as a paused stopwatch.
                if(workMode&&workModeCanvas&&showModule(core::Module::workMode)){
                    const auto M=core::Module::workMode;
                    if(workMode->snapshot(time).active()||workMode->snapshot(time).phase!=endfield::modules::WorkModePhase::idle){(void)press(M,"workMode.reset",false,time);settleFor(10);}
                    if(workMode->snapshot(time).kind!=endfield::modules::WorkModeKind::countdown)timeAction(M,"countdownTab",[&](double t){return press(M,"workMode.kind:0",false,t);});
                    timeAction(M,"preset30",[&](double t){return press(M,"workMode.preset:1",false,t)&&workMode->snapshot(time).duration==30*60;});
                    timeAction(M,"start",[&](double t){return press(M,"workMode.primary",false,t)&&workMode->snapshot(time).phase==endfield::modules::WorkModePhase::running;});
                    timeAction(M,"pause",[&](double t){return press(M,"workMode.primary",false,t)&&workMode->snapshot(time).phase==endfield::modules::WorkModePhase::paused;});
                    timeAction(M,"resume",[&](double t){return press(M,"workMode.primary",false,t)&&workMode->snapshot(time).phase==endfield::modules::WorkModePhase::running;});
                    timeAction(M,"reset",[&](double t){return press(M,"workMode.reset",false,t)&&workMode->snapshot(time).phase==endfield::modules::WorkModePhase::idle;});
                    timeAction(M,"customOpen",[&](double t){return press(M,"workMode.preset:3",false,t)&&workModeCanvas->editingCustom();});
                    timeAction(M,"customCommit",[&](double t){return workModeModuleOwner->key({KeyKind::down,VK_RETURN},hostTime(t))&&!workModeCanvas->editingCustom();});
                    timeAction(M,"stopwatchTab",[&](double t){return press(M,"workMode.kind:1",false,t);});
                    (void)press(M,"workMode.primary",false,time);settleFor(10);
                    timeAction(M,"lap",[&](double t){return press(M,"workMode.lap",false,t)&&!workModeCanvas->lapTexts().empty();});
                    (void)press(M,"workMode.primary",false,time);settleFor(4);(void)press(M,"workMode.reset",false,time);settleFor(10);
                    timeAction(M,"countdownTab",[&](double t){return press(M,"workMode.kind:0",false,t);});
                    need(workMode->snapshot(time).phase==endfield::modules::WorkModePhase::idle,"The timed Work Mode actions leave an idle countdown");
                }
                // File Shelf: synthetic files in this run's own data root (never a user file).
                if(shelf&&shelf->canvas()&&shelfModuleOwner&&registry.enabled(*shelfModuleOwner)&&!args.shelfDataRoot.empty()){
                    const auto M=core::Module::fileShelf;auto*canvas=shelf->canvas();
                    const auto paths=syntheticShelfFiles();
                    const std::vector<std::string> seed(paths.begin(),paths.end()-1),last(paths.end()-1,paths.end());
                    // The archive saves an action hands to the utility worker (and makes at once, on this thread).
                    std::int64_t savesQueued{},savesAtOnce{};
                    const auto deferred=[&](const std::function<bool()>&act){const auto before=shelf->resources();const bool done=act();const auto after=shelf->resources();
                        savesQueued=std::int64_t(after.savesQueued-before.savesQueued);savesAtOnce=std::int64_t(after.savesAtOnce-before.savesAtOnce);return done;};
                    // One save per action, written by the utility worker (rc140: one durable save per
                    // removed id on this thread, 19-60 ms).
                    const auto noteSave=[&]{timings.back()["savesQueued"]=savesQueued;timings.back()["savesAtOnce"]=savesAtOnce;
                        hostCheck(savesQueued==1&&savesAtOnce==0,"A Shelf change saves its archive once, on the utility worker ("+std::to_string(savesQueued)+" queued, "+std::to_string(savesAtOnce)+" at once)");};
                    if(showModule(M)){
                        need(shelf->importFiles(seed,hostTime(time)),"The probe's synthetic files are added to the Shelf");settleFor(30);
                        (void)keyTo(M,dz::key::home,false,time);settleFor(10);
                        timeAction(M,"addOne",[&](double t){return deferred([&]{return shelf->importFiles(last,hostTime(t));});});noteSave();
                        (void)keyTo(M,dz::key::home,false,time);settleFor(10);
                        need(canvas->items().size()>=24,"The Shelf holds the probe's 24 synthetic files");
                        const auto selected=[&]{return canvas->selectedIDs().size();};
                        timeAction(M,"selectOne",[&](double t){return press(M,"file:1",false,t)&&selected()==1;});
                        timeAction(M,"selectAnother",[&](double t){return press(M,"file:2",false,t)&&selected()==1;});
                        timeAction(M,"ctrlToggle",[&](double t){return press(M,"file:3",true,t)&&selected()==2;});
                        // Neither platform has Select All: Shift+Down extends the range from the anchor (2 or more stay in place).
                        timeAction(M,"shiftExtend",[&](double t){return keyTo(M,dz::key::down,true,t)&&selected()>2;});
                        timeAction(M,"selectFromMany",[&](double t){return press(M,"file:1",false,t)&&selected()==1;});
                        timeAction(M,"deselect",[&](double t){return press(M,"file:1",false,t)&&selected()==0;});
                        (void)press(M,"file:1",false,time);settleFor(10);
                        timeAction(M,"removeOne",[&](double t){const auto before=canvas->items().size();return deferred([&]{return keyTo(M,dz::key::deleteForward,false,t);})&&canvas->items().size()+1==before;});noteSave();
                        (void)press(M,"file:1",true,time);(void)press(M,"file:2",true,time);(void)press(M,"file:3",true,time);settleFor(10);
                        timeAction(M,"removeThree",[&](double t){const auto before=canvas->items().size();return selected()==3&&deferred([&]{return keyTo(M,dz::key::deleteForward,false,t);})&&canvas->items().size()+3==before;});noteSave();
                        (void)press(M,"shelf.clear",false,time);settleFor(10);
                        timeAction(M,"clear",[&](double t){(void)t;return designContext.overlay().isConfirming()&&designContext.overlay().decide(dz::ConfirmState::Decision::confirm);});
                        settleFor(10);need(canvas->items().empty(),"The probe's Clear empties the Shelf");
                    }
                }
                // Notes: the TODO list (add, tick), then back to the TEXT tab.
                if(notesCentreModuleOwner&&registry.enabled(*notesCentreModuleOwner))if(auto*c=showModule(core::Module::notes)){
                    const auto M=core::Module::notes;
                    if(findIn(*c,"notes.tabs:1")&&!findIn(*c,"notes.addTask"))timeAction(M,"todoTab",[&](double t){return press(M,"notes.tabs:1",false,t);});
                    timeAction(M,"todoAdd",[&](double t){auto*n=dynamic_cast<endfield::modules::NotesCanvas*>(canvasOf(M));auto*add=n?n->addField():nullptr;
                        if(!add)return false;add->setText("Freeze probe task");return press(M,"notes.addTask",false,t);});
                    timeAction(M,"todoTick",[&](double t){auto*c2=canvasOf(M);std::string toggle;
                        for(auto*x:c2->page().controls())if(x->id().starts_with("task:")&&x->id().ends_with(":toggle"))toggle=x->id();
                        return !toggle.empty()&&press(M,toggle,false,t);});
                    timeAction(M,"textTab",[&](double t){return press(M,"notes.tabs:0",false,t);});
                }
                // Clipboard: pin and unpin the first record, a filter tab and back.
                if(clipboardCanvas&&clipboardModuleOwner&&registry.enabled(*clipboardModuleOwner)&&showModule(core::Module::clipboard)){
                    const auto M=core::Module::clipboard;
                    if(findIn(*clipboardCanvas,"clip:0:pin")){
                        timeAction(M,"pin",[&](double t){return press(M,"clip:0:pin",false,t);});
                        // The pinned record leads the list: the same button unpins it.
                        timeAction(M,"unpin",[&](double t){return press(M,"clip:0:pin",false,t);});
                    }else skip(M,"pin");
                    timeAction(M,"filterTab",[&](double t){return press(M,"clipboard.filter:1",false,t);});
                    timeAction(M,"filterAll",[&](double t){return press(M,"clipboard.filter:0",false,t);});
                }
                // Calendar: two days of the shown month (cells 10 and 13 are always in it).
                if(calendar&&calendarModuleOwner&&registry.enabled(*calendarModuleOwner)&&showModule(core::Module::calendar)){
                    const auto M=core::Module::calendar;
                    const auto day=[&](std::size_t index){std::vector<std::string> days;
                        for(auto*x:calendar->page().controls())if(x->id().starts_with("calendar.day:"))days.push_back(x->id());
                        return index<days.size()?days[index]:std::string();};
                    timeAction(M,"daySelect",[&](double t){const auto id=day(10);return !id.empty()&&press(M,id,false,t);});
                    timeAction(M,"daySelectAgain",[&](double t){const auto id=day(13);return !id.empty()&&press(M,id,false,t);});
                }
                // Event Log: a filter tab and back.
                if(eventLogCanvas&&eventLogModuleOwner&&registry.enabled(*eventLogModuleOwner)&&showModule(core::Module::eventLog)){
                    const auto M=core::Module::eventLog;
                    timeAction(M,"filterTab",[&](double t){return press(M,"eventLog.filter:1",false,t);});
                    timeAction(M,"filterAll",[&](double t){return press(M,"eventLog.filter:0",false,t);});
                }
                // Settings > Display: a theme swatch and back, then an app-icon tile and back.
                if(settingsUI&&settingsModuleOwner&&registry.enabled(*settingsModuleOwner))if(auto*display=showModule(core::Module::display)){
                    const auto M=core::Module::display;
                    std::string current,other;
                    for(auto*x:display->page().controls())if(x->id().starts_with("accent:")){
                        if(auto*s=dynamic_cast<dz::Swatch*>(x);s&&s->selected())current=x->id();else if(other.empty())other=x->id();}
                    if(!current.empty()&&!other.empty()){
                        timeAction(M,"themeSwatch",[&](double t){return press(M,other,false,t);});
                        timeAction(M,"themeSwatchBack",[&](double t){return press(M,current,false,t);});
                    }else skip(M,"themeSwatch");
                    if(findIn(*display,"appIcon")){
                        timeAction(M,"iconsPage",[&](double t){return press(M,"appIcon",false,t);});
                        std::vector<dz::AccessibilityItem> items;display->accessibilityItems(items);std::string chosen,tile;
                        for(const auto&item:items)if(item.id.starts_with("appIcon:")){if(item.on)chosen=item.id;else if(tile.empty())tile=item.id;}
                        if(!tile.empty()){
                            timeAction(M,"appIconTile",[&](double t){return press(M,tile,false,t);});
                            if(!chosen.empty()){(void)display->performAccessibilityAction(chosen,time);settleFor(15);}
                        }else skip(M,"appIconTile");
                        timeAction(M,"iconsBack",[&](double t){return keyTo(M,dz::key::escape,false,t);});
                    }else skip(M,"iconsPage");
                }
                // Personal Profile: the name's inline editor commits with Return (typed through the owner's key route).
                if(auto*c=showModule(core::Module::profile)){
                    const auto M=core::Module::profile;auto*owner=registry.presenter(M);
                    const auto type=[&](std::string_view text,double t){for(const char ch:text)(void)owner->key({KeyKind::character,std::uint32_t(static_cast<unsigned char>(ch))},hostTime(t));};
                    bindOwner(M,time);
                    if(c->performAccessibilityAction("profile:name",time)&&c->editingField()){
                        const std::string original=c->editingField()->text();
                        timeAction(M,"fieldCommit",[&](double t){type("Freeze Probe",t);return owner->key({KeyKind::down,VK_RETURN},hostTime(t))&&!c->editingField();});
                        bindOwner(M,time);
                        if(!original.empty()&&c->performAccessibilityAction("profile:name",time)&&c->editingField()){type(original,time);(void)owner->key({KeyKind::down,VK_RETURN},hostTime(time));settleFor(15);}
                    }else skip(M,"fieldCommit");
                }
                // App Shortcuts: one application dragged over + Add App and away (the drop-target ring).
                for(auto&area:externalModules){
                    if(area.name!="appShortcuts"||!registry.enabled(*area.owner)||!area.owner->presents(core::Module::addApp)||!chromePlan||!chromePlan->projection().center||!notes)continue;
                    if(!showModule(core::Module::addApp))break;
                    gpu::LayerScene probeGeometry(rasterizer);probeGeometry.load(Json::Object{{"bounds",Json::Array{0,0,400,334}},{"children",Json::Array{}}},{});gpu::NativeModuleSurface probePlane(probeGeometry,core::Module::addApp);
                    const auto ps=chromeSettings(core::Module::addApp);probePlane.update(*chromePlan->projection().center,ps,notes->modulePresentation().current,1);
                    const auto plane=core::Projection::viewport(gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale)*probePlane.pose().contentWorld,metrics.pixelWidth,metrics.pixelHeight);
                    if(const auto center=plane.project({200,167})){const core::Point p{center->x/metrics.scale,center->y/metrics.scale};
                        const std::vector<std::string> application{"shell:AppsFolder\\Synthetic.FreezeProbe!App"};
                        timeAction(core::Module::addApp,"dropTargetOn",[&](double){return dropHover(application,p);});
                        timeAction(core::Module::addApp,"dropTargetOff",[&](double){return dropHover({},std::nullopt)&&!dropHoverOwner;});
                    }
                    break;
                }
                // Notes centre saves queued by an edit go to the
                // utility worker; savesAtOnce: files replaced on this thread from the frame before the click to
                // the end of its settle second (its completions among them). A saving action hands its edit
                // over and replaces nothing here.
                {
                    const bool enforceSaves=true;
                    std::int64_t queued{},atOnce{};
                    using Saves=std::function<std::pair<std::uint64_t,std::uint64_t>()>;
                    const auto timeSaving=[&](core::Module m,const Saves&saves,const char*name,std::function<bool(double)> act){
                        const auto before=saves().second;
                        timeAction(m,name,[&](double t){const auto handed=saves().first;const bool done=act(t);queued=std::int64_t(saves().first-handed);return done;});
                        atOnce=std::int64_t(saves().second-before);};
                    const auto noteSaves=[&](bool expected){auto&row=timings.back();row["savesQueued"]=queued;row["savesAtOnce"]=atOnce;
                        const bool within=row["ran"].boolean()&&(!expected||queued>=1)&&atOnce==0;row["withinBound"]=within&&(!row.contains("withinBound")||row["withinBound"].boolean());
                        if(enforceSaves)hostCheck(within,"The timed action "+row["module"].string()+"."+row["action"].string()+" runs and saves on the utility worker ("+std::to_string(queued)+" handed, "+std::to_string(atOnce)+" at once)");};
                    auto*centre=dynamic_cast<tools::NotesCentreOwner*>(notesCentreModuleOwner.get());
                    if(centre&&registry.enabled(*centre))if(auto*c=showModule(core::Module::notes)){
                        const auto M=core::Module::notes;auto*n=dynamic_cast<endfield::modules::NotesCanvas*>(c);using Tab=ehud::data::NotesCentreDocument::Tab;
                        const Saves saves=[centre]{const auto s=centre->saves();return std::pair{s.queued,s.atOnce};};
                        const auto timeSave=[&](const char*name,std::function<bool(double)> act){timeSaving(M,saves,name,std::move(act));noteSaves(true);};
                        if(n->document().tab!=Tab::todo)timeSave("saveTodoTab",[&](double t){return press(M,"notes.tabs:1",false,t)&&n->document().tab==Tab::todo;});
                        settleFor(15);
                        timeSave("saveTick",[&](double t){std::string toggle;for(auto*x:c->page().controls())if(x->id().starts_with("task:")&&x->id().ends_with(":toggle"))toggle=x->id();
                            const auto done=n->document().doneCount();return !toggle.empty()&&press(M,toggle,false,t)&&n->document().doneCount()!=done;});
                        timeSave("saveHide",[&](double t){return press(M,"notes.fold",false,t)&&n->document().isFolded;});
                        settleFor(15);
                        timeSave("saveShow",[&](double t){return press(M,"notes.fold",false,t)&&!n->document().isFolded;});
                        settleFor(15);
                        timeSave("saveTextTab",[&](double t){return press(M,"notes.tabs:0",false,t)&&n->document().tab==Tab::text;});
                        settleFor(15);
                        // The format bar's bold on the whole (unfocused) note, after typing into it.
                        if(auto*area=n->noteArea();area&&area->replace({0,0},u"Freeze probe note. ")){
                            const auto before=n->document();endfield::core::notes::FormatChange bold;bold.kind=endfield::core::notes::FormatKind::bold;
                            timeSaving(M,saves,"saveFormat",[&](double){n->applyFormat(bold);return true;});noteSaves(n->document()!=before);
                        }else skip(M,"saveFormat");
                    }
                }
                if(operation&&showModule(core::Module::map)){
                    const auto M=core::Module::map;
                    const double initial=operation->camera().zoom;
                    timeAction(M,"zoomIn",[&](double t){return press(M,"operation.zoomIn",false,t)&&operation->camera().zoom>initial;});
                    settleFor(15);
                    timeAction(M,"resetView",[&](double t){return press(M,"operation.reset",false,t)&&std::abs(operation->camera().zoom-initial)<1e-9;});
                }
                // ---- Group b2: Shelf Open, Media Assembly (freeze sweep 9, 36-39) ----
                const auto b2Bound=[&](const std::string&key){
                    const auto bound=b2Bounds.find(key);if(bound==b2Bounds.end())return;auto&row=timings.back();
                    // As in timeAction: a bound holds only for an action that ran.
                    hostCheck(row["ran"].boolean(),"The timed action "+key+" ran");
                    const auto pages=row["secondPagesBuilt"].integer(),rasters=row["secondRasterizations"].integer();
                    const bool within=pages<=bound->second.first&&rasters<=bound->second.second;row["withinBound"]=within;
                    hostCheck(within,"The timed action "+key+" stays within its work bound ("+std::to_string(pages)+" of "+std::to_string(bound->second.first)+
                        " pages, "+std::to_string(rasters)+" of "+std::to_string(bound->second.second)+" rasterizations)");};
                const auto toast=[&]{const auto&t=designContext.overlay().toastState().current();return t?t->title:std::string();};
                // The HUD's language (the system's on the laptop).
                const auto openedTitle=designContext.text("Opened","已打开"),exportedTitle=designContext.text("Exported","已覆盖原文件");
                // A window of frames after an action that ends later (an export's progress display).
                const auto timeWindow=[&](core::Module m,const char*name,double seconds,const std::function<bool()>&done){
                    const auto raster0=rasterizer.stats();const auto pages0=designContext.pagesBuilt();double worst=0;bool finished=false;
                    double worstAt=0;std::int64_t worstRasters=0;
                    for(unsigned f=1;f<=unsigned(seconds*30)&&!finished;++f){const double t=time+double(f)/30;drainUtility(t);const auto r0=rasterizer.stats();const auto f0=Clock::now();frameAt(t);const double ms=milliseconds(f0);
                        if(ms>worst){worst=ms;worstAt=double(f)/30;worstRasters=std::int64_t(rasterizer.stats().rasterizations-r0.rasterizations);}finished=done();}
                    time+=seconds+.05;const auto raster1=rasterizer.stats();const auto pages1=designContext.pagesBuilt();
                    timings.push_back(Json::Object{{"module",std::string(core::moduleIdentifier(m))},{"action",std::string(name)},{"ran",finished},
                        {"actionMs",0.},{"frameMs",0.},{"clickFrameMs",0.},{"settleMaxFrameMs",worst},{"pagesBuilt",std::int64_t(0)},{"rasterizations",std::int64_t(0)},{"textLayouts",std::int64_t(0)},
                        {"secondPagesBuilt",std::int64_t(pages1-pages0)},{"secondRasterizations",std::int64_t(raster1.rasterizations-raster0.rasterizations)},
                        {"secondTextLayouts",std::int64_t(raster1.textLayoutsCreated-raster0.textLayoutsCreated)},{"worstFrameAt",worstAt},{"worstFrameRasterizations",worstRasters}});
                    b2Bound(std::string(core::moduleIdentifier(m))+"."+name);};
                // timeAction with the worst frame of the second named: when it came
                // (seconds after the click; 1.01: the frame after the utility drain)
                // and what it rasterized. `afterClick` runs between the click's frame
                // and the second's (untimed).
                const auto timeDetailed=[&](core::Module m,const char*name,const std::function<bool(double)>&act,const std::function<void()>&afterClick={}){
                    drainUtility(time);frameAt(time);time+=.05;
                    const auto raster0=rasterizer.stats();const auto pages0=designContext.pagesBuilt();
                    const auto t0=Clock::now();const bool done=act(time);const double actionMs=milliseconds(t0);
                    const auto t1=Clock::now();frameAt(time);const double frameMs=milliseconds(t1);
                    const auto pages1=designContext.pagesBuilt();const auto raster1=rasterizer.stats();
                    if(afterClick)afterClick();
                    double settleMax=0,worstAt=0;std::int64_t worstRasters=0;
                    const auto timed=[&](double t,double at){const auto r0=rasterizer.stats();const auto f0=Clock::now();frameAt(t);const double ms=milliseconds(f0);
                        if(ms>settleMax){settleMax=ms;worstAt=at;worstRasters=std::int64_t(rasterizer.stats().rasterizations-r0.rasterizations);}};
                    for(unsigned f=1;f<=15;++f)timed(time+double(f)/15,double(f)/15);
                    time+=1;drainUtility(time);timed(time+.01,1.01);
                    const auto pages2=designContext.pagesBuilt();const auto raster2=rasterizer.stats();
                    timings.push_back(Json::Object{{"module",std::string(core::moduleIdentifier(m))},{"action",std::string(name)},{"ran",done},
                        {"actionMs",actionMs},{"frameMs",frameMs},{"clickFrameMs",actionMs+frameMs},{"settleMaxFrameMs",settleMax},
                        {"pagesBuilt",std::int64_t(pages1-pages0)},{"rasterizations",std::int64_t(raster1.rasterizations-raster0.rasterizations)},
                        {"textLayouts",std::int64_t(raster1.textLayoutsCreated-raster0.textLayoutsCreated)},
                        {"secondPagesBuilt",std::int64_t(pages2-pages0)},{"secondRasterizations",std::int64_t(raster2.rasterizations-raster0.rasterizations)},
                        {"secondTextLayouts",std::int64_t(raster2.textLayoutsCreated-raster0.textLayoutsCreated)},{"worstFrameAt",worstAt},{"worstFrameRasterizations",worstRasters}});
                    b2Bound(std::string(core::moduleIdentifier(m))+"."+name);time+=.1;};
                // Shelf Open (hidden coverage opens through a synthetic Shell stand-in that takes
                // 30 ms, never the Shell): the card's Open, then the host's action message.
                if(shelf&&shelf->canvas()&&shelfModuleOwner&&registry.enabled(*shelfModuleOwner)&&!args.shelfDataRoot.empty()){
                    const auto M=core::Module::fileShelf;auto*canvas=shelf->canvas();
                    const auto file=args.shelfDataRoot.parent_path()/"freeze-probe-files"/"Synthetic open.txt";
                    {std::ofstream out(file,std::ios::binary);out<<"Synthetic freeze probe file to open\n";}
                    const auto utf8=file.u8string();const std::vector<std::string> one{std::string(reinterpret_cast<const char*>(utf8.data()),utf8.size())};
                    // A confirm bar left open drops every toast (CenterOverlay::showToast).
                    if(designContext.overlay().isConfirming())(void)designContext.overlay().decide(dz::ConfirmState::Decision::cancel);
                    if(showModule(M)&&shelf->importFiles(one,hostTime(time))){settleFor(20);
                        // The Shelf's notices (an open's result) as the message loop delivers them.
                        const auto pumpShelf=[&](double t){MSG msg{};while(PeekMessageW(&msg,static_cast<HWND>(host.hwnd()),tools::ShelfService::noticeMessage,tools::ShelfService::noticeMessage,PM_REMOVE))
                            (void)shelf->message({host.hwnd(),msg.message,msg.wParam,msg.lParam},hostTime(t));};
                        const auto id=canvas->items().empty()?std::string():canvas->items().front().id;bool sawOpened{};
                        const auto opens0=shelf->resources();
                        timeAction(M,"open",[&](double t){if(id.empty()||!canvas->perform("shelf:"+id+":open"))return false;
                            // The host's action message, handled here as its handler does (not through the wall-clock route).
                            MSG posted{};(void)PeekMessageW(&posted,static_cast<HWND>(host.hwnd()),tools::ShelfService::actionMessage,tools::ShelfService::actionMessage,PM_REMOVE);
                            auto action=shelf->takeAction();if(!action||action->kind!=tools::ShelfServiceAction::Kind::open)return false;
                            shelf->open(action->itemID,hostTime(t));pumpShelf(t);sawOpened=toast()==openedTitle;return true;});
                        {const auto opens1=shelf->resources();const auto queued=std::int64_t(opens1.opensQueued-opens0.opensQueued),atOnce=std::int64_t(opens1.opensAtOnce-opens0.opensAtOnce);
                            timings.back()["opensQueued"]=queued;timings.back()["opensAtOnce"]=atOnce;
                            // rc140: the Shell's ShellExecuteEx on this thread, in the frame after the click.
                            hostCheck(queued==1&&atOnce==0,"A Shelf Open hands the Shell its own thread ("+std::to_string(queued)+" queued, "+std::to_string(atOnce)+" at once)");}
                        for(unsigned n=0;n<200&&!sawOpened;++n){Sleep(5);pumpShelf(time);frameAt(time);time+=.005;sawOpened=toast()==openedTitle;}
                        hostCheck(sawOpened,"A Shelf Open toasts once the Shell took the item (shown: "+toast()+(designContext.overlay().isConfirming()?", confirming":"")+
                            (canvas->isActive()?"":", inactive")+", "+std::to_string(canvas->items().size())+" items)");
                        settleFor(60);(void)press(M,"shelf.clear",false,time);settleFor(10);
                        if(designContext.overlay().isConfirming())(void)designContext.overlay().decide(dz::ConfirmState::Decision::confirm);settleFor(10);
                    }else skip(M,"open");
                }
                // Media Assembly: import from the (synthetic) Shelf, close, import again,
                // overwrite the original (the shared confirm bar) and its progress display.
                // A missing or disabled area skips the bounded actions (a failed check, not a silent pass).
                bool mediaAssemblyTimed{};
                for(auto&area:externalModules){
                    if(area.name!="mediaAssembly")continue;
                    const auto M=core::Module::mediaAssembly;mediaAssemblyTimed=true;
                    if(!registry.enabled(*area.owner)){skip(M,"importShelf","area disabled");break;}
                    auto*c=showModule(M);
                    if(!c){skip(M,"importShelf");break;}
                    const auto perform=[&](std::string_view id,double t){return c->performAccessibilityAction(id,t);};
                    const auto confirmIs=[&](std::string_view id){const auto&r=designContext.overlay().confirmState().request();return designContext.overlay().isConfirming()&&r&&r->id==id;};
                    const auto hasControl=[&](std::string_view id){return findIn(*c,id)!=nullptr;};
                    const auto exportEnabled=[&]{auto*x=findIn(*c,"export");return x&&x->enabled();};
                    const auto importShelf=[&](double t){return perform("open",t)&&perform("open:shelf",t)&&perform("shelf:coverage-shelf-1",t);};
                    if(hasControl("mediaTab:0"))(void)perform("mediaTab:0",time);settleFor(15);
                    timeDetailed(M,"importShelf",[&](double t){return importShelf(t);});
                    settleFor(30);need(exportEnabled(),"The probe's Shelf still opens in Media Assembly");
                    timeDetailed(M,"closeConfirm",[&](double t){return perform("close",t)&&confirmIs("mediaClose")&&designContext.overlay().decide(dz::ConfirmState::Decision::confirm);});
                    settleFor(30);need(!exportEnabled(),"The probe's close empties Media Assembly");
                    (void)importShelf(time);settleFor(30);drainUtility(time);settleFor(30);need(exportEnabled(),"The probe's Shelf still opens again");
                    // The export runs for real on the long-work thread and the second's
                    // progress polls read how far it got; waiting for it (its completion
                    // still lands at the closing drain) makes every poll read 1, so the
                    // second's work no longer depends on the machine's speed.
                    timeDetailed(M,"overwriteConfirm",[&](double t){return perform("export",t)&&perform("export:overwrite",t)&&confirmIs("mediaOverwrite")&&designContext.overlay().decide(dz::ConfirmState::Decision::confirm);},
                        [&]{if(longWork)longWork->waitIdle();});
                    timeWindow(M,"overwriteFinish",4,[&]{return toast()==exportedTitle;});
                    settleFor(30);(void)perform("close",time);if(confirmIs("mediaClose"))(void)designContext.overlay().decide(dz::ConfirmState::Decision::confirm);settleFor(30);
                    break;
                }
                if(!mediaAssemblyTimed)skip(core::Module::mediaAssembly,"importShelf","no area");
                // Rows the areas timed inside their own steps (Media Assembly's first Stickers visit).
                bool stickersTimed{};
                for(auto&row:areaTimings){timings.push_back(row);const auto key=row["module"].string()+"."+row["action"].string();b2Bound(key);stickersTimed|=key=="mediaAssembly.stickersFirstVisit";}
                if(!stickersTimed)skip(core::Module::mediaAssembly,"stickersFirstVisit","not timed by the area");
                // Group b4 (Calendar, Event Log, Classified Archive, E-Reader, OrbiPom): the
                // freeze sweep's findings 17, 19, 20, 22, 25, 27, 42, 45 and 46.
                {
                    // One timed frame of a canvas's own deadline (a timer that lands later, not a press).
                    const auto timeFrames=[&](core::Module m,const char*name,const std::function<bool()>&done,unsigned frames){
                        const auto raster0=rasterizer.stats();const auto pages0=designContext.pagesBuilt();double worst=0,hit=0;std::int64_t rasters=0,pages=0;bool ran=false;
                        for(unsigned f=1;f<=frames&&!ran;++f){const double t=time+double(f)/60;const auto r=rasterizer.stats();const auto p=designContext.pagesBuilt();const auto f0=Clock::now();frameAt(t);const double ms=milliseconds(f0);worst=std::max(worst,ms);
                            if(done()){ran=true;hit=ms;rasters=std::int64_t(rasterizer.stats().rasterizations-r.rasterizations);pages=std::int64_t(designContext.pagesBuilt()-p);time=t;}}
                        double settleMax=0;for(unsigned f=1;f<=15;++f){const auto f0=Clock::now();frameAt(time+double(f)/15);settleMax=std::max(settleMax,milliseconds(f0));}time+=1.1;
                        timings.push_back(Json::Object{{"module",std::string(core::moduleIdentifier(m))},{"action",std::string(name)},{"ran",ran},{"actionMs",0.},{"frameMs",hit},{"clickFrameMs",hit},{"settleMaxFrameMs",settleMax},
                            {"pagesBuilt",pages},{"rasterizations",rasters},{"textLayouts",std::int64_t(0)},{"secondPagesBuilt",std::int64_t(designContext.pagesBuilt()-pages0)},
                            {"secondRasterizations",std::int64_t(rasterizer.stats().rasterizations-raster0.rasterizations)},{"secondTextLayouts",std::int64_t(rasterizer.stats().textLayoutsCreated-raster0.textLayoutsCreated)},{"framesBefore",worst}});};
                    // Calendar: today and back off it (the today cell's ring), an arrow, the
                    // add / open / save of a probe event and the month picker, twice.
                    if(calendar&&calendarState&&calendarModuleOwner&&registry.enabled(*calendarModuleOwner)&&showModule(core::Module::calendar)){
                        const auto M=core::Module::calendar;const auto today="calendar.day:"+calendarState->today().string();
                        const auto otherDay=[&]{for(auto*x:calendar->page().controls())if(x->id().starts_with("calendar.day:")&&x->id()!=today){const auto d=modules::CalendarDay::parse(x->id().substr(13));
                            if(d&&d->month==calendar->month().month&&d->year==calendar->month().year&&d->day!=calendarState->today().day&&d->day>3&&d->day<26)return x->id();}return std::string();};
                        if(calendar->month().month!=calendarState->today().month||calendar->month().year!=calendarState->today().year){(void)press(M,"calendar.today",false,time);settleFor(20);}
                        if(const auto day=otherDay();!day.empty()){(void)press(M,day,false,time);settleFor(10);}
                        timeAction(M,"todayButton",[&](double t){return press(M,"calendar.today",false,t);});
                        timeAction(M,"dayOffToday",[&](double t){const auto day=otherDay();return !day.empty()&&press(M,day,false,t);});
                        timeAction(M,"arrowRight",[&](double t){return keyTo(M,dz::key::right,false,t);});
                        const auto probeEvent=[&]{for(const auto&e:calendarState->events())if(e.title.starts_with("Freeze probe"))return e.id;return std::string();};
                        timeAction(M,"addEvent",[&](double t){calendar->titleField().setText("Freeze probe");return press(M,"calendar.add",false,t);});
                        // The hidden run pumps no messages: the change notice is delivered as its handler does.
                        const auto delivered=[&]{const bool flushed=flushCalendar();calendarRefreshQueued=false;updateCalendarWake();calendar->controllerChanged();return flushed;};
                        timeAction(M,"addSettles",[&](double){return delivered()&&!probeEvent().empty();});
                        const auto id=probeEvent();
                        if(!id.empty()){
                            timeAction(M,"plateOpen",[&](double t){return press(M,"calendar.event:"+id,false,t);});
                            timeAction(M,"plateClose",[&](double t){return press(M,"calendar.event:"+id,false,t);});
                            (void)press(M,"calendar.event:"+id,false,time);settleFor(10);
                            timeAction(M,"saveEvent",[&](double t){calendar->titleField().setText("Freeze probe saved");return press(M,"calendar.save",false,t);});
                            timeAction(M,"saveSettles",[&](double){return delivered();});
                            (void)calendarState->remove(id);need(delivered(),"The probe's Calendar event is removed");settleFor(10);
                        }else skip(M,"plateOpen");
                        timeAction(M,"monthPicker",[&](double t){return press(M,"calendar.monthPicker",false,t)&&calendar->popoverOpen();});
                        calendar->closePopover();settleFor(15);
                        timeAction(M,"monthPickerAgain",[&](double t){return press(M,"calendar.monthPicker",false,t)&&calendar->popoverOpen();});
                        calendar->closePopover();settleFor(15);
                        // Back in today's month from another: day 1 selected, today's cell without its ring
                        // (the month part loaded so). Today then selects it in place (rc140: the whole month).
                        (void)press(M,"calendar.previousMonth",false,time);settleFor(30);(void)press(M,"calendar.nextMonth",false,time);settleFor(30);
                        timeAction(M,"todayAfterMonths",[&](double t){const auto today=calendarState->today();
                            return calendar->month().month==today.month&&calendar->month().year==today.year&&press(M,"calendar.today",false,t)&&calendar->selectedDay()==today;});
                    }
                    // Event Log: a view down twice, the end and back to the top.
                    if(eventLogCanvas&&eventLogModuleOwner&&registry.enabled(*eventLogModuleOwner)&&showModule(core::Module::eventLog)){
                        const auto M=core::Module::eventLog;
                        if(eventLogCanvas->listOffsetForTesting()!=0){(void)keyTo(M,dz::key::home,false,time);settleFor(10);}
                        timeAction(M,"pageDown",[&](double t){return keyTo(M,dz::key::pageDown,false,t);});
                        timeAction(M,"pageDownAgain",[&](double t){return keyTo(M,dz::key::pageDown,false,t);});
                        timeAction(M,"end",[&](double t){return keyTo(M,dz::key::end,false,t);});
                        timeAction(M,"home",[&](double t){return keyTo(M,dz::key::home,false,t);});
                        timings.back()["listOffsetAfter"]=eventLogCanvas->listOffsetForTesting();
                    }
                    // Classified Archive: a probe document is classified, then unlocked with its
                    // password: the reveal at the verification, then the editor at the wipe's end.
                    if(archive&&archiveService&&archiveModuleOwner&&registry.enabled(*archiveModuleOwner)&&showModule(core::Module::archive)){
                        const auto M=core::Module::archive;auto&canvas=archive->canvas();auto&state=archiveService->state();
                        const auto flushArchive=[&]{for(unsigned n=0;n<16;++n){utility->waitIdle();utility->drain();archiveService->queueCapacityAvailable();}archiveRefreshQueued=false;archive->stateChanged(hostTime(time));};
                        const auto land=[&]{for(unsigned n=0;n<90&&canvas.transitioning();++n)frameAt(time+=1./60);settleFor(20);};
                        const std::string password="Freeze-Probe-2468";
                        if(canvas.performAccessibilityAction("new",time)){flushArchive();land();}
                        if(state.selected()&&canvas.displayedPage().kind==modules::ArchiveCanvas::PageKind::editor){
                            auto entry=*state.selected();entry.title="Freeze probe";entry.body.clear();
                            for(unsigned n=0;n<18;++n)entry.body+="Synthetic classified line "+std::to_string(n)+" of the freeze probe, never shown while locked.\n";
                            entry.bodyRichText.reset();entry.titleRichText.reset();
                            (void)state.update(std::move(entry),ehud::data::foundationNow(),time);state.flush();flushArchive();
                            canvas.endEditing(true);state.classifySelected(password,{});flushArchive();settleFor(10);land();
                        }
                        if(state.isSelectedLocked()&&canvas.displayedPage().kind==modules::ArchiveCanvas::PageKind::locked&&canvas.setAccessibilityText("password",password,time)){
                            timeAction(M,"unlockReveal",[&](double t){const bool pressed=canvas.performAccessibilityAction("unlock",t);utility->waitIdle();utility->drain();archiveService->queueCapacityAvailable();return pressed&&!state.isSelectedLocked();});
                            timeFrames(M,"openingEnd",[&]{return canvas.displayedPage().kind==modules::ArchiveCanvas::PageKind::editor;},240);
                            state.declassifySelected({});flushArchive();
                        }else skip(M,"unlockReveal",!state.selected()?"no document":!state.isSelectedLocked()?"not classified":canvas.displayedPage().kind!=modules::ArchiveCanvas::PageKind::locked?"not on the locked page":"no password field");
                        if(state.selected()&&state.selected()->title=="Freeze probe"&&!state.isSelectedLocked()){(void)state.deleteSelected();flushArchive();}
                        land();
                    }
                    // E-Reader: the Font dropdown of Reading settings, twice.
                    if(reader&&readerModuleOwner&&registry.enabled(*readerModuleOwner)&&showModule(core::Module::reader)){
                        const auto M=core::Module::reader;auto&canvas=reader->canvas();
                        const auto openSettings=[&]{if(canvas.tab()!=modules::ReaderCanvas::Tab::reading){(void)canvas.performAccessibilityAction("readerTabs:2",time);settleFor(15);}
                            if(!canvas.popoverOpen()){(void)canvas.performAccessibilityAction("settings",time);settleFor(10);}return canvas.popoverOpen();};
                        // Group attaches and detaches over the opening's second: the rows of the long menu draw
                        // one painting surface each (their highlight plate rests lazily), so they take no group.
                        const auto groupSwitches=[&]{const auto s=reader->core().sceneStats(M);return s?std::int64_t(s->groupSwitches):std::int64_t(0);};
                        if(openSettings()){
                            const auto groups0=groupSwitches();
                            timeAction(M,"fontMenu",[&](double t){return canvas.performAccessibilityAction("font",t)&&canvas.menuOpen();});
                            {const auto switches=groupSwitches()-groups0;timings.back()["groupSwitches"]=switches;
                             if(enforceBounds)hostCheck(switches<=12,"The Font menu's opening attaches few groups ("+std::to_string(switches)+" switches of 12)");}
                            canvas.closeMenu();settleFor(10);
                            if(openSettings())timeAction(M,"fontMenuAgain",[&](double t){return canvas.performAccessibilityAction("font",t)&&canvas.menuOpen();});
                            canvas.closePopups();settleFor(10);
                        }else skip(M,"fontMenu");
                    }
                    // OrbiPom: How to play, twice; and the VM boot its first showing made.
                    if(game&&gameSession&&gameModuleOwner&&registry.enabled(*gameModuleOwner)&&showModule(core::Module::minigame)){
                        const auto M=core::Module::minigame;
                        timeAction(M,"rules",[&](double){game->perform("rules");return game->rulesPresented();});
                        game->closePopover();settleFor(10);
                        timeAction(M,"rulesAgain",[&](double){game->perform("rules");return game->rulesPresented();});
                        game->closePopover();settleFor(10);
                        {modules::OrbiPomRuntime vm(modules::OrbiPomRuntimeOptions{args.orbipomAssets});const auto t0=Clock::now();vm.highScore(0);const double bootMs=milliseconds(t0);
                            timings.push_back(Json::Object{{"module",std::string(core::moduleIdentifier(M))},{"action","vmBoot"},{"ran",!vm.error()},{"actionMs",bootMs},{"frameMs",0.},{"clickFrameMs",bootMs},{"settleMaxFrameMs",0.},
                                {"pagesBuilt",std::int64_t(0)},{"rasterizations",std::int64_t(0)},{"textLayouts",std::int64_t(0)},{"secondPagesBuilt",std::int64_t(0)},{"secondRasterizations",std::int64_t(0)},{"secondTextLayouts",std::int64_t(0)}});}
                        // The first showing (cycle 0): the frame that built the canvas and, before, booted the VM.
                        std::int64_t ownerBoots=-1;if(const auto*vm=dynamic_cast<const modules::OrbiPomRuntime*>(gameSession->runtime()))ownerBoots=std::int64_t(vm->stats().ownerThreadBoots);
                        timings.push_back(Json::Object{{"module",std::string(core::moduleIdentifier(M))},{"action","firstShow"},{"ran",minigameShowFrameMs>=0},{"actionMs",0.},{"frameMs",minigameShowFrameMs},{"clickFrameMs",minigameShowFrameMs},{"settleMaxFrameMs",minigameShowWorstMs},
                            {"pagesBuilt",std::int64_t(0)},{"rasterizations",std::int64_t(0)},{"textLayouts",std::int64_t(0)},{"secondPagesBuilt",std::int64_t(0)},{"secondRasterizations",std::int64_t(0)},{"secondTextLayouts",std::int64_t(0)},{"ownerThreadBoots",ownerBoots}});
                        timings.back()["withinBound"]=ownerBoots==0;if(enforceBounds)hostCheck(ownerBoots==0,"The minigame's first showing boots its VM off the HUD thread ("+std::to_string(ownerBoots)+" boots on it)");
                        settleFor(4);
                    }
                }
                // Group b3: Settings, Personal ID, the desktop clock and the first
                // module switch of an opening.
                {const auto before=notes?notes->selected():core::Module::map;
                // Settings > System: a language picked in its menu, then the one it had.
                if(settingsUI&&settingsModuleOwner&&registry.enabled(*settingsModuleOwner))if(auto*system=showModule(core::Module::system)){
                    const auto M=core::Module::system;const auto original=settingsUI->controller().committed().string("language");
                    const auto pick=[&](const std::string&id,double t){if(!press(M,"language",false,t))return false;
                        std::vector<dz::AccessibilityItem> items;system->accessibilityItems(items);
                        for(const auto&item:items)if(item.role==dz::AccessibilityRole::menuItem&&item.id.ends_with(":"+id))return system->performAccessibilityAction(item.id,t)&&settingsUI->controller().committed().string("language")==id;
                        return false;};
                    // The laptop's system language may be the one picked: one pick the
                    // resolved language follows (the whole page re-localizes), one it may not.
                    const std::string other=original=="simplifiedChinese"?"english":"simplifiedChinese";
                    const std::string resolved=settingsLanguage(configuration)==core::Language::english?"simplifiedChinese":"english";
                    timeAction(M,"languagePick",[&](double t){return pick(other,t);});
                    timeAction(M,"languageBack",[&](double t){return pick(original,t);});
                    timeAction(M,"languageResolved",[&](double t){return pick(resolved,t);});
                    timings.back()["resolvedChanged"]=watchAppearance.language==core::languageFromSetting(resolved);
                    timeAction(M,"languageResolvedBack",[&](double t){return pick(original,t);});
                }else skip(core::Module::system,"languagePick");
                // Settings > Display: a binder-only change (a toggle) and back.
                if(settingsUI&&settingsModuleOwner&&registry.enabled(*settingsModuleOwner))if(auto*display=showModule(core::Module::display);display&&findIn(*display,"bootLog")){
                    const auto M=core::Module::display;
                    timeAction(M,"bootLogToggle",[&](double t){return press(M,"bootLog",false,t);});
                    timeAction(M,"bootLogBack",[&](double t){return press(M,"bootLog",false,t);});
                }else skip(core::Module::display,"bootLogToggle");
                // Personal ID: the name's editor opening, the date kind and back.
                if(auto*c=showModule(core::Module::profile)){
                    const auto M=core::Module::profile;auto*owner=registry.presenter(M);bindOwner(M,time);
                    timeAction(M,"fieldBegin",[&](double t){return c->performAccessibilityAction("profile:name",t)&&c->editingField();});
                    if(c->editingField()){bindOwner(M,time);(void)owner->key({KeyKind::down,VK_ESCAPE},hostTime(time));settleFor(15);}
                    if(findIn(*c,"profile:toggleDateLabel")){
                        timeAction(M,"dateKind",[&](double t){return press(M,"profile:toggleDateLabel",false,t);});
                        timeAction(M,"dateKindBack",[&](double t){return press(M,"profile:toggleDateLabel",false,t);});
                    }else skip(M,"dateKind");
                }else skip(core::Module::profile,"fieldBegin");
                // The desktop clock: the next style through its indicator's route, then back.
                if(chrome&&settingsUI){
                    constexpr std::array<std::string_view,5> styles{"digital","split","dial","rail","stacked"};
                    const auto original=configuration.string("clockStyle");unsigned index{};
                    for(unsigned n=0;n<5;++n)if(original==styles[n])index=n;
                    const auto timeClock=[&](const char*name,unsigned style){
                        drainUtility(time);frameAt(time);time+=.05;
                        const auto raster0=rasterizer.stats();const auto t0=Clock::now();selectClockStyle(style,time);const double actionMs=milliseconds(t0);
                        const auto t1=Clock::now();frameAt(time);const double frameMs=milliseconds(t1);const auto raster1=rasterizer.stats();const bool pushed=chrome->styleTransitionActive();
                        double settleMax=0;for(unsigned f=1;f<=15;++f){const auto f0=Clock::now();frameAt(time+double(f)/15);settleMax=std::max(settleMax,milliseconds(f0));}
                        time+=1.1;const auto raster2=rasterizer.stats();
                        // The push rasterizes its two pages and the status panel once (rc140: the panel twice);
                        // the open, interactive HUD pushes unless Reduce Motion is on (clockStyleChanged), and
                        // without a push the panel rasterizes once, with its page.
                        const bool ran=settingsUI->controller().committed().string("clockStyle")==styles[style];
                        const bool pushes=!settings.reduceMotion&&session->inputEnabled()&&session->phase()==core::VisibilityPhase::visible;
                        const auto rasters=raster1.rasterizations-raster0.rasterizations;
                        const bool within=ran&&pushed==pushes&&rasters<=(pushed?3u:1u);
                        if(enforceBounds)hostCheck(within,std::string("The clock style change ")+name+" applies"+(pushes?", pushes its two pages":"")+" and rasterizes the status panel once (applied "+
                            std::to_string(ran)+", pushed "+std::to_string(pushed)+", "+std::to_string(rasters)+" rasterizations)");
                        timings.push_back(Json::Object{{"module","clock"},{"action",std::string(name)},{"ran",ran},{"pushed",pushed},
                            {"actionMs",actionMs},{"frameMs",frameMs},{"clickFrameMs",actionMs+frameMs},{"settleMaxFrameMs",settleMax},{"pagesBuilt",std::int64_t{}},
                            {"rasterizations",std::int64_t(raster1.rasterizations-raster0.rasterizations)},{"textLayouts",std::int64_t(raster1.textLayoutsCreated-raster0.textLayoutsCreated)},
                            {"secondPagesBuilt",std::int64_t{}},{"secondRasterizations",std::int64_t(raster2.rasterizations-raster0.rasterizations)},{"secondTextLayouts",std::int64_t(raster2.textLayoutsCreated-raster0.textLayoutsCreated)},{"withinBound",within}});
                        time+=.1;};
                    timeClock("styleNext",(index+1)%5);timeClock("styleBack",index);
                }else timings.push_back(Json::Object{{"module","clock"},{"action","styleNext"},{"skipped",true}});
                // The first switch of an opening to a module visited in an earlier
                // one (its artwork was dropped at the close): Calendar, after the HUD
                // closed on Personal ID and opened again, idle for three seconds. It
                // rasterizes its page on the switch frame, as in rc140 (Calendar: about
                // 208 surfaces); recorded only, no bound.
                if(calendar&&calendarModuleOwner&&registry.enabled(*calendarModuleOwner)&&showModule(core::Module::calendar)&&showModule(core::Module::profile)){
                    close(time);for(unsigned f=0;f<90&&session->phase()!=core::VisibilityPhase::concealed;++f)present(time+double(f)/60,true);
                    time+=1.6;concealed(time);time+=.5;
                    open(time);for(unsigned f=0;f<90;++f)frameAt(time+double(f)/60);time+=1.5;
                    // Idle after the entrance: the host's deadlines run when due, as its timer would wake them.
                    for(unsigned f=0;f<30;++f){const double t=time+double(f)/10;onDeadline(t);frameAt(t);}time+=3.1;
                    timeAction(core::Module::calendar,"firstSwitch",[&](double t){selectModule(core::Module::calendar,t);return notes->selected()==core::Module::calendar;});
                }else skip(core::Module::calendar,"firstSwitch");
                if(notes&&notes->selected()!=before)(void)showModule(before);}
                actionTiming=std::move(timings);
            }
            // Host integration over the same owner: the UI Automation root
            // over the Volume fragments and the OLE drop route's Shelf
            // navigation hit test.
            {
                if(volumeModuleOwner&&registry.enabled(*volumeModuleOwner)){
                    selectModule(core::Module::volume,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                    hostCheck(uia.groups()>=1&&volumeModuleOwner->automationCount()>0,"The HUD's UI Automation root lists the projected Volume controls");
                    Microsoft::WRL::ComPtr<IRawElementProviderFragment> rootFragment,group,child,parent,hit;
                    hostCheck(SUCCEEDED(uia.root()->QueryInterface(IID_PPV_ARGS(&rootFragment)))&&rootFragment,"The UIA root is a fragment");
                    const auto caption=moduleCaption("volume",watchAppearance.language,"volume");
                    for(HRESULT hr=rootFragment->Navigate(NavigateDirection_FirstChild,&group);SUCCEEDED(hr)&&group;){
                        Microsoft::WRL::ComPtr<IRawElementProviderSimple> simple;VARIANT name;VariantInit(&name);
                        if(SUCCEEDED(group.As(&simple))&&SUCCEEDED(simple->GetPropertyValue(UIA_NamePropertyId,&name))&&name.vt==VT_BSTR&&name.bstrVal&&narrow(name.bstrVal)==caption){VariantClear(&name);break;}
                        VariantClear(&name);Microsoft::WRL::ComPtr<IRawElementProviderFragment> next;hr=group->Navigate(NavigateDirection_NextSibling,&next);group=next;
                    }
                    hostCheck(group!=nullptr,"The Volume group is named after its module");
                    hostCheck(group&&SUCCEEDED(group->Navigate(NavigateDirection_FirstChild,&child))&&child&&SUCCEEDED(child->Navigate(NavigateDirection_Parent,&parent))&&parent,
                        "Volume fragments are children of their group and navigate back to it");
                    if(child&&parent){Microsoft::WRL::ComPtr<IUnknown> a,b;(void)parent.As(&a);(void)group.As(&b);hostCheck(a.Get()==b.Get(),"A fragment's parent is its owner's group");}
                    UiaRect rect{};if(child)(void)child->get_BoundingRectangle(&rect);
                    hostCheck(rect.width>0&&rect.height>0&&SUCCEEDED(uia.root()->ElementProviderFromPoint(rect.left+rect.width/2,rect.top+rect.height/2,&hit))&&hit,"The root's hit test reaches a projected Volume control");
                    // App volume (five synthetic apps): the tab switch is the shared
                    // sub-page motion (started at this frame time and its page swap dispatched
                    // as the host would);
                    // three 54 px rows (174 px) and a wheel detent
                    // glides the retained rows without laying the module out again.
                    {auto&tabs=*volumeCanvas->page().tabs;volumeCanvas->env().now=time;tabs.select(1,true);unsigned frames{};
                     while(frames<60&&(volumeCanvas->transitioning()||volumeModuleOwner->requiresFrames(time))){time+=1./60;(void)designOverlay->deadline(time);present(time,true);++frames;}
                     hostCheck(volumeCanvas->tab()==1&&frames>=8&&frames<60,"App volume arrives through the shared sub-page motion (tab "+std::to_string(volumeCanvas->tab())+", "+std::to_string(frames)+" frames)");
                     const auto areas=volumeCanvas->page().scrollAreas();hostCheck(!areas.empty()&&areas.front()->layer().bounds().height==174,"The Volume app list shows three rows ("+std::to_string(areas.size())+" areas, "+(areas.empty()?std::string("-"):std::to_string(areas.front()->layer().bounds().height))+" px, "+std::to_string(volumeCanvas->visibleApplicationRows())+" rows)");
                     const auto r=static_cast<tools::DesignModuleOwner&>(*volumeModuleOwner).core().clientRect({295,125+87,0,0});const auto before=rasterizer.stats();
                     hostCheck(r&&volumeModuleOwner->wheel({r->x,r->y,-1,false,0,3},time)&&volumeCanvas->applicationScrollOffset()==36,"A wheel detent glides the app list 36 px");
                     for(unsigned frame=0;frame<20;++frame)present(time+double(frame)/60,true);time+=1;
                     hostCheck(rasterizer.stats().textLayoutsCreated-before.textLayoutsCreated<=3,"Scrolling the Volume app list lays out at most the row entering its window");}
                    // App icons (Mac VolumeCanvas.renderAppIcon) through the shared
                    // utility queue: the rows in or next to the view get their
                    // executables' icons with its completion, an executable without an
                    // icon resource keeps the source nil icon (the grey square), Volume
                    // starts no worker of its own and the Shelf's Shell icon worker is
                    // not used.
                    if(volumeIcons&&utility){
                        const auto shelfIcons=shelf?shelf->resources().iconWorkerStarts:0;const auto workers=utility->stats().workersStarted;
                        // One job at a time: a request that changed meanwhile goes out when the previous one completes.
                        for(unsigned round=0;round<8;++round){utility->waitIdle();utilityCompleted();if(!volumeIcons->stats().inFlight)break;}
                        for(unsigned frame=0;frame<4;++frame)present(time+double(frame)/60,true);time+=1;
                        const auto&plan=volumeIcons->plan();std::size_t withIcon{},without{};bool exact=!plan.applications().empty();
                        for(const auto&row:plan.applications()){if(!row.executable){exact=false;continue;}const auto*binding=plan.binding(row.applicationID);
                            if(row.executable->identity.objectID[0]!=3){++withIcon;exact=exact&&binding&&binding->image&&volumeIcons->images().acquire(binding->imageKey,binding->revision)!=nullptr;}
                            else{++without;exact=exact&&(!binding||!binding->image||binding->typeFallback);}}
                        {const bool late=volumeCanvas->iconsChanged(time);hostCheck(exact&&withIcon>=2&&without==1&&!late,"Volume's app rows show their executables' icons from the shared queue; one without an icon resource keeps the nil icon ("+std::to_string(plan.applications().size())+" rows, "+std::to_string(withIcon)+" with, "+std::to_string(without)+" without, exact "+std::to_string(exact)+", late "+std::to_string(late)+")");}
                        const auto loaded=volumeIcons->stats();
                        hostCheck(loaded.jobs>=1&&loaded.published>=withIcon&&!loaded.inFlight&&utility->stats().workersStarted==workers&&(!shelf||shelf->resources().iconWorkerStarts==shelfIcons),
                            "Volume icons load on the shared utility worker: no thread of their own, and the Shelf's Shell icon worker is untouched");
                        volumeCanvas->env().now=time;volumeCanvas->page().tabs->select(0,true);for(unsigned frame=0;frame<40;++frame){(void)designOverlay->deadline(time+double(frame)/60);present(time+double(frame)/60,true);}time+=1;
                        {const auto listed=volumeCanvas->listedApplications();const auto apps=volumeIcons->plan().applications();
                         hostCheck(volumeCanvas->tab()==0&&listed.size()==5&&apps.size()==4&&apps.front().applicationID==listed.front()->id&&apps.back().applicationID==listed[3]->id,
                             "On Devices the icon requests fall back to the rows App volume opens on ("+std::to_string(apps.size())+" apps)");}
                        volumeCanvas->env().now=time;volumeCanvas->page().tabs->select(1,true);for(unsigned frame=0;frame<40;++frame){(void)designOverlay->deadline(time+double(frame)/60);present(time+double(frame)/60,true);}time+=1;
                        hostCheck(volumeIcons->plan().active()&&volumeIcons->stats().jobs==loaded.jobs&&!volumeCanvas->iconsChanged(time),"Returning to App volume binds the cached icons at once, without loading them again");
                        for(unsigned frame=0;frame<20;++frame)present(time+double(frame)/60,true);time+=1;
                        // Every square shows its icon (or the grey no-icon square,
                        // the synthetic app 3) and none of them faded in: the
                        // request bound them from the cache.
                        using Shows=modules::VolumeCanvas::IconSquare::Shows;
                        // `seen` lists each row as shows/opacity/faded (shows: 0 clear, 1 icon, 2 none).
                        const auto cachedAtOnce=[&](std::size_t rows,std::string&seen){const auto listed=volumeCanvas->listedApplications();bool all=listed.size()>=rows;
                            for(std::size_t n=0;n<rows&&n<listed.size();++n){const auto*square=volumeCanvas->iconSquareForTesting(listed[n]->id);const bool none=listed[n]->executable&&listed[n]->executable->identity.objectID[0]==3;
                                if(!square){all=false;seen+=" -";continue;}
                                const double opacity=square->layer->value(modules::design::Channel::opacity);const bool faded=square->layer->tracks().property[std::size_t(modules::design::Channel::opacity)].present();
                                seen+=" "+std::to_string(int(square->shows))+"/"+std::to_string(opacity)+"/"+std::to_string(faded);
                                all=all&&square->shows==(none?Shows::none:Shows::icon)&&opacity==1&&!faded;}
                            return all;};
                        const auto drainIcons=[&]{for(unsigned round=0;round<8;++round){utility->waitIdle();utilityCompleted();if(!volumeIcons->stats().inFlight)break;}
                            for(unsigned frame=0;frame<30;++frame)present(time+double(frame)/60,true);time+=1;};
                        // A row scrolled out of the icon window keeps its icon when the
                        // list's bottom asks for the lower rows' icons, and scrolling
                        // back up shows the cached icons at once.
                        if(const auto list=static_cast<tools::DesignModuleOwner&>(*volumeModuleOwner).core().clientRect({295,125+87,0,0})){
                            const auto wheel=[&](double steps){bool taken=true;for(unsigned detent=0;detent<5;++detent){taken=volumeModuleOwner->wheel({list->x,list->y,steps,false,0,3},time)&&taken;
                                for(unsigned frame=0;frame<20;++frame)present(time+double(frame)/60,true);time+=.4;}return taken;};
                            const auto first=volumeCanvas->listedApplications().front()->id,lastID=volumeCanvas->listedApplications().back()->id;
                            const bool down=wheel(-1);drainIcons();const double bottom=volumeCanvas->applicationScrollOffset();
                            const auto*last=volumeIcons->plan().binding(lastID);const auto*kept=volumeCanvas->iconSquareForTesting(first);
                            hostCheck(down&&bottom==120&&last&&last->image&&!volumeIcons->plan().binding(first)&&kept&&kept->shows==Shows::icon,
                                "A row scrolled out of the icon window keeps its icon when the lower rows' icons show (offset "+std::to_string(bottom)+")");
                            const bool up=wheel(1);drainIcons();std::string seen;const bool cached=cachedAtOnce(4,seen);const bool late=volumeCanvas->iconsChanged(time);
                            hostCheck(up&&volumeCanvas->applicationScrollOffset()==0&&cached&&!late,"Scrolling back up the app list shows the cached icons at once (offset "+
                                std::to_string(volumeCanvas->applicationScrollOffset())+", rows"+seen+", late "+std::to_string(late)+")");
                        }else hostCheck(false,"The Volume app list has a client rectangle");
                        // Back on App volume after its page went stale while another
                        // module showed (a render-scale change): the page is rebuilt
                        // before it is active, and the activation shows the cached
                        // icons at once, without loading them again.
                        if(workModeModuleOwner&&registry.enabled(*workModeModuleOwner)){
                            const auto jobs=volumeIcons->stats().jobs;
                            selectModule(core::Module::workMode,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                            const bool hidden=!volumeCanvas->isActive();volumeCanvas->renderScaleChanged();
                            selectModule(core::Module::volume,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                            std::string seen;const bool cached=cachedAtOnce(4,seen);const bool late=volumeCanvas->iconsChanged(time);
                            hostCheck(hidden&&volumeCanvas->isActive()&&volumeCanvas->tab()==1&&cached&&!late&&volumeIcons->stats().jobs==jobs,
                                "Returning to App volume after a rebuild while hidden shows the cached icons at once, without loading them again (rows"+seen+", late "+std::to_string(late)+", jobs "+
                                std::to_string(volumeIcons->stats().jobs-jobs)+")");
                        }else hostCheck(false,"Work Mode is available for the Volume stale-return check");
                    }
                    uia.disconnectOwners();hostCheck(volumeModuleOwner->automationCount()==0&&uia.groups()==0,"Concealing disconnects every fragment");
                    uia.shutdown();
                }
                // Every module's UI Automation group under the real HUD root:
                // named after its module, children navigate back to it, and the
                // root's hit test finds a projected control (built-in owners and
                // the module areas through the ModuleOwner hooks).
                const auto same=[](IUnknown*a,IUnknown*b){ComPtr<IUnknown>x,y;if(!a||!b||FAILED(a->QueryInterface(IID_PPV_ARGS(&x)))||FAILED(b->QueryInterface(IID_PPV_ARGS(&y))))return false;return x.Get()==y.Get();};
                const auto findGroup=[&](HudAutomation&probe,std::string_view caption)->ComPtr<IRawElementProviderFragment>{
                    ComPtr<IRawElementProviderFragment>root,group;if(FAILED(probe.root()->QueryInterface(IID_PPV_ARGS(&root))))return nullptr;
                    for(HRESULT hr=root->Navigate(NavigateDirection_FirstChild,&group);SUCCEEDED(hr)&&group;){
                        if(textProperty(group.Get(),UIA_NamePropertyId)==caption)return group;
                        ComPtr<IRawElementProviderFragment>next;hr=group->Navigate(NavigateDirection_NextSibling,&next);group=next;}
                    return nullptr;};
                const auto groupProbe=[&](core::Module module,ModuleOwner*owner,std::optional<std::size_t>children){
                    if(!owner||!registry.enabled(*owner))return;
                    const std::string id(core::moduleIdentifier(module));
                    selectModule(module,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    HudAutomation probe(host.hwnd(),automationSource());(void)probe.refresh();
                    const auto group=findGroup(probe,moduleCaption(id,watchAppearance.language,id));
                    hostCheck(group&&owner->automationCount()>0,"The "+id+" controls are listed in a UI Automation group named after the module");
                    if(children)hostCheck(owner->automationCount()==*children,"The "+id+" group lists "+std::to_string(*children)+" controls ("+std::to_string(owner->automationCount())+")");
                    ComPtr<IRawElementProviderFragment>first,parent;
                    hostCheck(group&&SUCCEEDED(group->Navigate(NavigateDirection_FirstChild,&first))&&first&&SUCCEEDED(first->Navigate(NavigateDirection_Parent,&parent))&&same(parent.Get(),group.Get()),
                        "The "+id+" controls navigate back to their group");
                    bool hit=false;
                    for(std::size_t n=0;n<owner->automationCount()&&!hit;++n){
                        ComPtr<IRawElementProviderFragment>child,found;UiaRect r{};
                        if(owner->automationChild(n,&child)<0||!child||FAILED(child->get_BoundingRectangle(&r))||!(r.width>0&&r.height>0))continue;
                        hit=SUCCEEDED(probe.root()->ElementProviderFromPoint(r.left+r.width/2,r.top+r.height/2,&found))&&found;}
                    hostCheck(hit,"The root's hit test reaches a projected "+id+" control");
                    probe.disconnectOwners();hostCheck(owner->automationCount()==0,"Concealing disconnects the "+id+" controls");
                    probe.shutdown();};
                const auto areaOwner=[&](std::string_view name)->ModuleOwner*{for(auto&a:externalModules)if(a.name==name)return a.owner.get();return nullptr;};
                groupProbe(core::Module::workMode,workModeModuleOwner.get(),std::nullopt);
                groupProbe(core::Module::fileShelf,shelfModuleOwner.get(),std::nullopt);
                groupProbe(core::Module::archive,archiveModuleOwner.get(),std::nullopt);
                groupProbe(core::Module::mediaAssembly,areaOwner("mediaAssembly"),std::nullopt);
                // Now Playing: track, seek, previous, play/pause, next, Fill cover, volume, lyrics.
                groupProbe(core::Module::nowPlaying,areaOwner("nowPlaying"),std::size_t{8});
                groupProbe(core::Module::account,areaOwner("account"),std::nullopt);
                groupProbe(core::Module::profile,areaOwner("profile"),std::nullopt);
                // The provider modules' Mac accessibility buttons (and the telemetry
                // status text) through their built-in adapters.
                groupProbe(core::Module::clipboard,clipboardModuleOwner.get(),std::nullopt);
                groupProbe(core::Module::eventLog,eventLogModuleOwner.get(),std::nullopt);
                groupProbe(core::Module::activityMonitor,activityModuleOwner.get(),std::nullopt);
                groupProbe(core::Module::storage,storageModuleOwner.get(),std::nullopt);
                // Settings (the design library's UIA tree): each page's controls in
                // a group named after the page; a switch toggled through UI
                // Automation changes its preference exactly like its click and
                // reports the new state.
                if(settingsUI&&settingsModuleOwner&&registry.enabled(*settingsModuleOwner)){
                    for(const auto page:{core::Module::system,core::Module::display,core::Module::about})groupProbe(page,settingsModuleOwner.get(),std::nullopt);
                    selectModule(core::Module::system,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                    auto focusLost=controlPeer(*settingsModuleOwner,"focus");
                    const bool original=settingsUI->controller().configuration().boolean("closeOnFocusLost");
                    ComPtr<IRawElementProviderSimple>simple;ComPtr<IUnknown>provider;ComPtr<IToggleProvider>toggle;ToggleState state{};
                    hostCheck(focusLost&&SUCCEEDED(focusLost.As(&simple))&&SUCCEEDED(simple->GetPatternProvider(UIA_TogglePatternId,&provider))&&provider&&SUCCEEDED(provider.As(&toggle))&&
                        SUCCEEDED(toggle->get_ToggleState(&state))&&(state==ToggleState_On)==original,"Settings > System lists Close when focus lost as a switch in its saved state");
                    hostCheck(toggle&&toggle->Toggle()==S_OK&&settingsUI->controller().configuration().boolean("closeOnFocusLost")!=original&&SUCCEEDED(toggle->get_ToggleState(&state))&&(state==ToggleState_On)!=original,
                        "Toggling the Settings switch through UI Automation changes the preference like its click and reports the new state");
                    present(time,true);time+=.5;
                    hostCheck(toggle&&toggle->Toggle()==S_OK&&settingsUI->controller().configuration().boolean("closeOnFocusLost")==original,"Toggling the Settings switch again restores the preference");
                    present(time,true);time+=.5;
                    auto& systemPage=settingsUI->canvas(core::Module::system);
                    const auto& areas=systemPage.page().scrollAreas();
                    hostCheck(areas.size()==1,"System and its hotkey settings share one scrolling list");
                    const auto offset=areas.front()->offset();
                    areas.front()->setOffset(areas.front()->maximumOffset());
                    present(time,true);time+=.1;(void)uia.refresh();
                    auto record=controlPeer(*settingsModuleOwner,"capture");
                    ComPtr<IInvokeProvider> invoke;
                    hostCheck(record&&controlPeer(*settingsModuleOwner,"hotkeyEnabled")&&controlPeer(*settingsModuleOwner,"keyReset")&&
                        SUCCEEDED(record.As(&invoke))&&invoke->Invoke()==S_OK&&systemPage.capturingShortcut(),
                        "System lists all three hotkey controls and starts recording from the accessible keycaps");
                    systemPage.cancelCapture();
                    systemPage.page().scrollAreas().front()->setOffset(offset);
                    present(time,true);time+=.1;
                    uia.disconnectOwners();hostCheck(settingsModuleOwner->automationCount()==0,"Concealing disconnects the Settings controls");uia.shutdown();
                }
                // The host re-lists the peers when a module switch settles, and when
                // the active module's accept-input changes, once a client asked for
                // the root (Application::present): the module a click selected is
                // listed with no further input, though at the click it accepted none.
                if(settingsUI&&settingsModuleOwner&&registry.enabled(*settingsModuleOwner)&&volumeModuleOwner&&registry.enabled(*volumeModuleOwner)){
                    const auto settle=[&](unsigned frames){for(unsigned frame=0;frame<frames;++frame)present(time+double(frame)/60,true);time+=double(frames)/60+.1;};
                    selectModule(core::Module::volume,time);settle(40);
                    // A UIA client asks the HUD window for its root (automationObject).
                    automation=std::make_unique<HudAutomation>(host.hwnd(),automationSource());automationChanged();refreshAutomation();
                    hostCheck(volumeModuleOwner->automationCount()>0&&settingsModuleOwner->automationCount()==0,"With a UIA client connected the shown Volume controls are listed");
                    // The click's content event: the switch has only begun.
                    selectModule(core::Module::system,time);refreshAutomation();
                    hostCheck(settingsModuleOwner->automationCount()==0,"At the click the incoming System page accepts no input yet and lists nothing");
                    settle(40);
                    hostCheck(findGroup(*automation,moduleCaption("system",watchAppearance.language,"system"))&&controlPeer(*settingsModuleOwner,"focus")&&volumeModuleOwner->automationCount()==0,
                        "Once the switch settles the host lists the System page's controls with no further input; Volume's are gone");
                    const auto refreshes=automation->stats().refreshes;settle(10);
                    hostCheck(automation->stats().refreshes==refreshes,"Settled frames only compare: nothing is listed again");
                    // The layout prompt: the UI scale slider's new value raises "Keep
                    // this UI scale?" on the shared confirm bar, whose pills the overlay
                    // lists; Revert restores the scale and the page stays listed.
                    selectModule(core::Module::display,time);refreshAutomation();settle(40);
                    auto range=rangePeer(*settingsModuleOwner,"uiScale");
                    hostCheck(range&&
                        range->SetValue(1.5)==S_OK&&settingsUI->controller().scalePending(),"The settled Display page is listed and its UI scale slider previews a new scale");
                    settle(12);
                    auto&overlay=designOverlay->context().overlay();
                    hostCheck(overlay.isConfirming()&&overlay.confirmState().request()->id=="layout"&&overlay.confirmState().request()->countdown.has_value()&&designOverlay->automationCount()>0,
                        "The layout prompt shows on the shared confirm bar with its countdown, and its pills are listed");
                    hostCheck(overlay.decide(modules::design::ConfirmState::Decision::cancel),"Revert on the bar restores the UI scale");
                    settle(40);
                    hostCheck(!overlay.isConfirming()&&!settingsUI->controller().scalePending()&&controlPeer(*settingsModuleOwner,"uiScale"),"Once the bar is gone the Display page is listed, with no further input");
                    selectModule(core::Module::volume,time);refreshAutomation();settle(40);
                    hostCheck(volumeModuleOwner->automationCount()>0&&settingsModuleOwner->automationCount()==0,"Switching back lists the Volume controls with no further input");
                    automation->disconnectOwners();automation->shutdown();automation.reset();
                }
                // Keyboard focus under the real root (GetFocus): the open Notes
                // editor is the focused element of the root and of its group;
                // finishing it leaves no Notes element focused.
                if(notesModuleOwner&&registry.enabled(*notesModuleOwner)){
                    selectModule(core::Module::notes,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    std::vector<gpu::NotesAutomationElement>elements;notes->automationElements(elements);std::string edit;
                    for(const auto&e:elements)if(e.enabled&&e.id.starts_with("note:")&&e.id.ends_with(":edit")){edit=e.id;break;}
                    hostCheck(!edit.empty()&&notes->perform(edit,time),"A Notes text card opens its editor through its accessible Edit action");
                    for(unsigned frame=1;frame<=20;++frame)present(time+double(frame)/60,true);time+=.5;
                    HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                    ComPtr<IRawElementProviderFragment>focusedRoot,focusedGroup;ComPtr<IRawElementProviderFragmentRoot>groupRoot;
                    const auto group=findGroup(uia,moduleCaption("notes",watchAppearance.language,"notes"));
                    hostCheck(SUCCEEDED(uia.root()->GetFocus(&focusedRoot))&&focusedRoot&&textProperty(focusedRoot.Get(),UIA_AutomationIdPropertyId).starts_with("notes:editor:"),
                        "The HUD root's GetFocus returns the open Notes editor");
                    hostCheck(group&&SUCCEEDED(group.As(&groupRoot))&&SUCCEEDED(groupRoot->GetFocus(&focusedGroup))&&same(focusedGroup.Get(),focusedRoot.Get()),
                        "The Notes group's GetFocus returns the same editor");
                    hostCheck(notes->finish(),"The Notes editor finishes");present(time,true);time+=.5;(void)uia.refresh();
                    ComPtr<IRawElementProviderFragment>afterwards;
                    hostCheck(SUCCEEDED(uia.root()->GetFocus(&afterwards))&&(!afterwards||!textProperty(afterwards.Get(),UIA_AutomationIdPropertyId).starts_with("notes:editor:")),
                        "No Notes editor holds the focus once it finished");
                    uia.disconnectOwners();uia.shutdown();
                }
                // The source navigation's accessibility buttons (HUDSourceWatchView):
                // bound entries carry their titles and the selected module the
                // value Selected, the red power button is listed, the root's hit
                // test reaches an entry, and Scroll modules down scrolls like the
                // Mac scrollDesktopNavigation (with source input enabled, restored afterwards).
                if(navigationAutomation&&registry.enabled(*navigationAutomation)){
                    selectModule(core::Module::notes,time);session->setScrollPosition(1,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    const bool inputBefore=session->inputEnabled();session->setInputEnabled(true,time);present(time,true);
                    HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                    const auto notesTitle=moduleCaption("notes",watchAppearance.language,"notes");
                    const auto selectedText=core::localized("Selected","已选择",watchAppearance.language==core::Language::system?core::Language::english:watchAppearance.language);
                    ComPtr<IRawElementProviderFragment>notesEntry,quitButton,scrollUp,scrollDown;std::size_t selectedEntries{};
                    for(std::size_t n=0;n<navigationAutomation->automationCount();++n){ComPtr<IRawElementProviderFragment>f;
                        if(FAILED(navigationAutomation->automationChild(n,&f))||!f)continue;
                        const auto id=textProperty(f.Get(),UIA_AutomationIdPropertyId);const auto value=textProperty(f.Get(),UIA_ValueValuePropertyId);
                        if(value==selectedText)++selectedEntries;
                        if(textProperty(f.Get(),UIA_NamePropertyId)==notesTitle&&id.starts_with("navigation:")&&!notesEntry)notesEntry=f;
                        if(id.starts_with("navigation:quit:"))quitButton=f;if(id=="navigation:scrollUp")scrollUp=f;if(id=="navigation:scrollDown")scrollDown=f;}
                    hostCheck(notesEntry&&selectedEntries==1&&textProperty(notesEntry.Get(),UIA_ValueValuePropertyId)==selectedText,
                        "The source navigation lists the selected Notes entry, the only one valued Selected");
                    hostCheck(quitButton!=nullptr,"The source navigation lists the red power button");
                    UiaRect r{};ComPtr<IRawElementProviderFragment>found;if(notesEntry)(void)notesEntry->get_BoundingRectangle(&r);
                    hostCheck(r.width>0&&r.height>0&&SUCCEEDED(uia.root()->ElementProviderFromPoint(r.left+r.width/2,r.top+r.height/2,&found))&&same(found.Get(),notesEntry.Get()),
                        "The root's hit test finds the Notes navigation entry");
                    const auto enabled=[&](const ComPtr<IRawElementProviderFragment>&f){ComPtr<IRawElementProviderSimple>simple;VARIANT v;VariantInit(&v);
                        const bool on=f&&SUCCEEDED(f.As(&simple))&&SUCCEEDED(simple->GetPropertyValue(UIA_IsEnabledPropertyId,&v))&&v.vt==VT_BOOL&&v.boolVal==VARIANT_TRUE;VariantClear(&v);return on;};
                    hostCheck(scrollUp&&scrollDown&&!enabled(scrollUp)&&enabled(scrollDown),"At the top only Scroll modules down is enabled");
                    const double before=session->scrollPosition();ComPtr<IInvokeProvider>invoke;
                    hostCheck(scrollDown&&SUCCEEDED(scrollDown.As(&invoke))&&invoke->Invoke()==S_OK&&session->scrollPosition()<before-1e-9,"Scroll modules down scrolls the navigation like the Mac button");
                    for(unsigned frame=1;frame<=20;++frame)present(time+double(frame)/60,true);time+=.5;(void)uia.refresh();
                    hostCheck(enabled(scrollUp),"After scrolling, Scroll modules up is enabled");
                    session->setScrollPosition(1,time);session->setInputEnabled(inputBefore,time);present(time,true);time+=.5;
                    uia.disconnectOwners();hostCheck(navigationAutomation->automationCount()==0,"Concealing disconnects the navigation buttons");uia.shutdown();
                }
                // Map, Calendar and the minigame (the Reader's ran in cycle 0).
                const auto month=calendar?calendar->month():endfield::modules::CalendarDay{};
                if(operation){
                    const auto zoom=operation->camera().zoom;
                    peerProbe(core::Module::map,mapModuleOwner.get(),{{"operation.zoomIn",[&]{return operation->camera().zoom>zoom;}},
                        {"operation.reset",[&]{return std::abs(operation->camera().zoom-zoom)<1e-9;}}});
                }
                if(oem)peerProbe(core::Module::oem,oemModuleOwner.get(),{});
                peerProbe(core::Module::calendar,calendarModuleOwner.get(),{{"calendar.nextMonth",[&]{return calendar->month()!=month;}},{"calendar.previousMonth",[&]{return calendar->month()==month;}}});
                peerProbe(core::Module::minigame,gameModuleOwner.get(),{{"rules",[&]{return game->rulesPresented();}},{"popover.close",[&]{return !game->rulesPresented();}}});
                // The Power navigation entry (powerCharge presents no module):
                // its group is named Power and its help is the live reading.
                if(auto*power=areaOwner(power::PowerAreaService::ownerName);power&&registry.enabled(*power)&&powerArea()){
                    selectModule(core::Module::notes,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                    ComPtr<IRawElementProviderFragment>entry;
                    for(std::size_t n=0;n<power->automationCount()&&!entry;++n){ComPtr<IRawElementProviderFragment>f;if(SUCCEEDED(power->automationChild(n,&f))&&f&&textProperty(f.Get(),UIA_AutomationIdPropertyId)=="power")entry=f;}
                    hostCheck(entry&&textProperty(entry.Get(),UIA_HelpTextPropertyId)==powerArea()->powerAccessibilityLabel(),"The Power navigation entry's help is the live charge reading");
                    UiaRect r{};ComPtr<IRawElementProviderFragment>found;if(entry)(void)entry->get_BoundingRectangle(&r);
                    hostCheck(r.width>0&&r.height>0&&SUCCEEDED(uia.root()->ElementProviderFromPoint(r.left+r.width/2,r.top+r.height/2,&found))&&same(found.Get(),entry.Get()),"The root's hit test finds the Power navigation entry");
                    uia.disconnectOwners();uia.shutdown();
                }
                // Services the host publishes for the areas.
                if(areaHost&&eventOwner)hostCheck(areaHost->find<gpu::EventLogOwner>(gpu::eventLogOwnerServiceKey)==eventOwner.get(),"The Event Log owner is published read-only for the areas");
                if(areaHost&&calendar)hostCheck(areaHost->find<endfield::areas::CalendarReminderActivationSink>(endfield::areas::calendarReminderActivationKey)!=nullptr,"Calendar publishes its reminder-click refresh");
                if(settingsUI&&updates())hostCheck(!settingsUI->controller().updateStatus().automaticTitle.empty()&&settingsUI->controller().updateStatus().automaticTitle==updates()->automaticTitle(settingsLanguage(configuration)),
                    "About's update rows come from the windowsUpdates area");
                // Settings > Display: the colour and logo dialogs are requested, never opened here.
                if(settingsUI){const auto colors=colorRequests,logos=logoRequests;requestThemeColor();choosePicture(false);
                    hostCheck(colorRequests==colors+1&&logoRequests==logos+1&&!themeColorQueued&&pickerOwner==PickerOwner::none,"Theme color and center logo dialogs are requested without opening in hidden coverage");}
                // The center logo (setDesktopCenterLogo): a preset and an imported
                // custom wordmark bind "desktop.center-logo" to EndfieldText and
                // hide its glow; the packet logo returns and the pixels retire.
                if(settingsUI&&materials&&!centerLogoMainID.empty()&&args.resources&&!args.resources("common.centerLogos").empty()){
                    const auto choose=[&](std::string_view choice,std::optional<std::string>revision){
                        auto next=settingsUI->controller().committed();next.set("centerLogo",std::string(choice));if(revision)next.set("centerLogoRevision",*revision);
                        settingsUI->controller().update(std::move(next),time);present(time,true);drainUtility(time);
                        for(unsigned frame=1;frame<=3;++frame)present(time+double(frame)/60,true);time+=.1;};
                    const auto bound=[&](unsigned width,unsigned height){
                        const auto&base=idCard?idCard->baseline():*desktopBaseline;const auto image=base.images.find(centerLogoMainID);const auto info=materials->textureInfo("desktop.center-logo");
                        return image!=base.images.end()&&image->second.texture=="desktop.center-logo"&&image->second.size==std::array<float,2>{float(width),float(height)}&&image->second.displaySize&&
                            std::abs((*image->second.displaySize)[1]-65)<1e-9&&base.normalMaterialNodes.contains(centerLogoMainID)&&(centerLogoGlowID.empty()||base.hiddenNodes.contains(centerLogoGlowID))&&info.has_value();};
                    choose("rhineLab",std::nullopt);
                    hostCheck(bound(692,97),"The Rhine Lab preset binds its 692 x 97 wordmark to EndfieldText and hides the glow");
                    const auto revision=gpu::importCenterLogo(args.resources("common.centerLogos")/"babel.png",args.dataRoot/"CenterLogo");
                    settingsUI->setCustomLogo(revision,time);present(time,true);drainUtility(time);for(unsigned frame=1;frame<=3;++frame)present(time+double(frame)/60,true);time+=.1;
                    hostCheck(configuration.string("centerLogo")=="custom"&&bound(648,176),"An imported custom logo is stored as CenterLogo/<revision>.png and bound");
                    choose("endfield",std::nullopt);
                    const auto&base=idCard?idCard->baseline():*desktopBaseline;
                    hostCheck(!base.images.contains(centerLogoMainID)&&!base.normalMaterialNodes.contains(centerLogoMainID)&&(centerLogoGlowID.empty()||!base.hiddenNodes.contains(centerLogoGlowID))&&!materials->textureInfo("desktop.center-logo"),
                        "The Endfield logo restores the packet artwork and retires the registered pixels");
                }
                // Display > Pointer (setPointer): PRTS and a custom picture each give
                // the HUD a cursor of their own with their click point; Endfield
                // brings back the original cursor.
                if(settingsUI&&args.resources&&!args.resources("common.pointers").empty()&&!args.resources("common.centerLogos").empty()){
                    const auto choose=[&](const std::function<void(ehud::data::Settings&)>&change){
                        auto next=settingsUI->controller().committed();change(next);
                        settingsUI->controller().update(std::move(next),time);present(time,true);drainUtility(time);present(time+1./60,true);time+=.1;};
                    const auto hotspot=[&]()->std::optional<std::pair<unsigned,unsigned>>{
                        ICONINFO info{};if(!pointerCursor.handle()||!GetIconInfo(static_cast<HICON>(pointerCursor.handle()),&info))return std::nullopt;
                        if(info.hbmColor)DeleteObject(info.hbmColor);if(info.hbmMask)DeleteObject(info.hbmMask);
                        return std::pair{unsigned(info.xHotspot),unsigned(info.yHotspot)};};
                    const auto prts=gpu::decodePRTSPointer(args.resources("common.pointers"));
                    choose([](ehud::data::Settings&s){s.set("pointerStyle","prts");});
                    hostCheck(prts&&hotspot()==std::pair{prts->hotspotX,prts->hotspotY},"PRTS gives the HUD a cursor of its own that clicks at its tip");
                    const auto revision=gpu::importCenterLogo(args.resources("common.centerLogos")/"babel.png",args.dataRoot/"Pointer",true);
                    const auto picture=gpu::decodeCenterLogoRevision(args.dataRoot/"Pointer",revision);
                    const auto custom=picture?modules::customPointerArt(*picture,.5,1):std::nullopt;
                    choose([&](ehud::data::Settings&s){s.set("pointerStyle","custom");s.set("pointerRevision",revision);s.set("pointerClickX",.5);s.set("pointerClickY",1.);});
                    hostCheck(custom&&hotspot()==std::pair{custom->hotspotX,custom->hotspotY},"A custom picture gives the HUD a cursor that clicks at its chosen point");
                    choose([](ehud::data::Settings&s){s.set("pointerStyle","endfield");});
                    hostCheck(!pointerCursor.handle(),"The Endfield pointer brings back the original cursor");
                }
                // The desktop clock (SystemHUDView.clockPoint): hover, a style
                // indicator, a horizontal swipe and the Work Mode click.
                if(chrome&&settingsUI){
                    selectModule(core::Module::notes,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    const auto world=chrome->statusWorld();
                    const auto viewProjection=gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale);
                    const auto client=[&](core::Point local)->std::optional<core::Point>{if(!world)return std::nullopt;const auto p=core::Projection::viewport(viewProjection**world,metrics.pixelWidth,metrics.pixelHeight).project(local);
                        if(!p)return std::nullopt;return core::Point{p->x/metrics.scale,p->y/metrics.scale};};
                    const auto original=configuration.string("clockStyle");
                    const auto indicator=source::DesktopClockArtworkPlan::indicatorRect(3);
                    const auto rail=client({indicator.x+indicator.width/2,indicator.y+indicator.height/2});const auto body=client({170,50});
                    hostCheck(rail&&body&&clockPoint(*rail)&&source::DesktopClockArtworkPlan::indicatorAt(*clockPoint(*rail))==3u&&clockPoint(*body)&&!source::DesktopClockArtworkPlan::indicatorAt(*clockPoint(*body)),
                        "The status panel's projected hit test finds the clock and its style indicators");
                    if(rail&&body){
                        clockHover({PointerKind::move,PointerButton::none,body->x,body->y});const bool hovered=chromeContent.clockHovered;
                        clockHover({PointerKind::leave,PointerButton::none,body->x,body->y});
                        hostCheck(hovered&&!chromeContent.clockHovered,"Hovering the clock raises its plate; leaving restores it");
                        hostCheck(clockPress({PointerKind::down,PointerButton::left,rail->x,rail->y},time)&&settingsUI->controller().committed().string("clockStyle")=="rail","A style indicator selects that clock style");
                        present(time+.05,true);time+=.1;
                        (void)clockWheel({body->x,body->y,1,true,0,3},time);(void)clockWheel({body->x,body->y,1,true,0,3},time+.05);(void)clockWheel({body->x,body->y,1,true,0,3},time+.1);
                        hostCheck(settingsUI->controller().committed().string("clockStyle")=="stacked","A horizontal swipe over the clock advances its style once (28 points)");
                        (void)clockWheel({body->x,body->y,3,true,0,3},time+.15);
                        hostCheck(settingsUI->controller().committed().string("clockStyle")=="stacked","One swipe changes the style at most once");
                        present(time+.2,true);time+=.5;
                        hostCheck(clockPress({PointerKind::down,PointerButton::left,body->x,body->y},time)&&notes->selected()==core::Module::workMode,"Clicking the clock opens Work Mode");
                        for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                        // layoutClockControls: the clock's UIA buttons under the HUD root.
                        if(clockAutomation){HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                            ComPtr<IRawElementProviderFragment>style;std::string selected;
                            for(std::size_t n=0;n<clockAutomation->automationCount();++n){ComPtr<IRawElementProviderFragment>f;
                                if(SUCCEEDED(clockAutomation->automationChild(n,&f))&&f){const auto id=textProperty(f.Get(),UIA_AutomationIdPropertyId);
                                    if(id=="clock:style:2")style=f;if(!textProperty(f.Get(),UIA_ValueValuePropertyId).empty())selected=id;}}
                            hostCheck(clockAutomation->automationCount()==6&&selected=="clock:style:4","The clock lists Work Mode and five style buttons; the selected style's value is Selected");
                            ComPtr<IInvokeProvider>invoke;
                            hostCheck(style&&SUCCEEDED(style.As(&invoke))&&invoke->Invoke()==S_OK&&settingsUI->controller().committed().string("clockStyle")=="dial","Invoking a clock style button selects that style");
                            present(time,true);time+=.1;uia.disconnectOwners();hostCheck(clockAutomation->automationCount()==0,"Concealing disconnects the clock buttons");uia.shutdown();}
                        auto restore=settingsUI->controller().committed();restore.set("clockStyle",original);settingsUI->controller().update(std::move(restore),time);present(time,true);time+=.1;
                    }
                }
                // Project the fixture's meters through the same camera and route
                // their presses through the host. No system device is connected.
                if(chrome&&settingsUI&&!production()){
                    hostCheck(rimDevices&&rimAutomation&&rimDisplay&&rimDisplay->persistentID==u"fixture.internal",
                        "Hidden module coverage uses the synthetic rim devices");
                    selectModule(core::Module::display,time);
                    for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);
                    time+=1;
                    HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                    hostCheck(rimAcceptsInput()&&rimAutomation->automationCount()==source::rimKinds.size(),
                        "Both visible rim controls expose accessible sliders");
                    auto& display=settingsUI->canvas(core::Module::display);
                    for(const auto kind:source::rimKinds){
                        const bool volume=kind==source::RimKind::volume;
                        const auto id=volume?"rim.volume":"rim.brightness";
                        const auto setting=volume?"volumeOnRim":"brightnessOnRim";
                        auto& control=rimControl(kind);
                        auto& other=rimControl(volume?source::RimKind::brightness:source::RimKind::volume);
                        const auto original=control.reading(),untouched=other.reading();
                        auto range=rangePeer(*rimAutomation,id);
                        double level{};
                        hostCheck(original&&untouched&&range&&range->SetValue(37)==S_OK&&range->get_Value(&level)==S_OK&&level==37&&
                            control.reading()==source::RimReading{37,false}&&other.reading()==untouched,
                            std::string(id)+" changes just its own reading through UI Automation");
                        // Portions of the band can lie behind buttons or pinned notes.
                        std::optional<core::Point> start;
                        for(unsigned n=1;n<100&&!start;++n){
                            const auto p=session->rimPoint(kind,n);
                            if(p&&rimAt(*p)==kind)start=p;
                        }
                        hostCheck(start&&onPointer({PointerKind::down,PointerButton::left,start->x,start->y})&&
                            rimHeld==kind&&environment.pointerLocked&&control.isDragging()&&range->SetValue(19)==UIA_E_INVALIDOPERATION,
                            std::string(id)+" captures an uncovered press and blocks competing adjustments");
                        const auto end=session->rimPoint(kind,83);
                        hostCheck(end&&onPointer({PointerKind::move,PointerButton::none,end->x,end->y,MK_LBUTTON})&&
                            control.reading()==source::RimReading{83,false}&&other.reading()==untouched,
                            std::string(id)+" follows the projected drag without moving the other meter");
                        if(volume){
                            session->setInputEnabled(false,time);
                            hostCheck(onPointer({PointerKind::move,PointerButton::none,start->x,start->y,MK_LBUTTON})&&
                                !control.isDragging()&&rimHeld==kind&&control.reading()==source::RimReading{83,false},
                                "A suspended HUD stops rim writes and retains the release");
                            session->setInputEnabled(true,time);
                        }
                        hostCheck(onPointer({volume?PointerKind::up:PointerKind::captureLost,volume?PointerButton::left:PointerButton::none,end->x,end->y})&&
                            !rimHeld&&!control.isDragging()&&environment.pointerLocked==pointerLocked(),
                            std::string(id)+" releases its gesture on mouse-up or capture loss");
                        (void)uia.refresh();
                        hostCheck(range->get_Value(&level)==S_OK&&level==83&&range->SetValue(original->percent)==S_OK&&control.reading()==original,
                            std::string(id)+" reports the drag through UI Automation and accepts adjustments again");
                        hostCheck(display.performAccessibilityAction(setting,time),"The rim switch is available on Display");
                        present(time,true);time+=.1;(void)uia.refresh();
                        hostCheck(!control.reading()&&!session->rimBounds(kind)&&!controlPeer(*rimAutomation,id)&&
                            rimAutomation->automationCount()==1&&other.reading()==untouched,
                            std::string(id)+" disappears independently from the HUD and UI Automation");
                        hostCheck(display.performAccessibilityAction(setting,time),"The rim switch can be restored");
                        present(time,true);time+=.1;(void)uia.refresh();
                        hostCheck(control.reading()==original&&rangePeer(*rimAutomation,id),
                            std::string(id)+" restores its own reading when shown again");
                    }
                    uia.disconnectOwners();hostCheck(!rimAutomation->automationCount(),"Concealing disconnects the rim sliders");uia.shutdown();
                }
                // Display > HUD elements > Edit position and size (SystemHUDView
                // overlay placement, Mac a93b2c5 ... fe3f046): the strip and its marks
                // on the top layer, the inputs beside placement off (the clock's
                // peers withdrawn, its press refused), the cursor (open over an
                // element, closed while dragging, normal over the strip), a drag,
                // a size slider, the strip beside the element dragged, a theme
                // flip, Esc dropping the draft (the clock's peers back), the HUD
                // closing dropping it, and Return saving the placement as drawn
                // with a title text committed in the same turn.
                if(chrome&&settingsUI&&hudElements){
                    using G=core::OverlayGeometry;
                    selectModule(core::Module::notes,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    const auto saved=appliedOverlayLayout;
                    const auto world=chrome->statusWorld();
                    const auto viewProjection=gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale);
                    std::optional<core::Point> clockBody;
                    if(world)if(const auto p=core::Projection::viewport(viewProjection**world,metrics.pixelWidth,metrics.pixelHeight).project({170,50}))clockBody=core::Point{p->x/metrics.scale,p->y/metrics.scale};
                    // A strip slider through its UI Automation peer (RangeValue).
                    const auto setStripSlider=[&](std::string_view id,double value){
                        HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                        auto range=rangePeer(*hudElements,id);
                        const bool applied=range&&range->SetValue(value)==S_OK;
                        uia.disconnectOwners();uia.shutdown();return applied;};
                    const auto drag=[&](core::Point from,core::Point by){
                        (void)hudElements->pointer({PointerKind::down,PointerButton::left,from.x,from.y},time);
                        (void)hudElements->pointer({PointerKind::move,PointerButton::none,from.x+by.x,from.y+by.y},time+.05);
                        (void)hudElements->pointer({PointerKind::up,PointerButton::left,from.x+by.x,from.y+by.y},time+.1);present(time+.15,true);time+=.2;};
                    hostCheck(clockBody&&clockAcceptsInput(),"Before placing the clock takes input");
                    beginOverlayPlacement(time);for(unsigned frame=0;frame<30;++frame)present(time+double(frame)/60,true);time+=.6;
                    hostCheck(placingOverlay()&&hudElements->strip()&&!allowsInputBesidePlacement()&&!clockAcceptsInput()&&!rimAcceptsInput()&&moduleInputAllowed(),
                        "Edit position and size starts placing; the clock, rim and navigation wait, the HUD keeps its module input");
                    hostCheck(registry.first(ModuleRegistry::Chain::pointerCapture,[](ModuleOwner&o,const ModuleRouting&){return o.capturesPointer();},"verify")==hudElements.get(),
                        "The placement captures the pointer ahead of every module");
                    // The top layer (b58f2e0): after the pinned notes, before the areas' modal cards.
                    hostCheck(notesModuleOwner&&!notesModuleOwner->floatingEntries().empty(),"Pinned notes are composed while placing on Notes");
                    hostCheck(composedOnTopLayer(hudElements->topEntries()),"The strip and its marks draw on the top layer, above the pinned notes and below the modal cards");
                    {   // Mac 11128791: the HUD elements draw after the pinned notes, in the order
                        // tags < title < Sanity < power bar, and before the strip.
                        const auto at=[&](const gpu::LayerScene*scene)->std::optional<std::size_t>{for(std::size_t n=0;n<ordered.size();++n)if(ordered[n].scene==scene)return n;return std::nullopt;};
                        std::size_t lastNote{};for(const auto&e:notesModuleOwner->floatingEntries())if(const auto n=at(e.scene))lastNote=std::max(lastNote,*n);
                        std::optional<std::size_t>firstStrip;for(const auto&e:hudElements->topEntries())if(const auto n=at(e.scene);n&&(!firstStrip||*n<*firstStrip))firstStrip=n;
                        std::vector<std::size_t>order;
                        const auto first=[&](std::span<const gpu::LayerCompositionEntry>entries){for(const auto&e:entries)if(const auto n=at(e.scene)){order.push_back(*n);return true;}return false;};
                        auto*bar=externalOwner(power::PowerAreaService::ownerName);ModuleOwner*gauge{};
                        registry.forEach([&](ModuleOwner&o){if(&o!=bar&&&o!=facilityOwner&&!o.elementEntries().empty())gauge=&o;},"verify");
                        const bool title=chrome&&chrome->titleScene()&&at(chrome->titleScene());if(title)order.push_back(*at(chrome->titleScene()));
                        const bool drawn=title&&gauge&&first(gauge->elementEntries())&&bar&&first(bar->elementEntries());
                        hostCheck(drawn&&firstStrip&&std::is_sorted(order.begin(),order.end())&&order.front()>lastNote&&order.back()<*firstStrip,
                            "The title, the Sanity gauge and the power bar draw in that order above the pinned notes and below the strip");}
                    if(clockBody)hostCheck(!clockPress({PointerKind::down,PointerButton::left,clockBody->x,clockBody->y},time),"The clock refuses its press while placing");
                    {std::vector<HudButtonPeer> peers;navigationPeers(peers);
                        hostCheck(!peers.empty()&&std::none_of(peers.begin(),peers.end(),[&](const HudButtonPeer&peer){return navigationPress(peer);}),"The module, Quit and scroll buttons are refused while placing");}
                    if(clockAutomation){HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                        hostCheck(clockAutomation->automationCount()==0&&hudElements->automationCount()==5,"The clock's peers are withdrawn; the strip lists three sliders and two pills");
                        uia.disconnectOwners();uia.shutdown();}
                    // Sanity size 150 %: the draft the HUD shows and the gauge's drawn frame follow.
                    {const auto revision=overlayLayoutRevision;
                        hostCheck(setStripSlider("sanity",150)&&hudElements->draft()&&hudElements->draft()->sanity.size==1.5&&shownOverlayLayout().sanity.size==1.5&&overlayLayoutRevision>revision&&
                            std::abs(hudElements->frames()[G::index(G::Element::sanity)].width-G::gauge.width*1.5)<1e-6,"The Sanity size slider sizes the gauge in the draft the HUD shows");}
                    present(time,true);time+=.1;
                    // A drag of the gauge from where it is drawn.
                    const auto frames=hudElements->frames();const auto gauge=frames[G::index(G::Element::sanity)];
                    const auto grab=hudElements->clientPoint({gauge.x+gauge.width/2,gauge.y+gauge.height/2});
                    hostCheck(grab&&cursorAt(*grab)==ModuleCursor::openHand,"The open hand shows over an element");
                    if(grab){
                        (void)hudElements->pointer({PointerKind::down,PointerButton::left,grab->x,grab->y},time);
                        hostCheck(hudElements->dragged()==G::Element::sanity&&cursorAt(*grab)==ModuleCursor::closedHand,"A press on the gauge drags it; the closed hand shows");
                        (void)hudElements->pointer({PointerKind::move,PointerButton::none,grab->x-60,grab->y+40},time+.05);
                        (void)hudElements->pointer({PointerKind::up,PointerButton::left,grab->x-60,grab->y+40},time+.1);present(time+.15,true);time+=.2;
                        const auto*draft=hudElements->draft();
                        hostCheck(draft&&draft->sanity.x<-1&&draft->sanity.y>1&&!hudElements->dragged()&&shownOverlayLayout().sanity==draft->sanity,"The drag moves the gauge in the draft the HUD shows");
                        // layoutOverlayEditor: the strip settles below the element last dragged.
                        if(const auto*editor=hudElements->strip()){
                            const auto moved=G::grown(hudElements->frames()[G::index(G::Element::sanity)],G::hitSlop);const auto title=hudElements->frames()[G::index(G::Element::title)];
                            const auto below=hudElements->clientPoint({moved.x+moved.width/2,moved.y+moved.height});
                            const auto titleCenter=hudElements->clientPoint({title.x+title.width/2,title.y+title.height/2});
                            const auto stripTop=hudElements->stripClientPoint({editor->size().width/2,0});
                            hostCheck(below&&titleCenter&&stripTop&&stripTop->y>below->y&&std::abs(stripTop->x-below->x)<std::abs(stripTop->x-titleCenter->x),"The strip sits below the gauge last dragged");}
                    }
                    if(const auto*editor=hudElements->strip();editor&&!editor->sliders().empty()){
                        const auto slider=editor->sliders().front()->layer().frame();
                        const auto over=hudElements->stripClientPoint({slider.x+slider.width/2,slider.y+slider.height/2});
                        hostCheck(over&&cursorAt(*over)==ModuleCursor::source,"The normal cursor shows over the strip");}
                    // viewDidChangeEffectiveAppearance: a theme flip rebuilds the strip from the draft.
                    if(const auto*before=hudElements->strip();before&&hudElements->draft()){
                        const auto draft=*hudElements->draft();auto flipped=moduleAppearance;flipped.dark=!flipped.dark;
                        hudElements->setAppearance(flipped,time);const auto*rebuilt=hudElements->strip();
                        const bool kept=placingOverlay()&&rebuilt&&rebuilt!=before&&hudElements->draft()&&*hudElements->draft()==draft&&rebuilt->sliders().size()==3&&rebuilt->sliders()[1]->value()==150;
                        hudElements->setAppearance(moduleAppearance,time);present(time,true);time+=.1;
                        hostCheck(kept&&placingOverlay()&&hudElements->strip()!=rebuilt,"A theme flip while placing rebuilds the strip from the draft");}
                    hostCheck(onKey({KeyKind::down,VK_ESCAPE})&&!placingOverlay()&&appliedOverlayLayout==saved&&shownOverlayLayout()==saved,"Esc drops the draft");
                    for(unsigned frame=0;frame<10;++frame)present(time+double(frame)/60,true);time+=.3;
                    hostCheck(clockAcceptsInput()&&allowsInputBesidePlacement(),"After Cancel the clock and the navigation take input again");
                    if(clockAutomation){HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                        hostCheck(clockAutomation->automationCount()>0&&hudElements->automationCount()==0,"After Cancel the clock's peers are listed again and the strip's are gone");
                        uia.disconnectOwners();uia.shutdown();}
                    // The HUD close (48584b5): a press on an element ends at once and
                    // nothing takes input; the strip, the marks and the moved draft
                    // stay drawn to fade with the close; the closed HUD drops the
                    // draft unsaved once hidden.
                    beginOverlayPlacement(time);present(time,true);time+=.1;
                    {const auto shut=hudElements->frames()[G::index(G::Element::sanity)];
                        if(const auto press=hudElements->clientPoint({shut.x+shut.width/2,shut.y+shut.height/2}))drag(*press,{-40,30});}
                    // The press is on the title, away from the gauge the strip sits beside:
                    // the close's cancel ends it with no release, so the strip stays where
                    // it is drawn (the Mac lays it out again only on a release or an alert).
                    {const auto*draft=hudElements->draft();const bool moved=draft&&draft->sanity!=saved.sanity;const auto movedDraft=draft?std::optional(*draft):std::nullopt;
                        const auto shut=hudElements->frames()[G::index(G::Element::title)];const auto press=hudElements->clientPoint({shut.x+shut.width/2,shut.y+shut.height/2});
                        const auto stripAt=[&]{const auto*strip=hudElements->strip();return strip?hudElements->stripClientPoint({strip->size().width/2,0}):std::nullopt;};
                        const auto stripBefore=stripAt();
                        if(press)(void)hudElements->pointer({PointerKind::down,PointerButton::left,press->x,press->y},time);
                        const bool pressed=hudElements->dragged()==G::Element::title;
                        hudElements->overlayClosing(time);present(time+.05,true);
                        const auto stripAfter=stripAt();
                        const bool kept=placingOverlay()&&hudElements->draft()&&*hudElements->draft()==*movedDraft&&shownOverlayLayout()==*movedDraft&&!hudElements->dragged()&&
                            !hudElements->topEntries().empty()&&!hudElements->capturesPointer()&&!hudElements->capturesKeys()&&!hudElements->covers({0,0})&&
                            stripBefore&&stripAfter&&std::abs(stripAfter->x-stripBefore->x)<.5&&std::abs(stripAfter->y-stripBefore->y)<.5;
                        const bool ignored=press&&!hudElements->pointer({PointerKind::move,PointerButton::none,press->x+50,press->y},time+.06)&&
                            !hudElements->pointer({PointerKind::up,PointerButton::left,press->x+50,press->y},time+.07)&&*hudElements->draft()==*movedDraft;
                        hostCheck(moved&&pressed&&kept&&ignored,"The HUD close ends the press and keeps the strip where it is drawn, the marks and the moved draft, taking no input");
                        (void)hudElements->hostEvent({HostEvent::Kind::overlayConcealed,0},time+.4);
                        const bool dropped=!placingOverlay()&&shownOverlayLayout()==saved&&settingsUI->controller().committed().overlayLayout(graphemes)==saved;
                        hudElements->setOverlayVisible(true,time+.4);present(time+.4,true);time+=.5;
                        hostCheck(dropped,"The hidden HUD drops the moved draft unsaved");}
                    // A Title text committed in the same turn as Edit position and size
                    // (published before a frame applies it): placing starts from it,
                    // and Return saves every placement as drawn and keeps it.
                    {auto next=settingsUI->controller().committed();auto layout=next.overlayLayout(graphemes);layout.titleText="PLACED TITLE";
                        next.setOverlayLayout(layout,graphemes);settingsUI->controller().update(std::move(next),time);}
                    const bool stale=appliedOverlayLayout.titleText!="PLACED TITLE";
                    beginOverlayPlacement(time);
                    hostCheck(stale&&placingOverlay()&&hudElements->draft()&&hudElements->draft()->titleText=="PLACED TITLE","Placing starts from the record just committed, before a frame applies it");
                    present(time,true);time+=.1;
                    const auto title=hudElements->frames()[G::index(G::Element::title)];
                    if(const auto press=hudElements->clientPoint({title.x+10,title.y+10}))drag(*press,{80,30});
                    hostCheck(setStripSlider("sanity",150),"The Sanity size slider takes a value");
                    const auto moved=hudElements->draft()?std::optional(*hudElements->draft()):std::nullopt;
                    {const bool confirmed=onKey({KeyKind::down,VK_RETURN})&&!placingOverlay();const auto stored=settingsUI->controller().committed().overlayLayout(graphemes);
                        hostCheck(confirmed&&moved&&moved->title.x>1&&stored.title==moved->title&&stored.sanity.size==1.5&&stored.titleText=="PLACED TITLE",
                            "Return saves the moved title and the Sanity size and keeps the title text just committed");}
                    present(time+.2,true);time+=.3;
                    hostCheck(chromeContent.title.origin.x>270&&std::abs(chromeContent.title.origin.x-(270+moved.value_or(saved).title.x))<1e-6,"The title is drawn at its saved place");
                    auto restore=settingsUI->controller().committed();restore.setOverlayLayout(saved,graphemes);settingsUI->controller().update(std::move(restore),time);present(time,true);time+=.1;
                }
                // Display > Modules > Arrange on HUD (SystemHUDView module
                // arrangement, S2): the open hand over a module tile and the
                // closed hand from the press, before the lift; the lift past 3
                // points, held under the pointer and drawn above the others; Esc
                // dropping it back with no write and swallowing the release; a
                // drag onto another tile saving once in the order of the release
                // slot; the wheel during a drag keeping the preview on the slot
                // under the pointer; Add App doing nothing; closing mid-drag
                // snapping with no write.
                if(chrome&&settingsUI&&session){
                    selectModule(core::Module::display,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    // Display > Modules (the page swap runs on the design deadlines), then
                    // the Arrange on HUD switch (the canvas tells the HUD).
                    const auto settle=[&](double seconds){for(unsigned frame=0;frame<unsigned(seconds*60);++frame){const double t=time+double(frame)/60;
                        if(const auto wake=designOverlay?designOverlay->nextWakeTime(t):std::nullopt;wake&&*wake<=t)onDeadline(t);present(t,true);}time+=seconds+.05;};
                    auto&arrangePage=settingsUI->canvas(core::Module::display);
                    const bool opened=arrangePage.performAccessibilityAction("modules",time);settle(1);
                    const bool switched=arrangePage.performAccessibilityAction("modulesArrange",time);settle(.2);
                    struct Tile{std::string module,button;std::uint64_t action{};core::Point centre;};
                    const auto tilesNow=[&]{std::vector<Tile> tiles;std::optional<core::Point> addApp;
                        for(const auto&[id,action]:session->actions()){if(!session->rowAction(id))continue;const auto*entry=navigationEntry(action);if(!entry)continue;
                            const std::array<std::string,1> ids{id};const auto frame=session->buttonFrame(ids);if(!frame)continue;const core::Point centre{frame->x+frame->width/2,frame->y+frame->height/2};
                            if(entry->module&&entry->target=="addApp")addApp=centre;
                            else if(ehud::data::ModuleLayout::draggable(entry->target))tiles.push_back({entry->target,id,action,centre});}
                        std::sort(tiles.begin(),tiles.end(),[](const Tile&a,const Tile&b){return a.centre.y<b.centre.y||(a.centre.y==b.centre.y&&a.centre.x<b.centre.x);});
                        return std::pair{tiles,addApp};};
                    const auto [tiles,unusedAddApp]=tilesNow();(void)unusedAddApp;
                    hostCheck(opened&&switched&&arrangingModules&&arrangePage.arrangingModules()&&tiles.size()>=3,"Display > Modules > Arrange on HUD turns arranging on; the module tiles are listed on the right");
                    if(tiles.size()>=3){
                        // The host reads its own clock; `at` names the moment for the reader.
                        const auto pointer=[&](PointerKind kind,core::Point p,double at){(void)at;return onPointer({kind,kind==PointerKind::move?PointerButton::none:PointerButton::left,p.x,p.y,kind==PointerKind::move?std::uint32_t(MK_LBUTTON):0u});};
                        const auto&a=tiles[0];const auto&b=tiles[2];const auto saved=configuration.moduleLayout();
                        const auto initial=saved.resolved(moduleShortcuts);
                        hostCheck(arrangeableModule(a.centre)==std::optional<std::string_view>(a.module)&&cursorAt(a.centre)==ModuleCursor::openHand,"The open hand shows over a module tile");
                        {std::vector<HudButtonPeer> peers;navigationPeers(peers);const auto drag=core::localized("Drag to reorder","拖动以调整顺序",watchAppearance.language==core::Language::system?core::Language::english:watchAppearance.language);
                            hostCheck(std::any_of(peers.begin(),peers.end(),[&](const HudButtonPeer&peer){return peer.help==drag;})&&
                                std::none_of(peers.begin(),peers.end(),[&](const HudButtonPeer&peer){return peer.help==drag&&navigationPress(peer);}),"The module tiles say they are dragged, and a press through UI Automation opens nothing");}
                        // Whatever reaches a tile's activation opens nothing (SystemHUDView onAction).
                        activate({a.button,a.action});present(time,true);
                        hostCheck(notes&&notes->selected()==core::Module::display&&notes->modulePresentation().current.module==core::Module::display&&arrangingModules,"An activation of a module tile opens nothing while arranging");
                        // Press, then Esc: dropped back, no write, the release swallowed.
                        const auto revision=settingsUI->controller().revision();
                        hostCheck(pointer(PointerKind::down,a.centre,time)&&arrangeDrag&&!arrangeDrag->lifted&&cursorAt({5,5})==ModuleCursor::closedHand&&!session->navigationPointerActive(),
                            "The closed hand shows from the press, before the lift, wherever the pointer is; the press starts no list drag");
                        (void)pointer(PointerKind::move,{a.centre.x,a.centre.y+2},time);hostCheck(arrangeDrag&&!arrangeDrag->lifted&&!session->arrangeLifted(),"Within 3 points nothing lifts");
                        (void)pointer(PointerKind::move,{a.centre.x,a.centre.y+12},time);present(time+.02,true);
                        hostCheck(arrangeDrag&&arrangeDrag->lifted&&session->arrangeLifted()==a.action&&pointerLocked()&&session->raisedButton().has_value(),"Past 3 points the tile lifts under the pointer, above the others, the parallax held");
                        hostCheck(onKey({KeyKind::down,VK_ESCAPE})&&!arrangeDrag&&swallowsArrangePress&&configuration.moduleLayout()==saved&&settingsUI->controller().revision()==revision,"Esc drops the tile back in its saved place and writes nothing");
                        hostCheck(pointer(PointerKind::move,b.centre,time)&&!arrangeDrag&&pointer(PointerKind::up,b.centre,time)&&!swallowsArrangePress&&settingsUI->controller().revision()==revision,"The rest of that press does nothing");
                        for(unsigned frame=0;frame<20;++frame)present(time+.1+double(frame)/60,true);time+=.5;
                        // A drag onto the third tile: the preview follows, the release saves once.
                        (void)pointer(PointerKind::down,a.centre,time);
                        for(unsigned n=1;n<=10;++n){const double f=n/10.;(void)pointer(PointerKind::move,{a.centre.x+(b.centre.x-a.centre.x)*f,a.centre.y+(b.centre.y-a.centre.y)*f},time+n*.02);present(time+n*.02,true);}
                        const auto preview=arrangeDrag?std::optional(arrangeDrag->preview):std::nullopt;
                        hostCheck(preview&&preview->order!=initial.order&&std::find(preview->order.begin(),preview->order.end(),a.module)-preview->order.begin()==std::find(initial.order.begin(),initial.order.end(),b.module)-initial.order.begin(),
                            "Over another module the dragged module takes its place in the preview");
                        // Once a sits in b's resting slot, followArrangeScroll moves a into each new slot under b.centre,
                        // so rowActionAt(b.centre, true) reads a.action both before and after the wheel; check its moved slot index.
                        {const auto wheelRevision=settingsUI->controller().revision();const auto scrolledFrom=session->scrollPosition();
                            const auto previewBefore=arrangeDrag?std::optional(arrangeDrag->preview.order):std::nullopt;
                            const auto indexOf=[](const std::vector<std::string>&items,std::string_view target)->std::optional<std::size_t>{
                                const auto it=std::find(items.begin(),items.end(),target);return it==items.end()?std::nullopt:std::optional<std::size_t>(static_cast<std::size_t>(it-items.begin()));};
                            const auto slotBefore=previewBefore?indexOf(*previewBefore,a.module):std::nullopt;
                            const bool wheeled=onWheel({b.centre.x,b.centre.y,-1,false,0,6});for(unsigned frame=0;frame<30;++frame)present(time+.3+double(frame)/60,true);
                            const auto slotAfter=arrangeDrag?indexOf(arrangeDrag->preview.order,a.module):std::nullopt;
                            hostCheck(wheeled&&session->scrollPosition()<scrolledFrom&&arrangeDrag&&arrangeDrag->lifted&&arrangeDrag->preview.order!=previewBefore&&slotBefore&&slotAfter&&*slotAfter>*slotBefore&&
                                !arrangeDrag->preview.arranging(arrangeDrag->module,rightRowTarget(b.centre))&&settingsUI->controller().revision()==wheelRevision,
                                "A wheel turned during the drag scrolls the list under the tile, and the preview follows the new slot under the pointer, unsaved");}
                        time+=1;const auto shown=arrangeDrag?std::optional(arrangeDrag->preview):std::nullopt;
                        hostCheck(pointer(PointerKind::up,b.centre,time)&&!arrangeDrag&&shown&&configuration.moduleLayout().order==shown->order&&settingsUI->controller().revision()==revision+1,"The release saves the order of the release slot once");
                        for(unsigned frame=0;frame<20;++frame)present(time+double(frame)/60,true);time+=.5;
                        hostCheck(!session->arrangeActive()&&moduleLayout==configuration.moduleLayout(),"The tile settles into its slot and the saved order applies");
                        // Add App does nothing; closing mid-drag slides the tiles back.
                        // Add App ends the list: scrolled into the bound rows first.
                        const auto scrollList=[&](int direction){for(unsigned n=0;n<40&&session->scrollDirection(direction,false,time,1000);++n)present(time,true);present(time,true);};
                        scrollList(1);const auto [lastTiles,lastAddApp]=tilesNow();
                        hostCheck(lastAddApp&&pointer(PointerKind::down,*lastAddApp,time)&&!arrangeDrag&&pointer(PointerKind::up,*lastAddApp,time)&&notes&&notes->selected()==core::Module::display,"A press on Add App opens nothing while arranging");
                        // The hidden Add App store supplies one imported shortcut.
                        // Move it into the modules and check the actual rebound slot,
                        // not just the order in preferences.
                        if(auto* apps=areaOwner("appShortcuts");apps&&registry.enabled(*apps)){
                            const auto app=std::find_if(lastTiles.begin(),lastTiles.end(),[](const Tile& t){return t.module.starts_with("app.");});
                            const auto slot=std::find_if(lastTiles.rbegin(),lastTiles.rend(),[&](const Tile& t){
                                return !t.module.starts_with("app.")&&arrangeableModule(t.centre)==t.module;
                            });
                            hostCheck(moduleShortcuts.size()==1&&app!=lastTiles.end()&&app->module==moduleShortcuts.front().first&&
                                slot!=lastTiles.rend()&&arrangeableModule(app->centre)==app->module&&cursorAt(app->centre)==ModuleCursor::openHand,
                                "The saved app has a draggable tile beside the last modules");
                            const auto mixed=moduleLayout.resolved(moduleShortcuts).arranging(app->module,slot->module);
                            const auto before=settingsUI->controller().revision();
                            hostCheck(mixed&&pointer(PointerKind::down,app->centre,time)&&pointer(PointerKind::move,slot->centre,time)&&
                                arrangeDrag&&arrangeDrag->lifted&&arrangeDrag->preview==*mixed&&settingsUI->controller().revision()==before,
                                "Dragging the shortcut over a module previews a mixed order without a write");
                            present(time,true);time+=.05;
                            hostCheck(pointer(PointerKind::up,slot->centre,time)&&!arrangeDrag&&configuration.moduleLayout()==*mixed&&
                                settingsUI->controller().revision()==before+1&&notes->selected()==core::Module::display,
                                "Dropping the shortcut saves once without launching or selecting Add App");
                            settle(.5);
                            hostCheck(session->rowActionAt(slot->centre,true)==app->action&&rightRowTarget(*lastAddApp)=="addApp",
                                "The rebound list places the app in the chosen slot and keeps Add App last");
                        }
                        scrollList(-1);const auto [again,unused]=tilesNow();(void)unused;
                        hostCheck(!again.empty(),"The module tiles are still listed after the save");
                        if(!again.empty()){const auto&c=again.front();const auto before=settingsUI->controller().revision();
                            (void)pointer(PointerKind::down,c.centre,time);(void)pointer(PointerKind::move,{c.centre.x,c.centre.y+20},time);present(time+.02,true);
                            const bool lifted=arrangeDrag&&arrangeDrag->lifted&&session->arrangeLifted()==c.action;
                            close(time+.05);
                            // d8100a9: the lifted tile and the tiles that moved aside slide back
                            // to the saved order as the HUD folds (.18 s, inside the close).
                            // Arranging itself ends with the Settings page's deactivation
                            // once the HUD is hidden (Mac 79bc665: the close's start only
                            // drops the press, dropArrangePress(closing:)).
                            hostCheck(lifted&&!arrangeDrag&&swallowsArrangePress&&session->arrangeActive()&&settingsUI->controller().revision()==before,
                                "Closing mid-drag writes nothing and drops the tile; the tiles slide back with the close");
                            std::optional<double> settledAt;
                            for(unsigned f=0;f<90&&session->phase()!=core::VisibilityPhase::concealed;++f){const double frameAt=time+.1+double(f)/60;present(frameAt,true);if(!settledAt&&!session->arrangeActive())settledAt=frameAt;}
                            hostCheck(settledAt&&*settledAt<=time+.05+core::DesignMotion::listSlide+1.5/60,"The tiles settle into the saved order within .18 s, before the close ends");
                            time+=1.6;concealed(time);hostCheck(!arrangingModules,"The hidden HUD ends arranging");
                            time+=.5;open(time);for(unsigned f=0;f<90;++f)present(time+double(f)/60,true);time+=1.5;}
                        // The order changed above goes back.
                        auto restore=settingsUI->controller().committed();restore.setModuleLayout(saved);settingsUI->controller().update(std::move(restore),time);present(time,true);time+=.1;
                    }
                    if(arrangingModules)(void)arrangePage.performAccessibilityAction("modulesArrange",time);
                    hostCheck(!arrangingModules,"Arrange on HUD is off at the end");
                }
                // P5: dragging a live Settings slider applies only the changed keys
                // each frame and runs full applyConfiguration once on release;
                // non-slider updates keep the full apply immediately.
                if(settingsUI&&settingsModuleOwner&&registry.enabled(*settingsModuleOwner)){
                    auto&display=settingsUI->canvas(core::Module::display);
                    if(display.section()!="main"){
                        selectModule(core::Module::notes,time);for(unsigned f=0;f<20;++f)present(time+double(f)/60,true);time+=.5;
                        selectModule(core::Module::display,time);for(unsigned f=0;f<40;++f)present(time+double(f)/60,true);time+=1;
                    }
                    const auto findSlider=[&](std::string_view id)->modules::design::Slider*{
                        for(auto*c:display.page().controls())if(c->id()==id)return dynamic_cast<modules::design::Slider*>(c);
                        return nullptr;};
                    auto*parallax=findSlider("parallax");auto*blur=findSlider("blur");
                    const auto clientPoint=[&](const modules::design::Slider&s,double fraction)->std::optional<core::Point>{
                        const auto b=s.layer().bounds();
                        const auto box=modules::design::convert(modules::design::Point{b.width*fraction,b.height*.5},s.layer(),display.root());
                        if(!box)return std::nullopt;
                        const auto r=settingsUI->core().clientRect({box->x,box->y,1,1});
                        return r?std::optional<core::Point>({r->x,r->y}):std::nullopt;};
                    const double origParallax=configuration.number("parallaxIntensity"),origBlur=configuration.number("blurAmount");
                    bool dragChecked=false,releaseChecked=false;
                    if(parallax&&blur){
                        present(time,true);time+=.05;
                        auto*scroll=display.page().scrollAreas().empty()?nullptr:display.page().scrollAreas().front().get();
                        if(scroll)scroll->setOffset(0);
                        const auto full0=configurationFullApplies,drag0=configurationDragApplies;
                        const auto q0=clientPoint(*parallax,.10),q1=clientPoint(*parallax,.25);
                        bool parallaxMid=false,parallaxRelease=false;
                        if(q0&&q1){
                            const bool down=settingsModuleOwner->pointer({PointerKind::down,PointerButton::left,q0->x,q0->y},time);present(time+.02,true);
                            (void)settingsModuleOwner->pointer({PointerKind::move,PointerButton::none,q1->x,q1->y,MK_LBUTTON},time+.04);present(time+.04,true);
                            const double draggedParallax=configuration.appliedParallaxIntensity();
                            parallaxMid=down&&settingsUI->draggingSlider()&&configurationDragApplies>drag0&&configurationFullApplies==full0&&
                                std::abs(settings.parallax-draggedParallax)<1e-9&&std::abs(draggedParallax-origParallax)>1e-3;
                            // Releasing at the exact same point (no value change on pointerUp) still runs full apply once.
                            (void)settingsModuleOwner->pointer({PointerKind::up,PointerButton::left,q1->x,q1->y},time+.06);present(time+.06,true);
                            parallaxRelease=!settingsUI->draggingSlider()&&!configurationPartialApplied&&configurationFullApplies==full0+1;
                        }
                        if(scroll)scroll->reveal(blur->rect(scroll->content()));
                        const auto full1=configurationFullApplies,drag1=configurationDragApplies;
                        const auto p0=clientPoint(*blur,.10),p1=clientPoint(*blur,.25);
                        bool blurMid=false,blurRelease=false;
                        if(p0&&p1){
                            const bool down=settingsModuleOwner->pointer({PointerKind::down,PointerButton::left,p0->x,p0->y},time+.08);present(time+.10,true);
                            (void)settingsModuleOwner->pointer({PointerKind::move,PointerButton::none,p1->x,p1->y,MK_LBUTTON},time+.12);present(time+.12,true);
                            const double draggedBlur=configuration.number("blurAmount");
                            blurMid=down&&settingsUI->draggingSlider()&&configurationDragApplies>drag1&&configurationFullApplies==full1&&
                                std::abs(backdropState.blurAmount-draggedBlur)<1e-9&&std::abs(draggedBlur-origBlur)>1e-3;
                            (void)settingsModuleOwner->pointer({PointerKind::up,PointerButton::left,p1->x,p1->y},time+.14);present(time+.14,true);
                            blurRelease=!settingsUI->draggingSlider()&&!configurationPartialApplied&&configurationFullApplies==full1+1;
                        }
                        if(scroll)scroll->setOffset(0);
                        dragChecked=parallaxMid&&blurMid;
                        const auto full2=configurationFullApplies;
                        auto restore=settingsUI->controller().committed();restore.set("parallaxIntensity",origParallax);restore.set("blurAmount",origBlur);
                        settingsUI->controller().update(std::move(restore),time+.16);present(time+.16,true);
                        releaseChecked=parallaxRelease&&blurRelease&&configurationFullApplies==full2+1&&
                            std::abs(settings.parallax-origParallax)<1e-9&&std::abs(backdropState.blurAmount-origBlur)<1e-9;
                        time+=.2;
                    }
                    hostCheck(dragChecked,"Dragging a Settings slider applies only the changed keys each frame without a full applyConfiguration");
                    hostCheck(releaseChecked,"Releasing a Settings slider runs full applyConfiguration once, and non-slider updates keep full apply");
                    // Display > Boot log (Off / Daily / Every open) and Low Power visual mode
                    // (Off / On / On battery), Mac 413338c3: both rows are dropdowns; choosing
                    // On battery applies live power changes to settings, backdropState,
                    // moduleAppearance and frame demand at once, and ignores a no-battery
                    // dropout once a battery has been seen.
                    {
                        const auto savedBoot=configuration.bootLog();
                        const auto savedLowPower=configuration.lowPowerVisualMode();
                        const auto savedBattery=batteryReading;
                        const bool openedBoot=display.performAccessibilityAction("bootLog",time)&&display.menuOpen();
                        const bool pickedEvery=openedBoot&&display.performAccessibilityAction("bootLog:everyOpen",time)&&
                            configuration.bootLog()==ehud::data::BootLogMode::everyOpen&&
                            std::as_const(configuration).fields["bootLogExtension"]==Json("everyOpen")&&configuration.boolean("dailyBootLog");
                        hostCheck(pickedEvery,"Display > Boot log dropdown picks Every open and persists dailyBootLog + bootLogExtension");
                        modules::BatteryReading plugged=savedBattery;plugged.present=true;plugged.pluggedIn=true;plugged.charging=true;
                        (void)updateBattery(plugged,time);
                        const bool openedLow=display.performAccessibilityAction("lowPower",time)&&display.menuOpen();
                        const bool pickedBattery=openedLow&&display.performAccessibilityAction("lowPower:onBattery",time)&&
                            configuration.lowPowerVisualMode()==ehud::data::LowPowerMode::onBattery&&
                            std::as_const(configuration).fields["lowPowerVisualModeExtension"]==Json("onBattery")&&!configuration.boolean("lowPowerVisualMode");
                        present(time+.05,true);time+=.1;
                        hostCheck(pickedBattery&&!settings.lowPower&&!moduleAppearance.lowPower&&!backdropState.lowPower,
                            "Display > Low Power visual mode picks On battery; while plugged in Low Power stays off");
                        modules::BatteryReading discharging=plugged;discharging.pluggedIn=false;discharging.charging=false;
                        (void)updateBattery(discharging,time);
                        const bool onBattery=settings.lowPower&&moduleAppearance.lowPower&&backdropState.lowPower&&session->demand(time).lowPower;
                        modules::BatteryReading dropout;dropout.present=false;dropout.pluggedIn=true;
                        (void)updateBattery(dropout,time+.05);
                        const bool keptOnDropout=settings.lowPower&&moduleAppearance.lowPower&&backdropState.lowPower;
                        (void)updateBattery(plugged,time+.1);
                        const bool offPlugged=!settings.lowPower&&!moduleAppearance.lowPower&&!backdropState.lowPower&&!session->demand(time+.1).lowPower;
                        hostCheck(onBattery&&keptOnDropout&&offPlugged,
                            "On battery reacts immediately to unplugging, holds across a no-battery dropout, and turns off when plugged back in");
                        (void)updateBattery(savedBattery,time+.12);
                        auto restore=settingsUI->controller().committed();
                        restore.setBootLog(savedBoot);restore.setLowPowerVisualMode(savedLowPower);
                        settingsUI->controller().update(std::move(restore),time+.15);present(time+.15,true);time+=.2;
                    }
                }
                // The clock section scrolls with a Windows mouse wheel too (the Mac
                // reads the horizontal swipe), and a style change pushes the inner
                // clipped page (HUDClockPageViewport.transition: 0.26 s,
                // easeInEaseOut, by the page width, from the right when forward).
                if(chrome&&settingsUI&&!settings.reduceMotion){
                    selectModule(core::Module::notes,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    const auto world=chrome->statusWorld();
                    const auto viewProjection=gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale);
                    std::optional<core::Point> body;
                    if(world)if(const auto p=core::Projection::viewport(viewProjection**world,metrics.pixelWidth,metrics.pixelHeight).project({170,50}))body=core::Point{p->x/metrics.scale,p->y/metrics.scale};
                    hostCheck(body&&clockPoint(*body),"The clock body is hit-tested for the wheel");
                    if(body){
                        constexpr std::array<std::string_view,5> styles{"digital","split","dial","rail","stacked"};
                        const auto original=configuration.string("clockStyle");
                        const auto styleAt=std::find(styles.begin(),styles.end(),original);const auto index=styleAt==styles.end()?0u:unsigned(styleAt-styles.begin());
                        const auto next=std::string(styles[(index+1)%5]);
                        // Three wheel notches down within the gesture window: 36 points.
                        for(unsigned n=0;n<3;++n)(void)clockWheel({body->x,body->y,-1,false,0,3},time+double(n)*.05);
                        hostCheck(settingsUI->controller().committed().string("clockStyle")==next,"A mouse wheel turned down over the clock advances its style once");
                        const double pushStart=time+.2;present(pushStart,true);
                        auto*const pages=chrome->transitionScene();
                        hostCheck(chrome->styleTransitionActive()&&pages&&std::find_if(ordered.begin(),ordered.end(),[&](const auto&e){return e.scene==pages;})!=ordered.end(),
                            "The style change starts the clock page push and composes its two pages");
                        present(pushStart+source::DesktopChromeTiming::styleDuration/2,true);
                        const auto offsets=chrome->transitionOffsets();
                        hostCheck(offsets&&std::abs((*offsets)[0]+170)<.5&&std::abs((*offsets)[1]-170)<.5,"Half way (easeInEaseOut) the outgoing page left by 170 points and the incoming one is 170 points from the right");
                        present(pushStart+.3,true);
                        hostCheck(!chrome->styleTransitionActive()&&!chrome->transitionScene()&&std::none_of(ordered.begin(),ordered.end(),[&](const auto&e){return e.scene==pages;}),"After 0.26 s the push ends and the status panel shows its page again");
                        // A wheel turned up goes back; one gesture changes the style once.
                        time=pushStart+1;for(unsigned n=0;n<3;++n)(void)clockWheel({body->x,body->y,1,false,0,3},time+double(n)*.05);
                        hostCheck(settingsUI->controller().committed().string("clockStyle")==original,"A mouse wheel turned up over the clock goes back one style");
                        present(time+.2,true);
                        hostCheck(chrome->styleTransitionActive()&&chrome->transitionOffsets()&&(*chrome->transitionOffsets())[1]<0,"Going back pushes the page in from the left");
                        // Closing cancels a running push (clockPage.cancelTransition).
                        close(time+.21);hostCheck(!chrome->styleTransitionActive(),"Closing the HUD ends the clock page push");
                        for(unsigned frame=0;frame<90&&session->phase()!=core::VisibilityPhase::concealed;++frame)present(time+.22+double(frame)/60,true);
                        hostCheck(session->phase()==core::VisibilityPhase::concealed,"The HUD closes after the push was cancelled");concealed(time+2);
                        time+=3;open(time);for(unsigned frame=0;frame<90;++frame)present(time+double(frame)/60,true);time+=2;
                        hostCheck(session->phase()==core::VisibilityPhase::visible&&session->inputEnabled(),"The HUD reopens after the clock checks");
                    }
                }
                // The industry logo (HUDSourceWatchView.flickerIndustryLogo): a click
                // flickers it (.22 over [.05,.09), .38 over [.20,.25), .46 s), its
                // press never closes the HUD, and its UI Automation button presses alike.
                if(!centerLogoMainID.empty()&&session->phase()==core::VisibilityPhase::visible){
                    selectModule(core::Module::notes,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    const auto frame=session->logoFrame();
                    const auto center=frame?std::optional(core::Point{frame->x+frame->width/2,frame->y+frame->height/2}):std::nullopt;
                    hostCheck(center&&session->logoContains(*center)&&session->sourceControlAt(*center,centerLogoMainID),"The industry logo's projected quad is a source control of the current frame");
                    if(center){
                        hostCheck(!backgroundPressCloses(*center),"A press on the industry logo never closes the HUD");
                        const double flickerStart=time+.01;
                        hostCheck(logoPointer({PointerKind::down,PointerButton::left,center->x,center->y},time)&&logoPointer({PointerKind::up,PointerButton::left,center->x,center->y},flickerStart)&&session->logoFlickering(),
                            "Clicking the industry logo starts its flicker");
                        present(flickerStart+.07,true);const auto first=session->logoOpacity();
                        present(flickerStart+.15,true);const auto between=session->logoOpacity();
                        present(flickerStart+.22,true);const auto second=session->logoOpacity();
                        hostCheck(session->demand(flickerStart+.22).finiteAnimation,"The flicker requests frames while it runs");
                        present(flickerStart+.5,true);
                        hostCheck(first==.22f&&between==1.f&&second==.38f&&session->logoOpacity()==1.f&&!session->logoFlickering(),"The logo dips to .22 and .38 and settles after .46 s");
                        time=flickerStart+1;present(time,true);
                        if(navigationAutomation){HudAutomation uia(host.hwnd(),automationSource());(void)uia.refresh();
                            ComPtr<IRawElementProviderFragment>logo;
                            for(std::size_t n=0;n<navigationAutomation->automationCount()&&!logo;++n){ComPtr<IRawElementProviderFragment>f;
                                if(SUCCEEDED(navigationAutomation->automationChild(n,&f))&&f&&textProperty(f.Get(),UIA_AutomationIdPropertyId)=="navigation:industryLogo")logo=f;}
                            hostCheck(logo&&textProperty(logo.Get(),UIA_NamePropertyId)=="ENDFIELD INDUSTRIES","The navigation lists the ENDFIELD INDUSTRIES logo button");
                            ComPtr<IInvokeProvider>invoke;
                            hostCheck(logo&&SUCCEEDED(logo.As(&invoke))&&invoke->Invoke()==S_OK&&session->logoFlickering(),"Invoking the logo button flickers the logo");
                            present(time+.6,true);time+=1;uia.disconnectOwners();uia.shutdown();}
                    }
                }
                // Display adaptation (core/source_desktop_chrome.hpp DesktopChromeProjectionPlan::contentScale):
                // on the reference Mac display the centre plane is the exact Mac
                // layout (factor 1); on larger displays the centre content keeps the
                // reference proportion to the source's main ring, in the ring's plane.
                if(chromeBindings&&chromePlan&&camera&&animation){
                    source::SourceLayout sourceLayout(*scene);
                    const auto findRing=[&](std::string_view name)->std::optional<std::size_t>{for(const auto&n:scene->nodes())if(n.name==name&&std::string_view(n.path).find("/MiddleDecoNode/")!=std::string_view::npos)return sourceLayout.nodeIndex(n.id);return std::nullopt;};
                    const auto mainRing=findRing("MainRing"),blueRing=findRing("Mid_Blue");
                    hostCheck(mainRing&&blueRing,"The source centre rings (MainRing, Mid_Blue) exist");
                    if(mainRing&&blueRing){
                        struct Measure{double content{},mainRing{},blueRing{};};
                        const auto apply=[](const core::Matrix4&m,core::Point p){const auto&v=m.values;const double w=v[3]*p.x+v[7]*p.y+v[15];return core::Point{(v[0]*p.x+v[4]*p.y+v[12])/w,(v[1]*p.x+v[5]*p.y+v[13])/w};};
                        const auto measureDisplay=[&](core::Rect viewport,double factor){
                            source::DesktopChromeProjectionPlan plan(*scene,*camera,*animation,*chromeBindings);
                            const auto frame=camera->frame({viewport.width,viewport.height},camera->rootRotation());
                            const auto pose=animation->pose(animation->entrance().lastKeyTime,{},{},frame.layout.canvasSize);
                            const auto nodes=sourceLayout.resolve({},pose.transforms);
                            (void)plan.update(nodes,frame,viewport,factor);need(plan.projection().center.has_value(),"The centre plane projects at the probe display");
                            source::DesktopChromeSettings probeSettings{viewport,1,{},core::Module::clipboard,true};probeSettings.contentScale=factor;
                            const auto layout=source::DesktopChromeLayout::make(probeSettings,*plan.projection().center,core::Matrix4{});
                            const auto hostWorld=*plan.projection().center*core::Matrix4::translation(500,layout.reportCenterY)*core::Matrix4::scale(layout.reportScale,layout.reportScale)*core::Matrix4::translation(-220,-220);
                            const auto a=apply(hostWorld,{0,220}),b=apply(hostWorld,{440,220});
                            const auto width=[&](std::size_t index){const auto&n=nodes[index];need(n.rect.has_value(),"A centre ring has a rect");const auto&r=*n.rect;const auto world=frame.worldRoot*n.worldMatrix,vp=frame.projection*frame.view;
                                const auto c=source::projectNativePoint({r.origin[0],r.origin[1]+r.size[1]*.5,0},world,vp,viewport),d=source::projectNativePoint({r.origin[0]+r.size[0],r.origin[1]+r.size[1]*.5,0},world,vp,viewport);
                                need(c&&d,"A centre ring projects at the probe display");return std::hypot(d->x-c->x,d->y-c->y);};
                            return Measure{std::hypot(b.x-a.x,b.y-a.y),width(*mainRing),width(*blueRing)};};
                        const auto reference=source::desktopReferenceViewport;const auto referenceFactor=chromePlan->contentScale(reference);
                        hostCheck(referenceFactor==1,"The reference Mac display keeps the exact Mac design scale");
                        hostCheck(contentScale==chromePlan->contentScale({0,0,metrics.width,metrics.height}),"The host planes use the display adaptation of the HUD window");
                        const auto referenceMeasure=measureDisplay(reference,1);const double referenceRatio=referenceMeasure.content/referenceMeasure.mainRing;
                        Json::Array displays;
                        for(const core::Rect v:{core::Rect{0,0,2560./1.5,1600./1.5},core::Rect{0,0,1920,1080},core::Rect{0,0,1536,864},core::Rect{0,0,1920,1200},core::Rect{0,0,2560,1440},core::Rect{0,0,3440,1440},core::Rect{0,0,1280,800}}){
                            const auto factor=chromePlan->contentScale(v);hostCheck(factor>=1&&factor<=3,"The display adaptation stays within the Mac's 1-3 clamp");const auto adapted=measureDisplay(v,factor),mac=measureDisplay(v,1);
                            const bool larger=source::desktopBaseDesignScale(v)*factor>source::desktopBaseDesignScale(v)+1e-9;
                            hostCheck(factor>=1&&(!larger||std::abs(adapted.content/adapted.mainRing/referenceRatio-1)<.01),
                                "On a "+std::to_string(int(std::lround(v.width)))+" x "+std::to_string(int(std::lround(v.height)))+" point display the centre content keeps the reference Mac proportion to the main ring");
                            displays.push_back(Json::Object{{"width",v.width},{"height",v.height},{"contentScale",factor},{"contentToMainRing",adapted.content/adapted.mainRing},{"contentToBlueRing",adapted.content/adapted.blueRing},
                                {"macFormulaContentToMainRing",mac.content/mac.mainRing},{"contentPoints",adapted.content}});
                        }
                        displayAdaptation=Json::Object{{"referenceDisplay",Json::Array{reference.width,reference.height}},{"referenceContentToMainRing",referenceRatio},{"referenceContentToBlueRing",referenceMeasure.content/referenceMeasure.blueRing},
                            {"hostContentScale",contentScale},{"displays",std::move(displays)}};
                    }
                }
                // Drag feedback over an area (ModuleOwner::dropHover): the HUD's
                // drop route reaches the owner presenting the selected module,
                // which refuses a document; a leave ends its highlight.
                if(auto*apps=areaOwner("appShortcuts");apps&&registry.enabled(*apps)&&apps->presents(core::Module::addApp)&&chromePlan&&chromePlan->projection().center){
                    selectModule(core::Module::addApp,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                    gpu::LayerScene probeGeometry(rasterizer);probeGeometry.load(Json::Object{{"bounds",Json::Array{0,0,400,334}},{"children",Json::Array{}}},{});gpu::NativeModuleSurface probePlane(probeGeometry,core::Module::addApp);
                    const auto ps=chromeSettings(core::Module::addApp);probePlane.update(*chromePlan->projection().center,ps,notes->modulePresentation().current,1);
                    const auto plane=core::Projection::viewport(gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale)*probePlane.pose().contentWorld,metrics.pixelWidth,metrics.pixelHeight);
                    if(const auto center=plane.project({200,167})){const core::Point p{center->x/metrics.scale,center->y/metrics.scale};
                        const std::vector<std::string>documents{"C:\\Synthetic\\Notes.txt"};
                        hostCheck(dropTarget(p)==std::optional<std::string>("area")&&!dropHover(documents,p)&&dropHoverOwner==apps,"A file drag over Add App reaches the area, which refuses a document before the drop");
                        hostCheck(dropHover({},std::nullopt)&&!dropHoverOwner,"Leaving the HUD ends the area's drag feedback");}
                }
                // The Shelf navigation entry takes an OLE file drop from any other module.
                selectModule(core::Module::notes,time);session->setScrollPosition(1,time);for(unsigned frame=0;frame<40;++frame)present(time+double(frame)/60,true);time+=1;
                if(const auto*sample=session->currentFrame()){
                    const auto vp=sample->camera.projection*sample->camera.view;const core::Rect viewport{0,0,metrics.width,metrics.height};
                    std::optional<core::Point> shelfPoint,otherPoint;
                    const auto entries=contentCatalog->entries();
                    for(const auto&hit:sample->sourceFrame->hits){
                        const auto action=session->actions().find(hit.buttonID);if(action==session->actions().end())continue;
                        const auto target=std::find_if(entries.begin(),entries.end(),[&](const auto&e){return e.action==action->second;});
                        if(target==entries.end())continue;
                        const auto p=source::projectNativePoint({hit.rect.origin[0]+hit.rect.size[0]*.5,hit.rect.origin[1]+hit.rect.size[1]*.5,0},hit.world,vp,viewport);
                        if(!p||session->buttonAt(*p)!=std::optional<std::string_view>(hit.buttonID))continue;
                        if(target->target=="fileShelf"&&!shelfPoint)shelfPoint=p;else if(target->target=="map"&&!otherPoint)otherPoint=p;
                    }
                    if(shelfPoint)hostCheck(dropTarget(*shelfPoint)==std::optional<std::string>("shelfNavigation"),"Dropping files on the File Shelf entry routes to the Shelf");
                    if(otherPoint)hostCheck(!dropTarget(*otherPoint),"Other navigation entries refuse file drops");
                }
            }
            close(time);present(time+.7,true);concealed(time+.7);
            if(rimDevices)hostCheck(!rimHeld&&!rimDevices->volume().reading()&&!rimDevices->brightness().reading(),
                "The concealed HUD releases both rim controls");
            // tearDownSystemPresentation: the hand-offs the cycles requested open
            // once the HUD is hidden. Storage Settings reaches only the hidden
            // fixture, exactly once however often the cycles pressed it.
            {const bool waiting=pendingStorageSettings;const auto launched=storageFixture?storageFixture->settingsRequests:0u;openAfterConcealed();
             if(storageFixture&&waiting)hostCheck(!pendingStorageSettings&&storageFixture->settingsRequests==launched+1,"Storage Settings waited for the close and opens once the HUD is hidden");}
            // The production adapter forwards the HUD visibility and the end of
            // the close: a Volume that is not the shown module keeps no artwork.

            // The provider and Shelf adapters forward the HUD visibility and the
            // end of the close (overlayConcealed) through this production route:
            // the modules visited by the cycles that are not shown at the close
            // keep no raster artwork.
            {const auto hidden=[&](const std::unique_ptr<ModuleOwner>&owner,core::Module module){return owner&&registry.enabled(*owner)&&notes->selected()!=module;};
             const auto designScene=[](const std::unique_ptr<ModuleOwner>&owner,core::Module module){return static_cast<tools::DesignModuleOwner&>(*owner).core().sceneStats(module);};
             // Clipboard, Event Log and Volume (design owners: the owner core parks a hidden canvas's scene).
             for(const auto&[owner,module,name]:{std::tuple{&clipboardModuleOwner,core::Module::clipboard,"Clipboard"},std::tuple{&eventLogModuleOwner,core::Module::eventLog,"Event Log"},
                     std::tuple{&volumeModuleOwner,core::Module::volume,"Volume"}})
                 if(hidden(*owner,module)){const auto parked=designScene(*owner,module);
                     hostCheck(parked&&parked->residentPixelBytes==0&&parked->parks>=1,std::string("Closing the HUD on another module releases the ")+name+" artwork");}
             if(activity&&hidden(activityModuleOwner,core::Module::activityMonitor)){const auto parked=designScene(activityModuleOwner,core::Module::activityMonitor);
                 hostCheck(parked&&parked->residentPixelBytes==0&&parked->parks>=1,"Closing the HUD on another module releases the Activity Monitor artwork");}
             if(storage&&hidden(storageModuleOwner,core::Module::storage)){const auto parked=designScene(storageModuleOwner,core::Module::storage);
                 hostCheck(parked&&parked->residentPixelBytes==0&&parked->parks>=1,"Closing the HUD on another module releases the Storage artwork");}
             // Work Mode and Calendar (visited by the module cycles and the UIA probes).
             if(workMode&&hidden(workModeModuleOwner,core::Module::workMode)){const auto parked=designScene(workModeModuleOwner,core::Module::workMode);
                 hostCheck(parked&&parked->residentPixelBytes==0&&parked->parks>=1,"Closing the HUD on another module releases the Work Mode artwork");}
             if(calendar&&hidden(calendarModuleOwner,core::Module::calendar)){const auto parked=designScene(calendarModuleOwner,core::Module::calendar);
                 hostCheck(parked&&parked->residentPixelBytes==0&&parked->parks>=1,"Closing the HUD on another module releases the Calendar artwork");}
             if(shelf&&hidden(shelfModuleOwner,core::Module::fileShelf))
                 hostCheck(shelf->resources().scenePixelBytes==0&&shelf->resources().sceneParks>=1,"Closing the HUD on another module releases the File Shelf artwork");}
            // Host broadcasts the module areas rely on, through the same routes
            // the visible owner uses, on the synthetic clock: suspend/resume,
            // clock/time-zone and system settings changes, utility completion.
            {const double hostTime=time+1;suspend(Suspension::system,hostTime);resume(Suspension::system,hostTime+.1);
             systemChange(WM_TIMECHANGE,hostTime+.2);systemChange(WM_SETTINGCHANGE,hostTime+.3);drainUtility(hostTime+.4);time=hostTime+.5;}
            // Production lifecycle and the red power button over the same owner.
            // Real event routes (onKey/onPointer) read the host time (here the
            // synthetic clock), so this phase continues on it.
            if(designOverlay&&!quitButtons.empty()){
                // The end of a frame as the host's frame handler runs it: an opening
                // completes through the production finishOpening (the S3 checks need it).
                const auto settle=[&](double t){
                    if(lifecycleOpening&&!closing&&session->phase()==core::VisibilityPhase::visible){finishOpening(t);if(stopping||concealedBroadcast)return;}
                    if(shelfDragFrame(t,true))return;
                    if(lifecycleClosing&&session->phase()==core::VisibilityPhase::concealed){const auto token=*lifecycleClosing;lifecycleClosing.reset();concealed(t);perform(lifecycle.didClose(token),t);openAfterConcealed();}
                };
                // Frames at 60 Hz; the shared design deadlines (the confirm
                // bar's 120 ms answer, its collapse) run between frames when
                // due, as the host's waitable timer would wake them.
                const auto run=[&](double from,double seconds){double t=from;for(unsigned n=0;n<=unsigned(seconds*60);++n){t=from+double(n)/60;
                    try{if(const auto wake=designOverlay->nextWakeTime(t);wake&&*wake<=t)(void)registry.guard(*designOverlay,[&]{(void)designOverlay->deadline(hostTime(t));},"deadline");present(t,true);settle(t);}catch(const std::exception&e){const auto&shown=notes->modulePresentation();
                        throw std::runtime_error("Lifecycle frame at "+std::to_string(t)+" phase="+std::to_string(int(lifecycle.phase()))+" visibility="+std::to_string(int(session->phase()))+
                            " selected="+std::string(core::moduleIdentifier(notes->selected()))+" current="+std::string(core::moduleIdentifier(shown.current.module))+
                            " incoming="+(shown.incoming?std::string(core::moduleIdentifier(shown.incoming->module)):std::string("none"))+": "+e.what());}
                    if(stopping)break;}return t;};
                const auto key=[&](std::uint32_t value){need(onKey({KeyKind::down,value}),"The confirm bar consumes the key");(void)onKey({KeyKind::up,value});};
                double t=std::max(now(),time+2);
                const auto lifecycleCheck=[&](bool value,const char*why){need(value,why);++lifecycleChecks;};
                lifecycleCheck(lifecycle.phase()==core::SystemOverlayPhase::closed,"Lifecycle starts closed after the direct coverage close");
                // The Mac registers a design canvas for every module (SystemHUDView registerModule),
                // so each one the HUD opens into plays the delayed opening entrance, Home (Power)
                // included: here every module a registered owner presents is a design screen.
                {std::string unmarked;
                 for(unsigned moduleIndex=0;moduleIndex<core::moduleCount;++moduleIndex){const auto presented=static_cast<core::Module>(moduleIndex);
                     if(registry.presenter(presented)&&!notes->isDesignScreen(presented))unmarked+=" "+std::string(core::moduleIdentifier(presented));}
                 need(registry.presenter(core::Module::power)&&notes->isDesignScreen(core::Module::power)&&unmarked.empty(),
                     ("Every presented module is a design screen with an opening entrance, Home included (not:"+unmarked+")").c_str());++hostChecks;}
                perform(lifecycle.toggle(),t);lifecycleCheck(lifecycle.phase()==core::SystemOverlayPhase::opening&&notes->selected()==core::Module::map,"First summon opens on Map");
                lifecycleCheck(lifecycle.toggle().empty()&&lifecycle.reopen().empty()&&lifecycle.openOverlay().empty(),"Summons during opening start nothing");
                t=run(t,1.2);lifecycleCheck(lifecycle.phase()==core::SystemOverlayPhase::open,"Opening completes through the source session");
                perform(lifecycle.selectModule(core::Module::notes),t);t=run(t,.5);
                perform(lifecycle.toggle(),t);lifecycleCheck(lifecycle.phase()==core::SystemOverlayPhase::closing&&closing,"Summon closes an open HUD");
                lifecycleCheck(lifecycle.toggle().empty()&&lifecycle.reopen().empty(),"Summons during closing never reopen");
                t=run(t,1.2);lifecycleCheck(lifecycle.phase()==core::SystemOverlayPhase::closed&&lifecycle.lastModule()==core::Module::notes,"Close retains the last module");
                perform(lifecycle.reopen(),t);t=run(t,1.2);lifecycleCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,"Relaunch reopens on the last module");
                // The tray's foreground hand-back after a menu item's trayAction
                // (onAppMessage asks trayReturnsFocus): none after an item that
                // opens the HUD, which keeps the foreground as on the Mac (a
                // NIM_SETFOCUS would give it to the notification area and Close
                // when focus lost would close the HUD), nor after the summon
                // hotkey; one after an item that leaves the HUD hidden and after
                // an opening the closing HUD ignores. TrayAction::none stands for
                // Preview Charging, which changes no lifecycle (its preview shows
                // the charge window); Check for Updates opens About as About does.
                {const auto trayCheck=[&](bool value,const char*why){need(value,why);++hostChecks;};
                 perform(lifecycle.toggle(),t);trayAction(gpu::TrayAction::settings,false,t);
                 trayCheck(closing&&lifecycle.phase()==core::SystemOverlayPhase::closing&&!hudShowing()&&trayReturnsFocus(false)&&!trayReturnsFocus(true),
                     "A tray item the closing HUD ignores hands the foreground back from the menu; the summon hotkey never does");
                 t=run(t,1.2);trayAction(gpu::TrayAction::none,false,t);
                 trayCheck(lifecycle.phase()==core::SystemOverlayPhase::closed&&!hudShowing()&&trayReturnsFocus(false)&&!trayReturnsFocus(true),
                     "A tray item that leaves the HUD hidden hands the foreground back from the menu; the summon hotkey never does");
                 for(const auto item:{gpu::TrayAction::openOverlay,gpu::TrayAction::settings,gpu::TrayAction::about,gpu::TrayAction::workMode}){
                     trayAction(item,false,t);
                     trayCheck(lifecycle.phase()==core::SystemOverlayPhase::opening&&hudShowing()&&!trayReturnsFocus(false),"A tray item that opens the HUD leaves the foreground with it");
                     t=run(t,1.2);trayCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&!trayReturnsFocus(false),"The tray-opened HUD opens and keeps the foreground");
                     perform(lifecycle.toggle(),t);t=run(t,1.2);need(lifecycle.phase()==core::SystemOverlayPhase::closed,"The tray-opened HUD closes again");}
                 // Back to the HUD the checks below start from: open on Notes.
                 perform(lifecycle.openOverlay(),t);t=run(t,1.2);perform(lifecycle.selectModule(core::Module::notes),t);t=run(t,.5);
                 need(lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,"The HUD opens on Notes again after the tray checks");
                 // Items chosen over the open HUD, which a press on the tray
                 // icon leaves open (closeForFocusLoss), as the Mac's status
                 // item menu does: Settings, About, Check for Updates and Work
                 // Mode select their module, Open Overlay and Preview Charging
                 // do nothing; the HUD keeps showing, so the menu hands no
                 // foreground back (trayAction shows it again).
                 const auto overOpenHUD=[&](gpu::TrayAction item,core::Module module,const char*why){
                     trayAction(item,false,t);trayCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==module&&hudShowing()&&!trayReturnsFocus(false),why);t=run(t,.5);};
                 overOpenHUD(gpu::TrayAction::openOverlay,core::Module::notes,"Open Overlay over the open HUD does nothing and the HUD keeps the foreground");
                 overOpenHUD(gpu::TrayAction::previewCharging,core::Module::notes,"Preview Charging over the open HUD does nothing and the HUD keeps the foreground");
                 overOpenHUD(gpu::TrayAction::settings,core::Module::system,"Settings over the open HUD selects Settings and the HUD keeps the foreground");
                 overOpenHUD(gpu::TrayAction::about,core::Module::about,"About over the open HUD selects About and the HUD keeps the foreground");
                 overOpenHUD(gpu::TrayAction::workMode,core::Module::workMode,"Work Mode over the open HUD selects Work Mode and the HUD keeps the foreground");
                 overOpenHUD(gpu::TrayAction::checkUpdates,core::Module::about,"Check for Updates over the open HUD selects About and the HUD keeps the foreground");
                 perform(lifecycle.selectModule(core::Module::notes),t);t=run(t,.5);
                 need(lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,"The HUD is back on Notes after the items over it");
                 // Left click (NIN_SELECT) toggles the HUD directly through
                 // onAppMessage (skipping trayFocusLossAt and never opening the
                 // menu or calling returnFocus); right click (WM_CONTEXTMENU)
                 // and keyboard select (NIN_KEYSELECT) keep the menu.
                 {
                     unsigned menus{},returns{};
                     struct TrayGuard{
                         std::unique_ptr<gpu::TrayController>& slot;
                         std::unique_ptr<gpu::TrayController> prior;
                         std::optional<double>& waitSlot;
                         std::optional<double> priorWait;
                         ~TrayGuard(){slot=std::move(prior);waitSlot=priorWait;}
                     } guard{tray,std::move(tray),trayFocusLossAt,trayFocusLossAt};
                     tray=std::make_unique<gpu::TrayController>(static_cast<HWND>(host.hwnd()),trayMessage,RegisterWindowMessageW(L"TaskbarCreated"),gpu::TrayPlatform{
                         [](DWORD,NOTIFYICONDATAW&){return true;},[](HWND,int,UINT,UINT){return true;},[](HWND,int){},
                         [&](HWND,POINT,const std::vector<gpu::TrayMenuItem>&){++menus;return gpu::TrayAction::none;},
                         []{return DWORD{};},[&](HWND){++returns;return false;},[](HWND){return true;}});
                     need(tray->start(LoadIconW(nullptr,IDI_APPLICATION),L"Coverage tray"),"Coverage tray starts");
                     tray->setMenu({{gpu::TrayAction::openOverlay,L"Open overlay"}});
                     trayFocusLossAt=t+trayPressGrace;
                     (void)onAppMessage(NativeMessage{host.hwnd(),trayMessage,0,MAKELPARAM(NIN_SELECT,1)});
                     trayCheck(menus==0&&returns==0&&!trayFocusLossAt&&lifecycle.phase()==core::SystemOverlayPhase::closing&&closing,
                         "Left click (NIN_SELECT) over the open HUD skips trayFocusLossAt, opens no menu, and toggles the HUD closed");
                     t=run(t,1.2);need(lifecycle.phase()==core::SystemOverlayPhase::closed,"Left click closed the HUD");
                     (void)onAppMessage(NativeMessage{host.hwnd(),trayMessage,0,MAKELPARAM(NIN_SELECT,1)});
                     trayCheck(menus==0&&returns==0&&!trayFocusLossAt&&lifecycle.phase()==core::SystemOverlayPhase::opening&&hudShowing(),
                         "Left click (NIN_SELECT) while closed opens the HUD without opening the menu or returning focus");
                     t=run(t,1.2);need(lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,"Left click reopened the HUD on Notes");
                     (void)onAppMessage(NativeMessage{host.hwnd(),trayMessage,0,MAKELPARAM(WM_CONTEXTMENU,1)});
                     (void)onAppMessage(NativeMessage{host.hwnd(),trayMessage,0,MAKELPARAM(NIN_KEYSELECT,1)});
                     trayCheck(menus==2&&returns==2&&lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,
                         "Right click (WM_CONTEXTMENU) and keyboard select (NIN_KEYSELECT) keep the tray menu");
                 }}
                // Pointer, wheel and drop input while visible and unfocused (Mac
                // non-activating panel parity; hotkey summon without foreground or
                // drag from File Explorer): keys still require keyboard focus.
                {
                    const auto unfocusedCheck=[&](bool value,const char*why){need(value,why);++hostChecks;};
                    session->setScrollPosition(1,t);t=run(t,.1);
                    onFocus(false);
                    unfocusedCheck(!focused&&session->inputEnabled(),"Losing keyboard focus keeps pointer, wheel and drop input enabled while the HUD stays open");
                    perform(lifecycle.toggle(),t);t=run(t,1.2);
                    need(lifecycle.phase()==core::SystemOverlayPhase::closed,"The HUD closes before testing an unfocused opening");
                    perform(lifecycle.openOverlay(),t);t=run(t,1.2);
                    unfocusedCheck(!focused&&lifecycle.phase()==core::SystemOverlayPhase::open&&session->inputEnabled(),"Opening without keyboard focus enables pointer, wheel and drop input once visible");
                    session->setScrollPosition(0,t);t=run(t,.3);
                    std::optional<core::Point> navPoint;
                    // The navigation rows as Arrange on HUD finds them (rowAction, navigationEntry, buttonFrame)
                    for(const auto&[id,action]:session->actions()){if(!session->rowAction(id))continue;const auto*entry=navigationEntry(action);if(!entry||!entry->module)continue;
                        const std::array<std::string,1> ids{id};const auto frame=session->buttonFrame(ids);if(!frame)continue;const core::Point centre{frame->x+frame->width/2,frame->y+frame->height/2};
                        if(entry->target=="map"&&!navPoint)navPoint=centre;}
                    bool hoveredOnMove{},clearedOnLeave{};
                    if(navPoint){
                        (void)onPointer({PointerKind::move,PointerButton::none,navPoint->x,navPoint->y});t=run(t,.1);hoveredOnMove=session->hovered().has_value();
                        (void)onPointer({PointerKind::leave,PointerButton::none,0,0});t=run(t,.1);clearedOnLeave=!session->hovered().has_value();
                    }
                    unfocusedCheck(navPoint.has_value(),"Unfocused checks find the Map navigation button");unfocusedCheck(hoveredOnMove,"Unfocused hover lights on pointer move");unfocusedCheck(clearedOnLeave,"Unfocused hover lights on pointer move and clears when the pointer leaves");
                    const bool clickedMap=navPoint&&notes->selected()==core::Module::notes&&
                        onPointer({PointerKind::down,PointerButton::left,navPoint->x,navPoint->y})&&
                        onPointer({PointerKind::up,PointerButton::left,navPoint->x,navPoint->y});
                    t=run(t,.5);
                    unfocusedCheck(clickedMap&&!focused&&notes->selected()==core::Module::map,"A pointer press on a navigation button activates it while visible and unfocused");
                    session->setScrollPosition(1,t);t=run(t,.3);const auto scrollArea=session->scrollFrame();const double scrollStart=session->scrollPosition();
                    const bool wheelHandled=scrollArea&&onWheel({scrollArea->x+scrollArea->width*.5,scrollArea->y+scrollArea->height*.5,-1.,false,0,3});
                    t=run(t,.3);
                    unfocusedCheck(wheelHandled&&!focused&&session->scrollPosition()<scrollStart-1e-6,"The wheel scrolls the navigation list while unfocused");
                    perform(lifecycle.selectModule(core::Module::notes),t);t=run(t,1.);
                    unfocusedCheck(!focused&&dropTarget({metrics.width/2,metrics.height/2})==std::optional<std::string>("notes"),"A file drop on Notes is accepted while visible and unfocused");
                    const bool escapeIgnored=!onKey({KeyKind::down,VK_ESCAPE})&&lifecycle.phase()==core::SystemOverlayPhase::open&&!closing;
                    presentQuitConfirmation(t);t=run(t,.4);
                    const bool confirmIgnored=quitPromptOpen&&!onKey({KeyKind::down,VK_RETURN})&&!onKey({KeyKind::down,VK_ESCAPE})&&quitPromptOpen&&!quitRequested;
                    unfocusedCheck(escapeIgnored&&confirmIgnored&&!focused,"Keyboard input is still ignored without keyboard focus");
                    onFocus(true);
                    unfocusedCheck(focused&&onKey({KeyKind::down,VK_ESCAPE})&&!quitPromptOpen,"Restoring keyboard focus lets Escape dismiss the confirm bar again");
                    t=run(t,.4);
                    perform(lifecycle.selectModule(core::Module::notes),t);session->setScrollPosition(1,t);t=run(t,.5);
                    need(focused&&lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,"The HUD returns to focused Notes after unfocused input checks");
                }
                // Step 5 (P6 and Tray): handled pointer events coalesce refresh and
                // automation work to once per frame, and tray menu rebuilds only run
                // when the Work Mode phase shown in the menu changes.
                {
                    const auto lagCheck=[&](bool value,const char*why){need(value,why);++hostChecks;};
                    presentQuitConfirmation(t);t=run(t,.4);
                    automationDirty=false;const auto runsBefore=pointerRefreshRuns;
                    for(int i=0;i<5;++i)(void)onPointer({PointerKind::move,PointerButton::none,2.+i*3,2.});
                    lagCheck(pointerRefreshPending&&pointerAutomationPending&&!automationDirty&&pointerRefreshRuns==runsBefore,
                        "Handled pointer moves mark refresh and automation dirty instead of running per event");
                    t=hostTime(t+1./60);present(t,true);
                    lagCheck(!pointerRefreshPending&&!pointerAutomationPending&&pointerRefreshRuns==runsBefore+1,
                        "Multiple handled pointer moves coalesce into one per-frame refresh");
                    (void)onKey({KeyKind::down,VK_ESCAPE});t=run(t,.4);
                    if(workMode){
                        auto savedTray=std::move(tray);
                        const auto savedPhase=trayWorkModePhase;
                        const auto savedBuilds=trayMenuBuilds;
                        struct TrayRestore{
                            std::unique_ptr<gpu::TrayController>& slot;
                            std::unique_ptr<gpu::TrayController> prior;
                            std::optional<modules::WorkModePhase>& phaseSlot;
                            std::optional<modules::WorkModePhase> priorPhase;
                            std::uint64_t& buildsSlot;
                            std::uint64_t priorBuilds;
                            ~TrayRestore(){slot=std::move(prior);phaseSlot=priorPhase;buildsSlot=priorBuilds;}
                        } restore{tray,std::move(savedTray),trayWorkModePhase,savedPhase,trayMenuBuilds,savedBuilds};
                        tray=std::make_unique<gpu::TrayController>(static_cast<HWND>(host.hwnd()),trayMessage,RegisterWindowMessageW(L"TaskbarCreated"),gpu::TrayPlatform{
                            [](DWORD,NOTIFYICONDATAW&){return true;},[](HWND,int,UINT,UINT){return true;},[](HWND,int){},
                            [](HWND,POINT,const std::vector<gpu::TrayMenuItem>&){return gpu::TrayAction::none;},
                            []{return DWORD{};},[](HWND){return false;},[](HWND){return false;}});
                        trayWorkModePhase.reset();
                        updateTrayMenu(t);const auto afterInit=trayMenuBuilds;
                        t=hostTime(t+1);const bool idle1=syncWorkModeTrayMenu(t);
                        t=hostTime(t+1);const bool idle2=syncWorkModeTrayMenu(t);
                        lagCheck(!idle1&&!idle2&&trayMenuBuilds==afterInit,
                            "Deadline ticks do not rebuild the tray menu while the Work Mode phase is unchanged");
                        t=hostTime(t+1);const auto savedWork=workMode->snapshot(t);
                        (void)workMode->chooseCountdown(5,t);workMode->start(t);
                        const bool started=syncWorkModeTrayMenu(t);
                        t=hostTime(t+1);const bool runningTick=syncWorkModeTrayMenu(t);
                        t=hostTime(t+6);workMode->wake(t);const bool completed=syncWorkModeTrayMenu(t);
                        t=hostTime(t+1);const bool completedTick=syncWorkModeTrayMenu(t);
                        workMode->reset(t);
                        if(savedWork.kind==modules::WorkModeKind::stopwatch)workMode->chooseStopwatch(t);
                        else (void)workMode->chooseCountdown(savedWork.duration,t);
                        lagCheck(started&&!runningTick&&completed&&!completedTick&&trayMenuBuilds==afterInit+2,
                            "The tray menu rebuilds only when the Work Mode phase shown in the menu changes");
                    }
                }
                // The HUD close's shell (Mac 5b2a9d3, 48584b5): input stops at its start, and
                // every native layer (they all sample canvasOpacity) fades on the opening's
                // .24 s fade reversed with an ease-in, ending with the Watch exit clip; the
                // last presented frame is not near 0 (at 60 Hz it is about .11). Nothing of
                // the shell is composed or asks for frames once the HUD is hidden.
                {
                    const auto closeCheck=[&](bool value,const char*why){need(value,why);++hostChecks;};
                    // Presses held on the industry logo and on the list's down arrow, and
                    // the clock's hover plate lit, as the close starts (SH4, S-D4).
                    session->setScrollPosition(1,t);t=run(t,.1);
                    const auto logo=session->logoFrame();const auto arrowFrame=session->scrollFrame()?session->scrollIndicatorFrame(1):std::nullopt;
                    const auto logoAt=logo?std::optional(core::Point{logo->x+logo->width/2,logo->y+logo->height/2}):std::nullopt;
                    const auto arrowAt=arrowFrame?std::optional(core::Point{arrowFrame->x+arrowFrame->width/2,arrowFrame->y+arrowFrame->height/2}):std::nullopt;
                    const bool logoHeld=centerLogoMainID.empty()||(logoAt&&logoPointer({PointerKind::down,PointerButton::left,logoAt->x,logoAt->y},t)&&logoPressed);
                    const bool arrowHeld=arrowAt&&scrollIndicatorPointer({PointerKind::down,PointerButton::left,arrowAt->x,arrowAt->y},t)&&scrollIndicatorPressed==std::optional(1);
                    const double scrolledAt=session->scrollPosition();setClockHovered(true);
                    perform(lifecycle.toggle(),t);
                    closeCheck(logoHeld&&arrowHeld&&closing&&!session->inputEnabled()&&!moduleInputAllowed()&&!clockAcceptsInput()&&!logoPressed&&!scrollIndicatorPressed&&
                        !registry.any([](ModuleOwner&o){return o.capturesPointer()||o.capturesKeys();},"close check"),
                        "Input stops at the close's start: the logo and arrow presses end, nothing captures the pointer or the keys");
                    // Their releases during the close do nothing, and a press on the
                    // header sanity wallet opens no recovery menu.
                    {const bool logoQuiet=!logoAt||(!logoPointer({PointerKind::up,PointerButton::left,logoAt->x,logoAt->y},t)&&!session->logoFlickering());
                     const bool arrowQuiet=arrowAt&&!scrollIndicatorPointer({PointerKind::up,PointerButton::left,arrowAt->x,arrowAt->y},t)&&session->scrollPosition()==scrolledAt;
                     std::optional<core::Point> wallet;
                     if(chromePlan&&chromePlan->projection().center){
                         const auto plane=core::Projection::viewport(gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale)**chromePlan->projection().center,metrics.pixelWidth,metrics.pixelHeight);
                         if(const auto q=plane.project({646,23}))wallet=core::Point{q->x/metrics.scale,q->y/metrics.scale};}
                     if(wallet){(void)onPointer({PointerKind::down,PointerButton::left,wallet->x,wallet->y});(void)onPointer({PointerKind::up,PointerButton::left,wallet->x,wallet->y});}
                     closeCheck(logoQuiet&&arrowQuiet&&wallet&&closing&&lifecycle.phase()==core::SystemOverlayPhase::closing&&
                         !registry.any([](ModuleOwner&o){return o.capturesPointer()||o.capturesKeys();},"close check"),
                         "During the close a logo or arrow release does nothing and a wallet press opens no recovery menu");}
                    // S-D4 (Mac parity): a move during the close keeps the kept hover;
                    // the pointer leaving the HUD clears it.
                    {(void)onPointer({PointerKind::move,PointerButton::none,metrics.width*.5,metrics.height*.5});const bool kept=chromeContent.clockHovered;
                     (void)onPointer({PointerKind::leave,PointerButton::none,0,0});
                     closeCheck(kept&&!chromeContent.clockHovered,"A move during the close keeps the clock's hover plate; leaving the HUD clears it");}
                    const double exitLength=chromePlan?chromePlan->exitSeconds():0.;
                    const auto fade=core::DesignMotion::closingFade(exitLength,source::DesktopChromeTiming::openingDuration);
                    double previous=canvasCapturedOpacity,last=-1;bool onCurve=true,falling=true;unsigned closingFrames=0;
                    for(unsigned n=1;n<=90&&session->phase()!=core::VisibilityPhase::concealed;++n){const double frameAt=t+double(n)/60;
                        const double opacity=canvasOpacity(frameAt);
                        const double expected=fade.duration>0?canvasCapturedOpacity*(1-core::DesignEasing::easeIn.value((frameAt-canvasClosedAt-fade.delay)/fade.duration)):0.;
                        onCurve=onCurve&&std::abs(opacity-expected)<1e-9;falling=falling&&opacity<=previous+1e-12;previous=opacity;
                        if(const auto wake=designOverlay->nextWakeTime(frameAt);wake&&*wake<=frameAt)(void)registry.guard(*designOverlay,[&]{(void)designOverlay->deadline(hostTime(frameAt));},"deadline");
                        present(frameAt,true);if(session->phase()!=core::VisibilityPhase::concealed){last=opacity;++closingFrames;}settle(frameAt);}
                    closeCheck(exitLength>.3&&fade.duration==source::DesktopChromeTiming::openingDuration&&closingFrames>=10&&onCurve&&falling&&last>0&&last<canvasCapturedOpacity,
                        ("Every closing frame's canvas opacity follows the reversed fade ending with the exit ("+std::to_string(closingFrames)+" frames, last "+std::to_string(last)+")").c_str());
                    t=run(t+1.6,.4);
                    closeCheck(lifecycle.phase()==core::SystemOverlayPhase::closed&&!chromeContent.clockHovered&&(!facilityOwner||(facilityOwner->elementEntries().empty()&&facilityOwner->modalEntries().empty()&&!facilityOwner->requiresFrames(t)))&&
                        (!hudElements||hudElements->topEntries().empty()),"Hidden: the shell composes nothing and asks for no frame");
                    perform(lifecycle.reopen(),t);t=run(t,1.2);closeCheck(lifecycle.phase()==core::SystemOverlayPhase::open,"The HUD reopens after the checked close");
                }
                // The module content through the close (Mac 79bc665), on the
                // production close and its frames, one module at a time.
                {
                    using P=core::SystemOverlayPhase;
                    const auto contentCheck=[&](bool value,const std::string&why){need(value,why.c_str());++hostChecks;};
                    const auto designCore=[](const std::unique_ptr<ModuleOwner>&owner)->tools::DesignOwnerCore&{return static_cast<tools::DesignModuleOwner&>(*owner).core();};
                    // One host frame as run() draws it.
                    const auto closeFrame=[&](double at){if(const auto wake=designOverlay->nextWakeTime(at);wake&&*wake<=at)(void)registry.guard(*designOverlay,[&]{(void)designOverlay->deadline(hostTime(at));},"deadline");present(at,true);settle(at);};
                    const auto closeShow=[&](core::Module module){if(lifecycle.phase()!=P::open){perform(lifecycle.reopen(),t);t=run(t,1.2);}perform(lifecycle.selectModule(module),t);t=run(t,.8);
                        need(lifecycle.phase()==P::open&&notes->selected()==module&&!notes->modulePresentation().transitioning,("The close's content checks show "+std::string(core::moduleIdentifier(module))).c_str());};
                    // The rest of a checked close, then the next opening.
                    const auto closeFinish=[&]{t=run(t+1./60,1.2);need(lifecycle.phase()==P::closed&&session->phase()==core::VisibilityPhase::concealed,"The checked close ends with the HUD hidden");};
                    const auto closeReopen=[&]{perform(lifecycle.reopen(),t);t=run(t,1.2);need(lifecycle.phase()==P::open,"The HUD opens again after a checked close");};
                    // A module's entries this frame, every one of them in the published order.
                    const auto entriesPublished=[&](core::Module module){auto*owner=registry.presenter(module);if(!owner)return false;const auto entries=owner->entries(module);
                        return !entries.empty()&&std::all_of(entries.begin(),entries.end(),[&](const gpu::LayerCompositionEntry&e){
                            return std::any_of(ordered.begin(),ordered.end(),[&](const gpu::LayerCompositionEntry&p){return p.scene==e.scene;});});};
                    // A part drawn directly (at rest, not through a fading group) by a module's scenes.
                    const auto partDrawn=[&](core::Module module,std::string_view part){auto*owner=registry.presenter(module);if(!owner)return false;
                        for(const auto&e:owner->entries(module))if(e.scene)for(const auto&d:e.scene->draws())if(d.sourceID.find(part)!=std::string::npos&&d.opacity>0)return true;return false;};
                    // An entrance (the row stagger, the header's wipe and rule) pending or running in a canvas's tree.
                    const std::function<bool(const modules::design::Layer&,double)> entering=[&](const modules::design::Layer&layer,double at){
                        for(const auto slot:{modules::design::MotionSlot::enter,modules::design::MotionSlot::wipe,modules::design::MotionSlot::grow})
                            for(const auto&track:layer.tracks().slots[std::size_t(slot)])if(track.running(at))return true;
                        for(const auto*child:layer.children())if(entering(*child,at))return true;return false;};
                    const std::function<const modules::design::Layer*(const modules::design::Layer&,std::string_view)> layerEnding=[&](const modules::design::Layer&layer,std::string_view id)->const modules::design::Layer*{
                        if(layer.id().ends_with(id))return &layer;for(const auto*child:layer.children())if(const auto*found=layerEnding(*child,id))return found;return nullptr;};
                    // B5-1 (5c8a905, 839d3b8): a switch the close catches lands hidden on
                    // its new module while the old screen finishes its .13 s leave below
                    // it, composed with falling opacity; a reversed switch keeps leaving
                    // on its own screen. Clipboard to Event Log at T, back to Clipboard at
                    // T + .033 when reversed, the close at T + .05. Not here: a select the
                    // text service deferred (pendingModule, C14) needs a text service that
                    // holds its lock, which the hidden fixture cannot make.
                    if(clipboardModuleOwner&&eventLogModuleOwner&&registry.enabled(*clipboardModuleOwner)&&registry.enabled(*eventLogModuleOwner)){
                        const auto fromModule=core::Module::clipboard,toModule=core::Module::eventLog;auto&from=designCore(clipboardModuleOwner);auto&to=designCore(eventLogModuleOwner);
                        for(const bool reversed:{false,true}){
                            const std::string switchName=reversed?"A reversed switch (Clipboard to Event Log and back) the close catches":"A switch (Clipboard to Event Log) the close catches";
                            closeShow(fromModule);
                            const double base=t;perform(lifecycle.selectModule(toModule),t);const double switched=hostTime(t);
                            for(unsigned n=1;n<=3;++n){if(reversed&&n==3)perform(lifecycle.selectModule(fromModule),t);t=base+n/60.;closeFrame(t);}
                            perform(lifecycle.toggle(),t);
                            {const auto&s=notes->modulePresentation();
                             contentCheck(closing&&lifecycle.phase()==P::closing&&(reversed?(!s.departing&&s.current.module==fromModule&&s.current.attached&&notes->selected()==fromModule):
                                 (s.departing&&s.departing->module==fromModule&&s.current.module==toModule&&!s.current.attached&&notes->selected()==toModule)),
                                 switchName+(reversed?" keeps Clipboard committed and leaving, with no departing screen":" lands hidden on Event Log with Clipboard departing"));}
                            const double closedAt=t;double previous=2,previousPose=2,last=-1;unsigned leaving=0;bool falling=true,drawn=true,landedHidden=true,quiet=true,ended=true;
                            for(unsigned n=1;n<=12;++n){t=closedAt+n/60.;closeFrame(t);
                                const double elapsed=hostTime(t)-switched;const auto&s=notes->modulePresentation();
                                const auto*old=reversed?(s.current.module==fromModule?&s.current:nullptr):(s.departing?&*s.departing:nullptr);
                                landedHidden=landedHidden&&!to.pose(toModule)&&!to.canvas(toModule)->isActive();
                                quiet=quiet&&!from.inputModule()&&!to.inputModule();
                                if(elapsed<core::DesignMotion::leave-1e-6){++leaving;const auto pose=from.pose(fromModule);
                                    falling=falling&&old&&pose&&old->opacity<previous&&pose->opacity<previousPose;
                                    drawn=drawn&&pose&&entriesPublished(fromModule)&&(!reversed||from.canvas(fromModule)->isActive());
                                    if(old)previous=last=old->opacity;if(pose)previousPose=pose->opacity;}
                                else if(elapsed>core::DesignMotion::leave+1e-6&&session->phase()!=core::VisibilityPhase::concealed)
                                    ended=ended&&(reversed?(old&&old->opacity<1e-6):(!s.departing&&!from.pose(fromModule)));}
                            contentCheck(leaving>=3&&falling&&drawn&&last>0,switchName+": the old screen is composed with falling opacity until .13 s ("+std::to_string(leaving)+" frames, last "+std::to_string(last)+")");
                            contentCheck(landedHidden&&quiet,switchName+": Event Log is never drawn or activated and no screen takes input");
                            contentCheck(ended,switchName+(reversed?": after .13 s the leave holds Clipboard at 0":": after .13 s the departing screen is gone"));
                            closeFinish();
                            contentCheck(!notes->modulePresentation().departing&&!from.canvas(fromModule)->isShown()&&!from.canvas(fromModule)->isActive()&&!to.canvas(toModule)->isActive(),
                                switchName+": once hidden the old screen has left and nothing is departing");
                            const auto shown=reversed?fromModule:toModule;auto&shownCore=reversed?from:to;
                            // The next open reveals the landed (or kept) screen with the opening's
                            // entrance (ModulePresentation::reveal, then beginEntrance): .10 s in, the
                            // entrance started at this open and its rows are still entering.
                            {const double reopened=hostTime(t);perform(lifecycle.reopen(),t);t=run(t,.1);const auto&s=notes->modulePresentation();
                             contentCheck(s.current.module==shown&&s.current.attached&&s.current.entrance&&s.current.entrance->start>=reopened-1e-6&&entering(shownCore.canvas(shown)->root(),hostTime(t)),
                                 switchName+": the next open plays "+(reversed?"Clipboard":"Event Log")+"'s entrance");
                             t=run(t,1.1);need(lifecycle.phase()==P::open,"The HUD opens again after a checked close");}
                            contentCheck(notes->selected()==shown&&shownCore.canvas(shown)->isActive()&&entriesPublished(shown)&&notes->modulePresentation().current.opacity==1,
                                switchName+": the next open shows "+(reversed?"Clipboard":"Event Log"));
                        }
                    }
                    // B5-4 and C7 (2e08932, 48584b5): the System page's Language menu,
                    // opened through its accessible action (no input), leaves with the
                    // page on a switch to Clipboard and through the close, taking no input.
                    if(settingsUI&&settingsModuleOwner&&registry.enabled(*settingsModuleOwner)&&clipboardModuleOwner&&registry.enabled(*clipboardModuleOwner)){
                        const auto systemModule=core::Module::system;auto&systemPage=settingsUI->canvas(systemModule);
                        const auto languageMenu=[&]{return layerEnding(systemPage.top(),"language.menu");};
                        // Drawn: in the page's tree at a visible opacity, and the scene part
                        // that draws it composed this frame (directly, or through the group a
                        // fade draws it into: NativeDesignScene::composes) in the page's
                        // published entries.
                        const auto menuDrawn=[&](double at){const auto*menu=languageMenu();
                            return menu&&menu->presented(modules::design::Channel::opacity,at)>0&&settingsUI->core().composes(systemModule,"language.menu")&&entriesPublished(systemModule);};
                        const auto openMenu=[&](const char*when){closeShow(systemModule);
                            const bool opened=systemPage.performAccessibilityAction("language",hostTime(t))&&systemPage.menuOpen();t=run(t,.3);
                            contentCheck(opened&&languageMenu()&&partDrawn(systemModule,"language.menu"),std::string(when)+", the System page's Language dropdown opens its menu through its accessible action");};
                        openMenu("Before a switch");
                        {const double base=t;perform(lifecycle.selectModule(core::Module::clipboard),t);const double switched=hostTime(t);unsigned leaving=0;bool kept=true,quiet=true;
                         for(unsigned n=1;n<=12;++n){t=base+n/60.;closeFrame(t);
                             quiet=quiet&&!systemPage.menuOpen()&&settingsUI->inputModule()!=std::optional(systemModule)&&!settingsModuleOwner->capturesPointer();
                             if(hostTime(t)-switched<core::DesignMotion::leave-1e-6){++leaving;kept=kept&&menuDrawn(hostTime(t));}}
                         contentCheck(leaving>=3&&kept,"The Language menu stays drawn with the System page through the page's .13 s leave (B5-4)");
                         contentCheck(quiet,"The leaving menu takes no input: it is closed and Settings is not the input module (B5-4)");}
                        closeShow(systemModule);contentCheck(!systemPage.menuOpen()&&!languageMenu(),"Shown again, the System page has dropped the menu that left with it");
                        openMenu("Before the close");
                        perform(lifecycle.toggle(),t);
                        {const double closedAt=t;bool kept=true,quiet=true;
                         for(unsigned n=1;n<=6;++n){t=closedAt+n/60.;closeFrame(t);kept=kept&&menuDrawn(hostTime(t));quiet=quiet&&systemPage.isActive()&&!settingsUI->inputModule()&&!settingsModuleOwner->capturesPointer();}
                         contentCheck(kept&&quiet,"Through the close the Language menu stays drawn on the active System page while Settings takes no input (C7)");}
                        closeFinish();
                        contentCheck(!systemPage.isActive()&&!systemPage.menuOpen(),"Once hidden the System page has left, its menu closed (C7)");
                        closeReopen();contentCheck(notes->selected()==systemModule&&!languageMenu(),"The next open shows the System page without the menu");
                    }
                    // B5-5 (5c8a905, 939926a; L-D1, Mac parity): a running stopwatch blinks
                    // Work Mode's FOCUS square (an endless loop); the close's start stops
                    // it at its model.
                    if(workMode&&workModeCanvas&&workModeModuleOwner&&registry.enabled(*workModeModuleOwner)){
                        using Phase=modules::WorkModePhase;using Kind=modules::WorkModeKind;
                        closeShow(core::Module::workMode);const auto kind=workMode->snapshot(hostTime(t)).kind;
                        if(workMode->snapshot(hostTime(t)).phase!=Phase::idle){(void)workModeCanvas->performAccessibilityAction("workMode.reset",hostTime(t));t=run(t,.3);}
                        if(kind!=Kind::stopwatch){(void)workModeCanvas->performAccessibilityAction("workMode.kind:1",hostTime(t));t=run(t,.5);}
                        const bool started=workModeCanvas->performAccessibilityAction("workMode.primary",hostTime(t))&&workMode->snapshot(hostTime(t)).phase==Phase::running;t=run(t,.5);
                        const auto*dot=layerEnding(workModeCanvas->root(),"workMode.state.dot");
                        contentCheck(started&&dot&&dot->animating(hostTime(t)),"A running Work Mode stopwatch blinks its FOCUS square");
                        perform(lifecycle.toggle(),t);
                        {const double closedAt=t;bool still=true;
                         for(unsigned n=1;n<=6;++n){t=closedAt+n/60.;closeFrame(t);const auto*square=layerEnding(workModeCanvas->root(),"workMode.state.dot");
                             still=still&&square&&!square->animating(hostTime(t))&&std::abs(square->presented(modules::design::Channel::opacity,hostTime(t))-square->value(modules::design::Channel::opacity))<1e-9;}
                         contentCheck(still&&workModeCanvas->isActive(),"From the close's first frame the FOCUS square shows its model opacity: its blink stopped as the close started (B5-5)");}
                        closeFinish();closeReopen();
                        // Work Mode idle again on its own tab: paused (a running stopwatch offers Lap, not Reset), then reset.
                        if(workMode->snapshot(hostTime(t)).phase==Phase::running){(void)workModeCanvas->performAccessibilityAction("workMode.primary",hostTime(t));t=run(t,.3);}
                        (void)workModeCanvas->performAccessibilityAction("workMode.reset",hostTime(t));t=run(t,.3);
                        if(kind!=Kind::stopwatch){(void)workModeCanvas->performAccessibilityAction("workMode.kind:0",hostTime(t));t=run(t,.5);}
                        need(workMode->snapshot(hostTime(t)).phase==Phase::idle&&workMode->snapshot(hostTime(t)).kind==kind,"Work Mode is idle again on its own tab after the loop check");
                    }
                    // C4 (48584b5): a Notes text card's size menu (the format pop-up),
                    // opened through its accessible action, finishes its .14 s fade
                    // inside the close.
                    if(notesModuleOwner&&registry.enabled(*notesModuleOwner)){
                        closeShow(core::Module::notes);
                        std::vector<gpu::NotesAutomationElement>elements;notes->automationElements(elements);std::string note;
                        for(const auto&e:elements)if(e.enabled&&e.id.starts_with("note:")&&e.id.ends_with(":edit")){note=e.id.substr(5,e.id.size()-10);break;}
                        // The pop-up's draws (its own pass above the HUD elements): its scene's surfaces,
                        // or the group output a fade draws them through (notes.desk.N.group). -1 when none is composed.
                        const auto menuOpacity=[&]{double most=-1;for(const auto&e:notes->menuEntries()){if(e.scene)for(const auto&d:e.scene->draws())if(d.sourceID.find("notes.desk.")!=std::string::npos)most=std::max(most,double(d.opacity));
                            for(const auto&d:e.after)if(d.sourceID.find("notes.desk.")!=std::string::npos)most=std::max(most,double(d.opacity));}return most;};
                        const auto formatMenu=[&]{return menuOpacity()>=0;};
                        const auto menuControls=[&]{std::vector<gpu::NotesAutomationElement>peers;notes->automationElements(peers);
                            return std::any_of(peers.begin(),peers.end(),[](const gpu::NotesAutomationElement&e){return e.id.starts_with("notes.desk:");});};
                        const bool opened=!note.empty()&&notes->perform("note:"+note+":formatSize",hostTime(t));t=run(t,.3);
                        contentCheck(opened&&formatMenu()&&menuControls(),"A Notes text card's size menu opens through its accessible action");
                        perform(lifecycle.toggle(),t);
                        contentCheck(closing&&!menuControls(),"The close's start takes the Notes size menu's controls out of input (C4)");
                        // Its own fade: the drawn opacity over the canvas opacity the frame
                        // composes the notes with (canvasOpacity), falling every frame and
                        // below half .10 s in (.14 s ease leaves about .06 there).
                        {const double closedAt=t;double previous=2,tenth=2;bool falling=true,gone=false;
                         for(unsigned n=1;n<=9;++n){t=closedAt+n/60.;closeFrame(t);
                             if(n<=6){const double canvas=canvasOpacity(t),menu=menuOpacity();const double own=canvas>1e-3&&menu>=0?menu/canvas:-1;
                                 falling=falling&&own>0&&own<previous;previous=own;if(n==6)tenth=own;}
                             if(n==9)gone=!formatMenu();}
                         contentCheck(falling&&tenth<.5&&gone,"The close fades the Notes size menu out over .14 s: falling and drawn .10 s in (own opacity "+std::to_string(tenth)+"), gone at .15 s (C4)");}
                        closeFinish();closeReopen();
                        contentCheck(notes->selected()==core::Module::notes&&!formatMenu(),"The next open shows the notes without the menu");
                    }
                    closeShow(core::Module::notes);
                }
                // Hand-offs to other applications (OverlayController afterSystemClose,
                // openStorageAfterClose): requested while the HUD is open they close
                // it with the normal animation and open only once it is hidden, so
                // nothing opens behind its topmost band whatever "Close when focus
                // lost" says; while it is closed they open at once. The hidden run
                // counts them (links) or hands them to the Storage fixture.
                {
                    const auto handoffCheck=[&](bool value,const char*why){need(value,why);++hostChecks;};
                    using P=core::SystemOverlayPhase;
                    const auto link=[&](const char*what,const std::function<void()>&request){
                        const auto links=linkRequests;request();
                        handoffCheck(lifecycle.phase()==P::closing&&closing&&pendingLink&&linkRequests==links,what);
                        t=run(t,1.2);handoffCheck(lifecycle.phase()==P::closed&&!pendingLink&&linkRequests==links+1,"The browser opens once the HUD is hidden");
                        request();handoffCheck(lifecycle.phase()==P::closed&&!pendingLink&&linkRequests==links+2,"Requested while the HUD is closed, the browser opens at once");
                        perform(lifecycle.reopen(),t);t=run(t,1.2);};
                    if(settingsUI)link("A Settings > About link closes the HUD before the browser opens",[&]{settingsUI->controller().openLink("https://github.com/DDDuoDuo/EndfieldHUD");});
                    // The account login's WebView2 runtime download (Windows only) through the area host.
                    if(areaHost)link("The login's runtime download closes the HUD (and the login) before the browser opens",
                        [&]{areaHost->openLinkAfterClose("https://developer.microsoft.com/microsoft-edge/webview2/#download-section");});
                    if(storage&&storage->canvas()&&storageFixture&&storageModuleOwner&&registry.enabled(*storageModuleOwner)){
                        perform(lifecycle.selectModule(core::Module::storage),t);t=run(t,.8);
                        const auto before=storageFixture->settingsRequests;
                        handoffCheck(storage->canvas()->perform("storage:settings",t)&&lifecycle.phase()==P::closing&&closing&&pendingStorageSettings&&storageFixture->settingsRequests==before,
                            "Storage Settings closes the HUD before Windows Settings opens");
                        t=run(t,1.2);handoffCheck(lifecycle.phase()==P::closed&&!pendingStorageSettings&&storageFixture->settingsRequests==before+1,"Windows Storage Settings opens once the HUD is hidden");
                        perform(lifecycle.reopen(),t);t=run(t,1.2);
                        perform(lifecycle.selectModule(core::Module::notes),t);t=run(t,.8);
                        handoffCheck(lifecycle.phase()==P::open&&notes->selected()==core::Module::notes&&storageFixture->settingsRequests==before+1,"The HUD reopens after the hand-off");
                    }
                }
                // SystemHUDView.mouseDown fallthrough through the real pointer route:
                // a press on the side of the screen (the transparent overlay
                // outside the displayed circle) closes the HUD with the normal
                // closing animation; empty space inside the circle keeps it open.
                {
                    const auto outsideCheck=[&](bool value,const char*why){need(value,why);++hostChecks;};
                    const core::Point side{2,metrics.height*.5},corner{metrics.width-2,metrics.height-2};
                    outsideCheck(backgroundPressCloses(side)&&backgroundPressCloses(corner),"Presses on the sides and corners of the screen fall outside the displayed circle");
                    outsideCheck(onPointer({PointerKind::down,PointerButton::left,side.x,side.y})&&lifecycle.phase()==core::SystemOverlayPhase::closing&&closing&&session->phase()==core::VisibilityPhase::closing,
                        "A press on the side of the screen plays the normal closing animation");
                    (void)onPointer({PointerKind::up,PointerButton::left,side.x,side.y});
                    t=run(t,1.2);outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::closed&&session->phase()==core::VisibilityPhase::concealed,"The outside press finishes closing like Escape");
                    perform(lifecycle.reopen(),t);
                    // During the entrance the press is queued: the HUD closes once opening completes.
                    t=run(t,.05);outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::opening&&backgroundPressCloses(corner),"A press during the entrance is a background press");
                    (void)onPointer({PointerKind::down,PointerButton::left,corner.x,corner.y});(void)onPointer({PointerKind::up,PointerButton::left,corner.x,corner.y});
                    t=run(t,2.4);outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::closed,"A press during the entrance closes the HUD after it opened");
                    perform(lifecycle.reopen(),t);t=run(t,1.2);
                    outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,"The HUD reopens on its module after an outside close");
                    // The scroll arrows at the ends of the list (HUDSourceWatchView
                    // pressedScrollDirection): a press on one is the list's (the HUD
                    // stays open), its release over it scrolls with the spring, and a
                    // release elsewhere scrolls nothing; the arrows' tints follow.
                    const auto downArrow=session->scrollFrame()?session->scrollIndicatorFrame(1):std::nullopt;
                    outsideCheck(downArrow.has_value(),"The list hides rows and shows its down arrow");
                    if(downArrow){
                        const core::Point arrow{downArrow->x+downArrow->width/2,downArrow->y+downArrow->height/2};
                        session->setScrollPosition(1,t);t=run(t,.1);const double top=session->scrollPosition();
                        outsideCheck(session->scrollIndicatorEnabled(1)&&!session->scrollIndicatorEnabled(-1)&&session->scrollIndicatorAt(arrow)==1&&!backgroundPressCloses(arrow),
                            "At the top of the list the down arrow is lit, the up arrow dimmed, and a press on an arrow is no background press");
                        outsideCheck(onPointer({PointerKind::down,PointerButton::left,arrow.x,arrow.y})&&lifecycle.phase()==core::SystemOverlayPhase::open&&!closing&&session->scrollPosition()==top,
                            "A press on the down arrow is the list's: the HUD stays open and nothing moves before the release");
                        (void)onPointer({PointerKind::up,PointerButton::left,arrow.x,arrow.y});t=run(t,.6);
                        outsideCheck(session->scrollPosition()<top-1e-9&&lifecycle.phase()==core::SystemOverlayPhase::open&&session->scrollIndicatorEnabled(-1),"Its release scrolls the list down and lights the up arrow");
                        // The navigation spring (decay 11, 15 rad/s, as on the Mac) is still
                        // moving after .6 s on a short list; let it settle on its target
                        // before measuring the next press.
                        const double released=session->scrollPosition();
                        t=run(t,1.5);double moved=session->scrollPosition();unsigned windows{};
                        for(;windows<50;++windows){t=run(t,.1);const double next=session->scrollPosition();if(next==moved)break;moved=next;}
                        const bool taken=onPointer({PointerKind::down,PointerButton::left,arrow.x,arrow.y})&&scrollIndicatorPressed==std::optional(1);
                        (void)onPointer({PointerKind::up,PointerButton::left,metrics.width*.5,metrics.height*.5});t=run(t,.4);const double after=session->scrollPosition();
                        outsideCheck(taken&&after==moved&&lifecycle.phase()==core::SystemOverlayPhase::open,
                            ("A press released off the arrow scrolls nothing (settled "+std::to_string(moved)+", after "+std::to_string(after)+(taken?")":", press not taken by the arrow)")).c_str());
                        // Diagnostics: how far the step's spring still moved after .6 s.
                        const auto list=session->scrollFrame();
                        scrollArrow=Json::Object{{"listHeight",list?list->height:0.},{"top",top},{"afterSixTenths",released},{"settled",moved},
                            {"movedAfterSixTenths",released!=moved},{"extraSettleWindows",int(windows)},{"afterOffArrowRelease",after}};
                        session->setScrollPosition(1,t);t=run(t,.1);
                    }
                    // The header sanity wallet (account area; core design rect 562,2 168x42,
                    // centre 646,23, about 331 from the circle centre) is a control outside the
                    // displayed circle: its press stays with the wallet, open or during the entrance.
                    // The wallet's point through the core plane as currently posed (the
                    // entrance animates the plane, so it is projected again there).
                    const auto walletPoint=[&]()->std::optional<core::Point>{
                        if(!chromePlan||!chromePlan->projection().center)return std::nullopt;
                        const auto plane=core::Projection::viewport(gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale)**chromePlan->projection().center,metrics.pixelWidth,metrics.pixelHeight);
                        const auto q=plane.project({646,23});if(!q)return std::nullopt;return core::Point{q->x/metrics.scale,q->y/metrics.scale};};
                    if(const auto wallet=walletPoint();wallet&&registry.covers(*wallet)){
                        outsideCheck(onPointer({PointerKind::down,PointerButton::left,wallet->x,wallet->y})&&lifecycle.phase()==core::SystemOverlayPhase::open&&!closing,"A press on the header sanity wallet outside the displayed circle is the wallet's: the HUD stays open");
                        (void)onPointer({PointerKind::up,PointerButton::left,wallet->x,wallet->y});t=run(t,.4);
                        outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&!closing,"Its release keeps the HUD open");
                        perform(lifecycle.toggle(),t);t=run(t,1.2);perform(lifecycle.reopen(),t);t=run(t,.05);
                        const auto entering=walletPoint();
                        outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::opening&&entering&&registry.covers(*entering)&&!backgroundPressCloses(*entering),
                            "During the entrance the wallet covers its posed point, which is no background press");
                        if(entering){(void)onPointer({PointerKind::down,PointerButton::left,entering->x,entering->y});(void)onPointer({PointerKind::up,PointerButton::left,entering->x,entering->y});}
                        t=run(t,2.4);
                        outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&notes->selected()==core::Module::notes,"A press on the wallet during the entrance does not close the HUD once it opened");
                    }
                    // Empty space inside the circle, outside every control and owner.
                    std::optional<core::Point> inside;
                    if(chromePlan&&chromePlan->projection().center){
                        const auto plane=core::Projection::viewport(gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale)**chromePlan->projection().center,metrics.pixelWidth,metrics.pixelHeight);
                        for(double radius=300;radius>=180&&!inside;radius-=15)for(unsigned degrees=0;degrees<360&&!inside;degrees+=10){
                            const double a=degrees*3.14159265358979323846/180;const auto q=plane.project({500+radius*std::cos(a),320+radius*std::sin(a)});if(!q)continue;
                            const core::Point p{q->x/metrics.scale,q->y/metrics.scale};
                            if(p.x>0&&p.y>0&&p.x<metrics.width&&p.y<metrics.height&&!session->sourceControlAt(p,centerLogoMainID)&&!registry.covers(p)&&!clockPoint(p)&&!notes->covers(p))inside=p;}
                    }
                    outsideCheck(inside&&!backgroundPressCloses(*inside),"Empty space inside the displayed circle belongs to the HUD");
                    // The decision is the press's (SystemHUDView.mouseDown). Its release
                    // reaches every owner that takes releases, the hidden Reader
                    // included: after an appearance change marked it dirty, an inactive
                    // Reader ignores the release instead of re-syncing its unposed
                    // canvas (the next publish threw "Place Reader before upload").
                    if(inside){configurationPending=true;t=run(t,.05);
                        (void)onPointer({PointerKind::down,PointerButton::left,inside->x,inside->y});(void)onPointer({PointerKind::up,PointerButton::left,inside->x,inside->y});t=run(t,.4);
                        outsideCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&!closing,"A press and release inside the displayed circle keep the HUD open");
                        if(readerModuleOwner)outsideCheck(registry.enabled(*readerModuleOwner),"A release over the HUD with the Reader hidden keeps the Reader owner working");}
                }
                // The Shelf drag-out (OverlayController shelfDragPresentation) through the
                // host's own drag routine with a stand-in for the OLE loop - no DoDragDrop,
                // no input: the stand-in presents frames as the loop's nested dispatch does,
                // asks what the user might during a drag, and returns the drag's result.
                if(shelf&&shelfModuleOwner&&registry.enabled(*shelfModuleOwner)){
                    const auto dragCheck=[&](bool value,const char*why){need(value,why);++hostChecks;};
                    using P=core::ShelfDragPresentationState::Phase;using L=core::SystemOverlayPhase;using V=core::VisibilityPhase;
                    // The window itself only in a visible run (a hidden run never shows it).
                    const auto shown=[&]{return !visibleMode()||host.stats().visible;};const auto unshown=[&]{return !visibleMode()||!host.stats().visible;};
                    const auto onShelf=[&]{if(lifecycle.phase()!=L::open){perform(lifecycle.reopen(),t);t=run(t,1.2);}perform(lifecycle.selectModule(core::Module::fileShelf),t);t=run(t,.8);
                        need(lifecycle.phase()==L::open&&lifecycle.interactionEnabled()&&notes->selected()==core::Module::fileShelf,"The Shelf is open before its drag");};
                    const auto cancel=[](DWORD&effect){effect=DROPEFFECT_NONE;return HRESULT(DRAGDROP_S_CANCEL);};
                    const auto copy=[](DWORD&effect){effect=DROPEFFECT_COPY;return HRESULT(DRAGDROP_S_DROP);};
                    // Cancelled once hidden: the same presentation comes back with its entrance,
                    // its grid at the scroll it was left at (the Mac keeps the same view; here
                    // the retract's close left the canvas, shelfDragEffect keeps its scroll).
                    const auto gridOffset=[&]{if(auto*c=shelf->canvas())for(const auto&area:c->page().scrollAreas())if(area->id()=="shelf.grid")return area->offset();return 0.;};
                    // The module the HUD opens into plays its entrance as the centre starts to
                    // show (Mac a5d58f1, SystemHUDView.playOpeningModuleEntrance): with the canvas
                    // fade, DesktopChromeTiming::openingDelay after the open, not under the still
                    // transparent centre; the end of the open (`ended`: finishOpening, which the
                    // frames' settle runs as the frame handler does, or the drag's restore, Mac
                    // e15d824) leaves it running. From the open's own
                    // sample, on the Shelf; returns at the open + 1.2 s at the earliest.
                    const auto openingEntrance=[&](const std::function<bool()>&openingEnded,const std::string&subject){
                        const double entranceOpened=canvasOpenedAt,entranceDelay=source::DesktopChromeTiming::openingDelay;
                        const auto staggeredRows=[&]{auto*shelfCanvas=shelf->canvas();need(shelfCanvas!=nullptr,"The Shelf canvas is built");return shelfCanvas->page().staggered();};
                        const auto staggeredRow=[&](std::size_t rowIndex)->const modules::design::Layer&{return *staggeredRows()[rowIndex];};
                        const auto opacityAt=[&](std::size_t rowIndex,double sampleTime){return staggeredRow(rowIndex).presented(modules::design::Channel::opacity,sampleTime);};
                        const auto restsAt=[&](std::size_t rowIndex,double sampleTime){return !staggeredRow(rowIndex).animating(sampleTime)&&std::abs(opacityAt(rowIndex,sampleTime)-staggeredRow(rowIndex).value(modules::design::Channel::opacity))<1e-9;};
                        const auto entranceLabel=[&](const std::string&part){return subject+": "+part;};
                        dragCheck(notes->selected()==core::Module::fileShelf&&!staggeredRows().empty(),entranceLabel("the HUD opens into the Shelf, which staggers its rows").c_str());
                        t=run(t,.18);
                        const double beforeShowing=entranceOpened+.19;
                        dragCheck(hostTime(t)<beforeShowing&&staggeredRow(0).animating(beforeShowing)&&std::abs(opacityAt(0,beforeShowing))<1e-9,
                            entranceLabel("at the open + .19 s the first row is still at its start pose").c_str());
                        const std::size_t lastRow=std::min<std::size_t>(staggeredRows().size()-1,14);
                        const double lastRowSettles=entranceOpened+entranceDelay+modules::design::staggerDelay(int(lastRow))+modules::design::duration::entrance;
                        while(!openingEnded()&&hostTime(t)<entranceOpened+3)t=run(t+1./60,0);
                        const double openEnded=hostTime(t);
                        dragCheck(openingEnded()&&openEnded<lastRowSettles&&staggeredRow(lastRow).animating(openEnded),
                            entranceLabel("the open ends (at +"+std::to_string(openEnded-entranceOpened)+" s) with its last row still entering").c_str());
                        t=run(t,lastRowSettles-openEnded+1./60);
                        const double firstRowSettles=entranceOpened+entranceDelay+modules::design::staggerDelay(0)+modules::design::duration::entrance+1e-6,settledAt=hostTime(t);
                        dragCheck(settledAt>lastRowSettles&&restsAt(0,firstRowSettles)&&restsAt(lastRow,settledAt),
                            entranceLabel("the first row has settled at the open + .20 + .06 + .38 s, and the last one after it").c_str());
                        if(const double rest=entranceOpened+1.2-hostTime(t);rest>0)t=run(t,rest);
                    };
                    onShelf();
                    if(!args.shelfDataRoot.empty()){need(shelf->importFiles(syntheticShelfFiles(),hostTime(t)),"The drag probe's synthetic files are added to the Shelf");t=run(t,.8);}
                    const double scrolled=gridOffset();bool retracting{},hidden{},hoverCleared{},activeThroughRetract{},leftAtHide{};
                    // C10 (Mac SystemHUDView.swift:1037-1042): the drag-out starts from a
                    // press on a tile (one fully inside the grid's viewport, through the
                    // host's pointer route) that ends without a click. The retract's close
                    // keeps the canvas active, taking no input, until the hide, which
                    // deactivates it; the press's release once the Shelf is back (a drag
                    // cancelled with the button still down) activates nothing.
                    std::optional<core::Point> tileAt;
                    if(auto*c=shelf->canvas())for(const auto&area:c->page().scrollAreas())if(area->id()=="shelf.grid"){
                        const auto view=modules::design::convert({0,0,area->layer().bounds().width,area->layer().bounds().height},area->layer(),c->root());
                        for(const auto*control:c->page().controls()){
                            if(!control->id().starts_with("file:")||control->id().ends_with(modules::design::TileMoreButton::suffix))continue;
                            const auto r=control->rect(c->root());if(r.x<view.x||r.y<view.y||r.x+r.width>view.x+view.width||r.y+r.height>view.y+view.height)continue;
                            if(const auto client=shelf->core()->clientRect(r)){tileAt=core::Point{client->x+client->width/2,client->y+client->height/2};break;}}}
                    const auto selectedBefore=shelf->canvas()?shelf->canvas()->selectedIDs():std::set<std::string,std::less<>>{};
                    const bool cardBefore=shelf->canvas()&&shelf->canvas()->hasPropertiesCardForTesting();
                    // The press, then a move past the tile's 5 px: the tile asks for its
                    // drag-out (the action the host's message runs, taken here as the
                    // Shelf Open probe takes its own, so no OLE loop starts), and the
                    // stand-in loop below runs it.
                    {const bool held=tileAt&&onPointer({PointerKind::down,PointerButton::left,tileAt->x,tileAt->y})&&shelf->core()->capturesPointer();
                     if(held)(void)onPointer({PointerKind::move,PointerButton::none,tileAt->x+8,tileAt->y});
                     MSG posted{};(void)PeekMessageW(&posted,static_cast<HWND>(host.hwnd()),tools::ShelfService::actionMessage,tools::ShelfService::actionMessage,PM_REMOVE);
                     const auto action=shelf->takeAction();
                     dragCheck(held&&action&&action->kind==tools::ShelfServiceAction::Kind::drag&&!action->itemID.empty(),"The drag-out starts from a tile pressed inside the grid and moved past 5 px");}
                    const bool cancelled=shelfDragOut([&](DWORD&effect){
                        retracting=lifecycle.shelfDrag().phase()==P::retracting&&lifecycle.phase()==L::open&&!lifecycle.interactionEnabled()&&closing&&
                            session->phase()==V::closing&&shelf->preservesFocusOnLoss()&&lifecycle.shelfDragActive();
                        activeThroughRetract=shelf->canvas()&&shelf->canvas()->isActive()&&!shelf->core()->inputModule()&&!shelf->core()->capturesPointer();
                        // A hover plate kept through the retract (no concealment follows).
                        setClockHovered(true);
                        for(unsigned n=0;n<60&&lifecycle.shelfDrag().phase()==P::retracting;++n){t=run(t+1./60,0);
                            if(lifecycle.shelfDrag().phase()==P::retracting)activeThroughRetract=activeThroughRetract&&shelf->canvas()->isActive()&&!shelf->core()->capturesPointer();}
                        leftAtHide=lifecycle.shelfDrag().phase()==P::hidden&&shelf->canvas()&&!shelf->canvas()->isActive();
                        t=run(t,1.2);
                        hidden=lifecycle.shelfDrag().phase()==P::hidden&&lifecycle.phase()==L::open&&session->phase()==V::concealed&&unshown();
                        hoverCleared=!chromeContent.clockHovered;
                        // A re-render while the HUD is away (a store refresh) keeps the scroll too.
                        if(auto*c=shelf->canvas())c->rerender();
                        return cancel(effect);},t);
                    dragCheck(retracting,"A drag-out disables the HUD's input and plays its exit without closing it");
                    dragCheck(hidden,"The retracted HUD hides for the rest of the drag");
                    dragCheck(hoverCleared,"The retracted HUD's hide clears the highlights kept through the retract");
                    dragCheck(activeThroughRetract,"Through the retract the Shelf canvas stays active and drawn, taking no input, its press dropped (C10)");
                    dragCheck(leftAtHide,"The retracted HUD's hide deactivates the Shelf canvas (C10)");
                    dragCheck(!cancelled&&lifecycle.shelfDrag().phase()==P::restoring&&session->phase()==V::opening&&!closing&&shown()&&!shelf->preservesFocusOnLoss(),
                        "A cancelled drag shows the HUD again with its entrance");
                    openingEntrance([&]{return !lifecycle.shelfDragActive();},"The Shelf back after a cancelled drag");
                    dragCheck(!lifecycle.shelfDragActive()&&lifecycle.phase()==L::open&&lifecycle.interactionEnabled()&&session->phase()==V::visible&&
                        notes->selected()==core::Module::fileShelf&&shelf->core()&&shelf->core()->inputModule()==core::Module::fileShelf,"The restored Shelf takes input again");
                    if(!args.shelfDataRoot.empty())dragCheck(scrolled>0&&gridOffset()==scrolled,"The restored Shelf keeps its grid's scroll");
                    {(void)onPointer({PointerKind::up,PointerButton::left,tileAt->x,tileAt->y});t=run(t,.2);
                     const bool captures=shelf->core()->capturesPointer(),card=shelf->canvas()->hasPropertiesCardForTesting();const auto&selected=shelf->canvas()->selectedIDs();
                     dragCheck(!captures&&selected==selectedBefore&&card==cardBefore,("The release of the press the drag-out began from activates nothing once the Shelf is back (C10; captures "+
                         std::to_string(captures)+", selected "+std::to_string(selectedBefore.size())+" -> "+std::to_string(selected.size())+", card "+std::to_string(cardBefore)+" -> "+std::to_string(card)+")").c_str());}
                    // Delivered once hidden: closed without a second animation.
                    const bool delivered=shelfDragOut([&](DWORD&effect){t=run(t,1.2);return copy(effect);},t);
                    dragCheck(delivered&&lifecycle.phase()==L::closed&&session->phase()==V::concealed&&!closing&&unshown()&&!lifecycle.shelfDragActive()&&
                        lifecycle.lastModule()==core::Module::fileShelf,"A delivered copy closes the hidden HUD without a second animation");
                    t=run(t,.3);dragCheck(lifecycle.phase()==L::closed&&session->phase()==V::concealed,"The delivered drag's HUD stays closed");
                    // Delivered or cancelled during the exit: the exit finishes first.
                    onShelf();
                    const bool fast=shelfDragOut([&](DWORD&effect){t=run(t,.05);return copy(effect);},t);
                    dragCheck(fast&&lifecycle.phase()==L::open&&lifecycle.shelfDrag().phase()==P::retracting&&session->phase()==V::closing,"A fast delivery still finishes the exit");
                    t=run(t,1.2);dragCheck(lifecycle.phase()==L::closed&&session->phase()==V::concealed&&!lifecycle.shelfDragActive(),"Then the HUD closes without a second animation");
                    onShelf();
                    // C10: a drag cancelled before the hide (the restore ends the
                    // retract's close, which leaves the canvas) keeps the grid's scroll.
                    if(auto*c=shelf->canvas())for(const auto&area:c->page().scrollAreas())if(area->id()=="shelf.grid")area->setOffset(area->maximumOffset()*.5);
                    t=run(t,.1);const double fastScrolled=gridOffset();
                    (void)shelfDragOut([&](DWORD&effect){t=run(t,.05);return cancel(effect);},t);
                    dragCheck(lifecycle.shelfDrag().phase()==P::retracting&&session->phase()==V::closing,"A fast cancellation still finishes the exit");
                    t=run(t,2.4);dragCheck(lifecycle.phase()==L::open&&!lifecycle.shelfDragActive()&&session->phase()==V::visible&&lifecycle.interactionEnabled(),
                        "Then the HUD comes back with its entrance");
                    if(!args.shelfDataRoot.empty())dragCheck(fastScrolled>0&&gridOffset()==fastScrolled,"A drag cancelled during the exit keeps the grid's scroll (C10)");
                    // The summon hotkey during the drag waits for it, then closes the hidden HUD.
                    bool deferred{};
                    (void)shelfDragOut([&](DWORD&effect){t=run(t,1.2);trayAction(gpu::TrayAction::openOverlay,true,t);
                        deferred=lifecycle.closeAfterShelfDrag()&&lifecycle.phase()==L::open&&lifecycle.shelfDrag().phase()==P::hidden&&unshown();return cancel(effect);},t);
                    dragCheck(deferred,"A summon during the drag waits for it");
                    dragCheck(lifecycle.phase()==L::closed&&session->phase()==V::concealed&&unshown()&&!lifecycle.shelfDragActive(),
                        "A cancelled drag with a summon pending closes the hidden HUD instead of bringing it back");
                    // Sleep during the drag conceals at once; the drag's end completes the close.
                    onShelf();bool held{};
                    (void)shelfDragOut([&](DWORD&effect){t=run(t,.3);suspend(Suspension::system,t);
                        held=lifecycle.phase()==L::open&&lifecycle.forceCloseAfterShelfDrag()&&session->phase()==V::concealed&&unshown()&&!closing;
                        t=run(t,.5);held=held&&lifecycle.phase()==L::open&&session->phase()==V::concealed;resume(Suspension::system,t);return cancel(effect);},t);
                    dragCheck(held,"A forced close during the drag conceals the HUD at once and holds its presentation until the drag ends");
                    dragCheck(lifecycle.phase()==L::closed&&session->phase()==V::concealed&&!lifecycle.shelfDragActive()&&!lifecycle.forceCloseAfterShelfDrag(),
                        "The drag's end completes the forced close without restoring");
                    perform(lifecycle.reopen(),t);
                    openingEntrance([&]{return lifecycle.phase()==L::open&&!lifecycleOpening&&!transitionDeadline;},"The HUD reopening into the Shelf (finishOpening)");
                    perform(lifecycle.selectModule(core::Module::notes),t);t=run(t,.8);
                    dragCheck(lifecycle.phase()==L::open&&notes->selected()==core::Module::notes,"The HUD reopens normally after the drags");
                }
                // Repeated summon cycles retain no extra raster resources,
                // handles or threads once the first cycles have warmed caches.
                // The process's threads include the OS thread pool's workers
                // (most of them run WARP rasterisation): the system adds them
                // under CPU load, such as other suites running beside this one,
                // and retires them on its own idle timer, and they hold no handle
                // in this process. So both counts are read settled (the GPU has
                // finished every frame and the utility queues are idle) with the
                // idle pool workers left out. The settled read waits (bounded)
                // until every pool worker is back waiting for work, so one that
                // has just finished the last frame's WARP work is not caught on
                // its way back; a thread that has exited since the capture is not
                // counted. A pool worker still busy at the bound, and every
                // thread the application or a driver starts, counts.
                struct Census{DWORD handles{};unsigned threads{},idlePool{},busyPool{};std::vector<ThreadActivity>list;};
                const auto censusNow=[&]{
                    Census c;need(GetProcessHandleCount(GetCurrentProcess(),&c.handles)!=FALSE,"Read own handle count");
                    c.list=captureThreadActivity();need(!c.list.empty(),"Read own threads");
                    for(const auto&thread:c.list){if(thread.exited)continue;if(idlePoolWorker(thread))++c.idlePool;else{++c.threads;if(thread.poolWorker)++c.busyPool;}}
                    return c;};
                const auto census=[&](bool settled){
                    if(!settled)return censusNow();
                    (void)renderer.waitForGpuIdle();if(utility){utility->waitIdle();if(longWork)longWork->waitIdle();}
                    // How long the pool workers get to go back to waiting for work.
                    constexpr auto poolSettleBound=std::chrono::seconds(2);
                    const auto until=std::chrono::steady_clock::now()+poolSettleBound;
                    auto c=censusNow();
                    while(c.busyPool&&std::chrono::steady_clock::now()<until){Sleep(2);c=censusNow();}
                    return c;};
                const auto cycle=[&]{perform(lifecycle.toggle(),t);t=run(t,1.2);perform(lifecycle.toggle(),t);t=run(t,1.2);};
                for(unsigned n=0;n<3;++n)cycle();
                const auto warmRaster=rasterizer.stats();const auto warm=census(true);const auto warmTypes=captureHandleTypes();
                // The kernel's thread state is read right: settled, the pool workers
                // this process has are seen waiting for work.
                lifecycleCheck(warm.busyPool==0||warm.idlePool>0,"The settled census sees the OS pool workers waiting for work");
                // Each cycle's counts as they stand (not settled), for the failure message.
                std::string perCycle;
                for(unsigned n=0;n<20;++n){cycle();const auto c=census(false);perCycle+=" "+std::to_string(c.handles)+"/"+std::to_string(c.threads)+"+"+std::to_string(c.idlePool);}
                lifecycleCheck(lifecycle.phase()==core::SystemOverlayPhase::open&&rasterizer.stats().entries==warmRaster.entries&&rasterizer.stats().resourceBytes==warmRaster.resourceBytes,"Twenty summon cycles retain the warmed raster cache exactly");
                {const auto after=census(true);
                 std::string detail;
                 if(after.handles>warm.handles+8||after.threads>warm.threads+2){
                     // What grew: handle types and the threads that were not there warm.
                     std::map<std::string,long long>types;for(const auto&[name,n]:warmTypes)types[name]-=n;for(const auto&[name,n]:captureHandleTypes())types[name]+=n;
                     detail=" (handles "+std::to_string(warm.handles)+" -> "+std::to_string(after.handles)+", threads "+std::to_string(warm.threads)+" -> "+std::to_string(after.threads)+
                         " with idle pool workers "+std::to_string(warm.idlePool)+" -> "+std::to_string(after.idlePool)+", busy at the settle bound "+std::to_string(warm.busyPool)+" -> "+std::to_string(after.busyPool)+"; handles/threads+idle per cycle:"+perCycle+"; handle types:";
                     for(const auto&[name,n]:types)if(n)detail+=" "+name+(n>0?" +":" ")+std::to_string(n);
                     detail+="; new threads:";
                     for(const auto&thread:after.list)if(!thread.exited&&!idlePoolWorker(thread)&&std::none_of(warm.list.begin(),warm.list.end(),[&](const ThreadActivity&w){return w.id==thread.id;}))
                         detail+=" "+thread.module+"+"+std::to_string(thread.offset)+(thread.description.empty()?"":" '"+thread.description+"'")+" state "+std::to_string(thread.state)+"/"+std::to_string(thread.waitReason);
                     detail+=")";}
                 lifecycleCheck(after.handles<=warm.handles+8&&after.threads<=warm.threads+2,("Twenty summon cycles leak no handles or threads"+detail).c_str());}
                if(args.sessionEndCoverage){
                    // WM_QUERYENDSESSION drains dirty writes and keeps running;
                    // WM_ENDSESSION conceals without animation, drains and stops.
                    auto changed=settingsUI->controller().committed();changed.set("clockFormat","twelveHour");settingsSaves->save(changed);
                    lifecycleCheck(settingsSaves->status().dirty,"A preference change is pending before the session ends");
                    const auto window=static_cast<HWND>(host.hwnd());
                    lifecycleCheck(SendMessageW(window,WM_QUERYENDSESSION,0,ENDSESSION_LOGOFF)==TRUE&&!stopping&&lifecycle.phase()==core::SystemOverlayPhase::open,"Query allows the session end and keeps the HUD");
                    lifecycleCheck(!settingsSaves->status().dirty&&ehud::data::SettingsStore(args.dataRoot).value().string("clockFormat")=="twelveHour","Query drains the pending preference to disk");
                    (void)SendMessageW(window,WM_ENDSESSION,TRUE,ENDSESSION_LOGOFF);
                    lifecycleCheck(stopping&&sessionEnded&&lifecycle.phase()==core::SystemOverlayPhase::closed&&session->phase()==core::VisibilityPhase::concealed&&!host.stats().visible,"Session end conceals without animation and stops");
                    lifecycleCheck(SendMessageW(window,WM_QUERYENDSESSION,0,0)==TRUE,"Repeated session notifications stay harmless");
                }else{
                const auto quit=*quitButtons.begin();
                const auto press=[&](double at){const auto activation=session->activate(quit,at);need(activation.has_value()&&activation->action==quitAction,"QuitBtn is a clipped, cooled-down source button");activate(*activation);};
                auto&overlay=designOverlay->context().overlay();
                // A pill's centre in logical client points: box px through the
                // overlay's placement (DesktopChromeLayout::boxWorld of the centre plane).
                const auto pill=[&](std::string_view id)->core::Point{
                    for(const auto*control:overlay.router().controls())if(control->id()==id){
                        const auto r=control->rect(overlay.layer());
                        const auto camera=gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale);
                        const auto plane=core::Projection::viewport(camera*source::designBoxWorld(*chromePlan->projection().center),metrics.pixelWidth,metrics.pixelHeight);
                        const auto q=plane.project({r.x+r.width*.5,r.y+r.height*.5});need(q.has_value(),"The pill projects through the tilted centre plane");
                        return {q->x/metrics.scale,q->y/metrics.scale};}
                    throw std::runtime_error("The confirm bar shows no such pill");};
                press(t+.1);t=run(t+.1,.4);
                {const auto&request=overlay.confirmState().request();
                 const auto state="QuitBtn asks on the shared confirm bar with the Mac's red quit request (prompt="+std::to_string(quitPromptOpen)+" captures="+std::to_string(overlay.capturesInput())+
                     " phase="+std::to_string(int(lifecycle.phase()))+" switching="+std::to_string(notes->modulePresentation().transitioning)+" quit="+std::to_string(quitRequested)+
                     " language="+std::string(core::languageSetting(designOverlay->context().env().language))+" id="+(request?request->id:std::string("none"))+" title="+(request?request->title:std::string())+")";
                 // The Mac pairs in the run's language (the coverage record's).
                 const auto language=designOverlay->context().env().language;
                 lifecycleCheck(quitPromptOpen&&overlay.capturesInput()&&request&&request->id=="quit"&&request->danger&&request->icon==modules::design::Icon::power&&
                     request->title==core::localized("Quit EndfieldHUD?","退出 EndfieldHUD？",language)&&
                     request->message==core::localized("Notes, shelf files and settings are saved","便笺、暂存文件与设置均已保存",language)&&
                     request->confirmTitle==core::localized("Quit","退出",language)&&request->cancelTitle.empty(),
                     state.c_str());}
                lifecycleCheck(registry.covers({metrics.width*.5,metrics.height*.5})&&registry.covers({1,1}),"The bar covers every underlying control");
                lifecycleCheck(designOverlay->contentFilter(t,0,1).has_value(),"The bar dims the module content");
                key(VK_ESCAPE);t=run(t,.4);lifecycleCheck(!overlay.capturesInput()&&!quitPromptOpen&&lifecycle.phase()==core::SystemOverlayPhase::open&&!quitRequested,"Escape cancels and keeps the HUD open");
                lifecycleCheck(!designOverlay->contentFilter(t,0,1).has_value(),"The dim eases out with the bar");
                press(t+1.1);t=run(t+1.1,.4);
                // The bar captures everything: a press outside the circle stays with it.
                (void)onPointer({PointerKind::down,PointerButton::left,2,metrics.height*.5});(void)onPointer({PointerKind::up,PointerButton::left,2,metrics.height*.5});t=run(t,.2);
                need(overlay.capturesInput()&&lifecycle.phase()==core::SystemOverlayPhase::open&&!closing,"A press outside the circle while the quit bar is up stays with the bar");++hostChecks;
                const auto click=[&](core::Point p){need(onPointer({PointerKind::down,PointerButton::left,p.x,p.y}),"The bar consumes the press");need(onPointer({PointerKind::up,PointerButton::left,p.x,p.y}),"The bar consumes the release");};
                click(pill("quit:cancel"));t=run(t,.4);lifecycleCheck(!overlay.capturesInput()&&!quitPromptOpen&&!quitRequested,"Projected Cancel dismisses the bar");
                press(t+1.1);t=run(t+1.1,.4);
                key(VK_RETURN);key(VK_ESCAPE);
                lifecycleCheck(!quitRequested&&lifecycle.phase()==core::SystemOverlayPhase::open&&overlay.capturesInput(),"Return answers Quit; the quit waits for the bar's 120 ms press and a second answer is swallowed");
                t=run(t,.1);lifecycleCheck(!quitRequested,"Nothing quits before 120 ms");
                t=run(t,.1);
                lifecycleCheck(quitRequested&&lifecycle.terminating()&&lifecycle.phase()==core::SystemOverlayPhase::closing&&closing,"Confirmed quit plays the closing animation");
                lifecycleCheck(lifecycle.toggle().empty()&&lifecycle.reopen().empty(),"Quitting ignores summons");
                t=run(t,1.5);
                {const auto state="The ordered drain runs after concealment, then the owner stops (stopping="+std::to_string(stopping)+" phase="+std::to_string(int(lifecycle.phase()))+
                    " bar="+std::to_string(overlay.capturesInput())+" quit="+std::to_string(quitRequested)+")";
                 lifecycleCheck(stopping&&lifecycle.phase()==core::SystemOverlayPhase::closed&&!overlay.capturesInput(),state.c_str());}
                }
            }
        }
        need(!IsWindowVisible(static_cast<HWND>(host.hwnd())),"Hidden benchmark window became visible");need(host.stats().frames==0&&!host.stats().timerArmed,"Hidden benchmark scheduled native frame work");
        Json::Array unsupported,substitutions;for(const auto&v:layers.report().unsupported)unsupported.push_back(Json::Object{{"node",v.node},{"feature",v.feature}});for(const auto&v:layers.report().fontSubstitutions)substitutions.push_back(Json::Object{{"node",v.node},{"requested",v.requestedFamily},{"selected",v.selectedFamily}});
        Json report=Json::Object{{"scope","Synthetic source-shell CPU preparation and GPU submission, not GPU duration/FPS or whole-app usage"},{"visible",false},{"desktopCaptured",false},{"userDataRead",false},{"driver",args.warp?"WARP":"hardware"},{"runtimeInput",args.runtimeInput},{"benchmarkEpoch",args.benchmarkEpoch},{"pixelWidth",std::int64_t(metrics.pixelWidth)},{"pixelHeight",std::int64_t(metrics.pixelHeight)},{"logicalWidth",metrics.width},{"logicalHeight",metrics.height},{"scale",metrics.scale},{"coverageOpeningSamples",int(coverageOpening)},{"coverageHoveredPressedHitPoints",int(coverageButtons)},{"coverageResults",coverageResults},{"moduleResults",moduleResults},{"preparationMilliseconds",preparedMS},{"device",Json::Object{{"name",deviceInfo.name},{"vendorID",std::int64_t(deviceInfo.vendorID)},{"deviceID",std::int64_t(deviceInfo.deviceID)},{"dedicatedVideoCapacityBytes",std::int64_t(deviceInfo.dedicatedVideoBytes)},{"sharedSystemCapacityBytes",std::int64_t(deviceInfo.sharedSystemBytes)}}},{"processMemoryScope","This test process including typed source models, D3D driver and benchmark report data; temporary source/setup JSON and any development Package released before sampling"},{"startupStages",startup.rows()},{"samples",rows},{"ownedTargetSnapshots",images},{"snapshotDirectory",args.snapshots.empty()?std::string{}:utf8(args.snapshots)},{"scrollBefore",scrollBefore},{"scrollAfter",scrollAfter},{"scrollDirection",1},{"nativeCanvasFade","Original .20/.24 opening with (.20,.72,.22,1); the close plays it reversed on the ease-in, ending with the source exit clip (HUDMotion.closingFade); source clip completion owns concealment"},{"chromeIncluded",bool(chrome)},{"customCursorLoaded",cursor.handle()!=nullptr},{"unsupportedNativeLayers",unsupported},{"fontSubstitutions",substitutions},{"nativeContentVariants",std::int64_t(contentCatalog->variantCount())},{"nativeContentUpdates",std::int64_t(nativeContent?nativeContent->stats().updates:nativeAppearance->stats().updates)},{"nativeContentSurfaceUpdates",std::int64_t(nativeContent?nativeContent->stats().surfaceUpdates:nativeAppearance->stats().surfaceUpdates)},{"nativeTimerArmed",host.stats().timerArmed},{"nativeFrameCallbacks",std::int64_t(host.stats().frames)},
            {"systemBackdropIncluded",false},{"productionLifecycleChecks",int(lifecycleChecks)},{"hostIntegrationChecks",int(hostChecks)},{"displayAdaptation",displayAdaptation},{"scrollArrow",scrollArrow},
            {"idCardConnected",bool(idCard)},{"idCardApplies",idCard?std::int64_t(idCard->stats().applies):std::int64_t{0}},{"idCardSettingsChanges",idCard?std::int64_t(idCard->stats().settingsChanges):std::int64_t{0}},
            {"settingsLinkRequests",std::int64_t(linkRequests)},{"archiveIncluded",bool(archive)},{"storageIncluded",bool(storage)},{"activityIncluded",bool(activity)},{"readerIncluded",bool(reader)},{"calendarIncluded",bool(calendar)},{"calendarUsesSyntheticNotifications",bool(calendarFixture)},{"mapIncluded",bool(operation)},{"oemIncluded",bool(oem)},{"minigameIncluded",bool(game)},{"storageUsesSyntheticProviders",bool(storageFixture)},{"storageCapacityReads",storageFixture?int(storageFixture->capacityReads.load()):0},{"storageDetailScans",storageFixture?int(storageFixture->detailScans.load()):0},{"storageSettingsRequests",storageFixture?int(storageFixture->settingsRequests):0},{"appSharedMediaProvider",bool(mediaBroker)},{"limitations",Json::Array{args.moduleCoverage?"Module owners use synthetic data and hidden generated input; real clipboard/audio providers and desktop backdrop are excluded":"No module bodies, providers, persistence, user input or screen capture; hidden offscreen benchmark excludes the system backdrop","Visible preview uses the native system backdrop with original source fade/default opacity; exact blur/radial appearance is unverified","Fixed synthetic clock strings; original canvas fade does not extend source clip completion","Native caption/icon variants are limited to exact exported action-slot pairs; missing variants reject instead of fabricating artwork","CPU timings include submission/driver stalls; no GPU completion timestamp or frame-rate claim","Forced stable-idle draws are benchmark samples; the actual host schedules no ambient-off idle frames"}}};
        Json::Array areas;
        for(const auto&area:externalModules){const auto&counts=areaCounts[area.name];Json::Array presents;
            for(unsigned n=0;n<core::moduleCount;++n)if(area.owner->presents(static_cast<core::Module>(n)))presents.push_back(std::string(core::moduleIdentifier(static_cast<core::Module>(n))));
            areas.push_back(Json::Object{{"area",area.name},{"constructed",true},{"enabled",registry.enabled(*area.owner)},{"presents",std::move(presents)},{"coverageSteps",std::int64_t(counts.steps)},{"coverageChecks",std::int64_t(counts.checks)}});}
        for(const auto&name:absentModules)areas.push_back(Json::Object{{"area",name},{"constructed",false}});
        if(!contrastReport.isNull())report["moduleContrast"]=std::move(contrastReport);report["recordingToggle"]=std::move(recordingToggle);report["pageVisibility"]=std::move(pageVisibility);report["actionTiming"]=std::move(actionTiming);report["areaCoverage"]=std::move(areas);report["areaModuleResults"]=std::move(areaModuleResults);report["areaPresentedModules"]=std::move(areaPresentedModules);
        if(args.moduleCoverage)for(const auto&area:externalModules)need(areaCounts[area.name].steps>=3,"Every module area received its hidden coverage steps");
        ehud::data::detail::replaceFile(args.report,std::nullopt,report.encode(),8*1024*1024);std::cout<<"Wrote hidden source-shell benchmark report\n";
        // Teardown check: Projection's centre page (otherwise built only with
        // the visible workspace, which stays off here) is one more design owner
        // on the shared Context; cleanup's guard requires it dropped before it.
        if(args.moduleCoverage&&designOverlay&&!projectionModuleOwner&&!cleaned){constructProjection();need(bool(projectionModuleOwner)&&!designOverlay->context().canvases().empty(),"The teardown check's Projection page is on the shared Context");}
    shutdownVisible();
    return 0;
}
int Application::runHiddenVerification(){return impl_->runHiddenVerification();}
bool Application::hardwareGpuSkipped() const noexcept{return impl_->hardwareGpuSkipped;}
} // namespace endfield::app
