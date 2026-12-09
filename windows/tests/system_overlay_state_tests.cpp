#include "core/system_overlay_state.hpp"
#include "core/data/data_store.hpp"
#include "core/data/file_io.hpp"
#include <cmath>
#include <iostream>
#include <map>
#include <stdexcept>
#include <string>

namespace core = endfield::core;
using ehud::data::Json;
namespace {
unsigned checks{};
void check(bool value, const std::string& why) { ++checks; if (!value) throw std::runtime_error(why); }

core::Module moduleNamed(std::string_view name) {
    if (const auto module = core::moduleNamed(name)) return *module;
    throw std::runtime_error("Unknown source module " + std::string(name));
}
int phaseIndex(core::SystemOverlayPhase value) { return static_cast<int>(value); }

void raw(const Json& source) {
    core::SystemOverlayState state;
    std::size_t rows{};
    for (const auto& row : source["raw"].array()) {
        const auto& v = row.array();
        if (v.size() == 1) { state = {}; continue; }
        const auto op = v[0].integer();
        core::SystemOverlayAction action;
        int closed = -1;
        switch (op) {
        case 0: action = state.toggle(); break;
        case 1: action = state.requestClose(); break;
        case 2: action = state.requestClose(true); break;
        case 3: action = state.didOpen(state.generation()); break;
        // The Swift run passes generation-1/-2 or +/-1 for these stale tokens;
        // every stale token leaves the state unchanged, as recorded.
        case 4: action = state.didOpen(state.generation() - 1); break;
        case 5: closed = state.didClose(state.generation()) ? 1 : 0; break;
        case 6: closed = state.didClose(state.generation() - 1) ? 1 : 0; break;
        default: state.forceClose(); break;
        }
        const int kind = action.kind == core::SystemOverlayAction::Kind::none ? 0 : action.kind == core::SystemOverlayAction::Kind::open ? 1 : 2;
        check(kind == v[1].integer(), "Raw SystemOverlayState action kind, row " + std::to_string(rows));
        if (kind) check(action.token == v[2].integer(), "Raw SystemOverlayState token");
        check(closed == v[3].integer(), "Raw didClose result");
        check(phaseIndex(state.phase()) == v[4].integer(), "Raw phase, row " + std::to_string(rows));
        check(state.generation() == v[5].integer(), "Raw generation");
        check(state.closeAfterOpening() == (v[6].integer() != 0), "Raw closeAfterOpening");
        check(state.active() == (v[7].integer() != 0), "Raw isActive");
        ++rows;
    }
    check(rows == 400 * 24, "Every seeded raw transition was replayed");
}

std::string effectText(const core::SystemOverlayEffect& e) {
    using K = core::SystemOverlayEffect::Kind;
    switch (e.kind) {
    case K::open: return "open:" + std::to_string(e.token) + ":" + std::string(core::moduleIdentifier(e.module));
    case K::close: return "close:" + std::to_string(e.token);
    case K::preview: return "preview";
    case K::terminate: return "terminate";
    default: return {};
    }
}

// The Mac oracle comes from the OEM branch (cbdc64c0). Windows gets the OEM
// module after the owner tests the Mac build, so the scripts that select it
// are skipped here, and only here, and counted.
bool selectsOEM(const Json& script) {
    for (const auto& event : script["events"].array()) if (event.string() == "select:oem") return true;
    return false;
}
void scripts(const Json& source) {
    std::size_t total{}, skippedOEM{};
    for (const auto& script : source["scripts"].array()) {
        if (selectsOEM(script)) { ++skippedOEM; continue; }
        // The app's wiring (Application::Impl): Display > Open on read from
        // the configuration, Display > Modules' restore rule, and the module
        // last opened restored from the settings envelope (SettingsStore::
        // lastOpenedModule: Map when missing or not a module) on a normal run.
        // rememberModule saves it as SettingsStore::saveLastOpenedModule does:
        // only a name that differs from the saved one is written.
        auto configuration = ehud::data::Settings::defaults();
        ehud::data::ModuleLayout modules;
        std::optional<std::string> saved;
        std::int64_t writes{};
        core::SystemOverlayLifecycle life;
        // System > Open the HUD at launch (Mac 28b619af): the saved switch,
        // Setup's update relaunch mark (read once, by a normal start) and the
        // screens away at the next start; a diagnostic run is diagnostic for
        // the launch block too.
        bool opensHUD{}, updateMark{}, away{}, diagnosticRun{};
        const auto relaunch = [&](bool diagnostic) {
            life = core::SystemOverlayLifecycle{};
            diagnosticRun = diagnostic;
            life.setModuleRestore([&](core::Module last) { return core::moduleNamed(modules.restorable(core::moduleIdentifier(last))).value_or(last); });
            life.setOpenModule([&]() -> std::optional<core::Module> {
                const auto chosen = configuration.overlayLayout().openModule;
                return chosen ? core::moduleNamed(*chosen) : std::nullopt;
            });
            if (!diagnostic) life.restoreLastModule(core::moduleNamed(saved.value_or("map")).value_or(core::Module::map));
        };
        relaunch(false);
        bool defaults{};
        unsigned stops{};
        double now{};
        const auto& rows = script["rows"].array();
        const auto& events = script["events"].array();
        check(rows.size() == events.size(), "One snapshot per scripted event");
        for (std::size_t index = 0; index < rows.size(); ++index) {
            const auto& row = rows[index];
            const auto event = events[index].string();
            const auto colon = event.find(':');
            const auto name = event.substr(0, colon);
            const auto argument = colon == std::string::npos ? std::string{} : event.substr(colon + 1);
            core::SystemOverlayEffects effects;
            if (name == "launched") defaults = true;
            else if (name == "launch") {
                core::SystemOverlayStartup startup;
                std::size_t at{};
                while (at <= argument.size() && !argument.empty()) {
                    const auto end = std::min(argument.find(',', at), argument.size());
                    const auto flag = argument.substr(at, end - at);
                    if (flag == "--login") startup.login = true;
                    else if (flag == "--no-onboarding") startup.noOnboarding = true;
                    else if (flag == "--settings") startup.settings = true;
                    else if (flag == "--power") startup.power = true;
                    else if (flag == "--preview") startup.preview = true;
                    else throw std::runtime_error("Unknown scripted launch argument");
                    at = end + 1;
                }
                const bool updateRestart = !diagnosticRun && updateMark;
                if (!diagnosticRun) updateMark = false;
                effects = life.launch(startup, defaults, diagnosticRun, {opensHUD, updateRestart, away});
            }
            else if (name == "hotkey") effects = life.toggle();
            else if (name == "trayOpen") effects = life.openOverlay();
            else if (name == "traySettings") effects = life.openSettingsModule(core::Module::system);
            else if (name == "trayAbout") effects = life.openSettingsModule(core::Module::about);
            else if (name == "trayWorkMode") effects = life.openWorkMode(now);
            else if (name == "reopen") effects = life.reopen();
            else if (name == "select") effects = life.selectModule(moduleNamed(argument));
            else if (name == "opened") effects = life.didOpen(life.generation());
            else if (name == "openedStale") effects = life.didOpen(life.generation() - 1);
            else if (name == "closed") effects = life.didClose(life.generation());
            else if (name == "closedStale") effects = life.didClose(life.generation() - 1);
            else if (name == "close") effects = life.close();
            else if (name == "force") effects = life.forceClose();
            else if (name == "quit") effects = life.requestQuit();
            else if (name == "suspend") life.setSuspended(true);
            else if (name == "resume") life.setSuspended(false);
            else if (name == "editing") life.setEditingPosition(argument == "on");
            else if (name == "advance") { now += std::stod(argument); effects = life.advance(now); }
            else if (name == "choose") {
                auto layout = configuration.overlayLayout();
                layout.openModule = argument == "last" ? std::nullopt : std::optional(argument);
                configuration.setOverlayLayout(layout);
            }
            else if (name == "hide" || name == "show") (void)modules.setHidden(argument, name == "hide");
            else if (name == "saved") saved = argument;
            else if (name == "openAtLaunch") opensHUD = argument == "on";
            else if (name == "updateMark") updateMark = true;
            else if (name == "away") away = argument == "on";
            else if (name == "restart" || name == "diagnostic") { relaunch(name == "diagnostic"); stops = 0; }
            // AppShortcutArea::requestReopen: the failed launch's explicit Add App request.
            else if (name == "launchFailed") effects = life.openSettingsModule(core::Module::addApp);
            else if (name == "projectionReturn") effects = life.returnFromProjection();
            else throw std::runtime_error("Unknown scripted event " + event);
            const auto where = " after " + event + " (script event " + std::to_string(index) + ")";
            Json::Array texts;
            for (const auto& e : effects) {
                if (e.kind == core::SystemOverlayEffect::Kind::markLaunched) defaults = true;
                if (e.kind == core::SystemOverlayEffect::Kind::quitAccepted) ++stops;
                if (e.kind == core::SystemOverlayEffect::Kind::rememberModule) {
                    const auto module = std::string(core::moduleIdentifier(e.module));
                    if (saved != module) { saved = module; ++writes; }
                }
                if (auto text = effectText(e); !text.empty()) texts.emplace_back(std::move(text));
            }
            const auto& expected = row["effects"].array();
            check(texts.size() == expected.size(), "Effect count" + where);
            for (std::size_t n = 0; n < texts.size(); ++n) check(texts[n].string() == expected[n].string(), "Effect order/value" + where);
            check(std::string(core::systemOverlayPhaseName(life.phase())) == row["phase"].string(), "Phase" + where);
            check(life.generation() == row["generation"].integer(), "Generation" + where);
            check(life.state().closeAfterOpening() == row["closeAfterOpening"].boolean(), "Queued focus-loss close" + where);
            check(row["view"].isNull() == !life.viewModule().has_value(), "Live presentation existence" + where);
            if (life.viewModule()) check(core::moduleIdentifier(*life.viewModule()) == row["view"].string(), "Live selected module" + where);
            check(core::moduleIdentifier(life.lastModule()) == row["last"].string(), "lastSystemModule" + where);
            check(row["request"].isNull() == !life.initialModuleRequest().has_value(), "initialModuleRequest existence" + where);
            if (life.initialModuleRequest()) check(core::moduleIdentifier(*life.initialModuleRequest()) == row["request"].string(), "initialModuleRequest" + where);
            check(life.quitRequested() == row["quitRequested"].boolean(), "quitRequested" + where);
            check(life.terminating() == row["terminating"].boolean(), "terminating" + where);
            check(stops == row["shortcutStops"].integer(), "Shortcut stops" + where);
            check(defaults == row["hasLaunched"].boolean(), "hasLaunched marker" + where);
            check(row["saved"].isNull() ? !saved : saved == row["saved"].string(), "Saved hudLastOpenedModule" + where);
            check(writes == row["savedWrites"].integer(), "hudLastOpenedModule writes" + where);
            const auto& timers = row["timers"].array();
            check(life.pendingSelections() == timers.size(), "Pending delayed selections" + where);
            for (std::size_t n = 0; n < timers.size(); ++n)
                check(*life.pendingSelectionDue(n) - now == timers[n].number(), "Delayed selection deadline" + where);
            ++total;
        }
    }
    check(total > 450, "Scripted lifecycle coverage");
    check(skippedOEM == 1, "Only the one script that selects the OEM module is skipped");
}

void contracts() {
    core::SystemOverlayLifecycle life;
    auto first = life.launch({}, false);
    check(first.size() == 2 && first[0].kind == core::SystemOverlayEffect::Kind::markLaunched &&
          first[1].kind == core::SystemOverlayEffect::Kind::open && first[1].module == core::Module::map,
          "First run persists the marker, then opens Map first");
    check(life.toggle().empty() && life.toggle().empty(), "Repeated shortcut strokes during opening are ignored");
    (void)life.didOpen(life.generation());
    auto closing = life.toggle();
    check(closing.size() == 1 && closing[0].kind == core::SystemOverlayEffect::Kind::close, "Open overlay toggles closed");
    check(life.toggle().empty() && life.reopen().empty() && life.openOverlay().empty(), "Hotkey/relaunch during closing never reopens");
    (void)life.didClose(life.generation());
    auto quit = life.openSettingsModule(core::Module::about);
    check(quit.size() == 1 && quit[0].module == core::Module::about, "Tray About opens About as the initial module");
    (void)life.didOpen(life.generation());
    auto confirmed = life.requestQuit();
    check(confirmed.size() == 2 && confirmed[0].kind == core::SystemOverlayEffect::Kind::quitAccepted &&
          confirmed[1].kind == core::SystemOverlayEffect::Kind::close, "Confirmed quit stops the shortcut and plays the close");
    check(life.toggle().empty() && life.reopen().empty(), "Terminating ignores summon requests");
    auto done = life.didClose(life.generation());
    check(done.size() == 1 && done[0].kind == core::SystemOverlayEffect::Kind::terminate, "Quit terminates only after concealment");
    auto cancelled = life.cancelTermination();
    check(cancelled.size() == 1 && cancelled[0].kind == core::SystemOverlayEffect::Kind::restartShortcut && !life.terminating(),
          "A failed document drain restores the summon path");
    auto reopened = life.openSettingsModule(core::Module::system);
    check(reopened.size() == 1 && reopened[0].module == core::Module::system, "Failed save can reopen the affected module");
    // Windows tray Quit.
    core::SystemOverlayLifecycle tray;
    auto immediate = tray.requestTermination();
    check(immediate.size() == 2 && immediate[1].kind == core::SystemOverlayEffect::Kind::terminate, "Tray Quit of a closed HUD drains immediately");
    core::SystemOverlayLifecycle visible;
    (void)visible.toggle();
    auto animated = visible.requestTermination();
    check(animated.size() == 1 && animated[0].kind == core::SystemOverlayEffect::Kind::quitAccepted && visible.state().closeAfterOpening(),
          "Tray Quit during opening closes after the opening completes");
    auto after = visible.didOpen(visible.generation());
    check(after.size() == 1 && after[0].kind == core::SystemOverlayEffect::Kind::close, "Queued close follows the opening");
    auto finished = visible.didClose(visible.generation());
    check(finished.size() == 1 && finished[0].kind == core::SystemOverlayEffect::Kind::terminate, "Tray Quit terminates after the close");
    // Mac 1.3.0 reopen fallback: moduleLayout.restorable(lastSystemModule);
    // an explicit initial module (tray About) is never filtered.
    core::SystemOverlayLifecycle layout;
    layout.setModuleRestore([](core::Module m) { return m == core::Module::map ? core::Module::notes : m; });
    auto restored = layout.toggle();
    check(restored.size() == 1 && restored[0].module == core::Module::notes && layout.lastModule() == core::Module::map,
          "A hidden last module reopens on the first visible one");
    (void)layout.didOpen(layout.generation());(void)layout.toggle();(void)layout.didClose(layout.generation());
    check(layout.lastModule() == core::Module::notes, "The stand-in becomes the last module once shown");
    layout.setModuleRestore([](core::Module) { return core::Module::notes; });
    auto requested = layout.openSettingsModule(core::Module::about);
    check(requested.size() == 1 && requested[0].module == core::Module::about, "An explicit initial module request is not filtered");
    bool rejected{};
    try { (void)visible.advance(std::nan("")); } catch (const std::invalid_argument&) { rejected = true; }
    check(rejected, "Nonfinite caller clocks reject instead of spinning");
}
// HUDOverlayLayout.initialModule and "Last opened" across relaunches
// (OverlayController.lastSystemModule's didSet): an explicit request, then the
// module chosen under Display > Open on, then the module last opened; a hidden
// module swapped for the first visible one; the module left saved at every
// teardown of a normal run, never in a diagnostic one.
void openOn() {
    using K = core::SystemOverlayEffect::Kind;
    std::optional<core::Module> chosen;
    const auto hiddenMap = [](core::Module m) { return m == core::Module::map || m == core::Module::calendar ? core::Module::notes : m; };
    const auto openedOn = [](const core::SystemOverlayEffects& e) {
        for (const auto& effect : e) if (effect.kind == K::open) return std::optional(effect.module);
        return std::optional<core::Module>{};
    };
    const auto remembered = [](const core::SystemOverlayEffects& e) {
        std::optional<core::Module> result;
        for (const auto& effect : e) if (effect.kind == K::rememberModule) { check(!result, "One save per teardown"); result = effect.module; }
        return result;
    };
    const auto cycle = [&](core::SystemOverlayLifecycle& life, core::SystemOverlayEffects opening, std::optional<core::Module> select = {}) {
        const auto module = openedOn(opening);
        (void)life.didOpen(life.generation());
        if (select) (void)life.selectModule(*select);
        (void)life.close();
        return std::pair{module, remembered(life.didClose(life.generation()))};
    };
    {   core::SystemOverlayLifecycle life;
        life.setOpenModule([&] { return chosen; });
        auto [first, saved] = cycle(life, life.toggle(), core::Module::archive);
        check(first == core::Module::map && !saved && life.lastModule() == core::Module::archive, "Without a restored module the first open shows Map and nothing is saved");
        chosen = core::Module::calendar;
        check(cycle(life, life.toggle()).first == core::Module::calendar, "A chosen module replaces the module last opened");
        check(life.lastModule() == core::Module::calendar, "The chosen module becomes the last one once shown");
        chosen = core::Module::hotkeys;
        check(cycle(life, life.openSettingsModule(core::Module::about)).first == core::Module::about, "An explicit request wins over the chosen module");
        life.setModuleRestore(hiddenMap);
        chosen = core::Module::calendar;
        check(cycle(life, life.toggle()).first == core::Module::notes, "A hidden chosen module opens the first visible one");
        chosen.reset();
        (void)cycle(life, life.toggle(), core::Module::map);
        check(life.lastModule() == core::Module::map && cycle(life, life.toggle()).first == core::Module::notes, "Last opened goes through the same swap");
        chosen = core::Module::calendar;
        check(cycle(life, life.openSettingsModule(core::Module::map)).first == core::Module::map, "An explicit request is never swapped");
        // A failed app launch reopens on Add App through the same explicit
        // request (AppShortcutArea::requestReopen -> openSettingsModule).
        chosen = core::Module::hotkeys;
        check(cycle(life, life.openSettingsModule(core::Module::addApp)).first == core::Module::addApp && life.lastModule() == core::Module::addApp,
              "A failed launch reopens on Add App over a chosen module");
        check(cycle(life, life.toggle()).first == core::Module::hotkeys, "The next ordinary open goes back to the chosen module");
        // Projection closes the HUD it was opened from, then returns to the
        // module the HUD left, swapped when hidden, over a chosen module.
        chosen = core::Module::calendar;
        (void)cycle(life, life.toggle(), core::Module::projection);
        check(life.lastModule() == core::Module::projection && cycle(life, life.returnFromProjection()).first == core::Module::projection,
              "The return from Projection opens Projection over a chosen module");
        (void)cycle(life, life.toggle(), core::Module::map);
        check(cycle(life, life.returnFromProjection()).first == core::Module::notes && !life.initialModuleRequest(),
              "A hidden module left is swapped for the first visible one, and the request is consumed");
        (void)life.toggle();
        check(life.returnFromProjection().empty() && !life.initialModuleRequest(), "An active HUD is not reopened");
        (void)life.didOpen(life.generation()); (void)life.close(); (void)life.didClose(life.generation());
        life.setSuspended(true);
        check(life.returnFromProjection().empty() && !life.initialModuleRequest(), "A refused return leaves no request behind");
        life.setSuspended(false);
        check(cycle(life, life.toggle()).first == core::Module::notes, "The next open goes back to the chosen module (hidden, so the first visible one)");
        // Tray Work Mode during Projection (Application::trayAction after the
        // dismissal): the return opens on the module left, then Work Mode is
        // selected after the entrance, as openWorkMode schedules it.
        (void)cycle(life, life.toggle(), core::Module::projection);
        const auto workMode = life.returnFromProjection(10);
        check(openedOn(workMode) == core::Module::projection && life.nextWakeTime() == 10 + core::SystemOverlayLifecycle::entranceDuration + 0.3,
              "Work Mode during Projection reopens on Projection and waits for the entrance");
        (void)life.didOpen(life.generation());
        const auto selected = life.advance(11.1);
        check(selected.size() == 1 && selected[0].kind == K::select && selected[0].module == core::Module::workMode && life.viewModule() == core::Module::workMode,
              "Then Work Mode is selected");
        (void)life.close(); (void)life.didClose(life.generation());
        life.setSuspended(true);
        check(life.returnFromProjection(20).empty() && !life.nextWakeTime() && !life.initialModuleRequest(), "A refused Work Mode return schedules nothing");
        life.setSuspended(false);
        bool nonfinite{};
        try { (void)life.returnFromProjection(std::nan("")); } catch (const std::invalid_argument&) { nonfinite = true; }
        check(nonfinite && !life.active(), "A nonfinite Work Mode clock is refused");
    }
    {   // A normal run: the saved module opens first, and every teardown asks
        // the owner to save the module left (the store writes only a change).
        core::SystemOverlayLifecycle life;
        life.setOpenModule([&] { return chosen; });
        chosen.reset();
        life.restoreLastModule(core::Module::reader);
        check(life.remembersLastModule() && life.lastModule() == core::Module::reader, "The saved module is the last one");
        std::optional<std::string> store{"reader"};
        unsigned writes{};
        const auto save = [&](std::optional<core::Module> module) {
            check(module.has_value(), "A normal run saves at every teardown");
            const auto name = std::string(core::moduleIdentifier(*module));
            if (store != name) { store = name; ++writes; }
        };
        auto [first, saved] = cycle(life, life.toggle());
        check(first == core::Module::reader && saved == core::Module::reader, "A relaunch opens on the module last opened");
        save(saved);
        check(writes == 0, "Closing on the saved module writes nothing");
        auto next = cycle(life, life.toggle(), core::Module::volume);
        save(next.second);
        check(next.second == core::Module::volume && writes == 1 && store == "volume", "A different module is saved once");
        chosen = core::Module::calendar;
        next = cycle(life, life.toggle());
        save(next.second);
        check(next.first == core::Module::calendar && store == "calendar" && writes == 2, "The chosen module shown is the one last opened");
        // Projection's hand-off closes the HUD on Projection: that close saves
        // "projection" (finishConcealment performs it before Projection shows).
        (void)life.toggle(); (void)life.didOpen(life.generation()); (void)life.selectModule(core::Module::projection);
        (void)life.close();
        const auto handoff = life.didClose(life.generation());
        check(handoff.size() == 1 && handoff[0].kind == K::rememberModule && handoff[0].module == core::Module::projection,
              "Handing the HUD off to Projection saves Projection as the module left");
        // Forced closes and a quit save the module first, then terminate.
        (void)life.toggle(); (void)life.didOpen(life.generation()); (void)life.selectModule(core::Module::eventLog);
        const auto forced = life.forceClose();
        check(forced.size() == 1 && forced[0].kind == K::rememberModule && forced[0].module == core::Module::eventLog, "A forced close saves the module left");
        (void)life.toggle(); (void)life.didOpen(life.generation());
        (void)life.requestQuit();
        const auto quit = life.didClose(life.generation());
        check(quit.size() == 2 && quit[0].kind == K::rememberModule && quit[1].kind == K::terminate, "A quit saves the module before terminating");
    }
}
// Sources/ShelfDragPresentationState.swift, compiled unchanged
// (tools/shelf_drag_presentation_reference.py): every seeded transition.
void shelfRaw(const Json& source) {
    using A = core::ShelfDragPresentationState::Action::Kind;
    core::ShelfDragPresentationState state;
    std::size_t rows{};
    for (const auto& row : source["raw"].array()) {
        const auto& v = row.array();
        if (v.size() == 1) { state = {}; continue; }
        core::ShelfDragPresentationState::Action action;
        int restored = -1;
        switch (v[0].integer()) {
        case 0: action = state.begin(); break;
        case 1: action = state.ended(false); break;
        case 2: action = state.ended(true); break;
        case 3: action = state.didRetract(state.generation()); break;
        // Stale tokens (generation -1 or +1 in the Swift run) change nothing.
        case 4: action = state.didRetract(state.generation() - 1); break;
        case 5: restored = state.didRestore(state.generation()) ? 1 : 0; break;
        case 6: restored = state.didRestore(state.generation() + 1) ? 1 : 0; break;
        default: state.reset(); break;
        }
        const int kind = action.kind == A::none ? 0 : action.kind == A::retract ? 1 : action.kind == A::hide ? 2 : action.kind == A::restore ? 3 : 4;
        const auto where = ", row " + std::to_string(rows);
        check(kind == v[1].integer(), "Shelf drag action kind" + where);
        if (kind == 1 || kind == 3) check(action.token == v[2].integer(), "Shelf drag action token" + where);
        check(restored == v[3].integer(), "Shelf drag didRestore result" + where);
        check(static_cast<int>(state.phase()) == v[4].integer(), "Shelf drag phase" + where);
        check(state.generation() == v[5].integer(), "Shelf drag generation" + where);
        check(state.active() == (v[6].integer() != 0), "Shelf drag isActive" + where);
        ++rows;
    }
    check(rows == 300 * 16, "Every seeded Shelf drag transition was replayed");
}

// OverlayController's Shelf drag-out policy (performShelfDragAction,
// finishShelfDrag, finishConcealedShelfClose and the closeAfterShelfDrag /
// forceCloseAfterShelfDrag deferrals) through the lifecycle's effects.
void shelfDrag() {
    using K = core::SystemOverlayEffect::Kind;
    using P = core::ShelfDragPresentationState::Phase;
    const auto opened = [](core::Module module) {
        core::SystemOverlayLifecycle life;
        (void)life.toggle(); (void)life.didOpen(life.generation()); (void)life.selectModule(module);
        return life;
    };
    const auto only = [](const core::SystemOverlayEffects& e, K kind) { return e.size() == 1 && e[0].kind == kind; };
    {   core::SystemOverlayLifecycle closed;
        check(closed.beginShelfDrag().empty() && !closed.shelfDragging() && closed.endShelfDrag(false).empty(), "No drag presentation without a HUD");
    }
    {   // Cancelled after the HUD hid: the same presentation comes back with its entrance.
        auto life = opened(core::Module::fileShelf);
        const auto generation = life.generation();
        const auto begun = life.beginShelfDrag();
        check(only(begun, K::shelfRetract) && begun[0].module == core::Module::fileShelf && life.shelfDragging() && life.shelfDragActive() &&
              life.shelfDrag().phase() == P::retracting && life.phase() == core::SystemOverlayPhase::open && !life.interactionEnabled(),
              "A drag-out retracts the HUD without closing it and disables its input");
        const auto token = begun[0].token;
        check(life.beginShelfDrag().empty() && life.shelfDrag().phase() == P::retracting, "A second drag start plays nothing");
        check(life.shelfDragRetracted(token - 1).empty() && life.shelfDrag().phase() == P::retracting, "A stale exit end changes nothing");
        check(only(life.shelfDragRetracted(token), K::shelfHide) && life.shelfDrag().phase() == P::hidden, "The retracted HUD hides while the drag continues");
        const auto back = life.endShelfDrag(false);
        check(only(back, K::shelfRestore) && back[0].token == token && life.shelfDrag().phase() == P::restoring && !life.shelfDragging() && life.shelfDragActive(),
              "A cancelled drag shows the HUD again with its entrance");
        check(life.shelfDragRestored(token + 1).empty() && life.shelfDrag().phase() == P::restoring && !life.interactionEnabled(), "A stale entrance end changes nothing");
        check(life.shelfDragRestored(token).empty() && !life.shelfDragActive() && life.interactionEnabled() &&
              life.phase() == core::SystemOverlayPhase::open && life.generation() == generation && life.viewModule() == core::Module::fileShelf,
              "The restored HUD takes input again on the same presentation");
    }
    {   // Delivered after the HUD hid: it closes without a second animation.
        auto life = opened(core::Module::fileShelf);
        const auto token = life.beginShelfDrag()[0].token;
        (void)life.shelfDragRetracted(token);
        const auto delivered = life.endShelfDrag(true);
        check(only(delivered, K::shelfClose) && life.phase() == core::SystemOverlayPhase::closed && !life.viewModule() &&
              life.lastModule() == core::Module::fileShelf && !life.shelfDragActive(), "A delivered copy closes the hidden HUD without a second animation");
        check(life.shelfDragRetracted(token).empty() && life.shelfDragRestored(token).empty(), "Late drag completions after the close change nothing");
    }
    {   // A fast cancellation or delivery still finishes the exit animation first.
        auto life = opened(core::Module::fileShelf);
        auto token = life.beginShelfDrag()[0].token;
        check(life.endShelfDrag(false).empty() && life.shelfDrag().phase() == P::retracting, "A fast cancellation still finishes the closing animation");
        check(only(life.shelfDragRetracted(token), K::shelfRestore), "The cancelled drag restores once the exit ends");
        check(life.shelfDragRestored(token).empty() && !life.shelfDragActive() && life.interactionEnabled(), "The restore completes");
        token = life.beginShelfDrag()[0].token;
        check(life.endShelfDrag(true).empty() && life.shelfDrag().phase() == P::retracting, "A fast delivery still finishes the closing animation");
        check(only(life.shelfDragRetracted(token), K::shelfClose) && life.phase() == core::SystemOverlayPhase::closed, "The delivered drag closes once the exit ends");
    }
    {   // A summon or close during the drag waits for it, then never brings the HUD back.
        auto life = opened(core::Module::fileShelf);
        const auto token = life.beginShelfDrag()[0].token;
        check(life.toggle().empty() && life.close().empty() && life.closeAfterShelfDrag() && life.phase() == core::SystemOverlayPhase::open,
              "Summons and closes during the drag are deferred");
        (void)life.shelfDragRetracted(token);
        check(only(life.endShelfDrag(false), K::shelfClose) && life.phase() == core::SystemOverlayPhase::closed && !life.closeAfterShelfDrag(),
              "A cancelled drag with a deferred close closes the hidden HUD instead of restoring it");
        check(only(life.toggle(), K::open), "The next summon opens normally");
    }
    {   // A close asked during the restore plays the normal close once restored.
        auto life = opened(core::Module::fileShelf);
        const auto token = life.beginShelfDrag()[0].token;
        (void)life.shelfDragRetracted(token); (void)life.endShelfDrag(false);
        check(life.toggle().empty() && life.closeAfterShelfDrag(), "A summon during the restore is deferred");
        const auto closing = life.shelfDragRestored(token);
        check(only(closing, K::close) && life.phase() == core::SystemOverlayPhase::closing && !life.closeAfterShelfDrag(),
              "The restored HUD then closes with the normal animation");
        check(life.didClose(life.generation()).empty() && life.phase() == core::SystemOverlayPhase::closed, "That close completes normally");
    }
    {   // A forced close while the loop runs only conceals; the drag's end closes.
        auto life = opened(core::Module::fileShelf);
        const auto generation = life.generation();
        const auto token = life.beginShelfDrag()[0].token;
        check(life.forceClose().empty() && life.forceCloseAfterShelfDrag() && life.active() && life.generation() == generation && !life.interactionEnabled(),
              "A forced close during the drag keeps the source's presentation until the drag ends");
        (void)life.shelfDragRetracted(token);
        const auto ended = life.endShelfDrag(true);
        check(only(ended, K::shelfClose) && life.phase() == core::SystemOverlayPhase::closed && life.generation() == generation + 1 && !life.forceCloseAfterShelfDrag(),
              "The drag's end completes the forced close");
        auto restoring = opened(core::Module::fileShelf);
        const auto again = restoring.beginShelfDrag()[0].token;
        (void)restoring.forceClose(); (void)restoring.shelfDragRetracted(again);
        check(only(restoring.endShelfDrag(true), K::shelfClose), "A forced close and a delivery need no restore");
        auto late = opened(core::Module::fileShelf);
        const auto third = late.beginShelfDrag()[0].token;
        (void)late.forceClose();
        check(only(late.endShelfDrag(false), K::shelfClose) && late.phase() == core::SystemOverlayPhase::closed, "A forced close and a cancellation never restore");
        check(late.shelfDragRetracted(third).empty(), "The cancelled exit's end changes nothing afterwards");
        auto after = opened(core::Module::fileShelf);
        const auto fourth = after.beginShelfDrag()[0].token;
        (void)after.shelfDragRetracted(fourth); (void)after.endShelfDrag(false);
        check(after.forceClose().empty() && after.phase() == core::SystemOverlayPhase::closed && !after.shelfDragActive(),
              "A forced close during the restore closes at once");
    }
    {   // Quit during the drag: the drain runs after the concealed close.
        auto life = opened(core::Module::fileShelf);
        const auto token = life.beginShelfDrag()[0].token;
        const auto quit = life.requestTermination();
        check(only(quit, K::quitAccepted) && life.phase() == core::SystemOverlayPhase::open && life.closeAfterShelfDrag(), "Tray Quit during the drag waits for it");
        (void)life.shelfDragRetracted(token);
        const auto ended = life.endShelfDrag(false);
        check(ended.size() == 2 && ended[0].kind == K::shelfClose && ended[1].kind == K::terminate, "The drag's end closes the hidden HUD, then terminates");
    }
    {   // Boot log: Every open plays on user-started opens only (requested == false),
        // never on app-requested page opens (requested == true), and a refused
        // requested open clears initialModuleRequest (Mac 413338c3).
        core::SystemOverlayLifecycle life;
        const auto openEffect = [](const core::SystemOverlayEffects& effects) -> std::optional<core::SystemOverlayEffect> {
            for (const auto& e : effects) if (e.kind == K::open) return e;
            return std::nullopt;
        };
        const auto closeBack = [&] {
            (void)life.didOpen(life.generation());
            (void)life.close();
            (void)life.didClose(life.generation());
        };
        auto first = openEffect(life.launch({}, false));
        check(first && !first->requested, "First-run launch is user-started");
        closeBack();
        auto hotkey = openEffect(life.toggle());
        check(hotkey && !hotkey->requested, "Summon hotkey toggle is user-started");
        closeBack();
        auto trayOpen = openEffect(life.openOverlay());
        check(trayOpen && !trayOpen->requested, "Tray Open overlay is user-started");
        closeBack();
        auto relaunch = openEffect(life.reopen());
        check(relaunch && !relaunch->requested, "Second-launch reopen is user-started");
        closeBack();
        auto workMode = openEffect(life.openWorkMode(10));
        check(workMode && !workMode->requested, "Tray Work Mode is user-started");
        closeBack();
        for (const auto mod : {core::Module::system, core::Module::about, core::Module::addApp}) {
            auto req = openEffect(life.openSettingsModule(mod));
            check(req && req->requested && req->module == mod, "App-requested page open marks requested=true");
            closeBack();
        }
        auto ret = openEffect(life.returnFromProjection());
        check(ret && ret->requested, "Return from Projection marks requested=true");
        closeBack();
        // Refused open clears initialModuleRequest so the next user open stays user-started.
        life.setAppLaunchInFlight(true);
        check(life.openSettingsModule(core::Module::about).empty() && !life.initialModuleRequest(),
              "A refused Settings/About open clears initialModuleRequest");
        life.setAppLaunchInFlight(false);
        auto afterRefusal = openEffect(life.toggle());
        check(afterRefusal && !afterRefusal->requested && afterRefusal->module != core::Module::about,
              "After a refused open, the next user open is user-started and keeps its normal module");
        closeBack();
        core::SystemOverlayLifecycle settingsLaunch;
        core::SystemOverlayStartup startup; startup.settings = true;
        auto launchSettings = openEffect(settingsLaunch.launch(startup, true));
        check(launchSettings && launchSettings->requested && launchSettings->module == core::Module::system,
              "Launch with --settings marks requested=true");
    }
}
} // namespace

