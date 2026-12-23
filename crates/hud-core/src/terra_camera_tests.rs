//! Terra camera contracts against the same map and fog as the app.

use crate::terra_camera::*;
use crate::terra_fog::TerraFogNoise;
use crate::terra_map::{Point, Rect, Size, TEST_MAP as MAP};
use crate::terra_metrics::{CENTRE, PLACE_SLACK};
use crate::terra_surface::{TerraEdge, TerraHoverGrid};
use std::sync::LazyLock;

static EDGE: LazyLock<TerraEdge> = LazyLock::new(|| TerraEdge::build(&MAP));
static HOVER: LazyLock<TerraHoverGrid> = LazyLock::new(|| TerraHoverGrid::build(&MAP));
static FLOOR: LazyLock<Rect> = LazyLock::new(|| {
    TerraFogNoise::decode(
        include_bytes!("../../../Resources/WorldMap/TerraFog.bin"),
        &MAP,
    )
    .expect("bundled TerraFog.bin")
    .world_rect()
});

fn close(actual: Point, expected: Point) {
    assert!(
        (actual - expected).length() < 1e-9,
        "{actual:?} vs {expected:?}"
    );
}

fn press(camera: TerraCamera) -> Drag {
    let start = camera.project(camera.center).unwrap().0;
    Drag {
        start,
        world: camera.center,
        camera,
        moved: false,
    }
}

#[test]
fn projection_and_keeping_round_trip_across_the_disc() {
    for is_flat in [false, true] {
        for zoom in [zoom_range(None).0, 1.0, zoom_range(None).1] {
            let camera = TerraCamera {
                zoom,
                is_flat,
                ..TerraCamera::OVERVIEW
            };
            let visible = camera.visible_world().unwrap();
            assert!(visible.contains_point(camera.center));
            for sector in &MAP.sectors {
                let world = sector.home;
                let Some((point, depth)) = camera.project(world) else {
                    continue;
                };
                assert!(depth > 0.0);
                close(camera.unproject(point).unwrap(), world);
            }
            for x in [0.0, SIDE / 4.0, SIDE / 2.0, SIDE] {
                for y in [0.0, SIDE / 2.0, SIDE] {
                    let point = Point::new(x, y);
                    let world = camera.unproject(point).unwrap();
                    let (shown, depth) = camera.project(world).unwrap();
                    close(shown, point);
                    if is_flat {
                        assert_eq!(depth, 1.0);
                    }
                    let moved = TerraCamera::keeping(world, point, zoom * 1.35, is_flat).unwrap();
                    close(moved.project(world).unwrap().0, point);
                }
            }
        }
    }
    let (scale, translation) = TerraCamera::OVERVIEW.world_transform();
    close(
        TerraCamera::showing(scale, translation).center,
        TerraCamera::OVERVIEW.center,
    );
    let camera = TerraCamera::OVERVIEW;
    let upper = camera.unproject(Point::new(CENTRE.x, 0.0)).unwrap();
    let lower = camera.unproject(Point::new(CENTRE.x, SIDE)).unwrap();
    assert!(camera.project(lower).unwrap().1 > camera.project(upper).unwrap().1);
    assert!(camera
        .project(camera.center + Point::new(0.0, 1e5))
        .is_none());
    assert!(widest_reach() > SIDE / 2.0);
}

#[test]
fn framing_lands_on_open_ground_for_every_sector() {
    let overview = TerraCamera::OVERVIEW;
    assert_eq!(overview.constrained(&EDGE, None, None), overview);
    for sector in &MAP.sectors {
        let target = framing(sector.bounds);
        let camera = target.constrained(&EDGE, None, None);
        assert_eq!(camera.zoom, target.zoom);
        assert_eq!(camera.constrained(&EDGE, None, None), camera);
        assert!(EDGE.reach_at(camera.center).0 > 0.0, "{}", sector.id);
        let (anchor, _) = camera.project(sector.centroid).unwrap();
        assert!((anchor - CENTRE).length() < SIDE / 2.0, "{}", sector.id);
        close(MAP.world_point(MAP.normalised(sector.home)), sector.home);
        close(sector.reduced(sector.enlarged(sector.home)), sector.home);
    }
}

