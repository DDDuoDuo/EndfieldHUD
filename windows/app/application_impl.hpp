#pragma once
// Private state of the Application owner, shared by application.cpp and the
// separately linked hidden verification harness. Member order is destruction
// order (reverse): composition consumers, module owners, providers and the
// HWND are torn down by cleanup() before the immutable source inputs and COM.
#include "app/application.hpp"
#include "app/application_host.hpp"
#include "app/application_modules.hpp"
#include "app/module_owner.hpp"
#include "app/overlay_host.hpp"
#include "app/event_log_save_queue.hpp"
#include "app/settings_save_queue.hpp"
#include "app/latest_file_save.hpp"
#include "app/archive_service.hpp"
#include "app/source_watch_session.hpp"
#include "app/rim_cues.hpp"
#include "native/rim_devices.hpp"
#include "app/projection_handoff.hpp"
#include "app/application_login_item.hpp"
#include "app/frame_trace.hpp"
#include "app/utility_executor.hpp"
#include "app/hud_automation.hpp"
#include "app/hud_button_automation.hpp"
#include "app/hud_elements_editor.hpp"
#include "core/hud_overlay_geometry.hpp"
#include "app/presentation_priority.hpp"
#include "app/summon_hotkey.hpp"
// Host-side contracts of module areas (headers only; no area library link).
#include "app/areas/app_shortcut_navigation.hpp"
#include "app/areas/power_module.hpp"
#include "app/areas/update_service.hpp"
#include "native/id_card_presenter.hpp"
#include "native/host_plate_cut.hpp"
#include "native/profile_pickers.hpp"
#include "modules/display_center_logo.hpp"
#include "modules/display_pointer.hpp"
#include "native/event_log_time.hpp"
#include "modules/reader_localization.hpp"
#include "core/system_overlay_state.hpp"
#include "modules/charge_badge.hpp"
#include "core/application_event_recorder.hpp"
#include "modules/hud_clock.hpp"
#include "native/event_log_owner.hpp"
#include "tools/notes_preview.hpp"
#include "tools/hud_design_overlay_owner.hpp"
#include "tools/hud_design_owner.hpp"
#include "native/notes_clipboard.hpp"
#include "tools/archive_options.hpp"
#include "tools/archive_owner.hpp"
#include "tools/notes_centre_owner.hpp"
#include "native/archive_text_rules.hpp"
#include "tools/settings_preview.hpp"
#include "native/watch_appearance.hpp"
#include "core/source_color.hpp"
#include "tools/shelf_owner.hpp"
#include "modules/clipboard_canvas.hpp"
#include "modules/event_log_canvas.hpp"
#include "modules/volume_canvas.hpp"
#include "native/volume_icon_provider.hpp"
#include "modules/battery_canvas.hpp"
#include "modules/boot_log.hpp"
#include "modules/power_policy.hpp"
#include "native/power_service.hpp"
#include "tools/storage_owner.hpp"
#include "tools/activity_owner.hpp"
#include "tools/reader_canvas_owner.hpp"
#include "modules/projection_canvas.hpp"
#include "modules/notes_format_bar.hpp"
#include "modules/calendar_canvas.hpp"
#include "modules/work_mode_canvas.hpp"
#include "native/calendar_civil.hpp"
#include "native/calendar_notifications.hpp"
#include "modules/operation_canvas.hpp"
#include "modules/oem_canvas.hpp"
#include "native/layer_image_source.hpp"
#include "core/map_source_cutout.hpp"
#include "modules/orbipom_canvas.hpp"
#include "modules/orbipom_runtime.hpp"
#include "tools/projection_workspace.hpp"
#include "native/reader_owner.hpp"
#include "native/activity_provider.hpp"
#include "native/activity_catalog.hpp"
#include "native/activity_disk.hpp"
#include "native/clipboard_provider.hpp"
#include "native/shelf_file_picker.hpp"
#include "native/volume_provider.hpp"
#include "native/audio_runtime.hpp"
#include "native/watch_presentation.hpp"
#include "native/chrome_presentation.hpp"
#include "native/watch_content.hpp"
#include "native/source_cursor.hpp"
#include "native/tray_controller.hpp"
#include "native/application_icon.hpp"
#include "native/display_service.hpp"
#include "native/desktop_backdrop.hpp"
#include "native/text_input_diagnostics.hpp"
#include "core/shell_packet.hpp"
#include "core/watch_runtime_input.hpp"
#include "core/data/file_io.hpp"
#include "core/data/data_store.hpp"
#include <array>
#include <atomic>
#include <chrono>
#include <deque>
#include <functional>
#include <future>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <typeinfo>
#include <string>
#include <vector>
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.System.h>