int main(int argc, char** argv) {
    try {
        check(argc == 3, "Pass the explicit Mac lifecycle and Shelf drag oracles");
        const auto bytes = ehud::data::detail::readFile(argv[1], 4 * 1024 * 1024);
        check(bytes.has_value(), "Read the bounded lifecycle oracle");
        const auto source = Json::parse(*bytes);
        check(source["provenance"]["compiledUnchanged"].array().size() == 1, "Unchanged SystemOverlayState source");
        check(source["entranceDuration"].number() == core::SystemOverlayLifecycle::entranceDuration, "SystemHUDView entrance duration");
        raw(source);
        scripts(source);
        contracts();
        openOn();
        const auto shelfBytes = ehud::data::detail::readFile(argv[2], 4 * 1024 * 1024);
        check(shelfBytes.has_value(), "Read the bounded Shelf drag oracle");
        const auto shelfSource = Json::parse(*shelfBytes);
        check(shelfSource["provenance"]["compiledUnchanged"].array().size() == 1, "Unchanged ShelfDragPresentationState source");
        shelfRaw(shelfSource);
        shelfDrag();
        std::cout << "System overlay lifecycle: " << checks << " source/contract checks passed\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "System overlay lifecycle failed after " << checks << ": " << e.what() << '\n';
        return 1;
    }
}
