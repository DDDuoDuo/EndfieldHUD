use std::collections::HashSet;
use std::path::PathBuf;

use hud_core::operation_codes::OperationCodeTable;
use hud_core::terra_emblems::TerraEmblems;
use hud_core::terra_fog::TerraFogNoise;
use hud_core::terra_map::{Rect, Size, TerraCellKind, TerraMap, TerraSectorKind};
use hud_core::terra_surface::{TerraEdgeSquare, TerraSurfaceData, HOVER_OWNER_NONE};
use hud_core::Status;
use serde_json::Value;

fn resource_path(name: &str) -> PathBuf {
    let mut path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    path.push("..");
    path.push("..");
    path.push("Resources");
    path.push("WorldMap");
    path.push(name);
    path
}

fn read_resource(name: &str) -> Vec<u8> {
    let path = resource_path(name);
    std::fs::read(&path).unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()))
}

#[test]
fn decodes_real_terra_map_and_matches_sources_metadata() {
    let sources: Value =
        serde_json::from_slice(&read_resource("Terra-SOURCES.json")).expect("valid JSON");
    let data = read_resource("Terra.bin");
    assert_eq!(
        data.len() as u64,
        sources["outputs"]["Terra.bin"]["bytes"].as_u64().unwrap()
    );

    let map = TerraMap::decode(&data).expect("Terra.bin must decode");

    assert_eq!(
        map.data_revision as u64,
        sources["revision"].as_u64().unwrap()
    );
    assert_eq!(
        map.world_size.width,
        sources["world_size"][0].as_f64().unwrap()
    );
    assert_eq!(
        map.world_size.height,
        sources["world_size"][1].as_f64().unwrap()
    );
    assert!(
        (map.cell_radius - sources["cell_radius"].as_f64().unwrap()).abs() < 1e-6,
        "cell_radius mismatch: {}",
        map.cell_radius
    );
    assert_eq!(
        map.sectors.len() as u64,
        sources["counts"]["sectors"].as_u64().unwrap()
    );
    let expected_total_cells = sources["counts"]["cells"].as_u64().unwrap()
        + sources["counts"]["aegir_lattice"].as_u64().unwrap();
    assert_eq!(map.cells.len() as u64, expected_total_cells);
    assert_eq!(
        map.wild_rules.len() as u64,
        sources["counts"]["wild_rules"].as_u64().unwrap()
    );
    assert_eq!(
        map.highest_issued_cell_id as u64,
        sources["counts"]["highest_cell_id"].as_u64().unwrap()
    );

    // Check nation cell count and Aegir sea oval lattice count.
    let nation_cells = map
        .cells
        .iter()
        .filter(|c| c.kind.sector_index().is_some())
        .count();
    let aegir_idx = map.sector_index_by_id("aegir").expect("aegir sector");
    let aegir = &map.sectors[aegir_idx];
    assert_eq!(aegir.kind, TerraSectorKind::Sea);
    assert!(aegir.oval.is_some());
    assert_eq!(
        aegir.cells.len() as u64,
        sources["counts"]["aegir_lattice"].as_u64().unwrap()
    );
    let land_nation_cells = nation_cells - aegir.cells.len();
    assert_eq!(
        land_nation_cells as u64,
        sources["counts"]["nation_cells"].as_u64().unwrap()
    );

    // Check every sector's cost and neighbour graph against Terra-SOURCES.json.
    let costs = sources["costs"].as_object().unwrap();
    let neighbours = sources["neighbours"].as_object().unwrap();
    for (idx, sector) in map.sectors.iter().enumerate() {
        assert_eq!(
            sector.cost as u64,
            costs[&sector.id].as_u64().unwrap(),
            "cost mismatch for {}",
            sector.id
        );
        let expected_neighbour_ids: HashSet<&str> = neighbours[&sector.id]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap())
            .collect();
        let mut actual_neighbour_ids = HashSet::new();
        for (other_idx, other) in map.sectors.iter().enumerate() {
            if (sector.neighbours & (1u32 << other_idx)) != 0 {
                actual_neighbour_ids.insert(other.id.as_str());
                assert_ne!(
                    other.neighbours & (1u32 << idx),
                    0,
                    "neighbour bit not symmetric between {} and {}",
                    sector.id,
                    other.id
                );
            }
        }
        assert_eq!(actual_neighbour_ids, expected_neighbour_ids);
        assert!(sector.bounds.width > 0.0 && sector.bounds.height > 0.0);
        assert!(sector.centroid.x.is_finite() && sector.centroid.y.is_finite());
        assert_eq!(map.sector_index_by_id(&sector.id), Some(idx));
    }

    // Check cities and Unknown Area clearing rule.
    assert!(!map.cities.is_empty());
    for (idx, cell) in map.cells.iter().enumerate() {
        assert_eq!(map.cell_index_by_id(cell.id), Some(idx));
        if cell.kind == TerraCellKind::Unknown {
            assert!(!map.is_cleared(idx, map.all_sectors_mask));
        }
    }

    // Check relief dimension helper against Terra-SOURCES.json.
    assert_eq!(
        TerraMap::relief_dimensions(map.world_size, 2.0),
        Some((
            sources["outputs"]["TerraRelief.jpg"]["pixels"][0]
                .as_u64()
                .unwrap() as u32,
            sources["outputs"]["TerraRelief.jpg"]["pixels"][1]
                .as_u64()
                .unwrap() as u32,
        ))
    );
    assert_eq!(
        TerraMap::relief_dimensions(map.world_size, 0.5),
        Some((
            sources["outputs"]["TerraRelief-small.jpg"]["pixels"][0]
                .as_u64()
                .unwrap() as u32,
            sources["outputs"]["TerraRelief-small.jpg"]["pixels"][1]
                .as_u64()
                .unwrap() as u32,
        ))
    );
}

