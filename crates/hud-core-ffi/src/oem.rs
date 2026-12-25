//! Batch OEM interfaces. The catalog retains parsed sparse rows between frames.
//! See hud_oem.h for lifetime, exclusivity and output ownership.
use super::{
    checked, free_raw_slice, hud_str_to_rust, input_slice, layout, slice_from_arena, vec_into_raw,
    HudPoint, HudRect, HudStatus, HudStr, StringArena,
};
use hud_core::oem::{self, Asset, Lighting, Manifest, Marker, Point, Rect, Source, View};
use hud_core::Status;
use std::ptr;

#[repr(C)]
#[derive(Default)]
pub struct HudOemAsset {
    path: HudStr,
    sha256: HudStr,
    bytes: usize,
}

#[repr(C)]
pub struct HudOemRegion {
    id: HudStr,
    bounds: HudRect,
    min_zoom: f64,
    max_zoom: f64,
    native_zoom: u32,
    satellite: u32,
    floors: *const HudStr,
    floor_count: usize,
    main_floor: usize,
    points: *const HudOemAsset,
    point_count: usize,
}

#[repr(C)]
#[derive(Default)]
pub struct HudOemSource {
    owner: *mut Catalog,
    release: HudStr,
    asset: HudOemAsset,
    regions: *const HudOemRegion,
    region_count: usize,
    default_region: usize,
}

struct Catalog {
    source: Source,
    strings: StringArena,
    regions: Vec<HudOemRegion>,
    floors: Vec<Vec<HudStr>>,
    points: Vec<Vec<HudOemAsset>>,
}

impl Catalog {
    fn manifest(&self) -> Result<&Manifest, Status> {
        match &self.source {
            Source::Manifest(manifest) => Ok(manifest),
            _ => Err(Status::InvalidArgument),
        }
    }

    fn pack(source: Source) -> HudOemSource {
        let mut catalog = Box::new(Self {
            source,
            strings: StringArena::new(),
            regions: Vec::new(),
            floors: Vec::new(),
            points: Vec::new(),
        });
        let mut out = HudOemSource::default();
        let strings = &mut catalog.strings;
        let pack_asset =
            |s: &mut StringArena, a: &Asset| (s.push(&a.path), s.push(&a.sha256), a.bytes);
        let asset = match &catalog.source {
            Source::Pointer(manifest) => manifest,
            Source::Manifest(release) => &release.types,
        };
        let (path, hash, bytes) = pack_asset(strings, asset);
        if let Source::Manifest(m) = &catalog.source {
            let release = strings.push(&m.release);
            let names: Vec<_> = m
                .regions
                .iter()
                .map(|r| {
                    let id = strings.push(&r.id);
                    let floors: Vec<_> = r.floors().map(|name| strings.push(name)).collect();
                    let points: Vec<_> = r.points.iter().map(|a| pack_asset(strings, a)).collect();
                    (id, floors, points)
                })
                .collect();
            // No more pushes to the string arena after this point.
            let text = |span| unsafe { slice_from_arena(strings.bytes.as_ptr(), span) };
            out.release = text(release);
            out.default_region = m.default_region;
            for (index, (id, floors, points)) in names.into_iter().enumerate() {
                let r = &m.regions[index];
                let floors: Vec<_> = floors.into_iter().map(text).collect();
                let points: Vec<_> = points
                    .into_iter()
                    .map(|(path, hash, bytes)| HudOemAsset {
                        path: text(path),
                        sha256: text(hash),
                        bytes,
                    })
                    .collect();
                catalog.regions.push(HudOemRegion {
                    id: text(id),
                    bounds: r.bounds.into(),
                    min_zoom: r.min_zoom,
                    max_zoom: r.max_zoom,
                    native_zoom: r.native_zoom.into(),
                    satellite: m.has_satellite(index) as u32,
                    floors: floors.as_ptr(),
                    floor_count: floors.len(),
                    main_floor: r.main,
                    points: if points.is_empty() {
                        ptr::null()
                    } else {
                        points.as_ptr()
                    },
                    point_count: points.len(),
                });
                catalog.floors.push(floors);
                catalog.points.push(points);
            }
            out.regions = catalog.regions.as_ptr();
            out.region_count = catalog.regions.len();
        }
        let base = strings.bytes.as_ptr();
        out.asset = HudOemAsset {
            path: unsafe { slice_from_arena(base, path) },
            sha256: unsafe { slice_from_arena(base, hash) },
            bytes,
        };
        out.owner = Box::into_raw(catalog);
        out
    }
}

