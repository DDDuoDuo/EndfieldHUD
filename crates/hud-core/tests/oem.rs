use hud_core::oem::{
    clusters, decode_points, Lighting, Manifest, Marker, Point, Rect, Source, View,
};
use hud_core::Status;
use serde_json::{json, Value};

fn asset(path: &str) -> Value {
    json!({"path":path, "sha256":"a".repeat(64), "bytes":1024})
}

fn fixture() -> Value {
    json!({
        "schemaVersion":1,"releaseId":"r-1","types":asset("/types.json"),
        "defaultRegionId":"Missing",
        "regions":[
            {"id":"bad"},
            {"id":"Dijiang","dimensions":[17600,14400],"boundsOffset":{"x":-8000,"z":-8000},
             "tileSize":200,"minZoom":0,"maxZoom":6,"maxNativeZoom":2,
             "gameTransform":{"scaleX":2,"scaleZ":3,"offsetX":11,"offsetZ":-7,"rotateClockwise90":true},
             "subregions":[{"id":"DJ_2","gameTransform":{"scaleX":1,"scaleZ":1,"offsetX":0,"offsetZ":0}}],
             "floors":[{"id":"L1","tileTemplate":"top/{z}/{x}/{y}.webp"},
                       {"id":"M","tileTemplate":"/tiles/{z}/{x}/{y}.webp","maxNativeZoom":3,
                        "tileVersions":{"3":{"0":["first","a?b&","last"]}}}],
             "coverage":{"3":{"M":{"0":[-2,-2,0,1]}}},
             "satellite":{"id":"M","tileTemplate":"sat/{z}/{x}/{y}.webp",
                          "coverage":{"0":{"M":{"-1":[-2,2]}}}},
             "points":[asset("points/DJ_2.json")]}
        ]
    })
}

fn manifest(bytes: &[u8]) -> Manifest {
    let Source::Manifest(m) = Source::decode(bytes).unwrap() else {
        panic!("manifest required")
    };
    m
}

