import CoreGraphics
import Foundation
import simd

// MARK: Briefing (DESIGN §4; the demo's `drawBriefing`, index.src.html)
//
// The briefing's values, each defined once. Sizes are in demo px of the
// demo's 850 px canvas (`MapOperationMetric.demoDisc`) or in world units
// (Terra map units, as the demo's briefing scene uses them). The briefing
// never plays under Reduce Motion, so its timings need no zeroing.

extension MapOperationMetric {
    enum Briefing {
        /// The demo's perspective: focal length and the projection centre on its canvas.
        static let focal: CGFloat = 760
        static let centre = CGPoint(x: 425, y: 400)
        /// The near plane never comes closer than the demo's clip, in world units.
        static let minimumNear: Float = 0.5
        /// The scene pass's samples (D5, recommended: a depth buffer with 4x MSAA).
        static let sampleCount = 4
        /// At most this many device px per demo px (D83: sharpness against memory).
        static let density: CGFloat = 1.15
        /// Drawables of the briefing's layer: where the multisampled colour
        /// lives in tile memory, three (one on screen, one queued for the next
        /// refresh, one to draw into, so waiting for a drawable never makes the
        /// render queue skip a tick, D107); where it stays in video memory
        /// (Intel and AMD GPUs), two, which keeps the briefing inside its
        /// memory budget. Command buffers in flight at once (D92); the
        /// per-frame ring has one slot more than may be in flight, each
        /// `frameRingBytes` (uniforms and glyph quads).
        static let drawableCounts = (tileMemory: 3, videoMemory: 2)
        static let framesInFlight = 2
        static let frameRingSlots = framesInFlight + 1
        static let frameRingBytes = 256 * 1024
        /// Lines: the anti-aliased fringe beyond half the width (device px),
        /// and the sharpest join kept mitred (the cosine of half its turn;
        /// sharper joins are clipped to this).
        static let lineFeather: Float = 1
        static let miterCosine: Float = 0.25
        /// Decals (pad tint, window bands, shadow pictures) lie on the faces
        /// they mark: pulled this far toward the camera (depth units, and per
        /// unit of slope) so they win against the face under them.
        static let decalDepthBias: Float = -4
        static let decalSlopeBias: Float = -1
        /// The block reveal averages a pixelated cell from this many bilinear
        /// taps a side (the demo's smoothed downscale).
        static let revealTaps = 4
        /// The scan line's glow is drawn out to this many standard deviations.
        static let glowReach: Float = 3
        /// A site's shadow picture: one square R8 image this many px a side over its pad.
        static let pictureSide = 512

        // MARK: Part B: the tile, its sites, the floor and the reveal (the demo's
        // `briefTerrain`, `meshFinalize`, `levelSite`, `facilities`,
        // `borderLoops`, `floorContours`, `pixReveal`). World sizes are in units
        // of the tile size `s` (the sector's box, its longer side) unless named.

        /// At most this many close shots (one per checklist item, the demo's `MAXCHECK`).
        static let maximumShots = 3
        /// The height grid has this many steps across `s`; a height read stays
        /// `gridEdgeGuard` steps inside its last row and column (a bilinear
        /// read takes the next point too).
        static let gridSteps = 48
        static let gridEdgeGuard = 1.001
        /// Heights: the map's relief, ridged mountains and soft noise, each at most this share of `s`.
        static let reliefHeight = 0.045
        static let mountainHeight = 0.07
        static let noiseHeight = 0.02
        /// Value noise for the soft hills (two octaves: grid steps per noise
        /// cell, the second octave's shift, its weight) and for the ridges.
        static let hillScales = (coarse: 5.0, fine: 2.2, fineShift: 9.0, coarseWeight: 0.65)
        static let ridgeScales = (coarse: 10.0, coarseShift: SIMD2(3.0, 7.0), fine: 4.5, fineShift: 5.0, coarseWeight: 0.75)
        /// Land near the edge is flattened: heights scale from `edgeFloor` at
        /// the edge to whole `edgeRamp` grid steps inland (mountains rise inland).
        static let edgeFloor = 0.35
        static let edgeRamp = 7.0
        /// A grid point is land when it lies in one of the tile's hexagons
        /// grown by this share; neighbouring hexagons are found within `neighbourReach`, a
        /// gap's own cell within `gapReach` (radii); gaps are filled in at
        /// most `gapPasses` passes.
        static let insideReach = 1.02
        static let neighbourReach = 0.8
        static let gapReach = 0.6
        static let gapPasses = 40
        /// Each hexagon is cut into `subdivision²` triangles per corner
        /// triangle, aiming at about `triangleTarget` terrain triangles.
        static let triangleTarget = 3000.0
        static let subdivision = 2...20
        /// Aegir's oval tile: rings round its centre, each ring's points about
        /// a ring's width apart (so its triangles are even, never slivers
        /// round the centre), the outer ring's `ovalSegments` points making
        /// its walls; about `triangleTarget` triangles, as a hexagon tile.
        static let ovalRings = Int((triangleTarget / (2 * Double.pi)).squareRoot().rounded())
        static let ovalSegments = Int((2 * Double.pi * Double(ovalRings)).rounded())
        /// Mesh points closer than 1 / `vertexKey` world units are one point;
        /// border walls chain end to end within 1 / `wallKey`.
        static let vertexKey = 40.0
        static let wallKey = 20.0
        /// The tile's thickness `T` (share of `s`); the floor lies `floorDrop` T under the land's zero.
        static let thickness = 0.1
        static let floorDrop = 1.05
        /// The land's faint height stripes (share of `s`).
        static let band = 0.012
        /// Light from the upper left (world x east, y south, z up), normalised where used.
        static let light = SIMD3(-0.5, -0.6, 0.85)

