//! Plain C ABI over `hud-core`.
//!
//! Exports return a `hud_status_t` (`i32`). Out structs passed to decode/query
//! functions must start zeroed (all pointer fields null) and must be released
//! with their matching `hud_*_free` calls.
//!
//! Release builds compile with `panic = "abort"`, so a panic in a release build
//! terminates the process; `catch_unwind` only converts panics into
//! `HUD_STATUS_INTERNAL_ERROR` in debug and test builds.

pub mod oem;
pub mod operation;
pub mod terra_camera;

use std::mem::{align_of, size_of};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;

use hud_core::operation_codes::OperationCodeTable;
use hud_core::terra_emblems::TerraEmblems;
use hud_core::terra_fog::TerraFogNoise;
use hud_core::terra_map::{
    Point, Rect, Size, TerraCellKind, TerraColour, TerraMap, TerraOval, NO_RULE,
};
use hud_core::terra_surface::{TerraEdge, TerraHoverGrid, TerraSectorGeometry, TerraSurfaceData};
use hud_core::Status;

/// C ABI status integer matching `hud_status_t` in `include/hud_core.h`.
pub type HudStatus = i32;

/// Heap-allocated byte buffer owned by the caller until passed to `hud_buffer_free`.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudBuffer {
    pub data: *mut u8,
    pub len: usize,
}

