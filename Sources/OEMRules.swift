import CoreGraphics
import Foundation

/// The OEM module's fixed values: Open Endfield Map's data host, the download
/// and cache limits, OEM's marker look, grouping and place-name rules, the
/// live-position cadence and the performance budgets. Marker geometry comes
/// from the OEM SDK's marker painter (`docs/oem/research/oem-data-format.md`
/// section 5), the floor badge, border and route colours from OEM's website
/// palette (`Palette`); both stay the same in both themes (the map is dark in
/// both, D17). Goal, collected and cluster accents, the area borders and the
/// butterfly routes use the theme's `HUDColor.yellow` in place of OEM's fixed
/// gold (D6); hover rings and the goal halo use `Marker.discFill`, as OEM's.
enum OEMRules {
    /// OEM's public data channel (`channels/stable.json` names the current
    /// release's manifest). Only this host is ever contacted, over HTTPS.
    enum Channel {
        static let host = "data.opendfieldmap.org"
        static let base = URL(string: "https://data.opendfieldmap.org")!
        static let path = "/channels/stable.json"
        /// The only manifest schema this build reads; any other asks for an app update.
        static let schemaVersion = 1
        /// OEM's English locale: the manifest's own fallback when it names
        /// none, and the locale whose brand the credit shows.
        static let fallbackLocale = "en-US"
        /// The floor drawn as the base layer when a region has it (else its first floor).
        static let mainFloor = "M"
        /// OEM's own name for the credit line when the manifest's controls give none.
        static let brandName = "Open Endfield Map"
        /// The release check: the channel is asked at most this often (Q17);
        /// between checks the stored or built-in release opens with no request.
        static let checkInterval: TimeInterval = 24 * 60 * 60
    }

    /// OEM's website, opened in the browser by the credit (its home page),
    /// Open in OEM (a point's page, D15: the address, then the point's
    /// `OEMPointLink` token) and the Archives card's Intel Hub. The Simplified
    /// Chinese HUD opens OEM's Chinese site (`opendfieldmap.cn`, the same point
    /// pages and its Intel Hub), every other language its global one
    /// (`oem.re`, which leads to `opendfieldmap.org`).
    enum Site {
        struct Addresses: Equatable {
            let home: String
            let point: String
            let intelHub: String
        }
        static let global = Addresses(home: "https://opendfieldmap.org/", point: "https://oem.re/", intelHub: "https://oem.re/intel")
        static let chinese = Addresses(home: "https://opendfieldmap.cn/", point: "https://opendfieldmap.cn/", intelHub: "https://opendfieldmap.cn/intel/")

        /// The site for the HUD's language (read when a link is pressed).
        static func addresses(for language: AppLanguage = L10n.resolvedLanguage) -> Addresses {
            language == .simplifiedChinese ? chinese : global
        }
    }

    /// The built-in snapshot, `Resources/OEM` (written by the local
    /// `scripts/refresh-oem-snapshot.py`, which reads these values): the
    /// channel as served, the release's JSON by SHA-256 (`data/`), every type
    /// and sub icon as PNG (`icons/`), the standard map images at `tileZooms`
    /// (`tiles/<region>/<floor>/<z>/<x>_<y>_<v>.webp`) and the type names table.
    enum Bundle {
        static let folder = "OEM"
        static let channelFile = "channel.json"
        static let sourcesFile = "SOURCES.json"
        static let namesFile = "OEMTypeNames.json"
        static let tileZooms = 0...1
        /// Icons are kept at most this many pixels on their longest side (the map's 50 pt bare icon at 2x).
        static let iconPixels = 100
    }

    /// The point-link token: `v = (id × multiplier + increment) mod 2^bits`,
    /// in base 62 (`alphabet`), left-padded with "0" to `length` characters.
    enum PointLink {
        static let multiplier: UInt64 = 25_214_903_917
        static let increment: UInt64 = 11
        static let bits: UInt64 = 36
        static let length = 7
        static let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
    }

    enum Network {
        /// Downloads at a time, JSON and images together.
        static let concurrency = 4
        /// The channel pointer is about 150 bytes; OEM's SDK also accepts the
        /// manifest itself there (about 184 KB today).
        static let channelMaximumBytes = 4 * 1024 * 1024
        /// The most any JSON file may declare (the manifest's `bytes` is the
        /// exact cap of each file; this bounds a damaged declaration).
        static let jsonMaximumBytes = 16 * 1024 * 1024
        /// The built-in map tiles are 0.6 to 86 KB and the built-in icons 1.7 to 24 KB.
        static let imageMaximumBytes = 2 * 1024 * 1024
        /// The largest declared image accepted before decoding (tiles are 500 × 500).
        static let imageMaximumPixels = 2048 * 2048
        static let timeout: TimeInterval = 15
        /// "EndfieldHUD/<CFBundleShortVersionString>".
        static let userAgentProduct = "EndfieldHUD"
    }

    enum Cache {
        /// `~/Library/Caches/com.ddduoduo.EndfieldHUD/OEM` (D4).
        static let folder = "com.ddduoduo.EndfieldHUD/OEM"
        /// The whole download cache on disk (D4): images are evicted oldest
        /// first above `diskBytes - dataReserveBytes`; the current release's
        /// JSON (about 2 MB) is kept for offline use within `dataReserveBytes`.
        static let diskBytes = 256 * 1024 * 1024
        static let dataReserveBytes = 16 * 1024 * 1024
        /// An eviction frees down to this share of the image budget, so the
        /// next writes do not each evict again.
        static let evictionTarget = 0.9
        /// Decoded images held in memory (cost = bytes per row × height).
        static let memoryBytes = 64 * 1024 * 1024
        static let memoryCount = 512
        /// The most images one view may want at once (newest view wins).
        static let wantedLimit = 160
    }

    /// OEM's Layered preview files, the 3D Map's data (`OEMLayerSource`):
    /// read from OEM's temporary path with the OEM team's permission
    /// (2026-11-30) until OEM names them in the data channel. A light client:
    /// one request at a time with a gap, conditional reads, at most one
    /// discovery a day, a pause when the server asks for one and a stop after
    /// repeated failures. Every file is untrusted until it passes the
    /// checks below (`OEMLayerLevel`, `OEMLayerMesh`).
    enum Layer {
        /// The temporary path: version folders of JSON under `regions/`, the
        /// content-addressed binaries one folder up, in `regions/` itself.
        static let host = "cdn.opendfieldmap.org"
        static let base = URL(string: "https://cdn.opendfieldmap.org/_dev/endfield/atlos/layer/")!
        static let regionsFolder = "regions/"
        /// The folder OEM's website named when this build was made (its main script, `vf`).
        static let knownFolder = "170257f52d107aac"
        /// OEM's main scripts on `host`, the only other path read there (discovery).
        static let scriptPrefix = "/_dev/endfield/atlos/assets/index-"
        /// OEM's home page (its path "/" only), which names the main script.
        static let siteHost = "opendfieldmap.org"
        static let siteURL = URL(string: Site.global.home)!
        /// The main script's address in the home page; its group is the
        /// build id (the script's name, which changes with every OEM build).
        static let entryPattern = #"https://cdn\.opendfieldmap\.org/_dev/endfield/atlos/assets/index-([A-Za-z0-9_-]+)\.js"#
        /// The version folder in the main script (read as text, never run).
        static let folderPattern = #"https://cdn\.opendfieldmap\.org/_dev/endfield/atlos/layer/regions/([0-9a-f]{16})/"#
        /// OEM's name rules (its site's `fue` and `yb`).
        static let levelPattern = #"^(?:map0[12]_lv|indie_dg|dung01_wrdg|base01_lv)\d{3}$"#
        static let subregionPattern = #"^(?:WL|VL|ES|DJ)_\d+$"#
        /// A binary's name: its level, "-landmarks" for landmark models, then
        /// the first `hashDigits` hex digits of its SHA-256.
        static let landmarkInfix = "-landmarks"
        static let hashDigits = 12
        static let indexFile = "index.json"
        static let formatVersion = 2
        /// Map ids with no level that have one 3D level (Dijiang's ship, Etchspace).
        static let mapLevels = ["base01": "base01_lv001", "dung01": "dung01_wrdg001"]
        /// Link kinds OEM's site draws, in its legend's order (`eme`); others are skipped.
        static let linkKinds = ["rope", "lift", "waterLift", "launch", "jumpMachine", "zipline", "bridge", "rainbowBridge"]
        /// The one link kind that may carry a surface.
        static let surfaceKind = "bridge"
        static let mechanismModes: Set<String> = ["return", "loop", "once"]

        /// Discovery and the level files' re-check run at most this often.
        static let discoveryInterval = Channel.checkInterval
        static let concurrency = 1
        static let requestGap: TimeInterval = 0.25
        /// A failed area is tried again at the next area change or after
        /// this long, at most `maximumAttempts` times per launch.
        static let retryAfter: TimeInterval = 60
        static let maximumAttempts = 3
        /// The longest pause a server's `Retry-After` may ask for.
        static let maximumPause: TimeInterval = 60 * 60
        /// Failed requests in a row (any area) after which none runs until the next launch.
        static let maximumFailuresInARow = 5
        /// A whole download may take this long (the largest file is 1.8 MB on the wire).
        static let resourceTimeout: TimeInterval = 120
        /// A download's progress is reported at most this often.
        static let progressInterval: TimeInterval = 0.25

