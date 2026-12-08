#include "native/charge_indicator_panel.hpp"
#ifdef _WIN32
#include "native/charge_alert_automation.hpp"
#include "native/font_resources.hpp"
#include "native/hud_design_scene.hpp"
#include "native/hud_design_text_metrics.hpp"
#include "native/layer_scene.hpp"
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <windowsx.h>
#include <shellscalingapi.h>
#include <uiautomation.h>
#include <algorithm>
#include <array>
#include <cmath>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

namespace endfield::native {
namespace {
namespace m = modules;
namespace d = modules::design;
using Json = ehud::data::Json;
using Matrix = core::Matrix4;
constexpr wchar_t windowClassName[] = L"EndfieldHUDChargeAlertPanel";
constexpr wchar_t stripWindowClassName[] = L"EndfieldHUDChargeEditorStrip";
// A UI Automation press, posted to this panel's own window (never the HUD's).
constexpr UINT invokeMessage = WM_APP + 0x0C41;
constexpr UINT_PTR dragMoveTimer = 1;
// A presentation postpones by at most this much: a first frame stalled
// longer (a blocked UI thread) still plays its entrance from the start, but
// the alert's deadlines never drift further from the host clock.
constexpr double maximumFirstFrameLag = 1.0;

// Monotonic seconds (QueryPerformanceCounter) for the panel's own timings.
double clockSeconds() noexcept {
    LARGE_INTEGER frequency{}, counter{};
    QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&counter);
    return frequency.QuadPart ? static_cast<double>(counter.QuadPart) / static_cast<double>(frequency.QuadPart) : 0;
}

std::wstring wide(const std::string& text) {
    if (text.empty()) return {};
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), nullptr, 0);
    std::wstring out(static_cast<std::size_t>(std::max(count, 0)), L'\0');
    if (count > 0) MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), static_cast<int>(text.size()), out.data(), count);
    return out;
}
// Opts a renderer into a device without driver worker threads once
// RendererOptions offers it (detected at compile time; no effect before).
template <class Options> void preferThreadFreeDevice(Options& options) {
    if constexpr (requires { options.preventDriverThreads = true; }) options.preventDriverThreads = true;
}
} // namespace

std::uint32_t chargeAlertWindowStyle(bool clickThroughLayered) noexcept {
    return WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_NOREDIRECTIONBITMAP |
           (clickThroughLayered ? WS_EX_LAYERED | WS_EX_TRANSPARENT : 0);
}
// Work areas in physical virtual-desktop pixels (per-monitor-v2 process),
// stable monitor identity and the internal panel (Mac prefers built-in).
ChargeScreenScan scanChargeScreens() {
    struct Path { std::wstring gdi, device; bool internal{}; };
    std::vector<Path> paths;
    UINT32 pathCount = 0, modeCount = 0;
    if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &pathCount, &modeCount) == ERROR_SUCCESS && pathCount && pathCount < 64) {
        std::vector<DISPLAYCONFIG_PATH_INFO> info(pathCount);
        std::vector<DISPLAYCONFIG_MODE_INFO> modes(modeCount);
        if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &pathCount, info.data(), &modeCount, modes.data(), nullptr) == ERROR_SUCCESS) {
            for (UINT32 n = 0; n < pathCount; ++n) {
                DISPLAYCONFIG_SOURCE_DEVICE_NAME source{};
                source.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
                source.header.size = sizeof source;
                source.header.adapterId = info[n].sourceInfo.adapterId;
                source.header.id = info[n].sourceInfo.id;
                if (DisplayConfigGetDeviceInfo(&source.header) != ERROR_SUCCESS) continue;
                DISPLAYCONFIG_TARGET_DEVICE_NAME target{};
                target.header.type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME;
                target.header.size = sizeof target;
                target.header.adapterId = info[n].targetInfo.adapterId;
                target.header.id = info[n].targetInfo.id;
                Path path{source.viewGdiDeviceName, {}, false};
                if (DisplayConfigGetDeviceInfo(&target.header) == ERROR_SUCCESS) path.device = target.monitorDevicePath;
                const auto technology = info[n].targetInfo.outputTechnology;
                path.internal = technology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INTERNAL ||
                                technology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_DISPLAYPORT_EMBEDDED ||
                                technology == DISPLAYCONFIG_OUTPUT_TECHNOLOGY_UDI_EMBEDDED;
                paths.push_back(std::move(path));
            }
        }
    }
    struct Context { ChargeScreenScan scan; std::vector<Path>* paths; std::optional<std::size_t> primary; } context{{}, &paths, {}};
    EnumDisplayMonitors(nullptr, nullptr, [](HMONITOR monitor, HDC, LPRECT, LPARAM data) -> BOOL {
        auto& c = *reinterpret_cast<Context*>(data);
        if (c.scan.screens.size() >= 32) return FALSE;
        MONITORINFOEXW info{};
        info.cbSize = sizeof info;
        if (!GetMonitorInfoW(monitor, &info)) return TRUE;
        UINT dx = 96, dy = 96;
        if (FAILED(GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &dx, &dy)) || !dx) dx = 96;
        std::wstring identity = info.szDevice;
        bool internal = false;
        for (const auto& path : *c.paths)
            if (path.gdi == info.szDevice) { if (!path.device.empty()) identity = path.device; internal = path.internal; break; }
        const std::u16string units(identity.begin(), identity.end());
        const auto& r = info.rcWork;
        c.scan.screens.push_back({m::chargeScreenID(units), {static_cast<double>(r.left), static_cast<double>(r.top),
                                  static_cast<double>(r.right - r.left), static_cast<double>(r.bottom - r.top)}, dx / 96.0});
        c.scan.identities.push_back(identity);
        if (internal && !c.scan.preferred) c.scan.preferred = c.scan.screens.size() - 1;
        if ((info.dwFlags & MONITORINFOF_PRIMARY) && !c.primary) c.primary = c.scan.screens.size() - 1;
        return TRUE;
    }, reinterpret_cast<LPARAM>(&context));
    if (!context.scan.preferred) context.scan.preferred = context.primary;
    return std::move(context.scan);
}

