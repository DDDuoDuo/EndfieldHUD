#include "app/source_watch_session.hpp"
#include "core/source_native_labels.hpp"
#include "core/source_desktop_chrome.hpp"
#include "modules/hud_design_motion.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <stdexcept>
#include <utility>

namespace endfield::app {
using namespace core;
using namespace source;
namespace design=modules::design;
namespace {
void need(bool value,const char*message){if(!value)throw std::invalid_argument(message);}
bool finite(Point p){return std::isfinite(p.x)&&std::isfinite(p.y);}
bool flag(const Json&v,bool fallback){return v.isBool()?v.boolean():v.isNumber()?v.number()!=0:fallback;}
bool valid(const WatchSessionSettings&s){return std::isfinite(s.parallax)&&std::isfinite(s.perspective)&&std::isfinite(s.hudScale)&&s.hudScale>0&&std::isfinite(s.hudOffset[0])&&std::isfinite(s.hudOffset[1]);}
bool valid(const WatchSessionEnvironment&e){return std::isfinite(e.viewport[0])&&std::isfinite(e.viewport[1])&&e.viewport[0]>=0&&e.viewport[1]>=0&&(!e.pointer||finite(*e.pointer));}
std::string_view trim(std::string_view value){constexpr std::string_view whitespace=" \t\n\r\f\v";const auto start=value.find_first_not_of(whitespace);if(start==value.npos)return {};return value.substr(start,value.find_last_not_of(whitespace)-start+1);}
// HUDSourceWatchView.clipPolygon: Sutherland-Hodgman against a convex clip
// polygon of either winding, in fixed storage (a convex quad clipped by k
// half-planes has at most 4+k vertices).
struct Polygon {std::array<Point,32> p{};std::size_t n{};bool overflow{};void push(Point v){if(n<p.size())p[n++]=v;else overflow=true;}};
void clipPolygon(Polygon&subject,const Polygon&clip){
    if(clip.n<3){subject.n=0;return;}
    double area=0;for(std::size_t i=0;i<clip.n;++i){const auto a=clip.p[i],b=clip.p[(i+1)%clip.n];area+=a.x*b.y-b.x*a.y;}
    const double orientation=area>=0?1:-1;
    const auto cross=[](Point a,Point b,Point q){return (b.x-a.x)*(q.y-a.y)-(b.y-a.y)*(q.x-a.x);};
    for(std::size_t i=0;i<clip.n;++i){
        const auto a=clip.p[i],b=clip.p[(i+1)%clip.n];const Polygon input=subject;subject.n=0;
        if(!input.n)return;auto previous=input.p[input.n-1];double previousDistance=orientation*cross(a,b,previous);
        for(std::size_t k=0;k<input.n;++k){const auto current=input.p[k];const double distance=orientation*cross(a,b,current);
            if((distance>=0)!=(previousDistance>=0)){const double fraction=previousDistance/(previousDistance-distance);
                subject.push({previous.x+(current.x-previous.x)*fraction,previous.y+(current.y-previous.y)*fraction});}
            if(distance>=0)subject.push(current);previous=current;previousDistance=distance;}
    }
}
bool projectQuad(Polygon&out,const SourceRect&rect,const Matrix4&world,const Matrix4&vp,const Rect&viewport){
    out.n=0;for(const auto&corner:rect.corners()){const auto p=projectNativePoint(corner,world,vp,viewport);if(!p)return false;out.push(*p);}return true;
}
std::optional<Rect> quadBounds(const Polygon&quad){
    double x0=INFINITY,y0=INFINITY,x1=-INFINITY,y1=-INFINITY;
    for(std::size_t n=0;n<quad.n;++n){x0=std::min(x0,quad.p[n].x);y0=std::min(y0,quad.p[n].y);x1=std::max(x1,quad.p[n].x);y1=std::max(y1,quad.p[n].y);}
    if(!(x1-x0>0)||!(y1-y0>0))return {};return Rect{x0,y0,x1-x0,y1-y0};
}

struct RimCueState {
    Rect box,pressBox;
    std::vector<RimCueFrame::Tick> ticks;
    double spacingCount{};
    bool emphasized{};
    design::Track growth,fade;
    double value(const design::Track& track,double time)const{
        return track.active(time)?track.sample(time):double(emphasized);
    }
    void emphasize(bool next,double time,bool snap){
        if(snap){growth={};fade={};}
        else if(next!=emphasized){
            growth=design::Track::basic(value(growth,time),double(next),time,design::duration::thumb,design::easing::ease);
            fade=design::Track::basic(value(fade,time),double(next),time,design::duration::hover,design::easing::ease);
        }
        emphasized=next;
    }
    // Local x follows the rail, y goes inwards. Growth around the outer
    // edge leaves its position unchanged, like HUDSliderThumb(anchor: .5,0).
    static Matrix4 turn(const RimMeters::Cue&cue,double units,double width,double inset){
        const Matrix4 axes{{cue.along.x,cue.along.y,0,0, cue.inward.x,cue.inward.y,0,0,
                            0,0,1,0, cue.point.x,cue.point.y,0,1}};
        return axes*Matrix4::scale(units,units)*Matrix4::translation(-width/2,inset);
    }
    void prepare(const RimMeters&meters,RimKind kind,double units){
        using namespace design::metric;
        box=meters.bounds(kind,(rimTickInset+rimTickSize.height)*units);
        pressBox=meters.bounds(kind,rimPressMargin*units);
        spacingCount=meters.arcLength(kind)/(rimTickSpacing*units);
        const auto count=std::lround(spacingCount);
        for(long i=1;i<count;++i){
            const auto fraction=double(i)/double(count);
            const auto cue=meters.cue(kind,fraction*SliderRange::percent().maximum);
            ticks.push_back({fraction,turn(cue,units,rimTickSize.width,rimTickInset)});
        }
    }
    std::optional<Matrix4> plane(const Matrix4&world,const Matrix4&vp,const Rect&viewport)const{
        const auto x=box.x+box.width,y=box.y+box.height;
        const std::array<Point,4> corners{{{x,y},{box.x,y},{box.x,box.y},{x,box.y}}};
        std::array<Point,4> projected;
        for(std::size_t i=0;i<corners.size();++i){
            const auto p=projectNativePoint({corners[i].x,corners[i].y,0},world,vp,viewport);
            if(!p)return {};
            projected[i]=*p;
        }
        const auto a=projected[0],b=projected[1],d=projected[3];
        if(std::abs((b.x-a.x)*(d.y-a.y)-(b.y-a.y)*(d.x-a.x))<=.001)return {};
        return nativeProjectiveTextTransform(projected,{box.width,box.height})
              *Matrix4::translation(x,y)*Matrix4::scale(-1,-1);
    }
};
bool redDot(std::string_view name){if(name.size()<6)return false;name.remove_prefix(name.size()-6);constexpr std::string_view target="reddot";for(unsigned i=0;i<6;++i){const auto c=static_cast<unsigned char>(name[i]);if((c>='A'&&c<='Z'?c+32:c)!=static_cast<unsigned char>(target[i]))return false;}return true;}
}
struct SourceWatchSession::Impl {
    const SceneDefinition& scene;const MountedLayoutDocument& document;const SourceCamera& cameraModel;const SourceWatchFrameResources& resources;
    WatchAnimation animation;VisibilityClock playback;DesktopAmbientMotion ambient;GyroMotion gyro,levelMotion;ButtonAnimation buttons;SelectableColor selectable;DesktopHoverFeedback hoverFeedback;
    SourceWatchFrameBuilder builder;SourceDesktopFrameSettings baseSettings,appliedSettings;WatchSessionSettings settings;WatchSessionEnvironment environment;
    WatchSessionNavigation navigationInput;std::unique_ptr<DesktopNavigationLayout> navigation;bool hasNavigation{};
    std::map<std::string,std::uint64_t,std::less<>> actions;
    struct Click {bool interactable{};double cooldown{};std::optional<double> accepted;};
    std::map<std::string_view,Click,std::less<>> clicks;
    std::vector<std::pair<std::string_view,std::string_view>> animatorButtons;
    std::vector<std::string_view> availableButtons,hiddenDecorations,scrollIndicators,counterRolledIDs;
    std::vector<std::string> levelKeptIDs;
    std::optional<std::string> centerNodeID;
    struct RestingCenterCache {Vec2 viewport{};std::optional<SourceCamera::RestingCenter> value;};
    std::optional<RestingCenterCache> restingCenterCache;

