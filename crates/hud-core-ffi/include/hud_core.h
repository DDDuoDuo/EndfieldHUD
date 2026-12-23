#ifndef HUD_CORE_H
#define HUD_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * General ABI contract:
 * - Out structs passed to hud_core_version and hud_*_decode must start zeroed
 *   (all pointer fields NULL). Passing an out struct with any non-NULL pointer
 *   returns HUD_STATUS_INVALID_ARGUMENT without modifying or leaking it.
 * - Every hud_*_free accepts NULL or an already-zeroed struct as a no-op,
 *   releases all allocations owned by that result, and leaves the struct zeroed.
 * - Release builds compile with panic = "abort", so a panic in a release build
 *   ends the process. In debug and test builds, catch_unwind converts panics
 *   into HUD_STATUS_INTERNAL_ERROR.
 */

typedef int32_t hud_status_t;

enum hud_status {
    HUD_STATUS_OK = 0,
    HUD_STATUS_INVALID_ARGUMENT = 1,
    HUD_STATUS_INVALID_DATA = 2,
    HUD_STATUS_UNSUPPORTED = 3,
    HUD_STATUS_OUT_OF_MEMORY = 4,
    HUD_STATUS_INTERNAL_ERROR = 5
};

enum hud_abi_struct {
    HUD_ABI_STRUCT_BUFFER = 0,
    HUD_ABI_STRUCT_POINT = 1,
    HUD_ABI_STRUCT_SIZE = 2,
    HUD_ABI_STRUCT_RECT = 3,
    HUD_ABI_STRUCT_COLOUR = 4,
    HUD_ABI_STRUCT_STR = 5,
    HUD_ABI_STRUCT_TERRA_OVAL = 6,
    HUD_ABI_STRUCT_TERRA_SECTOR = 7,
    HUD_ABI_STRUCT_TERRA_CITY = 8,
    HUD_ABI_STRUCT_TERRA_PLACE = 9,
    HUD_ABI_STRUCT_TERRA_CELL = 10,
    HUD_ABI_STRUCT_TERRA_MAP = 11,
    HUD_ABI_STRUCT_TERRA_FOG = 12,
    HUD_ABI_STRUCT_TERRA_EMBLEM = 13,
    HUD_ABI_STRUCT_TERRA_EMBLEMS = 14,
    HUD_ABI_STRUCT_OPERATION_CODES = 15,
    HUD_ABI_STRUCT_TERRA_SECTOR_EDGE = 16,
    HUD_ABI_STRUCT_TERRA_SECTOR_GEOMETRY = 17,
    HUD_ABI_STRUCT_TERRA_HOVER_GRID = 18,
    HUD_ABI_STRUCT_TERRA_EDGE = 19,
    HUD_ABI_STRUCT_TERRA_SURFACE = 20,
    /* IDs 21..31, 32..47 and 48..60 are assigned in the camera,
       operation and OEM headers. Reserved IDs return INVALID_ARGUMENT. */
    HUD_ABI_STRUCT_COUNT = 61
};

enum hud_terra_sector_kind {
    HUD_TERRA_SECTOR_LAND = 0,
    HUD_TERRA_SECTOR_SEA = 1
};

enum hud_terra_cell_kind {
    HUD_TERRA_CELL_SECTOR = 0,
    HUD_TERRA_CELL_LAND = 1,
    HUD_TERRA_CELL_ICE = 2,
    HUD_TERRA_CELL_UNKNOWN = 3,
    HUD_TERRA_CELL_FOEHN = 4
};

enum hud_terra_edge_square {
    HUD_TERRA_EDGE_OUTSIDE = 0,
    HUD_TERRA_EDGE_OPEN = 1,
    HUD_TERRA_EDGE_BLACK = 2,
    HUD_TERRA_EDGE_GREY = 3
};

#define HUD_TERRA_NO_RULE ((uint16_t)0xFFFFu)
#define HUD_TERRA_HOVER_NONE ((uint8_t)0xFFu)

/* Owns `data` until hud_buffer_free. */
typedef struct hud_buffer {
    uint8_t *data;
    size_t len;
} hud_buffer_t;

typedef struct hud_point {
    double x;
    double y;
} hud_point_t;

typedef struct hud_size {
    double width;
    double height;
} hud_size_t;

typedef struct hud_rect {
    double x;
    double y;
    double width;
    double height;
} hud_rect_t;

typedef struct hud_colour {
    uint8_t red;
    uint8_t green;
    uint8_t blue;
    uint8_t _pad;
} hud_colour_t;

/*
 * Borrowed UTF-8 byte slice pointing into the parent result's owned
 * `string_data` arena (valid until that result's hud_*_free). Each string is
 * also followed by a NUL terminator inside `string_data`.
 */
typedef struct hud_str {
    const uint8_t *data;
    size_t len;
} hud_str_t;

