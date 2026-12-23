#pragma once
// EndfieldHUD module-owner interface and registry.
//
// Every HUD module (Notes, File Shelf, Clipboard, Volume, Event Log, Work Mode,
// Power, Settings, Storage, Activity Monitor, Reader, Calendar, Map, Minigame,
// Archive, and later Now Playing, Media Assembly, Profile, Account Linking,
// App shortcuts) joins the single Application owner through ONE ModuleOwner.
// The Application constructs the module's owner object, wraps it in a
// ModuleOwner adapter and calls ModuleRegistry::add(). From then on the module
// automatically receives every shared event; none can be silently skipped:
//
//   resize(metrics)                     window/DPI change (zero-size while hidden)
//   setAppearance(appearance, time)     language, theme, accent, reduce-motion,
//                                       ambient and low-power (one event, no poll)
//   setOverlayVisible(true, time)       HUD opening
//   overlayClosing(time)                HUD closing: input stops at once (no
//                                       synthetic release); content that leaves
//                                       with the close stays drawn and finishes
//                                       its motion, and its full deactivation
//                                       waits for hostEvent overlayConcealed or
//                                       overlayRetracted (the hidden HUD)
//   update(frame)                       once per presented frame, after Notes,
//                                       with the source center plane, chrome
//                                       settings, module presentation and opacity
//   prewarm(frame)                      once, while the HUD is still closed and
//                                       idle after launch (launch prewarm)
//   requiresFrames(time)                finite animation demand on the shared clock
//   nextWakeTime(now) / deadline(time)  one shared waitable timer; no module timer
//   upload / entries(module) / floatingEntries / topEntries / modalEntries / collected
//                                       one LayerComposition, ordered by the owner
//   release(renderer)                   GPU release, reverse registration order
//   covers / pointerLocked / capturesPointer|Wheel|Keys / pointer / wheel /
//   key / filterKey / message           input, routed by ModuleRouting priority
//   focus(bool, time)                   keyboard focus gained/lost
//   releasesSelection(time)             may the selected module be switched away?
//   finishEditing(time)                 commit text transactions before close
//   flush(time)                         bounded durable drain at quit/session end
//   hostEvent(event, time)              application broadcasts (HostEvent below)
//   coverage(step)                      hidden coverage steps (ModuleCoverage below)
//   elementEntries()                    the HUD elements on the top layer, above
//                                       pinned Notes (alert tags, Sanity, power bar)
//   topMenuEntries()                    above the top layer (a pinned note's
//                                       formatting menu)
//   drop(paths, point, time)            a file drop on the HUD while this owner
//                                       presents the selected module (the host's
//                                       one OLE drop target; copy effect only)
//   dropHover(paths, point, time)       drag feedback over that module while a
//                                       file drag is in progress (nullopt ends it)
//   cursorAt(point)                     pointer cursor over an open projected
//                                       text editor (the I-beam; below)
//   automationRefresh / automationCount / automationChild /
//   automationFromPoint / automationDisconnect / automationModule
//                                       UI Automation fragments under the HUD
//                                       window's root provider (below)
//   residency()                         memory trace only: what the owner
//                                       keeps resident beyond the shared
//                                       raster cache and renderer (below)
//
// Threading: every method runs on the Application's UI thread. Owners use the
// shared UtilityExecutor for file work and the shared frame clock for motion;
// they must not create timers, threads or polling loops. Warm frames must not
// allocate. Each call is isolated: when ModuleRegistry isolates failures, an
// exception disables only that owner (its entries disappear, input skips it,
// its GPU resources are still released) and is logged without user content.
// Essential owners (Notes, which owns module selection and the TSF manager)
// are never isolated: their failure ends the run as before.
//
// Host broadcasts (hostEvent, below) carry everything else an owner may need
// from the Application without a host edit: shared utility completions, audio
// publications, the end of a close, suspend/resume, clock/time-zone and system
// setting changes, display topology, application activation, preference
// changes and an accepted quit.
//
// ---------------------------------------------------------------------------
// Adding a module area (stage-2 contract; no shared file is edited)
// ---------------------------------------------------------------------------
//   1. Owner adapter. In windows/app/areas/<area>_module.{hpp,cpp} write a
//      ModuleOwner over the area's owner object (pattern: app/application_
//      modules.cpp). Forward exactly the events above; return the HUD modules
//      it draws from presents() (the first registered presenter of a module
//      wins, so an area cannot take over a built-in module); report a stable
//      camelCase name() equal to its registered name; choose
//      ModuleRouting priorities relative to the built-in owners (they use
//      0...19: Notes pointer/key 1, modal captures 0...6) - areas normally use
//      20...99, equal priorities keep registration order. Override hostEvent()
//      for the broadcasts it needs and coverage() for hidden coverage (6).
//   2. Factory. Declare in that header and define in the .cpp
//        std::unique_ptr<endfield::app::ModuleOwner>
//        <namespace>::<area>Module(const endfield::app::ApplicationModuleContext&);
//      It runs once on the UI thread after every built-in owner exists and
//      returns null to leave the module absent. The context
//      (app/application.hpp) carries the mode (production, development preview
//      or hidden coverage), the shared rasterizer, HWND, UtilityExecutor,
//      versioned data root, Notes' TSF manager/client, metrics, clock,
//      invalidate, Event Log record, verified package resources and, in hidden
//      coverage, a NEW per-area coverage root plus declared fixtures. Its
//      `host` (app/application_host.hpp) gives the remaining shared services
//      (renderer, settings, appearance, SystemServices, AudioRuntime, Work Mode,
//      shared media broker, Event Log recorder), host actions (select or open a
//      module, close the HUD, update preferences, the shared file dialog, a
//      private WM_APP message routed to message()) and a typed directory for
//      area-to-area services. Production failures in a factory or any owner
//      call disable only that area.
//   3. Library and registration. In windows/cmake/modules/<area>.cmake build
//      the adapter into a library linking the area's owner libraries,
//      hud_module_registry (headers of app/) and hud_utility when it calls the
//      UtilityExecutor (ApplicationHost needs no link), then register it
//      (fragments load in sorted order;
//      a GLOBAL property needs no helper, so the fragment may sort before or
//      after app.cmake):
//        if(WIN32)
//          set_property(GLOBAL APPEND PROPERTY EHUD_APP_AREAS
//            "<name>|<library target>|<header relative to windows/>|<qualified factory>")
//        endif()
//      A fifth field "|coverage" registers a test-only area (hidden coverage
//      only; never linked into EndfieldHUD.exe). app.cmake generates, once all
//      fragments are read, the translation units behind
//      app/application_areas.hpp: EndfieldHUD.exe (app/main.cpp) and the
//      development harness (tools/watch_session_preview.cpp) append every
//      registered factory to ApplicationOptions::modules and link the listed
//      libraries. Nothing in app/ or tools/ is edited per area.
//   4. Runtime inputs. Declare packaged files from the same fragment with
//        ehud_app_resource(<id> file|directory <absolute source> <relative destination>)
//      (written after all fragments). The factory resolves them with
//      context.resource(id): the SHA-256 verified package in production, and
//      in hidden coverage the staged package of the same build (passed to the
//      harness with --package; empty without it, as in development previews).
//      Coverage-only fixtures (windows/tests/fixtures/...) are declared with
//        set_property(GLOBAL APPEND PROPERTY EHUD_APP_AREA_FIXTURES "<id>|<absolute path>")
//      and resolved with context.fixture(id) in hidden coverage only.
//   5. Lifetime. Owners are registered after the built-in owners in
//      registration order, receive every shared event automatically, are
//      released (GPU) in reverse order and destroyed before the built-in owners
//      (they may borrow Notes' TSF manager), all before the UtilityExecutor,
//      the AudioRuntime and the HWND. Never create a timer, thread or polling
//      loop: use nextWakeTime()/deadline(), requiresFrames(), hostEvent() and
//      the UtilityExecutor; warm frames must not allocate.
//   6. Hidden coverage. watch_session_preview --module-coverage (and the
//      application_owner_coverage CMake test, which adds --package) constructs
//      every registered area in ApplicationAreaMode::hiddenCoverage. Inside the
//      combined module cycles each presented module is selected and rendered
//      like a built-in one (its raster usage must repeat exactly across the
//      three cycles: bounded caches) and coverage() is called with that
//      module; once per cycle every area also receives coverage() without a
//      module. Given the staged package the factory must return an owner in
//      hidden coverage, with synthetic providers instead of OS services. Use
//      ModuleCoverage::present/drain/project/message/check with synthetic
//      inputs from the coverage root and fixtures only: never real user data,
//      clipboard, audio, accounts, installed apps, startup entries or the
//      registry. Coverage runs on a synthetic clock (context.clock and
//      host->now() follow it): never SendMessage to the HUD HWND or read the
//      wall clock there, and drain the UtilityExecutor with drain(). The
//      harness additionally audits every area owner: constructed, resized,
//      appearance, open/close, frames, upload, the host broadcasts and exactly
//      one release, and the CMake test checks every registered name reported.
#include "app/fatal_stage.hpp"
#include "app/module_failure_log.hpp"
#include "app/overlay_host.hpp"
#include "core/localization.hpp"
#include "core/module_presentation.hpp"
#include "core/source_desktop_chrome.hpp"
#include "native/layer_scene.hpp"
#include <array>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <typeinfo>
#include <vector>

