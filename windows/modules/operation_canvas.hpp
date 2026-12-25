#pragma once
#include "modules/hud_design_page.hpp"
#include "modules/hud_design_badges.hpp"
#include "modules/operation_gpu.hpp"
#include "modules/map_intro.hpp"
#include <array>

namespace endfield::modules {
// The disc, country view and assignment inspector all share a single Rust
// camera. Selection is UI-only. Persistence and scoring live in OperationState.
class OperationCanvas final : public design::Canvas {
public:
    OperationCanvas(design::Context&, OperationOptions);
    bool ready() const noexcept { return bool(state_); }
    hud_terra_camera_t camera() const noexcept { return camera_; }
    std::uint32_t heldMask() const noexcept { return state_ ? state_->heldMask() : 0; }
    bool cameraFramePending() const noexcept { return cameraPending_; }
    bool ownsFocus() const;
    std::optional<double> focusDeadline(double now) const;
    bool wakeFocus(double now);

    void buildPage(design::Page&) override;
    void didActivate() override;
    void didInstall(design::Page&) override { updatePulses(); }
    void recordingModeChanged() override;
    using Canvas::playEntrance;
    void playEntrance(design::Point, double now, double delay) override;
    void willEndInteraction() override;
    void willLeave() override;
    void didDeactivate() override;
    void suspendInput() override;
    void reduceMotionChanged() override;
    bool interceptKey(const design::KeyInput&) override;
    bool interceptPointerDown(design::Point, const design::PointerInput&) override;
    bool handleRightPointerDown(design::Point) override;
    void handlePointerMoved(std::optional<design::Point>) override;
    std::optional<design::Cursor> cursor(std::optional<design::Point>) const override;
    std::optional<double> nextWakeTime(double) const override;
    void wake(double) override;
    bool briefingActive() const noexcept { return briefing_.has_value(); }
    bool introActive() const { return intro_.active(); }
    bool capturesPointer() const override { return briefingActive() || Canvas::capturesPointer(); }
    bool capturesKeys() const override { return briefingActive(); }
    design::Rect hitBounds() const override;
    bool inputLocked() const override { return Canvas::inputLocked() || drag_ || markDrag_ || rowDrag_ || briefing_; }
    bool handlePointerDown(design::Point, const design::PointerInput&) override;
    void handlePointerDragged(design::Point) override;
    void handlePointerUp(design::Point) override;
    bool handleScroll(design::Point, design::Point) override;
    bool handleMagnify(design::Point, double) override;
    bool handleKey(const design::KeyInput&) override;
    void accessibilityItems(std::vector<design::AccessibilityItem>&) const override;
    bool accessibilityAction(std::string_view) override;

private:
    using Json = OperationState::Json;
    enum class Edit { none, create, rename };
    struct Focus { std::string id, label; std::uint64_t session; };
    struct Marker {
        std::size_t index;
        hud_point_t world, stored;
        design::Layer* layer;
        std::string label;
        design::Point offset{};
        design::Layer* cap{};
        design::Layer* pulse{};
    };
    struct PlaceLabel { hud_point_t world; design::Layer* layer; };
    struct MarkDrag {
        std::size_t marker;
        hud_point_t start, press, origin, current;
        bool moved{};
    };
    struct Flight { hud_terra_camera_t from; double start, duration; std::optional<std::size_t> previous; };
    struct FogChange { std::uint32_t held; bool shown; double start; };
    struct Briefing {
        double start, opening, shot, overview, end;
        std::vector<std::string> items;
        design::Layer *root{}, *scene{}, *headline{}, *timer{};
        std::vector<design::Layer*> tags;
        using Tile=operation_gpu::Tile;
        double radius{};
        std::shared_ptr<const std::vector<Tile>> tiles;
        std::vector<Tile> sites;
    };
    std::shared_ptr<int> lifetime_=std::make_shared<int>();
    bool archiving_{};
    void requestCycle();
    void finishCycle(std::string document,std::optional<std::string> category,bool saved);
    void pickDeadline(const design::Control&);
    void dragRow(std::size_t,design::DragGrip::Phase,design::Point);
    std::vector<design::DragGrip*> grips_;
    std::vector<design::Layer*> rows_;
    design::ScrollArea* list_{};
    std::optional<design::ListReorder> rowDrag_;
    design::Point rowGrab_{};
    std::array<std::uint8_t,8> rowParents_{};
    hud_operation_drag_t drop_{};
    std::vector<design::Layer*> dropRings_,dropCorners_;
    MapIntro intro_{core::Module::map};
    std::optional<Flight> flight_;
    std::optional<double> foldDeadline_;
    std::optional<FogChange> fogChange_;
    std::optional<Briefing> briefing_;
    std::optional<std::size_t> framedCountry_, hover_, pressedCountry_, pressedAssignment_;
    std::uint64_t briefingRevision_{};
    double nextFrame_{};
    bool cameraPending_{};
    void requestCameraFrame();
    OperationOptions options_;
    std::unique_ptr<OperationState> state_;
    std::optional<std::size_t> country_, assignment_, operation_;
    bool unlocking_{}, showFog_{true}, folded_{}, cleared_{};
    Edit edit_{};
    struct Draft {
        std::string title,date,codename,duration;
        std::optional<std::size_t> sector;
        std::array<std::string,8> operations;
    } draft_;
    std::vector<design::TextField*> draftFields_;
    void nextDraftField(std::size_t);
    void pickSector(const design::Control&);
    std::optional<Focus> focus_;
    design::Layer *surface_{}, *clock_{};
    design::Rect panel_{};
    hud_terra_camera_t camera_{{600, 800}, .62, 0};
    hud_terra_country_limit_t limit_{};
    const hud_terra_country_limit_t* limit() const { return country_ ? &limit_ : nullptr; }
    std::optional<hud_terra_drag_t> drag_;
    std::optional<MarkDrag> markDrag_;
    std::vector<hud_terra_tag_t> tags_;
    std::vector<Marker> markers_;
    std::vector<PlaceLabel> places_;
    std::vector<hud_terra_label_t> labels_;
    std::vector<hud_terra_pin_t> pins_;
    operation_gpu::Survey survey_;
    struct RasterKey {
        double x, y, zoom;
        std::optional<std::size_t> country,home;
        std::uint32_t held, cloudy, prior;
        float dissolve,countryAlpha,tilt;
        bool flat;
        core::Language language;
        operation_gpu::Survey survey;
        operation_gpu::Opening opening;
        bool operator==(const RasterKey&) const = default;
    };
    std::optional<RasterKey> painted_;
    std::uint64_t revision_{};
    design::Layer *route_{}, *outline_{}, *panelLayer_{};
    struct Location {
        design::Layer *block{}, *nameGroup{}, *name{}, *shadow{}, *symbol{};
        std::array<design::Chip*,3> chips{};
        std::optional<std::size_t> shown;
    } location_;

