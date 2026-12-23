#include "native/watch_presentation.hpp"
#include <algorithm>
#include <unordered_map>
#include <cmath>
#include <stdexcept>

namespace endfield::native {
namespace {
using Batch=core::source::SourceWatchBatch;
void need(bool value,const char*message){if(!value)throw std::invalid_argument(message);}
SourceImageGeometryView image(const Batch&batch){const auto&m=batch.geometry->mesh;return {m.positions,m.uv,m.indices};}
std::string identity(const Batch&batch){return "watch:"+batch.stateID;}
}
WatchMaterialPresentation::WatchMaterialPresentation(SourceScene&scene):scene_(&scene){}
std::array<float,4> WatchMaterialPresentation::vertexTint(std::array<float,4> c,bool enabled,const std::optional<std::array<float,3>>& accent)noexcept{
    // HUDSourceDesktopAccent.replacingYellow: alpha and authored intensity are
    // independent; neutral artwork never becomes an accent-colored silhouette.
    if(!enabled||!accent||!std::isfinite(c[0])||!std::isfinite(c[1])||!std::isfinite(c[2])||
        !std::isfinite((*accent)[0])||!std::isfinite((*accent)[1])||!std::isfinite((*accent)[2])||
        !(c[0]>0&&c[1]>=c[0]*.25f&&c[1]<=c[0]*1.1f&&c[2]>=0&&c[2]<std::min(c[0],c[1])*.5f))return c;
    const float intensity=std::max(c[0],c[1]);for(unsigned i=0;i<3;++i)c[i]=(*accent)[i]*intensity;return c;
}
bool WatchMaterialPresentation::Signature::matches(const Batch& b)const{
    if(stateID!=b.stateID||sourceNodeID!=b.sourceNodeID||mesh!=b.sourceMesh||material!=b.material||
       appliesAccent!=b.appliesDesktopAccent||image!=(b.geometry!=nullptr)||textures!=b.textureOverrides||
       uniforms.size()!=b.uniformOverrides.size())return false;
    std::size_t u{};
    for(const auto&[name,value]:b.uniformOverrides){
        if(uniforms[u].first!=name||uniforms[u].second!=value.size())return false;
        ++u;
    }
    return true;
}
bool WatchMaterialPresentation::matchVisibleSlots(std::span<const Batch>batches){
    // Opening and closing hide individual layers. An ordered subset of the
    // installed passes needs visibility changes only. A new layer, a reorder
    // or any resource/schema change still goes through full assembly.
    if(!stats_.structuralCommits||batches.size()>signature_.size())return false;
    visibleSlots_.clear();
    std::size_t slot{};
    for(const auto&batch:batches){
        while(slot<signature_.size()&&signature_[slot].stateID!=batch.stateID)++slot;
        if(slot==signature_.size()||!signature_[slot].matches(batch))return false;
        visibleSlots_.push_back(slot++);
    }
    return true;
}
const SourceBatchTemplate& WatchMaterialPresentation::prototype(const Batch&batch)const{
    const SourceBatchTemplate*fallback{};
    for(const auto&t:scene_->templates()){
        if(t.material!=batch.material||!t.logicalMetadataComplete)continue;
        if(!batch.geometry&&t.originalState.sourceMesh!=batch.sourceMesh)continue;
        bool compatible=true;
        for(const auto&required:t.originalState.uniformOverrides){const auto found=batch.uniformOverrides.find(required.name);
            if(found==batch.uniformOverrides.end()||found->second.size()!=required.value.size()){compatible=false;break;}}
        if(!compatible)continue;
        for(const auto&[name,value]:batch.uniformOverrides){bool found=false;
            for(const auto&pass:t.passes)for(const auto&buffer:pass.buffers)for(const auto&field:buffer.fields)if(field.name==name){found=true;if(field.components!=value.size())compatible=false;}
            if(!found)for(const auto&original:t.originalState.uniformOverrides)if(original.name==name){found=original.value.size()==value.size();break;}
            if(!found||!compatible){compatible=false;break;}}
        if(!compatible)continue;
        for(const auto&[name,texture]:batch.textureOverrides){(void)texture;bool found=false;
            for(const auto&pass:t.passes)for(const auto&binding:pass.textures)found|=binding.name==name;
            if(!found){compatible=false;break;}}
        if(!compatible)continue;
        if(t.originalState.sourceNodeID==batch.sourceNodeID&&t.originalState.sourceMesh==batch.sourceMesh)return t;
        if(!fallback)fallback=&t;
    }
    if(!fallback)throw std::invalid_argument("Missing exact prepared source material/mesh template: "+batch.material+" / "+batch.sourceMesh);
    return *fallback;
}
void WatchMaterialPresentation::writeState(SourceBatchState&state,const Batch&batch,const SourceFrameParameters&params){
    state.world=batch.world;state.vertexColor=vertexTint(batch.color,batch.appliesDesktopAccent,params.desktopAccentLinear);state.visible=true;
    need(state.uniformOverrides.size()==batch.uniformOverrides.size(),"Source presentation uniform shape changed");std::size_t index=0;
    for(const auto&[name,value]:batch.uniformOverrides){auto&u=state.uniformOverrides[index++];need(u.name==name&&u.value.size()==value.size(),"Source presentation uniform schema changed");std::copy(value.begin(),value.end(),u.value.begin());}
}
void WatchMaterialPresentation::update(const core::source::SourceWatchFrame&frame,const SourceFrameParameters&params){
    const auto&batches=frame.batches;
    if(!matchVisibleSlots(batches)){
        std::vector<SourceAssembledBatch> submitted;submitted.reserve(batches.size());
        std::vector<Signature> nextSignature;nextSignature.reserve(batches.size());
        // Entrance/exit curves hide individual layers in different frames.
        // Reuse exact templates and already packed vertices for their siblings.
        std::unordered_map<std::string_view,std::size_t> previous;
        previous.reserve(signature_.size());
        for(std::size_t i=0;i<signature_.size();++i)previous.emplace(signature_[i].stateID,i);
        for(const auto&batch:batches){
            const auto prior=previous.find(batch.stateID);
            const bool retained=prior!=previous.end() && signature_[prior->second].matches(batch);
            SourceAssembledBatch out;
            out.stateID=identity(batch);
            out.prototypeID=retained?signature_[prior->second].prototypeID:prototype(batch).id;
            out.appliesDesktopAccent=batch.appliesDesktopAccent;
            out.state.sourceNodeID=batch.sourceNodeID;out.state.sourceMesh=batch.sourceMesh;out.state.material=batch.material;
            Signature signature{batch.stateID,batch.sourceNodeID,batch.sourceMesh,batch.material,batch.appliesDesktopAccent,{},batch.textureOverrides,batch.geometry!=nullptr,out.prototypeID};
            for(const auto&[name,value]:batch.uniformOverrides){out.state.uniformOverrides.push_back({name,value});signature.uniforms.emplace_back(name,value.size());}
            writeState(out.state,batch,params);
            if(batch.geometry && (!retained || geometryRevisions_[prior->second]!=batch.geometry->revision))
                out.imageGeometry=image(batch);
            for(const auto&[name,texture]:batch.textureOverrides)out.textureOverrides.push_back({name,texture});
            submitted.push_back(std::move(out));nextSignature.push_back(std::move(signature));
        }
        scene_->assembleFrame(submitted,params);
        signature_=std::move(nextSignature);states_.assign(scene_->batches().begin(),scene_->batches().end());frameSlots_.clear();geometryRevisions_.clear();
        frameSlots_.reserve(batches.size());visibleSlots_.reserve(batches.size());geometryRevisions_.reserve(batches.size());const auto ids=scene_->stateIDs();
        std::unordered_map<std::string_view,std::size_t> slots;
        slots.reserve(ids.size());
        for(std::size_t n=0;n<ids.size();++n)slots.emplace(ids[n],n);
        for(std::size_t n=0;n<batches.size();++n){
            const auto i=slots.find(submitted[n].stateID);
            need(i!=slots.end(),"Committed source identity is missing");
            frameSlots_.push_back(i->second);
            geometryRevisions_.push_back(batches[n].geometry?batches[n].geometry->revision:0);
        }
        ++stats_.structuralCommits;
    }else{
        // Retained inactive slots remain hidden; the exact original draw order
        // is fixed until structure changes. Strings and value storage persist.
        for(auto&s:states_)s.visible=false;
        for(std::size_t i=0;i<batches.size();++i){
            const auto&batch=batches[i];const auto slot=visibleSlots_[i],stateIndex=frameSlots_[slot];
            writeState(states_[stateIndex],batch,params);
            if(batch.geometry&&geometryRevisions_[slot]!=batch.geometry->revision){
                scene_->updateGeometry(scene_->stateIDs()[stateIndex],image(batch));geometryRevisions_[slot]=batch.geometry->revision;++stats_.geometryUpdates;
            }
        }
        scene_->update(states_,params);
    }
    ++stats_.frames;
}
WatchLabelPresentation::WatchLabelPresentation(core::source::NativeLabelPlan&plan,LayerScene&layers):plan_(&plan),layers_(&layers){
    buttons_.resize(plan.buttonIDs().size());masks_.resize(buttons_.size());for(auto&m:masks_)m.reserve(core::source::NativeLabelPlan::maximumButtonMasks);
    placements_.reserve(plan.bindings().size());drawMasks_.resize(plan.bindings().size());priorBounds_.resize(plan.bindings().size());changedBounds_.reserve(plan.bindings().size());
    for(std::size_t i=0;i<plan.bindings().size();++i){const auto surface=layers.surfaceIndex(plan.bindings()[i].surfaceID);need(surface.has_value(),"Source native label has no retained local surface");drawMasks_[i].reserve(8);placements_.push_back({*surface,{},0,{}});}
    sceneRevision_=layers.contentRevision();
}
bool WatchLabelPresentation::update(const core::source::SourceWatchFrame&frame,const core::source::CameraFrame&camera,const core::Rect&viewport,std::span<const WatchButtonAvailability>availability){
    if(sceneRevision_!=layers_->contentRevision()){
        // A language/icon content revision may reorder local surfaces. Resolve
        // the complete binding set before replacing any cached numeric index.
        std::vector<std::size_t> rebound;rebound.reserve(placements_.size());
        for(const auto&binding:plan_->bindings()){const auto index=layers_->surfaceIndex(binding.surfaceID);need(index.has_value(),"Source native label is missing after a content revision");rebound.push_back(*index);}
        for(std::size_t i=0;i<rebound.size();++i)placements_[i].surface=rebound[i];
        sceneRevision_=layers_->contentRevision();initialized_=false;
    }
    for(std::size_t i=0;i<buttons_.size();++i){const auto&id=plan_->buttonIDs()[i];const auto action=std::find_if(availability.begin(),availability.end(),[&](const auto&a){return a.buttonID==id;});
        const auto hit=std::find_if(frame.hits.begin(),frame.hits.end(),[&](const auto&h){return h.buttonID==id;});auto&m=masks_[i];m.clear();
        if(hit!=frame.hits.end()){need(hit->masks.size()<=core::source::NativeLabelPlan::maximumButtonMasks,"Source button has too many mask ancestors");for(const auto&mask:hit->masks)m.push_back({mask.rect,mask.world});}
        buttons_[i]={action!=availability.end()&&action->enabled,hit!=frame.hits.end(),action!=availability.end()&&action->expandFileShelfCaption,m};
        // Arrange on HUD: the button's own hit (its graphic's, else its first) as drawn.
        const auto own=std::find_if(frame.hits.begin(),frame.hits.end(),[&](const auto&h){return h.buttonID==id&&h.graphicID==id;});
        const auto outline=own!=frame.hits.end()?own:hit;
        buttons_[i].arrangeMark=action!=availability.end()&&action->arrangeMark;buttons_[i].liftedMark=action!=availability.end()&&action->liftedMark;
        buttons_[i].raised=action!=availability.end()&&action->raised;
        buttons_[i].outline=outline!=frame.hits.end()?std::optional<core::source::NativeClipPlane>(core::source::NativeClipPlane{outline->rect,outline->world}):std::nullopt;
    }
    changedBounds_.clear();const bool changed=plan_->update(frame.resolved,frame.inheritedAlpha,buttons_,camera,viewport);
    if(!changed&&initialized_)return false;
    const auto source=plan_->placements();
    for(std::size_t i=0;i<source.size();++i){const auto&s=source[i];auto&p=placements_[i];auto&m=drawMasks_[i];m.clear();for(const auto&mask:s.masks)m.push_back({mask.worldToLocal,mask.bounds,0,mask.exclude});p.world=s.world;p.opacity=s.opacity;p.masks=m;
        if(!initialized_||priorBounds_[i]!=s.contentBounds){priorBounds_[i]=s.contentBounds;changedBounds_.push_back(i);}
    }
    layers_->setPlacements(placements_);initialized_=true;return true;
}
void WatchLabelPresentation::present(Renderer&renderer){layers_->present(renderer);}
namespace {
constexpr std::array<Vertex,4> arrangeQuad{{{{0,0,0},{0,0}},{{1,0,0},{1,0}},{{1,1,0},{1,1}},{{0,1,0},{0,1}}}};
constexpr std::array<std::uint32_t,6> arrangeIndices{0,1,2,0,2,3};
constexpr const char* arrangeMesh="watch.arrange.quad";
}
WatchArrangeMarks::WatchArrangeMarks(std::size_t maximumMarks){
    draws_.resize(maximumMarks*rectangles);
    for(std::size_t n=0;n<draws_.size();++n){auto&d=draws_[n];d.sourceID="watch.arrange."+std::to_string(n);d.meshID=arrangeMesh;d.opacity=0;d.masks.reserve(8);}
}
bool WatchArrangeMarks::update(std::span<const core::source::NativeArrangeMark> marks,std::span<const std::array<core::Rect,rectangles>> rects,std::array<float,4> tint){
    need(rects.size()==marks.size(),"Every arrange mark needs its rectangles");
    bool changed=false;std::size_t n=0;
    for(std::size_t k=0;k<marks.size()&&n+rectangles<=draws_.size();++k){const auto&mark=marks[k];
        for(const auto&r:rects[k]){auto&d=draws_[n++];if(!(r.width>0&&r.height>0)){changed|=d.opacity!=0;d.opacity=0;continue;}
            const auto world=mark.world*core::Matrix4::translation(r.x,r.y)*core::Matrix4::scale(r.width,r.height);
            const float opacity=std::clamp(mark.opacity,0.f,1.f);
            bool same=d.world==world&&d.opacity==opacity&&d.linearTint==tint&&d.masks.size()==mark.masks.size();
            for(std::size_t m=0;same&&m<mark.masks.size();++m)same=d.masks[m].worldToLocal==mark.masks[m].worldToLocal&&d.masks[m].bounds==mark.masks[m].bounds&&d.masks[m].exclude==mark.masks[m].exclude;
            if(same)continue;changed=true;d.world=world;d.opacity=opacity;d.linearTint=tint;
            d.masks.clear();for(const auto&mask:mark.masks)d.masks.push_back({mask.worldToLocal,mask.bounds,0,mask.exclude});}
    }
    shown_=n/rectangles;
    for(;n<draws_.size();++n){auto&d=draws_[n];if(d.opacity!=0){d.opacity=0;changed=true;}}
    return changed;
}
bool WatchArrangeMarks::upload(Renderer&renderer){
    need(!resourceOwner_||resourceOwner_==&renderer,"Arrange marks belong to another renderer");
    if(resourceOwner_)return false;const bool uploaded=renderer.setMesh(arrangeMesh,1,{arrangeQuad,arrangeIndices});resourceOwner_=&renderer;return uploaded;
}
bool WatchArrangeMarks::releaseResources(Renderer&renderer){
    need(!resourceOwner_||resourceOwner_==&renderer,"Arrange marks belong to another renderer");
    if(!resourceOwner_)return true;if(!renderer.stats().initialized||renderer.removeMesh(arrangeMesh)){resourceOwner_=nullptr;return true;}return false;
}
} // namespace endfield::native