namespace endfield::app {
namespace fs = std::filesystem;
namespace core = endfield::core;
namespace source = core::source;
namespace gpu = endfield::native;
namespace packet = core::packet;
using ehud::data::Json;

void need(bool value, const char* message);
std::string utf8(const fs::path&);
fs::path utf8Path(std::string_view); // UTF-8 text -> path (replaces the deprecated u8path)
std::string narrow(std::wstring_view);
core::Language settingsLanguage(const ehud::data::Settings&);
// Swift String.prefix(n) for the HUD elements text (OverlayLayout::cleanText):
// grapheme clusters through ICU, as the profile owner cuts its text.
extern const ehud::data::CharacterPrefix graphemes;
double now();
std::string ownedReaderPDF();
using Clock = std::chrono::steady_clock;
double milliseconds(Clock::time_point start);

struct ApplicationCOM {
    ApplicationCOM();
    ~ApplicationCOM();
    ApplicationCOM(const ApplicationCOM&) = delete;
    ApplicationCOM& operator=(const ApplicationCOM&) = delete;
};
// Development preview only: record graphics-fault module offsets, never
// document memory or typed text. Keeps normal Windows exception handling.
struct ApplicationFaultTrace { explicit ApplicationFaultTrace(bool enabled); };
// The native backdrop borrows the caller's one UI queue. Creating its
// controller on this UI thread adds no worker or private animation clock.
class BackdropQueue final {
public:
    BackdropQueue();
    ~BackdropQueue();
    void finish();
private:
    winrt::Windows::System::DispatcherQueueController controller_{nullptr};
};
// Opt-in isolated preview trace: bounded numeric samples only.
class ReaderScrollTrace final {
    struct Row {double time{},steps{},cpuMs{};std::uint32_t lines{};bool wheel{};tools::ReaderScrollSnapshot value;};
    static constexpr std::size_t limit=6144;std::vector<Row>rows_;std::size_t cursor_{};double activeUntil_{};
public:
    ReaderScrollTrace();
    void record(bool wheel,double time,const tools::ReaderScrollSnapshot&value,double steps=0,std::uint32_t lines=0,double cpuMs=0);
    void save(const fs::path&path)const;
};
// Preview-only notification injection; never registers an app identity.
struct CalendarFixtureNotifications {
    modules::CalendarPermission permission{modules::CalendarPermission::unavailable};
    std::vector<gpu::CalendarScheduledNotification>pending;
};
struct ProcessUsage {double cpuSeconds{};std::uint64_t privateBytes{},workingBytes{},peakWorkingBytes{};};
ProcessUsage processUsage();
Json memoryJSON(ProcessUsage);
class StartupStages {
public:
    StartupStages();
    void mark(const char*name);
    const Json::Array&rows()const noexcept{return rows_;}
private:
    Clock::time_point previousTime_;ProcessUsage previousUsage_;Json::Array rows_;
};
// Opt-in startup trace (ApplicationOptions::startupTrace): bounded numeric
// rows only, never text, paths or document content. It times launch -> the
// first presented frame and the frame pacing of the first two openings (the
// cold first opening after launch and a warm one): per frame the wall time
// since the opening request and the CPU time of present(). Frame storage is
// reserved up front, so recording allocates nothing per frame.
class StartupTrace final {
public:
    static constexpr std::size_t frameLimit = 360;
    struct Frame { double atMS{}, cpuMS{}; };
    struct Opening { double requestedMS{-1}, firstFrameMS{-1}, openedMS{-1}; std::vector<Frame> frames; };
    explicit StartupTrace(Clock::time_point launch);
    void opening(Clock::time_point at);                          // an opening of the concealed HUD was requested
    void frame(Clock::time_point begin, Clock::time_point end);  // a presented frame and its present() duration
    void opened(Clock::time_point at);                           // the source entrance completed
    void stage(const char* name, Clock::time_point begin, Clock::time_point end, const gpu::LayerRasterizer* = nullptr);
    bool complete() const noexcept { return count_ >= openings_.size() && !recording_; }
    bool recordsOpening() const noexcept { return count_ < openings_.size(); }
    Json report(const Json::Array& startupStages, double preparedMS) const;
private:
    Clock::time_point launch_;
    std::array<Opening, 2> openings_;
    std::size_t count_{};
    bool recording_{};
    std::optional<double> processToFirstFrameMS_, launchToFirstFrameMS_;
    Json::Array stages_;
};
// Opt-in memory trace (ApplicationOptions::memoryTrace, app/application_memory.cpp):
// bounded stage rows and, in the hidden run, one row per module visit.
class MemoryTrace final {
public:
    static constexpr std::size_t rowLimit = 48, visitLimit = 64;
    explicit MemoryTrace(fs::path path) : path_(std::move(path)) {}
    bool accepts() const noexcept { return rows_.size() < rowLimit; }
    void add(Json row) { if (accepts()) rows_.push_back(std::move(row)); }
    void visit(Json row) { if (visits_.size() < visitLimit) visits_.push_back(std::move(row)); }
    const fs::path& path() const noexcept { return path_; }
    const Json::Array& rows() const noexcept { return rows_; }
    const Json::Array& visits() const noexcept { return visits_; }
    // Lifecycle rows (production; the idle trace checks them in memory):
    // openings and closings finished, close requests as they reach the
    // presentation, transition deadlines that expired, quits.
    unsigned openings{}, closings{}, closes{}, deadlines{}, quits{};
private:
    fs::path path_;
    Json::Array rows_, visits_;
};
struct LiveProbe {
    enum Stage {frame,backdrop,sourcePose,materials,nativeLabels,notesPose,publication,draw,pointer,key,message,editTransition,prepare,count};
    struct Timing{std::uint64_t calls{};double total{},maximum{};};
    struct Scope {
        Timing*value{};Clock::time_point start{};
        Scope()noexcept=default;
        Scope(Timing*target,Clock::time_point at)noexcept:value(target),start(at){}
        Scope(const Scope&)=delete;Scope&operator=(const Scope&)=delete;
        Scope(Scope&&other)noexcept:value(std::exchange(other.value,nullptr)),start(other.start){}
        Scope&operator=(Scope&&)=delete;
        ~Scope(){if(value){const auto ms=milliseconds(start);++value->calls;value->total+=ms;value->maximum=std::max(value->maximum,ms);}}
    };
    bool enabled{};int phase{-1};double phaseStart{};std::array<Timing,count> timings{};Json::Array rows;
    // Per owner (fixed storage; names are the owners' stable name() views):
    // frame update and upload costs of the probed phase.
    struct OwnerTiming{std::string_view name;Timing update,upload;};
    std::array<OwnerTiming,64> owners{};std::size_t ownerCount{};
    void owner(std::string_view name,bool upload,Clock::time_point start)noexcept{
        const auto ms=milliseconds(start);OwnerTiming*slot=nullptr;
        for(std::size_t n=0;n<ownerCount;++n)if(owners[n].name==name){slot=&owners[n];break;}
        if(!slot){if(ownerCount==owners.size())return;slot=&owners[ownerCount++];slot->name=name;}
        auto&t=upload?slot->upload:slot->update;++t.calls;t.total+=ms;t.maximum=std::max(t.maximum,ms);}
    Scope measure(Stage stage){return enabled?Scope{&timings[stage],Clock::now()}:Scope{};}
    void flush(double time);
    void next(int value,double time);
};

struct Application::Impl {
    // ApplicationHost of the factory-added module areas (application.cpp).
    class AreaHost final : public ApplicationHost {
    public:
        explicit AreaHost(Impl& impl) noexcept : impl_(impl) {}
        ApplicationAreaMode mode() const noexcept override;
        double now() const override;
        const ehud::data::Settings& settings() const noexcept override;
        const ModuleAppearance& appearance() const noexcept override;
        core::Module selectedModule() const noexcept override;
        core::SystemOverlayPhase overlayPhase() const noexcept override;
        bool overlayVisible() const noexcept override;
        bool overlayOpenRequested() const noexcept override;
        bool focused() const noexcept override;
        const ClientMetrics& metrics() const noexcept override;
        std::optional<core::Module> hoveredModule() const noexcept override;
        bool isolatedDataRoot() const noexcept override;
        double contentScale() const noexcept override;
        native::Renderer& renderer() noexcept override;
        native::LayerRasterizer& rasterizer() noexcept override;
        UtilityExecutor* utility() noexcept override;
        native::SystemServices* systemServices() noexcept override;
        native::AudioRuntime* audio() noexcept override;
        native::NativeMediaRequestBroker* mediaBroker() noexcept override;
        const modules::WorkModeController* workMode() const noexcept override;
        std::int64_t minigameBest() const noexcept override;
        core::ApplicationEventRecorder* eventRecorder() noexcept override;
        void requestFrame() override;
        void recordEvent(modules::EventKind, modules::EventMetadata) override;
        void selectModule(core::Module) override;
        void openModule(core::Module) override;
        void closeOverlay() override;
        void openLinkAfterClose(std::string) override;
        bool updateSettings(const std::function<void(ehud::data::Settings&)>&) override;
        modules::design::Context* designContext() noexcept override;
        bool designOwnerOptions(tools::DesignOwnerOptions&, std::string name, const ModuleRouting&) override;
        void setDesignScreen(core::Module) override;
        const ehud::data::ModuleLayout* moduleLayout() const noexcept override;
        std::uint64_t moduleLayoutRevision() const noexcept override;
        const ehud::data::OverlayLayout* overlayLayout() const noexcept override;
        std::uint64_t overlayLayoutRevision() const noexcept override;
        bool allowsInputBesidePlacement() const noexcept override;
        bool chooseFiles(const ApplicationFileRequest&, std::function<void(ApplicationFileResult)>) override;
        void cancelFileChoice() override;
        std::uint32_t registerMessage() override;
        // Services published while an area's factory runs belong to it and are
        // withdrawn if that factory fails or returns null.
        void constructing(std::string_view area) { constructing_ = area; }
        void abandon(std::string_view area) noexcept;
        void clearServices() noexcept { services_.clear(); }
        // The area whose factory published a service (empty: the host's own).
        std::string_view publisher(std::string_view key) const noexcept {
            const auto found = services_.find(key);
            return found == services_.end() ? std::string_view{} : std::string_view(found->second.publisher);
        }
    protected:
        void publishService(std::string_view key, void* value, const std::type_info& type) override;
        void* findService(std::string_view key, const std::type_info& type) const override;
    private:
        Impl& impl_;
        struct Service { void* value{}; const std::type_info* type{}; std::string publisher; };
        std::map<std::string, Service, std::less<>> services_;
        std::string constructing_;
    };

    explicit Impl(ApplicationOptions);
    ~Impl();
    Impl(const Impl&) = delete;
    Impl& operator=(const Impl&) = delete;

    // --- construction and run ---------------------------------------------------
    void construct();
    int runVisible();
    void shutdownVisible();
    int runHiddenVerification();
    bool composedOnTopLayer(std::span<const gpu::LayerCompositionEntry>); // hidden checks of the top layer's order
    int runStartupTrace();      // hidden --startup-trace: cold and warm openings on the synthetic clock
    int runContentionTrace();   // hidden --contention-trace: frame pacing at normal and raised priority
    bool hardwareGpuSkipped{};  // runHiddenVerification skipped on a software adapter (--hardware-gpu-only)
    int runIdleTrace();         // hidden --idle-trace: closed and open idle on the real clock (wake-ups, frames, CPU)
    int runAnimationTrace();    // hidden --animation-trace: every frame of the openings and closings on the real clock
    void writeStartupTrace();   // production ENDFIELDHUD_STARTUP_TRACE: once, numbers only
    void writeFrameTrace();     // production ENDFIELDHUD_FRAME_TRACE: at quit, numbers and module names only
    void recordFrameTrace(Clock::time_point start, const std::array<double, LiveProbe::count>& before, std::string_view module);
    // --- memory trace (app/application_memory.cpp) --------------------------------
    int runMemoryTrace();       // hidden --memory-trace: launch, cold opening, every module, closing, cycles
    void releaseConcealedGraphics(bool preparePages, bool deferTargets = false);
    std::optional<double> frameTargetsIdleAt;
    // A HUD that stays closed for closedGraphicsGrace() seconds (ten minutes,
    // app/application.hpp closedGraphicsGraceSeconds; hidden traces shorten
    // it) releases its swap chain, composition target and graphics device
    // (Renderer::releasePresentation / suspendDevice: an idle NVIDIA device
    // keeps a driver thread waking ~70 times a second); the next opening
    // creates them again before its first frame. Every reopening within the
    // grace keeps them and is as fast as before.
    double closedGraphicsGrace() const noexcept { return args.closedGraphicsGrace; }
    // After the grace: the device went and a call that needed the GPU while
    // the HUD stays closed created it again (a profile feed's captions, an
    // anticipated opening that did not come), or a media owner that held it
    // at the deadline (Renderer::mediaDevice) let go. The HUD has been closed
    // for the whole grace already, so it goes again after this short delay.
    static constexpr double closedGraphicsRelease = 5;
    std::optional<double> graphicsIdleAt;
    // This closed state already tried, whether the device was released, and
    // whether a media owner refused it (retried once it lets go). Reset by open().
    bool idleGraphicsAttempted{}, idleDeviceSuspended{}, idleGraphicsRefused{};
    void releaseIdleGraphics(double time);
    // An opening was asked for (anticipated: the tray icon was pointed at or
    // pressed, which precedes an opening from its menu): a released device
    // starts being created on a worker at once (Renderer::prepareDevice), so
    // the first frame finds it ready or nearly. An anticipated device no
    // opening took within preparedGraphicsLifetime is discarded, so a
    // pointer passing over the tray never leaves a closed HUD's device alive.
    void prepareGraphics(bool anticipated);
    static constexpr double preparedGraphicsLifetime = 15;
    std::optional<double> preparedGraphicsUntil;
    // The application is active (WM_ACTIVATEAPP, reported once per change).
    bool applicationActive{true};
    // A press on our tray icon made Explorer the foreground over the open
    // HUD (TrayController::iconPressed): Close when focus lost waits up to
    // trayPressGrace for the icon's menu, whose owner's activation claims
    // the press (onApplicationActive), as the Mac's status item menu never
    // deactivates the app. Still inactive at the end: the close as before
    // (endTrayPressWait, from onDeadline, or inside the tray's menu loop
    // from trayPressTimer). The grace covers the press, its release, the
    // shell's callback and the menu taking the foreground.
    std::optional<double> trayFocusLossAt;
    static constexpr double trayPressGrace = .8;
    // The HUD window's timer that ends the wait while the tray's menu runs
    // (its modal loop dispatches it; the host's deadline never comes there).
    static constexpr UINT_PTR trayPressTimer = 0x45485450;
    // OverlayController.transitionDeadline: an opening or a close the frames
    // never finished is finished by the host's deadline wake. Armed only while
    // a transition runs (no wake while idle or hidden): at an opening for
    // HUDSourceWatchView.backdropPreparationTimeout (3 s) +
    // SystemHUDView.entranceDuration + 0.2 s, and where a close starts its
    // animation for SystemHUDView.exitDuration (HUDChargeBadge.exitDuration)
    // + 0.2 s. Cleared when the transition finishes or is forced.
    static constexpr double openingTransitionBound=3+core::SystemOverlayLifecycle::entranceDuration+.2;
    static constexpr double closingTransitionBound=modules::ChargeBadgeState::exitDuration+.2;
    std::optional<double> transitionDeadline;
    void transitionDeadlineExpired(double time);
    // Frame scheduling runs on the live clock: visible modes and the hidden
    // idle trace (owner deadlines, content refreshes).
    // The hidden idle and animation traces run on the real clock through the production scheduling.
    bool realClockTrace() const noexcept { return !args.idleTrace.empty() || !args.animationTrace.empty(); }
    bool liveScheduling() const noexcept { return visibleMode() || realClockTrace(); }
    Json memorySnapshot(std::string_view stage, bool threads);
    void recordMemory(std::string_view stage, bool threads); // production: also writes the report
    void writeMemoryTrace();
    void cleanup();

