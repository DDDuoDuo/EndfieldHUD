#include "modules/operation_state.hpp"
#include "core/data/file_io.hpp"
#ifdef _WIN32
#include "native/profile_image.hpp"
#endif

namespace endfield::modules {
namespace {
using Json = ehud::data::Json;
using Bytes = const std::uint8_t*;
Bytes bytes(const std::string& data) { return reinterpret_cast<Bytes>(data.data()); }

std::string asset(const std::filesystem::path& path) {
    auto contents = ehud::data::detail::readFile(path, 8 * 1024 * 1024);
    if (!contents || contents->empty()) throw std::runtime_error("Missing Terra resource");
    return std::move(*contents);
}

struct OwnedBytes {
    hud_buffer_t buffer{};
    ~OwnedBytes() { hud_buffer_free(&buffer); }
};

Json dateRecord(CalendarDay date) {
    if (!date.valid()) throw std::invalid_argument("Invalid civil date");
    return Json::Object{{"year", date.year}, {"month", date.month}, {"day", date.day}};
}
} // namespace

TerraResources::TerraResources(const std::filesystem::path& root) {
    const auto terra = asset(root / "Terra.bin");
    const auto fog = asset(root / "TerraFog.bin");
    const auto emblems = asset(root / "TerraEmblems.bin");
    codes = asset(root / "OperationCodes.bin");
#ifdef _WIN32
    const auto encoded = asset(root / "TerraRelief.jpg");
    relief = native::decodeProfileImageBytes({bytes(encoded), encoded.size()}, ProfileImageKind::background).image;
#endif
    if (hud_terra_surface_decode(bytes(terra), terra.size(), bytes(fog), fog.size(),
                                 bytes(emblems), emblems.size(), bytes(codes), codes.size(), &surface) != HUD_STATUS_OK)
        throw std::runtime_error("Invalid Terra data");
    if (hud_terra_view_new(bytes(terra), terra.size(), bytes(fog), fog.size(), &view) != HUD_STATUS_OK) {
        hud_terra_surface_free(&surface);
        throw std::runtime_error("Invalid Terra camera data");
    }
}
TerraResources::~TerraResources() {
    hud_terra_view_free(&view);
    hud_terra_surface_free(&surface);
}

std::string OperationState::sectorID(std::size_t index) const {
    const auto id = sector(index).id;
    return {reinterpret_cast<const char*>(id.data), id.len};
}

std::optional<std::size_t> OperationState::sectorIndex(std::string_view id) const {
    for (std::size_t i = 0; i < map().sectors_len; ++i) if (sectorID(i) == id) return i;
    return std::nullopt;
}

CalendarDay OperationState::today() const {
    return zone_().day(ehud::data::foundationNow());
}

OperationState::OperationState(const OperationOptions& options, std::shared_ptr<const TerraResources> resources)
    : resources_(std::move(resources)), zone_(options.zone ? options.zone : calendarUTC) {
    if (!resources_ && options.preparedTerra.valid()) resources_ = options.preparedTerra.get();
    if (!resources_) resources_ = std::make_shared<TerraResources>(options.resources);
    if (!options.dataRoot.empty()) {
        ehud::data::detail::validateRoot(options.dataRoot);
        path_ = options.dataRoot / "WorldMap" / "operations.json";
        onDisk_ = ehud::data::detail::readFile(path_, maximumBytes);
        if (onDisk_ && onDisk_->empty()) throw std::runtime_error("Empty Operation archive");
        current_ = onDisk_.value_or("");
    }
    if (!update(Json::Object{{"verb", "load"}}, true))
        throw std::runtime_error("Invalid Operation archive");
}

bool OperationState::refreshDate() {
    return today() != date_ && update(Json::Object{{"verb", "load"}}, true);
}

bool OperationState::apply(Json::Object command) {
    if (failed_) return false;
    try { return update(std::move(command), false); }
    catch (const std::exception&) { failed_ = true; return false; }
}

bool OperationState::update(Json command, bool loading) {
    const auto zone = zone_();
    const auto now = ehud::data::foundationNow();
    const auto date = zone.day(now);
    command["today"] = dateRecord(date);
    command["now"] = now;
    // Convert each previously cleared record in the current local time zone,
    // including when reopening a Mac archive after a change of time zone.
    if (!current_.empty()) {
        const auto prior = Json::parse(current_, maximumBytes);
        Json::Object days;
        for (const auto& a : prior["assignments"].array()) {
            for (const auto& op : a["operations"].array()) {
                if (op["clearedAt"].isNull()) continue;
                const auto id = ehud::data::canonicalUUID(op["id"].string());
                if (!id) return false;
                days[*id] = dateRecord(zone.day(op["clearedAt"].number()));
            }
        }
        command["days"] = std::move(days);
    }
    const auto encoded = command.encode(maximumBytes);
    OwnedBytes result;
    const auto& codes = resources_->codes;
    if (hud_operation_apply(view(), bytes(current_), current_.size(), bytes(encoded), encoded.size(),
                            bytes(codes), codes.size(), &result.buffer) != HUD_STATUS_OK) return false;

    auto next = Json::parse({reinterpret_cast<const char*>(result.buffer.data), result.buffer.len});
    auto archive = next["archive"].encode(maximumBytes);
    const auto& progress = next["archive"]["progress"];
    std::uint32_t mask{};
    for (const auto& item : progress["unlocked"].array())
        if (const auto index = sectorIndex(item.string())) mask |= std::uint32_t{1} << *index;
    std::vector<std::uint32_t> revealed;
    for (const auto& value : progress["revealed"].array())
        revealed.push_back(static_cast<std::uint32_t>(value.integer()));
    std::vector<hud_operation_sector_t> sectors(map().sectors_len);
    if (hud_operation_progress(view(), mask, static_cast<std::uint16_t>(progress["surveyPoints"].integer()),
                               revealed.data(), revealed.size(), sectors.data(), sectors.size()) != HUD_STATUS_OK)
        return false;
    // Keep the original bytes for the compare-and-replace. Loading (including
    // the placement of missing pins) must never replace an imported archive.
    if (!loading && !path_.empty() && current_ != archive) {
        ehud::data::detail::replaceFile(path_, onDisk_, archive, maximumBytes);
        onDisk_ = archive;
    }
    current_ = std::move(archive);
    document_ = std::move(next);
    progress_ = std::move(sectors);
    date_ = date;
    mask_ = mask;
    return true;
}
} // namespace endfield::modules
