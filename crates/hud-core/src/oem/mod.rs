//! Open Endfield Map data. The host supplies verified bytes and owns network,
//! caching and rendering. This module never follows a URL or executes script.
mod markers;
mod tiles;

pub use crate::terra_map::{Point, Rect};
use crate::Status;
pub use markers::{clusters, decode_points, Cluster, MapPoint, Marker};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use tiles::Layer;
pub use tiles::{Lighting, Tile, TilePlan, View};

// OEMRules.Network.jsonMaximumBytes and OEMRegion.zoomLimit
pub const MAX_JSON: usize = 16 * 1024 * 1024;
const MAX_ZOOM: u8 = 10;

fn json(bytes: &[u8]) -> Result<Value, Status> {
    if bytes.len() > MAX_JSON {
        return Err(Status::InvalidData);
    }
    serde_json::from_slice(bytes).map_err(|_| Status::InvalidData)
}

fn identifier(s: &str) -> bool {
    (1..=64).contains(&s.len())
        && !matches!(s, "." | "..")
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"_-.".contains(&c))
}

// OEMPath.url. Check decoded separators too. Only return the original
// relative path, never take a scheme or host from a manifest.
fn relative(path: &str) -> bool {
    if path.is_empty()
        || path.starts_with("//")
        || path.bytes().any(|b| b <= 32 || b == 127 || b == b'\\')
    {
        return false;
    }
    if let Some((scheme, _)) = path.split_once(':') {
        if scheme.starts_with(|c: char| c.is_ascii_alphabetic())
            && scheme
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"+.-".contains(&c))
        {
            return false;
        }
    }
    let mut decoded = Vec::with_capacity(path.len());
    let mut bytes = path.bytes();
    while let Some(mut c) = bytes.next() {
        if c == b'%' {
            let mut digit = || (bytes.next()? as char).to_digit(16);
            let (Some(a), Some(b)) = (digit(), digit()) else {
                return false;
            };
            c = (a * 16 + b) as u8;
        }
        if c == b'\\' || c == 0 {
            return false;
        }
        decoded.push(c);
    }
    std::str::from_utf8(&decoded)
        .is_ok_and(|text| !text.split(['/', '?', '#']).any(|part| part == ".."))
}

#[derive(Debug)]
pub struct Asset {
    pub path: String,
    pub sha256: String,
    pub bytes: usize,
}

impl Asset {
    fn parse(value: &Value) -> Option<Self> {
        let path = value["path"].as_str()?;
        let hash = value["sha256"].as_str()?;
        let bytes = usize::try_from(value["bytes"].as_u64()?).ok()?;
        if !relative(path)
            || !(1..=MAX_JSON).contains(&bytes)
            || hash.len() != 64
            || !hash
                .bytes()
                .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
        {
            return None;
        }
        Some(Self {
            path: path.into(),
            sha256: hash.into(),
            bytes,
        })
    }
}

#[derive(Debug)]
pub enum Source {
    Pointer(Asset),
    Manifest(Manifest),
}

impl Source {
    /// channels/stable.json can contain either a pointer or the manifest.
    pub fn decode(bytes: &[u8]) -> Result<Self, Status> {
        let root = json(bytes)?;
        if !root["manifest"].is_null() {
            return Asset::parse(&root["manifest"])
                .map(Self::Pointer)
                .ok_or(Status::InvalidData);
        }
        if root["schemaVersion"].as_i64().ok_or(Status::InvalidData)? != 1 {
            return Err(Status::Unsupported);
        }
        let release = root["releaseId"]
            .as_str()
            .filter(|s| identifier(s))
            .ok_or(Status::InvalidData)?;
        let types = Asset::parse(&root["types"]).ok_or(Status::InvalidData)?;
        let mut seen = HashSet::new();
        let regions: Vec<_> = root["regions"]
            .as_array()
            .ok_or(Status::InvalidData)?
            .iter()
            .filter_map(Region::parse)
            .filter(|r| seen.insert(r.id.clone()))
            .collect();
        if regions.is_empty() {
            return Err(Status::InvalidData);
        }
        let default_region = regions
            .iter()
            .position(|r| root["defaultRegionId"] == r.id)
            .unwrap_or(0);
        Ok(Self::Manifest(Manifest {
            release: release.into(),
            types,
            regions,
            default_region,
            lighting: HashMap::new(),
        }))
    }
}

