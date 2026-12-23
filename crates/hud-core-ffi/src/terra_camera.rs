//! Terra camera C interface. All array and pointer lifetimes are described
//! in hud_terra_camera.h. Only the immutable view survives a call.

use super::{checked, input_slice, layout, HudPoint, HudRect, HudSize, HudStatus};
use hud_core::terra_camera::{self as camera, CountryLimit, Drag, Label, Pin, Tag, TerraCamera};
use hud_core::terra_fog::TerraFogNoise;
use hud_core::terra_map::{Point, Rect, Size, TerraMap, TerraSector};
use hud_core::terra_surface::{TerraEdge, TerraHoverGrid};
use hud_core::Status;
use std::ptr;

/// Opaque to callers. Keep the decoded picker grids and fog footprint
/// without retaining the noise planes or decoding unused artwork.
pub struct HudTerraView {
    pub(crate) map: TerraMap,
    floor: Rect,
    edge: TerraEdge,
    hover: TerraHoverGrid,
}

impl HudTerraView {
    pub(crate) fn sector(&self, i: usize) -> Result<&TerraSector, Status> {
        self.map.sectors.get(i).ok_or(Status::InvalidArgument)
    }
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct HudTerraCamera {
    center: HudPoint,
    zoom: f64,
    is_flat: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct HudTerraCountryLimit {
    bounds: HudRect,
    maximum_zoom: f64,
    floor: HudRect,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct HudTerraDrag {
    start: HudPoint,
    world: HudPoint,
    camera: HudTerraCamera,
    moved: u8,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct HudTerraProjection {
    point: HudPoint,
    depth_scale: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct HudTerraLabel {
    sector: usize,
    point: HudPoint,
    size: HudSize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct HudTerraPin {
    point: HudPoint,
    radius: f64,
    plate: HudRect,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct HudTerraTag {
    point: HudPoint,
    hit_box: HudRect,
}

#[repr(C)]
pub struct HudTerraGestures {
    wheel_factor: f64,
    pinch_factor: f64,
    key_pan_step: f64,
    key_zoom_step: f64,
    drag_threshold: f64,
}

pub(crate) fn abi_layout(which: u32) -> Option<(usize, usize)> {
    Some(match which {
        21 => layout::<HudTerraCamera>(),
        22 => layout::<HudTerraCountryLimit>(),
        23 => layout::<HudTerraDrag>(),
        24 => layout::<HudTerraProjection>(),
        25 => layout::<HudTerraLabel>(),
        26 => layout::<HudTerraPin>(),
        27 => layout::<HudTerraTag>(),
        28 => layout::<HudTerraGestures>(),
        _ => return None,
    })
}

impl From<HudPoint> for Point {
    fn from(p: HudPoint) -> Self {
        Self::new(p.x, p.y)
    }
}

impl From<HudRect> for Rect {
    fn from(r: HudRect) -> Self {
        Self {
            x: r.x,
            y: r.y,
            width: r.width,
            height: r.height,
        }
    }
}

impl From<HudTerraLabel> for Label {
    fn from(label: HudTerraLabel) -> Self {
        Self {
            sector: label.sector,
            point: label.point.into(),
            size: Size {
                width: label.size.width,
                height: label.size.height,
            },
        }
    }
}

impl From<HudTerraPin> for Pin {
    fn from(pin: HudTerraPin) -> Self {
        Self {
            point: pin.point.into(),
            radius: pin.radius,
            plate: pin.plate.into(),
        }
    }
}

impl From<HudTerraTag> for Tag {
    fn from(tag: HudTerraTag) -> Self {
        Self {
            point: tag.point.into(),
            hit_box: tag.hit_box.into(),
        }
    }
}

impl From<HudTerraCamera> for TerraCamera {
    fn from(c: HudTerraCamera) -> Self {
        Self {
            center: c.center.into(),
            zoom: c.zoom,
            is_flat: c.is_flat != 0,
        }
    }
}

impl From<TerraCamera> for HudTerraCamera {
    fn from(c: TerraCamera) -> Self {
        Self {
            center: c.center.into(),
            zoom: c.zoom,
            is_flat: c.is_flat as u8,
        }
    }
}

impl From<HudTerraCountryLimit> for CountryLimit {
    fn from(v: HudTerraCountryLimit) -> Self {
        Self {
            bounds: v.bounds.into(),
            maximum_zoom: v.maximum_zoom,
            floor: v.floor.into(),
        }
    }
}

impl From<CountryLimit> for HudTerraCountryLimit {
    fn from(v: CountryLimit) -> Self {
        Self {
            bounds: v.bounds.into(),
            maximum_zoom: v.maximum_zoom,
            floor: v.floor.into(),
        }
    }
}

pub(crate) unsafe fn view<'a>(p: *const HudTerraView) -> Result<&'a HudTerraView, Status> {
    if !p.is_aligned() {
        return Err(Status::InvalidArgument);
    }
    unsafe { p.as_ref() }.ok_or(Status::InvalidArgument)
}

pub(crate) fn check_output<T>(p: *mut T, len: usize) -> Result<(), Status> {
    if len != 0
        && (p.is_null()
            || !p.is_aligned()
            || len > isize::MAX as usize / std::mem::size_of::<T>().max(1))
    {
        return Err(Status::InvalidArgument);
    }
    Ok(())
}

/// Write only on success. Output memory need not have been initialized.
unsafe fn output<T>(out: *mut T, make: impl FnOnce() -> Result<T, Status>) -> HudStatus {
    checked(|| {
        check_output(out, 1)?;
        let value = make()?;
        unsafe { out.write(value) };
        Ok(())
    })
}

unsafe fn optional<T: Copy, U: From<T>>(p: *const T) -> Result<Option<U>, Status> {
    if !p.is_aligned() {
        return Err(Status::InvalidArgument);
    }
    Ok(unsafe { p.as_ref() }.copied().map(U::from))
}

/// Stream a whole batch directly into the caller's buffer.
unsafe fn transform<T>(
    input: *const HudPoint,
    len: usize,
    out: *mut T,
    f: impl Fn(Point) -> T,
) -> Result<(), Status> {
    check_output(out, len)?;
    for (i, &p) in unsafe { input_slice(input, len)? }.iter().enumerate() {
        unsafe { out.add(i).write(f(p.into())) };
    }
    Ok(())
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_view_new(
    terra_data: *const u8,
    terra_len: usize,
    fog_data: *const u8,
    fog_len: usize,
    out: *mut *mut HudTerraView,
) -> HudStatus {
    checked(|| unsafe {
        check_output(out, 1)?;
        if !(*out).is_null() {
            return Err(Status::InvalidArgument);
        }
        let map = TerraMap::decode(input_slice(terra_data, terra_len)?)?;
        let floor = TerraFogNoise::decode(input_slice(fog_data, fog_len)?, &map)?.world_rect();
        let edge = TerraEdge::build(&map);
        let hover = TerraHoverGrid::build(&map);
        out.write(Box::into_raw(Box::new(HudTerraView {
            map,
            floor,
            edge,
            hover,
        })));
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_view_free(view: *mut *mut HudTerraView) -> HudStatus {
    checked(|| unsafe {
        if !view.is_null() {
            check_output(view, 1)?;
            let old = view.replace(ptr::null_mut());
            if !old.is_null() {
                drop(Box::from_raw(old));
            }
        }
        Ok(())
    })
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_constrain(
    owner: *const HudTerraView,
    current: HudTerraCamera,
    limit: *const HudTerraCountryLimit,
    previous: *const HudTerraCamera,
    out: *mut HudTerraCamera,
) -> HudStatus {
    unsafe {
        output(out, || {
            let previous = optional(previous)?;
            let limit = optional(limit)?;
            Ok(TerraCamera::from(current)
                .constrained(&view(owner)?.edge, limit, previous)
                .into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_zoom(
    owner: *const HudTerraView,
    current: HudTerraCamera,
    limit: *const HudTerraCountryLimit,
    point: HudPoint,
    factor: f64,
    out: *mut HudTerraCamera,
) -> HudStatus {
    unsafe {
        output(out, || {
            let limit = optional(limit)?;
            Ok(TerraCamera::from(current)
                .zoom_at(point.into(), factor, &view(owner)?.edge, limit)
                .into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_pan(
    owner: *const HudTerraView,
    current: HudTerraCamera,
    limit: *const HudTerraCountryLimit,
    delta: HudPoint,
    out: *mut HudTerraCamera,
) -> HudStatus {
    unsafe {
        output(out, || {
            let limit = optional(limit)?;
            Ok(TerraCamera::from(current)
                .pan(delta.into(), &view(owner)?.edge, limit)
                .into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_drag_step(
    owner: *const HudTerraView,
    current: HudTerraCamera,
    limit: *const HudTerraCountryLimit,
    pointer: HudPoint,
    drag: *mut HudTerraDrag,
    out: *mut HudTerraCamera,
) -> HudStatus {
    unsafe {
        output(out, || {
            check_output(drag, 1)?;
            let press = Drag {
                start: (*drag).start.into(),
                world: (*drag).world.into(),
                camera: (*drag).camera.into(),
                moved: (*drag).moved != 0,
            };
            let limit = optional(limit)?;
            let (next, held) =
                TerraCamera::from(current).drag(press, pointer.into(), &view(owner)?.edge, limit);
            (*drag).world = held.world.into();
            (*drag).moved = held.moved as u8;
            Ok(next.into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_project(
    current: HudTerraCamera,
    world: *const HudPoint,
    len: usize,
    out: *mut HudTerraProjection,
) -> HudStatus {
    let camera = TerraCamera::from(current);
    checked(|| unsafe {
        transform(world, len, out, |p| {
            camera
                .project(p)
                .map_or_else(HudTerraProjection::default, |(point, depth_scale)| {
                    HudTerraProjection {
                        point: point.into(),
                        depth_scale,
                    }
                })
        })
    })
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_unproject(
    current: HudTerraCamera,
    surface: *const HudPoint,
    len: usize,
    out: *mut HudPoint,
) -> HudStatus {
    let camera = TerraCamera::from(current);
    checked(|| unsafe {
        transform(surface, len, out, |p| {
            camera
                .unproject(p)
                .unwrap_or(Point::new(f64::NAN, f64::NAN))
                .into()
        })
    })
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_framing(
    owner: *const HudTerraView,
    sector: usize,
    out: *mut HudTerraCamera,
) -> HudStatus {
    unsafe {
        output(out, || {
            Ok(camera::framing(view(owner)?.sector(sector)?.bounds).into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_country_framing(
    owner: *const HudTerraView,
    sector: usize,
    spots: *const HudPoint,
    len: usize,
    out: *mut HudTerraCamera,
    out_limit: *mut HudTerraCountryLimit,
) -> HudStatus {
    unsafe {
        output(out, || {
            check_output(out_limit, 1)?;
            let v = view(owner)?;
            let (camera, limit) =
                camera::country_framing(v.sector(sector)?, input_slice(spots, len)?, v.floor);
            out_limit.write(limit.into());
            Ok(camera.into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_assignment_framing(
    owner: *const HudTerraView,
    sector: usize,
    spots: *const HudPoint,
    len: usize,
    out: *mut HudTerraCamera,
) -> HudStatus {
    unsafe {
        output(out, || {
            let camera =
                camera::assignment_framing(view(owner)?.sector(sector)?, input_slice(spots, len)?);
            Ok(camera.map(Into::into).unwrap_or_default())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_country_points(
    owner: *const HudTerraView,
    sector: usize,
    input: *const HudPoint,
    len: usize,
    reduce: u8,
    out: *mut HudPoint,
) -> HudStatus {
    checked(|| unsafe {
        let sector = view(owner)?.sector(sector)?;
        transform(input, len, out, |p| {
            if reduce != 0 {
                sector.reduced(p).into()
            } else {
                sector.enlarged(p).into()
            }
        })
    })
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_coordinate_spot(
    owner: *const HudTerraView,
    sector: usize,
    zoom: f64,
    tag: HudRect,
    out: *mut HudPoint,
) -> HudStatus {
    unsafe {
        output(out, || {
            let v = view(owner)?;
            Ok(
                camera::coordinate_spot(v.sector(sector)?, v.map.cell_width(), zoom, tag.into())
                    .into(),
            )
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_emblem_spot(
    owner: *const HudTerraView,
    sector: usize,
    out: *mut HudRect,
) -> HudStatus {
    unsafe {
        output(out, || {
            Ok(camera::emblem_spot(view(owner)?.sector(sector)?).into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_pick_sector(
    owner: *const HudTerraView,
    current: HudTerraCamera,
    point: HudPoint,
    labels: *const HudTerraLabel,
    len: usize,
    out: *mut usize,
) -> HudStatus {
    unsafe {
        output(out, || {
            let v = view(owner)?;
            let labels = input_slice(labels, len)?;
            if labels
                .iter()
                .any(|label| label.sector >= v.map.sectors.len())
            {
                return Err(Status::InvalidArgument);
            }
            Ok(
                camera::pick_sector(&v.hover, current.into(), point.into(), labels)
                    .unwrap_or(usize::MAX),
            )
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_pick_pin(
    current: HudTerraCamera,
    point: HudPoint,
    pins: *const HudTerraPin,
    len: usize,
    out: *mut usize,
) -> HudStatus {
    unsafe {
        output(out, || {
            let visible = input_slice(pins, len)?;
            Ok(camera::pick_pin(current.into(), point.into(), visible).unwrap_or(usize::MAX))
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_pick_tag(
    current: HudTerraCamera,
    point: HudPoint,
    tags: *const HudTerraTag,
    len: usize,
    out: *mut usize,
) -> HudStatus {
    unsafe {
        output(out, || {
            let visible = input_slice(tags, len)?;
            Ok(camera::pick_tag(current.into(), point.into(), visible).unwrap_or(usize::MAX))
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_clearing_contains(
    owner: *const HudTerraView,
    sector: usize,
    point: HudPoint,
    out: *mut u8,
) -> HudStatus {
    unsafe {
        output(out, || {
            let v = view(owner)?;
            v.sector(sector)?;
            Ok(camera::clearing_contains(&v.map, sector, point.into()) as u8)
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_clearing_clamp(
    owner: *const HudTerraView,
    sector: usize,
    origin: HudPoint,
    desired: HudPoint,
    out: *mut HudPoint,
) -> HudStatus {
    unsafe {
        output(out, || {
            let v = view(owner)?;
            v.sector(sector)?;
            Ok(camera::clearing_clamp(&v.map, sector, origin.into(), desired.into()).into())
        })
    }
}

#[no_mangle]
pub unsafe extern "C" fn hud_terra_gesture_factors(
    notches: f64,
    magnification: f64,
    out: *mut HudTerraGestures,
) -> HudStatus {
    unsafe {
        output(out, || {
            Ok(HudTerraGestures {
                wheel_factor: camera::wheel_factor(notches).unwrap_or_default(),
                pinch_factor: camera::pinch_factor(magnification).unwrap_or_default(),
                key_pan_step: camera::KEY_PAN_STEP,
                key_zoom_step: camera::KEY_ZOOM_STEP,
                drag_threshold: camera::DRAG_THRESHOLD,
            })
        })
    }
}

#[cfg(test)]
pub(crate) fn test_view() -> *mut HudTerraView {
    let map = include_bytes!("../../../Resources/WorldMap/Terra.bin");
    let fog = include_bytes!("../../../Resources/WorldMap/TerraFog.bin");
    let mut owner = ptr::null_mut();
    let result =
        unsafe { hud_terra_view_new(map.as_ptr(), map.len(), fog.as_ptr(), fog.len(), &mut owner) };
    assert_eq!(result, Status::Ok.as_i32());
    assert!(!owner.is_null());
    owner
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn view_ownership_and_failure_paths() {
        let invalid = Status::InvalidArgument.as_i32();
        unsafe {
            let mut empty = ptr::null_mut();
            assert_eq!(
                hud_terra_view_new(ptr::null(), 0, ptr::null(), 0, &mut empty),
                Status::InvalidData.as_i32()
            );
            assert!(empty.is_null());
            let mut owner = test_view();
            let before = owner;
            assert_eq!(
                hud_terra_view_new(ptr::null(), 0, ptr::null(), 0, &mut owner),
                invalid
            );
            assert_eq!(owner, before);
            let mut camera = HudTerraCamera::from(TerraCamera::OVERVIEW);
            assert_eq!(hud_terra_framing(owner, usize::MAX, &mut camera), invalid);
            assert_eq!(TerraCamera::from(camera), TerraCamera::OVERVIEW);
            assert_eq!(
                hud_terra_country_framing(owner, 0, ptr::null(), 0, &mut camera, ptr::null_mut()),
                invalid
            );
            assert_eq!(hud_terra_view_free(&mut owner), Status::Ok.as_i32());
            assert!(owner.is_null());
            assert_eq!(hud_terra_view_free(&mut owner), Status::Ok.as_i32());
            assert_eq!(hud_terra_view_free(ptr::null_mut()), Status::Ok.as_i32());
        }
    }

    #[test]
    fn batch_projection_marks_only_the_misses() {
        let camera = HudTerraCamera::from(TerraCamera::OVERVIEW);
        let world = [
            camera.center,
            HudPoint {
                x: 0.0,
                y: f64::NAN,
            },
            camera.center,
        ];
        let mut projected = [HudTerraProjection::default(); 3];
        unsafe {
            assert_eq!(
                hud_terra_project(camera, world.as_ptr(), 3, projected.as_mut_ptr()),
                0
            );
            assert!(projected[0].depth_scale > 0.0 && projected[1].depth_scale == 0.0);
            assert_eq!(projected[2].depth_scale, projected[0].depth_scale);
            let mut back = HudPoint::default();
            assert_eq!(
                hud_terra_unproject(camera, &projected[2].point, 1, &mut back),
                0
            );
            assert!(
                (back.x - camera.center.x).abs() < 1e-9 && (back.y - camera.center.y).abs() < 1e-9
            );
            assert_eq!(
                hud_terra_project(camera, ptr::null(), 0, ptr::null_mut()),
                0
            );
            assert_eq!(
                hud_terra_project(camera, ptr::null(), 1, projected.as_mut_ptr()),
                Status::InvalidArgument.as_i32()
            );
            assert_eq!(
                hud_terra_project(camera, world.as_ptr(), usize::MAX, projected.as_mut_ptr()),
                Status::InvalidArgument.as_i32()
            );
        }
    }
}
