// Contracts of the redesigned Now Playing canvas (modules/now_playing_canvas.*):
// the rules of Sources/NowPlayingCanvas.swift (each check cites the Swift
// line it ports; the verification steps are Batch34HUDVerification's) over a
// scripted controller, and, when the Mac oracle is given
// (tests/fixtures/play-canvases-source.json from tools/play_canvases_reference.sh),
// every recorded Now Playing scene node by node with the Mac's own text
// widths, its controls and accessibility items. Synthetic state only: no
// media session, network, audio route or decoder.
#include "core/motion.hpp"
#include "modules/now_playing_canvas.hpp"
#include "tests/hud_design_oracle.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <functional>
#include <iostream>
#include <stdexcept>

namespace d = endfield::modules::design;
namespace m = endfield::modules;
using endfield::core::Language;
using namespace endfield::tests::design_oracle;
using C = m::NowPlayingCanvas;
namespace endfield::native { struct NotesImageFrame { unsigned width{}, height{}; }; }
namespace {
unsigned checks{};
void check(bool v, const std::string& what) { ++checks; if (!v) throw std::runtime_error(what); }
d::KeyInput keyOf(std::uint32_t vk, bool shift = false) { d::KeyInput k; k.virtualKey = vk; k.shift = shift; return k; }
d::Control* control(d::Canvas& canvas, std::string_view id) {
    for (d::Control* c : canvas.page().controls()) if (c->id() == id) return c;
    return nullptr;
}
std::optional<d::AccessibilityItem> item(const d::Canvas& canvas, std::string_view id) {
    std::vector<d::AccessibilityItem> items; canvas.accessibilityItems(items);
    for (auto& i : items) if (i.id == id) return i;
    return std::nullopt;
}
const d::Layer* find(const d::Layer& layer, std::string_view id) {
    if (layer.id().ends_with(id)) return &layer;
    for (const auto* child : layer.children()) if (const auto* f = find(*child, id)) return f;
    return nullptr;
}
std::string textOf(const d::Layer& root, std::string_view id) {
    const auto* l = find(root, id);
    return l && l->text() ? l->text()->text() : std::string("<none>");
}
d::Point centre(const d::Control& c, const d::Layer& root) { const auto r = c.rect(root); return {r.x + r.width / 2, r.y + r.height / 2}; }

struct World {
    d::TextMeasurer& measurer;
    d::Context context;
    double now{1000};
    explicit World(d::TextMeasurer& m) : measurer(m), context(m, d::asciiUppercase) { context.update(d::geometry::baseUnit, 2 / d::geometry::baseUnit, now); }
    void appearance(Language language, bool light = false, bool reduce = true) {
        d::Context::Appearance a; a.language = language; a.light = light; a.reduceMotion = reduce;
        context.apply(a, now);
    }
};
// The controller: the published snapshot and the commands the canvas sends.
struct Controller {
    m::NowPlayingViewInput input;
    m::NowPlayingCoverArt cover;
    std::vector<m::NowPlayingIntent> sent;
    std::vector<bool> presented;
    std::vector<m::NowPlayingCoverSlot> slots;
    std::vector<unsigned> pixels;   // the decode sizes named
    std::vector<bool> fillRequests;  // Fill cover presses (onFillsCoverChange)
    m::NowPlayingCanvasServices services() {
        m::NowPlayingCanvasServices s;
        s.input = [this]() -> const m::NowPlayingViewInput& { return input; };
        s.artwork = [this] { return cover; };
        s.setPresented = [this](bool v) { presented.push_back(v); };
        s.perform = [this](const m::NowPlayingIntent& i) { sent.push_back(i); return true; };
        s.setArtworkPixels = [this](m::NowPlayingCoverSlot p) { slots.push_back(p); pixels.push_back(p.decode); };
        s.requestFillsCover = [this](bool fills) { fillRequests.push_back(fills); };
        return s;
    }
    static m::NowPlayingViewInput playing(double now, double position = 42, bool isPlaying = true) {
        m::NowPlayingViewInput i;
        i.session = 1;
        m::NowPlayingTrack t; t.title = "Signal Fire"; t.artist = "Endfield Ensemble"; t.album = "Talos II"; t.duration = 214; t.position = position;
        t.isPlaying = isPlaying; t.sampledAt = now;
        i.track = t;
        i.capabilities = {true, true, true, true, true, true, true, false, false};
        i.application = "AppleInc.AppleMusicWin_nzyj5cx40ttqa!App";
        i.lyrics = std::make_shared<const m::NowPlayingLyrics>(*m::NowPlayingLyrics::parse(
            "[00:00.50]Signal Fire\n[00:12]Embers over the plain\n[00:30]Lanterns on the ridge\n[00:41]We carry the light\n[00:48]Through the long night\n[01:05]Signal fire"));
        i.volumeAvailable = true; i.volume = .7; i.volumeRoute = "100:1";
        return i;
    }
};

void layout() {
    // NowPlayingCanvas.Layout (Mac af4924dc): the 420 px cover keeps every
    // corner inside the shell's ring, above the lyrics, which share its x and
    // width with the timeline; the button row keeps its right edge, and Fill
    // cover stays clear of the shell's charge capsule (about 325 px wide,
    // centred under the box).
    using L = C::Layout;
    using Box = endfield::core::DesignBox;
    const std::array<std::array<double, 2>, 4> corners{{{L::cover.x, L::cover.y}, {L::cover.x + L::cover.width, L::cover.y},
        {L::cover.x, L::cover.y + L::cover.height}, {L::cover.x + L::cover.width, L::cover.y + L::cover.height}}};
    for (const auto& corner : corners)
        check(std::hypot(corner[0] + Box::boxOffset.x, corner[1] + Box::boxOffset.y) <= Box::ringRadius, "Every cover corner is inside the ring");
    check(L::cover.width == 420 && L::cover.y + L::cover.height <= L::lyrics.y && L::lyrics.x == L::cover.x && L::lyrics.width == L::cover.width &&
          L::timeline.x == L::cover.x && L::timeline.width == L::cover.width, "The 420 px cover above the lyrics and the timeline, which share its x and width");
    check(L::extras.x + L::extras.width == 596 && L::extras.x >= Box::width / 2 + 325. / 2, "The button row keeps its right edge; Fill cover clears the charge capsule");
    check(L::hitBounds.x == L::transport.x && L::hitBounds.y == L::cover.y && L::hitBounds.x + L::hitBounds.width == L::extras.x + L::extras.width &&
          L::hitBounds.y + L::hitBounds.height == L::transport.y + L::transport.height, "Hit bounds cover the cover and the button row");
    check(C::time(214) == "03:34" && C::time(5400) == "90:00" && C::time(std::nullopt) == "\xe2\x80\x94:\xe2\x80\x94" && C::time(-1) == "\xe2\x80\x94:\xe2\x80\x94"
        && C::time(1e9) == C::time(604800), "Times: mm:ss, minutes past 59, \xe2\x80\x94:\xe2\x80\x94 when unknown, capped at 604800 s (:395-398)");
}

// Where a cover is drawn in the cover slot (showArt).
void coverFrames() {
    const auto is = [](d::Rect r, d::Rect e) { return std::abs(r.x - e.x) < 1e-9 && std::abs(r.y - e.y) < 1e-9 && std::abs(r.width - e.width) < 1e-9 && std::abs(r.height - e.height) < 1e-9; };
    const double side = C::Layout::cover.width;
    check(is(C::coverFrame(300, 300, true, 1), {(side - 300) / 2, (side - 300) / 2, 300, 300}), "A 300 px small cover at boxScale 1: 300 points, centred");
    check(is(C::coverFrame(300, 300, true, 2), {(side - 150) / 2, (side - 150) / 2, 150, 150}), "At boxScale 2: 150 points");
    check(is(C::coverFrame(960, 540, true, 1.5), {0, (side - side * 360 / 640) / 2, side, side * 360 / 640}), "A small cover larger than the slot (640 x 360 points) is fitted inside it");
    check(is(C::coverFrame(960, 750, false, 1.5), {(side - side * 960 / 750) / 2, 0, side * 960 / 750, side}), "A cover that is not small is aspect-filled (cropped by the mask)");
    check(is(C::coverFrame(960, 540, false, 1), {(side - side * 960 / 540) / 2, 0, side * 960 / 540, side}), "Without a backdrop a 16:9 cover is aspect-filled");
}

void behaviour() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::english, false, false);
    Controller ctl; ctl.input = Controller::playing(w.now);
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    check(ctl.presented == std::vector<bool>{true} && !canvas.showsHeader(), "Presentation starts the controller; no module header (:116-121, :98)");
    // :173 with headroom: Windows' boxScale is the quantised density (.5 steps,
    // .35 hysteresis), so the slot is named half a step up and never under the
    // highest density that boxScale can stand for.
    const auto coversDrawnSize = [&] {
        const double s = w.context.boxScale();
        return !ctl.pixels.empty() && ctl.pixels.back() == m::nowPlayingCoverPixelSize(420, std::min(4., s + .5))
            && ctl.pixels.back() >= unsigned(std::ceil(420 * (s + .35)))
            && ctl.slots.back().layout == m::nowPlayingCoverPixelSize(420, s);
    };
    check(coversDrawnSize(), "The page names its 420 px slot at the render scale plus half a density step");
    w.context.update(d::geometry::baseUnit, 1.5 / d::geometry::baseUnit, w.now);
    check(std::abs(w.context.boxScale() - 1.5) < 1e-9 && coversDrawnSize() && ctl.pixels.back() == 840 && ctl.slots.back().layout == 630,
        "Density 1.5 decodes a large cover at 840 px, not 630 (drawn up to 420 x 1.85); a small one is laid out in the 630 px slot (decision AW-D2 (a))");
    w.context.update(d::geometry::baseUnit, 4 / d::geometry::baseUnit, w.now);
    check(ctl.pixels.back() == 1680 && ctl.slots.back().layout == 1680, "Density 4 (the largest) asks for 1680 px");
    w.context.update(d::geometry::baseUnit, 2 / d::geometry::baseUnit, w.now);
    check(ctl.pixels.back() == 1050, "Back at density 2: 1050 px");
    check(textOf(canvas.root(), "nowPlaying.cover.title") == "Signal Fire" && textOf(canvas.root(), "nowPlaying.elapsed") == "00:42" && textOf(canvas.root(), "nowPlaying.duration") == "03:34",
        "Title and times (:240-272)");
    const auto track = item(canvas, "track");
    check(track && track->value == "Signal Fire / Endfield Ensemble / Talos II" && track->role == d::AccessibilityRole::text, "The track readout joins the parts with \" / \" (:598-611)");
    check(canvas.clockActive() && canvas.nextWakeTime(w.now) && *canvas.nextWakeTime(w.now) <= w.now + 1, "Playing: one deadline at the next whole second or cue (:349-378)");
    // Space plays or pauses; arrows seek 5 s; modifiers pass (:561-577).
    check(canvas.keyDown(keyOf(d::key::space), w.now) && ctl.sent.back().kind == m::NowPlayingIntentKind::playPause, "Space toggles play");
    check(!canvas.keyDown(keyOf(d::key::space, true), w.now), "Shift+Space is not the canvas's");
    check(canvas.keyDown(keyOf(d::key::right), w.now) && ctl.sent.back().kind == m::NowPlayingIntentKind::seek && std::abs(ctl.sent.back().value - 47) < 1e-9, "Right seeks +5 s");
    check(!canvas.keyDown(keyOf(d::key::escape), w.now), "Esc without the pop-up is not consumed");
    // Previous: restart after 3 s, else the previous track (:402-412).
    control(canvas, "previous")->activate();
    check(ctl.sent.back().kind == m::NowPlayingIntentKind::seek && ctl.sent.back().value == 0, "Previous after 3 s restarts the track (MODS-311)");
    ctl.input = Controller::playing(w.now, 2); canvas.refresh(w.now);
    control(canvas, "previous")->activate();
    check(ctl.sent.back().kind == m::NowPlayingIntentKind::previous, "Previous within 3 s goes to the previous track");
    // A different track (title) slides in from the left after Previous (:143-167).
    auto other = Controller::playing(w.now, 0); other.track->title = "Ember Road";
    ctl.input = other; canvas.refresh(w.now);
    check(canvas.transitioning(), "Another title re-enters the page (the shared sub-page slide)");
    w.now += 1; w.context.advance(w.now);
    check(!canvas.transitioning() && textOf(canvas.root(), "nowPlaying.cover.title") == "Ember Road", "The new page lands");
    auto sameTitle = other; sameTitle.track->album = "Another album"; ctl.input = sameTitle; canvas.refresh(w.now);
    check(!canvas.transitioning(), "An album-only change updates in place (identity = source + title, MODS-309)");
    // Disabled Play leaves Space to the HUD (:568-569).
    auto failed = sameTitle; failed.failed = true; ctl.input = failed; canvas.refresh(w.now);
    check(!control(canvas, "playPause")->enabled() && !canvas.keyDown(keyOf(d::key::space), w.now), "Space is not consumed while Play is disabled (MODS-328)");
    ctl.input = Controller::playing(w.now); ctl.input.track->title = "Ember Road"; canvas.refresh(w.now);
    // The volume pop-up (:502-547): opens with a wipe, captures, an outside press only closes it.
    control(canvas, "volume")->activate();
    check(canvas.volumeOpen() && canvas.capturesPointer() && item(canvas, "appVolume") && item(canvas, "appVolume")->value == "70%" && item(canvas, "appVolume")->number == 70,
        "App volume opens the pop-up (70%), which captures the pointer");
    const auto sentBefore = ctl.sent.size();
    check(canvas.pointerDown(centre(*control(canvas, "playPause"), canvas.root()), {}, w.now) && !canvas.volumeOpen() && ctl.sent.size() == sentBefore,
        "The first press outside the pop-up only closes it (verification)");
    control(canvas, "volume")->activate();
    auto* popup = control(canvas, "appVolume");
    const auto origin = popup->rect(canvas.root());
    canvas.pointerDown({origin.x + 22, origin.y + 30 + 106 * .5}, {}, w.now);
    canvas.pointerUp({origin.x + 22, origin.y + 30 + 106 * .5}, w.now);
    check(ctl.sent.back().kind == m::NowPlayingIntentKind::volume && std::abs(ctl.sent.back().value - .5) < 1e-9, "A press sets 1 - (y - 30) / 106, rounded to a percent (:850-854)");
    check(canvas.keyDown(keyOf(d::key::escape), w.now) && !canvas.volumeOpen(), "Esc closes the pop-up");
    // Accessibility sliders (:579-585, :790-792).
    const auto seek = item(canvas, "seek");
    check(seek && seek->step == 5 && seek->maximum == 214 && seek->role == d::AccessibilityRole::slider, "The seek slider: 0...duration, step 5");
    check(canvas.adjustAccessibilitySlider("seek", 100, w.now) && ctl.sent.back().kind == m::NowPlayingIntentKind::seek && ctl.sent.back().value == 100, "UIA seek sends one seek");
    check(canvas.adjustAccessibilitySlider("appVolume", 40, w.now) && ctl.sent.back().kind == m::NowPlayingIntentKind::volume && std::abs(ctl.sent.back().value - .4) < 1e-9, "UIA app volume is value / 100");
    // Scrub: preview locally, one seek on release, none when interrupted (:424-443, verification).
    auto* bar = control(canvas, "seek");
    const auto r = bar->rect(canvas.root());
    const auto commands = ctl.sent.size();
    canvas.pointerDown({r.x + 5 + 240, r.y + 10}, {}, w.now);
    for (int k = 0; k < 20; ++k) canvas.pointerDragged({r.x + 5 + 240 + k * 4, r.y + 10}, w.now);
    check(ctl.sent.size() == commands && !canvas.clockActive() && textOf(canvas.top(), "seek.bubble.text") != "<none>", "Dragging emits no seek and stops the clock; the bubble shows mm:ss");
    canvas.pointerUp({r.x + 5 + 320, r.y + 10}, w.now);
    check(ctl.sent.size() == commands + 1 && ctl.sent.back().kind == m::NowPlayingIntentKind::seek, "Release emits exactly one seek");
    canvas.pointerDown({r.x + 100, r.y + 10}, {}, w.now);
    auto changed = ctl.input; changed.track->title = "Another"; ctl.input = changed; canvas.refresh(w.now);
    canvas.pointerUp({r.x + 200, r.y + 10}, w.now);
    check(ctl.sent.size() == commands + 1, "A track change ends the drag without a seek");
    w.now += 1; w.context.advance(w.now);
    // Fill cover (Mac af4924dc): left of Volume, which keeps its place; a
    // press only asks to save the other choice, and the saved choice comes
    // back through setFillsCover, which names the slot again and lights it.
    const auto volumeRect = control(canvas, "volume")->rect(canvas.root());
    const auto fillRect = control(canvas, "coverFill")->rect(canvas.root());
    check(volumeRect.x == C::Layout::extras.x + 38 && fillRect.x == C::Layout::extras.x && fillRect.y == volumeRect.y && control(canvas, "coverFill")->enabled(),
          "Fill cover sits left of Volume, which stays where it was");
    auto* fill = dynamic_cast<d::IconButton*>(control(canvas, "coverFill"));
    const auto slotsBefore = ctl.slots.size();
    fill->activate();
    check(ctl.fillRequests == std::vector<bool>{true} && !canvas.fillsCover() && !fill->isOn() && ctl.slots.size() == slotsBefore, "A press only asks to save Fill cover");
    canvas.setFillsCover(true);
    check(canvas.fillsCover() && fill->isOn() && ctl.slots.size() == slotsBefore + 1 && ctl.slots.back().fills, "The saved choice lights the button and names the slot with Fill cover");
    fill->activate();
    check(ctl.fillRequests == std::vector<bool>{true, false}, "The next press asks for the other choice");
    canvas.setFillsCover(true);
    check(ctl.slots.size() == slotsBefore + 1, "The same choice again changes nothing");
    canvas.setFillsCover(false);
    check(!fill->isOn() && !ctl.slots.back().fills, "Fill cover off");
    // Lyrics toggle: per canvas, never moves a control (:419-422, verification).
    const auto before = control(canvas, "volume")->rect(canvas.root());
    control(canvas, "lyrics")->activate();
    check(!canvas.showsLyrics() && control(canvas, "volume")->rect(canvas.root()) == before, "Hiding the lyrics moves no control");
    // MODS-638: a new HUD session (the Mac's new NowPlayingCanvas, :21) shows the lyrics again.
    canvas.setActive(false, w.now); canvas.resetSession();
    check(canvas.showsLyrics(), "A new HUD session shows the lyrics");
    canvas.setActive(true, w.now);
    control(canvas, "lyrics")->activate(); control(canvas, "lyrics")->activate();
    // Hiding stops everything and cancels the presentation (:122-128).
    canvas.setPresented(false, w.now);
    check(ctl.presented.back() == false && !canvas.clockActive() && !canvas.nextWakeTime(w.now), "Hidden: no clock, controller deactivated");
}

