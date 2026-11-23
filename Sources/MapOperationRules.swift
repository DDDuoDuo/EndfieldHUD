import Foundation
import CoreGraphics

/// Map & Operation's rules and limits, defined once. Values worked out from map
/// geometry (bordering, unlock costs, wild ground) are not here: the map's
/// generator stores them in Terra.bin, which the Windows port reads too.
enum MapOperationRules {
    /// `operations.json`'s schema version.
    static let fileVersion = 1
    static let maximumFileBytes = 1024 * 1024
    static let maximumAssignments = 64
    static let maximumOperations = 8
    /// With the assignment and operation caps, this bounds the file's items too.
    static let maximumChecklistItemsPerOperation = 3
    /// Text limits count Unicode scalars, so the largest legal file stays bounded.
    static let maximumTitleLength = 60
    static let maximumItemLength = 80
    /// An operation's stars (`MapOperationAssignments.stars`): a third of its
    /// checklist, two thirds, cleared, and cleared by the deadline.
    static let starCount = 4
    /// Survey points for the first full clear of an assignment.
    static let onTimeAward = 2
    static let lateAward = 1
    /// Survey points stop here, and no cycle starts after the last one, so a
    /// saved file never holds a value that could overflow.
    static let maximumSurveyPoints = 999
    static let maximumCycle = 999
    /// Survey radii in cell widths: around a cleared operation, and around each
    /// operation on an assignment's first full clear.
    static let operationSurveyRadius: CGFloat = 1.6
    static let assignmentSurveyRadius: CGFloat = 2.4
    /// A point picks the nearest cell within this many cell radii (the demo's `cellAt`).
    static let cellHitRadius: CGFloat = 1.05
    /// Codename limits by script (`MapOperationText.codename`): Latin letters
    /// and digits, Han only, kana with kanji, or Hangul.
    static let codenameLatinLength = 14
    static let codenameHanLength = 2
    static let codenameKanaHangulLength = 10
    /// The codename scripts, as the demo's `cleanCodename` reads them: Han with
    /// the compatibility ideographs, kana with the phonetic extensions, and Hangul
    /// syllables, jamo and compatibility jamo.
    static let codenameHan: [ClosedRange<UInt32>] = [MapOperationCodeTable.hanScalars, 0xF900...0xFAFF]
    static let codenameKana: [ClosedRange<UInt32>] = [MapOperationCodeTable.kanaScalars, 0x31F0...0x31FF]
    static let codenameHangul: [ClosedRange<UInt32>] = [MapOperationCodeTable.hangulFirst...MapOperationCodeTable.hangulLast,
                                                         0x1100...0x11FF, 0x3130...0x318F]
    /// Assignment codes: two letters, padded with X.
    static let codeLength = 2
    static let codePadding: Character = "X"
    /// The operation focus presets (MAC-PLAN D7), in the style of
    /// `WorkModeCanvas.presets`, for the shared picker builder.
    static let focusPresets: [TimeInterval] = [15 * 60, 25 * 60, 50 * 60]
    /// The focus length of a new operation: the middle preset.
    static let defaultFocus: TimeInterval = focusPresets[1]
    /// A new assignment's deadline: this many days after today (the demo's `newAssignment`).
    static let defaultDeadlineDays = 7
    /// Edits within this window are saved together.
    static let saveMergeWindow: TimeInterval = 0.3

    /// Operation placement (the demo's `placeOps`): random spots on the sector's
    /// cells, seeded per assignment, kept apart by `MapOperationMetric.operationSpacing`.
    enum Placement {
        static let tries = 260
        /// How far from a cell's centre a spot may fall, in cell radii.
        static let jitter: CGFloat = 0.62
        /// Score: spacing kept (weight), distance to the previous operation near
        /// `followDistance` spacings, a little noise. Without a previous one,
        /// `unplacedFollowDistance` spacings stand in for it.
        static let spacingWeight: CGFloat = 2
        static let followDistance: CGFloat = 1.4
        static let unplacedFollowDistance: CGFloat = 1.5
        static let noise: CGFloat = 0.4
    }
}

/// Map & Operation sizes, defined once. Content-box points unless stated.
enum MapOperationMetric {
    /// The country view fits a sector into `CountryView.fitArea` of the
    /// centre backdrop (`HUDCentreBackdrop`), in box px.
    static var countryViewFit: CGSize {
        let area = CountryView.fitArea
        return CGSize(width: area.width * demoScale, height: area.height * demoScale)
    }
    /// World units added around the sector before it is fitted.
    static let countryViewMargin: CGFloat = 24
    /// Points per world unit in the country view.
    static let countryViewScale: ClosedRange<CGFloat> = 1...4.5
    /// Small countries are drawn larger about their centre, up to this factor,
    /// so they read like a sector of this many cells.
    static let enlargementReferenceCells: CGFloat = 40
    static let maximumEnlargement: CGFloat = 5
    /// Operations are kept about this far apart in the country view.
    static let operationSpacing: CGFloat = 96
    /// Row drag (`MapOperationAssignments.dropIntent`): further right than
    /// `branchShift` goes into a branch line; a branch dropped below
    /// `unbranchFraction` of its parent row, or nudged left by `unbranchShift`
    /// in place, comes out below its parent. Once a drag is in either, it
    /// stays until it comes back `branchRelease` past the edge, so a drag
    /// that wavers on it does not flip on every event.
    static let branchShift: CGFloat = 22
    static let unbranchShift: CGFloat = 16
    static let unbranchFraction: CGFloat = 0.4
    static let branchRelease: CGFloat = 8

    /// How much larger a sector is drawn in the country view (1 for the sea).
    static func enlargement(of sector: TerraSector) -> CGFloat {
        guard sector.kind == .land else { return 1 }
        return min(maximumEnlargement, max(1, (enlargementReferenceCells / CGFloat(max(1, sector.cellCount))).squareRoot()))
    }

    /// Points per world unit when a box of world units (an enlarged sector,
    /// with its operations in the country view) is fitted into the country view.
    static func countryViewScale(fitting size: CGSize) -> CGFloat {
        let fit = countryViewFit
        let width = size.width + countryViewMargin, height = size.height + countryViewMargin
        return min(countryViewScale.upperBound, max(countryViewScale.lowerBound, min(fit.width / width, fit.height / height)))
    }

    /// Points per world unit when the enlarged sector is fitted into the country view.
    static func countryViewScale(of sector: TerraSector) -> CGFloat {
        let factor = enlargement(of: sector)
        return countryViewScale(fitting: CGSize(width: sector.bounds.width * factor, height: sector.bounds.height * factor))
    }

    /// `operationSpacing` in world units for operations of this sector.
    static func placementSpacing(in sector: TerraSector) -> CGFloat {
        operationSpacing / (countryViewScale(of: sector) * enlargement(of: sector))
    }
}

/// The Terra map's sizes, defined once. The demo drew the centre backdrop as an
/// 850 px disc; its numbers are kept in those demo px (`demoDisc`) or in world
/// units of `TerraMap.worldSize`, and `demoScale` turns demo px into box px.
extension MapOperationMetric {
    static let demoDisc: CGFloat = 850
    /// Box px per demo px.
    static var demoScale: CGFloat { HUDCentreBackdrop.frame.width / demoDisc }

    /// The wider map's camera.
    enum Camera {
        static let tiltDegrees: CGFloat = 26
        /// The perspective distance, and where the perspective and the tilt
        /// pivot sit down the disc (shares of the disc).
        static let perspectiveShare: CGFloat = 1300 / 850
        static let perspectiveOriginShare: CGFloat = 0.36
        static let tiltOriginShare: CGFloat = 0.55
        /// Demo px per world unit.
        static let zoomRange: ClosedRange<CGFloat> = 0.45...3.8
        /// The whole continent, as on the first open.
        static let overview = CGPoint(x: 600, y: 800), overviewZoom: CGFloat = 0.62
        /// The camera keeps at least this share of the disc's half-width, and
        /// of its tilted half-height, over the map.
        static let panFit = CGSize(width: 0.8, height: 0.72)
        static let minimumTiltCosine: CGFloat = 0.6
        /// A sector is framed to this size (demo px) after a start or unlock,
        /// and on a held sector's open, within `sectorZoom`.
        static let sectorFit = CGSize(width: 380, height: 300)
        static let sectorZoom: ClosedRange<CGFloat> = 0.7...1.5
        /// A reopened map shows its home sector's centre at this zoom.
        static let homeZoom: CGFloat = 1
        /// A fly-to is sampled this many steps along its path, for the marks' scales.
        static let flightScaleSteps = 6
        /// A tilt share this close to another is the same tilt (read back from a transform).
        static let tiltTolerance: CGFloat = 0.001
    }