#[derive(Debug)]
pub struct Manifest {
    pub release: String,
    pub types: Asset,
    pub regions: Vec<Region>,
    pub default_region: usize,
    lighting: HashMap<String, Layer>,
}

#[derive(Debug, Clone, Copy)]
struct Transform {
    scale: Point,
    offset: Point,
    rotate: bool,
}

impl Transform {
    fn parse(v: &Value) -> Option<Self> {
        if v.is_null() {
            return Some(Self {
                scale: Point::new(1., 1.),
                offset: Point::new(0., 0.),
                rotate: false,
            });
        }
        let scale = Point::new(v["scaleX"].as_f64()?, v["scaleZ"].as_f64()?);
        if scale.x == 0. || scale.y == 0. {
            return None;
        }
        let offset = Point::new(v["offsetX"].as_f64()?, v["offsetZ"].as_f64()?);
        let rotate = !v["rotateClockwise90"].is_null() && v["rotateClockwise90"].as_bool()?;
        Some(Self {
            scale,
            offset,
            rotate,
        })
    }

    fn map(self, p: Point, live: bool) -> Point {
        // OEMGameTransform.game(reading:) counter-rotates a live Dijiang
        // reading before applying the ship transform. Asset points still turn.
        let p = if self.rotate && !live {
            Point::new(p.y, -p.x)
        } else {
            p
        };
        Point::new(
            p.x * self.scale.x + self.offset.x,
            p.y * self.scale.y + self.offset.y,
        )
    }

    fn game(self, p: Point) -> Point {
        let x = (p.x - self.offset.x) / self.scale.x;
        let z = (p.y - self.offset.y) / self.scale.y;
        if self.rotate {
            Point::new(-z, x)
        } else {
            Point::new(x, z)
        }
    }
}

#[derive(Debug)]
pub struct Region {
    pub id: String,
    pub bounds: Rect,
    pub min_zoom: f64,
    pub max_zoom: f64,
    pub native_zoom: u8,
    pub main: usize,
    pub points: Vec<Asset>,
    tile_size: f64,
    transform: Transform,
    subregions: HashMap<String, Transform>,
    floors: Vec<Layer>,
    satellite: Option<Layer>,
}

fn zoom(value: &Value) -> Option<u8> {
    u8::try_from(value.as_u64()?)
        .ok()
        .filter(|&level| level <= MAX_ZOOM)
}

// OEMLevelTable.scenes is shared by live readings and map asset placement.
fn scene(id: &str) -> Option<&'static str> {
    [
        ("map02_lv010", "WL_10"),
        ("map02_lv011", "WL_11"),
        ("indie_dg005", "WL_2"),
        ("indie_dg007", "WL_4"),
        ("indie_dg016", "WL_16"),
    ]
    .into_iter()
    .find_map(|(level, area)| id.eq_ignore_ascii_case(level).then_some(area))
}

