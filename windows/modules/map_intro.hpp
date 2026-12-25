#pragma once
#include "modules/hud_design_page.hpp"

namespace endfield::modules {
// Shared MapIntro cover. The page owns the layers, which are rebound on
// each build while the current showing keeps its timing and load state.
class MapIntro final {
public:
    static constexpr double reveal=1.6, buildTime=1.3, outlines=2.3, marks=2.7, end=3.5;
    static constexpr double demoScale=design::centreBackdropRadius*2/850;
    static constexpr double overrun=40, scanHeight=3, overviewZoom=.62;
    enum class Outcome { loading, loaded, failed };
    struct Targets {
        design::Layer* picture{};
        std::string view; // OEM view the loader is waiting for, once known
        std::vector<design::Layer*> outlines, markers;
        std::span<design::Layer* const> controls; // OEM rows that wait for the first frame
        // A flat disc for OEM. Terra supplies the projections of the moving
        // world line in disc coordinates, including its perspective scale.
        struct Line { double x,y,width,height; };
        std::array<Line,design::Track::maximumKeys> projected{};
    };

    explicit MapIntro(core::Module module) : module_(module) {}
    void build(design::Page&, design::Layer& disc, Targets, Outcome = Outcome::loaded, bool prepare=false);
    void play(double start, design::Point offset={});
    void showInPlace(double fade);
    bool loading() const { return outcome_==Outcome::loading; }
    bool failed() const { return outcome_==Outcome::failed; }
    void loaded();
    bool active() const;
    bool opening() const { return !inPlace_ && active(); }
    bool holdsHeader() const { return opening() && page_->builder().env.now<*start_+marks; }
    bool holdsEntrance() const;
    bool skip(bool keepWaiting=false);
private:
    core::Module module_;
    design::Page* page_{};
    design::Layer *disc_{}, *root_{}, *cover_{}, *crt_{}, *loader_{}, *signal_{}, *stripes_{},
                  *uplink_{}, *commence_{}, *failure_{}, *ticks_{}, *scan_{}, *scanInk_{};
    static constexpr std::size_t countSteps=10;
    std::array<design::Layer*,countSteps+1> counts_{};
    Targets targets_;
    Outcome outcome_{};
    std::optional<double> start_, buildStart_;
    design::Point offset_{};
    bool inPlace_{};
    double fadeIn_{};
    void makeLayers();
    void animate();
    void playBuild(double delay);
};
} // namespace endfield::modules