        /// Sites: radius (share of `s`), placement tries, the deepest
        /// distance to the edge asked for (grid steps), the levelling's reach
        /// (site radii; flat inside one radius).
        static let siteRadius = 0.075
        static let siteTries = 40
        static let siteDepth = 4
        static let levelReach = 1.5
        /// Sites stand at least `siteGap` site radii apart (centre to centre),
        /// so no levelling (`levelReach` radii) reaches another site's pad or
        /// buildings (which stand out to about 1.1 radii), and no two sites'
        /// levels merge. Where none of the spots tried for an item (the
        /// random picks and the farthest spot) leaves room for every later
        /// item's pad that far apart and wholly on the land, judged by a
        /// greedy spread from it, the operation's sites (pads, buildings and
        /// close shots alike) shrink by `siteShrink` at a time, at most
        /// `siteShrinks` times.
        static let siteGap = 3.0
        static let siteShrink = 0.1
        static let siteShrinks = 5
        /// The opening's wide camera: distance (share of `s`), yaw and pitch (radians).
        static let wideDistance = 1.5
        static let wideYaw = -0.5
        static let widePitch = 0.66
        /// A close shot: distance `shotDistance` plus up to `shotDistanceRandom`
        /// (share of `s`), pitch likewise; the yaw that keeps the most land
        /// under the camera of `yawCandidates`, sampled `yawGroundReach` of the
        /// way to the camera, with up to `yawRandom` of noise and a bonus for
        /// looking from within `yawFront` radians of the south, and a point
        /// for each spot in front of the pad, toward the camera, where the
        /// task's text can lie: `textDistances` radii out and `yawRoom.across`
        /// radii to either side, on the land within `yawRoom.rise` radii of
        /// the pad's level (a camera across the land, not toward a cliff, so
        /// the text has room; it can still shrink where pillars or the frame
        /// leave no clean spot). A yaw whose earlier sites (pads and buildings)
        /// cover more of the middle of the lower half of the view
        /// (`yawForegroundWidth` of `textViewRadius` either side of the
        /// centre: between the target and the viewer) than `yawForeground` of
        /// the subject's own on screen, or more of the whole lower half (past
        /// the frame's edges too, so a site cut by them counts whole; one
        /// wholly out of view not at all) than
        /// `yawForegroundWhole` of it (a site at a lower corner may show
        /// beside the subject, but never outweigh it), arriving or settled,
        /// costs `yawSiteWeight` times the worse share against its limit,
        /// more than any land or bonus can make up: a yaw that keeps them out
        /// of the foreground always wins where one exists, and with none, the
        /// one that shows the least of them.
        static let shotDistance = 0.44
        static let shotDistanceRandom = 0.1
        static let shotPitch = 0.58
        static let shotPitchRandom = 0.14
        static let yawCandidates = 16
        static let yawGroundReach = 0.7
        static let yawRandom = 0.8
        static let yawFront = 1.2
        static let yawForeground = 0.5, yawForegroundWidth = 0.5, yawForegroundWhole = 0.75
        static let yawRoom = (across: [-0.8, 0.0, 0.8], rise: 0.25)
        static let yawSiteWeight = 100.0