    /// The map edge (the demo's `buildRim`, DESIGN §5 "Map edge"): beyond the
    /// surveyed world the floor is a grid of `square` world units, and the map
    /// is cut along it in steps. Grid squares count from `gridPadding` squares
    /// before the world's corner; a square stays open (on the map) when its
    /// centre lies within `reach` squares of a cell (`reachBase` plus up to
    /// `reachNoise` of value noise sampled every `noiseScale` squares), or of
    /// Aegir's oval grown by `seaReach`, so the open sea between the coast
    /// and Aegir stays on the map; holes inside are filled.
    enum Edge {
        static let square: CGFloat = 34
        static let gridPadding = 9
        static let reachBase = 1.1
        static let reachNoise = 1.5
        static let noiseScale = 3.2
        static let seaReach: CGFloat = 135
        /// Squares searched around each cell (more around Aegir, by its radius).
        static let searchSquares = 4
        /// Open squares one square in from the cut turn black below
        /// `firstBlack` of their random draw and grey below `firstGrey`; two
        /// in, below `secondBlack` and `secondGrey`. Outside squares touching
        /// the open map turn grey below `outsideGrey`. Each draw is the demo's
        /// hash of the square's index and its seed.
        static let firstBlack = 0.34, firstGrey = 0.44
        static let secondBlack = 0.07, secondGrey = 0.11
        static let outsideGrey = 0.2
        static let stepSeed: Int32 = 911, outsideSeed: Int32 = 377
        /// A grey square shows the floor at this share over the map.
        static let greyFloor: CGFloat = 0.6
        /// Grid lines (world units wide): on a black square at `blackLine`,
        /// on a grey one at `greyLine`, and beyond the cut from `outsideLine`
        /// fading out over `fadeSquares` squares (eased by `fadePower`); a
        /// line takes the brighter of its two squares, in `lineSteps` steps of
        /// alpha, and none below `lineFloor`.
        static let lineWidth: CGFloat = 1.3
        static let blackLine = 0.3, greyLine = 0.24, outsideLine = 0.3
        static let fadeSquares = 6.5, fadePower = 1.4
        static let lineSteps = 30
        static let lineFloor = 0.01
        /// The picture covers the open map's box and this many squares
        /// around it (the demo's, just past the grid's fade). Beyond it the
        /// floor is a plain border out to the widest view
        /// (`TerraProjection.widestReach`), reaching `borderOverlap` squares
        /// in over the picture's plain floor, so no seam shows between them.
        static let pictureSquares = 7
        static let borderOverlap: CGFloat = 0.5
        /// Px per world unit of the picture (the demo's 0.75), at most
        /// `WorldMapRasterPainter.maximumPixelDimension` on its longer side.
        static let density: CGFloat = 0.75
        /// The room asked for stays this far (one square) under the reach
        /// of each place the camera must get to (`TerraEdge.places`), so no
        /// place is right at the limit and the way to it is never a knife
        /// edge a drag cannot follow.
        static let placeSlack: CGFloat = square
        /// The camera's climb on the cut (`TerraEdge.roomyCentre`): at most
        /// `climbSteps` Newton steps up the reach's slope (zooming out, no
        /// farther in all than the view widened), each at most `climbReach`
        /// squares long and halved up to `climbHalvings` times until it gains
        /// reach, aiming `roomOvershoot` world units past the room needed; no
        /// slope flatter than `flatSlope` is climbed or slid along.
        static let climbSteps = 24, climbReach: CGFloat = 1, climbHalvings = 6
        static let roomOvershoot: CGFloat = 0.5
        static let flatSlope: CGFloat = 0.01
        /// A gesture's slide along the cut: it tests the move in steps of
        /// `slideStep` squares, finds the cut in `slideBisections` halvings,
        /// and turns along it at most `slideTurns` times; a move left shorter
        /// than `slideMinimum` world units ends the slide.
        static let slideStep: CGFloat = 0.25, slideBisections = 8, slideTurns = 3
        static let slideMinimum: CGFloat = 0.5
    }

    /// Nation, city and geography labels (demo px at their zoom-1 size).
    enum Label {
        /// Labels grow and shrink with the zoom within this range.
        static let scaleRange: ClosedRange<CGFloat> = 0.3...3.4
        static let nameSize: CGFloat = 19
        static let lockedNameSize: CGFloat = 13
        static let cityNameSize: CGFloat = 12
        static let nameTracking: CGFloat = 0.02
        /// The hard shadow, down-left.
        static let nameShadow = CGSize(width: -3, height: 3)
        static let smallShadow = CGSize(width: -2, height: 2)
        /// The tag and status chips (`HUDChip`) are scaled to these heights.
        static let badgeHeight: CGFloat = 12
        static let cityBadgeHeight: CGFloat = 10
        static let badgeGap: CGFloat = 5
        /// The emblem over the name: its box on held and pickable sectors, on
        /// locked ones and on cities, and the gap
        /// to the name line (the demo's `margin-top`).
        static let emblemSize: CGFloat = 54
        static let lockedEmblemSize: CGFloat = 38
        static let cityEmblemSize: CGFloat = 32
        static let emblemNameGap: CGFloat = -2
        /// On the wider map the names (with their shadows) and the emblems
        /// above are drawn larger than the demo's sizes above (the owner's
        /// decision, 2026-11-14): up to `growth` times in `growthStep`s as far
        /// as the neighbouring labels leave room `growthClearance` apart (demo
        /// px; labels closer than that at the demo's size may grow until they
        /// touch); crowded labels grow less, and those that overlap at the
        /// demo's size keep it. The tag and status chips keep their heights.
        static let growth: CGFloat = 1.4
        static let growthStep: CGFloat = 0.05
        static let growthClearance: CGFloat = 2
        /// Inside the emblem's box (shares of its side, the demo's baked 225 px
        /// canvas): the white emblem's frame, and the origin of its black
        /// silhouette of the same size, the hard shadow down-left.
        static let emblemArt = CGRect(x: 24.0 / 225, y: 12.0 / 225, width: 192.0 / 225, height: 192.0 / 225)
        static let emblemShadow = CGPoint(x: 6.0 / 225, y: 30.0 / 225)
        /// A label is drawn again, sharp, when its on-screen scale changed by more than this.
        static let rerenderChange: CGFloat = 0.03
        static let geographySize: CGFloat = 24
        static let seaSize: CGFloat = 22
        static let unknownSize: CGFloat = 28
        static let geographyTracking: CGFloat = 0.3
        static let geographyShadowAlpha: CGFloat = 0.55
    }

    /// Held sectors, the pick and the raised block, in world units.
    enum Sector {
        /// Hexagon radius of the wash and the raised block, in cell radii.
        static let washScale: CGFloat = 1.06
        static let edgeWidth: CGFloat = 3.2
        static let edgeShadowWidth: CGFloat = 4.6
        /// The outline blends toward a neighbour's colour within this reach.
        static let blendReach: CGFloat = 42
        static let blendFade: CGFloat = 34
        static let blendWeight: CGFloat = 0.5
        /// Outline colour: the nation colour mixed toward white, in steps of this many levels.
        static let outlineTint: CGFloat = 0.42
        static let colourStep: CGFloat = 6
        /// The faint ring around a held sector (red while it has an overdue assignment).
        static let ringMinimum: CGFloat = 26
        static let ringCellFactor: CGFloat = 1.25
        static let ringScale: CGFloat = 1.35
        static let ringWidth: CGFloat = 0.8
        static let ringDash: [CGFloat] = [3, 4]
        static let ringAlpha: CGFloat = 0.16
        static let overdueRingAlpha: CGFloat = 0.5
        /// Aegir: the hexagon scale that draws its oval at the stored radii
        /// (the demo's `sectorPath` divides by it), so the outline is at the
        /// radii and the wash and the block at `washScale / ovalScale`; then
        /// the sonar rings and the dashed outline.
        static let ovalScale: CGFloat = 0.93
        static let sonarRings: [CGFloat] = [0.34, 0.66]
        static let sonarWidth: CGFloat = 0.6
        static let sonarDash: [CGFloat] = [1.5, 3]
        static let seaOutlineWidth: CGFloat = 2
        static let seaOutlineDash: [CGFloat] = [5, 3]
        static let seaOutlineTint: CGFloat = 0.45
        /// Pickable sectors: dashed in the theme colour, solid on hover.
        static let pickWidth: CGFloat = 1.3
        static let pickHoverWidth: CGFloat = 2
        static let pickAlpha: CGFloat = 0.65
        static let pickDash: [CGFloat] = [3, 2.5]
        static let pickHoverShade: CGFloat = 0.7
        static let pickHoverAlpha: CGFloat = 0.3
        /// The raised block: stacked sides, then the top lifted `lift`.
        static let blockLayers = 5
        static let blockStep: CGFloat = 1.1
        static let blockSideShade: CGFloat = 0.36
        static let blockSideAlpha: CGFloat = 0.2
        static let blockLift: CGFloat = 6.6
        static let blockTopShade: CGFloat = 0.72
        static let blockTopAlpha: CGFloat = 0.3
        static let blockEdgeTint: CGFloat = 0.2
        static let blockEdgeAlpha: CGFloat = 0.92
        static let blockEdgeWidth: CGFloat = 1.6
        /// Hover counts this many cell widths around a country.
        static let hoverReach: CGFloat = 2
        /// The hover grid's step (world units).
        static let hoverGridStep: CGFloat = 4
        /// Neighbour lookups for the traced edges, in cell radii.
        static let neighbourReach: CGFloat = 0.8
    }

    /// The outline raster: the visible map plus this share on every side, at
    /// most the Earth raster's `WorldMapRasterPainter.maximumPixelDimension`
    /// on its longer side (a raised block too).
    static let rasterPadding: CGFloat = 0.25
    /// Assignment dots are the Earth pin at this scale; the player marker at `playerScale`.
    static let pinScale: CGFloat = 2
    static let playerScale: CGFloat = 1.2
    /// The player stands this many cell radii below its home spot.
    static let playerDrop: CGFloat = 0.45
    /// The player's two ground rings (demo px): radius, stroke and the ground
    /// squash; each loop grows over `groundRingScale` and is brightest
    /// (`groundRingPeak`) at `groundRingPeakShare` of its run (the demo's `plRing`).
    static let groundRingRadius: CGFloat = 34
    static let groundRingWidth: CGFloat = 2
    static let groundSquash: CGFloat = 0.5
    static let groundRingScale: ClosedRange<CGFloat> = 0.3...1.7
    static let groundRingPeak: Float = 0.95
    static let groundRingPeakShare: Double = 0.12
    /// The TERRA / EARTH switch in the header (box px).
    static let modeSwitchWidth: CGFloat = 150
    /// The pick banner under the header (box px): its size, the hatched lead,
    /// and its text, which starts `pickBannerInset` after the lead and leaves
    /// `pickBannerCancelSpace` for CANCEL.
    static let pickBannerWidth: CGFloat = 496
    static let pickBannerHeight: CGFloat = 26
    static let pickBannerHatch: CGFloat = 22
    /// The hatch's yellow bands along x: 3 px bands every 6 px measured
    /// across them (the demo's -45 degree gradient), at `pickBannerHatchOpacity`.
    static let pickBannerStripePeriod: CGFloat = 6 * CGFloat(2).squareRoot()
    static let pickBannerHatchOpacity: Float = 0.8
    static let pickBannerLead: CGFloat = 3
    static let pickBannerInset: CGFloat = 8
    static let pickBannerCancelSpace: CGFloat = 140
    static let pickBannerTextSize: CGFloat = 10
    static let pickBannerTracking: CGFloat = 0.16
    /// The veil over Terra behind the module header (the demo's `#horizon`):
    /// `WorldMapSurface.headerScrim` from `headerVeilAlpha` at the top to
    /// `headerVeilShoulderAlpha` `headerVeilShoulderRise` demo px above the
    /// header's bottom, then fading out `headerVeilFeather` demo px below it.
    /// The demo's horizon is 88 % at 83 px and ends at 260 px; its header
    /// ends at 118 px. It darkens the relief only: the names, emblems, tags
    /// and pins stand over it and never fade (D47; the demo's horizon covered
    /// its marks). Earth keeps its lighter veil.
    static let headerVeilAlpha: CGFloat = 1
    static let headerVeilShoulderAlpha: CGFloat = 0.88
    static let headerVeilShoulderRise: CGFloat = 35
    static let headerVeilFeather: CGFloat = 142