namespace endfield::native { class Renderer; }
// UI Automation provider interfaces (uiautomationcore.h), used by pointer only.
struct IRawElementProviderFragment;
struct IRawElementProviderFragmentRoot;

namespace endfield::app {
struct ModuleAppearance {
    core::Language language{core::Language::english};
    bool dark{true};
    std::array<double, 4> accent{};     // effective accent: dark ? configured : black-blend .35; alpha 1
    std::array<double, 3> accentSRGB{}; // configured accentHex
    bool reduceMotion{}, ambient{true}, lowPower{};
    // Display > TODO note text size: the desktop TODO cards' items (Notes).
    double todoTextSize{11};
    bool operator==(const ModuleAppearance&) const = default;
};
// The pointer cursor an owner asks for (ModuleOwner::cursorAt).
enum class ModuleCursor : std::uint8_t {
    source, // the original Endfield cursor (SourceCursor)
    text,   // the system I-beam over an open projected text editor
    // The redesign's grab cursors (Settings module grip, Map): original drawn
    // cursors embedded in EndfieldHUD.exe (LIBRARY-DESIGN.md Q6/R9,
    // app/overlay_host.hpp OverlayCursor); the source cursor where the
    // process has none (the development harness).
    openHand, closedHand
};
// What an owner keeps resident outside the shared LayerRasterizer cache and
// the Renderer's own textures (ModuleOwner::residency): decoded images and
// frames, documents and their models, private caches, its own GPU devices or
// textures, and the threads it keeps alive (each worker it started and has
// not joined). Diagnostics only; zero means "not reported".
struct ModuleResidency {
    std::uint64_t cpuBytes{}, gpuBytes{};
    std::uint32_t threads{};
    bool operator==(const ModuleResidency&) const = default;
};
struct ModuleFrame {
    const core::Matrix4& center;
    const core::source::DesktopChromeSettings& chrome;
    const core::ModulePresentationSample& presentation;
    float opacity{};
    double time{};
    bool focused{};
    bool inactiveArtwork{}; // optional launch-idle artwork only, never show or activate
};
// How the Application applies a consumed pointer event to the source session:
// whether the HUD pointer/lock environment updates even when unhandled, whether
// it includes the aggregated pointerLocked() state, and whether pointer capture
// follows only the left button (Map, Minigame).
struct PointerPolicy {
    bool alwaysUpdateEnvironment{true}, updatesPointerLock{true}, leftButtonCaptureOnly{};
};
// Lower numbers route first; noRoute excludes the owner from that chain. The
// capture chains run before the floating Notes layer; the main chains follow.
struct ModuleRouting {
    static constexpr int noRoute = -1;
    int pointerCapture{noRoute}, pointer{noRoute};
    int wheelCapture{noRoute}, wheel{noRoute};
    int keyCapture{noRoute}, key{noRoute};
    int filterKey{noRoute}, message{noRoute};
    int finishEditing{noRoute}, flush{noRoute};
    PointerPolicy pointerPolicy;
    bool filterRequiresOwnerTarget{};   // only keys queued for the HUD HWND/children
    bool messageRetriesPendingModule{}; // a consumed message may complete a deferred switch
    bool messageRetriesPendingClose{};  // a consumed message may complete a deferred close
    bool wheelRefreshesPointerLock{}, deadlineRefreshesPointerLock{};
};

// Application broadcasts delivered to every enabled owner in registration
// order (ModuleRegistry::broadcast). hostEvent() returns true when the owner's
// artwork changed so the host presents one frame.
struct HostEvent {
    enum class Kind : std::uint8_t {
        utilityCompleted,      // the shared UtilityExecutor drained: completions ran, queue capacity is free
        audioChanged,          // the shared AudioRuntime adopted a publication (flags: Audio bits)
        overlayConcealed,      // the HUD finished closing (or was force-concealed) and is hidden
        overlayRetracted,      // a File Shelf drag's retract hid the HUD, which stays presented
                               // (no overlayConcealed): the hidden HUD ends what its close left
                               // playing, as for overlayConcealed (Mac stopMotionForConcealment)
        suspended, resumed,    // sleep, display off or session lock began / every such reason ended (flags: Suspension reason)
        timeChanged,           // WM_TIMECHANGE: wall clock or time zone
        systemSettingsChanged, // WM_SETTINGCHANGE: theme, locale, work area, ...
        displaysChanged,       // display topology or resolution
        applicationActivated, applicationDeactivated, // WM_ACTIVATEAPP
        settingsChanged,       // the applied preference record (ApplicationHost::settings()) changed
        quitting,              // quit or session end accepted, before the flush chain (a failed save may cancel a quit)
        count
    };
    enum Audio : std::uint32_t { audioSnapshot = 1, audioVolume = 2, audioApplications = 4, audioDevices = 8 };
    enum Suspension : std::uint32_t { suspendSystem = 1, suspendDisplay = 2, suspendSession = 4 };
    Kind kind{};
    std::uint32_t flags{};
};
std::string_view hostEventName(HostEvent::Kind) noexcept;

// One hidden-coverage step (ApplicationAreaMode::hiddenCoverage only). The
// harness owns the synthetic clock; every helper runs on the UI thread.
struct ModuleCoverage {
    std::optional<core::Module> module; // presented module selected for this step; nullopt: per-cycle area step
    unsigned cycle{};                    // 0...2 combined module cycles
    double time{};                       // synthetic coverage time of the step
    std::function<void(double)> present; // present one hidden frame at that (non-decreasing) time
    std::function<void()> drain;         // finish queued UtilityExecutor work, then broadcast utilityCompleted
    // A point on `module`'s width x height point canvas (top-left origin) ->
    // logical client point through the current module plane; empty without a
    // module or when the point does not project.
    std::function<std::optional<core::Point>(core::Point, double width, double height)> project;
    std::function<void(bool, std::string_view)> check; // counted assertion; throws on failure
    // Routes a native message (e.g. an ApplicationHost::registerMessage id)
    // through the owners' message() chain exactly as the host routes a WM_APP
    // notice, but on the coverage clock; true when an owner consumed it. Do not
    // SendMessage to the HWND in coverage: the real route reads the wall clock.
    std::function<bool(std::uint32_t message, std::uintptr_t wParam, std::intptr_t lParam)> message;
    // A timed action only the area can reach (a first visit inside its own
    // step): one row of the report's actionTiming, with the host's keys
    // (module, action, ran, the *Ms timings, pagesBuilt, rasterizations, ...).
    std::function<void(ehud::data::Json)> timing;
    // The entries were composed in the last presented frame on the HUD's top
    // layer: after every floating entry (pinned notes last), before every
    // area's modal card (the Sanity recovery menu, Mac b58f2e0).
    std::function<bool(std::span<const native::LayerCompositionEntry>)> drawsOnTop;
};

class ModuleOwner {
public:
    virtual ~ModuleOwner() = default;
    virtual std::string_view name() const noexcept = 0;
    virtual ModuleRouting routing() const noexcept { return {}; }
    virtual bool essential() const noexcept { return false; }
    // HUD modules whose center content this owner draws (Settings draws four).
    virtual bool presents(core::Module) const noexcept { return false; }

