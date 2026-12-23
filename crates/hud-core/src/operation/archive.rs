//! WorldMap/operations.json, the Mac Codable archive. A command is one atomic
//! edit, with UUIDs, absolute times and local civil days supplied by the host.
//! Parsing, enumeration and allocation happen only at load and at edits.
use super::*;
use crate::operation_codes::OperationCodeTable;
use crate::terra_map::TerraMap;
use crate::Status;
use serde_json::{json, Value};
use std::collections::BTreeSet;

type Result<T> = std::result::Result<T, Status>;
const INVALID: Status = Status::InvalidData;

fn require(ok: bool) -> Result<()> {
    ok.then_some(()).ok_or(INVALID)
}

fn string(v: &Value) -> Result<String> {
    v.as_str().map(str::to_owned).ok_or(INVALID)
}

fn number<T: TryFrom<u64>>(v: &Value) -> Result<T> {
    v.as_u64().and_then(|n| n.try_into().ok()).ok_or(INVALID)
}

fn array(v: &Value, maximum: usize) -> Result<&[Value]> {
    v.as_array()
        .filter(|items| items.len() <= maximum)
        .map(Vec::as_slice)
        .ok_or(INVALID)
}

fn optional<T>(v: &Value, read: impl FnOnce(&Value) -> Result<T>) -> Result<Option<T>> {
    (!v.is_null()).then(|| read(v)).transpose()
}

fn uuid(v: &Value) -> Result<Id> {
    let bytes = v.as_str().ok_or(INVALID)?.as_bytes();
    require(bytes.len() == 36)?;
    let mut out = [0u8; 16];
    let mut at = 0;
    for (i, b) in out.iter_mut().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            require(bytes[at] == b'-')?;
            at += 1;
        }
        let digit = |byte: u8| (byte as char).to_digit(16).ok_or(INVALID);
        *b = (digit(bytes[at])? * 16 + digit(bytes[at + 1])?) as u8;
        at += 2;
    }
    Ok(out)
}

fn key(id: Id) -> String {
    use std::fmt::Write;
    let mut result = String::with_capacity(36);
    for (i, b) in id.iter().enumerate() {
        if matches!(i, 4 | 6 | 8 | 10) {
            result.push('-');
        }
        let _ = write!(result, "{b:02X}");
    }
    result
}

fn day(v: &Value) -> Result<Day> {
    let y: i32 = number(&v["year"])?;
    let m: i32 = number(&v["month"])?;
    let d: i32 = number(&v["day"])?;
    let length = match m {
        2 => 28 + i32::from(y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)),
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    require((1900..=9999).contains(&y) && (1..=12).contains(&m) && (1..=length).contains(&d))?;
    Ok(y * 10000 + m * 100 + d)
}

fn point(v: &Value) -> Result<Point> {
    Ok(Point::new(
        v["x"].as_f64().ok_or(INVALID)?,
        v["y"].as_f64().ok_or(INVALID)?,
    ))
}

fn stamp(v: &Value) -> Result<Stamp> {
    Ok(Stamp {
        instant: v.as_f64().ok_or(INVALID)?,
        day: 0,
    })
}

fn operation(v: &Value, days: &Value) -> Result<Operation> {
    let id = uuid(&v["id"])?;
    let mut cleared_at = optional(&v["clearedAt"], stamp)?;
    if let Some(at) = &mut cleared_at {
        // The civil date of an imported timestamp changes with the host zone.
        at.day = day(&days[key(id)])?;
    }
    let seconds = v["focusSeconds"].as_f64().ok_or(INVALID)?;
    require(seconds.fract() == 0.0)?;
    let mut checklist = Vec::new();
    for item in array(&v["checklist"], MAX_ITEMS)? {
        checklist.push(Item {
            text: string(&item["text"])?,
            done: item["done"].as_bool().ok_or(INVALID)?,
            at: optional(&item["at"], stamp)?,
        });
    }
    Ok(Operation {
        id,
        seq: number(&v["seq"])?,
        under: optional(&v["under"], uuid)?,
        title: string(&v["title"])?,
        focus_seconds: seconds as u32,
        marked_cleared: v["markedCleared"].as_bool().ok_or(INVALID)?,
        cleared_at,
        position: optional(&v["position"], point)?,
        checklist,
    })
}

