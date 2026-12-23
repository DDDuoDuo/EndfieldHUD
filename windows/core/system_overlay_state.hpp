#pragma once
#include "core/motion.hpp"
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <optional>
#include <string_view>

namespace endfield::core {
enum class SystemOverlayPhase { closed, opening, open, closing };
std::string_view systemOverlayPhaseName(SystemOverlayPhase) noexcept;

struct SystemOverlayAction {
    enum class Kind { none, open, close };
    Kind kind{Kind::none};
    std::int64_t token{};
    bool operator==(const SystemOverlayAction&) const = default;
};

// Exact port of Sources/SystemOverlayState.swift. Serialized transitions:
// repeated toggles during opening/closing never start a second animation, and
// focus loss during an opening is queued until that opening completes.
class SystemOverlayState final {
public:
    SystemOverlayAction toggle() noexcept;
    SystemOverlayAction requestClose(bool interruptOpening = false) noexcept;
    SystemOverlayAction didOpen(std::int64_t token) noexcept;
    bool didClose(std::int64_t token) noexcept;
    void forceClose() noexcept;
    SystemOverlayPhase phase() const noexcept { return phase_; }
    std::int64_t generation() const noexcept { return generation_; }
    bool closeAfterOpening() const noexcept { return closeAfterOpening_; }
    bool active() const noexcept { return phase_ != SystemOverlayPhase::closed; }
private:
    SystemOverlayPhase phase_{SystemOverlayPhase::closed};
    std::int64_t generation_{};
    bool closeAfterOpening_{};
};

// Exact port of Sources/ShelfDragPresentationState.swift (unchanged since
// 0.4.0). The native drag owns its source until it ends. Its result may
// arrive before or after the HUD has retracted; neither case may skip that
// animation.
class ShelfDragPresentationState final {
public:
    enum class Phase { idle, retracting, hidden, restoring };
    struct Action {
        enum class Kind { none, retract, hide, restore, close };
        Kind kind{Kind::none};
        std::int64_t token{}; // retract and restore only
        bool operator==(const Action&) const = default;
    };
    Action begin() noexcept;
    Action ended(bool delivered) noexcept;
    Action didRetract(std::int64_t token) noexcept;
    bool didRestore(std::int64_t token) noexcept;
    void reset() noexcept;
    Phase phase() const noexcept { return phase_; }
    std::int64_t generation() const noexcept { return generation_; }
    bool active() const noexcept { return phase_ != Phase::idle; }
private:
    Action resolve() noexcept;
    Phase phase_{Phase::idle};
    std::int64_t generation_{};
    std::optional<bool> delivered_;
};

// Launch arguments understood by AppDelegate.applicationDidFinishLaunching.
struct SystemOverlayStartup {
    bool login{}, noOnboarding{}, settings{}, power{}, preview{};
    bool notificationActivation{}; // COM server start, not a request to open the HUD
    bool operator==(const SystemOverlayStartup&) const = default;
};
// What a start knows besides its arguments: System > Open the HUD at launch
// (the saved switch), an update relaunch (Setup's one-time mark,
// ehud::data::takeUpdateRestartMark) and whether nobody can see the screens
// (the session is locked or switched out, or the displays are off).
struct SystemOverlayLaunchConditions {
    bool opensHUD{}, updateRestart{}, away{};
    bool operator==(const SystemOverlayLaunchConditions&) const = default;
};
// SystemOverlayLaunch.decide (Mac 28b619af, Sources/SystemOverlayState.swift):
// what a start opens. The first run's onboarding (unless --login or
// --no-onboarding started it) and --settings open Settings or the HUD and
// mark the first run done outside a diagnostic run; --power opens the HUD; the
// switch then opens the HUD only when nothing else opened, outside a
// diagnostic run, without --preview, not on an update relaunch and not while
// the screens are away.
struct SystemOverlayLaunch {
    enum class Target { none, hud, settings };
    Target target{Target::none};
    bool marksLaunched{};
    bool operator==(const SystemOverlayLaunch&) const = default;
    static SystemOverlayLaunch decide(const SystemOverlayStartup&, bool firstRun, const SystemOverlayLaunchConditions&, bool diagnostic);
};

struct SystemOverlayEffect {
    enum class Kind {
        open,          // create the HUD presentation with `module` and start opening `token`
        close,         // start the closing animation of `token`
        select,        // select `module` in the live HUD
        preview,       // AppDelegate.preview (charge indicator preview)
        markLaunched,  // persist hasLaunched=true
        quitAccepted,  // onQuitAccepted: stop the summon shortcut
        terminate,     // onQuitAfterSystemClose: run the ordered document drain, then exit
        restartShortcut, // termination cancelled after a save failure
        // The Shelf drag-out (OverlayController.performShelfDragAction), all
        // outside the open/close transitions above:
        shelfRetract,  // input off, the exit animation of drag `token`; the HUD stays open
        shelfHide,     // the retracted HUD hides for the rest of the drag, keeping its presentation
        shelfRestore,  // a cancelled drag: show the HUD again with the entrance of drag `token`
        shelfClose,    // finishConcealedShelfClose: the hidden HUD closes without a second animation
        rememberModule // HUDOverlayLayout.saveLastModule: save `module` as hudLastOpenedModule
                       // (beside the record; the owner writes it only when the saved name differs)
    };
    Kind kind{};
    std::int64_t token{};
    Module module{Module::map};
    // Kind::open only: true when an app-requested module (Settings, About,
    // Check for Updates, Projection return, Add App) started the opening;
    // false for user-started opens (hotkey, tray Open/Work Mode, relaunch).
    bool requested{};
    bool operator==(const SystemOverlayEffect&) const = default;
};
// Bounded, allocation-free effect list for one lifecycle event.
class SystemOverlayEffects final {
public:
    static constexpr std::size_t capacity = 6;
    void push(SystemOverlayEffect value);
    std::size_t size() const noexcept { return count_; }
    bool empty() const noexcept { return count_ == 0; }
    const SystemOverlayEffect& operator[](std::size_t index) const;
    const SystemOverlayEffect* begin() const noexcept { return items_.data(); }
    const SystemOverlayEffect* end() const noexcept { return items_.data() + count_; }
    void append(const SystemOverlayEffects& other);
private:
    std::array<SystemOverlayEffect, capacity> items_{};
    std::size_t count_{};
};

// Port of the AppDelegate + OverlayController system-overlay policy:
// toggle/summon guards, the opening module (an explicit request, then Display
// > Open on, then the module last opened; Map first), last-module retention
// across reopen and relaunch, tray Settings/About/Work Mode requests, relaunch activation,
// first-run onboarding, the confirmed red power button, forced close and the
// Shelf drag-out presentation (shelfDragPresentation, closeAfterShelfDrag,
// forceCloseAfterShelfDrag).
// Pure caller-clock state; it owns no window, timer, shortcut or storage.
// The caller performs each returned effect in order, reports the end of the
// opening/closing animation with didOpen/didClose, and dispatches advance()
// at nextWakeTime() through its existing single deadline.
class SystemOverlayLifecycle final {
public:
    static constexpr double entranceDuration = 0.75; // SystemHUDView.entranceDuration
    static constexpr std::size_t maximumPendingSelections = 4;

