#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "tools/notes_preview.hpp"
#include "tools/notes_desktop_controls.hpp"
#include "tools/hud_design_overlay_owner.hpp"
#include "app/utility_executor.hpp"
#include "core/data/data_store.hpp"
#include "core/data/file_io.hpp"
#include "core/migration/relink_ledger.hpp"
#include "core/module_presentation.hpp"
#include <objbase.h>
#include <dwrite.h>
#include <winsqlite/winsqlite3.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <limits>
#include <new>
#include <stdexcept>
#include <string_view>
#include <wrl/client.h>
#include <cstring>
#include <optional>

namespace { std::atomic<bool> counting{}; std::atomic<std::size_t> allocations{}; }
void* operator new(std::size_t n) {
    if (counting) ++allocations;
    if (auto* p = std::malloc(n ? n : 1)) return p;
    throw std::bad_alloc();
}
void* operator new[](std::size_t n) { return ::operator new(n); }
void operator delete(void* p) noexcept { std::free(p); }
void operator delete[](void* p) noexcept { std::free(p); }
#if defined(__cpp_sized_deallocation)
void operator delete(void* p, std::size_t) noexcept { std::free(p); }
void operator delete[](void* p, std::size_t) noexcept { std::free(p); }
#endif

namespace gpu = endfield::native;
namespace core = endfield::core;
namespace app = endfield::app;
namespace source = core::source;
namespace data = ehud::data;
namespace tools = endfield::tools;

namespace {
std::size_t checks{};
void check(bool value, const char* why) {
    ++checks;
    if (!value) throw std::runtime_error(why);
}
bool coordinatesNear(double a, double b) { return std::abs(a - b) < 1e-8; }

struct Apartment final {
    Apartment() { check(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)), "Owned fixture COM apartment initializes"); }
    ~Apartment() { CoUninitialize(); }
};
struct Window final {
    ATOM atom{};
    HWND hwnd{};
    Window() {
        WNDCLASSW c{};
        c.lpfnWndProc = DefWindowProcW;
        c.hInstance = GetModuleHandleW(nullptr);
        c.lpszClassName = L"EndfieldNotesPreviewFixture";
        atom = RegisterClassW(&c);
        check(atom != 0, "Owned hidden preview class registers");
        hwnd = CreateWindowExW(WS_EX_NOREDIRECTIONBITMAP | WS_EX_TOOLWINDOW,
            c.lpszClassName, L"Owned Notes preview integration", WS_POPUP,
            0, 0, 1280, 800, nullptr, nullptr, c.hInstance, nullptr);
        check(hwnd != nullptr, "Owned hidden preview HWND creates");
        check(!IsWindowVisible(hwnd), "Fixture HWND starts hidden");
    }
    ~Window() {
        if (hwnd) DestroyWindow(hwnd);
        if (atom) UnregisterClassW(reinterpret_cast<LPCWSTR>(static_cast<ULONG_PTR>(atom)), GetModuleHandleW(nullptr));
    }
};

// The directory is deliberately NOT created here: NotesPreview requires a new
// injected root and creates its own store. Never resolve an application default.
struct TempRoot final {
    std::filesystem::path path = std::filesystem::absolute(std::filesystem::temp_directory_path()) /
        ("endfield-notes-preview-" + data::makeUUID());
    TempRoot() { check(!std::filesystem::exists(path), "Injected fixture root is new"); }
    ~TempRoot() { std::error_code error; std::filesystem::remove_all(path, error); }
};

std::vector<data::Note> savedNotes(const std::filesystem::path& root) {
    // Reopen only this fixture's real SQLite store, rather than observing the
    // preview's in-memory state. This scope closes before the next input event.
    data::NotesStore store(root);
    check(store.path() == root / "Notes" / "notes.sqlite3", "Fixture uses the actual Notes SQLite path");
    return store.notes();
}
void schema(const std::filesystem::path& root) {
    const auto path = (root / "Notes" / "notes.sqlite3").u8string();
    sqlite3* db{};
    const auto opened = sqlite3_open_v2(reinterpret_cast<const char*>(path.c_str()), &db,
        SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nullptr);
    struct Close { sqlite3* db; ~Close() { if (db) sqlite3_close_v2(db); } } close{db};
    check(opened == SQLITE_OK, "Owned SQLite file opens read-only for verification");
    sqlite3_stmt* statement{};
    const auto prepared = sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nullptr);
    struct Finalize { sqlite3_stmt* statement; ~Finalize() { if (statement) sqlite3_finalize(statement); } } finalize{statement};
    check(prepared == SQLITE_OK && sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 2,
        "End-to-end fixture persists the original Notes schema v2");
}

// Same publication rule as the shared shell owner: local text updates can
// advance resourceRevision without changing structural contentRevision.
struct Fixture final {
    struct Published {
        gpu::LayerScene* scene{};
        std::uint64_t content{}, resources{};
        const gpu::DrawObject* after{};
        std::size_t afterCount{};
    };
    gpu::Renderer& renderer;
    HWND ownerWindow{};
    TempRoot root;
    std::unique_ptr<tools::NotesPreview> preview;
    gpu::LayerComposition composition;
    std::vector<Published> published;
    std::vector<gpu::LayerCompositionEntry> entries; // reused: a steady frame allocates nothing
    source::DesktopChromeSettings settings;
    core::Matrix4 design, camera{gpu::layerViewportProjection(1280, 800)}, workspace;
    double time{};
    std::size_t publications{};
    bool released{};

    Fixture(HWND hwnd, gpu::Renderer& r, gpu::LayerRasterizer& raster,
            const std::filesystem::path& formats,std::span<const data::Note>initialNotes={}) : renderer(r), ownerWindow(hwnd) {
        settings.viewport = {0, 0, 1280, 800};
        settings.module = core::Module::notes;
        settings.sourceShell = true;
        design = source::DesktopChromeLayout::make(settings, {}, {}).designToScreen;
        published.reserve(132);
        preview = std::make_unique<tools::NotesPreview>(hwnd, raster, root.path, false,formats,initialNotes);
        preview->resize({1280, 800, 96, 1, 1280, 800});
        frame();
    }
    ~Fixture() {
        counting = false;
        if (released) return;
        try {
            composition.detach(renderer);
            if (preview && renderer.stats().initialized) preview->release(renderer);
        } catch (...) {
            // The renderer's failure contract permits explicit device reset;
            // no externally owned/user window or store is involved here.
            renderer.reset();
        }
        preview.reset();
    }
    void frame() {
        preview->update(workspace * design, settings, 1, time, true);
        preview->upload(renderer);
        // The cards, then a card's formatting menu above them (the host draws
        // the HUD elements between the two).
        entries.assign(preview->entries().begin(), preview->entries().end());
        for (const auto& e : preview->menuEntries()) entries.push_back(e);
        bool changed = entries.size() != published.size();
        if (!changed) for (std::size_t i = 0; i < entries.size(); ++i) {
            const auto& entry = entries[i];
            const auto& previous = published[i];
            if (entry.scene != previous.scene || entry.scene->contentRevision() != previous.content ||
                entry.scene->resourceRevision() != previous.resources || entry.after.data() != previous.after ||
                entry.after.size() != previous.afterCount) { changed = true; break; }
        }
        if (changed) {
            composition.setEntries(renderer, entries);
            published.clear();
            for (const auto& entry : entries) published.push_back({entry.scene,
                entry.scene->contentRevision(), entry.scene->resourceRevision(), entry.after.data(), entry.after.size()});
            preview->collected(renderer);
            ++publications;
        }
        composition.present(renderer);
        renderer.setCamera(camera);
    }
    void tick(double elapsed) { time += elapsed; frame(); }
    bool pointer(app::PointerKind kind, core::Point point, app::PointerButton button = app::PointerButton::left) {
        tick(.01);
        const bool handled = preview->pointer({kind, button, point.x, point.y, 0}, time);
        frame();
        return handled;
    }
    bool key(app::KeyKind kind, std::uint32_t value,std::optional<tools::NotesKeyModifiers>modifiers={}) {
        tick(.01);
        const bool handled = preview->key({kind, value}, time,modifiers);
        frame();
        return handled;
    }
    unsigned editorNotifications() {
        unsigned count{};
        MSG message{};
        // Process only this owned field's actual posted notifications. No
        // real TSF manager, language profile or external input is activated.
        while (PeekMessageW(&message, ownerWindow, WM_APP + 181, WM_APP + 181, PM_REMOVE)) {
            check(++count <= 64, "Owned editor notifications remain a finite batch");
            check(preview->message({message.hwnd, message.message, message.wParam, message.lParam}),
                "Actual queued editor notification reaches its preview owner");
        }
        frame();
        return count;
    }
    core::Point caretPoint(std::uint32_t acp) const {
        std::shared_ptr<const gpu::PaintedTextLayout> layout;
        for (const auto& entry : preview->entries()) if ((layout = entry.scene->paintedTextLayout("projected-editor-glyphs"))) break;
        check(bool(layout), "Editing fixture exposes its exact retained painted text layout");
        auto* native = reinterpret_cast<IDWriteTextLayout*>(layout->layoutIdentity());
        FLOAT x{}, y{};
        DWRITE_HIT_TEST_METRICS hit{};
        check(SUCCEEDED(native->HitTestTextPosition(acp, FALSE, &x, &y, &hit)),
            "Synthetic selection point comes from the same painted DirectWrite object");
        const auto* glyph = draw("projected-editor-glyphs");
        check(glyph != nullptr, "Actual editing glyph plane is published");
        return project(glyph->world, {double(x) + .1, double(y) + std::max(1., double(hit.height) * .5)});
    }
    const gpu::DrawObject* draw(std::string_view suffix) const noexcept {
        const auto draws = composition.draws();
        const auto found = std::find_if(draws.begin(), draws.end(), [&](const auto& d) { return d.sourceID.ends_with(suffix); });
        return found == draws.end() ? nullptr : &*found;
    }
    std::size_t matching(std::string_view suffix, bool onlyVisible = false) const noexcept {
        return static_cast<std::size_t>(std::count_if(composition.draws().begin(), composition.draws().end(), [&](const auto& d) {
            return d.sourceID.ends_with(suffix) && (!onlyVisible || d.opacity > 0);
        }));
    }
    core::Point project(const core::Matrix4& world, core::Point local) const {
        const auto value = core::Projection::viewport(camera * world, 1280, 800).project(local);
        check(value.has_value(), "Synthetic input projects through the same retained plane");
        return *value;
    }
    void release() {
        check(preview->finish(), "Synthetic plain editor is unlocked at teardown");
        frame();
        composition.detach(renderer);
        preview->release(renderer);
        preview.reset();
        released = true;
        check(renderer.stats().objects == 0 && renderer.stats().textures == 0 &&
            renderer.stats().meshes == 0 && renderer.stats().nativeGroups == 0 && renderer.stats().resourceBytes == 0,
            "One composition teardown releases Notes, editor, registration and grouped popup resources");
    }
};

core::Point pinPoint(const data::Note& note) { return {note.x + note.width - 35.5, note.y + 12}; }
core::Point deletePoint(const data::Note& note) { return {note.x + note.width - 13.5, note.y + 12}; }
core::Point confirmationPoint(const data::Note& note, bool confirm) {
    // NotesWorkspace.deletionActions (Mac 1.3.0): 25pt buttons at (right-61,
    // top+27) and +31pt. These fixture cards are away from the workspace clamp edges.
    return {note.x + note.width - 61 + (confirm ? 31 : 0) + 12.5, note.y + 27 + 12.5};
}
std::string cardID(const data::Note& note) { return "note/" + note.id + "/card"; }

// Deliver the capture notification synchronously through our own hidden HWND,
// as ReleaseCapture does. Do not take the user's real pointer capture/focus.
struct CaptureRoute final {
    HWND hwnd;
    WNDPROC previous{};
    tools::NotesPreview& preview;
    double time;
    unsigned delivered{};
    std::exception_ptr failure;
    static constexpr wchar_t property[] = L"EndfieldNotesClockRegression";
    static LRESULT CALLBACK dispatch(HWND hwnd, UINT message, WPARAM w, LPARAM l) {
        auto* self = static_cast<CaptureRoute*>(GetPropW(hwnd, property));
        if (message == WM_CAPTURECHANGED && self) {
            try {
                ++self->delivered;
                self->preview.pointer({app::PointerKind::captureLost, app::PointerButton::none, 0, 0, 0}, self->time);
            } catch (...) { self->failure = std::current_exception(); }
            return 0;
        }
        return self ? CallWindowProcW(self->previous, hwnd, message, w, l) : DefWindowProcW(hwnd, message, w, l);
    }
    CaptureRoute(HWND h, tools::NotesPreview& p, double t) : hwnd(h), preview(p), time(t) {
        check(SetPropW(hwnd, property, this) != FALSE, "Owned capture callback installs");
        previous = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(hwnd, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(dispatch)));
        check(previous != nullptr, "Owned hidden window accepts its temporary callback");
    }
    ~CaptureRoute() {
        if (previous) SetWindowLongPtrW(hwnd, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(previous));
        RemovePropW(hwnd, property);
    }
    void send() {
        SendMessageW(hwnd, WM_CAPTURECHANGED, 0, 0);
        if (failure) std::rethrow_exception(failure);
        check(delivered == 1, "Capture-loss callback finishes synchronously before the outer callback resumes");
    }
};