fn decode(v: &Value, days: &Value) -> Result<State> {
    let progress = &v["progress"];
    let mut revealed = BTreeSet::new();
    for item in array(&progress["revealed"], crate::terra_map::MAXIMUM_CELLS)? {
        require(revealed.insert(number(item)?))?;
    }
    let mut assignments = Vec::new();
    for a in array(&v["assignments"], MAX_ASSIGNMENTS)? {
        assignments.push(Assignment {
            id: uuid(&a["id"])?,
            code: string(&a["code"])?,
            title: string(&a["title"])?,
            codename: string(&a["codename"])?,
            sector: string(&a["sector"])?,
            deadline: day(&a["deadline"])?,
            created: stamp(&a["created"])?,
            cleared: optional(&a["cleared"], stamp)?,
            points_awarded: a["pointsAwarded"].as_bool().ok_or(INVALID)?,
            pin: optional(&a["pin"], point)?,
            operations: array(&a["operations"], MAX_OPERATIONS)?
                .iter()
                .map(|op| operation(op, days))
                .collect::<Result<_>>()?,
        });
    }
    Ok(State {
        version: number(&v["version"])?,
        cycle: number(&progress["cycle"])?,
        survey_points: number(&progress["surveyPoints"])?,
        unlocked: array(&progress["unlocked"], crate::terra_map::MAXIMUM_SECTORS)?
            .iter()
            .map(string)
            .collect::<Result<_>>()?,
        revealed,
        home: optional(&progress["home"], string)?,
        archive_category: optional(&progress["archiveCategoryID"], uuid)?,
        archive_document: optional(&progress["archiveDocumentID"], uuid)?,
        assignments,
    })
}

fn position(p: Point) -> Value {
    json!({"x":p.x, "y":p.y})
}

fn encode(state: &State, today: Day) -> Value {
    let mut assignments = Vec::new();
    let mut scores = Vec::new();
    for a in &state.assignments {
        let rating = summary(&a.operations, a.deadline, today);
        let mut entries = Vec::new();
        let mut rows = Vec::new();
        for (op, row) in a.operations.iter().zip(rating.rows) {
            let items: Vec<_> = op
                .checklist
                .iter()
                .map(|i| {
                    json!({
                        "text":i.text,"done":i.done,"at":i.at.map(|s| s.instant)
                    })
                })
                .collect();
            entries.push(json!({
                "id":key(op.id),"seq":op.seq,"under":op.under.map(key),"title":op.title,
                "focusSeconds":op.focus_seconds,"markedCleared":op.marked_cleared,
                "clearedAt":op.cleared_at.map(|s| s.instant),"position":op.position.map(position),
                "checklist":items
            }));
            let timing =
                briefing::timing(0.0, op.checklist.len().max(1)).expect("validated checklist size");
            rows.push(json!({
                "briefing":{"opening":briefing::OPENING,"shot":briefing::SHOT,
                            "overview":timing.overview,"end":timing.end},
                "status":row.status as u8, "progress":row.progress, "stars":row.stars,
                "predecessor":row.predecessor, "label":a.label(op.id)
            }));
        }
        let d = a.deadline;
        assignments.push(json!({
            "id":key(a.id),"title":a.title,"sector":a.sector,"code":a.code,"codename":a.codename,
            "created":a.created.instant,"cleared":a.cleared.map(|s| s.instant),
            "pointsAwarded":a.points_awarded,"pin":a.pin.map(position),"operations":entries,
            "deadline":{"year":d/10000,"month":d/100%100,"day":d%100}
        }));
        scores.push(json!({"status":rating.status as u8,"progress":rating.progress,"rows":rows}));
    }
    json!({
        "archive":{"version":state.version,"progress":{
            "cycle":state.cycle,"surveyPoints":state.survey_points,"unlocked":state.unlocked,
            "revealed":state.revealed,"home":state.home,"archiveCategoryID":state.archive_category.map(key),
            "archiveDocumentID":state.archive_document.map(key)
        },"assignments":assignments},
        "scores":scores
    })
}