    virtual void resize(const ClientMetrics&) {}
    virtual void setAppearance(const ModuleAppearance&, double) {}
    virtual void setOverlayVisible(bool, double) {}
    // Default for owners with nothing to leave with the close: cancel and hide
    // at once. Design owners keep drawing until the hidden HUD instead
    // (tools::DesignOwnerCore::overlayClosing).
    virtual void overlayClosing(double time) { cancelInteraction(time); setOverlayVisible(false, time); }
    virtual void update(const ModuleFrame&) {}
    // Launch prewarm (Mac AppDelegate prewarmDesktop): once for the first page,
    // while the HUD is still closed (setOverlayVisible(false) state) and the
    // run is idle after launch, with the first opening's frame (the selected
    // module's presentation, opacity 0). An owner may do its bounded
    // first-update work here (fixed layout, bundled artwork decode, text
    // shaping, a bounded executor job) so the first opening frame does not;
    // it must not present, open OS providers, start motion or change state
    // the user can observe. A few design pages also receive a single
    // inactiveArtwork request at idle to prepare static artwork only.
    // Default: nothing. Built-in owners whose previews
    // live in an area (Notes, Shelf, Map, Reader, Calendar, Minigame, ...)
    // forward a preview member
    //   void prewarm(const core::Matrix4& center, const core::source::DesktopChromeSettings&,
    //                const core::ModulePresentationSample&, double time);
    // as soon as the preview declares it (app/application_modules.cpp detects
    // it at compile time; no host edit needed).
    virtual void prewarm(const ModuleFrame&) {}
    virtual bool requiresFrames(double) const { return false; }
    virtual std::optional<double> nextWakeTime(double) const { return {}; }
    virtual bool deadline(double) { return false; } // true: artwork changed