    std::optional<RimMeters> rim;
    RimReadings readings;
    double rimUnits{};
    std::vector<double> restingAlpha;
    std::array<RimCueState,2> cues;
    // Resolve only after a provider has a reading. The reference camera,
    // authored rail spacing and inherited opacity at rest are immutable.
    void prepareRim(){
        if(!centerNodeID)return;
        constexpr Vec2 reference{desktopReferenceViewport.width,desktopReferenceViewport.height};
        const auto center=cameraModel.restingCenter(scene,animation,*centerNodeID,reference);
        if(!center||!center->pixelsPerUnit||!(*center->pixelsPerUnit>0))return;
        rim=RimMeters::resolve(scene,document);
        if(!rim)return;
        rimUnits=rim->unitsPerPoint(*center->pixelsPerUnit);
        for(const auto kind:rimKinds)cues[static_cast<unsigned>(kind)].prepare(*rim,kind,rimUnits);
        SourceCanvasPlan canvas(scene,document,0);
        canvas.updateAlpha(animation.pose(animation.entrance().lastKeyTime,{},{},cameraModel.layout(reference).canvasSize));
        const auto alpha=canvas.inheritedAlpha();
        restingAlpha.assign(alpha.begin(),alpha.end());
    }
    const ResolvedNode* ring()const{
        return rim&&hasFrame&&!hidden?&rendered.sourceFrame->resolved[rim->ringIndex()]:nullptr;
    }
    void updateCues(double time){
        const auto* node=ring();if(!node||(!readings.volume&&!readings.brightness))return;
        const auto world=rendered.camera.worldRoot*node->worldMatrix;
        const auto vp=rendered.camera.projection*rendered.camera.view;
        for(const auto kind:rimKinds)if(const auto& reading=readings[kind]){
            const auto index=static_cast<unsigned>(kind);
            const auto& state=cues[index];
            const auto plane=state.plane(world,vp,viewport());if(!plane)continue;
            const auto cue=rim->cue(kind,reading->percent);
            const auto rest=restingAlpha[cue.rail];
            const auto alpha=rest>0?std::clamp(rendered.sourceFrame->inheritedAlpha[cue.rail]/rest,0.,1.):0.;
            const auto scale=std::lerp(1.,design::SliderThumb::growth,state.value(state.growth,time));
            constexpr auto face=design::metric::rimThumb;
            constexpr auto width=face.width+2*design::metric::rimThumbCut;
            auto& out=rendered.rimCues.meters[index];
            out.plane=*plane;
            out.thumb=state.turn(cue,rimUnits,width,-face.height/2)*Matrix4::scale(1,scale);
            out.opacity=static_cast<float>(alpha*(reading->dimmed?design::fixed::disabledOpacity:1.));
            out.tickFade=static_cast<float>(state.value(state.fade,time));
            out.fraction=RimMeters::share(reading->percent);
            out.spacingCount=state.spacingCount;
            out.ticks=state.ticks;
        }
    }
    bool rimAnimating(double time)const{
        for(const auto kind:rimKinds)if(readings[kind]){
            const auto& cue=cues[static_cast<unsigned>(kind)];
            if(cue.growth.running(time)||cue.fade.running(time))return true;
        }
        return false;
    }
    std::optional<Vec2> levelSwingViewport;
    std::optional<Quaternion> levelSwingTurn;
    std::optional<SourceCamera::LevelSwing> levelSwing;
    bool snapLevelOnNextSample{};
    // HUDSourceWatchView.desktopScrollIndicatorIDs: [0] up (-1), [1] down (1),
    // and desktopScrollIndicatorState (both dimmed before the first frame).
    std::array<std::string_view,2> indicatorIDs{};std::array<bool,2> indicatorEnabled{};
    DesktopScrollMotion scrollMotion;double scrollPosition{1};std::optional<double> bindingPosition;
    struct NavigationDrag {Point start;Projection plane;double lastLocalY{},hiddenLength{};bool active{};};
    std::optional<NavigationDrag> navigationDrag;
    // Arrange on HUD: the right-hand source buttons (RightBottomNode), the
    // dragged tile and the tiles sliding to their slots, the button holding
    // the dragged tile (held hovered), and the list position the last frame
    // drew under it.
    std::set<std::string_view,std::less<>> rightButtons;
    DesktopArrangeMotion arrange;std::optional<std::string_view> arrangeButton;
    std::optional<double> arrangeDrawnPosition;bool arrangeScrolled{};
    // This frame's placements, kept so a steady frame allocates nothing (an
    // MSVC map holds a node even while empty).
    SourceWatchFrameBuilder::TilePlacements arrangePlacements;
    void cancelDrag(double time){if(navigationDrag&&navigationDrag->active){scrollMotion.gesture(0,navigationDrag->hiddenLength,time,GesturePhase::ended,GesturePhase::none,settings.reduceMotion);scrollPosition=scrollMotion.position();}navigationDrag.reset();}

    bool input{},hidden{true};std::optional<double> clock,heldTime;
    std::uint64_t lifecycleToken{},poseGeneration{},buttonGeneration{};std::optional<std::uint64_t> completion;std::optional<Vec2> poseCanvas;
    std::optional<Pose> finalPose;Pose ambientPose;
    WatchSessionFrame rendered;bool hasFrame{};
    std::optional<std::string_view> hovered,pressed;
    struct HitQuery {std::optional<Point> point;std::uint64_t revision{};bool interactive{};};
    std::optional<HitQuery> lastHit;
    HitFilter filter;WatchSessionStats stats;SourceWatchFrame scrollProbe;
    std::string logoMain,logoGlow;std::optional<double> logoStart;float logoOpacity{1};
    // refreshIndustryLogo: the glow keeps .78 of the logo's opacity.
    bool applyLogoStyles(float opacity){
        bool changed=false;
        for(const auto*id:{&logoMain,&logoGlow}){if(id->empty())continue;const float value=opacity*(id==&logoGlow?.78f:1.f);
            auto&style=appliedSettings.graphicStyles[*id];if(style.opacity!=value||style.tint){style.opacity=value;style.tint.reset();changed=true;}}
        logoOpacity=opacity;return changed;
    }
    // HUDSourceWatchView.refreshIndustryLogo(at:): .46 s, two dips.
    void refreshLogo(double time){
        float opacity=1;
        if(logoStart){const double elapsed=std::max(0.,time-*logoStart);
            if(elapsed<.46)opacity=elapsed>=.05&&elapsed<.09?.22f:elapsed>=.20&&elapsed<.25?.38f:1.f;else logoStart.reset();}
        if(applyLogoStyles(opacity))builder.setDesktopSettings(appliedSettings);
    }
    // refreshDesktopGlowStyles for the scroll indicators: the exported
    // settings froze one list position's tints, so both are written here.
    bool applyIndicatorStyles(){
        bool changed=false;
        for(std::size_t n=0;n<indicatorIDs.size();++n){if(indicatorIDs[n].empty())continue;const float tint=indicatorEnabled[n]?1.f:.32f,opacity=indicatorEnabled[n]?1.f:.65f;
            auto found=appliedSettings.graphicStyles.find(indicatorIDs[n]);if(found==appliedSettings.graphicStyles.end())found=appliedSettings.graphicStyles.emplace(std::string(indicatorIDs[n]),SourceDesktopGraphicStyle{}).first;
            auto&style=found->second;const std::array<float,3> rgb{tint,tint,tint};
            if(style.opacity!=opacity||style.tint!=rgb){style.opacity=opacity;style.tint=rgb;changed=true;}}
        return changed;
    }
    // refreshDesktopScrollIndicators, before each frame from the last one.
    void refreshIndicators(){
        bool scrollable=false;if(hasFrame){const auto&info=rendered.sourceFrame->layoutReport.scroll;scrollable=info&&info->hiddenLength>0;}
        const std::array<bool,2> next{scrollable&&scrollMotion.canScroll(-1),scrollable&&scrollMotion.canScroll(1)};
        if(next==indicatorEnabled)return;indicatorEnabled=next;if(applyIndicatorStyles())builder.setDesktopSettings(appliedSettings);
    }
    bool logoQuad(Polygon&quad)const{
        if(hidden||!hasFrame||logoMain.empty())return false;const auto*node=resolved(logoMain);if(!node||!node->activeInHierarchy||!node->rect)return false;
        return projectQuad(quad,*node->rect,rendered.camera.worldRoot*node->worldMatrix,rendered.camera.projection*rendered.camera.view,viewport())&&quad.n==4;
    }

