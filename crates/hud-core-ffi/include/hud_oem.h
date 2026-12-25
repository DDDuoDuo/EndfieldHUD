#ifndef HUD_OEM_H
#define HUD_OEM_H

#include "hud_core.h"

#ifdef __cplusplus
extern "C" {
#endif

enum hud_oem_abi_struct {
    HUD_ABI_STRUCT_OEM_ASSET = 48,
    HUD_ABI_STRUCT_OEM_REGION = 49,
    HUD_ABI_STRUCT_OEM_SOURCE = 50,
    HUD_ABI_STRUCT_OEM_PROJECTION = 51,
    HUD_ABI_STRUCT_OEM_POSITION = 52,
    HUD_ABI_STRUCT_OEM_TILE = 53,
    HUD_ABI_STRUCT_OEM_TILES = 54,
    HUD_ABI_STRUCT_OEM_POINT_FILE = 55,
    HUD_ABI_STRUCT_OEM_POINT = 56,
    HUD_ABI_STRUCT_OEM_POINTS = 57,
    HUD_ABI_STRUCT_OEM_MARKER = 58,
    HUD_ABI_STRUCT_OEM_CLUSTER = 59,
    HUD_ABI_STRUCT_OEM_CLUSTERS = 60
};

typedef struct hud_oem_asset {
    hud_str_t path, sha256;
    size_t bytes;
} hud_oem_asset_t;

typedef struct hud_oem_region {
    hud_str_t id;
    hud_rect_t bounds;
    double min_zoom, max_zoom;
    uint32_t native_zoom, satellite;
    const hud_str_t *floors;
    size_t floor_count, main_floor;
    const hud_oem_asset_t *points;
    size_t point_count;
} hud_oem_region_t;

/*
 * All result structs follow hud_core.h zero-init and free rules. The source
 * owns the region, floor, point file and string views through source_free.
 * A channel pointer has no regions and asset identifies the manifest.
 * Otherwise asset identifies type.json. The caller checks asset lengths
 * and hashes before decoding and manages downloads, cache and display.
 */
typedef struct hud_oem_source {
    void *owner;
    hud_str_t release;
    hud_oem_asset_t asset;
    const hud_oem_region_t *regions;
    size_t region_count, default_region;
} hud_oem_source_t;

hud_status_t hud_oem_source_decode(const uint8_t *data, size_t len, hud_oem_source_t *out);
void hud_oem_source_free(hud_oem_source_t *source);
/* Exclusive access. Accepts normalized satellite.json tables only. */
hud_status_t hud_oem_satellite_replace(hud_oem_source_t *source, const uint8_t *data, size_t len);

enum hud_oem_space {
    HUD_OEM_MAP_TO_PLANE = 0,
    HUD_OEM_PLANE_TO_MAP = 1,
    HUD_OEM_GAME_TO_MAP = 2,
    HUD_OEM_MAP_TO_GAME = 3,
    HUD_OEM_LIVE_TO_MAP = 4,
    HUD_OEM_LOCATE_LIVE = 5,
    HUD_OEM_LOCATE_GAME = 6
};

/* Map and game use (x,z). Plane uses (x,y), with y increasing down.
 * For GAME_TO_MAP and MAP_TO_GAME, level_id selects Wuling's level-specific
 * transform. With no level, or outside Wuling, subregion selects it as before. */
typedef struct hud_oem_projection {
    size_t region;
    hud_str_t subregion, map_id, level_id;
    hud_point_t position;
    uint32_t space;
} hud_oem_projection_t;
typedef struct hud_oem_position {
    size_t region;
    hud_point_t position;
} hud_oem_position_t;
/* Caller supplies count distinct output elements. Ignore all on error.
 * Both LOCATE modes resolve a live reading via map_id/level_id and return
 * SIZE_MAX for unknown regions. LIVE outputs map units, GAME world metres. */
hud_status_t hud_oem_project(const hud_oem_source_t *source, const hud_oem_projection_t *input,
                             size_t count, hud_oem_position_t *out);

enum hud_oem_lighting {
    HUD_OEM_MAP = 0, HUD_OEM_THEME = 1, HUD_OEM_DAY = 2, HUD_OEM_NIGHT = 3
};
enum hud_oem_view {
    HUD_OEM_FLOOR = 0, HUD_OEM_SDK_SATELLITE = 1, HUD_OEM_LIGHT = 2, HUD_OEM_DARK = 3
};
typedef struct hud_oem_tile {
    int32_t x, y;
    hud_str_t url, version;
} hud_oem_tile_t;
typedef struct hud_oem_tiles {
    hud_oem_tile_t *tiles;
    size_t len;
    uint8_t *strings;
    size_t string_len;
    uint32_t view, zoom;
    double span, draw_scale;
} hud_oem_tiles_t;
/* One viewport in plane coordinates. At most 160 tiles, nearest first.
 * Tile (x,y) starts at (x*span,y*span). dark selects the theme. */
hud_status_t hud_oem_tiles(const hud_oem_source_t *source, size_t region, size_t floor,
                           uint32_t lighting, uint32_t dark, double zoom, hud_rect_t rect,
                           hud_oem_tiles_t *out);
void hud_oem_tiles_free(hud_oem_tiles_t *out);

typedef struct hud_oem_point_file {
    hud_str_t area;
    const uint8_t *data;
    size_t len;
} hud_oem_point_file_t;
typedef struct hud_oem_point {
    hud_str_t id, kind, subregion;
    hud_point_t position;
    double height;
    uint32_t has_height;
    int32_t tier;
} hud_oem_point_t;
typedef struct hud_oem_points {
    hud_oem_point_t *points;
    size_t len;
    uint8_t *strings;
    size_t string_len;
} hud_oem_points_t;
/* Files in manifest order. Tier 0 means M, positive n means Ln, negative n means B|n|. */
hud_status_t hud_oem_points_decode(const hud_oem_point_file_t *files, size_t count, hud_oem_points_t *out);
void hud_oem_points_free(hud_oem_points_t *out);

enum hud_oem_marker_flags {
    HUD_OEM_SHOWN = 1, HUD_OEM_BARE = 2, HUD_OEM_COLLECTED = 4, HUD_OEM_EXTRA = 8
};
typedef struct hud_oem_marker {
    hud_point_t position;
    uint32_t kind, flags;
} hud_oem_marker_t;
typedef struct hud_oem_cluster {
    hud_point_t position;
    size_t start, count;
} hud_oem_cluster_t;
typedef struct hud_oem_clusters {
    hud_oem_cluster_t *groups;
    size_t len;
    size_t *members;
    size_t member_count;
} hud_oem_clusters_t;
/* Inputs use normalized map positions and one integer per type, UINT32_MAX
 * for missing icons. Members index the original input, ordered by type,
 * then group. Collected points remain visible unless hide_collected = 1.
 * EXTRA overrides filtering for route ends and the open card. */
hud_status_t hud_oem_group(const hud_oem_marker_t *input, size_t count, double zoom,
                           double min_zoom, uint32_t stacks, uint32_t hide_collected,
                           hud_oem_clusters_t *out);
void hud_oem_clusters_free(hud_oem_clusters_t *out);

#ifdef __cplusplus
}
#endif
#endif