    /// The clouds over locked land (DESIGN §5; the demo's `cloudField` and
    /// `renderFog`), on the prepared fog grid (`TerraFogNoise`). Cell sizes
    /// are in cell radii (half-sizes of the squares stamped for each cell),
    /// blur sizes in grid px; densities, noise and alpha are shares of 1.
    enum Fog {
        /// The field starts clear, so the sea and the map's margin carry no
        /// haze (the demo's base density of 88/255 crossed the threshold with
        /// the noise in thin wisps; the owner's decision, 2026-11-14). A cell
        /// that is not cleared stamps full cloud; a held sector's cell and
        /// cleared wild ground clear wider squares. The locked square is wider
        /// than the demo's 0.95, which leaned on the haze at the coasts: it
        /// keeps coastal locked land under cloud (inside land the squares
        /// overlap either way, and the cleared squares are stamped over them).
        static let lockedSquare: CGFloat = 1.45
        static let heldSquare: CGFloat = 2.3
        static let wildSquare: CGFloat = 1.25
        /// The field is stamped at half the grid's resolution, blurred
        /// (Gaussian, sigma `cloudBlur` grid px, `blurReach` sigmas each side),
        /// then warped up to the grid.
        static let fieldReduction = 2
        static let cloudBlur: Float = 5.5
        static let blurReach: Float = 3
        /// The warp's bilinear read stays this far inside the half field's last pixel.
        static let warpEdgeGuard: Float = 1.001
        /// Noise planes are bytes centred on this share.
        static let noiseCentre: Float = 0.5
        /// Cloud alpha: a smooth step over `threshold` of the density plus the
        /// coarse and fine noise, weighted `edgeBase` plus `edgeWeight` of the
        /// edge factor (1 at half density, falling by `edgeGain` per share
        /// away from it), so the lumps are strongest at the cloud's edge.
        static let threshold: ClosedRange<Float> = 0.26...0.74
        static let noiseWeight: Float = 0.5
        static let fineWeight: Float = 0.55
        static let edgeBase: Float = 0.25
        static let edgeWeight: Float = 0.75
        static let edgeGain: Float = 1.6
        /// Pixels under this alpha stay clear.
        static let alphaFloor: Float = 0.004
        /// The dissolve: a pixel's share of the change runs
        /// `progress * dissolveSpeed - delay * delayWeight`, smoothed, so the
        /// cloud edges erode in lumps over `MapOperationDuration.fogDissolve`.
        static let dissolveSpeed: Float = 1.7
        static let delayWeight: Float = 0.7
        /// A pixel whose density moved by more than this many levels changed.
        static let changeThreshold = 1
        /// Changed pixels are gathered on tiles this many grid px wide; each
        /// group of touching tiles gives one rectangle, `dissolveMargin` px
        /// wider on every side. Rectangles whose union is at most
        /// `mergeSlack` times their own areas are joined, and no more than
        /// `maximumDissolveRects` are kept.
        static let dissolveTile = 16
        static let dissolveMargin = 2
        static let mergeSlack: CGFloat = 1.5
        static let maximumDissolveRects = 4
        /// Mask images per dissolve (one more than this, from start to end),
        /// which Core Animation cross-fades between.
        static let dissolveFrames = 12
        /// The disk cache of the built field (`TerraFogCache`).
        static let cacheMaximumBytes = 1024 * 1024
    }

    /// The country view (DESIGN §2 item 2; the demo's `enterNation`,
    /// `clampCam`, `drawMist` and its coordinate tag), in world units unless stated.
    enum CountryView {
        /// The camera's centre stays within the enlarged sector's box and this margin.
        static let panMargin: CGFloat = 260
        /// Leaving flies out to the sector's centre at this zoom, tilted again.
        static let leaveZoom: CGFloat = 0.8
        /// Each operation spot of the country's assignments joins the framed box with this margin.
        static let spotMargin: CGFloat = 10
        /// The framed box is fitted into this part of the disc (demo px): the
        /// demo's `enterNation` box, `fitWidth` wide from `fitLeft` (right of
        /// centre beside the assignment list) and from `fitTop`, but ending
        /// `fitGap` above the LOCATION block's top, so the sector, its pins
        /// and their plates stay clear of the block.
        static let fitLeft: CGFloat = 305
        static let fitWidth: CGFloat = 430
        static let fitTop: CGFloat = 225
        static let fitGap: CGFloat = 12
        static var fitArea: CGRect {
            CGRect(x: fitLeft, y: fitTop, width: fitWidth, height: Location.top - fitGap - fitTop)
        }
        /// The mist's clearing: computed over the enlarged sector's box with
        /// `mistBoxMargin` and `mistClearing` enlarged cell radii around it; each
        /// cell clears a hexagon of `mistClearing` cell radii, enlarged with the
        /// country, and Aegir its oval at the hexagon scale `seaMistScale`.
        static let mistBoxMargin: CGFloat = 120
        static let mistClearing: CGFloat = 2.8
        static let seaMistScale: CGFloat = 1.5
        /// The coordinate tag stands this many cell widths from the centroid,
        /// enlarged with the country (`TerraProjection.coordinateSpot`), and
        /// draws over the resting pins, under a hovered one (`coordinateDepth`).
        static let coordinateOffset = CGVector(dx: 1.5, dy: -1)
        static let coordinateDepth: CGFloat = 0.5
        /// Its target ring and dot, the ring's line, the plate's offset from the
        /// target's centre and the plate's height (demo px).
        static let targetSize: CGFloat = 18
        static let targetDot: CGFloat = 6
        static let targetLine: CGFloat = 1
        static let tagOffset = CGPoint(x: 14, y: -9)
        static let tagHeight: CGFloat = 15
        /// The tag's year: this plus the cycle; its code is the sector's code
        /// followed by `codeSuffix` (the demo's `YAN0000`).
        static let yearBase = 1095
        static let codeSuffix = "0000"
        /// Countries whose art (mist, slab, decoration) is kept painted.
        static let cachedCountries = 2
        /// Dragged pins and operation tags stay in the clearing around the
        /// country (the demo's `inSector`): a land sector holds a point within
        /// `dragReach` cell radii of one of its cells, Aegir one inside its oval
        /// grown by `seaDragMargin`. A push past it slides along the edge,
        /// found in `dragHalvings` halvings (the demo's `markDrag`).
        static let dragReach: CGFloat = 2.6
        static let seaDragMargin: CGFloat = 28
        static let dragHalvings = 10
        /// A hovered pin grows to `pinHoverScale`, its plate moves
        /// `pinLabelNudge` demo px right, and it draws over the other pins
        /// (`pinHoverDepth`, as the Earth map's selected pin).
        static let pinHoverScale: CGFloat = 1.28
        static let pinLabelNudge: CGFloat = 5
        static let pinHoverDepth: CGFloat = 1
        /// A panel opened in the assignment level frames the route left of it
        /// (the demo's `frameAsg`): the operations fitted into `panelFit` demo
        /// px within `panelZoom`, the centre moved `panelShift` demo px.
        static let panelFit = CGSize(width: 200, height: 300)
        static let panelZoom: ClosedRange<CGFloat> = 1.2...4.5
        static let panelShift = CGPoint(x: 225, y: -40)
    }