    virtual void upload(native::Renderer&) {}
    virtual std::span<const native::LayerCompositionEntry> entries(core::Module) { return {}; }
    virtual std::span<const native::LayerCompositionEntry> floatingEntries() { return {}; }
    // The HUD elements on the top layer (Mac 11128791, SystemHUDView topPlane):
    // composed after the pinned Notes and before every topEntries(), so pinned
    // notes, the clock, the close hint, the alert banner and module controls
    // draw under them. The host composes the facility alert tags first, then
    // the title (its own), then the other owners' (the Sanity gauge), then
    // the power bar. Posed with the core plane.
    virtual std::span<const native::LayerCompositionEntry> elementEntries() { return {}; }
    // The HUD's top layer (Mac SystemHUDView topPlane, b58f2e0): composed after
    // the HUD elements and before the areas' modal cards, so the clock, the
    // footer, the alert banner and pinned notes never cover it. The owner
    // poses it with the core plane (the HUD elements placement strip and its
    // marks, the Sanity recovery menu).
    virtual std::span<const native::LayerCompositionEntry> topEntries() { return {}; }
    // Above every topEntries() (Mac notesMenuPlane): a pinned note's
    // formatting menu stays on top of the HUD elements and their editor.
    virtual std::span<const native::LayerCompositionEntry> topMenuEntries() { return {}; }
    virtual std::span<const native::LayerCompositionEntry> modalEntries() { return {}; }
    virtual void collected(native::Renderer&) {}
    virtual void release(native::Renderer&) {}

