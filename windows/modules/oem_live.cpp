#include "modules/oem_live.hpp"
#include "modules/hud_design_page.hpp"
#include "modules/oem_canvas_progress.hpp"
#include "modules/oem_data_source.hpp"

#include <array>
#include <cmath>
#include <numbers>

namespace endfield::modules {
namespace {
using Account=hypergryph::HypergryphAccountController;
OEMAgreedRole identity(const hypergryph::Role& role) {
    return {std::string(hypergryph::regionName(role.region)),role.roleID,role.serverID.value_or("")};
}
bool agreed(const OEMProgress& progress,const hypergryph::Role& role) {
    const auto& list=progress.agreedRoles;
    return std::find(list.begin(),list.end(),identity(role))!=list.end();
}
}

std::optional<OEMPlayer> projectPlayer(const hud_oem_source_t& source,const hypergryph::MapPosition& p,
                                       const std::optional<OEMPlayer>& previous,bool stopped) {
    using oem_detail::bytes;
    hud_oem_projection_t input{0,{},{bytes(p.mapID),p.mapID.size()},{bytes(p.levelID),p.levelID.size()},
                               {p.x,p.z},HUD_OEM_LOCATE_LIVE};
    hud_oem_position_t map{}, world{}, plane{};
    if(!std::isfinite(p.y) || hud_oem_project(&source,&input,1,&map)!=HUD_STATUS_OK ||
       map.region>=source.region_count) return {};
    input.space=HUD_OEM_LOCATE_GAME;
    if(hud_oem_project(&source,&input,1,&world)!=HUD_STATUS_OK || world.region!=map.region) return {};
    input={map.region,{},{},{},map.position,HUD_OEM_MAP_TO_PLANE};
    if(hud_oem_project(&source,&input,1,&plane)!=HUD_STATUS_OK) return {};
    const auto& region=source.regions[map.region];
    OEMPlayer out{oem_detail::text(region.id),oem_detail::text(region.floors[region.main_floor]),p.mapID,p.levelID,
                  plane.position,world.position.x,p.y,world.position.y,0,p.observedAt,p.online && !stopped};
    if(previous && previous->regionID==out.regionID) {
        out.heading=previous->heading;
        const auto dt=out.observedAt-previous->observedAt;
        const auto across=std::hypot(out.x-previous->x,out.z-previous->z);
        const auto elapsed=std::min(2.,dt);
        // OEMScenePlayer keeps the last bearing over a jump, gap or tiny step.
        const auto rise=std::abs(out.height-previous->height);
        out.glides=dt>=0 && dt<=4 && previous->levelID==out.levelID && (across>=.2 || rise>=.4) &&
                   across<=std::max(80.,45*elapsed) && rise<=std::max(120.,75*elapsed);
        if(out.glides && across>=1)
            out.heading=std::atan2(out.plane.x-previous->plane.x,previous->plane.y-out.plane.y)*180/std::numbers::pi;
    }
    return out;
}

Account* OEMLive::account() const {return hooks_.account ? hooks_.account() : nullptr;}
void OEMLive::bind(OEMLiveHooks hooks, OEMProgress& progress, std::function<void()> save) {
    hooks_=std::move(hooks);
    progress_=&progress;
    save_=std::move(save);
}
bool OEMLive::linked() const {
    const auto* owner=account();
    return owner && owner->record().linked;
}
bool OEMLive::available() const {
    const auto* owner=account();
    if(!owner || !progress_ || progress_->readOnly) return false;
    const auto role=owner->oemRole();
    return role && (progress_->agreedRoles.size()<OEMProgress::roleLimit || agreed(*progress_,*role));
}
bool OEMLive::sharing() const {
    const auto* owner=account();
    if(!owner || !progress_ || !progress_->sharesLiveLocation) return false;
    const auto role=owner->oemRole();
    return role && agreed(*progress_,*role);
}
bool OEMLive::takeFailure() {
    auto* owner=account();
    return owner && owner->takePolicyFailure();
}
bool OEMLive::pending() const {
    const auto* owner=account();
    return owner && owner->mapPolicyPending();
}
void OEMLive::sync() {
    auto* owner=account();
    if(!owner || !progress_) { last_.reset(); return; }
    const auto role=owner->oemRole();
    const auto consent=owner->takeMapConsent();
    if(consent && role && consent->id()==role->id() && available()) {
        if(!agreed(*progress_,*role)) progress_->agreedRoles.push_back(identity(*role));
        progress_->sharesLiveLocation=true;
        owner->mapSettingChanged();
        if(save_) save_();
    }
    const auto id=role && sharing() ? role->id() : std::string{};
    if(id!=roleID_ || !owner->mapPosition()) last_.reset();
    roleID_=id;
    owner->setMapSharing(id,visible_,following_);
}
void OEMLive::visibility(bool visible,bool following) {
    visible_=visible;
    following_=following;
    sync();
}
std::optional<OEMPlayer> OEMLive::player() {
    const auto* owner=account();
    const auto* source=hooks_.data ? hooks_.data->source() : nullptr;
    const auto reading=owner ? owner->mapPosition() : std::nullopt;
    if(!source || !reading || reading->roleID!=roleID_) return last_=std::nullopt;
    last_=projectPlayer(*source,*reading,last_,owner->livePositionStopped());
    return last_;
}
void OEMLive::setSharing(bool on,design::Canvas& canvas) {
    if(!progress_ || pending() || on==sharing()) return;
    auto* owner=account();
    const auto role=owner ? owner->oemRole() : std::nullopt;
    if(on && (!role || !available() || canvas.env().recordingMode)) return;
    if(on && !agreed(*progress_,*role)) {
        const auto language=canvas.env().language;
        design::ConfirmRequest request;
        request.id="oem.share";
        request.title=core::localized("Share live location","共享实时位置",language);
        request.icon=design::Icon::pin;
        const auto seconds=std::to_string(int(Account::positionInterval));
        const auto minutes=std::to_string(int(Account::followWindow/60));
        request.message=core::localized(
            "EndfieldHUD will accept SKPORT's map location policy for this game role and read your position every {0} seconds while OEM is open, and for {1} minutes after it closes while Follow is on. Your position is never saved. EndfieldHUD cannot withdraw the policy on your account; turn sharing off here at any time",
            "EndfieldHUD 将为此游戏角色接受森空岛 / SKPORT 的地图位置政策，并在 OEM 打开时每 {0} 秒读取一次你的位置；开启跟随时，OEM 关闭后还会继续读取 {1} 分钟。你的位置不会被保存。EndfieldHUD 无法撤回你账号上的该政策；你可随时在此关闭共享",
            language,std::array<std::string_view,2>{seconds,minutes});
        request.confirmTitle=core::localized("Share","共享",language);
        canvas.confirm(std::move(request),[this,expected=*role] {
            if(auto* current=account();current && visible_ && available()) current->agreeMapPolicy(expected);
        });
        return;
    }
    progress_->sharesLiveLocation=on;
    if(owner) owner->mapSettingChanged();
    sync();
    if(save_) save_();
}
} // namespace endfield::modules