void nothingPlaying() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::simplifiedChinese);
    Controller ctl;
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    check(textOf(canvas.root(), "nowPlaying.cover.label") == "未在播放音乐" && item(canvas, "track")->value == "未在播放音乐" && !control(canvas, "playPause")->enabled()
        && !control(canvas, "volume")->enabled() && !control(canvas, "coverFill")->enabled() && textOf(canvas.root(), "nowPlaying.elapsed") == "\xe2\x80\x94:\xe2\x80\x94", "Nothing playing: the hatch plate, the localised label, inert controls (:225-236)");
    check(!canvas.coverViews(w.now)[1].image, "No cover to draw");
    // The structure change (playing) rebuilds in place, no slide.
    ctl.input = Controller::playing(w.now);
    canvas.refresh(w.now);
    check(!canvas.transitioning() && textOf(canvas.root(), "nowPlaying.cover.title") == "Signal Fire", "A track appearing rebuilds in place (:157)");
    // A decoded cover is drawn by the owner: it shows in the top art layer.
    auto cover = std::make_shared<endfield::native::NotesImageFrame>(); cover->width = cover->height = 960;
    ctl.cover = {cover, nullptr, 960, 960}; ctl.input.coverAvailable = true; ctl.input.coverRevision = 1;
    canvas.refresh(w.now);
    const auto shown = canvas.coverViews(w.now)[1];
    check(shown.frame.x == 0 && shown.frame.y == 0 && shown.frame.width == C::Layout::cover.width && shown.frame.height == C::Layout::cover.height && !shown.backdrop, "A cover that fills the slot is aspect-filled, without a backdrop");
    // A small cover (with a backdrop) is drawn whole at its own pixels over it.
    auto whole = std::make_shared<endfield::native::NotesImageFrame>(); whole->width = whole->height = 300;
    auto fill = std::make_shared<endfield::native::NotesImageFrame>(); fill->width = fill->height = 96;
    ctl.cover = {whole, fill, 300, 300}; ctl.input.coverRevision = 2;
    canvas.refresh(w.now);
    const auto drawn = canvas.coverViews(w.now)[1];
    const double scale = w.context.boxScale();
    check(drawn.image == whole && drawn.backdrop == fill && std::abs(drawn.frame.width - 300 / scale) < 1e-9 && std::abs(drawn.frame.x - (C::Layout::cover.width - 300 / scale) / 2) < 1e-9
        && find(canvas.root(), "nowPlaying.cover.ring")->hidden(), "A small cover is drawn at px / boxScale, centred over its backdrop (:325-347); the placeholder stays hidden");
    ctl.cover = {cover, nullptr, 960, 960}; ctl.input.coverRevision = 3;
    canvas.refresh(w.now);
    check(canvas.coverViews(w.now)[1].image == ctl.cover.image && !canvas.coverViews(w.now)[0].image && find(canvas.root(), "nowPlaying.cover.ring")->hidden(),
        "The cover shows (Reduce Motion: at once) and the placeholder ring hides (:318-328)");
}

