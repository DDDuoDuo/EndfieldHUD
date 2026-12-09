#pragma once
// EndfieldHUD application owner: the single lifecycle/state owner of the
// Windows HUD (Mac AppDelegate + OverlayController). It owns COM/OLE, the UI
// DispatcherQueue, OverlayHost, Renderer, desktop backdrop, the source watch
// session and chrome, the shared UtilityExecutor, settings/event-log saves,
// tray and hotkey, the shared media broker and every module owner, registered
// through ModuleRegistry (app/module_owner.hpp).
//
// EndfieldHUD.exe constructs it in production mode with the versioned data
// root and packaged resources. watch_session_preview constructs the SAME owner
// in its development modes with explicit synthetic inputs, so hidden coverage
// exercises production code.
#include "app/application_host.hpp"
#include "app/module_owner.hpp"
#include "core/system_overlay_state.hpp"
#include "modules/event_log.hpp"
#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace endfield::native { class LayerRasterizer; }
namespace endfield::app {
class UtilityExecutor;
// Everything a module owner may borrow from the single Application owner.
// Valid for the owner's whole registration; all access on the UI thread.
// Area contract: app/module_owner.hpp ("Adding a module area").
struct ApplicationModuleContext {
    native::LayerRasterizer& rasterizer;
    void* window{};              // the HUD HWND (routes WM_APP notifications)
    UtilityExecutor* utility{};  // shared bounded file/work executor (never null for factories)
    std::filesystem::path dataRoot; // explicit appRoot (Mac relative layout below it); a NEW temporary root outside production
    void* textManager{};         // Notes' activated ITfThreadMgr* (borrow only)
    std::uint32_t textClient{};  // its TfClientId
    ClientMetrics metrics;       // current client metrics (resize() follows)
    std::function<double()> clock;                                       // shared monotonic clock (hidden coverage: the synthetic coverage clock)
    std::function<void()> invalidate;                                    // request one coalesced frame
    std::function<void(modules::EventKind, modules::EventMetadata)> recordEvent; // Event Log (no-op without it)
    // Verified root of a packaged resource the area declared with
    // ehud_app_resource() (cmake/modules/app.cmake); empty when it is missing
    // or damaged (the owner then stays absent). Hidden coverage resolves the
    // build's staged package when the harness is given --package; development
    // previews resolve nothing.
    std::function<std::filesystem::path(std::string_view id)> resource;
    // --- Area registration (app/module_owner.hpp) -------------------------------
    std::string_view name;          // registered area name (stable, camelCase)
    ApplicationAreaMode mode{};     // production, development preview or hidden coverage
    ApplicationHost* host{};        // shared services and host actions (never null)
    // Hidden coverage only: a NEW empty directory owned by this area for
    // synthetic fixture inputs (inside the temporary data root); empty otherwise.
    std::filesystem::path coverageRoot;
    // Hidden coverage only: an absolute fixture declared with
    // EHUD_APP_AREA_FIXTURES "<id>|<path>"; empty for unknown ids and outside coverage.
    std::function<std::filesystem::path(std::string_view id)> fixture;
};
// A module area provides a factory; the Application registers the result
// after its built-in owners. Returning null leaves the module absent.
using ApplicationModuleFactory = std::function<std::unique_ptr<ModuleOwner>(const ApplicationModuleContext&)>;

// How long a closed HUD keeps its graphics device, swap chain and
// composition target before releasing them (Renderer::suspendDevice; an idle
// NVIDIA device keeps a driver thread waking the process about 70 times a
// second, 0-2 once released). Ten minutes: every reopening within them is
// as fast as before, and only the first opening after a long absence creates
// the device again (D3D11CreateDevice 110-230 ms on the laptop, started on a
// worker as soon as the opening is asked for). Hidden traces and tests may
// shorten it (ApplicationOptions::closedGraphicsGrace), and so may the
// section 9 gate in an isolated --data-root run (ENDFIELDHUD_CLOSED_GRAPHICS_
// GRACE, app/main.cpp); production keeps it.
inline constexpr double closedGraphicsGraceSeconds = 600;

enum class ApplicationMode {
    production,     // EndfieldHUD.exe: real providers, tray, lifecycle, persistent root
    visiblePreview, // development: explicit visible launch with synthetic inputs
    hiddenBenchmark // development: hidden offscreen benchmark/coverage, never shown
};

struct ApplicationOptions {
    ApplicationMode mode{ApplicationMode::production};
    // Source shell: runtime input (or development packet), compiled material
    // catalog and its SHA-256 pin, shader, optional chrome/cursor/backdrop timing.
    std::filesystem::path packet, cache, shader, chrome, cursor, watchBlur;
    std::string cachePin;
    bool runtimeInput{}, warp{};
    // Module asset roots (empty: module not installed).
    std::filesystem::path notesFormatAssets,
        residentIcons, settingsAssets,
        mapGeography, mapPlayerAssets, orbipomAssets;
    // Data: every store's explicit appRoot. Shelf may use a separate root.
    std::filesystem::path dataRoot, shelfDataRoot;
    // Optional modules and providers.
    bool reader{}, calendar{}, projection{};
    bool nativeClipboard{}, nativeActivity{};            // OS readers (visible only)
    bool clipboardFixture{}, volumeFixture{}, eventLogFixture{}, workModeFixture{}, batteryFixture{}, storageFixture{}, activityFixture{}; // synthetic previews
    bool nativeVolume{}, nativeBattery{}, nativeEventLog{}, nativeStorage{}; // production providers
    bool fileShelf{}; // the File Shelf on shelfDataRoot (production: the module set; previews: --shelf-data)
    bool archive{};   // Archive on dataRoot (production: the module set; previews: --archive)
    // Hidden verification only.
    bool moduleCoverage{}, coverage{}, readerScrollTrace{}, sessionEndCoverage{};
    // A suite measured on a hardware GPU: on a software adapter (no GPU
    // driver, as on a hosted CI runner) it prints why and skips itself.
    bool hardwareGpuOnly{};
    std::filesystem::path report, snapshots, liveDiagnostics;
    std::uint32_t benchmarkWidth{1280}, benchmarkHeight{800};
    double benchmarkEpoch{};
    // Production lifecycle.
    core::SystemOverlayStartup startup;
    bool persistLaunchMarker{true};
    bool isolateModuleFailures{};
    std::wstring windowTitle;
    // EndfieldHUD.exe --data-root (section 9 gate): no startup entry, no
    // shared notification identity (the calendarReminders area stays absent).
    bool isolatedDataRoot{};
    // Production: after the launch effects, open the HUD on this module (a
    // fresh run after GPU device loss restores the module that was open).
    std::optional<core::Module> reopenModule;
    // A fresh run after GPU device loss is no start of EndfieldHUD: System >
    // Open the HUD at launch and the update relaunch mark leave it alone.
    bool deviceRecovery{};
    // Additional module owners (Now Playing, Media Assembly, Profile, Account,
    // App shortcuts, ...), constructed in order after the built-in modules.
    // Hosts append app/application_areas.hpp's registered areas here.
    std::vector<std::pair<std::string, ApplicationModuleFactory>> modules;
    // The verified resource package (ApplicationModuleContext::resource):
    // production, and hidden coverage given the staged package.
    std::function<std::filesystem::path(std::string_view id)> resources;
    // Hidden coverage: declared area fixtures (ApplicationModuleContext::fixture).
    std::function<std::filesystem::path(std::string_view id)> fixtures;
    // Opt-in startup timing trace (numbers only, never content): construction
    // stages, launch -> first frame and the frame pacing of the first and
    // second openings, written as JSON to this new file. Production enables
    // it with ENDFIELDHUD_STARTUP_TRACE=1 (Diagnostics/startup-trace.json in
    // the data root); watch_session_preview --startup-trace runs the same
    // owner hidden on the synthetic clock instead of the module coverage.
    std::filesystem::path startupTrace;
    // Hidden trace comparison only: skip the launch prewarm before the first opening.
    bool startupTraceWithoutPrewarm{};
    // Hidden scheduling trace (watch_session_preview --contention-trace): the
    // opened HUD paced at 60 Hz on the hardware GPU, alternately at normal
    // priority and with PresentationPriority raised, reporting the wake
    // lateness, CPU frame time and GPU completion per frame (numbers only).
    // Run it while a load (tools/application_contention_stress) is active.
    std::filesystem::path contentionTrace;
    // Opt-in memory trace (numbers, owner names and system module file names
    // only; app/process_diagnostics.hpp): process private bytes and working
    // set, heaps, address space, per-adapter GPU usage, the shared raster
    // cache and renderer resources by owner, owner-reported residency and
    // every thread by start address. Production enables it with
    // ENDFIELDHUD_MEMORY_TRACE=1 (Diagnostics/memory-trace.json in the data
    // root: after construction, at launch idle, after the first openings and
    // closings); watch_session_preview --memory-trace runs the same owner
    // hidden through launch, a cold opening, a visit of every module, closing
    // and ten more open/close cycles instead of the module coverage.
    std::filesystem::path memoryTrace;
    // Opt-in per-frame timing trace (ENDFIELDHUD_FRAME_TRACE=1 ->
    // Diagnostics/frame-trace.json at quit; numbers and module names only):
    // records every shown frame's total and LiveProbe stage durations grouped
    // by activity (p50, p95, p99, max) plus the 50 slowest frames. Empty: off.
    std::filesystem::path frameTrace;
    // A disabled module owner's record (app/module_failure_log.hpp): one per
    // owner and run, appended to this bounded file (16 KiB, oldest records
    // dropped) on the failure path. Production always sets it
    // (Diagnostics/module-failures.txt in the data root); empty: none.
    std::filesystem::path moduleFailureLog;
    // Hidden idle trace (watch_session_preview --idle-trace): the same owner
    // on the REAL clock through the production frame scheduling (OverlayHost
    // presents the never-shown window for scheduling; offscreen hardware
    // renderer, no swap chain or compositor), measured in the section 9 idle
    // states - closed after launch, open idle with ambient animation on and
    // off, closed after a close - for idleTraceSeconds each: the process's
    // wake-ups and CPU per thread, the frames, their cadence and their CPU
    // per stage and owner, and what demanded them. Numbers and owner/module
    // names only. Finite motion is paced at idleTraceRefreshRate (the
    // laptop's 165 Hz display), which the hidden session lacks.
    std::filesystem::path idleTrace;
    double idleTraceSeconds{30}, idleTraceRefreshRate{165};
    // Hidden animation trace (watch_session_preview --animation-trace): the
    // same owner and scheduling as the idle trace, recording every frame of
    // the openings and closings (first, warm, after the graphics release and,
    // with animationTraceModules, on each design module). Numbers and owner/
    // module names only.
    std::filesystem::path animationTrace;
    bool animationTraceModules{};
    // Its window's DPI (OverlayOptions::testDpi; 0: the session's), changed
    // once while the HUD is closed before its last openings.
    unsigned animationTraceDpi{};
    // 1 or 2 (with Reduce Motion): the HUD opens at launch before any prewarm.
    unsigned animationTraceLaunchOpen{};
    // How long the idle trace keeps the HUD closed before each closed window
    // and before its first opening (unset: just past the grace, so they
    // measure the released device; shorter: a closed HUD that still keeps it).
    std::optional<double> idleTraceClosedSeconds;
    // How the idle trace ends: 0 the tray's Quit under Reduce Motion, 1 the
    // Quit button answered on the confirm bar under Reduce Motion, 2 a lock
    // during an accepted Quit's close.
    unsigned idleTraceQuit{};
    // closedGraphicsGraceSeconds, shortened only by hidden traces, tests and
    // the section 9 gate's isolated --data-root runs (isolatedDataRoot).
    double closedGraphicsGrace{closedGraphicsGraceSeconds};
};

// A visible Application throws this when Windows has no host backdrop
// (DWMWA_USE_HOSTBACKDROPBRUSH, provided from Windows 11 build 22000), which
// the HUD's blurred background needs; EndfieldHUD.exe then reports that
// Windows 11 is required. `result` is DwmSetWindowAttribute's HRESULT.
class SystemBackdropUnavailable final : public std::runtime_error {
public:
    explicit SystemBackdropUnavailable(std::int32_t result)
        : std::runtime_error("The Windows host backdrop (DWMWA_USE_HOSTBACKDROPBRUSH) is unavailable"), result_(result) {}
    std::int32_t result() const noexcept { return result_; }
private:
    std::int32_t result_{};
};

class Application final {
public:
    explicit Application(ApplicationOptions);
    ~Application();
    Application(const Application&) = delete;
    Application& operator=(const Application&) = delete;
    // Visible/production: run the event loop until quit; returns the exit code.
    int run();
    // Hidden benchmark/coverage (watch_session_preview only; compiled in the
    // separate hud_application_verification library).
    int runHiddenVerification();
    // After runHiddenVerification(): the suite skipped itself on a software
    // adapter (ApplicationOptions::hardwareGpuOnly) and ran no coverage.
    bool hardwareGpuSkipped() const noexcept;
    // Second-launch activation forwarded by the single-instance guard.
    void activate(std::span<const std::string> arguments);
    // After run() returned: set when a lost GPU device ended the run; the
    // module to reopen (the HUD's module when it was open, else none).
    std::optional<std::optional<core::Module>> takeDeviceRecovery();
    void* window() const noexcept;
    struct Impl;
private:
    std::unique_ptr<Impl> impl_;
};
} // namespace endfield::app