/// # Safety
/// Readable input and writable zeroed output, with no overlap.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_source_decode(
    data: *const u8,
    len: usize,
    out: *mut HudOemSource,
) -> HudStatus {
    checked(|| {
        let out = unsafe { out.as_mut() }.ok_or(Status::InvalidArgument)?;
        if !out.owner.is_null()
            || !out.regions.is_null()
            || !out.release.data.is_null()
            || !out.asset.path.data.is_null()
            || !out.asset.sha256.data.is_null()
            || len > oem::MAX_JSON
        {
            return Err(Status::InvalidArgument);
        }
        *out = Catalog::pack(Source::decode(unsafe { input_slice(data, len) }?)?);
        Ok(())
    })
}

/// # Safety
/// Null or an exclusively owned source returned by this library.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_source_free(source: *mut HudOemSource) {
    if let Some(source) = unsafe { source.as_mut() } {
        let old = std::mem::take(source);
        if !old.owner.is_null() {
            unsafe {
                drop(Box::from_raw(old.owner));
            }
        }
    }
}

/// # Safety
/// Exclusive live source and readable input bytes.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_satellite_replace(
    source: *mut HudOemSource,
    data: *const u8,
    len: usize,
) -> HudStatus {
    checked(|| {
        let catalog = unsafe { source.as_mut().and_then(|s| s.owner.as_mut()) }
            .ok_or(Status::InvalidArgument)?;
        let Source::Manifest(m) = &mut catalog.source else {
            return Err(Status::InvalidArgument);
        };
        if len > oem::MAX_JSON {
            return Err(Status::InvalidArgument);
        }
        m.replace_satellites(unsafe { input_slice(data, len) }?)?;
        for (i, r) in catalog.regions.iter_mut().enumerate() {
            r.satellite = m.has_satellite(i) as u32;
        }
        Ok(())
    })
}

unsafe fn manifest<'a>(source: *const HudOemSource) -> Result<&'a Manifest, Status> {
    unsafe { source.as_ref().and_then(|s| s.owner.as_ref()) }
        .ok_or(Status::InvalidArgument)?
        .manifest()
}

#[repr(C)]
pub struct HudOemProjection {
    region: usize,
    subregion: HudStr,
    map_id: HudStr,
    level_id: HudStr,
    position: HudPoint,
    space: u32,
}

#[repr(C)]
pub struct HudOemPosition {
    region: usize,
    position: HudPoint,
}