    virtual bool covers(core::Point) const { return false; }
    // A meter wins over empty canvas space, never over a visible control.
    virtual bool controlCovers(core::Point p) const { return covers(p); }
    // The owner's HUD element on the top layer (elementEntries: an alert tag
    // control, the Sanity gauge, the power bar) is under the point. The host
    // routes such a press, release and hover to this owner before the other
    // owners (only an open menu, pop-over or confirm bar comes first), and
    // nothing under the element hovers (Mac 11128791).
    virtual bool elementCovers(core::Point) const { return false; }
    // The installed screen runs under the source shell's Storage and Activity
    // Monitor plates (Mac HUDDesignCanvas.drawsUnderShellPlates, 94716dfe):
    // the host cuts those plates' contours out of the centre and its contrast.
    virtual bool drawsUnderShellPlates() const noexcept { return false; }
    virtual bool pointerLocked() const { return false; }
    virtual bool capturesPointer() const { return false; }
    virtual bool capturesWheel() const { return false; }
    virtual bool capturesKeys() const { return false; }
    virtual bool suppressesKeyFilters() const { return false; } // modal capture of raw keys
    virtual bool pointer(const PointerEvent&, double) { return false; }
    virtual bool wheel(const WheelEvent&, double) { return false; }
    virtual bool key(const KeyEvent&, double) { return false; }
    virtual bool filterKey(const NativeMessage&) { return false; }
    virtual bool message(const NativeMessage&, double) { return false; }
    virtual void focus(bool, double) {}
    virtual void cancelInteraction(double) {}