    /// The assignment list on the left of the disc (demo px; the demo's
    /// `#left` and `#cards`). The column stands at `columnX` of the disc,
    /// `columnWidth` wide, from the header's bottom plus `HUDMetric.rowGap`
    /// (the demo's header is taller than the app's, so the top follows the
    /// app's header). Under its header row (the fold button, the title and
    /// the count) and the ACTIVE / CLEARED tabs, the card window is
    /// `windowHeight` tall: three cards and, scrolled, a fading fourth, which
    /// ends near box y 370, clear of the Storage plate's hole (from 598)
    /// and inside the rim. Its content is padded `windowTop` above and
    /// `windowBottom` below; its mask fades `fadeTop` at the top and
    /// `fadeBottom` at the bottom. Cards stand `cardInset` in from the
    /// column's left and `cardTrailing` short of its right, `cardGap` apart,
    /// `HUDListCard.height` tall (the app's card). The window builds its
    /// cards as they come near: the shown ones and `buildAhead` windows
    /// above and below; a wheel lets go of cards scrolled one window further
    /// than that, so a long list holds about as many cards as a short one.
    enum List {
        static let columnX: CGFloat = 96
        static let columnWidth: CGFloat = 236
        static let headerHeight: CGFloat = 18
        static let headerGap: CGFloat = 8
        static let titleGap: CGFloat = 6
        static let titleSize: CGFloat = 9
        static let titleTracking: CGFloat = 0.16
        static let countSize: CGFloat = 8.5
        static let foldIcon: CGFloat = 9
        static let windowHeight: CGFloat = 214
        static let windowTop: CGFloat = 12
        static let windowBottom: CGFloat = 18
        static let fadeTop: CGFloat = 12
        static let fadeBottom: CGFloat = 26
        static let cardInset: CGFloat = 2
        static let cardTrailing: CGFloat = 6
        static let cardGap: CGFloat = 7
        static let buildAhead: CGFloat = 1
        /// One cell per operation, at most this wide (the demo's `.sg i`).
        static let segmentCell: CGFloat = 11
        /// A card's × (delete) button at its top right: this side, its icon this size.
        static let deleteSide: CGFloat = 18
        static let deleteIcon: CGFloat = 10
        /// A card's status strip counts at most this many days (`99+D`).
        static let stripDayCap = 99
        /// The selected assignment's corner marks (the demo's `.ac.sel`): this
        /// long and wide, standing out by `selectionOutset`.
        static let selectionMark: CGFloat = 9
        static let selectionWidth: CGFloat = 2
        static let selectionOutset: CGFloat = 4
        /// The marks stand over the card's own layers.
        static let selectionDepth: CGFloat = 1
        /// Folding slides the cards `cardOutShift` left as they fade; they
        /// come back in from `cardInShift` (the demo's `acOut` and `.st`).
        static let cardOutShift: CGFloat = 26
        static let cardInShift: CGFloat = 12
        /// The empty list's line (`NO ASSIGNMENTS`), `emptyTop` into the window.
        static let emptySize: CGFloat = 8.5
        static let emptyTracking: CGFloat = 0.2
        static let emptyTop: CGFloat = 16
        /// While a panel is open the column fades out sliding this far left (the demo's `body.pnl #left`).
        static let hideShift: CGFloat = 16
    }

    /// The LOCATION block at the bottom right of the disc (demo px; the
    /// demo's `#loc`): right-aligned, its right edge `rightInset` in from the
    /// disc's right and its top `top` down the disc: LOCATION, the emblem and
    /// the name `lineGap` below, the stat chips and QUICK SWITCH `rowGap`
    /// below each other. It ends near box y 476, clear of the Activity
    /// plate's hole (from 578) and inside the rim.
    enum Location {
        static let rightInset: CGFloat = 92
        static let top: CGFloat = 500
        static let keySize: CGFloat = 8
        static let keyTracking: CGFloat = 0.14
        static let nameSize: CGFloat = 30
        static let nameTracking: CGFloat = 0.04
        static let nameShadow = CGSize(width: 0, height: 2)
        static let nameShadowAlpha: CGFloat = 0.6
        static let emblemSide: CGFloat = 30
        static let emblemGap: CGFloat = 6
        static let lineGap: CGFloat = 4
        static let rowGap: CGFloat = 5
        static let chipGap: CGFloat = 4
        /// While a panel is open the block fades out sliding this far right (the demo's `body.pnl #loc`).
        static let hideShift: CGFloat = 24
    }

    /// The side panel on the right of the disc (demo px unless noted; the
    /// demo's `#panel`): `left` and `width` on the disc, from the header's
    /// bottom plus `HUDMetric.rowGap`, `height` box px tall, which keeps its
    /// bottom right corner 428 box px from the disc centre (the rim is 430)
    /// and its bottom above the Activity plate's hole (578 at x 561). Its
    /// background fades in over `fade` (the content's inset too) to
    /// `backgroundAlpha`; the content keeps `inset` from the top and right.
    enum Panel {
        static let left: CGFloat = 438
        static let width: CGFloat = 320
        static let fade: CGFloat = 30
        static let inset = CGSize(width: 8, height: 4)
        static let height: CGFloat = 481
        static let backgroundAlpha: (lead: CGFloat, end: CGFloat) = (0.88, 0.95)
        /// The round close button left of the content, its glyph.
        static let close: CGFloat = 20
        static let closeOffset = CGPoint(x: -26, y: 2)
        static let closeIcon: CGFloat = 8
        /// The panel slides in from, and out to, this share of its width to the right.
        static let slideShare: CGFloat = 1.1
        /// The title block: ASSIGNMENT or OPERATION and the code, the title
        /// `titleGap` below (its line `titleLineHeight` times its size), the
        /// emblem or the stars on the right `headerGap` away.
        static let keySize: CGFloat = 8.5
        static let keyTracking: CGFloat = 0.12
        static let keyGap: CGFloat = 6
        static let codeSize: CGFloat = 20
        static let codeTracking: CGFloat = 0.02
        static let titleSize: CGFloat = 15
        static let titleLineHeight: CGFloat = 1.2
        static let titleGap: CGFloat = 5
        static let headerEmblem: CGFloat = 34
        static let headerGap: CGFloat = 8
        /// The four stars (the demo's `starBadge`), each `star` in its `starBox`.
        static let star = CGSize(width: 24, height: 28)
        static let starGap: CGFloat = 2
        static let starBox = CGSize(width: 52, height: 60)
        static let starOutline = [CGPoint(x: 26, y: 2), CGPoint(x: 50, y: 16), CGPoint(x: 50, y: 44), CGPoint(x: 26, y: 58),
                                  CGPoint(x: 2, y: 44), CGPoint(x: 2, y: 16)]
        static let starInner = [CGPoint(x: 26, y: 12), CGPoint(x: 41, y: 21), CGPoint(x: 41, y: 39), CGPoint(x: 26, y: 48),
                                CGPoint(x: 11, y: 39), CGPoint(x: 11, y: 21)]
        static let starSpokes = [(CGPoint(x: 26, y: 12), CGPoint(x: 26, y: 48)), (CGPoint(x: 11, y: 21), CGPoint(x: 41, y: 39)),
                                 (CGPoint(x: 41, y: 21), CGPoint(x: 11, y: 39))]
        static let starRing: CGFloat = 2
        /// The deadline bar: its label block padded `deadlineLabelPadding`, its ring.
        static let deadlineHeight: CGFloat = 18
        static let deadlineGap: CGFloat = 8
        static let deadlineRing: CGFloat = 1.5
        static let deadlineLabelPadding: CGFloat = 7
        static let deadlineLabelSize: CGFloat = 8.5
        static let deadlineLabelTracking: CGFloat = 0.08
        static let deadlineValueSize: CGFloat = 9
        /// A section line (PROGRESS, OPERATIONS, CHECKLIST, FOCUS BLOCK) and its rule.
        static let sectionTop: CGFloat = 10
        static let sectionGap: CGFloat = 5
        static let sectionSize: CGFloat = 8.5
        static let sectionTracking: CGFloat = 0.16
        static let sectionRuleAlpha: CGFloat = 0.16
        /// The progress percentage on the PROGRESS line and its bar below.
        static let progressSize: CGFloat = 20
        static let progressBar: CGFloat = 4
        static let progressBarGap: CGFloat = 4
        /// The operation rows (`HUDRowPlate` dense): `rowGap` apart, branch rows
        /// `branchIndent` in with the corner line (`cornerLine`: its left and
        /// top from the row, its width), the code at least `codeWidth` wide
        /// and the title `codeGap` after a longer code (a branch's QL-3-1).
        static let rowGap: CGFloat = 3
        static let branchIndent: CGFloat = 12
        static let cornerLine = CGRect(x: -8, y: -4, width: 7, height: 0)
        /// The corner lines' stroke (box px), the drag's corner line too.
        static let cornerLineWidth: CGFloat = 1
        static let codeWidth: CGFloat = 34
        static let codeGap: CGFloat = 7
        static let percentSize: CGFloat = 11
        /// The add rows (+ ADD OPERATION, the checklist's) and the lock line.
        static let addRowHeight: CGFloat = 24
        static let lockHeight: CGFloat = 22
        /// The action bar's DELETE and EDIT (or CANCEL) widths; NEXT, DEPLOY or
        /// the form's submit takes the rest.
        static let deleteWidth: CGFloat = 74
        static let editWidth: CGFloat = 84
        /// The forms: a field is `fieldHeight` box px tall (the small
        /// `HUDDropdown`'s, so fields and dropdowns line up), `fieldGap` apart,
        /// under its label; side by side `pairGap` apart.
        static var fieldHeight: CGFloat { HUDDropdown.Size.small.height }
        static let fieldGap: CGFloat = 7
        static let fieldLabelSize: CGFloat = 7.5
        static let fieldLabelTracking: CGFloat = 0.14
        static let fieldLabelGap: CGFloat = 4
        static let operationFieldGap: CGFloat = 3
        static let pairGap: CGFloat = 6
        /// The checklist's `HUDTaskCard` side block at the panel's width (box
        /// px): room for its state pill and the × beside it.
        static let checklistSide: CGFloat = 140
        /// The rows' entrance shift (demo px; the demo's `.st-r`).
        static let rowShift: CGFloat = 12
    }

    /// An operation row dragged in the assignment panel (demo px; the demo's
    /// `opRowDrag` and `.orow.dragging`): it follows the pointer across
    /// within `horizontal`, lifted with the `lifted` shadow (its offset down,
    /// blur and alpha) at `liftedOpacity`. The other rows make room where it
    /// would land; a row it would join as a branch shows a `ringWidth` ring.
    enum Drag {
        static let horizontal: ClosedRange<CGFloat> = -24...36
        static let lifted = (drop: CGFloat(6), blur: CGFloat(16), alpha: Float(0.55))
        static let liftedOpacity: Float = 0.94
        static let ringWidth: CGFloat = 1
        /// The lifted row stands over the rows, the ring and the corner line over it (twice this).
        static let liftDepth: CGFloat = 5
    }