// Switching away mid-entrance (8be8a62, finiteKeys :144-148): the stop
// keeps the entrance slots and the leave, so the rows finish entering under
// the module's leave; loops, effects, lyric steps and pops are stripped.
void stopKeepsFiniteMotion() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::english, false, false);
    Controller ctl; ctl.input = Controller::playing(w.now);
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    canvas.playEntrance({0, 24}, w.now);
    const auto rows = canvas.page().staggered();
    check(rows.size() > 2, "Now Playing staggers its rows");
    w.now += .1; w.context.advance(w.now);
    canvas.setPresented(false, w.now);
    const auto entering = [](const d::Layer& l) { for (const auto& t : l.tracks().slots[std::size_t(d::MotionSlot::enter)]) if (t.present()) return true; return false; };
    check(entering(*rows.back()) && rows.back()->presented(d::Channel::opacity, w.now) < .05, "The last row keeps its enter track and is still transparent");
    std::function<bool(const d::Layer&)> stripped = [&](const d::Layer& l) {
        const auto& t = l.tracks();
        for (const auto& p : t.property) if (p.present()) return false;
        for (const auto s : {d::MotionSlot::hold, d::MotionSlot::pop, d::MotionSlot::effect})
            for (const auto& track : t.slots[std::size_t(s)]) if (track.present()) return false;
        if (t.tintTrack.keys || t.tintEffect.keys) return false;
        for (const auto* child : l.children()) if (!stripped(*child)) return false;
        return true;
    };
    check(stripped(canvas.page().layer()), "Bar runs, lyric steps, pops, holds and effects are gone");
    std::function<bool(const d::Layer&, double)> resting = [&](const d::Layer& l, double at) {
        if (l.animating(at)) return false;
        for (const auto* child : l.children()) if (!resting(*child, at)) return false;
        return true;
    };
    check(!resting(canvas.page().layer(), w.now) && resting(canvas.page().layer(), w.now + 1.1), "The kept entrance ends on its own");
}