        static let siteMaximumBytes = 256 * 1024
        static let bundleMaximumBytes = 8 * 1024 * 1024
        static let jsonMaximumBytes = 4 * 1024 * 1024
        static let binaryMaximumBytes = 16 * 1024 * 1024
        /// Per area (floors, landmarks and inline models together).
        static let maximumVertices = 2_000_000
        static let maximumIndices = 6_000_000
        /// Points, labels, portals, links, mechanisms, models, positions of one item.
        static let maximumItems = 20_000
        static let maximumNameLength = 256
        static let maximumLocales = 32
        /// A level's floors once their skirts are built (`OEMLayerMesh.openEdges`).
        static let maximumBuiltVertices = 4_000_000
        static let maximumBuiltIndices = 12_000_000
        /// Every coordinate's size (metres).
        static let coordinateLimit: Double = 100_000
        /// A level's floor box on x and z (metres).
        static let minimumExtent: Double = 1
        /// Skirt edges shorter than this (metres) are left out (OEM's `Vw`).
        static let skirtMinimumEdge: Double = 1
        /// Its own disk budget (`layer/`), evicted oldest-used area first:
        /// all 22 levels are 53.5 MB, with room for the Overview packs.
        static let diskBytes = 96 * 1024 * 1024
        /// HOOK: the key under which OEM is expected to name the 3D files in
        /// `stable.json` or its manifest (`OEMLayerChannelEntry`).
        static let channelKey = "layer"
    }

    /// The 3D Map's scene (`OEMScene3D`) and its frames (`OEMSceneRenderer`),
    /// as OEM's Layered preview builds and lights its Region mode
    /// (`LayerSurface`'s `Ln`, `hd`, `Cp`, `Lf`, `s0`, `Tw`, `aT` and `$A`),
    /// and its default view: scene units are game metres with heights
    /// stretched; sizes on screen are box px. Colours are OEM's dark-theme
    /// ones (the map is dark in both Themes, D17).
    enum Scene {
        /// Heights are stretched this much (`Ln`).
        static let heightStretch: Double = 1.6

        /// A level whose heights between `from` and `to` (metres) are
        /// squeezed into `kept` before the stretch (`Cw`): Marker Stone's
        /// inside level stacks two far-apart parts.
        struct Squeeze: Equatable {
            let from: Double
            let to: Double
            let kept: Double

            func squeezed(_ y: Double) -> Double {
                y <= from ? y : y >= to ? y - (to - from - kept) : from + (y - from) * kept / (to - from)
            }

            func unsqueezed(_ y: Double) -> Double {
                y <= from ? y : y >= from + kept ? y + (to - from - kept) : from + (y - from) * (to - from) / kept
            }
        }
        static let squeezes = ["indie_dg007": Squeeze(from: 300, to: 2140, kept: 100)]

        /// Floors take their colour from their height over the level's
        /// `elevation` (`hd`): purple, blue at `rampMidAt`, gold.
        static let rampLow: UInt32 = 0x9B72AC
        static let rampMid: UInt32 = 0x567FBA
        static let rampHigh: UInt32 = 0xDFAD65
        static let rampMidAt = 0.52
        /// The open ground (batch 0) is darker.
        static let groundShade = 0.9
        /// Each open floor edge hangs a skirt this deep (scene units), its
        /// top and bottom rows darker by these shares (`Nw`).
        static let skirtDepth: Float = 1.25
        static let skirtTop: Float = 0.72
        static let skirtBottom: Float = 0.43

        /// Landmarks: white, see-through (`Lf`).
        static let landmarkTint: UInt32 = 0xFFFFFF
        static let landmarkAlpha: Float = 0.48

        /// A link's end mark, its side in box px (`i0`).
        enum EndMark: UInt32 {
            case triangle, circle, square

            var size: Float {
                switch self {
                case .triangle: return 8
                case .circle: return 7
                case .square: return 5.5
                }
            }

            /// The shapes on a `canvas` units square (y down): the
            /// triangle's corners (tip first), the circle's radius about the
            /// middle; edges are anti-aliased, and less coverage than
            /// `coverageCut` is left out.
            static let canvas: Float = 32
            static let triangleCorners = [SIMD2<Float>(16, 2), SIMD2<Float>(31, 29), SIMD2<Float>(1, 29)]
            static let circleRadius: Float = 15
            static let coverageCut: Float = 0.15
        }
        struct LinkStyle {
            let colour: UInt32
            let dashed: Bool
            let end: EndMark
        }
        /// OEM's links (`i0`, dark theme); bridges are drawn as decks in `bridgeInk`.
        static let links: [String: LinkStyle] = [
            "rope": LinkStyle(colour: 0xFFFC51, dashed: false, end: .triangle),
            "lift": LinkStyle(colour: 0xFFA232, dashed: false, end: .circle),
            "waterLift": LinkStyle(colour: 0xFFE524, dashed: false, end: .triangle),
            "launch": LinkStyle(colour: 0xAC9CE0, dashed: true, end: .square),
            "jumpMachine": LinkStyle(colour: 0xD96248, dashed: true, end: .square),
            "zipline": LinkStyle(colour: 0xFFC428, dashed: true, end: .circle),
        ]
        static let bridgeInk: UInt32 = 0xE4E4E4
        /// Mechanisms (`aT`): their paths and bodies.
        static let mechanismPath: UInt32 = 0xA3F2EF
        static let rockBody: UInt32 = 0xC2B4A5
        static let lotusBody: UInt32 = 0x83E2CA
        static let boardBody: UInt32 = 0xB7CAD6

        /// A line's width, dash and gap in box px (OEM's 1.3 and 1.5 CSS px looked thin in the disc).
        struct Stroke {
            let width: Float
            let dash: Float
            let gap: Float
        }
        static let solidLine = Stroke(width: 2, dash: 0, gap: 0)
        static let dashedLine = Stroke(width: 2.2, dash: 4, gap: 3)
        static let mechanismLine = Stroke(width: 2.2, dash: 4, gap: 2)

        /// Launch and two-point jump arcs (`n0`): samples, and the rise over
        /// the higher end when a link gives no apex (metres).
        static let arcSamples = 25
        static let arcLift = 3.0
        /// A one-point jump machine's ring (scene units), its points (closed) and lift.
        static let jumpRingRadius: Float = 6
        static let jumpRingPoints = 17
        static let jumpRingLift: Float = 0.75
        /// Zipline ends are raised (metres).
        static let ziplineLift = 0.25
        /// Two launch arcs with ends and apex this close (metres) are drawn once.
        static let linkMatch = 0.15

        /// A centre-line bridge's deck (`yp`): width and side depth (scene
        /// units); points closer on x–z are dropped; joins are mitred, at
        /// most twice as wide (`bridgeMitreLimit`, the mitre's cosine), and a
        /// U-turn's join (`bridgeMinimumMitre`, squared) is squared off.
        static let bridgeWidth: Float = 3.2
        static let bridgeSide: Float = 0.8
        static let bridgeMinimumStep: Float = 1e-4
        static let bridgeMinimumMitre: Float = 1e-6
        static let bridgeMitreLimit: Float = 0.5
        /// A closed bridge deck's bottom lies this far under its top (metres, `Og`).
        static let deckDrop = 0.5

        /// OEM's water wheels (`sT`, three.js shapes): the rims' tube (at
        /// least `tubeMinimum`, else `tubeShare` of the radius) with
        /// `tubeSides` and `rimSegments`, `spokes` spokes and paddles
        /// `paddleShare` of the radius tall; the path circle's points.
        enum Wheel {
            static let tubeMinimum: Float = 0.16
            static let tubeShare: Float = 0.033
            static let tubeSides = 6
            static let rimSegments = 48
            static let spokes = 8
            static let paddleShare: Float = 0.14
            static let pathPoints = 65
        }

        /// The triangle grid's cells on scene x and z.
        static let gridCell: Float = 8
        /// The step (scene units) a view's line is walked in to find where it
        /// passes under a floor through a gap the floors leave open
        static let groundStep: Float = 0.5
        /// A point counts as on a triangle this far outside it (barycentric).
        static let surfaceTolerance: Float = 1e-6
        /// The floor rule (the plan's rule C): a top within this band under
        /// and over a game point (metres), else an edge within `edgeSearch`
        /// on x–z (scene units).
        static let floorBandBelow = 3.0
        static let floorBandAbove = 1.5
        static let edgeSearch: Float = 5
        /// The fit hull's directions round (and its steps pole to pole, half as many).
        static let hullDirections = 16
        /// Areas whose fit leaves out the landmarks' fit points (`Iw`'s `terrainOnly`).
        static let terrainOnlyAreas: Set<String> = ["WL_2", "WL_4", "WL_10"]
        /// Site names stand this far over their point (metres).
        static let siteNameLift = 1.4

