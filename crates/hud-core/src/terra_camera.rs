//! Pure Terra camera, gesture and picking operations. World points belong to
//! TerraMap. Surface points use the square surrounding the HUD centre disc.

use crate::terra_map::{Point, Rect, Size, TerraSector, TerraSectorKind};
use crate::terra_metrics::*;
use crate::terra_surface::TerraEdge;

pub use crate::terra_markers::{
    clearing_clamp, clearing_contains, coordinate_spot, emblem_spot, label_scale, pick_pin,
    pick_sector, pick_tag, Label, Pin, Tag,
};
pub use crate::terra_metrics::{DRAG_THRESHOLD, KEY_PAN_STEP, KEY_ZOOM_STEP, SIDE};
pub use crate::terra_projection::{ground_from_surface, surface_from_ground, widest_reach};

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TerraCamera {
    pub center: Point,
    /// Demo pixels per world unit.
    pub zoom: f64,
    pub is_flat: bool,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CountryLimit {
    pub bounds: Rect,
    pub maximum_zoom: f64,
    pub floor: Rect,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Drag {
    /// Initial surface point and the world point currently held.
    pub start: Point,
    pub world: Point,
    /// The press camera supplies the zoom and tilt for every step.
    pub camera: TerraCamera,
    pub moved: bool,
}

pub fn wheel_factor(notches: f64) -> Option<f64> {
    (notches.is_finite() && notches != 0.0)
        .then(|| WHEEL_ZOOM_STEP.powf(notches.clamp(-NOTCH_LIMIT, NOTCH_LIMIT)))
}

pub fn pinch_factor(magnification: f64) -> Option<f64> {
    (magnification.is_finite() && magnification != 0.0)
        .then(|| (1.0 + magnification).clamp(PINCH_LIMITS.0, PINCH_LIMITS.1))
}

pub fn zoom_range(country: Option<CountryLimit>) -> (f64, f64) {
    let Some(limit) = country else {
        return ZOOM_RANGE;
    };
    let upper = ZOOM_RANGE.1.max(limit.maximum_zoom);
    let floor = limit.floor;
    if floor.width <= 0.0 || floor.height <= 0.0 {
        return (ZOOM_RANGE.0, upper);
    }
    let spanning = DEMO_DISC / floor.width.min(floor.height);
    (spanning.clamp(ZOOM_RANGE.0, upper), upper)
}

pub fn flat_disc_reach(zoom: f64) -> f64 {
    DEMO_DISC / 2.0 / zoom
}

pub fn pan_margins(zoom: f64) -> Size {
    let half_width = flat_disc_reach(zoom);
    let half_height = half_width / MINIMUM_TILT_COSINE.max(TILT.cos());
    Size {
        width: half_width * PAN_FIT.x,
        height: half_height * PAN_FIT.y,
    }
}

pub fn pan_aspect() -> f64 {
    let margins = pan_margins(1.0);
    margins.height / margins.width
}

impl TerraCamera {
    pub const OVERVIEW: Self = Self {
        center: OVERVIEW,
        zoom: OVERVIEW_ZOOM,
        is_flat: false,
    };

    /// With a previous camera, move along the edge. Without one, land at a
    /// target. The country view keeps the entire flat disc on its floor.
    pub fn constrained(
        mut self,
        edge: &TerraEdge,
        country: Option<CountryLimit>,
        previous: Option<Self>,
    ) -> Self {
        if !self.center.is_finite() || !self.zoom.is_finite() {
            return Self::OVERVIEW;
        }
        let (min, max) = zoom_range(country);
        self.zoom = self.zoom.clamp(min, max);
        if let Some(limit) = country {
            let bounds = limit.bounds.inset_by(-PAN_MARGIN, -PAN_MARGIN);
            let floor = limit.floor;
            let reach = flat_disc_reach(self.zoom);
            let clamp = |v: f64, low: f64, high: f64, floor_low: f64, floor_high: f64| {
                let kept = high.min(low.max(v));
                if floor_low + reach <= floor_high - reach {
                    kept.clamp(floor_low + reach, floor_high - reach)
                } else {
                    (floor_low + floor_high) / 2.0
                }
            };
            self.center = Point::new(
                clamp(
                    self.center.x,
                    bounds.min_x(),
                    bounds.max_x(),
                    floor.min_x(),
                    floor.max_x(),
                ),
                clamp(
                    self.center.y,
                    bounds.min_y(),
                    bounds.max_y(),
                    floor.min_y(),
                    floor.max_y(),
                ),
            );
            return self;
        }

        let bounds = edge.open_bounds;
        if bounds.is_empty() {
            return self;
        }
        let margins = |zoom| {
            let m = pan_margins(zoom);
            Size {
                width: (bounds.width / 2.0).min(m.width),
                height: (bounds.height / 2.0).min(m.height),
            }
        };
        let aspect = pan_aspect();
        let room = |m: Size| m.width.min(m.height / aspect);
        let shown = margins(self.zoom);
        let wanted = room(shown);
        let allowed = bounds.inset_by(shown.width, shown.height);
        let widened = previous.map_or(0.0, |p| (wanted - room(margins(p.zoom))).max(0.0));
        self.center = edge.roomy_centre(
            self.center,
            previous.map(|p| p.center),
            wanted,
            widened,
            allowed,
        );
        self
    }

    pub fn zoom_at(
        self,
        point: Point,
        factor: f64,
        edge: &TerraEdge,
        country: Option<CountryLimit>,
    ) -> Self {
        if !factor.is_finite() || factor <= 0.0 {
            return self;
        }
        let anchor = self.unproject(point).unwrap_or(self.center);
        let (min, max) = zoom_range(country);
        let zoom = (self.zoom * factor).clamp(min, max);
        Self::keeping(anchor, point, zoom, self.is_flat)
            .map_or(self, |next| next.constrained(edge, country, Some(self)))
    }

    pub fn pan(self, delta: Point, edge: &TerraEdge, country: Option<CountryLimit>) -> Self {
        let next = Self {
            center: self.center - delta / self.scale(),
            ..self
        };
        next.constrained(edge, country, Some(self))
    }

    pub fn drag(
        self,
        mut press: Drag,
        pointer: Point,
        edge: &TerraEdge,
        country: Option<CountryLimit>,
    ) -> (Self, Drag) {
        let delta = pointer - press.start;
        if !pointer.is_finite() || !(press.moved || delta.x.abs() + delta.y.abs() > DRAG_THRESHOLD)
        {
            return (self, press);
        }
        press.moved = true;
        let held = press.camera;
        let Some(moved) = Self::keeping(press.world, pointer, held.zoom, held.is_flat) else {
            return (self, press);
        };
        let camera = moved.constrained(edge, country, Some(self));
        // Re-read after the clamp so the first reverse step leaves the cut.
        if country.is_none() {
            if let Some(world) = camera.unproject(pointer) {
                press.world = world;
            }
        }
        (camera, press)
    }
}

pub fn framing(bounds: Rect) -> TerraCamera {
    let fit = (SECTOR_FIT.x / bounds.width.max(1.0)).min(SECTOR_FIT.y / bounds.height.max(1.0));
    TerraCamera {
        center: bounds.centre(),
        zoom: fit.clamp(SECTOR_ZOOM.0, SECTOR_ZOOM.1),
        is_flat: false,
    }
}

pub fn country_view_scale(width: f64, height: f64) -> f64 {
    let horizontal = FIT_AREA.width * DEMO_SCALE / (width + COUNTRY_MARGIN);
    let vertical = FIT_AREA.height * DEMO_SCALE / (height + COUNTRY_MARGIN);
    horizontal
        .min(vertical)
        .clamp(COUNTRY_SCALE.0, COUNTRY_SCALE.1)
}

impl TerraSector {
    pub fn enlargement(&self) -> f64 {
        if self.kind != TerraSectorKind::Land {
            return 1.0;
        }
        (REFERENCE_CELLS / self.cells.len().max(1) as f64)
            .sqrt()
            .clamp(1.0, MAX_ENLARGEMENT)
    }

    pub fn enlarged(&self, p: Point) -> Point {
        self.centroid + (p - self.centroid) * self.enlargement()
    }

    pub fn reduced(&self, p: Point) -> Point {
        self.centroid + (p - self.centroid) / self.enlargement()
    }

    pub fn enlarged_rect(&self, r: Rect) -> Rect {
        let a = self.enlarged(Point::new(r.min_x(), r.min_y()));
        let b = self.enlarged(Point::new(r.max_x(), r.max_y()));
        Rect {
            x: a.x,
            y: a.y,
            width: b.x - a.x,
            height: b.y - a.y,
        }
    }

    pub fn country_view_scale(&self) -> f64 {
        let factor = self.enlargement();
        country_view_scale(self.bounds.width * factor, self.bounds.height * factor)
    }
}

/// The camera frames the enlarged sector and stored assignment spots. Only
/// the sector itself contributes to the country limit's bounds.
pub fn country_framing(
    sector: &TerraSector,
    spots: &[impl Copy + Into<Point>],
    floor: Rect,
) -> (TerraCamera, CountryLimit) {
    let bounds = sector.enlarged_rect(sector.bounds);
    let mut frame = bounds;
    for &spot in spots {
        let area = Rect::at(sector.enlarged(spot.into())).inset_by(-SPOT_MARGIN, -SPOT_MARGIN);
        frame = frame.union_with(area);
    }
    let zoom = country_view_scale(frame.width, frame.height) / DEMO_SCALE;
    let middle = DEMO_DISC / 2.0;
    let offset = FIT_AREA.centre() - Point::new(middle, middle);
    let center = frame.centre() - offset / zoom;
    let limit = CountryLimit {
        bounds,
        maximum_zoom: zoom,
        floor,
    };
    (
        TerraCamera {
            center,
            zoom,
            is_flat: true,
        },
        limit,
    )
}

pub fn assignment_framing(
    sector: &TerraSector,
    spots: &[impl Copy + Into<Point>],
) -> Option<TerraCamera> {
    let bounds = spots
        .iter()
        .map(|&p| Rect::at(sector.enlarged(p.into())))
        .reduce(Rect::union_with)?;
    let fit = (PANEL_FIT.x / (bounds.width + 1.0)).min(PANEL_FIT.y / (bounds.height + 1.0));
    let zoom = fit.clamp(PANEL_ZOOM.0, PANEL_ZOOM.1);
    let center = bounds.centre() + PANEL_SHIFT / zoom;
    Some(TerraCamera {
        center,
        zoom,
        is_flat: true,
    })
}
