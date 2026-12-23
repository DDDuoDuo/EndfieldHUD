//! Bit-exact and 1-ulp comparisons of `hud-core` against the Mac Swift oracle
//! (`HUD_TERRA_ORACLE`). Every test is `#[ignore]` so plain `cargo test` runs
//! without the oracle folder, while `cargo test --workspace -- --ignored` runs
//! the full oracle suite.
//!
//! Not compared, on purpose: the path files (`sector-paths.types.u8.bin` and
//! the `outline`, `borders` and Aegir oval paths), because building paths is
//! drawing code that stays on each platform; the core keeps the traced edges
//! (the outline's points), the border tones and the oval's centre and radii,
//! which are compared. The relief pixels, because JPEG decoders differ in the
//! last levels and the core does not decode JPEG; only the relief sizes are
//! compared. `initial-of-bmp.u8.bin` outside the four table ranges, which is
//! Foundation's folding. `index.json`, whose resource hashes are checked
//! when the oracle is copied in

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::operation_codes::OperationCodeTable;
use crate::terra_emblems::TerraEmblems;
use crate::terra_fog::TerraFogNoise;
use crate::terra_map::{Point, Rect, TerraCellKind, TerraMap};
use crate::terra_surface::{TerraEdge, TerraHoverGrid, TerraSectorGeometry};

const OUTLINE_TINT: f64 = 0.42;
const MAX_REPORTED_MISMATCHES: usize = 8;

fn oracle_dir() -> PathBuf {
    let value = std::env::var("HUD_TERRA_ORACLE")
        .expect("HUD_TERRA_ORACLE must be set to the Mac Terra oracle directory");
    let path = PathBuf::from(value);
    assert!(
        path.is_dir(),
        "HUD_TERRA_ORACLE does not point to a directory: {}",
        path.display()
    );
    path
}

fn read_resource(name: &str) -> Vec<u8> {
    let mut path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    path.push("..");
    path.push("..");
    path.push("Resources");
    path.push("WorldMap");
    path.push(name);
    std::fs::read(&path).unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()))
}

fn read_oracle_bytes(root: &Path, rel: &str) -> Vec<u8> {
    let path = root.join(rel);
    std::fs::read(&path).unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()))
}

fn read_oracle_json(root: &Path, rel: &str) -> Value {
    let bytes = read_oracle_bytes(root, rel);
    serde_json::from_slice(&bytes).unwrap_or_else(|e| panic!("failed to parse JSON {rel}: {e}"))
}

