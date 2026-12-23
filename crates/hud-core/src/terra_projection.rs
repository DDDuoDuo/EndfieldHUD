//! TerraProjection on the fixed disc. Ground and surface are in box px,
//! with y increasing downwards. No layer or OS objects are needed.

use crate::terra_camera::TerraCamera;
use crate::terra_map::{Point, Rect};
use crate::terra_metrics::*;
use std::sync::LazyLock;

// CATransform3D order, row vectors. Only the tilt rotates, about the x axis.
struct Transform([[f64; 4]; 4]);

impl Transform {
    const IDENTITY: Self = Self([
        [1.0, 0.0, 0.0, 0.0],
        [0.0, 1.0, 0.0, 0.0],
        [0.0, 0.0, 1.0, 0.0],
        [0.0, 0.0, 0.0, 1.0],
    ]);

    fn translation(p: Point) -> Self {
        let mut t = Self::IDENTITY;
        t.0[3] = [p.x, p.y, 0.0, 1.0];
        t
    }

    fn rotation_x(angle: f64) -> Self {
        let (s, c) = angle.sin_cos();
        let mut t = Self::IDENTITY;
        t.0[1] = [0.0, c, s, 0.0];
        t.0[2] = [0.0, -s, c, 0.0];
        t
    }

    fn concat(self, next: &Self) -> Self {
        let b = &next.0;
        Self(self.0.map(|a| {
            std::array::from_fn(|j| {
                a[0] * b[0][j] + a[1] * b[1][j] + a[2] * b[2][j] + a[3] * b[3][j]
            })
        }))
    }

    fn ground_to_surface(flat: bool) -> &'static Self {
        static FLAT: Transform = {
            let mut p = Transform::IDENTITY;
            p.0[2][3] = -1.0 / DISTANCE;
            p
        };
        static TILTED: LazyLock<Transform> = LazyLock::new(|| {
            Transform::translation(EYE - PIVOT)
                .concat(&Transform::rotation_x(TILT))
                .concat(&Transform::translation(PIVOT - EYE))
                .concat(&FLAT)
        });
        if flat {
            &FLAT
        } else {
            &TILTED
        }
    }

    // HUDMotionMath.projection on z = 0. Terra also rejects points behind the eye.
    fn project(&self, p: Point) -> Option<(Point, f64)> {
        let t = &self.0;
        let w = t[0][3] * p.x + t[1][3] * p.y + t[3][3];
        if !w.is_finite() || w <= MIN_DIVISOR {
            return None;
        }
        let component = |i: usize| (t[0][i] * p.x + t[1][i] * p.y + t[3][i]) / w;
        let point = Point::new(component(0), component(1));
        point.is_finite().then_some((point, 1.0 / w))
    }

    // HUDMotionMath.unproject solves for the original point on the tilted plane.
    fn unproject(&self, p: Point) -> Option<Point> {
        let t = &self.0;
        let a = t[0][0] - p.x * t[0][3];
        let b = t[1][0] - p.x * t[1][3];
        let c = t[0][1] - p.y * t[0][3];
        let d = t[1][1] - p.y * t[1][3];
        let x = p.x * t[3][3] - t[3][0];
        let y = p.y * t[3][3] - t[3][1];
        let det = a * d - b * c;
        if !det.is_finite() || det.abs() <= MIN_DETERMINANT {
            return None;
        }
        let point = Point::new((x * d - b * y) / det, (a * y - x * c) / det);
        point.is_finite().then_some(point)
    }
}

pub fn surface_from_ground(ground: Point, flat: bool) -> Option<(Point, f64)> {
    let (point, depth) = Transform::ground_to_surface(flat).project(ground - EYE)?;
    Some((EYE + point, depth))
}

pub fn ground_from_surface(surface: Point, flat: bool) -> Option<Point> {
    Transform::ground_to_surface(flat)
        .unproject(surface - EYE)
        .map(|p| p + EYE)
}

impl TerraCamera {
    pub fn scale(self) -> f64 {
        self.zoom * DEMO_SCALE
    }

    pub fn ground(self, world: Point) -> Point {
        CENTRE + (world - self.center) * self.scale()
    }

    pub fn world_from_ground(self, ground: Point) -> Point {
        self.center + (ground - CENTRE) / self.scale()
    }

    /// Uniform scale and translation of the world layer.
    pub fn world_transform(self) -> (f64, Point) {
        let k = self.scale();
        (k, CENTRE - self.center * k)
    }

    pub fn showing(scale: f64, translation: Point) -> Self {
        let k = scale.max(MIN_DIVISOR);
        Self {
            center: (CENTRE - translation) / k,
            zoom: k / DEMO_SCALE,
            is_flat: false,
        }
    }

    /// Returns the surface point and its perspective magnification.
    pub fn project(self, world: Point) -> Option<(Point, f64)> {
        surface_from_ground(self.ground(world), self.is_flat)
    }

    pub fn unproject(self, surface: Point) -> Option<Point> {
        if !self.zoom.is_finite() {
            return None;
        }
        let point = self.world_from_ground(ground_from_surface(surface, self.is_flat)?);
        point.is_finite().then_some(point)
    }

    pub fn keeping(world: Point, surface: Point, zoom: f64, is_flat: bool) -> Option<Self> {
        let ground = ground_from_surface(surface, is_flat)?;
        let center = world - (ground - CENTRE) / (zoom * DEMO_SCALE);
        (center.is_finite() && zoom.is_finite()).then_some(Self {
            center,
            zoom,
            is_flat,
        })
    }

    /// None corresponds to CGRect.null when all four corners miss.
    pub fn visible_world(self) -> Option<Rect> {
        [
            Point::new(0.0, 0.0),
            Point::new(SIDE, 0.0),
            Point::new(0.0, SIDE),
            Point::new(SIDE, SIDE),
        ]
        .into_iter()
        .filter_map(|p| self.unproject(p))
        .map(Rect::at)
        .reduce(Rect::union_with)
    }
}

pub fn widest_reach() -> f64 {
    let camera = TerraCamera {
        center: Point::new(0.0, 0.0),
        zoom: ZOOM_RANGE.0,
        is_flat: false,
    };
    camera.visible_world().map_or(0.0, |r| {
        (-r.min_x()).max(r.max_x()).max(-r.min_y()).max(r.max_y())
    })
}
