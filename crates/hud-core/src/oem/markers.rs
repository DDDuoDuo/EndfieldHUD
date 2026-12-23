use super::{json, Point, Status, Value};
use std::collections::{HashMap, HashSet};

#[derive(Debug)]
pub struct MapPoint {
    pub id: String,
    pub kind: String,
    pub subregion: String,
    pub position: Point, // normalized (x,z)
    pub height: Option<f64>,
    pub tier: i32,
}

impl MapPoint {
    fn parse(row: &Value, area: &str) -> Option<Self> {
        let (id, x, z, height, tier, kind) = if let Some(tuple) = row.as_array() {
            let [id, z, x, y, tier, kind, ..] = tuple.as_slice() else {
                return None;
            };
            (
                id,
                x.as_f64()?,
                z.as_f64()?,
                y.as_f64(),
                tier.as_f64()?,
                kind,
            )
        } else {
            let pos = &row["pos"];
            let read = |key: &str, i: usize| row[key].as_f64().or_else(|| pos[i].as_f64());
            (
                &row["id"],
                read("x", 1)?,
                read("z", 0)?,
                read("y", 2),
                row["tier"].as_f64().unwrap_or(0.),
                &row["type"],
            )
        };
        let id = if let Some(text) = id.as_str() {
            text.into()
        } else {
            id.as_u64()?.to_string()
        };
        let kind = kind.as_str()?;
        if !(1..=32).contains(&id.chars().count())
            || !(1..=64).contains(&kind.chars().count())
            || tier.fract() != 0.
            || tier.abs() > 64.
        {
            return None;
        }
        Some(Self {
            id,
            kind: kind.into(),
            subregion: row["subregId"].as_str().unwrap_or(area).into(),
            position: Point::new(x, z),
            height,
            tier: tier as i32,
        })
    }

    pub fn floor(&self) -> String {
        match self.tier {
            0 => "M".into(),
            n if n < 0 => format!("B{}", n.unsigned_abs()),
            n => format!("L{n}"),
        }
    }
}

/// One batch per region in manifest order. Skip unusable rows, retain the
/// first physical spot of a type (the ID and file are not part of that key).
pub fn decode_points(files: &[(&str, &[u8])]) -> Result<Vec<MapPoint>, Status> {
    let mut points = Vec::new();
    let mut seen = HashSet::new();
    for &(area, bytes) in files {
        let data = json(bytes)?;
        for row in data.as_array().ok_or(Status::InvalidData)? {
            let Some(p) = MapPoint::parse(row, area) else {
                continue;
            };
            let key = (
                p.kind.clone(),
                p.position.x.to_bits(),
                p.position.y.to_bits(),
                p.height.map(f64::to_bits),
                p.tier,
            );
            if seen.insert(key) {
                points.push(p);
            }
        }
    }
    Ok(points)
}

/// The caller assigns a stable number per known type. An unknown type has
/// no drawable icon, even when the point is a route end.
#[derive(Debug, Clone, Copy)]
pub struct Marker {
    pub position: Point,
    pub kind: Option<u32>,
    pub bare: bool,
    pub shown: bool,
    pub collected: bool,
    pub extra: bool,
}

#[derive(Debug, PartialEq)]
pub struct Cluster {
    pub position: Point,
    pub members: Vec<usize>,
}

/// OEMSurface.Filter and OEMGrouping. Off-floor points still participate.
/// Goal/card/ring extraction happens later in the renderer, after grouping.
pub fn clusters(
    markers: &[Marker],
    zoom: f64,
    min_zoom: f64,
    stacks: bool,
    hide_collected: bool,
) -> Result<Vec<Cluster>, Status> {
    // Marker width is measured at the lowest zoom of this integer level.
    let scale = min_zoom.max((zoom + 0.5).floor() - 0.5).exp2();
    if !zoom.is_finite() || !min_zoom.is_finite() || !scale.is_finite() || scale <= 0. {
        return Err(Status::InvalidArgument);
    }
    let mut by_type: Vec<Vec<usize>> = Vec::new();
    let mut order = HashMap::new();
    for (i, marker) in markers.iter().enumerate() {
        let Some(key) = marker.kind else {
            continue;
        };
        if !marker.extra && (!marker.shown || hide_collected && marker.collected) {
            continue;
        }
        if !marker.position.is_finite() {
            return Err(Status::InvalidArgument);
        }
        let slot = order.entry(key).or_insert_with(|| {
            by_type.push(Vec::new());
            by_type.len() - 1
        });
        by_type[*slot].push(i);
    }
    let mut out: Vec<Cluster> = Vec::new();
    for indices in by_type {
        if stacks {
            // OEMRules.Marker.bareHitSize and framedWidth
            let width = if markers[indices[0]].bare { 50. } else { 36. };
            gather(&indices, markers, width / scale, &mut out)?;
        } else {
            // Exact overlaps stay accessible even when stacking is off.
            let mut spots = HashMap::new();
            for i in indices {
                let p = markers[i].position;
                let slot = spots
                    .entry((p.x.to_bits(), p.y.to_bits()))
                    .or_insert_with(|| {
                        out.push(Cluster {
                            position: p,
                            members: Vec::new(),
                        });
                        out.len() - 1
                    });
                out[*slot].members.push(i);
            }
        }
    }
    Ok(out)
}