    // --- lifecycle --------------------------------------------------------------
    bool visibleMode() const noexcept { return args.mode != ApplicationMode::hiddenBenchmark; }
    bool production() const noexcept { return args.mode == ApplicationMode::production; }
    // OverlayController.isDiagnosticRun: development previews and hidden
    // verification never write the launch marker or the module last opened.
    bool diagnosticRun() const noexcept { return !args.persistLaunchMarker; }
    // The launch block's inputs besides the arguments (System > Open the HUD
    // at launch, the update relaunch mark read once, the screens away).
    core::SystemOverlayLaunchConditions launchConditions();
    bool screensAway() const;
    void perform(const core::SystemOverlayEffects&, double time);
    void openPresentation(core::Module initial, double time);
    void targetDisplay();
    gpu::DisplayPreference displayPreference() const;
    void placeOnDisplay(const gpu::DisplayDescriptor&);
    void repositionHUD(double time);
    std::wstring trayTooltip;
    std::optional<modules::WorkModePhase> trayWorkModePhase;
    std::uint64_t trayMenuBuilds{};
    void selectModule(core::Module, double time);
    void open(double time);
    void showOpening(double time); // open, its first frame, then the window
    void close(double time);
    // OverlayController.finishSystemOpening / finishSystemClosing: the end of
    // an opening (the session visible) and of a close (the session concealed),
    // reached by a frame, by a close that concealed the session at once
    // (Reduce Motion) or by the transition deadline.
    void finishOpening(double time);
    // inRequest: Reduce Motion finished the close inside close() itself.
    void finishConcealment(double time, bool inRequest = false);
    void finishQuit(double time);
    void forceConceal(double time);
    // The Shelf drag-out (application_events.cpp): the drag loop with the
    // HUD's retract / hide / restore / concealed close around it.
    bool shelfDragOut(const std::function<HRESULT(DWORD&)>& loop, double time);
    void shelfDragEffect(const core::SystemOverlayEffect&, double time);
    bool shelfDragFrame(double time, bool settled);
    void reopenAfterSaveFailure(core::Module, double time);
    // fromProjection: the action was deferred until Projection's dismissal
    // finished (ProjectionHandoff's external action), so its opening is the
    // return to the module the HUD left (lifecycle.returnFromProjection).
    void trayAction(gpu::TrayAction, bool hotkey, double time, bool fromProjection = false);
    // The HUD is opening or open (not hidden, not closing): an activation
    // shows it (trayAction, forwardedActivation).
    bool hudShowing() const noexcept;
    // After a tray menu item's trayAction (never the summon hotkey or a
    // left-click toggle on the tray icon, which open no menu): the
    // HUD it left not showing (Preview Charging over a hidden or closing
    // HUD or during Projection, an opening a closing HUD ignores, an action
    // Projection defers) takes no foreground, so the tray hands it back
    // (TrayController::returnFocus) from the menu's never-shown owner. An
    // item that showed the HUD keeps it, as does any item chosen over the
    // open HUD a press on the icon left open (trayAction shows it again).
    bool trayReturnsFocus(bool hotkey) const noexcept;
    void forwardedActivation(std::span<const std::string>);
    void updateTrayMenu(std::optional<double> at = std::nullopt);
    bool syncWorkModeTrayMenu(std::optional<double> at = std::nullopt);
    void sessionEnding(SessionEnd, std::uint32_t reason);
    bool flushDocuments(double time, bool reopenOnFailure);

    // --- per-frame and scheduling ----------------------------------------------
    double canvasOpacity(double time);
    double backdropOpacity(double time);
    void updateBackdrop(double time);
    bool updateClock();
    void updateCalendarWake();
    // HUDCalendarController.refreshForSystemChange after a clock, zone, locale or wake change.
    void calendarSystemChanged();
    bool flushCalendar();
    bool applySliderDragConfiguration(double time);
    void applyConfiguration(double time);
    core::FrameDemand demand(double time);
    void scheduleDeadline();
    bool pointerRefreshPending{}, pointerAutomationPending{};
    std::uint64_t pointerRefreshRuns{};
    void markPointerDirty(bool automation);
    void flushPointerRefresh(double time);
    void refresh(double time, bool invalidate = true);
    bool present(double time, bool submit);
    std::optional<bool> presentFrame(double time);
    double replayDesignDensity(double start, bool exit, double fraction = 1); // the design density stepped through (part of) the retract or deploy
    void retractDesignDensity(); // a retract settled hidden: where the next deploy starts
    void deriveDesignDensity(); // the settled density for the next opening (heldDesignDensity)
    void holdDesignDensity();   // derive it and hold it in the design overlay
    WatchSessionSettings openingDesignSettings(); // the settings an opening's first frame applies
    void holdOpeningDesignDensity(); // holdDesignDensity under them (openPresentation)
    const WatchSessionFrame* poseShell(double time); // sampled source frame, materials, captions and chrome
    // Launch prewarm (Mac AppDelegate prewarmDesktop/prewarmDesktopResources):
    // once, while the HUD is still closed and idle after launch.
    void prewarm();
    bool prewarmed{};
    static constexpr std::array artworkPages{core::Module::oem,core::Module::profile,core::Module::display,
                                             core::Module::system,core::Module::calendar,core::Module::addApp};
    void prewarmNextPage(double time);
    std::optional<double> artworkPrewarmAt;
    std::size_t artworkPrewarmIndex{};
    void publishNative();
    bool pointerLocked();
    std::vector<modules::NotesShelfChoice> shelfChoices();
    bool requestMediaPicker(bool notesMedia=false);
    void importReaderReference(std::uint64_t generation, std::string path, std::shared_ptr<void> lease, double time);
    void activate(const WatchActivation&);
    void registerModule(std::unique_ptr<ModuleOwner>&);
    void attributeCompletions(UtilityExecutor&);
    void traceOpening(double time);
    void traceOpened(double time);
    void unregisterModule(std::unique_ptr<ModuleOwner>&) noexcept;
    // --- module areas and host broadcasts ---------------------------------------
    void constructAreas();
    void connectAreas();
    void reopenAfterLaunch(double time);
    ApplicationAreaMode areaMode() const noexcept;
    bool broadcast(HostEvent::Kind, double time, std::uint32_t flags = 0);
    void concealed(double time);              // the HUD finished closing (or was forced) and is hidden
    void systemChange(std::uint32_t message, double time); // WM_TIMECHANGE / WM_SETTINGCHANGE / resume
    void drainUtility(double time);           // explicit barrier + utilityCompleted (hidden coverage)
    void utilityCompleted();                  // the shared executors' coalesced completion notice
    void finishAreaPicker(ApplicationFileResult);
    void constructAudio();
    bool routePointer(ModuleOwner&, const PointerPolicy&, const PointerEvent&, double time, core::Point);
    // Host routes into module areas (app/areas/*.hpp contracts).
    power::PowerAreaService* powerArea() const noexcept;
    UpdateService* updates() const noexcept;   // windowsUpdates area (app/areas/update_service.hpp)
    void refreshUpdateStatus();
    AppShortcutNavigation* appNavigation() const noexcept;
    // `animated`: tiles slide to new places, only while arranging (Mac
    // refreshAppNavigation: setDesktopNavigation(animated && arrangingModules)).
    void bindNavigation(double time, bool animated = true);
    // Display > Modules (HUDDesktopWatchNavigation.entries(shortcuts:layout:),
    // HUDModuleLayout.restorable): the right-hand source actions in the
    // layout's visible order without the hidden ones, and the module the HUD
    // reopens on (application_navigation.cpp).
    std::vector<std::uint64_t> layoutRightActions(std::span<const std::uint64_t> right) const;
    // Display > Modules > Arrange on HUD (SystemHUDView "Module arrangement",
    // application_navigation.cpp). While it is on, the right-hand module tiles
    // are dragged to reorder instead of opening; saved apps and Add App do
    // nothing. A press past DragGripMotion::liftDistance lifts the tile, which
    // follows the pointer (SourceWatchSession::setArrangeDrag); over another
    // module it takes that place, over an app or Add App it goes after the
    // last visible module (ModuleLayout::arranging); the others slide and the
    // Modules page rows follow. The release saves the order once, if it
    // changed. Esc, arranging turning off and losing the capture cancel (the
    // rest of that press does nothing); closing the HUD snaps.
    void setModuleArrangement(bool on, double time);
    // The order the right-hand list shows: a lifted drag's preview, else the applied one.
    const ehud::data::ModuleLayout& arrangedLayout() const noexcept;
    // rightRowTarget(atView:): the right-hand tile under a client point while
    // arranging, below pointer captures (menus, the confirm bar, modal cards)
    // and the owners covering the point (pinned notes, the charge capsule):
    // a module name, "addApp", or empty for a saved app.
    std::optional<std::string_view> rightRowTarget(core::Point);
    // arrangeableModule(atView:): the module tile under the point (it can be dragged).
    std::optional<std::string_view> arrangeableModule(core::Point);
    // The navigation entry bound to a right-hand action, and the action of a module's entry.
    const gpu::WatchAppearanceEntry* navigationEntry(std::uint64_t action) const noexcept;
    std::optional<std::uint64_t> moduleAction(std::string_view module) const noexcept;
    bool arrangePointer(const PointerEvent&, core::Point, double time);
    bool arrangeKey(const KeyEvent&, double time);
    void dragArrangedModule(core::Point, bool edgeScroll, double time);
    void moveArrangedTile(core::Point, double time);
    void followArrangeScroll(double time);
    void endModuleArrangeDrag(bool save, bool animated, double time);
    core::Module restorableModule(core::Module) const;
    void syncActivityTelemetry(double time);
    void setProjectionActive(bool active, double time);
    // The HUD window's one OLE file-drop route (SystemHUDView.performDragOperation).
    void hudDropRoute(double time);
    std::optional<std::string> dropTarget(core::Point client) const;
    void receiveDrop(double time);
    bool dropHover(std::span<const std::string> paths, std::optional<core::Point> point);
    // UI Automation root (app/hud_automation.hpp).
    void automationChanged();
    void refreshAutomation();
    HudAutomationSource automationSource();
    std::optional<std::intptr_t> automationObject(const NativeMessage&);
    // GPU device loss.
    bool recoverDevice(const std::exception&, double time);
    bool restartDisplay(const std::string& reason, double time);
    void checkAdapter(double time);
    // Hand-offs to other applications close the HUD first and open once it is
    // hidden (OverlayController's afterSystemClose / openStorageAfterClose /
    // pendingShelfReveal), so nothing opens behind the shown HUD's topmost
    // band: Settings links, update pages and the login's runtime download
    // (openAfterClose), Windows Storage Settings, the Shelf's Reveal.
    void openAfterClose(std::string url, double time);
    void openStorageSettingsAfterClose(double time);
    void openAfterConcealed();
    void openPendingLink();
    void openPendingStorageSettings();
    bool hudClosed() const;