    Impl(const SceneDefinition&s,const MountedLayoutDocument&d,const Library&library,const SourceCamera&c,const SourceWatchFrameResources&r,
        std::span<const AnimatorBinding> bindings,const Json&transitions,std::optional<DesktopHoverProfile> profile,SourceDesktopFrameSettings desktop)
        :scene(s),document(d),cameraModel(c),resources(r),animation(s,library),playback(animation.entrance().lastKeyTime,animation.exit().lastKeyTime),ambient(animation,0),gyro(c.rootRotation()),
        buttons(s,library,bindings,transitions),selectable(s,d),hoverFeedback(s,d,selectable,std::move(profile)),builder(s,d,r,desktop),baseSettings(std::move(desktop)),appliedSettings(baseSettings){
        std::set<std::string_view,std::less<>> main;
        for(const auto& b:document.buttons){const auto*n=scene.node(b.nodeID);need(n,"Missing source main-button node");main.insert(n->id);availableButtons.push_back(n->id);
            if(b.path.find("/RightBottomNode/")!=std::string::npos)rightButtons.insert(n->id);}
        for(const auto& n:scene.nodes()){
            if(!centerNodeID&&n.name=="MiddleDecoNode")centerNodeID=n.id;
            if(std::string_view(n.path).ends_with("/RightBottomNode/DecoLine/BottonLineNode"))counterRolledIDs.push_back(n.id);
            if(std::string_view(n.path).find("/WatchNode/Watch_Dot/")!=std::string_view::npos){
                if(const auto comps=document.components.find(n.id);comps!=document.components.end()){
                    for(const auto& comp:comps->second){
                        if(comp.kind()=="UIImage"&&comp.enabled()){
                            const auto sp=document.spriteByComponent.find(comp.id);
                            if(sp!=document.spriteByComponent.end()&&sp->second["name"].isString()&&sp->second["name"].string()=="ui_plus_fx"){
                                levelKeptIDs.push_back(n.id);break;
                            }
                        }
                    }
                }
            }
            if(const auto* component=document.component("UIButton",n.id)){const auto&raw=(*component)["_clickCd"];const double cooldown=raw.isNumber()?raw.number():0;
                clicks.emplace(n.id,Click{flag((*component)["m_Interactable"],true),cooldown,{}});}
            // HUDSourceWatchView.desktopScrollIndicatorIDs (the up/down deco lines).
            {const std::string_view path=n.path;if(path.find("/RightBottomNode/DecoLine/")!=path.npos&&(path.ends_with("/UpLineNode/UpLine")||path.ends_with("/BottonLineNode/BottonLine"))){
                scrollIndicators.push_back(n.id);indicatorIDs[path.ends_with("/UpLineNode/UpLine")?0:1]=n.id;}}
            const auto name=trim(n.name);bool hide=redDot(name);
            if(!hide&&(name=="LockIcon"||name=="SafeZoneIcon")){auto ancestor=n.parent;while(ancestor&&!main.contains(*ancestor))ancestor=scene.node(*ancestor)->parent;hide=ancestor.has_value();}
            if(hide)hiddenDecorations.push_back(n.id);
        }
        for(const auto& binding:bindings){const Node*n=scene.node(binding.rootID);need(n,"Missing source animator node");while(n&&!document.component("UIButton",n->id))n=n->parent?scene.node(*n->parent):nullptr;
            if(n)animatorButtons.emplace_back(scene.node(binding.rootID)->id,n->id);}
        for(const auto&channel:ambient.channels())ambientPose.transforms[channel.node].localRotation=channel.base;
        scrollProbe.hits.resize(1);scrollProbe.hits[0].buttonID="viewport";
        for(const auto&id:hoverFeedback.sideEdgeIDs())appliedSettings.graphicStyles[id].opacity=DesktopHoverFeedback::sideEdgeOpacity;
        (void)applyIndicatorStyles();
        // Material substitution for the profile highlight comes from the exact
        // exported desktop settings, never a guessed native material.
        builder.setDesktopSettings(appliedSettings);
    }
    std::optional<double> advance(double time){if(!std::isfinite(time))return {};clock=std::max(clock.value_or(time),time);return clock;}
    bool usesAmbient()const{return settings.ambientEnabled&&!settings.lowPower&&!settings.reduceMotion;}
    Rect viewport()const{return {0,0,environment.viewport[0],environment.viewport[1]};}
    void invalidatePose(){poseCanvas.reset();lastHit.reset();}
    void clearClicks(){for(auto&[id,value]:clicks){(void)id;value.accepted.reset();}}
    // `settled`: this button takes its new look at once, as under Reduce Motion.
    void updateStates(double time,std::optional<std::string_view> settled={}){
        invalidatePose();const auto tintHovered=hoverFeedback.groupedButton(hovered),tintPressed=hoverFeedback.groupedButton(pressed),tintSettled=hoverFeedback.groupedButton(settled);
        for(const auto& binding:selectable.bindings()){
            const auto desired=!binding.sourceInteractable?SelectableState::disabled:tintPressed==binding.buttonNodeID?SelectableState::pressed:tintHovered==binding.buttonNodeID?SelectableState::highlighted:SelectableState::normal;
            if(selectable.state(binding.buttonNodeID)!=desired)selectable.setState(desired,binding.buttonNodeID,time,settings.reduceMotion||(tintSettled&&*tintSettled==binding.buttonNodeID));
        }
        for(const auto&[root,button]:animatorButtons){if(buttons.state(root)==ButtonState::disabled)continue;const bool endpoint=settings.reduceMotion||(settled&&*settled==button);
            buttons.setState(pressed==button?ButtonState::pressed:hovered==button?ButtonState::highlighted:ButtonState::normal,root,time,endpoint);
            buttons.setHovered(hovered==button,root,time,endpoint);}
    }
    void cancelInput(double time,bool reset){pressed.reset();hovered.reset();clearClicks();if(reset){buttons.reset(time,settings.reduceMotion);selectable.reset(time);}updateStates(time);}
    void refreshStyles(const SelectableTints&tints){
        bool changed=false;for(const auto&[id,opacity]:hoverFeedback.opacities(tints)){auto&style=appliedSettings.graphicStyles[id];if(style.opacity!=opacity){style.opacity=opacity;changed=true;}}
        if(changed)builder.setDesktopSettings(appliedSettings);
    }
    void refreshBindings(double time,bool force=false){
        if(!hasNavigation||(!force&&bindingPosition==scrollPosition))return;bindingPosition=scrollPosition;
        auto next=navigationInput.fixedActions;
        if(navigation){const auto sample=navigation->sample(scrollPosition);for(const auto&[id,index]:sample.assignments){need(index<navigationInput.rightActions.size(),"Source navigation assignment exceeds supplied actions");next[id]=navigationInput.rightActions[index];}}
        if(!force&&next==actions)return;
        actions=std::move(next);++stats.bindingChanges;cancelInput(time,true);
        appliedSettings.hiddenNodes=baseSettings.hiddenNodes;
        for(const auto&id:navigationInput.managedButtons){if(actions.contains(id))appliedSettings.hiddenNodes.erase(id);else appliedSettings.hiddenNodes.insert(id);}
        builder.setDesktopSettings(appliedSettings);
    }
    std::optional<std::string_view> hit(Point point,bool onScreenRequired=false){
        if(!input||hidden||playback.phase()!=VisibilityPhase::visible||!hasFrame||(onScreenRequired&&!environment.onScreen)||!viewport().contains(point))return {};
        ++stats.hitQueries;const auto hit=rendered.sourceFrame->buttonAt(point,rendered.camera.projection*rendered.camera.view,viewport());
        if(!hit||(filter&&!filter(*hit,point)))return {};const auto*n=scene.node(*hit);return n?std::optional<std::string_view>(n->id):std::nullopt;
    }
    const ResolvedNode* resolved(std::string_view id)const{if(!hasFrame)return nullptr;for(const auto&n:rendered.sourceFrame->resolved)if(n.node->id==id)return &n;return nullptr;}
    std::optional<WatchActivation> perform(std::string_view id,double time,std::optional<Point> point){
        if(!input||hidden||playback.phase()!=VisibilityPhase::visible||!hasFrame)return {};
        const auto*node=resolved(id);const auto click=clicks.find(id);const auto action=actions.find(id);
        if(!node||!node->activeInHierarchy||click==clicks.end()||!click->second.interactable||action==actions.end())return {};
        const auto vp=rendered.camera.projection*rendered.camera.view;bool eligible=false;
        if(point)eligible=viewport().contains(*point)&&rendered.sourceFrame->buttonAt(*point,vp,viewport())==id;
        else for(const auto&h:rendered.sourceFrame->hits)if(h.buttonID==id){
            constexpr Vec2 probes[]{{.5,.5},{.25,.25},{.75,.25},{.25,.75},{.75,.75}};
            for(const auto&probe:probes){const auto p=projectNativePoint({h.rect.origin[0]+h.rect.size[0]*probe[0],h.rect.origin[1]+h.rect.size[1]*probe[1],0},h.world,vp,viewport());
                if(p&&viewport().contains(*p)&&rendered.sourceFrame->buttonAt(*p,vp,viewport())==id){eligible=true;break;}}
            if(eligible)break;
        }
        auto&state=click->second;if(!eligible||!std::isfinite(state.cooldown)||state.cooldown<0||(state.accepted&&!(time>*state.accepted+state.cooldown)))return {};
        state.accepted=time;return WatchActivation{node->node->id,action->second};
    }
    double unitsPerPoint(const ResolvedNode&node,const SourceRect&rect)const{
        const auto vp=rendered.camera.projection*rendered.camera.view,world=rendered.camera.worldRoot*node.worldMatrix;
        const auto first=projectNativePoint({rect.origin[0],rect.origin[1],0},world,vp,viewport()),last=projectNativePoint({rect.origin[0],rect.origin[1]+rect.size[1],0},world,vp,viewport());
        return first&&last?rect.size[1]/std::max(1.,std::hypot(last->x-first->x,last->y-first->y)):1;
    }
    bool insidePlane(Point point,const ResolvedNode&node,const SourceRect&rect){
        auto&h=scrollProbe.hits[0];h.rect=rect;h.world=rendered.camera.worldRoot*node.worldMatrix;
        return scrollProbe.buttonAt(point,rendered.camera.projection*rendered.camera.view,viewport()).has_value();
    }
    // The right-hand buttons and the actions bound to them.
    template<class F> void forRightTargets(F&&visit)const{for(const auto&[id,action]:actions)if(rightButtons.contains(id))visit(std::string_view(*rightButtons.find(id)),action);}
    std::optional<std::string_view> rightButton(std::uint64_t action)const{std::optional<std::string_view> found;forRightTargets([&](std::string_view id,std::uint64_t a){if(a==action&&!found)found=id;});return found;}
    // The right-hand button's resting place in the last frame, in the plane
    // of the list's viewport: its centre and half its outline's extent.
    struct Slot {Vec2 center,half;};
    std::optional<Slot> slot(std::string_view button)const{
        if(!hasFrame)return std::nullopt;const auto&info=rendered.sourceFrame->layoutReport.scroll;if(!info)return std::nullopt;
        const auto*plane=resolved(info->viewportID),*node=resolved(button);if(!plane||!node||!node->activeInHierarchy||!node->rect)return std::nullopt;
        auto world=node->worldMatrix;if(const auto t=rendered.sourceFrame->tileTranslations.find(button);t!=rendered.sourceFrame->tileTranslations.end())world=Matrix4::translation(-t->second[0],-t->second[1],-t->second[2])*world;
        std::optional<Vec2> low,high;
        for(const auto&corner:node->rect->corners()){const auto p=DesktopTiles::planePoint({corner[0],corner[1]},world,plane->worldMatrix);if(!p)return std::nullopt;
            low=Vec2{std::min(low?(*low)[0]:(*p)[0],(*p)[0]),std::min(low?(*low)[1]:(*p)[1],(*p)[1])};high=Vec2{std::max(high?(*high)[0]:(*p)[0],(*p)[0]),std::max(high?(*high)[1]:(*p)[1],(*p)[1])};}
        return Slot{{((*low)[0]+(*high)[0])/2,((*low)[1]+(*high)[1])/2},{((*high)[0]-(*low)[0])/2,((*high)[1]-(*low)[1])/2}};
    }
    // The list viewport's plane as drawn (the navigation drag, the edge
    // scroll and the Arrange on HUD tile unproject client points through it).
    Projection viewportPlane(const ResolvedNode&viewportNode)const{
        return Projection::viewport(rendered.camera.projection*rendered.camera.view*rendered.camera.worldRoot*viewportNode.worldMatrix,environment.viewport[0],environment.viewport[1]);
    }
    // Each frame: the bound buttons drawn away from their slots, the one drawn
    // above the others, and the dragged tile's button held hovered. Rebinding
    // (the order or the scroll changed) put every button at rest, and the
    // dragged tile can move to another button: the button holding it keeps
    // the held look at once instead of lifting again.
    void applyArrange(double time){
        const bool reduce=settings.reduceMotion;arrange.prune(time,reduce);
        auto&placements=arrangePlacements;placements.clear();std::optional<std::string_view> raised,lifted;
        if(arrange.isActive())forRightTargets([&](std::string_view button,std::uint64_t action){
            if(action==arrange.lifted()&&arrange.liftedCenter()){placements.emplace(std::string(button),DesktopTilePlacement::center(*arrange.liftedCenter()));lifted=button;}
            else if(const auto offset=arrange.offset(action,time,reduce))placements.emplace(std::string(button),DesktopTilePlacement::offset(*offset));
            if(action==arrange.raised())raised=button;});
        if(builder.desktopTilePlacements()!=placements)builder.setDesktopTilePlacements(placements);
        builder.setDesktopRaisedButton(raised);
        const bool wasHeld=arrangeButton.has_value();if(lifted!=arrangeButton){arrangeButton=lifted;lastHit.reset();}
        if(wasHeld&&lifted&&hovered!=lifted){hovered=lifted;updateStates(time,lifted);}
    }
    // keepDesktopArrangeLiftedBound: while a tile is dragged, the list scrolls
    // no further than keeps its slot bound to a pooled row.
    void keepLiftedBound(double time){
        if(!arrange.lifted()||!navigation)return;const auto&right=navigationInput.rightActions;
        const auto entry=std::find(right.begin(),right.end(),*arrange.lifted());if(entry==right.end())return;
        const auto range=navigation->positions(static_cast<std::size_t>(entry-right.begin()));if(!range)return;
        const auto sampled=std::clamp(scrollPosition,0.,1.);if(sampled>=range->first&&sampled<=range->second)return;
        scrollMotion.reset(std::clamp(sampled,range->first,range->second),time);scrollPosition=scrollMotion.position();
    }
    void applyAvailability(Pose&pose)const{for(const auto&id:availableButtons)pose.transforms[std::string(id)].active=true;for(const auto&id:hiddenDecorations)pose.transforms[std::string(id)].active=false;}
    // HUDSourceWatchView.desktopLevel (Mac 229da501 / 39838c38): the centre plane
    // turned face-on about MiddleDecoNode's resting origin, eased by the source
    // gyro's tween and landing at once under Reduce Motion, outside visible, or
    // on showStable() from concealed; null while off and back at rest (no resting
    // lookup). Cached by (viewport, turn) so settled frames allocate nothing.
    const SourceCamera::LevelSwing* desktopLevel(double time,bool reduce){
        constexpr Quaternion identityQuat{0,0,0,1};
        const bool snap=std::exchange(snapLevelOnNextSample,false);
        const bool on=settings.levelHUD;
        auto clearSwing=[&]()->const SourceCamera::LevelSwing*{levelSwing.reset();levelSwingTurn.reset();levelSwingViewport.reset();return nullptr;};
        if(!on&&!levelMotion.isAnimating()&&levelMotion.rotation(time)==identityQuat)return clearSwing();
        if(!centerNodeID)return clearSwing();
        if(!restingCenterCache||restingCenterCache->viewport!=environment.viewport){
            restingCenterCache=RestingCenterCache{environment.viewport,cameraModel.restingCenter(scene,animation,*centerNodeID,environment.viewport,levelKeptIDs)};
        }
        if(!restingCenterCache->value)return clearSwing();
        const auto&center=*restingCenterCache->value;
        (void)levelMotion.retargetRotation(on?center.level:identityQuat,time,cameraModel.gyro().duration,reduce||playback.phase()!=VisibilityPhase::visible||snap);
        levelMotion.finishIfNeeded(time);
        const auto turn=levelMotion.rotation(time);
        if(turn==identityQuat)return clearSwing();
        if(levelSwing&&levelSwingViewport==environment.viewport&&levelSwingTurn==turn)return &*levelSwing;
        levelSwing=center.swing(turn);
        levelSwingViewport=environment.viewport;
        levelSwingTurn=turn;
        return levelSwing?&*levelSwing:nullptr;
    }
    // HUDSourceWatchDocument.applyLevelHUD (Mac 229da501 / 39838c38): ease the
    // lower scroll line's authored counter-roll out by swing.share and undo the
    // HUD's turn on each floating + mark about its own origin.
    void applyLevelHUD(Pose&pose,const SourceCamera::LevelSwing&swing)const{
        constexpr Quaternion identityQuat{0,0,0,1};
        for(const auto id:counterRolledIDs){
            const auto*node=scene.node(id);
            const auto it=pose.transforms.find(id);
            std::optional<Quaternion> own;
            if(it!=pose.transforms.end()&&it->second.localRotation)own=*it->second.localRotation;
            else if(node)own=node->rotation;
            if(!own)continue;
            auto&value=pose.transforms[std::string(id)];
            if(swing.share<1.){
                const auto interp=slerpQuaternion(*own,identityQuat,swing.share);
                need(interp.has_value(),"Invalid Level HUD counter-roll interpolation");
                value.localRotation=*interp;
            }else value.localRotation=identityQuat;
        }
        for(const auto&[id,kept]:swing.keptTurns){
            const auto*node=scene.node(id);
            const auto it=pose.transforms.find(id);
            std::optional<Quaternion> own;
            if(it!=pose.transforms.end()&&it->second.localRotation)own=*it->second.localRotation;
            else if(node)own=node->rotation;
            if(!own)continue;
            const auto combined=normalizedQuaternion(multiplyQuaternion(kept,*own));
            need(combined.has_value(),"Invalid Level HUD kept-node rotation");
            pose.transforms[id].localRotation=*combined;
        }
    }
    bool makePose(const VisibilitySample&sample,Vec2 canvas,double time,bool reduce,bool settled){
        if(settled&&finalPose&&poseCanvas==canvas&&poseGeneration==playback.generation()&&buttonGeneration==buttons.stateGeneration()){
            ++stats.retainedPoses;if(sample.ambientTime){ambient.apply(*sample.ambientTime,*finalPose);++stats.ambientPatches;}return true;
        }
        finalPose=animation.pose(sample,canvas,{},&ambient);buttons.apply(*finalPose,time,reduce);applyAvailability(*finalPose);
        if(levelSwing)applyLevelHUD(*finalPose,*levelSwing);
        ++stats.fullPoses;
        if(settled){poseCanvas=canvas;poseGeneration=playback.generation();buttonGeneration=buttons.stateGeneration();}else poseCanvas.reset();return false;
    }
};
SourceWatchSession::SourceWatchSession(const SceneDefinition&s,const MountedLayoutDocument&d,const Library&l,const SourceCamera&c,const SourceWatchFrameResources&r,
    std::span<const AnimatorBinding>b,const Json&t,std::optional<DesktopHoverProfile>p,SourceDesktopFrameSettings settings)
    :impl_(std::make_unique<Impl>(s,d,l,c,r,b,t,std::move(p),std::move(settings))){}
SourceWatchSession::~SourceWatchSession()=default;
void SourceWatchSession::setSettings(WatchSessionSettings value,double time){need(valid(value),"Invalid Watch session settings");auto&p=*impl_;const auto at=p.advance(time);if(!at||p.settings==value)return;p.settings=value;
    if(value.reduceMotion){for(auto&cue:p.cues)cue.emphasize(cue.emphasized,*at,true);p.scrollMotion.reset(p.scrollMotion.target(),*at);p.scrollPosition=p.scrollMotion.position();p.gyro.retarget({},*at,p.cameraModel.gyro().duration,true);}p.invalidatePose();}
void SourceWatchSession::setEnvironment(WatchSessionEnvironment value,double time){need(valid(value),"Invalid Watch presentation environment");auto&p=*impl_;if(!p.advance(time)||p.environment==value)return;if(p.environment.viewport!=value.viewport){p.cancelDrag(*p.clock);p.invalidatePose();}p.environment=value;}
void SourceWatchSession::setInputEnabled(bool value,double time){auto&p=*impl_;const auto at=p.advance(time);if(!at||p.input==value)return;p.input=value;if(!value){setRimEmphasis({},{},*at);p.cancelDrag(*at);p.hovered.reset();p.pressed.reset();p.updateStates(*at);}p.lastHit.reset();}
void SourceWatchSession::setRimReadings(RimReadings next,double time){
    auto&p=*impl_;const auto at=p.advance(time);if(!at||next==p.readings)return;
    if(!p.rim)p.prepareRim();
    if(!p.rim)return;
    for(const auto kind:rimKinds)if(!next[kind])p.cues[static_cast<unsigned>(kind)].emphasize(false,*at,true);
    p.readings=next;
    p.builder.setRimOverrides(p.rim->overrides(next));
}
void SourceWatchSession::setRimEmphasis(std::optional<RimKind> hovered,std::optional<RimKind> held,double time){
    auto&p=*impl_;const auto at=p.advance(time);if(!at)return;
    for(const auto kind:rimKinds){
        const bool active=p.readings[kind]&&(hovered==kind||held==kind);
        p.cues[static_cast<unsigned>(kind)].emphasize(active,*at,p.settings.reduceMotion||p.hidden||!p.hasFrame);
    }
}
std::optional<RimKind> SourceWatchSession::rimMeter(Point point)const{
    const auto&p=*impl_;const auto* node=p.ring();
    if(!node||!p.input||p.playback.phase()!=VisibilityPhase::visible||!p.environment.onScreen||
       (!p.readings.volume&&!p.readings.brightness)||!p.viewport().contains(point))return {};
    const auto local=p.viewportPlane(*node).unproject(point);if(!local)return {};
    const auto kind=p.rim->hit(*local,design::metric::rimPressMargin*p.rimUnits);
    // The gaps between visible cards are part of the press band.
    if(!kind||!p.readings[*kind]||sourceControlAt(point,p.logoMain,false))return {};
    return kind;
}
std::optional<double> SourceWatchSession::rimFraction(RimKind kind,Point point)const{
    const auto&p=*impl_;const auto* node=p.ring();if(!node||!p.readings[kind]||!finite(point))return {};
    const auto local=p.viewportPlane(*node).unproject(point);if(!local)return {};
    return p.rim->fraction(kind,*local);
}
std::optional<Rect> SourceWatchSession::rimBounds(RimKind kind)const{
    const auto&p=*impl_;const auto* node=p.ring();if(!node||!p.readings[kind])return {};
    const Rect box=p.cues[static_cast<unsigned>(kind)].pressBox;
    Polygon quad;
    const auto& camera=p.rendered.camera;
    if(!projectQuad(quad,{{box.x,box.y},{box.width,box.height}},camera.worldRoot*node->worldMatrix,camera.projection*camera.view,p.viewport()))return {};
    return quadBounds(quad);
}
std::optional<Point> SourceWatchSession::rimPoint(RimKind kind,double percent)const{
    const auto&p=*impl_;const auto* node=p.ring();if(!node||!std::isfinite(percent))return {};
    const auto& camera=p.rendered.camera;
    const auto pos=p.rim->cue(kind,percent).point;
    return projectNativePoint({pos.x,pos.y,0},camera.worldRoot*node->worldMatrix,camera.projection*camera.view,p.viewport());
}
void SourceWatchSession::setDesktopSettings(SourceDesktopFrameSettings value){auto&p=*impl_;p.baseSettings=value;p.appliedSettings=std::move(value);for(const auto&id:p.hoverFeedback.sideEdgeIDs())p.appliedSettings.graphicStyles[id].opacity=DesktopHoverFeedback::sideEdgeOpacity;(void)p.applyLogoStyles(p.logoOpacity);(void)p.applyIndicatorStyles();
    for(const auto&id:p.navigationInput.managedButtons){if(p.actions.contains(id))p.appliedSettings.hiddenNodes.erase(id);else p.appliedSettings.hiddenNodes.insert(id);}p.builder.setDesktopSettings(p.appliedSettings);p.lastHit.reset();}
void WatchSessionNavigation::bindAudio(std::optional<std::uint64_t> hotkeys,std::optional<std::uint64_t> volume){
    if(!volume)return;
    for(auto& [id,action]:fixedActions){
        if(action==hotkeys||action==*volume){
            action=*volume;
            std::erase(rightActions,*volume);
            return;
        }
    }
}
void SourceWatchSession::setNavigation(WatchSessionNavigation value,double time,bool animated){auto&p=*impl_;const auto at=p.advance(time);if(!at||(p.hasNavigation&&p.navigationInput==value))return;
    for(const auto&[id,action]:value.fixedActions){(void)action;need(p.scene.node(id),"Navigation action node is absent");}for(const auto&id:value.managedButtons)need(p.scene.node(id),"Managed source button is absent");
    std::unique_ptr<DesktopNavigationLayout> navigation;if(!value.rightActions.empty())navigation=std::make_unique<DesktopNavigationLayout>(p.scene,p.document,static_cast<std::int64_t>(value.rightActions.size()));
    // Arrange on HUD: the recycled rows stay put when only the order changes;
    // each slot keeps its resting place and a tile moves from one to another.
    const bool reduce=p.settings.reduceMotion;
    const bool slides=animated&&!reduce&&p.playback.phase()==VisibilityPhase::visible&&value.rightActions.size()==p.navigationInput.rightActions.size();
    std::map<std::uint64_t,Vec2> shown;std::map<std::string_view,Vec2,std::less<>> slots;
    if(slides)p.forRightTargets([&](std::string_view button,std::uint64_t action){if(const auto slot=p.slot(button)){slots.emplace(button,slot->center);shown.emplace(action,p.arrange.shown(action,slot->center,*at,reduce));}});
    if(value.rightActions.size()!=p.navigationInput.rightActions.size()){p.scrollPosition=1;p.scrollMotion.reset(1,*at);}
    p.cancelDrag(*at);p.navigationInput=std::move(value);p.navigation=std::move(navigation);p.hasNavigation=true;p.refreshBindings(*at,true);
    p.forRightTargets([&](std::string_view button,std::uint64_t action){const auto from=shown.find(action);const auto slot=slots.find(button);
        if(from!=shown.end()&&slot!=slots.end())p.arrange.retarget(action,from->second,slot->second,*at,reduce);});
}
void SourceWatchSession::setHitFilter(HitFilter filter,double time){auto&p=*impl_;const auto at=p.advance(time);if(!at)return;p.filter=std::move(filter);p.hovered.reset();p.pressed.reset();p.updateStates(*at);}
std::uint64_t SourceWatchSession::open(double time,std::uint64_t seed,bool held){auto&p=*impl_;const auto at=p.advance(time);if(!at)return p.lifecycleToken;
    p.cancelDrag(*at);++p.lifecycleToken;p.completion.reset();p.hidden=false;p.heldTime=held?at:std::nullopt;p.snapLevelOnNextSample=false;p.logoStart.reset();p.ambient=DesktopAmbientMotion(p.animation,seed);p.selectable.reset(*at);p.hovered.reset();p.pressed.reset();p.invalidatePose();
    if(!held){p.buttons.reset(*at,p.settings.reduceMotion);p.playback.open(*at,p.settings.reduceMotion);p.updateStates(*at);if(p.settings.reduceMotion)p.completion=p.lifecycleToken;}else p.playback.open(*at,false);return p.lifecycleToken;
}
bool SourceWatchSession::releaseOpening(std::uint64_t token,double time){auto&p=*impl_;if(token!=p.lifecycleToken||!p.heldTime||p.hidden||p.playback.phase()!=VisibilityPhase::opening||!std::isfinite(time))return false;const auto at=*p.advance(time);p.heldTime.reset();p.buttons.reset(at,p.settings.reduceMotion);p.playback.open(at,p.settings.reduceMotion);p.updateStates(at);if(p.settings.reduceMotion)p.completion=p.lifecycleToken;return true;}
void SourceWatchSession::showStable(double time,std::uint64_t seed){auto&p=*impl_;const auto at=p.advance(time);if(!at)return;++p.lifecycleToken;p.completion.reset();if(p.playback.phase()==VisibilityPhase::concealed){p.ambient=DesktopAmbientMotion(p.animation,seed);p.selectable.reset(*at);p.snapLevelOnNextSample=true;}p.hidden=false;p.heldTime.reset();p.playback.showStable(*at);p.invalidatePose();}
void SourceWatchSession::close(double time){auto&p=*impl_;const auto at=p.advance(time);if(!at)return;++p.lifecycleToken;p.logoStart.reset();p.completion.reset();p.heldTime.reset();p.scrollMotion.reset(p.scrollPosition,*at);p.scrollPosition=p.scrollMotion.position();setInputEnabled(false,*at);p.playback.close(*at,p.settings.reduceMotion);p.invalidatePose();if(p.playback.phase()==VisibilityPhase::concealed){p.hidden=true;p.hasFrame=false;p.completion=p.lifecycleToken;}}
void SourceWatchSession::conceal(double time){auto&p=*impl_;const auto at=p.advance(time);if(!at)return;++p.lifecycleToken;p.logoStart.reset();p.completion.reset();p.heldTime.reset();p.scrollMotion.reset(p.scrollPosition,*at);p.playback.conceal();for(auto&cue:p.cues)cue.emphasize(false,*at,true);p.navigationDrag.reset();p.input=false;p.hovered.reset();p.pressed.reset();p.hidden=true;p.gyro=GyroMotion(p.cameraModel.rootRotation());p.levelMotion=GyroMotion{};p.levelSwing.reset();p.levelSwingTurn.reset();p.levelSwingViewport.reset();p.snapLevelOnNextSample=false;p.hasFrame=false;p.finalPose.reset();p.invalidatePose();}
void SourceWatchSession::pointerMove(std::optional<Point> point,double time){
    need(!point||finite(*point),"Invalid Watch pointer");auto&p=*impl_;const auto at=p.advance(time);if(!at)return;p.environment.pointer=point;
    if(point&&p.navigationDrag){auto&drag=*p.navigationDrag;
        if(const auto local=drag.plane.unproject(*point)){
            if(!drag.active&&std::hypot(point->x-drag.start.x,point->y-drag.start.y)>=5){
                drag.active=true;p.pressed.reset();p.hovered.reset();p.updateStates(*at);
                p.scrollMotion.gesture(0,drag.hiddenLength,*at,GesturePhase::began,GesturePhase::none,p.settings.reduceMotion);
            }
            if(drag.active){p.scrollMotion.gesture(-(local->y-drag.lastLocalY)/drag.hiddenLength,drag.hiddenLength,*at,GesturePhase::changed,GesturePhase::none,p.settings.reduceMotion);p.scrollPosition=p.scrollMotion.position();drag.lastLocalY=local->y;return;}
        }
    }
    const auto next=point?p.hit(*point):std::nullopt;if(next!=p.hovered){p.hovered=next;p.updateStates(*at);}
}
void SourceWatchSession::pointerDown(Point point,double time){
    need(finite(point),"Invalid Watch pointer");auto&p=*impl_;const auto at=p.advance(time);if(!at)return;p.cancelDrag(*at);p.environment.pointer=point;p.pressed=p.hit(point);p.hovered=p.pressed;p.updateStates(*at);
    if(!p.input||p.hidden||p.playback.phase()!=VisibilityPhase::visible||!p.hasFrame)return;
    const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info||info->hiddenLength<=0)return;
    const auto*node=p.resolved(info->viewportID);if(!node||!node->rect||!p.insidePlane(point,*node,*node->rect))return;
    const auto plane=p.viewportPlane(*node);
    if(const auto local=plane.unproject(point))p.navigationDrag=Impl::NavigationDrag{point,plane,local->y,info->hiddenLength,false};
}
std::optional<WatchActivation> SourceWatchSession::pointerUp(Point point,double time){
    need(finite(point),"Invalid Watch pointer");auto&p=*impl_;const auto at=p.advance(time);if(!at)return {};
    pointerMove(point,*at);const bool dragged=p.navigationDrag&&p.navigationDrag->active;p.cancelDrag(*at);
    p.environment.pointer=point;const auto released=p.hit(point),down=p.pressed;p.pressed.reset();p.hovered=released;p.updateStates(*at);
    return !dragged&&down&&released==down?p.perform(*down,*at,point):std::nullopt;
}
bool SourceWatchSession::navigationPointerActive()const noexcept{return impl_->navigationDrag.has_value();}
bool SourceWatchSession::navigationDragging()const noexcept{return impl_->navigationDrag&&impl_->navigationDrag->active;}
bool SourceWatchSession::wheel(Point point,double steps,std::uint32_t lines,double time){
    need(finite(point)&&std::isfinite(steps),"Invalid native wheel input");auto&p=*impl_;
    if(lines==0||!p.hasFrame)return false;
    // A captured drag owns navigation until release. Mixing a wheel spring
    // into that direct gesture would disable its gesture state mid-drag.
    if(p.navigationDrag&&p.navigationDrag->active)return true;
    const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info||info->hiddenLength<=0)return false;
    const auto*node=p.resolved(info->viewportID);if(!node||!node->rect)return false;
    const double units=p.unitsPerPoint(*node,*node->rect),page=node->rect->size[1]/std::max(.0001,units);
    // Windows wheel notches need more travel than the source trackpad input.
    // Keep the original spring/edge behavior and scale only the OS line step.
    const double distance=lines==UINT32_MAX?page:std::min(page,double(lines)*20.);
    return scroll(point,steps*distance,true,GesturePhase::none,GesturePhase::none,time);
}
std::optional<WatchActivation> SourceWatchSession::activate(std::string_view id,double time){auto&p=*impl_;const auto at=p.advance(time);return at?p.perform(id,*at,{}):std::nullopt;}
bool SourceWatchSession::scroll(Point point,double delta,bool precise,GesturePhase phase,GesturePhase momentum,double time){need(finite(point)&&std::isfinite(delta),"Invalid Watch scroll input");auto&p=*impl_;const auto at=p.advance(time);if(!at||!p.input||p.playback.phase()!=VisibilityPhase::visible||!p.hasFrame)return false;
    const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info||!(info->hiddenLength>0))return false;const auto*node=p.resolved(info->viewportID);if(!node||!node->rect)return false;
    const bool inside=p.insidePlane(point,*node,*node->rect);if(!inside&&!p.scrollMotion.isGestureActive()&&!(p.scrollMotion.ownsMomentum()&&momentum!=GesturePhase::none))return false;
    if(phase==GesturePhase::began&&momentum==GesturePhase::none&&!inside){p.scrollMotion.reset(p.scrollPosition,*at);p.scrollPosition=p.scrollMotion.position();return false;}
    p.scrollMotion.gesture((precise?delta:delta*10)*p.unitsPerPoint(*node,*node->rect)/std::max(1.,info->hiddenLength),info->hiddenLength,*at,phase,momentum,p.settings.reduceMotion);p.scrollPosition=p.scrollMotion.position();return true;
}
bool SourceWatchSession::scrollDirection(int direction,bool animated,double time,double points){auto&p=*impl_;const auto at=p.advance(time);if(!at||!p.input||p.playback.phase()!=VisibilityPhase::visible||!p.hasFrame)return false;const auto&info=p.rendered.sourceFrame->layoutReport.scroll;
    if(!info||!(info->hiddenLength>0)||!p.scrollMotion.canScroll(direction))return false;const auto*node=p.resolved(info->viewportID);if(!node||!node->rect)return false;
    p.scrollMotion.scroll(-double(direction)*points*p.unitsPerPoint(*node,*node->rect)/std::max(1.,info->hiddenLength),info->hiddenLength,*at,!animated||p.settings.reduceMotion);p.scrollPosition=p.scrollMotion.position();return true;
}
bool SourceWatchSession::scrollTowardEdge(Point point,double time){
    need(finite(point),"Invalid Watch pointer");auto&p=*impl_;if(!p.hasFrame)return false;const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info)return false;
    const auto*node=p.resolved(info->viewportID);if(!node||!node->rect)return false;const auto&rect=*node->rect;
    const auto local=p.viewportPlane(*node).unproject(point);if(!local||local->x<rect.origin[0]||local->x>rect.origin[0]+rect.size[0])return false;
    // Source UI space is y-up: the list's top edge is its rect's maxY. The
    // band and the step are measured on screen.
    const double unitsPerPoint=std::max(std::numeric_limits<double>::epsilon(),p.unitsPerPoint(*node,rect));
    const double step=DragGripMotion::edgeScrollStep((rect.origin[1]+rect.size[1]-local->y)/unitsPerPoint,rect.size[1]/unitsPerPoint);
    return step!=0&&scrollDirection(step<0?-1:1,false,time,std::abs(step));
}
void SourceWatchSession::setArrangeDrag(std::optional<std::uint64_t> action,std::optional<Point> pointer,bool animated,double time){
    auto&p=*impl_;const auto at=p.advance(time);if(!at)return;const bool reduce=p.settings.reduceMotion;
    if(action&&pointer){
        need(finite(*pointer),"Invalid Watch pointer");if(!p.hasFrame)return;const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info)return;
        const auto*viewport=p.resolved(info->viewportID);if(!viewport||!viewport->rect)return;const auto&rect=*viewport->rect;
        const auto local=p.viewportPlane(*viewport).unproject(*pointer);const auto button=p.rightButton(*action);if(!local||!button)return;
        const auto slot=p.slot(*button);if(!slot)return;
        if(p.arrange.lifted()!=action){p.arrange.lift(*action,p.arrange.shown(*action,slot->center,*at,reduce),{local->x,local->y});p.lastHit.reset();}
        const Vec2 half{std::min(slot->half[0],rect.size[0]/2),std::min(slot->half[1],rect.size[1]/2)};
        p.arrange.move({local->x,local->y},std::pair{Vec2{rect.origin[0]+half[0],rect.origin[1]+half[1]},Vec2{rect.origin[0]+rect.size[0]-half[0],rect.origin[1]+rect.size[1]-half[1]}});
    }else if(!animated){p.arrange=DesktopArrangeMotion{};}
    else if(const auto lifted=p.arrange.lifted()){
        std::optional<Vec2> slot;if(const auto button=p.rightButton(*lifted))if(const auto s=p.slot(*button))slot=s->center;
        p.arrange.drop(slot,*at,reduce);
    }
}
std::optional<std::uint64_t> SourceWatchSession::rowAction(std::string_view id)const{
    const auto&p=*impl_;if(!p.rightButtons.contains(id))return std::nullopt;const auto found=p.actions.find(id);return found==p.actions.end()?std::nullopt:std::optional(found->second);
}
std::optional<std::uint64_t> SourceWatchSession::rowActionAt(Point point,bool resting)const{
    const auto&p=*impl_;if(!finite(point))return std::nullopt;
    if(!resting){const auto id=buttonAt(point);return id?rowAction(*id):std::nullopt;}
    if(!p.input||p.hidden||p.playback.phase()!=VisibilityPhase::visible||!p.hasFrame||!p.viewport().contains(point))return std::nullopt;
    const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info)return std::nullopt;const auto*viewport=p.resolved(info->viewportID);if(!viewport||!viewport->rect)return std::nullopt;
    const auto vp=p.rendered.camera.projection*p.rendered.camera.view;Polygon quad;
    if(!projectQuad(quad,*viewport->rect,p.rendered.camera.worldRoot*viewport->worldMatrix,vp,p.viewport())||!polygonContains(std::span<const Point>(quad.p.data(),quad.n),point))return std::nullopt;
    const auto&hits=p.rendered.sourceFrame->hits;
    for(auto hit=hits.rbegin();hit!=hits.rend();++hit){if(!p.rightButtons.contains(hit->buttonID))continue;
        if(projectQuad(quad,hit->rect,hit->restWorld.value_or(hit->world),vp,p.viewport())&&polygonContains(std::span<const Point>(quad.p.data(),quad.n),point))return rowAction(hit->buttonID);}
    return std::nullopt;
}
std::optional<std::uint64_t> SourceWatchSession::arrangeLifted()const noexcept{return impl_->arrange.lifted();}
bool SourceWatchSession::arrangeActive()const noexcept{return impl_->arrange.isActive();}
bool SourceWatchSession::takeArrangeScrolled()noexcept{return std::exchange(impl_->arrangeScrolled,false);}
std::optional<std::string_view> SourceWatchSession::raisedButton()const noexcept{return impl_->builder.desktopRaisedButton();}
void SourceWatchSession::setScrollPosition(double value,double time){need(std::isfinite(value),"Invalid Watch scroll position");auto&p=*impl_;const auto at=p.advance(time);if(!at)return;p.scrollMotion.reset(value,*at);p.scrollPosition=p.scrollMotion.position();p.lastHit.reset();}
const WatchSessionFrame* SourceWatchSession::sample(double value){auto&p=*impl_;const auto at=p.advance(value);if(!at)return p.hasFrame?&p.rendered:nullptr;
    if(p.hidden||!p.environment.presented||p.playback.phase()==VisibilityPhase::concealed||p.environment.viewport[0]<=0||p.environment.viewport[1]<=0){++p.stats.concealedSamples;return nullptr;}
    try {
    const double time=p.heldTime.value_or(*at);const bool reduce=!p.heldTime&&p.settings.reduceMotion;
    if(p.playback.phase()==VisibilityPhase::visible){p.scrollPosition=p.scrollMotion.advance(time);p.keepLiftedBound(time);}
    if(p.environment.pointerLocked)p.gyro.stop(time);
    if(!reduce&&(p.environment.onScreen||p.environment.canAdvanceTransition)&&!p.environment.pointerLocked){
        if(p.settings.levelHUD)p.gyro.retarget({},time,p.cameraModel.gyro().duration);
        else if(p.environment.pointer){const auto point=*p.environment.pointer;
            p.gyro.retarget(p.cameraModel.gyro().desktopTarget({point.x,point.y},p.environment.viewport,p.settings.parallax,p.settings.perspective),time,p.cameraModel.gyro().duration);}
    }
    p.gyro.finishIfNeeded(time);
    const auto*swing=p.desktopLevel(time,reduce);
    const auto camera=p.cameraModel.desktopFrame(p.environment.viewport,p.gyro.rotation(time),p.settings.hudOffset,p.settings.hudScale,
        swing?std::optional<Matrix4>(swing->matrix):std::nullopt);
    p.refreshBindings(time);p.applyArrange(time);p.refreshIndicators();const auto&tints=p.selectable.colors(time,reduce);p.refreshStyles(tints);p.refreshLogo(time);
    // Level HUD's swing turns nodes every frame, which the settled replay would freeze:
    // complete frames while it eases, and the frame it lands on rebuilds once.
    const bool settled=p.playback.phase()==VisibilityPhase::visible&&!p.buttons.requiresFrames(time)&&!p.selectable.requiresFrames(time)&&!p.levelMotion.isAnimating();
    const auto visibility=p.playback.sample(time,reduce,p.usesAmbient());if(visibility&&visibility->completedGeneration)p.completion=p.lifecycleToken;
    if(!visibility||visibility->phase==VisibilityPhase::concealed){p.hidden=true;p.hasFrame=false;p.input=false;return nullptr;}
    const bool retained=p.makePose(*visibility,camera.layout.canvasSize,time,reduce,settled);
    const SourceWatchFrame* frame=nullptr;
    if(retained&&visibility->ambientTime){p.ambient.apply(*visibility->ambientTime,p.ambientPose);frame=p.builder.buildSettledAmbient(p.ambientPose,p.builder.presentationRevision(),camera.worldRoot,camera.layout.canvasSize,p.scrollPosition,p.navigation.get(),tints);}
    if(!frame)frame=&p.builder.build(*p.finalPose,camera.worldRoot,p.scrollPosition,p.navigation.get(),tints);
    p.rendered={frame,camera,p.cameraModel.gpu(camera),p.usesAmbient()?static_cast<float>(time):0,*visibility};p.hasFrame=true;
    const bool interactive=p.input&&p.playback.phase()==VisibilityPhase::visible&&p.environment.onScreen;
    const auto revision=p.builder.presentationRevision();std::optional<std::string_view> next;
    if(p.arrangeButton)next=p.arrangeButton;
    else if(p.lastHit&&p.lastHit->point==p.environment.pointer&&p.lastHit->revision==revision&&p.lastHit->interactive==interactive)next=p.hovered;
    else if(interactive&&p.environment.pointer&&!(p.navigationDrag&&p.navigationDrag->active))next=p.hit(*p.environment.pointer,true);
    if(next!=p.hovered){p.hovered=next;p.updateStates(time);const auto&updated=p.selectable.colors(time,reduce);p.refreshStyles(updated);
        p.makePose(*visibility,camera.layout.canvasSize,time,reduce,false);p.rendered.sourceFrame=&p.builder.build(*p.finalPose,camera.worldRoot,p.scrollPosition,p.navigation.get(),updated);++p.stats.hoverRebuilds;}
    p.updateCues(time);
    p.lastHit=Impl::HitQuery{p.environment.pointer,p.builder.presentationRevision(),interactive};++p.stats.samples;
    // Last, once this frame is the one hits test against: only while a tile is
    // dragged; recorded first, so the host's answer cannot repeat it.
    {const auto drawn=p.arrangeDrawnPosition;p.arrangeDrawnPosition=p.arrange.lifted()?std::optional(p.scrollPosition):std::nullopt;if(drawn&&drawn!=p.arrangeDrawnPosition)p.arrangeScrolled=true;}
    return &p.rendered;
    }catch(...){conceal(*at);throw;}
}
FrameDemand SourceWatchSession::demand(double time){auto&p=*impl_;if(!std::isfinite(time)||p.hidden||!p.environment.presented||p.playback.phase()==VisibilityPhase::concealed)return {};const auto sampleTime=std::max(time,p.clock.value_or(time));const bool finite=p.playback.phase()!=VisibilityPhase::visible||p.gyro.isAnimating()||p.levelMotion.isAnimating()||p.buttons.requiresFrames(sampleTime)||p.selectable.requiresFrames(sampleTime)||(p.scrollMotion.requiresFrames()&&!(p.navigationDrag&&p.navigationDrag->active))||p.logoStart.has_value()||p.arrange.requiresFrames()||p.rimAnimating(sampleTime);
    return {p.playback.phase(),!p.hidden&&p.environment.presented,p.environment.onScreen,p.environment.canAdvanceTransition,p.heldTime.has_value(),finite,p.settings.ambientEnabled,p.settings.reduceMotion,p.settings.lowPower};}