        /// Built scenes kept in memory (the shown one and the one before), and
        /// the 3D Map's whole GPU memory: its frames, then the kept scenes in
        /// what is left (`OEMSceneCache.budget`); a level that would pass it alone is refused.
        static let cachedAreas = 2
        static let gpuBudget = 64 * 1024 * 1024

        // MARK: Look

        /// OEM's lights (`$A`): a hemisphere light from the sky and the
        /// ground, a key light that casts the shadow and a fill light, each
        /// shining from its point toward the scene's centre (scene units).
        static let skyLight: UInt32 = 0xF5F8FF
        static let groundLight: UInt32 = 0x8E8A87
        static let hemisphereStrength = 0.94
        static let keyLight: UInt32 = 0xFFF8ED
        static let keyStrength = 2.36
        static let keyFrom = SIMD3<Float>(-550, 670, 460)
        static let fillLight: UInt32 = 0xE6F0FF
        static let fillStrength = 0.43
        static let fillFrom = SIMD3<Float>(450, 260, -540)
        /// A scene wider than `keyDistanceFrom` (scene units) moves the key
        /// light out to `keyReach` times its size, the same way.
        static let keyDistanceFrom: Float = 1000
        static let keyReach: Float = 1.85
        /// three.js's standard material (OEM's `hs`): a non-metal's
        /// reflectance head-on, and each surface's roughness (`gd`, `Lf`, `aT`).
        static let reflectance: Float = 0.04
        static let slabRoughness: Float = 0.86
        static let landmarkRoughness: Float = 0.9
        static let rockRoughness: Float = 0.95
        static let boardRoughness: Float = 0.82
        static let lotusRoughness: Float = 0.72
        /// OEM's height lines on the floors (`gd`): every `contourStep` game
        /// metres, darkening by up to `contourStrength`, a line's half width
        /// within `contourWidth` (game metres); they show only on slopes,
        /// fading in over `contourSlope` and out over `contourFade` (game
        /// metres a pixel spans).
        static let contourStep: Float = 12
        static let contourStrength: Float = 0.3
        static let contourWidth: ClosedRange<Float> = 0.22...1.25
        static let contourSlope: ClosedRange<Float> = 0.06...0.34
        static let contourFade: ClosedRange<Float> = 3...8
        /// The key light's shadow (`$A`, three.js's soft shadows): a depth
        /// map `shadowMapSide` px square, seen square over `shadowReach` of
        /// the scene's size either side, from `shadowNear` to `shadowFar`
        /// times its size; a surface is tested `shadowNormalBias` (scene
        /// units) off itself and `shadowBias` (depth) nearer, at
        /// `shadowTaps` filtered points on a disc `shadowRadius` texels
        /// round, turned by a per-pixel noise; its shadow takes
        /// `shadowStrength` of the key light. Drawn only when the scene or
        /// the floors that cast change. OEM's 2048 px (in the previews, 1024
        /// px blurred the shadows' shapes and left grain at close range).
        static let shadowMapSide = 2048
        static let shadowReach: Float = 0.8
        static let shadowNear: Float = 25
        static let shadowFar: Float = 4
        static let shadowNormalBias: Float = 0.36
        static let shadowBias: Float = -6e-5
        static let shadowTaps = 5
        static let shadowRadius: Float = 1
        static let shadowStrength: Float = 0.76
        /// With a floor picked, every other floor (the ground too) is this
        /// see-through: it casts and takes no shadow and hides nothing (`mm`).
        static let fadedFloorAlpha: Float = 0.13
        /// Bridges are pulled toward the camera over the floors they lie on
        /// (OEM's polygon offset): depth bias and slope bias.
        static let bridgeDepthBias: Float = -1
        static let bridgeSlopeBias: Float = -1

        /// OEM's deck look (its bridge shader, dark theme): diagonal stripes
        /// `stripePeriod` apart (scene units) and `stripeShare` of it wide,
        /// see-through from `stripeOpacity`'s low end (gaps) to its high end
        /// (stripes), blurring to `blurredOpacity` as a stripe narrows from
        /// `blurPixels`' low end to its high end (scene units a pixel spans);
        /// a solid border `border` wide (its edge feathered at most
        /// `featherLimit`); sides and walls `sideShade` darker at
        /// `sideAlpha`. A rainbow bridge is tinted by its place: a wave over
        /// x, z and a slow sine of z (`rainbowWave`: x, z, sine share, sine
        /// rate), its stripes and border mixed `rainbowStripe` and
        /// `rainbowBorder` toward it, darker tints at night (`nightLuma`:
        /// the ink's luminance range), the sides `rainbowSide` of the border.
        enum Deck {
            static let stripePeriod: Float = 1.45
            static let stripeShare: Float = 0.22
            static let stripeOpacity: ClosedRange<Float> = 0.12...0.87
            static let blurredOpacity: Float = 0.44
            static let blurPixels: ClosedRange<Float> = 0.25...0.8
            static let border: Float = 0.25
            static let featherLimit: Float = 0.24
            static let sideShade: Float = 0.65
            static let sideAlpha: Float = 0.96
            static let rainbowWave = SIMD4<Float>(0.042, 0.030, 0.10, 0.072)
            static let rainbowStripe: Float = 0.58
            static let rainbowBorder: Float = 0.68
            static let rainbowSide: ClosedRange<Float> = 0.72...0.74
            static let nightLuma: ClosedRange<Float> = 0.12...0.55
            /// The tints: dark base plus a share of the hue, by night and by day.
            static let stripeTint = (night: SIMD2<Float>(0.08, 0.32), day: SIMD2<Float>(0.38, 0.54))
            static let borderTint = (night: SIMD2<Float>(0.06, 0.38), day: SIMD2<Float>(0.32, 0.62))
        }

        // MARK: Camera

        /// OEM's default view (`Pw`, `Lw`): toward the camera from the
        /// target (scene axes), else the level's own direction; the box of
        /// the level's fit hull on the disc fills `fitShare` of the map's
        /// window (`Layout.mapWindow`), centred on it.
        static let defaultDirection = SIMD3<Float>(0.73, 0.59, 1)
        static let directionOverrides: [String: SIMD3<Float>] = [
            "map01_lv003": SIMD3(0.0241, 0.5, 1),
            "map02_lv002": SIMD3(0.8814, 0.6245, 1),
            "map02_lv010": SIMD3(-0.3829, 0.7359, 1),
        ]
        static let fitShare: Float = 0.96
        /// The depth range reaches this far (scene units) past everything drawn.
        static let depthMargin: Float = 1
        /// The camera's tilt above the horizon (`g0`; owner decision 6: OEM's
        /// lowest), its yaw free.
        static let minimumElevation: Float = 1.8 * .pi / 180
        static let maximumElevation: Float = 83.1 * .pi / 180
        /// A drag across the disc's height turns, or tilts, a full circle (OrbitControls).
        static let turnPerBoxPixel = 2 * Float.pi / Float(HUDCentreBackdrop.frame.height)
        /// The farthest out: this share of the level's default fit; the
        /// closest in is the region's top 2D zoom.
        static let zoomOutShare: Float = 0.5
        /// After a drag's turn the view turns on, slowing with this time
        /// constant (OEM's 0.24 of what is left per 60 Hz frame), until what
        /// is left would move the disc's rim less than `dampingRest` box px;
        /// none under Reduce Motion.
        static let dampingTime: TimeInterval = 0.06
        static let dampingRest: Float = 0.25
        /// Glides (a floor's fit, the reset): smoothstep over this time (`Se`).
        static let floorGlide: TimeInterval = 0.44
        /// Shift + Left and Right turn by `keyTurn`; Shift + Up and Down tilt by `tiltStep`.
        static let keyTurn: Float = 15 * .pi / 180
        static let tiltStep: Float = 5 * .pi / 180

        // MARK: Icons and names

        /// An icon's depth is pulled this far toward the camera (scene units)
        /// and tested against the solid floors, so a floor in front cuts the
        /// part it covers (OEM's `pe`, owner decision 2).
        static let iconPull: Float = 1.6
        /// The markers', badges' and names' pictures share one texture this
        /// many px square, `atlasGutter` px apart; it grows once to
        /// `atlasMaximumSide`, and past that the pictures the last layout did
        /// not use go and the rest are packed again.
        static let atlasSide = 1024
        static let atlasMaximumSide = 2048
        static let atlasGutter = 2
        /// Each picture's bytes start on this boundary in an upload (a blit's alignment on every GPU).
        static let atlasUploadAlignment = 256
        /// A portal's name stands under OEM's three chevrons (`p0`), this
        /// size in box px and `portalArrowGap` over the name, turned on the
        /// disc to the portal's bearing.
        static let portalArrow = CGSize(width: 24, height: 12)
        static let portalArrowGap: CGFloat = 2
        /// A name in the reader's locale, else in these (OEM's `nme`).
        static let nameFallbacks = [Channel.fallbackLocale, "zh-CN"]

        // MARK: Player and Follow

