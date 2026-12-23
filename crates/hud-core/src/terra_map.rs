//! Terra map decoder (`Resources/WorldMap/Terra.bin`, magic `EHUDTRA1`)
//! ported from `Sources/TerraMap.swift`.

use std::collections::{HashMap, HashSet};

use crate::binary::BinaryReader;
use crate::Status;

pub const MAGIC: &[u8; 8] = b"EHUDTRA1";
pub const MAXIMUM_BYTES: usize = 256 * 1024;
pub const GRID_BUCKET: f64 = 20.0;
pub const MAXIMUM_SECTORS: usize = 32;
pub const MAXIMUM_CELLS: usize = 8192;
pub const MAXIMUM_IDENTIFIER_LENGTH: usize = 16;
const MAXIMUM_CODE_LENGTH: usize = 8;
const MAXIMUM_PLACES: usize = 16;
const MAXIMUM_RULES: usize = 4096;
pub const NO_RULE: u16 = 0xFFFF;
const LAND_KIND: u8 = 252;
const ICE_KIND: u8 = 253;
const UNKNOWN_KIND: u8 = 254;
const FOEHN_KIND: u8 = 255;
pub const CELL_HIT_RADIUS: f64 = 1.05;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

impl Point {
    pub const fn new(x: f64, y: f64) -> Self {
        Self { x, y }
    }

    pub fn is_finite(self) -> bool {
        self.x.is_finite() && self.y.is_finite()
    }

    pub(crate) fn length(self) -> f64 {
        self.x.hypot(self.y)
    }
}

impl std::ops::Add for Point {
    type Output = Self;
    fn add(self, rhs: Self) -> Self {
        Self::new(self.x + rhs.x, self.y + rhs.y)
    }
}

impl std::ops::Sub for Point {
    type Output = Self;
    fn sub(self, rhs: Self) -> Self {
        Self::new(self.x - rhs.x, self.y - rhs.y)
    }
}

impl std::ops::Mul<f64> for Point {
    type Output = Self;
    fn mul(self, rhs: f64) -> Self {
        Self::new(self.x * rhs, self.y * rhs)
    }
}