/// # Safety
/// Live source, readable input array/UTF-8 and distinct writable output array
/// of at least count elements.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_project(
    source: *const HudOemSource,
    input: *const HudOemProjection,
    count: usize,
    out: *mut HudOemPosition,
) -> HudStatus {
    checked(|| {
        let m = unsafe { manifest(source) }?;
        if count != 0 && out.is_null() {
            return Err(Status::InvalidArgument);
        }
        let input = unsafe { input_slice(input, count) }?;
        for (index, p) in input.iter().enumerate() {
            let point = Point::from(p.position);
            if !point.is_finite() {
                return Err(Status::InvalidArgument);
            }
            let (region, position) = if matches!(p.space, 5 | 6) {
                let map = unsafe { hud_str_to_rust(p.map_id) }?;
                let level = unsafe { hud_str_to_rust(p.level_id) }?;
                m.locate_player(map, level, point)
                    .map(|(i, map, game)| (i, if p.space == 5 { map } else { game }))
                    .unwrap_or((usize::MAX, Point::new(0., 0.)))
            } else {
                let r = m.regions.get(p.region).ok_or(Status::InvalidArgument)?;
                let mut area = unsafe { hud_str_to_rust(p.subregion) }?;
                if matches!(p.space, 2 | 3) && p.level_id.len != 0 {
                    area = r.projection_area(unsafe { hud_str_to_rust(p.level_id) }?, area);
                }
                let result = match p.space {
                    0 => r.plane(point),
                    1 => r.map(point),
                    2 => r.from_game(area, point, false),
                    3 => r.to_game(area, point),
                    4 => r.from_game(area, point, true),
                    _ => return Err(Status::InvalidArgument),
                };
                (p.region, result)
            };
            if !position.is_finite() {
                return Err(Status::InvalidArgument);
            }
            unsafe {
                out.add(index).write(HudOemPosition {
                    region,
                    position: position.into(),
                });
            }
        }
        Ok(())
    })
}

#[repr(C)]
pub struct HudOemTile {
    x: i32,
    y: i32,
    url: HudStr,
    version: HudStr,
}

#[repr(C)]
#[derive(Default)]
pub struct HudOemTiles {
    tiles: *mut HudOemTile,
    len: usize,
    strings: *mut u8,
    string_len: usize,
    view: u32,
    zoom: u32,
    span: f64,
    draw_scale: f64,
}

/// # Safety
/// Live source; the caller owns a zeroed writable output.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_tiles(
    source: *const HudOemSource,
    region: usize,
    floor: usize,
    lighting: u32,
    dark: u32,
    zoom: f64,
    rect: HudRect,
    out: *mut HudOemTiles,
) -> HudStatus {
    checked(|| {
        let out = unsafe { out.as_mut() }.ok_or(Status::InvalidArgument)?;
        if !out.tiles.is_null() || !out.strings.is_null() || dark > 1 {
            return Err(Status::InvalidArgument);
        }
        let light = match lighting {
            0 => None,
            1 => Some(Lighting::Theme),
            2 => Some(Lighting::Day),
            3 => Some(Lighting::Night),
            _ => return Err(Status::InvalidArgument),
        };
        let area = Rect::from(rect);
        let plan =
            unsafe { manifest(source) }?.tiles(region, floor, light, dark != 0, zoom, area)?;
        let mut arena = StringArena::new();
        let spans: Vec<_> = plan
            .tiles
            .iter()
            .map(|t| {
                (
                    arena.push(&t.url),
                    t.version.as_ref().map(|v| arena.push(v)),
                )
            })
            .collect();
        let (strings, string_len) = arena.into_raw();
        let text = |s| unsafe { slice_from_arena(strings, s) };
        let items = plan
            .tiles
            .iter()
            .zip(spans)
            .map(|(t, (url, v))| HudOemTile {
                x: t.x,
                y: t.y,
                url: text(url),
                version: v.map(text).unwrap_or_default(),
            })
            .collect();
        let (tiles, len) = vec_into_raw(items);
        *out = HudOemTiles {
            tiles,
            len,
            strings,
            string_len,
            zoom: plan.zoom.into(),
            span: plan.span,
            draw_scale: plan.draw_scale,
            view: match plan.view {
                View::Floor => 0,
                View::SdkSatellite => 1,
                View::Day => 2,
                View::Night => 3,
            },
        };
        Ok(())
    })
}

/// # Safety
/// Null or a writable result returned by hud_oem_tiles.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_tiles_free(out: *mut HudOemTiles) {
    if let Some(out) = unsafe { out.as_mut() } {
        let old = std::mem::take(out);
        unsafe {
            free_raw_slice(old.tiles, old.len);
            free_raw_slice(old.strings, old.string_len);
        }
    }
}

#[repr(C)]
pub struct HudOemPointFile {
    pub area: HudStr,
    pub data: *const u8,
    pub len: usize,
}