    /// The open assignment's route in the assignment level (world units; the
    /// demo's `drawRoute`): a line from each operation to the one before it,
    /// `clearedWidth` once that one is cleared, else `width` and dashed
    /// `dash` in the ink at `openAlpha`; a `square` at each tag.
    enum Route {
        static let width: CGFloat = 1
        static let clearedWidth: CGFloat = 1.3
        static let dash: [NSNumber] = [2.4, 1.8]
        static let openAlpha: CGFloat = 0.5
        static let square: CGFloat = 3.2
    }

    /// The small emblem set the list, the LOCATION block and the panels use
    /// (demo px): each sector's label emblem painted once at this side and
    /// the backing scale, white and dark (`TerraLabelEmblem.Look.dark`).
    enum Emblem {
        static let smallSide: CGFloat = 34
    }

    /// An assignment pin's label plate (demo px; the demo's `.dot .lb`): it
    /// starts at `offset` from the pin, `height` tall: the code on its chip
    /// (`codePadding` either side), the title and the percent `gap` apart
    /// with `trailing` after them, and a hard shadow `shadow` down-left.
    enum PinPlate {
        static let offset = CGPoint(x: 16, y: -11)
        static let height: CGFloat = 22
        static let codePadding: CGFloat = 6
        static let gap: CGFloat = 6
        static let trailing: CGFloat = 8
        static let textSize: CGFloat = 11
        static let shadow = CGSize(width: -2, height: 2)
        /// Plates, operation tags' and label emblems' pictures land at most this many bytes
        /// per run-loop turn: a window's commit prepares new images at about
        /// 0.8 MB per ms on the main thread (measured), so a turn stays near 1 ms.
        static let landingBytes = 768 * 1024
    }

    /// An operation tag (demo px from the operation's point; the demo's
    /// `.nd` and `hexBadge`): the cap pill with its glow, the lead line, and
    /// the tag (the band over the plate) standing on `origin`, its bottom-left
    /// corner, about which it scales from `restScale` to `hoverScale`.
    enum Tag {
        static let pill = CGRect(x: -3, y: -14, width: 6, height: 13)
        /// The pill's glow (the demo's box-shadow blur), its gradient's stops
        /// across it, and its hop on hover in the country levels (`pillHop`
        /// up, highest at `pillHopPeak` of the hop's time).
        static let pillGlow: CGFloat = 8
        static let pillStops: [CGFloat] = [0, 0.35, 0.65, 1]
        static let pillHop: CGFloat = 5
        static let pillHopPeak = 0.4
        static let lead = [CGPoint(x: 0, y: -14), CGPoint(x: 8, y: -22), CGPoint(x: 22, y: -22)]
        static let leadWidth: CGFloat = 1
        static let origin = CGPoint(x: 19, y: -25)
        static let restScale: CGFloat = 0.86
        static let hoverScale: CGFloat = 0.94
        /// The band (its text `bandTextSize`, tracked, starting `bandInset` in).
        static let bandHeight: CGFloat = 9
        static let bandTextSize: CGFloat = 6
        static let bandTracking: CGFloat = 0.1
        static let bandInset: CGFloat = 26
        /// The plate: the code at `codeSize` between the two insets, a fine
        /// dot texture (`dotRadius` every `dotPitch`) and a soft shadow
        /// `shadowDrop` down with a `shadowBlur` blur.
        static let plateHeight: CGFloat = 26
        static let codeSize: CGFloat = 16
        static let plateInsets = (leading: CGFloat(27), trailing: CGFloat(10))
        static let dotPitch: CGFloat = 3
        static let dotRadius: CGFloat = 1
        static let shadowDrop: CGFloat = 4
        static let shadowBlur: CGFloat = 10
        /// The hex badge, drawn in its `badgeBox` and shown `badgeSize` with
        /// its left edge `badgeLeft` from the plate's, centred on it: the
        /// outline (`badgeRing`, or `badgeFineRing` on the theme colour's
        /// gradient), the progress hexagon filled from the bottom, the
        /// overdue mark and the on-time glyph.
        static let badgeBox = CGSize(width: 44, height: 50)
        static let badgeSize = CGSize(width: 26, height: 30)
        static let badgeLeft: CGFloat = -7
        static let badgeOutline = [CGPoint(x: 22, y: 2), CGPoint(x: 41, y: 13), CGPoint(x: 41, y: 37), CGPoint(x: 22, y: 48),
                                   CGPoint(x: 3, y: 37), CGPoint(x: 3, y: 13)]
        static let badgeInner = [CGPoint(x: 22, y: 9), CGPoint(x: 35, y: 16.5), CGPoint(x: 35, y: 33.5), CGPoint(x: 22, y: 41),
                                 CGPoint(x: 9, y: 33.5), CGPoint(x: 9, y: 16.5)]
        static let badgeGlyph = [[CGPoint(x: 22, y: 12), CGPoint(x: 26, y: 19), CGPoint(x: 18, y: 19)],
                                 [CGPoint(x: 14, y: 24), CGPoint(x: 18, y: 31), CGPoint(x: 10, y: 31)],
                                 [CGPoint(x: 30, y: 24), CGPoint(x: 34, y: 31), CGPoint(x: 26, y: 31)]]
        static let badgeStem = CGRect(x: 21, y: 21, width: 2, height: 16)
        static let badgeRing: CGFloat = 3
        static let badgeFineRing: CGFloat = 1.5
        static let badgeInnerRing: CGFloat = 1
        static let badgeMarkSize: CGFloat = 20
        /// The selected tag's corner marks (the demo's `.nd.sel`): this long
        /// and wide, standing out from the tag at rest by `selectionOutset`:
        /// its width on the left, its height on the other sides.
        static let selectionMark: CGFloat = 8
        static let selectionWidth: CGFloat = 2
        static let selectionOutset = CGSize(width: 12, height: 4)
    }

    /// The mist around the open country (the demo's `mistPx`), on the fog
    /// grid: the clearing's field is blurred (Gaussian, sigma `blur` grid px)
    /// and warped as the clouds are; alpha is a smooth step over `threshold`
    /// of the field plus the weighted noise, at most `maximumAlpha`. Over the
    /// last `reliefEdgeBand` world units inside the relief's edge it thickens
    /// to full and stays full beyond, so the edge never shows through it.
    enum Mist {
        static let blur: Float = 12
        static let threshold: ClosedRange<Float> = 0.16...0.9
        static let noiseWeight: Float = 0.3
        static let fineWeight: Float = 0.34
        static let maximumAlpha: Float = 0.95
        static let reliefEdgeBand: CGFloat = 48
    }

    /// The country view's slab (DESIGN §5; the demo's `drawSlab`), in world
    /// units before the enlargement, which divides them, so they keep their
    /// size on the enlarged slab.
    enum Slab {
        /// The gradient fill is dropped this far under the border, its shadow twice as far.
        static let drop: CGFloat = 5
        /// The light bevel under the border: its offset and line.
        static let bevelOffset: CGFloat = 1.9
        static let bevelWidth: CGFloat = 1.3
        /// The border: the nation colour mixed toward white by `edgeTints.side`
        /// on the left and right edges and `edgeTints.lower` on the lower ones,
        /// and darkened to `edgeShade` on the upper ones.
        static let edgeWidth: CGFloat = 2.2
        static let edgeTints = (side: CGFloat(0.08), lower: CGFloat(0.22))
        static let edgeShade: CGFloat = 0.78
        /// The relief texture: the sector's box with `reliefPadding` around it,
        /// in grey, darkened by `reliefFloor` levels and scaled by `reliefGain`
        /// (the demo's build step), screened over the fill at `reliefAlpha`.
        static let reliefPadding: CGFloat = 6
        static let reliefFloor: Float = 60
        static let reliefGain: Float = 0.3
        static let reliefAlpha: CGFloat = 0.45
        /// Aegir: the bevel ring's offset and the oval's tint.
        static let seaBevelOffset: CGFloat = 1.8
        static let seaEdgeTint: CGFloat = 0.2
    }

