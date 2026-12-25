#include "modules/map_intro.hpp"
#include "modules/charge_badge.hpp"
#include "core/localization.hpp"
#include <algorithm>
#include <bit>
#include <cmath>
#include <numbers>
#include <limits>

namespace endfield::modules {
namespace d=design;
namespace {
using C=d::Channel;
constexpr double ds=MapIntro::demoScale;
constexpr double side=d::centreBackdropRadius*2;
constexpr double loaderStart=.38, fill=.95, commenceStart=1.15, coverFade=.35;
constexpr double outlineFade=.6, travel=1, stripePitch=19*ds;
constexpr double pass=commenceStart-loaderStart, carry=fill-pass;
}

// A page replaced while the data loads must resume the same showing.
// A detached incoming page may prepare the artwork without starting its clock.
void MapIntro::build(d::Page& page,d::Layer& disc,Targets targets,Outcome state,bool prepare) {
    page_=&page;
    disc_=&disc;
    root_=nullptr;
    const bool changed=(inPlace_ || buildStart_) && !targets_.view.empty() && targets_.view!=targets.view;
    targets_=std::move(targets);
    outcome_=state;
    const auto& env=page.builder().env;
    if (changed || !active() || (env.reduceMotion && state==Outcome::loaded) ||
        (buildStart_ && state!=Outcome::loaded)) {
        start_.reset();
        buildStart_.reset();
        if (prepare && !env.reduceMotion) makeLayers();
        return;
    }
    if (!buildStart_ && state==Outcome::loaded)
        buildStart_=std::max(*start_,env.now-commenceStart);
    makeLayers();
    animate();
}

void MapIntro::makeLayers() {
    auto& page=*page_;
    auto& env=page.builder().env;
    const auto layer=[&](d::Layer& parent,const char* id,d::Rect bounds,bool animated=true) {
        auto& item=page.makeLayer(std::string("map.intro.")+id);
        item.setFrame(bounds);
        if (animated) item.setAnimatable();
        parent.add(item);
        return &item;
    };
    const bool oem=module_==core::Module::oem;
    const auto text=[&](std::string_view en,std::string_view zh) {return core::localized(en,zh,env.language);};
    // Both maps composite the intro with the terrain under one disc mask.
    const auto bounds=d::localBounds(*disc_);
    root_=layer(*disc_,"host",bounds);
    root_->setPartRoot(true);
    root_->setValue(C::opacity,0);
    const auto scale=overviewZoom*ds;
    const auto width=side+2*overrun*scale,height=scanHeight*scale;
    scan_=layer(*root_,"scan",{(side-width)/2,-height/2,width,height});
    const std::array light{d::white(0),d::white(.9),d::white(0)};
    scanInk_=layer(*scan_,"scanline",d::localBounds(*scan_));
    scanInk_->setContent(d::gradient(scanInk_->id(),d::localBounds(*scanInk_),light,{},{0,.5},{1,.5}));
    scanInk_->setValue(C::opacity,0);

    cover_=layer(*root_,"cover",bounds);
    d::setBackground(*cover_,d::black(1));
    cover_->setValue(C::opacity,0);
    const auto centred=[](double w,double h)->d::Rect {return {(side-w*ds)/2,(side-h*ds)/2,w*ds,h*ds};};
    crt_=layer(*cover_,"crt",centred(560,2));
    d::setBackground(*crt_,d::white(1));
    crt_->setValue(C::opacity,0);

    loader_=layer(*cover_,"loader",centred(330,96));
    signal_=layer(*loader_,"signal",d::localBounds(*loader_));
    const auto bars=layer(*signal_,"bars",{70*ds,4*ds,190*ds,36*ds});
    bars->setMasksToBounds(true);
    stripes_=layer(*bars,"stripes",{-2*stripePitch,0,bars->bounds().width+4*stripePitch,bars->bounds().height});
    d::setPath(*stripes_,d::hazardBands(stripes_->bounds(),stripePitch,2*ds,1/std::tan(std::numbers::pi/3)),d::white(.85));
    const auto fade=layer(*bars,"barsFade",d::localBounds(*bars),false);
    const std::array colors{d::black(1),d::black(0),d::black(0),d::black(1)};
    const std::array stops{0.,.2,.8,1.};
    fade->setContent(d::gradient(fade->id(),d::localBounds(*fade),colors,stops,{0,.5},{1,.5}));
    d::PathBuilder brackets;
    for (const double x:{50*ds,loader_->bounds().width-50*ds}) {
        const auto inner=x+(x<loader_->bounds().width/2 ? 14*ds : -14*ds);
        brackets.move({inner,0}).line({x,0}).line({x,42*ds}).line({inner,42*ds});
    }
    const auto ink=d::fixed::onDarkTag;
    const auto edges=layer(*signal_,"brackets",d::localBounds(*signal_),false);
    edges->setContent(d::shape(edges->id(),d::localBounds(*edges),brackets,{},ink,{1.5*ds}));
    auto* plate=layer(*signal_,"plate",{62*ds,54*ds,206*ds,22*ds});
    d::setBorder(*plate,{},d::white(.7),1);
    const d::TextStyle style{9*ds,d::FontWeight::bold,ink,1,.3,true};
    const auto message=[&](const char* name,std::string value) {
        auto& line=d::makeText(page.builder(),std::string("map.intro.")+name,std::move(value),style,
            {0,(plate->bounds().height-style.size)/2,plate->bounds().width,style.size},d::TextAlignment::center);
        line.setAnimatable();
        plate->add(line);
        return &line;
    };
    uplink_=message("uplink",text("ESTABLISHING UPLINK","正在建立连接"));
    commence_=message("commence",oem?text("COMMENCE SURVEY","开始勘测"):text("COMMENCE BRIEFING","开始任务简报"));
    failure_=oem?message("failed",text("UPLINK FAILED","连接失败")):nullptr;
    ticks_=layer(*signal_,"ticks",{62*ds,82*ds,206*ds,5*ds});
    d::setPath(*ticks_,d::tickLadder(ticks_->bounds().width,ticks_->bounds().height,7*ds,1.5*ds),d::white(.55));
    const d::TextStyle captionStyle{6.5*ds,d::FontWeight::regular,env.palette.onSurface(true).token(d::ThemeToken::steel),1,.2,true};
    const auto caption=oem?text("TALOS_II_CARTOGRAPHY / SURVEY NET","塔卫二测绘 / 勘测网络"):
                           text("TERRA_CARTOGRAPHY / SURVEY NET","泰拉测绘 / 勘测网络");
    const auto rect=plate->frame();
    signal_->add(d::makeText(page.builder(),"map.intro.caption",caption,captionStyle,
                             {rect.x,92*ds,rect.width*.8,captionStyle.size}));
    // Eleven fixed text frames, switched by compositor tracks. No text
    // measurement, content change, or frame callback as the number advances.
    const d::TextStyle count{7.5*ds,d::FontWeight::bold,env.palette.yellow(),1,.2,false,true};
    const auto countWidth=std::ceil(env.text.width("000",count));
    const d::Rect box{rect.x+rect.width-countWidth,92*ds,countWidth,env.text.metrics(count).height};
    for (std::size_t n=0;n<counts_.size();++n) {
        auto value=std::to_string(1000+n*100/countSteps).substr(1);
        auto& label=d::makeText(page.builder(),"map.intro.count."+value,value,count,box);
        label.setAnimatable();
        signal_->add(label);
        counts_[n]=&label;
    }
}

bool MapIntro::active() const {
    return start_ && (!buildStart_ || page_->builder().env.now<*buildStart_+end);
}

bool MapIntro::holdsEntrance() const {
    return opening() && (!buildStart_ || page_->builder().env.now<*buildStart_+marks);
}

bool MapIntro::skip(bool keepWaiting) {
    if (!start_) return false;
    if (holdsEntrance() && !targets_.controls.empty()) {
        for (auto* row:targets_.controls) {
            row->removeMotion(d::MotionSlot::hold);
            row->removeMotion(d::MotionSlot::enter);
        }
        // If the header is already in, only the waiting rows need an
        // entrance. Otherwise the page will play its regular stagger.
        if (keepWaiting && !holdsHeader()) d::motion::stagger(targets_.controls,{},page_->builder().env.clock());
    }
    if (keepWaiting && !buildStart_) {
        // A press ends the opening once. Keep the running plate and count
        // over the empty map while the user can already operate the chrome.
        if (inPlace_) return false;
        inPlace_=true;
        return true;
    }
    const bool wasActive=active();
    start_.reset();
    buildStart_.reset();
    d::motion::removeMotion(*root_,{});
    root_->setValue(C::opacity,0);
    if (targets_.picture) d::motion::removeWipe(*targets_.picture);
    for (auto* l:targets_.outlines) l->removeMotion(d::MotionSlot::effect);
    for (auto* l:targets_.markers) l->removeMotion(d::MotionSlot::effect);
    return wasActive;
}

void MapIntro::play(double start,d::Point offset) {
    if (!page_ || page_->builder().env.reduceMotion) return;
    if (start_) skip();
    inPlace_=false;
    fadeIn_=0;
    offset_=offset;
    start_=start;
    if (outcome_==Outcome::loaded) buildStart_=start;
    if (!root_) makeLayers();
    animate();
}

void MapIntro::showInPlace(double fade) {
    if (!page_ || outcome_==Outcome::loaded) return;
    if (start_) skip();
    inPlace_=true;
    fadeIn_=fade;
    start_=page_->builder().env.now+fade-loaderStart;
    if (!root_) makeLayers();
    animate();
}

// A 3D view becomes ready when it publishes its first frame, without
// replacing the page. Continue the already running loader at that instant.
void MapIntro::loaded() {
    if (!loading()) return;
    outcome_=Outcome::loaded;
    if (!start_ || buildStart_) return;
    if (page_->builder().env.reduceMotion) { skip(); return; }
    buildStart_=std::max(*start_,page_->builder().env.now-commenceStart);
    d::motion::removeMotion(*root_,{});
    animate();
}

void MapIntro::animate() {
    const auto clock=page_->builder().env.clock();
    const bool failed=outcome_==Outcome::failed;
    // The still form has no timeline, CRT, tick fill, or scan. It goes
    // away on the first usable frame, including a page-less 3D update.
    root_->setValue(C::opacity,clock.reduceMotion?1:0);
    cover_->setValue(C::opacity,clock.reduceMotion?1:0);
    ticks_->setValue(C::opacity,clock.reduceMotion?0:1);
    loader_->setValue(C::opacity,buildStart_?0:1);
    if (clock.reduceMotion) {
        uplink_->setValue(C::opacity,failed?0:1);
        commence_->setValue(C::opacity,0);
        if (failure_) failure_->setValue(C::opacity,failed?1:0);
        for (auto* frame:counts_) frame->setValue(C::opacity,frame==counts_.front()?1:0);
        return;
    }
    if (!inPlace_ && !targets_.controls.empty()) {
        if (buildStart_) {
            for (auto* row:targets_.controls) row->removeMotion(d::MotionSlot::hold);
            d::motion::stagger(targets_.controls,offset_,clock,*buildStart_+marks-clock.now);
        } else {
            for (auto* row:targets_.controls) d::motion::hold(*row);
        }
    }
    const double delay=*start_-clock.now;
    const double hold=buildStart_ ? *buildStart_-*start_+reveal : std::numeric_limits<double>::infinity();
    const auto constant=[&](d::Layer& target,double value,double duration,double at) {
        const std::array values{value,value};
        d::motion::keyframes(target,C::opacity,values,{},duration,clock,d::easing::linear,1,false,delay+at);
    };
    constant(*root_,1,hold+buildTime,0);
    if (buildStart_) {
        const std::array opacity{1.,0.};
        d::motion::keyframes(*cover_,C::opacity,opacity,{},coverFade,clock,d::easing::linear,1,false,delay+hold);
    } else constant(*cover_,1,hold,0);
    if (fadeIn_>0) {
        auto fadeClock=clock;
        fadeClock.now=*start_+loaderStart-fadeIn_;
        d::motion::crossFade(*cover_,nullptr,fadeIn_,fadeClock);
        cover_->setValue(C::opacity,0); // the hold and reveal own visibility after the fade
    } else {
        const std::array flash{1.,1.,0.},visible{0.,.55,1.};
        d::motion::wipe(*crt_,d::WipeOrigin::centerX,d::duration::bandIn,clock,d::easing::snap,delay);
        d::motion::keyframes(*crt_,C::opacity,flash,visible,.5,clock,d::easing::linear,1,false,delay);
    }
    if (buildStart_) {
        // The discrete plate includes the reveal key itself. The moving
        // scan then shows through the fading black cover.
        const double span=hold+coverFade;
        const std::array show{0.,0.,1.,1.,0.,0.};
        const std::array times{0.,loaderStart/span,loaderStart/span,hold/span,hold/span,1.};
        d::motion::keyframes(*loader_,C::opacity,show,times,span,clock,d::easing::linear,1,false,delay);
    } else constant(*loader_,0,loaderStart,0);
    // Same additive deployment dropout as the HUD charge badge.
    const auto flicker=deploymentFlickerSequence(true,{},0,std::bit_cast<std::uint64_t>(*start_));
    for (std::size_t i=1;i+3<flicker.count;i+=4) {
        const auto begin=flicker.keyTimes[i],span=flicker.keyTimes[i+3]-begin;
        const std::array times{0.,(flicker.keyTimes[i+1]-begin)/span,(flicker.keyTimes[i+2]-begin)/span,1.};
        d::motion::keyframes(*signal_,C::opacity,{flicker.offsets.data()+i,4},times,span*flicker.duration,clock,
            d::easing::linear,1,true,delay+loaderStart+flicker.delay+begin*flicker.duration,i!=1);
    }
    const std::array move{0.,2*stripePitch};
    d::motion::keyframes(*stripes_,C::translateX,move,{},travel,clock,d::easing::linear,static_cast<float>(hold/travel),false,delay);

    const auto change=buildStart_.value_or(*start_)+commenceStart-*start_;
    const auto switchLine=[&](d::Layer& line,bool from,bool to) {
        line.setValue(C::opacity,to?1:0);
        if (from!=to) constant(line,from?1:0,change,0);
    };
    switchLine(*uplink_,true,!failed && !buildStart_);
    switchLine(*commence_,false,buildStart_.has_value());
    if (failure_) switchLine(*failure_,false,failed);

    // While waiting, repeat the first 80%. A late load carries the current
    // phase to 100 over the same remaining time as a prompt one.
    const auto elapsed=change-loaderStart;
    const bool late=buildStart_ && elapsed>pass+1.e-6;
    const auto phase=late ? std::fmod(elapsed,pass) : 0.;
    const auto fraction=phase/fill;
    const double span=late ? carry : buildStart_ ? fill : pass;
    const double from=late ? change : loaderStart;
    const double to=buildStart_ ? 1 : pass/fill;
    const double repeat=buildStart_ ? 1 : std::numeric_limits<double>::infinity();
    const std::array progress{fraction,to};
    ticks_->wipeOrigin=d::WipeOrigin::left;
    d::motion::keyframes(*ticks_,C::wipe,progress,{},span,clock,d::easing::linear,repeat,false,delay+from);
    for (std::size_t i=0;i<counts_.size();++i) {
        auto& frame=*counts_[i];
        frame.setValue(C::opacity,i==countSteps && buildStart_?1:0);
        const auto time=[&](std::size_t step) {
            return std::clamp((double(step)/double(counts_.size())-fraction)/(to-fraction),0.,1.);
        };
        const double a=time(i),b=time(i+1);
        if (b<=a) continue;
        const double initial=a==0 ? 1 : 0;
        const std::array values{initial,initial,1.,1.,0.,0.},times{0.,a,a,b,b,1.};
        d::motion::keyframes(frame,C::opacity,values,times,span,clock,d::easing::linear,repeat,false,delay+from);
    }
    if (buildStart_ && targets_.picture) playBuild(*buildStart_-clock.now);
}

void MapIntro::playBuild(double delay) {
    const auto clock=page_->builder().env.clock();
    const double at=delay+reveal;
    auto& picture=*targets_.picture;
    d::motion::wipe(picture,d::WipeOrigin::bottom,buildTime,clock,d::easing::standard,at);
    if (module_==core::Module::map) {
        // Mac sweeps a line in the tilted world. A fixed world width
        // projects as 1/W. Use that ratio to project the clock too, so
        // both the wipe and its edge stay on the plane between samples.
        const auto& lines=targets_.projected;
        const double weight=lines.back().width>0 && lines.front().width>0 ? lines.front().width/lines.back().width : 1;
        auto& wipe=picture.editTracks().slots[std::size_t(d::MotionSlot::wipe)][0];
        std::array<double,d::Track::maximumKeys> x{},y{},width{},height{};
        wipe.keys=std::uint8_t(lines.size());
        wipe.endWeight=weight;
        for (std::size_t i=0;i<lines.size();++i) {
            const auto& line=lines[i];
            x[i]=line.x-side/2;
            y[i]=line.y;
            width[i]=line.width/scan_->bounds().width;
            height[i]=line.height/scan_->bounds().height;
            wipe.values[i]=1-line.y/side;
            const double t=double(i)/double(wipe.keys-1);
            wipe.keyTimes[i]=wipe.projectProgress(t);
        }
        d::motion::keyframes(*scan_,C::translateX,x,wipe.keyTimes,buildTime,clock,d::easing::standard,1,false,at);
        d::motion::keyframes(*scan_,C::translateY,y,wipe.keyTimes,buildTime,clock,d::easing::standard,1,false,at);
        d::motion::keyframes(*scan_,C::scaleX,width,wipe.keyTimes,buildTime,clock,d::easing::standard,1,false,at);
        d::motion::keyframes(*scan_,C::scaleY,height,wipe.keyTimes,buildTime,clock,d::easing::standard,1,false,at);
        for (auto& axis:scan_->editTracks().slots[std::size_t(d::MotionSlot::effect)]) axis.endWeight=weight;
    } else {
        const std::array y{side,0.};
        d::motion::keyframes(*scan_,C::translateY,y,{},buildTime,clock,d::easing::standard,1,false,at);
    }
    const std::array shine{1.,1.,0.},times{0.,.9,1.};
    d::motion::keyframes(*scanInk_,C::opacity,shine,times,buildTime,clock,d::easing::standard,1,false,at);
    for (auto* l:targets_.outlines) {
        const std::array alpha{0.,l->value(C::opacity)};
        d::motion::keyframes(*l,C::opacity,alpha,{},outlineFade,clock,d::easing::linear,1,false,delay+outlines);
    }
    int index=0;
    for (auto* l:targets_.markers) {
        const std::array alpha{0.,l->value(C::opacity)};
        d::motion::keyframes(*l,C::opacity,alpha,{},d::duration::entrance,clock,d::easing::standard,1,false,
                             delay+marks+d::staggerDelay(index++));
    }
}
} // namespace endfield::modules
