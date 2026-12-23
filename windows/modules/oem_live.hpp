#pragma once
#include "modules/hypergryph_account_controller.hpp"
#include "modules/oem_data.hpp"

namespace endfield::modules {
namespace design { class Canvas; }
class OEMProgress;

struct OEMPlayer {
    std::string regionID, floorID, mapID, levelID;
    hud_point_t plane{};
    double x{}, height{}, z{}, heading{}, observedAt{};
    bool online{}, glides{};
};
std::optional<OEMPlayer> projectPlayer(const hud_oem_source_t&, const hypergryph::MapPosition&,
                                       const std::optional<OEMPlayer>& previous, bool stopped);

struct OEMLiveHooks {
    std::function<hypergryph::HypergryphAccountController*()> account;
    OEMData* data{};
    std::function<bool()> lowPower;
};
class OEMLive {
public:
    void bind(OEMLiveHooks, OEMProgress&, std::function<void()> save);
    void sync();
    bool sharing() const;
    bool available() const;
    bool linked() const;
    bool pending() const;
    bool takeFailure();
    std::optional<OEMPlayer> player();
    void visibility(bool visible, bool following);
    void setSharing(bool on, design::Canvas&);
private:
    hypergryph::HypergryphAccountController* account() const;
    OEMLiveHooks hooks_;
    OEMProgress* progress_{};
    std::function<void()> save_;
    std::optional<OEMPlayer> last_;
    std::string roleID_;
    bool visible_{}, following_{};
};
} // namespace endfield::modules