    /// The country view's decoration (DESIGN §2 item 2; the demo's
    /// `drawDeco`), in demo px at the country's zoom unless a share. The
    /// random draws follow the demo's order, so each country's layout matches it.
    enum Decoration {
        /// The image reaches `padding` (or `paddingShare` of the box's longer
        /// side) beyond the box at the sides, `topShare` of it above and below.
        static let padding: CGFloat = 330
        static let paddingShare: CGFloat = 0.9
        static let topShare: CGFloat = 0.75
        /// The faint dot grid, fading out from `fadeInner` of the box's half
        /// size to the image's half size.
        static let dotPitch: CGFloat = 11
        static let dotSize: CGFloat = 1.2
        static let fadeInner: CGFloat = 0.6
        /// The two long lines, as shares of the padding from the box's corners
        /// (start x, start y, end x, end y), and the ring `ringGap` outside the box.
        static let firstLine: [CGFloat] = [0.7, 0.3, 0.5, 0.4]
        static let secondLine: [CGFloat] = [0.6, 0.4, 0.4, 0.5]
        static let ringGap: CGFloat = 70
        /// The node network: `nodeCount` plus up to `nodeExtra` square nodes of
        /// `nodeSize`, each `nodeReach` (plus up to `nodeReachRandom`) beyond
        /// the box, their angles jittered by `nodeJitter` radians; the loop
        /// skips the line after the node at `loopGapShare` of them.
        static let nodeCount = 6
        static let nodeExtra = 2
        static let nodeSize: CGFloat = 10
        static let nodeOutline: CGFloat = 0.9
        static let nodeReach = CGSize(width: 48, height: 40)
        static let nodeReachRandom = CGSize(width: 26, height: 22)
        static let nodeJitter: CGFloat = 0.35
        static let loopGapShare: CGFloat = 0.6
        static let loopWidth: CGFloat = 0.8
        /// The node icon: three bars and a stem (half size, bar height, the middle bar's offset, the lower bar's offset).
        static let iconHalf: CGFloat = 2.6
        static let iconBar: CGFloat = 1.1
        static let iconMiddle: CGFloat = 0.55
        static let iconLower: CGFloat = 1.5
        /// Node codes: the sector's code, a separator and a number in `codeNumbers`, beside the node.
        static let codeSize: CGFloat = 6.5
        static let codeOffsets = (right: CGFloat(8), left: CGFloat(-34))
        static let codeNumbers = 100..<1000
        static let codeSeparator = "~"
        /// Short connectors from border corners to small nodes.
        static let connectorCount = 4
        static let connectorLength: CGFloat = 26
        static let connectorRandom: CGFloat = 30
        static let connectorWidth: CGFloat = 0.9
        /// The dot matrix: columns, rows, pitch, dot radius, the share left out,
        /// and its spot (shares of the padding left of the box and of the box's height above its bottom).
        static let matrixColumns = 8
        static let matrixRows = 6
        static let matrixPitch: CGFloat = 10
        static let matrixDot: CGFloat = 1.3
        static let matrixGaps = 0.12
        static let matrixSpot = CGPoint(x: 0.5, y: 0.25)
        /// The mosaics: a walk of `length` steps on a grid of `tile`,
        /// `heights` tiles high plus 0 to `heightSpread - 1` more (two or
        /// three), turning with chance `turnChance`; `strayShare` of the length
        /// in tiles beside it and `looseTiles` loose ones in the rows
        /// `looseRows` plus 0 to `looseSpread - 1`; greys wandering by
        /// `toneStep` within `toneRange` from `toneStart`.
        static let mosaicTurnChance = 0.3
        static let mosaicStrayShare: CGFloat = 0.35
        static let mosaicLooseTiles = 5
        static let mosaicLooseRows = (above: -3, below: 4)
        static let mosaicToneStart: CGFloat = 150
        static let mosaicToneStep: CGFloat = 60
        static let mosaicToneRange: ClosedRange<CGFloat> = 70...225
        static let mosaicHeights = 2
        static let mosaicHeightSpread = 2
        static let mosaicLooseSpread = 2
        /// Under the box (offset from its centre and bottom), and left of it (a share of the padding, and an offset up from its centre).
        static let lowerMosaic = (x: CGFloat(-80), y: CGFloat(26), length: 20, tile: CGFloat(7))
        static let leftMosaic = (padding: CGFloat(0.6), y: CGFloat(-10), length: 12, tile: CGFloat(6))
        /// By the emblem's spot (shares of the emblem's size).
        static let emblemMosaic = (x: CGFloat(0.05), y: CGFloat(0.86), length: 13, tile: CGFloat(7))
        /// The hatched band over the box's upper left (a share of the padding, and its height above the box).
        static let band = CGRect(x: 0.45, y: 26, width: 110, height: 16)
        /// Crosses around the country, `crossReach` plus up to `crossRandom`
        /// beyond the box's half size, squashed by `crossSquash` vertically.
        static let crossCount = 8
        static let crossSize: CGFloat = 14
        static let crossReach: CGFloat = 70
        static let crossRandom: CGFloat = 130
        static let crossSquash: CGFloat = 0.8
        /// The barcode: bars `barPitch` apart, 1 to `barWidths` wide, `barHeight` high, from its spot by the box's lower right.
        static let barCount = 22
        static let barPitch: CGFloat = 5
        static let barWidths = 3
        static let barHeight: CGFloat = 12
        static let barSpot = CGPoint(x: -40, y: 46)
        /// The authorisation key and its number (`keyDigits` digits), at `keySpot` of the padding under the box.
        static let keySize: CGFloat = 8
        static let keyLine: CGFloat = 11
        static let keySpot: CGFloat = 0.55
        static let keyDigits = 8
        /// The emblem's spot: `emblemShare` of the box's height within
        /// `emblemSize`, moved in by `emblemOffset` of its size from the box's upper right.
        static let emblemSize: ClosedRange<CGFloat> = 150...260
        static let emblemShare: CGFloat = 0.9
        static let emblemOffset = CGPoint(x: 0.42, y: 0.22)
        /// Striped hexagons, never overlapping (`hexGap` apart): near the
        /// emblem (`emblemHexes`, its lower part) and around the country
        /// (`aroundHexes`, `hexReach` plus up to `hexReachRandom` beyond the box's half size, squashed by `hexSquash`).
        static let emblemHexes = (count: 3, tries: 20, radius: CGFloat(16), random: CGFloat(12))
        static let emblemHexSpot = CGRect(x: 0.15, y: 0.65, width: 0.7, height: 0.35)
        static let aroundHexes = (count: 5, tries: 30, radius: CGFloat(14), random: CGFloat(12))
        static let hexReach: CGFloat = 20
        static let hexReachRandom: CGFloat = 60
        static let hexSquash: CGFloat = 0.85
        static let hexGap: CGFloat = 6
        static let hexOutline: CGFloat = 0.8
        /// The white mist under the emblem's lower half: its centre and radius (shares of the emblem's size) and its stops.
        static let puffCentre = CGPoint(x: 0.55, y: 1.02)
        static let puffRadius: CGFloat = 0.62
        static let puffStops: [(location: CGFloat, alpha: CGFloat)] = [(0, 0.92), (0.6, 0.55), (1, 0)]
        /// Line widths: the long lines, the crosses and the connectors' default.
        static let lineWidth: CGFloat = 1
    }

    /// The Terra intro's loader (demo px; the loader is centred on the disc).
    /// The CRT line shows fully at `crtShowShare` of its run, then fades; the
    /// caption takes `captionShare` of the plate's width. The scan line is in
    /// world units: `scanHeight` high, running `scanOverrun` past each side.
    enum Intro {
        static let crtWidth: CGFloat = 560, crtHeight: CGFloat = 2
        static let crtShowShare: Double = 0.55
        static let plateBorder: CGFloat = 1
        static let captionShare: CGFloat = 0.75
        static let scanHeight: CGFloat = 3, scanOverrun: CGFloat = 40
        static let scanFadeShare: Double = 0.9
        static let loader = CGSize(width: 330, height: 96)
        static let bars = CGRect(x: 70, y: 4, width: 190, height: 36)
        static let bracketWidth: CGFloat = 14, bracketHeight: CGFloat = 42, bracketInset: CGFloat = 50, bracketLine: CGFloat = 1.5
        static let plate = CGRect(x: 62, y: 54, width: 206, height: 22)
        static let ticks = CGRect(x: 62, y: 82, width: 206, height: 5)
        static let tickPitch: CGFloat = 7, tickWidth: CGFloat = 1.5
        static let stripePitch: CGFloat = 19, stripeWidth: CGFloat = 2
        /// The stripes' slope from the horizontal, in degrees; they run from
        /// top left to bottom right (the demo's 60 degree gradient).
        static let stripeAngle: CGFloat = 60
        /// The bars fade into the cover over this share of their width at each end.
        static let barsFadeShare: CGFloat = 0.2
        static let caption: CGFloat = 92
        static let plateSize: CGFloat = 9, captionSize: CGFloat = 6.5, countSize: CGFloat = 7.5
        static let plateTracking: CGFloat = 0.3, captionTracking: CGFloat = 0.2
        static let countSteps = 10
    }

    /// The focus bar at the top of the disc while an operation's focus
    /// session runs (demo px unless noted; the demo's `#focus`): `width`
    /// wide, centred on the disc, its top `top` box px into the box (it
    /// stands in the header's band, its bottom just over the list's top as
    /// in the demo), padded `inset` at the sides. The top row (`topRowTop`
    /// down): OPERATION, the code on its plate (`plateHeight` tall, its text
    /// `plateSize`, padded `platePadding`), the title (at most `titleWidth`)
    /// `topGap` apart, the chip at the right. The middle row (`midTop` below,
    /// `midHeight` tall, `midBottom` above the rule): two skewed marks
    /// (`mark`, skewed `markSkew` degrees, ring `markRing`, `markGap`
    /// apart), the digits (`digitsSize`, at least `digitsWidth` wide), the
    /// voice waveform `midGap` after them. The bottom row (`bottomTop` below
    /// the rule, `bottomBottom` above the edge): the step key and text
    /// (`stepKeySize`, `stepSize` on a line `stepLineHeight` times its size,
    /// `stepGap` apart), STEP COMPLETE and END `bottomGap` apart. The rule
    /// above the bottom row and the plate's border are `hairline` box px.
    /// The list dims to `listDim` meanwhile.
    enum Focus {
        static let top: CGFloat = 8
        static let width: CGFloat = 520
        static let inset: CGFloat = 10
        static let topRowTop: CGFloat = 7
        static let topGap: CGFloat = 7
        static let keySize: CGFloat = 7.5
        static let keyTracking: CGFloat = 0.16
        static let plateHeight: CGFloat = 13
        static let plateSize: CGFloat = 8.5
        static let plateTracking: CGFloat = 0.06
        static let platePadding: CGFloat = 4
        static let titleWidth: CGFloat = 220
        static let midTop: CGFloat = 3
        static let midHeight: CGFloat = 34
        static let midBottom: CGFloat = 6
        static let midGap: CGFloat = 10
        static let mark = CGSize(width: 8, height: 18)
        static let markSkew: CGFloat = 18
        static let markRing: CGFloat = 1.5
        static let markGap: CGFloat = 2
        /// The skewed marks before the digits.
        static let markCount = 2
        static let digitsSize: CGFloat = 28
        static let digitsWidth: CGFloat = 108
        static let bottomTop: CGFloat = 6
        static let bottomBottom: CGFloat = 7
        static let bottomGap: CGFloat = 6
        static let stepKeySize: CGFloat = 7.5
        static let stepKeyTracking: CGFloat = 0.14
        static let stepSize: CGFloat = 10
        static let stepLineHeight: CGFloat = 1.2
        static let stepGap: CGFloat = 6
        static let hairline: CGFloat = 1
        /// The bar's drop shadow (box px; the demo's 0 8px 20px).
        static let shadowOffset = CGSize(width: 0, height: 8)
        static let shadowRadius: CGFloat = 10
        static let listDim: CGFloat = 0.25
        /// The voice waveform beside the digits (the demo's `#wave`, a 700 x
        /// 68 canvas drawn at the track's size, in its units): a bar every
        /// `waveStep`, `waveBar` wide, centred on the middle line and at
        /// least `waveFloor` tall. A bar's height is the carrier (half
        /// `waveCarrier` high) plus noise, times `wavePeak`, plus the noise
        /// times `waveNoise`; the hump that scales it has the spread
        /// `waveSpread` and sways `waveSway` either side of the middle. The
        /// carrier's phase steps `waveColumnPhase` from one bar to the next
        /// (the demo's x × 0.12) and runs `waveCycles` times in one bar's
        /// loop of `waveFrames` heights; the hump's outline is drawn through
        /// `waveHumpSamples` points; `waveSeed` seeds the noise.
        static let waveCanvas = CGSize(width: 700, height: 68)
        static let waveStep: CGFloat = 3
        static let waveBar: CGFloat = 1.6
        static let waveFloor: CGFloat = 1
        static let waveCarrier: CGFloat = 0.5
        static let wavePeak: CGFloat = 50
        static let waveNoise: CGFloat = 4
        static let waveSpread: CGFloat = 70
        static let waveSway: CGFloat = 150
        static let waveColumnPhase: CGFloat = 0.36
        static let waveCycles = 7
        static let waveFrames = 122
        static let waveHumpSamples = 160
        static let waveSeed: UInt32 = 0x46_4C_4B_31
    }
}

