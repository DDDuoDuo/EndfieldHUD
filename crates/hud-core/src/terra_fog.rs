//! Terra fog noise decoder (`Resources/WorldMap/TerraFog.bin`, magic `EHUDTFG1`)
//! ported from `Sources/TerraFog.swift`.

use crate::binary::BinaryReader;
use crate::deflate::inflate_raw_exact;
use crate::terra_map::{Point, Rect, Size, TerraMap};
use crate::Status;

pub const MAGIC: &[u8; 8] = b"EHUDTFG1";
pub const MAXIMUM_BYTES: usize = 4 * 1024 * 1024;
const MAXIMUM_SIDE: usize = 4096;
pub const PLANE_COUNT: usize = 6;

#[derive(Debug, Clone, PartialEq)]
pub struct TerraFogNoise {
    pub fog_revision: u32,
    pub terra_revision: u32,
    pub width: u16,
    pub height: u16,
    pub origin: Point,
    pub step: f64,
    pub packed_len: u32,
    /// Six contiguous byte planes of `width * height` bytes each:
    /// 0: noise (`u8`), 1: light (`u8`), 2: delay (`u8`),
    /// 3: warp_x (`i8`), 4: warp_y (`i8`), 5: fine (`u8`).
    planes: Vec<u8>,
}

impl TerraFogNoise {
    pub fn pixel_count(&self) -> usize {
        (self.width as usize) * (self.height as usize)
    }

    pub fn byte_count(&self) -> usize {
        self.planes.len()
    }

    pub fn planes_raw(&self) -> &[u8] {
        &self.planes
    }

    pub fn into_planes_raw(self) -> Vec<u8> {
        self.planes
    }

    pub fn noise(&self) -> &[u8] {
        let n = self.pixel_count();
        &self.planes[0..n]
    }

    pub fn light(&self) -> &[u8] {
        let n = self.pixel_count();
        &self.planes[n..2 * n]
    }

    pub fn delay(&self) -> &[u8] {
        let n = self.pixel_count();
        &self.planes[2 * n..3 * n]
    }

    pub fn warp_x_bytes(&self) -> &[u8] {
        let n = self.pixel_count();
        &self.planes[3 * n..4 * n]
    }

    pub fn warp_y_bytes(&self) -> &[u8] {
        let n = self.pixel_count();
        &self.planes[4 * n..5 * n]
    }

    pub fn warp_x(&self) -> Vec<i8> {
        self.warp_x_bytes().iter().map(|&b| b as i8).collect()
    }

    pub fn warp_y(&self) -> Vec<i8> {
        self.warp_y_bytes().iter().map(|&b| b as i8).collect()
    }

    pub fn fine(&self) -> &[u8] {
        let n = self.pixel_count();
        &self.planes[5 * n..6 * n]
    }

    pub fn world_rect(&self) -> Rect {
        Rect {
            x: self.origin.x,
            y: self.origin.y,
            width: (self.width as f64) * self.step,
            height: (self.height as f64) * self.step,
        }
    }

    /// Decodes `TerraFog.bin` and validates it against `map` (`TerraFogNoise.init(data:map:)`).
    pub fn decode(data: &[u8], map: &TerraMap) -> Result<Self, Status> {
        Self::decode_with_header(data, map.data_revision, map.world_size)
    }

    /// Decodes `TerraFog.bin` and validates it against the map's revision and world size.
    pub fn decode_with_header(
        data: &[u8],
        expected_terra_revision: u32,
        world_size: Size,
    ) -> Result<Self, Status> {
        if data.len() < MAGIC.len() || data.len() > MAXIMUM_BYTES || &data[..MAGIC.len()] != MAGIC {
            return Err(Status::InvalidData);
        }
        if !world_size.width.is_finite()
            || !world_size.height.is_finite()
            || world_size.width <= 0.0
            || world_size.height <= 0.0
        {
            return Err(Status::InvalidArgument);
        }

        let mut reader = BinaryReader::new(data, MAGIC.len())?;
        let fog_revision = reader.u32_le()?;
        let terra_revision = reader.u32_le()?;
        let width_u16 = reader.u16_le()?;
        let height_u16 = reader.u16_le()?;
        let width = width_u16 as usize;
        let height = height_u16 as usize;
        let origin = Point {
            x: reader.f32_le()? as f64,
            y: reader.f32_le()? as f64,
        };
        let step = reader.f32_le()? as f64;
        let packed_len_u32 = reader.u32_le()?;
        let packed_len = packed_len_u32 as usize;

        if fog_revision == 0
            || terra_revision != expected_terra_revision
            || width == 0
            || width > MAXIMUM_SIDE
            || height == 0
            || height > MAXIMUM_SIDE
            || !origin.x.is_finite()
            || !origin.y.is_finite()
            || !step.is_finite()
            || step <= 0.0
            || packed_len == 0
            || packed_len != reader.remaining()
        {
            return Err(Status::InvalidData);
        }

        let covered = Rect {
            x: origin.x,
            y: origin.y,
            width: (width as f64) * step,
            height: (height as f64) * step,
        };
        let world = Rect {
            x: 0.0,
            y: 0.0,
            width: world_size.width,
            height: world_size.height,
        };
        if !covered.contains_rect(world) {
            return Err(Status::InvalidData);
        }

        let count = width.checked_mul(height).ok_or(Status::InvalidData)?;
        let expected_bytes = count.checked_mul(PLANE_COUNT).ok_or(Status::InvalidData)?;
        let packed = reader.slice(packed_len)?;
        let planes = inflate_raw_exact(packed, expected_bytes)?;

        Ok(Self {
            fog_revision,
            terra_revision,
            width: width_u16,
            height: height_u16,
            origin,
            step,
            packed_len: packed_len_u32,
            planes,
        })
    }
}