// Title edits are bounded on input. State::is_valid checks the same scalar
// limits as the Mac after trimming and refuses a malformed import wholesale.
fn edit(map: &TerraMap, source: State, c: &Value, codes: &[u8], now: Stamp) -> Result<State> {
    let mut p = Progress::new(map, source)?;
    let verb = c["verb"].as_str().ok_or(INVALID)?;
    let text = || -> Result<String> { Ok(c["text"].as_str().ok_or(INVALID)?.trim().to_owned()) };
    match verb {
        "load" => (),
        "prepareCycle" => {
            p.prepare_new_cycle(uuid(&c["document"])?).ok_or(INVALID)?;
        }
        "commitCycle" => {
            let document = uuid(&c["document"])?;
            require(p.state().archive_document == Some(document))?;
            let snapshot = p.prepare_new_cycle(document).ok_or(INVALID)?;
            let category = optional(&c["category"], uuid)?;
            require(snapshot.assignments.is_empty() || category.is_some())?;
            require(p.commit_new_cycle(&snapshot, category))?;
        }
        "start" => require(p.start(&string(&c["sector"])?))?,
        "unlock" => require(p.unlock(&string(&c["sector"])?))?,
        "home" => {
            let id = string(&c["sector"])?;
            require(p.is_held(&id))?;
            p.set_home(&id);
        }
        "create" => {
            let sector = string(&c["sector"])?;
            require(p.is_held(&sector) && p.state().assignments.len() < MAX_ASSIGNMENTS)?;
            let table = OperationCodeTable::decode(codes)?;
            let title = text()?;
            let code = assignment_code(&title, &table, &[], |_| None);
            // One ESTABLISH press saves the whole ordered draft. Older
            // hosts supply only the assignment title and one fallback UUID.
            let mut operations = Vec::new();
            if !c["operations"].is_null() {
                for item in array(&c["operations"], MAX_OPERATIONS)? {
                    let name = item["title"].as_str().ok_or(INVALID)?.trim();
                    if !name.is_empty() {
                        operations.push(Operation::new(
                            uuid(&item["id"])?,
                            operations.len(),
                            name.to_owned(),
                        ));
                    }
                }
            }
            if operations.is_empty() {
                operations.push(Operation::new(uuid(&c["operation"])?, 0, title.clone()));
            }
            let a = Assignment {
                id: uuid(&c["assignment"])?,
                code: String::from_utf8(code.to_vec()).map_err(|_| INVALID)?,
                title,
                codename: codename(c["codename"].as_str().unwrap_or("")),
                sector,
                deadline: day(&c["deadline"])?,
                created: now,
                cleared: None,
                points_awarded: false,
                pin: None,
                operations,
            };
            let mut state = p.into_state();
            state.assignments.push(a);
            p = Progress::new(map, state)?;
        }
        _ => {
            let id = uuid(&c["assignment"])?;
            let index = p
                .state()
                .assignments
                .iter()
                .position(|a| a.id == id && p.is_held(&a.sector))
                .ok_or(INVALID)?;
            let op = optional(&c["operation"], uuid)?;
            match verb {
                "toggle" | "addItem" | "removeItem" => {
                    let op = op.ok_or(INVALID)?;
                    let item = optional(&c["item"], number::<usize>)?;
                    let n = p.state().assignments[index]
                        .operations
                        .iter()
                        .find(|o| o.id == op)
                        .ok_or(INVALID)?
                        .checklist
                        .len();
                    require(p.can_edit(id, op))?;
                    let change = match verb {
                        "addItem" if n < MAX_ITEMS => ChecklistEdit::Add(text()?),
                        "removeItem" if item.is_some_and(|i| i < n) => {
                            ChecklistEdit::Remove(item.ok_or(INVALID)?)
                        }
                        "toggle" if item.map_or(n == 0, |i| i < n) => ChecklistEdit::Toggle(item),
                        _ => return Err(INVALID),
                    };
                    p.edit_checklist(id, op, change, now);
                }
                "delete" if op.is_some() => {
                    let op = op.ok_or(INVALID)?;
                    require(
                        p.state().assignments[index]
                            .operations
                            .iter()
                            .any(|o| o.id == op),
                    )?;
                    p.delete_operation(id, op);
                }
                "before" | "after" | "branch" => {
                    let target = uuid(&c["target"])?;
                    let mode = match verb {
                        "before" => MoveMode::Before,
                        "after" => MoveMode::After,
                        _ => MoveMode::Branch,
                    };
                    require(p.move_operation(id, op.ok_or(INVALID)?, DropIntent { target, mode }))?;
                }
                _ => {
                    let mut state = p.into_state();
                    let a = &mut state.assignments[index];
                    match verb {
                        "delete" => {
                            state.assignments.remove(index);
                        }
                        "addOperation" => {
                            require(a.operations.len() < MAX_OPERATIONS)?;
                            a.operations.push(Operation::new(
                                op.ok_or(INVALID)?,
                                a.operations.len(),
                                text()?,
                            ));
                            a.cleared = None;
                        }
                        "deadline" => a.deadline = day(&c["deadline"])?,
                        "moveMark" => {
                            // Take the exact preview point in stored world units. A
                            // pin is independent of the operations it represents.
                            let destination = point(&c["point"])?;
                            let sector = map.sector_index_by_id(&a.sector).ok_or(INVALID)?;
                            require(crate::terra_camera::clearing_contains(
                                map,
                                sector,
                                destination,
                            ))?;
                            let spot = Some(map.normalised(destination));
                            if let Some(id) = op {
                                let current = a
                                    .operations
                                    .iter_mut()
                                    .find(|o| o.id == id)
                                    .ok_or(INVALID)?;
                                current.position = spot;
                            } else {
                                a.pin = spot;
                            }
                        }
                        "codename" => a.codename = codename(&text()?),
                        "rename" if op.is_none() => {
                            a.title = text()?;
                            if let Some(name) = c["codename"].as_str() {
                                a.codename = codename(name);
                            }
                            if !c["deadline"].is_null() {
                                a.deadline = day(&c["deadline"])?;
                            }
                        }
                        "rename" | "focus" => {
                            let current = a
                                .operations
                                .iter_mut()
                                .find(|o| Some(o.id) == op)
                                .ok_or(INVALID)?;
                            if verb == "rename" {
                                current.title = text()?;
                            }
                            // A Mac-style operation edit saves both fields in one
                            // transaction. Older rename commands omit the duration.
                            if verb == "focus" || c.get("seconds").is_some() {
                                current.focus_seconds = number(&c["seconds"])?;
                            }
                        }
                        _ => return Err(INVALID),
                    }
                    p = Progress::new(map, state)?;
                }
            }
        }
    }
    p.place_missing()?;
    require(p.state().is_valid())?;
    Ok(p.into_state())
}