// The cover cross-fade on motion::crossFade (showArt, :335-347, b8cc1df):
// .2 s ease-in-out, the old cover drawn underneath until it ends, kept by a
// stop mid-fade (finiteKeys), cancelled by the instant path.
void coverCrossFade() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::english, false, false);
    Controller ctl; ctl.input = Controller::playing(w.now);
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    const auto frame = [](unsigned side) { auto f = std::make_shared<endfield::native::NotesImageFrame>(); f->width = f->height = side; return f; };
    const auto a = frame(960), b = frame(961);
    ctl.input.coverAvailable = true;
    ctl.cover = {a, nullptr, 960, 960}; ctl.input.coverRevision = 1;
    canvas.refresh(w.now);
    w.now += 1; w.context.advance(w.now);
    ctl.cover = {b, nullptr, 961, 961}; ctl.input.coverRevision = 2;
    canvas.refresh(w.now);
    const auto* top = find(canvas.root(), "nowPlaying.cover.art.1");
    const auto* under = find(canvas.root(), "nowPlaying.cover.art.0");
    const double start = w.now;
    const auto views = canvas.coverViews(start + .1);
    check(views[0].image == a && views[1].image == b, "Mid-fade both covers are drawn, the new one on top");
    check(std::abs(top->presented(d::Channel::opacity, start + .1) - d::easing::easeInOut.value(.5)) < 1e-9 && under->presented(d::Channel::opacity, start + .1) == 1,
        "The new cover fades in ease-in-out over the old one, which stays opaque underneath");
    check(top->tracks().slots[std::size_t(d::MotionSlot::fade)][0].present(), "The cross-fade plays in the fade slot (X-D1)");
    // A switch away mid-fade keeps the cross-fade (finiteKeys).
    w.now = start + .1; w.context.advance(w.now);
    canvas.setPresented(false, w.now);
    check(top->presented(d::Channel::opacity, start + .2) == 1 && !canvas.coverViews(start + .2)[0].image && canvas.coverViews(start + .19)[0].image == a,
        "A stop mid-fade lets it end at +.2; the old cover is drawn until then");
    canvas.setPresented(true, w.now);
    // Going away fades the old cover out.
    w.now = start + 1; w.context.advance(w.now);
    ctl.cover = {}; ctl.input.coverAvailable = false; ctl.input.coverRevision = 3;
    canvas.refresh(w.now);
    check(std::abs(under->presented(d::Channel::opacity, w.now + .1) - (1 - d::easing::easeInOut.value(.5))) < 1e-9 && canvas.coverViews(w.now + .1)[0].image == b,
        "With no new cover the old one fades out");
    // The instant path (Reduce Motion) cancels a running cross-fade.
    w.now += 1; w.context.advance(w.now);
    ctl.cover = {a, nullptr, 960, 960}; ctl.input.coverAvailable = true; ctl.input.coverRevision = 4;
    canvas.refresh(w.now);
    w.appearance(Language::english, false, true);
    ctl.cover = {b, nullptr, 961, 961}; ctl.input.coverRevision = 5;
    canvas.refresh(w.now);
    check(top->presented(d::Channel::opacity, w.now) == 1 && under->presented(d::Channel::opacity, w.now) == 0 && !top->tracks().slots[std::size_t(d::MotionSlot::fade)][0].present()
        && !canvas.coverViews(w.now)[0].image, "The instant path removes the running fade and shows the new cover at once");
}

