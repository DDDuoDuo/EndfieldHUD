#pragma once

#include "modules/hud_design_page.hpp"
#include "modules/oem_data.hpp"
#include "modules/oem_live.hpp"
#include "modules/oem_3d.hpp"

namespace endfield::native { class LayerRasterizer; }

namespace endfield::modules {

// The service owns the release and image cache. A HUD session owns the
// selected region, camera and card. Only OEM progress goes into the archive.
class OEMCanvas final : public design::Canvas {
public:
    OEMCanvas(design::Context&, OEMData&, native::LayerRasterizer&, std::filesystem::path progressFile = {},
              std::function<void(std::string_view)> openURL = {});
    ~OEMCanvas() override;
    void setLive(OEMLiveHooks);
    void liveChanged();
    using Canvas::playEntrance;
    void playEntrance(design::Point offset,double now,double delay) override;
    void playPageEntrance(design::Point offset,double delay) override;
    bool interceptKey(const design::KeyInput&) override;
    void reduceMotionChanged() override;
    void recordingModeChanged() override;
    void dataChanged(); // UI thread, after OEMData::poll
    void show(double now) override;
    void buildPage(design::Page&) override;
    void didActivate() override;
    void didDeactivate() override;
    void resetSession() override;
    void willLeave() override;
    design::Rect hitBounds() const override;
    bool inputLocked() const override;
    bool cameraFramePending() const noexcept;
    bool handleKey(const design::KeyInput&) override;
    void handlePointerMoved(std::optional<design::Point>) override;
    bool interceptPointerDown(design::Point, const design::PointerInput&) override;
    bool handlePointerDown(design::Point, const design::PointerInput&) override;
    void handlePointerDragged(design::Point) override;
    void handlePointerUp(design::Point) override;
    bool handleScroll(design::Point, design::Point) override;
    bool handleMagnify(design::Point, double) override;
    std::optional<design::Cursor> cursor(std::optional<design::Point>) const override;
    void accessibilityItems(std::vector<design::AccessibilityItem>&) const override;
    bool accessibilityAction(std::string_view) override;
    std::optional<double> nextWakeTime(double) const override;
    void wake(double time) override;

private:
    struct State;
    std::unique_ptr<State> state_;
    void chooseRegion(std::size_t);
    void chooseFloor(std::size_t);
    void jumpTo(std::size_t);
    void mapChanged();
    void selectView(std::string);
    bool skipIntro();
    void syncModel();
    void requestFrame();
    void displayModel();
    void chooseTier(int,bool reset = false);
    void enterArea(std::string);
    void follow(bool);
    void locate();
    void updatePlayer();
    void drawTiles();
    void updateMarkers();
    void drawMarkers();
    void updateRoutes();
    void drawRoutes(double time);
    void updateControlIcons();
    void setFilters(const std::vector<std::string>& keys,bool layer,bool visible);
    void buildStrips(design::Page&);
    void togglePanel();
    void buildPanel(design::Page&);
    void buildCard(design::Page&, std::size_t);
    void closeCard();
    std::string pointStatus(const std::string& id) const;
    void changeFilters();
    void activateMarker(std::size_t group, std::size_t point);
    void activatePoint(std::size_t, bool tick = false);
    bool onTerrain(design::Point) const;
    void zoom(design::Point at, double factor);
    void moved();
    void scheduleSave();
    void save();
};
} // namespace endfield::modules