    // AppDelegate entry points.
    // The start (SystemOverlayLaunch.decide, then --preview after it).
    SystemOverlayEffects launch(const SystemOverlayStartup&, bool hasLaunched, bool diagnostic = false, const SystemOverlayLaunchConditions& = {});
    SystemOverlayEffects toggle();                     // summon hotkey: toggleSystemOverlay
    SystemOverlayEffects openOverlay();                // tray Open: openSystemOverlay
    SystemOverlayEffects openSettingsModule(Module);   // tray Settings (system) / About (about)
    SystemOverlayEffects openWorkMode(double now);     // tray Work Mode
    SystemOverlayEffects reopen();                     // relaunch: applicationShouldHandleReopen
    // OverlayController's return from Projection (Projection closed): the HUD
    // reopens on moduleLayout.restorable(lastSystemModule), the module it
    // left, as an explicit request, so a chosen Open on module cannot replace it.
    // Every way out of Projection lands here, as every AppDelegate entry
    // reaches toggleSystemOverlay -> returnFromProjection on the Mac: its
    // Return button, the hotkey, tray Open, a relaunch, and tray Settings and
    // About too, whose own request the return replaces. With workModeAt (tray
    // Work Mode), Work Mode is then selected after the entrance as
    // openWorkMode does.
    SystemOverlayEffects returnFromProjection(std::optional<double> workModeAt = std::nullopt);
    // OverlayController entry points.
    SystemOverlayEffects close(bool interruptOpening = false); // closeSystemOverlay
    SystemOverlayEffects requestQuit();                // confirmed red power button
    SystemOverlayEffects forceClose();                 // sleep, session end, termination
    SystemOverlayEffects selectModule(Module);         // selectSystemModule
    SystemOverlayEffects didOpen(std::int64_t token);  // finishSystemOpening
    SystemOverlayEffects didClose(std::int64_t token); // finishSystemClosing
    SystemOverlayEffects advance(double now);          // delayed Work Mode selection
    std::optional<double> nextWakeTime() const noexcept;
    // OverlayController's Shelf drag-out. The drag loop runs from
    // beginShelfDrag to endShelfDrag (HUDFileShelfInteraction.isDraggingOut;
    // on Windows DoDragDrop starts and ends synchronously, so the session's
    // willBegin and its end callback are these two calls). The caller plays
    // shelfRetract / shelfRestore and reports their ends with
    // shelfDragRetracted / shelfDragRestored. Meanwhile summons, closes and
    // quits wait for the drag (closeAfterShelfDrag: a delivered or cancelled
    // drag then closes the hidden HUD without bringing it back, a close
    // during the restore closes it with the normal animation once restored),
    // and a forced close while the loop runs keeps the lifecycle open (the
    // caller only conceals the HUD) until the drag ends, which closes it.
    SystemOverlayEffects beginShelfDrag();
    SystemOverlayEffects endShelfDrag(bool delivered);
    SystemOverlayEffects shelfDragRetracted(std::int64_t token);
    SystemOverlayEffects shelfDragRestored(std::int64_t token);
    // Windows tray Quit: request termination, closing the open HUD first with
    // its normal animation. A closed HUD terminates immediately.
    SystemOverlayEffects requestTermination();
    // AppDelegate.cancelPendingTerminationAfterSaveFailure.
    SystemOverlayEffects cancelTermination();
    void prepareForDocumentTermination() noexcept;