// Mirror the shell owner's posted frame/notification route on this fixture's
// hidden HWND. The real NotesPreview and text store produce/consume the editor
// notifications; no TSF manager, timer, visible host or hardware input is used.
struct EditorQueueRoute final {
    static constexpr UINT frameMessage = WM_APP + 0x37b;
    static constexpr wchar_t property[] = L"EndfieldNotesPostedFrameRegression";
    HWND hwnd;
    Fixture& fixture;
    WNDPROC previous{};
    std::exception_ptr failure;
    bool pending{}, advancePose{};
    unsigned frames{}, notifications{}, keys{};

    EditorQueueRoute(HWND h, Fixture& f) : hwnd(h), fixture(f) {
        check(SetPropW(hwnd, property, this) != FALSE, "Owned queue callback installs");
        previous = reinterpret_cast<WNDPROC>(SetWindowLongPtrW(hwnd, GWLP_WNDPROC,
            reinterpret_cast<LONG_PTR>(dispatch)));
        check(previous != nullptr, "Hidden queue fixture accepts its temporary callback");
    }
    ~EditorQueueRoute() {
        if (previous) SetWindowLongPtrW(hwnd, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(previous));
        RemovePropW(hwnd, property);
        MSG message{};
        while (PeekMessageW(&message, hwnd, frameMessage, frameMessage, PM_REMOVE)) {}
        while (PeekMessageW(&message, hwnd, WM_APP + 181, WM_APP + 181, PM_REMOVE)) {}
    }
    void requestFrame() {
        if (pending) return;
        check(PostMessageW(hwnd, frameMessage, 0, 0) != FALSE, "Owned invalidation posts one frame");
        pending = true;
    }
    // control: the key carries Ctrl (marked in lParam; the route never reads
    // the real keyboard state).
    void postKey(UINT message, WPARAM value, bool control = false) {
        check(PostMessageW(hwnd, message, value, control ? 1 : 0) != FALSE, "Owned synthetic keyboard event queues");
    }
    static LRESULT CALLBACK dispatch(HWND hwnd, UINT message, WPARAM w, LPARAM l) {
        auto* self = static_cast<EditorQueueRoute*>(GetPropW(hwnd, property));
        if (!self) return DefWindowProcW(hwnd, message, w, l);
        try {
            if (message == frameMessage) {
                self->pending = false; // Same consume-before-callback order as OverlayHost.
                ++self->frames;
                if (self->advancePose) {
                    // A finite deterministic sequence models sampling an active
                    // gyro transition. Only the first frame is requested from
                    // outside this route; a second one requires an owner echo.
                    self->fixture.workspace.values[12] = double(self->frames) * .125;
                    self->fixture.time += .001;
                }
                self->fixture.frame();
                return 0;
            }
            if (message == WM_APP + 181) {
                ++self->notifications;
                check(self->fixture.preview->message({hwnd, message, w, l}),
                    "Actual queued editor notification reaches its owner");
                self->requestFrame(); // Current shell's handled-message refresh.
                return 0;
            }
            if (message == WM_KEYDOWN || message == WM_CHAR) {
                ++self->keys;
                self->fixture.time += .001;
                const auto kind = message == WM_CHAR ? app::KeyKind::character : app::KeyKind::down;
                std::optional<tools::NotesKeyModifiers> modifiers;
                if (l == 1) modifiers = tools::NotesKeyModifiers{true, false, false, false};
                check(self->fixture.preview->key({kind, static_cast<std::uint32_t>(w)}, self->fixture.time, modifiers),
                    "Queued synthetic keyboard event reaches the actual editor");
                self->requestFrame();
                return 0;
            }
        } catch (...) { self->failure = std::current_exception(); return 0; }
        return CallWindowProcW(self->previous, hwnd, message, w, l);
    }
    bool drain(unsigned& dispatched) {
        MSG message{};
        dispatched = 0;
        while (dispatched < 32 && PeekMessageW(&message, hwnd, 0, 0, PM_REMOVE)) {
            ++dispatched;
            // Explicit WM_CHAR is already queued: translating our synthetic
            // key messages would invent a second character event.
            DispatchMessageW(&message);
            if (failure) std::rethrow_exception(failure);
        }
        return !PeekMessageW(&message, hwnd, 0, 0, PM_NOREMOVE);
    }
    void resetCounts() { frames = notifications = keys = 0; }
};

void postedEditorFrames(HWND hwnd, gpu::Renderer& renderer, const std::filesystem::path& formats) {
    gpu::LayerRasterizer raster;
    Fixture f(hwnd, renderer, raster, formats); // activateTextServices=false
    const auto focus = GetFocus(), active = GetActiveWindow(), capture = GetCapture();
    const auto note = savedNotes(f.root.path).front();
    check(f.pointer(app::PointerKind::doubleClick, {note.x + 30, note.y + 45}),
        "Posted-frame regression enters the actual isolated editor");
    f.editorNotifications();
    auto painted = [&]() -> std::shared_ptr<const gpu::PaintedTextLayout> {
        for (const auto& entry : f.preview->entries())
            if (auto value = entry.scene->paintedTextLayout("projected-editor-glyphs")) return value;
        return {};
    };
    {
        EditorQueueRoute route(hwnd, f);
        unsigned dispatched{};
        check(route.drain(dispatched), "Editor setup notifications settle within 32 actual dispatches");
        route.resetCounts();
        route.postKey(WM_KEYDOWN, VK_HOME, true); // Ctrl+Home: the document start
        route.postKey(WM_CHAR, '@');
        route.postKey(WM_CHAR, '?');
        route.postKey(WM_KEYDOWN, VK_LEFT);
        check(route.drain(dispatched), "Queued text and selection changes form a finite batch");
        check(route.keys == 4 && route.notifications == 1 && route.frames == 1,
            "Real text/selection notifications and invalidations coalesce into one owner frame");
        const auto edited = painted();
        check(edited && edited->text().starts_with(u"@?"), "Queued text reaches the exact painted editor layout");
        const auto editedText = std::u16string(edited->text());
        route.resetCounts();
        route.postKey(WM_KEYDOWN, VK_RIGHT);
        check(route.drain(dispatched) && route.keys == 1 && route.notifications == 1 && route.frames == 1,
            "A genuine selection-only notification still requests one coalesced owner frame");
        check(painted()->layoutIdentity() == edited->layoutIdentity() && painted()->text() == editedText,
            "Selection dispatch retains painted text and its DirectWrite layout");
        check(savedNotes(f.root.path).front().text == note.text, "Queued editor input does not save a draft");
        check(GetFocus() == focus && GetActiveWindow() == active && GetCapture() == capture && !IsWindowVisible(hwnd),
            "Posted regression never activates a window, takes capture or changes native focus");

        const auto* previousGlyph = f.draw("projected-editor-glyphs");
        check(previousGlyph != nullptr, "Queued regression retains its actual glyph plane");
        const auto previousWorld = previousGlyph->world;
        route.resetCounts();
        route.advancePose = true;
        route.requestFrame(); // Exactly one external invalidation.
        const bool settled = route.drain(dispatched);
        if (!settled || route.frames != 1 || route.notifications != 0)
            std::cerr << "Posted editor frame diagnostic: dispatches=" << dispatched << " frames=" << route.frames
                << " ownerNotices=" << route.notifications << " queueEmpty=" << settled << '\n';
        check(settled && route.frames == 1 && route.notifications == 0,
            "Host placement must not echo an owner notification and self-generate more frames (32-dispatch bound)");
        const auto* glyph = f.draw("projected-editor-glyphs");
        check(glyph && coordinatesNear(glyph->world.values[12], previousWorld.values[12] + .125) &&
            painted()->layoutIdentity() == edited->layoutIdentity(),
            "The isolated frame still updates projected geometry while retaining its painted layout");
    }
    f.release();
}

void reentrantClock(HWND hwnd, gpu::Renderer& renderer, const std::filesystem::path& formats) {
    gpu::LayerRasterizer raster;
    Fixture f(hwnd, renderer, raster, formats);
    const auto nativeCapture = GetCapture();
    auto note = savedNotes(f.root.path).front();
    const core::Point header{note.x + 32, note.y + 12};
    check(f.pointer(app::PointerKind::down, header) && f.preview->pointerLocked(), "Clock regression starts an actual card drag");
    const double beforeMove = f.time;
    f.time += .02;
    check(f.preview->pointer({app::PointerKind::move, app::PointerButton::none, header.x + 48, header.y + 31, 0}, f.time),
        "Newer input moves the captured card before the interrupted frame resumes");
    f.preview->update(f.workspace * f.design, f.settings, 1, beforeMove, true);
    check(f.preview->pointerLocked(), "Old frame does not cancel the active drag");
    check(savedNotes(f.root.path).front().x == note.x, "Reentrant drag frames keep the source commit-on-release rule");
    f.time += .02;
    f.preview->pointer({app::PointerKind::up, app::PointerButton::left, header.x + 48, header.y + 31, 0}, f.time);
    {
        CaptureRoute nested(hwnd, *f.preview, f.time + .001);
        nested.send();
    }
    f.frame();
    check(!f.preview->pointerLocked(), "Capture loss leaves no stuck card gesture");
    auto moved = savedNotes(f.root.path).front();
    check(moved.x == note.x + 48 && moved.y == note.y + 31 && moved.text == note.text,
        "Nested release commits the intended position without changing note text");
    f.time += .3;
    f.frame();
    f.preview->select(core::Module::map, beforeMove);
    f.tick(core::ModuleTransitionStyle::duration + .01);
    check(f.preview->selected() == core::Module::map && !f.preview->requiresFrames(beforeMove),
        "Queued older module request shares the monotonic owner clock and settles");
    for (double invalid : {std::numeric_limits<double>::quiet_NaN(), std::numeric_limits<double>::infinity()}) {
        bool rejected{};
        try { (void)f.preview->requiresFrames(invalid); } catch (const std::exception&) { rejected = true; }
        check(rejected, "Owner still rejects nonfinite animation timestamps");
    }
    check(GetCapture() == nativeCapture && !IsWindowVisible(hwnd), "Clock regression never takes real input capture or shows a window");
    f.release();
}

void scrollPreview(HWND hwnd, gpu::Renderer& renderer, const std::filesystem::path& formats) {
    gpu::LayerRasterizer raster;
    Fixture f(hwnd, renderer, raster, formats);
    const auto note = savedNotes(f.root.path).front();
    const core::Point body{note.x + 30, note.y + 45};
    auto wheel = [&](double steps) {
        f.time += .01;
        const bool handled = f.preview->wheel({body.x,body.y,steps,false,0,3},f.time);
        f.frame();
        return handled;
    };
    renderer.draw(false);const auto top = renderer.readback();
    check(wheel(-1), "Actual Notes wheel routes to the nonediting card");
    renderer.draw(false);const auto lower = renderer.readback();
    check(top.pixels != lower.pixels, "Forwarded wheel visibly reveals different note lines");
    check(savedNotes(f.root.path).front().text == note.text, "View scrolling never edits stored note text");
    check(f.pointer(app::PointerKind::doubleClick,body), "Scrolled note enters projected editing");
    auto painted = [&]() -> std::shared_ptr<const gpu::PaintedTextLayout> {
        for(const auto& entry:f.preview->entries())if(auto value=entry.scene->paintedTextLayout("projected-editor-glyphs"))return value;
        return {};
    };
    const auto initial = painted();check(bool(initial),"Scrollable editor publishes its measured text layout");
    const auto identity = initial->layoutIdentity();
    const auto layouts = raster.stats().textLayoutsCreated;
    check(wheel(-1),"Actual Notes wheel reaches the projected editor");
    check(painted()->layoutIdentity() == identity && raster.stats().textLayoutsCreated == layouts,
        "Editing scroll reuses the exact glyph/hit/IME layout without reshaping");
    // Moderate finite wheel events reach the lower bound without crossing the
    // horizon of a tilted plane or fabricating an unbounded input displacement.
    for(unsigned n=0;n<12;++n)check(wheel(-1),"Editor consumes scrolling through and at the lower limit");
    const auto atLimit=raster.stats().rasterizations;
    check(wheel(-1)&&raster.stats().rasterizations==atLimit,"Extra wheel at the limit creates no new artwork");
    check(wheel(1),"Editor can scroll back upward");
    check(savedNotes(f.root.path).front().text == note.text,"Editing viewport motion does not save the draft");
    check(f.key(app::KeyKind::down,VK_ESCAPE),"Scrolled editor finishes normally");
    check(savedNotes(f.root.path).front().text == note.text,"Finishing unchanged scrolled text preserves stored content");
    check(!f.preview->wheel({1270,790,-1,false,0,3},f.time),"Wheel outside Notes remains available to its owner");
    f.release();
}