typedef struct hud_terra_oval {
    hud_point_t centre;
    hud_size_t radii;
} hud_terra_oval_t;

typedef struct hud_terra_sector {
    hud_str_t id;
    hud_str_t code;
    uint8_t kind;
    uint8_t cost;
    uint8_t has_oval;
    uint8_t _pad;
    hud_colour_t colour;
    uint32_t neighbours;
    uint32_t cells_offset;
    uint32_t cells_len;
    uint32_t _pad2;
    hud_point_t label;
    hud_point_t home;
    hud_terra_oval_t oval;
    hud_rect_t bounds;
    hud_point_t centroid;
} hud_terra_sector_t;

typedef struct hud_terra_city {
    hud_str_t id;
    uint32_t sector;
    uint32_t _pad;
    hud_point_t position;
} hud_terra_city_t;

typedef struct hud_terra_place {
    hud_str_t id;
    hud_point_t position;
} hud_terra_place_t;

typedef struct hud_terra_cell {
    uint32_t id;
    uint8_t kind;
    uint8_t sector_index;
    uint16_t region_rule;
    uint16_t local_rule;
    uint8_t _pad[6];
    hud_point_t position;
} hud_terra_cell_t;

/*
 * Owns `sectors`, `sector_cells`, `cities`, `geography`, `cells`, `wild_rules`
 * and `string_data` until hud_terra_map_free. Every hud_str_t inside `sectors`,
 * `cities` and `geography` points into `string_data`.
 */
typedef struct hud_terra_map {
    uint32_t data_revision;
    uint32_t highest_issued_cell_id;
    uint32_t all_sectors_mask;
    uint32_t _pad;
    hud_size_t world_size;
    double cell_radius;
    hud_terra_sector_t *sectors;
    size_t sectors_len;
    uint32_t *sector_cells;
    size_t sector_cells_len;
    hud_terra_city_t *cities;
    size_t cities_len;
    hud_terra_place_t *geography;
    size_t geography_len;
    hud_terra_cell_t *cells;
    size_t cells_len;
    uint32_t *wild_rules;
    size_t wild_rules_len;
    uint8_t *string_data;
    size_t string_data_len;
} hud_terra_map_t;

/*
 * Owns `planes` until hud_terra_fog_free. The plane pointers (`noise`, `light`,
 * `delay`, `warp_x`, `warp_y`, `fine`) point into `planes` and remain valid
 * until hud_terra_fog_free.
 */
typedef struct hud_terra_fog {
    uint32_t fog_revision;
    uint32_t terra_revision;
    uint32_t width;
    uint32_t height;
    uint32_t packed_len;
    uint32_t _pad;
    hud_point_t origin;
    double step;
    uint8_t *planes;
    size_t planes_len;
    const uint8_t *noise;
    const uint8_t *light;
    const uint8_t *delay;
    const int8_t *warp_x;
    const int8_t *warp_y;
    const uint8_t *fine;
    size_t pixel_count;
} hud_terra_fog_t;

typedef struct hud_terra_emblem {
    hud_str_t id;
    uint16_t x;
    uint16_t y;
    uint16_t width;
    uint16_t height;
    uint16_t side;
    uint16_t _pad;
    uint32_t packed_len;
    const uint8_t *mask;
    size_t mask_len;
} hud_terra_emblem_t;

/*
 * Owns `emblems`, `mask_data` and `string_data` until hud_terra_emblems_free.
 * Each emblem's `mask` points into `mask_data` and its `id` points into `string_data`.
 */
typedef struct hud_terra_emblems {
    uint16_t side;
    uint16_t _pad0;
    uint32_t _pad1;
    hud_terra_emblem_t *emblems;
    size_t emblems_len;
    uint8_t *mask_data;
    size_t mask_data_len;
    uint8_t *string_data;
    size_t string_data_len;
} hud_terra_emblems_t;

/* Owns `han_letters`, `kana_letters`, `hangul_initials` and `hangul_vowels` until hud_operation_codes_free. */
typedef struct hud_operation_codes {
    uint32_t han_first;
    uint32_t kana_first;
    uint8_t *han_letters;
    size_t han_len;
    uint8_t *kana_letters;
    size_t kana_len;
    uint8_t *hangul_initials;
    size_t hangul_initials_len;
    uint8_t *hangul_vowels;
    size_t hangul_vowels_len;
} hud_operation_codes_t;

typedef struct hud_terra_sector_edge {
    hud_point_t a;
    hud_point_t b;
    hud_colour_t tone;
    uint8_t side;
    uint8_t _pad[3];
} hud_terra_sector_edge_t;

typedef struct hud_terra_sector_geometry {
    hud_colour_t colour;
    uint8_t has_oval;
    uint8_t _pad[3];
    hud_point_t ring_centre;
    double ring_radius;
    hud_rect_t bounds;
    hud_terra_oval_t oval;
    uint32_t edges_offset;
    uint32_t edges_len;
} hud_terra_sector_geometry_t;