#[test]
fn decodes_real_terra_fog_and_checks_sources_and_coverage() {
    let sources: Value =
        serde_json::from_slice(&read_resource("Terra-SOURCES.json")).expect("valid JSON");
    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();
    let fog_data = read_resource("TerraFog.bin");
    assert_eq!(
        fog_data.len() as u64,
        sources["outputs"]["TerraFog.bin"]["bytes"]
            .as_u64()
            .unwrap()
    );

    let fog = TerraFogNoise::decode(&fog_data, &map).expect("TerraFog.bin must decode");
    assert_eq!(
        fog.fog_revision as u64,
        sources["outputs"]["TerraFog.bin"]["fog_revision"]
            .as_u64()
            .unwrap()
    );
    assert_eq!(fog.terra_revision, map.data_revision);
    assert_eq!(
        fog.width as u64,
        sources["outputs"]["TerraFog.bin"]["grid"][0]
            .as_u64()
            .unwrap()
    );
    assert_eq!(
        fog.height as u64,
        sources["outputs"]["TerraFog.bin"]["grid"][1]
            .as_u64()
            .unwrap()
    );
    assert!(fog.step > 0.0 && fog.step.is_finite());
    assert!(fog.world_rect().contains_rect(Rect {
        x: 0.0,
        y: 0.0,
        width: map.world_size.width,
        height: map.world_size.height,
    }));
    // Sanity check that decoded noise and signed warp planes contain real signal.
    assert!(fog.noise().iter().any(|&b| b != 0));
    assert!(fog.fine().iter().any(|&b| b != 0));
    assert!(fog.warp_x().iter().any(|&v| v < 0) && fog.warp_x().iter().any(|&v| v > 0));
}

#[test]
fn decodes_real_terra_emblems_xz_and_checks_sources_and_bounds() {
    let sources: Value =
        serde_json::from_slice(&read_resource("Emblems-SOURCES.json")).expect("valid JSON");
    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();
    let emblem_data = read_resource("TerraEmblems.bin");
    assert_eq!(
        emblem_data.len() as u64,
        sources["shipped"]["bytes"].as_u64().unwrap()
    );

    let emblems = TerraEmblems::decode(&emblem_data, &map).expect("TerraEmblems.bin must decode");
    assert_eq!(
        emblems.side as u64,
        sources["shipped"]["side"].as_u64().unwrap()
    );
    assert_eq!(
        emblems.emblems.len(),
        sources["assets"].as_array().unwrap().len()
    );

    for emblem in &emblems.emblems {
        assert!(emblem.x + emblem.width <= emblems.side);
        assert!(emblem.y + emblem.height <= emblems.side);
        assert!(emblem.packed_len > 0);
        assert!(
            emblem.mask.iter().any(|&a| a > 0),
            "emblem {} mask unexpectedly blank",
            emblem.id
        );
        assert_eq!(emblems.emblem(&emblem.id), Some(emblem));
    }
}

