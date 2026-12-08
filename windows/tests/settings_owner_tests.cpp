// The Settings owner (tools/settings_preview.*) on a hidden window and WARP:
// the four canvases in one DesignModuleOwner on the shared design Context
// (tools/hud_design_overlay_owner.hpp); pose, a projected click on a switch
// that saves its preference, the right-hand list glyphs and the app icon
// roster from the packaged resources, the Center logo chooser's artwork
// decoded on a (queued) executor and rasterized into memory images, the
// layout prompt on the shared confirm bar with its 12 s deadline through the
// owner's wake, park and release on close, and the artwork released when the
// HUD concealed. Synthetic preferences and data folder; no window shown, no
// input injected, no user data.
#include "tools/hud_design_overlay_owner.hpp"
#include "tools/settings_preview.hpp"
#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <objbase.h>
#include "native/watch_appearance.hpp"
#include "core/data/file_io.hpp"
#include "core/module_presentation.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <deque>
#include <iostream>
#include <stdexcept>
#include <typeinfo>
using namespace endfield;
namespace d = modules::design;
namespace m = modules;
namespace gpu = native;
namespace {
unsigned checks{};
void check(bool v, const char* s) { ++checks; if (!v) throw std::runtime_error(s); }
struct Window {
    HWND hwnd{};
    Window() {
        WNDCLASSW c{}; c.lpfnWndProc = DefWindowProcW; c.hInstance = GetModuleHandleW(nullptr); c.lpszClassName = L"EndfieldSettingsOwnerHidden";
        check(RegisterClassW(&c) != 0, "Register owned fixture");
        hwnd = CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP, c.lpszClassName, L"Synthetic", WS_POPUP, 0, 0, 1000, 640, nullptr, nullptr, c.hInstance, nullptr);
        check(hwnd && !IsWindowVisible(hwnd), "Synthetic window hidden");
    }
    ~Window() { if (hwnd) DestroyWindow(hwnd); UnregisterClassW(L"EndfieldSettingsOwnerHidden", GetModuleHandleW(nullptr)); }
};
core::ModulePresentationSample sample(core::Module module) {
    core::ModulePresentationSample s;
    s.selected = s.requested = module;
    s.current.module = module; s.current.contentFrame = core::moduleLocalContentFrame(module);
    s.current.designScreen = true; s.current.hostClip = false; s.current.attached = true; s.current.opacity = 1;
    s.acceptsModuleInput = true;
    return s;
}
core::Point centre(core::Rect r) { return {r.x + r.width / 2, r.y + r.height / 2}; }
void run(const std::filesystem::path& shader, const std::filesystem::path& resources, const std::filesystem::path& wordmark) {
    Window window;
    gpu::Renderer renderer;
    renderer.initialize(window.hwnd, 1000, 640, {gpu::Driver::warpForTests, shader, gpu::RenderTarget::offscreenForTests});
    gpu::LayerRasterizer raster;
    gpu::LayerComposition composition;
    tools::DesignOverlayOptions overlayOptions;
    overlayOptions.raster.pixelsPerPoint = 1; overlayOptions.window = window.hwnd;
    tools::DesignOverlayOwner overlay(raster, overlayOptions);
    auto& context = overlay.context();
    const auto manifestBytes = ehud::data::detail::readFile(resources / "watch-appearance" / "manifest.json", 4 * 1024 * 1024);
    check(manifestBytes.has_value(), "Read the right-hand list's appearance templates");
    const gpu::WatchAppearanceTemplates appearanceTemplates(ehud::data::Json::parse(*manifestBytes, 8u * 1024 * 1024));
    // A synthetic data folder (no custom logo) and a queued executor drained by the test.
    const auto data = std::filesystem::temp_directory_path() / ("ehud-settings-owner-" + std::to_string(GetCurrentProcessId()));
    std::filesystem::remove_all(data); std::filesystem::create_directories(data);
    std::deque<std::pair<std::function<void()>, std::function<void(std::exception_ptr)>>> queue;
    const auto drain = [&] {
        while (!queue.empty()) {
            auto [work, done] = std::move(queue.front()); queue.pop_front();
            std::exception_ptr error;
            try { work(); } catch (...) { error = std::current_exception(); }
            done(error);
        }
    };
    std::vector<ehud::data::Settings> saved;
    tools::SettingsPreviewOptions options;
    options.initial.set("language", "english"); options.initial.set("launchAtLogin", false); options.initial.set("reduceMotion", true);
    options.callbacks.persist = [&](const ehud::data::Settings& s) { saved.push_back(s); };
    options.callbacks.registerShortcut = [](m::SettingsShortcut) -> std::optional<std::string> { return std::nullopt; };
    options.hooks.displays = [] { return std::vector<m::SettingsDisplay>{{"DISPLAY-A", "Fixture Display"}}; };
    options.resources = resources; options.appearance = &appearanceTemplates;
    options.logoPresets = resources / "center-logos"; options.endfieldWordmark = wordmark; options.logoStore = data / "CenterLogo";
    options.submit = [&](std::function<void()> work, std::function<void(std::exception_ptr)> done) { queue.emplace_back(std::move(work), std::move(done)); return true; };
    options.owner.name = "settings";
    options.owner.routing.pointerCapture = 1; options.owner.routing.pointer = 2; options.owner.routing.keyCapture = 1; options.owner.routing.key = 2;
    options.owner.raster.pixelsPerPoint = 1;
    options.owner.fields.window = window.hwnd; options.owner.fields.ownerMessage = WM_APP + 0x47; options.owner.fields.raster.pixelsPerPoint = 1;
    tools::SettingsPreview settings(raster, context, std::move(options));
    auto ownerPtr = settings.takeOwner();
    auto& owner = *ownerPtr;
    check(owner.name() == "settings" && owner.presents(core::Module::system) && owner.presents(core::Module::display) && owner.presents(core::Module::hotkeys)
        && owner.presents(core::Module::about) && !owner.presents(core::Module::notes), "One owner presents System, Display, Hotkeys and About");
    const app::ClientMetrics metrics{1000, 640, 96, 1, 1000, 640};
    owner.resize(metrics); overlay.resize(metrics);
    app::ModuleAppearance appearance; appearance.accentSRGB = {250. / 255, 212. / 255, 31. / 255}; appearance.reduceMotion = true;
    overlay.setAppearance(appearance, 0); owner.setAppearance(appearance, 0);
    d::Context::Appearance a; a.reduceMotion = true; context.apply(a, 0);
    overlay.setOverlayVisible(true, 0); owner.setOverlayVisible(true, 0);
    core::source::DesktopChromeSettings chrome; chrome.viewport = {0, 0, 1000, 640};
    const auto center = core::Matrix4{};
    const auto frame = [&](core::Module module, double t) {
        chrome.module = module;
        const app::ModuleFrame f{center, chrome, sample(module), 1, t, true};
        overlay.update(f); owner.update(f);
        overlay.upload(renderer); owner.upload(renderer);
        std::vector<gpu::LayerCompositionEntry> entries;
        for (const auto& e : owner.entries(module)) entries.push_back(e);
        for (const auto& e : overlay.modalEntries()) entries.push_back(e);
        composition.setEntries(renderer, entries);
        composition.present(renderer);
        renderer.draw(false);
        owner.collected(renderer); overlay.collected(renderer);
        return entries.size();
    };
    const auto rectOf = [&](core::Module module, std::string_view id) -> std::optional<core::Rect> {
        auto& canvas = settings.canvas(module);
        for (auto* c : canvas.page().controls()) if (c->id() == id) return settings.core().clientRect(c->rect(canvas.root()));
        return std::nullopt;
    };
    // --- System: pose and a projected click -------------------------------------------
    // Performance record (not a gate): raster entries and composed entries per page.
    const auto report = [&](const char* page, std::size_t entries) { std::cout << "  " << page << ": " << entries << " composed entries, " << raster.stats().entries << " raster entries\n"; };
    const auto first = frame(core::Module::system, 0);
    report("System", first);
    check(first > 0 && settings.inputModule() == core::Module::system, "System shows and takes input");
    const auto toggle = rectOf(core::Module::system, "focus");
    check(toggle && toggle->width > 0, "The Close when focus lost switch projects to the client");
    const bool before = settings.controller().committed().boolean("closeOnFocusLost");
    const auto at = centre(*toggle);
    owner.pointer({app::PointerKind::move, app::PointerButton::none, at.x, at.y}, .01);
    owner.pointer({app::PointerKind::down, app::PointerButton::left, at.x, at.y}, .02);
    owner.pointer({app::PointerKind::up, app::PointerButton::left, at.x, at.y}, .03);
    check(settings.controller().committed().boolean("closeOnFocusLost") != before && !saved.empty(), "A click on the switch saves the preference");
    check(frame(core::Module::system, .05) > 0, "The switch's change composes");
    // --- Display: the Center logo chooser's artwork ---------------------------------------
    const auto displayEntries = frame(core::Module::display, .2);
    report("Display", displayEntries);
    check(displayEntries > 0 && queue.size() >= 4, "Display starts all four preset logo decodes on build (off the UI thread)");
    auto& display = settings.canvas(core::Module::display);
    check(display.performAccessibilityAction("centerLogo", .25) && display.menuOpen(), "The logo menu opens while decodes are pending");
    drain();
    check(settings.logoArtworks() >= 3, "The preset logos are decoded");
    {
        auto* menu = display.activeMenu();
        check(menu && menu->id() == "logo", "The logo menu stays open when decodes finish");
        std::size_t populated{};
        for (const auto& item : menu->items()) if (item.icon && !item.icon->image.key.empty()) ++populated;
        check(populated >= 3, "Open logo menu tiles populate in place without reopening");
    }
    check(frame(core::Module::display, .3) > 0, "The open icon grid composes with its decoded memory images");
    display.closeMenu();
    check(display.performAccessibilityAction("centerLogo", .35), "Reopened, the tiles keep the cached rasters");
    check(frame(core::Module::display, .4) > 0, "The icon grid composes with its memory images");
    display.closeMenu();
    check(display.performAccessibilityAction("appIcon", .45) && frame(core::Module::display, .5) > 0, "The App / menu bar icon grid composes the packaged icons");
    { const auto back = display.page().back; back(); }
    // --- The layout prompt on the shared bar, its deadline through the owner --------------
    settings.controller().previewScale(1.3, .6);
    auto& bar = context.overlay();
    check(bar.isConfirming() && bar.confirmState().request()->countdown == 12, "Keep this UI scale? asks on the shared bar");
    const auto wake = owner.nextWakeTime(.6);
    check(wake && std::abs(*wake - 1.6) < 1e-9, "The owner wakes at the next second");
    owner.deadline(1.6);
    check(bar.confirmState().request()->countdown == 11, "The countdown follows the owner's wake");
    owner.deadline(12.6); overlay.deadline(12.6);
    check(!settings.controller().scalePending() && !bar.isConfirming(), "Unanswered, the preview reverts and the bar closes");
    frame(core::Module::display, 12.7);
    // P5: SettingsPreview::draggingSlider tracks live slider drags across routed pointer events and cancels on captureLost.
    {
        auto* parallax = [&]() -> d::Slider* {
            for (auto* c : display.page().controls()) if (c->id() == "parallax") return dynamic_cast<d::Slider*>(c);
            return nullptr;
        }();
        check(parallax != nullptr && !settings.draggingSlider(), "Display exposes Parallax slider and starts idle");
        if (!display.page().scrollAreas().empty()) display.page().scrollAreas().front()->setOffset(0);
        const auto p0 = d::convert(d::Point{parallax->layer().bounds().width * .15, parallax->layer().bounds().height * .5}, parallax->layer(), display.root());
        const auto p1 = d::convert(d::Point{parallax->layer().bounds().width * .30, parallax->layer().bounds().height * .5}, parallax->layer(), display.root());
        check(p0.has_value() && p1.has_value(), "Parallax slider coordinates convert into Display root");
        // Route through owner.pointer using clientRect conversion (same path as production Application).
        const auto clientOf = [&](d::Point box) -> core::Point {
            const auto r = settings.core().clientRect({box.x, box.y, 1, 1});
            check(r.has_value(), "Box point projects to client");
            return {r->x, r->y};
        };
        const auto c0 = clientOf(*p0), c1 = clientOf(*p1);
        check(owner.pointer({app::PointerKind::down, app::PointerButton::left, c0.x, c0.y}, 12.71) && settings.draggingSlider(),
            "Pressing Parallax slider through owner turns SettingsPreview::draggingSlider() on");
        owner.pointer({app::PointerKind::move, app::PointerButton::none, c1.x, c1.y, MK_LBUTTON}, 12.72);
        check(settings.draggingSlider(), "Dragging Parallax slider keeps SettingsPreview::draggingSlider() on");
        owner.pointer({app::PointerKind::up, app::PointerButton::left, c1.x, c1.y}, 12.73);
        check(!settings.draggingSlider(), "Releasing Parallax slider turns SettingsPreview::draggingSlider() off");
        // Interrupted drag (cancelInteraction / captureLost): draggingSlider() clears cleanly.
        check(owner.pointer({app::PointerKind::down, app::PointerButton::left, c0.x, c0.y}, 12.74) && settings.draggingSlider(), "Second press starts slider drag");
        owner.cancelInteraction(12.745);
        check(!settings.draggingSlider(), "Cancelling interaction clears SettingsPreview::draggingSlider()");
        // Scroll to Blur amount and verify its routed slider drag toggles draggingSlider() and updates blurAmount.
        auto* blur = [&]() -> d::Slider* {
            for (auto* c : display.page().controls()) if (c->id() == "blur") return dynamic_cast<d::Slider*>(c);
            return nullptr;
        }();
        check(blur != nullptr, "Display exposes Blur amount slider");
        if (!display.page().scrollAreas().empty()) display.page().scrollAreas().front()->setOffset(120);
        const auto b0 = d::convert(d::Point{blur->layer().bounds().width * .10, blur->layer().bounds().height * .5}, blur->layer(), display.root());
        const auto b1 = d::convert(d::Point{blur->layer().bounds().width * .25, blur->layer().bounds().height * .5}, blur->layer(), display.root());
        check(b0.has_value() && b1.has_value(), "Blur slider coordinates convert into Display root");
        const auto cb0 = clientOf(*b0), cb1 = clientOf(*b1);
        check(owner.pointer({app::PointerKind::down, app::PointerButton::left, cb0.x, cb0.y}, 12.75) && settings.draggingSlider(), "Pressing Blur slider starts dragging");
        owner.pointer({app::PointerKind::move, app::PointerButton::none, cb1.x, cb1.y, MK_LBUTTON}, 12.76);
        check(settings.draggingSlider() && std::abs(settings.controller().configuration().number("blurAmount") - .75) > 1e-3,
            "Dragging Blur slider updates blurAmount live while draggingSlider() stays true");
        owner.pointer({app::PointerKind::up, app::PointerButton::left, cb1.x, cb1.y}, 12.77);
        check(!settings.draggingSlider(), "Releasing Blur slider clears draggingSlider()");
        if (!display.page().scrollAreas().empty()) display.page().scrollAreas().front()->setOffset(0);
        auto restore = settings.controller().committed(); restore.set("parallaxIntensity", 1.); restore.set("blurAmount", .75); settings.controller().update(std::move(restore), 12.78);
    }
    // Display > Modules: the list glyphs come from the packaged appearance templates.
    check(!display.hasBattery(), "Settings canvases start without a battery reading");
    settings.setHasBattery(true);
    check(display.hasBattery() && settings.canvas(core::Module::system).hasBattery(), "SettingsPreview::setHasBattery forwards to every Settings canvas");
    settings.setHasBattery(false);
    check(display.performAccessibilityAction("modules", 12.79), "Modules opens from Display");
    const auto modulesEntries = frame(core::Module::display, 12.8);
    report("Display > Modules", modulesEntries);
    check(modulesEntries > 0 && display.section() == "modules", "The Modules page composes its glyph rows");
    // --- Close: park and release ------------------------------------------------------------
    const auto resident = raster.stats().entries;
    // The host's close: overlayClosing, the close's frames (the page stays
    // active and drawn, taking no input), then the hidden HUD.
    owner.overlayClosing(13); overlay.overlayClosing(13);
    check(frame(core::Module::display, 13.05) > 0 && display.isActive() && display.section() == "modules" && !owner.capturesPointer(),
        "Through the close Display stays active and drawn on its Modules page, taking no input");
    owner.hostEvent({app::HostEvent::Kind::overlayConcealed}, 13.1); overlay.hostEvent({app::HostEvent::Kind::overlayConcealed}, 13.1);
    check(settings.logoArtworks() == 0 && !display.isActive(), "The concealed HUD leaves the page and keeps no decoded logo artwork");
    frame(core::Module::system, 13.2);
    check(raster.stats().entries <= resident, "Closing parks what is not shown");
    composition.detach(renderer);
    owner.release(renderer); overlay.release(renderer);
    std::filesystem::remove_all(data);
    check(!IsWindowVisible(window.hwnd) && renderer.stats().presents == 0, "The fixture never shows a window");
}
// The left group on the released 1.3.0 settings (Simplified Chinese, motion
// on, update status "Up to date": the stamp) at a held design density: the
// real switches (core::ModulePresentation, directional leave and entrance)
// System -> Display -> Hotkeys -> About, the update check moving checking ->
// current while About is shown, Credits and a credit link, back, the feedback
// and GitHub links, Check (published synchronously, as the windowsUpdates
// area does), away and back; then a close and a fresh opening straight on
// About. Every owner call runs each frame at 60 Hz with upload and collected,
// and none may throw; every settled page composes.
void aboutTour(const std::filesystem::path& shader, const std::filesystem::path& resources, const std::filesystem::path& wordmark, double density) {
    using Phase = m::SettingsUpdatePhase;
    Window window;
    gpu::Renderer renderer;
    renderer.initialize(window.hwnd, 1000, 640, {gpu::Driver::warpForTests, shader, gpu::RenderTarget::offscreenForTests});
    gpu::LayerRasterizer raster;
    (void)raster.setDefaultFontLanguage(core::TextRegion::simplifiedChinese);
    gpu::LayerComposition composition;
    tools::DesignOverlayOptions overlayOptions;
    overlayOptions.raster.pixelsPerPoint = 1; overlayOptions.window = window.hwnd;
    tools::DesignOverlayOwner overlay(raster, overlayOptions);
    auto& context = overlay.context();
    const auto manifestBytes = ehud::data::detail::readFile(resources / "watch-appearance" / "manifest.json", 4 * 1024 * 1024);
    check(manifestBytes.has_value(), "Read the right-hand list's appearance templates");
    const gpu::WatchAppearanceTemplates appearanceTemplates(ehud::data::Json::parse(*manifestBytes, 8u * 1024 * 1024));
    const auto data = std::filesystem::temp_directory_path() / ("ehud-settings-about-" + std::to_string(GetCurrentProcessId()));
    std::filesystem::remove_all(data); std::filesystem::create_directories(data);
    std::deque<std::pair<std::function<void()>, std::function<void(std::exception_ptr)>>> queue;
    const auto status = [](Phase phase) {
        m::SettingsUpdateStatus s;
        s.phase = phase; s.latestVersion = phase == Phase::idle || phase == Phase::checking ? "" : "1.3.0";
        s.title = phase == Phase::current ? "已是最新版本" : phase == Phase::checking ? "正在检查更新…" : "";
        s.releaseURL = "https://github.com/DDDuoDuo/EndfieldHUD/releases/tag/v1.3.0";
        s.automaticallyInstalls = true; s.canCheck = phase != Phase::installing; s.canSetAutomatic = true;
        s.automaticTitle = "每日检查更新";
        return s;
    };
    tools::SettingsPreview* self{};
    std::vector<std::string> links;
    unsigned checksAsked{};
    tools::SettingsPreviewOptions options;
    options.language = core::Language::simplifiedChinese;
    options.initial.set("language", "simplifiedChinese"); options.initial.set("launchAtLogin", false); options.initial.set("reduceMotion", false);
    options.initial.set("hudScale", 1.2);
    options.callbacks.persist = [](const ehud::data::Settings&) {};
    options.callbacks.registerShortcut = [](m::SettingsShortcut) -> std::optional<std::string> { return std::nullopt; };
    options.callbacks.openLink = [&](std::string_view url) { links.emplace_back(url); };
    // The windowsUpdates area publishes "checking" inside activate (application.cpp checkUpdates -> refreshUpdateStatus).
    options.callbacks.checkUpdates = [&] { ++checksAsked; if (self) self->controller().setUpdateStatus(status(Phase::checking)); };
    options.callbacks.automaticUpdates = [](bool) {};
    options.hooks.displays = [] { return std::vector<m::SettingsDisplay>{{"DISPLAY-A", "Fixture Display"}}; };
    options.hooks.about.version = "1.3.0 (19)"; options.hooks.about.repository = "https://github.com/DDDuoDuo/EndfieldHUD";
    options.resources = resources; options.appearance = &appearanceTemplates;
    options.logoPresets = resources / "center-logos"; options.endfieldWordmark = wordmark; options.logoStore = data / "CenterLogo";
    options.submit = [&](std::function<void()> work, std::function<void(std::exception_ptr)> done) { queue.emplace_back(std::move(work), std::move(done)); return true; };
    options.owner.name = "settings";
    options.owner.routing.pointerCapture = 1; options.owner.routing.pointer = 2; options.owner.routing.keyCapture = 1; options.owner.routing.key = 2;
    options.owner.raster.pixelsPerPoint = 1;
    options.owner.fields.window = window.hwnd; options.owner.fields.ownerMessage = WM_APP + 0x47; options.owner.fields.raster.pixelsPerPoint = 1;
    tools::SettingsPreview settings(raster, context, std::move(options));
    self = &settings;
    settings.controller().setUpdateStatus(status(Phase::current));
    auto ownerPtr = settings.takeOwner();
    auto& owner = *ownerPtr;
    const app::ClientMetrics metrics{1000, 640, 96, 1, 1000, 640};
    owner.resize(metrics); overlay.resize(metrics);
    app::ModuleAppearance appearance; appearance.language = core::Language::simplifiedChinese;
    appearance.accentSRGB = {250. / 255, 212. / 255, 31. / 255}; appearance.reduceMotion = false;
    overlay.setAppearance(appearance, 0); owner.setAppearance(appearance, 0);
    overlay.holdDensity(density);
    core::source::DesktopChromeSettings chrome; chrome.viewport = {0, 0, 1000, 640};
    const auto center = core::Matrix4{};
    constexpr std::array left{core::Module::system, core::Module::display, core::Module::hotkeys, core::Module::about};
    std::optional<core::ModulePresentation> presentation;
    double t{}, opened{};
    std::size_t peakRaster{}, peakRenderer{};
    std::string where = "open";
    // Names the call, the page and the time of any failure (the bug left no record).
    const auto call = [&](const char* what, auto&& f) {
        try { return f(); }
        catch (const std::exception& e) {
            throw std::runtime_error("density " + std::to_string(density) + " at " + where + " t=" + std::to_string(t) + " " + what + " threw " + typeid(e).name() + ": " + e.what());
        } catch (...) {
            throw std::runtime_error("density " + std::to_string(density) + " at " + where + " t=" + std::to_string(t) + " " + what + " threw a non-standard exception");
        }
    };
    const auto frame = [&] {
        while (!queue.empty()) {
            auto [work, done] = std::move(queue.front()); queue.pop_front();
            std::exception_ptr error;
            try { work(); } catch (...) { error = std::current_exception(); }
            call("utility completion", [&] { done(error); });
        }
        if (const auto w = call("nextWakeTime", [&] { return owner.nextWakeTime(t); }); w && *w <= t) call("deadline", [&] { return owner.deadline(t); });
        if (const auto w = overlay.nextWakeTime(t); w && *w <= t) call("overlay deadline", [&] { return overlay.deadline(t); });
        const auto sample = presentation->sample(t).presentation;
        chrome.module = sample.requested;
        const app::ModuleFrame f{center, chrome, sample, static_cast<float>(std::clamp((t - opened) / .3, 0., 1.)), t, true};
        call("overlay update", [&] { overlay.update(f); });
        call("update", [&] { owner.update(f); });
        (void)call("requiresFrames", [&] { return owner.requiresFrames(t); });
        call("overlay upload", [&] { overlay.upload(renderer); });
        call("upload", [&] { owner.upload(renderer); });
        std::vector<gpu::LayerCompositionEntry> entries;
        std::size_t moduleEntries{};
        call("publish", [&] {
            for (const auto& e : owner.entries(sample.current.module)) entries.push_back(e);
            if (sample.incoming) for (const auto& e : owner.entries(sample.incoming->module)) entries.push_back(e);
            moduleEntries = entries.size();
            for (const auto& e : overlay.modalEntries()) entries.push_back(e);
        });
        const auto fontRevision = raster.fontRevision();
        for (const auto& e : entries) if (e.scene->fontRevision() != fontRevision) e.scene->refreshTypography();
        call("compose", [&] { composition.setEntries(renderer, entries); composition.present(renderer); renderer.draw(false); });
        call("collected", [&] { owner.collected(renderer); overlay.collected(renderer); });
        peakRaster = std::max(peakRaster, raster.stats().resourceBytes);
        peakRenderer = std::max(peakRenderer, renderer.stats().resourceBytes);
        return moduleEntries;
    };
    // Plays `seconds` at 60 Hz; a settled page must compose.
    const auto play = [&](double seconds) {
        std::size_t last{};
        for (const double end = t + seconds; t < end;) { t += 1. / 60; last = frame(); }
        check(!presentation->isTransitioning(), "The switch settles");
        check(last > 0, ("The settled page composes: " + where).c_str());
        return last;
    };
    const auto select = [&](core::Module module, const char* name) {
        where = name;
        (void)presentation->select(module, t, true, false);
        play(1.2);
    };
    const auto act = [&](core::Module module, std::string_view id, const char* name) {
        where = name;
        check(call("action", [&] { return settings.canvas(module).performAccessibilityAction(id, t); }), name);
    };
    const auto open = [&](core::Module module) {
        presentation.emplace(module);
        for (const auto m : left) presentation->setDesignScreen(m, true);
        opened = t;
        call("open", [&] { overlay.setOverlayVisible(true, t); owner.setOverlayVisible(true, t); });
        (void)presentation->beginEntrance(t, false);
        const auto sample = presentation->sample(t).presentation;
        call("prewarm", [&] { owner.prewarm({center, chrome, sample, 0.f, t, false}); });
    };
    const auto close = [&] {
        where = "close";
        call("close", [&] { owner.overlayClosing(t); overlay.overlayClosing(t); });
        t += .5; frame();
        call("concealed", [&] { owner.hostEvent({app::HostEvent::Kind::overlayConcealed}, t); overlay.hostEvent({app::HostEvent::Kind::overlayConcealed}, t); });
        t += .1; frame();
    };
    auto& about = settings.canvas(core::Module::about);
    // A failure still detaches and releases before the renderer goes (teardown
    // with published scenes would fault and hide the message).
    try {
    // --- The left group in one opened HUD ---------------------------------------------
    open(core::Module::system);
    where = "System"; play(1.2);
    select(core::Module::display, "Display");
    select(core::Module::hotkeys, "Hotkeys");
    select(core::Module::about, "About");
    check(about.section() == "main" && settings.inputModule() == core::Module::about, "About shows and takes input");
    // The daily check runs while About is shown: checking, then the stamp again.
    where = "About checking"; settings.controller().setUpdateStatus(status(Phase::checking)); play(.8);
    where = "About current"; settings.controller().setUpdateStatus(status(Phase::current)); play(1.2);
    act(core::Module::about, "credits", "Credits"); play(1.2);
    check(about.section() == "credits", "Credits opens");
    act(core::Module::about, "credit:1:open", "Credit link"); play(.6);
    where = "Credits back"; call("back", [&] { const auto back = about.page().back; back(); }); play(1.2);
    check(about.section() == "main", "Back returns to About");
    act(core::Module::about, "feedback:open", "Feedback link"); play(.6);
    act(core::Module::about, "github:open", "GitHub link"); play(.6);
    check(links.size() == 3 && links[1].find("qq.com") != std::string::npos, "The links open (the questionnaire in Simplified Chinese)");
    act(core::Module::about, "updates", "Check"); play(1.5);
    check(checksAsked == 1, "Check asks the area");
    where = "Check current"; settings.controller().setUpdateStatus(status(Phase::current)); play(1.5);
    select(core::Module::system, "System again");
    select(core::Module::about, "About again");
    where = "About failed"; { auto s = status(Phase::failed); s.title = "检查失败"; s.detail = "GitHub 暂时无法访问"; settings.controller().setUpdateStatus(s); } play(1.2);
    where = "About available"; { auto s = status(Phase::available); s.latestVersion = "1.3.1"; s.title = "发现新版本"; settings.controller().setUpdateStatus(s); } play(1.2);
    where = "About current again"; settings.controller().setUpdateStatus(status(Phase::current)); play(1.2);
    const auto group = raster.stats();
    close();
    // --- A fresh opening straight on About (tray "About") ---------------------------
    open(core::Module::about);
    where = "Fresh About"; play(1.5);
    where = "Fresh About checking"; settings.controller().setUpdateStatus(status(Phase::checking)); play(.8);
    where = "Fresh About current"; settings.controller().setUpdateStatus(status(Phase::current)); play(1.5);
    select(core::Module::display, "Display after fresh About");
    select(core::Module::about, "About after Display");
    close();
    std::cout << "  density " << density << ": raster " << group.entries << " entries, " << group.resourceBytes / (1024 * 1024) << " MiB after the tour (peak "
              << peakRaster / (1024 * 1024) << " of " << gpu::LayerRasterizer::maximumResourceBytes / (1024 * 1024) << " MiB); renderer peak "
              << peakRenderer / (1024 * 1024) << " MiB\n";
    } catch (const std::exception& e) {
        std::cerr << "Settings About tour: " << e.what() << std::endl;
        try { composition.detach(renderer); owner.release(renderer); overlay.release(renderer); } catch (...) {}
        std::error_code ignored;
        std::filesystem::remove_all(data, ignored);
        throw;
    }
    composition.detach(renderer);
    owner.release(renderer); overlay.release(renderer);
    std::filesystem::remove_all(data);
    check(!IsWindowVisible(window.hwnd) && renderer.stats().presents == 0, "The fixture never shows a window");
}
}
int wmain(int argc, wchar_t** argv) {
    const auto com = CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    try {
        check(SUCCEEDED(com) && argc == 4, "Pass the shader, windows/resources and Resources/EndfieldIndustriesSource.png");
        run(argv[1], argv[2], argv[3]);
        for (const double density : {1.5, 1.8, 2.4}) aboutTour(argv[1], argv[2], argv[3], density);
        CoUninitialize();
        std::cout << "Settings owner: " << checks << " checks passed\n";
        return 0;
    } catch (const std::exception& e) {
        if (SUCCEEDED(com)) CoUninitialize();
        std::cerr << "Settings owner after " << checks << ": " << e.what() << '\n';
        return 1;
    }
}
#else
int main() { return 0; }
#endif