#[test]
fn constrained_zoom_and_position_settle_after_one_clamp() {
    let (_, country) = country_framing(&MAP.sectors[0], &[] as &[Point], *FLOOR);
    for limit in [None, Some(country)] {
        let (low, high) = zoom_range(limit);
        for (zoom, expected) in [(-1.0, low), (high * 2.0, high)] {
            for center in [Point::new(-1e6, 1e6), Point::new(1e6, -1e6)] {
                let camera = TerraCamera {
                    center,
                    zoom,
                    is_flat: limit.is_some(),
                };
                let next = camera.constrained(&EDGE, limit, None);
                assert_eq!(next.zoom, expected);
                assert_eq!(next.constrained(&EDGE, limit, None), next);
                if limit.is_some() {
                    let bounds = next.visible_world().unwrap();
                    assert!(FLOOR.inset_by(-1e-9, -1e-9).contains_rect(bounds));
                }
            }
        }
    }
}

#[test]
fn edge_preserves_room_for_a_gesture_and_a_remote_landing() {
    let bounds = EDGE.open_bounds;
    let middle = bounds.centre();
    let least = EDGE
        .places
        .iter()
        .map(|&p| EDGE.reach_at(p).0)
        .fold(f64::INFINITY, f64::min);
    for wanted in [80.0, 240.0] {
        for start in [None, Some(middle)] {
            let target = Point::new(-500.0, 250.0);
            let reached = EDGE.roomy_centre(target, start, wanted, 0.0, bounds);
            assert!(bounds.contains_point(reached));
            assert!(EDGE.reach_at(reached).0 >= wanted.min(least - PLACE_SLACK));
        }
    }
}

#[test]
fn dragging_past_the_western_cut_releases_on_the_first_reverse_step() {
    let camera = TerraCamera {
        center: Point::new(260.0, 700.0),
        zoom: zoom_range(None).1,
        is_flat: false,
    };
    let down = press(camera);
    let threshold = down.start + Point::new(2.0, 1.0);
    assert_eq!(camera.drag(down, threshold, &EDGE, None), (camera, down));
    let pointer = down.start + Point::new(360.0, 0.0);
    let (stopped, held) = camera.drag(down, pointer, &EDGE, None);
    assert!(held.moved && stopped.center.x < camera.center.x);
    assert!(EDGE.reach_at(stopped.center).0 >= pan_margins(camera.zoom).width - 1e-9);
    assert!((held.world - down.world).length() > 10.0);
    close(stopped.project(held.world).unwrap().0, pointer);
    let (back, _) = stopped.drag(held, pointer - Point::new(4.0, 0.0), &EDGE, None);
    assert!(back.center.x > stopped.center.x);

    let (flat, limit) = country_framing(&MAP.sectors[0], &[] as &[Point], *FLOOR);
    let down = press(flat);
    let (_, held) = flat.drag(down, Point::new(10_000.0, 0.0), &EDGE, Some(limit));
    assert!(held.moved);
    assert_eq!(held.world, down.world);
}

#[test]
fn zoom_at_pointer_and_keyboard_pan_track_the_ground() {
    let camera = TerraCamera {
        zoom: 2.0,
        ..TerraCamera::OVERVIEW
    };
    let pointer = CENTRE + Point::new(40.0, -60.0);
    let anchor = camera.unproject(pointer).unwrap();
    let next = camera.zoom_at(pointer, wheel_factor(2.0).unwrap(), &EDGE, None);
    assert!(next.zoom > camera.zoom);
    close(next.project(anchor).unwrap().0, pointer);
    let delta = Point::new(KEY_PAN_STEP, 0.0);
    let panned = next.pan(delta, &EDGE, None);
    close(panned.ground(anchor) - next.ground(anchor), delta);
    assert_eq!(wheel_factor(0.0), None);
    assert_eq!(wheel_factor(100.0), wheel_factor(6.0));
    assert_eq!(pinch_factor(0.0), None);
    assert_eq!(pinch_factor(-10.0), Some(0.5));
    assert_eq!(pinch_factor(10.0), Some(2.0));
}

#[test]
fn country_and_assignment_landings_reserve_their_panel_space() {
    for sector in &MAP.sectors {
        let (camera, limit) = country_framing(sector, &[sector.home], *FLOOR);
        assert!(camera.is_flat);
        assert_eq!(camera.zoom, limit.maximum_zoom);
        let (spot, _) = camera.project(limit.bounds.centre()).unwrap();
        assert!(spot.x > CENTRE.x && spot.y < CENTRE.y);
        assert_eq!(assignment_framing(sector, &[] as &[Point]), None);
        let panel = assignment_framing(sector, &[sector.home]).unwrap();
        let point = panel.project(sector.enlarged(sector.home)).unwrap().0;
        assert!(panel.is_flat && point.x < CENTRE.x && point.y > CENTRE.y);

        let emblem = emblem_spot(sector);
        let tag = Rect::at(Point::new(0.0, 0.0)).inset_by(-1000.0, -1000.0);
        let target = coordinate_spot(sector, MAP.cell_width(), camera.zoom, tag);
        assert!((target.y + tag.min_y() / camera.zoom - emblem.max_y()).abs() < 1e-9);
        let touching = Rect {
            x: emblem.max_x(),
            ..emblem
        };
        assert!(!emblem.intersects(touching));
    }
}