#[test]
fn decodes_real_operation_codes_and_checks_code_letters() {
    let data = read_resource("OperationCodes.bin");
    let codes = OperationCodeTable::decode(&data).expect("OperationCodes.bin must decode");
    assert!(!codes.han.letters.is_empty());
    assert!(!codes.kana.letters.is_empty());

    // Representative lookups matching `Sources/MapOperationCode.swift` comments:
    // 旅 -> L, 行 -> X, が -> G, ガ (katakana) -> G, ゆ -> Y, 계 (Hangul ㄱ) -> non-empty
    assert_eq!(codes.table_initial('旅' as u32), Some(b'L'));
    assert_eq!(codes.table_initial('行' as u32), Some(b'X'));
    assert_eq!(codes.table_initial('が' as u32), Some(b'G'));
    assert_eq!(codes.table_initial('ガ' as u32), Some(b'G'));
    assert_eq!(codes.table_initial('ゆ' as u32), Some(b'Y'));
    assert!(codes.table_initial('계' as u32).is_some());
}

#[test]
fn decodes_combined_terra_surface_data_and_checks_derived_structures() {
    let surface = TerraSurfaceData::decode(
        &read_resource("Terra.bin"),
        &read_resource("TerraFog.bin"),
        &read_resource("TerraEmblems.bin"),
        &read_resource("OperationCodes.bin"),
    )
    .expect("TerraSurfaceData must decode");

    for (sector, geom) in surface.map.sectors.iter().zip(&surface.sectors) {
        assert!(geom.ring_radius >= 26.0 * 1.35);
        assert!(geom.bounds.width > 0.0 && geom.bounds.height > 0.0);
        if sector.kind == TerraSectorKind::Sea {
            assert!(geom.oval.is_some());
            assert!(geom.edges.is_empty());
        } else {
            assert!(geom.oval.is_none());
            assert!(!geom.edges.is_empty());
        }
    }

    assert!(surface.hover.owners.iter().any(|&o| o != HOVER_OWNER_NONE));
    // Every sector home point should resolve to that sector on the hover grid.
    for (idx, sector) in surface.map.sectors.iter().enumerate() {
        assert_eq!(
            surface.hover.sector_at(sector.home),
            Some(idx),
            "hover grid missed home of sector {}",
            sector.id
        );
    }

    assert!(surface.edge.open_bounds.width > 0.0 && surface.edge.open_bounds.height > 0.0);
    assert!(surface
        .edge
        .picture_rect
        .contains_rect(surface.edge.open_bounds));
    assert!(surface
        .edge
        .squares
        .iter()
        .any(|&s| s == TerraEdgeSquare::Open as u8));
    assert!(surface
        .edge
        .squares
        .iter()
        .any(|&s| s == TerraEdgeSquare::Outside as u8));
    assert!(surface
        .edge
        .squares
        .iter()
        .any(|&s| s == TerraEdgeSquare::Black as u8));
    assert!(surface
        .edge
        .squares
        .iter()
        .any(|&s| s == TerraEdgeSquare::Grey as u8));
}