struct ChargeIndicatorPanel::Impl {
    // OverlayController.editorSizeID / editorLengthID.
    static constexpr const char* sizeID = "chargeBar.size";
    static constexpr const char* lengthID = "chargeBar.length";
    // A UI Automation action waiting for the window procedure (a pill press or
    // a slider value), for the edit of `generation` only.
    struct PendingAction { std::string id; std::optional<double> value; std::uint64_t generation{}; };
    LayerRasterizer* raster;
    ChargePanelOptions options;
    PositionFinished finished;
    m::ChargeOverlayState state;
    m::ChargeIndicatorAppearance appearance;
    std::optional<m::ChargeTelemetry> telemetry;
    ChargeIndicatorScene scene;
    LayerScene anchor;
    LayerComposition composition;
    Renderer renderer;
    HWND window{};
    bool layered{}, shown{}, initialized{}, published{}, editingStyle{}, dirty{true}, animatedLastFrame{};
    std::uint64_t contentRevision{};
    bool contentDirty{true};
    std::optional<m::ChargePanelLayout> layout;
    double time{};
    std::string label, titled, failure;
    std::optional<std::uint64_t> failedGeneration;
    // Created on the first WM_GETOBJECT for the window's UIA root.
    std::unique_ptr<ChargeAlertAutomation> automation;
    // The bar editor's strip (PositionCanvas.editor): its own small fixed
    // window, design environment (the alert's theme, accent, language and
    // opening monitor DPI), the strip and its scene at 0.7. An editor that
    // finished waits in `retired` until the scene holds none of its layers.
    NativeDesignTextMeasurer measurer;
    d::Environment env;
    std::unique_ptr<d::PlacementEditor> editor;
    std::vector<std::unique_ptr<d::PlacementEditor>> retired;
    NativeDesignScene strip;
    LayerComposition stripComposition;
    Renderer stripRenderer;
    HWND stripWindow{};
    std::optional<core::Rect> stripWindowRect;
    const d::Layer* stripTree{}; // the tree the strip scene last synced
    bool stripInitialized{}, stripPublished{}, stripShown{}, stripDirty{}, stripAnimatedLastFrame{};
    std::uint32_t stripTargetWidth{}, stripTargetHeight{};
    std::uint64_t stripContentRevision{};
    std::vector<LayerCompositionEntry> stripEntries;
    bool pointerPressed{}, tracking{};
    bool pendingDragMove{}, dragTimerArmed{};
    std::optional<core::Point> pendingSliderScreen;
    std::optional<double> lastMoveAt;
    double refreshPeriod{1.0 / 60.0};
    std::uint32_t targetWidth{}, targetHeight{};
    std::vector<LayerCompositionEntry> entries;
    std::vector<PendingAction> pending;
    // Residency counters (creations, parks, device recoveries).
    std::uint64_t creations{}, parks{}, recoveries{}, postponements{}, renders{}, positionMoves{}, resizes{};
    std::uint64_t stripRenders{}, stripMoves{}, stripResizes{};
    double creationMilliseconds{}, firstFrameMilliseconds{}, postponedMilliseconds{};
    // The state was visible on the previous frame: the next frame continues
    // a presentation instead of starting one.
    bool presenting{};
    // Nesting of this panel's window procedure: the window is never parked
    // from inside its own message (a press or key that ends an edit).
    unsigned procedureDepth{};

    static LayerRasterOptions stripOptions() {
        LayerRasterOptions o;
        o.magnification = m::chargeEditorStripScale; // the strip's text and layers raster for 0.7
        return o;
    }
    Impl(LayerRasterizer& r, ChargePanelOptions o, PositionFinished f)
        : raster(&r), options(std::move(o)), finished(std::move(f)), scene(r, "charge.alert"), anchor(r), measurer(r),
          strip(r, stripOptions(), "charge.alert.strip") {
        const Json empty = Json::Object{{"bounds", Json::Array{0, 0, 1, 1}}, {"children", Json::Array{}}};
        anchor.load(empty, {});
        env.text.measurer = &measurer;
        env.text.uppercase = nativeUppercase();
        env.text.magnification = m::chargeEditorStripScale;
        env.characters = nativeCharacterRules();
        entries.reserve(64);
        stripEntries.reserve(64);
    }
    ~Impl() { destroy(); }

