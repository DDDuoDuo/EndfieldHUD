//! MapOperationState and MapOperationProgress. Mutations here only change
//! the saved model, never the caller's archive or filesystem.
use std::collections::{BTreeSet, HashSet};

use super::{
    assignments::editable, codename, move_operation, normalize, place, text, Assignment,
    DropIntent, Id, Item, Stamp, FILE_VERSION, MAX_ASSIGNMENTS, MAX_CYCLE, MAX_ITEMS,
    MAX_ITEM_TEXT, MAX_OPERATIONS, MAX_SURVEY_POINTS, MAX_TITLE,
};
use crate::terra_map::{Point, TerraMap, MAXIMUM_CELLS, MAXIMUM_SECTORS};
use crate::Status;

#[derive(Debug, Clone, PartialEq)]
pub struct State {
    pub version: u32,
    pub cycle: u16,
    pub survey_points: u16,
    pub unlocked: Vec<String>,
    pub revealed: BTreeSet<u32>,
    pub home: Option<String>,
    pub archive_category: Option<Id>,
    pub archive_document: Option<Id>,
    pub assignments: Vec<Assignment>,
}

impl Default for State {
    fn default() -> Self {
        Self {
            version: FILE_VERSION,
            cycle: 1,
            survey_points: 0,
            unlocked: Vec::new(),
            revealed: BTreeSet::new(),
            home: None,
            archive_category: None,
            archive_document: None,
            assignments: Vec::new(),
        }
    }
}

pub fn valid_point(p: Point) -> bool {
    (0.0..=1.0).contains(&p.x) && (0.0..=1.0).contains(&p.y)
}

fn valid_time(t: Stamp) -> bool {
    t.instant.is_finite()
}

impl State {
    /// Unknown map identifiers are retained across Terra data revisions.
    /// The native date adapter has already checked the civil calendar dates.
    pub fn is_valid(&self) -> bool {
        if self.version != FILE_VERSION
            || !(1..=MAX_CYCLE).contains(&self.cycle)
            || self.survey_points > MAX_SURVEY_POINTS
            || self.revealed.len() > MAXIMUM_CELLS
            || self.unlocked.len() > MAXIMUM_SECTORS
            || self.unlocked.iter().collect::<HashSet<_>>().len() != self.unlocked.len()
            || !self.unlocked.iter().all(|s| TerraMap::is_identifier(s))
            || !self.home.as_deref().is_none_or(TerraMap::is_identifier)
            || self.assignments.len() > MAX_ASSIGNMENTS
        {
            return false;
        }
        let mut ids = HashSet::new();
        for a in &self.assignments {
            if !ids.insert(a.id)
                || a.code.len() != 2
                || !a.code.bytes().all(|b| b.is_ascii_uppercase())
                || !text::valid(&a.title, MAX_TITLE)
                || codename(&a.codename) != a.codename
                || !TerraMap::is_identifier(&a.sector)
                || !valid_time(a.created)
                || !a.cleared.is_none_or(valid_time)
                || !a.pin.is_none_or(valid_point)
                || !(1..=MAX_OPERATIONS).contains(&a.operations.len())
            {
                return false;
            }
            let mut host = None;
            for (seq, op) in a.operations.iter().enumerate() {
                if !ids.insert(op.id)
                    || op.seq != seq
                    || (op.under.is_some() && op.under != host)
                    || !text::valid(&op.title, MAX_TITLE)
                    || !(1..=86_400).contains(&op.focus_seconds)
                    || !op.cleared_at.is_none_or(valid_time)
                    || !op.position.is_none_or(valid_point)
                    || op.checklist.len() > MAX_ITEMS
                    || !op.checklist.iter().all(|it| {
                        text::valid(&it.text, MAX_ITEM_TEXT) && it.at.is_none_or(valid_time)
                    })
                {
                    return false;
                }
                if op.under.is_none() {
                    host = Some(op.id);
                }
            }
        }
        true
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct CycleSnapshot {
    pub cycle: u16,
    pub document: Id,
    pub assignments: Vec<Assignment>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    OperationCleared {
        assignment: Id,
        operation: Id,
        surveyed: usize,
        on_time: bool,
    },
    AssignmentCleared {
        assignment: Id,
        on_time: bool,
        points: u16,
    },
}

pub enum ChecklistEdit {
    Add(String),
    Toggle(Option<usize>),
    Remove(usize),
}

pub struct Progress<'a> {
    map: &'a TerraMap,
    state: State,
    held: u32,
    surveyed_counts: Vec<usize>,
}

impl<'a> Progress<'a> {
    pub fn new(map: &'a TerraMap, state: State) -> Result<Self, Status> {
        if !state.is_valid() {
            return Err(Status::InvalidData);
        }
        let held = state
            .unlocked
            .iter()
            .filter_map(|s| map.sector_index_by_id(s))
            .fold(0, |mask, index| mask | (1 << index));
        let mut surveyed_counts = vec![0; map.sectors.len()];
        for &id in &state.revealed {
            if let Some(index) = map
                .cell_index_by_id(id)
                .and_then(|i| map.cells[i].kind.sector_index())
            {
                surveyed_counts[index] += 1;
            }
        }
        Ok(Self {
            map,
            state,
            held,
            surveyed_counts,
        })
    }