    virtual bool releasesSelection(double) { return true; }
    virtual bool finishEditing(double) { return true; }
    virtual bool flush(double) { return true; }

    virtual bool hostEvent(const HostEvent&, double) { return false; } // true: artwork changed
    virtual void coverage(ModuleCoverage&) {}                          // hidden coverage only

    // File drop on the HUD (Mac SystemHUDView.performDragOperation). The host
    // owns the window's one OLE drop target; while this owner presents the
    // selected module and the HUD accepts input, a copy drop inside the client
    // area is offered here after the COM callback returned (UTF-8 absolute
    // paths, logical client point). True when the owner took the drop.
    virtual bool drop(std::span<const std::string>, core::Point, double) { return false; }
    // Drag feedback while a file drag is over the HUD and this owner presents
    // the selected module (Mac draggingUpdated -> acceptsAppShortcutDrop ->
    // beginExternalDrag/endExternalDrag): the dragged UTF-8 paths (decoded
    // once per drag from CF_HDROP) and the logical client point; nullopt on
    // leave, cancel or after the drop. True when a drop there would be taken
    // (the host then offers DROPEFFECT_COPY, else NONE). Owners only flip
    // their own drop-target state and request a frame (no file reads, focus
    // or navigation).
    virtual bool dropHover(std::span<const std::string>, std::optional<core::Point>, double) { return true; }

    // Pointer cursor (Mac HUDSourceWatchView.refreshSourceCursor): the HUD
    // shows the original source cursor everywhere except over an OPEN
    // projected text editor, where HUDProjectedTextView.projectedCursor
    // answers the system I-beam (the editor must be editable or selectable
    // and the logical client point must fall inside its projected field;
    // the Mac has no resize or other per-control cursors), and where a
    // redesigned canvas asks for its grab hands (SystemHUDView.designCursor:
    // the Settings > Modules grip, the Map; ModuleCursor). The host asks
    // from WM_SETCURSOR (each pointer move over the client area, and once
    // after a handled pointer or key event so an editor opened or closed
    // under a still pointer updates), in the pointer routing order:
    // an owner whose capturesPointer() is true answers for every point;
    // otherwise the first owner of the pointer chain that answers, or that
    // covers() the point, decides; nothing answering keeps the source
    // cursor. It must NOT allocate, change state, call the OS or the
    // clock: compare the point with the open field's projected quad (e.g.
    // the four corners of its canvas rect through the module plane).
    // nullopt: no opinion at this point (the default). Built-in owners whose
    // previews live in an area forward a preview member
    //   bool textCursorAt(core::Point logicalClient) const noexcept;
    // as soon as the preview declares it (NotesPreview, ArchivePreview,
    // CalendarPreview, WorkModePreview; detected at compile time in
    // app/application_modules.cpp, no host edit needed).
    virtual std::optional<ModuleCursor> cursorAt(core::Point) const { return std::nullopt; }

