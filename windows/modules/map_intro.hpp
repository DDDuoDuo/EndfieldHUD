#pragma once
#include "modules/hud_design_page.hpp"

namespace endfield::modules {
// Shared Operation/OEM cover. The content behind the scan is already in
// place. Only compositor tracks run while it opens, and skipping is atomic.
class MapIntro final {
public:
    static constexpr double reveal=1.6, buildTime=1.3, marks=2.7, end=3.5;
    void build(design::Page&,design::Environment&,std::string uplink,std::string commence,std::string caption);
    void play(double delay);
    bool active() const;
    bool skip();
private:
    design::Environment* env_{};
    design::Layer *root_{}, *cover_{}, *crt_{}, *loader_{}, *signal_{}, *commence_{}, *ticks_{}, *scan_{};
    std::optional<double> start_, skipped_;
};
} // namespace endfield::modules