#[test]
fn decoders_reject_truncated_and_corrupt_inputs_without_panicking() {
    let terra = read_resource("Terra.bin");
    let fog = read_resource("TerraFog.bin");
    let emblems = read_resource("TerraEmblems.bin");
    let codes = read_resource("OperationCodes.bin");
    let map = TerraMap::decode(&terra).unwrap();

    // Empty and short buffers.
    assert_eq!(TerraMap::decode(&[]).unwrap_err(), Status::InvalidData);
    assert_eq!(
        TerraMap::decode(b"EHUDTRA1").unwrap_err(),
        Status::InvalidData
    );
    assert_eq!(
        TerraFogNoise::decode(&[], &map).unwrap_err(),
        Status::InvalidData
    );
    assert_eq!(
        TerraEmblems::decode(&[], &map).unwrap_err(),
        Status::InvalidData
    );
    assert_eq!(
        OperationCodeTable::decode(&[]).unwrap_err(),
        Status::InvalidData
    );

    // Wrong magic.
    let mut bad_magic = terra.clone();
    bad_magic[7] = b'2';
    assert_eq!(
        TerraMap::decode(&bad_magic).unwrap_err(),
        Status::InvalidData
    );

    // Trailing byte.
    let mut extra = terra.clone();
    extra.push(0);
    assert_eq!(TerraMap::decode(&extra).unwrap_err(), Status::InvalidData);

    let mut extra_codes = codes.clone();
    extra_codes.push(0);
    assert_eq!(
        OperationCodeTable::decode(&extra_codes).unwrap_err(),
        Status::InvalidData
    );

    // Truncations across headers and bodies for all four formats.
    for cut in [1, 7, 8, 12, 24, 64, 512, terra.len() / 2, terra.len() - 1] {
        assert_eq!(
            TerraMap::decode(&terra[..cut]).unwrap_err(),
            Status::InvalidData,
            "Terra.bin truncated at {cut} should fail"
        );
    }
    for cut in [1, 8, 16, 36, 128, fog.len() / 2, fog.len() - 1] {
        assert_eq!(
            TerraFogNoise::decode(&fog[..cut], &map).unwrap_err(),
            Status::InvalidData,
            "TerraFog.bin truncated at {cut} should fail"
        );
    }
    for cut in [1, 8, 11, 32, 256, emblems.len() / 2, emblems.len() - 1] {
        assert_eq!(
            TerraEmblems::decode(&emblems[..cut], &map).unwrap_err(),
            Status::InvalidData,
            "TerraEmblems.bin truncated at {cut} should fail"
        );
    }
    for cut in [1, 8, 16, 64, codes.len() / 2, codes.len() - 1] {
        assert_eq!(
            OperationCodeTable::decode(&codes[..cut]).unwrap_err(),
            Status::InvalidData,
            "OperationCodes.bin truncated at {cut} should fail"
        );
    }

    // Corrupt compressed payloads (raw DEFLATE in TerraFog, xz in TerraEmblems).
    let mut corrupt_fog = fog.clone();
    let fog_mid = corrupt_fog.len() / 2;
    for byte in &mut corrupt_fog[fog_mid..fog_mid + 32] {
        *byte ^= 0xFF;
    }
    assert_eq!(
        TerraFogNoise::decode(&corrupt_fog, &map).unwrap_err(),
        Status::InvalidData
    );

    // Mismatched Terra revision / world size for TerraFog.
    assert_eq!(
        TerraFogNoise::decode_with_header(&fog, map.data_revision + 1, map.world_size).unwrap_err(),
        Status::InvalidData
    );
    assert_eq!(
        TerraFogNoise::decode_with_header(
            &fog,
            map.data_revision,
            Size {
                width: 9999.0,
                height: 9999.0
            }
        )
        .unwrap_err(),
        Status::InvalidData
    );

    let mut corrupt_emblems = emblems.clone();
    let emb_tail = corrupt_emblems.len() - 64;
    for byte in &mut corrupt_emblems[emb_tail..emb_tail + 16] {
        *byte ^= 0xFF;
    }
    assert_eq!(
        TerraEmblems::decode(&corrupt_emblems, &map).unwrap_err(),
        Status::InvalidData
    );

    // Emblem wanted-set mismatch.
    assert_eq!(
        TerraEmblems::decode_with_wanted(&emblems, &["victoria"]).unwrap_err(),
        Status::InvalidData
    );

    // Corrupt letter byte in OperationCodes (lowercase 'a' is rejected).
    let mut corrupt_codes = codes.clone();
    let last = corrupt_codes.len() - 1;
    corrupt_codes[last] = b'a';
    assert_eq!(
        OperationCodeTable::decode(&corrupt_codes).unwrap_err(),
        Status::InvalidData
    );

    // Combined surface decode propagates errors cleanly.
    assert_eq!(
        TerraSurfaceData::decode(&terra, &corrupt_fog, &emblems, &codes).unwrap_err(),
        Status::InvalidData
    );
    assert_eq!(
        TerraSurfaceData::decode(&terra, &fog, &corrupt_emblems, &codes).unwrap_err(),
        Status::InvalidData
    );
    assert_eq!(
        TerraSurfaceData::decode(&terra, &fog, &emblems, &corrupt_codes).unwrap_err(),
        Status::InvalidData
    );
}