        /// The player's arrow lies flat on its floor, `WorldMapPinMarker.Player`'s
        /// sizes as ground at the view's zoom, grown by 1 / √sin(tilt) up to
        /// `arrowGrowCap` so a tilted view keeps its size on screen; where a
        /// floor stands in front, the arrow shows at `arrowSeeThrough` and
        /// the beam at `beamSeeThrough` of their own (OEM's 24 %). The beam is
        /// at least `beamMinimumWidth` device px wide.
        static let arrowGrowCap: Float = 1.6
        static let arrowSeeThrough: Float = 0.24
        static let beamSeeThrough: Float = 0.3
        static let beamMinimumWidth: Float = 3
        /// The arrow and halo lie on the floor drawn just in front of it (the briefing's decals).
        static let decalDepthBias = MapOperationMetric.Briefing.decalDepthBias
        static let decalSlopeBias = MapOperationMetric.Briefing.decalSlopeBias
        /// The arrow points the way the player walked between two readings
        /// of one level (owner decision 5; OEM's `IA`): a move of at least
        /// `headingMinimumMove` metres that is no jump (farther across than
        /// `jumpAcross` or up or down than `jumpUp`, each a distance plus a
        /// speed times the time between, that time at most `jumpTimeCap`)
        /// and no more than `readingGap` after the last; otherwise the last
        /// way stays. A move under `stillAcross` across and `stillUp` up or
        /// down is standing still: the arrow stays, and nothing is drawn
        /// unless Follow glides the camera back to an arrow left off the middle.
        static let headingMinimumMove = 1.0
        static let jumpAcross = (distance: 80.0, speed: 45.0)
        static let jumpUp = (distance: 120.0, speed: 75.0)
        static let jumpTimeCap: TimeInterval = 2
        static let readingGap: TimeInterval = 4
        static let stillAcross = 0.2
        static let stillUp = 0.4
        /// A reading's glide (`Follow.glide`) draws a frame per `glideStep`
        /// device px the scene or the arrow moves on the disc, at most
        /// `maximumGlideFrames`, no faster than `followFrameInterval`; a move
        /// under `skipGlideBelow` box px lands at once.
        static let glideStep: Float = 2
        static let maximumGlideFrames = 27
        static let followFrameInterval = HUDRuntimeAppearance.lowPowerFrameInterval
        static let skipGlideBelow: CGFloat = 2
        /// A glide's last step counts as its end this close to it (a clock's rounding).
        static let glideEndTolerance = 1e-6

        // MARK: Page

        /// A region with no saved view opens in this one.
        static let startView = OEMMapView.threeD
        /// The 2D and 3D Maps cross-fade over `switchFade`; a new area's scene
        /// fades in over `areaFade` (both cut under Reduce Motion).
        static let switchFade: TimeInterval = 0.2
        static let areaFade: TimeInterval = 0.2
        /// While an area that may be kept on disk builds, or OEM's data loads
        /// as the page appears, the page waits this long with nothing on the
        /// empty disc before the loader shows (no flash of it on open).
        static let preparingDelay = HUDDuration.entrance
        /// A floor picked keeps the turn and tilt and fills this share of the
        /// map's window with its slabs (OEM's `Lt`, of its view).
        static let floorFit: Float = 0.82
        /// The saved key of the mechanisms' paths among the hidden link kinds.
        static let mechanismPathsKey = "mechanismPaths"

        // MARK: Frames

        /// The drawable is the disc at the HUD's scale, at most `density`
        /// px per box px: sharper where the frame lives in tile memory, the
        /// briefing's elsewhere until an Intel Mac is measured. Multisampled
        /// `sampleCount` times (4 always exists; 2 where the GPU has it and
        /// the samples cost video memory). Drawables and frames in flight as
        /// the briefing's.
        static let density = (tileMemory: CGFloat(1.6), videoMemory: MapOperationMetric.Briefing.density)
        static let sampleCount = (tileMemory: 4, videoMemory: 2)
        static let fallbackSampleCount = 4
        static let drawableCounts = MapOperationMetric.Briefing.drawableCounts
        static let framesInFlight = MapOperationMetric.Briefing.framesInFlight
    }

    /// The 3D Map's Overview (owner decision 1): OEM's white-model Diorama
    /// (白模预览), the game's own region-map panel as OEM's site rebuilds it
    /// (`dialScene-CmD3JOv0`, cited by byte offset `DS@n`): one per region,
    /// from OEM's packs on the 3D Map's temporary path, read as untrusted data
    /// (`OEMOverviewFile`, `OEMOverviewPack`), downloaded on first use and
    /// kept with the 3D Map's files. It draws the white models (OEM's
    /// building look with the screen hatch), the contour terrain, rivers and
    /// walls, and each level's plates and glows; it leaves out the backdrop,
    /// the dot grid, the deco crosses, the fog and the effects.
    enum Overview {
        /// A region's pack: its scene file, its mesh pack's name stem and
        /// attribute slots (`nt`), where its region model mounts in OEM's
        /// panel (nil: Dijiang's hull), its level bundles' prefix, the hull's
        /// level, and whether it is Wuling's (its colour and terrain quirks, `uo`).
        struct Pack: Equatable {
            let file: String
            let stem: String
            let slots: [String]
            let mount: String?
            let levelPrefix: String?
            let hullLevel: String?
            let wuling: Bool
        }
        /// The Diorama's folder on the temporary path (`DS@76856`) and its
        /// layout; textures sit in `textures/` under their SHA-256.
        static let folder = "3ca8d583158d1af0"
        static let path = "dial/"
        static let assets = "/assets/"
        static let textures = "textures/"
        static let packVersion = 2
        static let longSlots = ["vertices", "normals", "uv0", "uv1", "uv2", "uv3", "indices", "uv4", "uv5", "uv6", "uv7"]
        static let shortSlots = ["vertices", "normals", "uv0", "uv1", "uv2", "uv3", "indices"]
        /// Weekraid has none: OEM's own is made from the Region data on the fly (`xo`).
        static let packs: [String: Pack] = [
            "Wuling": Pack(file: "atlos-wuling.json", stem: "region02", slots: longSlots, mount: "Region02", levelPrefix: "map02_",
                           hullLevel: nil, wuling: true),
            "Valley_4": Pack(file: "atlos-valley.json", stem: "region01", slots: shortSlots, mount: "Region01", levelPrefix: "map01_",
                             hullLevel: nil, wuling: false),
            "Dijiang": Pack(file: "atlos-dijiang.json", stem: "dijiang", slots: longSlots, mount: nil, levelPrefix: nil,
                            hullLevel: "base01_lv001", wuling: false),
        ]
        /// The panel's nodes the region model hangs from (`qn`), and the level bundles' mounts inside it.
        static let panelBundle = "RegionMap3DPanel"
        static let mountPath = ["RegionRoot", "ZoomRoot", "MoveRoot"]
        static let hullMount = ["RegionRoot", "ZoomRoot"]
        static let buildingsPath = ["ModelNode", "Buildings"]
        static let groundsPath = ["ModelNode", "BuildingGround"]
        static let buildingSuffix = "_building"
        static let groundSuffix = "_ground"
        /// A mounted bundle's root is named with this suffix (paths in `initialMaterials` read it).
        static let cloneSuffix = "(Clone)"
        /// The game's player ring, which OEM's site leaves out.
        static let skippedNodes: Set<String> = ["Equipring"]
        /// A level bundle's level as OEM's 3D index names it (`DS@66500`: the inside levels drop "map02_").
        static let insidePrefix = #"^map0[12]_(?=indie_)"#
        /// Dijiang's hull is turned this far about the vertical (`In`).
        static let hullTurn: Float = 14 * .pi / 180

