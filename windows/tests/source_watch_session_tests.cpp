#include "core/watch_runtime_input.hpp"
#include "app/source_watch_session.hpp"
#include "core/shell_packet.hpp"
#include "core/source_native_labels.hpp"
#include "tests/source_watch_list_fixture.hpp"
#include "modules/hud_design_tokens.hpp"
#include <numbers>
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdlib>
#include <iostream>
#include <limits>
#include <new>

namespace {bool countAllocations{};std::size_t allocations{};}
void* operator new(std::size_t n){if(countAllocations)++allocations;if(auto*p=std::malloc(n?n:1))return p;throw std::bad_alloc();}
void* operator new[](std::size_t n){return ::operator new(n);}
void operator delete(void*p)noexcept{std::free(p);}
void operator delete[](void*p)noexcept{std::free(p);}
void operator delete(void*p,std::size_t)noexcept{std::free(p);}
void operator delete[](void*p,std::size_t)noexcept{std::free(p);}
using namespace endfield::app;
using namespace endfield::core;
using namespace endfield::core::source;
namespace {
std::size_t checks{};
void check(bool value,const char*message){++checks;if(!value)throw std::runtime_error(message);}
void checkNear(double a,double b,double tolerance,const std::string&message){++checks;if(!std::isfinite(a)||!std::isfinite(b)||std::abs(a-b)>tolerance*std::max(1.,std::abs(b)))throw std::runtime_error(message+": "+std::to_string(a)+" != "+std::to_string(b));}
template<class F>void rejects(F call,const char*message){bool rejected=false;try{call();}catch(const std::exception&){rejected=true;}check(rejected,message);}
Json emptyTransitions(){return Json::Object{{"controllers",Json::Array{}},{"instances",Json::Array{}}};}
Json syntheticCamera(){
    const auto v3=[](double x,double y,double z){return Json::Object{{"x",x},{"y",y},{"z",z}};};
    const auto transform=[&](const char*id,const char*go,const char*kind,double z){
        Json result=Json::Object{{"cab","test"},{"path_id",id},{"type",kind}};
        result["data"]=Json::Object{{"m_GameObject",Json::Object{{"m_PathID",go}}},{"m_Father",Json::Object{{"m_PathID","0"},{"m_FileID",0}}},
            {"m_LocalPosition",v3(0,0,z)},{"m_LocalScale",v3(1,1,1)},{"m_LocalRotation",Json::Object{{"x",0},{"y",0},{"z",0},{"w",1}}}};return result;
    };
    Json::Array keys;for(int t:{-1,1})keys.push_back(Json::Object{{"time",t},{"value",t},{"inSlope",1},{"outSlope",1},{"weightedMode",0}});
    Json axis=Json::Object{{"valueCurve",Json::Object{{"m_Curve",keys}}},{"maxAngle",5}};
    return Json::Array{transform("root","hud","RectTransform",10),transform("ct","camera","Transform",0),
        Json::Object{{"cab","test"},{"type","MonoBehaviour"},{"script",Json::Object{{"m_ClassName","UIGyroscopeEffect"}}},{"data",Json::Object{{"m_GameObject",Json::Object{{"m_PathID","hud"}}},{"ease",6},{"enableDetect",true},{"time",.3},{"x",axis},{"y",axis}}}},
        Json::Object{{"cab","test"},{"type","MonoBehaviour"},{"script",Json::Object{{"m_ClassName","UICanvasScaleHelper"}}},{"data",Json::Object{{"m_GameObject",Json::Object{{"m_PathID","hud"}}}}}},
        Json::Object{{"cab","test"},{"type","Camera"},{"data",Json::Object{{"m_GameObject",Json::Object{{"m_PathID","camera"}}},{"m_NormalizedViewPortRect",Json::Object{{"x",0},{"y",0},{"width",1},{"height",1}}},
            {"m_LensShift",Json::Object{{"x",0},{"y",0}}},{"field of view",60},{"near clip plane",.1},{"far clip plane",1000}}}}};
}
Key scalar(double time,double value){Key k;k.time=time;k.value=Value::scalar(value);k.inSlope=k.outSlope=Value::scalar(0);k.inWeight=k.outWeight=Value::scalar(1./3);return k;}
Clip clip(std::string binding,std::string id,double length,double from,double to){Clip c;c.binding=std::move(binding);c.id=std::move(id);c.lastKeyTime=length;c.sampleRate=60;c.wrapMode=2;c.curves.emplace_back("m_FloatCurves","","m_Alpha",std::vector<std::string>{"root"},std::vector<Key>{scalar(0,from),scalar(length,to)});return c;}
struct Synthetic {
    SceneDefinition scene;
    MountedLayoutDocument doc;
    Library library{std::vector<Clip>{clip("_animationIn","in",.75,0,1),clip("_animationLoop","loop",2,1,1),clip("_animationOut","out",.333,1,0)}};
    SourceCamera camera{syntheticCamera()};SourceWatchFrameResources resources;
    Synthetic():scene([]{Node root;root.id="root";root.name="Root";root.path="Root";root.children={"button","reddot"};root.rect=RectTransform{};
        Node b;b.id="button";b.name="TestBtn";b.path="Root/TestBtn";b.parent="root";b.children={"lock"};b.rect=RectTransform{{.5,.5},{.5,.5},{},{300,300},{.5,.5}};
        Node dot;dot.id="reddot";dot.name=" NoticeRedDot \n";dot.path="Root/RedDot";dot.parent="root";dot.rect=RectTransform{};
        Node lock;lock.id="lock";lock.name="LockIcon";lock.path="Root/TestBtn/LockIcon";lock.parent="button";lock.rect=RectTransform{};
        return SceneDefinition("root",{root,b,dot,lock});}()){
        doc.components["root"]={{"canvas","Canvas",{},Json::Object{{"m_SortingOrder",6080}}},{"cut","MonoBehaviour","UIWatchPanelCut",Json::Object{}},{"alpha","CanvasGroup",{},Json::Object{{"m_Alpha",1}}}};
        auto color=[](double x){return Json::Object{{"r",1},{"g",1},{"b",1},{"a",x}};};Json colors=Json::Object{{"m_NormalColor",color(.2)},{"m_HighlightedColor",color(1)},{"m_PressedColor",color(.5)},{"m_SelectedColor",color(.8)},{"m_DisabledColor",color(.1)},{"m_ColorMultiplier",1},{"m_FadeDuration",.2}};
        doc.components["button"]={{"image","MonoBehaviour","UIImage",Json::Object{{"m_RaycastTarget",true}}},{"button-component","MonoBehaviour","UIButton",Json::Object{{"m_Transition",1},{"m_TargetGraphic",Json::Object{{"target_id","image"}}},{"m_Colors",colors},{"_clickCd",.2}}}};
        doc.buttons={{"button","Root/TestBtn",{}}};resources.materialVariants["__ui_default"][0]="__ui_default";resources.textureSizes["__white"]={1,1};
    }
};
WatchSessionEnvironment environment(){return {{1280,800},true,true,true,false,{}};}
void synthetic(){
    {
        WatchSessionNavigation nav;
        nav.fixedActions={{"system",1},{"display",2},{"former-hotkeys",3},{"about",4}};
        nav.rightActions={5,6,7};
        nav.bindAudio(3,6);
        check(nav.fixedActions.at("former-hotkeys")==6 && nav.fixedActions.at("display")==2 &&
              nav.rightActions==std::vector<std::uint64_t>{5,7},"Audio replaces the third left action and leaves the other right rows in order");
        const auto live=nav;
        nav.bindAudio(3,6);
        check(nav==live,"Reopening the HUD never duplicates Audio");
    }
    Synthetic data;SourceWatchSession session(data.scene,data.doc,data.library,data.camera,data.resources,{},emptyTransitions());
    auto env=environment();session.setEnvironment(env,0);WatchSessionSettings settings;settings.ambientEnabled=false;session.setSettings(settings,0);
    WatchSessionNavigation navigation;navigation.fixedActions["button"]=7;navigation.managedButtons.insert("button");session.setNavigation(navigation,0);
    check(!session.sample(0)&&!FrameDemandGate{}.refresh(session.demand(0)).present,"Concealed session has no frame or wake demand");
    const auto before=session.frameStats();allocations=0;countAllocations=true;for(unsigned i=0;i<1000;++i){session.sample(i*.001);session.demand(i*.001);}countAllocations=false;
    check(allocations==0&&session.frameStats().builds==before.builds,"Concealed samples do not allocate or traverse/build the scene");
    const auto token=session.open(2,4,true);check(session.pendingOpening()&&!FrameDemandGate{}.refresh(session.demand(2)).timerInterval,"Held opening has a first pose but no animation wake");
    auto first=session.sample(2);check(first&&first->visibility.entranceTime==0,"Held source entrance begins at authored time zero");
    check(session.sample(20)->visibility.entranceTime==0,"External preparation delay cannot consume entrance time");session.close(20);
    check(!session.releaseOpening(token,20)&&!session.pendingOpening(),"Closing invalidates the outstanding opening token");session.conceal(20);
    const auto opening=session.open(21,9);env.pointer=Point{0,0};session.setEnvironment(env,21);session.setInputEnabled(true,21);
    const auto cameraStart=session.sample(21)->camera.worldRoot;check(!session.activate("button",21),"Actions remain disabled during the authored opening phase");
    check(session.sample(21.1)->camera.worldRoot!=cameraStart,"Pointer tilt remains active while opening");session.sample(22);check(session.phase()==VisibilityPhase::visible&&session.completedTransition()==opening,"Opening completion is observed once on its current generation");
    env.pointer.reset();env.pointerLocked=true;session.setEnvironment(env,22);settings.reduceMotion=true;session.setSettings(settings,22);session.sample(22);settings.reduceMotion=false;session.setSettings(settings,22);session.sample(22);
    const auto*frame=session.currentFrame();check(frame&&frame->sourceFrame->hits.size()==1,"Pure session builds original source hit geometry");
    for(const auto&node:frame->sourceFrame->resolved)if(node.node->id=="reddot"||node.node->id=="lock")check(!node.activeInHierarchy,"Desktop availability suppresses source account locks and unread decoration");
    const Point center{640,400};session.pointerDown(center,23);check(session.pressed()=="button","Press records the resolved original source button");
    const auto activation=session.pointerUp(center,23);check(activation&&activation->action==7&&activation->buttonID=="button","Release dispatches only matching source press/release");
    check(!session.activate("button",23.2)&&session.activate("button",23.2001).has_value(),"Original click cooldown requires strict greater-than at the endpoint");
    session.pointerDown(center,24);navigation.fixedActions["button"]=8;session.setNavigation(navigation,24);check(!session.pressed()&&!session.pointerUp(center,24),"Rebinding cancels an in-flight press before the new action becomes eligible");
    session.sample(24.5);check(session.activate("button",24.5)->action==8,"Rebound action is available after a new activation");
    session.setHitFilter([](std::string_view,Point){return false;},25);session.pointerMove(center,25);check(!session.hovered(),"Caller source cutout policy filters native pointer ownership");session.setHitFilter({},25);
    session.pointerMove({},26);session.sample(27);session.sample(28);const auto stable=session.frameStats();const auto pose=session.stats().fullPoses;
    allocations=0;countAllocations=true;for(unsigned i=0;i<120;++i)session.sample(29+i*.01);countAllocations=false;
    check(allocations==0&&session.stats().fullPoses==pose&&session.frameStats().localImageBuilds==stable.localImageBuilds,"Steady ambient-off frames retain pose, local geometry and heap storage");
    check(!FrameDemandGate{}.refresh(session.demand(31)).timerInterval,"Stable ambient-off session owns no animation wake");
    env.pointerLocked=false;env.pointer=Point{1270,790};session.setEnvironment(env,32);session.sample(32);const auto geometry=session.frameStats().localImageBuilds;
    session.sample(32.1);check(session.frameStats().localImageBuilds==geometry&&session.frameStats().worldOnlyFrames>0,"Pointer tilt reuses local image geometry");
    session.close(33);const auto closing=session.generation();env.pointer=Point{0,0};session.setEnvironment(env,33);const auto exitCamera=session.sample(33)->camera.worldRoot;
    check(session.sample(33.1)->camera.worldRoot!=exitCamera&&!session.activate("button",33.1),"Closing keeps tilt but gates activation");
    check(!session.sample(34)&&session.phase()==VisibilityPhase::concealed&&session.completedTransition()==closing&&!session.currentFrame(),"Close completion conceals and releases frame visibility without another build");
    const auto cancelled=session.open(35,1,true);session.conceal(35);session.open(36,2,true);check(!session.releaseOpening(cancelled,100),"Late completion cannot consume time or affect a newer opening");check(session.releaseOpening(session.generation(),36),"Current opening releases on the caller's clock");
    settings.reduceMotion=true;session.setSettings(settings,36);session.sample(36);check(session.phase()==VisibilityPhase::visible&&!FrameDemandGate{}.refresh(session.demand(36)).timerInterval,"Reduced motion completes source opening without a periodic wake");
    rejects([&]{auto invalid=env;invalid.viewport[0]=std::numeric_limits<double>::infinity();session.setEnvironment(invalid,36);},"Nonfinite host geometry rejects before presentation");
    SourceDesktopFrameSettings broken;broken.sprites["button"]="missing-source-sprite";session.setDesktopSettings(broken);
    rejects([&]{session.sample(37);},"A missing explicit source asset reports the original builder error");
    check(session.phase()==VisibilityPhase::concealed&&!session.currentFrame()&&!FrameDemandGate{}.refresh(session.demand(37)).timerInterval,"A failed frame cancels its lifetime and cannot leave a repeating error wake");
    auto disabledDocument=data.doc;disabledDocument.components["button"][1].data["m_Enabled"]=false;
    SourceWatchSession disabled(data.scene,disabledDocument,data.library,data.camera,data.resources,{},emptyTransitions());disabled.setEnvironment(environment(),0);disabled.setSettings(settings,0);disabled.setNavigation(navigation,0);disabled.showStable(0,0);disabled.setInputEnabled(true,0);disabled.sample(0);
    check(!disabled.activate("button",0),"A source-disabled UIButton never enters the click eligibility snapshot");
}
// HUDSourceWatchView.desktopScrollIndicatorIDs: [0] UpLine (-1), [1] BottonLine (1).
std::array<std::string,2> scrollIndicatorIDs(const SceneDefinition&scene){
    std::array<std::string,2> ids;for(const auto&n:scene.nodes()){const std::string_view path=n.path;if(path.find("/RightBottomNode/DecoLine/")==path.npos)continue;
        if(path.ends_with("/UpLineNode/UpLine"))ids[0]=n.id;if(path.ends_with("/BottonLineNode/BottonLine"))ids[1]=n.id;}
    check(!ids[0].empty()&&!ids[1].empty(),"The source scene has both scroll indicators");return ids;
}
// The scroll indicators are tinted from the list's state on every frame
// (refreshDesktopScrollIndicators: tint 1 and opacity 1 enabled, .32 and .65
// dimmed). The exporter's builder settings froze one list position's tints
// into every oracle frame, so those two batches are checked against the
// session's own state with the oracle's untinted alpha.
// The entrance's eased clock (VisibilityClock::clipTime) and the alpha curve's
// Hermite segment can round the inherited alpha one step past 1 in the last
// microseconds of the deploy: every such frame still places the native labels
// (it aborted the HUD, about 1 opening in 10,000).
void entranceEnd(){
    Synthetic data;SourceWatchSession session(data.scene,data.doc,data.library,data.camera,data.resources,{},emptyTransitions());
    session.setEnvironment(environment(),0);WatchSessionSettings settings;settings.ambientEnabled=false;session.setSettings(settings,0);
    WatchSessionNavigation navigation;navigation.fixedActions["button"]=7;navigation.managedButtons.insert("button");session.setNavigation(navigation,0);
    NativeLabelPlan plan(data.scene,{{"caption.surface","button","button",NativeLabelKind::caption,false,false}});
    const NativeLabelButtonState button{true,true,false,{}};const Rect viewport{0,0,1280,800};
    session.open(10,1);std::size_t above{},samples{};
    for(int k=20000;k>=1;--k){const auto*f=session.sample(10+.75-k*1e-9);check(f&&f->sourceFrame,"The deploy's last microseconds sample a frame");++samples;const auto&frame=*f->sourceFrame;
        for(std::size_t i=0;i<frame.resolved.size();++i)if(frame.resolved[i].node->id=="button"&&frame.inheritedAlpha[i]>1)++above;
        plan.update(frame.resolved,frame.inheritedAlpha,std::span(&button,1),f->camera,viewport);
        check(plan.placements()[0].opacity>=0&&plan.placements()[0].opacity<=1,"A label's opacity stays within 0...1");}
    check(samples==20000&&above>0,"The sweep reaches inherited alphas rounded past 1");
}
void compare(const WatchSessionFrame&frame,const packet::FrameData&oracle,const SourceWatchSession&session,const SourceDesktopFrameSettings&desktop,const std::array<std::string,2>&indicators){
    const auto&value=oracle.metadata;const auto&actual=*frame.sourceFrame;check(actual.batches.size()==value["batches"].array().size(),"Session matches original snapshot batch count");
    for(std::size_t i=0;i<actual.batches.size();++i){const auto&a=actual.batches[i];const auto&b=value["batches"].array()[i];check(a.sourceNodeID==b["sourceNodeID"].string()&&a.sourceMesh==b["sourceMesh"].string()&&a.material==b["material"].string(),"Session keeps original source batch order/material binding");
        if(const auto at=std::find(indicators.begin(),indicators.end(),a.sourceNodeID);at!=indicators.end()){
            const bool enabled=session.scrollIndicatorEnabled(at==indicators.begin()?-1:1);const auto frozen=desktop.graphicStyles.find(a.sourceNodeID);
            const double frozenOpacity=frozen!=desktop.graphicStyles.end()?frozen->second.opacity:1;
            for(unsigned c=0;c<3;++c)checkNear(a.color[c],enabled?1:.32,2e-6,"Scroll indicator tint follows the list");
            checkNear(a.color[3],b["color"].array()[3].number()/frozenOpacity*(enabled?1:.65),2e-6,"Scroll indicator opacity follows the list");
            for(unsigned c=0;c<4;++c)for(unsigned r=0;r<4;++r)checkNear(a.world.values[c*4+r],b["worldMatrix"].array()[c].array()[r].number(),2e-6,"Session batch world");
        }else
        for(unsigned c=0;c<4;++c){checkNear(a.color[c],b["color"].array()[c].number(),2e-6,"Session source vertex tint");for(unsigned r=0;r<4;++r)checkNear(a.world.values[c*4+r],b["worldMatrix"].array()[c].array()[r].number(),2e-6,"Session batch world");}
        check(a.uniformOverrides.size()==b["uniformOverrides"].object().size(),"Session original material override count");for(const auto&[key,values]:a.uniformOverrides){check(values.size()==b["uniformOverrides"][key].array().size(),"Session override vector width");for(std::size_t c=0;c<values.size();++c)checkNear(values[c],b["uniformOverrides"][key].array()[c].number(),2e-6,"Session original override");}
    }
    check(actual.hits.size()==value["hits"].array().size(),"Session original hit count");
    for(const auto&expected:value["nodes"].array()){const auto id=expected["id"].string();const auto n=std::find_if(actual.resolved.begin(),actual.resolved.end(),[&](const auto&node){return node.node->id==id;});check(n!=actual.resolved.end()&&n->activeInHierarchy==expected["active"].boolean(),"Session original resolved visibility");
        for(unsigned c=0;c<4;++c)for(unsigned r=0;r<4;++r)checkNear(n->worldMatrix.values[c*4+r],expected["worldMatrix"].array()[c].array()[r].number(),1e-10,"Session original resolved world");}
}
// HUDSourceRimMetersTests and RimHUDVerification against the shipped scene.
// No endpoint hardware, global settings, user profile or oracle packet needed.
void rimSession(const std::filesystem::path&path){
    namespace design=endfield::modules::design;
    WatchRuntimeInput input(std::filesystem::absolute(path));
    const auto meters=RimMeters::resolve(input.scene(),input.document());
    check(meters.has_value(),"Bundled MiddleRing01 resolves from the authored zero-scale root");
    const auto& volume=meters->meter(RimKind::volume);
    const auto& brightness=meters->meter(RimKind::brightness);
    const auto& six=volume.rails.at(0);
    const auto& five=volume.rails.at(1);
    const auto& two=brightness.rails.at(0);
    const auto degrees=[](double angle){return 180+angle*180/std::numbers::pi;};
    const auto matches=[&](double angle,double expected){return std::abs(std::remainder(degrees(angle)-expected,360.))<=.1;};
    check(matches(volume.zero,49.15)&&matches(volume.full,-9.05),"Volume rises from the lower end of rail six through rail five");
    check(matches(brightness.zero,162.19)&&matches(brightness.full,191.55),"Brightness turns opposite volume on rail two");
    check(std::abs(six.endFraction-five.startFraction)*std::abs(volume.full-volume.zero)*180/std::numbers::pi<.05,"Volume rails meet at the seam");
    check(six.filled.size()==2&&five.filled.empty()&&two.filled.empty(),"Only rail six and its track use Filled images");
    check(RimMeters::percent(.555)==56&&RimMeters::percent(NAN)==0&&RimMeters::share(-1)==0&&RimMeters::share(150)==1,
          "Rim percentages use the slider's limits and whole steps");
    check(RimMeters::tickOpacity(.4)==0&&RimMeters::tickOpacity(1)==1&&RimMeters::tickOpacity(-2)==.8f&&RimMeters::tickOpacity(4.5)==0,
          "No ticks under the thumb or beyond the final fade");
    const auto quarter=meters->overrides({RimReading{25,false},{}});
    check(quarter.cuts.size()==1&&quarter.cuts.contains(six.id)&&quarter.properties.at(five.id).at("m_Color.a")==0,
          "25 percent clips six and hides the unlit rail");
    for(const auto& id:six.filled)check(quarter.properties.at(id).at("m_FillAmount")==1,"Both Filled images draw their entire length before clipping");
    const auto& cut=quarter.cuts.at(six.id);
    const auto kept=[&](Point ring){
        const auto& a=six.local.values;
        const auto x=ring.x-a[12],y=ring.y-a[13];
        return (cut.normal[0]*(a[5]*x-a[4]*y)+cut.normal[1]*(a[0]*y-a[1]*x))/(a[0]*a[5]-a[4]*a[1])-cut.offset;
    };
    checkNear(kept({}),0,1e-6,"Cut crosses the ring centre");
    checkNear(kept(meters->cue(RimKind::volume,25).point),0,1e-6,"Cut reaches the thumb centre");
    check(kept(meters->cue(RimKind::volume,0).point)>0&&kept(meters->cue(RimKind::volume,49).point)<0,"The zero side stays lit");
    for(const auto kind:rimKinds){
        const auto& m=meters->meter(kind);
        for(double percent:{0.,25.,50.,75.,100.}){
            const auto cue=meters->cue(kind,percent);
            checkNear(meters->fraction(kind,cue.point),percent/100,1e-9,"The ring point inverts its percentage");
            check(meters->hit(cue.point,6)==kind,"The painted rail belongs to its meter");
            check(!meters->hit({cue.point.x+45*cue.inward.x,cue.point.y+45*cue.inward.y},6),"Off-rail points miss");
        }
        auto beyond=[&](double angle){return meters->fraction(kind,{std::cos(angle),std::sin(angle)});};
        check(beyond(m.zero-.1*m.turn())==0&&beyond(m.full+.1*m.turn())==1,"A captured drag holds at either endpoint");
    }

    SourceWatchSession session(input.scene(),input.document(),input.library(),input.camera(),input.resources(),input.animators(),
        input.controllerTransitions(),input.profile(),input.desktopSettings());
    input.releaseSetupJSON();
    auto env=environment();env.pointerLocked=true;session.setEnvironment(env,0);
    WatchSessionSettings settings;settings.reduceMotion=true;settings.ambientEnabled=false;session.setSettings(settings,0);
    RimReadings readings{RimReading{25,false},RimReading{60,true}};
    session.setRimReadings(readings,0);
    session.showStable(0,0x5eed);session.setInputEnabled(true,0);
    const auto* first=session.sample(0);
    check(first&&first->sourceFrame,"A shown session projects the ring");
    const auto railRevision=[&](const std::string& id){
        for(const auto& b:session.currentFrame()->sourceFrame->batches)if(b.sourceNodeID==id&&b.geometry)return b.geometry->revision;
        return std::uint64_t{};
    };
    const auto before=railRevision(six.id);
    check(before&&railRevision(two.id)&&!railRevision(five.id),"Cut, dimmed and hidden images reach the frame builder");
    for(const auto kind:rimKinds){
        const auto& cue=first->rimCues.meters[static_cast<unsigned>(kind)];
        checkNear(cue.opacity,readings[kind]->dimmed?design::fixed::disabledOpacity:1.,1e-5,"Cue follows its rail's strength");
        check(cue.tickFade==0&&cue.ticks.size()>2&&cue.ticks.front().fraction>0&&cue.ticks.back().fraction<1,"Ticks rest hidden inside the rail endpoints");
        checkNear(cue.ticks.front().fraction*cue.spacingCount,1,.1,"Ticks are one spacing apart");
        constexpr auto face=design::metric::rimThumb;
        const auto pos=(cue.plane*cue.thumb)*Matrix4::translation(face.width/2+design::metric::rimThumbCut,face.height/2);
        const auto expected=session.rimPoint(kind,readings[kind]->percent);
        check(expected.has_value(),"Centre line projects into logical client coordinates");
        checkNear(pos.values[12]/pos.values[15],expected->x,1e-8,"Projected thumb centre x");
        checkNear(pos.values[13]/pos.values[15],expected->y,1e-8,"Projected thumb centre y");
        const auto bounds=session.rimBounds(kind);
        bool hittable=false;
        for(unsigned percent=0;percent<=100;++percent){
            const auto point=session.rimPoint(kind,percent);
            check(point&&bounds&&bounds->contains(*point),"Projected accessibility frame encloses the rail");
            checkNear(session.rimFraction(kind,*point).value_or(-1),percent/100.,1e-8,"Logical client points map back to the captured fraction");
            if(session.sourceControlAt(*point,{},false))check(!session.rimMeter(*point),"Visible source buttons retain priority over a meter");
            else if(session.rimMeter(*point)==kind)hittable=true;
        }
        check(hittable,"The uncovered band accepts a press");
    }
    session.setRimEmphasis(RimKind::volume,{},1);
    const auto& grown=session.sample(1)->rimCues.meters[0];
    check(grown.tickFade==1&&!session.demand(1).finiteAnimation,"Reduce Motion snaps the emphasis");
    const auto grownThumb=grown.thumb;
    readings.volume=RimReading{32,false};
    const auto stats=session.frameStats();
    session.setRimReadings(readings,2);
    session.sample(2);
    check(railRevision(six.id)>before&&session.frameStats().layoutBuilds==stats.layoutBuilds,"Changing only the trim revises the mesh without relayout");
    settings.reduceMotion=false;session.setSettings(settings,3);
    session.setRimEmphasis({},RimKind::volume,3);
    check(session.sample(3)->rimCues.meters[0].tickFade==1,"A captured thumb remains emphasized outside the band");
    session.setRimEmphasis({},{},4);
    const auto halfway=session.sample(4.06)->rimCues.meters[0].tickFade;
    check(halfway>0&&halfway<1&&session.demand(4.06).finiteAnimation,"Releasing a thumb starts finite easing");
    session.setRimEmphasis(RimKind::volume,{},4.06);
    checkNear(session.sample(4.06)->rimCues.meters[0].tickFade,halfway,1e-6,"Interrupted easing resumes at the presentation value");
    readings.volume=RimReading{25,false};session.setRimReadings(readings,5);
    check(session.sample(5)->rimCues.meters[0].thumb==grownThumb&&!session.demand(5).finiteAnimation,"Motion settles at the same grown size and stops");
    readings.volume.reset();session.setRimReadings(readings,6);
    const auto& single=session.sample(6)->rimCues;
    check(single.meters[0].opacity==0&&!session.rimBounds(RimKind::volume)&&single.meters[1].opacity>0,"Removing a reading restores only its source rail");
    session.conceal(7);
    check(!session.rimBounds(RimKind::brightness),"Concealing clears projected input");
}
void actual(const std::filesystem::path&path,const std::filesystem::path&runtimeRoot={}){
    packet::Package package(std::filesystem::absolute(path));const auto metadata=package.loadAnimation();const auto referenceScene=SceneDefinition::fromJson(metadata["scene"]);const auto referenceDocument=MountedLayoutDocument::fromJson(metadata["mountedDocument"]);
    const auto referenceLibrary=Library::fromJson(metadata["library"]);const SourceCamera referenceCamera(metadata["runtimeRoot"]);const auto referenceResources=SourceWatchFrameResources::fromJson(metadata["frameBuilder"]);
    const auto referenceAnimators=AnimatorBinding::fromJson(metadata["mountedDocument"]["animators"]);const auto referenceProfile=DesktopHoverProfile::fromJson(metadata["frameBuilder"]["profileHover"]);
    std::unique_ptr<WatchRuntimeInput> runtime;if(!runtimeRoot.empty())runtime=std::make_unique<WatchRuntimeInput>(std::filesystem::absolute(runtimeRoot));
    const auto&scene=runtime?runtime->scene():referenceScene;const auto&document=runtime?runtime->document():referenceDocument;const auto&library=runtime?runtime->library():referenceLibrary;const auto&camera=runtime?runtime->camera():referenceCamera;const auto&resources=runtime?runtime->resources():referenceResources;
    const auto&animators=runtime?runtime->animators():referenceAnimators;const auto&profile=runtime?runtime->profile():referenceProfile;const auto&transitions=runtime?runtime->controllerTransitions():metadata["controllerTransitions"];unsigned frames{};const auto indicators=scrollIndicatorIDs(scene);
    for(const auto&size:{std::pair{"1280x800",Vec2{1280,800}},std::pair{"1920x1080",Vec2{1920,1080}}}){
        const auto stable=package.loadFrame(std::string("desktop-shell-")+size.first+"-opening-4");const auto&input=stable.metadata["builderInput"];const auto desktop=runtime?runtime->desktopSettings():SourceDesktopFrameSettings::fromJson(input["desktopSettings"]);
        SourceWatchSession session(scene,document,library,camera,resources,animators,transitions,profile,desktop);
        auto env=environment();env.viewport=size.second;env.pointerLocked=true;session.setEnvironment(env,0);WatchSessionSettings settings;settings.reduceMotion=true;settings.ambientEnabled=false;session.setSettings(settings,0);
        // Supplying the recorded logical count does not invent an OS action.
        WatchSessionNavigation nav;for(std::size_t i=0;i<std::min<std::size_t>(4,document.buttons.size());++i)nav.fixedActions[document.buttons[i].nodeID]=i;
        for(std::int64_t i=0;i<input["entryCount"].integer();++i)nav.rightActions.push_back(static_cast<std::uint64_t>(i+4));session.setNavigation(nav,0);
        session.showStable(0,0x5eed);compare(*session.sample(0),stable,session,desktop,indicators);++frames;
        {
            SourceWatchSession opening(scene,document,library,camera,resources,animators,transitions,profile,desktop);
            opening.setEnvironment(env,0);auto motion=settings;motion.reduceMotion=false;opening.setSettings(motion,0);opening.setNavigation(nav,0);opening.open(0,0x5eed);
            for(unsigned i=0;i<5;++i){const auto oracle=package.loadFrame(std::string("desktop-shell-")+size.first+"-opening-"+std::to_string(i));
                compare(*opening.sample(double(i)*metadata["playback"]["openingDuration"].number()/4),oracle,opening,desktop,indicators);++frames;}
        }
        settings.reduceMotion=false;session.setSettings(settings,0);session.close(0);
        for(unsigned i=0;i<4;++i){const auto oracle=package.loadFrame(std::string("desktop-shell-")+size.first+"-closing-"+std::to_string(i));const double time=double(i)*metadata["playback"]["closingDuration"].number()/4;
            compare(*session.sample(time),oracle,session,desktop,indicators);++frames;}
        session.conceal(1);settings.ambientEnabled=true;session.setSettings(settings,1);session.showStable(1,0x5eed);session.setScrollPosition(.37,1);
        const double elapsed[]{0,.371,1.113};for(unsigned i=0;i<3;++i){const auto oracle=package.loadFrame(std::string("desktop-shell-")+size.first+"-ambient-"+std::to_string(i));compare(*session.sample(1+elapsed[i]),oracle,session,desktop,indicators);++frames;}
        session.sample(3);const auto statistics=session.frameStats();const auto poses=session.stats().fullPoses;allocations=0;countAllocations=true;for(unsigned i=0;i<120;++i)session.sample(3.1+i/30.);countAllocations=false;
        check(allocations==0&&session.stats().fullPoses==poses,"Actual session ambient loop performs no wrapper/button pose allocation");
        check(session.frameStats().layoutBuilds==statistics.layoutBuilds&&session.frameStats().localImageBuilds==statistics.localImageBuilds&&session.frameStats().directAmbientFrames>=statistics.directAmbientFrames+120,"Actual session retains layout/topology and applies the 29-node ambient path");
        settings.ambientEnabled=false;session.setSettings(settings,10);env.pointerLocked=false;env.pointer=Point{-10,10};session.setEnvironment(env,10);session.sample(10);session.sample(10.4);
        const auto pointerStats=session.frameStats();const auto pointerPoses=session.stats().fullPoses;allocations=0;countAllocations=true;
        for(unsigned i=0;i<120;++i){session.pointerMove(Point{-10,20.+i*4},11.+i/60.);session.sample(11.+i/60.);}countAllocations=false;
        if(allocations||session.stats().fullPoses!=pointerPoses)std::cerr<<"Actual pointer allocations="<<allocations<<" full poses="<<session.stats().fullPoses-pointerPoses<<" world-only="<<session.frameStats().worldOnlyFrames-pointerStats.worldOnlyFrames<<'\n';
        check(allocations==0&&session.stats().fullPoses==pointerPoses,"Actual changing pointer frames reuse the settled pose with no heap allocations");
        check(session.frameStats().layoutBuilds==pointerStats.layoutBuilds&&session.frameStats().localImageBuilds==pointerStats.localImageBuilds&&session.frameStats().worldOnlyFrames>pointerStats.worldOnlyFrames,"Actual pointer motion retains layout and local image topology");
        env.pointerLocked=true;env.pointer.reset();session.setEnvironment(env,20);session.setInputEnabled(true,20);session.setScrollPosition(.5,20);session.sample(20);
        const auto*scrollFrame=session.currentFrame();const auto scrollInfo=*scrollFrame->sourceFrame->layoutReport.scroll;
        const ResolvedNode*scrollNode=nullptr;for(const auto&node:scrollFrame->sourceFrame->resolved)if(node.node->id==scrollInfo.viewportID)scrollNode=&node;
        check(scrollNode&&scrollNode->rect,"Navigation viewport is available for native input checks");
        const auto plane=Projection::viewport(scrollFrame->camera.projection*scrollFrame->camera.view*scrollFrame->camera.worldRoot*scrollNode->worldMatrix,env.viewport[0],env.viewport[1]);
        const auto scrollPoint=plane.project({scrollNode->rect->origin[0]+scrollNode->rect->size[0]*.5,scrollNode->rect->origin[1]+scrollNode->rect->size[1]*.5});
        check(scrollPoint.has_value(),"Navigation plane projects into the owned viewport");
        check(!session.wheel(*scrollPoint,-1,0,20)&&session.scrollPosition()==.5,"Windows disabled wheel setting does not scroll");
        check(session.wheel(*scrollPoint,-1,3,20),"Windows wheel accepts configured line count");session.sample(21);const double threeLineTravel=.5-session.scrollPosition();
        const auto edgeTop=plane.project({scrollNode->rect->origin[0],scrollNode->rect->origin[1]}),edgeBottom=plane.project({scrollNode->rect->origin[0],scrollNode->rect->origin[1]+scrollNode->rect->size[1]});
        check(edgeTop&&edgeBottom,"Wheel travel measures its actual tilted viewport");
        const double units=scrollNode->rect->size[1]/std::max(1.,std::hypot(edgeBottom->x-edgeTop->x,edgeBottom->y-edgeTop->y));
        checkNear(threeLineTravel*scrollInfo.hiddenLength/units,60,1e-4,"Default wheel notch now travels sixty screen points while retaining original spring timing");
        session.setScrollPosition(.5,21);session.sample(21);session.wheel(*scrollPoint,-1,1,21);session.sample(22);
        checkNear(threeLineTravel,3*(.5-session.scrollPosition()),1e-6,"System line count scales wheel movement without changing spring timing");
        session.setScrollPosition(.5,22);session.sample(22);session.wheel(*scrollPoint,-1,UINT32_MAX,22);session.sample(23);
        check(.5-session.scrollPosition()>threeLineTravel,"Windows page-scroll setting advances farther than three lines");
        session.setScrollPosition(.5,23);session.sample(23);session.pointerDown(*scrollPoint,23);
        check(session.navigationPointerActive()&&!session.navigationDragging(),"Press inside navigation starts a drag candidate");
        session.pointerMove(Point{scrollPoint->x,scrollPoint->y-2},23.01);check(!session.navigationDragging(),"Small click jitter does not become a drag");
        const Point draggedPoint{scrollPoint->x,scrollPoint->y-90};session.pointerMove(draggedPoint,23.02);session.sample(23.02);
        check(session.navigationDragging()&&!session.pressed()&&session.scrollPosition()<.5,"Dragging upward follows the original plane and cancels pressed button");
        const auto heldPosition=session.scrollPosition();check(session.wheel(draggedPoint,-1,3,23.1)&&session.navigationDragging()&&session.scrollPosition()==heldPosition,"Captured drag consumes wheel without starting an unfinished spring");
        session.sample(23.5);check(!FrameDemandGate{}.refresh(session.demand(23.5)).timerInterval,"Stationary pointer drag needs only input-driven frames when ambient motion is off");
        check(!session.pointerUp(draggedPoint,23.51)&&!session.navigationPointerActive(),"Releasing a navigation drag cannot activate a recycled button");
        session.pointerDown(*scrollPoint,24);session.pointerMove(Point{scrollPoint->x,scrollPoint->y+6000},24.01);session.sample(24.01);
        check(session.scrollPosition()<=1+DesktopScrollMotion::gestureEdgeTravel/scrollInfo.hiddenLength,"Dragging overscroll remains within original bounce extent");
        session.setInputEnabled(false,24.02);check(!session.navigationPointerActive(),"Focus/input loss cancels captured navigation drag");session.sample(26);
        check(session.scrollPosition()>=0&&session.scrollPosition()<=1,"Released overscroll settles within navigation limits");
        {// HUDSourceWatchView scroll indicators (desktopScrollDirection, scrollDesktopNavigation,
         // refreshDesktopScrollIndicators): each answers its exact projected sprite
         // quad, a click is one 32-point spring step, and the tints follow the list.
            session.setInputEnabled(true,30);session.setScrollPosition(1,30);session.sample(30);session.sample(30.01);
            const auto centre=[&](const std::string&id){const auto*f=session.currentFrame();const auto vp=f->camera.projection*f->camera.view;const Rect view{0,0,env.viewport[0],env.viewport[1]};
                for(const auto&n:f->sourceFrame->resolved)if(n.node->id==id&&n.rect)if(const auto p=projectNativePoint({n.rect->origin[0]+n.rect->size[0]*.5,n.rect->origin[1]+n.rect->size[1]*.5,0},f->camera.worldRoot*n.worldMatrix,vp,view))return *p;
                throw std::runtime_error("Scroll indicator has no projected centre");};
            const auto color=[&](const std::string&id){for(const auto&b:session.currentFrame()->sourceFrame->batches)if(b.sourceNodeID==id)return b.color;throw std::runtime_error("Scroll indicator batch absent");};
            const auto up=centre(indicators[0]),down=centre(indicators[1]);
            check(session.scrollIndicatorAt(up)==-1&&session.scrollIndicatorAt(down)==1&&!session.scrollIndicatorAt(*scrollPoint)&&!session.scrollIndicatorAt(Point{-10,20})&&!session.scrollIndicatorAt(Point{std::nan(""),0}),
                "The indicators answer their own projected sprites, not the list or the space beside it");
            check(!session.scrollIndicatorEnabled(-1)&&session.scrollIndicatorEnabled(1)&&color(indicators[0])[0]==.32f&&color(indicators[1])[0]==1.f,"At the top the up arrow is dimmed and the down arrow lit");
            check(session.scrollIndicatorAt(up)==-1&&!session.scrollDirection(-1,true,30.02)&&session.scrollPosition()==1,"A dimmed arrow still owns its press; its step does nothing");
            check(session.scrollDirection(1,true,31)&&session.scrollPosition()==1,"A click on the down arrow starts the spring without jumping");
            session.sample(31.05);check(session.scrollPosition()<1&&session.scrollPosition()>1-32*units/scrollInfo.hiddenLength,"The step animates toward its target");
            session.sample(33);checkNear((1-session.scrollPosition())*scrollInfo.hiddenLength/units,32,1e-4,"One click scrolls 32 screen points, as scrollDesktopNavigation");
            session.sample(33.01);check(session.scrollIndicatorEnabled(-1)&&session.scrollIndicatorEnabled(1)&&color(indicators[0])[0]==1.f&&color(indicators[1])[0]==1.f,"Between the ends both arrows are lit");
            session.setScrollPosition(0,34);session.sample(34);session.sample(34.01);
            check(session.scrollIndicatorEnabled(-1)&&!session.scrollIndicatorEnabled(1)&&color(indicators[0])[0]==1.f&&color(indicators[1])[0]==.32f,"At the bottom the up arrow is lit and the down arrow dimmed");
            check(session.scrollDirection(-1,true,35)&&(session.sample(37),session.scrollPosition()>0),"A click on the up arrow scrolls back up");
            session.setInputEnabled(false,38);check(!session.scrollIndicatorAt(up)&&!session.scrollIndicatorAt(down),"Without input the arrows take no press");
            session.setScrollPosition(1,38);session.sample(38);
        }
        // Display > Level HUD (Mac 229da501 / 39838c38) on the packaged scene:
        // MiddleDecoNode faces the camera squarely about its resting pivot,
        // pointer tilt is zeroed, BottonLineNode drops its authored -3 deg roll,
        // all 12 Watch_Dot ui_plus_fx marks keep their camera-facing orientation,
        // and the 0.5 s OutQuad swing pauses settled reuse only while easing.
        {
            std::string centerID,counterRolledID;std::vector<std::string> plusIDs;
            for(const auto&n:scene.nodes()){
                if(centerID.empty()&&n.name=="MiddleDecoNode")centerID=n.id;
                if(std::string_view(n.path).ends_with("/RightBottomNode/DecoLine/BottonLineNode"))counterRolledID=n.id;
                if(std::string_view(n.path).find("/WatchNode/Watch_Dot/")!=std::string_view::npos){
                    if(const auto comps=document.components.find(n.id);comps!=document.components.end())
                        for(const auto&c:comps->second)
                            if(c.kind()=="UIImage"&&c.enabled()){
                                const auto sp=document.spriteByComponent.find(c.id);
                                if(sp!=document.spriteByComponent.end()&&sp->second["name"].isString()&&sp->second["name"].string()=="ui_plus_fx"){plusIDs.push_back(n.id);break;}
                            }
                }
            }
            check(!centerID.empty()&&!counterRolledID.empty()&&plusIDs.size()==12,"Packaged scene exposes MiddleDecoNode, BottonLineNode and all 12 floating + marks");
            const auto findNode=[&](const WatchSessionFrame&f,std::string_view id)->const ResolvedNode&{
                for(const auto&n:f.sourceFrame->resolved)if(n.node->id==id)return n;
                throw std::runtime_error("Missing resolved node "+std::string(id));
            };
            const auto basis=[](const Matrix4&m){
                std::array<double,9> b{};
                for(unsigned c=0;c<3;++c){
                    const double len=std::sqrt(m.values[c*4+0]*m.values[c*4+0]+m.values[c*4+1]*m.values[c*4+1]+m.values[c*4+2]*m.values[c*4+2]);
                    for(unsigned r=0;r<3;++r)b[c*3+r]=m.values[c*4+r]/len;
                }return b;
            };
            env.pointerLocked=false;env.pointer.reset();session.setEnvironment(env,39.5);
            settings.ambientEnabled=false;settings.reduceMotion=true;settings.levelHUD=false;session.setSettings(settings,39.5);session.sample(39.5);
            settings.reduceMotion=false;session.setSettings(settings,40);
            const auto&unlevelled=*session.sample(40);
            const auto unlevelledRoot=unlevelled.camera.worldRoot;
            const auto unlevelledCenterSeen=unlevelled.camera.view*unlevelled.camera.worldRoot*findNode(unlevelled,centerID).worldMatrix;
            const auto unlevelledLineLocal=findNode(unlevelled,counterRolledID).localMatrix;
            std::vector<std::array<double,9>> unlevelledPlusBases;
            for(const auto&id:plusIDs)unlevelledPlusBases.push_back(basis(unlevelled.camera.view*unlevelled.camera.worldRoot*findNode(unlevelled,id).worldMatrix));
            // Flip Level HUD on while visible: eases over 0.5 s OutQuad.
            settings.levelHUD=true;session.setSettings(settings,41);
            const auto&startFrame=*session.sample(41);
            check(session.demand(41).finiteAnimation,"Turning Level HUD on starts the 0.5 s swing");
            (void)startFrame;
            const auto posesMid=session.stats().fullPoses;
            const auto&midFrame=*session.sample(41.25);
            check(session.demand(41.25).finiteAnimation&&session.stats().fullPoses==posesMid+1,"Mid-swing pauses settled reuse and keeps finite animation active");
            const auto midLineLocal=findNode(midFrame,counterRolledID).localMatrix;
            check(midLineLocal!=unlevelledLineLocal,"Mid-swing eases BottonLineNode counter-roll smoothly");
            // At t = 41.5 (after 0.5 s): swing lands, centre is face-on, pivot unchanged, counter-roll dropped, all 12 + marks keep camera orientation.
            const auto&settledFrame=*session.sample(41.5);
            check(!session.demand(41.5).finiteAnimation,"Level HUD swing settles after 0.5 s");
            const auto settledCenterSeen=settledFrame.camera.view*settledFrame.camera.worldRoot*findNode(settledFrame,centerID).worldMatrix;
            const auto centerBasis=basis(settledCenterSeen);
            for(unsigned c=0;c<3;++c)for(unsigned r=0;r<3;++r)checkNear(centerBasis[c*3+r],c==r?1.:0.,1e-9,"Level HUD brings MiddleDecoNode face-on to the camera");
            for(unsigned r=0;r<3;++r)checkNear(settledCenterSeen.values[12+r],unlevelledCenterSeen.values[12+r],1e-9,"Level HUD keeps MiddleDecoNode at its resting origin");
            const auto settledLineBasis=basis(findNode(settledFrame,counterRolledID).localMatrix);
            for(unsigned c=0;c<3;++c)for(unsigned r=0;r<3;++r)checkNear(settledLineBasis[c*3+r],c==r?1.:0.,1e-9,"Level HUD cancels BottonLineNode authored counter-roll");
            for(std::size_t i=0;i<plusIDs.size();++i){
                const auto plusBasis=basis(settledFrame.camera.view*settledFrame.camera.worldRoot*findNode(settledFrame,plusIDs[i]).worldMatrix);
                for(unsigned k=0;k<9;++k)checkNear(plusBasis[k],unlevelledPlusBases[i][k],1e-9,"Each floating + mark keeps its camera-space orientation under Level HUD");
            }
            // Pointer movement while Level HUD is on does not tilt the HUD.
            const auto settledRoot=settledFrame.camera.worldRoot;
            env.pointer=Point{10,10};session.setEnvironment(env,42);
            const auto&afterPointer=*session.sample(42.2);
            check(afterPointer.camera.worldRoot==settledRoot,"Pointer movement produces no tilt while Level HUD is on");
            // Once settled with ambient on, settled fast path runs again with zero allocations.
            settings.ambientEnabled=true;session.setSettings(settings,43);session.sample(43);
            const auto levelPoses=session.stats().fullPoses;const auto levelAmbient=session.frameStats().directAmbientFrames;
            allocations=0;countAllocations=true;for(unsigned i=0;i<30;++i)session.sample(43.1+i/30.);countAllocations=false;
            check(allocations==0&&session.stats().fullPoses==levelPoses&&session.frameStats().directAmbientFrames>=levelAmbient+30,"Settled Level HUD resumes the zero-allocation ambient fast path");
            // Turning Level HUD off under Reduce Motion snaps straight back to the unlevelled HUD.
            settings.ambientEnabled=false;settings.reduceMotion=true;settings.levelHUD=false;env.pointer.reset();
            session.setEnvironment(env,50);session.setSettings(settings,50);
            const auto&restored=*session.sample(50);
            check(!session.demand(50).finiteAnimation&&restored.camera.worldRoot==unlevelledRoot&&findNode(restored,counterRolledID).localMatrix==unlevelledLineLocal,
                "Turning Level HUD off under Reduce Motion snaps back to the exact unlevelled HUD");
        }

    }
    std::cout<<frames<<" original macOS session checkpoints compared\n";
}
}
// HUDSourceDesktopArrangeMotion: lift, follow, drop, retarget, prune.
void arrangeMotion(){
    DesktopArrangeMotion motion;check(!motion.isActive()&&!motion.requiresFrames(),"Idle: nothing runs");
    motion.lift(1,{10,20},{12,25});check(motion.lifted()==1&&motion.raised()==1&&motion.liftedCenter()==Vec2{10,20}&&!motion.requiresFrames(),"A lift holds the tile where it is shown; no frames while held");
    motion.move({40,30},std::nullopt);check(motion.liftedCenter()==Vec2{38,25},"The tile follows the pointer minus the grab");
    motion.move({400,-300},std::pair{Vec2{0,0},Vec2{50,60}});check(motion.liftedCenter()==Vec2{50,0},"Kept inside the bounds");
    motion.retarget(2,{0,100},{0,0},1,false);check(motion.requiresFrames()&&motion.offset(2,1,false)==Vec2{0,100},"Another tile slides from where it is shown");
    const auto mid=motion.offset(2,1+.09,false);check(mid&&(*mid)[1]>0&&(*mid)[1]<100,"Mid-slide it is between");
    checkNear((*mid)[1],100*(1-DesignEasing::listSlide.value(.5)),1e-12,"The slide eases on the list's curve");
    motion.retarget(2,motion.shown(2,{0,0},1.09,false),{0,-100},1.09,false);checkNear((*motion.offset(2,1.09,false))[1],(*mid)[1]+100,1e-12,"A retarget continues from where the tile is drawn");
    check(!motion.offset(2,1.09+DesignMotion::listSlide+1e-9,false),"The slide ends after .18 s");
    motion.retarget(1,{0,0},{5,5},2,false);check(motion.liftedCenter()==Vec2{50,0}&&!motion.slides().contains(1),"The lifted tile is never retargeted");
    motion.drop(Vec2{0,0},3,false);check(!motion.lifted()&&motion.raised()==1&&motion.offset(1,3,false)==Vec2{50,0},"A drop slides from where it was held, still raised");
    motion.prune(3+DesignMotion::listSlide+1e-9,false);check(!motion.isActive()&&!motion.raised()&&!motion.requiresFrames(),"Pruned when settled: nothing left");
    motion.lift(1,{0,0},{0,0});motion.move({9,9},std::nullopt);motion.drop(Vec2{0,0},4,true);check(!motion.isActive()&&!motion.raised(),"Reduce Motion drops at once");
    motion.retarget(3,{0,9},{0,0},5,false);check(!motion.offset(3,5,true)&&motion.shown(3,{0,0},5,true)==Vec2{0,0},"Reduce Motion draws every tile at its slot");
    motion.prune(5,true);check(!motion.isActive(),"Reduce Motion ends every slide");
}
// Display > Modules > Arrange on HUD on the source session.
void arrangeSession(){
    const auto fixture=endfield::tests::sourceListFixture();Synthetic base;
    SourceWatchSession session(fixture.scene,fixture.document,base.library,base.camera,fixture.resources,{},emptyTransitions(),{},fixture.settings);
    auto env=environment();env.pointerLocked=true;session.setEnvironment(env,0);WatchSessionSettings settings;settings.ambientEnabled=false;session.setSettings(settings,0);
    WatchSessionNavigation navigation;for(std::uint64_t a=100;a<108;++a)navigation.rightActions.push_back(a);for(const auto&id:fixture.buttons)navigation.managedButtons.insert(id);
    session.setNavigation(navigation,0);session.showStable(0,1);session.setInputEnabled(true,0);
    const auto*frame=session.sample(0);check(frame&&frame->sourceFrame->layoutReport.scroll,"The list shows");
    const Rect viewport{0,0,1280,800};
    const auto centre=[&](std::string_view button)->Point{const auto*f=session.currentFrame();for(const auto&h:f->sourceFrame->hits)if(h.buttonID==button){
        const auto p=projectNativePoint({h.rect.origin[0]+h.rect.size[0]/2,h.rect.origin[1]+h.rect.size[1]/2,0},h.restWorld.value_or(h.world),f->camera.projection*f->camera.view,viewport);check(p.has_value(),"A tile projects");return *p;}
        throw std::runtime_error("No hit for the button");};
    const auto button=[&](std::uint64_t action){for(const auto&id:fixture.buttons)if(session.rowAction(id)==action)return id;throw std::runtime_error("Unbound action");};
    const auto first=centre(button(100)),second=centre(button(102));
    check(session.rowActionAt(first)==100&&session.rowActionAt(first,true)==100&&session.rowActionAt(second,true)==102,"Row targets: the tile under the point, drawn or at rest");
    check(!session.rowAction("missing")&&!session.rowAction("list"),"Only the right-hand buttons have row actions");
    // Lift and follow: the tile is drawn at the pointer, its hit keeps the slot.
    double t=2;session.pointerMove(first,t);session.sample(t);t=4;
    session.setArrangeDrag(100,first,true,t);check(session.arrangeLifted()==100&&session.arrangeActive(),"The press point lifts the tile");
    session.setArrangeDrag(100,Point{first.x,first.y+70},true,t);frame=session.sample(t);
    check(frame->sourceFrame->tileTranslations.contains(button(100))&&session.hovered()==button(100),"The lifted tile follows the pointer and stays hovered");
    check(session.rowActionAt(first,true)==100,"The resting slot under the press is still the dragged tile's");
    env.pointer=Point{5,5};session.setEnvironment(env,t);frame=session.sample(t+.01);check(session.hovered()==button(100),"Hover is held on the lifted tile wherever the pointer goes");
    session.setArrangeDrag(100,Point{first.x,first.y+5000},true,t);frame=session.sample(t+.02);
    {const auto&f=*frame->sourceFrame;const ResolvedNode*list{},*tile{};for(const auto&n:f.resolved){if(n.node->id=="list")list=&n;if(n.node->id==button(100))tile=&n;}
     const auto c=DesktopTiles::center(tile->worldMatrix,*tile->rect,list->worldMatrix);check(c&&(*c)[1]>=list->rect->origin[1]+45-1e-9&&(*c)[1]<=list->rect->origin[1]+list->rect->size[1]-45+1e-9,"The tile stays inside the list, inset by half its height");}
    check(!FrameDemandGate{}.refresh(session.demand(t+.03)).timerInterval,"A held tile needs no frames between pointer events");
    // Rebinding: the others slide, the held tile keeps its look at once.
    auto swapped=navigation;std::swap(swapped.rightActions[0],swapped.rightActions[2]);session.setNavigation(swapped,t+.03,true);
    check(session.arrangeLifted()==100&&session.demand(t+.03).finiteAnimation,"A changed order slides the other tiles");
    frame=session.sample(t+.04);check(session.hovered()==button(100)&&button(100)!=fixture.buttons[0],"The button now holding the dragged tile is held hovered");
    check(session.rowActionAt(first,true)==102,"The resting target reads the slots, not a tile sliding there");
    session.sample(t+.03+DesignMotion::listSlide+.001);check(!session.demand(t+.25).finiteAnimation,"Slides end after .18 s, and the held look did not replay its lift");
    // The drop settles into the slot; then nothing runs.
    session.setArrangeDrag(std::nullopt,std::nullopt,true,t+.3);check(!session.arrangeLifted()&&session.arrangeActive()&&session.demand(t+.3).finiteAnimation,"Let go, the tile slides into its slot");
    session.sample(t+.3+DesignMotion::listSlide+.001);check(!session.arrangeActive(),"Settled: the motion is over");
    frame=session.sample(t+.6);check(frame->sourceFrame->tileTranslations.empty(),"Settled tiles are drawn at their slots");
    session.sample(t+1.8);check(!session.demand(t+1.8).finiteAnimation,"Once the hover has faded, nothing runs while idle");
    // Cancelled without animation: everything snaps.
    session.setArrangeDrag(102,centre(button(102)),true,t+1);session.setArrangeDrag(102,Point{centre(button(102)).x,centre(button(102)).y+40},true,t+1);session.setNavigation(navigation,t+1,true);
    session.setArrangeDrag(std::nullopt,std::nullopt,false,t+1);check(!session.arrangeActive()&&!session.demand(t+1).finiteAnimation,"A close drops every slide at once");
    // Reduce Motion: no slides.
    settings.reduceMotion=true;session.setSettings(settings,t+2);session.setNavigation(swapped,t+2,true);check(!session.arrangeActive(),"Reduce Motion: the order changes in place");
    settings.reduceMotion=false;session.setSettings(settings,t+2);session.setNavigation(navigation,t+2,false);check(!session.arrangeActive(),"Outside arranging the list re-lays instantly");
    // A long list: the scroll stays where the lifted tile is bound, and a scroll under it is reported.
    for(std::uint64_t a=108;a<121;++a)navigation.rightActions.push_back(a);session.setNavigation(navigation,t+3);session.sample(t+3);
    session.setArrangeDrag(100,centre(button(100)),true,t+3);session.sample(t+3);(void)session.takeArrangeScrolled();
    session.setScrollPosition(0,t+3.1);session.sample(t+3.1);
    DesktopNavigationLayout list(fixture.scene,fixture.document,21);const auto range=*list.positions(0);
    check(session.scrollPosition()>=range.first-1e-12&&session.scrollPosition()<=range.second+1e-12&&session.scrollPosition()>0,"The list scrolls no further than keeps the lifted tile bound");
    check(session.takeArrangeScrolled()&&!session.takeArrangeScrolled(),"The frame that drew the list moved under the tile reports it once");
    session.setArrangeDrag(std::nullopt,std::nullopt,false,t+3.2);session.setScrollPosition(0,t+3.2);session.sample(t+3.2);check(session.scrollPosition()==0,"Letting go lifts the limit");
    // Scrolling by points: 32 by default, the edge step on screen.
    const auto*f=session.sample(t+4);const auto&info=*f->sourceFrame->layoutReport.scroll;const ResolvedNode*list0{};for(const auto&n:f->sourceFrame->resolved)if(n.node->id=="list")list0=&n;
    const auto vp=f->camera.projection*f->camera.view;const auto world=f->camera.worldRoot*list0->worldMatrix;const auto&r=*list0->rect;
    const auto top=*projectNativePoint({r.origin[0]+r.size[0]/2,r.origin[1]+r.size[1],0},world,vp,viewport),bottom=*projectNativePoint({r.origin[0]+r.size[0]/2,r.origin[1],0},world,vp,viewport);
    const double unitsPerPoint=r.size[1]/std::hypot(top.x-bottom.x,top.y-bottom.y);
    session.setScrollPosition(.5,t+4);check(session.scrollDirection(1,false,t+4),"Scrolls down");checkNear(session.scrollPosition(),.5-32*unitsPerPoint/info.hiddenLength,1e-9,"32 points by default");
    session.setScrollPosition(.5,t+4);check(session.scrollTowardEdge(top,t+4),"At the top edge the list scrolls up");checkNear(session.scrollPosition(),.5+12*unitsPerPoint/info.hiddenLength,1e-9,"12 points at the edge");
    session.setScrollPosition(.5,t+4);check(!session.scrollTowardEdge(Point{(top.x+bottom.x)/2,(top.y+bottom.y)/2},t+4),"Mid-list nothing scrolls");
    settings.hudScale=1.6;session.setSettings(settings,t+5);f=session.sample(t+5);for(const auto&n:f->sourceFrame->resolved)if(n.node->id=="list")list0=&n;
    const auto world2=f->camera.worldRoot*list0->worldMatrix;const auto vp2=f->camera.projection*f->camera.view;
    const auto top2=*projectNativePoint({r.origin[0]+r.size[0]/2,r.origin[1]+r.size[1]-18*0,0},world2,vp2,viewport),bottom2=*projectNativePoint({r.origin[0]+r.size[0]/2,r.origin[1],0},world2,vp2,viewport);
    const double unitsPerPoint2=r.size[1]/std::hypot(top2.x-bottom2.x,top2.y-bottom2.y);check(std::abs(unitsPerPoint2-unitsPerPoint)>1e-3,"A larger HUD has fewer source units per point");
    // 18 points inside the top edge: a step of 36 - 18 = 18, capped at 12.
    const Point inside{top2.x+(bottom2.x-top2.x)*18/std::hypot(top2.x-bottom2.x,top2.y-bottom2.y),top2.y+(bottom2.y-top2.y)*18/std::hypot(top2.x-bottom2.x,top2.y-bottom2.y)};
    const Point band{top2.x+(bottom2.x-top2.x)*30/std::hypot(top2.x-bottom2.x,top2.y-bottom2.y),top2.y+(bottom2.y-top2.y)*30/std::hypot(top2.x-bottom2.x,top2.y-bottom2.y)};
    session.setScrollPosition(.5,t+5);check(session.scrollTowardEdge(inside,t+5),"Inside the band");checkNear(session.scrollPosition(),.5+12*unitsPerPoint2/info.hiddenLength,1e-6,"At most 12 points");
    session.setScrollPosition(.5,t+5);check(session.scrollTowardEdge(band,t+5),"Near the band's inner edge");checkNear(session.scrollPosition(),.5+6*unitsPerPoint2/info.hiddenLength,1e-6,"The band is measured in screen points");
    // The HUD close (d8100a9): input off keeps the lifted tile where it is
    // drawn, and the close's drop slides it back from there while the close
    // plays.
    {const double c=t+6;session.setScrollPosition(1,c);session.sample(c);const auto id=button(100);const auto drawn=[&](const WatchSessionFrame*f){const auto&m=f->sourceFrame->tileTranslations;const auto found=m.find(id);return found==m.end()?std::nullopt:std::optional(found->second);};
     const auto at=centre(id);session.setArrangeDrag(100,at,true,c);session.setArrangeDrag(100,Point{at.x,at.y+30},true,c);const auto held=drawn(session.sample(c));
     session.setInputEnabled(false,c+.01);
     check(held&&session.arrangeLifted()==100&&drawn(session.sample(c+.01))==held,"Input off keeps the lifted tile where it is drawn");
     session.setArrangeDrag(std::nullopt,std::nullopt,true,c+.02);
     check(!session.arrangeLifted()&&session.arrangeActive()&&drawn(session.sample(c+.02))==held,"The close's drop starts from where the tile is drawn");
     session.close(c+.02);session.sample(c+.02+DesignMotion::listSlide/2);
     check(session.arrangeActive(),"The session's close keeps the slide running");
     session.sample(c+.02+DesignMotion::listSlide+.001);check(!session.arrangeActive(),"It settles inside the close");}
    // Under Reduce Motion the close's drop is not animated (endModuleArrangeDrag):
    // every tile is back in its slot at once.
    {const double c=t+7;session.showStable(c,1);session.setInputEnabled(true,c);session.setScrollPosition(1,c);session.sample(c);const auto at=centre(button(101));
     session.setArrangeDrag(101,at,true,c);session.setArrangeDrag(101,Point{at.x,at.y+30},true,c);session.sample(c);
     session.setInputEnabled(false,c+.01);const bool lifted=session.arrangeLifted()==101&&session.arrangeActive();
     session.setArrangeDrag(std::nullopt,std::nullopt,false,c+.02);const bool dropped=!session.arrangeLifted()&&!session.arrangeActive();session.close(c+.02);
     check(lifted&&dropped&&!session.arrangeActive()&&session.sample(c+.02)->sourceFrame->tileTranslations.empty(),"Reduce Motion: closing mid-drag puts every tile back at once");}
}
// Standalone ctest-executed Level HUD (Mac 229da501 / 39838c38) session suite:
// exercises swing easing, face-on basis, preserved pivot, BottonLineNode
// counter-roll cancellation, camera-facing Watch_Dot ui_plus_fx marks,
// zero-allocation settled ambient fast path, Reduce Motion snap, pointer-tilt
// suppression, and conceal()/reopen behavior without needing a Mac shell packet.
void levelSession(){
    const auto authoredTilt=SourceCamera::eulerQuaternion({14,-18,3});
    const auto authoredRoll=SourceCamera::eulerQuaternion({0,0,-3});
    const auto plusParentRot=SourceCamera::eulerQuaternion({-4,7,11});
    const auto plusOwnRot=SourceCamera::eulerQuaternion({0,0,15});
    SceneDefinition scene=[&]{
        Node root;root.id="root";root.name="WatchPanel_PC";root.path="WatchPanel_PC";root.children={"content"};root.rect=RectTransform{};
        Node content;content.id="content";content.name="Content";content.path="WatchPanel_PC/Content";content.parent="root";
        content.children={"center","botton","dot"};content.rotation=authoredTilt;content.rect=RectTransform{};
        Node center;center.id="center";center.name="MiddleDecoNode";center.path="WatchPanel_PC/Content/MiddleDecoNode";center.parent="content";
        center.children={"ring"};center.position={25,-15,5};center.rect=RectTransform{{.5,.5},{.5,.5},{},{200,200},{.5,.5}};
        Node ring;ring.id="ring";ring.name="Ring";ring.path="WatchPanel_PC/Content/MiddleDecoNode/Ring";ring.parent="center";
        ring.rect=RectTransform{{.5,.5},{.5,.5},{},{80,80},{.5,.5}};
        Node botton;botton.id="botton";botton.name="BottonLineNode";botton.path="WatchPanel_PC/Content/RightBottomNode/DecoLine/BottonLineNode";
        botton.parent="content";botton.rotation=authoredRoll;botton.rect=RectTransform{};
        Node dot;dot.id="dot";dot.name="Watch_Dot";dot.path="WatchPanel_PC/Content/WatchNode/Watch_Dot";dot.parent="content";
        dot.children={"plusParent"};dot.rect=RectTransform{};
        Node plusParent;plusParent.id="plusParent";plusParent.name="x_fx1Node1";plusParent.path="WatchPanel_PC/Content/WatchNode/Watch_Dot/x_fx1Node1";
        plusParent.parent="dot";plusParent.children={"plus"};plusParent.position={120,40,-10};plusParent.rotation=plusParentRot;plusParent.rect=RectTransform{};
        Node plus;plus.id="plus";plus.name="x_fx1";plus.path="WatchPanel_PC/Content/WatchNode/Watch_Dot/x_fx1Node1/x_fx1";
        plus.parent="plusParent";plus.rotation=plusOwnRot;plus.rect=RectTransform{{.5,.5},{.5,.5},{},{20,20},{.5,.5}};
        return SceneDefinition("root",{root,content,center,ring,botton,dot,plusParent,plus});
    }();
    MountedLayoutDocument doc;
    doc.components["root"]={{"canvas","Canvas",{},Json::Object{{"m_SortingOrder",6080}}},{"cut","MonoBehaviour","UIWatchPanelCut",Json::Object{}},{"alpha","CanvasGroup",{},Json::Object{{"m_Alpha",1}}}};
    doc.components["ring"]={{"ring.img","MonoBehaviour","UIImage",Json::Object{{"m_RaycastTarget",false}}}};
    doc.components["plus"]={{"plus.img","MonoBehaviour","UIImage",Json::Object{{"m_RaycastTarget",false}}}};
    doc.spriteByComponent["plus.img"]=Json::Object{{"name","ui_plus_fx"}};
    Clip loop=clip("_animationLoop","loop",2,1,1);
    {
        Key k0,k1;k0.time=0;k0.value=Value::quaternion({0,0,0,1});k0.inSlope=k0.outSlope=Value::quaternion({});k0.inWeight=k0.outWeight=Value::quaternion({1./3,1./3,1./3,1./3});
        k1.time=2;k1.value=Value::quaternion(SourceCamera::eulerQuaternion({0,0,90}));k1.inSlope=k1.outSlope=Value::quaternion({});k1.inWeight=k1.outWeight=Value::quaternion({1./3,1./3,1./3,1./3});
        loop.curves.emplace_back("m_RotationCurves","WatchPanel_PC/Content/MiddleDecoNode/Ring","m_LocalRotation",std::vector<std::string>{"ring"},std::vector<Key>{k0,k1});
    }
    Library library{std::vector<Clip>{clip("_animationIn","in",.75,0,1),std::move(loop),clip("_animationOut","out",.333,1,0)}};
    SourceCamera camera{syntheticCamera()};
    SourceWatchFrameResources resources;
    resources.materialVariants["__ui_default"][0]="__ui_default";
    resources.textureSizes["__white"]={1,1};
    resources.ambientRotationNodes.insert("ring");
    SourceWatchSession session(scene,doc,library,camera,resources,{},emptyTransitions());
    auto env=environment();env.pointerLocked=false;env.pointer.reset();
    session.setEnvironment(env,0);
    WatchSessionSettings settings;settings.ambientEnabled=false;settings.reduceMotion=false;settings.levelHUD=false;
    session.setSettings(settings,0);
    session.showStable(0,1);
    const auto findNode=[](const WatchSessionFrame&f,std::string_view id)->const ResolvedNode&{
        for(const auto&n:f.sourceFrame->resolved)if(n.node->id==id)return n;
        throw std::runtime_error("Missing synthetic Level HUD node "+std::string(id));
    };
    const auto basis=[](const Matrix4&m){
        std::array<double,9> b{};
        for(unsigned c=0;c<3;++c){
            const double len=std::sqrt(m.values[c*4+0]*m.values[c*4+0]+m.values[c*4+1]*m.values[c*4+1]+m.values[c*4+2]*m.values[c*4+2]);
            for(unsigned r=0;r<3;++r)b[c*3+r]=m.values[c*4+r]/len;
        }return b;
    };
    // (a) Off: unlevelled frame untouched and steady frames allocate nothing.
    const auto&off0=*session.sample(0);
    const auto offRoot=off0.camera.worldRoot;
    const auto offCenterSeen=off0.camera.view*off0.camera.worldRoot*findNode(off0,"center").worldMatrix;
    const auto offLineLocal=findNode(off0,"botton").localMatrix;
    const auto offPlusBasis=basis(off0.camera.view*off0.camera.worldRoot*findNode(off0,"plus").worldMatrix);
    session.sample(.1);
    allocations=0;countAllocations=true;for(unsigned i=0;i<20;++i)session.sample(.2+i*.01);countAllocations=false;
    check(allocations==0,"Unlevelled steady session performs zero allocations");
    // (b) Toggle Level HUD on while visible: eases over gyro duration (.3 s) and pauses settled reuse.
    settings.levelHUD=true;session.setSettings(settings,1);
    (void)session.sample(1);
    check(session.demand(1).finiteAnimation,"Turning Level HUD on starts finite swing");
    const auto fullBeforeMid=session.stats().fullPoses;
    const auto&mid=*session.sample(1.15);
    check(session.demand(1.15).finiteAnimation&&session.stats().fullPoses==fullBeforeMid+1,"Mid-swing pauses settled reuse");
    check(findNode(mid,"botton").localMatrix!=offLineLocal,"Mid-swing eases BottonLineNode counter-roll");
    // (c) Settled after .3 s: face-on centre, preserved pivot, cancelled counter-roll, camera-facing + mark, zero pointer tilt.
    const auto&onSettled=*session.sample(1.3);
    check(!session.demand(1.3).finiteAnimation,"Level HUD swing settles after gyro duration");
    const auto onCenterSeen=onSettled.camera.view*onSettled.camera.worldRoot*findNode(onSettled,"center").worldMatrix;
    const auto onCenterBasis=basis(onCenterSeen);
    for(unsigned c=0;c<3;++c)for(unsigned r=0;r<3;++r)checkNear(onCenterBasis[c*3+r],c==r?1.:0.,1e-9,"Synthetic Level HUD brings MiddleDecoNode face-on");
    for(unsigned r=0;r<3;++r)checkNear(onCenterSeen.values[12+r],offCenterSeen.values[12+r],1e-9,"Synthetic Level HUD preserves MiddleDecoNode pivot");
    const auto onLineBasis=basis(findNode(onSettled,"botton").localMatrix);
    for(unsigned c=0;c<3;++c)for(unsigned r=0;r<3;++r)checkNear(onLineBasis[c*3+r],c==r?1.:0.,1e-9,"Synthetic Level HUD cancels BottonLineNode counter-roll");
    const auto onPlusBasis=basis(onSettled.camera.view*onSettled.camera.worldRoot*findNode(onSettled,"plus").worldMatrix);
    for(unsigned k=0;k<9;++k)checkNear(onPlusBasis[k],offPlusBasis[k],1e-9,"Synthetic floating + mark keeps its camera-space orientation");
    const auto onRoot=onSettled.camera.worldRoot;
    env.pointer=Point{10,10};session.setEnvironment(env,2);
    check(session.sample(2.2)->camera.worldRoot==onRoot,"Pointer movement produces no tilt while Level HUD is on");
    // (d) Settled ambient fast path resumes with zero allocations and directAmbientFrames incrementing.
    settings.ambientEnabled=true;session.setSettings(settings,3);session.sample(3);
    const auto settledPoses=session.stats().fullPoses;const auto settledAmbient=session.frameStats().directAmbientFrames;
    allocations=0;countAllocations=true;for(unsigned i=0;i<30;++i)session.sample(3.1+i/30.);countAllocations=false;
    check(allocations==0&&session.stats().fullPoses==settledPoses&&session.frameStats().directAmbientFrames>=settledAmbient+30,
        "Settled Level HUD ambient loop runs with zero allocations and directAmbientFrames");
    // (e) Reduce Motion snaps immediately with no swing frames.
    settings.ambientEnabled=false;settings.reduceMotion=true;settings.levelHUD=false;env.pointer.reset();
    session.setEnvironment(env,10);session.setSettings(settings,10);
    const auto&snappedOff=*session.sample(10);
    check(!session.demand(10).finiteAnimation&&snappedOff.camera.worldRoot==offRoot&&findNode(snappedOff,"botton").localMatrix==offLineLocal,
        "Reduce Motion snaps Level HUD off immediately to exact unlevelled pose");
    settings.levelHUD=true;session.setSettings(settings,11);
    const auto&snappedOn=*session.sample(11);
    check(!session.demand(11).finiteAnimation&&snappedOn.camera.worldRoot==onRoot,"Reduce Motion snaps Level HUD on immediately");
    // (f) conceal() resets levelMotion and gyro: turning off while concealed and reopening
    // via showStable() or open() produces no spurious swing and matches exact unlevelled pose;
    // turning on while concealed and reopening via showStable() lands levelled immediately.
    settings.reduceMotion=false;session.setSettings(settings,12);session.sample(12);
    session.conceal(13);
    settings.levelHUD=false;session.setSettings(settings,13);
    session.showStable(14,2);
    const auto&reopenedOff=*session.sample(14);
    check(!session.demand(14).finiteAnimation&&reopenedOff.camera.worldRoot==offRoot&&findNode(reopenedOff,"botton").localMatrix==offLineLocal,
        "conceal() -> Level HUD off -> showStable() has no spurious swing and restores exact unlevelled pose");
    // Tilt the HUD while unlevelled, then conceal, turn Level HUD on, and reopen via showStable():
    // stale gyro tilt must be reset and Level HUD must land face-on immediately without swinging.
    env.pointer=Point{10,10};session.setEnvironment(env,15);session.sample(15);session.sample(15.2);
    session.conceal(16);
    env.pointer.reset();session.setEnvironment(env,16);
    settings.levelHUD=true;session.setSettings(settings,16);
    session.showStable(17,3);
    const auto&reopenedOn=*session.sample(17);
    check(!session.demand(17).finiteAnimation&&reopenedOn.camera.worldRoot==onRoot,
        "conceal() -> Level HUD on -> showStable() drops stale tilt and lands face-on immediately");
    // Also verify open() after conceal() with Level HUD off runs no spurious level swing.
    session.conceal(18);
    settings.levelHUD=false;session.setSettings(settings,18);
    session.open(19,4);
    const auto&openedOff=*session.sample(19.75);
    check(openedOff.camera.worldRoot==offRoot&&findNode(openedOff,"botton").localMatrix==offLineLocal,
        "conceal() -> Level HUD off -> open() lands at exact unlevelled pose");
}
// Wheel scroll during navigation drags (both Arrange on HUD tile drag and direct
// captured navigation drag), with Level HUD off and on, including after conceal().
void wheelDuringNavigationDrag(){
    auto fixture=endfield::tests::sourceListFixture();
    // Wrap the right-hand list beside a tilted Content -> MiddleDecoNode so Level HUD
    // genuinely applies a non-identity LevelSwing to camera.worldRoot and the list plane.
    std::vector<Node> nodes;
    const auto tilted=SourceCamera::eulerQuaternion({12,-16,3});
    for(const auto&orig:fixture.scene.nodes()){
        Node n=orig;
        if(n.id=="root"){
            n.children={"tilt"};
            nodes.push_back(std::move(n));
            Node tilt;tilt.id="tilt";tilt.name="Content";tilt.path="Root/Content";tilt.parent="root";
            tilt.children={"center","right"};tilt.rotation=tilted;
            tilt.rect=RectTransform{{.5,.5},{.5,.5},{},{1000,640},{.5,.5}};
            nodes.push_back(std::move(tilt));
            Node center;center.id="center";center.name="MiddleDecoNode";center.path="Root/Content/MiddleDecoNode";
            center.parent="tilt";center.rect=RectTransform{{.5,.5},{.5,.5},{},{400,400},{.5,.5}};
            nodes.push_back(std::move(center));
            continue;
        }
        if(n.id=="right")n.parent="tilt";
        // Anchor rows to the top of Content (as in the real Watch scene) so growing
        // Content to 18 items keeps row 0 and row 1 inside the list viewport at scroll=1.
        if(n.id.starts_with("row")&&n.rect){
            const int r=n.id[3]-'0';
            n.rect->anchorMin=n.rect->anchorMax={.5,1.};
            n.rect->anchoredPosition={0,-50.-100.*r};
        }
        nodes.push_back(std::move(n));
    }
    const SceneDefinition scene("root",std::move(nodes));
    Synthetic base;
    const Rect viewport{0,0,1280,800};
    std::optional<Matrix4> offRoot,onRoot;
    for(const bool levelOn:{false,true}){
        SourceWatchSession session(scene,fixture.document,base.library,base.camera,fixture.resources,{},emptyTransitions(),{},fixture.settings);
        auto env=environment();
        session.setEnvironment(env,0);
        WatchSessionSettings settings;settings.ambientEnabled=false;settings.levelHUD=levelOn;
        session.setSettings(settings,0);
        WatchSessionNavigation nav;
        for(std::uint64_t a=100;a<118;++a)nav.rightActions.push_back(a);
        for(const auto&id:fixture.buttons)nav.managedButtons.insert(id);
        session.setNavigation(nav,0);
        // Tilt the HUD before conceal(), then reopen via open() so conceal()'s gyro/level reset is exercised.
        session.open(0,1);session.sample(1);
        env.pointer=Point{10,400};session.setEnvironment(env,1.1);session.sample(1.1);session.sample(1.3);
        session.conceal(1.5);
        env.pointer.reset();env.pointerLocked=false;session.setEnvironment(env,2);
        session.open(2,2);session.sample(3);session.setInputEnabled(true,3);
        const auto*opened=session.sample(3.5);
        check(opened&&!session.demand(3.5).finiteAnimation,"Session opens cleanly after conceal() with Level HUD off/on");
        if(levelOn)onRoot=opened->camera.worldRoot;else offRoot=opened->camera.worldRoot;
        const auto centreOf=[&](std::uint64_t action)->Point{
            const auto*f=session.currentFrame();
            for(const auto&id:fixture.buttons){
                if(session.rowAction(id)!=action)continue;
                for(const auto&h:f->sourceFrame->hits)if(h.buttonID==id){
                    const auto p=projectNativePoint({h.rect.origin[0]+h.rect.size[0]/2,h.rect.origin[1]+h.rect.size[1]/2,0},
                        h.restWorld.value_or(h.world),f->camera.projection*f->camera.view,viewport);
                    check(p.has_value(),"Tile centre projects into viewport");return *p;
                }
            }
            throw std::runtime_error("Missing right-hand tile for action");
        };
        // 1. Wheel scroll during an Arrange on HUD tile drag: scrolls the list under the
        // lifted tile, fires takeArrangeScrolled(), and moves the preview slot forward.
        const auto aCentre=centreOf(100),bCentre=centreOf(101);
        double t=4;
        env.pointer=bCentre;env.pointerLocked=true;session.setEnvironment(env,t);
        session.setArrangeDrag(100,aCentre,true,t);
        auto order=nav.rightActions;
        order.erase(order.begin());order.insert(order.begin()+1,100);
        nav.rightActions=order;session.setNavigation(nav,t,true);
        session.setArrangeDrag(100,bCentre,true,t);
        session.sample(t);(void)session.takeArrangeScrolled();
        const auto indexOf=[&](std::uint64_t action){return static_cast<std::size_t>(std::find(order.begin(),order.end(),action)-order.begin());};
        const auto idxBefore=indexOf(100);
        const double scrollBefore=session.scrollPosition();
        check(idxBefore==1&&session.rowActionAt(bCentre,true)==100,"Before the wheel the dragged tile already owns the resting slot under the pointer");
        const bool wheeled=session.wheel(bCentre,-1,6,t+.05);
        std::size_t scrolledFrames=0;
        for(unsigned frame=0;frame<30;++frame){
            const double at=t+.1+double(frame)/60.;
            session.sample(at);
            if(session.takeArrangeScrolled()){
                ++scrolledFrames;
                if(const auto target=session.rowActionAt(bCentre,true);target&&*target!=100){
                    const auto ti=indexOf(*target);
                    order.erase(std::find(order.begin(),order.end(),100));
                    order.insert(order.begin()+static_cast<std::ptrdiff_t>(ti),100);
                    nav.rightActions=order;session.setNavigation(nav,at,true);
                }
                session.setArrangeDrag(100,bCentre,true,at);
            }
        }
        check(wheeled&&session.scrollPosition()<scrollBefore&&scrolledFrames>0&&session.arrangeLifted()==100&&
            indexOf(100)>idxBefore&&session.rowActionAt(bCentre,true)==100,
            "Wheel during an Arrange on HUD tile drag scrolls the list and follows the new slot under the pointer");
        session.setArrangeDrag(std::nullopt,std::nullopt,false,t+1);
        env.pointerLocked=false;session.setEnvironment(env,t+1);
        // 2. Wheel during a direct captured navigation drag: consumed without interrupting the drag.
        session.setScrollPosition(.5,t+1.5);session.sample(t+1.5);
        const auto dragStart=centreOf(*session.rowActionAt(bCentre,true));
        session.pointerDown(dragStart,t+1.6);
        const Point dragPoint{dragStart.x,dragStart.y-40};
        session.pointerMove(dragPoint,t+1.62);session.sample(t+1.62);
        const double heldScroll=session.scrollPosition();
        check(session.navigationDragging()&&heldScroll<.5,"Direct navigation drag captures and scrolls the list");
        check(session.wheel(dragPoint,-1,6,t+1.65)&&session.navigationDragging()&&session.scrollPosition()==heldScroll,
            "Wheel during a captured navigation drag is consumed without breaking the drag");
        (void)session.pointerUp(dragPoint,t+1.7);
    }
    check(offRoot&&onRoot&&*offRoot!=*onRoot,"Wheel-during-drag test exercised distinct unlevelled and levelled worldRoot transforms");
}
int main(int argc,char**argv){try{synthetic();entranceEnd();arrangeMotion();arrangeSession();levelSession();wheelDuringNavigationDrag();check(argc<=3,"Pass original packet and optional compact runtime input");if(argc==3&&std::string_view(argv[1])=="--rim")rimSession(argv[2]);else if(argc>=2)actual(argv[1],argc==3?std::filesystem::path(argv[2]):std::filesystem::path{});std::cout<<"PASS "<<checks<<" source Watch session checks\n";return 0;}catch(const std::exception&error){countAllocations=false;std::cerr<<"FAIL after "<<checks<<" checks: "<<error.what()<<'\n';return 1;}}