    // --- Settings > Display and the desktop clock (app/application_display.cpp) ----
    struct LogoImport { std::uint64_t generation{}; std::string selection, previous; };
    void findCenterLogoNodes();
    void updateCenterLogo();
    void applyCenterLogo(const modules::CenterLogoArtwork*);
    void retireCenterLogo();
    // The custom center logo (pointer false) or pointer: what an import
    // replaces (generation 0), the file dialog and the import.
    LogoImport importedChoice(bool pointer) const;
    void choosePicture(bool pointer);
    void importPictureFile(std::string path, LogoImport, bool pointer);
    void updatePointer();
    void applyPointer(const modules::PointerArt*);
    void requestThemeColor();
    void chooseThemeColor();
    void deactivateDisplayPanels();
    std::optional<core::Point> clockPoint(core::Point client) const;
    // SystemHUDView.allowsModuleInput for the chrome controls and the HUD
    // elements editor; clockAcceptsInput is allowsInputBesidePlacement (Mac
    // fe3f046: the clock's controls and input wait while placing).
    bool moduleInputAllowed() const;
    bool clockAcceptsInput() const;
    void setClockHovered(bool);
    void clearControlHighlights(double time);
    void clockHover(const PointerEvent&);
    bool clockPress(const PointerEvent&, double time);
    bool clockWheel(const WheelEvent&, double time);
    void selectClockStyle(unsigned index, double time);
    void constructClockAutomation();
    void constructRimControls();
    void presentRim(bool visible, double time, bool reread = false);
    void syncRim(double time);
    bool rimAcceptsInput();
    std::optional<source::RimKind> rimAt(core::Point);
    gpu::RimDeviceControl& rimControl(source::RimKind);
    bool rimPointer(const PointerEvent&, core::Point, double time);
    void finishRimGesture(bool cancelled, double time);
    // HUDClockPageViewport.transition after a style change (applyConfiguration).
    void clockStyleChanged(source::DesktopClockStyle previous, double time);
    // HUDSourceWatchView industry logo: press/release over the logo flickers it.
    bool logoPointer(const PointerEvent&, double time);
    bool logoPressed{};
    // HUDSourceWatchView scroll indicators (desktopScrollDirection): a press on
    // the up or down arrow at the ends of the list belongs to it (it never
    // closes the HUD or reaches a card); its release over the same arrow
    // scrolls the list (scrollDesktopNavigation(direction, animated: true)).
    bool scrollIndicatorPointer(const PointerEvent&, double time);
    std::optional<int> scrollIndicatorPressed;
    // --- Display adaptation (core/source_desktop_chrome.hpp desktopContentScale) ---
    double contentScale{1};
    void updateContentScale();
    // The chrome settings every host plane uses (viewport, HUD scale/offset,
    // module, Windows content scale).
    source::DesktopChromeSettings chromeSettings(core::Module) const;
    // --- Summon shortcut (Settings > Hotkeys; app/summon_hotkey.hpp) --------------
    // RegisterHotKey plus the low-level hook path, both off when the
    // preference summonHotkeyEnabled is false (the tray still opens).
    bool summonHotkeyEnabled() const;
    void applySummonShortcut(bool capturing);
    std::unique_ptr<SummonHotkeyHook> summonHook;
    std::optional<SummonChord> lastHookChord;
    std::uintptr_t summonHookGeneration{};
    std::optional<double> lastHookSummon;
    // --- Display > HUD elements (app/hud_elements_editor.hpp) ----------------------
    // SystemHUDView.applyOverlayLayout / shownOverlayLayout: the applied
    // record's layout (normalized, its text cut by the grapheme rule) and the
    // editor's draft while placing; the revision moves whenever the shown
    // layout changes (ApplicationHost::overlayLayout for the account and
    // facility areas).
    ehud::data::OverlayLayout appliedOverlayLayout;
    std::uint64_t overlayLayoutRevision{};
    const ehud::data::OverlayLayout& shownOverlayLayout() const noexcept;
    bool placingOverlay() const noexcept;
    // SystemHUDView.allowsInputBesidePlacement: module input and no placing.
    bool allowsInputBesidePlacement() const;
    // settings.onEditOverlay -> beginOverlayPlacement (only while module input
    // is allowed, nothing is placed and the confirm bar is down).
    void beginOverlayPlacement(double time);
    void overlayLayoutChanged();   // the shown layout moved: revision, title, frame
    void applyOverlayTitle();      // the chrome's title from the shown layout
    // The title's drawn frame on the core plane while it shows (design
    // points), for its press over a pinned note.
    std::optional<core::Rect> titleFrame;
    // SystemHUDView.topElementCovers (Mac 11128791): the HUD element on the
    // top layer under a client point, in press order: the power bar, the
    // Sanity gauge, the title over a pinned note (owner null: its press does
    // nothing), then an alert tag. None while a menu, pop-over or confirm
    // bar takes the pointer, a card's formatting menu is open, or placing.
    struct TopElement { ModuleOwner* owner{}; };
    std::optional<TopElement> topElementAt(core::Point client);
    // Routes a hover, press, drag or release to the element under the
    // pointer (or the one that took the press); true when it was the
    // element's. Entering an element clears every hover under it.
    bool elementPointer(const PointerEvent&, core::Point, double time);
    std::optional<ModuleOwner*> elementPress; // the press an element took (null: the title)
    ModuleOwner* hoveredElement{};             // the element owner the last hover went to
    bool pointerOnElement{};
    // overlayNatural: an element's size at 100 % in core-plane points.
    core::OverlaySize overlayNatural(core::OverlayGeometry::Element, const ehud::data::OverlayLayout&);
    struct TitleNatural { std::string title, subtitle; double size{}; core::Language language{}; core::OverlaySize natural; };
    std::optional<TitleNatural> titleNatural; // the last measured title (content events only)
    void constructHudElements();
    // --- Source navigation UI Automation (app/application_navigation.cpp) ----------
    void constructNavigationAutomation();
    void navigationPeers(std::vector<HudButtonPeer>&);
    std::optional<core::Rect> navigationFrame(const HudButtonPeer&) const;
    bool navigationPress(const HudButtonPeer&);

    // --- projection --------------------------------------------------------------
    std::optional<gpu::DisplayDescriptor> projectionDisplay(std::uintptr_t preferred);
    void moveProjection(const gpu::DisplayDescriptor&);
    void projectionDropRoute(bool enabled, double time);
    void cancelProjectionPicker();
    void releaseProjection()noexcept;
    tools::ProjectionPreviewOptions projectionOptions();
    void projectionCommand(const ProjectionHandoff::Command&, double time);

