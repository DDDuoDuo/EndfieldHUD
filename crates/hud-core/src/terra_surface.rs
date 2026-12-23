//! Combined Terra surface data and derived geometry/grid structures ported from
//! `Sources/TerraGeometry.swift` (`TerraSurfaceData`, `TerraSectorGeometry`,
//! `TerraHoverGrid`) and `Sources/TerraEdge.swift` (`TerraEdge`).

use std::collections::VecDeque;
use std::f64::consts::PI;

use crate::operation_codes::OperationCodeTable;
use crate::terra_camera::pan_aspect;
use crate::terra_edge::square_rect;
use crate::terra_emblems::TerraEmblems;
use crate::terra_fog::TerraFogNoise;
use crate::terra_map::{Point, Rect, TerraColour, TerraMap, TerraOval, TerraSectorKind};
use crate::terra_metrics::*;
use crate::Status;

// `MapOperationMetric.Sector`
const WASH_SCALE: f64 = 1.06;
const OVAL_SCALE: f64 = 0.93;
const BLEND_REACH: f64 = 42.0;
const BLEND_FADE: f64 = 34.0;
const BLEND_WEIGHT: f64 = 0.5;
const COLOUR_STEP: f64 = 6.0;
const RING_MINIMUM: f64 = 26.0;
const RING_CELL_FACTOR: f64 = 1.25;
const RING_SCALE: f64 = 1.35;
const HOVER_REACH: f64 = 2.0;
const HOVER_GRID_STEP: f64 = 4.0;
const NEIGHBOUR_REACH: f64 = 0.8;

pub const HOVER_OWNER_NONE: u8 = u8::MAX;

/// Value noise ported verbatim from `MapOperationBriefingNoise` in
/// `Sources/MapOperationBriefingBuilder.swift`.
pub fn briefing_noise_hash(x: i32, y: i32) -> f64 {
    let mut h = x
        .wrapping_mul(374_761_393)
        .wrapping_add(y.wrapping_mul(668_265_263));
    h = (h ^ (((h as u32) >> 13) as i32)).wrapping_mul(1_274_126_177);
    let mixed = (h as u32) ^ ((h as u32) >> 16);
    (mixed as f64) / 4_294_967_295.0
}