void run(HWND hwnd, gpu::Renderer& renderer, const std::filesystem::path& formats) {
    gpu::LayerRasterizer raster;
    Fixture fixture(hwnd, renderer, raster, formats);
    schema(fixture.root.path);
    auto records = savedNotes(fixture.root.path);
    check(records.size() == 1 && data::validUUID(records[0].id), "Preview creates exactly one synthetic plain-text note");
    auto original = records[0];
    check(original.x == 180 && original.y == 245 && original.width == 240 && original.height == 145 &&
        original.kind == data::NoteKind::text && !original.richText && !original.media && !original.drawing,
        "Initial fixture has the specified source workspace geometry and plain payload");
    const auto sampleCard = cardID(original);
    const auto* initial = fixture.draw(sampleCard);
    check(initial && coordinatesNear(initial->world.values[12], 180) && coordinatesNear(initial->world.values[13], 245) &&
        coordinatesNear(initial->world.values[0], 1) && coordinatesNear(initial->world.values[5], 1),
        "Design-to-screen center calibration yields the same unscaled Notes workspace plane");
    const auto initialScenes = fixture.composition.sceneCount();
    check(initialScenes >= 1 && fixture.matching("projected-editor-glyphs") == 0,
        "The initial card shares one composition without a duplicate editor");
    check(!fixture.preview->requiresFrames(fixture.time), "Settled initial Notes starts no permanent frame demand");
    check(!fixture.key(app::KeyKind::character, 'x'), "Keyboard input outside editing does not alter a note");
    renderer.draw(false);
    const auto firstPixels = renderer.readback();
    const auto sampleOffset = std::size_t(260) * firstPixels.rowBytes + std::size_t(210) * 4;
    check(firstPixels.width == 1280 && firstPixels.height == 800 && firstPixels.pixels[sampleOffset + 3] > 0,
        "Hidden software renderer paints the actual retained source card");

    // Route Win32-shaped events through NotesPreview; no host/editor/state
    // method is bypassed and no actual TSF manager or IME is activated.
    const core::Point textPoint{original.x + 30, original.y + 45};
    check(fixture.preview->covers(textPoint), "Projected note body participates in shell input occlusion");
    check(!fixture.preview->textCursorAt(textPoint), "A card that is not being edited keeps the source cursor");
    check(fixture.pointer(app::PointerKind::doubleClick, textPoint), "Actual double-click enters the plain projected field");
    {
        // HUDProjectedTextView.projectedCursor: the I-beam where a press places
        // the caret (the open field), the source cursor over the card's header
        // controls, its resize corner and outside it; answered without allocation.
        const core::Point header{original.x + 30, original.y + 10}, corner{original.x + original.width - 4, original.y + original.height - 4},
            outside{original.x - 40, original.y + 45};
        allocations = 0;
        counting = true;
        const bool cursors = fixture.preview->textCursorAt(textPoint) && !fixture.preview->textCursorAt(header) &&
            !fixture.preview->textCursorAt(corner) && !fixture.preview->textCursorAt(outside);
        counting = false;
        check(cursors && allocations == 0, "The open field answers the I-beam; the header, resize corner and space beside the card do not");
    }
    check(fixture.key(app::KeyKind::down, VK_HOME, tools::NotesKeyModifiers{true, false, false, false}),
        "Explicit Ctrl+Home moves the source end-selected editor to the insertion test start");
    check(fixture.composition.sceneCount() == initialScenes + 1 && fixture.matching("projected-editor-glyphs", true) == 1,
        "Entering edit publishes one actual glyph surface after its card");
    check(fixture.matching("external-editor-border", true) == 1,
        "Source editor border publishes once after selection, glyphs and caret");
    fixture.pointer(app::PointerKind::up, textPoint);
    fixture.pointer(app::PointerKind::captureLost, textPoint, app::PointerButton::none);
    check(fixture.matching("projected-editor-glyphs", true) == 1,
        "Mouse release/capture loss ends pointer selection without closing the editor");
    check(fixture.key(app::KeyKind::character, 'A') && fixture.key(app::KeyKind::unicodeCharacter, 0x2605) &&
        fixture.key(app::KeyKind::character, ' '), "Actual character and scalar events edit the caller-owned field");
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].text == original.text, "Draft input leaves persisted SQLite text unchanged until finish");
    check(fixture.key(app::KeyKind::down, VK_ESCAPE), "Actual finish command exits the projected editor");
    check(!fixture.preview->textCursorAt(textPoint), "Finishing the field restores the source cursor");
    auto edited = std::string("A★ ") + original.text;
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].text == edited && records[0].createdAt == original.createdAt &&
        records[0].id == original.id, "Editor finish persists exact new Unicode and unchanged original metadata");
    check(fixture.composition.sceneCount() == initialScenes && fixture.matching("projected-editor-glyphs") == 0,
        "Leaving edit replaces one combined list before retiring its field");

    // A normal pointer-down posts selectionChange. Dispatch that WM_APP before
    // the next move, as the real host does; routine refocusing used to clear
    // NativeProjectedEditor's drag even though the preview still owned it.
    check(fixture.pointer(app::PointerKind::doubleClick, textPoint), "Selection regression reopens the actual field");
    fixture.editorNotifications();
    const auto selectionStart = fixture.caretPoint(0);
    const auto selectionEnd = fixture.caretPoint(2); // exact ACP after A and ★
    check(fixture.pointer(app::PointerKind::down, selectionStart), "Actual editor pointer-down begins text selection");
    check(fixture.editorNotifications() > 0, "Selection notification is dispatched between down and drag");
    check(fixture.pointer(app::PointerKind::move, selectionEnd, app::PointerButton::none),
        "Actual next pointer move extends selection after notification dispatch");
    fixture.editorNotifications();
    check(fixture.matching("projected-editor-selection", true) == 1,
        "Queued layout/selection notifications preserve the active nonempty drag selection");
    fixture.pointer(app::PointerKind::up, selectionEnd);
    fixture.pointer(app::PointerKind::captureLost, selectionEnd, app::PointerButton::none);
    check(fixture.key(app::KeyKind::character, '#'), "Typing replaces the actually dragged selection");
    fixture.editorNotifications();
    check(fixture.key(app::KeyKind::down, VK_ESCAPE), "Dragged-selection replacement finishes through actual editor input");
    fixture.editorNotifications();
    edited = "#" + edited.substr(std::string("A★").size());
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].text == edited && records[0].id == original.id &&
        records[0].createdAt == original.createdAt,
        "Notification-interleaved selection replaces exactly the chosen UTF-16 range and preserves persisted metadata");
    original = records[0];

    const core::Point header{original.x + 32, original.y + 12};
    check(fixture.pointer(app::PointerKind::down, header) && fixture.preview->pointerLocked(),
        "Header down starts the actual captured-card gesture");
    check(fixture.pointer(app::PointerKind::move, {header.x + 40, header.y + 25}), "Actual pointer move changes retained card placement");
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].x == original.x && records[0].y == original.y,
        "Drag preview does not write SQLite on pointer frames");
    check(fixture.pointer(app::PointerKind::up, {header.x + 40, header.y + 25}) && !fixture.preview->pointerLocked(),
        "Pointer release finishes the source move transaction");
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].x == original.x + 40 && records[0].y == original.y + 25 && records[0].text == edited,
        "Completed drag persists only the new workspace position");
    original = records[0];

    const core::Point grip{original.x + original.width - 7, original.y + original.height - 7};
    check(fixture.pointer(app::PointerKind::down, grip) && fixture.preview->pointerLocked(), "Original corner grip begins resize through actual hit testing");
    check(fixture.pointer(app::PointerKind::move, {grip.x + 25, grip.y + 15}), "Resize gesture updates measured source geometry");
    fixture.pointer(app::PointerKind::up, {grip.x + 25, grip.y + 15});
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].width == original.width + 25 && records[0].height == original.height + 15,
        "Resize completion preserves actual source size changes in SQLite");
    original = records[0];
    check(fixture.pointer(app::PointerKind::down, pinPoint(original)), "Original header pin control is reachable");
    fixture.pointer(app::PointerKind::up, pinPoint(original));
    fixture.tick(.25);
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].isPinned && records[0].text == edited,
        "Actual pin input persists its flag without changing text");
    original = records[0];

    // A pinned card remains painted while the source module host temporarily
    // rejects input. Test both pointer and keyboard gates during the swap.
    const core::Point pinnedTextPoint{original.x + 30, original.y + 45};
    check(fixture.preview->covers(pinnedTextPoint), "Settled pinned card is reachable before requesting a tab swap");
    fixture.time += .01;
    fixture.preview->select(core::Module::map, fixture.time);
    check(!fixture.preview->covers(pinnedTextPoint) &&
        !fixture.preview->pointer({app::PointerKind::doubleClick, app::PointerButton::left,
            pinnedTextPoint.x, pinnedTextPoint.y, 0}, fixture.time),
        "Tab selection blocks pinned-card input synchronously before the next frame");
    fixture.tick(.05);
    check(fixture.preview->selected() == core::Module::map && fixture.preview->requiresFrames(fixture.time),
        "Tab request starts the finite source transition");
    check(fixture.draw(sampleCard) && fixture.draw(sampleCard)->opacity > 0 &&
        !fixture.preview->covers(pinnedTextPoint), "Pinned card stays visible while mechanical swap blocks its input");
    check(!fixture.pointer(app::PointerKind::doubleClick, {original.x + 30, original.y + 45}) &&
        !fixture.key(app::KeyKind::character, 'z'), "Mechanical tab transition rejects body editing and characters");
    fixture.tick(core::ModuleTransitionStyle::duration + .01);
    check(!fixture.preview->requiresFrames(fixture.time) && fixture.preview->covers({original.x + 30, original.y + 45}),
        "Completed tab swap restores pinned-card hits and settles all finite demand");
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].text == edited, "Rejected transition input never reaches persisted notes");
    fixture.time += .01;
    fixture.preview->select(core::Module::notes, fixture.time);
    fixture.tick(core::ModuleTransitionStyle::duration + .01);

    // The centre's add bar (NotesCanvas "tool:text", modules/notes_canvas) creates the desktop note.
    check(fixture.preview->tool("tool:text", fixture.time), "The centre's Text tool creates a new text panel");
    fixture.tick(.22);
    records = savedNotes(fixture.root.path);
    check(records.size() == 2 && fixture.matching("projected-editor-glyphs", true) == 1,
        "Text creation writes one new UUID and opens its own projected field");
    check(fixture.key(app::KeyKind::character, 'N') && fixture.key(app::KeyKind::unicodeCharacter, 0x1f600),
        "New panel accepts ASCII and a non-BMP scalar without truncation");
    check(fixture.key(app::KeyKind::down, VK_ESCAPE), "New panel finish returns to settled card composition");
    records = savedNotes(fixture.root.path);
    const auto created = std::find_if(records.begin(), records.end(), [&](const auto& n) { return n.id != original.id; });
    check(created != records.end() && created->text == "N😀" && !created->isPinned, "New panel text and independent pin state persist exactly");
    const auto second = *created;
    const auto secondCard = cardID(second);

    check(fixture.pointer(app::PointerKind::down, deletePoint(second)), "Original delete icon opens confirmation instead of removing the note");
    fixture.pointer(app::PointerKind::up, deletePoint(second));
    fixture.tick(.17);
    check(savedNotes(fixture.root.path).size() == 2, "Delete request alone leaves SQLite rows intact");
    check(fixture.pointer(app::PointerKind::down, confirmationPoint(second, false)), "Actual anchored cancellation button is reachable");
    fixture.pointer(app::PointerKind::up, confirmationPoint(second, false));
    check(savedNotes(fixture.root.path).size() == 2, "Cancel confirmation preserves both notes");
    check(fixture.pointer(app::PointerKind::down, deletePoint(second)), "Delete can be requested again after cancellation");
    fixture.pointer(app::PointerKind::up, deletePoint(second));
    fixture.tick(.17);
    check(fixture.pointer(app::PointerKind::down, confirmationPoint(second, true)), "Actual anchored confirm button removes the intended row");
    fixture.pointer(app::PointerKind::up, confirmationPoint(second, true));
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].id == original.id && records[0].text == edited && records[0].isPinned,
        "Confirmed deletion preserves the sibling note and its original data");
    check(fixture.draw(secondCard) && fixture.draw(secondCard)->opacity > 0,
        "Removed row retains outgoing artwork until the original finite delete animation completes");
    fixture.tick(.22);
    check(!fixture.draw(secondCard) && fixture.composition.sceneCount() == initialScenes,
        "Deletion completion safely removes only the outgoing scene from the shared publication");
    fixture.pointer(app::PointerKind::move, pinPoint(original), app::PointerButton::none);
    fixture.tick(.20);
    check(!fixture.preview->requiresFrames(fixture.time), "Settled hover and deletion leave no permanent animation demand");

    // Warm the maximum retained mask/constant capacities, then move the same
    // hovered control with the tilted plane. This catches repeated feedback
    // reset/UUID copying as well as per-frame composition replacement.
    core::Matrix4 finalWorkspace;
    auto movingFrame = [&](unsigned frame) {
        core::Matrix4 world;
        world.values[3] = double(frame + 1) * .0000002;
        world.values[7] = -double(frame + 1) * .0000001;
        world.values[12] = double(frame + 1) * .025;
        fixture.workspace = world;
        fixture.tick(1. / 60);
        const auto point = fixture.project(world, pinPoint(original));
        check(fixture.preview->pointer({app::PointerKind::move, app::PointerButton::none, point.x, point.y, 0}, fixture.time),
            "Steady hovered control follows shared tilted hit plane");
        fixture.frame();
        renderer.draw(false);
        finalWorkspace = world;
    };
    movingFrame(0);
    const auto rasterBefore = raster.stats();
    const auto gpuBefore = renderer.stats();
    const auto publicationBefore = fixture.publications;
    allocations = 0;
    counting = true;
    try { for (unsigned frame = 0; frame < 120; ++frame) movingFrame(frame); }
    catch (...) { counting = false; throw; }
    counting = false;
    check(allocations == 0, "120 complete steady tilt/hover/render frames allocate no C++ storage");
    const auto rasterAfter = raster.stats();
    const auto gpuAfter = renderer.stats();
    check(fixture.publications == publicationBefore && rasterAfter.rasterizations == rasterBefore.rasterizations &&
        rasterAfter.textLayoutsCreated == rasterBefore.textLayoutsCreated &&
        rasterAfter.textAnalysisFormatsCreated == rasterBefore.textAnalysisFormatsCreated &&
        gpuAfter.textureUploads == gpuBefore.textureUploads && gpuAfter.meshUploads == gpuBefore.meshUploads &&
        gpuAfter.objectBufferAllocations == gpuBefore.objectBufferAllocations &&
        gpuAfter.nativeGroupTargetAllocations == gpuBefore.nativeGroupTargetAllocations &&
        gpuAfter.nativeGroupRenders == gpuBefore.nativeGroupRenders,
        "Steady preview frames retain publication, text measurement, artwork, GPU buffers and popup target");
    const auto* finalCard = fixture.draw(sampleCard);
    const auto expectedWorld = finalWorkspace * core::Matrix4::translation(original.x, original.y);
    check(finalCard != nullptr, "Sibling source card remains retained after edit/create/delete interactions");
    for (std::size_t i = 0; i < 16; ++i) check(coordinatesNear(finalCard->world.values[i], expectedWorld.values[i]),
        "Card geometry follows the same workspace matrix used for input");
    records = savedNotes(fixture.root.path);
    check(records.size() == 1 && records[0].text == edited, "Tilt and hover frames never alter persisted text");
    check(!IsWindowVisible(hwnd), "End-to-end fixture never shows its owned HWND or requests real user input");
    fixture.release();
    check(raster.stats().entries == 0, "Teardown removes every preview-owned raster entry");
}
void editingRecovery(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    const tools::NotesKeyModifiers control{true,false,false,false};
    {
        gpu::LayerRasterizer raster;data::Note note;note.text="原有中文😀";note.x=180;note.y=245;note.width=240;note.height=145;
        const std::array initial{note};Fixture f(hwnd,renderer,raster,formats,initial);
        check(f.pointer(app::PointerKind::doubleClick,{note.x+30,note.y+45}),"Owner opens explicit short Unicode fixture");
        check(f.key(app::KeyKind::character,'x'),"Owner receives an ordinary plain edit");
        check(f.key(app::KeyKind::down,'Z',control),"Owner routes Ctrl+Z through shared history");
        check(f.key(app::KeyKind::down,VK_RETURN,control),"Unmarked exact Ctrl+Return commits without a newline");
        check(!f.draw("projected-editor-glyphs")&&savedNotes(f.root.path).front().text==note.text,"Control-return retires editor and undo preserved original plain Unicode");
        check(f.pointer(app::PointerKind::doubleClick,{note.x+30,note.y+45}),"Owner can edit again after control-return");
        check(f.key(app::KeyKind::unicodeCharacter,0x4e2d),"Owner accepts another Unicode edit");
        check(!f.key(app::KeyKind::down,VK_RETURN,tools::NotesKeyModifiers{true,true,false,false})&&f.draw("projected-editor-glyphs"),"Ctrl+Shift+Return does not accidentally finish multiline input");
        check(f.key(app::KeyKind::down,VK_RETURN,control),"Exact commit chord still works after unhandled modified Return");
        const auto saved=savedNotes(f.root.path).front();check(saved.text==note.text+"中"&&!saved.richText&&saved.id==note.id,"Commit saves exactly plain text with stable note metadata");f.release();
    }
    {
        gpu::LayerRasterizer raster;data::Note note;note.text=std::string(65537,'a');note.x=180;note.y=245;note.width=240;note.height=145;
        const std::array initial{note};Fixture f(hwnd,renderer,raster,formats,initial);
        check(f.draw(cardID(note))&&!f.draw("projected-editor-glyphs"),"Imported text beyond editor capacity remains a readable settled card");
        check(f.pointer(app::PointerKind::doubleClick,{note.x+30,note.y+45}),"Oversized editor request is consumed by its existing card owner");
        check(f.preview->mediaError().has_value()&&!f.draw("projected-editor-glyphs")&&f.preview->selected()==core::Module::notes,"Capacity refusal displays recoverable status without dismissing HUD or publishing partial editor");
        check(savedNotes(f.root.path).front().text==note.text&&f.draw(cardID(note)),"Capacity refusal leaves full persisted data and original card artwork intact");
        f.tick(.3); // Settle source selection motion before checking fixed plane.
        const auto measured=raster.stats().textLayoutsCreated;
        gpu::LayerScene*cardScene{};
        for(const auto&entry:f.preview->entries())for(const auto&draw:entry.scene->draws())
            if(draw.sourceID.ends_with(cardID(note)))cardScene=entry.scene;
        check(cardScene!=nullptr,"Readable oversized card has a retained local artwork owner");
        const auto resources=cardScene->resourceRevision(),publications=f.publications;
        const auto cardWorld=f.draw(cardID(note))->world;
        f.time+=.01;check(f.preview->wheel({note.x+30,note.y+45,-1,false,0,3},f.time),"Oversized note remains scrollable after declined editor entry");f.frame();
        // Settled card line layers are grouped inside its one local raster,
        // not published as separate composition draws. A scroll advances this
        // group's resource revision while keeping its plane fixed. The direct
        // workspace fixture separately checks exact offset/index retention.
        const auto layouts=raster.stats().textLayoutsCreated-measured;
        const auto*scrolledCard=f.draw(cardID(note));const bool retained=cardScene->resourceRevision()>resources&&f.publications==publications+1&&scrolledCard&&scrolledCard->world==cardWorld&&layouts>0&&layouts<=12&&!IsWindowVisible(hwnd);
        if(!retained)std::cerr<<"Capacity scroll resources="<<resources<<"->"<<cardScene->resourceRevision()<<" publications="<<publications<<"->"<<f.publications<<" layouts="<<layouts<<" card="<<(scrolledCard!=nullptr)<<" fixedPlane="<<(scrolledCard&&scrolledCard->world==cardWorld)<<'\n';
        check(retained,"Recoverable settled scrolling repaints bounded visible text in the retained card plane");
        check(savedNotes(f.root.path).front().text==note.text&&!f.draw("projected-editor-glyphs"),"Scrolling after capacity refusal retains the complete original document without creating an editor");
        f.release();check(raster.stats().entries==0,"Recoverable failure retires all owned artwork cleanly");
    }
}
// Source HUDNotesInteraction.keyDown: Delete/Backspace on the selected note
// asks for confirmation, only while Notes holds input; owner actions reach the
// sink with source names.
void deletionKeys(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto original=savedNotes(f.root.path).front();
    std::vector<std::string> actions;f.preview->setActionSink([&](std::string_view a){actions.emplace_back(a);});
    check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45})&&f.key(app::KeyKind::down,VK_END)&&f.key(app::KeyKind::character,'!')&&f.key(app::KeyKind::down,VK_ESCAPE),"Edit and finish the sample note");f.tick(.2);
    check(actions==std::vector<std::string>{"editedText"},"Finishing a changed note raises editedText through the owner sink");
    check(f.pointer(app::PointerKind::down,{original.x+30,original.y+12})&&(f.pointer(app::PointerKind::up,{original.x+30,original.y+12}),true),"Select the note by its header");f.tick(.05);
    check(!f.key(app::KeyKind::down,VK_BACK,tools::NotesKeyModifiers{true,false,false,false}),"A modified Backspace is not a note deletion");
    check(f.key(app::KeyKind::down,VK_DELETE),"Delete on the selected note is consumed");f.tick(.3);
    {std::vector<gpu::NotesAutomationElement> peers;f.preview->automationElements(peers);
     check(std::any_of(peers.begin(),peers.end(),[&](const auto&e){return e.id=="note:"+original.id+":cancelDelete";}),"Delete on the selected note opens the deletion confirmation");}
    check(savedNotes(f.root.path).size()==1,"The confirmation, not the key, deletes");
    f.preview->select(core::Module::power,f.time);f.tick(1);check(!f.key(app::KeyKind::down,VK_DELETE),"Another module keeps Delete for its own fields");
    f.release();
}
// DOCS-126, NotesWorkspace.save / report(error) (:956-966, :1590-1593): a
// failed desktop note save sets the same status as a media error ("Could not
// save: " + the store's message, the centre's Notice toast). Another SQLite
// writer makes the store refuse the edit as changed on disk.
void saveFailureStatus(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto original=savedNotes(f.root.path).front();
    check(!f.preview->mediaError(),"A fresh desktop shows no status");
    {const auto path=(f.root.path/"Notes"/"notes.sqlite3").u8string();sqlite3*db{};check(sqlite3_open_v2(reinterpret_cast<const char*>(path.c_str()),&db,SQLITE_OPEN_READWRITE|SQLITE_OPEN_FULLMUTEX,nullptr)==SQLITE_OK,"The fixture store opens for a second writer");
     struct Close{sqlite3*db;~Close(){if(db)sqlite3_close_v2(db);}}close{db};check(sqlite3_exec(db,"CREATE TABLE synthetic_other_writer(x)",nullptr,nullptr,nullptr)==SQLITE_OK,"Another writer commits");}
    check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45})&&f.key(app::KeyKind::down,VK_END)&&f.key(app::KeyKind::character,'!')&&f.key(app::KeyKind::down,VK_ESCAPE),"Edit and finish the sample note");f.tick(.2);
    check(f.preview->mediaError()==std::optional<std::string>("Notes changed in another instance; reopen before editing"),"A failed text save reaches the status (the Notice toast)");
    check(savedNotes(f.root.path).front().text==original.text,"The refused edit is not stored");
    f.release();
}
// The redesign controls on the shared design Context (tools/notes_desktop_
// controls, tools/notes_desktop_popup): each card's buttons and title, the
// deletion confirmation and the format pop-ups are drawn on the notes plane;
// presses stay the workspace's actions. Hidden WARP target, synthetic store.
void desktopControls(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;tools::DesignOverlayOptions o;o.raster.pixelsPerPoint=1;o.window=hwnd;tools::DesignOverlayOwner overlay(raster,o);
    Fixture f(hwnd,renderer,raster,formats);const auto original=savedNotes(f.root.path).front();
    const auto drawn=[&](std::string_view part){return std::any_of(f.composition.draws().begin(),f.composition.draws().end(),[&](const auto&d){return d.sourceID.find(part)!=std::string::npos&&d.opacity>0;});};
    check(!drawn("notes.card."),"Without the shared Context no redesign control is drawn");
    f.preview->setDesignContext(&overlay.context());f.tick(.05);
    check(drawn("notes.card."),"Each shown card draws its redesign buttons and title on the notes plane");
    // The two-step deletion: the confirmation rises under the delete button; cancel keeps the note.
    check(f.pointer(app::PointerKind::down,deletePoint(original))&&(f.pointer(app::PointerKind::up,deletePoint(original)),true),"The card's delete button asks for confirmation");f.tick(.3);
    check(drawn("notes.deletion"),"The confirmation's two icon buttons are drawn");
    check(f.pointer(app::PointerKind::down,confirmationPoint(original,false))&&(f.pointer(app::PointerKind::up,confirmationPoint(original,false)),true),"Cancel takes the press");f.tick(.3);
    check(!drawn("notes.deletion")&&savedNotes(f.root.path).size()==1,"Cancel hides the confirmation and keeps the note");
    // A format button of the edited note opens its pop-up; a second press closes it.
    check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45}),"Open the note for editing");f.tick(.05);
    const core::Point size{original.x+5+10,original.y+original.height-25+10};
    check(f.pointer(app::PointerKind::down,size)&&(f.pointer(app::PointerKind::up,size),true),"The font size button opens its menu");f.tick(.3);
    check(drawn("notes.desk."),"The size menu is drawn on the notes plane");
    std::vector<gpu::NotesAutomationElement> peers;f.preview->automationElements(peers);
    check(std::any_of(peers.begin(),peers.end(),[](const auto&e){return e.id.starts_with("notes.desk:");}),"The open pop-up's controls are UI Automation peers");
    check(f.pointer(app::PointerKind::down,size)&&(f.pointer(app::PointerKind::up,size),true),"A second press on the button closes the menu");f.tick(.3);
    check(!drawn("notes.desk."),"The closed menu leaves the plane after its fade");
    check(f.key(app::KeyKind::down,VK_ESCAPE),"Escape finishes the edit");f.tick(.3);
    // C4: the HUD's close dismisses an open menu with its .14 s fade (HUDNotesInteraction
    // deactivate(animated:)); under Reduce Motion it goes at once. Input stops at the close's start.
    const auto composed=[&](std::string_view part){return std::any_of(f.composition.draws().begin(),f.composition.draws().end(),[&](const auto&d){return d.sourceID.find(part)!=std::string::npos;});};
    const auto closeWithMenu=[&](bool reduce){
        overlay.context().env().reduceMotion=reduce;
        check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45}),"Open the note for editing");f.tick(.05);
        check(f.pointer(app::PointerKind::down,size)&&(f.pointer(app::PointerKind::up,size),true),"The font size button opens its menu");f.tick(.3);
        check(drawn("notes.desk."),"The size menu is drawn before the close");
        const double closed=f.time;f.preview->closeCentre(f.time);f.frame();
        std::vector<gpu::NotesAutomationElement> open;f.preview->automationElements(open);
        check(std::none_of(open.begin(),open.end(),[](const auto&e){return e.id.starts_with("notes.desk:");}),"The close's start takes the menu's controls out of input");
        if(reduce)check(!composed("notes.desk."),"Under Reduce Motion the close removes the menu at once (C4)");
        else{f.time=closed+.10;f.frame();check(composed("notes.desk."),"The menu's artwork is still fading .10 s into the close (C4)");
            f.time=closed+.15;f.frame();check(!composed("notes.desk."),"The menu's .14 s fade has ended inside the close (C4)");}
        f.tick(.4);(void)f.preview->concealCentre(f.time);f.preview->revealCentre();f.tick(.5);
    };
    closeWithMenu(false);closeWithMenu(true);overlay.context().env().reduceMotion=false;
    // N-1: the close catches the deletion confirmation still rising (.16 s). Its start
    // cancels the request (HUDNotesInteraction.deactivate -> cancelInteraction), so the
    // confirmation is gone at once and the note stays.
    check(f.pointer(app::PointerKind::down,deletePoint(original))&&(f.pointer(app::PointerKind::up,deletePoint(original)),true),"The card's delete button asks again");f.tick(.03);
    check(drawn("notes.deletion"),"Mid-rise the confirmation is drawn");
    f.preview->closeCentre(f.time);f.frame();
    check(!composed("notes.deletion")&&savedNotes(f.root.path).size()==1,"The close's start hides a rising confirmation at once and keeps the note (N-1)");
    f.tick(.4);(void)f.preview->concealCentre(f.time);f.preview->revealCentre();f.tick(.5);
    f.release();
    // N-1, a confirmation the close cannot cancel (finish() fails while the text service holds
    // its lock, so the request stays): the close's settle ends its rise at once
    // (notes.confirm.reveal). Driven on the controls directly: a locked TSF field cannot be staged here.
    gpu::LayerRasterOptions ro;ro.pixelsPerPoint=1;tools::NotesDesktopControls controls(raster,ro);controls.setEnvironment(&overlay.context().env());
    const double at=overlay.context().env().now+1;
    controls.setDeletion(tools::NotesDesktopControls::Deletion{"synthetic",{core::Rect{100,100,25,25},core::Rect{131,100,25,25}},{"Cancel deletion","Confirm deletion"}},at);
    controls.poseDeletion(core::Matrix4{},1,at);
    check(!controls.deletionEntries().empty()&&controls.requiresFrames(at+.05),"A new confirmation rises over .16 s");
    controls.settleMotion();controls.poseDeletion(core::Matrix4{},1,at+.05);
    check(!controls.deletionEntries().empty()&&!controls.requiresFrames(at+.05),"The settle leaves the confirmation in place with no rise left (N-1)");
    controls.setDeletion(std::nullopt,at+.05);
}
// Stands in for the system clipboard: every copy and paste crosses the real
// data-object codec, and the system clipboard is never opened.
struct SyntheticClipboard final:gpu::NotesClipboard{
    Microsoft::WRL::ComPtr<IDataObject> data;std::vector<std::string> files;std::optional<std::vector<std::uint8_t>> image;unsigned textReads{},fileReads{},writes{};
    std::optional<std::vector<std::uint8_t>> readImage(std::size_t maximum)override{return image&&image->size()<=maximum?image:std::nullopt;}
    std::optional<gpu::NotesClipboardText> readText(std::uint32_t maximum)override{++textReads;return data?gpu::readNotesClipboardData(*data.Get(),maximum):std::nullopt;}
    std::vector<std::string> readFiles()override{++fileReads;return files;}
    bool writeText(const gpu::NotesClipboardText&v)override{++writes;data=gpu::makeNotesClipboardData(v);return true;}
};
std::u16string wide(std::string_view s){std::u16string out(static_cast<std::size_t>(MultiByteToWideChar(CP_UTF8,0,s.data(),static_cast<int>(s.size()),nullptr,0)),u'\0');MultiByteToWideChar(CP_UTF8,0,s.data(),static_cast<int>(s.size()),reinterpret_cast<wchar_t*>(out.data()),static_cast<int>(out.size()));return out;}
void clipboardKeys(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto original=savedNotes(f.root.path).front();const auto text=wide(original.text);
    auto clipboard=std::make_shared<SyntheticClipboard>();f.preview->setClipboard(clipboard);const tools::NotesKeyModifiers control{true,false,false,false},shift{false,true,false,false};
    // Source Command-V with Notes selected and no field: media files only.
    check(!f.key(app::KeyKind::down,'V',control)&&clipboard->fileReads==1&&clipboard->textReads==0,"With no field open, Ctrl+V looks only for pasted media files");
    clipboard->files={"relative-not-a-windows-path.png"};check(!f.key(app::KeyKind::down,'V',control)&&f.preview->mediaError().has_value(),"Pasted files reach the media import, which rejects an invalid path visibly");clipboard->files.clear();
    check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45}),"Open the sample note");
    check(f.key(app::KeyKind::down,'C',control)&&clipboard->writes==0,"Ctrl+C with a collapsed caret is consumed and copies nothing");
    check(f.key(app::KeyKind::down,'A',control)&&f.key(app::KeyKind::down,'C',control)&&clipboard->writes==1,"Ctrl+A then Ctrl+C copies the note");
    const auto copied=clipboard->readText(gpu::notesClipboardMaximumUnits);check(copied&&copied->text==text&&!copied->rich,"The copy is the whole note; an unformatted note copies text alone");
    check(f.key(app::KeyKind::down,VK_END)&&f.key(app::KeyKind::down,'V',control)&&f.key(app::KeyKind::character,0x16),"Ctrl+V pastes at the end; its control character inserts nothing");
    check(f.key(app::KeyKind::down,VK_ESCAPE),"Finish the pasting session");f.tick(.2);check(wide(savedNotes(f.root.path).front().text)==text+text,"The pasted copy is saved");
    check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45})&&f.key(app::KeyKind::down,VK_HOME,control),"Reopen at the document start (Ctrl+Home)");
    for(int n=0;n<3;++n)f.key(app::KeyKind::down,VK_RIGHT,shift);
    check(f.key(app::KeyKind::down,'X',control)&&clipboard->writes==2,"Ctrl+X writes the selection");const auto cut=clipboard->readText(gpu::notesClipboardMaximumUnits);check(cut&&cut->text==text.substr(0,3),"The cut text is the selected three units");
    check(f.key(app::KeyKind::down,VK_ESCAPE),"Finish the cutting session");f.tick(.2);check(wide(savedNotes(f.root.path).front().text)==(text+text).substr(3),"Cut removes the selection from the saved note");
    check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45})&&f.key(app::KeyKind::down,VK_HOME,control)&&f.key(app::KeyKind::down,'V',control)&&f.key(app::KeyKind::down,VK_ESCAPE),"Paste the cut text back at the start");f.tick(.2);
    check(wide(savedNotes(f.root.path).front().text)==text+text,"The cut text pastes back exactly");
    f.preview->setClipboard(nullptr);check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45})&&f.key(app::KeyKind::down,'V',control)&&f.key(app::KeyKind::down,VK_ESCAPE),"Without a clipboard the keys are consumed and inert");f.tick(.2);
    check(wide(savedNotes(f.root.path).front().text)==text+text&&clipboard->writes==2,"Nothing changed without a clipboard");
    f.release();
}
// Source double-click word and triple-click paragraph selection inside an
// open field, and Windows word keys, through the owner's pointer/key routes.
void wordSelection(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto original=savedNotes(f.root.path).front();const auto text=wide(original.text);const core::Point at{original.x+30,original.y+45};
    check(f.pointer(app::PointerKind::doubleClick,at)&&(f.pointer(app::PointerKind::up,at),true),"A double-click opens the note");
    check(f.pointer(app::PointerKind::doubleClick,at)&&(f.pointer(app::PointerKind::up,at),true)&&f.key(app::KeyKind::character,'Z')&&f.key(app::KeyKind::down,VK_ESCAPE),"A double-click inside the field selects a word, which typing replaces");f.tick(.2);
    const auto edited=wide(savedNotes(f.root.path).front().text);std::size_t a{};while(a<edited.size()&&a<text.size()&&edited[a]==text[a])++a;
    check(a<edited.size()&&edited[a]==u'Z'&&edited.size()<text.size()+1,"Exactly one non-empty range became Z");const auto b=static_cast<std::uint32_t>(text.size()-(edited.size()-a-1));
    const auto word=gpu::notesWordAt(text,static_cast<std::uint32_t>(a));check(word.start==a&&word.end==b&&edited.substr(a+1)==text.substr(b),"The replaced range is the double-clicked word");
    check(f.pointer(app::PointerKind::doubleClick,at)&&(f.pointer(app::PointerKind::up,at),true),"Reopen the note");
    check(f.pointer(app::PointerKind::doubleClick,at)&&(f.pointer(app::PointerKind::up,at),true)&&f.pointer(app::PointerKind::down,at)&&(f.pointer(app::PointerKind::up,at),true)&&f.key(app::KeyKind::character,'Q')&&f.key(app::KeyKind::down,VK_ESCAPE),"A triple-click selects the paragraph, which typing replaces");f.tick(.2);
    const auto paragraph=gpu::notesParagraphAt(edited,static_cast<std::uint32_t>(a));check(wide(savedNotes(f.root.path).front().text)==edited.substr(0,paragraph.start)+u"Q"+edited.substr(paragraph.end),"The paragraph and its line break became Q");
    const tools::NotesKeyModifiers control{true,false,false,false};const auto before=wide(savedNotes(f.root.path).front().text);
    check(f.pointer(app::PointerKind::doubleClick,at)&&(f.pointer(app::PointerKind::up,at),true)&&f.key(app::KeyKind::down,VK_END)&&f.key(app::KeyKind::down,VK_BACK,control)&&f.key(app::KeyKind::character,0x7f)&&f.key(app::KeyKind::down,VK_ESCAPE),"Ctrl+Backspace at the end deletes the last word; its DEL character inserts nothing");f.tick(.2);
    check(wide(savedNotes(f.root.path).front().text)==before.substr(0,gpu::notesPreviousWordStart(before,static_cast<std::uint32_t>(before.size()))),"Exactly the last word was deleted");
    f.release();
}
// Source Command-V of image data with Notes selected and no field: a managed
// "<UUID>.png" copy under Notes/Images and an image note, removed with it.
std::vector<std::uint8_t> bitmapFile(int width,int height){
    BITMAPFILEHEADER file{};BITMAPINFOHEADER info{};info.biSize=sizeof(info);info.biWidth=width;info.biHeight=height;info.biPlanes=1;info.biBitCount=32;info.biCompression=BI_RGB;
    file.bfType=0x4d42;file.bfOffBits=sizeof(file)+sizeof(info);file.bfSize=static_cast<DWORD>(file.bfOffBits+std::size_t(width)*height*4);
    std::vector<std::uint8_t> out(file.bfSize,0x80);std::memcpy(out.data(),&file,sizeof(file));std::memcpy(out.data()+sizeof(file),&info,sizeof(info));return out;
}
void imagePaste(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto original=savedNotes(f.root.path).front();
    auto clipboard=std::make_shared<SyntheticClipboard>();f.preview->setClipboard(clipboard);const tools::NotesKeyModifiers control{true,false,false,false};
    clipboard->files={"C:\\owned-synthetic\\notes.txt"};clipboard->image=bitmapFile(300,150);
    check(f.key(app::KeyKind::down,'V',control),"Ctrl+V skips non-media files and pastes the image data");f.tick(.3);
    auto notes=savedNotes(f.root.path);check(notes.size()==2,"One image note was added");const auto image=*std::find_if(notes.begin(),notes.end(),[&](const data::Note&n){return n.id!=original.id;});
    check(image.kind==data::NoteKind::image&&image.imageName&&!image.media&&image.x==110&&image.y==75&&image.width==210&&image.height==129,"The note is a source managed image at the paste point");
    const auto path=f.root.path/"Notes"/"Images"/std::filesystem::u8path(*image.imageName);check(std::filesystem::exists(path)&&std::filesystem::file_size(path)>8,"Its managed PNG copy is under Notes/Images");
    clipboard->files.clear();clipboard->image=std::vector<std::uint8_t>(64,7);
    check(f.key(app::KeyKind::down,'V',control)&&f.preview->mediaError()&&(*f.preview->mediaError()=="无法将此文件作为图片打开"||*f.preview->mediaError()=="This file could not be opened as an image")&&savedNotes(f.root.path).size()==2,"Unreadable image data shows the source invalid-image text and adds nothing");
    std::size_t files{};for(const auto&e:std::filesystem::directory_iterator(path.parent_path())){(void)e;++files;}check(files==1,"A failed paste leaves no file");
    check(f.key(app::KeyKind::down,VK_DELETE),"Delete asks to remove the selected image note");f.tick(.3);
    check(f.pointer(app::PointerKind::down,confirmationPoint(image,true))&&(f.pointer(app::PointerKind::up,confirmationPoint(image,true)),true),"Confirm the deletion");f.tick(.5);
    check(savedNotes(f.root.path).size()==1&&!std::filesystem::exists(path),"Deleting its last note removes the managed copy");
    clipboard->image.reset();check(!f.key(app::KeyKind::down,'V',control),"Nothing to paste leaves the key unconsumed");
    // Source drop on the Notes canvas at the unprojected drop point.
    const auto at=f.preview->dropPoint({400,300});check(at&&std::abs(at->x-400)<1e-6&&std::abs(at->y-300)<1e-6,"A drop over the Notes canvas maps to its workspace point");
    check(!f.preview->dropMedia(std::vector<std::string>{"C:\\owned-synthetic\\notes.txt"},{400,300},f.time),"Dropped files that are not media are declined");
    check(f.preview->dropImage(bitmapFile(200,100),{400,300},f.time),"Dropped image data becomes a note");f.tick(.3);
    notes=savedNotes(f.root.path);const auto dropped=std::find_if(notes.begin(),notes.end(),[&](const data::Note&n){return n.imageName.has_value();});
    check(notes.size()==2&&dropped!=notes.end()&&dropped->x==400&&dropped->y==300&&dropped->width==210&&dropped->height==129,"The dropped image note sits at the drop point");
    f.preview->select(core::Module::power,f.time);f.tick(1);check(!f.preview->dropPoint({400,300}),"Another module does not take Notes drops");
    f.release();
}
// An idle HUD draws no frame between events: the workspace's stored pose (the
// last frame's) is older than the event, while the event's hover already moved
// the shared design clock. A card's controls synced at that clock and re-posed
// at the stored frame never see time run backwards (the Design scene's
// monotonic owner time). Fixture::pointer is not used: it frames at the event
// time first, so the stored pose is never older there.
void idleCardEvents(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;tools::DesignOverlayOptions o;o.raster.pixelsPerPoint=1;o.window=hwnd;tools::DesignOverlayOwner overlay(raster,o);
    Fixture f(hwnd,renderer,raster,formats);f.preview->setDesignContext(&overlay.context());f.tick(.05);const auto note=savedNotes(f.root.path).front();
    const auto drawn=[&](std::string_view part){return std::any_of(f.composition.draws().begin(),f.composition.draws().end(),[&](const auto&d){return d.sourceID.find(part)!=std::string::npos&&d.opacity>0;});};
    const auto idle=[&](app::PointerKind kind,core::Point p){f.time+=2;return f.preview->pointer({kind,kind==app::PointerKind::move?app::PointerButton::none:app::PointerButton::left,p.x,p.y,0},f.time);};
    const auto press=[&](core::Point p){const bool taken=idle(app::PointerKind::down,p);(void)idle(app::PointerKind::up,p);f.frame();return taken;};
    const core::Point header{note.x+32,note.y+12};
    check(press(header),"An idle press on a card's header selects it");
    check(press(pinPoint(note))&&savedNotes(f.root.path).front().isPinned,"An idle press on the pin button pins the card");
    check(press(pinPoint(note))&&!savedNotes(f.root.path).front().isPinned,"A second idle press unpins it");
    check(press(deletePoint(note)),"An idle press on the delete button asks for confirmation");f.tick(.3);
    check(press(confirmationPoint(note,false))&&savedNotes(f.root.path).size()==1,"An idle press on Cancel keeps the note");f.tick(.3);
    // A key after an idle hover: Escape ends the edit (the card's editing state changes).
    const core::Point body{note.x+30,note.y+45};
    check(f.pointer(app::PointerKind::doubleClick,body)&&f.preview->textCursorAt(body),"Open the note for editing");f.tick(.05);
    (void)idle(app::PointerKind::move,header);f.time+=2;
    check(f.preview->key({app::KeyKind::down,VK_ESCAPE},f.time)&&!f.preview->textCursorAt(body),"Escape after an idle hover finishes the edit");f.frame();
    check(drawn("notes.card."),"The card's controls are still drawn");
    // Media: the import's inspection and its card's decode complete through
    // posted notices, each handled after an idle hover and no frame
    // (acceptMedia/readMedia re-apply the stored pose after a content change).
    TempRoot media;check(std::filesystem::create_directory(media.path),"Create the owned import directory");const auto file=media.path/"idle.bmp";
    {const auto bytes=bitmapFile(64,32);std::ofstream out(file,std::ios::binary);out.write(reinterpret_cast<const char*>(bytes.data()),static_cast<std::streamsize>(bytes.size()));check(bool(out),"Write the owned fixture image");}
    for(MSG stale{};PeekMessageW(&stale,hwnd,tools::NotesPreview::mediaNoticeMessage,tools::NotesPreview::mediaNoticeMessage,PM_REMOVE);){}
    const auto u8=file.u8string();const std::array paths{std::string(reinterpret_cast<const char*>(u8.data()),u8.size())};
    f.time+=.01;check(f.preview->importMedia(paths,{400,300},f.time),"Import the owned image file");f.frame();
    const auto loaded=[&]{for(const auto&e:f.preview->entries())if(e.after.size()==4&&!e.after[0].textureID.empty()&&e.after[0].sourceID.find("media")!=std::string::npos)return true;return false;};
    unsigned notices{};const auto deadline=GetTickCount64()+10000;
    while(!loaded()){check(GetTickCount64()<deadline,"The import and its decode complete");MSG m{};
        if(!PeekMessageW(&m,hwnd,tools::NotesPreview::mediaNoticeMessage,tools::NotesPreview::mediaNoticeMessage,PM_REMOVE)){Sleep(5);f.tick(.05);continue;}
        (void)idle(app::PointerKind::move,{1270,790});f.time+=2;++notices;(void)f.preview->message({m.hwnd,m.message,m.wParam,m.lParam},f.time);f.frame();}
    check(notices>=2&&savedNotes(f.root.path).size()==2,"The inspection and the decode notices both arrived after an idle hover");
    f.release();
}
void preferencesPreview(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto original=savedNotes(f.root.path).front();
    check(f.pointer(app::PointerKind::doubleClick,{original.x+30,original.y+45}),"Preference event begins a real isolated Notes draft");
    check(f.key(app::KeyKind::down,VK_END)&&f.key(app::KeyKind::character,'!'),"Unsaved text changes use the existing projected editor");
    check(savedNotes(f.root.path).front().text==original.text,"A draft is not saved by ordinary key input");
    tools::NotesPreviewPreferences p;p.dark=false;p.reduceMotion=true;p.workspace.palette=endfield::modules::NotesPalette::source(false,{.15,.7,.4,1});p.workspace.editor={{.96,.96,.96,1},p.workspace.palette.accent};p.workspace.compositionColor=p.workspace.palette.primary;p.workspace.strings.textTitle="TEXT · CUSTOM";p.workspace.strings.placeholder="Custom localized placeholder";
    check(f.preview->applyPreferences(p,f.time),"Event-only appearance changes accept caller-localized labels and source colors");f.frame();
    check(!f.draw("projected-editor-glyphs")&&savedNotes(f.root.path).front().text==original.text+"!","Appearance replacement saves the dirty editor without truncating its document");
    const auto before=raster.stats().rasterizations;check(f.preview->applyPreferences(p,f.time)&&raster.stats().rasterizations==before,"Unchanged preferences do not rebuild Notes artwork or save text again");
    raster.setDefaultFontLanguage(gpu::LayerFontLanguage::korean);
    check(f.preview->applyPreferences(p,f.time),"A default-font change is applied even when all note preference values are equal");f.frame();
    bool koreanFont{};for(const auto&e:f.preview->entries())for(const auto&font:e.scene->report().fontSubstitutions)koreanFont|=font.cascadeFamily=="Noto Sans KR";
    check(koreanFont&&raster.stats().rasterizations>before&&savedNotes(f.root.path).front().text==original.text+"!","Existing Notes repaint with Korean glyphs while preserving saved content");
    const auto koreanRaster=raster.stats().rasterizations;check(f.preview->applyPreferences(p,f.time)&&raster.stats().rasterizations==koreanRaster,"Settled Korean preferences add no repeated raster work");
    f.preview->select(core::Module::power,f.time);f.frame();check(!f.preview->modulePresentation().transitioning&&f.preview->selected()==core::Module::power,"Reduced-motion module selection settles synchronously on the caller clock");f.release();
}
void formattingPreview(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;tools::DesignOverlayOptions o;o.raster.pixelsPerPoint=1;o.window=hwnd;tools::DesignOverlayOwner overlay(raster,o);
    Fixture f(hwnd,renderer,raster,formats);f.preview->setDesignContext(&overlay.context());
    auto note=savedNotes(f.root.path).front();
    check(f.pointer(app::PointerKind::doubleClick,{note.x+30,note.y+45}),"Combined owner enters rich Notes editing");
    // The redesign's Aa button (29, h - 25, 20 x 20) opens the font menu under the card.
    const core::Point fontButton{note.x+39,note.y+note.height-15};
    check(f.pointer(app::PointerKind::down,fontButton),"Font toolbar press stays inside Notes owner");
    f.pointer(app::PointerKind::up,fontButton);f.tick(.3);
    check(f.preview->selected()==core::Module::notes&&f.draw("projected-editor-glyphs"),"Opening font chooser keeps current module and editor");
    // Rows counted from the checked family (scrolled to the fourth row, so it and the next show).
    const auto row=[&](std::size_t n)->std::optional<core::Point>{std::vector<gpu::NotesAutomationElement> peers;f.preview->automationElements(peers);std::optional<std::size_t> k;
        for(const auto&e:peers){if(!e.id.starts_with("notes.desk:")||e.role==gpu::NotesAutomationRole::slider)continue;if(!k&&e.selected)k=0;else if(k)++*k;
            if(k&&*k==n)return core::Point{e.rect.x+e.rect.width/2,e.rect.y+e.rect.height/2};}return std::nullopt;};
    check(std::any_of(f.composition.draws().begin(),f.composition.draws().end(),[](const auto&d){return d.sourceID.find("notes.desk.")!=std::string::npos;}),"The font menu is drawn on the notes plane");
    const auto first=row(0);check(first.has_value(),"The open font menu lists its rows");
    check(f.preview->covers(*first),"The open font menu shields the underlying HUD");
    for(unsigned n=0;n<24;++n){f.time+=.01;check(f.preview->wheel({first->x,first->y,n<16?-1.:1.,false,0,3},f.time),"The font menu consumes every scrolling step");f.frame();
        check(f.preview->selected()==core::Module::notes&&f.draw("projected-editor-glyphs"),"Font scrolling never dismisses editor or module");}
    check(f.key(app::KeyKind::down,VK_ESCAPE),"First Escape closes formatting menu rather than HUD");f.tick(.3);
    check(f.draw("projected-editor-glyphs"),"Menu dismissal preserves text editing");
    check(f.pointer(app::PointerKind::down,fontButton)&&(f.pointer(app::PointerKind::up,fontButton),true),"The font menu opens again");f.tick(.3);
    const auto pick=row(1);check(pick.has_value()&&f.pointer(app::PointerKind::down,*pick)&&(f.pointer(app::PointerKind::up,*pick),true),"A family pick applies and closes the menu");f.tick(.3);
    check(!row(0)&&f.draw("projected-editor-glyphs"),"The pick closed the menu and kept the editor");
    check(f.key(app::KeyKind::down,VK_ESCAPE),"Escape completes editing rather than HUD");f.tick(.2);
    check(!f.draw("projected-editor-glyphs"),"Finishing edits retires editor only");
    check(savedNotes(f.root.path).front().text==note.text,"Selecting font does not alter note text");
    f.release();
}
} // namespace