        /// Facilities: the building unit (share of `s`), spread around the
        /// site centre (share of `s`), `facilityCount` plus up to
        /// `facilityRandom` of them, `facilitySpacing` units apart, found in
        /// at most `facilityTries`. Neighbours closer than `pipeReach` units are
        /// joined by a pipe bridge (the first `pipes` pairs).
        static let unit = 0.0095
        static let facilitySpread = 0.055
        static let facilityCount = 5
        static let facilityRandom = 3
        static let facilitySpacing = 4.8
        static let facilityTries = 90
        /// A facility stands at least this many grid steps from the tile's edge
        /// (its parts never hang over it), times the site's scale (smaller
        /// sites have smaller parts).
        static let facilityDepth = 3.0
        static let facilityKinds = 6
        static let pipes = 2
        static let pipeReach = 9.0
        /// Part sizes in units (width, depth, height; random extras added
        /// where named), per kind as the demo builds them.
        enum Facility {
            static let block = (width: 3.0, widthRandom: 1.2, depth: 2.4, depthRandom: 0.8, height: 1.6, heightRandom: 1.2)
            static let roofBox = (width: 0.7, depth: 0.6, height: 0.5, spreadX: 1.8, spreadY: 1.2)
            static let hall = (width: 4.4, depth: 2.6, height: 1.3, roof: 0.95)
            static let silo = (radius: 0.8, height: 2.2, heightRandom: 0.8, spacing: 1.75, capRadius: 0.45, cap: 0.25)
            static let catwalk = (width: 4.2, depth: 0.45, height: 0.18)
            static let tower = (base: 2.2, baseHeight: 1.0, shaft: 1.0, shaftHeight: 5.0, deck: 2.0, deckHeight: 0.35, mast: 0.16, mastHeight: 1.7)
            static let terraces: [(width: Double, depth: Double, height: Double)] = [(3, 2.6, 1.4), (2.2, 1.9, 1.2), (1.4, 1.2, 1)]
            static let tank = (radius: 1.15, height: 1.1, spacing: 1.4, capRadius: 0.7, cap: 0.2)
            static let pipe = (size: 0.3, lift: 1.2, leg: 0.25)
            /// A part on the pad goes on this far below it (share of `s`), so it meets the ground wherever that dips.
            static let foundation = 0.012
            /// Sides of a cylinder's faces and of its shadow.
            static let cylinderSides = 12
            static let shadowSides = 10
            /// A long, thin part (wider than `thinRatio` times its depth) casts a shadow even when lifted.
            static let thinRatio = 5.0
            /// Window bands: across `bandSpan` of a side, at `bands` of its
            /// height, on sides taller than `windowRule` of their part's half girth.
            static let bandSpan = 0.12...0.88
            static let bands: [ClosedRange<Double>] = [0.36...0.5, 0.64...0.78]
            static let windowRule = 0.9 * 0.18
        }
        /// The pad: its tinted disc's segments and its dashed rim (demo px at the shot's distance), and its width.
        static let padSegments = 36
        static let padDash = (on: 5.0, off: 3.0)
        static let padRimWidth: Float = 1

        /// The border's line loops: `loops` of them, each `loopOffset` minus
        /// `loopOffsetStep` per loop out from the edge and `loopDrop` plus
        /// `loopDropStep` per loop under the land (shares of `T`), damped by
        /// `loopDamping` per loop; the land height beside them is read
        /// `loopInland` cell radii inland, at `loopInlandShare`. Each line is
        /// found on a distance grid `loopGridStep` of the innermost offset
        /// apart and smoothed over `loopSmoothing` points each side, its
        /// heights over `loopHeightSmoothing` walls' worth (the demo's border
        /// smoothing), each `loopSmoothingPasses` times.
        static let loops = 6
        static let loopOffset = 0.55
        static let loopOffsetStep = 0.05
        static let loopDrop = 0.06
        static let loopDropStep = 0.16
        static let loopDamping = 0.09
        static let loopInland = 1.6
        static let loopInlandShare = 0.9
        static let loopGridStep = 0.5
        static let loopSmoothing = 1
        static let loopHeightSmoothing = 3
        static let loopSmoothingPasses = 2
        static let loopWidths: (first: Float, others: Float) = (1.1, 0.75)
        /// The tile's rim (each wall's top edge), demo px.
        static let rimWidth: Float = 0.9

        /// The floor: dots `dotSpacing` apart (share of `s`) within
        /// `dotRings` of the centre, each `dotSize` (share of `s`) clamped to
        /// `dotPixels` demo px; contours over `contourExtent` (share of `s`)
        /// each side on a `contourSteps` grid of value noise (`contourScales`),
        /// at `contourLevels`, `contourWidth` demo px wide.
        static let dotSpacing = 0.045
        static let dotRings = 32
        static let dotSize = 0.0035
        static let dotPixels: ClosedRange<Float> = 0.6...2.6
        static let contourExtent = 2.2
        static let contourSteps = 56
        static let contourScales = (coarse: 7.0, fine: 3.0, fineShift: 9.0, coarseWeight: 0.7, seedRange: 100.0)
        static let contourLevels = [0.35, 0.45, 0.55, 0.65]
        static let contourWidth: Float = 0.8