    static LRESULT CALLBACK procedure(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
        if (message == WM_NCCREATE) {
            const auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
        }
        auto* self = reinterpret_cast<Impl*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        if (!self) return DefWindowProcW(hwnd, message, wparam, lparam);
        struct Depth {
            unsigned& value;
            explicit Depth(unsigned& v) noexcept : value(v) { ++value; }
            ~Depth() { --value; }
            Depth(const Depth&) = delete;
            Depth& operator=(const Depth&) = delete;
        } depth(self->procedureDepth);
        try {
            switch (message) {
            // The strip never activates, so Esc and Return stay with the bar (Mac d7e98098).
            case WM_MOUSEACTIVATE: return hwnd != self->stripWindow && self->state.editingPosition() ? MA_ACTIVATE : MA_NOACTIVATE;
            case WM_NCHITTEST: return self->state.editingPosition() ? HTCLIENT : HTTRANSPARENT;
            case WM_LBUTTONDOWN: case WM_MOUSEMOVE: case WM_LBUTTONUP: {
                POINT p{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
                ClientToScreen(hwnd, &p);
                const core::Point screen{static_cast<double>(p.x), static_cast<double>(p.y)};
                if (message == WM_LBUTTONDOWN) { SetCapture(hwnd); self->input(PointerKind::down, screen); }
                else if (message == WM_MOUSEMOVE) {
                    if (hwnd == self->stripWindow) self->trackLeave(hwnd);
                    self->input(PointerKind::move, screen);
                } else {
                    self->input(PointerKind::up, screen);
                    if (IsWindow(hwnd) && GetCapture() == hwnd) ReleaseCapture();
                }
                return 0;
            }
            case WM_MOUSELEAVE:
                if (hwnd == self->stripWindow) { self->tracking = false; self->hover(std::nullopt); }
                return 0;
            case WM_CAPTURECHANGED: self->input(PointerKind::cancel, {}); return 0;
            case WM_TIMER:
                if (wparam == dragMoveTimer) {
                    self->killDragTimer();
                    if (self->state.editingPosition()) {
                        if (self->pendingSliderScreen) {
                            self->lastMoveAt = self->dragClock();
                            self->applyPendingSlider();
                        } else if (self->pendingDragMove) {
                            self->lastMoveAt = self->dragClock();
                            self->applyDragPosition();
                        }
                    }
                    return 0;
                }
                break;
            case WM_KEYDOWN: case WM_SYSKEYDOWN:
                if (self->keyDown(static_cast<unsigned>(wparam))) return 0;
                break;
            case WM_CLOSE:
                // Alt+F4 on the editor discards, like Escape; the alert never closes itself.
                if (self->state.editingPosition()) self->discard();
                return 0;
            case WM_DISPLAYCHANGE: case WM_DPICHANGED:
                if (hwnd == self->window) self->screensChanged();
                return 0;
            case WM_GETOBJECT:
                // Only the panel's current window (not one being created or closed).
                if (hwnd == self->window && ChargeAlertAutomation::rootRequest(lparam)) return self->automationFor(hwnd).answer(wparam, lparam);
                break;
            case invokeMessage:
                self->automationActions(static_cast<std::uint64_t>(lparam));
                return 0;
            case WM_SETTINGCHANGE:
                if (hwnd == self->window && wparam == SPI_SETWORKAREA) self->screensChanged();
                break;
            default: break;
            }
        } catch (...) {
            // Input/notification failures must not escape the window procedure.
        }
        return DefWindowProcW(hwnd, message, wparam, lparam);
    }

    void ensureWindow() {
        if (window) return;
        static const ATOM atom = [] {
            WNDCLASSEXW c{};
            c.cbSize = sizeof c;
            c.lpfnWndProc = procedure;
            c.hInstance = GetModuleHandleW(nullptr);
            c.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            c.lpszClassName = windowClassName;
            return RegisterClassExW(&c);
        }();
        if (!atom && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) throw std::runtime_error("Register charge alert window class");
        const auto r = layout ? layout->window : core::Rect{0, 0, 300, 84};
        const int w = std::max(1, static_cast<int>(std::lround(r.width))), h = std::max(1, static_cast<int>(std::lround(r.height)));
        const auto [initW, initH] = layout ? desiredTargetSize(*layout)
                                           : std::pair<std::uint32_t, std::uint32_t>{static_cast<std::uint32_t>(w), static_cast<std::uint32_t>(h)};
        auto create = [&](bool clickThroughLayered) {
            const DWORD style = chargeAlertWindowStyle(clickThroughLayered);
            HWND hwnd = CreateWindowExW(style, windowClassName, L"EndfieldHUD", WS_POPUP, static_cast<int>(std::lround(r.x)),
                                        static_cast<int>(std::lround(r.y)), w, h, nullptr, nullptr, GetModuleHandleW(nullptr), this);
            if (hwnd && clickThroughLayered) SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
            return hwnd;
        };
        const double start = clockSeconds();
        RendererOptions rendererOptions;
        rendererOptions.shaderPath = options.shader;
        // A few dozen quads need no driver worker threads: once the renderer
        // offers D3D11_CREATE_DEVICE_PREVENT_INTERNAL_THREADING_OPTIMIZATIONS
        // (requested from the host; about half of a device's driver threads
        // on the test laptop), the alert's device opts in.
        preferThreadFreeDevice(rendererOptions);
        if (options.hiddenForTests) {
            rendererOptions.driver = options.hardwareForProbe ? Driver::hardware : Driver::warpForTests;
            rendererOptions.target = RenderTarget::offscreenForTests;
        }
        // Click-through layered first; a compositor that refuses a layered
        // target falls back to hit-test transparency (same-thread only).
        for (const bool clickThrough : {true, false}) {
            window = create(clickThrough);
            if (!window) continue;
            try {
                renderer.initialize(window, initW, initH, rendererOptions);
                targetWidth = initW;
                targetHeight = initH;
                layered = clickThrough;
                initialized = true;
                break;
            } catch (...) {
                closeWindow();
                if (!clickThrough) throw;
            }
        }
        if (!window) throw std::runtime_error("Create charge alert window");
        refreshDisplayRate();
        titled.clear();
        published = false;
        dirty = true;
        creationMilliseconds = 1000.0 * (clockSeconds() - start);
        ++creations;
    }
    void ensureStripWindow() {
        if (stripWindow || !window || !layout || !layout->strip) return;
        static const ATOM atom = [] {
            WNDCLASSEXW c{};
            c.cbSize = sizeof c;
            c.lpfnWndProc = procedure;
            c.hInstance = GetModuleHandleW(nullptr);
            c.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            c.lpszClassName = stripWindowClassName;
            return RegisterClassExW(&c);
        }();
        if (!atom && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) throw std::runtime_error("Register charge editor strip window class");
        const auto& r = *layout->strip;
        const int x = static_cast<int>(std::lround(r.x)), y = static_cast<int>(std::lround(r.y));
        const int w = std::max(1, static_cast<int>(std::lround(r.width))), h = std::max(1, static_cast<int>(std::lround(r.height)));
        const DWORD style = WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_NOREDIRECTIONBITMAP;
        // Owned by the bar window so the strip always stays above the bar in Z-order.
        stripWindow = CreateWindowExW(style, stripWindowClassName, L"EndfieldHUD", WS_POPUP, x, y, w, h,
                                      window, nullptr, GetModuleHandleW(nullptr), this);
        if (!stripWindow) throw std::runtime_error("Create charge editor strip window");
        RendererOptions rendererOptions;
        rendererOptions.shaderPath = options.shader;
        preferThreadFreeDevice(rendererOptions);
        if (options.hiddenForTests) {
            rendererOptions.driver = options.hardwareForProbe ? Driver::hardware : Driver::warpForTests;
            rendererOptions.target = RenderTarget::offscreenForTests;
        }
        try {
            stripRenderer.initialize(stripWindow, static_cast<std::uint32_t>(w), static_cast<std::uint32_t>(h), rendererOptions);
        } catch (...) {
            destroyStripWindow();
            throw;
        }
        stripWindowRect = r;
        stripTargetWidth = static_cast<std::uint32_t>(w);
        stripTargetHeight = static_cast<std::uint32_t>(h);
        stripInitialized = true;
        stripPublished = false;
        stripShown = false;
        stripDirty = true;
        stripAnimatedLastFrame = false;
        stripContentRevision = 0;
    }
    void destroyStripWindow() noexcept {
        if (stripInitialized) {
            try { stripComposition.detach(stripRenderer); } catch (...) {}
            (void)strip.park(stripRenderer);
        }
        if (!strip.holdsArtwork()) stripTree = nullptr;
        stripRenderer.reset();
        stripWindowRect.reset();
        stripTargetWidth = stripTargetHeight = 0;
        stripInitialized = false;
        stripPublished = false;
        stripShown = false;
        stripDirty = false;
        stripAnimatedLastFrame = false;
        stripContentRevision = 0;
        tracking = false;
        if (!stripWindow) return;
        const HWND closing = std::exchange(stripWindow, nullptr);
        SetWindowLongPtrW(closing, GWLP_USERDATA, 0);
        DestroyWindow(closing);
    }
    // UIA clients go with the window; messages arriving while it is
    // destroyed no longer reach this panel.
    void closeWindow() noexcept {
        if (automation) { automation->disconnect(); automation.reset(); }
        killDragTimer();
        pendingDragMove = false;
        pendingSliderScreen.reset();
        lastMoveAt.reset();
        editingStyle = false; // a new window starts click-through
        tracking = false;
        if (!window) return;
        const HWND closing = std::exchange(window, nullptr);
        SetWindowLongPtrW(closing, GWLP_USERDATA, 0);
        DestroyWindow(closing);
    }
    void destroy() noexcept {
        if (automation) { automation->disconnect(); automation.reset(); }
        destroyStripWindow();
        if (initialized) {
            // Each step on its own: a lost or reset renderer may refuse one,
            // and the scenes still mark everything for reinstallation.
            try { composition.detach(renderer); } catch (...) {}
            (void)scene.release(renderer);
        }
        renderer.reset();
        targetWidth = targetHeight = 0;
        initialized = false;
        published = false;
        closeWindow();
        shown = false;
    }

    double unit() const {
        const auto screen = state.selectedScreen();
        return screen ? screen->pixelsPerPoint : 1;
    }
    double stripUnit() const noexcept { return state.stripPixelsPerPoint(); }
    void content() {
        const double density = state.barSettings().scale * unit();
        ChargeIndicatorSceneContent key;
        key.appearance = appearance;
        key.battery = state.reading();
        key.metric = state.settings().metric;
        key.telemetry = m::chargeMetricRequiresTelemetry(key.metric) ? telemetry : std::nullopt;
        key.preview = state.previewContent();
        key.pixelsPerPoint = std::clamp(std::ceil(density * 4) / 4, 1.0, 4.0);
        if (const auto next = state.layout()) key.barWidth = next->barWidth;
        if (scene.setContent(key)) dirty = true;
        const auto& accessibility = scene.content().accessibility;
        if (accessibility != label) label = accessibility;
        // Content events only: the label, the strip's language and values.
        if (automation) automation->changed();
    }
    double dragClock() const noexcept { return options.hiddenForTests ? time : clockSeconds(); }
    void refreshDisplayRate() noexcept {
        if (options.hiddenForTests) { refreshPeriod = 1.0 / 60.0; return; }
        double period = 1.0 / 60.0;
        if (window) {
            MONITORINFOEXW monitor{};
            monitor.cbSize = sizeof monitor;
            DEVMODEW mode{};
            mode.dmSize = sizeof mode;
            if (GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor) &&
                EnumDisplaySettingsW(monitor.szDevice, ENUM_CURRENT_SETTINGS, &mode) && mode.dmDisplayFrequency > 1) {
                period = 1.0 / static_cast<double>(mode.dmDisplayFrequency);
            }
        }
        refreshPeriod = period;
    }
    void armDragTimer(double now) noexcept {
        if (dragTimerArmed || !window || options.hiddenForTests) return;
        const double remaining = lastMoveAt ? std::max(0.0, *lastMoveAt + refreshPeriod - now) : 0.0;
        const UINT ms = std::max<UINT>(1u, static_cast<UINT>(std::ceil(remaining * 1000.0)));
        if (SetTimer(window, dragMoveTimer, ms, nullptr)) dragTimerArmed = true;
    }
    void killDragTimer() noexcept {
        if (dragTimerArmed && window) KillTimer(window, dragMoveTimer);
        dragTimerArmed = false;
    }
    static bool sameWindowContents(const m::ChargePanelLayout& a, const m::ChargePanelLayout& b) noexcept {
        const auto same = [](double x, double y) noexcept { return std::abs(x - y) <= 1e-6; };
        if (!same(a.window.width, b.window.width) || !same(a.window.height, b.window.height)) return false;
        if (!same(a.barWidth, b.barWidth)) return false;
        if (!same(a.indicator.width, b.indicator.width) || !same(a.indicator.height, b.indicator.height)) return false;
        if (!same(a.indicator.x - a.window.x, b.indicator.x - b.window.x) ||
            !same(a.indicator.y - a.window.y, b.indicator.y - b.window.y)) return false;
        return true;
    }
    std::pair<std::uint32_t, std::uint32_t> desiredTargetSize(const m::ChargePanelLayout& current) const noexcept {
        const auto w = static_cast<std::uint32_t>(std::max(1L, std::lround(current.window.width)));
        const auto h = static_cast<std::uint32_t>(std::max(1L, std::lround(current.window.height)));
        if (!state.editingPosition() || !editor) return {w, h};
        const auto screen = state.selectedScreen();
        if (!screen) return {w, h};
        const double ppp = std::isfinite(screen->pixelsPerPoint) && screen->pixelsPerPoint > 0 ? screen->pixelsPerPoint : 1.0;
        const double maxScale = m::ChargeIndicatorMetrics::maximumScale;
        const double maxW = std::max(screen->bounds.width, current.window.width);
        const double maxH = std::max(current.window.height, m::ChargeIndicatorMetrics::canvasHeight * maxScale * ppp);
        return {std::max<std::uint32_t>(w, static_cast<std::uint32_t>(std::max(1.0, std::ceil(maxW)))),
                std::max<std::uint32_t>(h, static_cast<std::uint32_t>(std::max(1.0, std::ceil(maxH))))};
    }
    void resizeTarget(std::uint32_t w, std::uint32_t h) {
        if (!initialized || (w == targetWidth && h == targetHeight)) return;
        renderer.resize(w, h);
        targetWidth = w;
        targetHeight = h;
        ++resizes;
        dirty = true;
    }
    void positionWindow() {
        const auto next = state.place(time);
        if (!next) return;
        const auto pixelSize = [](const core::Rect& r) noexcept {
            return std::pair<int, int>{std::max(1, static_cast<int>(std::lround(r.width))),
                                       std::max(1, static_cast<int>(std::lround(r.height)))};
        };
        const bool sizeChanged = !layout || pixelSize(layout->window) != pixelSize(next->window);
        const bool moved = !layout || std::lround(layout->window.x) != std::lround(next->window.x) ||
                           std::lround(layout->window.y) != std::lround(next->window.y);
        const bool contentsChanged = !layout || !sameWindowContents(*layout, *next);
        if (contentsChanged) dirty = true;
        layout = next;
        if (!window) return;
        const auto [desiredW, desiredH] = desiredTargetSize(*layout);
        const bool targetChanged = initialized && (desiredW != targetWidth || desiredH != targetHeight);
        if (sizeChanged || moved) {
            const auto& r = layout->window;
            const int w = std::max(1, static_cast<int>(std::lround(r.width))), h = std::max(1, static_cast<int>(std::lround(r.height)));
            UINT flags = SWP_NOACTIVATE | SWP_NOOWNERZORDER;
            if (!sizeChanged) flags |= SWP_NOSIZE;
            SetWindowPos(window, HWND_TOPMOST, static_cast<int>(std::lround(r.x)), static_cast<int>(std::lround(r.y)), w, h, flags);
            ++positionMoves;
        }
        if (targetChanged) resizeTarget(desiredW, desiredH);
    }
    void positionStripWindow() {
        if (!stripWindow || !layout || !layout->strip) return;
        const auto& r = *layout->strip;
        const int x = static_cast<int>(std::lround(r.x)), y = static_cast<int>(std::lround(r.y));
        const int w = std::max(1, static_cast<int>(std::lround(r.width))), h = std::max(1, static_cast<int>(std::lround(r.height)));
        const bool sizeChanged = !stripWindowRect ||
                                 std::max(1, static_cast<int>(std::lround(stripWindowRect->width))) != w ||
                                 std::max(1, static_cast<int>(std::lround(stripWindowRect->height))) != h;
        const bool moved = !stripWindowRect ||
                           std::lround(stripWindowRect->x) != x || std::lround(stripWindowRect->y) != y;
        if (!sizeChanged && !moved) return;
        stripWindowRect = r;
        UINT flags = SWP_NOACTIVATE | SWP_NOOWNERZORDER;
        if (!sizeChanged) flags |= SWP_NOSIZE;
        SetWindowPos(stripWindow, HWND_TOPMOST, x, y, w, h, flags);
        ++stripMoves;
        if (stripInitialized && (static_cast<std::uint32_t>(w) != stripTargetWidth || static_cast<std::uint32_t>(h) != stripTargetHeight)) {
            stripRenderer.resize(static_cast<std::uint32_t>(w), static_cast<std::uint32_t>(h));
            stripTargetWidth = static_cast<std::uint32_t>(w);
            stripTargetHeight = static_cast<std::uint32_t>(h);
            ++stripResizes;
        }
        stripDirty = true;
    }
    bool stripNeedsFrame() const noexcept {
        if (!editor || !state.editingPosition() || !layout || !layout->strip) return false;
        return !stripWindow || !stripShown || stripDirty || editor->contentRevision() != stripContentRevision ||
               stripAnimating(time) || stripAnimatedLastFrame;
    }
    void applyPendingSlider() {
        const auto screen = std::exchange(pendingSliderScreen, std::nullopt);
        killDragTimer();
        if (!screen || !editor || !state.editingPosition()) return;
        auto& e = *editor;
        const auto& root = e.layer();
        const auto local = toStrip(*screen).value_or(core::Point{-1e9, -1e9});
        (void)e.pointerDragged(local, root, *screen);
        frame(time);
    }
    void applyDragPosition() {
        pendingDragMove = false;
        killDragTimer();
        positionWindow();
        if (!window || !shown || dirty || contentDirty || state.contentRevision() != contentRevision ||
            state.requiresFrames(time) || animatedLastFrame || stripNeedsFrame()) {
            frame(time);
        }
    }
    void setEditingStyle(bool editing) {
        if (!window || editing == editingStyle) return;
        auto style = static_cast<DWORD>(GetWindowLongPtrW(window, GWL_EXSTYLE));
        if (editing) style &= ~static_cast<DWORD>(WS_EX_TRANSPARENT | WS_EX_NOACTIVATE);
        else style |= WS_EX_NOACTIVATE | (layered ? WS_EX_TRANSPARENT : 0);
        SetWindowLongPtrW(window, GWL_EXSTYLE, static_cast<LONG_PTR>(style));
        SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        editingStyle = editing;
        if (editing && !options.hiddenForTests) {
            SetForegroundWindow(window);
            SetFocus(window);
        }
        if (automation) automation->changed();
    }
    // --- The bar editor's strip ---------------------------------------------------
    // The strip's environment: the alert's theme, accent and language, at the
    // opening monitor's density with the strip's 0.7 as magnification.
    void syncEnvironment() {
        env.now = std::max(env.now, time);
        env.language = appearance.language;
        env.text.uiRegion = core::regionFor(appearance.language, preferredSystemRegion());
        env.text.boxScale = stripUnit();
        env.reduceMotion = state.reduceMotion();
        (void)env.palette.apply(state.settings().accentHex, !appearance.dark);
    }
    // installPositionEditor: Size (the bar's scale) and Length (a share of the
    // display), then Cancel and Confirm, on a new strip. `entrance` plays the
    // confirm bar's entrance (a new edit; a theme or language rebuild does not).
    void installEditor(bool entrance) {
        syncEnvironment();
        using M = m::ChargeIndicatorMetrics;
        const auto bar = state.barSettings();
        std::vector<d::PlacementEditor::SliderSpec> specs{
            {sizeID, core::localized("Size", "大小", env.language), bar.scale * 100, {M::minimumScale * 100, M::maximumScale * 100, 1, {}}, d::ValueFormat::percent},
            {lengthID, core::localized("Length", "长度", env.language), 100, {0, 100, 1, {}}, d::ValueFormat::percent}};
        if (editor) { editor->cancelPointer(); retired.push_back(std::move(editor)); }
        editor = std::make_unique<d::PlacementEditor>(env, "chargeBar", std::move(specs));
        editor->onChange = [this](const std::string& id, double value, bool) { editorChanged(id, value); };
        editor->onDecision = [this](d::ConfirmState::Decision decision) {
            if (decision == d::ConfirmState::Decision::confirm) confirm(); else discard();
        };
        state.setEditorStrip(editor->size());
        applyLengthSlider();
        if (entrance) editor->show(env.clock());
        pointerPressed = false;
        stripDirty = true;
        if (entrance) dirty = true;
        if (automation) automation->changed();
    }
    // syncLengthSlider: the range follows the display and Size.
    void applyLengthSlider() {
        if (!editor) return;
        if (const auto slider = state.lengthSlider()) editor->setRange(slider->range(), slider->value, lengthID);
    }
    // editorChanged: Size and Length are drafts; the bar follows while the strip stays fixed.
    void editorChanged(const std::string& id, double value) {
        if (!state.editingPosition()) return;
        if (id == sizeID) state.setDraftScale(value / 100);
        else if (id != lengthID || !state.setDraftLength(value)) return;
        applyLengthSlider();
        dirty = true;
        if (automation) automation->changed();
    }
    void finishEditor() {
        destroyStripWindow();
        if (editor) { editor->cancelPointer(); retired.push_back(std::move(editor)); }
        collectEditors();
        pointerPressed = false;
        pendingDragMove = false;
        pendingSliderScreen.reset();
        lastMoveAt.reset();
        killDragTimer();
        pending.clear();
        if (window && initialized && !state.editingPosition()) {
            if (const auto next = state.layout()) {
                const auto [w, h] = desiredTargetSize(*next);
                try { resizeTarget(w, h); } catch (...) {}
            }
        }
    }
    // An editor leaves once the strip scene holds none of its layers.
    void collectEditors() noexcept {
        if (retired.empty()) return;
        if (stripTree && (!editor || stripTree != &editor->layer())) return; // the scene still holds a retired tree
        retired.clear();
    }
    std::optional<core::Point> toStrip(core::Point screen) const {
        if (!layout || !layout->strip) return std::nullopt;
        const double k = m::chargeEditorStripScale * stripUnit();
        return core::Point{(screen.x - layout->strip->x) / k,
                           (screen.y - layout->strip->y) / k - d::PlacementEditor::bubbleClearance};
    }
    std::optional<core::Rect> stripToScreen(core::Rect r) const {
        if (!layout || !layout->strip) return std::nullopt;
        const double k = m::chargeEditorStripScale * stripUnit();
        return core::Rect{layout->strip->x + r.x * k,
                          layout->strip->y + (d::PlacementEditor::bubbleClearance + r.y) * k,
                          r.width * k, r.height * k};
    }
    bool stripAnimating(double now) const { return editor && stripTree == &editor->layer() && strip.requiresFrames(now); }
    // --- UI Automation ----------------------------------------------------------
    ChargeAlertAutomation& automationFor(HWND hwnd) {
        if (!automation) {
            ChargeAlertAutomationHost host;
            host.window = hwnd;
            host.nodes = [this] { return automationNodes(); };
            host.toScreen = [this](core::Rect r, std::uint8_t space) -> std::optional<core::Rect> {
                return space == 1 ? std::optional<core::Rect>(r) : stripToScreen(r);
            };
            host.invoke = [this](std::string_view id) { return postAction(id, std::nullopt); };
            host.setValue = [this](std::string_view id, double value) { return postAction(id, value); };
            automation = std::make_unique<ChargeAlertAutomation>(std::move(host));
        }
        return *automation;
    }
    // The indicator (space 1: pixels), then the strip's items (space 0: strip
    // points); offscreen while the window is ordered out.
    std::vector<AutomationNode> automationNodes() const {
        const bool visible = shown && window && IsWindowVisible(window);
        std::vector<AutomationNode> out;
        AutomationNode indicator;
        indicator.id = "chargeAlert:indicator";
        indicator.name = label;
        indicator.role = AutomationNode::Role::text;
        indicator.space = 1;
        if (layout) indicator.rect = layout->indicator;
        indicator.offscreen = !visible;
        out.push_back(std::move(indicator));
        if (editor && state.editingPosition()) {
            const bool stripVisible = stripShown && stripWindow && IsWindowVisible(stripWindow);
            std::vector<d::AccessibilityItem> items;
            editor->accessibilityItems(editor->layer(), items);
            for (auto& node : native::automationNodes(items)) { node.offscreen = node.offscreen || !stripVisible; out.push_back(std::move(node)); }
        }
        return out;
    }
    // HUDAccessibilityStandIns.onPerform / onAdjust from an accessibility
    // client: run from this window's procedure, after the provider call.
    bool postAction(std::string_view id, std::optional<double> value) {
        if (!window || !editor || !state.editingPosition()) return false;
        bool known{};
        for (const auto* control : editor->controls()) known = known || control->id() == id;
        if (!known) return false;
        pending.push_back({std::string(id), value, state.generation()});
        return PostMessageW(window, invokeMessage, 0, static_cast<LPARAM>(state.generation())) != FALSE;
    }
    void automationActions(std::uint64_t generation) {
        auto actions = std::exchange(pending, {});
        for (auto& action : actions) {
            // An action queued for an edit that already finished is dropped.
            if (!editor || !state.editingPosition() || action.generation != generation || state.generation() != generation) continue;
            auto& target = *editor;
            if (action.value) target.adjust(action.id, *action.value);
            else target.perform(action.id);
        }
        if (state.editingPosition()) frame(time);
        if (automation) automation->changed();
    }
    void render() {
        if (!window || !layout) return;
        const double unitScale = unit();
        const double scale = state.barSettings().scale * unitScale;
        const auto& w = layout->window;
        ChargeIndicatorPlacement placement;
        placement.canvasToWorld = Matrix::translation(layout->indicator.x - w.x, layout->indicator.y - w.y) * Matrix::scale(scale, scale);
        placement.pose = state.sample(time);
        placement.stage = state.stage();
        placement.opacity = 1;
        scene.place(placement);
        entries.clear();
        entries.push_back({&anchor, scene.draws()});
        scene.upload(renderer);
        const auto camW = targetWidth ? targetWidth : static_cast<std::uint32_t>(std::max(1L, std::lround(w.width)));
        const auto camH = targetHeight ? targetHeight : static_cast<std::uint32_t>(std::max(1L, std::lround(w.height)));
        renderer.setCamera(layerViewportProjection(camW, camH));
        if (!published || !composition.supplementalBindingsMatch(entries)) {
            composition.setEntries(renderer, entries);
            published = true;
        }
        composition.present(renderer);
        renderer.draw(!options.hiddenForTests);
        ++renders;
        dirty = false;
    }
    void renderStrip() {
        if (!stripWindow || !stripInitialized || !editor || !layout || !layout->strip) return;
        syncEnvironment();
        const double unitScale = stripUnit();
        const double k = m::chargeEditorStripScale * unitScale;
        const bool stripContent = strip.syncContent(editor->layer(), env.text, editor->contentRevision(),
                                                    d::layerContentsScale(unitScale, m::chargeEditorStripScale), time);
        stripTree = &editor->layer();
        collectEditors();
        strip.updatePose({Matrix::translation(0, d::PlacementEditor::bubbleClearance * k) * Matrix::scale(k, k), 1.f, time, {}, {}});
        stripEntries.assign(strip.entries().begin(), strip.entries().end());
        const bool stripChanged = strip.uploadAnimations(stripRenderer);
        if (stripChanged) stripEntries.assign(strip.entries().begin(), strip.entries().end());
        const auto camW = stripTargetWidth ? stripTargetWidth : static_cast<std::uint32_t>(std::max(1L, std::lround(layout->strip->width)));
        const auto camH = stripTargetHeight ? stripTargetHeight : static_cast<std::uint32_t>(std::max(1L, std::lround(layout->strip->height)));
        stripRenderer.setCamera(layerViewportProjection(camW, camH));
        if (!stripPublished || stripContent || stripChanged || !stripComposition.supplementalBindingsMatch(stripEntries)) {
            stripComposition.setEntries(stripRenderer, stripEntries);
            stripPublished = true;
        }
        stripComposition.present(stripRenderer);
        stripRenderer.draw(!options.hiddenForTests);
        ++stripRenders;
        (void)strip.collectRetired(stripRenderer);
        stripContentRevision = editor->contentRevision();
        stripDirty = false;
    }
    void showStrip() {
        if (stripShown || !stripWindow) return;
        if (!options.hiddenForTests) {
            ShowWindow(stripWindow, SW_SHOWNOACTIVATE);
            SetWindowPos(stripWindow, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        }
        stripShown = true;
        if (automation) automation->changed();
    }
    void show() {
        if (shown || !window) return;
        if (!options.hiddenForTests) ShowWindow(window, SW_SHOWNOACTIVATE);
        SetWindowPos(window, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        shown = true;
        if (automation) automation->changed();
    }
    void hide() {
        if (!shown || !window) return;
        if (!options.hiddenForTests) ShowWindow(window, SW_HIDE);
        shown = false;
        if (automation) automation->changed();
    }
    void frame(double now) {
        time = std::max(time, now);
        env.now = std::max(env.now, time);
        (void)env.deadlines.advance(time);
        state.advance(time);
        // An edit the host cancelled on the state (a summon, Projection,
        // sleep): the strip goes with it.
        if (editor && !state.editingPosition()) { finishEditor(); if (automation) automation->changed(); }
        if (!state.windowVisible()) { setEditingStyle(false); hide(); presenting = false; return; }
        // The first frame of a presentation: its window appears only once
        // this frame (content raster, possibly the window and device) ends.
        const bool starting = !presenting;
        presenting = true;
        const double begin = starting ? clockSeconds() : 0;
        // Content events only: a new reading/preview/settings revision, an
        // appearance or telemetry change, or a monitor (density) change.
        const double dragNow = dragClock();
        if (pendingSliderScreen && (!lastMoveAt || dragNow - *lastMoveAt >= refreshPeriod)) {
            const auto latest = std::exchange(pendingSliderScreen, std::nullopt);
            killDragTimer();
            lastMoveAt = dragNow;
            if (editor && state.editingPosition()) {
                const auto local = toStrip(*latest).value_or(core::Point{-1e9, -1e9});
                (void)editor->pointerDragged(local, editor->layer(), *latest);
            }
        }
        if (contentDirty || state.contentRevision() != contentRevision) {
            content();
            contentRevision = state.contentRevision();
            contentDirty = false;
        }
        const bool dragThrottled = pendingDragMove && lastMoveAt && dragNow - *lastMoveAt < refreshPeriod;
        if (pendingDragMove && !dragThrottled) {
            pendingDragMove = false;
            killDragTimer();
            lastMoveAt = dragNow;
        }
        if (!dragThrottled || dirty || !window || !shown) positionWindow();
        for (unsigned attempt = 0;; ++attempt) {
            if (!window) {
                // A compositor that cannot host the alert (for example a
                // disconnected session) costs one attempt per presentation; the
                // alert state, deadlines and provider keep running.
                if (failedGeneration == state.generation()) return;
                try { ensureWindow(); }
                catch (const std::exception& error) { failure = error.what(); failedGeneration = state.generation(); destroy(); return; }
                failure.clear();
                positionWindow();
            }
            setEditingStyle(state.editingPosition());
            if (titled != label) { SetWindowTextW(window, wide(label).c_str()); titled = label; } // UIA name
            // One more frame after an animation settles presents the exact final pose.
            const bool barAnimating = state.requiresFrames(time);
            if (dirty || barAnimating || animatedLastFrame || !shown) {
                try { render(); }
                catch (const std::exception& error) {
                    // A device lost while the window waited (driver update,
                    // TDR, adapter switch): one new window and device, with
                    // the content regenerated from its key; a second failure
                    // ends this presentation's attempts like a creation failure.
                    destroy();
                    if (attempt) { failure = error.what(); failedGeneration = state.generation(); return; }
                    ++recoveries;
                    continue;
                }
            }
            animatedLastFrame = barAnimating;
            show();
            if (editor && state.editingPosition() && layout && layout->strip) {
                for (unsigned stripAttempt = 0;; ++stripAttempt) {
                    if (!stripWindow) {
                        try { ensureStripWindow(); }
                        catch (const std::exception& error) { failure = error.what(); destroyStripWindow(); break; }
                    }
                    positionStripWindow();
                    const bool stripContentChanged = editor->contentRevision() != stripContentRevision;
                    const bool stripAnim = stripAnimating(time);
                    if (stripDirty || stripContentChanged || stripAnim || stripAnimatedLastFrame || !stripShown) {
                        try { renderStrip(); }
                        catch (const std::exception& error) {
                            destroyStripWindow();
                            if (stripAttempt) { failure = error.what(); break; }
                            ++recoveries;
                            continue;
                        }
                    }
                    stripAnimatedLastFrame = stripAnim;
                    showStrip();
                    break;
                }
            }
            if (starting) started(begin);
            return;
        }
    }
    // OverlayController.show adds the entrance to a Core Animation commit,
    // which starts it when the panel is on screen. The window shows at the
    // end of this presentation's first frame (the hidden first pose), so the
    // presentation moves by that frame's duration: the next frame samples
    // the entrance from its start instead of skipping what the window and
    // device creation took. Hidden tests use the fixed firstFrameLagForTests
    // so their synthetic clocks stay exact. The editor has no motion.
    void started(double begin) {
        const double elapsed = std::max(0.0, clockSeconds() - begin);
        firstFrameMilliseconds = 1000.0 * elapsed;
        const double lag = options.hiddenForTests ? options.firstFrameLagForTests : std::min(maximumFirstFrameLag, elapsed);
        if (state.editingPosition() || !(lag > 0) || !std::isfinite(lag)) return;
        state.postpone(lag);
        postponedMilliseconds = 1000.0 * lag;
        ++postponements;
    }
    bool park() noexcept {
        if (!window && !initialized) return false;
        if (state.windowVisible() || state.editingPosition() || procedureDepth) return false;
        destroy();
        collectEditors();
        ++parks;
        return true;
    }
    void screensChanged() {
        if (options.hiddenForTests) return;
        const auto scan = scanChargeScreens();
        applyScreens(scan.screens, scan.preferred);
        applyLengthSlider();
        refreshDisplayRate();
        dirty = contentDirty = true;
        if (state.windowVisible()) frame(time);
    }
    // OverlayController.reposition: a strip slider held as the strip is placed
    // again lets go without a commit, so it keeps the last value it showed
    // and the rest of its drag does nothing (Mac 9e3c66ed). A drag of the bar
    // goes on.
    void applyScreens(std::span<const m::ChargeWorkArea> screens, std::optional<std::size_t> preferred) {
        if (state.setScreens(screens, preferred) && editor && editor->adjusting()) endPress();
    }
    // Ends a press on the strip or the bar without a commit.
    void endPress() {
        pointerPressed = false;
        pendingDragMove = false;
        pendingSliderScreen.reset();
        lastMoveAt.reset();
        killDragTimer();
        editor->cancelPointer();
        editor->updateHighlights(editor->layer(), std::nullopt);
    }
    // TrackMouseEvent: the strip's hover ends when the pointer leaves the window.
    void trackLeave(HWND hwnd) {
        if (tracking || !state.editingPosition()) return;
        TRACKMOUSEEVENT track{sizeof track, TME_LEAVE, hwnd, 0};
        tracking = TrackMouseEvent(&track) != FALSE;
    }
    void hover(std::optional<core::Point> screen) {
        if (!editor || !state.editingPosition() || pointerPressed) return;
        const auto local = screen ? toStrip(*screen) : std::nullopt;
        editor->updateHighlights(editor->layer(), local);
        if (stripNeedsFrame()) frame(time);
    }
    // PositionCanvas.mouseDown / mouseDragged / mouseUp and the controller's
    // editorPointer* handlers: the strip's controls take presses on the strip,
    // a press on the bar's window drags the bar (design::PlacementDrag),
    // clamped by the state on the display under the pointer, and a press on the
    // strip's window outside its controls (the value bubbles' room) does
    // nothing (Mac d7e98098). The strip's window lies above the bar's, so a
    // press inside its rectangle is one on the strip's window.
    bool input(PointerKind kind, core::Point screen) {
        if (!state.editingPosition() || !editor) return false;
        auto& e = *editor; // a decision retires the editor; it stays alive meanwhile
        const auto& root = e.layer();
        const auto local = toStrip(screen).value_or(core::Point{-1e9, -1e9});
        switch (kind) {
        case PointerKind::down: {
            const auto from = state.anchor();
            if (!from) return false;
            if (layout && layout->strip && layout->strip->contains(screen) && !e.stripContains(local, root)) return true;
            pointerPressed = true;
            pendingDragMove = false;
            pendingSliderScreen.reset();
            lastMoveAt.reset();
            killDragTimer();
            e.pointerDown(local, root, screen, *from);
            if (e.dragging()) return true;
            if (e.adjusting()) lastMoveAt = dragClock();
            break;
        }
        case PointerKind::move:
            if (!pointerPressed) {
                e.updateHighlights(root, local);
                if (stripNeedsFrame()) frame(time);
                return true;
            }
            if (e.adjusting()) {
                const double now = dragClock();
                if (lastMoveAt && now - *lastMoveAt < refreshPeriod) {
                    pendingSliderScreen = screen;
                    armDragTimer(now);
                    return true;
                }
                pendingSliderScreen.reset();
                killDragTimer();
                lastMoveAt = now;
                (void)e.pointerDragged(local, root, screen);
                break;
            }
            if (const auto proposed = e.pointerDragged(local, root, screen)) {
                if (state.moveDraft(*proposed, screen)) {
                    applyLengthSlider();
                    refreshDisplayRate();
                    contentDirty = true;
                    dirty = true;
                }
                const double now = dragClock();
                if (lastMoveAt && now - *lastMoveAt < refreshPeriod) {
                    pendingDragMove = true;
                    armDragTimer(now);
                    return true;
                }
                lastMoveAt = now;
                applyDragPosition();
                return true;
            }
            break;
        case PointerKind::up: {
            const bool wasDragging = e.dragging();
            const bool wasAdjusting = e.adjusting();
            pointerPressed = false;
            if (wasAdjusting && pendingSliderScreen) {
                const auto latest = std::exchange(pendingSliderScreen, std::nullopt);
                const auto latestLocal = toStrip(*latest).value_or(core::Point{-1e9, -1e9});
                (void)e.pointerDragged(latestLocal, root, *latest);
            }
            pendingSliderScreen.reset();
            e.pointerUp(local, root);
            if (wasDragging) {
                if (pendingDragMove) applyDragPosition();
                lastMoveAt.reset();
                killDragTimer();
                return true;
            }
            if (wasAdjusting) {
                lastMoveAt.reset();
                killDragTimer();
            }
            break;
        }
        case PointerKind::cancel:
            endPress();
            break;
        }
        if (state.editingPosition() && (dirty || contentDirty || state.contentRevision() != contentRevision || stripNeedsFrame())) {
            frame(time);
        }
        return true;
    }
    // Esc cancels and Return / keypad Enter confirm through the strip's confirm state.
    bool keyDown(unsigned key) {
        if (!state.editingPosition() || !editor) return false;
        d::KeyInput input;
        input.virtualKey = key;
        return editor->key(input);
    }
    void confirm() {
        const auto layoutToSave = state.confirmPosition(time);
        if (!layoutToSave) return;
        finishEditor();
        frame(time);
        if (automation) automation->changed();
        if (finished) finished(layoutToSave);
    }
    void discard() {
        if (!state.editingPosition()) return;
        state.discardPosition(time);
        finishEditor();
        frame(time);
        if (automation) automation->changed();
        if (finished) finished(std::nullopt);
    }
};

ChargeIndicatorPanel::ChargeIndicatorPanel(LayerRasterizer& raster, ChargePanelOptions options, PositionFinished finished)
    : impl_(std::make_unique<Impl>(raster, std::move(options), std::move(finished))) {
    if (!impl_->options.hiddenForTests) refreshScreens();
}
ChargeIndicatorPanel::~ChargeIndicatorPanel() = default;
m::ChargeOverlayState& ChargeIndicatorPanel::state() noexcept { return impl_->state; }
const m::ChargeOverlayState& ChargeIndicatorPanel::state() const noexcept { return impl_->state; }
void ChargeIndicatorPanel::setAppearance(const m::ChargeIndicatorAppearance& appearance) {
    if (appearance.language == core::Language::system) throw std::invalid_argument("Resolve the alert language in the owner");
    auto& i = *impl_;
    if (i.appearance == appearance) return;
    i.appearance = appearance;
    i.dirty = i.contentDirty = true;
    // System Theme or a new language: the strip's pills bake their colours and
    // texts, so the strip is rebuilt (the drafts live in the state).
    if (i.editor && i.state.editingPosition()) i.installEditor(false);
}
void ChargeIndicatorPanel::setTelemetry(const std::optional<m::ChargeTelemetry>& telemetry) {
    if (impl_->telemetry == telemetry) return;
    impl_->telemetry = telemetry;
    impl_->dirty = impl_->contentDirty = true;
}
void ChargeIndicatorPanel::refreshScreens() {
    if (impl_->options.hiddenForTests) return; // hidden tests inject their screens
    const auto scan = scanChargeScreens();
    impl_->applyScreens(scan.screens, scan.preferred);
    impl_->dirty = impl_->contentDirty = true;
}
void ChargeIndicatorPanel::setScreens(std::span<const m::ChargeWorkArea> screens, std::optional<std::size_t> preferred) {
    impl_->applyScreens(screens, preferred);
    impl_->dirty = impl_->contentDirty = true;
}
void ChargeIndicatorPanel::advance(double time) {
    if (!std::isfinite(time)) throw std::invalid_argument("Invalid charge alert time");
    impl_->collectEditors();
    impl_->frame(time);
}
bool ChargeIndicatorPanel::requiresFrames(double time) const {
    const auto now = std::max(time, impl_->time);
    return impl_->state.requiresFrames(now) || (impl_->state.windowVisible() && impl_->stripAnimating(now));
}
std::optional<double> ChargeIndicatorPanel::nextWakeTime() const {
    auto next = impl_->state.nextDeadline();
    // The strip's motion deadlines, only while its editor is open (a retired
    // strip's work runs with the next frame; nothing wakes for it).
    if (impl_->editor && impl_->state.editingPosition())
        if (const auto strip = impl_->env.deadlines.next(); strip && (!next || *strip < *next)) next = strip;
    if ((impl_->pendingDragMove || impl_->pendingSliderScreen) && impl_->lastMoveAt) {
        const double due = *impl_->lastMoveAt + impl_->refreshPeriod;
        if (!next || due < *next) next = due;
    }
    return next;
}
bool ChargeIndicatorPanel::beginPositionEditing(const m::BatteryReading& previewValue, double time) {
    auto& i = *impl_;
    i.time = std::max(i.time, time);
    i.collectEditors();
    if (i.state.editingPosition()) return i.state.beginPositionEditing(previewValue, i.time); // the host refocuses it
    if (!i.state.beginPositionEditing(previewValue, i.time)) return false;
    i.installEditor(true);
    i.frame(i.time);
    return true;
}
bool ChargeIndicatorPanel::pointer(PointerKind kind, core::Point screen, double time) {
    impl_->time = std::max(impl_->time, time);
    impl_->collectEditors();
    return impl_->input(kind, screen);
}
bool ChargeIndicatorPanel::key(unsigned virtualKey, double time) {
    impl_->time = std::max(impl_->time, time);
    impl_->collectEditors();
    return impl_->keyDown(virtualKey);
}
void* ChargeIndicatorPanel::window() const noexcept { return impl_->window; }
void* ChargeIndicatorPanel::stripWindow() const noexcept { return impl_->stripWindow; }
bool ChargeIndicatorPanel::windowVisible() const noexcept { return impl_->window && IsWindowVisible(impl_->window); }
core::Rect ChargeIndicatorPanel::windowRect() const noexcept { return impl_->layout ? impl_->layout->window : core::Rect{}; }
std::string ChargeIndicatorPanel::accessibilityLabel() const { return impl_->label; }
const d::PlacementEditor* ChargeIndicatorPanel::editor() const noexcept { return impl_->editor.get(); }
std::optional<core::Rect> ChargeIndicatorPanel::stripRect() const noexcept {
    const auto& i = *impl_;
    return i.editor && i.layout ? i.layout->strip : std::nullopt;
}
std::optional<core::Point> ChargeIndicatorPanel::stripToScreen(core::Point p) const noexcept {
    const auto r = impl_->stripToScreen(core::Rect{p.x, p.y, 0, 0});
    return r ? std::optional<core::Point>(core::Point{r->x, r->y}) : std::nullopt;
}
long ChargeIndicatorPanel::automationRoot(IRawElementProviderFragmentRoot** out) {
    if (!out) return E_POINTER;
    *out = nullptr;
    if (!impl_->window) return E_FAIL;
    return impl_->automationFor(impl_->window).root(out);
}
std::size_t ChargeIndicatorPanel::automationChildren() const noexcept { return impl_->automation ? impl_->automation->size() : 0; }
std::vector<AutomationNode> ChargeIndicatorPanel::automationNodes() const {
    auto nodes = impl_->automationNodes();
    for (auto& node : nodes)
        if (node.space == 0) {
            const auto r = impl_->stripToScreen(node.rect);
            node.rect = r.value_or(core::Rect{});
            node.space = 1;
        }
    return nodes;
}
unsigned ChargeIndicatorPanel::automationInvokeMessage() noexcept { return invokeMessage; }
bool ChargeIndicatorPanel::resident() const noexcept { return impl_->window || impl_->initialized; }
bool ChargeIndicatorPanel::park() noexcept { return impl_->park(); }
ChargePanelResidency ChargeIndicatorPanel::residency() const noexcept {
    const auto& i = *impl_;
    ChargePanelResidency r;
    r.window = i.window != nullptr;
    r.device = i.initialized;
    r.stripWindow = i.stripWindow != nullptr;
    if (i.initialized) {
        try {
            const auto stats = i.renderer.stats();
            r.embeddedShaders = stats.embeddedShaders;
            r.gpuBytes = stats.resourceBytes;
        } catch (...) {}
        if (i.targetWidth && i.targetHeight) {
            // BGRA8 output (two composition buffers, one offscreen) + RGBA16F linear target.
            r.targetBytes = static_cast<std::size_t>(i.targetWidth) * static_cast<std::size_t>(i.targetHeight) * ((i.options.hiddenForTests ? 1 : 2) * 4 + 8);
        } else if (i.layout) {
            const auto w = static_cast<std::size_t>(std::max(1L, std::lround(i.layout->window.width)));
            const auto h = static_cast<std::size_t>(std::max(1L, std::lround(i.layout->window.height)));
            // BGRA8 output (two composition buffers, one offscreen) + RGBA16F linear target.
            r.targetBytes = w * h * ((i.options.hiddenForTests ? 1 : 2) * 4 + 8);
        }
    }
    r.cpuBytes = i.scene.retainedBytes();
    r.creations = i.creations;
    r.parks = i.parks;
    r.recoveries = i.recoveries;
    r.postponements = i.postponements;
    r.renders = i.renders;
    r.positionMoves = i.positionMoves;
    r.resizes = i.resizes;
    r.stripRenders = i.stripRenders;
    r.stripMoves = i.stripMoves;
    r.stripResizes = i.stripResizes;
    r.lastCreationMilliseconds = i.creationMilliseconds;
    r.lastFirstFrameMilliseconds = i.firstFrameMilliseconds;
    r.lastPostponedMilliseconds = i.postponedMilliseconds;
    return r;
}
void ChargeIndicatorPanel::loseDeviceForTests() {
    if (!impl_->options.hiddenForTests || !impl_->initialized) throw std::logic_error("Losing the device is a hidden-test facility");
    impl_->renderer.reset();
}
std::string ChargeIndicatorPanel::lastFailure() const { return impl_->failure; }
Readback ChargeIndicatorPanel::readbackForTests() {
    if (!impl_->options.hiddenForTests || !impl_->initialized) throw std::logic_error("Readback is a hidden-test facility");
    return impl_->renderer.readback();
}
Readback ChargeIndicatorPanel::stripReadbackForTests() {
    if (!impl_->options.hiddenForTests || !impl_->stripInitialized) throw std::logic_error("Strip readback is a hidden-test facility");
    return impl_->stripRenderer.readback();
}
void ChargeIndicatorPanel::shutdown() noexcept { impl_->destroy(); }
} // namespace endfield::native
#endif