    // UI Automation (UIA). The HUD window answers WM_GETOBJECT with one root
    // provider (IRawElementProviderFragmentRoot, hosted by the HWND). Every
    // enabled owner with fragments appears under it as one group, in
    // registration order; `root` is that owner's group, stable for the
    // owner's registration: use it as the fragments' parent and fragment root.
    // automationRefresh runs on content events (after an owner call reported
    // changed artwork, module selection, opening and closing, and once a
    // module switch settled or the active module's accept-input changed:
    // ModulePresentationSample::acceptsModuleInput, capturesPointer() of the
    // owner presenting the requested module), never every frame; true when
    // the owner's child set or order changed (the host then raises
    // StructureChanged). automationChild/automationFromPoint return
    // AddRef'd fragments (HRESULTs as long; screen pixels for the hit test,
    // null out for none). automationDisconnect disconnects every fragment
    // (HUD hidden, owner removed); the next refresh may connect new ones.
    // Hit tests ask owners whose capturesPointer() is true first (a modal
    // card or menu hides the controls beneath it), then the others in
    // reverse registration order. Keyboard focus: the root's and the
    // groups' GetFocus return the fragment that reports
    // UIA_HasKeyboardFocusPropertyId true (modal owners first, a bounded
    // walk of each owner's fragments and their children); an owner raises
    // UIA_AutomationFocusChangedEventId on its own fragment when its focus
    // moves while UiaClientsAreListening() (the host never raises it for
    // an owner, so nothing is announced twice).
    virtual bool automationRefresh(IRawElementProviderFragmentRoot*) { return false; }
    virtual std::size_t automationCount() const { return 0; }
    virtual long automationChild(std::size_t, IRawElementProviderFragment** out) const { if (out) *out = nullptr; return 0x80070057L; } // E_INVALIDARG
    virtual long automationFromPoint(double, double, IRawElementProviderFragment** out) const { if (out) *out = nullptr; return 0; }
    virtual void automationDisconnect() noexcept {}
    // UI Automation group caption for an owner that presents no HUD module
    // (none: "EndfieldHUD"), e.g. the Power navigation entry of powerCharge.
    virtual std::optional<core::Module> automationModule() const noexcept { return std::nullopt; }

    // Memory trace (watch_session_preview --memory-trace, EndfieldHUD.exe
    // with ENDFIELDHUD_MEMORY_TRACE=1): resident bytes and live threads this
    // owner holds beyond the shared raster cache (attributed per owner by the
    // host) and the shared renderer. Called only at diagnostic stages, never
    // per frame; must not allocate large buffers, block or call the OS
    // beyond reading its own counters. Default: nothing reported.
    virtual ModuleResidency residency() const { return {}; }
};

// The ONE host time (app/application.cpp): every owner call, deadline,
// utility completion, message, pointer/key event and coverage step receives
// a sample clamped to the latest time any owner was already handed. Owners
// require non-decreasing times (their scenes need() them); a nested message
// dispatched inside an owner call, or an owner reading the host clock inside
// a callback, can hand out a later time than the host's own earlier sample,
// so the host clamps at every hand-off instead of reusing a stale sample.
class HostClock final {
public:
    // A finite sample at or after every earlier hand-off is returned as is;
    // an earlier or non-finite one returns the latest hand-off (0 before any).
    double operator()(double sample) noexcept {
        if (std::isfinite(sample) && !(sample <= latest_)) latest_ = sample;
        return std::isfinite(latest_) ? latest_ : 0.;
    }
    std::optional<double> latest() const noexcept { return std::isfinite(latest_) ? std::optional<double>(latest_) : std::nullopt; }
private:
    double latest_{-std::numeric_limits<double>::infinity()};
};

// Owner-thread registry. Registration allocates; routing on warm frames does
// not. Owners must outlive their registration (remove() before destruction).
class ModuleRegistry final {
public:
    enum class Chain { pointerCapture, pointer, wheelCapture, wheel, keyCapture, key, filterKey, message, finishEditing, flush, count };
    explicit ModuleRegistry(bool isolateFailures = false) : isolate_(isolateFailures) {}
    // The host time handed to owners (HostClock): requiresFrames,
    // nextWakeTime and broadcast clamp it again before each owner, so an
    // owner reached after another owner's nested dispatch never receives an
    // earlier time; the host clamps its own calls through hostTime().
    double hostTime(double sample) noexcept { return clock_(sample); }
    std::optional<double> latestHostTime() const noexcept { return clock_.latest(); }
    // The owner whose isolated call is running (innermost; null outside any
    // owner call) and the registered owner at an address (UtilityExecutor
    // completion attribution; the address is compared, never dereferenced).
    ModuleOwner* current() const noexcept { return current_; }
    ModuleOwner* registered(const void* address) const noexcept {
        for (const auto& s : slots_) if (s.owner == address) return s.owner;
        return nullptr;
    }
    void setFailureObserver(std::function<void(const ModuleFailure&)> observer) { observer_ = std::move(observer); }
    void setIsolation(bool value) noexcept { isolate_ = value; }
    bool isolating() const noexcept { return isolate_; }
    // Inside an owner call: add / remove must wait (a module repair defers to the next frame).
    bool routing() const noexcept { return iterating_ > 0; }

