use super::*;
use crate::terra_map::TEST_MAP;

const TODAY: Stamp = Stamp {
    instant: 12345.0,
    day: 10,
};
const ASSIGNMENT: Id = [0xff; 16];
fn id(c: u8) -> Id {
    [c; 16]
}

fn operations(spec: &str) -> Vec<Operation> {
    let mut host = None;
    spec.split_whitespace()
        .enumerate()
        .map(|(i, name)| {
            let title = name.trim_start_matches('>');
            let mut op = Operation::new(id(title.as_bytes()[0]), i, title.into());
            if name.starts_with('>') {
                op.under = host;
            } else {
                host = Some(op.id);
            }
            op
        })
        .collect()
}

fn assignment(spec: &str) -> Assignment {
    Assignment {
        id: ASSIGNMENT,
        code: "QR".into(),
        title: "Survey".into(),
        codename: "Rim".into(),
        sector: "yan".into(),
        created: TODAY,
        deadline: TODAY.day,
        cleared: None,
        points_awarded: false,
        pin: None,
        operations: operations(spec),
    }
}

#[test]
fn assignment_order_and_locks_match_the_mac() {
    let mut a = assignment("P >Q >R S");
    a.operations[2].under = Some(id(b'Q'));
    normalize(&mut a.operations).unwrap();
    assert_eq!(a.operations, operations("P >Q >R S"));
    assert_eq!(a.label(id(b'R')), "QR-1-2");
    assert_eq!(a.label(id(b'S')), "QR-2");
    a.operations[0].marked_cleared = true;
    a.operations[0].cleared_at = Some(TODAY);
    for done in [true, true, false] {
        a.operations[1].checklist.push(Item {
            text: "Check".into(),
            done,
            at: done.then_some(TODAY),
        });
    }
    let result = summary(&a.operations, TODAY.day, TODAY.day + 1);
    assert_eq!(result.status, Stage::Overdue);
    assert_eq!(result.progress, 3.0 / 6.0);
    assert_eq!(result.rows[0].stars, [true; 4]);
    assert_eq!(result.rows[1].stars, [true, true, false, false]);
    assert_eq!(result.rows[2].status, Stage::Locked);
    assert_eq!(result.rows[3].predecessor, Some(0));
    assert_eq!(result.rows[3].status, Stage::Overdue);
    let mut duplicate = operations("A A");
    assert!(normalize(&mut duplicate).is_err());
}

#[test]
fn drop_uses_the_previous_branch_intent_and_moves_descendants_together() {
    for (input, source, target, shift, expected) in [
        ("A B C D", 3, Some(1), 0., "A D B C"),
        ("A B C D", 0, Some(2), 0., "B C A D"),
        ("A B C D", 2, None, 30., "A B >C D"),
        ("A >C >E B D", 4, Some(1), 30., "A >C >D >E B"),
        ("A >C B D", 1, None, -20., "A C B D"),
        ("A >X >Y B D", 0, Some(3), 30., "B >A >X >Y D"),
    ] {
        let mut ops = operations(input);
        let intent = drop_intent(&ops, source, target, shift, 0.5, None).unwrap();
        let id = ops[source].id;
        assert!(move_operation(&mut ops, id, intent));
        assert_eq!(ops, operations(expected));
    }
    let ops = operations("A B C");
    let into = drop_intent(&ops, 2, None, 23., 0.5, None);
    assert!(into.is_some());
    assert_eq!(drop_intent(&ops, 2, None, 18., 0.5, into), into);
    assert_eq!(drop_intent(&ops, 2, None, 13., 0.5, into), None);
    assert_eq!(
        drop_intent(&operations("A >X B"), 0, Some(1), 30., 0.5, None),
        None
    );
}

#[test]
fn placement_matches_the_swift_seed_and_preserves_dragged_spots() {
    let uuid = 0x0f8e2a6c_3b1d_4e5f_9a7b_1c2d3e4f5a6bu128.to_be_bytes();
    let mut random = assignments::SeededRandom::for_id(uuid);
    assert_eq!(random.0, 2050217021);
    assert_eq!(
        [random.next(), random.next(), random.next()],
        [0.50573536939919, 0.8551838763523847, 0.06331383506767452]
    );
    for sector in ["yan", "kazdel", "aegir"] {
        let mut ops = operations("A >B C D E F");
        let mut again = ops.clone();
        place(&TEST_MAP, sector, uuid, &mut ops).unwrap();
        place(&TEST_MAP, sector, uuid, &mut again).unwrap();
        assert!(ops.iter().all(|op| op.position.is_some()));
        assert_eq!(ops, again);
        let existing = ops[2].position;
        ops[0].position = None;
        place(&TEST_MAP, sector, uuid, &mut ops).unwrap();
        assert_eq!(ops[2].position, existing);
    }
}