// The volume pop-up leaves with its page (2e08932, closeVolume(keepingDrawn:)
// :584): a switch away keeps it drawn, the next showing hides it. A drag the
// HUD's close cancels (Canvas::suspendInput) applies nothing more (OPEN-8).
void volumeLeavesWithPage() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::english, false, false);
    Controller ctl; ctl.input = Controller::playing(w.now);
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    control(canvas, "volume")->activate();
    auto* popup = control(canvas, "appVolume");
    const auto origin = popup->rect(canvas.root());
    canvas.pointerDown({origin.x + 22, origin.y + 30 + 106 * .5}, {}, w.now);
    canvas.pointerDragged({origin.x + 22, origin.y + 30 + 106 * .4}, w.now);
    const auto sent = ctl.sent.size();
    check(sent > 0 && ctl.sent.back().kind == m::NowPlayingIntentKind::volume, "A volume drag applies as it moves");
    canvas.suspendInput();
    canvas.pointerDragged({origin.x + 22, origin.y + 30 + 106 * .2}, w.now);
    canvas.pointerUp({origin.x + 22, origin.y + 30 + 106 * .2}, w.now);
    check(ctl.sent.size() == sent && canvas.volumeOpen(), "The close's input stop ends the drag: nothing more applies, the pop-up stays open");
    auto& layer = popup->layer();
    canvas.setPresented(false, w.now);
    check(!canvas.volumeOpen() && !layer.hidden() && !control(canvas, "appVolume"), "Switching away closes the pop-up but keeps it drawn with the page");
    canvas.prepareToLeave(w.now); canvas.setActive(false, w.now);
    check(!layer.hidden(), "It leaves with the page");
    canvas.setPresented(true, w.now); canvas.show(w.now);
    check(layer.hidden() && !canvas.volumeOpen(), "The next showing hides it");
}

