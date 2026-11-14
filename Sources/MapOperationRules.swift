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
    /// The country view fits a sector into this share of the centre backdrop
    /// (`HUDCentreBackdrop`; the demo's 430 x 380 of its 850 disc).
    static let countryViewFitShare = CGSize(width: 430.0 / 850, height: 380.0 / 850)
    static var countryViewFit: CGSize {
        CGSize(width: countryViewFitShare.width * HUDCentreBackdrop.frame.width,
               height: countryViewFitShare.height * HUDCentreBackdrop.frame.height)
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
    /// in place, comes out below its parent.
    static let branchShift: CGFloat = 22
    static let unbranchShift: CGFloat = 16
    static let unbranchFraction: CGFloat = 0.4

    /// How much larger a sector is drawn in the country view (1 for the sea).
    static func enlargement(of sector: TerraSector) -> CGFloat {
        guard sector.kind == .land else { return 1 }
        return min(maximumEnlargement, max(1, (enlargementReferenceCells / CGFloat(max(1, sector.cellCount))).squareRoot()))
    }

    /// Points per world unit when the enlarged sector is fitted into the country view.
    static func countryViewScale(of sector: TerraSector) -> CGFloat {
        let factor = enlargement(of: sector), fit = countryViewFit
        let width = sector.bounds.width * factor + countryViewMargin, height = sector.bounds.height * factor + countryViewMargin
        return min(countryViewScale.upperBound, max(countryViewScale.lowerBound, min(fit.width / width, fit.height / height)))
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
        /// World units of the floor that may show beyond the land and Aegir.
        static let edgeMargin: CGFloat = 54
        /// A sector is framed to this size (demo px) after a start or unlock,
        /// and on a held sector's open, within `sectorZoom`.
        static let sectorFit = CGSize(width: 380, height: 300)
        static let sectorZoom: ClosedRange<CGFloat> = 0.7...1.5
        /// A reopened map shows its home sector's centre at this zoom.
        static let homeZoom: CGFloat = 1
        /// A fly-to is sampled this many steps along its path, for the marks'
        /// scales and the names' cover; a name's crossing of a cover's edge
        /// is then found by halving its step `flightCrossingHalvings` times.
        static let flightScaleSteps = 6
        static let flightCrossingHalvings = 8
    }

    /// Nation, city and geography labels (demo px at their zoom-1 size).
    enum Label {
        /// Labels grow and shrink with the zoom within this range.
        static let scaleRange: ClosedRange<CGFloat> = 0.3...3.4
        static let nameSize: CGFloat = 19
        static let lockedNameSize: CGFloat = 13
        static let cityNameSize: CGFloat = 12
        static let nameTracking: CGFloat = 0.02
        static let lockedOpacity: Float = 0.88
        /// The hard shadow, down-left.
        static let nameShadow = CGSize(width: -3, height: 3)
        static let smallShadow = CGSize(width: -2, height: 2)
        /// The tag and status chips (`HUDChip`) are scaled to these heights.
        static let badgeHeight: CGFloat = 12
        static let cityBadgeHeight: CGFloat = 10
        static let badgeGap: CGFloat = 5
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
    /// The veil over Terra behind the module header (the demo's `#horizon`,
    /// drawn over the map and its marks): `WorldMapSurface.headerScrim` from
    /// `headerVeilAlpha` at the top to `headerVeilShoulderAlpha`
    /// `headerVeilShoulderRise` demo px above the header's bottom, then
    /// fading out `headerVeilFeather` demo px below it. The demo's horizon is
    /// 88 % at 83 px and ends at 260 px; its header ends at 118 px. Names
    /// the header or a pick banner would cover fade out instead
    /// (`TerraSurface.setHeaderScrim`), so the veil keeps the demo's density.
    /// Earth keeps its lighter veil.
    static let headerVeilAlpha: CGFloat = 1
    static let headerVeilShoulderAlpha: CGFloat = 0.88
    static let headerVeilShoulderRise: CGFloat = 35
    static let headerVeilFeather: CGFloat = 142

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
}

/// Map & Operation's timings, defined once. Each is zero under Reduce Motion,
/// as `HUDDuration`'s are (`resolved`).
enum MapOperationDuration {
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

    static func resolved(_ value: TimeInterval, reduceMotion: Bool) -> TimeInterval { reduceMotion ? 0 : value }
}

/// Terra map content colours, fixed in both themes (the map stays dark): the
/// geography inks, the held wash and edge shadow, Aegir's sea, the pick
/// banner's plate and the intro's lines. Nation colours come from `Terra.bin`;
/// pins keep `WorldMapPinArtwork`'s colours.
enum MapOperationPalette {
    static let landInk = HUDColor.white(0.94)
    static let seaInk = HUDColor.rgb(0xB9DEF8, 0.96)
    static let unknownInk = HUDColor.rgb(0xF44A4C, 0.96)
    /// A held sector's light wash (DESIGN §5: `HUDColor.white` at low alpha;
    /// the alpha brings it near the demo's grey wash on the dark relief).
    static let heldWash = HUDColor.white(0.09)
    /// Land not held, until the clouds cover it (MAC-PLAN Phase 3).
    static let lockedWash = HUDColor.black(0.36)
    /// The thin black line under a held sector's outline.
    static let edgeShadow = HUDColor.black(0.62)
    static let seaGlowCentre = HUDColor.rgb(0x50A0DC, 0.46)
    static let seaGlowEdge = HUDColor.rgb(0x124078, 0.3)
    static let seaRing = HUDColor.rgb(0xAFDCFA, 0.38)
    static let seaBadge = HUDColor.rgb(0x16466E)
    static let seaBadgeText = HUDColor.rgb(0xD6EBFA)
    static let pickBanner = HUDColor.nearBlack.copy(alpha: 0.9)
    static let introPlateBorder = HUDColor.white(0.7)
    static let introStripes = HUDColor.white(0.85)
    static let introTicks = HUDColor.white(0.55)
    static let introScan = HUDColor.white(0.9)
}