        /// The looks drawn: OEM's `MinimapTerrain` shader with one of these
        /// keywords; any other shader (the effects, the erosion's points) and
        /// these materials (the deco crosses, the backdrop, the dot grid, the
        /// fog, the mountain's glow) are left out.
        static let shader = "MinimapTerrain"
        static let contourKeyword = "_USE_CONTOUR", buildingKeyword = "_USE_BUILDING", outlineKeyword = "_USE_OUTLINE"
        static let droppedMaterials: Set<String> = ["M_DecoCross", "M_terrain_backGround", "M_map_bg_dot", "M_Region02_fog", "M_mountainGlow"]
        /// The texture each look reads.
        static let contourSlot = "_ContourRamp", buildingSlot = "_MinimapBuildingTex", outlineSlot = "_BuildingTex"
        /// The material values each look reads (OEM's names, `Qn`); a material missing one is left out.
        static let commonFloats = ["_Alpha", "_Lightness", "_SrcBlend", "_DstBlend", "_ZTest", "_MiniMapZWrite", "_CullMode"]
        static let contourFloats = ["_HeightInterval", "_Width", "_MinWidth", "_ContourSmooth", "_ContourFresnelMin", "_ContourFresnelMax",
                                    "_ContourFresnelIntensity", "_TerrainFresnelMin", "_TerrainFresnelMax", "_TerrainNormalSmoothness",
                                    "_ContourColorIntensity", "_TerrainColorIntensity", "_TerrainEdgeBlurIntensity", "_TerrainEdgeBlurSmoothness",
                                    "_RegionMapEditor"]
        static let buildingFloats = ["_RimMin", "_RimMax"]
        static let contourColours = ["_MountainFresnelColor", "_MountainFresnelColor2", "_HDir"]
        static let buildingColours = ["_InnerColor", "_OuterColor"]
        static let outlineColours = ["_OutlineColor", "_ContentColor"]
        /// OEM's height axis, the only one the terrain may use (the shader reads the model's height).
        static let heightAxis = SIMD3<Float>(0, 1, 0)
        static let disableDepthTest = "_DisableZTest", alphaTest = "_EnableAlphaTest"
        /// A texture's sampling when its table says nothing (`uo`): clamped
        /// for these, linear (not sRGB) for names matching `linearTextures`.
        static let clampTextures: Set<String> = ["T_contour_ramp", "map_building_light_hover"]
        static let linearTextures = "ramp|bloom|mask|noise|flow|stencil|deco_ring|watch_ring|plus_fx"
        /// Unity's wrap modes in a texture's sampler: 1 clamps.
        static let wrapClamp = 1
        /// Unity's blend factors (`_SrcBlend`, `_DstBlend`): premultiplied
        /// over (One, OneMinusSrcAlpha) and additive (One, One); any other pair is left out.
        static let blendOne = 1, blendOneMinusSourceAlpha = 10
        /// Unity's depth test "Always" (`_ZTest`; LessEqual otherwise) and cull modes (`_CullMode`: 0 none, 1 front, 2 back).
        static let depthAlways = 8
        static let cullFront = 1, cullBack = 2
        /// Wuling's colours OEM reads as sRGB and turns linear, and its
        /// terrain materials whose zero auxiliary normal faces nothing (`uo`).
        static let linearColours = ["M_building": ["_InnerColor", "_OuterColor"], "M_building01": ["_InnerColor", "_OuterColor"],
                                    "M_river": ["_InnerColor", "_OuterColor"],
                                    "M_countor_map02_miasma": ["_MountainFresnelColor", "_MountainFresnelColor2"],
                                    "M_countor_map02_river": ["_MountainFresnelColor", "_MountainFresnelColor2"]]
        static let zeroAuxMaterials: Set<String> = ["M_countor_map02_miasma", "M_countor_map02_river"]
        /// The draw order by material name (`qn`'s native list), first match;
        /// else the renderer's own sorting order. Equal orders draw the farther first.
        static let drawOrders: [(pattern: String, order: Int)] = [
            (#"^M_countor_map02_(river|miasma)|^M_river"#, 6), (#"^M_countor(?:_map02)?$"#, 0), (#"^M_(Region0[12]_)?buildingGlow(?:_|$)"#, 5),
            (#"^M_(Region0[12]_)?buildingGround"#, 6), (#"^M_building$|^M_GreatWall"#, 20), (#"^M_(Region0[12]_)?buildingGlowHover"#, 21),
        ]
        /// The hull draws in the white models' place, with their material's values (its hatch).
        static let hullOrder = 20
        static let hullMaterial = "M_building"

        /// A level lit (the player's, the one under the pointer): Wuling's
        /// packs say how (`hoverTracks`); elsewhere OEM's defaults (`kn`):
        /// white models `litLightness` times as light, the hover glows at
        /// `litGlow` and their shadows at `litShadowGlow`; Dijiang's hull
        /// turns `hullLitShare` of the way to `hullLit`. Shown at once (no fade).
        static let litLightness: Float = 1.4
        static let litGlow: Float = 1
        static let litShadowGlow: Float = 0.1
        static let hoverGlowPattern = #"^Glow\d+(_shadow)?_hover$"#
        static let lightnessProperty = "_Lightness", alphaProperty = "_Alpha"

        /// The white models' screen hatch, drawn in the shader in place of
        /// OEM's `T_building_lines` (1024 px: one diagonal band of grey 100
        /// over black per tile, from `hatchBand` of the tile's diagonal),
        /// tiled across the frame as the material's scale says.
        static let hatchLevel: Float = 100 / 255
        static let hatchBand: ClosedRange<Float> = 0.257...0.75

        /// Dijiang's hull (`In`): OEM's sky, ground, key and fill lights
        /// (the 3D Map's), its shade's headroom, a faint rim and the hatch,
        /// creases from `hullCrease`, front faces at `hullFront`, back faces at `hullBack`.
        static let hullShade: Float = 0.84
        static let hullRim: Float = 0.035
        static let hullRimPower: Float = 3
        static let hullHatch: Float = 0.10
        static let hullCrease: ClosedRange<Float> = 0.80...0.97
        static let hullFaceMix = (base: Float(0.35), crease: Float(0.65))
        static let hullFront: Float = 0.62
        static let hullBack: Float = 0.12
        static let hullLit = SIMD3<Float>(0.94, 0.955, 0.97)
        static let hullLitShare: Float = 0.2

        /// OEM's camera on the panel (`ho`, `mo`): the default view as
        /// the panel faces it, a drag turning up to `yawRange` and tilting up
        /// to `pitchRange` from it (`turnPerPixel` and `tiltPerPixel` per box
        /// px), zoomed in to `closestHalfHeight` panel units over the disc's
        /// half height and out to the fit (`Scene.fitShare` of the map's window).
        static let yawRange: Float = 50 * .pi / 180
        static let pitchRange: Float = 28 * .pi / 180
        static let turnPerPixel: Float = 0.35 * .pi / 180
        static let tiltPerPixel: Float = 0.25 * .pi / 180
        static let closestHalfHeight: Float = 200

        /// Checks on OEM's files (untrusted input), caps far above today's
        /// packs (Wuling: 37 bundles, 66 meshes, 126,000 vertices).
        static let maximumMeshes = 1024
        static let maximumBundles = 256
        static let maximumNodes = 16_384
        static let maximumMaterials = 1024
        static let maximumTextures = 512
        static let maximumSubMeshes = 64
        static let maximumRendererMaterials = 16
        static let maximumTracks = 1024
        static let maximumDepth = 64
        static let maximumVertices = 1_000_000
        static let maximumIndices = 3_000_000
        static let maximumScale: Double = 10_000
        static let textureMaximumBytes = 1024 * 1024
        static let textureMaximumPixels = 4096 * 4096
        static let textureFilePattern = #"^[0-9a-f]{64}\.webp$"#
        /// Textures drawn: one channel (a plate's outline, a glow's alpha)
        /// at most `textureSide` px, the contour ramp in colour; together
        /// within `textureBudget` (mipmaps counted), sides halved until they fit.
        static let textureSide = 512
        static let textureBudget = 10 * 1024 * 1024
        /// The disk names of a region's files start with this (kept and evicted together).
        static let diskPrefix = "dial_"
        /// Hex digits of a texture's SHA-256 in its disk name (a name is at most 64 characters).
        static let diskHashDigits = 48
    }

    enum Tile {
        /// OEM's tile images are this many pixels square, drawn into the
        /// region's `tileSize` (200) map pixels.
        static let imagePixels = 500
        /// The tiles one view holds per floor, the ones nearest the centre first.
        static let visibleLimit = 64
        /// While a gesture runs, the view's tiles are worked out at most this
        /// often (seconds); a settled camera works them out at once.
        static let gestureRefresh: TimeInterval = 0.12
        /// A missing tile shows the nearest coarser one held in memory, at
        /// most this many levels up, until it loads.
        static let fallbackLevels = 2
        /// Decoded tile images the map's layers hold at most (the loader's memory budget).
        static let heldBytes = Cache.memoryBytes
        /// A satellite image's layer order over the main floor's image of the
        /// same zoom standing under it (orders are the tiles' zooms, coarser under finer).
        static let satelliteRaise: CGFloat = 0.5
        /// The 2D map that takes the 3D Map's place zooms out while OEM's
        /// picture leaves the disc's middle empty (`OEMSurface.zoomOutToPicture`):
        /// the middle is the square `pictureArea` of the disc's side across,
        /// looked at in `pictureSamples` × `pictureSamples` spots, and it is
        /// empty where more than `emptyShare` of them show no picture. On the
        /// 2D Map a spot shows none where the images drawn there together,
        /// over black, go over `litLevel` (of 255) in no colour channel: none
        /// drawn, transparent, or as dark as the flat colours OEM draws round
        /// its floors (Valley IV's rim round a hole, its channels mostly 16 to
        /// 40; Dijiang's grey surround, its largest channel mostly 56 to 63).
        /// Satellite images draw no such rim, and their dark ground is picture:
        /// there a spot shows none where the images drawn there together stay
        /// under `clearAlpha` (of 255) in alpha: none drawn, or transparent.
        /// The zoom out stops once at least the rest (1 − `emptyShare`) shows
        /// picture
        static let pictureArea: CGFloat = 0.5
        static let pictureSamples = 21
        static let emptyShare = 0.9
        static let litLevel: UInt8 = 64
        static let clearAlpha: UInt8 = 16
    }

    /// The 2D Map's camera: flat and top-down (D7; the 3D Map turns and tilts
    /// with `OEMOrbitCamera`, its numbers in `Scene`). OEM's zoom Z shows one plane unit
    /// as 2^(Z − `maxNativeZoom`) OEM screen pixels; one OEM pixel is
    /// `boxPixels` content-box px, so OEM's zoom 0 fits a region in the 860 px disc.
    enum Camera {
        static let boxPixels: Double = 1
        /// The centre may leave the area with map images by this much (box px).
        static let panMargin: CGFloat = 48
    }

    /// The points picture (painted on the map's own paint queue).
    enum Points {
        /// A point ID's length in characters (OEM's are 9 to 11 digits); route
        /// records name their points by the same IDs.
        static let idLength = 1...32
        /// The picture reaches this share of the disc past its edge on every
        /// side while the pixel cap allows, so a short pan uncovers no marker.
        static let padding: CGFloat = 0.125
        /// The hit grid's cell (box px) and the reach a marker may draw past
        /// its point (box px), so markers at the picture's edge are drawn whole.
        static let hitCell: CGFloat = 64
        static let reach: CGFloat = 64
        /// A settled picture counts as covering the disc within this (box px),
        /// so a picture of exactly the disc does through the plane round trip.
        static let coverageTolerance: CGFloat = 0.5
        /// The most markers offered to VoiceOver, the ones nearest the disc's centre first.
        static let accessibilityItems = 64
        /// Space: the open card's point moves to its next state, as a click on its icon.
        static let advanceKeyCode: UInt16 = 49
    }

    /// OEM's primary accents (its website palette, Atlos `canvasMarkerPaint.ts`
    /// and `canvasMarkerPalette.module.scss`), named once for the floor
    /// badges, the area borders and the routes. L4 is the mix of L3 and L5.
    enum Palette {
        static let l1: UInt32 = 0xFDFF95
        static let l2: UInt32 = 0xFFE524
        static let l3: UInt32 = 0xFF8B38
        static let l4: UInt32 = 0xEC7740
        static let l5: UInt32 = 0xD96248
        static let l6: UInt32 = 0xBD1D20
        /// OEM's relation colour: butterfly links and the area borders' hairline.
        static let relation: UInt32 = 0xFFFC51
    }

    /// The map switches' defaults (OEM's `ui-prefs`: stacking on, area
    /// borders off, place names on), used until the user changes one.
    enum Display {
        static let stacks = true
        static let showsBorders = false
        static let showsNames = true
    }

    /// OEM's marker, in its canvas units (screen points, y down, origin at the
    /// anchor). Markers keep this size at every zoom.
    enum Marker {
        /// `noFrame` types: the icon alone, 50 × 50, anchored at its centre
        /// (framed markers are anchored at their bottom centre).
        static let bareSize = CGSize(width: 50, height: 50)
        /// The frame is drawn around a centre this far above the anchor.
        static let frameCentreLift: CGFloat = 16
        static let discRadius: CGFloat = 14
        static let ringRadius: CGFloat = 17
        static let ringWidth: CGFloat = 2
        /// The disc's base fill; it mixes toward `HUDColor.yellow` as a
        /// marker is selected or collected (OEM's `accent(v)`, D6).
        static let discFill: UInt32 = 0xF8F8F8
        static let discShadowBlur: CGFloat = 10
        /// The icon fills a 32-point box (cover fit) inside the frame.
        static let iconBox: CGFloat = 32
        /// The pointer under the frame: a triangle from the frame centre,
        /// moved down by `arrowSelectedDrop` when selected (no sub icon).
        static let arrowLeft = CGPoint(x: -5, y: 18)
        static let arrowRight = CGPoint(x: 5, y: 18)
        static let arrowTip = CGPoint(x: 0, y: 25)
        static let arrowSelectedDrop: CGFloat = 2
        static let arrowShadowAlpha: CGFloat = 0.7
        static let arrowShadowBlur: CGFloat = 4
        /// A resource's sub icon (contain fit) beside the frame.
        static let subIconOffset = CGPoint(x: 36, y: 0)
        static let subIconSize: CGFloat = 40
        /// Hover lifts a marker (a cluster by half as much).
        static let hoverLift: CGFloat = 5
        static let clusterHoverLift: CGFloat = 2.5
        /// OEM's rings around a framed marker (radius 15 + its offset), in
        /// `discFill` at `ringWidth`: a goal's halo (offset 6, full alpha;
        /// kept while hovered), and the hover ring of a single (offset 8) and
        /// of a group (offset 10). Bare icons get none.
        static let goalHaloRadius: CGFloat = 21
        static let hoverRingRadius: CGFloat = 23
        static let clusterHoverRingRadius: CGFloat = 25
        static let hoverRingAlpha: CGFloat = 0.4
        static let clusterHoverRingAlpha: CGFloat = 0.6
        /// Collected: framed markers draw at this alpha, bare icons and sub
        /// icons at `collectedIconAlpha`.
        static let collectedAlpha: CGFloat = 0.3
        static let collectedIconAlpha: CGFloat = 0.5
        /// The main floor under another floor's images (OEM's brightness 0.5).
        static let dimmedFloorBrightness: CGFloat = 0.5
        /// Hit areas: a framed marker's square is centred `frameCentreLift`
        /// above the point; a bare icon's on the point.
        static let framedHitSize: CGFloat = 32
        static let bareHitSize: CGFloat = 50
        /// A framed marker's drawn width: its ring's outer edge on both sides.
        static let framedWidth: CGFloat = 2 * (ringRadius + ringWidth / 2)
    }

    /// The floor badge on points off the main floor: the floor ID in a pill.
    enum FloorBadge {
        static let fontSize: CGFloat = 10.5
        static let height: CGFloat = 16
        static let minimumWidth: CGFloat = 16
        /// Width = max(`minimumWidth`, text width + `padding`).
        static let padding: CGFloat = 6
        static let cornerRadius: CGFloat = 8
        /// Its top-left corner from the anchor: framed (`framedCorner` − width,
        /// −`framedCorner`); bare (−width / 2, `bareTop`).
        static let framedCorner: CGFloat = 23.2
        static let bareTop: CGFloat = -25

        struct Colours: Equatable { let fill: UInt32; let text: UInt32 }
        /// OEM's website palette (Atlos `canvasMarkerPaint.ts` and
        /// `canvasMarkerPalette.module.scss`): L1 to L6 from its primary
        /// accents (L4 is the mix of L3 and L5), B1 to B4 from its secondary
        /// accents. Text is the website's dark text on L1 to L4 and its light
        /// text on L5, L6 and B1 to B4 (L5 light, as OEM's site shows it).
        static let darkText: UInt32 = 0x000000
        static let lightText: UInt32 = 0xF8F8F8
        static let upper: [Colours] = [
            Colours(fill: Palette.l1, text: darkText), Colours(fill: Palette.l2, text: darkText),
            Colours(fill: Palette.l3, text: darkText), Colours(fill: Palette.l4, text: darkText),
            Colours(fill: Palette.l5, text: lightText), Colours(fill: Palette.l6, text: lightText)
        ]
        static let lower: [Colours] = [
            Colours(fill: 0x3262C9, text: lightText), Colours(fill: 0x1D48BD, text: lightText),
            Colours(fill: 0x3427BC, text: lightText), Colours(fill: 0x431DBE, text: lightText)
        ]

        /// The badge for a point's tier (0 is the main floor and has none);
        /// floors past the ramp's end keep its last colour.
        static func colours(tier: Int) -> Colours? {
            guard tier != 0 else { return nil }
            let ramp = tier > 0 ? upper : lower
            return ramp[min(ramp.count, abs(tier)) - 1]
        }
    }

    /// The count on a cluster marker (filled with `HUDColor.yellow`, D6).
    enum ClusterBadge {
        static let fontSize: CGFloat = 11.5
        static let height: CGFloat = 18
        static let minimumWidth: CGFloat = 18
        static let padding: CGFloat = 8
        static let cornerRadius: CGFloat = 9
        /// Its top-left corner from the anchor: framed (`framedCorner` − width,
        /// −`framedCorner`); bare (`bareCorner` − width, −`bareCorner`), where
        /// the fill keeps `bareAlpha`.
        static let framedCorner: CGFloat = 24
        static let bareCorner: CGFloat = 23
        static let bareAlpha: CGFloat = 0.9
    }

    /// One marker per type per spot, at every zoom (`OEMGrouping`); a
    /// marker's width is `Marker.framedWidth` or `bareHitSize`.
    enum Cluster {
        /// Distances are measured at a level's lowest zoom: the level less this.
        static let levelEdge = 0.5
        /// The clean-up passes that merge groups whose means drifted within one width.
        static let mergePasses = 4
        /// A spread ring's first circle holds at most this many members.
        static let ringPerCircle = 8
        /// The thin line from a ring member to its real spot.
        static let ringLineWidth: CGFloat = 1
        static let ringLineAlpha: CGFloat = 0.6
    }

    /// Place names: at or below `subZoom` only the sub-area names show (when
    /// the region has any), above it only the site names. The zoom is OEM's
    /// site's for the map at the size the disc shows it on screen
    /// (`OEMSurface.siteZoom`). OEM's sizes and wrap widths (site names are
    /// upper case).
    enum Labels {
        static let subZoom: Double = 0.25
        /// OEM's swap between the two kinds (its useLabel and label styles):
        /// the names shown fade out, then the other kind fades in, both ease-in-out.
        static let swapOut: CFTimeInterval = 0.2
        static let swapIn: CFTimeInterval = 0.3
        static let siteFontSize: CGFloat = 15
        static let siteWrapWidth: CGFloat = 140.8
        static let subFontSize: CGFloat = 18
        static let subWrapWidth: CGFloat = 153.6
        /// OEM's dark-theme label ink (the map stays dark).
        static let ink: UInt32 = 0xF5F0EB
        static let siteWeight = HUDFontWeight.semibold
        static let subWeight = HUDFontWeight.bold
        static let siteTracking: CGFloat = 0.04
        static let lineHeight: CGFloat = 1.15
        /// The hard shadow under a name (its own glyph buffer), for OEM's text shadow.
        static let shadowOffset = CGSize(width: 0, height: 1.5)
        static let shadowAlpha: CGFloat = 0.85
        /// A name wraps onto at most this many lines.
        static let maximumLines = 2
    }

    /// The player marker (D5; the account reads the position on its own
    /// cadence, `HypergryphAccountController.positionInterval`).
    enum Position {
        /// The player marker while the player is offline in game or the reads
        /// stopped after failures (shown as last seen).
        static let offlineOpacity: Float = 0.45
        /// The player marker is Map's pin at Terra's player scale.
        static let markerScale = MapOperationMetric.playerScale
    }

    /// Follow (D13): the player marker glides to each reading like Map's
    /// fly-to; while Follow is on, the camera glides with it over the same
    /// time and pace, so the player stays at the centre.
    enum Follow {
        static let glide = MapOperationDuration.flyTo
        /// The zoom Follow settles at when it starts from further out.
        static let zoom: Double = 3
    }

    /// OEM's opening (Map & Operation's intro, `MapIntro` and `OEMIntro`):
    /// its steps, sizes and colours are Map & Operation's. It plays on OEM's
    /// first loading showing of each day; the day it was used is one date
    /// string in the user's defaults under `dayKey` (`HUDDailyMark`).
    enum Intro {
        static let dayKey = "oemOpeningLastDay"
    }

    /// The page's controls over the map, in content-box px (the disc's centre
    /// is `HUDCentreBackdrop.centre`). Everything stays inside the module's
    /// 440 × 440 frame and the map's input circle, clear of the shell's bottom plates.
    enum Layout {
        /// The vertical floor strip on the right: `floorRows` whole buttons
        /// show, and it scrolls past them (Wuling's 11 floors).
        static let floorRows = 8
        static let floorStrip = CGRect(x: 546, y: 132, width: 40,
                                       height: CGFloat(floorRows) * (HUDSegmentedControl.height + HUDSegmentedControl.gap) - HUDSegmentedControl.gap)
        /// The area strip on the left (Part I): the floor strip's mirror.
        static let areaStrip = CGRect(x: HUDMetric.box.width - floorStrip.maxX, y: floorStrip.minY, width: floorStrip.width, height: floorStrip.height)
        /// OEM's region logos on the region tabs.
        static let regionLogoSize: CGFloat = 18
        /// The lower-left Filter button; its panel stands above it (`Panel`).
        static let filterButton = CGPoint(x: 24, y: 480)
        /// The lower right, right-aligned: the Follow button (or the account
        /// line, one row up where it leaves the credit too little room) on
        /// the Filter button's row, and one row over it the note that OEM's
        /// data needs an app update.
        static let lowerRight: CGFloat = 566
        static let followTop: CGFloat = 480
        static let noticeTop: CGFloat = 452
        /// The map-view switch in the header: this wide per segment (3D Map,
        /// 2D Map and, where the region has it, Satellite), so Japanese
        /// 3Dマップ and 2Dマップ with their icons (87 box px) fit two segments.
        static let mapViewSegment: CGFloat = 90
        /// The point card, on the side of the disc away from the point: the
        /// right one stops short of the floor strip, the left one is its
        /// mirror, clear of the area strip.
        static let cardSize = CGSize(width: 232, height: 176)
        static let cardTop: CGFloat = 132
        static let cardInset: CGFloat = 12
        static let cardRight: CGFloat = 306
        static let cardSides: (left: CGFloat, right: CGFloat) = (HUDMetric.box.width - cardRight - cardSize.width, cardRight)
        static let cardIcon: CGFloat = 36
        /// The card's Collected tick, in the icon's `cardIcon` box: OEM's
        /// corner brackets (`tickBracket` long, `tickLineWidth` wide) around
        /// the icon at `tickIconAlpha`, `tickIconInset` inside them; the check
        /// fills the icon's box (OEM's), and once collected stands in front
        /// at `tickCheckScale` of it.
        static let tickBracket: CGFloat = 8
        static let tickLineWidth: CGFloat = 1.5
        static let tickIconInset: CGFloat = 4
        static let tickCheckScale: CGFloat = 0.8
        static let tickIconAlpha: CGFloat = 0.8
        /// A type's name too long for the card's title line, even shrunk, wraps onto at most this many lines.
        static let cardTitleLines = 2
        /// The line at the disc's centre for an answer no retry changes (no
        /// 3D map for the area or the place, none on this Mac, a region's
        /// data needing an app update); the open filter panel shows a
        /// region's in its grid instead.
        static let emptyLineWidth: CGFloat = 320
        /// The map's clear window in the 3D views (box px): between the area
        /// strip and the floor strip, `rowGap` clear of each, from the
        /// strips' top to `rowGap` over the Filter and Follow row. A side
        /// with no strip (a region with one area, a level with one floor, the
        /// Overview) opens to where that strip's outer edge would be. The
        /// default views fit their area into it, centred on it, so no
        /// control covers it and the rim fade spares it.
        static func mapWindow(areaStrip: Bool, floorStrip: Bool) -> CGRect {
            let left = areaStrip ? Self.areaStrip.maxX + HUDMetric.rowGap : Self.areaStrip.minX
            let right = floorStrip ? Self.floorStrip.minX - HUDMetric.rowGap : Self.floorStrip.maxX
            return CGRect(x: left, y: cardTop, width: right - left, height: filterButton.y - HUDMetric.rowGap - cardTop)
        }
    }

    /// The filter panel, rebuilt like OEM's website: one card per category in
    /// OEM's order, each a header and a grid of the region's types (icon,
    /// name, collected / total). Over the disc's left and centre, from the
    /// card top down to just above the Filter button; the card gaps, padding,
    /// column gap and icon-to-text gap are `HUDMetric.rowGap`, the cell icon
    /// `Layout.cardIcon`.
    enum Panel {
        /// OEM's default sidebar width, for three columns.
        static let width: CGFloat = 500
        /// The disc's edge the panel stands at, for Map & Operation's panel
        /// moves (`MapOperationPanel.slideIn`): the left.
        static let side: CGFloat = -1
        /// While the panel is open the area strip under it steps aside to the
        /// left as Map & Operation's list does for its panel, and the update
        /// notice to the right as its LOCATION block (box px).
        static var areaStripAside: CGFloat { -MapOperationMetric.List.hideShift * MapOperationMetric.demoScale }
        static var noticeAside: CGFloat { MapOperationMetric.Location.hideShift * MapOperationMetric.demoScale }
        static let frame = CGRect(x: Layout.filterButton.x, y: Layout.cardTop, width: width,
                                  height: Layout.filterButton.y - HUDMetric.rowGap - Layout.cardTop)
        static let inset: CGFloat = 12
        static let separator: CGFloat = 14
        static let columns = 3
        /// The map switches (stacking, area borders, place names) side by
        /// side in one row of the pinned footer.
        static let switchColumns = 3
        /// The eye button's 30 plus `HUDMetric.rowGap`.
        static let headerHeight: CGFloat = 36
        static let categoryIcon: CGFloat = 16
        static let cellHeight: CGFloat = 48
        static let cellPadding: CGFloat = 4
        /// The light bar down a shown cell's left edge.
        static let barWidth: CGFloat = 3
        /// The collected share's yellow fill (OEM uses 0.8; lower keeps the
        /// light name readable without OEM's text shadow), and a complete type's orange.
        static let progressAlpha: CGFloat = 0.5
        static let completeAlpha: CGFloat = 0.7
        /// Rows built past the visible ones on each side while scrolling.
        static let prefetchRows = 2
        /// OEM's card order (Atlos `markFilter` sections); a category OEM adds later goes after, by key.
        static let sectionOrder = ["collection", "archives", "exploration", "natural", "valuable", "combat", "npc", "facility", "mob", "boss"]
        /// The card (OEM's Archives) whose header has OEM's Intel Hub button,
        /// which opens `Site`'s Intel Hub.
        static let intelHubSection = "archives"
        /// The 3D Map's card: its key (never saved as open or closed), its
        /// cells' keys (`layerSection` + "." + an item), the landmarks' item,
        /// and the link kinds named by OEM's marker types.
        static let layerSection = "layer3d"
        static let landmarksItem = "landmarks"
        /// The Overview's switch (owner decision 1), first in the card; its
        /// picture a see-through white block with `overviewStripes` of the hatch.
        static let overviewItem = "overview"
        static let overviewStripes = 3
        static let linkTypeNames = ["rope": "rope", "launch": "boing_mushroom", "jumpMachine": "bounce_device", "zipline": "zipline_pylon"]
        /// Its cells (no count line) give a long name this many lines.
        static let uncountedNameLines = 2
        /// A cell's picture of a link: a line across `swatchInset` in from each corner.
        static let swatchInset: CGFloat = 0.2
    }

    /// The jump to an area, like OEM's website: a glide to OEM's fixed zoom
    /// at the area's centre, then the area's outline flashes (fade in, hold,
    /// fade out, OEM's 1.9 s) in the theme's yellow, its line and glow kept
    /// at these screen sizes.
    enum Subarea {
        static let zoom: Double = 1
        /// OEM lists a region's areas only when it has at least this many.
        static let minimumAreas = 2
        static let flashIn: TimeInterval = 1.0
        static let flashHold: TimeInterval = 0.5
        static let flashOut: TimeInterval = 0.4
        static let lineWidth: CGFloat = 4
        static let glowRadius: CGFloat = 8
        static let fillAlpha: Float = 0.3
        /// The two keys right of P on any layout (`[` and `]` on US): previous and next area, wrapping.
        static let previousKeyCode: UInt16 = 33
        static let nextKeyCode: UInt16 = 30
    }

    /// The area borders switch (OEM's `subregion-boundary` CSS): every area
    /// of the shown region outlined. The line and the fill use the theme's
    /// `HUDColor.yellow` (OEM's dark-theme `--boundary`); the fill and the
    /// hairline share one layer at `fillPathAlpha`, as OEM's one fill path,
    /// so the fill shows at `fillAlpha` × `fillPathAlpha`. Widths and dashes
    /// are screen points at every zoom.
    enum Boundary {
        static let lineWidth: CGFloat = 2
        static let lineDash: [CGFloat] = [5, 3]
        static let lineAlpha: CGFloat = 0.8
        static let fillAlpha: CGFloat = 0.2
        static let hairlineWidth: CGFloat = 1
        static let hairlineDash: [CGFloat] = [2, 2]
        static let hairline = Palette.relation
        static let fillPathAlpha: Float = 0.6
        /// Turning the borders on or off fades them over this long (none under Reduce Motion).
        static let fade: TimeInterval = 0.3
    }

    /// OEM's per-point routes (the manifest's `behaviors`, `OEMBehaviorIndex`):
    /// Aurylene trails, Guiding Butterflies' routes and links to their chest,
    /// and a Locked Crate's lines to its unlock bubbles, drawn for the point
    /// whose card is open (and the hovered one). Sizes are screen points at
    /// every zoom (OEM's canvas pixels); the butterfly colour is the theme's
    /// `HUDColor.yellow` (D6), the others OEM's own.
    enum Behavior {
        /// The only route data this build reads (anything else shows no routes).
        static let schemaVersion = 6
        static let encoding = "tuple-v1"
        /// A record past these limits, or with a position outside its
        /// region's map bounds (`OEMRegion.bounds`), is left out.
        static let maximumPoints = 4096
        static let maximumStages = 64
        static let maximumLines = 256
        /// One point's routes draw at most this many lines (and unlock bubbles)
        /// and dots, in draw order. The heaviest real point, the WL_5 chest
        /// `23200100105`, draws about 16 lines.
        static let maximumSceneLines = 64
        static let maximumSceneDots = 256
        /// A Locked Crate's unlock bubbles.
        static let helpers = 3
        /// Trail points closer than this (plane units) merge before the spline.
        static let mergeDistance: CGFloat = 0.01
        /// A pivot smaller than this leaves a trail's spline unsolved (OEM's `ha`).
        static let solverTolerance = 1e-9
        /// A butterfly route's segment whose points all lie within this of its
        /// first (map units) is left out (OEM's `gK`).
        static let segmentMinimum = 0.01

        static let aurylene = Palette.l2
        static let unlock = Palette.l1
        static let relation = Palette.relation
        /// The red band that runs along an Aurylene trail.
        static let flow = Palette.l6

        struct Line: Equatable {
            let width: CGFloat
            /// Empty for a solid line.
            let dash: [CGFloat]
            let alpha: CGFloat
        }
        static let trailLine = Line(width: 2.5, dash: [], alpha: 1)
        static let relationLine = Line(width: 2.5, dash: [5, 5], alpha: 1)
        static let butterflyLine = Line(width: 2.75, dash: [], alpha: 1)
        static let butterflyDashLine = Line(width: 1.7, dash: [4, 5], alpha: 0.95)
        static let unlockLine = Line(width: 2, dash: [3, 4], alpha: 1)

        struct Dot: Equatable {
            let radius: CGFloat
            let stroke: CGFloat
            let filled: Bool
        }
        /// At a relation's far end.
        static let endDot = Dot(radius: 5, stroke: 1, filled: true)
        /// At every butterfly of a route.
        static let butterflyDot = Dot(radius: 3.5, stroke: 1, filled: false)
        /// At a branch stage's centre.
        static let branchDot = Dot(radius: 4, stroke: 1.5, filled: true)
        /// An unlock bubble's picture (`OEMBehaviorIndex.unlockIcon`), and the dot standing in while it loads.
        static let bubbleSize: CGFloat = 48
        static let standInDot = Dot(radius: 5, stroke: 1, filled: true)

        /// OEM's drop shadow (`drop-shadow(0 1px 3px rgba(0,0,0,.9))`), drawn
        /// as a black casing under each line, `shadowRadius` wider on each
        /// side and `shadowOffset` lower, at `casingAlpha` (half the shadow's:
        /// a solid casing reads darker than a blurred shadow).
        static let shadowAlpha: CGFloat = 0.9
        static let shadowOffset: CGFloat = 1
        static let shadowRadius: CGFloat = 1.5
        static let casingAlpha = shadowAlpha / 2

        /// A line draws in from its start over min(`maximum`, `minimum` + `k`
        /// × √length in map units) seconds (OEM's `AK`), one after another in
        /// record order (a branch's members and a crate's three lines together).
        struct DrawIn: Equatable {
            let minimum: TimeInterval
            let maximum: TimeInterval
            let k: TimeInterval

            func duration(mapLength: Double) -> TimeInterval {
                min(maximum, minimum + k * max(0, mapLength).squareRoot())
            }
        }
        static let trailDrawIn = DrawIn(minimum: 0.32, maximum: 1.2, k: 0.080)
        static let butterflyDrawIn = DrawIn(minimum: 0.16, maximum: 0.68, k: 0.042)
        static let unlockDrawIn = DrawIn(minimum: 0.5, maximum: 1.4, k: 0.090)
        static let relationDrawIn = DrawIn(minimum: 0.22, maximum: 0.76, k: 0.052)
        /// Ease-out cubic (`CAMediaTimingFunction` control points).
        static let drawInCurve: (Float, Float, Float, Float) = (0.215, 0.61, 0.355, 1)
        /// A whole draw-in longer than this is sped up to fit it.
        static let sequenceCap: TimeInterval = 9

        /// The red band along an Aurylene trail (OEM's `qd` and `RK`): it runs
        /// from the trail's start to its end once every `cycle` and wraps; full
        /// red within ±`core` of the band's length around its middle, fading
        /// back to the trail's colour with a smoothstep over the next
        /// `shoulder`, drawn as `steps` even steps of mixed colour (OEM fills
        /// each short piece with a gradient). Its length is `share` of the
        /// trail's on-screen length, kept within `minimum` and `maximum` (pt).
        enum Band {
            static let cycle: TimeInterval = 1.55
            static let core: CGFloat = 0.15
            static let shoulder: CGFloat = 0.35
            static let steps = 5
            static let share: CGFloat = 0.15
            static let minimum: CGFloat = 16
            static let maximum: CGFloat = 40
        }
    }

    /// Main-thread budgets (seconds) checked by the OEM benchmark rows.
    enum Budget {
        /// Pan, wheel, pinch, hover, a position update and a Follow step.
        static let camera: TimeInterval = 0.001
        /// Region, floor, satellite, filter and Collected changes.
        static let levelChange: TimeInterval = 0.008
        /// Decoded data or images landing from a worker.
        static let landing: TimeInterval = 0.016
        /// Image layers installed per frame, and that frame.
        static let imageInstallsPerFrame = 4
        static let installFrame: TimeInterval = 1.0 / 60
    }

    /// `OEM/progress.json`: point states, filters, map switches, open panel cards and agreed roles.
    enum Progress {
        static let fileName = "progress.json"
        static let fileVersion = 1
        static let maximumFileBytes = 2 * 1024 * 1024
        /// Collected points and next goals together (one cap for both lists),
        /// far above OEM's 12,536 points today. With OEM's IDs (11 digits) a
        /// full file is about 1.4 MB, under `maximumFileBytes`; IDs near the
        /// 32-character limit could pass that size first, and the write would fail.
        static let maximumCollected = 100_000
        static let maximumRoles = 32
        /// Hidden type keys, unknown ones dropped first (221 types today, 614 in Atlos).
        static let maximumFilters = 1024
        static let maximumOpenSections = 16
        /// Regions with a saved map view (four today).
        static let maximumMapViews = 32
        static let saveMergeWindow = MapOperationRules.saveMergeWindow
    }
}
