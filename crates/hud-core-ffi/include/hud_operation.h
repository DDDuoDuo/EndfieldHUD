#ifndef HUD_OPERATION_H
#define HUD_OPERATION_H

#include "hud_terra_camera.h"

#ifdef __cplusplus
extern "C" {
#endif

enum hud_operation_abi {
    HUD_ABI_STRUCT_OPERATION_ASSIGNMENT = 32,
    HUD_ABI_STRUCT_OPERATION_ENTRY = 33,
    HUD_ABI_STRUCT_OPERATION_ROW = 34,
    HUD_ABI_STRUCT_OPERATION_SUMMARY = 35,
    HUD_ABI_STRUCT_OPERATION_SECTOR = 36
};

enum hud_operation_stage {
    HUD_OPERATION_ACTIVE = 0,
    HUD_OPERATION_LOCKED = 1,
    HUD_OPERATION_OVERDUE = 2,
    HUD_OPERATION_CLEARED = 3
};

/* UUID bytes follow canonical text order. Host civil day keys sort chronologically. */
typedef struct hud_operation_assignment {
    uint8_t id[16];
    size_t sector;
    int32_t deadline;
    int32_t today;
} hud_operation_assignment_t;

typedef struct hud_operation_entry {
    uint8_t id[16];
    uint8_t under[16]; /* Host UUID when has_parent is set. */
    size_t seq;
    hud_point_t position; /* Normalised, both axes in [0,1]. */
    int32_t cleared_day;
    uint8_t has_parent;
    uint8_t has_position;
    uint8_t has_cleared_day;
    uint8_t marked_cleared; /* Implicit single item if checklist_len is zero. */
    uint8_t checklist_len; /* 0 to 3. */
    uint8_t completed_bits; /* Bit i is set when checklist item i is done. */
} hud_operation_entry_t;

typedef struct hud_operation_row {
    uint8_t id[16];
    hud_point_t position;
    double progress;
    size_t predecessor; /* Index in normalised output, SIZE_MAX if none. */
    size_t main;
    size_t branch; /* Zero on the main line. */
    uint8_t status;
    uint8_t stars[4];
    uint8_t has_position;
} hud_operation_row_t;

typedef struct hud_operation_summary {
    double progress;
    uint8_t status;
} hud_operation_summary_t;

typedef struct hud_operation_sector {
    double surveyed;
    uint8_t held;
    uint8_t can_unlock;
} hud_operation_sector_t;

/*
 * All buffers are borrowed for one call and must be disjoint. Flags are 0/1.
 * Normalise and score 1 to 8 operations. Provide a Terra view to place any
 * missing positions in the assignment's sector. Pass NULL for scoring only.
 * out_rows has len slots. Match rows back to the input by UUID.
 */
hud_status_t hud_operation_evaluate(const hud_terra_view_t *view, hud_operation_assignment_t assignment,
                                    const hud_operation_entry_t *entries, size_t len,
                                    hud_operation_summary_t *out_summary, hud_operation_row_t *out_rows);

/* held_mask uses bit i for sector i. Revealed values are Terra cell IDs.
 * Provide one output slot per map sector, in decoded order. */
hud_status_t hud_operation_progress(const hud_terra_view_t *view, uint32_t held_mask,
                                    uint16_t survey_points, const uint32_t *revealed, size_t len,
                                    hud_operation_sector_t *out_sectors, size_t capacity);

/* Row indices are in the saved order. UINT8_MAX denotes a main row in
 * parents. Zero preview at lift and reuse it until release for hysteresis.
 * slots[i] is row i's landing slot. hovered == source means no other row. */
enum hud_operation_drop { HUD_DROP_NONE, HUD_DROP_BEFORE, HUD_DROP_AFTER, HUD_DROP_BRANCH };
typedef struct hud_operation_drag {
    uint8_t mode, target, branch, slots[8];
} hud_operation_drag_t;
hud_status_t hud_operation_preview_drag(const uint8_t *parents, size_t len, size_t source,
                                        size_t hovered, double shift, double fraction,
                                        hud_operation_drag_t *preview);

/* Atomically validate or edit one operations.json archive. The host supplies
 * the current Foundation time and local calendar day, UUIDs for new records,
 * and civil days keyed by UUID for previously cleared operations. An absent
 * archive is NULL,0. Codes is OperationCodes.bin, only required for create.
 * On success the initially zeroed out_json owns {archive,scores}. Persist
 * only archive. Free out_json with hud_buffer_free. All inputs borrowed. */
hud_status_t hud_operation_apply(const hud_terra_view_t *view,
                                 const uint8_t *archive, size_t archive_len,
                                 const uint8_t *command, size_t command_len,
                                 const uint8_t *codes, size_t codes_len, hud_buffer_t *out_json);

#ifdef __cplusplus
}
#endif

#endif /* HUD_OPERATION_H */