impl std::ops::Div<f64> for Point {
    type Output = Self;
    fn div(self, rhs: f64) -> Self {
        Self::new(self.x / rhs, self.y / rhs)
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Rect {
    pub const fn min_x(self) -> f64 {
        self.x
    }

    pub const fn min_y(self) -> f64 {
        self.y
    }

    pub fn max_x(self) -> f64 {
        self.x + self.width
    }

    pub fn max_y(self) -> f64 {
        self.y + self.height
    }

    pub fn mid_x(self) -> f64 {
        self.x + self.width / 2.0
    }

    pub fn mid_y(self) -> f64 {
        self.y + self.height / 2.0
    }

    pub fn centre(self) -> Point {
        Point::new(self.mid_x(), self.mid_y())
    }

    pub(crate) fn at(point: Point) -> Self {
        Self {
            x: point.x,
            y: point.y,
            width: 0.0,
            height: 0.0,
        }
    }

    /// CoreGraphics excludes touching edges and corners. A zero-width
    /// interval strictly inside another still intersects it.
    pub fn intersects(self, other: Self) -> bool {
        self.min_x() < other.max_x()
            && self.max_x() > other.min_x()
            && self.min_y() < other.max_y()
            && self.max_y() > other.min_y()
    }

    pub fn is_empty(self) -> bool {
        self.width <= 0.0 || self.height <= 0.0
    }

    /// Matches CoreGraphics `CGRect.contains(CGPoint)` (half-open on max edges).
    pub fn contains_point(self, point: Point) -> bool {
        !self.is_empty()
            && point.x >= self.x
            && point.x < self.x + self.width
            && point.y >= self.y
            && point.y < self.y + self.height
    }

    /// Matches CoreGraphics `CGRect.contains(CGRect)`.
    pub fn contains_rect(self, other: Rect) -> bool {
        !self.is_empty()
            && other.min_x() >= self.min_x()
            && other.min_y() >= self.min_y()
            && other.max_x() <= self.max_x()
            && other.max_y() <= self.max_y()
    }

    pub fn union_with(self, other: Rect) -> Rect {
        let min_x = self.x.min(other.x);
        let min_y = self.y.min(other.y);
        let max_x = self.max_x().max(other.max_x());
        let max_y = self.max_y().max(other.max_y());
        Rect {
            x: min_x,
            y: min_y,
            width: max_x - min_x,
            height: max_y - min_y,
        }
    }

    pub fn inset_by(self, dx: f64, dy: f64) -> Rect {
        Rect {
            x: self.x + dx,
            y: self.y + dy,
            width: self.width - 2.0 * dx,
            height: self.height - 2.0 * dy,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u8)]
pub enum TerraSectorKind {
    Land = 0,
    Sea = 1,
}

impl TerraSectorKind {
    fn from_raw(value: u8) -> Option<Self> {
        match value {
            0 => Some(Self::Land),
            1 => Some(Self::Sea),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TerraColour {
    pub red: u8,
    pub green: u8,
    pub blue: u8,
}

impl TerraColour {
    pub const fn hex(self) -> u32 {
        ((self.red as u32) << 16) | ((self.green as u32) << 8) | (self.blue as u32)
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TerraOval {
    pub centre: Point,
    pub radii: Size,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TerraSector {
    pub id: String,
    pub code: String,
    pub kind: TerraSectorKind,
    pub colour: TerraColour,
    pub label: Point,
    pub cost: u8,
    pub neighbours: u32,
    pub home: Point,
    pub oval: Option<TerraOval>,
    pub cells: Vec<u32>,
    pub bounds: Rect,
    pub centroid: Point,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TerraCity {
    pub id: String,
    pub sector: u8,
    pub position: Point,
}

#[derive(Debug, Clone, PartialEq)]
pub struct TerraPlace {
    pub id: String,
    pub position: Point,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TerraCellKind {
    Sector(u8),
    Land,
    Ice,
    Unknown,
    Foehn,
}

impl TerraCellKind {
    pub const fn sector_index(self) -> Option<usize> {
        match self {
            Self::Sector(index) => Some(index as usize),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TerraCell {
    pub id: u32,
    pub position: Point,
    pub kind: TerraCellKind,
    pub region_rule: Option<u16>,
    pub local_rule: Option<u16>,
}

#[derive(Debug, Clone)]
struct Grid {
    bucket: f64,
    columns: usize,
    rows: usize,
    starts: Vec<i32>,
    members: Vec<i32>,
}

impl Grid {
    fn new(positions: &[Point], size: Size, bucket: f64) -> Self {
        let columns = (size.width / bucket).ceil() as usize + 1;
        let rows = (size.height / bucket).ceil() as usize + 1;
        let mut counts = vec![0i32; columns * rows + 1];
        let mut keys = Vec::with_capacity(positions.len());
        for p in positions {
            let column = ((p.x / bucket) as isize).clamp(0, columns as isize - 1) as usize;
            let row = ((p.y / bucket) as isize).clamp(0, rows as isize - 1) as usize;
            let key = row * columns + column;
            keys.push(key);
            counts[key + 1] += 1;
        }
        for i in 1..counts.len() {
            counts[i] += counts[i - 1];
        }
        let mut fill = counts.clone();
        let mut members = vec![0i32; positions.len()];
        for (index, key) in keys.into_iter().enumerate() {
            let slot = fill[key] as usize;
            members[slot] = index as i32;
            fill[key] += 1;
        }
        Self {
            bucket,
            columns,
            rows,
            starts: counts,
            members,
        }
    }

    fn for_each_near(&self, point: Point, radius: f64, mut body: impl FnMut(usize)) {
        if !point.is_finite() || !radius.is_finite() || radius <= 0.0 {
            return;
        }
        let reach = (radius / self.bucket).ceil() as isize;
        let column = (point.x / self.bucket).floor() as isize;
        let row = (point.y / self.bucket).floor() as isize;
        let x0 = 0isize.max(column.saturating_sub(reach));
        let x1 = (self.columns as isize - 1).min(column.saturating_add(reach));
        let y0 = 0isize.max(row.saturating_sub(reach));
        let y1 = (self.rows as isize - 1).min(row.saturating_add(reach));
        if x0 > x1 || y0 > y1 {
            return;
        }
        for y in y0..=y1 {
            for x in x0..=x1 {
                let key = (y as usize) * self.columns + (x as usize);
                let start = self.starts[key] as usize;
                let end = self.starts[key + 1] as usize;
                for &member in &self.members[start..end] {
                    body(member as usize);
                }
            }
        }
    }
}

#[derive(Debug, Clone)]
pub struct TerraMap {
    pub data_revision: u32,
    pub world_size: Size,
    pub cell_radius: f64,
    pub highest_issued_cell_id: u32,
    pub sectors: Vec<TerraSector>,
    pub cities: Vec<TerraCity>,
    pub geography: Vec<TerraPlace>,
    pub cells: Vec<TerraCell>,
    pub wild_rules: Vec<u32>,
    pub all_sectors_mask: u32,
    index_by_cell_id: HashMap<u32, usize>,
    index_by_sector_id: HashMap<String, usize>,
    grid: Grid,
}

impl TerraMap {
    pub fn is_identifier(text: &str) -> bool {
        let bytes = text.as_bytes();
        !bytes.is_empty()
            && bytes.len() <= MAXIMUM_IDENTIFIER_LENGTH
            && bytes.iter().copied().all(is_identifier_byte)
    }

    /// Convert a saved MapOperationPoint to its Terra world coordinates.
    pub fn world_point(&self, point: Point) -> Point {
        Point::new(
            point.x * self.world_size.width,
            point.y * self.world_size.height,
        )
    }

    /// Match MapOperationPoint.clamped, including the finite fallback for NaN.
    pub fn normalised(&self, point: Point) -> Point {
        Point::new(
            (point.x / self.world_size.width).max(0.0).min(1.0),
            (point.y / self.world_size.height).max(0.0).min(1.0),
        )
    }

    pub fn cell_width(&self) -> f64 {
        self.cell_radius * 3.0_f64.sqrt()
    }

    #[cfg(test)]
    pub(crate) fn grid_raw(&self) -> (f64, usize, usize, &[i32], &[i32]) {
        (
            self.grid.bucket,
            self.grid.columns,
            self.grid.rows,
            &self.grid.starts,
            &self.grid.members,
        )
    }

    /// Expected pixel dimensions of `TerraRelief` for `scale` (`TerraRelief.decode`).
    pub fn relief_dimensions(world_size: Size, scale: f64) -> Option<(u32, u32)> {
        if !world_size.width.is_finite()
            || !world_size.height.is_finite()
            || !scale.is_finite()
            || world_size.width <= 0.0
            || world_size.height <= 0.0
            || scale <= 0.0
        {
            return None;
        }
        let w = (world_size.width * scale).round();
        let h = (world_size.height * scale).round();
        if w <= 0.0 || h <= 0.0 || w > u32::MAX as f64 || h > u32::MAX as f64 {
            return None;
        }
        Some((w as u32, h as u32))
    }

    pub fn cell_index_by_id(&self, id: u32) -> Option<usize> {
        self.index_by_cell_id.get(&id).copied()
    }

    pub fn sector_index_by_id(&self, id: &str) -> Option<usize> {
        self.index_by_sector_id.get(id).copied()
    }

    pub fn is_cleared(&self, cell_index: usize, held: u32) -> bool {
        let cell = self.cells[cell_index];
        if let Some(sector) = cell.kind.sector_index() {
            return (held & (1u32 << (sector as u32))) != 0;
        }
        if let Some(rule) = cell.region_rule {
            let mask = self.wild_rules[rule as usize];
            if (mask & held) == mask {
                return true;
            }
        }
        if let Some(rule) = cell.local_rule {
            let mask = self.wild_rules[rule as usize];
            if (mask & held) == mask {
                return true;
            }
        }
        false
    }

    pub fn for_each_cell_near(&self, point: Point, radius: f64, mut body: impl FnMut(usize, f64)) {
        let limit_sq = radius * radius;
        self.grid.for_each_near(point, radius, |index| {
            let p = self.cells[index].position;
            let d = (p.x - point.x) * (p.x - point.x) + (p.y - point.y) * (p.y - point.y);
            if d < limit_sq {
                body(index, d);
            }
        });
    }

    pub fn cell_index_at(&self, point: Point, radius: Option<f64>) -> Option<usize> {
        let mut best: Option<usize> = None;
        let mut best_distance = f64::INFINITY;
        let search_radius = radius.unwrap_or(self.cell_radius * CELL_HIT_RADIUS);
        self.for_each_cell_near(point, search_radius, |index, d| {
            if d < best_distance {
                best_distance = d;
                best = Some(index);
            }
        });
        best
    }

    /// Decodes `Terra.bin` from raw bytes (exact port of `TerraMap.init(data:)`).
    pub fn decode(data: &[u8]) -> Result<Self, Status> {
        if data.len() < MAGIC.len() || data.len() > MAXIMUM_BYTES || &data[..MAGIC.len()] != MAGIC {
            return Err(Status::InvalidData);
        }
        let mut reader = BinaryReader::new(data, MAGIC.len())?;

        let data_revision = reader.u32_le()?;
        let width = reader.f32_le()? as f64;
        let height = reader.f32_le()? as f64;
        let radius = reader.f32_le()? as f64;
        let highest_issued_cell_id = reader.u32_le()?;

        if data_revision == 0
            || !width.is_finite()
            || !height.is_finite()
            || !(1.0..=8192.0).contains(&width)
            || !(1.0..=8192.0).contains(&height)
            || !radius.is_finite()
            || !(1.0..=64.0).contains(&radius)
        {
            return Err(Status::InvalidData);
        }

        let world_size = Size { width, height };
        let world = Rect {
            x: 0.0,
            y: 0.0,
            width,
            height,
        };

        let read_point = |reader: &mut BinaryReader<'_>| -> Result<Point, Status> {
            let point = Point {
                x: reader.f32_le()? as f64,
                y: reader.f32_le()? as f64,
            };
            if !point.is_finite() || !world.contains_point(point) {
                return Err(Status::InvalidData);
            }
            Ok(point)
        };

        let read_identifier = |reader: &mut BinaryReader<'_>,
                               maximum: usize,
                               allowed: fn(u8) -> bool|
         -> Result<String, Status> {
            let len = reader.byte()? as usize;
            let value = reader.string(len, maximum)?;
            if !value.bytes().all(allowed) {
                return Err(Status::InvalidData);
            }
            Ok(value)
        };

        struct SectorHeader {
            id: String,
            code: String,
            kind: TerraSectorKind,
            colour: TerraColour,
            label: Point,
            cost: u8,
            neighbours: u32,
            home: Point,
            oval: Option<TerraOval>,
        }

        let sector_count = reader.u32_le()? as usize;
        if sector_count == 0 || sector_count > MAXIMUM_SECTORS {
            return Err(Status::InvalidData);
        }
        let mut headers = Vec::with_capacity(sector_count);
        for _ in 0..sector_count {
            let id = read_identifier(&mut reader, MAXIMUM_IDENTIFIER_LENGTH, is_identifier_byte)?;
            let code = read_identifier(&mut reader, MAXIMUM_CODE_LENGTH, is_code_byte)?;
            let kind = TerraSectorKind::from_raw(reader.byte()?).ok_or(Status::InvalidData)?;
            let colour = TerraColour {
                red: reader.byte()?,
                green: reader.byte()?,
                blue: reader.byte()?,
            };
            let label = read_point(&mut reader)?;
            let cost = reader.byte()?;
            let neighbours = reader.u32_le()?;
            let home = read_point(&mut reader)?;
            let oval = if kind == TerraSectorKind::Sea {
                let centre = read_point(&mut reader)?;
                let radii = Size {
                    width: reader.f32_le()? as f64,
                    height: reader.f32_le()? as f64,
                };
                if !radii.width.is_finite()
                    || !radii.height.is_finite()
                    || radii.width <= 0.0
                    || radii.height <= 0.0
                {
                    return Err(Status::InvalidData);
                }
                Some(TerraOval { centre, radii })
            } else {
                None
            };
            if !(1..=15).contains(&cost) {
                return Err(Status::InvalidData);
            }
            headers.push(SectorHeader {
                id,
                code,
                kind,
                colour,
                label,
                cost,
                neighbours,
                home,
                oval,
            });
        }

        let all_sectors_mask = if sector_count == MAXIMUM_SECTORS {
            u32::MAX
        } else {
            (1u32 << (sector_count as u32)) - 1
        };

        let mut index_by_sector_id = HashMap::with_capacity(sector_count);
        for (index, header) in headers.iter().enumerate() {
            if index_by_sector_id
                .insert(header.id.clone(), index)
                .is_some()
                || (header.neighbours & !all_sectors_mask) != 0
                || (header.neighbours & (1u32 << (index as u32))) != 0
            {
                return Err(Status::InvalidData);
            }
            for (other, other_header) in headers.iter().enumerate() {
                if (header.neighbours & (1u32 << (other as u32))) != 0
                    && (other_header.neighbours & (1u32 << (index as u32))) == 0
                {
                    return Err(Status::InvalidData);
                }
            }
        }

        let city_count = reader.u32_le()? as usize;
        if city_count > MAXIMUM_PLACES {
            return Err(Status::InvalidData);
        }
        let mut cities = Vec::with_capacity(city_count);
        let mut city_ids = HashSet::with_capacity(city_count);
        for _ in 0..city_count {
            let id = read_identifier(&mut reader, MAXIMUM_IDENTIFIER_LENGTH, is_identifier_byte)?;
            let sector = reader.byte()?;
            if (sector as usize) >= sector_count || !city_ids.insert(id.clone()) {
                return Err(Status::InvalidData);
            }
            let position = read_point(&mut reader)?;
            cities.push(TerraCity {
                id,
                sector,
                position,
            });
        }

        let place_count = reader.u32_le()? as usize;
        if place_count > MAXIMUM_PLACES {
            return Err(Status::InvalidData);
        }
        let mut geography = Vec::with_capacity(place_count);
        let mut place_ids = HashSet::with_capacity(place_count);
        for _ in 0..place_count {
            let id = read_identifier(&mut reader, MAXIMUM_IDENTIFIER_LENGTH, is_identifier_byte)?;
            if !place_ids.insert(id.clone()) {
                return Err(Status::InvalidData);
            }
            let position = read_point(&mut reader)?;
            geography.push(TerraPlace { id, position });
        }

        let cell_count = reader.u32_le()? as usize;
        if cell_count == 0 || cell_count > MAXIMUM_CELLS {
            return Err(Status::InvalidData);
        }
        let mut cells = Vec::with_capacity(cell_count);
        let mut raw_rules = Vec::with_capacity(cell_count);
        let mut index_by_cell_id = HashMap::with_capacity(cell_count);
        let mut members: Vec<Vec<u32>> = vec![Vec::new(); sector_count];

        for index in 0..cell_count {
            let id = reader.u32_le()?;
            let x = (reader.u16_le()? as f64) / 65535.0 * width;
            let y = (reader.u16_le()? as f64) / 65535.0 * height;
            let raw_kind = reader.byte()?;
            let region = reader.u16_le()?;
            let local = reader.u16_le()?;

            let kind = match raw_kind {
                LAND_KIND => TerraCellKind::Land,
                ICE_KIND => TerraCellKind::Ice,
                UNKNOWN_KIND => TerraCellKind::Unknown,
                FOEHN_KIND => TerraCellKind::Foehn,
                value if (value as usize) < sector_count => {
                    members[value as usize].push(index as u32);
                    TerraCellKind::Sector(value)
                }
                _ => return Err(Status::InvalidData),
            };

            let wild = matches!(
                kind,
                TerraCellKind::Land | TerraCellKind::Ice | TerraCellKind::Foehn
            );
            if id == 0
                || id > highest_issued_cell_id
                || index_by_cell_id.insert(id, index).is_some()
                || (!wild && (region != NO_RULE || local != NO_RULE))
            {
                return Err(Status::InvalidData);
            }

            cells.push(TerraCell {
                id,
                position: Point { x, y },
                kind,
                region_rule: None,
                local_rule: None,
            });
            raw_rules.push((region, local));
        }

        let rule_count = reader.u32_le()? as usize;
        if rule_count > MAXIMUM_RULES {
            return Err(Status::InvalidData);
        }
        let mut wild_rules = Vec::with_capacity(rule_count);
        for _ in 0..rule_count {
            let mask = reader.u32_le()?;
            if mask == 0 || (mask & !all_sectors_mask) != 0 {
                return Err(Status::InvalidData);
            }
            wild_rules.push(mask);
        }

        if !reader.is_eof() {
            return Err(Status::InvalidData);
        }

        for (cell, (region, local)) in cells.iter_mut().zip(raw_rules) {
            cell.region_rule = decode_rule(region, rule_count)?;
            cell.local_rule = decode_rule(local, rule_count)?;
        }

        let mut sectors = Vec::with_capacity(sector_count);
        for (index, header) in headers.into_iter().enumerate() {
            let list = std::mem::take(&mut members[index]);
            if list.is_empty() {
                return Err(Status::InvalidData);
            }
            let mut box_rect: Option<Rect> = None;
            let mut sum_x = 0.0;
            let mut sum_y = 0.0;
            for &cell_idx in &list {
                let p = cells[cell_idx as usize].position;
                let cell_rect = Rect {
                    x: p.x - radius,
                    y: p.y - radius,
                    width: 2.0 * radius,
                    height: 2.0 * radius,
                };
                box_rect = Some(match box_rect {
                    None => cell_rect,
                    Some(existing) => existing.union_with(cell_rect),
                });
                sum_x += p.x;
                sum_y += p.y;
            }
            let count_f = list.len() as f64;
            sectors.push(TerraSector {
                id: header.id,
                code: header.code,
                kind: header.kind,
                colour: header.colour,
                label: header.label,
                cost: header.cost,
                neighbours: header.neighbours,
                home: header.home,
                oval: header.oval,
                cells: list,
                bounds: box_rect.unwrap(),
                centroid: Point {
                    x: sum_x / count_f,
                    y: sum_y / count_f,
                },
            });
        }

        let positions: Vec<Point> = cells.iter().map(|c| c.position).collect();
        let grid = Grid::new(&positions, world_size, GRID_BUCKET);

        Ok(Self {
            data_revision,
            world_size,
            cell_radius: radius,
            highest_issued_cell_id,
            sectors,
            cities,
            geography,
            cells,
            wild_rules,
            all_sectors_mask,
            index_by_cell_id,
            index_by_sector_id,
            grid,
        })
    }
}

fn decode_rule(value: u16, rule_count: usize) -> Result<Option<u16>, Status> {
    if value == NO_RULE {
        return Ok(None);
    }
    if (value as usize) >= rule_count {
        return Err(Status::InvalidData);
    }
    Ok(Some(value))
}

fn is_identifier_byte(byte: u8) -> bool {
    byte.is_ascii_lowercase() || is_digit_or_underscore(byte)
}

fn is_code_byte(byte: u8) -> bool {
    byte.is_ascii_uppercase() || is_digit_or_underscore(byte)
}

fn is_digit_or_underscore(byte: u8) -> bool {
    byte.is_ascii_digit() || byte == b'_'
}

#[cfg(test)]
pub(crate) static TEST_MAP: std::sync::LazyLock<TerraMap> = std::sync::LazyLock::new(|| {
    TerraMap::decode(include_bytes!("../../../Resources/WorldMap/Terra.bin"))
        .expect("bundled Terra.bin")
});