    hud_point_t routeOrigin_{};
    double routeScale_{};
    void buildRoute();
    void buildSurface(design::Page&);
    void buildLabels(design::Page&, design::Layer&);
    void buildTag(design::Page&,Marker&,bool selected);
    void buildPin(design::Page&,Marker&);
    struct Player {
        hud_point_t world{};
        design::Layer* mark{};
        std::array<design::Layer*,2> waves{};
    } player_;
    void updatePulses(bool stop=false);
    void drawSurface();
    void drawTerrain(hud_terra_camera_t shown);
    std::optional<double> introFrame_;
    double frameInterval() const { return options_.lowPower && options_.lowPower() ? 1./30 : 1./60; }
    void frame(double duration=.9);
    void startFlight(hud_terra_camera_t previous,double duration);
    hud_terra_camera_t presentationCamera(double time) const;
    void land();
    void changeFog();
    void toggleList();
    void updateLocation();
    std::optional<std::size_t> nearestHeld() const;
    void switchLocation(int direction=1);
    void cancelDrag();
    std::optional<std::size_t> pick(hud_point_t) const;
    void hover(std::optional<std::size_t>);
    void beginBriefing();
    void buildBriefing(design::Page&);
    void drawBriefing(double time);
    bool skipPresentation();
    void finishBriefing();
    void buildFocusBar(design::Page&);
    void zoom(design::Point, double, bool continuous=false);
    bool terrain(design::Point) const;
    void select(std::size_t);
    std::string sectorName(std::size_t) const;
    static constexpr double demoScale = MapIntro::demoScale;
    static constexpr double rowGap = 3 * demoScale;
    static CalendarDay due(const Json&);
    struct Panel;
    void buildList(design::Page&);
    void buildPanel(design::Page&, bool opening);
    void buildForm(Panel&);
    void buildRows(Panel&);
    void buildChecklist(Panel&);
    void buildPicker(Panel&, bool enabled);
    std::optional<design::ImageSource> emblem(std::string_view sector,bool dark=false) const;
    bool apply(Json::Object);
    Json::Object command(std::string verb) const;
    const Json& assignment() const;
    const Json& operation() const;
    void back();
    void begin(Edit);
    void save();
    void remove(std::optional<std::size_t> fromList = {});
    bool deployable() const;
    WorkModeController* ownedTimer() const;
    void reconcileFocus();
    void endFocus();
    void toggleFocus();
    WorkModeController* timer() const { return options_.workMode ? options_.workMode() : nullptr; }
};
} // namespace endfield::modules