type Cell = (i64, i64);
struct Bucket {
    sum: Point,
    mean: Point,
    home: Cell,
    members: Vec<usize>,
}

impl Bucket {
    fn gap(&self, p: Point) -> f64 {
        (self.mean.x - p.x).abs().max((self.mean.y - p.y).abs())
    }

    fn recenter(
        &mut self,
        id: usize,
        reach: f64,
        grid: &mut HashMap<Cell, Vec<usize>>,
    ) -> Result<(), Status> {
        self.mean = self.sum / self.members.len() as f64;
        let next = cell(self.mean, reach)?;
        if next != self.home {
            if let Some(old) = grid.get_mut(&self.home) {
                old.retain(|&i| i != id);
            }
            self.home = next;
            grid.entry(next).or_default().push(id);
        }
        Ok(())
    }
}

// Grid uses (x,-z), including the search order used to break ties.
fn cell(p: Point, reach: f64) -> Result<Cell, Status> {
    let x = (p.x / reach).floor();
    let y = (-p.y / reach).floor();
    if !p.is_finite()
        || !reach.is_finite()
        || reach <= 0.
        || x.abs() >= i64::MAX as f64
        || y.abs() >= i64::MAX as f64
    {
        return Err(Status::InvalidArgument);
    }
    Ok((x as i64, y as i64))
}

fn neighbours((x, y): Cell) -> impl Iterator<Item = Cell> {
    (x - 1..=x + 1).flat_map(move |a| (y - 1..=y + 1).map(move |b| (a, b)))
}

fn gather(
    indices: &[usize],
    points: &[Marker],
    reach: f64,
    out: &mut Vec<Cluster>,
) -> Result<(), Status> {
    let mut grid: HashMap<Cell, Vec<usize>> = HashMap::new();
    let mut buckets: Vec<Bucket> = Vec::new();
    for &i in indices {
        let p = points[i].position;
        let home = cell(p, reach)?;
        let mut distance = reach;
        let mut nearest = None;
        for key in neighbours(home) {
            for &id in grid.get(&key).into_iter().flatten() {
                let gap = buckets[id].gap(p);
                if gap < distance {
                    distance = gap;
                    nearest = Some(id);
                }
            }
        }
        if let Some(id) = nearest {
            let b = &mut buckets[id];
            b.members.push(i);
            b.sum = b.sum + p;
            b.recenter(id, reach, &mut grid)?;
        } else {
            grid.entry(home).or_default().push(buckets.len());
            buckets.push(Bucket {
                sum: p,
                mean: p,
                home,
                members: vec![i],
            });
        }
    }
    // Moving means may bring two buckets within reach. Only recenter after
    // visiting all nine cells for this bucket, as in OEMGrouping.gather.
    for _ in 0..4 {
        let mut merged = false;
        for i in 0..buckets.len() {
            if buckets[i].members.is_empty() {
                continue;
            }
            for key in neighbours(buckets[i].home) {
                let Some(ids) = grid.get_mut(&key) else {
                    continue;
                };
                ids.retain(|&other| {
                    if other == i || buckets[i].gap(buckets[other].mean) >= reach {
                        return true;
                    }
                    let members = std::mem::take(&mut buckets[other].members);
                    buckets[i].members.extend(members);
                    buckets[i].sum = buckets[i].sum + buckets[other].sum;
                    merged = true;
                    false
                });
            }
            buckets[i].recenter(i, reach, &mut grid)?;
        }
        if !merged {
            break;
        }
    }
    for mut b in buckets {
        if b.members.is_empty() {
            continue;
        }
        b.members.sort_unstable(); // original input order after merges
        out.push(Cluster {
            position: b.mean,
            members: b.members,
        });
    }
    Ok(())
}