// OPEN-B5-5 (d6370b0 with B5-2): during a track change's page swap the
// cover the owner draws stays anchored to the leaving page (its insertion
// needs an anchor in the tree), leaving with it; the next page's cover is
// drawn from its landing. A switch away mid-swap keeps the old page and its
// cover until the module shows again.
void coverLeavesWithPage() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::english, false, false);
    Controller ctl; ctl.input = Controller::playing(w.now);
    auto first = std::make_shared<endfield::native::NotesImageFrame>(); first->width = first->height = 960;
    auto second = std::make_shared<endfield::native::NotesImageFrame>(); second->width = second->height = 961;
    ctl.input.coverAvailable = true; ctl.cover = {first, nullptr, 960, 960}; ctl.input.coverRevision = 1;
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    const auto* shown = canvas.coverLayer();
    check(shown && shown->isDescendant(canvas.root()) && canvas.coverViews(w.now)[1].image == first, "The shown page draws its cover");
    const auto change = [&](std::string title, std::shared_ptr<endfield::native::NotesImageFrame> image, std::uint64_t revision) {
        ctl.input.track->title = std::move(title); ctl.cover = {image, nullptr, image->width, image->height}; ctl.input.coverRevision = revision;
        canvas.refresh(w.now);
    };
    w.now += 1; w.context.advance(w.now);
    change("Ember Road", second, 2);
    check(canvas.transitioning(), "A track change swaps the page");
    check(canvas.coverLayer() == shown && shown->isDescendant(canvas.root()) && canvas.coverViews(w.now + .05)[1].image == first, "Mid-swap the leaving page keeps its cover and anchors it");
    w.now += .14; w.context.advance(w.now);
    check(!canvas.transitioning() && canvas.coverLayer() != shown && canvas.coverLayer()->isDescendant(canvas.root()) && canvas.coverViews(w.now)[1].image == second,
        "Landed, the next page's cover is drawn");
    // Caught by a switch away: the old page finishes leaving with its cover; the next showing lands the new one.
    const auto* landed = canvas.coverLayer();
    w.now += 1; w.context.advance(w.now);
    auto third = std::make_shared<endfield::native::NotesImageFrame>(); third->width = third->height = 962;
    change("Lanterns", third, 3);
    w.now += .05; w.context.advance(w.now);
    canvas.setPresented(false, w.now); canvas.prepareToLeave(w.now); canvas.setActive(false, w.now);
    check(canvas.coverLayer() == landed && landed->isDescendant(canvas.root()) && canvas.coverViews(w.now)[1].image == second, "The departing page keeps its cover through its leave");
    canvas.setPresented(true, w.now); canvas.show(w.now); canvas.setActive(true, w.now);
    check(canvas.coverLayer() != landed && canvas.coverLayer()->isDescendant(canvas.root()), "The next showing anchors the landed page's cover");
}