/// Map & Operation's timings, defined once. Each is zero under Reduce Motion,
/// as `HUDDuration`'s are (`resolved`).
enum MapOperationDuration {
    /// Pictures hidden on the main thread are let go of on a worker this
    /// long after (well after the commit that dropped them).
    static let pictureRelease: TimeInterval = 0.5
    static let flyTo: TimeInterval = 0.9
    static let sectorFly: TimeInterval = 1.3
    /// The player's ground rings.
    static let groundRing: TimeInterval = 2.4
    static let groundRingOffset: TimeInterval = 1.2
    /// The Terra intro, from its start: the loader, its fill, the second line,
    /// the relief build with its scan line, the outlines, the marks and the end.
    static let introLoader: TimeInterval = 0.38
    static let introFill: TimeInterval = 0.95
    static let introCommence: TimeInterval = 1.15
    static let introReveal: TimeInterval = 1.6
    static let introBuild: TimeInterval = 1.3
    static let introOutlines: TimeInterval = 2.3
    static let introOutlineFade: TimeInterval = 0.6
    static let introMarks: TimeInterval = 2.7
    static let introCoverFade: TimeInterval = 0.35
    static let introEnd: TimeInterval = 3.5
    /// The CRT line's whole run (the demo's `crt`), and one step of the loader's stripes.
    static let introCRT: TimeInterval = 0.5
    static let introStripeTravel: TimeInterval = 1
    /// The clouds break apart over a newly held sector, or grow back for a new cycle.
    static let fogDissolve: TimeInterval = 2
    /// The country view: the camera flies in (and untilts) over `countryFly`;
    /// the mist, the decoration and the light well fade in, and the map edge
    /// out, over `countryFade` (and back on the way out); the outlines, the
    /// ground's names and the labels over `countryOutlineFade`.
    static let countryFly: TimeInterval = 1
    static let countryFade: TimeInterval = 0.7
    static let countryOutlineFade: TimeInterval = 0.5
    /// An operation tag's cap pill hops on hover in the country levels.
    static let pillHop: TimeInterval = 0.5
    /// The assignment list's fold: the cards slide out over `cardOut`, each
    /// `cardOutStep` after the one above, and back in over `cardIn`,
    /// `cardInStep` apart (the demo's `acOut` and `.st`).
    static let cardOut: TimeInterval = 0.32
    static let cardOutStep: TimeInterval = 0.045
    static let cardIn: TimeInterval = 0.4
    static let cardInStep: TimeInterval = 0.06
    /// Wheel, pinch and key steps send no end event: a gesture ends once
    /// input pauses this long (the map's camera is then committed, and a
    /// wheel gesture that began over the card window stops scrolling it).
    static let gesturePause: TimeInterval = 0.18
    /// The list column and the LOCATION block fade over `listFade` and slide
    /// over `listSlide` as a panel opens or closes (the demo's `#left` transition).
    static let listFade: TimeInterval = 0.3
    static let listSlide: TimeInterval = 0.4
    /// The side panel slides in from the right over `panelSlide` and fades
    /// over `panelFade` (the demo's `#panel.on`); its rows come in one after
    /// another, `rowStep` apart, from `MapOperationMetric.Panel` `rowShift`
    /// (`.st-r`); the route framing flies over `panelFrame`.
    static let panelSlide: TimeInterval = 0.5
    static let panelFade: TimeInterval = 0.3
    static let panelFrame: TimeInterval = 0.7
    static let rowStep: TimeInterval = 0.04
    /// The focus bar's waveform (D77): one height every `waveFrame` (the
    /// demo's 30 Hz readout), and the hump's sway there and back over
    /// `waveSway` (the demo's sin(ph × 0.4) at ph += 0.12 a frame). It never
    /// plays under Reduce Motion.
    static let waveFrame: TimeInterval = 1.0 / 30
    static let waveSway: TimeInterval = 2 * .pi / (0.4 * 0.12 / waveFrame)

    static func resolved(_ value: TimeInterval, reduceMotion: Bool) -> TimeInterval { reduceMotion ? 0 : value }
}

/// Terra map content colours, fixed in both themes (the map stays dark): the
/// geography inks, the held wash and edge shadow, Aegir's sea, the pick
/// banner's plate, the intro's lines and the clouds. Nation colours come from `Terra.bin`;
/// pins keep `WorldMapPinArtwork`'s colours.
enum MapOperationPalette {
    static let landInk = HUDColor.white(0.94)
    /// A locked sector's name and emblem on the wider map: slightly grey
    /// beside the held ones' white (the owner's choice, 2026-11-16), the
    /// dark Theme's ink since the labels stand on the always-dark map (D23).
    static let lockedLabelInk = HUDTheme.dark.tabText
    static let seaInk = HUDColor.rgb(0xB9DEF8, 0.96)
    static let unknownInk = HUDColor.rgb(0xF44A4C, 0.96)
    /// A held sector's light wash (DESIGN §5: `HUDColor.white` at low alpha;
    /// the alpha brings it near the demo's grey wash on the dark relief).
    static let heldWash = HUDColor.white(0.09)
    /// The thin black line under a held sector's outline.
    static let edgeShadow = HUDColor.black(0.62)
    static let seaGlowCentre = HUDColor.rgb(0x50A0DC, 0.46)
    static let seaGlowEdge = HUDColor.rgb(0x124078, 0.3)
    static let seaRing = HUDColor.rgb(0xAFDCFA, 0.38)
    static let seaBadge = HUDColor.rgb(0x16466E)
    static let seaBadgeText = HUDColor.rgb(0xD6EBFA)
    static let pickBanner = HUDColor.nearBlack.copy(alpha: 0.9)
    /// The focus bar's plate and its shadow (the demo's `#focus`).
    static let focusPlate = HUDColor.nearBlack.copy(alpha: 0.93)!
    static let focusShadow = HUDColor.black(0.6)
    /// The waveform's bars: white beyond the session's progress, the theme
    /// colour up to it (the demo's `hud('white', .75)` and `hud('yellow', .85)`).
    static let focusWave = HUDColor.white(0.75)
    static var focusWaveLit: CGColor { HUDColor.yellow.copy(alpha: 0.85)! }
    static let introPlateBorder = HUDColor.white(0.7)
    static let introStripes = HUDColor.white(0.85)
    static let introTicks = HUDColor.white(0.55)
    static let introScan = HUDColor.white(0.9)

    /// The clouds' fixed greys, in levels of 255 (the demo's `renderFog`):
    /// `base` plus the north-west light, the coarse and fine noise, darker by
    /// `edgeDarken` where the cloud thins, kept within `range`; green and
    /// blue are lifted a little, so the cloud reads cool.
    enum Cloud {
        static let base: Float = 200
        static let light: Float = 290
        static let noise: Float = 60
        static let fine: Float = 46
        static let edgeDarken: Float = 20
        static let range: ClosedRange<Float> = 112...246
        static let greenLift: Float = 1
        static let blueLift: Float = 5
    }

    /// The light well beyond the country view's mist (the demo's `--map-well-light`).
    static let countryWell = HUDColor.rgb(0xDFE1E3)

    /// The map edge's floor: the demo's near-black `--map-well`, solid, so a
    /// black step hides the relief and reads darker than its deepest sea (the
    /// HUD's own well, `WorldMapCanvas.well`, is a lighter grey than that sea);
    /// and its grid lines (the demo's rgba(225, 230, 235)), whose alpha comes
    /// from `MapOperationMetric.Edge`.
    static let edgeFloor = HUDColor.rgb(0x070808)
    static let edgeGrid = HUDColor.rgb(0xE1E6EB)

    /// The mist's fixed greys, as `Cloud` (the demo's `mistPx`).
    enum Mist {
        static let base: Float = 226
        static let light: Float = 70
        static let noise: Float = 18
        static let fine: Float = 20
        static let range: ClosedRange<Float> = 186...248
        static let greenLift: Float = 1
        static let blueLift: Float = 3
    }