#[repr(C)]
pub struct HudOemPoint {
    id: HudStr,
    kind: HudStr,
    subregion: HudStr,
    position: HudPoint,
    height: f64,
    has_height: u32,
    tier: i32,
}

#[repr(C)]
#[derive(Default)]
pub struct HudOemPoints {
    points: *mut HudOemPoint,
    len: usize,
    strings: *mut u8,
    string_len: usize,
}

/// # Safety
/// Readable array of files, bytes and UTF-8 names; writable, zeroed output.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_points_decode(
    data: *const HudOemPointFile,
    len: usize,
    out: *mut HudOemPoints,
) -> HudStatus {
    checked(|| {
        let out = unsafe { out.as_mut() }.ok_or(Status::InvalidArgument)?;
        if !out.points.is_null() || !out.strings.is_null() {
            return Err(Status::InvalidArgument);
        }
        let inputs = unsafe { input_slice(data, len) }?;
        let mut files = Vec::new();
        for file in inputs {
            if file.len > oem::MAX_JSON || file.area.len > 256 {
                return Err(Status::InvalidArgument);
            }
            files.push(unsafe {
                (
                    hud_str_to_rust(file.area)?,
                    input_slice(file.data, file.len)?,
                )
            });
        }
        let decoded = oem::decode_points(&files)?;
        let mut arena = StringArena::new();
        let spans: Vec<_> = decoded
            .iter()
            .map(|p| {
                (
                    arena.push(&p.id),
                    arena.push(&p.kind),
                    arena.push(&p.subregion),
                )
            })
            .collect();
        let (strings, string_len) = arena.into_raw();
        let text = |s| unsafe { slice_from_arena(strings, s) };
        let items = decoded
            .into_iter()
            .zip(spans)
            .map(|(p, (id, kind, area))| HudOemPoint {
                id: text(id),
                kind: text(kind),
                subregion: text(area),
                position: p.position.into(),
                height: p.height.unwrap_or_default(),
                has_height: p.height.is_some() as u32,
                tier: p.tier,
            })
            .collect();
        let (points, len) = vec_into_raw(items);
        *out = HudOemPoints {
            points,
            len,
            strings,
            string_len,
        };
        Ok(())
    })
}

/// # Safety
/// Null or a writable result returned by hud_oem_points_decode.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_points_free(out: *mut HudOemPoints) {
    if let Some(out) = unsafe { out.as_mut() } {
        let old = std::mem::take(out);
        unsafe {
            free_raw_slice(old.points, old.len);
            free_raw_slice(old.strings, old.string_len);
        }
    }
}

#[repr(C)]
pub struct HudOemMarker {
    position: HudPoint,
    kind: u32,
    flags: u32,
}

#[repr(C)]
pub struct HudOemCluster {
    position: HudPoint,
    start: usize,
    count: usize,
}

#[repr(C)]
#[derive(Default)]
pub struct HudOemClusters {
    groups: *mut HudOemCluster,
    len: usize,
    members: *mut usize,
    member_count: usize,
}

/// # Safety
/// Readable marker array and a separate zeroed writable result.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_group(
    input: *const HudOemMarker,
    count: usize,
    zoom: f64,
    min_zoom: f64,
    stacks: u32,
    hide_collected: u32,
    out: *mut HudOemClusters,
) -> HudStatus {
    checked(|| {
        let out = unsafe { out.as_mut() }.ok_or(Status::InvalidArgument)?;
        if !out.groups.is_null() || !out.members.is_null() || stacks > 1 || hide_collected > 1 {
            return Err(Status::InvalidArgument);
        }
        let input = unsafe { input_slice(input, count) }?;
        let mut markers = Vec::with_capacity(count);
        for m in input {
            if m.flags & !15 != 0 {
                return Err(Status::InvalidArgument);
            }
            markers.push(Marker {
                position: Point::from(m.position),
                kind: (m.kind != u32::MAX).then_some(m.kind),
                shown: m.flags & 1 != 0,
                bare: m.flags & 2 != 0,
                collected: m.flags & 4 != 0,
                extra: m.flags & 8 != 0,
            });
        }
        let clusters = oem::clusters(&markers, zoom, min_zoom, stacks != 0, hide_collected != 0)?;
        let mut members = Vec::with_capacity(count);
        let groups = clusters
            .into_iter()
            .map(|group| {
                let span = HudOemCluster {
                    position: group.position.into(),
                    start: members.len(),
                    count: group.members.len(),
                };
                members.extend(group.members);
                span
            })
            .collect();
        let (groups, len) = vec_into_raw(groups);
        let (members, member_count) = vec_into_raw(members);
        *out = HudOemClusters {
            groups,
            len,
            members,
            member_count,
        };
        Ok(())
    })
}