typedef struct hud_terra_hover_grid {
    double step;
    uint32_t columns;
    uint32_t rows;
    uint8_t *owners;
    size_t owners_len;
} hud_terra_hover_grid_t;

typedef struct hud_terra_edge {
    hud_point_t origin;
    uint32_t columns;
    uint32_t rows;
    hud_rect_t open_bounds;
    hud_rect_t picture_rect;
    uint8_t *squares;
    size_t squares_len;
    int16_t *outward;
    size_t outward_len;
    float *reach;
    size_t reach_len;
    hud_point_t *places;
    size_t places_len;
} hud_terra_edge_t;

/*
 * Owns `map`, `fog`, `emblems`, `codes`, `sector_geometries`, `sector_edges`,
 * `hover.owners` and `edge.{squares, outward, reach, places}` until
 * hud_terra_surface_free. Do not call the individual sub-struct free functions
 * on fields of a hud_terra_surface_t.
 */
typedef struct hud_terra_surface {
    hud_terra_map_t map;
    hud_terra_fog_t fog;
    hud_terra_emblems_t emblems;
    hud_operation_codes_t codes;
    hud_terra_sector_geometry_t *sector_geometries;
    size_t sector_geometries_len;
    hud_terra_sector_edge_t *sector_edges;
    size_t sector_edges_len;
    hud_terra_hover_grid_t hover;
    hud_terra_edge_t edge;
} hud_terra_surface_t;

/*
 * Writes Rust's size_of and align_of for the #[repr(C)] struct identified by
 * `which` (enum hud_abi_struct). Returns HUD_STATUS_INVALID_ARGUMENT if `which`
 * is out of range or either out pointer is NULL.
 */
hud_status_t hud_abi_layout(uint32_t which, size_t *size, size_t *align);

/*
 * Writes the UTF-8 version string of hud-core into a zeroed *out_version.
 * The bytes are not NUL-terminated; out_version->len holds the byte length.
 * On HUD_STATUS_OK, release the buffer with hud_buffer_free.
 */
hud_status_t hud_core_version(hud_buffer_t *out_version);

/*
 * Releases a hud_buffer_t allocated by hud-core-ffi and leaves it zeroed.
 * Passing NULL or an empty/already-freed buffer is a safe no-op.
 */
void hud_buffer_free(hud_buffer_t *buffer);

/* Decodes Terra.bin into a zeroed *out_map in one batch call. Release with hud_terra_map_free. */
hud_status_t hud_terra_map_decode(const uint8_t *data, size_t len, hud_terra_map_t *out_map);
void hud_terra_map_free(hud_terra_map_t *map);

/*
 * Decodes TerraFog.bin into a zeroed *out_fog in one batch call, validating
 * against expected_terra_revision and world_size. Release with hud_terra_fog_free.
 */
hud_status_t hud_terra_fog_decode(const uint8_t *data,
                                  size_t len,
                                  uint32_t expected_terra_revision,
                                  hud_size_t world_size,
                                  hud_terra_fog_t *out_fog);
void hud_terra_fog_free(hud_terra_fog_t *fog);

/*
 * Decodes TerraEmblems.bin (xz-compressed alpha masks) into a zeroed *out_emblems
 * in one batch call, validating entry IDs against map's sectors and cities.
 * Release with hud_terra_emblems_free.
 */
hud_status_t hud_terra_emblems_decode(const uint8_t *data,
                                      size_t len,
                                      const hud_terra_map_t *map,
                                      hud_terra_emblems_t *out_emblems);
void hud_terra_emblems_free(hud_terra_emblems_t *emblems);

/* Decodes OperationCodes.bin into a zeroed *out_codes in one batch call. Release with hud_operation_codes_free. */
hud_status_t hud_operation_codes_decode(const uint8_t *data,
                                        size_t len,
                                        hud_operation_codes_t *out_codes);
void hud_operation_codes_free(hud_operation_codes_t *codes);

/*
 * Decodes all four Terra resource buffers into a zeroed *out_surface and builds
 * the derived surface data (sector geometries, hover grid, map edge) in one
 * batch call. Release with hud_terra_surface_free.
 */
hud_status_t hud_terra_surface_decode(const uint8_t *terra_data,
                                      size_t terra_len,
                                      const uint8_t *fog_data,
                                      size_t fog_len,
                                      const uint8_t *emblems_data,
                                      size_t emblems_len,
                                      const uint8_t *codes_data,
                                      size_t codes_len,
                                      hud_terra_surface_t *out_surface);
void hud_terra_surface_free(hud_terra_surface_t *surface);

#ifdef __cplusplus
}
#endif

#endif /* HUD_CORE_H */