    void add(ModuleOwner&);
    void remove(ModuleOwner&) noexcept;
    bool contains(const ModuleOwner&) const noexcept;
    bool enabled(const ModuleOwner&) const noexcept;
    std::size_t size() const noexcept { return slots_.size(); }
    std::span<const ModuleFailure> failures() const noexcept { return failures_; }

    // Registration order (construction order). Disabled owners are skipped.
    template <class F> void forEach(F&& f, std::string_view operation = "event") {
        const Iteration scope(*this);
        for (auto& slot : slots_) if (!slot.failed) run(slot, [&] { f(*slot.owner); }, operation);
    }
    template <class F> bool any(F&& f, std::string_view operation = "query") {
        const Iteration scope(*this);
        for (auto& slot : slots_) {
            if (slot.failed) continue;
            bool result{};
            run(slot, [&] { result = f(*slot.owner); }, operation);
            if (result && !slot.failed) return true;
        }
        return false;
    }
    // Ordered chain; stops at the first owner whose callback returns true.
    template <class F> ModuleOwner* first(Chain chain, F&& f, std::string_view operation = "input") {
        const Iteration scope(*this);
        for (auto* slot : chains_[static_cast<std::size_t>(chain)]) {
            if (slot->failed) continue;
            bool result{};
            run(*slot, [&] { result = f(*slot->owner, slot->routing); }, operation);
            if (result && !slot->failed) return slot->owner;
        }
        return nullptr;
    }
    // The owner presenting a HUD module, if any (first registered wins).
    ModuleOwner* presenter(core::Module) const noexcept;
    bool covers(core::Point);
    bool pointerLocked();
    bool requiresFrames(double time);
    std::optional<double> nextWakeTime(double now);
    // Delivers one host broadcast to every enabled owner (isolated like any
    // event); true when any owner's artwork changed.
    bool broadcast(const HostEvent&, double time);
    void releaseAll(native::Renderer&) noexcept; // reverse registration order, failed owners included
    // Run one call with the registry's isolation policy (for owner-specific calls).
    template <class F> bool guard(ModuleOwner& owner, F&& f, std::string_view operation) {
        auto* slot = find(owner);
        if (!slot || slot->failed) return false;
        run(*slot, std::forward<F>(f), operation);
        return !slot->failed;
    }

private:
    struct Slot { ModuleOwner* owner{}; ModuleRouting routing; bool failed{}; };
    std::vector<Slot> slots_;
    std::array<std::vector<Slot*>, static_cast<std::size_t>(Chain::count)> chains_;
    std::vector<ModuleFailure> failures_;
    std::function<void(const ModuleFailure&)> observer_;
    HostClock clock_;
    ModuleOwner* current_{};
    bool isolate_{};
    unsigned iterating_{};
    struct Iteration {
        ModuleRegistry& registry;
        explicit Iteration(ModuleRegistry& r) noexcept : registry(r) { ++registry.iterating_; }
        ~Iteration() { --registry.iterating_; }
        Iteration(const Iteration&) = delete;
        Iteration& operator=(const Iteration&) = delete;
    };
    Slot* find(const ModuleOwner&) noexcept;
    const Slot* find(const ModuleOwner&) const noexcept;
    void rebuild();
    void disable(Slot&, const char* what, const char* message, std::string_view operation);
    struct Current {
        ModuleRegistry& registry; ModuleOwner* previous;
        // Memory trace attribution of the retained rasters this call creates.
        native::LayerRasterAttribution raster;
        Current(ModuleRegistry& r, ModuleOwner* owner) noexcept : registry(r), previous(r.current_), raster(owner->name()) { r.current_ = owner; }
        ~Current() { registry.current_ = previous; }
        Current(const Current&) = delete;
        Current& operator=(const Current&) = delete;
    };
    template <class F> void run(Slot& slot, F&& f, std::string_view operation) {
        // A non-isolated (essential) owner's failure ends the run: main.cpp's
        // fatal record then names this operation and owner.
        const FatalStage stage(operation, slot.owner->name());
        const Current current(*this, slot.owner);
        if (!isolate_ || slot.owner->essential()) { f(); return; }
        try { f(); }
        catch (const std::exception& e) { disable(slot, typeid(e).name(), e.what(), operation); }
        catch (...) { disable(slot, "unknown", nullptr, operation); }
    }
};
} // namespace endfield::app