#[test]
fn clearing_stops_land_and_sea_markers_inside_and_near_the_edge() {
    for (i, sector) in MAP.sectors.iter().enumerate() {
        let origin = sector.home;
        assert!(clearing_contains(&MAP, i, origin));
        let inside = Point::new(0.5, 0.0);
        assert_eq!(clearing_clamp(&MAP, i, origin, inside), inside);
        let far = Point::new(2000.0, 300.0);
        let accepted = clearing_clamp(&MAP, i, origin, far);
        assert!(
            accepted != far && clearing_contains(&MAP, i, origin + accepted),
            "{}",
            sector.id
        );
    }
    let i = MAP.sector_index_by_id("aegir").unwrap();
    let origin = MAP.sectors[i].oval.unwrap().centre;
    let east = clearing_clamp(&MAP, i, origin, Point::new(1000.0, 0.0));
    assert!(!clearing_contains(
        &MAP,
        i,
        origin + east + Point::new(1.0, 0.0)
    ));
}

#[test]
fn labels_override_ground_and_marker_picks_match_drawing_order() {
    let camera = TerraCamera::OVERVIEW;
    let point = camera.project(MAP.sectors[0].home).unwrap().0;
    assert_eq!(pick_sector(&HOVER, camera, point, &[] as &[Label]), Some(0));
    let label = Label {
        sector: 1,
        point: camera.unproject(point + Point::new(0.0, 5.0)).unwrap(),
        size: Size {
            width: 120.0,
            height: 50.0,
        },
    };
    let other = Label {
        sector: 2,
        point: camera.unproject(point + Point::new(0.0, 8.0)).unwrap(),
        ..label
    };
    assert_eq!(
        pick_sector(&HOVER, camera, point, &[other, label]),
        Some(label.sector)
    );

    let plate = Rect {
        x: -70.0,
        y: -10.0,
        width: 60.0,
        height: 20.0,
    };
    let side = Pin {
        point: camera.unproject(point + Point::new(40.0, 0.0)).unwrap(),
        radius: 10.0,
        plate,
    };
    let pin = Pin {
        point: MAP.sectors[0].home,
        ..side
    };
    assert_eq!(pick_pin(camera, point, &[side]), Some(0));
    assert_eq!(pick_pin(camera, point, &[side, pin]), Some(1));
    let tag = Tag {
        point: pin.point,
        hit_box: Rect::at(Point::new(0.0, 0.0)).inset_by(-6.0, -6.0),
    };
    assert_eq!(pick_tag(camera, point, &[tag, tag]), Some(1));
    assert_eq!(pick_tag(camera, point + Point::new(6.0, 0.0), &[tag]), None);
}

#[test]
fn invalid_coordinates_never_select_a_marker_or_escape_the_grid() {
    let camera = TerraCamera::OVERVIEW;
    for value in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
        let point = Point::new(value, 0.0);
        for invalid in [
            TerraCamera {
                center: point,
                ..camera
            },
            TerraCamera {
                zoom: value,
                ..camera
            },
        ] {
            assert_eq!(invalid.constrained(&EDGE, None, None), camera);
            assert!(invalid.visible_world().is_none());
        }
        assert!(camera.project(point).is_none() && camera.unproject(point).is_none());
        assert!(pick_sector(&HOVER, camera, point, &[] as &[Label]).is_none());
        assert!(pick_pin(camera, point, &[] as &[Pin]).is_none());
        assert!(pick_tag(camera, point, &[] as &[Tag]).is_none());
        assert!(!clearing_contains(&MAP, 0, point));
        assert!(wheel_factor(value).is_none() && pinch_factor(value).is_none());
    }
    let huge = Point::new(f64::MAX, -f64::MAX);
    assert!(!clearing_contains(&MAP, 0, huge));
    assert!(EDGE.reach_at(huge).0.is_finite());
}