    /// The slab: its shadow, the gradient fill (black at the top to light grey
    /// at the bottom; Aegir deep blue to light blue), and the bevel.
    static let slabShadow = HUDColor.black(0.14)
    static let slabFill: [(location: CGFloat, colour: CGColor)] = [
        (0, HUDColor.rgb(0x08090A, 0.98)), (0.48, HUDColor.rgb(0x1A1B1E, 0.96)), (0.78, HUDColor.rgb(0x54565A, 0.92)), (1, HUDColor.rgb(0xC4C6CA, 0.82))
    ]
    static let seaSlabFill: [(location: CGFloat, colour: CGColor)] = [
        (0, HUDColor.rgb(0x061424, 0.97)), (0.5, HUDColor.rgb(0x18385A, 0.92)), (1, HUDColor.rgb(0x96BEDC, 0.62))
    ]
    static let slabBevel = HUDColor.white(0.88)
    static let seaBevel = HUDColor.white(0.85)

    /// The decoration's neutral greys and whites (the demo's `drawDeco`):
    /// its ink at the alphas it uses, the dot grid, the nodes' fill, the
    /// hexagons, the barcode, the key, the mosaics' alpha, the puff and the emblem.
    enum Decoration {
        static func ink(_ alpha: CGFloat) -> CGColor { HUDColor.rgb(0x5C5E62, alpha) }
        static let faint: CGFloat = 0.26
        static let loop: CGFloat = 0.42
        static let link: CGFloat = 0.5
        static let connector: CGFloat = 0.55
        static let cross: CGFloat = 0.65
        static let matrix: CGFloat = 0.7
        static let nodeLine: CGFloat = 0.8
        static let nodeInk: CGFloat = 0.85
        static let dots = HUDColor.rgb(0x6E7074, 0.38)
        static let nodeFill = HUDColor.rgb(0xF0F1F2, 0.95)
        static let hexOutline = HUDColor.rgb(0x787A7E, 0.6)
        static let barcode = HUDColor.rgb(0x323234, 0.75)
        static let key = HUDColor.rgb(0x606266, 0.9)
        /// A mosaic tile's grey `v` is (v, v + 2, v + 5) at `mosaicAlpha`.
        static let mosaicLifts: (green: CGFloat, blue: CGFloat) = (2, 5)
        static let mosaicAlpha: CGFloat = 0.82
        static let puff = HUDColor.rgb(0xECEDEF)
        /// The emblem's grey at one alpha all over (no fade, D68): the demo fade's strongest stop.
        static let emblem = HUDColor.rgb(0x2C2E32, 0.9)
    }

    /// The country view's marks: an assignment pin's label plate and its hard
    /// shadow; an operation tag's pill highlight and shade, its plate's dot
    /// texture and soft shadow, and the overdue badge's fill (the red's share
    /// in black). The rest are `HUDTheme.dark` and `HUDColor` tokens.
    enum Marks {
        static let pinPlate = HUDColor.nearBlack.copy(alpha: 0.88)!
        static let pinPlateShadow = HUDColor.black(0.6)
        static let pillHighlight = HUDColor.white(0.25)
        static let pillShade = HUDColor.black(0.35)
        static let plateDots = HUDColor.black(0.08)
        static let plateShadow = HUDColor.black(0.45)
        static let overdueBadgeTint: CGFloat = 0.18
    }
}

// MARK: Earth (DESIGN §2 "Pins are time zones", §7)

extension MapOperationRules {
    /// The Earth map's clocks, their meeting window and its day and night
    /// (the demo's `cityState`, `renderStrip`, `sunPos` and `drawNight`).
    enum Earth {
        /// The clock list's cap (D48): the most that fit above the meeting window with ADD CLOCK under them.
        static let maximumClocks = 7
        /// A clock's state by its local hour: in work hours, awake, else asleep.
        static let workHours = 9..<18
        static let awakeHours = 7..<23
        /// The meeting window's cells (this computer's hours), a label every
        /// `hourLabelStep` hours, each cell read `meetingSample` into its hour;
        /// a drag previews in `previewStep`s from now.
        static let meetingHours = 24
        static let hourLabelStep = 3
        static let meetingSample: TimeInterval = 30 * 60
        static let previewStep: TimeInterval = 15 * 60
        /// The night bands: the terminator, then the civil, nautical and
        /// astronomical twilight lines (degrees below the horizon); the
        /// terminator is sampled every `terminatorStep` degrees of longitude
        /// at most, and at least `terminatorSamples` times across the disc.
        static let nightBandDegrees: [Double] = [0, 6, 12, 18]
        static let terminatorStep: Double = 3
        static let terminatorSamples: Double = 120
        /// Beyond the disc the night is mapped for a gesture until the next
        /// settle (a drag, a zoom-out): one disc width each side, sampled
        /// `nightMarginCoarsening` times coarser than the disc (at most
        /// `terminatorStep`), then as far as the widest zoom shows around a
        /// point of the disc every `nightReachStep` degrees.
        static let nightMarginCoarsening: Double = 3
        static let nightReachStep: Double = 6
        /// The sun (the demo's `sunPos`): its declination swings by the axial
        /// tilt over the year, lowest `solsticeLeadDays` before the year
        /// starts; it stands over longitude 0 at 12:00 UTC and moves 15
        /// degrees an hour. A tilt below `minimumTilt` (an equinox) counts as it.
        static let axialTilt: Double = 23.44
        static let daysPerYear: Double = 365
        static let solsticeLeadDays: Double = 10
        static let noonHour: Double = 12
        static let degreesPerHour: Double = 15
        static let minimumTilt: Double = 1e-4
        static let secondsPerHour: TimeInterval = 3600
        static let secondsPerDay: TimeInterval = 86_400
        /// The world's degree spans (`EarthPlace`'s projection): longitude
        /// runs a full turn, a half turn either side of 0, and latitude to
        /// the poles, a half turn from one to the other.
        static let fullTurn: Double = 360
        static let halfTurn: Double = 180
        static let poleLatitude: Double = 90
        /// A zone with neither a city nor a `zone.tab` place stands at its
        /// offset's longitude: one degree per this many seconds of offset.
        static let secondsPerDegree: Double = 240
        /// The days of each month the city data's offset check samples (the generator and the test).
        static let checkDays = [1, 15]
    }
}

extension MapOperationMetric {
    /// The Earth page (demo px unless noted; the demo's `#clocks`, `#tzs`,
    /// `.city .cl` and `drawNight`): the clock column's rows `rowHeight` tall
    /// and `rowGap` apart with ADD CLOCK `addGap` below them, its city menu
    /// `menuGap` right of the column; the meeting window at `meetingFrame`
    /// (its height follows the rows), its parts; a pin's clock plate at
    /// `plateOffset` from the pin, flipped to the pin's left past
    /// `plateFlipX` of the demo's disc (`plateFlipShare` of its width); the sun's mark, and the
    /// terminator's width and dash in screen px.
    enum Earth {
        static let rowHeight: CGFloat = 38
        static let rowGap: CGFloat = 4
        static let addGap: CGFloat = 6
        static let menuGap: CGFloat = 10
        static let timeSize: CGFloat = 19
        static let secondsSize: CGFloat = 8
        static let secondsGap: CGFloat = 1
        static let meetingFrame = CGRect(x: 198, y: 560, width: 454, height: 0)
        static let meetingPadding = CGSize(width: 9, height: 7)
        static let meetingHeaderSize: CGFloat = 8
        static let meetingHeaderTracking: CGFloat = 0.16
        static let meetingHeaderGap: CGFloat = 5
        static let meetingChipGap: CGFloat = 6
        static let meetingNameColumn: CGFloat = 62
        static let meetingNameSize: CGFloat = 7
        static let meetingNameTracking: CGFloat = 0.06
        static let meetingRowHeight: CGFloat = 12
        static let meetingHourRow: CGFloat = 10
        static let meetingHourSize: CGFloat = 6.5
        static let meetingCellGap: CGFloat = 1
        static let meetingOverlapLine: CGFloat = 2
        static let cursorWidth: CGFloat = 1.5
        /// The meeting plate's border, the overlap boxes' and the plates' state chip rings.
        static let ringWidth: CGFloat = 1
        static let plateOffset = CGPoint(x: 16, y: -20)
        static let platePadding: CGFloat = 4
        static let plateLineGap: CGFloat = 1
        static let plateChipGap: CGFloat = 4
        static let plateNameSize: CGFloat = 9.5
        static let plateNameTracking: CGFloat = 0.06
        static let plateTimeSize: CGFloat = 17
        static let plateSmallSize: CGFloat = 6.5
        static let plateSmallTracking: CGFloat = 0.08
        static let plateChipHeight: CGFloat = 16
        static let plateChipSize: CGFloat = 8.5
        static let plateChipPadding: CGFloat = 6
        static let plateFlipX: CGFloat = 640
        static var plateFlipShare: CGFloat { plateFlipX / MapOperationMetric.demoDisc }
        static let sunRadius: CGFloat = 4
        static let sunDot: CGFloat = 2
        static let sunLine: CGFloat = 0.7
        static let terminatorWidth: CGFloat = 0.6
        static let terminatorDash: [NSNumber] = [3, 2]
        static let bandAlphas: [CGFloat] = [0.22, 0.17, 0.15, 0.16]
        static let terminatorAlpha: CGFloat = 0.7
        /// The zoom column on the right of the input circle (D51), in v1.2.0's map units (`WorldMapCanvas.v1`).
        static let zoomColumn = CGPoint(x: 403, y: 223)
    }
}

extension MapOperationPalette {
    /// The Earth page's fixed colours (the map stays dark, D23): the night
    /// (the demo's `--map-night`), the meeting window's plate and ring, and
    /// the overlap box's alphas over the theme colour.
    enum Earth {
        static let night = HUDColor.rgb(0x020306)
        /// Opaque, not the demo's 90%: the bright clock plates passing under
        /// the window would show through it as ghost text in the grid.
        static let meetingPlate = HUDColor.nearBlack
        static let meetingRing = HUDTheme.dark.separator
        static let overlapFill: CGFloat = 0.08
        static let overlapRing: CGFloat = 0.4
    }
}
