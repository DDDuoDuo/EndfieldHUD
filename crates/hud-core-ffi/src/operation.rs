//! Batch evaluation of assignment rows and sector progress for native hosts.
//! All input and output buffers are borrowed as described in hud_operation.h.

use super::terra_camera::{check_output, view, HudTerraView};
use super::{checked, input_slice, layout, HudPoint, HudStatus};
use hud_core::operation::{
    self, Id, Item, Operation, Progress, Stamp, State, MAX_ITEMS, MAX_OPERATIONS,
};
use hud_core::terra_map::MAXIMUM_CELLS;
use hud_core::Status;

#[repr(C)]
#[derive(Default)]
pub struct HudOperationAssignment {
    id: Id,
    sector: usize,
    deadline: i32,
    today: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct HudOperationEntry {
    id: Id,
    under: Id,
    seq: usize,
    position: HudPoint,
    cleared_day: i32,
    has_parent: u8,
    has_position: u8,
    has_cleared_day: u8,
    marked_cleared: u8,
    checklist_len: u8,
    completed_bits: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct HudOperationRow {
    id: Id,
    position: HudPoint,
    progress: f64,
    predecessor: usize,
    main: usize,
    branch: usize,
    status: u8,
    stars: [u8; 4],
    has_position: u8,
}

#[repr(C)]
#[derive(Default)]
pub struct HudOperationSummary {
    progress: f64,
    status: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct HudOperationSector {
    surveyed: f64,
    held: u8,
    can_unlock: u8,
}

pub(crate) fn abi_layout(which: u32) -> Option<(usize, usize)> {
    Some(match which {
        32 => layout::<HudOperationAssignment>(),
        33 => layout::<HudOperationEntry>(),
        34 => layout::<HudOperationRow>(),
        35 => layout::<HudOperationSummary>(),
        36 => layout::<HudOperationSector>(),
        _ => return None,
    })
}

impl HudOperationEntry {
    /// Scoring uses item flags and the completion day only. Leave text,
    /// absolute timestamps and persisted user state with the host.
    fn operation(&self) -> Result<Operation, Status> {
        if usize::from(self.checklist_len) > MAX_ITEMS
            || self.completed_bits >> self.checklist_len != 0
            || self.has_parent > 1
            || self.has_position > 1
            || self.has_cleared_day > 1
            || self.marked_cleared > 1
        {
            return Err(Status::InvalidArgument);
        }
        let mut op = Operation::new(self.id, self.seq, String::new());
        op.under = (self.has_parent != 0).then_some(self.under);
        if self.has_position != 0 {
            let p = self.position.into();
            if !operation::valid_point(p) {
                return Err(Status::InvalidArgument);
            }
            op.position = Some(p);
        }
        op.marked_cleared = self.marked_cleared != 0;
        op.cleared_at = (self.has_cleared_day != 0).then_some(Stamp {
            instant: 0.0,
            day: self.cleared_day,
        });
        op.checklist = (0..self.checklist_len)
            .map(|i| Item {
                text: String::new(),
                done: self.completed_bits & (1 << i) != 0,
                at: None,
            })
            .collect();
        Ok(op)
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct HudOperationDrag {
    mode: u8,
    target: u8,
    branch: u8,
    slots: [u8; MAX_OPERATIONS],
}

/// # Safety
/// Parents must have len readable slots and preview must be initialized,
/// separately writable and retained between updates to the same drag.
#[no_mangle]
pub unsafe extern "C" fn hud_operation_preview_drag(
    parents: *const u8,
    len: usize,
    source: usize,
    hovered: usize,
    shift: f64,
    fraction: f64,
    preview: *mut HudOperationDrag,
) -> HudStatus {
    use operation::{DropIntent, MoveMode};
    checked(|| {
        if len > MAX_OPERATIONS
            || source >= len
            || hovered >= len
            || !shift.is_finite()
            || !fraction.is_finite()
        {
            return Err(Status::InvalidArgument);
        }
        check_output(preview, 1)?;
        let last = unsafe { preview.read() };
        let parents = unsafe { input_slice(parents, len)? };
        // Slot identities suffice for the model; no UUID or archive
        // round trip is needed in the pointer-move path.
        let id = |i: usize| [i as u8 + 1; 16];
        let mut ops = Vec::with_capacity(len);
        for (i, &parent) in parents.iter().enumerate() {
            let mut op = Operation::new(id(i), i, String::new());
            if parent != u8::MAX {
                let j = usize::from(parent);
                if j >= i || parents[j] != u8::MAX {
                    return Err(Status::InvalidArgument);
                }
                op.under = Some(id(j));
            }
            ops.push(op);
        }
        let modes = [MoveMode::Before, MoveMode::After, MoveMode::Branch];
        let previous = if last.mode == 0 {
            None
        } else {
            if usize::from(last.target) >= len || last.mode > 3 {
                return Err(Status::InvalidArgument);
            }
            Some(DropIntent {
                target: id(usize::from(last.target)),
                mode: modes[usize::from(last.mode - 1)],
            })
        };
        let intent = operation::drop_intent(
            &ops,
            source,
            (hovered != source).then_some(hovered),
            shift,
            fraction,
            previous,
        );
        let mut result = HudOperationDrag::default();
        if let Some(drop) = intent {
            result.mode = match drop.mode {
                MoveMode::Before => 1,
                MoveMode::After => 2,
                MoveMode::Branch => 3,
            };
            result.target = drop.target[0] - 1;
            operation::move_operation(&mut ops, id(source), drop);
        }
        for (slot, op) in ops.iter().enumerate() {
            result.slots[usize::from(op.id[0] - 1)] = slot as u8;
            if op.id == id(source) {
                result.branch = u8::from(op.under.is_some());
            }
        }
        unsafe { preview.write(result) };
        Ok(())
    })
}

/// # Safety
/// The optional view must be live. Entries and output rows have len slots
/// each. The summary and row array must be writable without aliasing inputs.
#[no_mangle]
pub unsafe extern "C" fn hud_operation_evaluate(
    owner: *const HudTerraView,
    assignment: HudOperationAssignment,
    entries: *const HudOperationEntry,
    len: usize,
    out_summary: *mut HudOperationSummary,
    out_rows: *mut HudOperationRow,
) -> HudStatus {
    checked(|| {
        if !(1..=MAX_OPERATIONS).contains(&len) {
            return Err(Status::InvalidArgument);
        }
        check_output(out_summary, 1)?;
        check_output(out_rows, len)?;
        let mut ops = unsafe { input_slice(entries, len)? }
            .iter()
            .map(HudOperationEntry::operation)
            .collect::<Result<Vec<_>, _>>()?;
        operation::normalize(&mut ops)?;
        if !owner.is_null() {
            let v = unsafe { view(owner)? };
            let sector = v.sector(assignment.sector)?;
            operation::place(&v.map, &sector.id, assignment.id, &mut ops)?;
        }
        let summary = operation::summary(&ops, assignment.deadline, assignment.today);
        for (i, (op, row)) in ops.iter().zip(summary.rows).enumerate() {
            let output = HudOperationRow {
                id: op.id,
                position: op.position.map(HudPoint::from).unwrap_or_default(),
                progress: row.progress,
                predecessor: row.predecessor.unwrap_or(usize::MAX),
                main: row.main,
                branch: row.branch,
                status: row.status as u8,
                stars: row.stars.map(u8::from),
                has_position: op.position.is_some() as u8,
            };
            unsafe { out_rows.add(i).write(output) };
        }
        unsafe {
            out_summary.write(HudOperationSummary {
                progress: summary.progress,
                status: summary.status as u8,
            })
        };
        Ok(())
    })
}

/// # Safety
/// The view must be live, revealed readable for len IDs (or null if empty)
/// and out_sectors independently writable for capacity elements.
#[no_mangle]
pub unsafe extern "C" fn hud_operation_progress(
    owner: *const HudTerraView,
    held_mask: u32,
    survey_points: u16,
    revealed: *const u32,
    len: usize,
    out_sectors: *mut HudOperationSector,
    capacity: usize,
) -> HudStatus {
    checked(|| {
        let map = &unsafe { view(owner)? }.map;
        if len > MAXIMUM_CELLS
            || held_mask & !map.all_sectors_mask != 0
            || capacity < map.sectors.len()
        {
            return Err(Status::InvalidArgument);
        }
        check_output(out_sectors, capacity)?;
        let unlocked = map
            .sectors
            .iter()
            .enumerate()
            .filter(|(i, _)| held_mask & (1u32 << *i) != 0)
            .map(|(_, s)| s.id.clone())
            .collect();
        let state = State {
            survey_points,
            unlocked,
            revealed: unsafe { input_slice(revealed, len)? }
                .iter()
                .copied()
                .collect(),
            ..State::default()
        };
        let progress = Progress::new(map, state)?;
        for (i, sector) in map.sectors.iter().enumerate() {
            let result = HudOperationSector {
                surveyed: progress.surveyed(&sector.id),
                held: progress.is_held(&sector.id) as u8,
                can_unlock: progress.can_unlock(&sector.id) as u8,
            };
            unsafe { out_sectors.add(i).write(result) };
        }
        Ok(())
    })
}

/// # Safety
/// The view must be live. All byte ranges are borrowed for this call and
/// disjoint from the writable, zero-initialized output.
#[no_mangle]
pub unsafe extern "C" fn hud_operation_apply(
    owner: *const HudTerraView,
    archive: *const u8,
    archive_len: usize,
    command: *const u8,
    command_len: usize,
    codes: *const u8,
    codes_len: usize,
    out_json: *mut super::HudBuffer,
) -> HudStatus {
    checked(|| {
        check_output(out_json, 1)?;
        if unsafe { (*out_json).has_non_null_pointers() || (*out_json).len != 0 } {
            return Err(Status::InvalidArgument);
        }
        let bytes = operation::archive::apply(
            &unsafe { view(owner)? }.map,
            unsafe { input_slice(archive, archive_len)? },
            unsafe { input_slice(command, command_len)? },
            unsafe { input_slice(codes, codes_len)? },
        )?;
        let (data, len) = super::vec_into_raw(bytes);
        unsafe { out_json.write(super::HudBuffer { data, len }) };
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::terra_camera::{hud_terra_view_free, test_view};
    use hud_core::operation::Stage;
    use std::ptr;

    #[test]
    fn assignment_scores_reorder_rows_without_mutating_or_replacing_positions() {
        let assignment = HudOperationAssignment {
            deadline: 4,
            today: 5,
            ..Default::default()
        };
        let first = HudOperationEntry {
            id: [1; 16],
            marked_cleared: 1,
            has_cleared_day: 1,
            cleared_day: 4,
            position: HudPoint { x: 0.5, y: 0.25 },
            has_position: 1,
            ..Default::default()
        };
        let branch = HudOperationEntry {
            id: [2; 16],
            seq: 1,
            under: first.id,
            has_parent: 1,
            checklist_len: 3,
            completed_bits: 3,
            ..Default::default()
        };
        let input = [branch, first];
        let mut summary = HudOperationSummary::default();
        let mut rows = [HudOperationRow::default(); 2];
        let mut owner = test_view();
        unsafe {
            assert_eq!(
                hud_operation_evaluate(
                    owner,
                    assignment,
                    input.as_ptr(),
                    2,
                    &mut summary,
                    rows.as_mut_ptr()
                ),
                0
            );
            assert_eq!(hud_terra_view_free(&mut owner), 0);
        }
        assert_eq!(summary.status, Stage::Overdue as u8);
        assert_eq!(summary.progress, 0.75);
        assert_eq!(rows[0].id, first.id);
        assert_eq!(rows[0].stars, [1, 1, 1, 1]);
        assert_eq!(rows[0].predecessor, usize::MAX);
        assert_eq!(rows[0].position.x, first.position.x);
        assert_eq!(rows[0].position.y, first.position.y);
        assert_eq!(rows[1].id, input[0].id);
        assert_eq!(rows[1].predecessor, 0);
        assert_eq!(rows[1].branch, 1);
        assert_eq!(rows[1].has_position, 1);
        assert_eq!(input[0].has_position, 0);
        assert!(operation::valid_point(rows[1].position.into()));
    }

    #[test]
    fn invalid_checklist_and_duplicate_ids_leave_results_untouched() {
        let mut summary = HudOperationSummary {
            progress: 0.125,
            status: 99,
        };
        let mut rows = [HudOperationRow::default(); 2];
        let first = HudOperationEntry::default();
        let bad = HudOperationEntry {
            id: [1; 16],
            checklist_len: 255,
            ..Default::default()
        };
        for input in [[first, first], [first, bad]] {
            let status = unsafe {
                hud_operation_evaluate(
                    ptr::null(),
                    Default::default(),
                    input.as_ptr(),
                    2,
                    &mut summary,
                    rows.as_mut_ptr(),
                )
            };
            assert_eq!(status, Status::InvalidArgument.as_i32());
            assert_eq!(summary.progress, 0.125);
            assert_eq!(summary.status, 99);
            assert_eq!(rows[0].main, 0);
        }
    }

    #[test]
    fn progress_maps_revealed_cell_ids_to_their_sector_once() {
        let mut owner = test_view();
        unsafe {
            let v = view(owner).unwrap();
            let cells = &v.map.sectors[0].cells;
            let ids = [v.map.cells[cells[0] as usize].id; 2];
            let mut sectors = vec![HudOperationSector::default(); v.map.sectors.len()];
            let size = sectors.len();
            let output = sectors.as_mut_ptr();
            assert_eq!(
                hud_operation_progress(owner, 1, 100, ids.as_ptr(), ids.len(), output, size - 1),
                Status::InvalidArgument.as_i32()
            );
            assert_eq!(
                hud_operation_progress(owner, 1, 100, ids.as_ptr(), ids.len(), output, size),
                0
            );
            assert_eq!(sectors[0].surveyed, 1.0 / cells.len() as f64);
            assert_eq!(sectors[0].held, 1);
            assert_eq!(sectors[0].can_unlock, 0);
            assert!(sectors.iter().any(|sector| sector.can_unlock == 1));
            assert_eq!(hud_terra_view_free(&mut owner), 0);
        }
    }
}
