use super::{identifier, json, relative, zoom, Manifest, Rect, Status, Value, MAX_ZOOM};
use std::collections::{BTreeMap, HashMap};
use std::fmt::Write;

const DATA: &str = "https://data.opendfieldmap.org/";
const ATLOS: &str = "https://cdn.opendfieldmap.org/_dev/endfield/atlos/satellite/";
const WANTED_LIMIT: usize = 160; // OEMRules.Cache.wantedLimit

#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub enum Lighting {
    Theme,
    Day,
    Night,
}

#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub enum View {
    Floor,
    SdkSatellite,
    Day,
    Night,
}

#[derive(Debug)]
pub struct Tile {
    pub x: i32,
    pub y: i32,
    pub url: String,
    pub version: Option<String>,
}

#[derive(Debug)]
pub struct TilePlan {
    pub view: View,
    pub zoom: u8,
    pub span: f64,
    pub draw_scale: f64,
    pub tiles: Vec<Tile>,
}

#[derive(Debug)]
struct Run {
    first: i32,
    last: i32,
    offset: usize,
}

#[derive(Debug)]
pub(super) struct Row {
    runs: Vec<Run>,
    versions: Vec<String>,
}

#[derive(Debug)]
pub(super) struct Layer {
    pub id: String,
    max_zoom: u8,
    template: String,
    pub rows: BTreeMap<(u8, i32), Row>,
}

impl Layer {
    pub fn parse(floor: &Value, coverage: &Value, native: u8) -> Option<Self> {
        let id = floor["id"].as_str().filter(|s| identifier(s))?;
        let template = floor["tileTemplate"].as_str()?;
        if template.len() > 4096
            || !["{x}", "{y}", "{z}"]
                .iter()
                .all(|&key| template.contains(key))
            || !relative(
                &template
                    .replace("{x}", "0")
                    .replace("{y}", "0")
                    .replace("{z}", "0"),
            )
        {
            return None;
        }
        let max_zoom = if floor["maxNativeZoom"].is_null() {
            native
        } else {
            zoom(&floor["maxNativeZoom"])?
        };
        let rows = Self::rows(coverage, id, &floor["tileVersions"], false)?;
        Some(Self {
            id: id.into(),
            max_zoom,
            template: template.into(),
            rows,
        })
    }

    fn satellite(id: &str, table: &Value) -> Option<Self> {
        if !identifier(id) || id.bytes().any(|c| matches!(c, b'.' | b'-')) {
            return None;
        }
        let version = table["version"].as_str().filter(|s| identifier(s))?;
        let coverage = &table["coverage"];
        let max_zoom = u8::try_from(coverage.as_object()?.len().checked_sub(1)?).ok()?;
        if max_zoom > MAX_ZOOM {
            return None;
        }
        let rows = Self::rows(coverage, "M", &Value::Null, true)?;
        if (0..=max_zoom).any(|z| rows.range((z, i32::MIN)..=(z, i32::MAX)).next().is_none()) {
            return None;
        }
        // One shared set of sparse rows for both variants.
        let template = format!("{id}/{{light}}/{{z}}/{{x}}_{{y}}.webp?v={version}");
        Some(Self {
            id: id.into(),
            max_zoom,
            rows,
            template,
        })
    }

    fn rows(
        coverage: &Value,
        id: &str,
        versions: &Value,
        site: bool,
    ) -> Option<BTreeMap<(u8, i32), Row>> {
        let mut rows = BTreeMap::new();
        for (key, floors) in coverage.as_object()? {
            let z = key.parse::<u8>().ok()?;
            if z > MAX_ZOOM || (site && z.to_string() != *key) {
                return None;
            }
            let Some(by_y) = floors.as_object()?.get(id) else {
                continue;
            };
            for (row, values) in by_y.as_object()? {
                let y = row.parse::<i32>().ok()?;
                let columns = values.as_array()?;
                if columns.len() % 2 != 0
                    || site
                        && (columns.is_empty()
                            || i16::try_from(y).is_err()
                            || y.to_string() != *row)
                {
                    return None;
                }
                let mut runs = Vec::new();
                let mut offset = 0usize;
                for pair in columns.chunks_exact(2) {
                    let first = i32::try_from(pair[0].as_i64()?).ok()?;
                    let last = i32::try_from(pair[1].as_i64()?).ok()?;
                    if first > last
                        || site && (i16::try_from(first).is_err() || i16::try_from(last).is_err())
                    {
                        return None;
                    }
                    runs.push(Run {
                        first,
                        last,
                        offset,
                    });
                    offset = offset.checked_add(
                        usize::try_from(i64::from(last) - i64::from(first) + 1).ok()?,
                    )?;
                }
                if runs.is_empty() {
                    continue;
                }
                let codes = &versions[key.as_str()][row.as_str()];
                let versions = if codes.is_null() {
                    Vec::new()
                } else {
                    codes
                        .as_array()?
                        .iter()
                        .map(|s| s.as_str().filter(|s| s.len() <= 256).map(String::from))
                        .collect::<Option<Vec<_>>>()?
                };
                rows.insert((z, y), Row { runs, versions });
            }
        }
        Some(rows)
    }