        /// The block reveal: blocks of `revealBlock` demo px (at least
        /// `revealMinimumBlock` device px); a block shows once its random value
        /// is under `revealGain` times the progress; the picture is pixelated
        /// to a block, a half and a quarter until `revealStages`; the random
        /// values come from `revealSeed`, read from `revealSiteOffset` times
        /// the layer's number on.
        static let revealBlock: CGFloat = 14
        static let revealMinimumBlock = 6
        static let revealGain: Float = 1.3
        static let revealStages: [Float] = [0.4, 0.62, 0.82]
        static let revealSeed: UInt32 = 77
        static let revealSiteOffset = 1013

        /// The coarse screen grid that lists the tile's triangles where it lands (`tileCover`).
        static let coverGrid = 64
    }
}

extension MapOperationDuration {
    /// The briefing's timeline (seconds from its first frame; the demo's
    /// `drawBriefing2`). It never plays under Reduce Motion, so these are
    /// never zeroed.
    enum Briefing {
        /// The opening orbit, one close shot, the glide into a shot and into
        /// the overview, and the overview's hold before the fade.
        static let opening: TimeInterval = 2.7
        static let shot: TimeInterval = 2.3
        static let cameraMove: TimeInterval = 0.8
        static let overviewMove: TimeInterval = 0.7
        static let overviewHold: TimeInterval = 2
        /// The tile's block reveal starts after `tileRevealDelay` and runs `tileReveal`.
        static let tileRevealDelay: TimeInterval = 0.15
        static let tileReveal: TimeInterval = 1.5
        /// A site's buildings appear `siteRevealDelay` into its shot, over `siteReveal`.
        static let siteRevealDelay: TimeInterval = 0.6
        static let siteReveal: TimeInterval = 0.75
    }
}

extension MapOperationMetric.Briefing {
    /// The camera's drift (radians): the opening orbit's whole turn, a shot's
    /// turn per `cameraMove` after its glide, the overview's turn and
    /// distance against the wide camera, and its drift per second.
    static let openingYaw = 0.2
    static let shotDrift = 0.035
    static let overviewYaw = 0.45
    static let overviewDistance = 1.05
    static let overviewDrift = 0.06
}

extension MapOperationPalette {
    /// The briefing's fixed colours: it stays dark in both Themes.
    enum Briefing {
        /// The floor and the plain host before the first frame (the demo's `#050606`).
        static let floor = HUDColor.rgb(0x050606)
        /// The white model's greys: a value `v` is drawn (v, v + green, v + blue)
        /// (the demo's `GREY`); a wall's dark stop is `wallDark` of it (blue + 2).
        static let modelTint = (green: 1, blue: 3)
        static let wallDark = (share: 0.55, blue: 2)
        /// Land: `landBase` plus `landLight` times the light, `landBand` on
        /// every other stripe, at most `landMaximum`; drawn in steps of four.
        static let landBase = 128.0, landLight = 118.0, landBand = 4.0, landMaximum = 250.0
        /// Walls: `wallBase` plus `wallLight` times (the light plus `wallLift`);
        /// their gradient reaches the dark stop at `wallDarkStop`, the floor at the bottom.
        static let wallBase = 150.0, wallLight = 80.0, wallLift = 0.4
        static let wallDarkStop: Float = 0.3
        /// Buildings: roofs `roofGrey`; sides `sideBase` plus `sideLight` times the light.
        static let roofGrey = 247.0, sideBase = 188.0, sideLight = 56.0
        /// Window bands, the shadows on a pad, the rim's white edge.
        static let windows = HUDColor.rgb(0x5A5E64, 0.32)
        static let shadow = HUDColor.rgb(0x1E2024, 0.22)
        static let rim = HUDColor.white(0.6)
        /// The floor's dots; the contours take the theme colour's low stop at `contourAlpha`.
        static let dots = HUDColor.rgb(0xA8AAAF, 0.5)
        static let contourAlpha: CGFloat = 0.2
        /// A pad's tint and dashed rim: the country's colour `padTint` toward
        /// white at `padFill` / `padRim`.
        static let padTint: CGFloat = 0.1, padFill: CGFloat = 0.16, padRim: CGFloat = 0.7
        /// The border loops: the first `loopTint` toward white at `loopAlpha`,
        /// the others `loopTintOthers` at `loopAlphaOthers`, each fading by
        /// its number over `loopFade`.
        static let loopTint: CGFloat = 0.3, loopAlpha: CGFloat = 0.85
        static let loopTintOthers: CGFloat = 0.55, loopAlphaOthers: CGFloat = 0.5
        static let loopFade: CGFloat = 6.6
    }
}