    // HUDOverlayLayout.initialModule: a new HUD opens on an explicit request
    // (tray Settings/About/Work Mode, a failed app launch reopening on Add App,
    // a notification, the return from Projection) as it is; otherwise on
    // moduleLayout.restorable(openModule ?? lastSystemModule): the module
    // chosen under Display > Open on, else the module last opened, and a module
    // hidden in Display > Modules is replaced by the first visible one.
    // Without a rule the module is not replaced; without a choice the last
    // module opens ("Last opened").
    void setModuleRestore(std::function<Module(Module)> rule) { moduleRestore_ = std::move(rule); }
    void setOpenModule(std::function<std::optional<Module>()> chosen) { openModule_ = std::move(chosen); }
    // "Last opened" across relaunches (OverlayController.lastSystemModule,
    // read with HUDOverlayLayout.lastModule): the saved module becomes the
    // last module, and from then on every teardown asks the owner to save the
    // module it leaves (rememberModule). Diagnostic and test runs never call
    // this, so their last module starts at Map and is kept in memory only.
    void restoreLastModule(Module saved) noexcept { lastSystemModule_ = saved; remembersLastModule_ = true; }
    bool remembersLastModule() const noexcept { return remembersLastModule_; }
    void setSuspended(bool value) noexcept { suspended_ = value; }
    void setEditingPosition(bool value) noexcept { editingPosition_ = value; }
    void setAppLaunchInFlight(bool value) noexcept { appLaunchInFlight_ = value; }

    SystemOverlayPhase phase() const noexcept { return state_.phase(); }
    std::int64_t generation() const noexcept { return state_.generation(); }
    bool active() const noexcept { return state_.active(); }
    const SystemOverlayState& state() const noexcept { return state_; }
    std::optional<Module> viewModule() const noexcept { return view_; }
    bool interactionEnabled() const noexcept { return view_.has_value() && interaction_; }
    Module lastModule() const noexcept { return lastSystemModule_; }
    std::optional<Module> initialModuleRequest() const noexcept { return initialModuleRequest_; }
    bool quitRequested() const noexcept { return quitRequested_; }
    bool terminating() const noexcept { return terminating_; }
    bool suspended() const noexcept { return suspended_; }
    bool editingPosition() const noexcept { return editingPosition_; }
    bool hasLaunched() const noexcept { return hasLaunched_; }
    std::size_t pendingSelections() const noexcept { return timerCount_; }
    std::optional<double> pendingSelectionDue(std::size_t index) const noexcept;
    bool shelfDragging() const noexcept { return shelfDragging_; }
    // isDraggingShelfItem || shelfDragPresentation.isActive: focus-loss
    // closes are ignored and the HUD is not idle.
    bool shelfDragActive() const noexcept { return shelfDragging_ || shelfDrag_.active(); }
    const ShelfDragPresentationState& shelfDrag() const noexcept { return shelfDrag_; }
    bool closeAfterShelfDrag() const noexcept { return closeAfterShelfDrag_; }
    bool forceCloseAfterShelfDrag() const noexcept { return forceCloseAfterShelfDrag_; }

private:
    struct Timer { double due{}; std::uint64_t serial{}; std::int64_t presentation{}; };
    SystemOverlayState state_;
    Module lastSystemModule_{Module::map};
    std::optional<Module> initialModuleRequest_, view_;
    bool interaction_{}, quitRequested_{}, quitAfterSystemClose_{}, editingPosition_{}, appLaunchInFlight_{};
    bool documentTermination_{}, suspended_{}, terminating_{}, hasLaunched_{};
    ShelfDragPresentationState shelfDrag_;
    bool shelfDragging_{}, closeAfterShelfDrag_{}, forceCloseAfterShelfDrag_{};
    std::array<Timer, maximumPendingSelections> timers_{};
    std::size_t timerCount_{};
    std::uint64_t timerSerial_{};
    std::function<Module(Module)> moduleRestore_;
    std::function<std::optional<Module>()> openModule_;
    bool remembersLastModule_{};

    Module restorable(Module) const;
    bool appToggle(SystemOverlayEffects&);
    bool overlayToggle(SystemOverlayEffects&);
    void perform(SystemOverlayAction, SystemOverlayEffects&);
    void closeOverlay(bool interruptOpening, SystemOverlayEffects&);
    void select(Module, SystemOverlayEffects&);
    void settingsModule(Module, SystemOverlayEffects&);
    void scheduleWorkMode(double now);
    void tearDown(SystemOverlayEffects&);
    void performShelfDrag(ShelfDragPresentationState::Action, SystemOverlayEffects&);
    void finishConcealedShelfClose(SystemOverlayEffects&);
};
} // namespace endfield::core
