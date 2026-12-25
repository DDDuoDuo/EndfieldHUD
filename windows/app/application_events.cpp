// Native event routes of the Application owner. Module input follows the
// ModuleRegistry chains (app/module_owner.hpp); OS/service/picker messages keep
// their established WM_APP routes and order.
#include "app/application_impl.hpp"
#include "app/application_audio.hpp"
#include "app/fatal_stage.hpp"
#include <cmath>
#include <cstring>
#include <iostream>
#include <wrl/client.h>
#include <wtsapi32.h>
#include <dbt.h>

namespace endfield::app {
OverlayCallbacks Application::Impl::callbacks(){
    OverlayCallbacks value;
    value.resize=[this](const ClientMetrics&m){onResize(m);};
    value.pointer=[this](const PointerEvent&e){return onPointer(e);};
    value.wheel=[this](const WheelEvent&e){return onWheel(e);};
    value.beforeKeyTranslation=[this](const NativeMessage&m){return onBeforeKeyTranslation(m);};
    value.appMessage=[this](const NativeMessage&m){return onAppMessage(m);};
    value.key=[this](const KeyEvent&e){return onKey(e);};
    value.focus=[this](bool v){onFocus(v);};
    value.applicationActive=[this](bool v){onApplicationActive(v);};
    value.displayChanged=[this]{onDisplayChanged();};
    value.closeRequested=[this]{onCloseRequested();};
    value.deadline=[this](double t){onDeadline(t);};
    value.frame=[this](double t){onFrame(t);};
    value.sessionEnding=[this](SessionEnd phase,std::uint32_t reason){sessionEnding(phase,reason);};
    value.getObject=[this](const NativeMessage&m){return automationObject(m);};
    value.cursorAt=[this](double x,double y){return onCursor({x,y});};
    // Every presented frame (the HUD and Projection) waits for the swap
    // chain's admission in the host's pump, with its input, instead of
    // queueing behind or blocking on the previous one (app/overlay_host.hpp).
    value.presentationWaitable=[this]{return renderer.presentationWaitable();};
    value.presentationHeld=[this]{return renderer.presentationHeld();};
    value.presentationAdmitted=[this]{renderer.presentationAdmitted();};
    return value;
}

// SystemHUDView.cursorUpdate -> HUDSourceWatchView.refreshSourceCursor: the
// source cursor everywhere, the I-beam over an open projected text editor
// (HUDProjectedTextView.projectedCursor). Answered from WM_SETCURSOR, so
// nothing here allocates or changes state.
OverlayCursor Application::Impl::onCursor(core::Point p){
    if(!ready||stopping||!session->inputEnabled())return OverlayCursor::source;
    // The Projection workspace shares this window and keeps the source cursor.
    if(projectionShown())return OverlayCursor::source;
    switch(cursorAt(p)){
    case ModuleCursor::text:return OverlayCursor::text;
    // SystemHUDView.designCursor: the active canvas's grab hands.
    case ModuleCursor::openHand:return OverlayCursor::openHand;
    case ModuleCursor::closedHand:return OverlayCursor::closedHand;
    case ModuleCursor::source:break;
    }
    return OverlayCursor::source;
}
// The pointer routing order: an exclusive capture (modal card or menu) answers
// for every point; otherwise the first owner of the pointer chain that answers
// or covers the point decides (a pinned Notes card above an editor keeps the
// source cursor).
ModuleCursor Application::Impl::cursorAt(core::Point p){
    using C=ModuleRegistry::Chain;std::optional<ModuleCursor> chosen;
    if(registry.first(C::pointerCapture,[&](ModuleOwner&o,const ModuleRouting&){if(!o.capturesPointer())return false;chosen=o.cursorAt(p);return true;},"cursor"))
        return chosen.value_or(ModuleCursor::source);
    // Arrange on HUD: the closed hand from the press on a module tile until
    // its release, wherever the pointer goes.
    if(arrangingModules&&arrangeDrag)return ModuleCursor::closedHand;
    // A HUD element keeps the source cursor over a text editor under it.
    if(rimHeld||topElementAt(p)||rimAt(p))return ModuleCursor::source;
    chosen.reset();bool covered=false;
    (void)registry.first(C::pointer,[&](ModuleOwner&o,const ModuleRouting&){chosen=o.cursorAt(p);covered=!chosen&&o.covers(p);return chosen.has_value()||covered;},"cursor");
    // The open hand over a module tile wherever a press would drag it
    // (rightRowTarget: a pinned note or the charge capsule keeps its cursor)
    // and no owner answers a cursor (a module's own drag or editor keeps its).
    if(!chosen&&arrangeableModule(p))return ModuleCursor::openHand;
    return chosen.value_or(ModuleCursor::source);
}

std::optional<Application::Impl::TopElement> Application::Impl::topElementAt(core::Point p){
    if(closing||!session||!session->inputEnabled()||placingOverlay()||(notes&&notes->menuOpen()))return std::nullopt;
    if(registry.any([](ModuleOwner&o){return o.capturesPointer();},"hit test"))return std::nullopt;
    ModuleOwner*bar=externalOwner(power::PowerAreaService::ownerName);
    if(bar&&registry.enabled(*bar)&&bar->elementCovers(p))return TopElement{bar};
    ModuleOwner*gauge{};
    registry.forEach([&](ModuleOwner&o){if(!gauge&&&o!=bar&&&o!=facilityOwner&&o.elementCovers(p))gauge=&o;},"hit test");
    if(gauge)return TopElement{gauge};
    // The title over a pinned note: its press does nothing (owner 2026-12-08);
    // elsewhere a press on the title reaches what lies under it.
    if(titleFrame&&notesModuleOwner&&registry.enabled(*notesModuleOwner)&&notesModuleOwner->covers(p))
        if(const auto q=coreDesignPoint(p);q&&q->x>=titleFrame->x&&q->x<=titleFrame->x+titleFrame->width&&q->y>=titleFrame->y&&q->y<=titleFrame->y+titleFrame->height)return TopElement{};
    if(facilityOwner&&registry.enabled(*facilityOwner)&&facilityOwner->elementCovers(p))return TopElement{facilityOwner};
    return std::nullopt;
}
bool Application::Impl::elementPointer(const PointerEvent&e,core::Point p,double time){
    const bool ends=e.kind==PointerKind::up||e.kind==PointerKind::leave||e.kind==PointerKind::captureLost;
    if(elementPress){
        // The press an element took keeps its drag and release.
        auto*owner=*elementPress;
        if(ends)elementPress.reset();
        if(owner&&!registry.enabled(*owner)){elementPress.reset();return false;}
        if(!owner)return e.kind!=PointerKind::leave&&e.kind!=PointerKind::captureLost;
        (void)routePointer(*owner,owner->routing().pointerPolicy,e,time,p);
        return e.kind!=PointerKind::leave&&e.kind!=PointerKind::captureLost;
    }
    if(e.kind==PointerKind::leave||e.kind==PointerKind::captureLost){pointerOnElement=false;hoveredElement=nullptr;return false;}
    // Another owner's press keeps its drag and its release.
    if(e.kind==PointerKind::up||(e.kind==PointerKind::move&&(e.modifiers&(MK_LBUTTON|MK_RBUTTON|MK_MBUTTON))))return false;
    const auto element=topElementAt(p);
    // Leaving an element: its owner still sees the move off it (and drops its
    // hover by its own rules), whatever lies under the pointer now.
    if(e.kind==PointerKind::move&&hoveredElement&&(!element||element->owner!=hoveredElement)){
        auto*left=std::exchange(hoveredElement,nullptr);
        if(registry.enabled(*left))(void)registry.guard(*left,[&]{(void)left->pointer(e,time);},"pointer");}
    if(!element){pointerOnElement=false;return false;}
    // Entering an element: nothing under it keeps its hover.
    if(e.kind==PointerKind::move&&!std::exchange(pointerOnElement,true))clearControlHighlights(time);
    if(e.kind==PointerKind::move)hoveredElement=element->owner;
    // A right press on an element does nothing (it draws above the note and
    // module content under it); the title over a note takes nothing.
    auto*owner=e.button==PointerButton::right?nullptr:element->owner;
    if(e.kind==PointerKind::down||e.kind==PointerKind::doubleClick)elementPress=owner;
    if(owner)(void)routePointer(*owner,owner->routing().pointerPolicy,e,time,p);
    return true;
}

void Application::Impl::onResize(const ClientMetrics&value){
    if(projectionShown()&&projectionPainting){projectionResizePending=value;return;}
    metrics=value;updateContentScale();registry.forEach([&](ModuleOwner&o){o.resize(value);},"resize");
    if(!ready||stopping)return;
    // A closed HUD's next opening deploys at the new display's settled density, applied now.
    if(session->phase()==core::VisibilityPhase::concealed&&!placingForOpen)holdDesignDensity();
    const auto time=now();environment.viewport={value.width,value.height};environment.onScreen=value.pixelWidth>0&&value.pixelHeight>0;session->setEnvironment(environment,time);
    if(environment.onScreen)try{renderer.resize(value.pixelWidth,value.pixelHeight);}catch(const std::exception&e){if(recoverDevice(e,time))return;throw;}
    if(projectionShown())(void)projectionCall("resize",[&]{projection->resize(value,projectionWorkTopPixels/value.scale);});automationChanged();refresh(time);
}

bool Application::Impl::routePointer(ModuleOwner&owner,const PointerPolicy&policy,const PointerEvent&e,double time,core::Point p){
    if(!session->inputEnabled())return false;
    if((e.kind==PointerKind::down||e.kind==PointerKind::doubleClick)&&owner.drawsUnderShellPlates()&&!owner.capturesPointer()&&shellPlateCutWanted&&shellPlateCut.contains(p))return false;
    bool handled{};
    if(!registry.guard(owner,[&]{handled=owner.pointer(e,hostTime(time));},"pointer"))return false;
    time=hostTime(time);
    // A release that began placing the HUD elements (Settings' Edit position
    // and size) re-lit its row after the activation: placing keeps every
    // other control unlit (SystemHUDView.clearControlHighlights).
    if(placingOverlay()&&&owner!=hudElements.get())clearControlHighlights(time);
    if(policy.alwaysUpdateEnvironment||handled){if(policy.updatesPointerLock)environment.pointerLocked=pointerLocked();environment.pointer=p;session->setEnvironment(environment,time);}
    if(handled){
        if(e.kind==PointerKind::move)session->pointerMove(p,time);
        if(!policy.leftButtonCaptureOnly||e.button==PointerButton::left){if(e.kind==PointerKind::down||e.kind==PointerKind::doubleClick)host.capturePointer(true);if(e.kind==PointerKind::up)host.capturePointer(false);}
        markPointerDirty(true);
        // A press may open or close a projected editor under a still pointer.
        if(e.kind!=PointerKind::move)host.refreshCursor();
    }
    return handled;
}

bool Application::Impl::onPointer(const PointerEvent&e){
    auto stage=probe.measure(LiveProbe::pointer);if(!ready)return false;if(frameTrace)frameTracePointer=true;const auto time=now();const core::Point p{e.x,e.y};
    if(projectionShown()){
        // A consumed press, release or drag can change the toolbar, menu or media state its UIA group lists.
        // Releasing the capture sends a nested WM_CAPTURECHANGED (handed a later
        // time), so the refresh after it takes the host time again.
        if(projectionHandoff.acceptsInput()){bool handled{},locked{};
            (void)projectionCall("pointer",[&]{handled=projection->pointer(e,hostTime(time));locked=projection->preview()->pointerLocked();});
            host.capturePointer(locked);if(e.kind==PointerKind::move)markPointerDirty(false);else{if(handled)automationChanged();refresh(hostTime(time));}}return true;
    }
    using C=ModuleRegistry::Chain;
    if(rimHeld)return rimPointer(e,p,hostTime(time));
    // Arrange on HUD: a press Esc or arranging turning off dropped swallows
    // its drags and its release; any new press starts afresh.
    if((e.kind==PointerKind::down||e.kind==PointerKind::doubleClick)&&e.button==PointerButton::left)swallowsArrangePress=false;
    else if(swallowsArrangePress&&e.kind==PointerKind::move&&(e.modifiers&MK_LBUTTON))return true;
    else if(swallowsArrangePress&&e.kind==PointerKind::up&&e.button==PointerButton::left){swallowsArrangePress=false;host.capturePointer(false);host.refreshCursor();refresh(hostTime(time));return true;}
    // SystemHUDView.updateControlHighlights: the desktop clock's hover plate.
    // S-D4 (Mac parity): during the close a move reaches no highlight (Mac
    // updateHover returns before updateControlHighlights once
    // interactionEnabled is off), so every highlight kept from its start (the
    // clock, the Sanity gauge, the HUD elements strip) stays until the
    // pointer leaves the HUD (mouseExited) or the hide (concealed,
    // shelfHide). To clear them on the first move instead, call
    // clearControlHighlights for a move here too.
    if(e.kind==PointerKind::move||e.kind==PointerKind::leave){
        // Nothing under a HUD element hovers, the clock included.
        if(!closing){if(e.kind==PointerKind::move&&topElementAt(p))setClockHovered(false);else clockHover(e);}
        else if(e.kind==PointerKind::leave)clearControlHighlights(hostTime(time));
    }
    // Exclusive captures (the design confirm bar, the modal Settings card, Minigame rules, Calendar
    // and Reader menus, Map drag, Archive selection) run before floating Notes.
    // A guarded failure inside routePointer leaves the chain to continue.
    if(registry.first(C::pointerCapture,[&](ModuleOwner&o,const ModuleRouting&r){return o.capturesPointer()&&routePointer(o,r.pointerPolicy,e,hostTime(time),p);},"pointer"))return true;
    // The HUD elements on the top layer (Mac 11128791) take the pointer before
    // the alert banner, pinned notes, module controls and the clock.
    if(elementPointer(e,p,hostTime(time)))return true;
    // Arrange on HUD: below pointer captures, above the owners (a pinned note
    // or the charge capsule over a tile keeps its press: rightRowTarget).
    if(session->inputEnabled()&&arrangePointer(e,p,hostTime(time)))return true;
    if(rimPointer(e,p,hostTime(time)))return true;
    if(registry.first(C::pointer,[&](ModuleOwner&o,const ModuleRouting&r){return routePointer(o,r.pointerPolicy,e,hostTime(time),p);},"pointer"))return true;
    // The clock sits below popovers and workspace notes, beside navigation:
    // a style indicator selects that style, the rest opens Work Mode.
    if(clockPress(e,hostTime(time)))return true;
    // The industry logo owns its press and release (flickerIndustryLogo).
    if(logoPointer(e,hostTime(time)))return true;
    // Then the list's scroll indicators (pressedScrollDirection).
    if(scrollIndicatorPointer(e,hostTime(time)))return true;
    const auto at=hostTime(time);
    if(e.kind==PointerKind::move){environment.pointer=p;session->pointerMove(p,at);markPointerDirty(false);return true;}
    else if((e.kind==PointerKind::down||e.kind==PointerKind::doubleClick)&&e.button==PointerButton::left){environment.pointer=p;
        // HUDSourceWatchView.mouseDown forwards a press outside every source
        // control to SystemHUDView.mouseDown; nothing above consumed it, so
        // empty space outside the displayed circle closes the HUD with its
        // normal closing animation (OverlayController.closeSystemOverlay).
        if(backgroundPressCloses(p)){perform(lifecycle.close(),at);return true;}
        session->pointerDown(p,at);if(session->navigationPointerActive())host.capturePointer(true);}
    else if(e.kind==PointerKind::up&&e.button==PointerButton::left){environment.pointer=p;if(const auto action=session->pointerUp(p,at))activate(*action);host.capturePointer(false);}
    else if(e.kind==PointerKind::leave){environment.pointer.reset();session->pointerMove({},at);}
    else if(e.kind==PointerKind::captureLost){
        // Normal pointerUp has already cleared its drag/press before our
        // intentional ReleaseCapture sends this notification. Preserve its
        // hover; cancel only unfinished ownership lost to another action.
        if(session->navigationPointerActive()||session->pressed()){
            session->setInputEnabled(false,at);if(!closing&&session->phase()==core::VisibilityPhase::visible)session->setInputEnabled(true,at);
        }
    }
    else return false;refresh(at);return true;
}

bool Application::Impl::onWheel(const WheelEvent&e){
    if(!ready)return false;if(frameTrace)frameTraceWheel=true;const auto time=now();
    if(projectionShown()){if(projectionHandoff.acceptsInput()){bool handled{};(void)projectionCall("wheel",[&]{handled=projection->wheel(e,hostTime(time));});if(handled)automationChanged();refresh(time);}return true;}
    using C=ModuleRegistry::Chain;
    // Placing the HUD elements: the wheel neither scrolls nor turns anything.
    if(placingOverlay())return true;
    if(registry.first(C::wheelCapture,[&](ModuleOwner&o,const ModuleRouting&){return o.capturesWheel()&&session->inputEnabled()&&o.wheel(e,hostTime(time));},"wheel")){automationChanged();refresh(time);return true;}
    if(!e.horizontal&&rimAt({e.x,e.y})&&session->wheel({e.x,e.y},e.steps,e.linesPerStep,hostTime(time))){
        refresh(hostTime(time));return true;
    }
    if(auto*owner=registry.first(C::wheel,[&](ModuleOwner&o,const ModuleRouting&){return session->inputEnabled()&&o.wheel(e,hostTime(time));},"wheel")){
        automationChanged();
        if(owner->routing().wheelRefreshesPointerLock){environment.pointerLocked=pointerLocked();session->setEnvironment(environment,hostTime(time));}
        // Both maps publish camera changes at their next wake. Painting the
        // old image for each wheel sample also consumes a presentation slot.
        const bool pending=(owner==oemModuleOwner.get() && oem->cameraFramePending()) ||
                           (owner==mapModuleOwner.get() && operation->cameraFramePending());
        refresh(time,!pending);
        return true;
    }
    // Wheel input over the clock changes its style (horizontal) and never scrolls navigation.
    if(clockWheel(e,hostTime(time)))return true;
    if(e.horizontal)return false;const bool handled=session->wheel({e.x,e.y},e.steps,e.linesPerStep,hostTime(time));if(handled)refresh(time);return handled;
}

bool Application::Impl::onBeforeKeyTranslation(const NativeMessage&m){
    if(!ready||projectionShown())return false;
    if(registry.any([](ModuleOwner&o){return o.suppressesKeyFilters();},"key filter"))return false;
    const auto target=static_cast<HWND>(m.window),owner=static_cast<HWND>(host.hwnd());
    const bool ownerTarget=target==owner||IsChild(owner,target);bool stop=false;
    return registry.first(ModuleRegistry::Chain::filterKey,[&](ModuleOwner&o,const ModuleRouting&r){
        if(stop)return false;if(r.filterRequiresOwnerTarget&&!ownerTarget){stop=true;return false;}return o.filterKey(m);},"key filter")!=nullptr;
}

bool Application::Impl::onKey(const KeyEvent&e){
    auto stage=probe.measure(LiveProbe::key);
    if(ready&&projectionShown()){if(projectionHandoff.acceptsInput()){bool handled{};(void)projectionCall("key",[&]{handled=projection->key(e,now());});if(handled)automationChanged();refresh(now());}return true;}
    if(!focused)return false;
    if(ready){
        using C=ModuleRegistry::Chain;
        // Esc during a press on an Arrange on HUD tile, before both key chains.
        if(arrangeKey(e,now()))return true;
        // A handled key may open or close an editor (Return, Escape) under the pointer.
        if(registry.first(C::keyCapture,[&](ModuleOwner&o,const ModuleRouting&){return session->inputEnabled()&&o.capturesKeys()&&o.key(e,now());},"key")){automationChanged();refresh(now());if(e.kind==KeyKind::down)host.refreshCursor();return true;}
        if(registry.first(C::key,[&](ModuleOwner&o,const ModuleRouting&){return session->inputEnabled()&&o.key(e,now());},"key")){automationChanged();refresh(now());if(e.kind==KeyKind::down)host.refreshCursor();return true;}
    }
    if(ready&&e.kind==KeyKind::down&&e.value==VK_ESCAPE){if(!production())std::cout<<"Preview unhandled Escape"<<std::endl;perform(lifecycle.close(),now());return true;}
    return false;
}

void Application::Impl::onFocus(bool value){
    if(!production())std::cout<<"Preview focus: "<<value<<std::endl;focused=value;
    if(projectionShown()){if(!value)(void)projectionCall("focus",[&]{projection->cancelInteraction(now());});if(ready)refresh(now());return;}
    registry.forEach([&](ModuleOwner&o){o.focus(value,now());},"focus");
    if(ready){const auto time=now();if(!focused){environment.pointer.reset();session->pointerMove({},time);}refresh(time);}
}

void Application::Impl::onApplicationActive(bool active){
    // The tray menu's owner taking the foreground claims a press on the icon
    // (closeForFocusLoss): the HUD stays open, as on the Mac.
    applicationActive=active;if(active&&trayFocusLossAt){trayFocusLossAt.reset();scheduleDeadline();}
    if(ready)broadcast(active?HostEvent::Kind::applicationActivated:HostEvent::Kind::applicationDeactivated,now());
    if(ready&&active&&calendar)isolate(calendarModuleOwner,"system change",[&]{calendarSystemChanged();updateCalendarWake();});
    if(ready&&active)refreshExternalStatus(); // AppDelegate refreshes login status on activation
    if(ready&&visibleMode()&&!active)(void)closeForFocusLoss(now());
}
bool Application::Impl::closeForFocusLoss(double time,bool trayMenuWait){
    if(!ready||projectionHandoff.active()||closing||session->phase()==core::VisibilityPhase::concealed||!configuration.boolean("closeOnFocusLost"))return false;
    // Source exempts its own file panels and active shelf drag/drop (the drag
    // loop and its retract, hidden and restore presentation: hiding the
    // window hands the foreground to another one). Moving keyboard focus
    // between owned windows is not an application switch.
    const auto picker=mediaPicker?mediaPicker->stats():gpu::ShelfPickerStats{};
    if(picker.queued||picker.presenting||(shelf&&shelf->preservesFocusOnLoss())||lifecycle.shelfDragActive())return false;
    // A press on our tray icon: the Mac's status item opens its menu without
    // deactivating the app, so the HUD stays open and key. The close waits
    // for the menu's owner to take the foreground (onApplicationActive), and
    // follows after the grace if it never does (endTrayPressWait). The shell
    // is asked only here, once a close would follow. Asking it can dispatch
    // its messages: when one of them opened the menu and activated us
    // meanwhile, nothing waits and nothing closes.
    if(trayMenuWait&&tray&&tray->iconPressed()){if(!applicationActive){trayFocusLossAt=time+trayPressGrace;scheduleDeadline();}return false;}
    perform(lifecycle.close(),time);return true;
}
void Application::Impl::endTrayPressWait(double time){
    trayFocusLossAt.reset();if(!applicationActive)(void)closeForFocusLoss(time,false);
}

void Application::Impl::onDisplayChanged(){
    if(ready&&production())recordDisplays(); // AppDelegate: screen parameter change refreshes displays
    // A display change can move the default adapter: recreate the renderer on it.
    if(ready&&production()){checkAdapter(now());if(stopping)return;}
    if(ready)broadcast(HostEvent::Kind::displaysChanged,now());
    // OverlayController.reposition while the HUD is presented (hot-plug,
    // resolution or arrangement): keep or move the covered display, or close.
    if(ready&&!stopping&&!projectionHandoff.active())repositionHUD(now());
    if(!ready||!projectionHandoff.active()||projectionHandoff.phase()!=ProjectionHandoff::Phase::projection)return;
    // Compositor calls may dispatch this notification. Retain only the
    // latest topology signal, then resize/release after the current paint.
    projectionDisplayPending=true;refresh(now());
}

void Application::Impl::onCloseRequested(){
    if(!production())std::cout<<"Preview native close request"<<std::endl;if(!ready)return;
    if(projectionHandoff.active()){projectionTrayAction=gpu::TrayAction::openOverlay;refresh(now());}else perform(lifecycle.close(),now());
}

void Application::Impl::onDeadline(double time){
    const FatalStage stage("deadline");
    if(!ready||stopping)return;
    // The wake's sample, clamped: owners' deadline() callbacks record at the
    // owner clock (Media Assembly's debounced "edited", Work Mode completion),
    // so every later hand-off below takes the host time again.
    time=hostTime(time);
    bool artwork=projectionShown()&&projection->dismissalComplete(time);
    // Midnight is taken before the Calendar call: a Calendar owner disabled
    // by a failure (its call skipped) keeps no past wake for the host.
    if(calendarNextWake&&*calendarNextWake<=time){calendarNextWake.reset();isolate(calendarModuleOwner,"midnight",[&]{calendarSystemChanged();updateCalendarWake();});artwork=true;}
    if(frameTargetsIdleAt&&*frameTargetsIdleAt<=time){
        frameTargetsIdleAt.reset();
        if(session->phase()==core::VisibilityPhase::concealed&&!projectionHandoff.active()&&!projectionShown()&&renderer.stats().initialized){
            try{(void)renderer.releaseFrameTargets();}
            catch(const std::exception&){if(!production())throw;}
        }
    }
    if(graphicsIdleAt&&*graphicsIdleAt<=time)releaseIdleGraphics(time);
    if(artworkPrewarmAt&&*artworkPrewarmAt<=time)prewarmNextPage(time);
    if(transitionDeadline&&*transitionDeadline<=time){transitionDeadlineExpired(time);if(stopping)return;time=hostTime(time);}
    // The tray icon was pointed at but no opening came: the device prepared
    // for it goes again (Renderer::discardPreparedDevice).
    if(preparedGraphicsUntil&&*preparedGraphicsUntil<=time){preparedGraphicsUntil.reset();
        if(session->phase()==core::VisibilityPhase::concealed)(void)renderer.discardPreparedDevice();}
    // A press on the tray icon that no menu claimed (dragged off the icon,
    // held past the grace); a menu refused the foreground ends it from its
    // own loop (onAppMessage's trayPressTimer).
    if(trayFocusLossAt&&*trayFocusLossAt<=time)endTrayPressWait(time);
    registry.forEach([&](ModuleOwner&o){artwork=o.deadline(hostTime(time))||artwork;if(o.routing().deadlineRefreshesPointerLock){environment.pointerLocked=pointerLocked();session->setEnvironment(environment,hostTime(time));}},"deadline");
    time=hostTime(time);
    if(artwork)automationChanged();
    if(mediaBroker){const auto wake=mediaBroker->nextWakeTime();const bool due=wake&&*wake<=time;if(session->phase()==core::VisibilityPhase::concealed){mediaBroker->sample(time);if(notes)notes->refreshSharedMedia(hostTime(time));if(archive)isolate(archiveModuleOwner,"deadline",[&]{(void)archive->refreshMedia(hostTime(time));});if(projectionShown()){(void)projectionCall("media",[&]{projection->mediaChanged(hostTime(time));});artwork=artwork||due;}}else artwork=artwork||due;}
    time=hostTime(time);
    if(headerClock.wake(time)||workMode)artwork=updateClock()||artwork;
    if(production())(void)syncWorkModeTrayMenu(time);
    if(eventRecorder&&workMode)eventRecorder->receiveWork(workMode->snapshot(hostTime(time)));
    if(eventSaves){const FatalStage save("event log save");eventSaves->capture(hostTime(time));}syncActivityTelemetry(time);if(activityProbe)activityProbe->update(hostTime(time));
    time=hostTime(time);perform(lifecycle.advance(time),time);
    scheduleDeadline();if(artwork)refresh(time);
}

void Application::Impl::onFrame(double time){
    const FatalStage stage("frame");
    if(!ready)return;
    time=hostTime(time);
    if(!args.liveDiagnostics.empty()&&probe.enabled&&!diagnosticFinished){
        if(diagnosticStart==0)diagnosticStart=time;const auto elapsed=time-diagnosticStart;
        const int phase=elapsed<3?0:elapsed<8?1:elapsed<13?2:3;
        if(phase!=probe.phase)probe.next(phase,time);
        if(phase>=1&&!diagnosticEditing&&phase<3){auto measured=probe.measure(LiveProbe::editTransition);diagnosticEditing=notes->diagnosticEditing(true,time);}
        if(phase==2){environment.pointer=core::Point{metrics.width*.5+200*std::sin(elapsed*2),metrics.height*.5+120*std::cos(elapsed*2)};session->pointerMove(environment.pointer,time);}
        if(phase==3&&diagnosticEditing){auto measured=probe.measure(LiveProbe::editTransition);if(notes->diagnosticEditing(false,time))diagnosticEditing=false;}
        if(elapsed>=16){probe.flush(time);probe.enabled=false;gpu::setTextInputDiagnosticsEnabled(false);diagnosticFinished=true;perform(lifecycle.close(),time);if(stopping)return;}
    }
    const auto presented=presentFrame(time);
    if(!presented||stopping)return;
    const bool active=*presented;
    time=hostTime(time);
    if(projectionShown()){
        if(projection->dismissalComplete(time))if(auto command=projectionHandoff.projectionClosed(projectionHandoff.generation()))projectionCommand(*command,time);
        if(!projectionActions.empty()||projectionTrayAction||projectionDisplayPending||projectionResizePending)refresh(now());
        host.setFrameDemand(demand(now()));scheduleDeadline();return;
    }
    host.setFrameDemand(demand(time));scheduleDeadline();
    // A close queued during the opening starts in finishOpening; under Reduce
    // Motion it also finished there (Impl::close), so this frame is done.
    if(lifecycleOpening&&!closing&&session->phase()==core::VisibilityPhase::visible){finishOpening(time);if(stopping||concealedBroadcast)return;}
    if(shelfDragFrame(time,!active)||stopping)return;
    if(!active&&session->phase()==core::VisibilityPhase::concealed)finishConcealment(time);
}
// One frame's present() as the host's frame runs it, and as an opening draws
// its first pose before the window shows (showOpening). A lost GPU device
// ends this run (main.cpp starts a fresh owner): nothing is returned then.
std::optional<bool> Application::Impl::presentFrame(double time){
    // A module opened from inside an owner call is repaired before this frame.
    if(pendingRepair&&!registry.routing()){const auto module=*pendingRepair;pendingRepair.reset();(void)repairModule(module,time);}
    const auto frameStart=Clock::now();bool active{};
    framePresenting=true;
    try{active=present(time,true);framePresenting=false;}catch(const std::exception&e){framePresenting=false;if(recoverDevice(e,time))return std::nullopt;throw;}
    catch(...){framePresenting=false;throw;}
    if(startupTrace)startupTrace->frame(frameStart,Clock::now());
    return active;
}
// OverlayController.finishSystemOpening: the source entrance is complete
// once the session is visible; a focus loss queued during opening closes now.
void Application::Impl::finishOpening(double time){
    transitionDeadline.reset();
    const auto token=*lifecycleOpening;lifecycleOpening.reset();traceOpened(time);perform(lifecycle.didOpen(token),time);
    if(startupTrace&&startupTrace->complete())writeStartupTrace();
    if(lifecycleTraced()&&memoryTrace->openings<8)recordMemory("opened-"+std::to_string(++memoryTrace->openings),false);
    // Entries enabled only once opening completes (the Power navigation entry) re-read their state.
    automationChanged();refreshAutomation();
}
// OverlayController.finishSystemClosing: the session is concealed and nothing
// presents any more; the window hides (keeping the topmost band, as orderOut
// keeps the panel's level) and the lifecycle's close completes.
void Application::Impl::finishConcealment(double time,bool inRequest){
    frameTraceHasBaseline=false;frameTracePointer=false;frameTraceWheel=false;
    transitionDeadline.reset();
    if(notes)notes->setMediaActive(false,hostTime(time));host.hide();concealed(time);
    core::SystemOverlayEffects closed;
    if(lifecycleClosing){const auto token=*lifecycleClosing;lifecycleClosing.reset();closed=lifecycle.didClose(token);}
    if(projectionHandoff.phase()==ProjectionHandoff::Phase::closingHUD){
        const auto display=projectionDisplay(hudDisplay);if(display)moveProjection(*display);
        if(auto command=projectionHandoff.hudClosed(projectionHandoff.generation(),display.has_value(),display?std::optional(display->handle):std::nullopt)){
            // tearDownSystemPresentation's lastSystemModule didSet: the hand-off
            // saves the module left (Projection) before Projection takes over.
            core::SystemOverlayEffects remembered;
            for(const auto&e:closed)if(e.kind==core::SystemOverlayEffect::Kind::rememberModule)remembered.push(e);
            perform(remembered,time);projectionCommand(*command,now());return;}
        // No display left: the hand-off ended (OverlayController.cancelProjection),
        // no Projection is active any more and the close completes as any other.
        setProjectionActive(false,time);
    }
    if(!closed.empty()){perform(closed,time);if(stopping)return;}
    // A development preview quits with its window; the hidden idle and animation traces keep running closed.
    const bool previewQuits=!production()&&!tray&&!quitRequested&&!realClockTrace();
    // A close Reduce Motion finished inside its request (a canvas event:
    // Storage Settings, a Settings link): the Shell hand-offs, which may
    // pump messages, run from a posted notice, as a frame's close runs them
    // after the event. A preview that quits now opens them before it quits.
    if(inRequest&&!previewQuits&&!afterCloseQueued&&(pendingShelfReveal||pendingStorageSettings||pendingLink))
        afterCloseQueued=PostMessageW(static_cast<HWND>(host.hwnd()),afterCloseMessage,serviceGeneration,0)!=FALSE;
    if(!afterCloseQueued)openAfterConcealed();
    if(previewQuits)finishQuit(time);else if(!stopping)scheduleDeadline();
}
// OverlayController.transitionDeadline expired with the transition still
// running (no frame reached its end): the opening is shown stable and
// completes (a close queued meanwhile then starts), a close conceals the
// source and completes, through the same ends a frame reaches.
void Application::Impl::transitionDeadlineExpired(double time){
    transitionDeadline.reset();
    if(lifecycleTraced()&&memoryTrace->deadlines<8)recordMemory("transition-deadline-"+std::to_string(++memoryTrace->deadlines),false);
    if(lifecycleClosing&&closing&&lifecycle.phase()==core::SystemOverlayPhase::closing){
        if(session->phase()!=core::VisibilityPhase::concealed)session->conceal(time);
        host.setFrameDemand(demand(time));finishConcealment(time);
    }else if(lifecycleOpening&&!closing&&lifecycle.phase()==core::SystemOverlayPhase::opening){
        if(session->phase()!=core::VisibilityPhase::visible){session->showStable(time,0x5eed);session->setInputEnabled(true,time);}
        finishOpening(time);if(!stopping)refresh(now());
    }
}

// OverlayController.tearDownSystemPresentation: the hand-offs to other
// applications wait for the normal close to finish (the panel ordered out;
// here the window hidden), then open in front of
// the windows the HUD covered; a quit or forced close drops them.
// OverlayController.performShelfDragAction on this host. The retract is the
// presentation's own close (owners' overlayClosing, the source exit, the
// module fade) without the lifecycle's: the HUD stays open for the drag's
// end. When it ends the window hides and everything stays presented (no
// overlayConcealed broadcast, no graphics release: the Mac keeps its view);
// a cancelled drag opens that presentation again with the deploy entrance on
// the same display (no new display choice, no opening trace); a delivered
// one is concealed at once, without a second animation (forceConceal).
// Frames run inside the OLE drag loop's nested dispatch, so the exit plays
// and the window hides during the drag; should they not, the state resolves
// on the frames after the loop returns.
// The Mac hides and restores the same view without prepareToLeave, so the
// Shelf keeps its scroll across the drag: the hide here (overlayRetracted),
// or a restore before it (the open ends the retract's close), leaves its
// canvas, which would then start at the top, so each keeps that scroll.
void Application::Impl::shelfDragEffect(const core::SystemOverlayEffect&e,double time){
    using K=core::SystemOverlayEffect::Kind;
    const auto keepShelfScroll=[&]{if(shelf)isolate(shelfModuleOwner,"drag",[&]{if(auto*c=shelf->canvas())c->keepsScrollOnNextShow();});};
    switch(e.kind){
    case K::shelfRetract:shelfRestoring.reset();shelfRetracting=e.token;close(time);break;
    // stopMotionForConcealment + orderOut: the hidden HUD ends what the
    // retract's close left playing (overlayRetracted; no overlayConcealed)
    // and clears the highlights kept through it (deactivateModuleInput:
    // clearControlHighlights).
    case K::shelfHide:host.hide();presentationPriority.restore();clearControlHighlights(time);broadcast(HostEvent::Kind::overlayRetracted,time);keepShelfScroll();break;
    case K::shelfRestore:shelfRetracting.reset();shelfRestoring=e.token;prepareGraphics(false);showOpening(time);keepShelfScroll();break;
    case K::shelfClose:shelfRetracting.reset();shelfRestoring.reset();forceConceal(time);break;
    default:break;
    }
}
// The retract's exit and the restore's entrance end on the frame the source
// session settles (settled: nothing else animates). true while the drag
// holds the HUD: retracting, hidden, restoring, or force-concealed until the
// loop ends; the normal close's completion (concealed broadcast, hand-offs,
// the development preview's quit) does not run then.
bool Application::Impl::shelfDragFrame(double time,bool settled){
    if(shelfRestoring&&!closing&&session->phase()==core::VisibilityPhase::visible){const auto token=*shelfRestoring;shelfRestoring.reset();
        perform(lifecycle.shelfDragRestored(token),time);automationChanged();refreshAutomation();if(stopping)return true;}
    if(shelfRetracting&&settled&&session->phase()==core::VisibilityPhase::concealed){const auto token=*shelfRetracting;shelfRetracting.reset();
        retractDesignDensity();designDensityRetracted=true; // the restore's deploy (or a delivered drag's concealment) starts from it
        perform(lifecycle.shelfDragRetracted(token),time);}
    return lifecycle.shelfDragActive();
}
// HUDFileShelfInteraction.beginOutgoingDrag through draggingSession(_:endedAt:):
// the Shelf's input locks (the press that started the drag ends without a
// click), the HUD retracts (OverlayController.onShelfDragSessionBegan) and
// the loop runs: the copy-only OLE DoDragDrop with its Shell drag image, or
// a hidden test's stand-in. After the loop returned (the source is no longer
// in use) its end closes the hidden HUD when a destination accepted the copy
// and otherwise brings it back (onShelfDragSessionEnded). true: delivered.
bool Application::Impl::shelfDragOut(const std::function<HRESULT(DWORD&)>&loop,double time){
    isolate(shelfModuleOwner,"drag",[&]{shelf->setNativeDragActive(true);});
    host.capturePointer(false);environment.pointerLocked=false;session->setEnvironment(environment,time);
    perform(lifecycle.beginShelfDrag(),time);
    // Not ported: panel.ignoresMouseEvents during the exit (shelf_owner.hpp).
    DWORD effect{};HRESULT result{E_FAIL};
    try{result=loop(effect);}
    catch(...){isolate(shelfModuleOwner,"drag",[&]{shelf->setNativeDragActive(false);});if(!stopping)perform(lifecycle.endShelfDrag(false),now());throw;}
    isolate(shelfModuleOwner,"drag",[&]{shelf->setNativeDragActive(false);});
    const bool delivered=result==DRAGDROP_S_DROP&&(effect&DROPEFFECT_COPY);
    if(!stopping)perform(lifecycle.endShelfDrag(delivered),now());
    return delivered;
}

void Application::Impl::openAfterConcealed(){
    // A Shelf "Reveal" selects the item in File Explorer.
    if(pendingShelfReveal&&visibleMode()&&!quitRequested){
        auto access=std::move(*pendingShelfReveal);pendingShelfReveal.reset();
        if(FAILED(gpu::revealShelfReference(std::move(access)))&&shelf)
            isolate(shelfModuleOwner,"reveal",[&]{shelf->revealFailed();});
    }
    // Storage Settings (openStorageAfterClose).
    if(pendingStorageSettings)openPendingStorageSettings();
    // Settings links, the update pages and the login's runtime download (afterSystemClose).
    if(pendingLink)openPendingLink();
}

// The shared executors' coalesced completion notice. Completions an owner
// submitted run under that owner's isolation (UtilityExecutor attribution);
// each module's queue-capacity callback runs under its own.
void Application::Impl::utilityCompleted(){
    const FatalStage stage("utility completion");
    if(utility)utility->drain();if(centerLogoRetry)updateCenterLogo();if(pointerRetry)updatePointer();if(longWork)longWork->drain();
    if(activityProbe)activityProbe->submitPending();syncActivityTelemetry(now());if(systemServices)systemServices->clipboard_queue_capacity_available();
    // Storage and Activity Monitor take their completions in the broadcast
    // below (their design owners' hostEvent).
    if(archiveService)isolate(archiveModuleOwner,"utility completion",[&]{archiveService->queueCapacityAvailable();});
    if(readerOwner)isolate(readerModuleOwner,"utility completion",[&]{readerOwner->queueCapacityAvailable();});
    if(calendarState)isolate(calendarModuleOwner,"utility completion",[&]{calendarState->queueCapacityAvailable();calendarNotifications->queueCapacityAvailable();});
    if(auto*centre=dynamic_cast<tools::NotesCentreOwner*>(notesCentreModuleOwner.get()))isolate(notesCentreModuleOwner,"utility completion",[&]{centre->queueCapacityAvailable();});
    if(settingsSaves){settingsSaves->queueCapacityAvailable();if(settingsSaves->status().error&&settingsUI)isolate(settingsModuleOwner,"utility completion",[&]{settingsUI->controller().setStatus(*settingsSaves->status().error);});}
    if(volumeIcons)isolate(volumeModuleOwner,"utility completion",[&]{volumeIcons->queueCapacityAvailable();});
    if(eventSaves)eventSaves->retry();broadcast(HostEvent::Kind::utilityCompleted,now());
}

// SystemHUDView.coreDesignPoint: the client point on the source center plane
// (the 1000 x 640 design canvas the module plane, notes and editors share);
// none when the plane does not invert there.
std::optional<core::Point> Application::Impl::coreDesignPoint(core::Point client)const{
    if(!chromePlan||!chromePlan->projection().center||!metrics.pixelWidth||!metrics.pixelHeight||!(metrics.scale>0)||!std::isfinite(client.x)||!std::isfinite(client.y))return std::nullopt;
    const auto plane=core::Projection::viewport(gpu::layerViewportProjection(metrics.pixelWidth,metrics.pixelHeight)*core::Matrix4::scale(metrics.scale,metrics.scale)**chromePlan->projection().center,metrics.pixelWidth,metrics.pixelHeight);
    return plane.unproject({client.x*metrics.scale,client.y*metrics.scale});
}
// HUDSourceWatchView.mouseDown: a press over a source control (a button,
// disabled or deploying cards included, the scroll strip and the gaps of the
// navigation viewport, the industry logo) stays with the source; any other
// press is the native host's (SystemHUDView.mouseDown). The host's pointer
// chains, Notes and the clock already took theirs (popovers and menus unwind
// first, a modal card covers everything), so what reaches this point is empty
// space: inside the displayed circle (radius 310 around the design center
// 500,320, through the same live projection that draws it) it belongs to the
// HUD, outside it - the sides of the screen and the rest of the transparent
// overlay - it closes the HUD with the normal closing animation. Accepted
// while input is enabled and during the entrance (the controller queues the
// close until the opening completes); never while quitting or closing.
bool Application::Impl::backgroundPressCloses(core::Point client){
    if(!ready||stopping||closing||quitRequested||!notes)return false;
    const auto phase=session->phase();
    if(phase==core::VisibilityPhase::concealed||!(session->inputEnabled()||phase==core::VisibilityPhase::opening))return false;
    if(designOverlay&&designOverlay->capturesPointer())return false;
    if(session->sourceControlAt(client,centerLogoMainID))return false;
    // A press over a shown owner control (ModuleOwner::covers, e.g. the header
    // sanity wallet at core design 562,2 168x42, almost entirely outside the
    // displayed circle) is never a background press. During the entrance the
    // owners' pointer routes refuse input (routePointer needs inputEnabled), so
    // without this the press would queue a close.
    if(registry.covers(client))return false;
    std::optional<core::Point> design=coreDesignPoint(client);
    if(!design){
        // SystemHUDView: `coreDesignPoint(p) ?? p` (the flat design point).
        const auto layout=source::DesktopChromeLayout::make(chromeSettings(notes->selected()),core::Matrix4{},core::Matrix4{});
        if(!(layout.designScale>0))return false;
        design=core::Point{(client.x-layout.designOrigin.x)/layout.designScale,(client.y-layout.designOrigin.y)/layout.designScale};
    }
    const double dx=design->x-500,dy=design->y-320;
    return !(dx*dx+dy*dy<310.*310.);
}

std::optional<std::intptr_t> Application::Impl::onAppMessage(const NativeMessage&m){
    auto stage=probe.measure(LiveProbe::message);
    if(!stopping&&systemServices)systemServices->handle_message(m.message,m.wParam,m.lParam);
    // The summon hook (app/summon_hotkey.hpp) recognised the chord: the same
    // toggle as WM_HOTKEY. A Windows-key chord is reported by both paths;
    // RegisterHotKey's copy right after the hook's is the same press.
    if(ready&&m.message==summonHookMessage){
        if(m.wParam==summonHookGeneration&&summonHook&&summonHook->running()&&summonHotkeyEnabled()&&!quitRequested&&!stopping){
            const auto time=now();lastHookSummon=time;trayAction(gpu::TrayAction::openOverlay,true,time);}
        return 0;
    }
    // Pointing at or pressing the tray icon precedes an opening from its
    // menu by a few hundred milliseconds at least: a device released after
    // a long close starts being created now (discarded again if no opening
    // follows). Version 4 notifications carry the event in the low word.
    if(ready&&tray&&m.message==trayMessage&&session->phase()==core::VisibilityPhase::concealed){
        const auto event=LOWORD(static_cast<DWORD>(m.lParam));
        if(event==WM_MOUSEMOVE||event==WM_LBUTTONDOWN||event==WM_RBUTTONDOWN||event==WM_CONTEXTMENU||event==NIN_SELECT||event==NIN_KEYSELECT)prepareGraphics(true);
    }
    // The end of a tray press's wait inside the tray's menu (below).
    if(m.message==WM_TIMER&&m.wParam==trayPressTimer){
        KillTimer(static_cast<HWND>(host.hwnd()),trayPressTimer);
        if(ready&&!stopping&&trayFocusLossAt){endTrayPressWait(hostTime(OverlayHost::clockNow()));scheduleDeadline();}
        return 0;
    }
    // A press on the icon still waiting while the tray runs its menu: the
    // menu's modal loop dispatches this thread's messages instead of the
    // host's pump, so the host's deadline never ends the wait there, and a
    // menu whose owner was refused the foreground (no activation claims the
    // press) would keep the HUD over the application the user went to for
    // as long as the menu stays up. A window timer, which the loop
    // dispatches, ends the wait at the same time.
    const auto window=static_cast<HWND>(host.hwnd());
    const bool trayMenuTimed=ready&&tray&&tray->opensMenu(m.message,m.wParam,m.lParam)&&trayFocusLossAt&&
        SetTimer(window,trayPressTimer,static_cast<UINT>(std::ceil(std::max(0.,*trayFocusLossAt-hostTime(OverlayHost::clockNow()))*1000)),nullptr)!=0;
    bool trayHandled{};
    try{trayHandled=ready&&tray&&tray->message(m.message,m.wParam,m.lParam);}catch(...){if(trayMenuTimed)KillTimer(window,trayPressTimer);throw;}
    if(trayMenuTimed)KillTimer(window,trayPressTimer);
    if(trayHandled){
        if(const auto action=tray->takeAction()){
            const bool hotkey=m.message==WM_HOTKEY;
            const bool fromMenu=tray->actionFromMenu();
            const bool toggle=hotkey||tray->actionToggles();
            // A left click on the tray icon toggles the HUD (the second click
            // of a double click opens it) without opening a menu: skip any
            // press-for-menu wait and keep the foreground the Shell granted
            // on NIN_SELECT.
            if(!fromMenu&&trayFocusLossAt){trayFocusLossAt.reset();scheduleDeadline();}
            const auto time=now();
            if(!(hotkey&&lastHookSummon&&time-*lastHookSummon<.3))trayAction(*action,toggle,time);
            // A menu item whose action left the HUD not showing (Preview
            // Charging, which does nothing during Projection or over a
            // closing HUD, an opening a closing HUD ignores, an action
            // Projection defers): the menu's never-shown owner holds the
            // foreground, so the shown window (Projection, the closing HUD,
            // which hands it on as it hides) takes it back, or else the
            // notification area, as after a dismissed menu. An item that
            // showed the HUD keeps it, as does one chosen over the open HUD
            // a press on the icon left open (closeForFocusLoss): trayAction
            // shows it again. Never after the hotkey or a left-click toggle,
            // which open no menu.
            if(tray&&trayReturnsFocus(!fromMenu))tray->returnFocus();
        }
        return 0;
    }
    if(ready&&m.wParam==serviceGeneration){
        // Utility completions run under their submitting owner's isolation.
        if(m.message==utilityMessage){utilityCompleted();refresh(now());return 0;}
        if(m.message==audioMessage&&(audio||rimDevices)){
            // The shared AudioRuntime posted one coalesced notice: adopt the
            // publication, feed the Event Log device list and the areas. The
            // Volume binding republishes under Volume's isolation only.
            const FatalStage audioStage("audio");const auto changes=audio?drainAudio(registry,volumeModuleOwner.get(),*audio):gpu::AudioRuntimeChanges{};
            const auto time=now();
            const bool rimChanged=rimDevices&&rimDevices->drain();
            if(rimChanged)syncRim(time);
            if(changes.devices&&eventRecorder)if(const auto deviceNames=audio->deviceLabels())eventRecorder->receiveAudioDevices(*deviceNames);
            std::uint32_t flags{};
            if(changes.snapshot)flags|=HostEvent::audioSnapshot;if(changes.volume)flags|=HostEvent::audioVolume;
            if(changes.applications)flags|=HostEvent::audioApplications;if(changes.devices)flags|=HostEvent::audioDevices;
            if(flags)broadcast(HostEvent::Kind::audioChanged,time,flags);
            if(changes.volume||rimChanged)refresh(time);return 0;
        }
        if(m.message==hudDropMessage){receiveDrop(now());return 0;}
        if(m.message==prewarmMessage){prewarm();return 0;}
        // The ID card feed changed while the HUD was concealed (connectAreas).
        if(m.message==idCardMessage){idCardQueued=false;const FatalStage idCardStage("id card");
            if(idCard&&!stopping&&session->phase()==core::VisibilityPhase::concealed)if(auto next=idCard->apply())session->setDesktopSettings(std::move(*next));
            return 0;}
        if(m.message==themeColorMessage){chooseThemeColor();return 0;}
        // The hand-offs of a close that finished inside its request (finishConcealment);
        // a summon that opened the HUD again meanwhile keeps them for its close.
        if(m.message==afterCloseMessage){afterCloseQueued=false;if(hudClosed())openAfterConcealed();return 0;}
        if(m.message==projectionDropMessage){
            auto paths=std::exchange(projectionDrop->paths,{});const auto time=now();
            if(!paths.empty()&&projectionShown()&&projectionHandoff.acceptsInput())(void)projectionCall("drop",[&]{if(const auto token=projection->preview()->prepareImportRequest()){
                try{std::vector<tools::ProjectionImportFile>files;files.reserve(paths.size());for(auto&path:paths){auto title=utf8(utf8Path(path).filename());files.push_back({std::move(path),std::move(title),{}});}
                    projection->media()->beginImport(*token,files,projectionDrop->point,hostTime(time));
                }catch(const std::exception&){projection->preview()->receiveImportError(*token,std::string(core::translated(core::selectedFilesUnopened,watchAppearance.language)),hostTime(time));}
            }});
            refresh(time);return 0;
        }
        if(m.message==projectionActionMessage){
            projectionActionsQueued=false;const auto time=now();if(projectionPainting)return 0;
            if(auto trayRequest=std::exchange(projectionTrayAction,{})){
                if(*trayRequest==gpu::TrayAction::quit){projectionActions.clear();cancelProjectionPicker();if(auto command=projectionHandoff.cancel())projectionCommand(*command,time);perform(lifecycle.requestTermination(),time);return 0;}
                if(projectionHandoff.active()){
                    if(auto command=projectionHandoff.external(static_cast<std::uint64_t>(*trayRequest)))projectionCommand(*command,time);
                }
            }
            if(auto resized=std::exchange(projectionResizePending,{}))onResize(*resized);
            if(std::exchange(projectionDisplayPending,false)&&projectionHandoff.phase()==ProjectionHandoff::Phase::projection){
                if(const auto display=projectionDisplay(hudDisplay)){moveProjection(*display);projectionHandoff.reposition(display->handle);}
                else{if(auto command=projectionHandoff.cancel())projectionCommand(*command,time);host.hide();host.setFrameDemand({});}
            }
            while(!projectionActions.empty()){
                auto action=std::move(projectionActions.front());projectionActions.pop_front();
                if(!projectionShown()||!projectionHandoff.acceptsInput())continue;
                using K=tools::ProjectionPreviewAction::Kind;
                if(action.kind==K::returnToHUD){if(auto command=projectionHandoff.returnToHUD())projectionCommand(*command,time);continue;}
                (void)projectionCall("action",[&]{auto*view=projection->preview();
                    if(action.kind==K::togglePlayback||action.kind==K::seek){projection->media()->action(action,hostTime(time));return;}
                    if(!view->importRequestCurrent(action.generation))return;
                    try{
                        if(action.kind==K::chooseLocal){
                            if(requestMediaPicker()){pickerOwner=PickerOwner::projection;pendingProjectionPicker=action;host.capturePointer(false);}
                            else view->receiveImportError(action.generation,std::string(core::translated(core::filePickerBusy,watchAppearance.language)),hostTime(time));
                        }else if(action.kind==K::useShelf&&shelf){
                            auto lease=std::make_shared<ehud::data::ShelfFileAccess>(shelf->access(action.shelfID));need(lease->open()&&!lease->metadata().isDirectory,"Shelf Projection reference is unavailable");
                            const std::array files{tools::ProjectionImportFile{lease->metadata().windowsPath,lease->metadata().name,lease}};
                            projection->media()->beginImport(action.generation,files,{},hostTime(time));
                        }
                    }catch(const std::exception&){view->receiveImportError(action.generation,std::string(core::translated(core::selectedFilesUnopened,watchAppearance.language)),hostTime(time));}});
            }
            if(projectionShown()&&projection->dismissalComplete(time))if(auto command=projectionHandoff.projectionClosed(projectionHandoff.generation()))projectionCommand(*command,time);
            refresh(time);return 0;
        }
        if(m.message==readerActionMessage){
            readerActionQueued=false;auto action=std::exchange(pendingReaderAction,{});const auto time=now();
            if(action&&reader)isolate(readerModuleOwner,"import",[&]{if(!reader->importRequestCurrent(action->generation))return;try {
                if(action->kind==tools::ReaderImportAction::Kind::chooseLocal){
                    if(pickerOwner!=PickerOwner::none||!mediaPicker)reader->receiveImportError(action->generation,modules::readerTranslation(core::filePickerBusy,watchAppearance.language),hostTime(time));
                    // Choose file, or Relink…'s message (Locate {0}) on the same single-book picker.
                    else {const auto&caption=action->caption;mediaPicker->setLabels({caption,caption,caption,gpu::ShelfPickerMode::singleReaderFile});
                        if(mediaPicker->request()){pickerOwner=PickerOwner::reader;pendingReaderPicker=*action;host.capturePointer(false);}
                        else reader->receiveImportError(action->generation,modules::readerTranslation(core::filePickerBusy,watchAppearance.language),hostTime(time));}
                }else if(shelf){auto lease=std::make_shared<ehud::data::ShelfFileAccess>(shelf->access(action->shelfID));need(lease->open()&&!lease->metadata().isDirectory,"Shelf book reference is unavailable");importReaderReference(action->generation,lease->metadata().windowsPath,lease,time);}
            }catch(const std::exception&){reader->receiveImportError(action->generation,modules::readerTranslation(core::selectedFilesUnopened,watchAppearance.language),hostTime(time));}});
            refresh(time);return 0;
        }
        if(m.message==calendarChangedMessage){calendarRefreshQueued=false;updateCalendarWake();if(calendar)isolate(calendarModuleOwner,"calendar change",[&]{calendar->controllerChanged();});refresh(now());return 0;}
        if(m.message==readerChangedMessage){readerRefreshQueued=false;refresh(now());return 0;}
        if(m.message==clipboardChangedMessage){clipboardRefreshQueued=false;if(clipboardCanvas)isolate(clipboardModuleOwner,"clipboard",[&]{clipboardCanvas->storeChanged();});
            if(session->phase()!=core::VisibilityPhase::concealed)refresh(now());return 0;}
        if(m.message==eventChangedMessage){eventRefreshQueued=false;if(eventLogCanvas)isolate(eventLogModuleOwner,"event log",[&]{eventLogCanvas->storeChanged();});refresh(now());return 0;}
        if(m.message==archiveChangedMessage){archiveRefreshQueued=false;if(archive)isolate(archiveModuleOwner,"archive",[&]{archive->stateChanged(hostTime(now()));});refresh(now());return 0;}
        if(m.message==sharedMediaMessage&&mediaBroker){const FatalStage mediaStage("shared media");const auto time=now();mediaBroker->accept(m.wParam,time);if(notes)notes->refreshSharedMedia(hostTime(time));if(archive)isolate(archiveModuleOwner,"shared media",[&]{(void)archive->refreshMedia(hostTime(time));});if(projectionShown())(void)projectionCall("media",[&]{projection->mediaChanged(hostTime(time));});refresh(time);return 0;}
        if(m.message==mediaPickerMessage&&mediaPicker){
            host.suspendCursor(true);mediaPicker->handleMessage(m.wParam,m.lParam);host.suspendCursor(false);
            if(auto result=mediaPicker->drain(m.wParam)){
                const auto owner=std::exchange(pickerOwner,PickerOwner::none);auto action=std::move(pendingArchivePicker);pendingArchivePicker.reset();auto readerAction=std::move(pendingReaderPicker);pendingReaderPicker.reset();auto projectionAction=std::exchange(pendingProjectionPicker,{});const auto time=now();
                if(owner==PickerOwner::logo||owner==PickerOwner::pointer){
                    // HUDSettingsInteraction.chooseImage: one image, imported on the shared executor.
                    const bool pointer=owner==PickerOwner::pointer;
                    auto request=std::exchange(pointer?pendingPointerImport:pendingLogoImport,std::nullopt);
                    if(request&&request->generation==(pointer?pointerImportGeneration:logoImportGeneration)&&!result->canceled()&&SUCCEEDED(result->result)&&result->paths.size()==1)importPictureFile(result->paths.front(),std::move(*request),pointer);
                    else if(request&&!result->canceled()&&FAILED(result->result)&&settingsUI)isolate(settingsModuleOwner,pointer?"pointer":"center logo",[&]{settingsUI->showImportError(modules::centerLogoErrorText(modules::CenterLogoError::invalidImage,settingsLanguage(configuration)),hostTime(time));});
                }else if(owner==PickerOwner::area){
                    ApplicationFileResult area;area.cancelled=result->canceled();area.invalidSelection=!area.cancelled&&result->invalidSelection();
                    area.failed=!area.cancelled&&!area.invalidSelection&&FAILED(result->result);
                    if(!area.cancelled&&!area.invalidSelection&&!area.failed)area.paths=result->paths;
                    finishAreaPicker(std::move(area));
                }else if(owner==PickerOwner::projection&&projectionAction&&projectionShown()&&projection->preview()->importRequestCurrent(projectionAction->generation)){
                    (void)projectionCall("file dialog",[&]{auto*view=projection->preview();if(result->canceled())view->receiveImportError(projectionAction->generation,{},hostTime(time));
                    else if(SUCCEEDED(result->result)){try{std::vector<tools::ProjectionImportFile>files;files.reserve(result->paths.size());for(const auto&path:result->paths)files.push_back({path,utf8(utf8Path(path).filename()),{}});projection->media()->beginImport(projectionAction->generation,files,{},hostTime(time));}catch(const std::exception&){view->receiveImportError(projectionAction->generation,std::string(core::translated(core::selectedFilesUnopened,watchAppearance.language)),hostTime(time));}}
                    else view->receiveImportError(projectionAction->generation,std::string(core::translated(core::selectedFilesUnopened,watchAppearance.language)),hostTime(time));});
                }else if(owner==PickerOwner::reader&&readerAction&&reader){
                    isolate(readerModuleOwner,"file dialog",[&]{if(!reader->importRequestCurrent(readerAction->generation))return;
                    if(result->canceled())reader->receiveImportError(readerAction->generation,{},hostTime(time));
                    else if(SUCCEEDED(result->result)&&result->paths.size()==1)importReaderReference(readerAction->generation,result->paths.front(),{},time);
                    else reader->receiveImportError(readerAction->generation,modules::readerTranslation(core::selectedFilesUnopened,watchAppearance.language),hostTime(time));});
                }else if(!result->canceled()&&owner==PickerOwner::notes&&notes&&!closing&&notes->selected()==core::Module::notes){
                    if(SUCCEEDED(result->result))notes->importMedia(result->paths,mediaInsertionPoint,hostTime(time));else notes->showMediaError(std::string(core::translated(core::selectedFilesUnopened,watchAppearance.language)),hostTime(time));
                }else if(owner==PickerOwner::archive&&action&&archive){
                    // NSOpenPanel's completion: the files (or nothing, the panel closed) reach the canvas.
                    isolate(archiveModuleOwner,"file dialog",[&]{
                    if(result->canceled())archive->importFailed(*action,std::nullopt,hostTime(time));
                    else if(SUCCEEDED(result->result)){try{std::vector<tools::ArchiveMediaImportFile>files;files.reserve(result->paths.size());for(const auto&path:result->paths)files.push_back({path,utf8(utf8Path(path).filename()),{}});(void)archive->importFiles(*action,files,hostTime(time));}catch(const std::exception&e){archive->importFailed(*action,std::string(e.what()),hostTime(time));}}
                    else archive->importFailed(*action,std::string(core::translated(core::selectedFilesUnopened,watchAppearance.language)),hostTime(time));});
                }
            }refresh(now());return 0;
        }
    }
    if(ready&&production()&&m.message==WM_POWERBROADCAST){
        if(m.wParam==PBT_APMSUSPEND){suspend(Suspension::system,now());return TRUE;}
        if(m.wParam==PBT_APMRESUMEAUTOMATIC||m.wParam==PBT_APMRESUMESUSPEND)resume(Suspension::system,now());
        if(m.wParam==PBT_POWERSETTINGCHANGE&&m.lParam){
            const auto*setting=reinterpret_cast<const POWERBROADCAST_SETTING*>(m.lParam);
            if(setting->PowerSetting==consoleDisplayState&&setting->DataLength>=sizeof(DWORD)){
                DWORD state{};std::memcpy(&state,setting->Data,sizeof(state));
                if(state==0)suspend(Suspension::display,now());else if(state==1)resume(Suspension::display,now()); // dimmed (2) keeps the HUD
            }
        }
    }
    if(ready&&production()&&m.message==WM_WTSSESSION_CHANGE){
        if(m.wParam==WTS_SESSION_LOCK||m.wParam==WTS_CONSOLE_DISCONNECT||m.wParam==WTS_REMOTE_DISCONNECT)suspend(Suspension::session,now());
        else if(m.wParam==WTS_SESSION_UNLOCK||m.wParam==WTS_CONSOLE_CONNECT||m.wParam==WTS_REMOTE_CONNECT)resume(Suspension::session,now());
        return 0;
    }
    // StorageController.volumesDidChange (NSWorkspace didMount / didUnmount):
    // a volume arrived or was removed; default handling continues.
    if(ready&&storage&&m.message==WM_DEVICECHANGE&&(m.wParam==DBT_DEVICEARRIVAL||m.wParam==DBT_DEVICEREMOVECOMPLETE)&&m.lParam&&reinterpret_cast<const DEV_BROADCAST_HDR*>(m.lParam)->dbch_devicetype==DBT_DEVTYP_VOLUME){
        bool changed{};isolate(storageModuleOwner,"volumes",[&]{changed=storage->volumesChanged(now());});if(changed)refresh(now());}
    if(ready&&(m.message==WM_TIMECHANGE||m.message==WM_SETTINGCHANGE||(m.message==WM_POWERBROADCAST&&(m.wParam==PBT_APMRESUMEAUTOMATIC||m.wParam==PBT_APMRESUMESUSPEND)))){systemChange(m.message,now());return 0;}
    // The Archive canvas's media request (openMediaMenu / relink / chooseFiles):
    // the native picker, or the Shelf item's file through its access lease.
    if(ready&&archive&&m.message==archiveMediaMessage&&m.wParam==serviceGeneration){
        isolate(archiveModuleOwner,"media request",[&]{if(auto request=std::exchange(pendingArchiveRequest,std::nullopt))try{using K=modules::ArchiveMediaRequest::Kind;const auto time=now();
            if(request->kind==K::shelf){need(shelf!=nullptr,"Shelf media reference is unavailable");auto lease=std::make_shared<ehud::data::ShelfFileAccess>(shelf->access(request->shelfItem));need(lease->open()&&!lease->metadata().isDirectory,"Shelf media reference is unavailable");
                const std::array files{tools::ArchiveMediaImportFile{lease->metadata().windowsPath,lease->metadata().name,lease}};(void)archive->importFiles(*request,files,hostTime(time));}
            else if(!requestMediaPicker())archive->importFailed(*request,std::string(core::translated(core::filePickerBusy,watchAppearance.language)),hostTime(time));
            else{pickerOwner=PickerOwner::archive;pendingArchivePicker=*request;host.capturePointer(false);}
        }catch(const std::exception&e){archive->importFailed(*request,std::string(e.what()),hostTime(now()));}});
        refresh(now());return 0;
    }
    if(ready&&notes&&m.message==tools::NotesPreview::mediaActionMessage){
        if(auto action=notes->takeMediaAction(m.wParam))try{using K=tools::NotesMediaAction::Kind;
            if(action->kind==K::chooseLocal){mediaInsertionPoint=action->workspacePoint;if(!requestMediaPicker(true))notes->showMediaError(std::string(core::translated(core::filePickerBusy,watchAppearance.language)),now());else{pickerOwner=PickerOwner::notes;host.capturePointer(false);}}
            else if(action->kind==K::chooseShelf){
                notes->presentShelfMedia(shelfChoices(),action->workspacePoint,now());
            }else if(shelf)notes->importMedia(shelf->access(action->itemID),action->workspacePoint,now());
        }catch(const std::exception&e){notes->showMediaError(e.what(),now());}
        refresh(now());return 0;
    }
    if(ready){
        if(auto*owner=registry.first(ModuleRegistry::Chain::message,[&](ModuleOwner&o,const ModuleRouting&){return o.message(m,now());},"message")){
            automationChanged();
            const auto routing=owner->routing();
            if(routing.messageRetriesPendingModule&&pendingModule)selectModule(*pendingModule,now());
            if(routing.messageRetriesPendingClose&&pendingClose)close(now());
            refresh(now());return 0;
        }
    }
    if(ready&&shelf&&m.message==tools::ShelfService::actionMessage){
        bool closeAfter{};std::unique_ptr<gpu::ShelfDragTransfer> drag;
        isolate(shelfModuleOwner,"action",[&]{if(auto action=shelf->takeAction())try{using K=tools::ShelfServiceAction::Kind;
            switch(action->kind){
            case K::choose:host.capturePointer(false);shelf->requestFiles();break;
            // HUDFileShelfInteraction.importPasteboard (virtual-file-only
            // clipboards explain themselves; others are ignored silently).
            case K::paste:shelf->paste(now());break;
            case K::reveal:pendingShelfReveal=shelf->access(action->itemID);closeAfter=true;break;
            // Open (FileShelfCanvas.open): the Shell's default verb now, outside
            // the canvas event; the HUD stays open, as on the Mac.
            case K::open:shelf->open(action->itemID,now());break;
            // Every reference is resolved first (all or nothing); the loop runs below, outside the Shelf's isolation.
            case K::drag:drag=shelf->prepareDrag(action->itemID);break;
            }
        }catch(const std::exception&e){shelf->setNativeDragActive(false);shelf->showError(e,now());}});
        // The OLE drag loop dispatches nested messages (frames, timers) with later times.
        if(drag)(void)shelfDragOut([&](DWORD&effect){return drag->run(&effect);},now());
        if(closeAfter)perform(lifecycle.close(),now());
        refresh(now());return 0;
    }
    return {};
}
} // namespace endfield::app