// MARK: Part C: the words, FOCUS TIME, the marks and the hand-over (the
// demo's `deploy` title, `titleFit`, `timerSpot`, `textLayouts`, `decodeStr`,
// `scrambleOut` and `drawBriefing2`'s overlay). Screen sizes are demo px of
// the 850 px canvas; world sizes are shares of the tile size `s` or of the
// type size `fs` where named.

extension MapOperationMetric.Briefing {
    /// The title card behind the models: a Latin line is at most
    /// `titleLatinCap` demo px tall (each character `titleLatinAdvance` of it
    /// wide) and drawn `titleLatinScale` wide; other lines at most
    /// `titleCJKCap`. OPERATION fits `titleWidths.operation`, the codename
    /// `titleWidths.codename`, each half of a split title `titleWidths.split`.
    static let titleLatinCap = 130.0, titleCJKCap = 190.0, titleLatinAdvance = 0.55, titleLatinScale = 0.86
    static let titleWidths = (operation: 700.0, codename: 640.0, split: 380.0)
    /// Stacked lines sit `titleGap.share` of the codename's size plus
    /// `titleGap.margin` above and `1 - share` plus the margin below the
    /// centre; split halves stand `titleSplit` either side, their baseline
    /// `titleSplitBaseline` of the size under the centre.
    static let titleGap = (share: 0.12, margin: 10.0)
    static let titleSplit = 215.0, titleSplitBaseline = 0.36
    /// Making room, each line on its own: a split half moves `titleSplitStep`
    /// further out (up to `titleSplitSpreadLimit` spreads), a stacked line
    /// `titleSpreadStep` up or down, per spread, while it stays inside the
    /// disc and above `timerViewBottom`; then the wide camera pulls back. The tile may cover at most `titleCoverLimit` of each line
    /// (sampled on a `titleSamples` grid per line, judged every
    /// `titleJudgeStep` from the title's first line to the opening's end); a fit
    /// replaces the best so far only when it is `titleCoverGain` better.
    static let titleSpreads = [0.0, 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 4.5], titlePullBacks = [1.0, 1.1, 1.2, 1.32]
    static let titleSplitStep = 55.0, titleSpreadStep = 30.0, titleSplitSpreadLimit = 1.0
    static let titleCoverLimit = 0.25, titleCoverGain = 0.02, titleSamples = (across: 14, down: 4)
    /// Each character stays readable too: the tile may cover at most
    /// `titleGlyphCoverLimit` of any one, and at most `titleGlyphBandLimit`
    /// of any one inner sample row or column of it (a thin bar, such as a
    /// T's, is about one row: no letter loses a stroke), sampled on
    /// `titleGlyphSamples` over its own stretch of the line.
    static let titleGlyphCoverLimit = 0.15, titleGlyphBandLimit = 0.3, titleGlyphSamples = (across: 6, down: 12)
    /// A title line's box: its top `titleTop` of the size above the baseline
    /// (Latin, CJK), its foot `titleFoot` below; kept clear by `titleClear`.
    static let titleTop = (latin: 0.72, cjk: 0.86), titleFoot = 0.04, titleClear = 8.0
    /// The `[code]` label: size and lift above the first line (share of its size).
    static let codeSize = 10.0, codeLift = 0.9

