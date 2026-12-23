#ifndef HUD_TERRA_CAMERA_H
#define HUD_TERRA_CAMERA_H

#include "hud_core.h"

#ifdef __cplusplus
extern "C" {
#endif

enum hud_terra_camera_abi {
    HUD_ABI_STRUCT_TERRA_CAMERA = 21,
    HUD_ABI_STRUCT_TERRA_COUNTRY_LIMIT = 22,
    HUD_ABI_STRUCT_TERRA_DRAG = 23,
    HUD_ABI_STRUCT_TERRA_PROJECTION = 24,
    HUD_ABI_STRUCT_TERRA_LABEL = 25,
    HUD_ABI_STRUCT_TERRA_PIN = 26,
    HUD_ABI_STRUCT_TERRA_TAG = 27,
    HUD_ABI_STRUCT_TERRA_GESTURES = 28
};

typedef struct hud_terra_view hud_terra_view_t;

typedef struct hud_terra_camera {
    hud_point_t center;
    double zoom;
    uint8_t is_flat;
} hud_terra_camera_t;

typedef struct hud_terra_country_limit {
    hud_rect_t bounds;
    double maximum_zoom;
    hud_rect_t floor;
} hud_terra_country_limit_t;

typedef struct hud_terra_drag {
    hud_point_t start; /* Surface position at press. */
    hud_point_t world; /* Held world point. Keep the updated value across steps. */
    hud_terra_camera_t camera; /* Camera at press, unchanged through the drag. */
    uint8_t moved;
} hud_terra_drag_t;

typedef struct hud_terra_projection {
    hud_point_t point;
    double depth_scale; /* Zero when the point cannot be projected. */
} hud_terra_projection_t;

typedef struct hud_terra_label {
    size_t sector;
    hud_point_t point;
    hud_size_t size;
} hud_terra_label_t;

typedef struct hud_terra_pin {
    hud_point_t point;
    double radius;
    hud_rect_t plate;
} hud_terra_pin_t;

typedef struct hud_terra_tag {
    hud_point_t point;
    hud_rect_t hit_box;
} hud_terra_tag_t;

typedef struct hud_terra_gestures {
    double wheel_factor;
    double pinch_factor;
    double key_pan_step;
    double key_zoom_step;
    double drag_threshold;
} hud_terra_gestures_t;

/*
 * All arrays are borrowed for one call. Use disjoint input/output buffers,
 * each readable or writable for len elements. NULL is valid for empty arrays.
 * Sector indices refer to the decoded Terra map. Flags are zero or one.
 * All surface points use box pixels on the disc's enclosing square, y down.
 * Use NULL for limit on the wider map and previous for a direct landing.
 * Start *out_view at NULL. The immutable view owns its map and grids,
 * retains no input buffers and is set back to NULL by hud_terra_view_free.
 */
hud_status_t hud_terra_view_new(const uint8_t *terra_data, size_t terra_len,
                                const uint8_t *fog_data, size_t fog_len, hud_terra_view_t **out_view);
hud_status_t hud_terra_view_free(hud_terra_view_t **view);

hud_status_t hud_terra_constrain(const hud_terra_view_t *view, hud_terra_camera_t camera,
                                 const hud_terra_country_limit_t *limit,
                                 const hud_terra_camera_t *previous, hud_terra_camera_t *out);
hud_status_t hud_terra_zoom(const hud_terra_view_t *view, hud_terra_camera_t camera,
                            const hud_terra_country_limit_t *limit, hud_point_t point,
                            double factor, hud_terra_camera_t *out);
hud_status_t hud_terra_pan(const hud_terra_view_t *view, hud_terra_camera_t camera,
                           const hud_terra_country_limit_t *limit, hud_point_t delta,
                           hud_terra_camera_t *out);
hud_status_t hud_terra_drag_step(const hud_terra_view_t *view, hud_terra_camera_t camera,
                                 const hud_terra_country_limit_t *limit, hud_point_t pointer,
                                 hud_terra_drag_t *in_out_drag, hud_terra_camera_t *out);
hud_status_t hud_terra_project(hud_terra_camera_t camera, const hud_point_t *world,
                               size_t len, hud_terra_projection_t *out);
/* An unprojectable point produces {NaN, NaN}. */
hud_status_t hud_terra_unproject(hud_terra_camera_t camera, const hud_point_t *surface,
                                 size_t len, hud_point_t *out);
hud_status_t hud_terra_framing(const hud_terra_view_t *view, size_t sector, hud_terra_camera_t *out);
/* Spots are stored world points before enlargement. No assignment spots gives zero zoom. */
hud_status_t hud_terra_country_framing(const hud_terra_view_t *view, size_t sector,
                                       const hud_point_t *spots, size_t len,
                                       hud_terra_camera_t *out, hud_terra_country_limit_t *out_limit);
hud_status_t hud_terra_assignment_framing(const hud_terra_view_t *view, size_t sector,
                                          const hud_point_t *spots, size_t len,
                                          hud_terra_camera_t *out);
/* Enlarge stored world positions for drawing. Set reduce to 1 for the inverse. */
hud_status_t hud_terra_country_points(const hud_terra_view_t *view, size_t sector,
                                      const hud_point_t *points, size_t len, uint8_t reduce,
                                      hud_point_t *out);
hud_status_t hud_terra_coordinate_spot(const hud_terra_view_t *view, size_t sector, double zoom,
                                       hud_rect_t tag, hud_point_t *out);
hud_status_t hud_terra_emblem_spot(const hud_terra_view_t *view, size_t sector, hud_rect_t *out);

/*
 * Pass visible markers in drawing order. Points are drawn world anchors,
 * pin radii include the pin scale before perspective, and plate and hit_box
 * are local to the anchor. An empty plate is absent. SIZE_MAX means a miss.
 */
hud_status_t hud_terra_pick_sector(const hud_terra_view_t *view, hud_terra_camera_t camera,
                                   hud_point_t point, const hud_terra_label_t *labels,
                                   size_t len, size_t *out_sector);
hud_status_t hud_terra_pick_pin(hud_terra_camera_t camera, hud_point_t point,
                                const hud_terra_pin_t *pins, size_t len, size_t *out_index);
hud_status_t hud_terra_pick_tag(hud_terra_camera_t camera, hud_point_t point,
                                const hud_terra_tag_t *tags, size_t len, size_t *out_index);
hud_status_t hud_terra_clearing_contains(const hud_terra_view_t *view, size_t sector,
                                         hud_point_t point, uint8_t *out);
/* Desired and accepted are offsets from origin, all in stored world units. */
hud_status_t hud_terra_clearing_clamp(const hud_terra_view_t *view, size_t sector,
                                      hud_point_t origin, hud_point_t desired, hud_point_t *accepted);
/* A factor of zero means ignore that gesture. */
hud_status_t hud_terra_gesture_factors(double notches, double magnification, hud_terra_gestures_t *out);

#ifdef __cplusplus
}
#endif

#endif /* HUD_TERRA_CAMERA_H */