    pub fn state(&self) -> &State {
        &self.state
    }

    pub fn into_state(self) -> State {
        self.state
    }

    pub fn held_mask(&self) -> u32 {
        self.held
    }

    pub fn is_held(&self, id: &str) -> bool {
        self.map
            .sector_index_by_id(id)
            .is_some_and(|i| self.held & (1 << i) != 0)
    }

    pub fn start(&mut self, sector: &str) -> bool {
        let Some(index) = self.map.sector_index_by_id(sector) else {
            return false;
        };
        if self.held != 0 {
            return false;
        }
        self.held = 1 << index;
        self.state.unlocked = vec![sector.to_owned()];
        self.state.home = Some(sector.to_owned());
        for a in &mut self.state.assignments {
            a.sector = sector.to_owned();
            a.pin = None;
            for op in &mut a.operations {
                op.position = None;
            }
        }
        true
    }

    pub fn set_home(&mut self, id: &str) {
        if self.is_held(id) && self.state.home.as_deref() != Some(id) {
            self.state.home = Some(id.to_owned());
        }
    }

    pub fn can_unlock(&self, id: &str) -> bool {
        self.map.sector_index_by_id(id).is_some_and(|i| {
            let sector = &self.map.sectors[i];
            self.held & (1 << i) == 0
                && sector.neighbours & self.held != 0
                && self.state.survey_points >= u16::from(sector.cost)
        })
    }

    pub fn unlock(&mut self, id: &str) -> bool {
        let Some(index) = self.map.sector_index_by_id(id) else {
            return false;
        };
        if !self.can_unlock(id) {
            return false;
        }
        self.state.survey_points -= u16::from(self.map.sectors[index].cost);
        self.state.unlocked.push(id.to_owned());
        self.held |= 1 << index;
        true
    }

    pub fn reveal(&mut self, point: Point, radius: f64) -> usize {
        if !point.is_finite() || !radius.is_finite() || radius <= 0.0 {
            return 0;
        }
        let mut added = 0;
        self.map.for_each_cell_near(point, radius, |i, _| {
            let cell = &self.map.cells[i];
            let Some(sector) = cell.kind.sector_index() else {
                return;
            };
            if self.held & (1 << sector) != 0 && self.state.revealed.insert(cell.id) {
                self.surveyed_counts[sector] += 1;
                added += 1;
            }
        });
        added
    }

    pub fn surveyed(&self, sector: &str) -> f64 {
        self.map.sector_index_by_id(sector).map_or(0.0, |i| {
            self.surveyed_counts[i] as f64 / self.map.sectors[i].cells.len() as f64
        })
    }

    /// Reuse the document ID if the archive write needs to be retried.
    pub fn prepare_new_cycle(&mut self, new_document: Id) -> Option<CycleSnapshot> {
        if self.held != self.map.all_sectors_mask || self.state.cycle >= MAX_CYCLE {
            return None;
        }
        Some(CycleSnapshot {
            cycle: self.state.cycle,
            document: *self.state.archive_document.get_or_insert(new_document),
            assignments: self
                .state
                .assignments
                .iter()
                .filter(|a| a.is_cleared())
                .cloned()
                .collect(),
        })
    }

    /// Only call after the host successfully archived this exact snapshot.
    pub fn commit_new_cycle(&mut self, snapshot: &CycleSnapshot, category: Option<Id>) -> bool {
        if snapshot.cycle != self.state.cycle
            || Some(snapshot.document) != self.state.archive_document
            || self.state.cycle >= MAX_CYCLE
        {
            return false;
        }
        let archived: HashSet<_> = snapshot.assignments.iter().map(|a| a.id).collect();
        self.state.assignments.retain(|a| !archived.contains(&a.id));
        self.state.cycle += 1;
        self.state.unlocked.clear();
        self.state.revealed.clear();
        self.state.home = None;
        self.state.survey_points = 0;
        self.state.archive_document = None;
        self.state.archive_category = category.or(self.state.archive_category);
        self.held = 0;
        self.surveyed_counts.fill(0);
        true
    }

    fn held_assignment(&self, id: Id) -> Option<usize> {
        self.state
            .assignments
            .iter()
            .position(|a| a.id == id && self.is_held(&a.sector))
    }

    pub fn move_operation(&mut self, assignment: Id, id: Id, target: DropIntent) -> bool {
        let Some(a) = self.held_assignment(assignment) else {
            return false;
        };
        move_operation(&mut self.state.assignments[a].operations, id, target)
    }