// A track change swaps the page (Mac 89b8735): Space and Left / Right act on
// the player, so they still work during the swap (they read the player,
// never the leaving page); other keys are dropped until the page lands.
void swapKeepsPlayerKeys() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::english, false, false);
    Controller ctl; ctl.input = Controller::playing(w.now);
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    w.now += 1; w.context.advance(w.now);
    ctl.input.track->title = "Ember Road"; ctl.input.track->position = 10; ctl.input.track->sampledAt = w.now;
    canvas.refresh(w.now);
    check(canvas.transitioning(), "A track change swaps the page");
    const auto sent = ctl.sent.size();
    check(canvas.keyDown(keyOf(d::key::space), w.now) && ctl.sent.size() == sent + 1 && ctl.sent.back().kind == m::NowPlayingIntentKind::playPause,
        "Space plays or pauses the player during the swap");
    check(canvas.keyDown(keyOf(d::key::right), w.now) && ctl.sent.back().kind == m::NowPlayingIntentKind::seek && std::abs(ctl.sent.back().value - 15) < 1e-9,
        "Right seeks the new track +5 s during the swap");
    check(canvas.keyDown(keyOf(d::key::left), w.now) && ctl.sent.back().kind == m::NowPlayingIntentKind::seek && std::abs(ctl.sent.back().value - 5) < 1e-9,
        "Left seeks it -5 s");
    check(canvas.keyDown(keyOf(d::key::down), w.now) && canvas.keyDown(keyOf(d::key::space, true), w.now) && ctl.sent.size() == sent + 3,
        "Other keys (Shift+Space among them) are dropped during the swap");
    w.now += .14; w.context.advance(w.now);
    check(!canvas.transitioning() && textOf(canvas.root(), "nowPlaying.cover.title") == "Ember Road", "The new page lands");
}

// A track change that cuts a seek drag short (Mac 89b8735): the leaving page
// keeps the old track's title, cover and time as drawn, also when the clock
// ticks or the snapshot changes during the swap; the page that lands shows
// the newest track.
void swapKeepsLeavingPage() {
    FakeMeasurer measurer;
    World w(measurer); w.appearance(Language::english, false, false);
    Controller ctl; ctl.input = Controller::playing(w.now);
    const auto frame = [](unsigned side) { auto f = std::make_shared<endfield::native::NotesImageFrame>(); f->width = f->height = side; return f; };
    const auto first = frame(960), second = frame(961);
    ctl.input.coverAvailable = true; ctl.cover = {first, nullptr, 960, 960}; ctl.input.coverRevision = 1;
    C canvas(w.context, ctl.services());
    canvas.setPresented(true, w.now);
    canvas.show(w.now); canvas.setActive(true, w.now);
    w.now += 1; w.context.advance(w.now);
    auto* bar = control(canvas, "seek");
    const auto r = bar->rect(canvas.root());
    canvas.pointerDown({r.x + 100, r.y + 10}, {}, w.now);
    canvas.pointerDragged({r.x + 140, r.y + 10}, w.now);
    const auto drawn = textOf(canvas.root(), "nowPlaying.elapsed"), artist = textOf(canvas.root(), "nowPlaying.cover.artist");
    const auto seeks = ctl.sent.size();
    ctl.input.track->title = "Lanterns"; ctl.input.track->position = 100.95; ctl.input.track->sampledAt = w.now;
    ctl.cover = {second, nullptr, 961, 961}; ctl.input.coverRevision = 2;
    canvas.refresh(w.now);
    check(canvas.transitioning() && ctl.sent.size() == seeks, "The change ends the drag without a seek and swaps the page");
    const auto leaving = [&] {
        return textOf(canvas.root(), "nowPlaying.cover.title") == "Signal Fire" && textOf(canvas.root(), "nowPlaying.elapsed") == drawn
            && textOf(canvas.root(), "nowPlaying.cover.artist") == artist && canvas.coverViews(w.now)[1].image == first && !canvas.coverViews(w.now)[0].image;
    };
    check(leaving(), "The leaving page keeps the old title, time and cover after the drag ended");
    // The clock ticks (a whole second at +.05) and the snapshot changes in place during the swap.
    w.now += .06; w.context.advance(w.now); canvas.wake(w.now);
    ctl.input.track->artist = "Talos Choir"; canvas.refresh(w.now);
    check(canvas.transitioning() && leaving(), "A tick and an in-place update during the swap leave the leaving page as drawn");
    w.now += .1; w.context.advance(w.now);
    check(!canvas.transitioning() && textOf(canvas.root(), "nowPlaying.cover.title") == "Lanterns" && textOf(canvas.root(), "nowPlaying.cover.artist") == "Talos Choir"
        && textOf(canvas.root(), "nowPlaying.elapsed") == "01:41" && canvas.coverViews(w.now)[1].image == second, "The landed page shows the newest track, artist, time and cover");
}

