//! Label, marker and country-clearing geometry. Hosts provide measured
//! boxes and the visible markers in drawing order, with no native objects.

use crate::terra_camera::TerraCamera;
use crate::terra_map::{Point, Rect, Size, TerraMap, TerraSector};
use crate::terra_metrics::*;
use crate::terra_surface::TerraHoverGrid;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Label {
    pub sector: usize,
    pub point: Point,
    pub size: Size,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Pin {
    /// Painted world position, enlarged for a dot in its open country.
    pub point: Point,
    /// Hit radius at pin scale before perspective.
    pub radius: f64,
    /// Local plate rect. An empty rect means there is no plate.
    pub plate: Rect,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Tag {
    pub point: Point,
    pub hit_box: Rect,
}

pub fn label_scale(zoom: f64) -> f64 {
    zoom.clamp(LABEL_SCALE.0, LABEL_SCALE.1)
}

impl Label {
    pub fn placement(self, camera: TerraCamera) -> Option<(Rect, f64)> {
        let (point, depth) = camera.project(self.point)?;
        let scale = label_scale(camera.zoom) * depth;
        let width = self.size.width * scale;
        let height = self.size.height * scale;
        let bounds = Rect {
            x: point.x - width / 2.0,
            y: point.y - height,
            width,
            height,
        };
        Some((bounds, scale))
    }
}

impl Rect {
    fn placed_at(self, point: Point, scale: f64) -> Rect {
        Rect {
            x: point.x + self.min_x() * scale,
            y: point.y + self.min_y() * scale,
            width: self.width * scale,
            height: self.height * scale,
        }
    }
}

/// Labels outrank the underlying ground. The closest label anchor wins,
/// with ties resolved in the original label order.
pub fn pick_sector(
    hover: &TerraHoverGrid,
    camera: TerraCamera,
    point: Point,
    labels: &[impl Copy + Into<Label>],
) -> Option<usize> {
    if !point.is_finite() {
        return None;
    }
    let mut best = None;
    let mut nearest = f64::INFINITY;
    for &item in labels {
        let label: Label = item.into();
        let Some((bounds, _)) = label.placement(camera) else {
            continue;
        };
        if bounds.contains_point(point) {
            let distance = (point.x - bounds.mid_x()).abs() + (point.y - bounds.max_y()).abs();
            if distance < nearest {
                nearest = distance;
                best = Some(label.sector);
            }
        }
    }
    best.or_else(|| hover.sector_at(camera.unproject(point)?))
}

impl Pin {
    pub fn circle(self, camera: TerraCamera) -> Option<(Point, f64, f64)> {
        let (centre, depth) = camera.project(self.point)?;
        Some((centre, self.radius * depth, depth))
    }
}

/// The result indexes the visible pin slice. A plate hit pays an extra
/// radius in TerraSurface.shownDot's distance ranking.
pub fn pick_pin(
    camera: TerraCamera,
    point: Point,
    pins: &[impl Copy + Into<Pin>],
) -> Option<usize> {
    if !point.is_finite() {
        return None;
    }
    let mut best = None;
    let mut nearest = f64::INFINITY;
    for (i, &item) in pins.iter().enumerate() {
        let pin: Pin = item.into();
        let Some((centre, radius, depth)) = pin.circle(camera) else {
            continue;
        };
        let distance = (point - centre).length();
        let rank = if distance <= radius {
            distance
        } else if pin.plate.placed_at(centre, depth).contains_point(point) {
            radius + distance
        } else {
            continue;
        };
        if rank < nearest {
            nearest = rank;
            best = Some(i);
        }
    }
    best
}

/// Operation tags draw flat in the assignment view. The last drawn wins.
pub fn pick_tag(
    camera: TerraCamera,
    point: Point,
    tags: &[impl Copy + Into<Tag>],
) -> Option<usize> {
    if !point.is_finite() {
        return None;
    }
    tags.iter().rposition(|&item| {
        let tag: Tag = item.into();
        camera
            .project(tag.point)
            .is_some_and(|(spot, _)| tag.hit_box.placed_at(spot, 1.0).contains_point(point))
    })
}

pub fn emblem_spot(sector: &TerraSector) -> Rect {
    let bounds = sector.enlarged_rect(sector.bounds);
    let unit = DEMO_SCALE / sector.country_view_scale();
    let side = (bounds.height * EMBLEM_SHARE).clamp(EMBLEM_SIZE.0 * unit, EMBLEM_SIZE.1 * unit);
    Rect {
        x: bounds.max_x() - side * EMBLEM_OFFSET.x,
        y: bounds.min_y() - side * EMBLEM_OFFSET.y,
        width: side,
        height: side,
    }
}

/// The coordinate plate stands beside the sector and moves down if it
/// overlaps the emblem. Both are in the enlarged country's world space.
pub fn coordinate_spot(sector: &TerraSector, cell_width: f64, zoom: f64, tag: Rect) -> Point {
    let centre = sector.centroid;
    let bounds = sector.enlarged_rect(sector.bounds);
    let unit = 1.0 / zoom.max(f64::EPSILON);
    let clearance = TARGET_SIZE * unit;
    let step = COORDINATE_OFFSET * cell_width;
    let leaves = |delta: f64, c: f64, min: f64, max: f64| {
        if delta > 0.0 {
            (max + clearance - c) / delta
        } else if delta < 0.0 {
            (min - clearance - c) / delta
        } else {
            f64::INFINITY
        }
    };
    let dx = leaves(step.x, centre.x, bounds.min_x(), bounds.max_x());
    let dy = leaves(step.y, centre.y, bounds.min_y(), bounds.max_y());
    let mut spot = centre + step * dx.min(dy).clamp(1.0, sector.enlargement());
    let emblem = emblem_spot(sector);
    if tag.placed_at(spot, unit).intersects(emblem) {
        spot.y = emblem.max_y() - tag.min_y() * unit;
    }
    spot
}

pub fn clearing_contains(map: &TerraMap, index: usize, point: Point) -> bool {
    let Some(sector) = map.sectors.get(index) else {
        return false;
    };
    if !point.is_finite() {
        return false;
    }
    if let Some(oval) = sector.oval {
        let dx = (point.x - oval.centre.x) / (oval.radii.width + SEA_DRAG_MARGIN);
        let dy = (point.y - oval.centre.y) / (oval.radii.height + SEA_DRAG_MARGIN);
        return dx * dx + dy * dy <= 1.0;
    }
    let mut holds = false;
    map.for_each_cell_near(point, map.cell_radius * DRAG_REACH, |cell, _| {
        holds = holds || map.cells[cell].kind.sector_index() == Some(index);
    });
    holds
}

/// Accepted drag offset in stored world coordinates. Starting the search
/// at the nearest cell lets a drag slide around rounded clearing edges.
pub fn clearing_clamp(map: &TerraMap, index: usize, origin: Point, desired: Point) -> Point {
    let Some(sector) = map.sectors.get(index) else {
        return desired;
    };
    let wanted = origin + desired;
    if clearing_contains(map, index, wanted) {
        return desired;
    }
    let anchor = if let Some(oval) = sector.oval {
        oval.centre
    } else {
        let distance = |p: Point| {
            let d = p - wanted;
            d.x * d.x + d.y * d.y
        };
        let nearest = sector
            .cells
            .iter()
            .map(|&cell| map.cells[cell as usize].position)
            .min_by(|&a, &b| distance(a).total_cmp(&distance(b)));
        let Some(point) = nearest else {
            return Point::new(0.0, 0.0);
        };
        point
    };
    let toward = |share| anchor + (wanted - anchor) * share;
    let mut low = 0.0;
    let mut high = 1.0;
    for _ in 0..DRAG_HALVINGS {
        let middle = (low + high) / 2.0;
        if clearing_contains(map, index, toward(middle)) {
            low = middle;
        } else {
            high = middle;
        }
    }
    toward(low) - origin
}