// The relink ledger beside an existing data root (production
// persistent mode): loading the owner reconciles it with the stored notes.
void relinkLedger(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    namespace mig=ehud::migration;TempRoot root;std::filesystem::create_directories(root.path/"Migration");
    data::Note relinked;relinked.id="0000000C-0000-4000-8000-000000000001";relinked.kind=data::NoteKind::image;relinked.x=180;relinked.y=245;relinked.width=240;relinked.height=145;
    relinked.media=data::makeWindowsMediaReference("C:\\Synthetic\\photo.png","photo.png",4,3); // relinked; the ledger write was lost
    data::Note text;text.id="0000000C-0000-4000-8000-000000000003";text.text="Text";text.x=500;text.y=245;text.width=200;text.height=120;
    const data::Json mac=data::Json::Object{{"version",1},{"kind","image"},{"bookmark","Ym9va21hcms="},{"isSecurityScoped",true},{"lastKnownPath","/Users/someone/photo.heic"},{"displayName","photo.heic"},{"pixelWidth",4},{"pixelHeight",3},{"frameCount",1}};
    const auto item=[&](std::string record){mig::MacRelinkItem i;i.id=data::makeUUID();i.store=std::string(mig::relinkNotesMedia);i.recordID=std::move(record);i.displayName="photo.heic";i.lastKnownPath="/Users/someone/photo.heic";i.kind="image";i.macReference=mac;return i;};
    data::detail::replaceFile(root.path/"Migration"/"relink.json",std::nullopt,mig::MacRelinkLedger::encode({item(relinked.id),item("0000000C-0000-4000-8000-000000000002"),item(text.id)}),mig::MacRelinkLedger::maximumBytes);
    gpu::LayerRasterizer raster;const std::array initial{relinked,text};
    {tools::NotesPreview preview(hwnd,raster,root.path,false,formats,initial,{},true);
     const auto rows=mig::MacRelinkLedger(root.path).items();
     check(rows.size()==3&&rows[0].state==mig::RelinkState::resolved&&rows[0].windowsPath==std::optional<std::string>("C:\\Synthetic\\photo.png"),"Loading the owner resolves a relinked note whose ledger write was lost");
     check(rows[1].state==mig::RelinkState::dismissed&&rows[2].state==mig::RelinkState::dismissed,"A deleted note's row and a note without media are dismissed");
     if(renderer.stats().initialized)preview.release(renderer);}
    check(savedNotes(root.path).size()==2,"Reconciling the ledger never changes the stored notes");
    // Once the host hands over the shared UtilityExecutor, a deletion's ledger
    // write runs on it (after the record write), not on the owner thread.
    {app::UtilityExecutor executor([]{});gpu::LayerRasterizer shared;const std::array one{text};Fixture f(hwnd,renderer,shared,formats,one);
     std::filesystem::create_directories(f.root.path/"Migration");
     data::detail::replaceFile(f.root.path/"Migration"/"relink.json",std::nullopt,mig::MacRelinkLedger::encode({item(text.id)}),mig::MacRelinkLedger::maximumBytes);
     f.preview->setUtilityExecutor(&executor);const auto accepted=executor.stats().accepted;
     check(f.preview->perform("note:"+text.id+":delete",f.time),"The delete peer asks for confirmation");f.tick(.05);
     check(f.preview->perform("note:"+text.id+":confirmDelete",f.time),"Confirming deletes the note");for(unsigned n=0;n<8&&!savedNotes(f.root.path).empty();++n)f.tick(.25);
     check(savedNotes(f.root.path).empty()&&f.preview->relinkLedgerJobs()==1&&executor.stats().accepted==accepted+1,"The deletion's ledger write is queued on the shared executor");
     executor.waitIdle();executor.drain();const auto rows=mig::MacRelinkLedger(f.root.path).items();
     check(rows.size()==1&&rows[0].state==mig::RelinkState::dismissed,"The queued write dismisses the deleted note's row");
     f.release();}
}
// The open field's HUDProjectedTextEditor chrome (LIB-87 / LIB-91): the caret
// blinks 1, 1, 0, 0, 1 over 1.06 s only in a focused field (solid after every
// move, frames only during its two 80 ms ramps, one wake per ramp, solid and
// wake-free under Reduce Motion), also in the paragraph-chunked long editor;
// the scroll indicator shows while the text scrolls and hides 1 s later.
void editorChrome(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto note=savedNotes(f.root.path).front();const core::Point body{note.x+30,note.y+45};
    const auto opacity=[&](std::string_view id){const auto*d=f.draw(id);return d?double(d->opacity):-1.;};
    const auto at=[&](double t){f.time=t;if(const auto wake=f.preview->nextWakeTime();wake&&*wake<=t)(void)f.preview->deadline(t);f.frame();};
    const auto blinkAt=[](double origin,double fraction){return origin+fraction*1.06;};
    check(f.pointer(app::PointerKind::doubleClick,body),"Open the sample note");const double shown=f.time;
    check(opacity("projected-editor-caret")==1&&!f.preview->requiresFrames(f.time),"The caret appears solid; a still caret asks for no frames");
    auto wake=f.preview->nextWakeTime();check(wake&&std::abs(*wake-blinkAt(shown,.5))<1e-9,"The idle caret sleeps until its first fade (.5 of 1.06 s)");
    check(opacity("/editor-scroll-indicator-quad/thumb")<=0,"Opening at the top shows no scroll indicator");
    at(blinkAt(shown,.54));const auto fading=opacity("projected-editor-caret");
    check(std::abs(fading-.5)<.02&&f.preview->requiresFrames(f.time),"Halfway through the 80 ms fade the caret is half visible and asks for frames");
    at(blinkAt(shown,.7));check(opacity("projected-editor-caret")==0&&!f.preview->requiresFrames(f.time),"Between the fades the caret is hidden without frames");
    wake=f.preview->nextWakeTime();check(wake&&std::abs(*wake-blinkAt(shown,.92))<1e-9,"The next wake is the fade back in (.92)");
    at(blinkAt(shown,.96));check(std::abs(opacity("projected-editor-caret")-.5)<.02,"The caret fades back in");
    // A scroll shows the indicator (fade in .15 s), then it hides 1 s after the last scroll (fade out .30 s).
    f.time+=.01;check(f.preview->wheel({body.x,body.y,-1,false,0,3},f.time),"The wheel scrolls the open field");f.frame();const double scrolled=f.time;
    at(scrolled+.2);check(opacity("/editor-scroll-indicator-quad/thumb")==1,"Scrolling shows the indicator");
    at(scrolled+.9);check(opacity("/editor-scroll-indicator-quad/thumb")==1,"It lingers for a second");
    wake=f.preview->nextWakeTime();check(wake&&*wake<=scrolled+1+1e-9,"The hide is a wake, not a frame loop");
    at(scrolled+1);at(scrolled+1.15);const auto hiding=opacity("/editor-scroll-indicator-quad/thumb");check(hiding>0&&hiding<1&&f.preview->requiresFrames(f.time),"Then it fades out with frames");
    at(scrolled+1.4);check(opacity("/editor-scroll-indicator-quad/thumb")==0,"And stays hidden");
    // A HUD concealed without a frame (a lock, the display off) with the
    // field focused: the host's deadline loop, no frame between its wakes.
    // The blink's due change is handed to the host once and waits for the
    // next frame (no wake stays due); that frame hands the next change.
    {wake=f.preview->nextWakeTime();check(wake.has_value(),"The focused caret has a blink wake");
     f.time=std::max(f.time,*wake);(void)f.preview->deadline(f.time);wake=f.preview->nextWakeTime();
     check(!wake||*wake>f.time,"Without a frame the caret's due blink wake is handed to the host once");
     f.frame();wake=f.preview->nextWakeTime();check(wake&&*wake>f.time,"The next frame hands the blink's next change");}
    // A move (typing) makes the caret solid again and restarts the cycle.
    f.tick(.3);check(f.key(app::KeyKind::character,'Q'),"Type into the field");const double typed=f.time;
    check(opacity("projected-editor-caret")==1,"A caret move is solid at once (typing at the end also scrolls: the indicator fades in)");
    wake=f.preview->nextWakeTime();check(wake&&*wake<=blinkAt(typed,.5)+1e-9,"The blink restarts from the move");
    // The HUD in the background: no caret, no blink, no frames.
    at(blinkAt(typed,.54));f.preview->update(f.workspace*f.design,f.settings,1,f.time,false);f.preview->upload(renderer);f.composition.present(renderer);
    check(opacity("projected-editor-caret")==0&&!f.preview->requiresFrames(f.time),"An unfocused HUD hides the caret and stops the blink");
    wake=f.preview->nextWakeTime();check(!wake||std::abs(*wake-blinkAt(typed,.58))>1e-6,"An unfocused HUD keeps no blink wake");
    f.frame();check(opacity("projected-editor-caret")==1,"The caret is solid again when the HUD comes back");
    // Reduce Motion: solid, no frames, no wakes.
    tools::NotesPreviewPreferences p;p.reduceMotion=true;p.workspace.palette=endfield::modules::NotesPalette::source(true,{1,.83,.12,1});p.workspace.editor={{29./255,29./255,29./255,1},p.workspace.palette.accent};p.workspace.compositionColor=p.workspace.palette.primary;
    check(f.preview->applyPreferences(p,f.time),"Reduce Motion is applied");f.frame();
    check(f.pointer(app::PointerKind::doubleClick,body),"Reopen under Reduce Motion");const double reduced=f.time;
    at(blinkAt(reduced,.54));wake=f.preview->nextWakeTime();
    check(opacity("projected-editor-caret")==1&&!f.preview->requiresFrames(f.time)&&(!wake||*wake>=reduced+1-1e-9),"Reduce Motion keeps the caret solid without frames or blink wakes (only the indicator's hide)");
    f.release();
    // The paragraph-chunked long editor (past 4,096 units) blinks too.
    data::Note longNote;longNote.x=180;longNote.y=245;longNote.width=240;longNote.height=145;
    for(int line=0;line<120;++line)longNote.text+="Line "+std::to_string(line)+" of a long synthetic note for the chunked editor\n";
    check(longNote.text.size()>4096,"The long fixture passes the chunking bound");
    gpu::LayerRasterizer longRaster;Fixture g(hwnd,renderer,longRaster,formats,std::span<const data::Note>(&longNote,1));
    check(g.pointer(app::PointerKind::doubleClick,{longNote.x+30,longNote.y+45})&&g.draw("notes-long-editor-caret"),"The long note opens in the chunked editor");const double longShown=g.time;
    const auto longCaret=[&]{const auto*d=g.draw("notes-long-editor-caret");return d?double(d->opacity):-1.;};
    const auto rasters=longRaster.stats().rasterizations;
    g.time=blinkAt(longShown,.54);if(const auto w=g.preview->nextWakeTime();w&&*w<=g.time)(void)g.preview->deadline(g.time);g.frame();
    check(std::abs(longCaret()-.5)<.02,"The long editor's caret fades (ProjectedEditorPose::caretOpacity)");
    g.time=blinkAt(longShown,.7);g.frame();check(longCaret()==0&&longRaster.stats().rasterizations==rasters,"Its blink is numeric: no raster");
    g.release();
}
// HUDProjectedTextView.rightMouseDown / menu(for:) (LIB-90) on the open
// field, through an injected menu (no real menu ever opens): the caret moves
// only for a click outside the selection, the menu offers Cut / Copy / Paste
// / Select All by state and runs them through the field's clipboard paths; a
// right press outside the field stays the canvas's.
void editMenu(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto note=savedNotes(f.root.path).front();const auto text=wide(note.text);const core::Point body{note.x+30,note.y+45};
    auto clipboard=std::make_shared<SyntheticClipboard>();f.preview->setClipboard(clipboard);const tools::NotesKeyModifiers control{true,false,false,false},shift{false,true,false,false};
    struct Shown{core::Point at;bool cut,copy,paste;};std::vector<Shown> shown;std::optional<endfield::modules::design::EditCommand> answer;
    f.preview->setEditMenu([&](core::Point at,bool cut,bool copy,bool paste){shown.push_back({at,cut,copy,paste});return answer;});
    const auto right=[&](core::Point p){const bool handled=f.pointer(app::PointerKind::down,p,app::PointerButton::right);f.pointer(app::PointerKind::up,p,app::PointerButton::right);return handled;};
    check(!right(body)&&shown.empty(),"Without an open field a right press is the canvas's (no menu)");
    check(f.pointer(app::PointerKind::doubleClick,body)&&f.key(app::KeyKind::down,VK_HOME,control),"Open the note at its start");
    for(int n=0;n<3;++n)f.key(app::KeyKind::down,VK_RIGHT,shift);
    answer=endfield::modules::design::EditCommand::copy;const auto inside=f.caretPoint(1);
    check(right(inside)&&shown.size()==1&&shown[0].cut&&shown[0].copy&&!shown[0].paste&&coordinatesNear(shown[0].at.x,inside.x)&&coordinatesNear(shown[0].at.y,inside.y),
        "A right press in the selection opens the menu at the pointer: Cut and Copy offered, nothing to paste");
    auto copied=clipboard->readText(gpu::notesClipboardMaximumUnits);check(copied&&copied->text==text.substr(0,3),"Copy takes the selection, which the press kept");
    answer=endfield::modules::design::EditCommand::paste;
    check(right(f.caretPoint(6))&&shown.size()==2&&!shown[1].cut&&!shown[1].copy&&shown[1].paste,"A press outside the selection moves the caret there first: only Paste is offered");
    answer=std::nullopt;check(!right({note.x+30,note.y+12})&&shown.size()==2,"A right press on the card header is not the field's (a text card has no eraser)");
    check(f.key(app::KeyKind::down,VK_ESCAPE),"Finish");f.tick(.2);
    check(wide(savedNotes(f.root.path).front().text)==text.substr(0,6)+text.substr(0,3)+text.substr(6),"Paste inserted the copy at the clicked caret");
    check(f.pointer(app::PointerKind::doubleClick,body),"Reopen");answer=endfield::modules::design::EditCommand::selectAll;
    check(right(body)&&shown.size()==3,"Select All from the menu");
    answer=endfield::modules::design::EditCommand::copy;check(right(f.caretPoint(2))&&shown.size()==4&&shown[3].copy,"A press inside the full selection keeps it");
    copied=clipboard->readText(gpu::notesClipboardMaximumUnits);check(copied&&copied->text==text.substr(0,6)+text.substr(0,3)+text.substr(6),"Copy took the whole note");
    answer=endfield::modules::design::EditCommand::cut;check(right(f.caretPoint(2))&&f.key(app::KeyKind::character,'Z'),"Cut, then type");
    check(f.key(app::KeyKind::down,VK_ESCAPE),"Finish");f.tick(.2);check(savedNotes(f.root.path).front().text=="Z","Cut removed the selection");
    f.release();
}
// LIB-85 (HUDDesignTextField.textDidEndEditing): a press that moves the first
// responder commits an editing design field: a press Notes takes, and one no
// module owner takes (the overlay owner observes it last in the pointer
// chain, never consuming it). A press inside the field's own owner is the
// canvas's (Canvas::pointerDown).
struct FocusHost final:endfield::modules::design::TextEditorHost{
    unsigned ends{};std::string typed;
    bool begin(const endfield::modules::design::TextEditRequest&)override{return true;}
    void end(endfield::modules::design::TextField&)override{++ends;}
    std::string text(const endfield::modules::design::TextField&)const override{return typed;}
    std::optional<std::pair<std::uint32_t,std::uint32_t>>selection(const endfield::modules::design::TextField&)const override{return std::nullopt;}
    bool hasMarkedText(const endfield::modules::design::TextField&)const override{return false;}
    void setText(endfield::modules::design::TextField&,std::string_view)override{}
    void reproject(endfield::modules::design::TextField&,endfield::modules::design::Rect)override{}
};
struct FieldCanvas final:endfield::modules::design::Canvas{
    using Canvas::Canvas;endfield::modules::design::TextField*field{};std::vector<std::string>commits;
    void buildPage(endfield::modules::design::Page&page)override{
        auto&f=page.make<endfield::modules::design::TextField>("name","Name","Endmin","Name",endfield::modules::design::Size{260,34});
        page.layer().add(f.layer());page.add(f);registerField(f);f.onCommit=[this](const std::string&t){commits.push_back(t);};field=&f;}
};
void designFocus(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;tools::DesignOverlayOptions o;o.raster.pixelsPerPoint=1;o.window=hwnd;tools::DesignOverlayOwner overlay(raster,o);
    Fixture f(hwnd,renderer,raster,formats);f.preview->setDesignContext(&overlay.context());const auto note=savedNotes(f.root.path).front();
    FocusHost host;overlay.context().setEditorHost(&host);FieldCanvas canvas(core::Module::system,overlay.context());canvas.show(f.time);canvas.setActive(true,f.time);
    host.typed="Endministrator";canvas.field->beginEditing();check(canvas.field->editing(),"The design field edits on the fake host");
    check(!f.pointer(app::PointerKind::down,{1270,790})&&canvas.field->editing(),"A press Notes does not take moves nothing here");
    check(f.pointer(app::PointerKind::down,{note.x+32,note.y+12})&&!canvas.field->editing()&&host.ends==1&&canvas.commits==std::vector<std::string>{"Endministrator"},
        "A press Notes takes (a card) commits the editing design field");
    f.pointer(app::PointerKind::up,{note.x+32,note.y+12});
    const auto routing=overlay.routing();check(routing.pointer==tools::DesignOverlayOwner::shellPressPriority&&routing.pointer>99,"The overlay owner sits last in the pointer chain");
    host.typed="Second";canvas.field->beginEditing();
    check(!overlay.pointer({app::PointerKind::move,app::PointerButton::none,10,10,0},f.time)&&!overlay.pointer({app::PointerKind::down,app::PointerButton::right,10,10,0},f.time)&&canvas.field->editing(),
        "Moves and right presses commit nothing");
    check(!overlay.pointer({app::PointerKind::down,app::PointerButton::left,10,10,0},f.time)&&!canvas.field->editing()&&canvas.commits.back()=="Second",
        "A left press no module owner took commits the field and stays unconsumed (the shell takes it)");
    host.typed="Third";canvas.field->beginEditing();overlay.context().editorFocusMoved(&canvas);
    check(canvas.field->editing(),"The canvas that got the press keeps its own field to Canvas::pointerDown");
    canvas.field->endEditing(true);check(canvas.commits.back()=="Third"&&host.ends==3,"The field ends normally");
    overlay.context().setEditorHost(nullptr);f.release();
}
// HUDNotesInteraction.textDidEndEditing (:287-300): a press on the centre
// (no note, no pop-up) makes SystemHUDView first responder, so the open
// desktop field saves and closes; the press itself stays the centre's
// (Notes routes first and does not consume it). A format button keeps the
// field (mouseDownInWorkspace opens its pop-up instead).
void centrePressFinishes(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    gpu::LayerRasterizer raster;Fixture f(hwnd,renderer,raster,formats);const auto note=savedNotes(f.root.path).front();const core::Point body{note.x+30,note.y+45};
    check(f.pointer(app::PointerKind::doubleClick,body)&&f.key(app::KeyKind::down,VK_END)&&f.key(app::KeyKind::character,'!')&&f.preview->textCursorAt(body),"Open the note and type");
    check(!f.pointer(app::PointerKind::down,{1270,790})&&!f.preview->textCursorAt(body),"A press on no note closes the field and stays unconsumed for the centre");
    f.pointer(app::PointerKind::up,{1270,790});f.tick(.2);
    check(savedNotes(f.root.path).front().text==note.text+"!","The closed field saved its text");
    f.release();
}
// The HUD's close and the notes' own motion (N-1, C15 to C18): the close's
// start settles the mutation pulse only, so a card at rest stays at rest;
// the deletion and section tracks keep playing and finish on their own
// clocks inside the close, the fading card drawn (closeCentre); the hidden HUD
// settles every track, the deleted card included, and nothing is left asking
// for frames (concealCentre). The next open shows the module again.
void closeMotion(HWND hwnd,gpu::Renderer&renderer,const std::filesystem::path&formats){
    // Three explicit notes (the sample workspace holds one): the first is
    // pinned, so it stays on the desktop when Notes is left; the second is
    // deleted; the third leaves and comes back with the section.
    data::Note first=data::Note::textNote("First"),second=data::Note::textNote("Second"),third=data::Note::textNote("Third");
    first.x=180;first.y=245;second.x=520;second.y=245;second.zIndex=1;third.x=860;third.y=245;third.zIndex=2;
    for(auto*n:{&first,&second,&third}){n->width=240;n->height=145;}
    gpu::LayerRasterizer raster;const std::array initial{first,second,third};Fixture f(hwnd,renderer,raster,formats,initial);const auto notes=savedNotes(f.root.path);
    check(notes.size()==3,"The workspace holds the three notes");
    const auto total=[&]{const auto m=f.preview->motionTracks();return m.sectionIn+m.sectionOut+m.create+m.remove+m.mutation;};
    f.tick(1);
    const auto world=[&](const data::Note&n){const auto*d=f.draw(cardID(n));check(d!=nullptr,"The card is drawn");return d->world;};
    const auto cardScene=[&](const data::Note&n)->const gpu::LayerScene*{for(const auto&e:f.preview->entries())for(const auto&d:e.scene->draws())if(d.sourceID.ends_with(cardID(n)))return e.scene;return nullptr;};
    const auto rest=world(notes[0]);
    // N-1: a mutation at t, the close at t+.1: no mutation track left, the card at rest.
    check(f.preview->perform("note:"+notes[0].id+":pin",f.time),"Pin the first note");f.frame();
    check(f.preview->motionTracks().mutation==1,"The pin pulses its card");
    f.tick(.1);
    check(!(world(notes[0])==rest),"Mid-pulse the card is lifted");
    f.preview->closeCentre(f.time);f.frame();
    check(f.preview->motionTracks().mutation==0&&world(notes[0])==rest,"The close's start settles the mutation pulse and puts the card at rest (N-1)");
    f.tick(.1);(void)f.preview->concealCentre(f.time);f.frame();
    check(total()==0,"The hidden HUD keeps no notes track");
    f.preview->revealCentre();f.tick(.5);
    check(f.preview->selected()==core::Module::notes&&!f.preview->modulePresentation().transitioning,"The next open shows Notes again");
    // C15 to C18: a deletion and a section switch caught by the close.
    check(f.preview->perform("note:"+notes[1].id+":delete",f.time),"Ask to delete the second note");f.tick(.05);
    check(f.preview->perform("note:"+notes[1].id+":confirmDelete",f.time),"Confirm the deletion");f.frame();
    check(f.preview->motionTracks().remove==1,"The deleted card leaves on its track");
    const auto*removed=cardScene(notes[1]);check(removed!=nullptr,"The deleted card's scene is retained");const auto removedResources=removed->resourceRevision();
    f.preview->select(core::Module::map,f.time);f.tick(.02);
    const auto out=f.preview->motionTracks().sectionOut;
    check(out>=1,"Switching away, the cards leave on their section track");
    f.tick(.02);
    f.preview->closeCentre(f.time);
    // The forward switch the close caught keeps the notes leaving: no section comes back in.
    {const auto m=f.preview->motionTracks();check(m.remove==1&&m.sectionOut==out&&m.sectionIn==0&&m.mutation==0,"The close's start keeps the deletion and section tracks playing (C15, C17)");}
    f.frame();check(f.draw(cardID(notes[1]))!=nullptr&&cardScene(notes[1])==removed&&removed->resourceRevision()==removedResources,"The deleted card keeps its retained artwork while it fades through the close's start (C16)");
    f.tick(.02);
    check(f.preview->concealCentre(f.time),"The hidden HUD settles what the close left playing");
    check(total()==0&&!f.preview->requiresFrames(f.time),"Once hidden no notes track is left and nothing asks for frames (C18)");
    f.frame();
    check(!f.draw(cardID(notes[1])),"The deleted card is released");
    f.preview->revealCentre();f.tick(.5);
    // Reversed (the Map to Notes, away and back while Notes still leaves),
    // caught by the close: the settled change brings the notes back in.
    f.preview->select(core::Module::notes,f.time);f.tick(.5);
    f.preview->select(core::Module::map,f.time);f.tick(.02);
    f.preview->select(core::Module::notes,f.time);f.tick(.01);
    f.preview->closeCentre(f.time);
    check(f.preview->selected()==core::Module::notes&&f.preview->motionTracks().sectionIn>=1,"A reversed switch the close caught shows the notes again");
    f.tick(.4);(void)f.preview->concealCentre(f.time);f.preview->revealCentre();f.tick(.5);
    // C15: tracks the close keeps finish on their own clocks inside it, before
    // the hidden HUD: the deletion fade at .20, the section leave at .30.
    // Unpinned, the first note is the card that leaves with the section.
    check(f.preview->perform("note:"+notes[0].id+":pin",f.time),"Unpin the first note");f.tick(.5);
    check(f.preview->perform("note:"+notes[2].id+":delete",f.time),"Ask to delete the third note");f.tick(.05);
    check(f.preview->perform("note:"+notes[2].id+":confirmDelete",f.time),"Confirm the third note's deletion");f.frame();
    const double deleted=f.time;
    // C16: the fading card keeps its retained artwork (NotesWorkspace.swift:784, the
    // close's cancelInteraction skips cards still leaving): no re-render, only its opacity falls.
    const auto*fading=cardScene(notes[2]);check(fading!=nullptr,"The deleted card's scene is retained");
    const auto fadingContent=fading->contentRevision(),fadingResources=fading->resourceRevision();
    f.preview->select(core::Module::map,f.time);const double left=f.time;f.tick(.1);
    f.preview->closeCentre(f.time);f.frame();
    const auto rasters=raster.stats().rasterizations;
    const auto*atClose=f.draw(cardID(notes[2]));check(atClose!=nullptr,"At the close's start the fading card is drawn");const float closeOpacity=atClose->opacity;
    f.time=deleted+.18;f.frame();
    {const auto m=f.preview->motionTracks();check(m.remove==1,"Inside the close the deletion fade still plays");check(m.sectionOut>=1,"Inside the close the section leave still plays");
        const auto*late=f.draw(cardID(notes[2]));check(late!=nullptr&&late->opacity>0&&late->opacity<1&&late->opacity<closeOpacity,"Inside the close the fading card is drawn, fainter than at the close's start (C15)");
        check(cardScene(notes[2])==fading&&fading->contentRevision()==fadingContent&&fading->resourceRevision()==fadingResources&&raster.stats().rasterizations==rasters,
            "The fading card is drawn from its retained artwork, never re-rendered (C16)");}
    f.time=deleted+.22;f.frame();
    check(f.preview->motionTracks().remove==0&&!f.draw(cardID(notes[2])),"The deletion fade ends at .20 inside the close and releases its card (C15)");
    f.time=left+.28;f.frame();check(f.preview->motionTracks().sectionOut>=1,"The section leave is still playing at .28");
    f.time=left+.32;f.frame();check(f.preview->motionTracks().sectionOut==0,"The section leave ends at .30 inside the close (C15)");
    (void)f.preview->concealCentre(f.time);f.preview->revealCentre();f.tick(.5);
    f.release();
}
int wmain(int argc, wchar_t** argv) {
    try {
        check(argc == 3, "Pass HUD shader and the Notes format resources (resources/notes-format)");
        Apartment apartment;
        Window window;
        const auto formats = std::filesystem::absolute(argv[2]);
        gpu::Renderer renderer;
        renderer.initialize(window.hwnd, 1280, 800,
            {gpu::Driver::warpForTests, argv[1], gpu::RenderTarget::offscreenForTests});
        postedEditorFrames(window.hwnd, renderer, formats);
        reentrantClock(window.hwnd, renderer, formats);
        scrollPreview(window.hwnd, renderer, formats);
        run(window.hwnd, renderer, formats);
        editingRecovery(window.hwnd,renderer,formats);
        preferencesPreview(window.hwnd,renderer,formats);
        deletionKeys(window.hwnd,renderer,formats);
        saveFailureStatus(window.hwnd,renderer,formats);
        clipboardKeys(window.hwnd,renderer,formats);
        wordSelection(window.hwnd,renderer,formats);
        imagePaste(window.hwnd,renderer,formats);
        idleCardEvents(window.hwnd,renderer,formats);
        relinkLedger(window.hwnd,renderer,formats);
        formattingPreview(window.hwnd,renderer,formats);
        desktopControls(window.hwnd,renderer,formats);
        editorChrome(window.hwnd,renderer,formats);
        editMenu(window.hwnd,renderer,formats);
        designFocus(window.hwnd,renderer,formats);
        centrePressFinishes(window.hwnd,renderer,formats);
        closeMotion(window.hwnd,renderer,formats);
        renderer.reset();
        std::cout << "Native Notes preview integration: " << checks << " checks passed\n";
        return 0;
    } catch (const std::exception& e) {
        counting = false;
        std::cerr << "Native Notes preview integration failed after " << checks << " checks: " << e.what() << '\n';
        return 1;
    }
}
#endif
