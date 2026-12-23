//! MapOperationAssignments.swift. A branch belongs to a main-line host
//! and can never have a branch of its own.
use super::{Day, Id, Operation, MAX_OPERATIONS};
use crate::terra_map::{Point, TerraMap};
use crate::Status;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MoveMode {
    Before,
    After,
    Branch,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DropIntent {
    pub target: Id,
    pub mode: MoveMode,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum Stage {
    Active = 0,
    Locked = 1,
    Overdue = 2,
    Cleared = 3,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Row {
    pub status: Stage,
    pub progress: f64,
    pub stars: [bool; 4],
    pub predecessor: Option<usize>,
    pub main: usize,
    pub branch: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Summary {
    pub status: Stage,
    pub progress: f64,
    pub rows: Vec<Row>,
}

fn validate_ids(ops: &[Operation]) -> Result<(), Status> {
    if ops.len() > MAX_OPERATIONS
        || ops
            .iter()
            .enumerate()
            .any(|(i, op)| ops[..i].iter().any(|prev| prev.id == op.id))
    {
        return Err(Status::InvalidArgument);
    }
    Ok(())
}

/// Stable sort with the original row as tie breaker. Use hundredths of
/// a sequence step for the .5 drop and .01 steps of the carried branch.
fn normalize_by(ops: &mut [Operation], keys: &[i128]) {
    for i in 0..ops.len() {
        let mut host = ops[i].under;
        let mut seen = 1usize << i;
        ops[i].under = loop {
            let Some(next) = host.and_then(|id| ops.iter().position(|op| op.id == id)) else {
                break None;
            };
            if seen & (1 << next) != 0 {
                break None;
            }
            if ops[next].under.is_none() {
                break Some(ops[next].id);
            }
            seen |= 1 << next;
            host = ops[next].under;
        };
    }
    let mut order = [0; MAX_OPERATIONS];
    for (i, op) in ops.iter().enumerate() {
        order[i] = op
            .under
            .and_then(|id| ops.iter().position(|o| o.id == id))
            .unwrap_or(i);
    }
    // Store the original index in seq until sorting is complete.
    for (i, op) in ops.iter_mut().enumerate() {
        op.seq = i;
    }
    ops.sort_by_key(|op| {
        let host = order[op.seq];
        (keys[host], host, op.under.is_some(), keys[op.seq])
    });
    for (seq, op) in ops.iter_mut().enumerate() {
        op.seq = seq;
    }
}

fn sort_keys(ops: &[Operation]) -> Vec<i128> {
    ops.iter().map(|op| op.seq as i128 * 100).collect()
}

/// Missing and circular hosts fall back to the main line. A branch of a
/// branch joins its host's line, preserving tied sequence order.
pub fn normalize(ops: &mut [Operation]) -> Result<(), Status> {
    validate_ids(ops)?;
    let keys = sort_keys(ops);
    normalize_by(ops, &keys);
    Ok(())
}

pub fn move_operation(ops: &mut [Operation], id: Id, drop: DropIntent) -> bool {
    if id == drop.target || validate_ids(ops).is_err() {
        return false;
    }
    let Some(source) = ops.iter().position(|op| op.id == id) else {
        return false;
    };
    let Some(goal) = ops.iter().position(|op| op.id == drop.target) else {
        return false;
    };
    if ops[goal].under == Some(id) {
        return false;
    }
    let mut keys = sort_keys(ops);
    let (parent, key) = match drop.mode {
        MoveMode::Branch if ops[goal].under.is_none() => {
            let end = ops
                .iter()
                .enumerate()
                .filter(|(_, op)| op.under == Some(drop.target) && op.id != id)
                .fold(keys[goal], |end, (i, _)| end.max(keys[i]));
            (Some(drop.target), end + 50)
        }
        MoveMode::Branch | MoveMode::After => (ops[goal].under, keys[goal] + 50),
        MoveMode::Before => (ops[goal].under, keys[goal] - 50),
    };
    let before: Vec<_> = ops.iter().map(|op| (op.id, op.under)).collect();
    ops[source].under = parent;
    keys[source] = key;
    if parent.is_some() {
        let mut line: Vec<_> = (0..ops.len())
            .filter(|&i| ops[i].under == Some(id))
            .collect();
        line.sort_by_key(|&i| ops[i].seq);
        for (step, i) in line.into_iter().enumerate() {
            ops[i].under = parent;
            keys[i] = key + 1 + step as i128;
        }
    }
    normalize_by(ops, &keys);
    ops.iter().map(|op| (op.id, op.under)).ne(before)
}

/// Hysteresis for the left nudge and branch pull (MapOperationMetric).
pub fn drop_intent(
    ops: &[Operation],
    source: usize,
    hovered: Option<usize>,
    shift: f64,
    fraction: f64,
    previous: Option<DropIntent>,
) -> Option<DropIntent> {
    const BRANCH_SHIFT: f64 = 22.0;
    const UNBRANCH_SHIFT: f64 = 16.0;
    const RELEASE: f64 = 8.0;
    let moving = ops.get(source)?;
    if hovered == Some(source) || hovered.is_some_and(|i| i >= ops.len()) {
        return None;
    }
    let was_branch = previous.is_some_and(|p| p.mode == MoveMode::Branch);
    let right = shift > BRANCH_SHIFT - if was_branch { RELEASE } else { 0.0 };
    if let Some(host) = moving
        .under
        .filter(|host| !right && ops.iter().any(|x| x.id == *host))
    {
        let after = DropIntent {
            target: host,
            mode: MoveMode::After,
        };
        let release = if previous == Some(after) {
            RELEASE
        } else {
            0.0
        };
        if hovered.map_or(shift < -(UNBRANCH_SHIFT - release), |i| {
            ops[i].id == host && fraction > 0.4
        }) {
            return Some(after);
        }
    }
    let index = hovered.or_else(|| if right { source.checked_sub(1) } else { None })?;
    let target = ops[index].id;
    if target == moving.id || ops[index].under == Some(moving.id) {
        return None;
    }
    let mode = if right {
        MoveMode::Branch
    } else if index < source {
        MoveMode::Before
    } else {
        MoveMode::After
    };
    Some(DropIntent { target, mode })
}

pub(super) fn numbering(ops: &[Operation], index: usize) -> (usize, usize) {
    let main = ops[..=index].iter().filter(|op| op.under.is_none()).count();
    let branch = ops[index].under.map_or(0, |host| {
        ops[..=index]
            .iter()
            .filter(|op| op.under == Some(host))
            .count()
    });
    (main, branch)
}

pub(super) fn predecessor(ops: &[Operation], i: usize) -> Option<usize> {
    let host = ops[i].under;
    ops[..i]
        .iter()
        .rposition(|op| op.under == host)
        .or_else(|| host.and_then(|id| ops.iter().position(|op| op.id == id)))
}

pub(super) fn editable(ops: &[Operation], i: usize) -> bool {
    ops[i].is_cleared() || predecessor(ops, i).is_none_or(|p| ops[p].is_cleared())
}

/// Run after normalization. Each item counts equally across the assignment.
/// An operation without a checklist contributes a single implicit item.
pub fn summary(operations: &[Operation], deadline: Day, today: Day) -> Summary {
    let open = if today > deadline {
        Stage::Overdue
    } else {
        Stage::Active
    };
    let mut all = 0;
    let mut done = 0;
    let mut rows = Vec::with_capacity(operations.len());
    for (i, op) in operations.iter().enumerate() {
        let (n, total) = op.counts();
        done += n;
        all += total;
        let progress = n as f64 / total as f64;
        let cleared = n == total;
        let on_time = cleared && op.cleared_at.is_some_and(|stamp| stamp.day <= deadline);
        let predecessor = predecessor(operations, i);
        let status = if cleared {
            Stage::Cleared
        } else if predecessor.is_some_and(|p| !operations[p].is_cleared()) {
            Stage::Locked
        } else {
            open
        };
        let (main, branch) = numbering(operations, i);
        rows.push(Row {
            status,
            progress,
            predecessor,
            main,
            branch,
            stars: [
                progress >= 1.0 / 3.0,
                progress >= 2.0 / 3.0,
                cleared,
                on_time,
            ],
        });
    }
    Summary {
        status: if all == done { Stage::Cleared } else { open },
        progress: if all == 0 {
            0.0
        } else {
            done as f64 / all as f64
        },
        rows,
    }
}

/// SeededRandom in the demo consumes the uppercase, hyphenated UUID as
/// UTF-16 code units. All of those units are ASCII.
pub(super) struct SeededRandom(pub(super) u32);

impl SeededRandom {
    pub(super) fn for_id(id: Id) -> Self {
        let uuid = u128::from_be_bytes(id);
        let digits = format!("{uuid:032X}");
        let mut state = 2166136261u32;
        for (i, byte) in digits.bytes().enumerate() {
            if matches!(i, 8 | 12 | 16 | 20) {
                state = (state ^ u32::from(b'-')).wrapping_mul(16777619);
            }
            state = (state ^ u32::from(byte)).wrapping_mul(16777619);
        }
        Self(state)
    }

    pub(super) fn next(&mut self) -> f64 {
        self.0 = self.0.wrapping_add(0x6d2b79f5);
        let mut t = (self.0 ^ (self.0 >> 15)).wrapping_mul(1 | self.0);
        t ^= t.wrapping_add((t ^ (t >> 7)).wrapping_mul(61 | t));
        f64::from(t ^ (t >> 14)) / 4294967296.0
    }
}

/// Visit a host's branch before the next main-line operation. Preserve
/// dragged or previously assigned positions, including their spacing.
pub fn place(
    map: &TerraMap,
    sector: &str,
    assignment: Id,
    operations: &mut [Operation],
) -> Result<(), Status> {
    validate_ids(operations)?;
    let index = map
        .sector_index_by_id(sector)
        .ok_or(Status::InvalidArgument)?;
    let sector = &map.sectors[index];
    if sector.cells.is_empty()
        || operations
            .iter()
            .any(|op| op.position.is_some_and(|p| !p.is_finite()))
    {
        return Err(Status::InvalidArgument);
    }
    let parents: Vec<_> = (0..operations.len())
        .map(|i| predecessor(operations, i))
        .collect();
    let mut stack: Vec<_> = (0..parents.len())
        .rev()
        .filter(|&i| parents[i].is_none())
        .collect();
    let mut order = Vec::with_capacity(operations.len());
    while let Some(i) = stack.pop() {
        order.push(i);
        stack.extend((0..parents.len()).rev().filter(|&j| parents[j] == Some(i)));
    }
    if order.len() != operations.len() {
        return Err(Status::InvalidArgument);
    }

    let mut random = SeededRandom::for_id(assignment);
    let gap = 96.0 / (sector.country_view_scale() * sector.enlargement());
    let jitter = map.cell_radius * 0.62;
    let mut placed: Vec<_> = operations
        .iter()
        .map(|op| op.position.map(|p| map.world_point(p)))
        .collect();
    for i in order {
        if placed[i].is_some() {
            continue;
        }
        let previous = parents[i].and_then(|index| placed[index]);
        let mut best = None;
        for _ in 0..260 {
            let cell = sector.cells[(random.next() * sector.cells.len() as f64) as usize];
            let angle = random.next() * 2.0 * std::f64::consts::PI;
            let reach = random.next().sqrt() * jitter;
            let spot =
                map.cells[cell as usize].position + Point::new(angle.cos(), angle.sin()) * reach;
            let nearest = placed
                .iter()
                .flatten()
                .map(|p| (*p - spot).length())
                .fold(1e9, f64::min);
            let penalty = previous.map_or(0.0, |p| ((p - spot).length() - gap * 1.4).abs() / gap);
            let score = (nearest / gap).min(1.0) * 2.0 - penalty + random.next() * 0.4;
            if best.is_none_or(|(old, _)| score > old) {
                best = Some((score, spot));
            }
        }
        if let Some((_, point)) = best {
            placed[i] = Some(point);
            operations[i].position = Some(map.normalised(point));
        }
    }
    Ok(())
}