#[test]
fn oem_channel_keeps_host_and_rejects_parent_paths() {
    for path in [
        "https://elsewhere.invalid/x",
        "//evil",
        "x%2F%2e%2e/a",
        "x\\foo",
        "x%5Cz",
        "a%",
        "a#..",
    ] {
        let input = json!({"manifest":asset(path)}).to_string();
        assert_eq!(
            Source::decode(input.as_bytes()).unwrap_err(),
            Status::InvalidData
        );
    }
    let pointer = json!({"manifest":asset("/releases/stable.json")});
    assert!(matches!(
        Source::decode(pointer.to_string().as_bytes()),
        Ok(Source::Pointer(_))
    ));
    assert_eq!(
        Source::decode(br#"{"schemaVersion":2}"#).unwrap_err(),
        Status::Unsupported
    );
    let mut bad = fixture();
    bad["regions"][1]["coverage"]["3"]["M"]["0"] = json!([0, 1, 2]);
    assert_eq!(
        Source::decode(bad.to_string().as_bytes()).unwrap_err(),
        Status::InvalidData
    );
    let mut bad = fixture();
    bad["regions"][1]["satellite"]["tileTemplate"] = json!("//evil/{z}/{x}/{y}");
    let m = manifest(bad.to_string().as_bytes());
    assert!(!m.has_satellite(0));
    assert_eq!(m.regions[0].floors().collect::<Vec<_>>(), ["L1", "M"]);
}

#[test]
fn oem_ship_and_level_transforms() {
    let m = manifest(fixture().to_string().as_bytes());
    assert_eq!(m.regions.len(), 1);
    let r = &m.regions[m.default_region];
    assert_eq!(r.main, 1);
    assert_eq!(r.bounds.y, -6400.);
    let game = Point::new(2., 3.);
    let asset = r.from_game("", game, false);
    assert_eq!(asset, Point::new(17., -13.));
    assert_eq!(r.to_game("", asset), game);
    assert_eq!(r.from_game("DJ_2", game, false), game);
    assert_eq!(
        m.locate(" BaSe01 ", "", game),
        Some((0, Point::new(15., 2.)))
    );
    assert_eq!(
        m.locate_player("base01", "", game),
        Some((0, Point::new(15., 2.), Point::new(-3., 2.)))
    );
    assert_eq!(m.locate("", "unrecognized", game), None);
    assert_eq!(r.plane(asset), Point::new(68., 52.));
    assert_eq!(r.map(r.plane(asset)), asset);
}

#[test]
fn oem_sparse_columns_versions_and_lighting() {
    let mut m = manifest(fixture().to_string().as_bytes());
    let view = Rect {
        x: -200.,
        y: 0.,
        width: 400.,
        height: 100.,
    };
    let plan = m.tiles(0, 1, None, false, 3.7, view).unwrap();
    assert_eq!((plan.zoom, plan.span), (3, 100.));
    assert_eq!(
        plan.tiles.iter().map(|t| t.x).collect::<Vec<_>>(),
        [0, -2, 1]
    );
    assert_eq!(
        plan.tiles[0].url,
        "https://data.opendfieldmap.org/tiles/3/0/0.webp?v=a%3Fb%26"
    );
    let view = Rect {
        x: -800.,
        y: -800.,
        width: 1600.,
        height: 800.,
    };
    let sdk = m
        .tiles(0, 1, Some(Lighting::Night), true, 0., view)
        .unwrap();
    assert_eq!(sdk.view, View::SdkSatellite);
    assert_eq!(
        sdk.tiles[0].url,
        "https://data.opendfieldmap.org/sat/0/-1/-1.webp"
    );
    m.replace_satellites(br#"{"Dijiang":{"version":"v1","coverage":{"0":{"M":{"-1":[-1,0]}},"1":{"M":{"0":[0,2]}}}}}"#).unwrap();
    for bad in [
        r#"{"Dijiang":{"version":"v2","coverage":{"0":{"M":{"-1":[0,1]}}}}}"#,
        r#"{"Dijiang":{"version":"v2","coverage":{"0":{"M":{"0":[0,1]}},"2":{"M":{"0":[0,2]}}}}}"#,
        r#"{"Other":{"version":"v2","coverage":{"0":{"M":{"0":[0,1]}}}}}"#,
        r#"{"Dijiang":{"version":"v2","coverage":{"0":{"M":{"0":[-32769,0]}},"1":{"M":{"0":[0,1]}}}}}"#,
    ] {
        assert_eq!(
            m.replace_satellites(bad.as_bytes()),
            Err(Status::InvalidData)
        );
    }
    for (mode, dark, want) in [
        (Lighting::Theme, true, View::Night),
        (Lighting::Theme, false, View::Day),
        (Lighting::Day, true, View::Day),
        (Lighting::Night, false, View::Night),
    ] {
        let plan = m.tiles(0, 1, Some(mode), dark, 0., view).unwrap();
        assert_eq!(plan.view, want);
        let variant = if want == View::Night {
            "night"
        } else {
            "light"
        };
        assert!(plan.tiles[0]
            .url
            .ends_with(&format!("Dijiang/{variant}/0/-1_-1.webp?v=v1")));
        assert_eq!(
            m.tiles(0, 0, Some(mode), dark, 0., view).unwrap().view,
            View::Floor
        );
    }
    assert!(m.tiles(0, 1, None, false, f64::NAN, view).is_err());
}

#[test]
fn oem_points_first_spot_and_floors() {
    let data = br#"[[7,-1,2,3,-2,"wood"], ["copy",-1,2,3,-2,"wood"], [9,0,1,null,0.5,"ore"],
        {"id":"8","pos":[-1,2,3],"tier":2,"type":"wood","subregId":"VL_9"},[3,0,2,null,0,"ore"]]"#;
    let points = decode_points(&[("VL_2", data), ("VL_3", data)]).unwrap();
    assert_eq!(points.len(), 3);
    assert_eq!(points[0].id, "7");
    assert_eq!(points[0].position, Point::new(2., -1.));
    assert_eq!(points[0].subregion, "VL_2");
    assert_eq!(points[1].subregion, "VL_9");
    assert_eq!(
        points.iter().map(|p| p.floor()).collect::<Vec<_>>(),
        ["B2", "L2", "M"]
    );
}

#[test]
fn oem_filtering_stacking_and_member_order() {
    let marker = Marker {
        position: Point::new(0., 0.),
        kind: Some(0),
        bare: false,
        shown: true,
        collected: false,
        extra: false,
    };
    let points = [
        marker,
        Marker {
            kind: Some(1),
            ..marker
        },
        Marker {
            position: Point::new(35., -35.),
            ..marker
        },
        Marker {
            shown: false,
            ..marker
        },
        Marker {
            collected: true,
            ..marker
        },
        Marker {
            extra: true,
            shown: false,
            ..marker
        },
        Marker {
            kind: None,
            extra: true,
            ..marker
        },
    ];
    let groups = clusters(&points, 0., 0., true, true).unwrap();
    assert_eq!(groups.len(), 2);
    assert_eq!(groups[0].members, [0, 2, 5]);
    assert_eq!(groups[0].position, Point::new(35. / 3., -35. / 3.));
    assert_eq!(groups[1].members, [1]);
    let spots = clusters(&points, 0., 0., false, false).unwrap();
    assert_eq!(spots[0].members, [0, 4, 5]);
    assert_eq!(spots[1].members, [2]);
    assert_eq!(clusters(&points, 1., 0., true, true).unwrap().len(), 3);
    assert!(clusters(&points, f64::NAN, 0., true, true).is_err());
}

/// Optional cross-check with the Mac test checkout, without bundling its assets.
#[test]
#[ignore = "Set HUD_OEM_FIXTURES to the staged Mac OEM fixture directory"]
fn oem_mac_reference() {
    let dir = std::path::PathBuf::from(std::env::var_os("HUD_OEM_FIXTURES").unwrap());
    let read = |name: &str| std::fs::read(dir.join(name)).unwrap();
    let mut m = manifest(&read("manifest.json"));
    assert_eq!(m.release, "atlos-fece3f7");
    assert_eq!(
        m.regions.iter().map(|r| r.id.as_str()).collect::<Vec<_>>(),
        ["Valley_4", "Wuling", "Dijiang", "Weekraid_1"]
    );
    let view = Rect {
        x: 2800.,
        y: 4800.,
        width: 600.,
        height: 600.,
    };
    let plan = m
        .tiles(0, m.regions[0].main, None, false, 3., view)
        .unwrap();
    assert_eq!(plan.tiles.len(), 9);
    assert_eq!(
        plan.tiles[0].url,
        "https://data.opendfieldmap.org/tiles/1_7_2/12026241-3/Valley_4/3/15/25.webp?v=2ec6e58"
    );
    let ship = m
        .tiles(2, m.regions[2].main, None, false, 3.7, view)
        .unwrap();
    assert_eq!((ship.zoom, ship.span), (3, 100.));
    let points = decode_points(&[("VL_2", &read("points-VL_2.json"))]).unwrap();
    assert_eq!(points.len(), 24);
    assert_eq!(points[0].id, "200150002");
    assert_eq!(points[0].floor(), "B1");
    m.replace_satellites(&read("satellite.json")).unwrap();
    let night = m
        .tiles(0, m.regions[0].main, Some(Lighting::Night), false, 0., view)
        .unwrap();
    assert_eq!(night.view, View::Night);
    assert!(night.tiles[0].url.contains("/Valley_4/night/"));
}
