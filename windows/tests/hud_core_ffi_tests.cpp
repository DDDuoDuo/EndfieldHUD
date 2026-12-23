#include "hud_core.h"
#include "hud_oem.h"
#include "hud_operation.h"
#include "hud_terra_camera.h"

#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

namespace {

void check(bool condition, const char *message) {
    if (!condition) {
        throw std::runtime_error(message);
    }
}

template <typename T>
std::array<uint8_t, sizeof(T)> snapshotBytes(const T &value) {
    std::array<uint8_t, sizeof(T)> bytes{};
    std::memcpy(bytes.data(), &value, sizeof(T));
    return bytes;
}

template <typename T>
void checkAllZero(const T &value, const char *message) {
    const auto bytes = snapshotBytes(value);
    for (uint8_t b : bytes) {
        if (b != 0) {
            throw std::runtime_error(message);
        }
    }
}

template <typename T>
void checkAbiLayout(uint32_t which, const char *name) {
    size_t rust_size = 0;
    size_t rust_align = 0;
    const hud_status_t status = hud_abi_layout(which, &rust_size, &rust_align);
    if (status != HUD_STATUS_OK) {
        throw std::runtime_error(std::string("hud_abi_layout failed for ") + name);
    }
    if (rust_size != sizeof(T) || rust_align != alignof(T)) {
        throw std::runtime_error(
            std::string("ABI layout mismatch for ") + name + ": Rust=(" +
            std::to_string(rust_size) + ", " + std::to_string(rust_align) + "), C++=(" +
            std::to_string(sizeof(T)) + ", " + std::to_string(alignof(T)) + ")");
    }
}

std::vector<uint8_t> readFile(const std::filesystem::path &path) {
    std::ifstream in(path, std::ios::binary | std::ios::ate);
    if (!in) {
        throw std::runtime_error("failed to open resource file: " + path.string());
    }
    const auto size = in.tellg();
    if (size < 0) {
        throw std::runtime_error("failed to measure resource file: " + path.string());
    }
    std::vector<uint8_t> bytes(static_cast<size_t>(size));
    in.seekg(0, std::ios::beg);
    if (!bytes.empty() && !in.read(reinterpret_cast<char *>(bytes.data()), size)) {
        throw std::runtime_error("failed to read resource file: " + path.string());
    }
    return bytes;
}

std::string_view asView(hud_str_t str) {
    if (str.data == nullptr || str.len == 0) {
        return {};
    }
    return {reinterpret_cast<const char *>(str.data), str.len};
}

void checkCamera(const hud_terra_view_t *view, const hud_terra_sector_t &sector) {
    const auto close = [](hud_point_t p, hud_point_t q) {
        return std::hypot(p.x - q.x, p.y - q.y) < 1e-8;
    };
    hud_terra_camera_t overview{{600, 800}, 0.62, 0};
    const hud_point_t world[]{sector.home, overview.center};
    hud_terra_projection_t screen[2]{};
    check(hud_terra_project(overview, world, 2, screen) == HUD_STATUS_OK &&
          screen[0].depth_scale > 0 && screen[1].depth_scale > 0,
          "Terra projection must return both visible anchors");
    const auto at = screen[0].point;
    const hud_point_t anchors[]{at, {at.x, at.y + 5}};
    hud_point_t unprojected[2]{};
    check(hud_terra_unproject(overview, anchors, 2, unprojected) == HUD_STATUS_OK &&
          close(unprojected[0], sector.home), "Terra projection must round-trip the sector home");
    size_t picked = SIZE_MAX;
    check(hud_terra_pick_sector(view, overview, at, nullptr, 0, &picked) == HUD_STATUS_OK && picked == 0,
          "Terra ground pick must resolve the sector");
    const hud_terra_label_t label{1, unprojected[1], {120, 50}};
    check(hud_terra_pick_sector(view, overview, at, &label, 1, &picked) == HUD_STATUS_OK && picked == 1,
          "A drawn sector label must take priority over the ground");
    const hud_terra_pin_t pin{sector.home, 10, {}};
    const hud_terra_tag_t tag{sector.home, {-6, -6, 12, 12}};
    const hud_terra_tag_t tags[]{tag, tag};
    check(hud_terra_pick_pin(overview, at, &pin, 1, &picked) == HUD_STATUS_OK && picked == 0 &&
          hud_terra_pick_tag(overview, at, tags, 2, &picked) == HUD_STATUS_OK && picked == 1,
          "Pin and tag picks must respect projected positions and draw order");

    hud_terra_camera_t frame{}, camera{}, zoomed{}, panned{}, dragged{};
    check(hud_terra_framing(view, SIZE_MAX, &frame) == HUD_STATUS_INVALID_ARGUMENT,
          "Invalid Terra sector must be rejected");
    check(hud_terra_framing(view, 0, &frame) == HUD_STATUS_OK &&
          hud_terra_constrain(view, frame, nullptr, nullptr, &camera) == HUD_STATUS_OK &&
          frame.zoom == camera.zoom && !camera.is_flat, "Sector landing must retain its zoom");
    hud_terra_gestures_t gestures{};
    check(hud_terra_gesture_factors(2, 0, &gestures) == HUD_STATUS_OK &&
          gestures.wheel_factor > 1 && gestures.pinch_factor == 0, "Wheel gesture must zoom in");
    const auto center = screen[1].point;
    overview.zoom = 2;
    check(hud_terra_zoom(view, overview, nullptr, center, gestures.wheel_factor, &zoomed) == HUD_STATUS_OK &&
          zoomed.zoom > overview.zoom, "Terra wheel zoom did not increase");
    check(hud_terra_pan(view, zoomed, nullptr, {gestures.key_pan_step, 0}, &panned) == HUD_STATUS_OK &&
          !close(zoomed.center, panned.center), "Terra keyboard pan did not move the camera");
    hud_terra_drag_t drag{center, overview.center, overview, 0};
    check(hud_terra_drag_step(view, overview, nullptr, {center.x + gestures.drag_threshold + 10, center.y},
                              &drag, &dragged) == HUD_STATUS_OK && drag.moved,
          "Terra drag must retain the moved state");

    hud_terra_country_limit_t limit{};
    check(hud_terra_country_framing(view, 0, &sector.home, 1, &camera, &limit) == HUD_STATUS_OK &&
          camera.is_flat && camera.zoom == limit.maximum_zoom, "Country framing must use the flat camera");
    check(hud_terra_assignment_framing(view, 0, &sector.home, 1, &frame) == HUD_STATUS_OK &&
          frame.is_flat && frame.zoom > 0, "Assignment framing must fit a single marker");
    hud_point_t enlarged{}, reduced{};
    check(hud_terra_country_points(view, 0, &sector.home, 1, 0, &enlarged) == HUD_STATUS_OK &&
          hud_terra_country_points(view, 0, &enlarged, 1, 1, &reduced) == HUD_STATUS_OK &&
          close(reduced, sector.home), "A drawn position must reduce to its stored location");
    hud_rect_t emblem{};
    hud_point_t coordinate{};
    const hud_rect_t plate{-1000, -1000, 2000, 2000};
    check(hud_terra_emblem_spot(view, 0, &emblem) == HUD_STATUS_OK &&
          hud_terra_coordinate_spot(view, 0, camera.zoom, plate, &coordinate) == HUD_STATUS_OK &&
          std::abs(coordinate.y + plate.y / camera.zoom - (emblem.y + emblem.height)) < 1e-8,
          "Coordinate plate must clear its sector emblem");
    uint8_t inside = 0;
    hud_point_t offset{};
    check(hud_terra_clearing_contains(view, 0, sector.home, &inside) == HUD_STATUS_OK && inside &&
          hud_terra_clearing_clamp(view, 0, sector.home, {0.5, 0}, &offset) == HUD_STATUS_OK &&
          close(offset, {0.5, 0}), "A small move inside the clearing must be preserved");
}

void checkOperations(const hud_terra_view_t *view, const hud_terra_map_t &map) {
    hud_operation_assignment_t assignment{};
    assignment.deadline = 4;
    assignment.today = 5;
    // Branch first in the input. The parent is already placed and cleared on time.
    hud_operation_entry_t entries[2]{};
    auto &parent = entries[1];
    parent.id[0] = 1;
    parent.has_position = parent.has_cleared_day = parent.marked_cleared = 1;
    parent.position = {0.5, 0.25};
    parent.cleared_day = 4;
    auto &branch = entries[0];
    branch.id[0] = 2;
    branch.seq = 1;
    branch.under[0] = branch.has_parent = 1;
    branch.checklist_len = 3;
    branch.completed_bits = 3;
    hud_operation_summary_t summary{};
    hud_operation_row_t rows[2]{};
    check(hud_operation_evaluate(view, assignment, entries, 2, &summary, rows) == HUD_STATUS_OK &&
          summary.status == HUD_OPERATION_OVERDUE && summary.progress == 0.75,
          "The overdue operation should have three of its four items cleared");
    check(rows[0].id[0] == 1 && rows[0].predecessor == SIZE_MAX &&
          rows[0].position.x == parent.position.x && rows[0].position.y == parent.position.y &&
          rows[0].status == HUD_OPERATION_CLEARED && rows[0].stars[3] &&
          rows[1].id[0] == 2 && rows[1].predecessor == 0 && rows[1].branch == 1 &&
          rows[1].has_position && !branch.has_position, "Operation ordering, placement or input ownership changed");
    branch.checklist_len = 4;
    check(hud_operation_evaluate(nullptr, assignment, entries, 2, &summary, rows) == HUD_STATUS_INVALID_ARGUMENT &&
          summary.progress == 0.75, "Reject an oversized checklist without replacing the result");

    const auto &sector = map.sectors[0];
    check(sector.cells_len && sector.cells_offset < map.sector_cells_len &&
          map.sector_cells[sector.cells_offset] < map.cells_len, "Missing first sector cell");
    const auto id = map.cells[map.sector_cells[sector.cells_offset]].id;
    const uint32_t revealed[]{id, id};
    std::vector<hud_operation_sector_t> sectors(map.sectors_len);
    check(hud_operation_progress(view, 1, 100, revealed, 2, sectors.data(), sectors.size() - 1) ==
              HUD_STATUS_INVALID_ARGUMENT, "Operation progress must reject a short sector buffer");
    check(hud_operation_progress(view, 1, 100, revealed, 2, sectors.data(), sectors.size()) == HUD_STATUS_OK &&
          sectors[0].held && !sectors[0].can_unlock && sectors[0].surveyed == 1.0 / sector.cells_len,
          "Repeated survey cell IDs must contribute only once");
}

void checkOem() {
    const uint8_t manifest[] = R"({"schemaVersion":1,"releaseId":"r-1","types":{"path":"type.json",
        "sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","bytes":5},
        "regions":[{"id":"Dijiang","dimensions":[10,20],"boundsOffset":{"x":0,"z":0},"tileSize":200,
         "minZoom":0,"maxZoom":6,"maxNativeZoom":2,"floors":[{"id":"M","tileTemplate":"{z}/{x}/{y}.webp"}],
         "points":[],"coverage":{"0":{"M":{"0":[0,2]}}}}]})";
    const uint8_t satellite[] = R"({"Dijiang":{"version":"r1","coverage":{"0":{"M":{"0":[0,1]}}}}})";
    hud_oem_source_t source{};
    check(hud_oem_source_decode(manifest, sizeof(manifest) - 1, &source) == HUD_STATUS_OK &&
          source.region_count == 1 && asView(source.regions[0].id) == "Dijiang" &&
          source.regions[0].floor_count == 1 && asView(source.regions[0].floors[0]) == "M",
          "OEM release, region or floor did not survive decoding");
    check(hud_oem_satellite_replace(&source, satellite, sizeof(satellite) - 1) == HUD_STATUS_OK &&
          source.regions[0].satellite, "OEM satellite registration failed");
    hud_oem_projection_t input{};
    input.space = HUD_OEM_MAP_TO_PLANE;
    input.position = {1, 2};
    hud_oem_position_t result{};
    check(hud_oem_project(&source, &input, 1, &result) == HUD_STATUS_OK &&
          result.position.x == 4 && result.position.y == -8, "OEM native scale or Z axis is wrong");
    hud_oem_tiles_t tiles{};
    check(hud_oem_tiles(&source, 0, 0, HUD_OEM_THEME, 1, 0, {0, 0, 400, 400}, &tiles) == HUD_STATUS_OK,
          "OEM viewport planning failed");
    hud_oem_source_free(&source);
    checkAllZero(source, "OEM source must be cleared on release");
    check(tiles.len == 1 && tiles.view == HUD_OEM_DARK &&
          asView(tiles.tiles[0].url).find("/Dijiang/night/0/0_0.webp?v=r1") != std::string_view::npos,
          "The night tile URL must outlive the manifest");
    hud_oem_tiles_free(&tiles);
    hud_oem_tiles_free(&tiles);

    const uint8_t points[] = R"([[1,0,1,null,0,"tp"],[2,0,3,null,1,"tp"]])";
    const hud_oem_point_file_t file{{}, points, sizeof(points) - 1};
    hud_oem_points_t decoded{};
    check(hud_oem_points_decode(&file, 1, &decoded) == HUD_STATUS_OK && decoded.len == 2 &&
          decoded.points[1].tier == 1, "OEM point tuples must preserve their floor tiers");
    const hud_oem_marker_t markers[]{{decoded.points[0].position, 1, HUD_OEM_SHOWN},
                                     {decoded.points[1].position, 1, HUD_OEM_SHOWN}};
    hud_oem_points_free(&decoded);
    hud_oem_clusters_t grouped{};
    check(hud_oem_group(markers, 2, 0, 0, 1, 0, &grouped) == HUD_STATUS_OK &&
          grouped.len == 1 && grouped.member_count == 2 && grouped.groups[0].position.x == 2 &&
          grouped.members[0] == 0 && grouped.members[1] == 1,
          "OEM clustering must keep same-type markers across floors, in input order");
    hud_oem_clusters_free(&grouped);
    checkAllZero(grouped, "OEM groups must be cleared on release");
}

} // namespace