fn read_le_u32(bytes: &[u8]) -> Vec<u32> {
    assert_eq!(bytes.len() % 4, 0, "u32 binary length not multiple of 4");
    bytes
        .chunks_exact(4)
        .map(|c| u32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect()
}

fn read_le_i32(bytes: &[u8]) -> Vec<i32> {
    assert_eq!(bytes.len() % 4, 0, "i32 binary length not multiple of 4");
    bytes
        .chunks_exact(4)
        .map(|c| i32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect()
}

fn read_le_i16(bytes: &[u8]) -> Vec<i16> {
    assert_eq!(bytes.len() % 2, 0, "i16 binary length not multiple of 2");
    bytes
        .chunks_exact(2)
        .map(|c| i16::from_le_bytes([c[0], c[1]]))
        .collect()
}

fn read_le_f32(bytes: &[u8]) -> Vec<f32> {
    assert_eq!(bytes.len() % 4, 0, "f32 binary length not multiple of 4");
    bytes
        .chunks_exact(4)
        .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect()
}

fn read_le_f64(bytes: &[u8]) -> Vec<f64> {
    assert_eq!(bytes.len() % 8, 0, "f64 binary length not multiple of 8");
    bytes
        .chunks_exact(8)
        .map(|c| f64::from_le_bytes([c[0], c[1], c[2], c[3], c[4], c[5], c[6], c[7]]))
        .collect()
}

fn parse_hex_u64(value: &Value) -> u64 {
    let text = value
        .as_str()
        .unwrap_or_else(|| panic!("expected hex string, got {value}"));
    let stripped = text
        .strip_prefix("0x")
        .or_else(|| text.strip_prefix("0X"))
        .unwrap_or(text);
    u64::from_str_radix(stripped, 16).unwrap_or_else(|e| panic!("invalid hex u64 {text:?}: {e}"))
}

fn json_f64_bits(obj: &Value) -> u64 {
    parse_hex_u64(&obj["f64"])
}

fn f64_ordered(v: f64) -> u64 {
    let b = v.to_bits();
    if (b >> 63) != 0 {
        !b
    } else {
        b | (1u64 << 63)
    }
}

fn f32_ordered(v: f32) -> u32 {
    let b = v.to_bits();
    if (b >> 31) != 0 {
        !b
    } else {
        b | (1u32 << 31)
    }
}

struct Comparison {
    name: &'static str,
    exact: usize,
    within_1_ulp: usize,
    mismatches: usize,
    first_mismatches: Vec<String>,
}

impl Comparison {
    fn new(name: &'static str) -> Self {
        Self {
            name,
            exact: 0,
            within_1_ulp: 0,
            mismatches: 0,
            first_mismatches: Vec::new(),
        }
    }

    fn record_mismatch(&mut self, msg: String) {
        self.mismatches += 1;
        if self.first_mismatches.len() < MAX_REPORTED_MISMATCHES {
            self.first_mismatches.push(msg);
        }
    }

    fn check_eq<T: PartialEq + std::fmt::Display>(&mut self, label: &str, actual: T, expected: T) {
        if actual == expected {
            self.exact += 1;
        } else {
            self.record_mismatch(format!("{label}: actual={actual}, expected={expected}"));
        }
    }

    fn check_hex_u64(&mut self, label: &str, actual: u64, expected: u64) {
        if actual == expected {
            self.exact += 1;
        } else {
            self.record_mismatch(format!(
                "{label}: actual=0x{actual:016X}, expected=0x{expected:016X}"
            ));
        }
    }

    fn check_f64_exact(&mut self, label: &str, actual: f64, expected_bits: u64) {
        self.check_hex_u64(label, actual.to_bits(), expected_bits);
    }

    fn check_f64_ulp(&mut self, label: &str, actual: f64, expected_bits: u64, max_ulp: u64) {
        let a_bits = actual.to_bits();
        if a_bits == expected_bits {
            self.exact += 1;
            return;
        }
        let expected = f64::from_bits(expected_bits);
        if actual.is_finite() && expected.is_finite() {
            let ulp = f64_ordered(actual).abs_diff(f64_ordered(expected));
            if ulp <= max_ulp {
                self.within_1_ulp += 1;
                return;
            }
            self.record_mismatch(format!(
                "{label}: actual=0x{a_bits:016X} ({actual}), expected=0x{expected_bits:016X} ({expected}), ulp={ulp}"
            ));
        } else {
            self.record_mismatch(format!(
                "{label}: non-finite mismatch actual=0x{a_bits:016X}, expected=0x{expected_bits:016X}"
            ));
        }
    }

    fn check_f32_ulp(&mut self, label: &str, actual: f32, expected_bits: u32, max_ulp: u32) {
        let a_bits = actual.to_bits();
        if a_bits == expected_bits {
            self.exact += 1;
            return;
        }
        let expected = f32::from_bits(expected_bits);
        if actual.is_finite() && expected.is_finite() {
            let ulp = f32_ordered(actual).abs_diff(f32_ordered(expected));
            if ulp <= max_ulp {
                self.within_1_ulp += 1;
                return;
            }
            self.record_mismatch(format!(
                "{label}: actual=0x{a_bits:08X} ({actual}), expected=0x{expected_bits:08X} ({expected}), ulp={ulp}"
            ));
        } else {
            self.record_mismatch(format!(
                "{label}: non-finite mismatch actual=0x{a_bits:08X}, expected=0x{expected_bits:08X}"
            ));
        }
    }

    fn check_point_exact(&mut self, label: &str, actual: Point, json: &Value) {
        self.check_f64_exact(&format!("{label}.x"), actual.x, json_f64_bits(&json["x"]));
        self.check_f64_exact(&format!("{label}.y"), actual.y, json_f64_bits(&json["y"]));
    }

    fn check_rect_exact(&mut self, label: &str, actual: Rect, json: &Value) {
        self.check_f64_exact(&format!("{label}.x"), actual.x, json_f64_bits(&json["x"]));
        self.check_f64_exact(&format!("{label}.y"), actual.y, json_f64_bits(&json["y"]));
        self.check_f64_exact(
            &format!("{label}.width"),
            actual.width,
            json_f64_bits(&json["width"]),
        );
        self.check_f64_exact(
            &format!("{label}.height"),
            actual.height,
            json_f64_bits(&json["height"]),
        );
    }

    fn check_rect_ulp(&mut self, label: &str, actual: Rect, json: &Value, max_ulp: u64) {
        self.check_f64_ulp(
            &format!("{label}.x"),
            actual.x,
            json_f64_bits(&json["x"]),
            max_ulp,
        );
        self.check_f64_ulp(
            &format!("{label}.y"),
            actual.y,
            json_f64_bits(&json["y"]),
            max_ulp,
        );
        self.check_f64_ulp(
            &format!("{label}.width"),
            actual.width,
            json_f64_bits(&json["width"]),
            max_ulp,
        );
        self.check_f64_ulp(
            &format!("{label}.height"),
            actual.height,
            json_f64_bits(&json["height"]),
            max_ulp,
        );
    }

    fn finish(self) {
        println!(
            "[oracle] {}: exact={}, within_1_ulp={}, mismatches={}",
            self.name, self.exact, self.within_1_ulp, self.mismatches
        );
        if self.mismatches > 0 {
            panic!(
                "{} failed with {} mismatches (exact={}, within_1_ulp={}); first {}:\n  {}",
                self.name,
                self.mismatches,
                self.exact,
                self.within_1_ulp,
                self.first_mismatches.len(),
                self.first_mismatches.join("\n  ")
            );
        }
    }
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_terra_map_bit_exact() {
    let root = oracle_dir();
    let json = read_oracle_json(&root, "terra-map.json");
    let map = TerraMap::decode(&read_resource("Terra.bin")).expect("Terra.bin must decode");

    let mut cmp = Comparison::new("terra-map (bit-exact)");
    cmp.check_eq(
        "dataRevision",
        map.data_revision as u64,
        json["dataRevision"].as_u64().unwrap(),
    );
    cmp.check_f64_exact(
        "worldSize.width",
        map.world_size.width,
        json_f64_bits(&json["worldSize"]["width"]),
    );
    cmp.check_f64_exact(
        "worldSize.height",
        map.world_size.height,
        json_f64_bits(&json["worldSize"]["height"]),
    );
    cmp.check_f64_exact(
        "cellRadius",
        map.cell_radius,
        json_f64_bits(&json["cellRadius"]),
    );
    cmp.check_f64_exact(
        "cellWidth",
        map.cell_width(),
        json_f64_bits(&json["cellWidth"]),
    );
    cmp.check_eq(
        "highestIssuedCellID",
        map.highest_issued_cell_id as u64,
        json["highestIssuedCellID"].as_u64().unwrap(),
    );
    cmp.check_eq(
        "allSectorsMask",
        map.all_sectors_mask as u64,
        json["allSectorsMask"].as_u64().unwrap(),
    );

    let sector_cells_bin = read_le_u32(&read_oracle_bytes(&root, "terra-map/sector-cells.u32.bin"));
    let sectors_json = json["sectors"].as_array().unwrap();
    cmp.check_eq("sectors.len", map.sectors.len(), sectors_json.len());
    for (idx, (sector, sjson)) in map.sectors.iter().zip(sectors_json).enumerate() {
        cmp.check_eq(
            &format!("sector[{idx}].index"),
            idx as u64,
            sjson["index"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("sector[{idx}].id"),
            sector.id.as_str(),
            sjson["id"].as_str().unwrap(),
        );
        cmp.check_eq(
            &format!("sector[{idx}].code"),
            sector.code.as_str(),
            sjson["code"].as_str().unwrap(),
        );
        cmp.check_eq(
            &format!("sector[{idx}].kindRaw"),
            sector.kind as u64,
            sjson["kindRaw"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("sector[{idx}].colour.red"),
            sector.colour.red as u64,
            sjson["colour"]["red"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("sector[{idx}].colour.green"),
            sector.colour.green as u64,
            sjson["colour"]["green"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("sector[{idx}].colour.blue"),
            sector.colour.blue as u64,
            sjson["colour"]["blue"].as_u64().unwrap(),
        );
        cmp.check_hex_u64(
            &format!("sector[{idx}].colour.hex"),
            sector.colour.hex() as u64,
            parse_hex_u64(&sjson["colour"]["hex"]),
        );
        cmp.check_point_exact(
            &format!("sector[{idx}].label"),
            sector.label,
            &sjson["label"],
        );
        cmp.check_eq(
            &format!("sector[{idx}].cost"),
            sector.cost as u64,
            sjson["cost"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("sector[{idx}].neighbours"),
            sector.neighbours as u64,
            sjson["neighbours"].as_u64().unwrap(),
        );
        cmp.check_point_exact(&format!("sector[{idx}].home"), sector.home, &sjson["home"]);

        if sjson["oval"].is_null() {
            cmp.check_eq(
                &format!("sector[{idx}].oval.is_none"),
                sector.oval.is_none(),
                true,
            );
        } else {
            let oval = sector.oval.expect("expected oval");
            cmp.check_point_exact(
                &format!("sector[{idx}].oval.centre"),
                oval.centre,
                &sjson["oval"]["centre"],
            );
            cmp.check_f64_exact(
                &format!("sector[{idx}].oval.radii.width"),
                oval.radii.width,
                json_f64_bits(&sjson["oval"]["radii"]["width"]),
            );
            cmp.check_f64_exact(
                &format!("sector[{idx}].oval.radii.height"),
                oval.radii.height,
                json_f64_bits(&sjson["oval"]["radii"]["height"]),
            );
        }

        let offset = sjson["cells"]["offset"].as_u64().unwrap() as usize;
        let count = sjson["cells"]["count"].as_u64().unwrap() as usize;
        cmp.check_eq(
            &format!("sector[{idx}].cells.len"),
            sector.cells.len(),
            count,
        );
        for (j, (&actual_cell, &expected_cell)) in sector
            .cells
            .iter()
            .zip(&sector_cells_bin[offset..offset + count])
            .enumerate()
        {
            cmp.check_eq(
                &format!("sector[{idx}].cells[{j}]"),
                actual_cell,
                expected_cell,
            );
        }

        cmp.check_rect_exact(
            &format!("sector[{idx}].bounds"),
            sector.bounds,
            &sjson["bounds"],
        );
        cmp.check_point_exact(
            &format!("sector[{idx}].centroid"),
            sector.centroid,
            &sjson["centroid"],
        );
    }

    let cities_json = json["cities"].as_array().unwrap();
    cmp.check_eq("cities.len", map.cities.len(), cities_json.len());
    for (idx, (city, cjson)) in map.cities.iter().zip(cities_json).enumerate() {
        cmp.check_eq(
            &format!("city[{idx}].id"),
            city.id.as_str(),
            cjson["id"].as_str().unwrap(),
        );
        cmp.check_eq(
            &format!("city[{idx}].sector"),
            city.sector as u64,
            cjson["sector"].as_u64().unwrap(),
        );
        cmp.check_point_exact(
            &format!("city[{idx}].position"),
            city.position,
            &cjson["position"],
        );
    }

    let geo_json = json["geography"].as_array().unwrap();
    cmp.check_eq("geography.len", map.geography.len(), geo_json.len());
    for (idx, (place, gjson)) in map.geography.iter().zip(geo_json).enumerate() {
        cmp.check_eq(
            &format!("geo[{idx}].id"),
            place.id.as_str(),
            gjson["id"].as_str().unwrap(),
        );
        cmp.check_point_exact(
            &format!("geo[{idx}].position"),
            place.position,
            &gjson["position"],
        );
    }

    let cell_ids = read_le_u32(&read_oracle_bytes(&root, "terra-map/cells.id.u32.bin"));
    let cell_positions = read_le_f64(&read_oracle_bytes(
        &root,
        "terra-map/cells.position.f64.bin",
    ));
    let cell_kinds = read_oracle_bytes(&root, "terra-map/cells.kind.u8.bin");
    let cell_region_rules = read_le_i32(&read_oracle_bytes(
        &root,
        "terra-map/cells.regionRule.i32.bin",
    ));
    let cell_local_rules = read_le_i32(&read_oracle_bytes(
        &root,
        "terra-map/cells.localRule.i32.bin",
    ));

    cmp.check_eq("cells.len", map.cells.len(), cell_ids.len());
    for (idx, cell) in map.cells.iter().enumerate() {
        cmp.check_eq(&format!("cell[{idx}].id"), cell.id, cell_ids[idx]);
        cmp.check_f64_exact(
            &format!("cell[{idx}].position.x"),
            cell.position.x,
            cell_positions[idx * 2].to_bits(),
        );
        cmp.check_f64_exact(
            &format!("cell[{idx}].position.y"),
            cell.position.y,
            cell_positions[idx * 2 + 1].to_bits(),
        );
        let raw_kind: u8 = match cell.kind {
            TerraCellKind::Sector(s) => s,
            TerraCellKind::Land => 252,
            TerraCellKind::Ice => 253,
            TerraCellKind::Unknown => 254,
            TerraCellKind::Foehn => 255,
        };
        cmp.check_eq(&format!("cell[{idx}].kind"), raw_kind, cell_kinds[idx]);
        let region_i32 = cell.region_rule.map_or(-1i32, |r| r as i32);
        let local_i32 = cell.local_rule.map_or(-1i32, |r| r as i32);
        cmp.check_eq(
            &format!("cell[{idx}].regionRule"),
            region_i32,
            cell_region_rules[idx],
        );
        cmp.check_eq(
            &format!("cell[{idx}].localRule"),
            local_i32,
            cell_local_rules[idx],
        );
    }

    let wild_rules = read_le_u32(&read_oracle_bytes(&root, "terra-map/wildRules.u32.bin"));
    cmp.check_eq("wildRules.len", map.wild_rules.len(), wild_rules.len());
    for (idx, (&actual, &expected)) in map.wild_rules.iter().zip(&wild_rules).enumerate() {
        cmp.check_eq(&format!("wildRule[{idx}]"), actual, expected);
    }

    let (bucket, columns, rows, starts, members) = map.grid_raw();
    cmp.check_f64_exact(
        "grid.bucket",
        bucket,
        json_f64_bits(&json["grid"]["bucket"]),
    );
    cmp.check_eq(
        "grid.columns",
        columns as u64,
        json["grid"]["columns"].as_u64().unwrap(),
    );
    cmp.check_eq(
        "grid.rows",
        rows as u64,
        json["grid"]["rows"].as_u64().unwrap(),
    );

    let oracle_starts = read_le_i32(&read_oracle_bytes(&root, "terra-map/grid.starts.i32.bin"));
    let oracle_members = read_le_i32(&read_oracle_bytes(&root, "terra-map/grid.members.i32.bin"));
    cmp.check_eq("grid.starts.len", starts.len(), oracle_starts.len());
    for (idx, (&a, &e)) in starts.iter().zip(&oracle_starts).enumerate() {
        cmp.check_eq(&format!("grid.starts[{idx}]"), a, e);
    }
    cmp.check_eq("grid.members.len", members.len(), oracle_members.len());
    for (idx, (&a, &e)) in members.iter().zip(&oracle_members).enumerate() {
        cmp.check_eq(&format!("grid.members[{idx}]"), a, e);
    }

    cmp.finish();
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_terra_relief_sizes() {
    let root = oracle_dir();
    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();

    let mut cmp = Comparison::new("terra-relief sizes (bit-exact)");
    for rel in ["terra-relief-preview.json", "terra-relief-full.json"] {
        let json = read_oracle_json(&root, rel);
        let scale = f64::from_bits(json_f64_bits(&json["scale"]));
        let (width, height) = TerraMap::relief_dimensions(map.world_size, scale)
            .unwrap_or_else(|| panic!("{rel}: no relief size for scale {scale}"));
        cmp.check_eq(
            &format!("{rel}.expectedSize.width"),
            width as u64,
            json["expectedSize"]["width"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("{rel}.expectedSize.height"),
            height as u64,
            json["expectedSize"]["height"].as_u64().unwrap(),
        );
    }

    cmp.finish();
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_terra_fog_bit_exact() {
    let root = oracle_dir();
    let json = read_oracle_json(&root, "terra-fog.json");
    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();
    let fog = TerraFogNoise::decode(&read_resource("TerraFog.bin"), &map)
        .expect("TerraFog.bin must decode");

    let mut cmp = Comparison::new("terra-fog (bit-exact)");
    cmp.check_eq(
        "fogRevision",
        fog.fog_revision as u64,
        json["fogRevision"].as_u64().unwrap(),
    );
    cmp.check_eq("width", fog.width as u64, json["width"].as_u64().unwrap());
    cmp.check_eq(
        "height",
        fog.height as u64,
        json["height"].as_u64().unwrap(),
    );
    cmp.check_eq(
        "pixelCount",
        fog.pixel_count() as u64,
        json["pixelCount"].as_u64().unwrap(),
    );
    cmp.check_eq(
        "byteCount",
        fog.byte_count() as u64,
        json["byteCount"].as_u64().unwrap(),
    );
    cmp.check_point_exact("origin", fog.origin, &json["origin"]);
    cmp.check_f64_exact("step", fog.step, json_f64_bits(&json["step"]));
    cmp.check_rect_exact("worldRect", fog.world_rect(), &json["worldRect"]);

    let planes: [(&str, &[u8], &str); 6] = [
        ("noise", fog.noise(), "terra-fog/noise.u8.bin"),
        ("light", fog.light(), "terra-fog/light.u8.bin"),
        ("delay", fog.delay(), "terra-fog/delay.u8.bin"),
        ("warpX", fog.warp_x_bytes(), "terra-fog/warpX.i8.bin"),
        ("warpY", fog.warp_y_bytes(), "terra-fog/warpY.i8.bin"),
        ("fine", fog.fine(), "terra-fog/fine.u8.bin"),
    ];
    for (name, actual, rel) in planes {
        let expected = read_oracle_bytes(&root, rel);
        cmp.check_eq(&format!("{name}.len"), actual.len(), expected.len());
        for (idx, (&a, &e)) in actual.iter().zip(&expected).enumerate() {
            cmp.check_eq(&format!("{name}[{idx}]"), a, e);
        }
    }

    cmp.finish();
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_terra_emblems_bit_exact() {
    let root = oracle_dir();
    let json = read_oracle_json(&root, "terra-emblems.json");
    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();
    let emblems = TerraEmblems::decode(&read_resource("TerraEmblems.bin"), &map)
        .expect("TerraEmblems.bin must decode");

    let mut cmp = Comparison::new("terra-emblems (bit-exact)");
    cmp.check_eq("side", emblems.side as u64, json["side"].as_u64().unwrap());
    cmp.check_eq(
        "count",
        emblems.emblems.len() as u64,
        json["count"].as_u64().unwrap(),
    );
    cmp.check_eq(
        "byteCount",
        emblems.byte_count() as u64,
        json["byteCount"].as_u64().unwrap(),
    );

    for entry in json["emblems"].as_array().unwrap() {
        let id = entry["id"].as_str().unwrap();
        let actual = emblems
            .emblem(id)
            .unwrap_or_else(|| panic!("missing emblem {id}"));
        let box_rect = Rect {
            x: actual.x as f64,
            y: actual.y as f64,
            width: actual.width as f64,
            height: actual.height as f64,
        };
        cmp.check_rect_exact(&format!("emblem[{id}].box"), box_rect, &entry["box"]);
        cmp.check_f64_exact(
            &format!("emblem[{id}].side"),
            actual.side as f64,
            json_f64_bits(&entry["side"]),
        );
        cmp.check_eq(
            &format!("emblem[{id}].mask.width"),
            actual.width as u64,
            entry["mask"]["width"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("emblem[{id}].mask.height"),
            actual.height as u64,
            entry["mask"]["height"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("emblem[{id}].mask.bytesPerRow"),
            actual.width as u64,
            entry["mask"]["bytesPerRow"].as_u64().unwrap(),
        );
        cmp.check_eq(
            &format!("emblem[{id}].mask.bufferBytes"),
            actual.mask.len() as u64,
            entry["mask"]["bufferBytes"].as_u64().unwrap(),
        );

        let rel = entry["maskFile"]["path"].as_str().unwrap();
        let expected_mask = read_oracle_bytes(&root, rel);
        cmp.check_eq(
            &format!("emblem[{id}].mask.len"),
            actual.mask.len(),
            expected_mask.len(),
        );
        for (idx, (&a, &e)) in actual.mask.iter().zip(&expected_mask).enumerate() {
            cmp.check_eq(&format!("emblem[{id}].mask[{idx}]"), a, e);
        }
    }

    cmp.finish();
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_operation_codes_bit_exact() {
    let root = oracle_dir();
    let json = read_oracle_json(&root, "operation-codes.json");
    let codes = OperationCodeTable::decode(&read_resource("OperationCodes.bin"))
        .expect("OperationCodes.bin must decode");

    let mut cmp = Comparison::new("operation-codes (bit-exact)");
    cmp.check_eq(
        "han.first",
        codes.han.first as u64,
        json["han"]["first"].as_u64().unwrap(),
    );
    cmp.check_eq(
        "han.count",
        codes.han.letters.len() as u64,
        json["han"]["count"].as_u64().unwrap(),
    );
    let han_bin = read_oracle_bytes(&root, "operation-codes/han.u8.bin");
    for (idx, (&a, &e)) in codes.han.letters.iter().zip(&han_bin).enumerate() {
        cmp.check_eq(&format!("han[{idx}]"), a, e);
    }

    cmp.check_eq(
        "kana.first",
        codes.kana.first as u64,
        json["kana"]["first"].as_u64().unwrap(),
    );
    cmp.check_eq(
        "kana.count",
        codes.kana.letters.len() as u64,
        json["kana"]["count"].as_u64().unwrap(),
    );
    let kana_bin = read_oracle_bytes(&root, "operation-codes/kana.u8.bin");
    for (idx, (&a, &e)) in codes.kana.letters.iter().zip(&kana_bin).enumerate() {
        cmp.check_eq(&format!("kana[{idx}]"), a, e);
    }

    let initials_json = json["hangulInitials"]["bytes"].as_array().unwrap();
    cmp.check_eq(
        "hangulInitials.len",
        codes.hangul_initials.len(),
        initials_json.len(),
    );
    for (idx, (&a, e)) in codes.hangul_initials.iter().zip(initials_json).enumerate() {
        cmp.check_eq(
            &format!("hangulInitials[{idx}]"),
            a as u64,
            e.as_u64().unwrap(),
        );
    }

    let vowels_json = json["hangulVowels"]["bytes"].as_array().unwrap();
    cmp.check_eq(
        "hangulVowels.len",
        codes.hangul_vowels.len(),
        vowels_json.len(),
    );
    for (idx, (&a, e)) in codes.hangul_vowels.iter().zip(vowels_json).enumerate() {
        cmp.check_eq(
            &format!("hangulVowels[{idx}]"),
            a as u64,
            e.as_u64().unwrap(),
        );
    }

    // Check table_initial against initial-of-bmp.u8.bin for every scalar in the
    // four table-driven ranges (Foundation folding of other scalars is out of core scope).
    let bmp = read_oracle_bytes(&root, "operation-codes/initial-of-bmp.u8.bin");
    assert_eq!(bmp.len(), 65536);
    for range in [
        0xAC00u32..=0xD7A3u32, // Hangul syllables
        0x30A1u32..=0x30F6u32, // Katakana
        0x3041u32..=0x3096u32, // Hiragana
        0x3400u32..=0x9FFFu32, // Han
    ] {
        for scalar in range {
            let actual = codes.table_initial(scalar).unwrap_or(0);
            let expected = bmp[scalar as usize];
            cmp.check_eq(&format!("table_initial(U+{scalar:04X})"), actual, expected);
        }
    }

    cmp.finish();
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_hover_grid_bit_exact() {
    let root = oracle_dir();
    let json = read_oracle_json(&root, "derived/hover-grid.json");
    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();
    let hover = TerraHoverGrid::build(&map);

    let mut cmp = Comparison::new("hover-grid (bit-exact)");
    cmp.check_f64_exact("step", hover.step, json_f64_bits(&json["step"]));
    cmp.check_eq(
        "columns",
        hover.columns as u64,
        json["columns"].as_u64().unwrap(),
    );
    cmp.check_eq("rows", hover.rows as u64, json["rows"].as_u64().unwrap());

    let expected_owners = read_oracle_bytes(&root, "derived/hover.owners.u8.bin");
    cmp.check_eq("owners.len", hover.owners.len(), expected_owners.len());
    for (idx, (&a, &e)) in hover.owners.iter().zip(&expected_owners).enumerate() {
        cmp.check_eq(&format!("owners[{idx}]"), a, e);
    }

    cmp.finish();
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_sector_geometry_exact_and_1ulp() {
    let root = oracle_dir();
    let json = read_oracle_json(&root, "derived/sector-geometry.json");
    let path_points = read_le_f64(&read_oracle_bytes(
        &root,
        "derived/sector-paths.points.f64.bin",
    ));
    let edge_points = read_le_f64(&read_oracle_bytes(
        &root,
        "derived/sector-edges.points.f64.bin",
    ));
    let edge_sides = read_oracle_bytes(&root, "derived/sector-edges.side.u8.bin");

    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();
    let geometries = TerraSectorGeometry::build_all(&map);

    let mut exact_cmp = Comparison::new(
        "sector-geometry (bit-exact: colours, rings, ovals, Aegir bounds, edge counts/sides)",
    );
    let mut wash_cmp = Comparison::new("sector-geometry wash corners (1-ulp f64, cos/sin)");
    let mut edge_pts_cmp = Comparison::new("sector-geometry edge ends (1-ulp f64, cos/sin)");
    let mut bounds_cmp = Comparison::new("sector-geometry land bounds (1-ulp f64, cos/sin)");

    let sectors_json = json["sectors"].as_array().unwrap();
    exact_cmp.check_eq("sectors.len", geometries.len(), sectors_json.len());

    let mut edge_cursor = 0usize;
    for (idx, (geom, sjson)) in geometries.iter().zip(sectors_json).enumerate() {
        // Nation colour: plain k/255 in f64, alpha = 1.0 (bit-exact).
        let nation_comps = sjson["colour"]["components"].as_array().unwrap();
        let expected_nation = [
            geom.colour.red as f64 / 255.0,
            geom.colour.green as f64 / 255.0,
            geom.colour.blue as f64 / 255.0,
            1.0,
        ];
        for (c, (&actual, comp_json)) in expected_nation.iter().zip(nation_comps).enumerate() {
            exact_cmp.check_f64_exact(
                &format!("sector[{idx}].colour[{c}]"),
                actual,
                json_f64_bits(comp_json),
            );
        }

        // Border tones: unique stepped tones sorted by (r << 16 | g << 8 | b),
        // mixed with white via `k/255 + (1 - k/255) * 0.42` in f64 (bit-exact).
        let mut border_keys = BTreeMap::new();
        for edge in &geom.edges {
            let key = ((edge.tone.red as u32) << 16)
                | ((edge.tone.green as u32) << 8)
                | (edge.tone.blue as u32);
            border_keys.entry(key).or_insert(edge.tone);
        }
        let borders_json = sjson["borders"].as_array().unwrap();
        exact_cmp.check_eq(
            &format!("sector[{idx}].borders.len"),
            border_keys.len(),
            borders_json.len(),
        );
        for (b_idx, ((_, tone), bjson)) in border_keys.iter().zip(borders_json).enumerate() {
            let mix = |k: u8| -> f64 {
                let s = (k as f64) / 255.0;
                s + (1.0 - s) * OUTLINE_TINT
            };
            let actual_border = [mix(tone.red), mix(tone.green), mix(tone.blue), 1.0];
            let bcomps = bjson["colour"]["components"].as_array().unwrap();
            for (c, (&actual, comp_json)) in actual_border.iter().zip(bcomps).enumerate() {
                exact_cmp.check_f64_exact(
                    &format!("sector[{idx}].border[{b_idx}].colour[{c}]"),
                    actual,
                    json_f64_bits(comp_json),
                );
            }
        }

        // Ring centre and radius (bit-exact; uses sqrt only, no cos/sin/hypot).
        exact_cmp.check_point_exact(
            &format!("sector[{idx}].ring.centre"),
            geom.ring_centre,
            &sjson["ring"]["centre"],
        );
        exact_cmp.check_f64_exact(
            &format!("sector[{idx}].ring.radius"),
            geom.ring_radius,
            json_f64_bits(&sjson["ring"]["radius"]),
        );

        // Oval centre and radii (bit-exact).
        if sjson["oval"].is_null() {
            exact_cmp.check_eq(
                &format!("sector[{idx}].oval.is_none"),
                geom.oval.is_none(),
                true,
            );
        } else {
            let oval = geom.oval.expect("expected Aegir oval");
            exact_cmp.check_point_exact(
                &format!("sector[{idx}].oval.centre"),
                oval.centre,
                &sjson["oval"]["centre"],
            );
            exact_cmp.check_f64_exact(
                &format!("sector[{idx}].oval.radii.width"),
                oval.radii.width,
                json_f64_bits(&sjson["oval"]["radii"]["width"]),
            );
            exact_cmp.check_f64_exact(
                &format!("sector[{idx}].oval.radii.height"),
                oval.radii.height,
                json_f64_bits(&sjson["oval"]["radii"]["height"]),
            );
        }

        // Land sectors' wash hexagon corners (1-ulp f64: uses cos/sin).
        if geom.oval.is_none() {
            let corners = TerraSectorGeometry::wash_corners(&map, idx);
            let point_offset = sjson["wash"]["pointOffset"].as_u64().unwrap() as usize;
            let point_count = sjson["wash"]["pointCount"].as_u64().unwrap() as usize;
            exact_cmp.check_eq(
                &format!("sector[{idx}].wash.pointCount"),
                corners.len(),
                point_count,
            );
            for (k, pt) in corners.iter().enumerate() {
                let base = (point_offset + k) * 2;
                wash_cmp.check_f64_ulp(
                    &format!("sector[{idx}].wash[{k}].x"),
                    pt.x,
                    path_points[base].to_bits(),
                    1,
                );
                wash_cmp.check_f64_ulp(
                    &format!("sector[{idx}].wash[{k}].y"),
                    pt.y,
                    path_points[base + 1].to_bits(),
                    1,
                );
            }
        }

        // Sector geometry bounds: 1-ulp f64 for land sectors (from cos/sin hexagon corners);
        // bit-exact for Aegir (from oval centre/radii arithmetic, no trig).
        if geom.oval.is_none() {
            bounds_cmp.check_rect_ulp(
                &format!("sector[{idx}].bounds"),
                geom.bounds,
                &sjson["bounds"],
                1,
            );
        } else {
            exact_cmp.check_rect_exact(
                &format!("sector[{idx}].bounds"),
                geom.bounds,
                &sjson["bounds"],
            );
        }

        // Edges: exact count, offset and side; 1-ulp f64 for a/b endpoints (cos/sin).
        let edge_offset = sjson["edges"]["offset"].as_u64().unwrap() as usize;
        let edge_count = sjson["edges"]["count"].as_u64().unwrap() as usize;
        exact_cmp.check_eq(
            &format!("sector[{idx}].edges.offset"),
            edge_cursor,
            edge_offset,
        );
        exact_cmp.check_eq(
            &format!("sector[{idx}].edges.count"),
            geom.edges.len(),
            edge_count,
        );
        for (e_idx, edge) in geom.edges.iter().enumerate() {
            let global = edge_offset + e_idx;
            exact_cmp.check_eq(
                &format!("sector[{idx}].edge[{e_idx}].side"),
                edge.side,
                edge_sides[global],
            );
            let base = global * 4;
            edge_pts_cmp.check_f64_ulp(
                &format!("sector[{idx}].edge[{e_idx}].a.x"),
                edge.a.x,
                edge_points[base].to_bits(),
                1,
            );
            edge_pts_cmp.check_f64_ulp(
                &format!("sector[{idx}].edge[{e_idx}].a.y"),
                edge.a.y,
                edge_points[base + 1].to_bits(),
                1,
            );
            edge_pts_cmp.check_f64_ulp(
                &format!("sector[{idx}].edge[{e_idx}].b.x"),
                edge.b.x,
                edge_points[base + 2].to_bits(),
                1,
            );
            edge_pts_cmp.check_f64_ulp(
                &format!("sector[{idx}].edge[{e_idx}].b.y"),
                edge.b.y,
                edge_points[base + 3].to_bits(),
                1,
            );
        }
        edge_cursor += geom.edges.len();
    }

    exact_cmp.finish();
    wash_cmp.finish();
    edge_pts_cmp.finish();
    bounds_cmp.finish();
}

#[test]
#[ignore = "needs the Mac Terra oracle (HUD_TERRA_ORACLE)"]
fn oracle_edge_exact_and_1ulp() {
    let root = oracle_dir();
    let json = read_oracle_json(&root, "derived/edge.json");
    let expected_squares = read_oracle_bytes(&root, "derived/edge.squares.u8.bin");
    let expected_outward = read_le_i16(&read_oracle_bytes(&root, "derived/edge.outward.i16.bin"));
    let expected_reach = read_le_f32(&read_oracle_bytes(&root, "derived/edge.reach.f32.bin"));
    let expected_distance = read_le_f32(&read_oracle_bytes(&root, "derived/edge.distance.f32.bin"));

    let map = TerraMap::decode(&read_resource("Terra.bin")).unwrap();
    let (edge, distance) = TerraEdge::build_with_distance(&map);

    let mut exact_cmp =
        Comparison::new("edge (bit-exact: origin, dims, squares, outward, bounds, places)");
    exact_cmp.check_point_exact("origin", edge.origin, &json["origin"]);
    exact_cmp.check_eq(
        "columns",
        edge.columns as u64,
        json["columns"].as_u64().unwrap(),
    );
    exact_cmp.check_eq("rows", edge.rows as u64, json["rows"].as_u64().unwrap());
    exact_cmp.check_rect_exact("openBounds", edge.open_bounds, &json["openBounds"]);
    exact_cmp.check_rect_exact("pictureRect", edge.picture_rect, &json["pictureRect"]);

    let places_json = json["places"].as_array().unwrap();
    exact_cmp.check_eq("places.len", edge.places.len(), places_json.len());
    for (idx, (pt, pjson)) in edge.places.iter().zip(places_json).enumerate() {
        exact_cmp.check_point_exact(&format!("places[{idx}]"), *pt, pjson);
    }

    exact_cmp.check_eq("squares.len", edge.squares.len(), expected_squares.len());
    for (idx, (&a, &e)) in edge.squares.iter().zip(&expected_squares).enumerate() {
        exact_cmp.check_eq(&format!("squares[{idx}]"), a, e);
    }
    exact_cmp.check_eq("outward.len", edge.outward.len(), expected_outward.len());
    for (idx, (&a, &e)) in edge.outward.iter().zip(&expected_outward).enumerate() {
        exact_cmp.check_eq(&format!("outward[{idx}]"), a, e);
    }

    // `edge.distance` uses `f64::hypot` for Aegir's sea oval distances.
    let mut dist_cmp = Comparison::new("edge.distance (1-ulp f32, hypot for Aegir oval)");
    exact_cmp.check_eq("distance.len", distance.len(), expected_distance.len());
    for (idx, (&a, &e)) in distance.iter().zip(&expected_distance).enumerate() {
        dist_cmp.check_f32_ulp(&format!("distance[{idx}]"), a, e.to_bits(), 1);
    }

    // `edge.reach` uses `pan_aspect()` which computes `cos(26 deg)` via platform libm.
    let mut reach_cmp = Comparison::new("edge.reach (1-ulp f32, cos(26 deg) in pan_aspect)");
    exact_cmp.check_eq("reach.len", edge.reach.len(), expected_reach.len());
    for (idx, (&a, &e)) in edge.reach.iter().zip(&expected_reach).enumerate() {
        reach_cmp.check_f32_ulp(&format!("reach[{idx}]"), a, e.to_bits(), 1);
    }

    exact_cmp.finish();
    dist_cmp.finish();
    reach_cmp.finish();
}