    /// FOCUS TIME: digits `timerSize` of `s` tall (shrunk by `timerShrink`
    /// over `timerTries`), each `timerAdvance` of the size wide (a colon
    /// `timerColon` of that), hovering `timerLift` of `s` over the model's
    /// surface under it (`timerBuildingLift` over a building whose site
    /// reaches within `timerBuildingReach` of the size of its footprint);
    /// the plane spans `timerTop` above the baseline to `timerFoot` under it. Spots are tried `timerAcross` x `timerAlong` of
    /// `s` from the tile's centre (the last two columns, right and far left
    /// of it, for a land whose middle its sites and their tags fill); the ground is sampled on `timerGround`, the
    /// views on `timerView`, the shadow on `timerShadowView` (its edge must
    /// clear the title too); dark digits when all but at most
    /// `timerDarkMisses` of them lie on the lit model at every moment it is
    /// judged at, light ones when at most that many do.
    static let timerSize = 0.13, timerShrink = 0.85, timerTries = 3
    static let timerAdvance = 0.6, timerColon = 0.45, timerLift = 0.035, timerBuildingLift = 0.02, timerBuildingReach = 0.25
    static let timerTop = 0.95, timerFoot = 0.15
    static let timerAcross = [0.15, 0.0, 0.3, -0.15, 0.45], timerAlong = [-0.2, -0.35, -0.05, -0.5, 0.1, 0.25, -0.65]
    static let timerGround = (across: 4, down: 2), timerView = (across: 12, down: 4), timerShadowView = (across: 12, down: 6), timerDarkMisses = 1
    /// A spot's score: per try, a point off the view, outside the disc's
    /// `timerViewRadius` or below `timerViewBottom`, on the title, on a site's
    /// tag or on its pad and buildings while its marks show, off the lit
    /// model (at any moment), a shadow point on the title where the tile does
    /// not hide it or on a site (digits off the view, or digits or shadow on
    /// the title, count more than on a site: the timer and the title must
    /// always read; a shadow point on a site counts as much as a digit's
    /// there, so a grey copy of the time never lies across a tag; light
    /// digits cast none); and once
    /// for digits partly on the model and partly off it (more than all the
    /// points a spot can score on sites and off the model together, so such
    /// a spot is taken only where no other exists). A smaller type
    /// (`tryStep`) and each `timerDropStep` of hover past `timerDropLimit`
    /// (`drop`) were raised with the points off the view and on the title,
    /// so they still cost what they did against those (about one and a
    /// quarter and two and a half points off the view) and about two and
    /// three points on a site: the timer does not shrink or climb over a
    /// building to move a point or two off a site.
    static let timerScores = (tryStep: 50, unseen: 50, outside: 40, onTitle: 40, onTag: 30, onSite: 30, offTile: 1, shadowOnTitle: 40, shadowOnSite: 30,
                              mixed: 10000, drop: 100)
    /// The shadow stays close to its digits: a plane hovering more than
    /// `timerDropLimit` of the size over the surface under it (on average)
    /// scores `timerScores.drop` per `timerDropStep` past it, and its shadow,
    /// softer from further up, fades out over `timerShadowFade` of the size
    /// past the limit.
    static let timerDropLimit = 0.6, timerDropStep = 0.1, timerShadowFade = 0.8
    static let timerViewRadius = 360.0, timerViewBottom = 655.0
    /// The digits slide in from `timerSlide` of their size toward the camera.
    static let timerSlide = 0.7
    /// They fade when the plane reads backwards (`timerFacing`: from the
    /// first value over the second), seen edge-on (below `timerEdge` of
    /// square) or as tall as `timerTall` demo px (fading over the second
    /// value), the height counted at `timerTallShare` of the size.
    static let timerFacing = (start: 0.15, span: 0.35), timerEdge = 0.25, timerTall = (start: 150.0, span: 50.0), timerTallShare = 0.75
    /// FOCUS TIME's label (share of the size): its type, inset and lift; its underline's top and height.
    static let timerLabel = (size: 0.17, inset: 0.03, lift: 0.84), timerUnderline = (top: 0.12, height: 0.03)