    // --- native callbacks ---------------------------------------------------------
    OverlayCallbacks callbacks();
    void onResize(const ClientMetrics&);
    bool onPointer(const PointerEvent&);
    bool onWheel(const WheelEvent&);
    bool onBeforeKeyTranslation(const NativeMessage&);
    std::optional<std::intptr_t> onAppMessage(const NativeMessage&);
    bool onKey(const KeyEvent&);
    // HUDSourceWatchView.mouseDown -> SystemHUDView.mouseDown fallthrough: a
    // left press no source control or owner took closes the HUD outside the
    // displayed circle (radius 310 around the 1000 x 640 design center).
    std::optional<core::Point> coreDesignPoint(core::Point client) const;
    bool backgroundPressCloses(core::Point client);
    OverlayCursor onCursor(core::Point);  // WM_SETCURSOR (OverlayCallbacks::cursorAt)
    ModuleCursor cursorAt(core::Point);   // the owners' answer in pointer routing order
    void onFocus(bool);
    void onApplicationActive(bool);
    // Close when focus lost (Windows: another application took the
    // foreground, e.g. Start after the Windows key): closes the HUD unless
    // an exemption holds; true when the close was asked. With trayMenuWait,
    // once no exemption holds, the tray is asked whether the deactivation
    // was a press on its icon (TrayController::iconPressed): then the close
    // waits for its menu instead (trayFocusLossAt) while the application
    // stays inactive, and none follows once it is active again.
    bool closeForFocusLoss(double time, bool trayMenuWait = true);
    // The end of a tray press's wait: the close, unless the application is
    // active again.
    void endTrayPressWait(double time);
    void onDisplayChanged();
    void onCloseRequested();
    void onDeadline(double time);
    void onFrame(double time);

    // --- Redesigned modules: the design library host (B2a) -------------------------
    // The shared centre overlay and the one design Context: constructed right
    // after Notes (its TSF manager), before every design owner, so it is the
    // first owner of every frame (the render scale reaches the Context before
    // the design owners pose) and its pointer/wheel/key captures route first.
    void constructDesignOverlay();
    // DesignOwnerOptions of a built-in or area design owner (one shared set of
    // text-field services; a private change message per owner).
    tools::DesignOwnerOptions designOwnerOptions(std::string name, const ModuleRouting&);
    // ModulePresentation::setDesignScreen through Notes' module presentation;
    // registerModule / constructAreas mark tools::DesignModuleOwner modules.
    void setDesignScreen(core::Module);
    void markDesignScreens(const ModuleOwner&);
    // SystemHUDView.presentQuitConfirmation (Mac 1.3.0): quit asks on the
    // shared confirm bar; Quit accepts after the bar's 120 ms press.
    void presentQuitConfirmation(double time);
    // The private WM_APP ids (areas and design owners share one range).
    std::uint32_t registerMessage();
    // SystemHUDView.moduleContrast + fadeModuleContrast (SHELL-27): the
    // centre's radial contrast backdrop on the core plane, below the module
    // host; it fades over .13 s with the leaving module (none behind Now
    // Playing). One design-scene surface (application.cpp).
    struct ModuleContrast {
        modules::design::LayerArena arena{"shell.contrast"};
        modules::design::Layer& root;
        modules::design::Layer& ramp;
        gpu::NativeDesignScene scene;
        std::optional<bool> dark;
        bool visible{true}, posed{};
        ModuleContrast(gpu::LayerRasterizer&, const gpu::LayerRasterOptions&);
    };
    void updateModuleContrast(const core::Matrix4& center, double time);
    // SystemHUDView.applySourceMapOcclusion (Mac 94716dfe): one shared host cut
    // for every screen that draws under Storage and Activity Monitor (Map, and
    // Personal ID while its page shows background art).
    std::optional<modules::MapSourceView> sourceCutoutView() const;
    bool shellPlateOcclusionActive() const noexcept;
    void updateShellPlateCut(const core::Matrix4& center, const core::source::DesktopChromeSettings& chrome);

    // --- module construction ----------------------------------------------------
    void constructNotes();
    void constructNotesCentre();
    void constructShelf();
    void constructOperation(modules::OperationOptions);
    void constructOEM();
    void constructReader();
    void constructProjection();
    // ProjectionCanvas.onOpen (Open projection / Insert media): the HUD / workspace handoff.
    void openProjection(double time);
    void constructCalendar();
    void constructServices();
    void constructClipboard();
    void constructArchive();
    void constructStorage();
    void constructActivity();
    void constructEventLog();
    void constructBattery();
    bool updateBattery(const modules::BatteryReading&,double time);
    void noteBattery(bool present);
    bool effectiveLowPower() const;
    void receivePowerReading(const modules::BatteryReading&, double time);
    void applyLowPower(double time);
    void constructWorkMode();
    void constructVolume();
    gpu::VolumeQueuedIconProvider* constructVolumeIcons(gpu::VolumeQueuedIconProvider::Extractor);
    void constructSettings();
    // --- module self-repair (1.3.1) -------------------------------------------------
    // A module owner the registry disabled (it threw) is rebuilt when its
    // module is next opened (selected, or the HUD reopened on it), through the
    // same owner construction and the same drop as startup and cleanup, at most
    // moduleRepairLimit times per run; then it stays off as before. The data
    // services (Activity readings, Storage reads, the Event Log store, the
    // clipboard history, the audio runtime) stay: only the owner, its canvas
    // and what it holds (artwork, routes, icon queues) go and come back. Each
    // rebuild and the stop at the cap leave a module-failures.txt record.
    // Modules whose owner holds editors, documents or text input (Notes,
    // Settings, Reader, Map, Calendar, Archive, Shelf, Projection, the areas)
    // are not rebuilt.
    static constexpr unsigned moduleRepairLimit = 2;
    struct ModuleRepair {
        core::Module module; std::unique_ptr<ModuleOwner> Impl::*owner;
        void (Impl::*drop)(); void (Impl::*build)();
        unsigned rebuilds{}; bool capped{};
    };
    std::vector<ModuleRepair> moduleRepairs;
    std::optional<core::Module> pendingRepair; // asked inside an owner call: the next frame repairs
    void listModuleRepairs();
    bool repairModule(core::Module, double time);
    void recordModuleRepair(const ModuleRepair&, std::string_view result) noexcept;
    // The owner halves of the constructions above (built at startup and by a repair).
    void constructActivityOwner();
    void constructStorageOwner();
    void constructEventLogOwner();
    // Their drops (cleanup's order and a repair).
    void dropActivityOwner();
    void dropStorageOwner();
    void dropEventLogOwner();
    void dropClipboardOwner();
    void dropBatteryOwner();
    void dropVolumeOwner();
    void createSettings(const ehud::data::Settings& loaded);
    void ensureGame(double time);
    void constructGame(double time);
    void constructTray();
    bool loadTrayIcon();
    void applyTrayIcon();