    fn address(&self, view: View, z: u8, x: i32, y: i32, version: Option<&str>) -> String {
        let site = matches!(view, View::Day | View::Night);
        let mut url = String::from(if site { ATLOS } else { DATA });
        let mut path = self
            .template
            .trim_start_matches('/')
            .replace("{z}", &z.to_string())
            .replace("{x}", &x.to_string())
            .replace("{y}", &y.to_string());
        if site {
            path = path.replace(
                "{light}",
                if view == View::Night {
                    "night"
                } else {
                    "light"
                },
            );
        }
        url.push_str(&path);
        if let Some(code) = version {
            url.push_str(if url.contains('?') { "&v=" } else { "?v=" });
            for c in code.bytes() {
                if c.is_ascii_alphanumeric() {
                    url.push(c as char);
                } else {
                    let _ = write!(url, "%{c:02X}");
                }
            }
        }
        url
    }

    fn visible(&self, view: View, z: u8, rect: Rect, span: f64) -> Vec<Tile> {
        // Visit only published rows. Never expand an untrusted coverage run
        // into a full set of columns, even for a remote, oversized viewport.
        let x0 = (rect.x / span).floor();
        let x1 = (rect.max_x() / span).ceil() - 1.;
        let y0 = (rect.y / span).floor();
        let y1 = (rect.max_y() / span).ceil() - 1.;
        if x1 < x0 || y1 < y0 || y1 < i32::MIN as f64 || y0 > i32::MAX as f64 {
            return Vec::new();
        }
        let cx = (rect.x + rect.width * 0.5) / span - 0.5;
        let cy = (rect.y + rect.height * 0.5) / span - 0.5;
        let mut found = Vec::with_capacity(2 * WANTED_LIMIT);
        let compare = |a: &(f64, i32, i32, Option<&str>), b: &(f64, i32, i32, Option<&str>)| {
            a.0.total_cmp(&b.0)
        };
        for (&(_, y), row) in self.rows.range((z, y0 as i32)..=(z, y1 as i32)) {
            let dy = f64::from(y) - cy;
            for run in &row.runs {
                let lo = x0.max(f64::from(run.first));
                let hi = x1.min(f64::from(run.last));
                if lo > hi {
                    continue;
                }
                let centre = cx.clamp(lo, hi);
                let min = lo.max(centre.floor() - WANTED_LIMIT as f64) as i32;
                let max = hi.min(centre.ceil() + WANTED_LIMIT as f64) as i32;
                for x in min..=max {
                    let dx = f64::from(x) - cx;
                    let offset = run.offset + (i64::from(x) - i64::from(run.first)) as usize;
                    let version = row.versions.get(offset).map(String::as_str);
                    found.push((dx * dx + dy * dy, y, x, version));
                    if found.len() == 2 * WANTED_LIMIT {
                        found.sort_by(compare);
                        found.truncate(WANTED_LIMIT);
                    }
                }
            }
        }
        found.sort_by(compare); // stable y then coverage order for equal distances
        found
            .into_iter()
            .take(WANTED_LIMIT)
            .map(|(_, y, x, version)| Tile {
                x,
                y,
                url: self.address(view, z, x, y, version),
                version: version.map(String::from),
            })
            .collect()
    }
}

impl Manifest {
    /// Validated Atlos deployment, including the initial bundled set. A broken
    /// or incomplete update leaves all previously accepted regions untouched.
    pub fn replace_satellites(&mut self, bytes: &[u8]) -> Result<(), Status> {
        let tables = json(bytes)?;
        let mut next = HashMap::new();
        for (id, table) in tables.as_object().ok_or(Status::InvalidData)? {
            let layer = Layer::satellite(id, table).ok_or(Status::InvalidData)?;
            next.insert(id.clone(), layer);
        }
        if next.is_empty()
            || self
                .lighting
                .iter()
                .any(|(id, old)| next.get(id).is_none_or(|new| new.max_zoom < old.max_zoom))
        {
            return Err(Status::InvalidData);
        }
        self.lighting = next;
        Ok(())
    }

    pub fn has_satellite(&self, region: usize) -> bool {
        self.regions
            .get(region)
            .is_some_and(|r| r.satellite.is_some() || self.lighting.contains_key(&r.id))
    }

    pub fn tiles(
        &self,
        region: usize,
        floor: usize,
        lighting: Option<Lighting>,
        dark: bool,
        zoom: f64,
        rect: Rect,
    ) -> Result<TilePlan, Status> {
        let r = self.regions.get(region).ok_or(Status::InvalidArgument)?;
        let base = r.floors.get(floor).ok_or(Status::InvalidArgument)?;
        if !zoom.is_finite()
            || !rect.max_x().is_finite()
            || !rect.max_y().is_finite()
            || rect.width < 0.
            || rect.height < 0.
        {
            return Err(Status::InvalidArgument);
        }
        let (layer, view) = if let Some(light) = lighting.filter(|_| floor == r.main) {
            if let Some(pair) = self.lighting.get(&r.id) {
                let night = light == Lighting::Night || light == Lighting::Theme && dark;
                (pair, if night { View::Night } else { View::Day })
            } else if let Some(sdk) = &r.satellite {
                (sdk, View::SdkSatellite)
            } else {
                (base, View::Floor)
            }
        } else {
            (base, View::Floor)
        };
        let z = (zoom + 0.5).floor().clamp(0., f64::from(layer.max_zoom)) as u8;
        let span = r.tile_size * (2_f64).powi(i32::from(r.native_zoom) - i32::from(z));
        let draw_scale = (zoom - f64::from(z)).exp2();
        if !span.is_finite() || span <= 0. || !draw_scale.is_finite() || draw_scale <= 0. {
            return Err(Status::InvalidArgument);
        }
        Ok(TilePlan {
            view,
            zoom: z,
            span,
            draw_scale,
            tiles: layer.visible(view, z, rect, span),
        })
    }
}