impl HudBuffer {
    pub const fn empty() -> Self {
        Self {
            data: ptr::null_mut(),
            len: 0,
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        !self.data.is_null()
    }

    fn from_bytes(bytes: &[u8]) -> Self {
        let (data, len) = vec_into_raw(bytes.to_vec());
        Self { data, len }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct HudPoint {
    pub x: f64,
    pub y: f64,
}

impl From<Point> for HudPoint {
    fn from(p: Point) -> Self {
        Self { x: p.x, y: p.y }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct HudSize {
    pub width: f64,
    pub height: f64,
}

impl From<Size> for HudSize {
    fn from(s: Size) -> Self {
        Self {
            width: s.width,
            height: s.height,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct HudRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl From<Rect> for HudRect {
    fn from(r: Rect) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct HudColour {
    pub red: u8,
    pub green: u8,
    pub blue: u8,
    pub _pad: u8,
}

impl From<TerraColour> for HudColour {
    fn from(c: TerraColour) -> Self {
        Self {
            red: c.red,
            green: c.green,
            blue: c.blue,
            _pad: 0,
        }
    }
}

/// Borrowed UTF-8 slice into a decoded batch struct's owned `string_data` buffer
/// (each string is also followed by a NUL terminator inside `string_data`).
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudStr {
    pub data: *const u8,
    pub len: usize,
}

impl Default for HudStr {
    fn default() -> Self {
        Self {
            data: ptr::null(),
            len: 0,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct HudTerraOval {
    pub centre: HudPoint,
    pub radii: HudSize,
}

impl From<TerraOval> for HudTerraOval {
    fn from(o: TerraOval) -> Self {
        Self {
            centre: o.centre.into(),
            radii: o.radii.into(),
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraSector {
    pub id: HudStr,
    pub code: HudStr,
    pub kind: u8,
    pub cost: u8,
    pub has_oval: u8,
    pub _pad: u8,
    pub colour: HudColour,
    pub neighbours: u32,
    pub cells_offset: u32,
    pub cells_len: u32,
    pub _pad2: u32,
    pub label: HudPoint,
    pub home: HudPoint,
    pub oval: HudTerraOval,
    pub bounds: HudRect,
    pub centroid: HudPoint,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraCity {
    pub id: HudStr,
    pub sector: u32,
    pub _pad: u32,
    pub position: HudPoint,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraPlace {
    pub id: HudStr,
    pub position: HudPoint,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraCell {
    pub id: u32,
    pub kind: u8,
    pub sector_index: u8,
    pub region_rule: u16,
    pub local_rule: u16,
    pub _pad: [u8; 6],
    pub position: HudPoint,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraMap {
    pub data_revision: u32,
    pub highest_issued_cell_id: u32,
    pub all_sectors_mask: u32,
    pub _pad: u32,
    pub world_size: HudSize,
    pub cell_radius: f64,
    pub sectors: *mut HudTerraSector,
    pub sectors_len: usize,
    pub sector_cells: *mut u32,
    pub sector_cells_len: usize,
    pub cities: *mut HudTerraCity,
    pub cities_len: usize,
    pub geography: *mut HudTerraPlace,
    pub geography_len: usize,
    pub cells: *mut HudTerraCell,
    pub cells_len: usize,
    pub wild_rules: *mut u32,
    pub wild_rules_len: usize,
    pub string_data: *mut u8,
    pub string_data_len: usize,
}

impl HudTerraMap {
    #[cfg(test)]
    const fn empty() -> Self {
        Self {
            data_revision: 0,
            highest_issued_cell_id: 0,
            all_sectors_mask: 0,
            _pad: 0,
            world_size: HudSize {
                width: 0.0,
                height: 0.0,
            },
            cell_radius: 0.0,
            sectors: ptr::null_mut(),
            sectors_len: 0,
            sector_cells: ptr::null_mut(),
            sector_cells_len: 0,
            cities: ptr::null_mut(),
            cities_len: 0,
            geography: ptr::null_mut(),
            geography_len: 0,
            cells: ptr::null_mut(),
            cells_len: 0,
            wild_rules: ptr::null_mut(),
            wild_rules_len: 0,
            string_data: ptr::null_mut(),
            string_data_len: 0,
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        !self.sectors.is_null()
            || !self.sector_cells.is_null()
            || !self.cities.is_null()
            || !self.geography.is_null()
            || !self.cells.is_null()
            || !self.wild_rules.is_null()
            || !self.string_data.is_null()
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraFog {
    pub fog_revision: u32,
    pub terra_revision: u32,
    pub width: u32,
    pub height: u32,
    pub packed_len: u32,
    pub _pad: u32,
    pub origin: HudPoint,
    pub step: f64,
    pub planes: *mut u8,
    pub planes_len: usize,
    pub noise: *const u8,
    pub light: *const u8,
    pub delay: *const u8,
    pub warp_x: *const i8,
    pub warp_y: *const i8,
    pub fine: *const u8,
    pub pixel_count: usize,
}

impl HudTerraFog {
    #[cfg(test)]
    const fn empty() -> Self {
        Self {
            fog_revision: 0,
            terra_revision: 0,
            width: 0,
            height: 0,
            packed_len: 0,
            _pad: 0,
            origin: HudPoint { x: 0.0, y: 0.0 },
            step: 0.0,
            planes: ptr::null_mut(),
            planes_len: 0,
            noise: ptr::null(),
            light: ptr::null(),
            delay: ptr::null(),
            warp_x: ptr::null(),
            warp_y: ptr::null(),
            fine: ptr::null(),
            pixel_count: 0,
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        !self.planes.is_null()
            || !self.noise.is_null()
            || !self.light.is_null()
            || !self.delay.is_null()
            || !self.warp_x.is_null()
            || !self.warp_y.is_null()
            || !self.fine.is_null()
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraEmblem {
    pub id: HudStr,
    pub x: u16,
    pub y: u16,
    pub width: u16,
    pub height: u16,
    pub side: u16,
    pub _pad: u16,
    pub packed_len: u32,
    pub mask: *const u8,
    pub mask_len: usize,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraEmblems {
    pub side: u16,
    pub _pad0: u16,
    pub _pad1: u32,
    pub emblems: *mut HudTerraEmblem,
    pub emblems_len: usize,
    pub mask_data: *mut u8,
    pub mask_data_len: usize,
    pub string_data: *mut u8,
    pub string_data_len: usize,
}

impl HudTerraEmblems {
    #[cfg(test)]
    const fn empty() -> Self {
        Self {
            side: 0,
            _pad0: 0,
            _pad1: 0,
            emblems: ptr::null_mut(),
            emblems_len: 0,
            mask_data: ptr::null_mut(),
            mask_data_len: 0,
            string_data: ptr::null_mut(),
            string_data_len: 0,
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        !self.emblems.is_null() || !self.mask_data.is_null() || !self.string_data.is_null()
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudOperationCodes {
    pub han_first: u32,
    pub kana_first: u32,
    pub han_letters: *mut u8,
    pub han_len: usize,
    pub kana_letters: *mut u8,
    pub kana_len: usize,
    pub hangul_initials: *mut u8,
    pub hangul_initials_len: usize,
    pub hangul_vowels: *mut u8,
    pub hangul_vowels_len: usize,
}

impl HudOperationCodes {
    #[cfg(test)]
    const fn empty() -> Self {
        Self {
            han_first: 0,
            kana_first: 0,
            han_letters: ptr::null_mut(),
            han_len: 0,
            kana_letters: ptr::null_mut(),
            kana_len: 0,
            hangul_initials: ptr::null_mut(),
            hangul_initials_len: 0,
            hangul_vowels: ptr::null_mut(),
            hangul_vowels_len: 0,
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        !self.han_letters.is_null()
            || !self.kana_letters.is_null()
            || !self.hangul_initials.is_null()
            || !self.hangul_vowels.is_null()
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraSectorEdge {
    pub a: HudPoint,
    pub b: HudPoint,
    pub tone: HudColour,
    pub side: u8,
    pub _pad: [u8; 3],
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraSectorGeometry {
    pub colour: HudColour,
    pub has_oval: u8,
    pub _pad: [u8; 3],
    pub ring_centre: HudPoint,
    pub ring_radius: f64,
    pub bounds: HudRect,
    pub oval: HudTerraOval,
    pub edges_offset: u32,
    pub edges_len: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraHoverGrid {
    pub step: f64,
    pub columns: u32,
    pub rows: u32,
    pub owners: *mut u8,
    pub owners_len: usize,
}

impl HudTerraHoverGrid {
    #[cfg(test)]
    const fn empty() -> Self {
        Self {
            step: 0.0,
            columns: 0,
            rows: 0,
            owners: ptr::null_mut(),
            owners_len: 0,
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        !self.owners.is_null()
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraEdge {
    pub origin: HudPoint,
    pub columns: u32,
    pub rows: u32,
    pub open_bounds: HudRect,
    pub picture_rect: HudRect,
    pub squares: *mut u8,
    pub squares_len: usize,
    pub outward: *mut i16,
    pub outward_len: usize,
    pub reach: *mut f32,
    pub reach_len: usize,
    pub places: *mut HudPoint,
    pub places_len: usize,
}

impl HudTerraEdge {
    #[cfg(test)]
    const fn empty() -> Self {
        Self {
            origin: HudPoint { x: 0.0, y: 0.0 },
            columns: 0,
            rows: 0,
            open_bounds: HudRect {
                x: 0.0,
                y: 0.0,
                width: 0.0,
                height: 0.0,
            },
            picture_rect: HudRect {
                x: 0.0,
                y: 0.0,
                width: 0.0,
                height: 0.0,
            },
            squares: ptr::null_mut(),
            squares_len: 0,
            outward: ptr::null_mut(),
            outward_len: 0,
            reach: ptr::null_mut(),
            reach_len: 0,
            places: ptr::null_mut(),
            places_len: 0,
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        !self.squares.is_null()
            || !self.outward.is_null()
            || !self.reach.is_null()
            || !self.places.is_null()
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct HudTerraSurface {
    pub map: HudTerraMap,
    pub fog: HudTerraFog,
    pub emblems: HudTerraEmblems,
    pub codes: HudOperationCodes,
    pub sector_geometries: *mut HudTerraSectorGeometry,
    pub sector_geometries_len: usize,
    pub sector_edges: *mut HudTerraSectorEdge,
    pub sector_edges_len: usize,
    pub hover: HudTerraHoverGrid,
    pub edge: HudTerraEdge,
}

impl HudTerraSurface {
    #[cfg(test)]
    const fn empty() -> Self {
        Self {
            map: HudTerraMap::empty(),
            fog: HudTerraFog::empty(),
            emblems: HudTerraEmblems::empty(),
            codes: HudOperationCodes::empty(),
            sector_geometries: ptr::null_mut(),
            sector_geometries_len: 0,
            sector_edges: ptr::null_mut(),
            sector_edges_len: 0,
            hover: HudTerraHoverGrid::empty(),
            edge: HudTerraEdge::empty(),
        }
    }

    fn has_non_null_pointers(&self) -> bool {
        self.map.has_non_null_pointers()
            || self.fog.has_non_null_pointers()
            || self.emblems.has_non_null_pointers()
            || self.codes.has_non_null_pointers()
            || !self.sector_geometries.is_null()
            || !self.sector_edges.is_null()
            || self.hover.has_non_null_pointers()
            || self.edge.has_non_null_pointers()
    }
}

fn vec_into_raw<T>(vec: Vec<T>) -> (*mut T, usize) {
    if vec.is_empty() {
        return (ptr::null_mut(), 0);
    }
    let boxed = vec.into_boxed_slice();
    let len = boxed.len();
    let ptr = Box::into_raw(boxed) as *mut T;
    (ptr, len)
}

unsafe fn free_raw_slice<T>(ptr: *mut T, len: usize) {
    if !ptr.is_null() && len > 0 {
        let slice_ptr = ptr::slice_from_raw_parts_mut(ptr, len);
        drop(Box::from_raw(slice_ptr));
    }
}

struct StringArena {
    bytes: Vec<u8>,
}

impl StringArena {
    fn new() -> Self {
        Self { bytes: Vec::new() }
    }

    fn push(&mut self, text: &str) -> (usize, usize) {
        let offset = self.bytes.len();
        self.bytes.extend_from_slice(text.as_bytes());
        self.bytes.push(0);
        (offset, text.len())
    }

    fn into_raw(self) -> (*mut u8, usize) {
        vec_into_raw(self.bytes)
    }
}

unsafe fn slice_from_arena(base: *const u8, span: (usize, usize)) -> HudStr {
    if base.is_null() {
        HudStr::default()
    } else {
        HudStr {
            data: base.add(span.0),
            len: span.1,
        }
    }
}

unsafe fn input_slice<'a, T>(data: *const T, len: usize) -> Result<&'a [T], Status> {
    if len == 0 {
        return Ok(&[]);
    }
    if data.is_null()
        || (data as usize) % align_of::<T>() != 0
        || len > isize::MAX as usize / size_of::<T>().max(1)
    {
        return Err(Status::InvalidArgument);
    }
    Ok(std::slice::from_raw_parts(data, len))
}

unsafe fn hud_str_to_rust<'a>(s: HudStr) -> Result<&'a str, Status> {
    let bytes = input_slice(s.data, s.len)?;
    std::str::from_utf8(bytes).map_err(|_| Status::InvalidArgument)
}

fn checked(body: impl FnOnce() -> Result<(), Status>) -> HudStatus {
    ffi_guard(|| body().err().unwrap_or(Status::Ok))
}

fn layout<T>() -> (usize, usize) {
    (size_of::<T>(), align_of::<T>())
}

/// Guards an FFI entry point against unwinding across `extern "C"`.
///
/// The workspace release profile sets `panic = "abort"`, so a panic in a
/// release build ends the process immediately; `catch_unwind` only turns
/// panics into `HUD_STATUS_INTERNAL_ERROR` in debug and test builds.
fn ffi_guard(f: impl FnOnce() -> Status) -> HudStatus {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(status) => status.as_i32(),
        Err(_) => Status::InternalError.as_i32(),
    }
}

fn pack_terra_map(map: TerraMap) -> HudTerraMap {
    let mut arena = StringArena::new();
    let mut sector_spans = Vec::with_capacity(map.sectors.len());
    let mut sector_cells = Vec::new();
    let mut sectors = Vec::with_capacity(map.sectors.len());

    for sector in &map.sectors {
        let id_span = arena.push(&sector.id);
        let code_span = arena.push(&sector.code);
        sector_spans.push((id_span, code_span));
        let cells_offset = sector_cells.len() as u32;
        sector_cells.extend_from_slice(&sector.cells);
        let (has_oval, oval) = match sector.oval {
            Some(o) => (1u8, o.into()),
            None => (0u8, HudTerraOval::default()),
        };
        sectors.push(HudTerraSector {
            id: HudStr::default(),
            code: HudStr::default(),
            kind: sector.kind as u8,
            cost: sector.cost,
            has_oval,
            _pad: 0,
            colour: sector.colour.into(),
            neighbours: sector.neighbours,
            cells_offset,
            cells_len: sector.cells.len() as u32,
            _pad2: 0,
            label: sector.label.into(),
            home: sector.home.into(),
            oval,
            bounds: sector.bounds.into(),
            centroid: sector.centroid.into(),
        });
    }

    let mut city_spans = Vec::with_capacity(map.cities.len());
    let mut cities = Vec::with_capacity(map.cities.len());
    for city in &map.cities {
        city_spans.push(arena.push(&city.id));
        cities.push(HudTerraCity {
            id: HudStr::default(),
            sector: city.sector as u32,
            _pad: 0,
            position: city.position.into(),
        });
    }

    let mut place_spans = Vec::with_capacity(map.geography.len());
    let mut geography = Vec::with_capacity(map.geography.len());
    for place in &map.geography {
        place_spans.push(arena.push(&place.id));
        geography.push(HudTerraPlace {
            id: HudStr::default(),
            position: place.position.into(),
        });
    }

    let (string_data, string_data_len) = arena.into_raw();
    for (sector, (id_span, code_span)) in sectors.iter_mut().zip(sector_spans) {
        // SAFETY: `string_data` was finalized before computing slice pointers.
        unsafe {
            sector.id = slice_from_arena(string_data, id_span);
            sector.code = slice_from_arena(string_data, code_span);
        }
    }
    for (city, span) in cities.iter_mut().zip(city_spans) {
        unsafe {
            city.id = slice_from_arena(string_data, span);
        }
    }
    for (place, span) in geography.iter_mut().zip(place_spans) {
        unsafe {
            place.id = slice_from_arena(string_data, span);
        }
    }

    let cells: Vec<HudTerraCell> = map
        .cells
        .iter()
        .map(|cell| {
            let (kind, sector_index) = match cell.kind {
                TerraCellKind::Sector(idx) => (0u8, idx),
                TerraCellKind::Land => (1u8, 0u8),
                TerraCellKind::Ice => (2u8, 0u8),
                TerraCellKind::Unknown => (3u8, 0u8),
                TerraCellKind::Foehn => (4u8, 0u8),
            };
            HudTerraCell {
                id: cell.id,
                kind,
                sector_index,
                region_rule: cell.region_rule.unwrap_or(NO_RULE),
                local_rule: cell.local_rule.unwrap_or(NO_RULE),
                _pad: [0; 6],
                position: cell.position.into(),
            }
        })
        .collect();

    let (sectors_ptr, sectors_len) = vec_into_raw(sectors);
    let (sector_cells_ptr, sector_cells_len) = vec_into_raw(sector_cells);
    let (cities_ptr, cities_len) = vec_into_raw(cities);
    let (geography_ptr, geography_len) = vec_into_raw(geography);
    let (cells_ptr, cells_len) = vec_into_raw(cells);
    let (wild_rules_ptr, wild_rules_len) = vec_into_raw(map.wild_rules);

    HudTerraMap {
        data_revision: map.data_revision,
        highest_issued_cell_id: map.highest_issued_cell_id,
        all_sectors_mask: map.all_sectors_mask,
        _pad: 0,
        world_size: map.world_size.into(),
        cell_radius: map.cell_radius,
        sectors: sectors_ptr,
        sectors_len,
        sector_cells: sector_cells_ptr,
        sector_cells_len,
        cities: cities_ptr,
        cities_len,
        geography: geography_ptr,
        geography_len,
        cells: cells_ptr,
        cells_len,
        wild_rules: wild_rules_ptr,
        wild_rules_len,
        string_data,
        string_data_len,
    }
}

fn pack_terra_fog(fog: TerraFogNoise) -> HudTerraFog {
    let fog_revision = fog.fog_revision;
    let terra_revision = fog.terra_revision;
    let width = fog.width as u32;
    let height = fog.height as u32;
    let packed_len = fog.packed_len;
    let origin = fog.origin.into();
    let step = fog.step;
    let pixel_count = fog.pixel_count();
    let (planes, planes_len) = vec_into_raw(fog.into_planes_raw());

    let (noise, light, delay, warp_x, warp_y, fine) = if planes.is_null() {
        (
            ptr::null(),
            ptr::null(),
            ptr::null(),
            ptr::null(),
            ptr::null(),
            ptr::null(),
        )
    } else {
        // SAFETY: `planes` has exact length `6 * pixel_count`.
        unsafe {
            (
                planes as *const u8,
                planes.add(pixel_count) as *const u8,
                planes.add(pixel_count * 2) as *const u8,
                planes.add(pixel_count * 3) as *const i8,
                planes.add(pixel_count * 4) as *const i8,
                planes.add(pixel_count * 5) as *const u8,
            )
        }
    };

    HudTerraFog {
        fog_revision,
        terra_revision,
        width,
        height,
        packed_len,
        _pad: 0,
        origin,
        step,
        planes,
        planes_len,
        noise,
        light,
        delay,
        warp_x,
        warp_y,
        fine,
        pixel_count,
    }
}

fn pack_terra_emblems(emblems: TerraEmblems) -> HudTerraEmblems {
    let mut arena = StringArena::new();
    let mut id_spans = Vec::with_capacity(emblems.emblems.len());
    let mut mask_spans = Vec::with_capacity(emblems.emblems.len());
    let mut mask_bytes = Vec::with_capacity(emblems.byte_count());
    let mut out = Vec::with_capacity(emblems.emblems.len());

    for emblem in &emblems.emblems {
        id_spans.push(arena.push(&emblem.id));
        let mask_offset = mask_bytes.len();
        mask_bytes.extend_from_slice(&emblem.mask);
        mask_spans.push((mask_offset, emblem.mask.len()));
        out.push(HudTerraEmblem {
            id: HudStr::default(),
            x: emblem.x,
            y: emblem.y,
            width: emblem.width,
            height: emblem.height,
            side: emblem.side,
            _pad: 0,
            packed_len: emblem.packed_len,
            mask: ptr::null(),
            mask_len: emblem.mask.len(),
        });
    }

    let (string_data, string_data_len) = arena.into_raw();
    let (mask_data, mask_data_len) = vec_into_raw(mask_bytes);

    for ((entry, id_span), (mask_offset, mask_len)) in out.iter_mut().zip(id_spans).zip(mask_spans)
    {
        // SAFETY: Arenas are finalized before computing interior pointers.
        unsafe {
            entry.id = slice_from_arena(string_data, id_span);
            entry.mask = if mask_data.is_null() {
                ptr::null()
            } else {
                mask_data.add(mask_offset)
            };
            entry.mask_len = mask_len;
        }
    }

    let (emblems_ptr, emblems_len) = vec_into_raw(out);
    HudTerraEmblems {
        side: emblems.side,
        _pad0: 0,
        _pad1: 0,
        emblems: emblems_ptr,
        emblems_len,
        mask_data,
        mask_data_len,
        string_data,
        string_data_len,
    }
}

fn pack_operation_codes(codes: OperationCodeTable) -> HudOperationCodes {
    let (han_letters, han_len) = vec_into_raw(codes.han.letters);
    let (kana_letters, kana_len) = vec_into_raw(codes.kana.letters);
    let (hangul_initials, hangul_initials_len) = vec_into_raw(codes.hangul_initials);
    let (hangul_vowels, hangul_vowels_len) = vec_into_raw(codes.hangul_vowels);
    HudOperationCodes {
        han_first: codes.han.first,
        kana_first: codes.kana.first,
        han_letters,
        han_len,
        kana_letters,
        kana_len,
        hangul_initials,
        hangul_initials_len,
        hangul_vowels,
        hangul_vowels_len,
    }
}

fn pack_sector_geometries(
    geometries: Vec<TerraSectorGeometry>,
) -> (
    *mut HudTerraSectorGeometry,
    usize,
    *mut HudTerraSectorEdge,
    usize,
) {
    let mut edges = Vec::new();
    let mut out = Vec::with_capacity(geometries.len());
    for geom in geometries {
        let edges_offset = edges.len() as u32;
        let edges_len = geom.edges.len() as u32;
        for edge in geom.edges {
            edges.push(HudTerraSectorEdge {
                a: edge.a.into(),
                b: edge.b.into(),
                tone: edge.tone.into(),
                side: edge.side,
                _pad: [0; 3],
            });
        }
        let (has_oval, oval) = match geom.oval {
            Some(o) => (1u8, o.into()),
            None => (0u8, HudTerraOval::default()),
        };
        out.push(HudTerraSectorGeometry {
            colour: geom.colour.into(),
            has_oval,
            _pad: [0; 3],
            ring_centre: geom.ring_centre.into(),
            ring_radius: geom.ring_radius,
            bounds: geom.bounds.into(),
            oval,
            edges_offset,
            edges_len,
        });
    }
    let (geoms_ptr, geoms_len) = vec_into_raw(out);
    let (edges_ptr, edges_len) = vec_into_raw(edges);
    (geoms_ptr, geoms_len, edges_ptr, edges_len)
}

fn pack_hover_grid(hover: TerraHoverGrid) -> HudTerraHoverGrid {
    let (owners, owners_len) = vec_into_raw(hover.owners);
    HudTerraHoverGrid {
        step: hover.step,
        columns: hover.columns,
        rows: hover.rows,
        owners,
        owners_len,
    }
}

fn pack_edge(edge: TerraEdge) -> HudTerraEdge {
    let (squares, squares_len) = vec_into_raw(edge.squares);
    let (outward, outward_len) = vec_into_raw(edge.outward);
    let (reach, reach_len) = vec_into_raw(edge.reach);
    let places_vec: Vec<HudPoint> = edge.places.into_iter().map(Into::into).collect();
    let (places, places_len) = vec_into_raw(places_vec);
    HudTerraEdge {
        origin: edge.origin.into(),
        columns: edge.columns,
        rows: edge.rows,
        open_bounds: edge.open_bounds.into(),
        picture_rect: edge.picture_rect.into(),
        squares,
        squares_len,
        outward,
        outward_len,
        reach,
        reach_len,
        places,
        places_len,
    }
}

/// Writes `size_of` and `align_of` for the `#[repr(C)]` struct identified by `which`
/// (`enum hud_abi_struct` in `include/hud_core.h`).
///
/// # Safety
///
/// `size` and `align` must be valid, writable pointers when non-null.
#[no_mangle]
pub unsafe extern "C" fn hud_abi_layout(
    which: u32,
    size: *mut usize,
    align: *mut usize,
) -> HudStatus {
    ffi_guard(|| {
        if size.is_null() || align.is_null() {
            return Status::InvalidArgument;
        }
        let (s, a) = match which {
            0 => layout::<HudBuffer>(),
            1 => layout::<HudPoint>(),
            2 => layout::<HudSize>(),
            3 => layout::<HudRect>(),
            4 => layout::<HudColour>(),
            5 => layout::<HudStr>(),
            6 => layout::<HudTerraOval>(),
            7 => layout::<HudTerraSector>(),
            8 => layout::<HudTerraCity>(),
            9 => layout::<HudTerraPlace>(),
            10 => layout::<HudTerraCell>(),
            11 => layout::<HudTerraMap>(),
            12 => layout::<HudTerraFog>(),
            13 => layout::<HudTerraEmblem>(),
            14 => layout::<HudTerraEmblems>(),
            15 => (
                size_of::<HudOperationCodes>(),
                align_of::<HudOperationCodes>(),
            ),
            16 => (
                size_of::<HudTerraSectorEdge>(),
                align_of::<HudTerraSectorEdge>(),
            ),
            17 => (
                size_of::<HudTerraSectorGeometry>(),
                align_of::<HudTerraSectorGeometry>(),
            ),
            18 => (
                size_of::<HudTerraHoverGrid>(),
                align_of::<HudTerraHoverGrid>(),
            ),
            19 => layout::<HudTerraEdge>(),
            20 => layout::<HudTerraSurface>(),
            21..=60 => {
                let layout = match which {
                    21..=31 => terra_camera::abi_layout(which),
                    32..=47 => operation::abi_layout(which),
                    _ => oem::abi_layout(which),
                };
                match layout {
                    Some(pair) => pair,
                    None => return Status::InvalidArgument,
                }
            }
            _ => return Status::InvalidArgument,
        };
        unsafe {
            size.write(s);
            align.write(a);
        }
        Status::Ok
    })
}

/// Writes the UTF-8 version string of `hud-core` into `out_version`.
///
/// `*out_version` must start zeroed (`data == NULL`).
///
/// # Safety
///
/// `out_version` must be either null (rejected with `HUD_STATUS_INVALID_ARGUMENT`)
/// or a valid pointer to a zeroed `HudBuffer`.
#[no_mangle]
pub unsafe extern "C" fn hud_core_version(out_version: *mut HudBuffer) -> HudStatus {
    ffi_guard(|| {
        if out_version.is_null() {
            return Status::InvalidArgument;
        }
        if unsafe { (&*out_version).has_non_null_pointers() } {
            return Status::InvalidArgument;
        }
        let buffer = HudBuffer::from_bytes(hud_core::version().as_bytes());
        unsafe {
            out_version.write(buffer);
        }
        Status::Ok
    })
}

/// Releases a `HudBuffer` previously allocated by `hud-core-ffi` and resets it to `{ NULL, 0 }`.
///
/// # Safety
///
/// If non-null, `buffer` must be a valid pointer to a `HudBuffer` from this library or zeroed.
#[no_mangle]
pub unsafe extern "C" fn hud_buffer_free(buffer: *mut HudBuffer) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if buffer.is_null() {
            return;
        }
        let old = unsafe { ptr::read(buffer) };
        unsafe {
            ptr::write_bytes(buffer, 0, 1);
            free_raw_slice(old.data, old.len);
        }
    }));
}

/// Decodes `Terra.bin` in one batch call. `*out_map` must start zeroed.
///
/// # Safety
///
/// `data` must be readable for `len` bytes when `len > 0`; `out_map` must point to a
/// zeroed `HudTerraMap` when non-null.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_map_decode(
    data: *const u8,
    len: usize,
    out_map: *mut HudTerraMap,
) -> HudStatus {
    ffi_guard(|| {
        if out_map.is_null() || unsafe { (&*out_map).has_non_null_pointers() } {
            return Status::InvalidArgument;
        }
        let bytes = match unsafe { input_slice(data, len) } {
            Ok(slice) => slice,
            Err(status) => return status,
        };
        match TerraMap::decode(bytes) {
            Ok(map) => {
                unsafe {
                    out_map.write(pack_terra_map(map));
                }
                Status::Ok
            }
            Err(status) => status,
        }
    })
}

/// Releases a `HudTerraMap` and leaves the struct zeroed.
///
/// # Safety
///
/// If non-null, `map` must point to a `HudTerraMap` from this library or zeroed.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_map_free(map: *mut HudTerraMap) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if map.is_null() {
            return;
        }
        let old = unsafe { ptr::read(map) };
        unsafe {
            ptr::write_bytes(map, 0, 1);
            free_raw_slice(old.sectors, old.sectors_len);
            free_raw_slice(old.sector_cells, old.sector_cells_len);
            free_raw_slice(old.cities, old.cities_len);
            free_raw_slice(old.geography, old.geography_len);
            free_raw_slice(old.cells, old.cells_len);
            free_raw_slice(old.wild_rules, old.wild_rules_len);
            free_raw_slice(old.string_data, old.string_data_len);
        }
    }));
}

/// Decodes `TerraFog.bin` in one batch call, validating against `expected_terra_revision`
/// and `world_size`. `*out_fog` must start zeroed.
///
/// # Safety
///
/// `data` must be readable for `len` bytes when `len > 0`; `out_fog` must point to a
/// zeroed `HudTerraFog` when non-null.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_fog_decode(
    data: *const u8,
    len: usize,
    expected_terra_revision: u32,
    world_size: HudSize,
    out_fog: *mut HudTerraFog,
) -> HudStatus {
    ffi_guard(|| {
        if out_fog.is_null() || unsafe { (&*out_fog).has_non_null_pointers() } {
            return Status::InvalidArgument;
        }
        let bytes = match unsafe { input_slice(data, len) } {
            Ok(slice) => slice,
            Err(status) => return status,
        };
        let size = Size {
            width: world_size.width,
            height: world_size.height,
        };
        match TerraFogNoise::decode_with_header(bytes, expected_terra_revision, size) {
            Ok(fog) => {
                unsafe {
                    out_fog.write(pack_terra_fog(fog));
                }
                Status::Ok
            }
            Err(status) => status,
        }
    })
}

/// Releases a `HudTerraFog` and leaves the struct zeroed.
///
/// # Safety
///
/// If non-null, `fog` must point to a `HudTerraFog` from this library or zeroed.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_fog_free(fog: *mut HudTerraFog) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if fog.is_null() {
            return;
        }
        let old = unsafe { ptr::read(fog) };
        unsafe {
            ptr::write_bytes(fog, 0, 1);
            free_raw_slice(old.planes, old.planes_len);
        }
    }));
}

/// Decodes `TerraEmblems.bin` (xz-compressed alpha masks) in one batch call,
/// validating entry IDs against `map`'s sectors and cities. `*out_emblems` must start zeroed.
///
/// # Safety
///
/// `data` must be readable for `len` bytes when `len > 0`; `map` must be valid and
/// `out_emblems` must point to a zeroed `HudTerraEmblems` when non-null.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_emblems_decode(
    data: *const u8,
    len: usize,
    map: *const HudTerraMap,
    out_emblems: *mut HudTerraEmblems,
) -> HudStatus {
    ffi_guard(|| {
        if map.is_null()
            || out_emblems.is_null()
            || unsafe { (&*out_emblems).has_non_null_pointers() }
        {
            return Status::InvalidArgument;
        }
        let bytes = match unsafe { input_slice(data, len) } {
            Ok(slice) => slice,
            Err(status) => return status,
        };
        let map_ref = unsafe { &*map };
        if (map_ref.sectors_len > 0 && map_ref.sectors.is_null())
            || (map_ref.cities_len > 0 && map_ref.cities.is_null())
        {
            return Status::InvalidArgument;
        }
        let sectors = if map_ref.sectors_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(map_ref.sectors, map_ref.sectors_len) }
        };
        let cities = if map_ref.cities_len == 0 {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(map_ref.cities, map_ref.cities_len) }
        };

        let mut wanted = Vec::with_capacity(sectors.len() + cities.len());
        for sector in sectors {
            match unsafe { hud_str_to_rust(sector.id) } {
                Ok(id) => wanted.push(id),
                Err(status) => return status,
            }
        }
        for city in cities {
            match unsafe { hud_str_to_rust(city.id) } {
                Ok(id) => wanted.push(id),
                Err(status) => return status,
            }
        }

        match TerraEmblems::decode_with_wanted(bytes, &wanted) {
            Ok(emblems) => {
                unsafe {
                    out_emblems.write(pack_terra_emblems(emblems));
                }
                Status::Ok
            }
            Err(status) => status,
        }
    })
}

/// Releases a `HudTerraEmblems` and leaves the struct zeroed.
///
/// # Safety
///
/// If non-null, `emblems` must point to a `HudTerraEmblems` from this library or zeroed.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_emblems_free(emblems: *mut HudTerraEmblems) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if emblems.is_null() {
            return;
        }
        let old = unsafe { ptr::read(emblems) };
        unsafe {
            ptr::write_bytes(emblems, 0, 1);
            free_raw_slice(old.emblems, old.emblems_len);
            free_raw_slice(old.mask_data, old.mask_data_len);
            free_raw_slice(old.string_data, old.string_data_len);
        }
    }));
}

/// Decodes `OperationCodes.bin` in one batch call. `*out_codes` must start zeroed.
///
/// # Safety
///
/// `data` must be readable for `len` bytes when `len > 0`; `out_codes` must point to a
/// zeroed `HudOperationCodes` when non-null.
#[no_mangle]
pub unsafe extern "C" fn hud_operation_codes_decode(
    data: *const u8,
    len: usize,
    out_codes: *mut HudOperationCodes,
) -> HudStatus {
    ffi_guard(|| {
        if out_codes.is_null() || unsafe { (&*out_codes).has_non_null_pointers() } {
            return Status::InvalidArgument;
        }
        let bytes = match unsafe { input_slice(data, len) } {
            Ok(slice) => slice,
            Err(status) => return status,
        };
        match OperationCodeTable::decode(bytes) {
            Ok(codes) => {
                unsafe {
                    out_codes.write(pack_operation_codes(codes));
                }
                Status::Ok
            }
            Err(status) => status,
        }
    })
}

/// Releases a `HudOperationCodes` and leaves the struct zeroed.
///
/// # Safety
///
/// If non-null, `codes` must point to a `HudOperationCodes` from this library or zeroed.
#[no_mangle]
pub unsafe extern "C" fn hud_operation_codes_free(codes: *mut HudOperationCodes) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if codes.is_null() {
            return;
        }
        let old = unsafe { ptr::read(codes) };
        unsafe {
            ptr::write_bytes(codes, 0, 1);
            free_raw_slice(old.han_letters, old.han_len);
            free_raw_slice(old.kana_letters, old.kana_len);
            free_raw_slice(old.hangul_initials, old.hangul_initials_len);
            free_raw_slice(old.hangul_vowels, old.hangul_vowels_len);
        }
    }));
}

/// Decodes all four Terra resource buffers and builds the derived surface data
/// (`TerraSurfaceData.load`) in one batch call. `*out_surface` must start zeroed.
///
/// # Safety
///
/// Each input pointer must be readable for its corresponding length when non-zero;
/// `out_surface` must point to a zeroed `HudTerraSurface` when non-null.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_surface_decode(
    terra_data: *const u8,
    terra_len: usize,
    fog_data: *const u8,
    fog_len: usize,
    emblems_data: *const u8,
    emblems_len: usize,
    codes_data: *const u8,
    codes_len: usize,
    out_surface: *mut HudTerraSurface,
) -> HudStatus {
    ffi_guard(|| {
        if out_surface.is_null() || unsafe { (&*out_surface).has_non_null_pointers() } {
            return Status::InvalidArgument;
        }
        let terra_bytes = match unsafe { input_slice(terra_data, terra_len) } {
            Ok(s) => s,
            Err(st) => return st,
        };
        let fog_bytes = match unsafe { input_slice(fog_data, fog_len) } {
            Ok(s) => s,
            Err(st) => return st,
        };
        let emblems_bytes = match unsafe { input_slice(emblems_data, emblems_len) } {
            Ok(s) => s,
            Err(st) => return st,
        };
        let codes_bytes = match unsafe { input_slice(codes_data, codes_len) } {
            Ok(s) => s,
            Err(st) => return st,
        };

        match TerraSurfaceData::decode(terra_bytes, fog_bytes, emblems_bytes, codes_bytes) {
            Ok(surface) => {
                let (geoms_ptr, geoms_len, edges_ptr, edges_len) =
                    pack_sector_geometries(surface.sectors);
                let packed = HudTerraSurface {
                    map: pack_terra_map(surface.map),
                    fog: pack_terra_fog(surface.fog),
                    emblems: pack_terra_emblems(surface.emblems),
                    codes: pack_operation_codes(surface.codes),
                    sector_geometries: geoms_ptr,
                    sector_geometries_len: geoms_len,
                    sector_edges: edges_ptr,
                    sector_edges_len: edges_len,
                    hover: pack_hover_grid(surface.hover),
                    edge: pack_edge(surface.edge),
                };
                unsafe {
                    out_surface.write(packed);
                }
                Status::Ok
            }
            Err(status) => status,
        }
    })
}

/// Releases a `HudTerraSurface` and leaves the struct zeroed.
///
/// # Safety
///
/// If non-null, `surface` must point to a `HudTerraSurface` from this library or zeroed.
#[no_mangle]
pub unsafe extern "C" fn hud_terra_surface_free(surface: *mut HudTerraSurface) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if surface.is_null() {
            return;
        }
        let mut old = unsafe { ptr::read(surface) };
        unsafe {
            ptr::write_bytes(surface, 0, 1);
            hud_terra_map_free(&mut old.map);
            hud_terra_fog_free(&mut old.fog);
            hud_terra_emblems_free(&mut old.emblems);
            hud_operation_codes_free(&mut old.codes);
            free_raw_slice(old.sector_geometries, old.sector_geometries_len);
            free_raw_slice(old.sector_edges, old.sector_edges_len);
            free_raw_slice(old.hover.owners, old.hover.owners_len);
            free_raw_slice(old.edge.squares, old.edge.squares_len);
            free_raw_slice(old.edge.outward, old.edge.outward_len);
            free_raw_slice(old.edge.reach, old.edge.reach_len);
            free_raw_slice(old.edge.places, old.edge.places_len);
        }
    }));
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;
    use hud_core::Status;

    fn world_map_resource(name: &str) -> Vec<u8> {
        let mut path = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
        path.push("..");
        path.push("..");
        path.push("Resources");
        path.push("WorldMap");
        path.push(name);
        std::fs::read(&path).unwrap_or_else(|e| panic!("failed to read {}: {e}", path.display()))
    }

    fn snapshot_bytes<T>(value: &T) -> Vec<u8> {
        let ptr = (value as *const T) as *const u8;
        unsafe { std::slice::from_raw_parts(ptr, size_of::<T>()).to_vec() }
    }

    fn assert_all_zero<T>(value: &T) {
        assert!(
            snapshot_bytes(value).iter().all(|&b| b == 0),
            "expected struct {} to be all-zero bytes",
            std::any::type_name::<T>()
        );
    }

    #[test]
    fn version_rejects_null_and_non_zeroed_output() {
        assert_eq!(
            unsafe { hud_core_version(ptr::null_mut()) },
            Status::InvalidArgument.as_i32()
        );

        let mut buf = HudBuffer::empty();
        assert_eq!(unsafe { hud_core_version(&mut buf) }, Status::Ok.as_i32());
        let before = snapshot_bytes(&buf);
        assert_eq!(
            unsafe { hud_core_version(&mut buf) },
            Status::InvalidArgument.as_i32()
        );
        assert_eq!(snapshot_bytes(&buf), before);
        unsafe { hud_buffer_free(&mut buf) };
        assert_all_zero(&buf);
    }

    #[test]
    fn version_returns_utf8_and_frees_cleanly() {
        let mut buf = HudBuffer::empty();
        let status = unsafe { hud_core_version(&mut buf) };
        assert_eq!(status, Status::Ok.as_i32());
        assert!(!buf.data.is_null());
        assert_eq!(buf.len, hud_core::version().len());

        let bytes = unsafe { std::slice::from_raw_parts(buf.data, buf.len) };
        assert_eq!(std::str::from_utf8(bytes).unwrap(), hud_core::version());

        unsafe { hud_buffer_free(&mut buf) };
        assert_all_zero(&buf);

        unsafe { hud_buffer_free(&mut buf) };
        unsafe { hud_buffer_free(ptr::null_mut()) };
    }

    #[test]
    fn empty_buffer_stays_null_and_frees_safely() {
        let mut buf = HudBuffer::from_bytes(&[]);
        assert_all_zero(&buf);
        unsafe { hud_buffer_free(&mut buf) };
        assert_all_zero(&buf);
    }

    #[test]
    fn ffi_decoders_reject_null_and_corrupt_inputs() {
        let mut map = HudTerraMap::empty();
        assert_eq!(
            unsafe { hud_terra_map_decode(ptr::null(), 10, &mut map) },
            Status::InvalidArgument.as_i32()
        );
        assert_eq!(
            unsafe { hud_terra_map_decode(b"bad".as_ptr(), 3, &mut map) },
            Status::InvalidData.as_i32()
        );
        assert_eq!(
            unsafe { hud_terra_map_decode(b"bad".as_ptr(), 3, ptr::null_mut()) },
            Status::InvalidArgument.as_i32()
        );

        let mut fog = HudTerraFog::empty();
        assert_eq!(
            unsafe {
                hud_terra_fog_decode(
                    b"bad".as_ptr(),
                    3,
                    1,
                    HudSize {
                        width: 1212.0,
                        height: 1600.0,
                    },
                    &mut fog,
                )
            },
            Status::InvalidData.as_i32()
        );

        let mut emblems = HudTerraEmblems::empty();
        assert_eq!(
            unsafe { hud_terra_emblems_decode(b"bad".as_ptr(), 3, ptr::null(), &mut emblems) },
            Status::InvalidArgument.as_i32()
        );

        let mut codes = HudOperationCodes::empty();
        assert_eq!(
            unsafe { hud_operation_codes_decode(b"bad".as_ptr(), 3, &mut codes) },
            Status::InvalidData.as_i32()
        );

        let mut surface = HudTerraSurface::empty();
        assert_eq!(
            unsafe {
                hud_terra_surface_decode(
                    b"bad".as_ptr(),
                    3,
                    b"bad".as_ptr(),
                    3,
                    b"bad".as_ptr(),
                    3,
                    b"bad".as_ptr(),
                    3,
                    &mut surface,
                )
            },
            Status::InvalidData.as_i32()
        );

        unsafe {
            hud_terra_map_free(ptr::null_mut());
            hud_terra_fog_free(ptr::null_mut());
            hud_terra_emblems_free(ptr::null_mut());
            hud_operation_codes_free(ptr::null_mut());
            hud_terra_surface_free(ptr::null_mut());
        }
    }

    #[test]
    fn ffi_decodes_real_world_map_resources_rejects_non_zeroed_and_frees_cleanly() {
        let terra_bytes = world_map_resource("Terra.bin");
        let fog_bytes = world_map_resource("TerraFog.bin");
        let emblems_bytes = world_map_resource("TerraEmblems.bin");
        let codes_bytes = world_map_resource("OperationCodes.bin");

        let mut map = HudTerraMap::empty();
        assert_eq!(
            unsafe { hud_terra_map_decode(terra_bytes.as_ptr(), terra_bytes.len(), &mut map) },
            Status::Ok.as_i32()
        );
        // Decoding into an already-populated out struct must fail and leave its bytes unchanged.
        let map_before = snapshot_bytes(&map);
        assert_eq!(
            unsafe { hud_terra_map_decode(terra_bytes.as_ptr(), terra_bytes.len(), &mut map) },
            Status::InvalidArgument.as_i32()
        );
        assert_eq!(snapshot_bytes(&map), map_before);
        assert_eq!(map.sectors_len, 19);
        assert_eq!(map.cells_len, 4146);
        assert_eq!(map.wild_rules_len, 71);

        let mut fog = HudTerraFog::empty();
        assert_eq!(
            unsafe {
                hud_terra_fog_decode(
                    fog_bytes.as_ptr(),
                    fog_bytes.len(),
                    map.data_revision,
                    map.world_size,
                    &mut fog,
                )
            },
            Status::Ok.as_i32()
        );
        let fog_before = snapshot_bytes(&fog);
        assert_eq!(
            unsafe {
                hud_terra_fog_decode(
                    fog_bytes.as_ptr(),
                    fog_bytes.len(),
                    map.data_revision,
                    map.world_size,
                    &mut fog,
                )
            },
            Status::InvalidArgument.as_i32()
        );
        assert_eq!(snapshot_bytes(&fog), fog_before);
        assert_eq!(fog.width, 661);
        assert_eq!(fog.height, 816);

        let mut emblems = HudTerraEmblems::empty();
        assert_eq!(
            unsafe {
                hud_terra_emblems_decode(
                    emblems_bytes.as_ptr(),
                    emblems_bytes.len(),
                    &map,
                    &mut emblems,
                )
            },
            Status::Ok.as_i32()
        );
        let emblems_before = snapshot_bytes(&emblems);
        assert_eq!(
            unsafe {
                hud_terra_emblems_decode(
                    emblems_bytes.as_ptr(),
                    emblems_bytes.len(),
                    &map,
                    &mut emblems,
                )
            },
            Status::InvalidArgument.as_i32()
        );
        assert_eq!(snapshot_bytes(&emblems), emblems_before);
        assert_eq!(emblems.side, 510);
        assert_eq!(emblems.emblems_len, map.sectors_len + map.cities_len);

        let mut codes = HudOperationCodes::empty();
        assert_eq!(
            unsafe {
                hud_operation_codes_decode(codes_bytes.as_ptr(), codes_bytes.len(), &mut codes)
            },
            Status::Ok.as_i32()
        );
        let codes_before = snapshot_bytes(&codes);
        assert_eq!(
            unsafe {
                hud_operation_codes_decode(codes_bytes.as_ptr(), codes_bytes.len(), &mut codes)
            },
            Status::InvalidArgument.as_i32()
        );
        assert_eq!(snapshot_bytes(&codes), codes_before);
        assert_eq!(codes.hangul_initials_len, 19);
        assert_eq!(codes.hangul_vowels_len, 21);

        unsafe {
            hud_terra_emblems_free(&mut emblems);
            assert_all_zero(&emblems);
            hud_terra_emblems_free(&mut emblems);
            hud_terra_fog_free(&mut fog);
            assert_all_zero(&fog);
            hud_terra_fog_free(&mut fog);
            hud_operation_codes_free(&mut codes);
            assert_all_zero(&codes);
            hud_operation_codes_free(&mut codes);
            hud_terra_map_free(&mut map);
            assert_all_zero(&map);
            hud_terra_map_free(&mut map);
        }

        let mut surface = HudTerraSurface::empty();
        assert_eq!(
            unsafe {
                hud_terra_surface_decode(
                    terra_bytes.as_ptr(),
                    terra_bytes.len(),
                    fog_bytes.as_ptr(),
                    fog_bytes.len(),
                    emblems_bytes.as_ptr(),
                    emblems_bytes.len(),
                    codes_bytes.as_ptr(),
                    codes_bytes.len(),
                    &mut surface,
                )
            },
            Status::Ok.as_i32()
        );
        let surface_before = snapshot_bytes(&surface);
        assert_eq!(
            unsafe {
                hud_terra_surface_decode(
                    terra_bytes.as_ptr(),
                    terra_bytes.len(),
                    fog_bytes.as_ptr(),
                    fog_bytes.len(),
                    emblems_bytes.as_ptr(),
                    emblems_bytes.len(),
                    codes_bytes.as_ptr(),
                    codes_bytes.len(),
                    &mut surface,
                )
            },
            Status::InvalidArgument.as_i32()
        );
        assert_eq!(snapshot_bytes(&surface), surface_before);
        assert_eq!(surface.sector_geometries_len, 19);
        assert!(surface.sector_edges_len > 0);
        assert!(surface.hover.owners_len > 0);
        assert!(surface.edge.squares_len > 0);

        unsafe {
            hud_terra_surface_free(&mut surface);
            assert_all_zero(&surface);
            hud_terra_surface_free(&mut surface);
        }
    }
}
