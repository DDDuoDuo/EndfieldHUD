//! Portable MapOperation rules. IDs and civil-day keys come from the host.
//! No file, calendar, typography, random source or presentation clock here.

pub mod archive;
mod assignments;
pub mod briefing;
mod progress;
#[cfg(test)]
mod tests;
mod text;

use crate::terra_map::Point;

pub use assignments::*;
pub use progress::*;
pub use text::{assignment_code, codename, sanitized};

/// UUID bytes in canonical text order. Day keys must sort chronologically
/// in the caller's time zone, including after a change of zone.
pub type Id = [u8; 16];
pub type Day = i32;
pub const FILE_VERSION: u32 = 1;
pub const MAX_FILE_BYTES: usize = 1024 * 1024;
pub const MAX_ASSIGNMENTS: usize = 64;
pub const MAX_OPERATIONS: usize = 8;
pub const MAX_ITEMS: usize = 3;
pub const MAX_TITLE: usize = 60;
pub const MAX_ITEM_TEXT: usize = 80;
pub const MAX_SURVEY_POINTS: u16 = 999;
pub const MAX_CYCLE: u16 = 999;
pub const FOCUS_PRESETS: [u32; 3] = [15 * 60, 25 * 60, 50 * 60];
pub const DEFAULT_DEADLINE_DAYS: i32 = 7;
pub const SAVE_MERGE_SECONDS: f64 = 0.3;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Stamp {
    pub instant: f64,
    pub day: Day,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Item {
    pub text: String,
    pub done: bool,
    pub at: Option<Stamp>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Operation {
    pub id: Id,
    pub seq: usize,
    pub under: Option<Id>,
    pub title: String,
    pub focus_seconds: u32,
    pub marked_cleared: bool,
    pub cleared_at: Option<Stamp>,
    pub position: Option<Point>,
    pub checklist: Vec<Item>,
}

impl Operation {
    pub fn new(id: Id, seq: usize, title: String) -> Self {
        Self {
            id,
            seq,
            under: None,
            title,
            focus_seconds: FOCUS_PRESETS[1],
            marked_cleared: false,
            cleared_at: None,
            position: None,
            checklist: Vec::new(),
        }
    }

    fn counts(&self) -> (usize, usize) {
        if self.checklist.is_empty() {
            (usize::from(self.marked_cleared), 1)
        } else {
            (
                self.checklist.iter().filter(|item| item.done).count(),
                self.checklist.len(),
            )
        }
    }

    pub fn is_cleared(&self) -> bool {
        let (done, all) = self.counts();
        done == all
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Assignment {
    pub id: Id,
    pub code: String,
    pub title: String,
    pub codename: String,
    pub sector: String,
    pub deadline: Day,
    pub created: Stamp,
    pub cleared: Option<Stamp>,
    pub points_awarded: bool,
    pub pin: Option<Point>,
    pub operations: Vec<Operation>,
}

impl Assignment {
    pub fn is_cleared(&self) -> bool {
        self.operations.iter().all(Operation::is_cleared)
    }

    pub fn label(&self, id: Id) -> String {
        let Some(index) = self.operations.iter().position(|op| op.id == id) else {
            return self.code.clone();
        };
        let (main, branch) = numbering(&self.operations, index);
        if branch == 0 {
            format!("{}-{main}", self.code)
        } else {
            format!("{}-{main}-{branch}", self.code)
        }
    }
}