VisibilityPhase SourceWatchSession::phase()const noexcept{return impl_->playback.phase();}
std::uint64_t SourceWatchSession::generation()const noexcept{return impl_->lifecycleToken;}
std::optional<std::uint64_t> SourceWatchSession::completedTransition()const noexcept{return impl_->completion;}
bool SourceWatchSession::inputEnabled()const noexcept{return impl_->input;}
bool SourceWatchSession::pendingOpening()const noexcept{return impl_->heldTime.has_value();}
double SourceWatchSession::scrollPosition()const noexcept{return impl_->scrollPosition;}
std::optional<std::string_view> SourceWatchSession::hovered()const noexcept{return impl_->hovered;}
std::optional<std::string_view> SourceWatchSession::buttonAt(Point point)const{
    const auto&p=*impl_;
    if(!p.input||p.hidden||p.playback.phase()!=VisibilityPhase::visible||!p.hasFrame||!finite(point)||!p.viewport().contains(point))return {};
    const auto hit=p.rendered.sourceFrame->buttonAt(point,p.rendered.camera.projection*p.rendered.camera.view,p.viewport());
    if(!hit||(p.filter&&!p.filter(*hit,point)))return {};
    const auto*n=p.scene.node(*hit);return n?std::optional<std::string_view>(n->id):std::nullopt;
}
std::optional<core::Rect> SourceWatchSession::buttonFrame(std::span<const std::string> ids)const{
    const auto&p=*impl_;if(p.hidden||!p.hasFrame||ids.empty())return {};
    const auto viewport=p.viewport();if(!(viewport.width>0)||!(viewport.height>0))return {};
    const auto vp=p.rendered.camera.projection*p.rendered.camera.view;
    Polygon view;view.push({viewport.x,viewport.y});view.push({viewport.x+viewport.width,viewport.y});view.push({viewport.x+viewport.width,viewport.y+viewport.height});view.push({viewport.x,viewport.y+viewport.height});
    double x0=INFINITY,y0=INFINITY,x1=-INFINITY,y1=-INFINITY;bool any=false;
    for(const auto&hit:p.rendered.sourceFrame->hits){
        if(std::none_of(ids.begin(),ids.end(),[&](const std::string&id){return id==hit.buttonID;}))continue;
        Polygon polygon;if(!projectQuad(polygon,hit.rect,hit.world,vp,viewport))continue;
        clipPolygon(polygon,view);bool masked=true;
        for(const auto&mask:hit.masks){Polygon clip;if(!projectQuad(clip,mask.rect,mask.world,vp,viewport)){masked=false;break;}clipPolygon(polygon,clip);}
        if(!masked||polygon.overflow)continue;
        for(std::size_t n=0;n<polygon.n;++n){const auto q=polygon.p[n];x0=std::min(x0,q.x);y0=std::min(y0,q.y);x1=std::max(x1,q.x);y1=std::max(y1,q.y);any=true;}
    }
    if(!any||!(x1-x0>0)||!(y1-y0>0))return {};
    return Rect{x0,y0,x1-x0,y1-y0};
}
std::optional<core::Rect> SourceWatchSession::scrollFrame()const{
    const auto&p=*impl_;if(p.hidden||!p.hasFrame)return {};
    const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info||!(info->hiddenLength>0))return {};
    const auto*node=p.resolved(info->viewportID);if(!node||!node->activeInHierarchy||!node->rect)return {};
    const auto viewport=p.viewport();Polygon quad;
    if(!projectQuad(quad,*node->rect,p.rendered.camera.worldRoot*node->worldMatrix,p.rendered.camera.projection*p.rendered.camera.view,viewport))return {};
    double x0=INFINITY,y0=INFINITY,x1=-INFINITY,y1=-INFINITY;
    for(std::size_t n=0;n<quad.n;++n){x0=std::min(x0,quad.p[n].x);y0=std::min(y0,quad.p[n].y);x1=std::max(x1,quad.p[n].x);y1=std::max(y1,quad.p[n].y);}
    // CGRect.intersection(bounds); an empty intersection hides the buttons.
    x0=std::max(x0,viewport.x);y0=std::max(y0,viewport.y);x1=std::min(x1,viewport.x+viewport.width);y1=std::min(y1,viewport.y+viewport.height);
    if(!(x1-x0>0)||!(y1-y0>0))return {};
    return Rect{x0,y0,x1-x0,y1-y0};
}
bool SourceWatchSession::canScroll(int direction)const noexcept{return impl_->scrollMotion.canScroll(direction);}
std::optional<int> SourceWatchSession::scrollIndicatorAt(Point point)const{
    const auto&p=*impl_;if(!p.input||p.hidden||p.playback.phase()!=VisibilityPhase::visible||!p.hasFrame||!finite(point))return {};
    const auto&info=p.rendered.sourceFrame->layoutReport.scroll;if(!info||!(info->hiddenLength>0))return {};
    const auto vp=p.rendered.camera.projection*p.rendered.camera.view;
    for(std::size_t n=0;n<p.indicatorIDs.size();++n){const auto*node=p.indicatorIDs[n].empty()?nullptr:p.resolved(p.indicatorIDs[n]);if(!node||!node->activeInHierarchy||!node->rect)continue;
        Polygon quad;if(projectQuad(quad,*node->rect,p.rendered.camera.worldRoot*node->worldMatrix,vp,p.viewport())&&quad.n==4&&polygonContains(std::span<const Point>(quad.p.data(),quad.n),point))return n?1:-1;}
    return {};
}
std::optional<core::Rect> SourceWatchSession::scrollIndicatorFrame(int direction)const{
    const auto&p=*impl_;if((direction!=-1&&direction!=1)||p.hidden||!p.hasFrame)return {};const auto id=p.indicatorIDs[direction<0?0:1];
    const auto*node=id.empty()?nullptr:p.resolved(id);if(!node||!node->activeInHierarchy||!node->rect)return {};
    Polygon quad;if(!projectQuad(quad,*node->rect,p.rendered.camera.worldRoot*node->worldMatrix,p.rendered.camera.projection*p.rendered.camera.view,p.viewport()))return {};
    return quadBounds(quad);
}
bool SourceWatchSession::scrollIndicatorEnabled(int direction)const noexcept{return (direction==-1||direction==1)&&impl_->indicatorEnabled[direction<0?0:1];}
bool SourceWatchSession::sourceControlAt(Point point,std::string_view logo,bool includeViewport)const{
    const auto&p=*impl_;if(p.hidden||!p.hasFrame||!finite(point))return true;
    const auto viewport=p.viewport();if(!viewport.contains(point))return false;
    const auto vp=p.rendered.camera.projection*p.rendered.camera.view;
    if(const auto hit=p.rendered.sourceFrame->buttonAt(point,vp,viewport);hit&&(!p.filter||p.filter(*hit,point)))return true;
    const auto inside=[&](std::string_view id){const auto*node=p.resolved(id);if(!node||!node->activeInHierarchy||!node->rect)return false;
        Polygon quad;if(!projectQuad(quad,*node->rect,p.rendered.camera.worldRoot*node->worldMatrix,vp,viewport)||quad.n<3)return false;
        return polygonContains(std::span<const Point>(quad.p.data(),quad.n),point);};
    if(const auto&info=p.rendered.sourceFrame->layoutReport.scroll){
        if(includeViewport&&inside(info->viewportID))return true;
        if(info->hiddenLength>0)for(const auto id:p.scrollIndicators)if(inside(id))return true;
    }
    return !logo.empty()&&inside(logo);
}
void SourceWatchSession::setLogoNodes(std::string mainNodeID,std::string glowNodeID){
    auto&p=*impl_;need((mainNodeID.empty()||p.scene.node(mainNodeID))&&(glowNodeID.empty()||p.scene.node(glowNodeID)),"Industry logo node is absent");
    p.logoMain=std::move(mainNodeID);p.logoGlow=std::move(glowNodeID);p.logoStart.reset();
    if(p.applyLogoStyles(1)){p.builder.setDesktopSettings(p.appliedSettings);p.invalidatePose();}
}
bool SourceWatchSession::flickerLogo(double time){
    auto&p=*impl_;const auto at=p.advance(time);
    if(!at||p.logoMain.empty()||!p.input||p.hidden||p.playback.phase()!=VisibilityPhase::visible)return false;
    // Reduce Motion keeps the logo steady, while still accepting the click.
    if(p.settings.reduceMotion)return true;
    p.logoStart=*at;return true;
}
bool SourceWatchSession::logoFlickering()const noexcept{return impl_->logoStart.has_value();}
float SourceWatchSession::logoOpacity()const noexcept{return impl_->logoOpacity;}
bool SourceWatchSession::logoContains(Point point)const{
    const auto&p=*impl_;if(!finite(point))return false;Polygon quad;if(!p.logoQuad(quad))return false;
    return polygonContains(std::span<const Point>(quad.p.data(),quad.n),point);
}
std::optional<core::Rect> SourceWatchSession::logoFrame()const{
    const auto&p=*impl_;Polygon quad;if(!p.logoQuad(quad))return {};
    return quadBounds(quad);
}
std::optional<std::string_view> SourceWatchSession::pressed()const noexcept{return impl_->pressed;}
const std::map<std::string,std::uint64_t,std::less<>>& SourceWatchSession::actions()const noexcept{return impl_->actions;}
const WatchSessionFrame* SourceWatchSession::currentFrame()const noexcept{return impl_->hasFrame?&impl_->rendered:nullptr;}
SourceWatchFrameStats SourceWatchSession::frameStats()const noexcept{return impl_->builder.stats();}
WatchSessionStats SourceWatchSession::stats()const noexcept{return impl_->stats;}
} // namespace endfield::app