/// # Safety
/// Null or a writable result returned by hud_oem_group.
#[no_mangle]
pub unsafe extern "C" fn hud_oem_clusters_free(out: *mut HudOemClusters) {
    if let Some(out) = unsafe { out.as_mut() } {
        let old = std::mem::take(out);
        unsafe {
            free_raw_slice(old.groups, old.len);
            free_raw_slice(old.members, old.member_count);
        }
    }
}

pub(crate) fn abi_layout(which: u32) -> Option<(usize, usize)> {
    Some(match which {
        48 => layout::<HudOemAsset>(),
        49 => layout::<HudOemRegion>(),
        50 => layout::<HudOemSource>(),
        51 => layout::<HudOemProjection>(),
        52 => layout::<HudOemPosition>(),
        53 => layout::<HudOemTile>(),
        54 => layout::<HudOemTiles>(),
        55 => layout::<HudOemPointFile>(),
        56 => layout::<HudOemPoint>(),
        57 => layout::<HudOemPoints>(),
        58 => layout::<HudOemMarker>(),
        59 => layout::<HudOemCluster>(),
        60 => layout::<HudOemClusters>(),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    const MANIFEST: &[u8] = br#"{
        "schemaVersion":1,"releaseId":"r", "types":{"path":"type.json","bytes":10,
        "sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
        "regions":[{"id":"Map","dimensions":[5,6],"boundsOffset":{"x":0,"z":0},
          "tileSize":200,"minZoom":0,"maxZoom":3,"maxNativeZoom":1,
          "floors":[{"id":"M","tileTemplate":"{z}/{x}/{y}.webp"}],
          "coverage":{"0":{"M":{"0":[0,1]}}},"points":[]}]
    }"#;

    #[test]
    fn oem_catalog_views_and_tile_ownership() {
        unsafe {
            let mut source = HudOemSource::default();
            assert_eq!(
                hud_oem_source_decode(ptr::null(), 1, &mut source),
                Status::InvalidArgument.as_i32()
            );
            assert_eq!(
                hud_oem_source_decode(MANIFEST.as_ptr(), MANIFEST.len(), &mut source),
                0
            );
            assert_eq!(
                hud_oem_source_decode(MANIFEST.as_ptr(), MANIFEST.len(), &mut source),
                Status::InvalidArgument.as_i32()
            );
            let site = br#"{"Map":{"version":"rel","coverage":{"0":{"M":{"0":[0,1]}}}}}"#;
            assert_eq!(
                hud_oem_satellite_replace(&mut source, site.as_ptr(), site.len()),
                0
            );
            assert_eq!((*source.regions).satellite, 1);
            assert_eq!(hud_str_to_rust(*(*source.regions).floors).unwrap(), "M");
            let mut tiles = HudOemTiles::default();
            let rect = HudRect {
                x: 0.,
                y: 0.,
                width: 400.,
                height: 400.,
            };
            assert_eq!(hud_oem_tiles(&source, 0, 0, 1, 1, 0., rect, &mut tiles), 0);
            let input = HudOemProjection {
                region: 0,
                subregion: HudStr::default(),
                map_id: HudStr::default(),
                level_id: HudStr::default(),
                space: 0,
                position: HudPoint { x: 3., y: 7. },
            };
            let mut out = HudOemPosition {
                region: 0,
                position: HudPoint::default(),
            };
            assert_eq!(hud_oem_project(&source, &input, 1, &mut out), 0);
            assert_eq!((out.position.x, out.position.y), (6., -14.));
            hud_oem_source_free(&mut source);
            hud_oem_source_free(&mut source);
            assert!(source.owner.is_null());
            assert_eq!(tiles.len, 1);
            assert_eq!(tiles.view, 3);
            assert!(hud_str_to_rust((*tiles.tiles).url)
                .unwrap()
                .ends_with("/Map/night/0/0_0.webp?v=rel"));
            hud_oem_tiles_free(&mut tiles);
            hud_oem_tiles_free(&mut tiles);
            assert!(tiles.tiles.is_null());
        }
    }

    #[test]
    fn oem_projection_distinguishes_the_city_from_its_interior() {
        let field = |s: &str| HudStr {
            data: s.as_ptr(),
            len: s.len(),
        };
        for name in ["Wuling", "Valley_4"] {
            let manifest = std::str::from_utf8(MANIFEST).unwrap().replace(
                r#""id":"Map""#,
                &format!(
                    r#""id":"{name}","subregions":[{{"id":"WL_2","gameTransform":{{
                        "scaleX":2,"scaleZ":3,"offsetX":10,"offsetZ":20}}}}]"#
                ),
            );
            unsafe {
                let mut source = HudOemSource::default();
                assert_eq!(
                    hud_oem_source_decode(manifest.as_ptr(), manifest.len(), &mut source),
                    0
                );
                for level in ["map02_lv002", "indie_dg005", ""] {
                    let mut request = HudOemProjection {
                        region: 0,
                        subregion: field("WL_2"),
                        map_id: HudStr::default(),
                        level_id: field(level),
                        space: 2,
                        position: HudPoint { x: 3., y: 7. },
                    };
                    let mut out = HudOemPosition {
                        region: 0,
                        position: HudPoint::default(),
                    };
                    assert_eq!(hud_oem_project(&source, &request, 1, &mut out), 0);
                    let expected = if name == "Wuling" && level == "map02_lv002" {
                        (3., 7.)
                    } else {
                        (16., 41.)
                    };
                    assert_eq!((out.position.x, out.position.y), expected);
                    request.space = 3;
                    request.position = out.position;
                    assert_eq!(hud_oem_project(&source, &request, 1, &mut out), 0);
                    assert_eq!((out.position.x, out.position.y), (3., 7.));
                }
                hud_oem_source_free(&mut source);
            }
        }
    }

    #[test]
    fn oem_point_and_group_batches() {
        unsafe {
            let bytes = br#"[[5,1,2,null,-1,"box"],[6,1,3,null,1,"box"]]"#;
            let file = HudOemPointFile {
                area: HudStr::default(),
                data: bytes.as_ptr(),
                len: bytes.len(),
            };
            let mut points = HudOemPoints::default();
            assert_eq!(hud_oem_points_decode(&file, 1, &mut points), 0);
            let input: Vec<_> = input_slice(points.points, points.len)
                .unwrap()
                .iter()
                .map(|p| HudOemMarker {
                    position: p.position,
                    kind: 1,
                    flags: 1,
                })
                .collect();
            hud_oem_points_free(&mut points);
            assert!(points.points.is_null());
            let mut groups = HudOemClusters::default();
            assert_eq!(
                hud_oem_group(input.as_ptr(), input.len(), 0., 0., 1, 0, &mut groups),
                0
            );
            assert_eq!(groups.len, 1);
            assert_eq!(
                input_slice(groups.members, groups.member_count).unwrap(),
                [0, 1]
            );
            assert_eq!((*groups.groups).position.x, 2.5);
            hud_oem_clusters_free(&mut groups);
            hud_oem_clusters_free(&mut groups);
            assert!(groups.members.is_null());
        }
    }
}