/// All edits consume a Mac archive and return a new archive plus ephemeral
/// scores. An absent file is indicated by zero bytes, never malformed JSON.
pub fn apply(map: &TerraMap, bytes: &[u8], command: &[u8], codes: &[u8]) -> Result<Vec<u8>> {
    require(bytes.len() <= MAX_FILE_BYTES && command.len() <= MAX_FILE_BYTES)?;
    let c: Value = serde_json::from_slice(command).map_err(|_| INVALID)?;
    let now = Stamp {
        instant: c["now"].as_f64().ok_or(INVALID)?,
        day: day(&c["today"])?,
    };
    let state = if bytes.is_empty() {
        State::default()
    } else {
        decode(
            &serde_json::from_slice(bytes).map_err(|_| INVALID)?,
            &c["days"],
        )?
    };
    let state = edit(map, state, &c, codes, now)?;
    let document = encode(&state, now.day);
    require(
        serde_json::to_vec(&document["archive"])
            .map_err(|_| INVALID)?
            .len()
            <= MAX_FILE_BYTES,
    )?;
    serde_json::to_vec(&document).map_err(|_| INVALID)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::terra_map::TEST_MAP;

    fn run(state: &Value, mut edit: Value) -> Result<Value> {
        let codes = include_bytes!("../../../../Resources/WorldMap/OperationCodes.bin");
        edit["now"] = json!(811000000.);
        edit["today"] = json!({"year":2026,"month":12,"day":23});
        edit["days"] = json!({"00000000-0000-0000-0000-000000000002":edit["today"]});
        let bytes = if state.is_null() {
            vec![]
        } else {
            serde_json::to_vec(state).unwrap()
        };
        let out = apply(
            &TEST_MAP,
            &bytes,
            &serde_json::to_vec(&edit).unwrap(),
            codes,
        )?;
        Ok(serde_json::from_slice(&out).unwrap())
    }

    #[test]
    fn win_archive_saves_draft_in_one_edit() {
        let sector = &TEST_MAP.sectors[0].id;
        let start = run(&Value::Null, json!({"verb":"start","sector":sector})).unwrap();
        let mut draft = json!({
            "verb":"create","text":"Plan","sector":sector,
            "assignment":"00000000-0000-0000-0000-000000000001",
            "operation":"00000000-0000-0000-0000-000000000002",
            "deadline":{"year":2026,"month":12,"day":30},
            "operations":[
                {"id":"00000000-0000-0000-0000-000000000003","title":" Start "},
                {"title":"   "},
                {"id":"00000000-0000-0000-0000-000000000004","title":"Finish"}
            ]
        });
        let made = run(&start["archive"], draft.clone()).unwrap();
        let ops = &made["archive"]["assignments"][0]["operations"];
        assert_eq!(ops.as_array().unwrap().len(), 2);
        assert_eq!(ops[0]["title"], "Start");
        assert_eq!(ops[1]["seq"], 1);
        draft["operations"][2]["id"] = json!("bad");
        assert!(run(&start["archive"], draft.clone()).is_err());
        draft["operations"] = json!([]);
        let fallback = run(&start["archive"], draft).unwrap();
        assert_eq!(
            fallback["archive"]["assignments"][0]["operations"][0]["title"],
            "Plan"
        );
    }

    #[test]
    fn operation_edit_preserves_legacy_title_only_commands() {
        let sector = &TEST_MAP.sectors[0].id;
        let start = run(&Value::Null, json!({"verb":"start","sector":sector})).unwrap();
        let mut edit = json!({
            "verb":"create","text":"Plan","sector":sector,
            "assignment":"00000000-0000-0000-0000-000000000001",
            "operation":"00000000-0000-0000-0000-000000000002",
            "deadline":{"year":2026,"month":12,"day":30}
        });
        let made = run(&start["archive"], edit.clone()).unwrap();
        edit["verb"] = json!("rename");
        edit["text"] = json!("Draft");
        edit["seconds"] = json!(0);
        assert!(run(&made["archive"], edit.clone()).is_err());
        edit["seconds"] = json!(1501);
        let saved = run(&made["archive"], edit.clone()).unwrap();
        let op = &saved["archive"]["assignments"][0]["operations"][0];
        assert_eq!(op["title"], "Draft");
        assert_eq!(op["focusSeconds"], 1501);
        edit.as_object_mut().unwrap().remove("seconds");
        edit["text"] = json!("Review");
        let legacy = run(&saved["archive"], edit).unwrap();
        let next = &legacy["archive"]["assignments"][0]["operations"][0];
        assert_eq!(next["title"], "Review");
        assert_eq!(next["focusSeconds"], 1501);
    }

    #[test]
    fn win_archive_pin_and_tag_move_independently() {
        let sector = &TEST_MAP.sectors[0];
        let start = run(&Value::Null, json!({"verb":"start","sector":sector.id})).unwrap();
        let assignment = "00000000-0000-0000-0000-000000000001";
        let operation = "00000000-0000-0000-0000-000000000002";
        let made = run(
            &start["archive"],
            json!({
                "verb":"create","text":"Map test","sector":sector.id,"assignment":assignment,
                "operation":operation,"deadline":{"year":2026,"month":12,"day":30}
            }),
        )
        .unwrap();
        let first = &made["archive"]["assignments"][0]["operations"][0]["position"];
        let to = TEST_MAP.cells[sector.cells[0] as usize].position;
        let mut moving = json!({"verb":"moveMark","assignment":assignment,"point":position(to)});
        let pin = run(&made["archive"], moving.clone()).unwrap();
        let after = &pin["archive"]["assignments"][0];
        assert_eq!(&after["operations"][0]["position"], first);
        assert!(after["pin"].is_object());
        moving["operation"] = json!(operation);
        let tag = run(&pin["archive"], moving.clone()).unwrap();
        let next = &tag["archive"]["assignments"][0];
        assert_eq!(next["pin"], after["pin"]);
        assert_eq!(next["operations"][0]["position"], next["pin"]);
        moving["point"] = json!({"x":-9999.0,"y":0.0});
        assert!(run(&tag["archive"], moving).is_err());
    }

    #[test]
    fn win_archive_start_assign_edit_reload_and_no_double_award() {
        let sector = &TEST_MAP.sectors[0].id;
        let start = json!({"verb":"start","sector":sector});
        let state = run(&Value::Null, start.clone()).unwrap();
        assert!(run(&state["archive"], start).is_err());
        let mut request = json!({
            "verb":"create","text":"One Project","sector":sector,
            "deadline":{"year":2026,"month":12,"day":30},
            "assignment":"00000000-0000-0000-0000-000000000001",
            "operation":"00000000-0000-0000-0000-000000000002"
        });
        let state = run(&state["archive"], request.clone()).unwrap();
        assert_eq!(state["scores"][0]["rows"][0]["label"], "OP-1");
        assert!(state["archive"]["assignments"][0]["operations"][0]["position"].is_object());
        request["verb"] = json!("addItem");
        request["text"] = json!("Ship");
        let mut next = run(&state["archive"], request.clone()).unwrap();
        request["verb"] = json!("toggle");
        request["item"] = json!(0);
        for fraction in [1., 0., 1.] {
            next = run(&next["archive"], request.clone()).unwrap();
            assert_eq!(next["scores"][0]["progress"], fraction);
            assert_eq!(next["archive"]["progress"]["surveyPoints"], 2);
        }
        let reload = json!({"verb":"load"});
        assert_eq!(run(&next["archive"], reload.clone()).unwrap(), next);
        next["archive"]["version"] = json!(2);
        assert!(run(&next["archive"], reload).is_err());
    }
}