#[test]
fn locked_rows_award_nothing_and_a_repeat_clear_never_pays_twice() {
    let mut state = State::default();
    state.assignments.push(assignment("A B"));
    let mut progress = Progress::new(&TEST_MAP, state).unwrap();
    let toggle = |p: &mut Progress<'_>, c| {
        p.edit_checklist(ASSIGNMENT, id(c), ChecklistEdit::Toggle(None), TODAY)
    };
    assert!(toggle(&mut progress, b'A').is_empty());
    assert!(progress.start("yan"));
    progress.place_missing().unwrap();
    assert!(toggle(&mut progress, b'B').is_empty());
    assert_eq!(toggle(&mut progress, b'A').len(), 1);
    let events = toggle(&mut progress, b'B');
    assert!(matches!(
        events.as_slice(),
        [
            Event::OperationCleared { .. },
            Event::AssignmentCleared {
                points: 2,
                on_time: true,
                ..
            }
        ]
    ));
    assert!(progress.surveyed("yan") > 0.0);
    assert!(toggle(&mut progress, b'A').is_empty());
    assert!(progress.can_edit(ASSIGNMENT, id(b'B')));
    let events = toggle(&mut progress, b'A');
    assert!(matches!(
        events.last(),
        Some(Event::AssignmentCleared { points: 0, .. })
    ));
    assert_eq!(progress.state().survey_points, 2);
    progress.edit_checklist(
        ASSIGNMENT,
        id(b'A'),
        ChecklistEdit::Add("New".into()),
        TODAY,
    );
    progress.edit_checklist(ASSIGNMENT, id(b'A'), ChecklistEdit::Remove(0), TODAY);
    assert!(!progress.state().assignments[0].is_cleared());
    assert!(progress.state().is_valid());
}

#[test]
fn archived_cycle_retries_are_idempotent_and_unfinished_rows_wait_for_home() {
    let mut state = State::default();
    state.unlocked = TEST_MAP.sectors.iter().map(|s| s.id.clone()).collect();
    state.assignments.push(assignment("A"));
    let mut open = assignment("B");
    open.id = id(b'Q');
    state.assignments.push(open);
    let mut progress = Progress::new(&TEST_MAP, state).unwrap();
    progress.edit_checklist(ASSIGNMENT, id(b'A'), ChecklistEdit::Toggle(None), TODAY);
    let snapshot = progress.prepare_new_cycle(id(1)).unwrap();
    assert_eq!(progress.prepare_new_cycle(id(2)), Some(snapshot.clone()));
    assert_eq!(snapshot.assignments.len(), 1);
    assert!(progress.commit_new_cycle(&snapshot, Some(id(3))));
    assert!(!progress.commit_new_cycle(&snapshot, None));
    assert_eq!(progress.state().cycle, 2);
    assert_eq!(progress.state().survey_points, 0);
    assert_eq!(progress.state().assignments.len(), 1);
    assert!(!progress.can_edit(id(b'Q'), id(b'B')));
    assert!(progress.start("kazdel"));
    assert!(progress.can_edit(id(b'Q'), id(b'B')));
}

fn clusters(s: &str) -> Vec<&str> {
    s.char_indices()
        .map(|(i, c)| &s[i..i + c.len_utf8()])
        .collect()
}

#[test]
fn text_obeys_language_boundaries_redaction_and_briefing_clock() {
    assert_eq!(codename("東京都庁舎展望台見学会へ"), "東京");
    assert_eq!(codename("AB한국語"), "한국");
    assert_eq!(sanitized(&["a", "👨‍👨‍👧", "b"], 3), "a");
    let words = briefing::Words {
        operation: "OPERATION",
        codename: "東京",
        title: "Hidden",
        chinese: true,
        redacted: false,
    };
    let lines = briefing::title_lines(words, clusters);
    assert_eq!(
        (lines[0].text.as_str(), lines[1].text.as_str()),
        ("東", "京")
    );
    assert_eq!((lines[0].x, lines[1].x), (210., 640.));
    let hidden = briefing::title_lines(
        briefing::Words {
            redacted: true,
            ..words
        },
        clusters,
    );
    assert_eq!(hidden[0].text, "OPERATION");
    assert_eq!(hidden[1].x, 425.);
    assert_eq!(briefing::tag(&["Private"], true), None);
    assert_eq!(
        briefing::wrap(&clusters("House by river"), 9., &[]),
        ["House by", "river"]
    );
    assert_eq!(
        briefing::wrap(&clusters("地図の探索"), 9., &[(2, "の"), (3, "探索")]),
        ["地図の", "探索"]
    );
    let t = briefing::timing(3.7, 2).unwrap();
    assert!(!t.title_visible);
    assert_eq!(t.tile_reveal, 1.);
    assert!(t.sites[0].is_some() && t.sites[1].is_none());
    assert_eq!(t.overview, briefing::OPENING + 2. * briefing::SHOT);
    assert!(briefing::timing(f64::NAN, 1).is_none());
}