int main(int argc, char **argv) try {
    // Verify Rust #[repr(C)] layout matches C++ sizeof/alignof for every struct in hud_core.h.
    size_t dummy_size = 0;
    size_t dummy_align = 0;
    check(hud_abi_layout(HUD_ABI_STRUCT_BUFFER, nullptr, &dummy_align) == HUD_STATUS_INVALID_ARGUMENT,
          "hud_abi_layout(size=nullptr) must return HUD_STATUS_INVALID_ARGUMENT");
    check(hud_abi_layout(HUD_ABI_STRUCT_BUFFER, &dummy_size, nullptr) == HUD_STATUS_INVALID_ARGUMENT,
          "hud_abi_layout(align=nullptr) must return HUD_STATUS_INVALID_ARGUMENT");
    check(hud_abi_layout(HUD_ABI_STRUCT_COUNT, &dummy_size, &dummy_align) == HUD_STATUS_INVALID_ARGUMENT,
          "hud_abi_layout(HUD_ABI_STRUCT_COUNT) must return HUD_STATUS_INVALID_ARGUMENT");

    checkAbiLayout<hud_buffer_t>(HUD_ABI_STRUCT_BUFFER, "hud_buffer_t");
    checkAbiLayout<hud_point_t>(HUD_ABI_STRUCT_POINT, "hud_point_t");
    checkAbiLayout<hud_size_t>(HUD_ABI_STRUCT_SIZE, "hud_size_t");
    checkAbiLayout<hud_rect_t>(HUD_ABI_STRUCT_RECT, "hud_rect_t");
    checkAbiLayout<hud_colour_t>(HUD_ABI_STRUCT_COLOUR, "hud_colour_t");
    checkAbiLayout<hud_str_t>(HUD_ABI_STRUCT_STR, "hud_str_t");
    checkAbiLayout<hud_terra_oval_t>(HUD_ABI_STRUCT_TERRA_OVAL, "hud_terra_oval_t");
    checkAbiLayout<hud_terra_sector_t>(HUD_ABI_STRUCT_TERRA_SECTOR, "hud_terra_sector_t");
    checkAbiLayout<hud_terra_city_t>(HUD_ABI_STRUCT_TERRA_CITY, "hud_terra_city_t");
    checkAbiLayout<hud_terra_place_t>(HUD_ABI_STRUCT_TERRA_PLACE, "hud_terra_place_t");
    checkAbiLayout<hud_terra_cell_t>(HUD_ABI_STRUCT_TERRA_CELL, "hud_terra_cell_t");
    checkAbiLayout<hud_terra_map_t>(HUD_ABI_STRUCT_TERRA_MAP, "hud_terra_map_t");
    checkAbiLayout<hud_terra_fog_t>(HUD_ABI_STRUCT_TERRA_FOG, "hud_terra_fog_t");
    checkAbiLayout<hud_terra_emblem_t>(HUD_ABI_STRUCT_TERRA_EMBLEM, "hud_terra_emblem_t");
    checkAbiLayout<hud_terra_emblems_t>(HUD_ABI_STRUCT_TERRA_EMBLEMS, "hud_terra_emblems_t");
    checkAbiLayout<hud_operation_codes_t>(HUD_ABI_STRUCT_OPERATION_CODES, "hud_operation_codes_t");
    checkAbiLayout<hud_terra_sector_edge_t>(HUD_ABI_STRUCT_TERRA_SECTOR_EDGE, "hud_terra_sector_edge_t");
    checkAbiLayout<hud_terra_sector_geometry_t>(HUD_ABI_STRUCT_TERRA_SECTOR_GEOMETRY,
                                                "hud_terra_sector_geometry_t");
    checkAbiLayout<hud_terra_hover_grid_t>(HUD_ABI_STRUCT_TERRA_HOVER_GRID, "hud_terra_hover_grid_t");
    checkAbiLayout<hud_terra_edge_t>(HUD_ABI_STRUCT_TERRA_EDGE, "hud_terra_edge_t");
    checkAbiLayout<hud_terra_surface_t>(HUD_ABI_STRUCT_TERRA_SURFACE, "hud_terra_surface_t");

    checkAbiLayout<hud_terra_camera_t>(HUD_ABI_STRUCT_TERRA_CAMERA, "hud_terra_camera_t");
    checkAbiLayout<hud_terra_country_limit_t>(HUD_ABI_STRUCT_TERRA_COUNTRY_LIMIT, "hud_terra_country_limit_t");
    checkAbiLayout<hud_terra_drag_t>(HUD_ABI_STRUCT_TERRA_DRAG, "hud_terra_drag_t");
    checkAbiLayout<hud_terra_projection_t>(HUD_ABI_STRUCT_TERRA_PROJECTION, "hud_terra_projection_t");
    checkAbiLayout<hud_terra_label_t>(HUD_ABI_STRUCT_TERRA_LABEL, "hud_terra_label_t");
    checkAbiLayout<hud_terra_pin_t>(HUD_ABI_STRUCT_TERRA_PIN, "hud_terra_pin_t");
    checkAbiLayout<hud_terra_tag_t>(HUD_ABI_STRUCT_TERRA_TAG, "hud_terra_tag_t");
    checkAbiLayout<hud_terra_gestures_t>(HUD_ABI_STRUCT_TERRA_GESTURES, "hud_terra_gestures_t");
    checkAbiLayout<hud_operation_assignment_t>(HUD_ABI_STRUCT_OPERATION_ASSIGNMENT, "hud_operation_assignment_t");
    checkAbiLayout<hud_operation_entry_t>(HUD_ABI_STRUCT_OPERATION_ENTRY, "hud_operation_entry_t");
    checkAbiLayout<hud_operation_row_t>(HUD_ABI_STRUCT_OPERATION_ROW, "hud_operation_row_t");
    checkAbiLayout<hud_operation_summary_t>(HUD_ABI_STRUCT_OPERATION_SUMMARY, "hud_operation_summary_t");
    checkAbiLayout<hud_operation_sector_t>(HUD_ABI_STRUCT_OPERATION_SECTOR, "hud_operation_sector_t");
    checkAbiLayout<hud_oem_asset_t>(HUD_ABI_STRUCT_OEM_ASSET, "hud_oem_asset_t");
    checkAbiLayout<hud_oem_region_t>(HUD_ABI_STRUCT_OEM_REGION, "hud_oem_region_t");
    checkAbiLayout<hud_oem_source_t>(HUD_ABI_STRUCT_OEM_SOURCE, "hud_oem_source_t");
    checkAbiLayout<hud_oem_projection_t>(HUD_ABI_STRUCT_OEM_PROJECTION, "hud_oem_projection_t");
    checkAbiLayout<hud_oem_position_t>(HUD_ABI_STRUCT_OEM_POSITION, "hud_oem_position_t");
    checkAbiLayout<hud_oem_tile_t>(HUD_ABI_STRUCT_OEM_TILE, "hud_oem_tile_t");
    checkAbiLayout<hud_oem_tiles_t>(HUD_ABI_STRUCT_OEM_TILES, "hud_oem_tiles_t");
    checkAbiLayout<hud_oem_point_file_t>(HUD_ABI_STRUCT_OEM_POINT_FILE, "hud_oem_point_file_t");
    checkAbiLayout<hud_oem_point_t>(HUD_ABI_STRUCT_OEM_POINT, "hud_oem_point_t");
    checkAbiLayout<hud_oem_points_t>(HUD_ABI_STRUCT_OEM_POINTS, "hud_oem_points_t");
    checkAbiLayout<hud_oem_marker_t>(HUD_ABI_STRUCT_OEM_MARKER, "hud_oem_marker_t");
    checkAbiLayout<hud_oem_cluster_t>(HUD_ABI_STRUCT_OEM_CLUSTER, "hud_oem_cluster_t");
    checkAbiLayout<hud_oem_clusters_t>(HUD_ABI_STRUCT_OEM_CLUSTERS, "hud_oem_clusters_t");
    check(hud_abi_layout(29, &dummy_size, &dummy_align) == HUD_STATUS_INVALID_ARGUMENT,
          "Reserved ABI IDs must not name a layout");

    checkOem();

    check(hud_core_version(nullptr) == HUD_STATUS_INVALID_ARGUMENT,
          "hud_core_version(nullptr) must return HUD_STATUS_INVALID_ARGUMENT");

    hud_buffer_t version{nullptr, 0};
    check(hud_core_version(&version) == HUD_STATUS_OK,
          "hud_core_version must return HUD_STATUS_OK");
    check(version.data != nullptr, "hud_core_version must return non-null data");
    check(version.len > 0, "hud_core_version must return non-empty length");
    // Decoding into a non-zeroed out struct must be rejected and leave its bytes unchanged.
    const auto version_before = snapshotBytes(version);
    check(hud_core_version(&version) == HUD_STATUS_INVALID_ARGUMENT,
          "hud_core_version on non-zeroed buffer must return HUD_STATUS_INVALID_ARGUMENT");
    check(snapshotBytes(version) == version_before,
          "rejected hud_core_version must leave buffer bytes unchanged");

    const std::string version_text(reinterpret_cast<const char *>(version.data), version.len);
    check(version_text == "0.1.0", "hud_core_version must return expected version 0.1.0");

    hud_buffer_free(&version);
    checkAllZero(version, "hud_buffer_free must zero the whole hud_buffer_t struct");

    // Repeated free and null free must remain safe no-ops.
    hud_buffer_free(&version);
    hud_buffer_free(nullptr);

    for (int i = 0; i < 16; ++i) {
        hud_buffer_t repeated{nullptr, 0};
        check(hud_core_version(&repeated) == HUD_STATUS_OK,
              "repeated hud_core_version call failed");
        const std::string_view repeated_text(
            reinterpret_cast<const char *>(repeated.data), repeated.len);
        check(repeated_text == "0.1.0", "repeated hud_core_version text diverged");
        hud_buffer_free(&repeated);
        check(repeated.data == nullptr && repeated.len == 0,
              "repeated hud_buffer_free did not clear buffer");
    }

    // Error paths across the C ABI must return statuses and never abort.
    const uint8_t bad_bytes[] = {'B', 'A', 'D'};
    hud_terra_map_t map{};
    check(hud_terra_map_decode(nullptr, 4, &map) == HUD_STATUS_INVALID_ARGUMENT,
          "null input pointer with non-zero length must return HUD_STATUS_INVALID_ARGUMENT");
    check(hud_terra_map_decode(bad_bytes, sizeof(bad_bytes), &map) == HUD_STATUS_INVALID_DATA,
          "corrupt Terra.bin must return HUD_STATUS_INVALID_DATA");
    hud_terra_map_free(&map);
    hud_terra_map_free(nullptr);

    hud_terra_fog_t fog{};
    check(hud_terra_fog_decode(bad_bytes, sizeof(bad_bytes), 1, hud_size_t{1212.0, 1600.0}, &fog) ==
              HUD_STATUS_INVALID_DATA,
          "corrupt TerraFog.bin must return HUD_STATUS_INVALID_DATA");
    hud_terra_fog_free(&fog);
    hud_terra_fog_free(nullptr);

    hud_terra_emblems_t emblems{};
    check(hud_terra_emblems_decode(bad_bytes, sizeof(bad_bytes), nullptr, &emblems) ==
              HUD_STATUS_INVALID_ARGUMENT,
          "null map for emblems decode must return HUD_STATUS_INVALID_ARGUMENT");
    hud_terra_emblems_free(&emblems);
    hud_terra_emblems_free(nullptr);

    hud_operation_codes_t codes{};
    check(hud_operation_codes_decode(bad_bytes, sizeof(bad_bytes), &codes) ==
              HUD_STATUS_INVALID_DATA,
          "corrupt OperationCodes.bin must return HUD_STATUS_INVALID_DATA");
    hud_operation_codes_free(&codes);
    hud_operation_codes_free(nullptr);

    hud_terra_surface_t surface{};
    check(hud_terra_surface_decode(bad_bytes, sizeof(bad_bytes), bad_bytes, sizeof(bad_bytes),
                                   bad_bytes, sizeof(bad_bytes), bad_bytes, sizeof(bad_bytes),
                                   &surface) == HUD_STATUS_INVALID_DATA,
          "corrupt surface inputs must return HUD_STATUS_INVALID_DATA");
    hud_terra_surface_free(&surface);
    hud_terra_surface_free(nullptr);

    if (argc >= 2) {
        const std::filesystem::path dir(argv[1]);
        const auto terra_bytes = readFile(dir / "Terra.bin");
        const auto fog_bytes = readFile(dir / "TerraFog.bin");
        const auto emblems_bytes = readFile(dir / "TerraEmblems.bin");
        const auto codes_bytes = readFile(dir / "OperationCodes.bin");

        check(hud_terra_map_decode(terra_bytes.data(), terra_bytes.size(), &map) == HUD_STATUS_OK,
              "Terra.bin FFI decode failed");
        const auto map_before = snapshotBytes(map);
        check(hud_terra_map_decode(terra_bytes.data(), terra_bytes.size(), &map) ==
                  HUD_STATUS_INVALID_ARGUMENT,
              "non-zeroed hud_terra_map_t must be rejected");
        check(snapshotBytes(map) == map_before,
              "rejected hud_terra_map_decode must leave struct bytes unchanged");
        check(map.data_revision == 1, "unexpected Terra data_revision");
        check(map.sectors_len == 19, "unexpected Terra sector count");
        hud_terra_view_t *view = nullptr;
        check(hud_terra_view_new(terra_bytes.data(), terra_bytes.size(), fog_bytes.data(),
                                 fog_bytes.size(), &view) == HUD_STATUS_OK && view,
              "Terra camera and operation view could not be constructed");
        checkCamera(view, map.sectors[0]);
        checkOperations(view, map);
        check(hud_terra_view_free(&view) == HUD_STATUS_OK && !view &&
              hud_terra_view_free(&view) == HUD_STATUS_OK, "Terra view must be released exactly once");
        check(map.cells_len == 4146, "unexpected Terra cell count");
        check(map.wild_rules_len == 71, "unexpected Terra wild rule count");
        check(map.highest_issued_cell_id == 4146, "unexpected highest_issued_cell_id");
        check(!asView(map.sectors[0].id).empty(), "sector id must be non-empty");

        check(hud_terra_fog_decode(fog_bytes.data(), fog_bytes.size(), map.data_revision,
                                   map.world_size, &fog) == HUD_STATUS_OK,
              "TerraFog.bin FFI decode failed");
        const auto fog_before = snapshotBytes(fog);
        check(hud_terra_fog_decode(fog_bytes.data(), fog_bytes.size(), map.data_revision,
                                   map.world_size, &fog) == HUD_STATUS_INVALID_ARGUMENT,
              "non-zeroed hud_terra_fog_t must be rejected");
        check(snapshotBytes(fog) == fog_before,
              "rejected hud_terra_fog_decode must leave struct bytes unchanged");
        check(fog.width == 661 && fog.height == 816, "unexpected TerraFog grid dimensions");
        check(fog.noise != nullptr && fog.warp_x != nullptr && fog.fine != nullptr,
              "TerraFog plane pointers must be non-null");

        check(hud_terra_emblems_decode(emblems_bytes.data(), emblems_bytes.size(), &map,
                                       &emblems) == HUD_STATUS_OK,
              "TerraEmblems.bin FFI decode failed");
        const auto emblems_before = snapshotBytes(emblems);
        check(hud_terra_emblems_decode(emblems_bytes.data(), emblems_bytes.size(), &map,
                                       &emblems) == HUD_STATUS_INVALID_ARGUMENT,
              "non-zeroed hud_terra_emblems_t must be rejected");
        check(snapshotBytes(emblems) == emblems_before,
              "rejected hud_terra_emblems_decode must leave struct bytes unchanged");
        check(emblems.side == 510, "unexpected TerraEmblems side");
        check(emblems.emblems_len == map.sectors_len + map.cities_len,
              "TerraEmblems count must match sectors + cities");
        for (size_t i = 0; i < emblems.emblems_len; ++i) {
            const auto &e = emblems.emblems[i];
            check(!asView(e.id).empty(), "emblem id must be non-empty");
            check(e.packed_len > 0, "emblem xz packed_len must be positive");
            check(e.mask != nullptr && e.mask_len == static_cast<size_t>(e.width) * e.height,
                  "emblem mask length mismatch");
        }

        check(hud_operation_codes_decode(codes_bytes.data(), codes_bytes.size(), &codes) ==
                  HUD_STATUS_OK,
              "OperationCodes.bin FFI decode failed");
        const auto codes_before = snapshotBytes(codes);
        check(hud_operation_codes_decode(codes_bytes.data(), codes_bytes.size(), &codes) ==
                  HUD_STATUS_INVALID_ARGUMENT,
              "non-zeroed hud_operation_codes_t must be rejected");
        check(snapshotBytes(codes) == codes_before,
              "rejected hud_operation_codes_decode must leave struct bytes unchanged");
        check(codes.han_len > 0 && codes.kana_len > 0, "OperationCodes Han/Kana tables empty");
        check(codes.hangul_initials_len == 19 && codes.hangul_vowels_len == 21,
              "OperationCodes Hangul table sizes mismatch");

        hud_terra_emblems_free(&emblems);
        checkAllZero(emblems, "hud_terra_emblems_free must zero the whole struct");
        hud_terra_emblems_free(&emblems);
        hud_terra_fog_free(&fog);
        checkAllZero(fog, "hud_terra_fog_free must zero the whole struct");
        hud_terra_fog_free(&fog);
        hud_operation_codes_free(&codes);
        checkAllZero(codes, "hud_operation_codes_free must zero the whole struct");
        hud_operation_codes_free(&codes);
        hud_terra_map_free(&map);
        checkAllZero(map, "hud_terra_map_free must zero the whole struct");
        hud_terra_map_free(&map);

        check(hud_terra_surface_decode(terra_bytes.data(), terra_bytes.size(), fog_bytes.data(),
                                       fog_bytes.size(), emblems_bytes.data(), emblems_bytes.size(),
                                       codes_bytes.data(), codes_bytes.size(), &surface) ==
                  HUD_STATUS_OK,
              "TerraSurfaceData FFI decode failed");
        const auto surface_before = snapshotBytes(surface);
        check(hud_terra_surface_decode(terra_bytes.data(), terra_bytes.size(), fog_bytes.data(),
                                       fog_bytes.size(), emblems_bytes.data(), emblems_bytes.size(),
                                       codes_bytes.data(), codes_bytes.size(), &surface) ==
                  HUD_STATUS_INVALID_ARGUMENT,
              "non-zeroed hud_terra_surface_t must be rejected");
        check(snapshotBytes(surface) == surface_before,
              "rejected hud_terra_surface_decode must leave struct bytes unchanged");
        check(surface.sector_geometries_len == 19, "unexpected sector_geometries_len");
        check(surface.sector_edges_len > 0, "sector_edges must be non-empty");
        check(surface.hover.owners_len > 0, "hover owners must be non-empty");
        check(surface.edge.squares_len > 0, "edge squares must be non-empty");

        hud_terra_surface_free(&surface);
        checkAllZero(surface, "hud_terra_surface_free must zero the whole struct");
        hud_terra_surface_free(&surface);
    }

    std::cout << "hud_core_ffi: ABI layouts (47 structs), version (" << version_text
              << "), Terra decoders, surface, camera, operations, OEM and frees passed\n";
    return 0;
} catch (const std::exception &error) {
    std::cerr << error.what() << '\n';
    return 1;
}
