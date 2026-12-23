#pragma once

#include "core/data/file_io.hpp"

#include <algorithm>
#include <set>
#include <utility>

namespace endfield::modules {

struct OEMAgreedRole {
    std::string region, roleID, serverID;
    bool operator==(const OEMAgreedRole&) const = default;
};

// Mirrors OEMProgressState's version-1 keys. A newer or unreadable archive
// stays read-only. Keep other fields (including 3D choices) on round trips.
class OEMProgress {
    using Tags = std::set<std::string>;
    using Json = ehud::data::Json;
    static constexpr std::size_t fileLimit = 2 * 1024 * 1024;
    static constexpr std::size_t filterLimit = 1024, regionLimit = 32;
    std::filesystem::path path_;
    std::optional<std::string> persisted_;
    Json archive_{Json::Object{}};

    static bool tag(std::string_view name) {
        return !name.empty() && name.size() <= 64 && std::all_of(name.begin(), name.end(),
            [](unsigned char c) { return c > 0x20 && c < 0x7f; });
    }
    static Json array(const Tags& tags) {
        Json::Array out;
        out.reserve(tags.size());
        for (const auto& id : tags) out.emplace_back(id);
        return out;
    }
    void load() {
        persisted_ = ehud::data::detail::readFile(path_, fileLimit);
        if (!persisted_) return;
        archive_ = Json::parse(*persisted_, fileLimit);
        const auto& obj = std::as_const(archive_);
        if (!obj.isObject() || obj["version"].integer() != 1) { readOnly = true; return; }
        if (!obj["collected"].isNull()) {
            for (const auto& id : obj["collected"].array()) {
                if (!id.isString() || !tag(id.string())) { readOnly = true; return; }
                collected.insert(id.string());
            }
            if (collected.size() > pointLimit) { readOnly = true; return; }
        }
        if (obj["goals"].isArray())
            for (const auto& id : obj["goals"].array()) {
                if (goals.size() + collected.size() >= pointLimit) break;
                if (id.isString() && tag(id.string()) && !collected.contains(id.string())) goals.insert(id.string());
            }
        const auto tags = [&](const char* key, Tags& out, std::size_t limit) {
            const auto& values = obj[key];
            if (!values.isArray() || values.array().size() > limit) return;
            for (const auto& id : values.array()) {
                if (!id.isString() || !tag(id.string())) { out.clear(); return; }
                out.insert(id.string());
            }
        };
        tags("hiddenTypes", hiddenTypes, filterLimit);
        tags("openSections", openSections, filterLimit);
        tags("hiddenLinks", hiddenLinks, filterLimit);
        tags("overviews", overviews, regionLimit);
        const auto flag = [&](const char* key, bool& value) { if (obj[key].isBool()) value = obj[key].boolean(); };
        flag("hidesLandmarks", hidesLandmarks);
        const auto& roles = obj["agreedRoles"];
        if (roles.isArray() && roles.array().size() <= roleLimit) {
            for (const auto& item : roles.array()) {
                if (!item["region"].isString() || !item["roleID"].isString() || !item["serverID"].isString()) continue;
                OEMAgreedRole role{item["region"].string(),item["roleID"].string(),item["serverID"].string()};
                if (tag(role.region) && tag(role.roleID) && tag(role.serverID) &&
                    std::find(agreedRoles.begin(),agreedRoles.end(),role) == agreedRoles.end())
                    agreedRoles.push_back(std::move(role));
            }
            if (!agreedRoles.empty()) flag("sharesLiveLocation", sharesLiveLocation);
        }
        flag("stacks", stacks);
        flag("showsNames", names);
        flag("showsBorders", borders);
        flag("hidesCollected", hidesCollected);
        if (obj["lighting"].isString()) {
            const auto s = obj["lighting"].string();
            if (s == "day" || s == "night") lighting = s;
        }
        if (obj["mapViews"].isObject())
            for (const auto& [id, view] : obj["mapViews"].object()) {
                if (views.size() >= regionLimit) break;
                if (tag(id) && view.isString()) views.emplace(id, view.string());
            }
    }
public:
    static constexpr std::size_t pointLimit = 100000;
    static constexpr std::size_t roleLimit = 32;
    Tags collected, goals, hiddenTypes, hiddenLinks, overviews, openSections;
    bool hidesLandmarks{}, sharesLiveLocation{};
    std::vector<OEMAgreedRole> agreedRoles;
    std::map<std::string,std::string> views;
    std::string lighting{"theme"};
    bool stacks{true}, names{true}, borders{}, hidesCollected{}, readOnly{};
    explicit OEMProgress(std::filesystem::path path) : path_(std::move(path)) {
        if (path_.empty()) return;
        try { load(); }
        catch (const std::exception&) { readOnly = true; }
    }
    bool save() {
        if (path_.empty()) return true;
        if (readOnly || hiddenTypes.size() > filterLimit || openSections.size() > filterLimit || views.size() > regionLimit ||
            agreedRoles.size() > roleLimit || hiddenLinks.size() > filterLimit || overviews.size() > regionLimit ||
            collected.size() + goals.size() > pointLimit) return false;
        try {
            archive_["version"] = 1;
            archive_["collected"] = array(collected);
            archive_["goals"] = array(goals);
            archive_["hiddenTypes"] = array(hiddenTypes);
            archive_["openSections"] = array(openSections);
            archive_["stacks"] = stacks;
            archive_["showsNames"] = names;
            archive_["showsBorders"] = borders;
            archive_["hidesCollected"] = hidesCollected;
            archive_["hiddenLinks"] = array(hiddenLinks);
            archive_["overviews"] = array(overviews);
            archive_["hidesLandmarks"] = hidesLandmarks;
            archive_["sharesLiveLocation"] = sharesLiveLocation;
            Json::Array roles;
            for (const auto& role : agreedRoles)
                roles.emplace_back(Json::Object{{"region", role.region},{"roleID", role.roleID},{"serverID", role.serverID}});
            archive_["agreedRoles"] = std::move(roles);
            archive_["lighting"] = lighting;
            Json::Object modes;
            for (const auto& [region, view] : views) modes.emplace(region, view);
            archive_["mapViews"] = std::move(modes);
            auto next = archive_.encode(fileLimit);
            if (next != persisted_) {
                ehud::data::detail::replaceFile(path_, persisted_, next, fileLimit);
                persisted_ = std::move(next);
            }
            return true;
        } catch (const std::exception&) { readOnly = true; return false; }
    }
};
} // namespace endfield::modules