// --- The Mac oracle (play-canvases-source.json, Now Playing rows) ------------------------------
struct Oracle {
    const Json& data;
    RecordedMeasurer measurer;
    std::vector<std::string> failures;
    std::size_t compared{};
    explicit Oracle(const Json& j) : data(j) { recordText(measurer, j["text"]); }
    static Json rooted(const Json& layer) {
        Json copy = layer;
        Point anchor{.5, .5};
        if (copy["anchorPoint"].isArray()) anchor = {copy["anchorPoint"].array()[0].number(), copy["anchorPoint"].array()[1].number()};
        const Rect b = rectOf(copy["bounds"]);
        copy["position"] = Json::Array{anchor.x * b.width + b.x, anchor.y * b.height + b.y};
        copy["transform"] = Json();
        return copy;
    }
    void scene(const Json& r, d::Canvas& canvas) {
        const std::string label = "nowPlaying/" + r["state"].string() + "/" + r["language"].string() + (r["light"].boolean() ? "/light" : "");
        ++compared;
        Json expected = r;
        expected["layer"] = rooted(r["layer"]);
        endfield::tests::design_oracle::compare(label, expected, canvas.root(), canvas.root(), canvas.page().controls(), failures);
        std::vector<d::AccessibilityItem> items; canvas.accessibilityItems(items);
        compareAccessibility(label, r["accessibility"], items, failures);
        if (r["top"].isObject()) endfield::tests::design_oracle::compare(label + "/top", Json::Object{{"layer", r["top"]}}, canvas.top(), canvas.root(), {}, failures);
    }
};
std::string applicationOf(std::string_view source) {
    if (source == "music") return "AppleInc.AppleMusicWin_nzyj5cx40ttqa!App";
    if (source == "spotify") return "Spotify.exe";
    if (source == "netease") return "cloudmusic.exe";
    return "Chrome";
}
void oracleScenes(Oracle& o) {
    for (const auto& r : o.data["nowPlaying"].array()) {
        const auto& in = r["input"];
        World w(o.measurer);
        w.now = in["now"].number();
        w.appearance(r["language"].string() == "zh-Hans" ? Language::simplifiedChinese : Language::english, r["light"].boolean());
        Controller ctl;
        if (in["track"].isObject()) {
            const auto& t = in["track"];
            m::NowPlayingViewInput i;
            i.session = 1;
            m::NowPlayingTrack track; track.title = t["title"].string(); track.artist = t["artist"].string(); track.album = t["album"].string();
            if (t["duration"].isNumber()) track.duration = t["duration"].number();
            if (t["position"].isNumber()) track.position = t["position"].number();
            track.isPlaying = t["isPlaying"].boolean(); track.sampledAt = t["sampledAt"].number(); track.supportsSeeking = t["supportsSeeking"].boolean();
            i.track = track;
            i.capabilities = {true, true, true, true, true, true, true, false, false};
            i.failed = in["failure"].boolean();
            i.application = applicationOf(in["source"].string());
            if (in["lyrics"].isString()) if (auto l = m::NowPlayingLyrics::parse(in["lyrics"].string())) i.lyrics = std::make_shared<const m::NowPlayingLyrics>(std::move(*l));
            if (in["playerVolume"].isNumber()) { i.volumeAvailable = true; i.volume = in["playerVolume"].number(); i.capabilities.volume = true; }
            ctl.input = std::move(i);
        }
        C canvas(w.context, ctl.services());
        canvas.setPresented(true, w.now);
        canvas.show(w.now); canvas.setActive(true, w.now);
        if (in["showsLyrics"].isBool() && !in["showsLyrics"].boolean()) canvas.perform("lyrics", w.now);
        if (in["isVolumeOpen"].boolean()) canvas.perform("volume", w.now);
        if (r["scrub"].isObject()) {
            const auto& down = r["scrub"]["down"].array(); const auto& drag = r["scrub"]["drag"].array();
            canvas.pointerDown({down[0].number(), down[1].number()}, {}, w.now);
            canvas.pointerDragged({drag[0].number(), drag[1].number()}, w.now);
        }
        o.scene(r, canvas);
        if (in["playLabel"].isString() && control(canvas, "playPause")->label != in["playLabel"].string()) o.failures.push_back(r["state"].string() + ": play label");
    }
}
} // namespace

int main(int argc, char** argv) {
    try {
        layout(); coverFrames();
        behaviour();
        nothingPlaying();
        stopKeepsFiniteMotion();
        coverCrossFade();
        volumeLeavesWithPage();
        coverLeavesWithPage();
        swapKeepsPlayerKeys();
        swapKeepsLeavingPage();
        if (const auto data = loadOracle(argc > 1 ? argv[1] : nullptr, {"nowPlaying"}, {"text", "layerDefaults"})) {
            Oracle oracle(*data);
            oracleScenes(oracle);
            std::cout << "oracle: " << oracle.compared << " Now Playing scenes compared, " << oracle.measurer.misses.size() << " unrecorded measurements\n";
            // The Mac records the final trees' texts: the seek bubble's value
            // at the press (before the drag) is the expected miss.
            for (const auto& miss : oracle.measurer.misses) std::cout << "  unrecorded: " << miss << '\n';
            for (const auto& f : oracle.failures) std::cout << "  MISMATCH " << f << '\n';
            check(oracle.failures.empty(), std::to_string(oracle.failures.size()) + " oracle mismatches");
        } else std::cout << "play-canvases-source.json not present: Swift-derived contracts only\n";
        std::cout << "PASS " << checks << " Now Playing canvas checks\n";
        return 0;
    } catch (const std::exception& e) {
        std::cerr << "FAIL after " << checks << ": " << e.what() << '\n';
        return 1;
    }
}
