#include "modules/map_intro.hpp"
#include <initializer_list>
#include <cmath>

namespace endfield::modules {
namespace d=design;
namespace {
constexpr double side=d::centreBackdropRadius*2;
constexpr double loaderStart=.38, fill=.95, commenceStart=1.15;
}

void MapIntro::build(d::Page& page,d::Environment& env,std::string uplink,std::string commence,std::string caption) {
    env_=&env;
    const auto layer=[&](d::Layer& parent,const char* id,d::Rect bounds) {
        auto& item=page.makeLayer(std::string("map.intro.")+id);
        item.setFrame(bounds);
        item.setAnimatable();
        parent.add(item);
        return &item;
    };
    const auto centre=d::centreBackdropCentre;
    root_=layer(page.layer(),"cover",{centre.x-side/2,centre.y-side/2,side,side});
    root_->setValue(d::Channel::opacity,0);
    const d::Rect disc{0,0,side,side};
    cover_=layer(*root_,"black",disc);
    cover_->setContent(d::shape("map.intro.disc",disc,d::PathBuilder{}.ellipse(disc),d::black(.97)));
    crt_=layer(*root_,"crt",{150,429,560,2});
    crt_->setContent(d::solid("map.intro.line",{0,0,560,2},d::white(1)));
    crt_->setValue(d::Channel::opacity,0);
    loader_=layer(*root_,"loader",{265,382,330,96});
    loader_->setValue(d::Channel::opacity,0);
    d::PathBuilder brackets;
    for (const double x : {50.,280.}) {
        const auto inner=x+(x<165 ? 14 : -14);
        brackets.move({inner,1}).line({x,1}).line({x,43}).line({inner,43});
    }
    d::StrokeStyle lines;
    lines.width=1.5;
    const auto ink=env.palette.yellow();
    loader_->setContent(d::shape("map.intro.brackets",{0,0,330,96},brackets,{},ink,lines));
    auto& bars=page.makeLayer("map.intro.bars");
    bars.setFrame({70,4,190,36});
    d::PathBuilder stripes;
    for (int i=0;i<10;++i) {
        const auto x=double(i)*19;
        stripes.move({x,0}).line({x+17,36});
    }
    lines.width=2;
    bars.setContent(d::shape("map.intro.stripes",{0,0,190,36},stripes,{},ink,lines));
    loader_->add(bars);
    auto& plate=page.makeLayer("map.intro.plate");
    plate.setFrame({62,54,206,22});
    plate.setContent(d::bordered("map.intro.border",{0,0,206,22},{},ink));
    loader_->add(plate);
    const auto style=d::type::chip().sized(9).colored(ink);
    const auto message=[&](std::string id,std::string value) {
        auto& text=d::makeText(page.builder(),std::move(id),std::move(value),style,{65,58,200,14},d::TextAlignment::center);
        text.setAnimatable();
        loader_->add(text);
        return &text;
    };
    signal_=message("map.intro.uplink",std::move(uplink));
    commence_=message("map.intro.commence",std::move(commence));
    signal_->setValue(d::Channel::opacity,0);
    ticks_=layer(*loader_,"progress",{62,82,206,5});
    d::PathBuilder ticks;
    for (int i=0;i<30;++i) ticks.rect({double(i)*7,0,1.5,5});
    ticks_->setContent(d::shape("map.intro.ticks",{0,0,206,5},ticks,ink));
    loader_->add(d::makeText(page.builder(),"map.intro.caption",std::move(caption),style.sized(7).colored(d::white(.8)),
                              {0,91,330,11},d::TextAlignment::center));
    scan_=layer(*root_,"scan",{0,side/2,side,3});
    scan_->setContent(d::solid("map.intro.scanline",{0,0,side,3},ink));
    scan_->setValue(d::Channel::opacity,0);
    if (active()) play(*start_-env.now);
}

bool MapIntro::active() const {
    return start_ && env_ && env_->now < *start_+end;
}

bool MapIntro::skip() {
    if (!start_) return false;
    const bool wasActive=active();
    skipped_=start_;
    start_.reset();
    d::motion::removeMotion(*root_,{});
    root_->setValue(d::Channel::opacity,0);
    return wasActive;
}

void MapIntro::play(double delay) {
    if (!env_ || !root_ || env_->reduceMotion || delay<=-end) return;
    const double start=env_->now+delay;
    if (skipped_ && std::abs(*skipped_-start)<.0001) return;
    start_=start;
    const auto clock=env_->clock();
    using C=d::Channel;
    const auto effect=[&](d::Layer* layer,C channel,std::initializer_list<double> values,double duration,double at) {
        d::motion::keyframes(*layer,channel,{values.begin(),values.size()},{},duration,clock,d::easing::linear,1,false,delay+at);
    };
    effect(crt_,C::opacity,{1,1,0},.5,0);
    d::motion::wipe(*crt_,d::WipeOrigin::centerX,.26,clock,d::easing::snap,delay);
    effect(loader_,C::opacity,{0,1,.4,1,1,0},reveal-loaderStart,loaderStart);
    effect(signal_,C::opacity,{1,0},.05,commenceStart-.05);
    effect(commence_,C::opacity,{0,1},.05,commenceStart);
    d::motion::wipe(*ticks_,d::WipeOrigin::left,fill,clock,d::easing::linear,delay+loaderStart);
    // Keep the scan independent of the fading black cover.
    effect(root_,C::opacity,{1,1,0},.22,reveal+buildTime-.22);
    effect(cover_,C::opacity,{1,0},.35,reveal);
    cover_->setValue(C::opacity,0);
    effect(scan_,C::translateY,{side/2,0,-side/2},buildTime,reveal);
    effect(scan_,C::scaleX,{.01,.78,.97,.97,.78,.01},buildTime,reveal);
    effect(scan_,C::opacity,{0,1,1,1,1,0},buildTime,reveal);
}
} // namespace endfield::modules