    /// Task text: `textSize` of `s` times the site's scale (shrunk by `textShrink` over `textTries`),
    /// two lines past `textWrap` sizes wide (each `textLineHeight` apart),
    /// never narrower than `textMinimum` sizes; its box runs `textTop` above
    /// the baseline to `textFoot` under the last one. Spots: `textDistances`
    /// site radii away in `textDirections` directions, turned by `textTwists`;
    /// lying text `textLyingLift` world units over the pad; standing text
    /// never `textFront` toward the camera; aligned away from the site past
    /// `textAlign`. Inside `textViewRadius` of the centre, at most
    /// `textLargest` demo px. A spot's box is sampled against the model as
    /// drawn on `textSamples` (columns across it; rows down from its top to its
    /// last baseline, then on at that spacing to its foot). It counts as the
    /// lit model where the nearest surface is land, or a wall that shows a
    /// grey of at least `textLitGrey` (the top of a wall turned to the light):
    /// lying text must lie wholly on it, standing text at most `textStraddle`
    /// of it on the other side of its edge. Dark type (lying text, a frame's
    /// dark number and micro codes) reads only over a grey of at least
    /// `textLitGrey`, land or wall (on a shaded slope or a shaded wall face
    /// it turns grey on grey, and standing text, which inverts what is
    /// behind it, turns mid grey there): lying text's glyphs, from its top
    /// to its last baseline, all over it; standing text's glyphs all over
    /// it or all where light type reads. A clean spot's box leans at most
    /// `textShear` (radians off square) on screen.
    static let textSamples = (across: 36, down: 6), textStraddle = 0.2, textShear = 0.35
    static let textLitGrey = 170.0
    /// Light type (standing text inverted over the floor, a frame's light
    /// number and micro codes) reads only over the floor or a grey of at
    /// most this (a wall's near-black foot), as far from black as
    /// `textLitGrey` is from white.
    static let textDarkGrey = 85.0
    static let textSize = 0.03, textShrink = 0.84, textTries = 5, textWrap = 8.5, textMinimum = 2.4, textLineHeight = 1.05
    /// Japanese and Korean particles and auxiliaries a wrapped line never starts with.
    static let wrapParticles: Set<String> = ["を", "の", "に", "は", "が", "へ", "と", "で", "も", "や", "から", "まで", "より",
                                             "する", "します", "した", "して", "です", "ます",
                                             "은", "는", "이", "가", "을", "를", "의", "에", "에서", "로", "으로", "와", "과", "도", "만", "하다", "합니다"]
    static let textTop = 0.95, textFoot = 0.42
    static let textDistances = [1.3, 1.7, 2.2, 2.8], textDirections = 8, textTwists = [0.0, -0.35, 0.35]
    static let textLyingLift = 0.2, textFront = 0.75, textAlign = 0.3
    static let textViewRadius = 340.0, textLargest = CGSize(width: 460, height: 240)
    /// A task text keeps this many demo px clear of a site's marks (its pad
    /// and buildings, marker and tag: `siteMarks`).
    static let textMarkGap = 12.0
    /// A frame line through a text's box counts as overlap over a strip this
    /// many demo px wide along it (about a glyph's height in small type).
    static let textFrameStrip = 20.0
    /// A spot's score: outside the view x2, overlap with the site, its frame's number and lines and the earlier sites' marks x0.05,
    /// oversize, per square radian of lean past `textShear`, per smaller
    /// type, per distance, once for a box whose middle lies nearer on screen
    /// to an earlier site's pad outline than to its own (`stray`: it would
    /// read as that site's label; as much as three steps smaller type); per
    /// sample of lying text off the model (`offModel`); per sample (`straddle`)
    /// of standing text across its edge past `textStraddle`, of its glyphs
    /// on the other side of it, and of either kind's glyphs over mid grey
    /// (lying text's over shaded land reads grey on grey, poorly, but not
    /// gone as over the floor). A lean costs by its
    /// square: a few degrees past `textShear` next to nothing, a tenth of a
    /// radian five steps smaller type, 0.15 radians (steeply sheared text
    /// squeezed between cliffs, which read worse than smaller text lying flat
    /// on the land) eleven; and more than running about 50 px further out of
    /// the view (Rim's long first task, cramped at its smallest size, leant
    /// 0.53 radians to keep a little more of itself in view once its glyphs
    /// could read over a cliff's near-black foot).
    static let textScores = (outside: 2.0, overlap: 0.05, shear: 10000.0, tryStep: 20.0, distance: 4.0, stray: 60.0, offModel: 200.0, straddle: 40.0)
    /// The site's box on screen: `siteSamples` round it, `siteHeight` of its
    /// tallest part (at least `siteMinimumHeight` of `s` times the site's scale), widened by
    /// `siteMargins` (left, top, right, bottom) for its tag and frame number
    /// (and further where its marker and tag reach past that): the room the
    /// frame's number may take, which FOCUS TIME keeps clear in its close shot.
    static let siteSamples = 16, siteHeight = 1.15, siteMinimumHeight = 0.05
    static let siteMargins = (left: 14.0, top: 34.0, right: 140.0, bottom: 12.0)
    /// Tag text longer than `shortLimit` characters is cut to `shortKeep` plus an ellipsis.
    static let shortLimit = 18, shortKeep = 17

    /// The marks: the marker's height (share of `s` times the site's scale), its stick, glow and tip
    /// (demo px); the wireframe at `frameReach` of the radius and
    /// `siteHeight` of the tallest part; its number and micro codes; the
    /// numbered tag and its connector (demo px from the marker's top).
    static let markerHeight = 0.05, markerStick: Float = 4, markerGlow: Float = 10, markerTip = 5.0
    static let frameReach = 0.92, frameLine: Float = 0.8
    static let frameNumber = (size: 22.0, x: 4.0, y: -6.0), frameMicro = (size: 8.0, x: 30.0, upper: -14.0, lower: -5.0)
    /// The micro codes (untranslated decoration, as the demo's): the site's
    /// radius in tenths of a building unit (`microRadiusScale`) before
    /// `microRadiusSuffix`, and `microMark` under it.
    static let microRadiusScale = 10.0, microRadiusSuffix = "R", microMark = "RM"
    static let tag = (x: 8.0, y: -22.0, height: 16.0, box: 18.0, size: 9.0, number: 3.0, text: 22.0, baseline: 11.0, end: 4.0)
    static let tagConnector = (x: 8.0, y: -14.0, width: 0.8)
    /// A tag that would cover another site or its tag on either side in the
    /// overview stands a row higher (demo px), its connector that much longer.
    static let tagRaise = 20.0

    /// The vignette's centre (share of the canvas), clear to `inner` and full
    /// at `outer` of the distance to the farthest corner; the scan line's
    /// core and glow (one standard deviation, its peak alpha), demo px,
    /// starting `scanStart` above the canvas.
    static let vignetteCentre = CGPoint(x: 0.5, y: 0.48), vignetteRamp = (inner: 0.42, outer: 0.78)
    static let scanCore = 2.0, scanSigma = 6.0, scanGlow: Float = 0.35, scanStart = -4.0