    // ============================================================================
    ApplicationOptions args;
    ApplicationFaultTrace faults;
    ApplicationCOM com;
    Clock::time_point preparation{Clock::now()};
    double preparedMS{};
    StartupStages startup;
    struct ShellAssets {
        std::unique_ptr<source::WatchRuntimeInput> input;
        std::unique_ptr<gpu::SourceScene> catalog;
    };
    std::future<ShellAssets> shellLoad; // started before the owner-thread font and rasterizer setup
    std::optional<gpu::DesktopBackdropAnimation> backdropAnimation;
    std::unique_ptr<source::WatchRuntimeInput> runtime;
    std::unique_ptr<packet::Package> package;
    Json metadata, legacyTop, legacyBottom, chromeJSON;
    std::optional<source::SceneDefinition> legacyScene;
    std::optional<source::MountedLayoutDocument> legacyDocument;
    std::optional<source::Library> legacyLibrary;
    std::optional<source::SourceCamera> legacyCamera;
    std::optional<source::SourceWatchFrameResources> legacyResources;
    std::optional<source::DesktopHoverProfile> legacyProfile;
    std::vector<source::AnimatorBinding> legacyAnimators;
    source::SourceDesktopFrameSettings legacyDesktop;
    const source::SceneDefinition* scene{};
    const source::MountedLayoutDocument* document{};
    const source::Library* library{};
    const source::SourceCamera* camera{};
    std::unique_ptr<source::WatchAnimation> animation;
    std::unique_ptr<SourceWatchSession> session;
    std::unique_ptr<gpu::SourceScene> materials;
    std::unique_ptr<gpu::WatchMaterialPresentation> materialPresentation;
    gpu::LayerRasterizer rasterizer;
    gpu::LayerScene layers{rasterizer};
    gpu::LayerRasterOptions rasterOptions;
    std::unique_ptr<source::NativeLabelPlan> labelPlan;
    std::unique_ptr<gpu::WatchContentCatalog> contentCatalog;
    std::unique_ptr<gpu::NativeWatchContent> nativeContent;
    std::unique_ptr<gpu::WatchAppearanceTemplates> appearanceTemplates;
    std::unique_ptr<gpu::NativeWatchAppearance> nativeAppearance;
    gpu::WatchAppearance watchAppearance;
    std::unique_ptr<gpu::WatchLabelPresentation> labels;
    std::unique_ptr<RimCues> rimCues;
    std::unique_ptr<gpu::WatchArrangeMarks> arrangeMarks; // drawn after `layers` (its `after` draws)
    std::vector<std::array<core::Rect,gpu::WatchArrangeMarks::rectangles>> arrangeMarkRects; // per mark, this frame
    std::vector<gpu::WatchButtonAvailability> available;
    std::unique_ptr<source::DesktopChromeProjectionPlan> chromePlan;
    std::optional<source::DesktopChromeBindings> chromeBindings; // the exact centre/status source nodes
    std::unique_ptr<gpu::NativeChromePresentation> chrome;
    gpu::DesktopChromeContent chromeContent;
    modules::HUDClock headerClock;
    // SourceCursor outlives OverlayHost; the host releases its borrowed cursor first.
    gpu::SourceCursor cursor;
    // Display > Pointer: the PRTS or custom picture's cursor while it is the
    // host's (empty for the Endfield pointer, which is `cursor`).
    gpu::SourceCursor pointerCursor;
    std::unique_ptr<BackdropQueue> backdropQueue;
    OverlayHost host;
    gpu::Renderer renderer;
    gpu::DesktopBackdrop backdrop;
    ModuleRegistry registry;
    std::unique_ptr<tools::NotesPreview> notes;
    std::unique_ptr<tools::ShelfService> shelf;
    std::optional<ehud::data::ShelfFileAccess> pendingShelfReveal;
    modules::ClipboardCanvas* clipboardCanvas{};        // owned by clipboardModuleOwner
    // Volume app-row icons on the shared utility queue; declared before the
    // Volume owner, which borrows its image cache (constructVolumeIcons).
    std::unique_ptr<gpu::VolumeQueuedIconProvider> volumeIcons;
    UtilityExecutor::Route volumeIconRoute{};
    modules::VolumeCanvas* volumeCanvas{};              // owned by volumeModuleOwner
    modules::EventLogCanvas* eventLogCanvas{};          // owned by eventLogModuleOwner
    // Work Mode: the host's one controller (the Personal Profile and Account
    // areas observe it) and its canvas, owned by workModeModuleOwner (a design owner).
    std::unique_ptr<modules::WorkModeController> workMode;
    modules::WorkModeCanvas* workModeCanvas{};
    // The Battery canvas (Power), owned by batteryModuleOwner (a design owner).
    modules::BatteryCanvas* battery{};
    modules::BatteryReading batteryReading;
    // AppDelegate.macHasBattery: a battery reading has arrived this session.
    bool sessionHasBattery{};
    // Display > Low Power visual mode ("On battery") with the dropout rule.
    modules::LowPowerState lowPowerState;
    // True when the current open was app-requested (Boot log: Every open).
    bool lastOpenRequested{};
    std::unique_ptr<tools::SettingsPreview> settingsUI;
    std::unique_ptr<tools::StorageService> storage;
    std::unique_ptr<tools::ActivityService> activity;
    // Outlives composition: composition's destructor detaches draws that may
    // borrow shellPlateCut.mask() before shellPlateCut is destroyed.
    gpu::HostPlateCut shellPlateCut{"host.plate.cut"};   // shared Storage/Activity Monitor cut (Mac 94716dfe)
    bool shellPlateCutWanted{};
    std::array<std::string, 2> shellPlateButtons;        // Storage and Activity Monitor fixed button IDs
    gpu::LayerComposition composition;
    // Process/thread/GPU priority while the HUD is shown (restored concealed).
    PresentationPriority presentationPriority;
    ClientMetrics metrics;
    bool ready{}, closing{}, pendingClose{}, focused{};
    struct StorageFixture {std::atomic<double>time{};std::atomic<unsigned>capacityReads{},detailScans{};unsigned settingsRequests{};};
    std::shared_ptr<StorageFixture> storageFixture;
    std::unique_ptr<gpu::EventLogOwner> eventOwner;
    std::unique_ptr<UtilityExecutor> utility;
    modules::ActivitySamplingPlan activityPlan;
    std::shared_ptr<gpu::ActivityCatalogSampler> activityCatalog;
    std::shared_ptr<gpu::WindowsActivityDisk> activityDisk;
    std::unique_ptr<gpu::ActivityProbe> activityProbe;
    std::unique_ptr<gpu::SystemServices> systemServices;
    std::unique_ptr<gpu::NativeClipboardProvider> clipboardProvider;
    // The ONE production audio worker (Volume binding, Event Log device list,
    // Now Playing routes); null in development and hidden coverage.
    std::unique_ptr<gpu::AudioRuntime> audio;
    std::unique_ptr<gpu::RimDevices> rimDevices;
    std::optional<gpu::DisplayDescriptor> rimDisplay;
    std::optional<source::RimKind> rimHeld, rimHovered;
    std::unique_ptr<ModuleOwner> rimAutomation;
    std::unique_ptr<modules::OrbiPomSession> gameSession;
    modules::OrbiPomCanvas* game{};             // owned by gameModuleOwner's design core
    std::int64_t gameBest{};
    bool gameEnabled{};
    std::unique_ptr<gpu::LayerImageSource> operationImages;
    modules::OperationCanvas* operation{};
    std::unique_ptr<modules::OEMData> oemData;
    modules::OEMCanvas* oem{};
    std::unique_ptr<gpu::CalendarCivilContext> calendarCivil;
    std::shared_ptr<modules::CalendarJSONRepository> calendarRepository;
    std::shared_ptr<CalendarFixtureNotifications> calendarFixture;
    std::unique_ptr<gpu::NativeCalendarNotifications> calendarNotifications;
    std::unique_ptr<modules::CalendarState> calendarState;
    modules::CalendarCanvas* calendar{};      // owned by calendarModuleOwner (a design owner)
    UtilityExecutor::Route calendarRoute{};
    bool calendarRefreshQueued{};
    double calendarTime{};
    std::optional<double> calendarNextWake;
    bool calendarWakeActive{};
    core::Language calendarLanguage{core::Language::system};
    std::unique_ptr<gpu::ReaderOwner> readerOwner;
    std::unique_ptr<ReaderScrollTrace> readerTrace;
    tools::ReaderCanvasOwner* reader{}; // owned by readerModuleOwner (constructReader)
    bool readerRefreshQueued{}, readerActionQueued{};
    double readerTime{};
    std::optional<tools::ReaderImportAction> pendingReaderAction, pendingReaderPicker;
    bool clipboardRefreshQueued{};
    std::unique_ptr<EventLogSaveQueue> eventSaves;
    std::unique_ptr<SettingsSaveQueue> settingsSaves;
    std::unique_ptr<gpu::NativeShelfFilePicker> mediaPicker;
    // Archive opt-in shares these app-lifetime providers with pinned Notes.
    std::unique_ptr<gpu::NativeNotesImageDecoder> mediaDecoder;
    std::unique_ptr<gpu::NativeNotesImagePlayback> mediaImages;
    std::unique_ptr<gpu::NativeNotesVideoPlayback> mediaVideos;
    std::unique_ptr<gpu::NativeMediaRequestBroker> mediaBroker;
    gpu::NativeMediaRequestBroker::Client notesMediaClient{}, archiveMediaClient{};
    std::unique_ptr<tools::ProjectionWorkspace> projection;
    // ProjectionSettings.shared (projection.settings.v1): the Projection page's
    // values, attached to the workspace's session model at every presentation.
    std::unique_ptr<modules::ProjectionPenSettings> projectionPen;
    ProjectionHandoff projectionHandoff;
    std::uintptr_t hudDisplay{}, previousApplication{};
    double projectionWorkTopPixels{};
    struct ProjectionDropInbox {HWND hwnd{};bool enabled{};double scale{1};core::Point point;std::vector<std::string>paths;};
    std::shared_ptr<ProjectionDropInbox> projectionDrop{std::make_shared<ProjectionDropInbox>()};
    bool projectionActionsQueued{}, projectionPainting{}, projectionDisplayPending{};
    bool framePresenting{}; // inside presentFrame: a summon a frame's nested dispatch runs draws no frame of its own
    std::optional<ClientMetrics> projectionResizePending;
    std::deque<tools::ProjectionPreviewAction> projectionActions;
    std::optional<gpu::TrayAction> projectionTrayAction;
    std::optional<tools::ProjectionPreviewAction> pendingProjectionPicker;
    // Archive's gallery posters (256 px memory images): the canvas's LRU of 18
    // plus its 12 wanted ones stay cached (tools/archive_media_binding.hpp).
    gpu::LayerImageSource archiveImages{gpu::LayerImageSourceLimits{30, 48, 12 * 1024 * 1024}};
    std::unique_ptr<ArchiveService> archiveService;
    tools::ArchiveOwner* archive{};   // archiveModuleOwner's owner (Archive on the design library)
    std::optional<modules::ArchiveMediaRequest> pendingArchiveRequest; // the canvas's picker / Shelf request (archiveMediaMessage)
    gpu::ApplicationIcon applicationIcon;
    std::vector<gpu::TrayIconArt> trayIcons;
    std::string trayIconKey;
    std::unique_ptr<gpu::TrayController> tray;
    bool quitRequested{};
    core::Point mediaInsertionPoint;
    bool eventRefreshQueued{}, archiveRefreshQueued{}, stopping{}, cleaned{};
    enum class PickerOwner {none,notes,archive,reader,projection,area,logo,pointer};
    PickerOwner pickerOwner{PickerOwner::none};
    std::function<void(ApplicationFileResult)> areaPicker; // pending area dialog completion
    std::optional<modules::ArchiveMediaRequest> pendingArchivePicker;
    std::optional<core::Module> pendingModule;
    // The design library's shared overlay (confirm bar, toast, content dim) and
    // its Context; outlives every design owner (they borrow the Context).
    std::unique_ptr<tools::DesignOverlayOwner> designOverlay;
    // Display > HUD elements > Edit position and size (borrows the Context).
    std::unique_ptr<HudElementsEditor> hudElements;
    // holdDesignDensity: the density the last retract left (where the next
    // deploy starts), the held density and the layout it was derived for.
    std::optional<double> designDensityStart, heldDesignDensity;
    struct DesignDensityLayout { double width{}, height{}, scale{}, hudScale{}, contentScale{}; source::Vec2 hudOffset{}; double start{}; bool reduceMotion{}, levelHUD{};
        bool operator==(const DesignDensityLayout&) const = default; };
    std::optional<DesignDensityLayout> designDensityLayout;
    // replayDesignDensity's planes for the last four layouts (displays), and its resolutions and their time.
    struct DesignDensityPlanes { std::optional<DesignDensityLayout> layout; std::vector<core::Matrix4> entrance, exit; std::uint64_t used{}; };
    std::array<DesignDensityPlanes, 4> designDensityPlanes;
    std::uint64_t designDensityUses{}, designDensityResolves{};
    double designDensityResolveMilliseconds{};
    // openPresentation's display placement in progress (onResize leaves the density
    // to it), and the hidden traces' stand-in for that placement (targetDisplay).
    bool placingForOpen{};
    std::optional<double> designDensityAtClose; // close(): RC 139's density where it cut a deploy short
    bool designDensityRetracted{}; // a shelf drag's settled retract already derived the next start
    std::optional<double> designDensityFrameTime; // the opening's last frame (close(): where a cut deploy got to)
    std::function<void()> placementForTest;
    std::function<void()> openingFrameForTest; // the hidden idle trace: once an opening's first frame is drawn, before its window shows
    // The hidden trace's stand-in for the displays Projection's hand-off finds (projectionDisplay).
    std::function<std::optional<gpu::DisplayDescriptor>(std::uintptr_t)> projectionDisplayForTest;
    std::shared_ptr<gpu::NotesClipboard> designClipboard; // the design text fields' one clipboard
    std::unique_ptr<ModuleContrast> moduleContrast;      // the centre's contrast backdrop (SHELL-27)
    bool quitPromptOpen{};                               // the quit request is on the confirm bar
    std::uint32_t registeredMessages{};                  // registerMessage(): areas and design owners
    // The applied record's Display > Modules layout (ApplicationHost::moduleLayout).
    ehud::data::ModuleLayout moduleLayout;
    ehud::data::ModuleLayout::Shortcuts moduleShortcuts;
    std::uint64_t moduleLayoutRevision{};
    // SystemHUDView.animateEntrance: the first module of a session enters from
    // the disc centre as the HUD deploys (ModulePresentation::beginEntrance),
    // unless today's boot log keeps the centre hidden (B2c sets this before
    // open() and plays the entrance itself when the log finishes).
    bool deferDeployEntrance{};
    // The daily boot log's battery and calendar lines (published for the
    // facility area, native/facility_owner.hpp).
    modules::boot::BootLogSources bootLogSources;
    // The facility area (native/facility_owner.hpp): its modal entries (the
    // banner, canvas z 1000, and the boot log, HUDLayerOrder.bootLog 30) are
    // composed above the shared overlay. Address only; cleared with the areas.
    ModuleOwner* facilityOwner{};
    // Module adapters (registration order = construction order).
    std::unique_ptr<ModuleOwner> notesModuleOwner, notesCentreModuleOwner, shelfModuleOwner, mapModuleOwner, oemModuleOwner, readerModuleOwner, calendarModuleOwner,
        clipboardModuleOwner, archiveModuleOwner, storageModuleOwner, activityModuleOwner, eventLogModuleOwner,
        batteryModuleOwner, workModeModuleOwner, volumeModuleOwner, settingsModuleOwner, gameModuleOwner, projectionModuleOwner;
    // Factory-added module areas (registration order) and the factories that
    // returned null; the shared host they borrow outlives them.
    struct ExternalModule { std::string name; std::unique_ptr<ModuleOwner> owner; };
    std::vector<ExternalModule> externalModules;
    std::vector<std::string> absentModules;
    std::unique_ptr<AreaHost> areaHost;
    // Temporary File Shelf rows for areas ("fileShelf.mediaChoices" /
    // "fileShelf.openReference", media_assembly_module.hpp).
    std::function<std::vector<modules::NotesShelfChoice>()> areaShelfChoices;
    std::function<std::optional<std::pair<std::string,std::shared_ptr<void>>>(std::string_view)> areaShelfOpen;
    // Power page sink ("power.batteryPage"): the area's merged reading.
    power::PowerPageSink batteryPageSink;
    // Calendar reminder click -> Calendar refresh ("calendar.reminderActivation").
    std::function<void(double)> calendarReminderRefresh;
    // Source navigation with saved app shortcuts (app_shortcut_navigation.hpp).
    WatchSessionNavigation baseNavigation;
    bool navigationDirty{};
    // Display > Modules > Arrange on HUD (never saved): on, the module
    // pressed (where, whether it has lifted, the order it previews), and a
    // press Esc or arranging turning off dropped (its drags and release do nothing).
    bool arrangingModules{};
    struct ArrangeDrag {std::string module;core::Point start;bool lifted{};ehud::data::ModuleLayout preview;};
    std::optional<ArrangeDrag> arrangeDrag;
    bool swallowsArrangePress{};
    // Bottom-left ID card (native/id_card_presenter.hpp): caption leaves and
    // the desktop baseline are copied before the setup JSON is released.
    std::optional<gpu::IdCardCaptionLeaves> idCardLeaves;
    std::optional<source::SourceDesktopFrameSettings> idCardBaseline;
    std::unique_ptr<gpu::IdCardPresenter> idCard;
    bool idCardQueued{}; // an idCardMessage is posted (a feed change while concealed)
    // GPU device loss ends this run (main.cpp builds a fresh owner with a new
    // device); the HUD reopens on its last module.
    bool deviceLost{};
    std::optional<core::Module> deviceLostModule;
    // Explicit long area jobs (Media Assembly exports) on their own executor.
    std::unique_ptr<UtilityExecutor> longWork;
    // The host executors' idle worker exit (UtilityExecutor idleExit) stays
    // off: the Calendar, Reader and Archive JSON repositories and the App
    // shortcuts model bind to the first worker thread that runs their jobs
    // ("belongs to one FIFO executor") and refuse a later one, so a fresh
    // worker after an idle exit fails their next write (measured: the Calendar
    // drain at quit declined). Zero keeps one worker per executor until
    // shutdown, as before.
    static constexpr std::chrono::milliseconds utilityIdleExit{0};
    // OLE file drops on the HUD (one ShelfDropTarget registration).
    struct HudDropInbox {HWND hwnd{};double scale{1};Impl* owner{};core::Point point;std::vector<std::string>paths;std::string target;bool posted{};};
    std::shared_ptr<HudDropInbox> hudDrop{std::make_shared<HudDropInbox>()};
    bool hudDropActive{};
    ModuleOwner* dropHoverOwner{}; // area owner showing drag feedback (dropHover)
    // UI Automation root provider (lazily created on WM_GETOBJECT).
    std::unique_ptr<HudAutomation> automation;
    bool automationDirty{};
    // What decides which peers the owners list without an input event of its
    // own: the module presentation (a switch running or settled, the module
    // that accepts input), the HUD's input gate and the active module owner's
    // modal capture (a confirmation card shown or gone). refreshAutomation()
    // records what the listing saw; present() compares it once per frame, only
    // once a client asked for the root, and re-lists when it changed.
    struct AutomationInputs {
        core::Module requested{}, current{};
        std::optional<core::Module> incoming, departing;
        bool transitioning{}, moduleInput{}, hudInput{}, modal{}, notesMenu{};
        const ModuleOwner* active{};
        bool operator==(const AutomationInputs&) const = default;
    };
    AutomationInputs automationInputs();
    AutomationInputs listedAutomation;
    // Settings link/update page and Storage Settings opened after the HUD closes.
    std::optional<std::string> pendingLink;
    std::uint64_t linkRequests{}; // hidden runs: links that would have opened (never opened)
    bool pendingStorageSettings{};
    bool afterCloseQueued{}; // afterCloseMessage posted (finishConcealment inside a request)
    // Activity telemetry for the Power charge metric (OverlayController.reconcileChargeMetricTelemetry).
    std::unique_ptr<modules::ActivityTelemetryLink> activityTelemetry;
    // System animation preference (SPI_GETCLIENTAREAANIMATION), folded into
    // the effective reduce-motion value without changing the saved preference.
    bool systemAnimationsOff{};
    unsigned hostChecks{}; // hidden coverage: host integration checks
    // Center logo (HUDSourceWatchView.setDesktopCenterLogo): the applied
    // choice:revision key, the EndfieldText/EndfieldTextGlow nodes, the
    // registered "desktop.center-logo" revision and, without the ID card
    // presenter, the desktop baseline the logo overrides.
    std::string centerLogoKey, centerLogoMainID, centerLogoGlowID;
    std::uint64_t centerLogoGeneration{}, centerLogoTextureRevision{}, logoImportGeneration{};
    bool centerLogoBound{}, centerLogoRetire{}, centerLogoRetry{};
    UtilityExecutor::Route centerLogoRoute{}, logoImportRoute{};
    std::optional<source::SourceDesktopFrameSettings> desktopBaseline;
    std::optional<LogoImport> pendingLogoImport, pendingPointerImport;
    // Display > Pointer: the applied style:revision:click key and its decode.
    std::string pointerKey;
    std::uint64_t pointerGeneration{}, pointerImportGeneration{};
    bool pointerRetry{};
    UtilityExecutor::Route pointerRoute{};
    // Theme color (ChooseColorW from a private notice) and the clock gesture.
    gpu::ProfilePickerSession themeColorSession;
    bool themeColorQueued{}, themeColorDismissed{}, clockSwipeConsumed{};
    double clockSwipe{}, clockSwipeTime{-1};
    std::uint64_t colorRequests{}, logoRequests{}, pointerRequests{}; // hidden coverage: dialogs requested (never opened)
    std::string hudDisplayID; // persistent ID of the display the HUD covers
    // Publication.
    struct PublishedEntry{gpu::LayerScene*scene;std::uint64_t content,resources;const gpu::DrawObject*after;std::size_t count;const gpu::PlaneAlphaMask*cut;};
    std::vector<gpu::LayerCompositionEntry> ordered;
    std::vector<PublishedEntry> published;
    // The published entries of the current and incoming modules (the Mac
    // moduleContent.layer the confirm dim blurs and darkens) within `ordered`.
    std::size_t moduleEntryBegin{}, moduleEntryCount{};
    std::vector<const ModuleOwner*> appendedOwners;
    std::uint64_t publishedNotesRevision{};
    // Session settings and environment.
    WatchSessionEnvironment environment{{1280,800},true,true,true,false,{}};
    WatchSessionSettings settings;
    ehud::data::Settings configuration{ehud::data::Settings::defaults()};
    std::optional<ehud::data::Settings> appliedConfiguration;
    bool configurationPending{}, configurationFullRequired{}, configurationPartialApplied{};
    std::uint64_t configurationFullApplies{}, configurationDragApplies{};
    ModuleAppearance moduleAppearance;
    double canvasOpenedAt{}, canvasClosedAt{}, canvasCapturedOpacity{1};
    bool concealedBroadcast{true}; // overlayConcealed was delivered for the current closed state
    // The ONE host time (ModuleRegistry::hostTime, HostClock). Every owner,
    // deadline, utility completion, message, pointer/key event and coverage
    // step receives hostTime(sample) at the moment of the call: the sample
    // clamped to the latest time any owner was handed, so a time an owner
    // read inside a callback, or a nested message's later sample, is never
    // followed by an earlier one. now() samples the shared monotonic clock
    // (visible) or the latest synthetic time presented or broadcast (hidden
    // verification, never the wall clock) and clamps it the same way; inside
    // these member functions it hides the raw app::now().
    double hiddenClock{};
    double hostTime(double sample) noexcept { return registry.hostTime(sample); }
    double now() { return hostTime(visibleMode() ? endfield::app::now() : hiddenClock); }
    double areaClock() { return now(); }
    gpu::DesktopBackdropState backdropState{0,0,true,false,.75,.63,0};
    // System overlay lifecycle (Mac AppDelegate + OverlayController policy).
    core::SystemOverlayLifecycle lifecycle;
    std::optional<std::int64_t> lifecycleOpening, lifecycleClosing;
    // The Shelf drag presentation's exit / entrance awaiting its end (drag tokens).
    std::optional<std::int64_t> shelfRetracting, shelfRestoring;
    bool switchPresented{}; // the last drawn frame was inside a module switch (present())
    bool settingsLoaded{}, launchPending{};
    std::unique_ptr<ModuleOwner> clockAutomation;            // the desktop clock's UIA buttons (no drawing, no input)
    // HUDSourceWatchView's accessibility buttons: one per bound desktop button,
    // the red power button, the profile card and the two scroll buttons.
    struct NavigationSlot {
        enum class Kind : std::uint8_t { entry, quit, profile, scroll, logo };
        Kind kind{};
        std::vector<std::string> ids; // source button(s) whose hits frame and press it
        int direction{};              // scroll: -1 up, 1 down
    };
    std::unique_ptr<ModuleOwner> navigationAutomation;
    std::vector<NavigationSlot> navigationSlots;               // rebuilt on content events
    std::vector<gpu::WatchAppearanceEntry> navigationEntries;  // last bound navigation (titles of saved apps)
    std::string profileCardRoot;
    std::vector<std::string> profileCardButtons;
    std::uint64_t navigationBindingChanges{};
    std::set<std::string, std::less<>> quitButtons;
    bool sessionEnded{};
    std::unique_ptr<LoginItemRegistration> loginItem;
    // SystemEventRecorder: OS/state transitions into the production Event Log.
    std::unique_ptr<core::ApplicationEventRecorder> eventRecorder;
    void recordDisplays();
    void recordBattery();
    // AppDelegate.suspend/resume: system sleep, display sleep and session
    // switch/lock force-close the HUD; summons wait until every reason ends.
    enum class Suspension : unsigned { system = HostEvent::suspendSystem, display = HostEvent::suspendDisplay, session = HostEvent::suspendSession };
    unsigned suspensions{};
    void suspend(Suspension, double time);
    void resume(Suspension, double time);
    void* displayNotification{};
    // GUID_CONSOLE_DISPLAY_STATE {6FE69556-704A-47A0-8F24-C28D936FDA47}.
    static constexpr GUID consoleDisplayState{0x6fe69556,0x704a,0x47a0,{0x8f,0x24,0xc2,0x8d,0x93,0x6f,0xda,0x47}};
    bool sessionNotification{};
    std::string loginStatus, shortcutStatus;
    void refreshExternalStatus();
    // Owner-specific calls outside the registry's broadcast/routing chains
    // (service completions, OS notifications, picker/actions) share the same
    // failure isolation: a production failure disables only that module.
    template <class F> void isolate(const std::unique_ptr<ModuleOwner>& owner, const char* operation, F&& f) {
        if (owner && registry.contains(*owner)) { (void)registry.guard(*owner, std::forward<F>(f), operation); return; }
        f();
    }
    // Services published by a module area (Power, updates, app shortcuts)
    // run under that area owner's isolation; a disabled area's
    // service is skipped (false).
    ModuleOwner* serviceOwner(std::string_view key) const noexcept;
    // The owner of the module area constructed under `name` (powerCharge, nowPlaying, ...).
    ModuleOwner* externalOwner(std::string_view name) const noexcept;
    template <class F> bool isolateService(std::string_view key, const char* operation, F&& f) {
        if (auto* owner = serviceOwner(key)) return registry.guard(*owner, std::forward<F>(f), operation);
        f(); return true;
    }
    // Projection is a host workspace on the HUD window, not a module owner:
    // its calls share the registry's failure isolation through one slot. A
    // production failure closes Projection without animation (the HUD stays
    // closed) and leaves it unavailable for this run, like a disabled module.
    std::unique_ptr<ModuleOwner> projectionIsolation;
    unsigned projectionDepth{};
    bool projectionBroken{};
    bool projectionShown() const noexcept { return projection && !projectionBroken && projection->presented(); }
    bool projectionAvailable() const noexcept { return !projectionBroken && (!projectionIsolation || registry.enabled(*projectionIsolation)); }
    template <class F> bool projectionCall(const char* operation, F&& f) {
        if (!projection || projectionBroken) return false;
        bool succeeded = true;
        ++projectionDepth;
        try {
            if (projectionIsolation && registry.contains(*projectionIsolation)) succeeded = registry.guard(*projectionIsolation, std::forward<F>(f), operation);
            else f();
        } catch (...) { --projectionDepth; throw; }
        --projectionDepth;
        if (!succeeded) projectionBroken = true;
        // The outermost call tears down (a nested failure leaves the outer call's workspace alive).
        if (projectionBroken && projectionDepth == 0) projectionFailed();
        return succeeded && !projectionBroken;
    }
    void projectionFailed();
    LiveProbe probe;
    std::unique_ptr<MemoryTrace> memoryTrace;
    // ENDFIELDHUD_MEMORY_TRACE's lifecycle rows (opened, close request,
    // closed, transition deadline, quit): production, or the hidden idle
    // trace, which keeps them in memory (never written) to check them.
    bool memoryTraceRows{};
    bool lifecycleTraced() const noexcept { return memoryTrace && (production() || memoryTraceRows); }
    std::unique_ptr<ModuleFailureLog> failureLog; // ApplicationOptions::moduleFailureLog
    void recordModuleFailure(const ModuleFailure&) noexcept;
    void startFailed(std::string_view name, const std::exception&) noexcept; // a production start site's catch
    std::unique_ptr<StartupTrace> startupTrace;
    bool startupTraceWritten{};
    std::unique_ptr<FrameTrace> frameTrace;
    bool frameTraceWritten{}, frameTraceHasBaseline{}, frameTracePointer{}, frameTraceWheel{}, floatingBarEditing{};
    std::array<double, LiveProbe::count> frameTraceStageBaseline{};
    double diagnosticStart{};
    bool diagnosticEditing{}, diagnosticFinished{};
    // Fixed WM_APP routes (unchanged from the preview) and the service generation.
    static constexpr UINT idCardMessage=WM_APP+234,prewarmMessage=WM_APP+240,themeColorMessage=WM_APP+239,hudDropMessage=WM_APP+236,eventChangedMessage=WM_APP+194,utilityMessage=WM_APP+195,mediaPickerMessage=WM_APP+196,
        sharedMediaMessage=WM_APP+223,archiveChangedMessage=WM_APP+224,archiveMediaMessage=WM_APP+221,systemServiceMessage=WM_APP+225,clipboardChangedMessage=WM_APP+226,
        readerChangedMessage=WM_APP+227,readerActionMessage=WM_APP+228,projectionActionMessage=WM_APP+229,projectionDropMessage=WM_APP+230,
        calendarChangedMessage=WM_APP+232,audioMessage=WM_APP+233,afterCloseMessage=WM_APP+241,trayMessage=WM_APP+210,summonHookMessage=WM_APP+0x2C0;
    // ApplicationHost::registerMessage range for module areas.
    static constexpr UINT areaMessageFirst=WM_APP+0x1000,areaMessageLimit=0x3000;
    static constexpr UINT_PTR serviceGeneration=1;
    // Reserved source activation numbers for the desktop QuitBtn/close nodes.
    static constexpr std::uint64_t quitAction = ~std::uint64_t{0} - 1, closeAction = ~std::uint64_t{0} - 2;
};
} // namespace endfield::app
