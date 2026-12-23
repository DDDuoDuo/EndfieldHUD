#pragma once
#include "modules/hud_design_page.hpp"
#include "modules/operation_state.hpp"

namespace endfield::modules {
// The disc, country view and assignment inspector all share a single Rust
// camera. Selection is UI-only. Persistence and scoring live in OperationState.
class OperationCanvas final : public design::Canvas {
public:
    OperationCanvas(design::Context&, OperationOptions);
    bool ready() const noexcept { return bool(state_); }
    hud_terra_camera_t camera() const noexcept { return camera_; }
    std::uint32_t heldMask() const noexcept { return state_ ? state_->heldMask() : 0; }
    bool ownsFocus() const;
    std::optional<double> focusDeadline(double now) const;
    bool wakeFocus(double now);

    void buildPage(design::Page&) override;
    void didActivate() override;
    void recordingModeChanged() override;
    void willEndInteraction() override { drag_.reset(); }
    design::Rect hitBounds() const override;
    bool inputLocked() const override { return Canvas::inputLocked() || drag_.has_value(); }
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
    enum class Edit { none, create, rename, deadline, addOperation, addItem };
    struct Focus { std::string id, label; std::uint64_t session; };
    struct Marker {
        std::size_t index;
        hud_point_t world;
        design::Layer* layer;
        std::string label;
    };
    OperationOptions options_;
    std::unique_ptr<OperationState> state_;
    std::optional<std::size_t> country_, assignment_, operation_;
    bool unlocking_{}, showFog_{true}, folded_{}, cleared_{};
    Edit edit_{};
    std::string draft_, date_, codename_;
    std::optional<Focus> focus_;
    design::Layer *surface_{}, *clock_{}, *zoomText_{};
    design::Rect panel_{};
    hud_terra_camera_t camera_{{600, 800}, .62, 0};
    hud_terra_country_limit_t limit_{};
    const hud_terra_country_limit_t* limit() const { return country_ ? &limit_ : nullptr; }
    std::optional<hud_terra_drag_t> drag_;
    std::vector<Marker> markers_;
    std::vector<hud_terra_label_t> labels_;
    std::vector<hud_terra_pin_t> pins_;
    struct RasterKey {
        double x, y, zoom;
        std::optional<std::size_t> country;
        std::uint32_t mask;
        unsigned side;
        bool fog;
        bool operator==(const RasterKey&) const = default;
    };
    std::optional<RasterKey> painted_;
    std::uint64_t revision_{};
    design::Layer* route_{};

    void buildSurface(design::Page&);
    void drawSurface();
    void frame();
    void zoom(design::Point, double);
    bool terrain(design::Point) const;
    void select(std::size_t);
    std::string sectorName(std::size_t) const;
    void buildPanel(design::Page&);
    bool apply(Json::Object);
    Json::Object command(std::string verb) const;
    const Json& assignment() const;
    const Json& operation() const;
    void back();
    void begin(Edit);
    void save();
    void remove();
    void reorder(const design::Control& anchor);
    bool deployable() const;
    WorkModeController* ownedTimer() const;
    void reconcileFocus();
    void endFocus();
    void toggleFocus();
    WorkModeController* timer() const { return options_.workMode ? options_.workMode() : nullptr; }
};
} // namespace endfield::modules