namespace endfield::app {
void Application::Impl::suspend(Suspension reason,double time){
    // Source: system sleep stops owned per-app routes (levels restored),
    // whatever else already suspended the HUD.
    if(reason==Suspension::system&&!(suspensions&static_cast<unsigned>(reason))&&audio)(void)audio->powerSuspend();
    const bool first=suspensions==0;suspensions|=static_cast<unsigned>(reason);
    lifecycle.setSuspended(true);if(!first)return;
    // AppDelegate.suspend: activity.shutdown(), appActivity.deactivate().
    if(activityProbe){activityPlan.stop();if(activityCatalog)activityCatalog->invalidate();}
    // AppDelegate.suspend: clipboard capture pauses (ClipboardWatcher.setSuspended).
    if(systemServices)systemServices->set_clipboard_suspended(true);
    const auto closed=lifecycle.forceClose();forceConceal(time);
    if(workMode)isolate(workModeModuleOwner,"suspend",[&]{workMode->setSuspended(true,hostTime(time));});
    broadcast(HostEvent::Kind::suspended,time,static_cast<std::uint32_t>(reason));
    // OverlayController.tearDownSystemPresentation: a Quit accepted before
    // the forced close still quits once the HUD is hidden (onQuitAfterSystemClose).
    perform(closed,time);
}
void Application::Impl::resume(Suspension reason,double time){
    // Ignore duplicate or unmatched wake notifications.
    if(!(suspensions&static_cast<unsigned>(reason)))return;
    suspensions&=~static_cast<unsigned>(reason);
    if(reason==Suspension::system&&audio)(void)audio->powerResume(); // re-reads the device list once
    if(suspensions)return;
    // The latest clipboard change made while suspended is captured once.
    if(systemServices)systemServices->set_clipboard_suspended(false);
    // A fresh Activity baseline after sleep/lock (no rate across the gap).
    time=hostTime(time);
    if(activityProbe){activityPlan.start(time);activityProbe->update(time);scheduleDeadline();}
    lifecycle.setSuspended(false);
    if(workMode)isolate(workModeModuleOwner,"resume",[&]{workMode->setSuspended(false,hostTime(time));});
    if(systemServices){systemServices->refresh_battery();if(systemServices->battery().available)receivePowerReading(gpu::batteryReadingFromSnapshot(systemServices->battery()),time);}recordBattery();updateTrayMenu();
    broadcast(HostEvent::Kind::resumed,time,static_cast<std::uint32_t>(reason));
}
} // namespace endfield::app