impl Region {
    /// Wuling's open city and its interior belong to the same area, but only
    /// the interior uses the area's transform. Older callers supply no level.
    pub fn projection_area<'a>(&self, level: &str, area: &'a str) -> &'a str {
        let level = level.trim();
        if self.id == "Wuling" && !level.is_empty() {
            scene(level).unwrap_or_default()
        } else {
            area
        }
    }

    fn parse(v: &Value) -> Option<Self> {
        let id = v["id"].as_str().filter(|s| identifier(s))?.to_owned();
        let [w, h] = v["dimensions"].as_array()?.as_slice() else {
            return None;
        };
        let width = w.as_f64()?;
        let height = h.as_f64()?;
        let x = v["boundsOffset"]["x"].as_f64()?;
        let y = -(v["boundsOffset"]["z"].as_f64()? + height);
        let bounds = Rect {
            x,
            y,
            width,
            height,
        };
        let tile_size = v["tileSize"].as_f64()?;
        let native_zoom = zoom(&v["maxNativeZoom"])?;
        let min_zoom = v["minZoom"].as_f64()?;
        let max_zoom = v["maxZoom"].as_f64()?;
        if !y.is_finite() || width <= 0. || height <= 0. || tile_size <= 0. || min_zoom > max_zoom {
            return None;
        }
        let transform = Transform::parse(&v["gameTransform"])?;
        let mut subregions = HashMap::new();
        for area in v["subregions"].as_array().into_iter().flatten() {
            if let Some(name) = area["id"].as_str() {
                let t = if area["gameTransform"].is_null() {
                    Some(transform)
                } else {
                    Transform::parse(&area["gameTransform"])
                };
                if let Some(t) = t {
                    subregions.entry(name.to_owned()).or_insert(t);
                }
            }
        }
        let points = v["points"]
            .as_array()?
            .iter()
            .map(Asset::parse)
            .collect::<Option<_>>()?;
        let layers = v["floors"].as_array()?;
        let mut names = HashSet::new();
        if layers.is_empty() || layers.iter().any(|f| !names.insert(f["id"].as_str())) {
            return None;
        }
        let floors = layers
            .iter()
            .map(|f| Layer::parse(f, &v["coverage"], native_zoom))
            .collect::<Option<Vec<_>>>()?;
        let main = floors.iter().position(|layer| layer.id == "M").unwrap_or(0);
        // A damaged SDK satellite must never invalidate a good floor.
        let satellite = Layer::parse(&v["satellite"], &v["satellite"]["coverage"], native_zoom)
            .filter(|layer| layer.id == floors[main].id && !layer.rows.is_empty());
        Some(Self {
            id,
            bounds,
            min_zoom,
            max_zoom,
            native_zoom,
            tile_size,
            main,
            floors,
            satellite,
            transform,
            subregions,
            points,
        })
    }

    pub fn floors(&self) -> impl Iterator<Item = &str> {
        self.floors.iter().map(|f| f.id.as_str())
    }

    fn transform(&self, area: &str) -> Transform {
        self.subregions.get(area).copied().unwrap_or(self.transform)
    }

    pub fn plane(&self, map: Point) -> Point {
        Point::new(map.x, -map.y) * (1u32 << self.native_zoom) as f64
    }

    pub fn map(&self, plane: Point) -> Point {
        Point::new(plane.x, -plane.y) / (1u32 << self.native_zoom) as f64
    }

    pub fn from_game(&self, area: &str, game: Point, live: bool) -> Point {
        self.transform(area).map(game, live)
    }

    pub fn to_game(&self, area: &str, map: Point) -> Point {
        self.transform(area).game(map)
    }
}

impl Manifest {
    /// OEMLevelTable: map identifies the region first, level selects the scene.
    /// An unknown map and level pair produces no player marker.
    pub fn locate(&self, map: &str, level: &str, game: Point) -> Option<(usize, Point)> {
        self.locate_player(map, level, game)
            .map(|(index, point, _)| (index, point))
    }

    /// Map coordinates and world metres for the same resolved scene. A live
    /// reading on the ship is already aligned with its chart, unlike a mesh.
    pub fn locate_player(
        &self,
        map: &str,
        level: &str,
        game: Point,
    ) -> Option<(usize, Point, Point)> {
        let map = map.trim().to_ascii_lowercase();
        let level = level.trim().to_ascii_lowercase();
        fn region(id: &str) -> Option<&'static str> {
            [
                ("map01", "Valley_4"),
                ("map02", "Wuling"),
                ("base01", "Dijiang"),
                ("dung01", "Weekraid_1"),
            ]
            .into_iter()
            .find(|(prefix, _)| id.starts_with(prefix))
            .map(|(_, name)| name)
            .or_else(|| scene(id).map(|_| "Wuling"))
        }
        let name = region(&map).or_else(|| region(&level))?;
        let index = self.regions.iter().position(|r| r.id == name)?;
        let area = if name == "Wuling" {
            scene(&level).or_else(|| scene(&map))
        } else {
            None
        };
        let transform = self.regions[index].transform(area.unwrap_or_default());
        let p = transform.map(game, true);
        let world = if transform.rotate {
            Point::new(-game.y, game.x)
        } else {
            game
        };
        p.is_finite().then_some((index, p, world))
    }
}