    pub fn can_edit(&self, assignment: Id, id: Id) -> bool {
        let Some(a) = self.held_assignment(assignment) else {
            return false;
        };
        let ops = &self.state.assignments[a].operations;
        ops.iter()
            .position(|op| op.id == id)
            .is_some_and(|i| editable(ops, i))
    }

    pub fn edit_checklist(
        &mut self,
        assignment: Id,
        id: Id,
        edit: ChecklistEdit,
        now: Stamp,
    ) -> Vec<Event> {
        let Some(a) = self.held_assignment(assignment) else {
            return vec![];
        };
        let assignment = &mut self.state.assignments[a];
        let Some(i) = assignment.operations.iter().position(|op| op.id == id) else {
            return vec![];
        };
        if !editable(&assignment.operations, i) || !valid_time(now) {
            return vec![];
        }
        let op = &mut assignment.operations[i];
        let was = op.is_cleared();
        match edit {
            ChecklistEdit::Add(text)
                if text::valid(&text, MAX_ITEM_TEXT) && op.checklist.len() < MAX_ITEMS =>
            {
                if was && op.checklist.is_empty() {
                    op.marked_cleared = false;
                }
                op.checklist.push(Item {
                    text,
                    done: false,
                    at: None,
                });
            }
            ChecklistEdit::Remove(item) if item < op.checklist.len() => {
                op.checklist.remove(item);
            }
            ChecklistEdit::Toggle(None) if op.checklist.is_empty() => {
                op.marked_cleared = !op.marked_cleared;
            }
            ChecklistEdit::Toggle(Some(item)) if item < op.checklist.len() => {
                let entry = &mut op.checklist[item];
                entry.done = !entry.done;
                entry.at = entry.done.then_some(now);
            }
            _ => return vec![],
        }
        let cleared = op.is_cleared();
        if cleared == was {
            return vec![];
        }
        op.cleared_at = cleared.then_some(now);
        if !cleared {
            assignment.cleared = None;
            return vec![];
        }
        let on_time = now.day <= assignment.deadline;
        let position = op.position;
        let assignment_id = assignment.id;
        let all = assignment.is_cleared();
        let surveyed = position.map_or(0, |p| {
            self.reveal(self.map.world_point(p), 1.6 * self.map.cell_width())
        });
        let mut events = vec![Event::OperationCleared {
            assignment: assignment_id,
            operation: id,
            surveyed,
            on_time,
        }];
        if all {
            events.push(self.clear_assignment(a, now));
        }
        events
    }

    pub fn delete_operation(&mut self, assignment: Id, id: Id) -> Vec<Event> {
        let Some(a) = self.held_assignment(assignment) else {
            return vec![];
        };
        let entry = &mut self.state.assignments[a];
        let Some(index) = entry.operations.iter().position(|op| op.id == id) else {
            return vec![];
        };
        let removed = entry.operations.remove(index);
        if entry.operations.is_empty() {
            self.state.assignments.remove(a);
            return vec![];
        }
        for op in &mut entry.operations {
            if op.under == Some(id) {
                op.under = removed.under;
            }
        }
        // A validated assignment keeps distinct IDs after deletion.
        let _ = normalize(&mut entry.operations);
        if !entry.is_cleared() {
            entry.cleared = None;
        } else if entry.cleared.is_none() {
            let latest = entry
                .operations
                .iter()
                .filter_map(|op| op.cleared_at)
                .max_by(|a, b| a.instant.total_cmp(&b.instant));
            if let Some(stamp) = latest {
                return vec![self.clear_assignment(a, stamp)];
            }
        }
        vec![]
    }

    fn clear_assignment(&mut self, index: usize, at: Stamp) -> Event {
        let assignment = &mut self.state.assignments[index];
        let id = assignment.id;
        let on_time = at.day <= assignment.deadline;
        assignment.cleared = Some(at);
        let mut points = 0;
        if !assignment.points_awarded {
            points = if on_time { 2 } else { 1 };
            self.state.survey_points = (self.state.survey_points + points).min(MAX_SURVEY_POINTS);
            assignment.points_awarded = true;
            let spots: Vec<_> = assignment
                .operations
                .iter()
                .filter_map(|op| op.position)
                .collect();
            for p in spots {
                self.reveal(self.map.world_point(p), 2.4 * self.map.cell_width());
            }
        }
        Event::AssignmentCleared {
            assignment: id,
            on_time,
            points,
        }
    }

    pub fn place_missing(&mut self) -> Result<(), Status> {
        for a in &mut self.state.assignments {
            if self
                .map
                .sector_index_by_id(&a.sector)
                .is_some_and(|i| self.held & (1 << i) != 0)
                && a.operations.iter().any(|op| op.position.is_none())
            {
                place(self.map, &a.sector, a.id, &mut a.operations)?;
            }
        }
        Ok(())
    }
}
