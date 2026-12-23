//! MapOperationMetric values used by both the edge builder and camera.

use crate::terra_map::{Point, Rect};
use std::f64::consts::PI;

pub const SIDE: f64 = 2.0 * 430.0; // HUDCentreBackdrop.frame.width
pub const DEMO_DISC: f64 = 850.0; // demoDisc
pub const DEMO_SCALE: f64 = SIDE / DEMO_DISC; // demoScale
pub const TILT: f64 = 26.0 * PI / 180.0; // Camera.tiltDegrees
pub const DISTANCE: f64 = SIDE * (1300.0 / DEMO_DISC); // Camera.perspectiveShare
pub const EYE: Point = Point::new(SIDE / 2.0, SIDE * 0.36); // Camera.perspectiveOriginShare
pub const PIVOT: Point = Point::new(SIDE / 2.0, SIDE * 0.55); // Camera.tiltOriginShare
pub const CENTRE: Point = Point::new(SIDE / 2.0, SIDE / 2.0); // TerraProjection.groundCentre
pub const ZOOM_RANGE: (f64, f64) = (0.45, 3.8); // Camera.zoomRange
pub const OVERVIEW: Point = Point::new(600.0, 800.0); // Camera.overview
pub const OVERVIEW_ZOOM: f64 = 0.62; // Camera.overviewZoom
pub const PAN_FIT: Point = Point::new(0.8, 0.72); // Camera.panFit
pub const MINIMUM_TILT_COSINE: f64 = 0.6; // Camera.minimumTiltCosine
pub const SECTOR_FIT: Point = Point::new(380.0, 300.0); // Camera.sectorFit
pub const SECTOR_ZOOM: (f64, f64) = (0.7, 1.5); // Camera.sectorZoom
pub const LABEL_SCALE: (f64, f64) = (0.3, 3.4); // Label.scaleRange
pub const MIN_DIVISOR: f64 = 0.0001; // HUDMotionMath.projection
pub const MIN_DETERMINANT: f64 = 0.00001; // HUDMotionMath.unproject.minimumDeterminant

// MapOperationMetric.Edge
pub const EDGE_SQUARE: f64 = 34.0; // square
pub const EDGE_GRID_PADDING: usize = 9; // gridPadding
pub const EDGE_REACH_BASE: f64 = 1.1; // reachBase
pub const EDGE_REACH_NOISE: f64 = 1.5; // reachNoise
pub const EDGE_NOISE_SCALE: f64 = 3.2; // noiseScale
pub const EDGE_SEA_REACH: f64 = 135.0; // seaReach
pub const EDGE_SEARCH_SQUARES: isize = 4; // searchSquares
pub const EDGE_FIRST_BLACK: f64 = 0.34; // firstBlack
pub const EDGE_FIRST_GREY: f64 = 0.44; // firstGrey
pub const EDGE_SECOND_BLACK: f64 = 0.07; // secondBlack
pub const EDGE_SECOND_GREY: f64 = 0.11; // secondGrey
pub const EDGE_OUTSIDE_GREY: f64 = 0.2; // outsideGrey
pub const EDGE_STEP_SEED: i32 = 911; // stepSeed
pub const EDGE_OUTSIDE_SEED: i32 = 377; // outsideSeed
pub const EDGE_PICTURE_SQUARES: f64 = 7.0; // pictureSquares
pub const PLACE_SLACK: f64 = EDGE_SQUARE; // placeSlack
pub const CLIMB_STEPS: usize = 24; // climbSteps
pub const CLIMB_REACH: f64 = 1.0; // climbReach
pub const CLIMB_HALVINGS: usize = 6; // climbHalvings
pub const ROOM_OVERSHOOT: f64 = 0.5; // roomOvershoot
pub const FLAT_SLOPE: f64 = 0.01; // flatSlope
pub const SLIDE_STEP: f64 = 0.25; // slideStep
pub const SLIDE_BISECTIONS: usize = 8; // slideBisections
pub const SLIDE_TURNS: usize = 3; // slideTurns
pub const SLIDE_MINIMUM: f64 = 0.5; // slideMinimum

pub const COUNTRY_MARGIN: f64 = 24.0; // countryViewMargin
pub const COUNTRY_SCALE: (f64, f64) = (1.0, 4.5); // countryViewScale
pub const REFERENCE_CELLS: f64 = 40.0; // enlargementReferenceCells
pub const MAX_ENLARGEMENT: f64 = 5.0; // maximumEnlargement
pub const PAN_MARGIN: f64 = 260.0; // CountryView.panMargin
pub const SPOT_MARGIN: f64 = 10.0; // CountryView.spotMargin
const LOCATION_TOP: f64 = 500.0; // Location.top
const FIT_GAP: f64 = 12.0; // CountryView.fitGap
const FIT_TOP: f64 = 225.0; // CountryView.fitTop
pub const FIT_AREA: Rect = Rect {
    // CountryView.fitArea
    x: 305.0, // fitLeft
    y: FIT_TOP,
    width: 430.0, // fitWidth
    height: LOCATION_TOP - FIT_GAP - FIT_TOP,
};
pub const COORDINATE_OFFSET: Point = Point::new(1.5, -1.0); // CountryView.coordinateOffset
pub const TARGET_SIZE: f64 = 18.0; // CountryView.targetSize
pub const DRAG_REACH: f64 = 2.6; // CountryView.dragReach
pub const SEA_DRAG_MARGIN: f64 = 28.0; // CountryView.seaDragMargin
pub const DRAG_HALVINGS: usize = 10; // CountryView.dragHalvings
pub const PANEL_FIT: Point = Point::new(200.0, 300.0); // CountryView.panelFit
pub const PANEL_ZOOM: (f64, f64) = (1.2, 4.5); // CountryView.panelZoom
pub const PANEL_SHIFT: Point = Point::new(225.0, -40.0); // CountryView.panelShift
pub const EMBLEM_SIZE: (f64, f64) = (150.0, 260.0); // Decoration.emblemSize
pub const EMBLEM_SHARE: f64 = 0.9; // Decoration.emblemShare
pub const EMBLEM_OFFSET: Point = Point::new(0.42, 0.22); // Decoration.emblemOffset

// HUDMapGestures. Native event handlers translate deltas into notches and key codes into steps.
pub const KEY_PAN_STEP: f64 = 40.0; // keyPanStep
pub const KEY_ZOOM_STEP: f64 = 1.5; // keyZoomStep
pub const DRAG_THRESHOLD: f64 = 3.0; // dragThreshold
pub const WHEEL_ZOOM_STEP: f64 = 1.12; // wheelZoomStep
pub const NOTCH_LIMIT: f64 = 6.0; // notchLimit
pub const PINCH_LIMITS: (f64, f64) = (0.5, 2.0); // pinchLimits
