#include "app/rim_cues.hpp"
#include "app/source_watch_session.hpp"
#include "modules/hud_design_nodes.hpp"
#include <algorithm>
#include <stdexcept>

namespace endfield::app {
namespace design=modules::design;

void RimCues::prepare(){
    if(scene_.report().surfaces)return;
    using namespace design;
    constexpr auto face=metric::rimThumb,coreSize=SliderThumb::coreFor(face),tick=metric::rimTickSize;
    constexpr auto cut=metric::rimThumbCut,width=face.width+2*cut;
    PartBuilder part("rim.cues");
    for(const auto kind:source::rimKinds){
        const std::string id=kind==source::RimKind::volume?"rim.volume":"rim.brightness";
        for(std::size_t i=0;i<tickSlots;++i){
            part.add(solid(id+".tick."+std::to_string(i),{0,0,tick.width,tick.height},fixed::sliderTick),SurfaceRole::animated);
        }
        // Rasterize backing, face and core as one surface, so a dimmed or
        // flickering meter attenuates a single opaque slider thumb.
        auto thumb=solid(id+".thumb",{0,0,width,face.height},fixed::nearBlack);
        addChildren(thumb,{solid(id+".face",{cut,0,face.width,face.height},fixed::lightFace),
            solid(id+".core",{(width-coreSize.width)/2,(face.height-coreSize.height)/2,coreSize.width,coreSize.height},fixed::nearBlack)});
        part.add(std::move(thumb),SurfaceRole::animated);
    }
    scene_.load(part.finish().layers,{});
    if(scene_.report().surfaces!=placements_.size())throw std::runtime_error("Incomplete source rim cue scene");
    for(std::size_t i=0;i<placements_.size();++i){
        placements_[i].surface=i;
        placements_[i].opacity=0;
    }
    scene_.setPlacements(placements_);
}

void RimCues::update(const RimCueFrame& frame){
    const bool visible=std::any_of(frame.meters.begin(),frame.meters.end(),[](const auto& meter){return meter.opacity>0;});
    // Keep the twenty tiny static textures bound when the ring fades away.
    // Transparent draws are culled by the renderer until the next reveal.
    if(!visible && !shown_)return;
    shown_=visible;
    prepare();
    std::size_t slot=0;
    for(const auto& meter:frame.meters){
        const auto end=slot+tickSlots;
        const auto fade=meter.tickFade*meter.opacity;
        if(fade>0)for(const auto& tick:meter.ticks){
            const auto alpha=source::RimMeters::tickOpacity((tick.fraction-meter.fraction)*meter.spacingCount);
            if(alpha<=0)continue;
            if(slot==end)break;
            auto& target=placements_[slot++];
            target.world=meter.plane*tick.local;
            target.opacity=fade*alpha;
        }
        while(slot<end)placements_[slot++].opacity=0;
        auto& thumb=placements_[slot++];
        thumb.world=meter.plane*meter.thumb;
        thumb.opacity=meter.opacity;
    }
    scene_.setPlacements(placements_);
}
} // namespace endfield::app