    /// The glyph atlas: square, a power of two up to `atlasLimit`; glyphs
    /// `atlasPad` px apart (their mip levels never bleed); world text drawn
    /// at the first em of `worldEms` that fits, the digits at `digitEm`.
    static let atlasLimit = 2048, atlasStart = 512, atlasPad = 8, worldEms: [CGFloat] = [64, 48, 40], digitEm: CGFloat = 256
    /// Decoding characters change every `decodeStep` seconds; scrambling out
    /// takes `scrambleSteps` noise draws over its run and at most
    /// `scrambleShare` of the text turns to noise.
    static let scrambleSteps = 30.0, scrambleShare = 0.35
    /// The decode pools (untranslated decoration, as the demo's `GLY` and `GLYZ`).
    static let latinPool = Array("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789#%/<>")
    static let hanPool = Array("区域作战勘测信号未知连接简报完成目标路径解析坐标")
}

extension MapOperationDuration.Briefing {
    /// The title's lines start `titleLineDelay` in, `titleLineStep` apart,
    /// each decoding over `titleDecode`; the card fades over the opening's
    /// last `titleFade`, so it is gone before the first glide.
    static let titleLineDelay: TimeInterval = 0.5, titleLineStep: TimeInterval = 0.22, titleDecode: TimeInterval = 0.38
    static let titleFade: TimeInterval = 0.45
    /// The tile's cover of the title is judged every `titleJudgeStep` while
    /// the opening orbit turns (and at the opening's end).
    static let titleJudgeStep: TimeInterval = 0.4
    /// FOCUS TIME comes in once the codename has resolved and slides over
    /// `timerSlide`; its digits start `digitStep` apart and flicker for
    /// `digitFlicker`, changing every `digitFlickerStep`; its label decodes over `labelDecode`.
    static let timerIn: TimeInterval = 1.25, timerSlide: TimeInterval = 0.65
    static let digitStep: TimeInterval = 0.09, digitFlicker: TimeInterval = 0.26, digitFlickerStep: TimeInterval = 0.045
    static let labelDecode: TimeInterval = 0.42
    /// A shot's marks appear `markerDelay` into it over `markerIn` and dim
    /// over `markerDim` once the camera moves on; its text leaves over
    /// `textLeave` (scrambling from its end); each line decodes over
    /// `textDecode`, `textLineStep` after the one above.
    static let markerDelay: TimeInterval = 0.7, markerIn: TimeInterval = 0.35, markerDim: TimeInterval = 0.35
    static let textLeave: TimeInterval = 0.38, textDecode: TimeInterval = 0.42, textLineStep: TimeInterval = 0.14
    /// Decoding characters change every `decodeStep`.
    static let decodeStep: TimeInterval = 0.04
    /// The scan line sweeps down once, `scanDelay` in, over `scan`.
    static let scanDelay: TimeInterval = 0.1, scan: TimeInterval = 1.1
    /// The briefing fades out over `fade` into the focus bar.
    static let fade: TimeInterval = 0.4
}

extension MapOperationPalette.Briefing {
    /// The marker and its tag dim to `markerDimmed` once the camera moves on
    /// (the tag's plate stays as it is, so the dimmed words keep a solid
    /// backing over the white model); its stick
    /// is the country's colour `markerTint` toward white at `markerAlpha`,
    /// its glow `markerGlowTint` at `markerGlowAlpha`.
    static let markerDimmed: CGFloat = 0.45, markerTint: CGFloat = 0.25, markerAlpha: CGFloat = 0.95
    static let markerGlowTint: CGFloat = 0.2, markerGlowAlpha: CGFloat = 0.3
    /// The wireframe and the tag's connector (the dark Theme's text on dark).
    static let frameAlpha: CGFloat = 0.55, connectorAlpha: CGFloat = 0.6
    /// The tag's plate and its number box (the country's colour `tagTint` toward white).
    static let plateAlpha: CGFloat = 0.92, tagTint: CGFloat = 0.1
    /// Lying task text in charcoal at `lyingAlpha`; standing text inverts what is behind it.
    static let lyingAlpha: CGFloat = 0.94
    /// FOCUS TIME: its shadow's alpha (dark digits over the model only; light
    /// ones cast none); the label's colour over the model (the country's
    /// colour darkened by `labelDark`) and over the floor (`labelLight` toward white).
    static let timerShadow: CGFloat = 0.26, labelDark: CGFloat = 0.38, labelLight: CGFloat = 0.25
    /// The vignette's black and the scan line's white.
    static let vignette = HUDColor.black(0.72)
    static let scan = HUDColor.white(0.65)
}
