//! TerraEdge camera limits over the decoder's existing reach field.

use crate::terra_map::{Point, Rect};
use crate::terra_metrics::*;
use crate::terra_surface::TerraEdge;

pub(crate) fn square_rect(origin: Point, columns: usize, k: usize) -> Rect {
    Rect {
        x: origin.x + (k % columns) as f64 * EDGE_SQUARE,
        y: origin.y + (k / columns) as f64 * EDGE_SQUARE,
        width: EDGE_SQUARE,
        height: EDGE_SQUARE,
    }
}

impl TerraEdge {
    pub fn rect(&self, k: usize) -> Rect {
        square_rect(self.origin, self.columns as usize, k)
    }

    /// Bilinear reach between square centres and the local slope.
    pub fn reach_at(&self, point: Point) -> (f64, Point) {
        let axis = |offset: f64, count: u32| {
            let position = offset / EDGE_SQUARE - 0.5;
            // Saturating conversion covers enormous coordinates and negatives.
            let i = (position.floor() as usize).min(count as usize - 2);
            (i, (position - i as f64).clamp(0.0, 1.0))
        };
        let (i, fu) = axis(point.x - self.origin.x, self.columns);
        let (j, fv) = axis(point.y - self.origin.y, self.rows);
        let stride = self.columns as usize;
        let k = j * stride + i;
        let [a, b, c, d] = [k, k + 1, k + stride, k + stride + 1].map(|n| self.reach[n] as f64);
        let value = (a * (1.0 - fu) + b * fu) * (1.0 - fv) + (c * (1.0 - fu) + d * fu) * fv;
        let slope = Point::new(
            ((b - a) * (1.0 - fv) + (d - c) * fv) / EDGE_SQUARE,
            ((c - a) * (1.0 - fu) + (d - b) * fu) / EDGE_SQUARE,
        );
        (value, slope)
    }

    /// A target can land on the open map. A gesture must stay connected
    /// to its previous position, sliding along the cut when it meets it.
    pub(crate) fn roomy_centre(
        &self,
        target: Point,
        start: Option<Point>,
        wanted: f64,
        widened: f64,
        allowed: Rect,
    ) -> Point {
        // A very wide camera can have only a single line or point to move on.
        let inside = |p: Point| {
            Point::new(
                p.x.clamp(allowed.min_x(), allowed.max_x()),
                p.y.clamp(allowed.min_y(), allowed.max_y()),
            )
        };
        let needed = self.places.iter().fold(wanted, |room, &p| {
            room.min(self.reach_at(inside(p)).0 - PLACE_SLACK)
        });

        // Bounded Newton climb. Only keep steps that improve reach.
        let climb = |from: Point, mut budget: f64| {
            let mut point = inside(from);
            let (mut value, mut slope) = self.reach_at(point);
            'climb: for _ in 0..CLIMB_STEPS {
                let steep = slope.length();
                if value >= needed || budget <= 0.0 || steep <= FLAT_SLOPE {
                    break;
                }
                let mut step = ((needed + ROOM_OVERSHOOT - value) / (steep * steep))
                    .min((EDGE_SQUARE * CLIMB_REACH).min(budget) / steep);
                for _ in 0..CLIMB_HALVINGS {
                    let next = inside(point + slope * step);
                    let (new_value, new_slope) = self.reach_at(next);
                    if new_value > value {
                        budget -= (next - point).length();
                        point = next;
                        value = new_value;
                        slope = new_slope;
                        continue 'climb;
                    }
                    step /= 2.0;
                }
                break;
            }
            (point, value >= needed)
        };

        let destination = inside(target);
        let Some(start) = start else {
            if self.reach_at(target).0 > 0.0 && self.reach_at(destination).0 > 0.0 {
                return destination;
            }
            let (climbed, fits) = climb(target, f64::INFINITY);
            if fits {
                return climbed;
            }
            let mut best = allowed.centre();
            let mut distance = (best - target).length();
            for (k, &reach) in self.reach.iter().enumerate() {
                if f64::from(reach) >= needed {
                    let centre = self.rect(k).centre();
                    let d = (centre - target).length();
                    if allowed.contains_point(centre) && d < distance {
                        best = centre;
                        distance = d;
                    }
                }
            }
            return best;
        };

        let mut point = if widened > 0.0 {
            climb(start, widened).0
        } else {
            inside(start)
        };
        let enough = needed.min(self.reach_at(point).0);
        let mut delta = destination - point;
        for _ in 0..SLIDE_TURNS {
            let length = delta.length();
            if length <= SLIDE_MINIMUM {
                break;
            }
            let steps = ((length / (EDGE_SQUARE * SLIDE_STEP)).ceil() as usize).max(1);
            let fits = |t| self.reach_at(point + delta * t).0 >= enough;
            let fraction = |i: usize| i as f64 / steps as f64;
            let Some(blocked) = (1..=steps).find(|&i| !fits(fraction(i))) else {
                return point + delta;
            };
            let mut reached = fraction(blocked - 1);
            let mut high = fraction(blocked);
            for _ in 0..SLIDE_BISECTIONS {
                let middle = (reached + high) / 2.0;
                if fits(middle) {
                    reached = middle;
                } else {
                    high = middle;
                }
            }
            point = point + delta * reached;
            let mut left = delta * (1.0 - reached);
            let slope = self.reach_at(point).1;
            let steep = slope.length();
            if steep <= FLAT_SLOPE {
                break;
            }
            // Remove the component into the cut, then follow its tangent.
            let into = (left.x * slope.x + left.y * slope.y) / steep;
            if into < 0.0 {
                left = left - slope / steep * into;
            }
            delta = inside(point + left) - point;
        }
        point
    }
}