pub fn briefing_noise_value(x: f64, y: f64) -> f64 {
    let xi = x.floor();
    let yi = y.floor();
    let fx = x - xi;
    let fy = y - yi;
    let u = fx * fx * (3.0 - 2.0 * fx);
    let v = fy * fy * (3.0 - 2.0 * fy);
    let i = (xi as i64) as i32;
    let j = (yi as i64) as i32;
    let h00 = briefing_noise_hash(i, j);
    let h10 = briefing_noise_hash(i.wrapping_add(1), j);
    let h01 = briefing_noise_hash(i, j.wrapping_add(1));
    let h11 = briefing_noise_hash(i.wrapping_add(1), j.wrapping_add(1));
    let top = h00 + (h10 - h00) * u;
    let bottom = h01 + (h11 - h01) * u;
    top + (bottom - top) * v
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TerraSectorEdge {
    pub a: Point,
    pub b: Point,
    pub side: u8,
    pub tone: TerraColour,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TerraSectorGeometry {
    pub colour: TerraColour,
    pub ring_centre: Point,
    pub ring_radius: f64,
    pub edges: Vec<TerraSectorEdge>,
    pub bounds: Rect,
    pub oval: Option<TerraOval>,
}

fn hexagon_corners(centre: Point, radius: f64) -> [Point; 6] {
    let mut out = [Point { x: 0.0, y: 0.0 }; 6];
    for corner in 0..6usize {
        let angle = ((60 * (corner as i32) - 30) as f64) * PI / 180.0;
        out[corner] = Point {
            x: centre.x + radius * angle.cos(),
            y: centre.y + radius * angle.sin(),
        };
    }
    out
}

impl TerraSectorGeometry {
    #[cfg(test)]
    pub(crate) fn wash_corners(map: &TerraMap, sector_index: usize) -> Vec<Point> {
        let sector = &map.sectors[sector_index];
        if sector.oval.is_some() {
            return Vec::new();
        }
        let wash_radius = map.cell_radius * WASH_SCALE;
        let mut points = Vec::with_capacity(sector.cells.len() * 6);
        for &cell_idx in &sector.cells {
            let centre = map.cells[cell_idx as usize].position;
            points.extend_from_slice(&hexagon_corners(centre, wash_radius));
        }
        points
    }

    /// Builds per-sector rings, traced edges, edge tones and wash bounds
    /// (`TerraSectorGeometry.build` in `Sources/TerraGeometry.swift`).
    pub fn build_all(map: &TerraMap) -> Vec<Self> {
        let r = map.cell_radius;
        let width = map.cell_width();
        let wash_radius = r * WASH_SCALE;

        map.sectors
            .iter()
            .enumerate()
            .map(|(index, sector)| {
                let rr = RING_MINIMUM
                    .max((sector.cells.len() as f64).sqrt() * r * RING_CELL_FACTOR)
                    * RING_SCALE;

                if let Some(oval) = sector.oval {
                    let scale = WASH_SCALE / OVAL_SCALE;
                    let bounds = Rect {
                        x: oval.centre.x - oval.radii.width * scale,
                        y: oval.centre.y - oval.radii.height * scale,
                        width: 2.0 * oval.radii.width * scale,
                        height: 2.0 * oval.radii.height * scale,
                    };
                    return Self {
                        colour: sector.colour,
                        ring_centre: sector.centroid,
                        ring_radius: rr,
                        edges: Vec::new(),
                        bounds,
                        oval: Some(oval),
                    };
                }

                let mut min_x = f64::INFINITY;
                let mut min_y = f64::INFINITY;
                let mut max_x = f64::NEG_INFINITY;
                let mut max_y = f64::NEG_INFINITY;
                let mut edges = Vec::new();

                for &cell_idx in &sector.cells {
                    let centre = map.cells[cell_idx as usize].position;
                    for p in hexagon_corners(centre, wash_radius) {
                        if p.x < min_x {
                            min_x = p.x;
                        }
                        if p.y < min_y {
                            min_y = p.y;
                        }
                        if p.x > max_x {
                            max_x = p.x;
                        }
                        if p.y > max_y {
                            max_y = p.y;
                        }
                    }

                    for side in 0..6usize {
                        let angle = (side as f64) * PI / 3.0;
                        let probe = Point {
                            x: centre.x + width * angle.cos(),
                            y: centre.y + width * angle.sin(),
                        };
                        if let Some(next) = map.cell_index_at(probe, Some(r * NEIGHBOUR_REACH)) {
                            if map.cells[next].kind.sector_index() == Some(index) {
                                continue;
                            }
                        }
                        let a = Point {
                            x: centre.x + r * (angle - PI / 6.0).cos(),
                            y: centre.y + r * (angle - PI / 6.0).sin(),
                        };
                        let b = Point {
                            x: centre.x + r * (angle + PI / 6.0).cos(),
                            y: centre.y + r * (angle + PI / 6.0).sin(),
                        };
                        let midpoint = Point {
                            x: (a.x + b.x) / 2.0,
                            y: (a.y + b.y) / 2.0,
                        };
                        let tone = edge_tone(map, index, midpoint);
                        edges.push(TerraSectorEdge {
                            a,
                            b,
                            side: side as u8,
                            tone,
                        });
                    }
                }

                Self {
                    colour: sector.colour,
                    ring_centre: sector.centroid,
                    ring_radius: rr,
                    edges,
                    bounds: Rect {
                        x: min_x,
                        y: min_y,
                        width: max_x - min_x,
                        height: max_y - min_y,
                    },
                    oval: None,
                }
            })
            .collect()
    }
}

fn edge_tone(map: &TerraMap, sector: usize, point: Point) -> TerraColour {
    let mut nearest: Option<(usize, f64)> = None;
    map.for_each_cell_near(point, BLEND_REACH, |index, d| {
        if let Some(other) = map.cells[index].kind.sector_index() {
            if other != sector && d < nearest.map_or(f64::INFINITY, |n| n.1) {
                nearest = Some((other, d));
            }
        }
    });

    let own = map.sectors[sector].colour;
    let mut channels = [own.red as f64, own.green as f64, own.blue as f64];
    if let Some((other_idx, dist_sq)) = nearest {
        let other = map.sectors[other_idx].colour;
        let fade = 1.0 - (dist_sq.sqrt() - map.cell_width() / 2.0) / BLEND_FADE;
        let weight = BLEND_WEIGHT * fade.clamp(0.0, 1.0);
        let other_channels = [other.red as f64, other.green as f64, other.blue as f64];
        for i in 0..3 {
            channels[i] += (other_channels[i] - channels[i]) * weight;
        }
    }

    let step = |v: f64| -> u8 {
        let stepped = ((v / COLOUR_STEP).round() * COLOUR_STEP) as i32;
        stepped.clamp(0, 255) as u8
    };
    TerraColour {
        red: step(channels[0]),
        green: step(channels[1]),
        blue: step(channels[2]),
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct TerraHoverGrid {
    pub step: f64,
    pub columns: u32,
    pub rows: u32,
    pub owners: Vec<u8>,
}

impl TerraHoverGrid {
    /// Builds the coarse hover lookup grid (`TerraHoverGrid.init(map:)`).
    pub fn build(map: &TerraMap) -> Self {
        let step = HOVER_GRID_STEP;
        let columns = (map.world_size.width / step).ceil() as usize;
        let rows = (map.world_size.height / step).ceil() as usize;
        let count = columns * rows;
        let mut owners = vec![HOVER_OWNER_NONE; count];
        let mut distances = vec![f32::INFINITY; count];

        let reach = HOVER_REACH * map.cell_width();
        let reach_sq_f32 = (reach * reach) as f32;
        let span = (reach / step).ceil() as isize;

        for cell in &map.cells {
            let Some(sector) = cell.kind.sector_index() else {
                continue;
            };
            if sector >= HOVER_OWNER_NONE as usize {
                continue;
            }
            let column = (cell.position.x / step) as isize;
            let row = (cell.position.y / step) as isize;
            let y0 = 0isize.max(row - span) as usize;
            let y1 = (rows as isize - 1).min(row + span) as usize;
            let x0 = 0isize.max(column - span) as usize;
            let x1 = (columns as isize - 1).min(column + span) as usize;
            for y in y0..=y1 {
                for x in x0..=x1 {
                    let dx = (x as f64 + 0.5) * step - cell.position.x;
                    let dy = (y as f64 + 0.5) * step - cell.position.y;
                    let d = (dx * dx + dy * dy) as f32;
                    let idx = y * columns + x;
                    if d < reach_sq_f32 && d < distances[idx] {
                        distances[idx] = d;
                        owners[idx] = sector as u8;
                    }
                }
            }
        }

        Self {
            step,
            columns: columns as u32,
            rows: rows as u32,
            owners,
        }
    }

    pub fn sector_at(&self, point: Point) -> Option<usize> {
        if !point.is_finite() || point.x < 0.0 || point.y < 0.0 {
            return None;
        }
        let column = (point.x / self.step) as usize;
        let row = (point.y / self.step) as usize;
        if column >= self.columns as usize || row >= self.rows as usize {
            return None;
        }
        let owner = self.owners[row * (self.columns as usize) + column];
        if owner == HOVER_OWNER_NONE {
            None
        } else {
            Some(owner as usize)
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum TerraEdgeSquare {
    Outside = 0,
    Open = 1,
    Black = 2,
    Grey = 3,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TerraEdge {
    pub origin: Point,
    pub columns: u32,
    pub rows: u32,
    pub squares: Vec<u8>,
    pub outward: Vec<i16>,
    pub open_bounds: Rect,
    pub reach: Vec<f32>,
    pub places: Vec<Point>,
    pub picture_rect: Rect,
}

impl TerraEdge {
    /// Builds the stepped map edge and reach field (`TerraEdge.init(map:)`).
    pub fn build(map: &TerraMap) -> Self {
        Self::build_internal(map).0
    }

    #[cfg(test)]
    pub(crate) fn build_with_distance(map: &TerraMap) -> (Self, Vec<f32>) {
        Self::build_internal(map)
    }

    fn build_internal(map: &TerraMap) -> (Self, Vec<f32>) {
        let q = EDGE_SQUARE;
        let size = map.world_size;
        let origin = Point {
            x: -(EDGE_GRID_PADDING as f64) * q,
            y: -(EDGE_GRID_PADDING as f64) * q,
        };
        let columns = (size.width / q).ceil() as usize + EDGE_GRID_PADDING * 2;
        let rows = (size.height / q).ceil() as usize + EDGE_GRID_PADDING * 2;
        let count = columns * rows;

        let mut nearest = vec![f64::INFINITY; count];
        fn visit_near(
            origin: Point,
            q: f64,
            columns: usize,
            rows: usize,
            centre: Point,
            radius: f64,
            mut body: impl FnMut(usize, f64, f64),
        ) {
            let column = ((centre.x - origin.x) / q).floor() as isize;
            let row = ((centre.y - origin.y) / q).floor() as isize;
            let reach = EDGE_SEARCH_SQUARES + (radius / q).ceil() as isize;
            let j0 = 0isize.max(row - reach);
            let j1 = (rows as isize - 1).min(row + reach);
            let i0 = 0isize.max(column - reach);
            let i1 = (columns as isize - 1).min(column + reach);
            if j0 > j1 || i0 > i1 {
                return;
            }
            for j in j0..=j1 {
                for i in i0..=i1 {
                    let k = (j as usize) * columns + (i as usize);
                    let dx = origin.x + (i as f64 + 0.5) * q - centre.x;
                    let dy = origin.y + (j as f64 + 0.5) * q - centre.y;
                    body(k, dx, dy);
                }
            }
        }

        for cell in &map.cells {
            visit_near(origin, q, columns, rows, cell.position, 0.0, |k, dx, dy| {
                let d2 = dx * dx + dy * dy;
                if d2 < nearest[k] {
                    nearest[k] = d2;
                }
            });
        }

        let mut distance: Vec<f32> = nearest
            .iter()
            .map(|&v| {
                if v.is_finite() {
                    v.sqrt() as f32
                } else {
                    1e9f32
                }
            })
            .collect();

        for sector in &map.sectors {
            if sector.kind != TerraSectorKind::Sea {
                continue;
            }
            let Some(oval) = sector.oval else {
                continue;
            };
            let radius = oval.radii.width + EDGE_SEA_REACH;
            visit_near(
                origin,
                q,
                columns,
                rows,
                oval.centre,
                radius,
                |k, dx, dy| {
                    let d = dx.hypot(dy) - radius;
                    if d < distance[k] as f64 {
                        distance[k] = d as f32;
                    }
                },
            );
        }

        let mut squares = vec![TerraEdgeSquare::Outside as u8; count];
        for j in 0..rows {
            for i in 0..columns {
                let x = origin.x + (i as f64) * q;
                let y = origin.y + (j as f64) * q;
                if x < 0.0 || y < 0.0 || x + q > size.width || y + q > size.height {
                    continue;
                }
                let reach = q
                    * (EDGE_REACH_BASE
                        + EDGE_REACH_NOISE
                            * briefing_noise_value(
                                (i as f64) / EDGE_NOISE_SCALE,
                                (j as f64) / EDGE_NOISE_SCALE,
                            ));
                if (distance[j * columns + i] as f64) < reach {
                    squares[j * columns + i] = TerraEdgeSquare::Open as u8;
                }
            }
        }

        fn for_each_neighbour(columns: usize, rows: usize, k: usize, mut body: impl FnMut(usize)) {
            let i = k % columns;
            let j = k / columns;
            if i > 0 {
                body(k - 1);
            }
            if i + 1 < columns {
                body(k + 1);
            }
            if j > 0 {
                body(k - columns);
            }
            if j + 1 < rows {
                body(k + columns);
            }
        }

        // Flood-fill outside from the outer border to eliminate interior holes.
        let mut seen = vec![false; count];
        let mut stack = Vec::with_capacity(columns * 2 + rows * 2);
        for i in 0..columns {
            stack.push(i);
            stack.push((rows - 1) * columns + i);
        }
        for j in 0..rows {
            stack.push(j * columns);
            stack.push(j * columns + columns - 1);
        }
        while let Some(k) = stack.pop() {
            if seen[k] || squares[k] != TerraEdgeSquare::Outside as u8 {
                continue;
            }
            seen[k] = true;
            for_each_neighbour(columns, rows, k, |n| stack.push(n));
        }
        for k in 0..count {
            if squares[k] == TerraEdgeSquare::Outside as u8 && !seen[k] {
                squares[k] = TerraEdgeSquare::Open as u8;
            }
        }

        let bfs_steps = |squares: &[u8], predicate: fn(u8) -> bool| -> Vec<i16> {
            let mut result = vec![i16::MAX; count];
            let mut queue = VecDeque::new();
            for (k, &sq) in squares.iter().enumerate() {
                if predicate(sq) {
                    result[k] = 0;
                    queue.push_back(k);
                }
            }
            while let Some(k) = queue.pop_front() {
                let next_dist = result[k].saturating_add(1);
                for_each_neighbour(columns, rows, k, |n| {
                    if result[n] > next_dist {
                        result[n] = next_dist;
                        queue.push_back(n);
                    }
                });
            }
            result
        };

        let depth = bfs_steps(&squares, |sq| sq == TerraEdgeSquare::Outside as u8);
        for k in 0..count {
            if squares[k] != TerraEdgeSquare::Open as u8 {
                continue;
            }
            let draw = briefing_noise_hash(k as i32, EDGE_STEP_SEED);
            match depth[k] {
                1 if draw < EDGE_FIRST_BLACK => squares[k] = TerraEdgeSquare::Black as u8,
                1 if draw < EDGE_FIRST_GREY => squares[k] = TerraEdgeSquare::Grey as u8,
                2 if draw < EDGE_SECOND_BLACK => squares[k] = TerraEdgeSquare::Black as u8,
                2 if draw < EDGE_SECOND_GREY => squares[k] = TerraEdgeSquare::Grey as u8,
                _ => {}
            }
        }

        let outward = bfs_steps(&squares, |sq| sq == TerraEdgeSquare::Open as u8);
        for k in 0..count {
            if squares[k] == TerraEdgeSquare::Outside as u8
                && outward[k] == 1
                && briefing_noise_hash(k as i32, EDGE_OUTSIDE_SEED) < EDGE_OUTSIDE_GREY
            {
                squares[k] = TerraEdgeSquare::Grey as u8;
            }
        }

        let mut open_box: Option<Rect> = None;
        for (k, &sq) in squares.iter().enumerate() {
            if sq != TerraEdgeSquare::Open as u8 {
                continue;
            }
            let cell_rect = square_rect(origin, columns, k);
            open_box = Some(match open_box {
                None => cell_rect,
                Some(existing) => existing.union_with(cell_rect),
            });
        }

        let aspect = pan_aspect();
        let mut shore = Vec::new();
        let mut coast = Vec::new();
        for k in 0..count {
            let i = k % columns;
            let j = k / columns;
            let is_open = squares[k] == TerraEdgeSquare::Open as u8;
            let mut touches = false;
            let nj0 = j.saturating_sub(1);
            let nj1 = (rows - 1).min(j + 1);
            let ni0 = i.saturating_sub(1);
            let ni1 = (columns - 1).min(i + 1);
            'touch: for nj in nj0..=nj1 {
                for ni in ni0..=ni1 {
                    if (squares[nj * columns + ni] == TerraEdgeSquare::Open as u8) != is_open {
                        touches = true;
                        break 'touch;
                    }
                }
            }
            if !touches {
                continue;
            }
            let rect = square_rect(origin, columns, k);
            if is_open {
                coast.push(rect);
            } else {
                shore.push(rect);
            }
        }

        let mut room = vec![0.0f32; count];
        for k in 0..count {
            let x = origin.x + ((k % columns) as f64 + 0.5) * q;
            let y = origin.y + ((k / columns) as f64 + 0.5) * q;
            let is_open = squares[k] == TerraEdgeSquare::Open as u8;
            let targets = if is_open { &shore } else { &coast };
            let mut best = f64::INFINITY;
            for rect in targets {
                let dx = (rect.min_x() - x).max(0.0).max(x - rect.max_x());
                let dy = (rect.min_y() - y).max(0.0).max(y - rect.max_y()) / aspect;
                let d2 = dx * dx + dy * dy;
                if d2 < best {
                    best = d2;
                }
            }
            room[k] = if best.is_finite() {
                let d = best.sqrt();
                if is_open {
                    d as f32
                } else {
                    (-d) as f32
                }
            } else {
                0.0
            };
        }

        let mut reach = vec![-f32::MAX; count];
        if let Some(b) = open_box {
            let middle_row = ((b.mid_y() - origin.y) / q).floor() as usize;
            let middle_col = ((b.mid_x() - origin.x) / q).floor() as usize;
            let middle = middle_row * columns + middle_col;
            reach[middle] = room[middle];
        }

        let mut gained = true;
        while gained {
            gained = false;
            for k in 0..count {
                let mut best = reach[k];
                if k % columns > 0 {
                    best = best.max(reach[k - 1].min(room[k]));
                }
                if k >= columns {
                    best = best.max(reach[k - columns].min(room[k]));
                }
                if best > reach[k] {
                    reach[k] = best;
                    gained = true;
                }
            }
            for k in (0..count).rev() {
                let mut best = reach[k];
                if k % columns + 1 < columns {
                    best = best.max(reach[k + 1].min(room[k]));
                }
                if k + columns < count {
                    best = best.max(reach[k + columns].min(room[k]));
                }
                if best > reach[k] {
                    reach[k] = best;
                    gained = true;
                }
            }
        }

        let open_bounds = open_box.unwrap_or(Rect {
            x: 0.0,
            y: 0.0,
            width: 0.0,
            height: 0.0,
        });
        let mut places = Vec::with_capacity(2 + map.sectors.len() * 2);
        if let Some(b) = open_box {
            places.push(b.centre());
            places.push(OVERVIEW);
        }
        for sector in &map.sectors {
            places.push(sector.bounds.centre());
            places.push(sector.centroid);
        }

        let picture_rect =
            open_bounds.inset_by(-EDGE_PICTURE_SQUARES * q, -EDGE_PICTURE_SQUARES * q);

        (
            Self {
                origin,
                columns: columns as u32,
                rows: rows as u32,
                squares,
                outward,
                open_bounds,
                reach,
                places,
                picture_rect,
            },
            distance,
        )
    }
}

#[derive(Debug, Clone)]
pub struct TerraSurfaceData {
    pub map: TerraMap,
    pub sectors: Vec<TerraSectorGeometry>,
    pub hover: TerraHoverGrid,
    pub fog: TerraFogNoise,
    pub emblems: TerraEmblems,
    pub edge: TerraEdge,
    pub codes: OperationCodeTable,
}

impl TerraSurfaceData {
    /// Decodes all four Terra resource buffers and builds the derived surface data
    /// (`TerraSurfaceData.load()` in `Sources/TerraGeometry.swift`).
    pub fn decode(
        terra_bytes: &[u8],
        fog_bytes: &[u8],
        emblems_bytes: &[u8],
        codes_bytes: &[u8],
    ) -> Result<Self, Status> {
        let map = TerraMap::decode(terra_bytes)?;
        let fog = TerraFogNoise::decode(fog_bytes, &map)?;
        let emblems = TerraEmblems::decode(emblems_bytes, &map)?;
        let codes = OperationCodeTable::decode(codes_bytes)?;
        let sectors = TerraSectorGeometry::build_all(&map);
        let hover = TerraHoverGrid::build(&map);
        let edge = TerraEdge::build(&map);
        Ok(Self {
            map,
            sectors,
            hover,
            fog,
            emblems,
            edge,
            codes,
        })
    }
}
