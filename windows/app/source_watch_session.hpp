#pragma once
#include "core/source_button_motion.hpp"
#include "core/source_camera.hpp"
#include "core/source_selectable_color.hpp"
#include "core/source_watch_frame.hpp"
#include <functional>
#include <span>

namespace endfield::app {
namespace source=core::source;
struct WatchSessionSettings {
    bool reduceMotion{},ambientEnabled{true},lowPower{};
    double parallax{1},perspective{1},hudScale{1};
    source::Vec2 hudOffset{};
    bool levelHUD{};
    bool operator==(const WatchSessionSettings&)const=default;
};
struct WatchSessionEnvironment {
    source::Vec2 viewport{};
    bool presented{},onScreen{},canAdvanceTransition{},pointerLocked{};
    std::optional<core::Point> pointer;
    bool operator==(const WatchSessionEnvironment&)const=default;
};
// These opaque action numbers are supplied by the desktop navigation adapter.
// Scrolling changes bindings, never action meaning or a module's own state.
struct WatchSessionNavigation {
    std::map<std::string,std::uint64_t,std::less<>> fixedActions;
    std::vector<std::uint64_t> rightActions;
    // Main/supplemental desktop buttons whose empty slots must be hidden.
    // Profile, quit and close regions remain separate fixed actions.
    std::set<std::string,std::less<>> managedButtons;
    // The legacy packet exports Hotkeys on the left and Volume on the
    // right. In the live HUD the volume action owns the left slot.
    void bindAudio(std::optional<std::uint64_t> hotkeys,std::optional<std::uint64_t> volume);
    bool operator==(const WatchSessionNavigation&)const=default;
};
struct WatchActivation {std::string_view buttonID;std::uint64_t action{};};
// The ticks stay on their authored rail while the camera moves. A frame
// supplies one plane-to-client transform, and one changing thumb per meter.
struct RimCueFrame {
    struct Tick { double fraction{};core::Matrix4 local; };
    struct Meter {
        core::Matrix4 plane,thumb;
        std::span<const Tick> ticks;
        double fraction{},spacingCount{};
        float opacity{},tickFade{};
    };
    std::array<Meter,2> meters{};
};
struct WatchSessionFrame {
    const source::SourceWatchFrame* sourceFrame{};
    source::CameraFrame camera;
    source::GPUCamera gpuCamera;
    float shaderTime{};
    core::VisibilitySample visibility;
    RimCueFrame rimCues{};
};
struct WatchSessionStats {
    std::uint64_t samples{},concealedSamples{},fullPoses{},retainedPoses{},ambientPatches{},hitQueries{},hoverRebuilds{},bindingChanges{};
};
// Pure HUDSourceWatchView desktop coordinator. Every operation uses the one
// caller-supplied monotonic time. There is no timer, cadence gate, OS callback,
// file access, backdrop capture, renderer, module UI or user-data provider here.
// Immutable dependencies must outlive this object. Returned frame/ID views last
// until the next mutation. Use demand() with OverlayHost's existing frame gate.
class SourceWatchSession final {
public:
    using HitFilter=std::function<bool(std::string_view,core::Point)>;
    SourceWatchSession(const source::SceneDefinition&,const source::MountedLayoutDocument&,
        const source::Library&,const source::SourceCamera&,const source::SourceWatchFrameResources&,
        std::span<const source::AnimatorBinding>,const source::Json& transitions,
        std::optional<source::DesktopHoverProfile> profile={},source::SourceDesktopFrameSettings desktopSettings={});
    ~SourceWatchSession();
    SourceWatchSession(const SourceWatchSession&)=delete;
    SourceWatchSession& operator=(const SourceWatchSession&)=delete;
    void setSettings(WatchSessionSettings,double time);
    void setEnvironment(WatchSessionEnvironment,double time);
    void setInputEnabled(bool,double time);
    void setDesktopSettings(source::SourceDesktopFrameSettings);
    void setRimReadings(source::RimReadings,double time);
    void setRimEmphasis(std::optional<source::RimKind> hovered,std::optional<source::RimKind> held,double time);
    // Logical client points. An initial hit yields to visible controls. During
    // capture, the angular fraction continues even outside the radial band.
    std::optional<source::RimKind> rimMeter(core::Point)const;
    std::optional<double> rimFraction(source::RimKind,core::Point)const;
    std::optional<core::Rect> rimBounds(source::RimKind)const;
    std::optional<core::Point> rimPoint(source::RimKind,double percent)const;
    // `animated` (Arrange on HUD, HUDSourceWatchView.setDesktopNavigation):
    // while the right-hand count is unchanged, the HUD is visible and Reduce
    // Motion is off, tiles whose place changes slide there from where they
    // are shown (DesignMotion::listSlide). A count change still resets the scroll.
    void setNavigation(WatchSessionNavigation,double time,bool animated=false);
    void setHitFilter(HitFilter,double time); // e.g. source Map cutout; caller-owned geometry
    // Each lifecycle operation invalidates prior opening tokens. A held open
    // samples the exact first pose, requests no animation wake, and starts only
    // after releaseOpening(token,time). Stale releases return false unchanged.
    std::uint64_t open(double time,std::uint64_t ambientSeed,bool held=false);
    bool releaseOpening(std::uint64_t token,double time);
    void showStable(double time,std::uint64_t ambientSeed);
    void close(double time);
    void conceal(double time);
    void pointerMove(std::optional<core::Point>,double time);
    void pointerDown(core::Point,double time);
    std::optional<WatchActivation> pointerUp(core::Point,double time);
    bool navigationPointerActive()const noexcept;
    bool navigationDragging()const noexcept;
    // Native wheel settings: lines per detent; UINT32_MAX means one viewport.
    bool wheel(core::Point,double steps,std::uint32_t linesPerStep,double time);
    std::optional<WatchActivation> activate(std::string_view buttonID,double time); // same clipped source hit/cooldown checks
    // Wheel deltas are logical points. Exact Mac nonprecise factor (10), plane
    // scale, viewport ownership and gesture/momentum continuation are retained.
    bool scroll(core::Point,double deltaY,bool precise,core::GesturePhase,core::GesturePhase momentum,double time);
    // `points` on screen (32 for the wheel, keys and the scroll indicators).
    bool scrollDirection(int direction,bool animated,double time,double points=32);
    // HUDSourceWatchView.scrollDesktopNavigationTowardEdge (Arrange on HUD,
    // pointer events only): near the top or bottom of the right-hand list, or
    // past it, the list scrolls toward the pointer by the shared 36/12 step
    // (core::DragGripMotion::edgeScrollStep) measured in screen points.
    bool scrollTowardEdge(core::Point,double time);
    // Display > Modules > Arrange on HUD (HUDSourceWatchView.setDesktopArrangeDrag):
    // the right-hand tile bound to `action` follows `pointer` (logical client
    // point) in the plane of the list's scroll viewport, held where it was
    // grabbed (from where it is drawn) and kept inside the list. Without a
    // pointer the tile drops: it slides into its slot unless `animated` is
    // false (which also ends every slide at once) or under Reduce Motion.
    void setArrangeDrag(std::optional<std::uint64_t> action,std::optional<core::Point> pointer,bool animated,double time);
    // desktopRowTarget(at:resting:): the right-hand action under a point.
    // `resting`: from the slots at rest inside the list viewport (while a
    // tile is dragged), so a tile sliding under the pointer cannot flip the
    // order back.
    std::optional<std::uint64_t> rowActionAt(core::Point,bool resting=false)const;
    // The right-hand action bound to a source button (nullopt for others).
    std::optional<std::uint64_t> rowAction(std::string_view buttonID)const;
    std::optional<std::uint64_t> arrangeLifted()const noexcept;
    bool arrangeActive()const noexcept;
    // onDesktopArrangeScroll: a sampled frame drew the list at a new position
    // under the lifted tile (a wheel's spring or an edge scroll), so the slot
    // under a still pointer changed. Taken once; the host previews again.
    bool takeArrangeScrolled()noexcept;
    // The button drawn above the other tiles in the last frame (dragged or settling).
    std::optional<std::string_view> raisedButton()const noexcept;
    void setScrollPosition(double,double time); // explicit restored/navigation position
    const WatchSessionFrame* sample(double time);
    core::FrameDemand demand(double time);
    core::VisibilityPhase phase()const noexcept;
    std::uint64_t generation()const noexcept;
    // Host lifecycle token, separate from visibility's internal playback
    // generation (releasing a held opening restarts that playback clock).
    std::optional<std::uint64_t> completedTransition()const noexcept;
    bool inputEnabled()const noexcept;
    bool pendingOpening()const noexcept;
    double scrollPosition()const noexcept;
    std::optional<std::string_view> hovered()const noexcept;
    // Read-only hit test of the current source frame (same clipped source
    // hit test and hit filter as the pointer, without hover, press or stats);
    // used for OLE drop routing, where the pointer events do not arrive.
    std::optional<std::string_view> buttonAt(core::Point)const;
    // HUDSourceWatchView.updateAccessibility geometry of the current frame, in
    // logical client coordinates and without allocating: the bounding box of
    // every hit quad of the given buttons (the profile card has several),
    // projected through the frame's camera and clipped to the viewport and to
    // each hit's mask quads; none without a shown frame or a visible hit.
    std::optional<core::Rect> buttonFrame(std::span<const std::string> buttonIDs)const;
    // The navigation scroll viewport's projected bounding box, clipped to the
    // viewport, while the right-side list hides rows; and whether a
    // scrollDirection(direction) would move it now (the Mac scroll buttons).
    std::optional<core::Rect> scrollFrame()const;
    bool canScroll(int direction)const noexcept;
    // HUDSourceWatchView.desktopScrollDirection: the clickable scroll
    // indicator (the UpLine/BottonLine deco arrows at the ends of the list,
    // -1 up and 1 down) whose exact projected sprite quad holds this logical
    // client point, while input is enabled, the HUD is visible and the list
    // hides rows; a dimmed indicator still answers (its release then does
    // nothing). Read-only and allocation-free. The press and its release over
    // the same indicator scroll 32 points with the spring
    // (scrollDirection(direction, animated: true)); the Mac has no hover,
    // pressed or repeat state for them.
    std::optional<int> scrollIndicatorAt(core::Point)const;
    // The bounding box of that indicator's projected sprite quad in the
    // current frame (logical client coordinates, unclipped); none without a
    // shown frame or an active indicator.
    std::optional<core::Rect> scrollIndicatorFrame(int direction)const;
    // refreshDesktopScrollIndicators: whether the indicator of a direction
    // (-1 up, 1 down) is drawn enabled (tint 1, opacity 1) rather than dimmed
    // (tint .32, opacity .65): the last frame's list hides rows and the scroll
    // target can still move that way. Updated as each frame is sampled.
    bool scrollIndicatorEnabled(int direction)const noexcept;
    // HUDSourceWatchView.sourceControlContains, read-only and allocation-free:
    // whether a press at this logical client point belongs to the source
    // (true without a shown frame): a source button under it, disabled or
    // deploying cards included, through the hit filter; the navigation
    // scroll viewport, whose gaps between cards belong to it; its scroll
    // indicators while rows are hidden; the given industry logo node. Any
    // other press is the native host's (SystemHUDView.mouseDown).
    bool sourceControlAt(core::Point,std::string_view logoNodeID={},bool includeViewport=true)const;
    // HUDSourceWatchView industry logo (EndfieldText / EndfieldTextGlow under
    // MiddleDecoNode): refreshIndustryLogo styles both nodes on every frame,
    // the glow at .78 of the logo's opacity. A click flickers the logo for
    // .46 s on the source frame clock (opacity .22 over [.05,.09), .38 over
    // [.20,.25), otherwise 1). Reduce Motion accepts the click and keeps it
    // steady. Concealment, closing and reopening end a flicker.
    void setLogoNodes(std::string mainNodeID,std::string glowNodeID);
    // flickerIndustryLogo: while input is enabled and the HUD is visible.
    bool flickerLogo(double time);
    bool logoFlickering()const noexcept;
    float logoOpacity()const noexcept; // the industry logo's applied opacity (glow: x .78)
    // industryLogoContains / industryLogoPolygon: the logo node's projected
    // quad in the current frame (logical client coordinates, unclipped).
    bool logoContains(core::Point)const;
    std::optional<core::Rect> logoFrame()const;
    std::optional<std::string_view> pressed()const noexcept;
    const std::map<std::string,std::uint64_t,std::less<>>& actions()const noexcept;
    const WatchSessionFrame* currentFrame()const noexcept;
    source::SourceWatchFrameStats frameStats()const noexcept;
    WatchSessionStats stats()const noexcept;
private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
} // namespace endfield::app
