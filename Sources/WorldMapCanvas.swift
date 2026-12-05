import AppKit
import QuartzCore

/// The Map module of the redesign (spec §3.18) with Map & Operation's two
/// maps behind one TERRA / EARTH switch in the header (DESIGN §2).
///
/// Earth is the live world map as before: it fills the whole centre backdrop
/// (the disc Personal ID's art fills) and fades out with its ramp; it runs
/// under the header (behind a subtle scrim) and under the source shell's
/// bottom plates (the host cuts their contours out of it). Presses, the wheel
/// and pinch count inside v1.2.0's round map, a circle concentric with the
/// disc at the shell's inner rim. The zoom readout sits where v1.2.0 had it
/// and the zoom column on the right of the circle (D51); the pins are
/// v1.2.0's yellow, green and player markers. The map names no countries;
/// the painter still highlights the one under the centre. Geography, pins
/// and camera live in WorldMapSurface. Earth's pins are clocks (DESIGN §2):
/// `EarthClockController` keeps the clock column, the meeting window, the
/// LOCATION block, the pins' plates and day and night; a pin comes only from
/// ADD CLOCK and goes only with its clock, so right-click and Delete do nothing on Earth.
///
/// Terra is `TerraSurface`, the tilted continent with its sectors: the first
/// open (and every new cycle) asks for a free starting sector, later sectors
/// are unlocked with survey points through the points button; both ask
/// through the confirm band. Its input area is Earth's input circle (DESIGN
/// scope: the shell around it keeps its presses, wheel and hover) minus the
/// pick banner drawn on it. Progress lives in `MapOperationController`, which
/// also keeps the chosen map (`MapOperationState.mode`). Only Terra plays the
/// intro, for a module entrance (a module switch, the HUD's open, the end of
/// the boot log), never for a sub-page's entrance. Camera events move retained layers.
final class WorldMapCanvas: HUDDesignCanvas, HUDDiscMapContent {
    var onPinStyleChanged: ((MapPinStyle) -> Void)?
    var onRecenter: (() -> Void)?
    let surface: WorldMapSurface
    let terra: TerraSurface
    let operations: MapOperationController
    private let storeAvailable: Bool
    /// Why the map archive could not be opened; shown once as a notice.
    private let message: String?
    private var messageShown = false
    private var zoomIn: HUDIconButton?, zoomOut: HUDIconButton?
    /// Buttons and plates drawn on the map: presses there are not map presses.
    private var chrome: [CALayer] = []
    private var readout: (plate: CALayer, text: HUDTextLayer)?
    /// Earth's clocks (built with the Earth page; their timer runs only while Earth shows and is active).
    private(set) lazy var earth: EarthClockController = {
        let made = EarthClockController(canvas: self, surface: surface, storeAvailable: storeAvailable, notice: message, time: earthTime)
        earthIfMade = made
        made.onCountChanged = { [weak self] in
            guard let self, self.shownMode == .earth, !self.isTransitioning else { return }
            self.header.setCounter(self.counterText)
        }
        return made
    }()
    private let earthTime: EarthClockController.Time
    /// `earth` once the Earth page made it: a Terra-only session makes no clocks (no formatter, no zone observer).
    private var earthIfMade: EarthClockController?
    private var readoutWidths: [Int: CGFloat] = [:]
    /// A wheel, pinch or key gesture held until input pauses.
    private let gesture = HUDMapGestures.Hold()
    /// `suspendInput` ended a press or a gesture before the camera came to rest.
    private var cameraUnsettled = false
    /// The map on screen; it follows the saved mode once the file is read.
    private(set) var shownMode: MapOperationMode
    /// A later sector's pick, opened by the points button; the free start is
    /// asked for by itself while nothing is held.
    private var unlockPicking = false
    private var pointsButton: HUDButton?
    private var placedCamera = false
    /// Set by `navigate`: the entrance that follows is a sub-page's.
    private var subpageEntrance = false
    /// The map the installed page was built for (nil before the first page).
    private var builtMode: MapOperationMode?
    /// The saved mode was taken over once the file was read.
    private var followedSavedMode: Bool
    /// Each map sits in its own host on one disc in the well. The TERRA /
    /// EARTH wipe masks the arriving host; the disc carries the only rim fade
    /// (`HUDCentreBackdrop.mask`), applied once over both hosts, so the map
    /// under the wipe never shows through the arriving map's rim and the rim
    /// stays as dark during the wipe as after it.
    private let disc = HUDLayer.plain("map.disc"), discFade = HUDLayer.plain("map.disc.fade")
    private let earthHost = HUDLayer.plain("map.earth"), terraHost = HUDLayer.plain("map.terra")
    /// What the Terra page shows of the progress (the pick, the points
    /// button, the counter): an edit that leaves it alone rebuilds no page.
    private var builtTerraPage: TerraPageState?
    /// Counts `showLevel` calls (a level change shown once, by the edit that came with it or by its caller).
    private var levelsShown = 0
    /// The pointer shows the pointing hand over the hovered Terra sector.
    private var pointsAtSector = false
    /// Terra's levels below the map (DESIGN §2): the open country (its
    /// country view) and, in it, the open assignment. The canvas owns them;
    /// each surface model carries them (`refreshTerraModel`).
    private var openCountry: Int?
    private var openAssignment: UUID?
    /// A level left open by a module leave or the HUD's close: the leaving
    /// picture keeps it, and it closes once the module transition has
    /// played, or when the map is next shown (`closeLeftLevel`).
    private var leftLevelClose: DispatchWorkItem?
    /// The level open at the first press of a click sequence (its country
    /// and assignment): a double-click goes up only from a level open before it began.
    private var levelAtFirstClick: (country: Int?, assignment: UUID?)?
    /// Terra's assignment list and LOCATION block (page content, DESIGN §2
    /// item 1), while a sector is held and no pick is open. The tab and the
    /// fold live here, so they survive a page's rebuild and the HUD's close
    /// (they are not saved).
    private var column: MapOperationListColumn?
    private var location: MapOperationLocation?
    private var listTab = MapOperationListColumn.Tab.active
    private var listFolded = false
    /// The assignments the shown cards were made from: an edit that left
    /// them alone (a new home) skips the cards (the array's shared storage
    /// makes the comparison immediate).
    private var listSource: [MapAssignment] = []
    /// A wheel gesture that began over the card window scrolls it until
    /// this uptime (renewed by each of its events).
    private var listWheelDeadline: TimeInterval = 0
    /// A hover asked the LOCATION block to follow it on the next run-loop
    /// turn (`queueLocationRefresh`); a second hover in the same turn adds nothing.
    private var locationRefreshQueued = false
    /// Each held assignment's dot and overdue flag as `refreshTerraModel`
    /// last worked them out, kept while the assignment, its sector, the day
    /// and Recording mode stay the same: an edit works out only the
    /// assignments it changed (a check, one of 64).
    private var dotCache: [UUID: DotEntry] = [:]
    private var dotCacheBasis: (day: HUDCalendarDay, redacted: Bool)?
    /// One `dotCache` entry, shared rather than copied on each look-up.
    private final class DotEntry {
        let assignment: MapAssignment, sector: Int, dot: TerraSurface.Dot?, overdue: Bool
        init(assignment: MapAssignment, sector: Int, dot: TerraSurface.Dot?, overdue: Bool) {
            self.assignment = assignment; self.sector = sector; self.dot = dot; self.overdue = overdue
        }
    }
    /// The side panel (DESIGN §4): what it shows and the open form's draft
    /// live here, so a page's rebuild builds it again in its state; the
    /// panel itself is page content. `panelGeneration` counts its changes,
    /// so a build deferred to the next run-loop turn (`panelDeferred`, after
    /// a level change) does nothing once the panel changed, closed or left.
    private var panelContent: MapOperationPanel.Content?
    private var panelDraft: MapOperationPanel.Draft?
    private var panel: MapOperationPanel?
    private var panelGeneration = 0
    private var panelDeferred = false
    private var newButton: HUDButton?
    /// The deadline's day picker while it may be open (`setPopoverControls` checks it still is).
    private weak var dayPicker: HUDPopover?
    /// An operation's focus session (Work Mode's countdown, DESIGN §4) and
    /// its bar at the top of the disc: page content, built with the Terra
    /// page while the session runs or is paused, installed or removed in
    /// place when it starts or ends (`reconcileFocus`).
    let focus: MapOperationFocus
    /// NEW CYCLE's hand-off to Archive.
    private let archiver: MapOperationArchiving
    private var focusBar: MapOperationFocusBar?
    /// The session the bar shows (its owner and whether it is paused): any
    /// other change of the shared session is a tick.
    private var shownFocus: (owner: WorkModeOwner, paused: Bool)?
    /// The session the Terra model (pins and tags held still) was last made
    /// for. Under the briefing the map does not follow the session, and a
    /// page rebuilt meanwhile reads the new one: `reconcileFocus` refreshes
    /// the map when it differs from the session, even if no bar came or went
    /// (a session that ended before the hand-over).
    private var modelFocus: UUID?
    /// The canvas is a viewer of the session: one-second ticks, only while the bar is on screen.
    private var viewingFocus = false
    /// `endFocusInEdit` runs: the edit's pass refreshes the map and the panel.
    private var endingFocusInEdit = false
    /// Work Mode's Focus problem (`setFocusStatusMessage`), shown on the bar.
    private var focusWarning: WorkModeCanvas.FocusWarning?
    var onRequestFocusAccess: (() -> Void)?
    /// The pick banner and its CANCEL; they fade out while the bar shows.
    private var pickBanner: (layer: CALayer, cancel: HUDButton?)?
    private var pickBannerConcealed = false
    /// A Terra page is being built: the session's changes reported meanwhile
    /// (a viewer joining publishes at once) wait for the page, which reads it.
    private var buildingTerra = false
    /// DEPLOY's briefing (DESIGN §4, MAC-PLAN Phase 7): over the disc, under
    /// menus and the shared overlay; while it is preparing or playing it
    /// takes every press and key (each one skips it) and holds the focus
    /// bar back until its hand-over; through its fade it still takes every
    /// press, which then does nothing.
    private var briefing: MapOperationBriefing?
    /// Tests inject the briefing's clock, timer, executors and programs' state.
    var briefingHooks = MapOperationBriefing.Hooks()
    var briefingForVerification: MapOperationBriefing? { briefing }
    /// macOS Focus waits while the briefing plays (D81): Work Mode's
    /// countdown runs from DEPLOY, System Focus starts at the hand-over.
    var onSystemFocusHold: ((Bool) -> Void)?
    private(set) var holdsSystemFocus = false {
        didSet { if holdsSystemFocus != oldValue { onSystemFocusHold?(holdsSystemFocus) } }
    }
    private var briefingHoldsInput: Bool { briefing?.holdsInput == true }
    /// Presses go to the briefing while it plays and through its fade.
    private var briefingTakesPresses: Bool { briefing?.takesPresses == true }
    /// The briefing covers the page and the header (D108): they are hidden
    /// under it, so the compositor stops drawing the masked map and the list
    /// under every frame, and Terra's idle loops stop. From DEPLOY to the
    /// hand-over (or the briefing's removal after a stop).
    private var pageCovered = false

    /// The camera centre in content-box px: the backdrop disc's centre.
    static let mapCenter = HUDCentreBackdrop.centre
    /// The map square, the backdrop disc's; it overflows the box on every side.
    static let mapFrame = HUDCentreBackdrop.frame
    /// Content-box px per v1.2.0 map unit: its 440-unit viewport was scaled
    /// 1.14 on the source shell's plane, where one box px is
    /// HUDDesignGeometry.baseUnit design units.
    static let unitScale: CGFloat = 1.14 * 1920 * 1.15 / 1470
    /// The input circle (v1.2.0's round map) in map px (content-box px from
    /// the map square's corner), concentric with the disc.
    static let circleCenter = CGPoint(x: mapFrame.width / 2, y: mapFrame.height / 2)
    static let circleRadius = WorldMapGeometry.radius * unitScale
    /// The input circle's bounding square: the module takes input there.
    static let circleFrame = CGRect(x: mapCenter.x - circleRadius, y: mapCenter.y - circleRadius,
                                    width: 2 * circleRadius, height: 2 * circleRadius)
    /// v1.2.0's map viewport (its 440 units) in content-box px: the source
    /// shell drew its centre 23 design units above the disc centre (box 295,
    /// 305). The controls keep v1.2.0's places in it.
    private static let v1Frame = CGRect(x: 295 - WorldMapGeometry.center.x * unitScale,
                                        y: 305 - 23 / HUDDesignGeometry.baseUnit - WorldMapGeometry.center.y * unitScale,
                                        width: WorldMapGeometry.size.width * unitScale,
                                        height: WorldMapGeometry.size.height * unitScale)
    /// A point of v1.2.0's map viewport (its 440 units) in content-box px.
    static func v1(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: v1Frame.minX + x * unitScale, y: v1Frame.minY + y * unitScale)
    }
    /// v1.2.0's dark well under both maps (the Terra map stays dark too).
    static let well = HUDColor.rgb(0x1F1F1F, 0.89)
    private static var readoutStyle: HUDTextStyle { HUDTextStyle(size: 11, weight: .bold, color: HUDColor.yellow, tabular: true) }

    init(context: HUDDesignContext, store: WorldMapStore?, error: String? = nil, terrain: WorldMapTerrain? = nil,
         countries: WorldMapCountries? = nil, cities: EarthCities? = nil, loadsTerrain: Bool = true, operations: MapOperationController,
         workMode: WorkModeController, archiver: MapOperationArchiving,
         terraData: TerraSurfaceData? = nil, terraRelief: CGImage? = nil, earthTime: EarthClockController.Time = .live) {
        storeAvailable = store != nil; message = error; self.earthTime = earthTime
        surface = WorldMapSurface(store: store, terrain: terrain, countries: countries, cities: cities, loadsTerrain: loadsTerrain,
                                  accent: HUDColor.yellow, reduceMotion: { [env = context.env] in env.reducesMotion },
                                  ambient: { HUDRuntimeAppearance.ambientEnabled })
        terra = TerraSurface(env: context.env, accent: HUDColor.yellow, data: terraData, relief: terraRelief, loadsData: loadsTerrain,
                             fogCache: operations.directory.map(TerraFogCache.init(folder:)), ambient: { HUDRuntimeAppearance.ambientEnabled })
        self.operations = operations
        focus = MapOperationFocus(controller: workMode)
        self.archiver = archiver
        shownMode = operations.state.mode
        followedSavedMode = operations.isLoaded
        super.init(module: .map, context: context)
        surface.onCamera = { [weak self] animated in self?.cameraChanged(animated: animated) }
        surface.onPins = { [weak self] in self?.pinsChanged() }
        surface.onError = { [weak self] text in self?.toast(icon: .warn, "Notice", "提示", detail: text) }
        surface.onRecenter = { [weak self] in self?.onRecenter?() }
        surface.onPinStyleChanged = { [weak self] style in self?.onPinStyleChanged?(style) }
        surface.onCities = { [weak self] _ in self?.citiesArrived() }
        terra.onError = { [weak self] text in self?.toast(icon: .warn, "Notice", "提示", detail: text) }
        terra.onData = { [weak self] data in self?.terraDataArrived(data) }
        terra.onHover = { [weak self] sector in self?.terraHoverChanged(sector) }
        terra.onCameraSettled = { [weak self] in self?.terraCameraSettled() }
        terra.onSmallEmblems = { [weak self] in self?.smallEmblemsArrived() }
        operations.onChange = { [weak self] in self?.operationsChanged() }
        operations.onError = { [weak self] in self?.showOperationsNotice() }
        focus.onChange = { [weak self] finished in self?.focusChanged(finished: finished) }
        gesture.onBegin = { [weak self] in self?.context.onLockParallax?() }
        gesture.onEnd = { [weak self] commit in self?.gestureEnded(commit: commit) }
        HUDMotion.perform {
            disc.frame = Self.mapFrame
            discFade.frame = disc.bounds; discFade.contentsGravity = .resize
            disc.mask = discFade
            for (host, map) in [(earthHost, surface.layer), (terraHost, terra.layer)] {
                host.frame = disc.bounds; map.frame = host.bounds; host.addSublayer(map); disc.addSublayer(host)
            }
            host(of: shownMode == .earth ? .terra : .earth).isHidden = true
        }
        // The loader builds the first clouds for the saved sectors once the file
        // is read (a HUD opened again keeps the controller's state).
        terra.heldSectors = { [weak operations] in operations.flatMap { $0.isLoaded ? $0.state.progress.unlocked : nil } }
        operations.load()
        if let terraData { terraDataArrived(terraData) }
    }

    deinit {
        if viewingFocus { focus.setViewing(false, by: self) }
    }

    // MARK: Host compatibility (SystemHUDView, verification)

    var layer: CALayer { root }
    var pins: [MapPin] { surface.pins }
    var viewport: WorldMapViewport { surface.camera }
    var isRasterSettledForVerification: Bool {
        shownMode == .earth ? surface.isRasterSettledForVerification : terra.isRasterSettledForVerification
    }
    /// Both maps' idle pulse loops.
    var pulseAnimationCount: Int { surface.pulseAnimationCount + terra.pulseAnimationCount }
    var listForVerification: MapOperationListColumn? { column }
    var locationForVerification: MapOperationLocation? { location }
    var panelForVerification: MapOperationPanel? { panel }
    var panelContentForVerification: MapOperationPanel.Content? { panelContent }
    var newButtonForVerification: HUDButton? { newButton }
    var pointsButtonForVerification: HUDButton? { pointsButton }
    var focusBarForVerification: MapOperationFocusBar? { focusBar }
    /// The disc's rim fade over both maps (tests).
    var discFadeForVerification: CALayer { discFade }
    /// Starts the shown map's data (and Earth's bounded painter) while the shell deploys, before input is enabled.
    func prepareForPresentation() {
        if discFade.contents == nil { HUDMotion.perform { discFade.contents = HUDCentreBackdrop.mask } }
        if shownMode == .earth { surface.prepareForPresentation() } else { terra.prepareForPresentation() }
    }
    /// Module input stopped (the host calls this for every module switch and
    /// at the end of the opening): the painter's working set is released.
    func releaseRasterWorkingSet() {
        guard !isActive else { return }
        surface.releaseWorkingSet()
        // A level still open is the leaving picture; it lets go when it closes.
        terra.releaseCountryArt(keepingShown: true)
    }

    override var isDragging: Bool { super.isDragging || surface.isDragging || terra.isDragging }
    override var isInputLocked: Bool { super.isInputLocked || gesture.isHeld }
    /// The briefing takes every press, also outside the ring (it skips instead
    /// of closing the HUD, D84), and through its fade, so the second press of
    /// a double-click that skipped it never closes the HUD or reaches the map or the bar.
    override var capturesPointer: Bool { super.capturesPointer || (isActive && briefingTakesPresses) }
    /// The briefing covers the whole disc: nothing under it takes hover.
    override var coversPage: Bool { isActive && briefingHoldsInput }
    /// Right presses as left ones: taken through the fade as well (D84).
    override var takesEveryPress: Bool { isActive && briefingTakesPresses }
    /// The input circle, for both maps; it overflows the content box.
    override var hitBounds: CGRect { super.hitBounds.union(Self.circleFrame) }

    /// Inside the input circle (content-box px): only there do presses, the
    /// wheel, pinch and Terra's hover count, on either map.
    static func onMap(_ point: CGPoint) -> Bool {
        circleContains(CGPoint(x: point.x - mapFrame.minX, y: point.y - mapFrame.minY))
    }

    /// Inside the input circle (map px): only there do presses, the wheel and pins count.
    static func circleContains(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite && hypot(point.x - circleCenter.x, point.y - circleCenter.y) <= circleRadius
    }

    /// The header veil's column image and its frame in map px (Terra and
    /// OEM): `alpha` down to `bottom`, or with a `shoulder` from `alpha` at
    /// the top to the shoulder's alpha `rise` px above `bottom`; then a fade
    /// to clear over `feather` below `bottom`. One column, stretched across.
    static func headerScrim(bottom: CGFloat, feather: CGFloat = 32, alpha: CGFloat = 0.5,
                            shoulder: (rise: CGFloat, alpha: CGFloat)? = nil) -> (image: CGImage?, frame: CGRect)? {
        let frame = CGRect(x: 0, y: 0, width: mapFrame.width, height: bottom + feather)
        let rows = Int(ceil(frame.height))
        let knee = shoulder.map { (y: bottom - $0.rise, alpha: $0.alpha) } ?? (y: bottom, alpha: alpha)
        guard rows > 0, knee.y >= 0, let context = CGContext(data: nil, width: 1, height: rows, bitsPerComponent: 8, bytesPerRow: 0,
                                                 space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let ramp = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                                    colors: [CGColor(gray: 0.04, alpha: alpha), CGColor(gray: 0.04, alpha: knee.alpha), CGColor(gray: 0.04, alpha: 0)] as CFArray,
                                    locations: [0, knee.y / frame.height, 1]) else { return nil }
        // Bitmap rows run bottom-up: the opaque end is the layer's top.
        context.drawLinearGradient(ramp, start: CGPoint(x: 0, y: CGFloat(rows)), end: .zero, options: [])
        return (context.makeImage(), frame)
    }

    /// On the input circle and not on a control or plate drawn over it
    /// (the list's controls and shown cards, QUICK SWITCH, the open panel's
    /// background): empty layout space and the LOCATION block's text pass
    /// through to the map.
    private func onTerrain(_ point: CGPoint) -> Bool {
        Self.onMap(point) && !chrome.contains { !$0.isHidden && $0.frame.contains(point) }
            && column?.covers(point) != true && location?.covers(point) != true && (shownMode != .earth || !earth.covers(point))
            && !(panel != nil && MapOperationPanel.covers(point)) && focusBar?.covers(point) != true
    }

    // MARK: Lifecycle

    override func makeContent(for module: HUDModule, style: HUDModuleContentStyle) -> CALayer {
        closeLeftLevel()
        let content = super.makeContent(for: module, style: style)
        if builtMode == .terra, terraPageState != builtTerraPage { rerender() }
        prepareForPresentation()
        return content
    }

    override func didActivate() {
        // Shown again without makeContent (a cancelled module swap): the level the picture kept stays open.
        leftLevelClose?.cancel(); leftLevelClose = nil
        // The briefing's programs compile on a worker at the first open (a
        // DEPLOY never compiles), and not under Reduce Motion, where it never
        // plays: a DEPLOY after it is turned off waits for them (`begin`).
        if !env.reducesMotion { briefingHooks.prepare() }
        // A briefing stopped by the close or leave is gone before the map shows again, never a frozen frame.
        if briefing?.isStopped == true { briefing?.remove() }
        if builtMode == .terra, terraPageState != builtTerraPage { rerender() }
        prepareForPresentation()
        // D12: edits a failed write kept are written again.
        operations.retryPendingSaves()
        if shownMode == .earth {
            surface.activate()
            if builtMode == .earth { earth.setActive(true) }
            cameraChanged(animated: false)
        } else { terra.activate() }
        // The session may have started, paused or ended while another module showed.
        reconcileFocus(animated: false)
        if let message, !messageShown { messageShown = true; toast(icon: .warn, "Notice", "提示", detail: message) }
        showOperationsNotice()
    }

    /// Why Map & Operation turned read-only, once, on the active Map module
    /// (the controller keeps it while no canvas shows it).
    private func showOperationsNotice() {
        guard isActive, let text = operations.takeNotice() else { return }
        toast(icon: .warn, "Notice", "提示", detail: text)
    }

    override func didDeactivate() {
        // The briefing stops where it is (if the HUD's close has not stopped
        // it already) and goes once the leave has gone; the session keeps
        // running and the bar shows when the map comes back.
        briefing?.stop(releasing: true)
        holdsSystemFocus = false
        setFocusViewing(false)
        gesture.release(commit: false)
        // The clocks stop before the leaving picture is kept, so nothing writes into it.
        earthIfMade?.setActive(false)
        surface.deactivate()
        terra.deactivate()
        // A module that is left, and the closing HUD, come back at the top
        // level; the leaving picture keeps the level until it has gone.
        if openCountry != nil || openAssignment != nil || panelContent != nil, leftLevelClose == nil {
            let close = DispatchWorkItem { [weak self] in self?.closeLeftLevel() }
            leftLevelClose = close
            DispatchQueue.main.asyncAfter(deadline: .now() + HUDModuleContent.transitionDuration, execute: close)
        }
        subpageEntrance = false
        cameraUnsettled = false
        operations.flush()
    }

    /// The HUD's close, a module leave and a sub-page swap end the map's own
    /// input: a press, and a wheel, pinch or key gesture still held, end where
    /// the camera is, with no paint or label render while the page leaves. A
    /// map that stays shown (a sub-page swap) settles once the next page is in.
    override func suspendInput() {
        // The HUD's close: the briefing stops where it is, its last frame
        // leaving with the HUD, and hands nothing over to the leaving page
        // (no bar, no ticks); macOS Focus waits no longer. The hidden HUD's
        // deactivation lets go of it, a HUD shown again removes it.
        if briefingHoldsInput {
            briefing?.stop(releasing: false)
            holdsSystemFocus = false
        }
        // Each one is ended, so the results are read without short-circuiting.
        let ended = [gesture.release(commit: false), surface.cancelDrag(), terra.cancelDrag()]
        listWheelDeadline = 0
        earthIfMade?.suspendInput()
        if ended.contains(true) { cameraUnsettled = true }
        super.suspendInput()
    }

    /// The camera that `suspendInput` left mid-gesture comes to rest.
    private func settleSuspendedCamera() {
        guard cameraUnsettled, isActive else { return }
        cameraUnsettled = false
        if shownMode == .earth { surface.endGesture() } else { terra.endGesture() }
    }

    override func willLeave() { didDeactivate() }

    /// The Terra map sets its own scales.
    override func renderScaleChanged() {
        surface.setContentsScale(env.renderScale)
        terra.setContentsScale(env.renderScale)
        env.applyScale(to: root)
    }

    /// The end of the HUD's open keeps the Terra intro's tracks running with the entrance.
    override func keepsEntranceAnimation(_ key: String) -> Bool {
        super.keepsEntranceAnimation(key) || MapIntro.owns(key)
    }

    /// Assignment titles are user text (D25): the cards are redacted with the
    /// page's rebuild, and the pins' plates drop their titles. An EDIT form
    /// shows the saved title, so it goes back to its panel (EDIT is off there).
    override func recordingModeChanged() {
        // A briefing built with the text shown ends, its frames gone at once (its atlas holds the text).
        if context.recordingMode, briefingHoldsInput { briefing?.finish(hidingText: true) }
        if context.recordingMode, let content = panelContent, content.isForm, content != .newAssignment {
            panelContent = content.parent; panelDraft = nil
            panelGeneration += 1
        }
        refreshTerraModel()
        super.recordingModeChanged()
    }

    /// A sub-page swap: its entrance is not a module entrance (no intro).
    override func navigate(dx: CGFloat, dy: CGFloat = 0) {
        subpageEntrance = true
        super.navigate(dx: dx, dy: dy)
        // Reduce Motion installs the page at once, without an entrance.
        if !isTransitioning { subpageEntrance = false; settleSuspendedCamera() }
    }

    /// Terra's module entrance plays the intro first; the header and the page
    /// follow when the marks enter. Earth and sub-pages use the standard entrance.
    override func playEntrance(from offset: CGPoint, delay: CFTimeInterval) {
        let subpage = subpageEntrance
        subpageEntrance = false
        if subpage { settleSuspendedCamera() }
        guard !subpage, shownMode == .terra, !env.reducesMotion else { super.playEntrance(from: offset, delay: delay); return }
        terra.playIntro(delay: delay)
        super.playEntrance(from: offset, delay: delay + MapOperationDuration.introMarks)
    }

    /// Any click or key skips the intro, as with the boot log; the header and
    /// the page enter at once unless they already began with the marks
    /// (under Reduce Motion they show at once, with no entrance).
    private func skipIntro() {
        guard terra.isIntroPlaying else { return }
        let waiting = terra.introHoldsEntrance
        terra.skipIntro()
        guard waiting else { return }
        if env.reducesMotion { endEntrance() } else { super.playEntrance(from: .zero, delay: 0) }
    }

    /// Any press skips the intro. As `HUDBootLog` takes one, a press on the
    /// map, or on a header control still held back, does nothing else; a
    /// header control already shown and the shell around the disc act as usual.
    @discardableResult
    override func pointerDown(at point: CGPoint, event: NSEvent? = nil) -> Bool {
        // Any press skips the briefing and does nothing else; one during its
        // fade (a double-click's second press) does nothing at all.
        if isActive, briefingTakesPresses { briefing?.finish(); return true }
        guard isActive, !isTransitioning, shownMode == .terra, terra.isIntroPlaying else { return super.pointerDown(at: point, event: event) }
        let held = terra.introHoldsEntrance, onControl = containsControl(atBox: point)
        skipIntro()
        if onControl ? held : Self.onMap(point) { return true }
        return super.pointerDown(at: point, event: event)
    }

    /// The Terra intro is playing: input only skips it (a wheel, a pinch, a
    /// right-click or a key does nothing else).
    private var introTakesInput: Bool { shownMode == .terra && terra.isIntroPlaying }

    // MARK: Page

    override func buildPage(_ page: HUDDesignPage) {
        // A page rebuilt under the briefing stays hidden until the hand-over.
        page.layer.isHidden = pageCovered
        // Both maps stay dark in either Theme (D23): the header's text and the
        // TERRA / EARTH switch keep the dark Theme's colours (D64).
        header.staysOnDark = true
        let modeSwitch = HUDSegmentedControl(id: "map.mode", label: L10n.text("Map", "地图"),
                                             options: [L10n.text("TERRA", "泰拉"), L10n.text("EARTH", "地球")],
                                             selectedIndex: shownMode == .terra ? 0 : 1, width: MapOperationMetric.modeSwitchWidth,
                                             staysOnDark: true, env: env)
        modeSwitch.onChange = { [weak self, weak modeSwitch] index in
            guard let self else { return }
            self.switchMode(to: index == 0 ? .terra : .earth)
            // A press the switch ignores leaves the segment on the map that shows.
            modeSwitch?.select(self.shownMode == .terra ? 0 : 1, notify: false)
        }
        // The header holds the group; its segments take the presses.
        page.add(modeSwitch.segments)
        builtMode = shownMode
        if shownMode == .earth { buildEarth(page, modeSwitch: modeSwitch) } else { buildTerra(page, modeSwitch: modeSwitch) }
    }

    private func buildEarth(_ page: HUDDesignPage, modeSwitch: HUDSegmentedControl) {
        let well = HUDLayer.plain("map.well")
        let plate = HUDLayer.plain("map.zoom.plate"), text = HUDTextLayer(style: Self.readoutStyle, alignment: .center)
        text.language = HUDTextLanguage.tag()
        HUDMotion.perform {
            well.frame = CGRect(origin: .zero, size: HUDMetric.box)
            // v1.2.0's dark well; it fades out with the map (the disc's mask).
            surface.layer.backgroundColor = Self.well
            plate.backgroundColor = HUDColor.counterBackground; plate.addSublayer(text)
            [disc, plate].forEach(well.addSublayer)
            page.layer.addSublayer(well)
        }
        // The header is drawn over the map's top: a dark veil keeps it legible on light terrain.
        surface.setHeaderScrim(bottom: HUDMetric.headerHeight - Self.mapFrame.minY)
        surface.setContentsScale(env.renderScale)
        surface.setAccent(HUDColor.yellow)
        readout = (plate, text)
        // The zoom column inside the circle on its right (D51), with v1.2.0's
        // pitch: the clock column stands where v1.2.0 had it.
        let anchor = MapOperationMetric.Earth.zoomColumn, column = Self.v1(anchor.x, anchor.y), pitch: CGFloat = 34
        let buttons: [(String, String, HUDIcon, CGPoint, () -> Void)] = [
            ("map.zoomIn", L10n.text("Zoom in", "放大"), .plus, CGPoint(x: column.x, y: column.y - pitch),
             { [weak self] in self?.zoomStep(HUDMapGestures.buttonZoomStep) }),
            ("map.zoomOut", L10n.text("Zoom out", "缩小"), .minus, column, { [weak self] in self?.zoomStep(1 / HUDMapGestures.buttonZoomStep) }),
            ("map.reset", L10n.text("Reset view", "重置视图"), .reset, CGPoint(x: column.x, y: column.y + pitch), { [weak self] in self?.resetView() })
        ]
        let controls = buttons.map { item -> HUDIconButton in
            let button = HUDIconButton(id: item.0, label: item.1, icon: item.2, env: env)
            button.onActivate = item.4
            HUDMotion.perform { button.layer.position = item.3; well.addSublayer(button.layer) }
            page.add(button)
            return button
        }
        zoomIn = controls[0]; zoomOut = controls[1]
        chrome = controls.map(\.layer) + [plate]
        pointsButton = nil; newButton = nil
        self.column = nil; location = nil
        // The clocks first: an empty list gets this computer's clock, which the header counts.
        earth.build(on: page, well: well)
        header.configure(crumbs: ["MAP", L10n.text("EARTH", "地球")], code: "MOD-13", title: HUDModuleTitle("Map", "地图"), counter: counterText, showsBack: false,
                         actions: [modeSwitch])
        // The focus bar is Terra content: Earth shows the header.
        focusBar = nil; shownFocus = nil; pickBanner = nil
        setFocusViewing(false)
        setHeaderConcealed(false, duration: 0)
        page.stagger(well)
        cameraChanged(animated: false)
        if isActive { earth.setActive(true) }
    }

    /// Earth's city data landed: a shown Earth page builds again with its clocks (once).
    private func citiesArrived() {
        guard builtMode == .earth, !isTransitioning else { return }
        rerender()
    }

    /// Terra: the map, the pick banner while a sector is picked, and the
    /// points button in the header once a sector is held.
    private func buildTerra(_ page: HUDDesignPage, modeSwitch: HUDSegmentedControl) {
        buildingTerra = true
        defer { buildingTerra = false }
        // The bar of the page this one replaces goes with it.
        focusBar = nil; shownFocus = nil
        let pick = currentPick
        var actions: [HUDControl] = []
        // The unlock pick keeps the points it spends in view (not ready).
        if let points = makePointsButton() { actions.append(points) }
        newButton = nil
        if pick == nil, let progress = operations.progress, progress.heldMask != 0 {
            let button = HUDButton(id: "map.new", title: L10n.text("NEW", "新建"), icon: .plus, kind: .primary, size: .small, env: env)
            button.onActivate = { [weak self] in self?.newAssignment(in: nil) }
            button.isEnabled = canCreateAssignment
            button.place(at: .zero)
            newButton = button
            actions.append(button)
        }
        actions.append(modeSwitch)
        header.configure(crumbs: terraCrumbs, code: "MOD-13", title: HUDModuleTitle("Map", "地图"),
                         counter: counterText, showsBack: terraGoesUp, actions: actions)
        if terraGoesUp { wireBack(page) { [weak self] in self?.goUp() } }
        let well = HUDLayer.plain("map.well")
        HUDMotion.perform {
            well.frame = CGRect(origin: .zero, size: HUDMetric.box)
            well.addSublayer(disc)
            page.layer.addSublayer(well)
        }
        terra.setWell(Self.well)
        terra.setContentsScale(env.renderScale)
        terra.setAccent(HUDColor.yellow)
        readout = nil; zoomIn = nil; zoomOut = nil
        chrome = []
        pickBanner = nil; pickBannerConcealed = false
        let banner = pick.map { buildPickBanner($0, page: page, well: well) }
        if let banner { chrome.append(banner) }
        column = nil; location = nil; panel = nil
        if pick == nil, let progress = operations.progress, progress.heldMask != 0 { buildList(page, well: well, progress: progress) }
        // A panel open (or coming next turn) hides the list and the block.
        if panelContent != nil {
            column?.setConcealed(true, animated: false); location?.setConcealed(true, animated: false)
            if !panelDeferred { installPanel(on: page, animated: false) }
        }
        // A running or paused session brings its bar with the page (a HUD
        // reopened, a language or Theme change, a page built after a swap).
        // Not while the briefing holds it back: the bar wipes in at the hand-over.
        if focus.session != nil, !briefingHoldsInput { installFocusBar(on: page, animated: false) }
        applyFocusChrome(animated: false, on: page)
        // Terra's relief is bright: its veil follows the demo's horizon, longer and denser than Earth's.
        let metric = MapOperationMetric.self
        if let scrim = Self.headerScrim(bottom: HUDMetric.headerHeight - Self.mapFrame.minY,
                                        feather: metric.headerVeilFeather * metric.demoScale, alpha: metric.headerVeilAlpha,
                                        shoulder: (metric.headerVeilShoulderRise * metric.demoScale, metric.headerVeilShoulderAlpha)) {
            terra.setHeaderScrim(scrim.image, frame: scrim.frame)
        }
        builtTerraPage = terraPageState
        refreshTerraModel()
        refreshLocation(animated: false)
        preparePanels()
        prepareResultBadges()
    }

    /// The backing scale the panels' artwork and fonts were made ready for.
    private var panelsPrepared: CGFloat?

    /// The panels' checklist plates, fonts and glyphs are made on a worker
    /// once the Terra page is built, so the first panel of a session costs
    /// what later ones do (`MapOperationPanel.prepare`).
    private func preparePanels() {
        let scale = env.renderScale
        guard panelsPrepared != scale else { return }
        panelsPrepared = scale
        let styles = MapOperationPanel.preparedStyles, width = MapOperationPanel.contentWidth, language = HUDTextLanguage.tag()
        let accent = HUDTaskCard.accentStops, locale = HUDCalendarGrid.locale
        DispatchQueue.global(qos: .utility).async {
            MapOperationPanel.prepare(styles: styles, accent: accent, locale: locale, width: width, language: language, scale: scale)
        }
    }

    /// The levels below the map in the header: MAP / TERRA / YAN, then the assignment's code.
    private var terraCrumbs: [String] {
        var crumbs = ["MAP", L10n.text("TERRA", "泰拉")]
        if let progress = operations.progress, let country = openCountry, progress.map.sectors.indices.contains(country) {
            // Every sector of the bundled data is named (TerraNames).
            crumbs.append(TerraNames.sector(progress.map.sectors[country].id)!)
            if let assignment = openAssignment.flatMap({ id in progress.state.assignments.first { $0.id == id } }) { crumbs.append(assignment.code) }
        }
        return crumbs
    }

    /// The header shows Back: in the unlock pick, a level below the map, or with a panel open.
    private var terraGoesUp: Bool { currentPick == .unlock || openCountry != nil || panelContent != nil }

    /// A level change on the built Terra page (a country entered or left, an
    /// assignment opened or closed, a panel opened or closed on the wider
    /// map): the header's path and Back, the list's cards and the LOCATION
    /// block change in place, so the page is not built again (the 2 ms
    /// budget of entering or leaving a country). When anything else the page
    /// shows changed with it (the pick, whether the points button shows,
    /// the counter, the day), the page is built again instead. The list's
    /// ACTIVE / CLEARED tab changes in place too (`switchListTab`).
    private func showLevel() {
        guard !isTransitioning, builtMode == .terra else { return }
        levelsShown += 1
        guard let built = builtTerraPage, built.base == terraPageState.base, let progress = operations.progress else { rerender(); return }
        header.setPath(terraCrumbs, showsBack: terraGoesUp)
        if terraGoesUp { wireBack(page) { [weak self] in self?.goUp() } } else { page.back = nil }
        // The panel of the level left goes with it; one coming with the new level is built next turn.
        if panel != nil, panelContent == nil || panelDeferred { removeShownPanel() }
        // A panel coming with the level hides the list and the block first:
        // they build nothing hidden and catch up when it closes (`closeShownPanel`).
        let concealed = panelContent != nil
        column?.setConcealed(concealed, animated: false)
        location?.setConcealed(concealed, animated: false)
        if concealed { column?.showLater(selected: openAssignment) } else { showList(progress) }
        location?.setCountryView(openCountry != nil)
        column?.setCountryView(openCountry != nil)
        builtTerraPage = terraPageState
        refreshLocation(animated: false)
        refreshRouter()
    }

    /// The shown level's cards, in place; the window below them is built on
    /// the next run-loop turn (not during a swap, nor once the page or the
    /// list changed).
    private func showList(_ progress: MapOperationProgress) {
        guard let column else { return }
        column.show(listCards(progress, today: HUDCalendarDay(Date())), selected: openAssignment)
        DispatchQueue.main.async { [weak self, weak column] in
            guard let self, let column, column === self.column, !self.isTransitioning, self.isActive, !column.isConcealed else { return }
            column.buildAhead()
        }
    }

    /// The LOCATION block for the shown level (dark on the country view's light well).
    private func makeLocation(on page: HUDDesignPage, _ progress: MapOperationProgress) -> MapOperationLocation {
        let block = MapOperationLocation(page: page, env: env, countryView: openCountry != nil, showsSwitch: progress.heldMask.nonzeroBitCount >= 2)
        block.onSwitch = { [weak self] in self?.quickSwitch(1) }
        return block
    }

    /// The assignment list (the open country's assignments in a country
    /// view) and the LOCATION block (DESIGN §2 item 1).
    private func buildList(_ page: HUDDesignPage, well: CALayer, progress: MapOperationProgress) {
        // One window: a tab switch and a level change keep it and start it at the top (`switchListTab`, `showLevel`).
        let made = MapOperationListColumn(page: page, env: env, cards: listCards(progress, today: HUDCalendarDay(Date())), tab: listTab, folded: listFolded,
                                          scrollID: "map.list", selected: openAssignment,
                                          redacted: context.recordingMode, editable: canEdit, countryView: openCountry != nil,
                                          emblem: { [weak self] in self?.terra.smallEmblem($0, dark: false) })
        made.onOpen = { [weak self] id in self?.openAssignmentFromList(id) }
        made.onDelete = { [weak self] id in self?.askDelete(.assignment(id), fromList: true) }
        made.onHover = { [weak self] sector in self?.listHoverChanged(sector) }
        made.onFold = { [weak self] in self?.toggleList() }
        made.onTab = { [weak self] tab, direction in self?.switchListTab(to: tab, direction: direction) }
        made.onControlsChanged = { [weak self] in self?.refreshRouter() }
        let block = makeLocation(on: page, progress)
        HUDMotion.perform { well.addSublayer(made.layer); well.addSublayer(block.layer) }
        column = made; location = block
    }

    /// The listed assignments' cards: the tab's, of the open country in a
    /// country view; cards of unchanged assignments come from `cardCache`.
    private func listCards(_ progress: MapOperationProgress, today: HUDCalendarDay) -> [MapOperationListColumn.Card] {
        listSource = progress.state.assignments
        if cardCache.today != today { cardCache = MapOperationListColumn.CardCache(today: today) }
        return MapOperationListColumn.cards(progress: progress, tab: listTab, country: openCountry.map { progress.map.sectors[$0].id }, cache: &cardCache)
    }

    /// The cards worked out so far (`listCards`).
    private var cardCache = MapOperationListColumn.CardCache(today: HUDCalendarDay(Date()))

    /// The bar under the header while a sector is picked (the demo's `#pick`):
    /// the hatched lead, what to pick, and CANCEL for an unlock.
    private func buildPickBanner(_ pick: TerraSurface.Pick, page: HUDDesignPage, well: CALayer) -> CALayer {
        let metric = MapOperationMetric.self
        let banner = HUDLayer.plain("map.pick")
        let lead = HUDLayer.plain("map.pick.lead"), hatch = HUDLayer.plain("map.pick.hatch")
        let text = HUDTextLayer(pick == .start ? L10n.text("SELECT A STARTING SECTOR", "选择起始区域")
                                               : L10n.text("SELECT A BORDERING SECTOR TO UNLOCK", "选择一个相邻区域解锁"),
                                style: HUDTextStyle(size: metric.pickBannerTextSize, weight: .bold, color: HUDColor.onDarkTag,
                                                    tracking: metric.pickBannerTracking, uppercase: true))
        let frame = CGRect(x: Self.mapCenter.x - metric.pickBannerWidth / 2, y: HUDMetric.headerHeight + HUDMetric.rowGap,
                           width: metric.pickBannerWidth, height: metric.pickBannerHeight)
        HUDMotion.perform {
            banner.frame = frame
            banner.backgroundColor = MapOperationPalette.pickBanner
            lead.frame = CGRect(x: 0, y: 0, width: metric.pickBannerLead, height: frame.height); lead.backgroundColor = HUDColor.yellow
            hatch.frame = CGRect(x: metric.pickBannerLead, y: 0, width: metric.pickBannerHatch, height: frame.height)
            hatch.masksToBounds = true; hatch.opacity = metric.pickBannerHatchOpacity
            // The demo's -45 degree bands: the banner shows between them.
            let stripes = HUDLayer.shape("map.pick.stripes")
            stripes.frame = hatch.bounds
            stripes.path = HUDShape.hazardBands(size: hatch.bounds.size, period: metric.pickBannerStripePeriod)
            stripes.fillColor = HUDColor.yellow
            hatch.addSublayer(stripes)
            let size = metric.pickBannerTextSize
            text.lineFrame = CGRect(x: metric.pickBannerLead + metric.pickBannerHatch + metric.pickBannerInset, y: (frame.height - size) / 2,
                                    width: frame.width - metric.pickBannerCancelSpace, height: size)
            [lead, hatch, text].forEach(banner.addSublayer)
            well.addSublayer(banner)
        }
        if pick == .unlock {
            let cancel = HUDButton(id: "map.pick.cancel", title: L10n.text("Cancel", "取消"), kind: .secondary, size: .small, env: env)
            cancel.onActivate = { [weak self] in self?.cancelPick() }
            cancel.place(at: .zero)
            HUDMotion.perform {
                cancel.layer.frame.origin = CGPoint(x: frame.maxX - cancel.layer.bounds.width,
                                                    y: frame.minY + (frame.height - cancel.layer.bounds.height) / 2)
                well.addSublayer(cancel.layer)
            }
            page.add(cancel)
            pickBanner = (banner, cancel)
        } else { pickBanner = (banner, nil) }
        env.applyScale(to: banner)
        page.stagger(banner)
        return banner
    }

    /// SURVEY 03, NEW SECTOR AVAILABLE 03 (which opens the unlock pick), or TERRA SURVEYED / NEW CYCLE.
    private func makePointsButton() -> HUDButton? {
        guard let state = pointsButtonState else { pointsButton = nil; return nil }
        let title = state.title, ready = state.ready
        let button = HUDButton(id: "map.points", title: title, kind: ready ? .primary : .secondary, size: .small, env: env)
        button.onActivate = { [weak self] in self?.pointsPressed() }
        button.isEnabled = ready
        button.place(at: .zero)
        pointsButton = button
        return button
    }

    /// The points button's title and whether it takes presses: it opens the
    /// unlock pick (never during it), or, with every sector held, asks for a
    /// new cycle (not while read-only, while Archive saves a cycle or in the
    /// last cycle); nil before a sector is held.
    private var pointsButtonState: (title: String, ready: Bool)? {
        guard let progress = operations.progress, progress.heldMask != 0 else { return nil }
        let points = HUDFormat.pad2(progress.state.progress.surveyPoints)
        let all = progress.heldMask == progress.map.allSectorsMask
        let ready = all ? progress.canStartNewCycle && canEdit
            : currentPick == nil && progress.map.sectors.contains { progress.canUnlock($0.id) } && !operations.isReadOnly
        let title = all ? L10n.text("TERRA SURVEYED / NEW CYCLE", "泰拉已全部勘测 / 新周期")
            : (ready ? L10n.text("NEW SECTOR AVAILABLE", "可解锁新区域") : L10n.text("SURVEY", "勘测点")) + "  " + points
        return (title, ready)
    }

    /// Everything of the progress the Terra page draws, the level shown
    /// and today (the cards' DUE texts count days to it); the points
    /// button's title, NEW's state and the list's tab change in place.
    private var terraPageState: TerraPageState {
        // The points button changes in place, its title and its kind (`updatePointsButton`); only whether it shows rebuilds the header.
        let pick = currentPick.map { "\($0)" } ?? "", points = pointsButtonState == nil ? "" : "points"
        let level = (openCountry.map(String.init) ?? "") + "/" + (openAssignment?.uuidString ?? "")
        return TerraPageState(base: pick + "|" + points + "|" + counterText + "|" + HUDCalendarDay(Date()).string, level: level)
    }

    /// What the Terra page was built for: `base` needs a new page, the level changes in place (`showLevel`).
    private struct TerraPageState: Equatable {
        let base: String
        let level: String
    }

    /// v1.2.0's title and readout sat centred at the top of the circle; the
    /// readout now sits just under the header that replaced its title.
    private static let readoutTop = HUDMetric.headerHeight + 10

    /// Terra's counter names the cycle at once (the saved state outlives the
    /// map); the held and total sectors follow when the map is attached.
    private var counterText: String {
        if shownMode == .earth { return HUDFormat.pad2(earth.clockCount) + " " + L10n.text("CLOCKS", "时钟") }
        let cycle = L10n.text("CYCLE", "周期") + " " + HUDFormat.pad2(operations.state.progress.cycle)
        guard let progress = operations.progress else { return cycle }
        return cycle + "  " + HUDFormat.pad2(progress.heldMask.nonzeroBitCount) + "/" + HUDFormat.pad2(progress.map.sectors.count)
    }

    // MARK: TERRA / EARTH

    /// The other map shows at once and is revealed with the title's wipe; the
    /// map it covers keeps only the part the wipe has not reached (the
    /// arriving map's well is translucent, so it would show through it), is
    /// hidden when the wipe ends, and lets go of its images.
    /// A page built meanwhile (the Terra data arriving) leaves the hosts'
    /// visibility alone: only the switch, `adoptMode` and `init` set it. The mode is saved.
    /// A press while a wipe still runs (the map it covers not hidden yet) is
    /// ignored: a switch back would put a whole map back over the half-wiped
    /// one at once, and take the half-left one away at once.
    private func switchMode(to mode: MapOperationMode) {
        guard mode != shownMode, !isTransitioning, host(of: mode).isHidden else { return }
        // The user's choice wins over a file still being read.
        followedSavedMode = true
        gesture.release(commit: true)
        let leaving = host(of: shownMode)
        // The header and the page enter now, not after Terra's intro, whose
        // frame holds on the leaving map until the wipe hides it.
        let releasesEntrance = shownMode == .terra && terra.introHoldsEntrance
        // Earth's clocks stop at the switch (their night and plates go when the wipe ends).
        if shownMode == .earth { earth.setActive(false); surface.deactivate() } else { terra.deactivate() }
        if releasesEntrance { super.playEntrance(from: .zero, delay: 0) }
        // The country view and the panel close at once (the map they were on is leaving).
        if clearLevels() { refreshTerraModel() }
        removeShownPanel()
        shownMode = mode
        operations.setMode(mode)
        prepareForPresentation()
        if isActive { if mode == .earth { surface.activate() } else { terra.activate() } }
        rerender()
        let shown = host(of: mode), left = mode == .earth ? MapOperationMode.terra : .earth
        HUDMotion.perform { leaving.isHidden = false; leaving.zPosition = -1; shown.isHidden = false; shown.zPosition = 0 }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in self?.hideMap(left) }
        HUDMotion.wipe(shown, from: .left, duration: HUDDuration.titleWipe, timing: HUDEasing.standard, fadeFrom: 0, env: env)
        HUDMotion.wipeAway(leaving, from: .left, duration: HUDDuration.titleWipe, timing: HUDEasing.standard, env: env)
        CATransaction.commit()
        if env.reducesMotion { hideMap(left) }
        if mode == .earth { cameraChanged(animated: false) }
        context.onInputStateChange?()
    }

    private func host(of mode: MapOperationMode) -> CALayer { mode == .earth ? earthHost : terraHost }

    /// The map behind the other one is hidden (unless a later switch showed
    /// it again), and the mask its wipe left goes. Terra lets go of its relief, outlines and blocks
    /// (FEASIBILITY 2.8); Earth keeps its raster image, so a switch back
    /// shows the map at once (D56), and lets go of its night and plates.
    private func hideMap(_ mode: MapOperationMode) {
        guard mode != shownMode else { return }
        HUDMotion.perform { host(of: mode).isHidden = true; host(of: mode).zPosition = 0 }
        HUDMotion.removeWipe(host(of: mode))
        if mode == .terra { terra.releaseImages() } else { earth.leave() }
    }

    /// The diagnostic HUD runs v1.2.0's Earth checks (`MapInteractionHUDVerification`).
    func showModeForVerification(_ mode: MapOperationMode) {
        precondition(CommandLine.arguments.contains("--ui-test"))
        switchMode(to: mode)
    }

    // MARK: Terra progress

    /// The pick on screen: the free start while nothing is held, or the unlock pick.
    private var currentPick: TerraSurface.Pick? {
        guard let progress = operations.progress, canEdit else { return nil }
        if progress.heldMask == 0 { return .start }
        return unlockPicking ? .unlock : nil
    }

    private func terraDataArrived(_ data: TerraSurfaceData) {
        if operations.progress == nil { operations.attach(map: data.map) }
        refreshTerraModel()
        placeTerraCamera()
        // The attached map brings the pick, the points button and the counter.
        if !isTransitioning, builtMode == .terra, terraPageState != builtTerraPage { rerender() }
    }

    /// The map opens on the home sector's centre (the country opened last)
    /// at `Camera.homeZoom`, as the demo reopens, or on the whole continent
    /// while a start is picked.
    private func placeTerraCamera() {
        guard !placedCamera, let data = terra.data, let progress = operations.progress else { return }
        placedCamera = true
        if let home = progress.state.progress.home, let index = data.map.sectorIndex(id: home), progress.isHeld(index: index) {
            terra.setCamera(TerraCamera(center: data.map.sectors[index].centroid, zoom: MapOperationMetric.Camera.homeZoom))
        } else { terra.setCamera(.overview) }
    }

    /// The controller loaded or saved an edit: the shown mode follows a
    /// loaded file, the map and the header follow the progress. During a
    /// sub-page swap the page is left alone (the swap builds the next page).
    private func operationsChanged() {
        // A list dimmed under the focus bar (also one a clear in this edit brings back) catches up next turn.
        let listDimmed = column?.isDimmed == true
        if operations.isLoaded, !followedSavedMode {
            followedSavedMode = true
            if operations.state.mode != shownMode { adoptMode(operations.state.mode) }
        }
        // A level whose country is no longer held (a new cycle, a reloaded
        // file) closes as Back does (flying out while the map is shown), and
        // one whose assignment is gone goes up to its country.
        if let country = openCountry, operations.progress?.isHeld(index: country) != true { clearLevels() }
        if let id = openAssignment, !operations.state.assignments.contains(where: { $0.id == id }) { openAssignment = nil }
        // The session of an operation that cleared or is no longer saved
        // ends in this pass (never before the file and the map are loaded: a
        // reopened HUD keeps its session meanwhile). A relabelled or moved
        // operation renames it, so Work Mode and the Event Log name it as the map does.
        if operations.isLoaded, operations.progress != nil, let owner = focus.snapshot.owner {
            if let found = locateOperation(owner.id), !MapOperationAssignments.isCleared(found.operation) {
                focus.relabel(owner.id, code: MapOperationAssignments.label(of: owner.id, in: found.assignment), sector: found.assignment.sector)
            } else if focus.session != nil {
                endFocusInEdit(owner.id)
            }
        }
        // A panel whose assignment or operation is gone closes (the demo's `renderPanel`).
        if let content = panelContent, !panelTargetExists(content) { forgetPanel() }
        refreshTerraModel()
        placeTerraCamera()
        guard shownMode == .terra, !isTransitioning else { return }
        // The pick, the points button's kind and the counter are page
        // content; an edit that changes none of them (a new home, a checked
        // item) only moves the map, and the list, the LOCATION block, the
        // header's buttons and the open panel change in place.
        if builtMode == .terra, let built = builtTerraPage {
            let state = terraPageState
            if state.base != built.base { rerender(); return }
            // A level that changed with the edit (a new home entered, a level closed) shows in place.
            if state != built { showLevel() }
        }
        let today = HUDCalendarDay(Date())
        updatePointsButton()
        newButton?.isEnabled = canCreateAssignment
        column?.setEditable(canEdit)
        // A list or block a panel hides catches up when it closes (`closeShownPanel`).
        if let column, !column.isConcealed, let progress = operations.progress, progress.state.assignments != listSource {
            if listDimmed { updateListLater() } else { column.update(listCards(progress, today: today)) }
        }
        refreshLocation(animated: false, today: today)
        if let bar = focusBar, let owner = shownFocus?.owner { bar.update(focusLook(owner)) }
        if panel != nil, panelContent == nil { closeShownPanel() }
        else if let panel, let progress = operations.progress, !panel.update(panelContext(progress)) { closePanel() }
    }

    /// The dimmed list's cards a run-loop turn after an edit (STEP COMPLETE,
    /// a clear that ends the session), as a hidden list catches up later,
    /// so the edit's own turn builds no card. Once per turn; not during a
    /// swap, nor once the page, the list or the mode changed.
    private func updateListLater() {
        guard !listUpdateQueued else { return }
        listUpdateQueued = true
        DispatchQueue.main.async { [weak self, weak column] in
            guard let self else { return }
            self.listUpdateQueued = false
            guard let column, column === self.column, !self.isTransitioning, self.isActive, self.builtMode == .terra, !column.isConcealed,
                  let progress = self.operations.progress, progress.state.assignments != self.listSource else { return }
            column.update(self.listCards(progress, today: HUDCalendarDay(Date())))
        }
    }
    private var listUpdateQueued = false

    /// The points button's title and kind in place (a clear that earned
    /// points, SURVEY to NEW SECTOR AVAILABLE and back); its right edge stays
    /// where the header put it.
    private func updatePointsButton() {
        guard let button = pointsButton, let state = pointsButtonState else { return }
        let kind: HUDButton.Kind = state.ready ? .primary : .secondary
        guard button.title != state.title || button.kind != kind else { return }
        let frame = button.layer.frame
        button.restyle(kind: kind, title: state.title)
        if button.isEnabled != state.ready { button.isEnabled = state.ready }
        HUDMotion.perform { button.layer.frame.origin = CGPoint(x: frame.maxX - button.layer.bounds.width, y: frame.minY) }
    }

    /// The store takes edits (not read-only, Archive not saving a cycle).
    private var canEdit: Bool { !operations.isReadOnly && !operations.isArchiving }

    /// NEW: below the cap, a sector held, the store taking edits.
    private var canCreateAssignment: Bool {
        guard let progress = operations.progress else { return false }
        return progress.canAddAssignment && progress.heldMask != 0 && canEdit
    }

    /// The file read after the canvas was made names the other map: it is
    /// shown at once, without the switch's wipe (and nothing is saved). An
    /// intro still holding the header and the page back lets them in now.
    private func adoptMode(_ mode: MapOperationMode) {
        skipIntro()
        if isActive { if shownMode == .earth { earth.setActive(false); surface.deactivate() } else { terra.deactivate() } }
        if clearLevels() { refreshTerraModel() }
        removeShownPanel()
        shownMode = mode
        HUDMotion.perform { host(of: mode).isHidden = false }
        // Terra hidden this way lets go of its images too.
        hideMap(mode == .earth ? .terra : .earth)
        if isActive || builtMode != nil { prepareForPresentation() }
        if isActive { if mode == .earth { surface.activate() } else { terra.activate() } }
        if builtMode != nil, !isTransitioning { rerender() }
    }

    /// The surface's model from the saved progress.
    private func refreshTerraModel() {
        guard let progress = operations.progress else { return }
        let map = progress.map, pick = currentPick
        var model = TerraSurface.Model()
        model.held = progress.heldMask
        model.pick = pick
        if let pick {
            for (index, sector) in map.sectors.enumerated()
            where pick == .start ? progress.canStart(sector.id) : progress.canUnlock(sector.id) {
                model.pickable |= 1 << UInt32(index)
            }
        }
        model.home = progress.state.progress.home.flatMap(map.sectorIndex(id:))
        model.surveyed = map.sectors.map { progress.surveyed($0.id) }
        model.country = openCountry
        model.assignment = openAssignment
        model.cycle = progress.state.progress.cycle
        // Pins and tags hold still during a focus session (D29); a press still opens them.
        model.editable = canEdit && focus.session == nil
        modelFocus = focus.session?.id
        model.selectedTag = selectedTag
        if let country = openCountry {
            // In place, as the dots below: no assignment is copied.
            let id = map.sectors[country].id, assignments = progress.state.assignments
            for a in assignments.indices where assignments[a].sector == id {
                for o in assignments[a].operations.indices {
                    if let spot = assignments[a].operations[o].position { model.countrySpots.append(map.worldPoint(spot)) }
                }
            }
        }
        let today = HUDCalendarDay(Date()), redacted = context.recordingMode
        if dotCacheBasis?.day != today || dotCacheBasis?.redacted != redacted { dotCache = [:]; dotCacheBasis = (today, redacted) }
        let assignments = progress.state.assignments
        var listed = 0
        for index in assignments.indices {
            guard let sector = map.sectorIndex(id: assignments[index].sector), progress.isHeld(index: sector) else { continue }
            listed += 1
            let id = assignments[index].id
            let entry: DotEntry
            if let kept = dotCache[id], kept.sector == sector, kept.assignment == assignments[index] {
                entry = kept
            } else {
                let assignment = assignments[index]
                let status = MapOperationAssignments.status(assignment, today: today)
                // Recording mode: the pin's plate leaves the title out (D25).
                let dot = (assignment.pin ?? assignment.operations.first?.position).map { spot in
                    TerraSurface.Dot(id: id, sector: sector, point: map.worldPoint(spot), cleared: status == .cleared,
                                     created: assignment.created, code: assignment.code, title: redacted ? "" : assignment.title,
                                     progress: MapOperationAssignments.progress(assignment))
                }
                entry = DotEntry(assignment: assignment, sector: sector, dot: dot, overdue: status == .overdue)
                dotCache[id] = entry
            }
            if entry.overdue { model.overdue |= 1 << UInt32(sector) }
            if let dot = entry.dot { model.dots.append(dot) }
        }
        // Deleted assignments and those in sectors no longer held leave the cache.
        if dotCache.count > listed {
            let kept = Set(assignments.lazy.filter { map.sectorIndex(id: $0.sector).map(progress.isHeld(index:)) ?? false }.map(\.id))
            dotCache = dotCache.filter { kept.contains($0.key) }
        }
        if let id = openAssignment, let assignment = progress.state.assignments.first(where: { $0.id == id }) {
            model.tags = Self.tags(of: assignment, map: map, today: today)
        }
        terra.setModel(model)
    }

    /// The assignment level's operation tags: each placed operation's code,
    /// status and badge (the demo's `fillNode` and `opBadge`).
    private static func tags(of assignment: MapAssignment, map: TerraMap, today: HUDCalendarDay) -> [TerraSurface.Tag] {
        let labels = MapOperationAssignments.labels(assignment)
        return assignment.operations.compactMap { operation in
            guard let spot = operation.position else { return nil }
            let status = MapOperationAssignments.status(operation, in: assignment, today: today)
            let badge: TerraSurface.Tag.Badge
            switch status {
            case .cleared:
                let onTime = operation.clearedAt.map { MapOperationAssignments.isOnTime($0, deadline: assignment.deadline, zone: .current) } ?? false
                badge = onTime ? .onTime : .late
            case .overdue:
                badge = .overdue
            case .active, .locked:
                let share = MapOperationAssignments.progress(operation)
                badge = share > 0 ? .progress(share) : .none
            }
            return TerraSurface.Tag(id: operation.id, point: map.worldPoint(spot), label: labels[operation.id] ?? assignment.code,
                                    status: status, badge: badge,
                                    previous: MapOperationAssignments.predecessor(of: operation, in: assignment.operations)?.id)
        }
    }

    private func startUnlockPick() {
        guard shownMode == .terra, !isTransitioning, operations.progress != nil else { return }
        // The pick opens on the tilted map: the country view flies out first.
        clearLevels()
        unlockPicking = true
        refreshTerraModel()
        rerender()
    }

    private func cancelPick() {
        guard unlockPicking else { return }
        unlockPicking = false
        refreshTerraModel()
        rerender()
    }

    /// Back, Esc, the panel's × and a double-click on the map go up one
    /// level (the demo's `goUp`): a form to its panel, an operation's panel
    /// to its assignment's, a panel closes; then from the assignment to its
    /// country, from the country to the wider map, or out of the unlock pick.
    private func goUp() {
        guard !isTransitioning else { return }
        // Esc while a row is lifted puts it back and goes nowhere.
        if panel?.cancelRowDrag() == true { return }
        if let content = panelContent {
            if let parent = content.parent { showPanel(parent) } else { closePanel() }
        } else if openAssignment != nil {
            openAssignment = nil
            refreshTerraModel()
            showLevel()
        } else if openCountry != nil {
            closeCountry()
        } else {
            cancelPick()
        }
    }

    /// Opens a held sector's country view (the demo's `enterNation`): it
    /// becomes home (the country opened last; a read-only store still
    /// opens it), and the surface flies in.
    private func openCountryView(_ sector: Int) { openLevel(country: sector, assignment: nil) }

    /// Opens an assignment's level and its panel from its pin in the country
    /// view (the demo's `openAssign`): its operation tags come in, and the
    /// crumbs add its code.
    private func openAssignmentLevel(_ id: UUID) {
        guard let country = openCountry, operations.state.assignments.contains(where: { $0.id == id }) else { return }
        openLevel(country: country, assignment: id, panel: .assignment(id))
    }

    /// A press on a card opens its assignment (the demo's `openAssign`): the
    /// country view of its sector, country to country if another is open,
    /// the assignment's level (in place, `showLevel`), and its panel next turn.
    private func openAssignmentFromList(_ id: UUID) {
        guard let progress = operations.progress, let assignment = progress.state.assignments.first(where: { $0.id == id }),
              let sector = progress.map.sectorIndex(id: assignment.sector), progress.isHeld(index: sector) else { return }
        openLevel(country: sector, assignment: id, panel: .assignment(id))
    }

    /// A country entered becomes home (the country opened last; a read-only
    /// store still opens it). The page shows the level in place
    /// (`showLevel`); a panel that comes with it is built on the next
    /// run-loop turn with its slide.
    private func openLevel(country sector: Int, assignment: UUID?, panel content: MapOperationPanel.Content? = nil) {
        guard shownMode == .terra, !isTransitioning, let id = operations.progress?.map.sectors[sector].id else { return }
        let entering = openCountry != sector
        openCountry = sector; openAssignment = assignment
        forgetPanel()
        if let content { panelContent = content; panelDeferred = true }
        // The new home's change shows the level (`operationsChanged`); a home
        // already set, or a store that takes no edits, changes nothing, so the level shows here.
        let shown = levelsShown
        if entering { operations.edit { $0.setHome(id) } }
        if levelsShown == shown {
            refreshTerraModel()
            showLevel()
        }
        if content != nil { schedulePanelBuild() }
    }

    // MARK: Panels

    /// The open operation panel's operation, also while its EDIT form is
    /// open (the demo keeps the selection): its tag shows the corner marks.
    private var selectedTag: UUID? { panelContent?.operation }

    private func panelTargetExists(_ content: MapOperationPanel.Content) -> Bool {
        guard let id = content.assignment else { return true }
        guard let assignment = operations.state.assignments.first(where: { $0.id == id }) else { return false }
        return content.operation.map { operation in assignment.operations.contains { $0.id == operation } } ?? true
    }

    /// What the panel reads from the model now. The panel and the questions
    /// follow Theme, so their emblem is the dark one on the light Theme.
    private func panelContext(_ progress: MapOperationProgress) -> MapOperationPanel.Context {
        MapOperationPanel.Context(progress: progress, today: HUDCalendarDay(Date()), zone: .current,
                                  editable: canEdit, redacted: context.recordingMode,
                                  emblem: { [weak self] in self?.terra.smallEmblem($0, dark: HUDColor.isLight) }, codes: terra.data?.codes,
                                  focused: focus.session?.id)
    }

    /// The panel content and draft are dropped (the page's next build has no panel).
    private func forgetPanel() {
        guard panelContent != nil || panelDeferred else { return }
        panelContent = nil; panelDraft = nil; panelDeferred = false
        panelGeneration += 1
    }

    /// The shown panel goes at once, its controls and text fields with it
    /// (the level it showed was left, or the map it was on is leaving).
    private func removeShownPanel() {
        guard let shown = panel else { return }
        panel = nil
        shown.controls.forEach(page.remove)
        shown.dismiss(animated: false)
        terra.setSelectedTag(nil)
        applyFocusChrome(animated: false)
    }

    /// Builds the panel for `panelContent` on `page` in one pass; the list and
    /// the LOCATION block hide and leave the router at once.
    private func installPanel(on page: HUDDesignPage, animated: Bool) {
        guard let content = panelContent, let progress = operations.progress else { return }
        let made = MapOperationPanel(content: content, context: panelContext(progress), draft: panelDraft, env: env,
                                     register: { [weak self] in self?.register($0) }, unregister: { [weak self] in self?.unregister($0) },
                                     animated: animated)
        made.onAction = { [weak self] in self?.panelAction($0) }
        made.isCancelling = { [weak self] in self?.isCancellingGestures ?? true }
        made.onControlsChanged = { [weak self, weak page] removed, added in
            guard let self, let page, page === self.page else { return }
            removed.forEach(page.remove)
            page.add(added)
            self.refreshRouter()
        }
        HUDMotion.perform { page.layer.addSublayer(made.layer) }
        page.add(made.controls)
        panel = made
        column?.setConcealed(true, animated: animated)
        location?.setConcealed(true, animated: animated)
        // The focus bar would stand under the panel's top: it fades out too.
        applyFocusChrome(animated: animated)
    }

    /// The panel shows `content`: in place when one is open; built with its
    /// slide when none is; on the wider map with nothing open the header
    /// first needs Back (in place, `showLevel`), and the panel comes next turn.
    private func showPanel(_ content: MapOperationPanel.Content, draft: MapOperationPanel.Draft? = nil) {
        guard shownMode == .terra, !isTransitioning, let progress = operations.progress, panelTargetExists(content) else { return }
        closePopups()
        panelContent = content; panelDraft = draft
        panelGeneration += 1
        if let panel {
            panel.show(content, context: panelContext(progress), draft: draft)
        } else if openCountry == nil {
            panelDeferred = true
            showLevel()
            schedulePanelBuild()
            return
        } else {
            installPanel(on: page, animated: true)
            refreshRouter()
        }
        terra.setSelectedTag(selectedTag)
        frameRoute()
    }

    /// The panel deferred by a level change, on the next run-loop turn
    /// (within its own budget); nothing once the panel changed, the page is
    /// swapping or the module left (the page's next build has it then).
    private func schedulePanelBuild() {
        let generation = panelGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panelGeneration == generation, self.panelDeferred else { return }
            self.panelDeferred = false
            guard !self.isTransitioning, self.isActive, self.shownMode == .terra, self.panel == nil else { return }
            self.installPanel(on: self.page, animated: true)
            self.refreshRouter()
            self.terra.setSelectedTag(self.selectedTag)
            self.frameRoute()
        }
    }

    /// Closes the panel (× from the assignment panel, Esc, a deleted
    /// assignment): it slides out and the list and the block come back; on
    /// the wider map the header drops Back in place (`showLevel`).
    private func closePanel() {
        guard panelContent != nil || panel != nil || panelDeferred else { return }
        forgetPanel()
        closeShownPanel()
    }

    /// The shown panel (or the one still due next turn) goes, sliding out as
    /// the list and the block fade back in (the opening reversed); on the
    /// wider map the header then drops Back in place (`showLevel`).
    private func closeShownPanel() {
        closePopups()
        if let shown = panel {
            shown.controls.forEach(page.remove)
            shown.dismiss(animated: true)
            panel = nil
        }
        column?.setConcealed(false, animated: true)
        location?.setConcealed(false, animated: true)
        terra.setSelectedTag(nil)
        applyFocusChrome(animated: true)
        // The list and the block catch up with the edits and the level changes
        // made while hidden: on the wider map `showLevel` does it with Back.
        if openCountry == nil, !isTransitioning, builtMode == .terra { showLevel(); return }
        if let progress = operations.progress { showList(progress) }
        refreshLocation(animated: false)
        refreshRouter()
    }

    /// A panel opened in the assignment level frames the route left of it
    /// (the demo's `frameAsg`), flown over `panelFrame`; the camera holds
    /// still during a focus session, as in the demo's `openPanel`.
    private func frameRoute() {
        guard focus.session == nil, let id = panelContent?.assignment, id == openAssignment, let country = openCountry, let data = terra.data,
              let progress = operations.progress, let assignment = progress.state.assignments.first(where: { $0.id == id }) else { return }
        let spots = assignment.operations.compactMap { $0.position.map(progress.map.worldPoint) }
        guard let camera = TerraProjection.assignmentFraming(data.map.sectors[country], spots: spots) else { return }
        terra.setCamera(camera, animated: true, duration: MapOperationDuration.panelFrame)
    }

    /// A new assignment's form (NEW, the sector menu): in `sector`, else the
    /// open country, else home, else the first held sector; due in
    /// `MapOperationRules.defaultDeadlineDays`.
    private func newAssignment(in sector: String?) {
        guard shownMode == .terra, !isTransitioning, canCreateAssignment, let progress = operations.progress else { return }
        let held = progress.state.progress.unlocked.filter { progress.isHeld($0) }
        let home = progress.state.progress.home.flatMap { held.contains($0) ? $0 : nil }
        guard let target = sector ?? openCountry.map({ progress.map.sectors[$0].id }) ?? home ?? held.first,
              let due = Calendar.current.date(byAdding: .day, value: MapOperationRules.defaultDeadlineDays, to: Date()) else { return }
        showPanel(.newAssignment, draft: MapOperationPanel.Draft(sector: target, deadline: HUDCalendarDay(due)))
    }

    private func panelAction(_ action: MapOperationPanel.Action) {
        guard shownMode == .terra, !isTransitioning, let content = panelContent else { return }
        let zone = TimeZone.current
        switch action {
        case .back: goUp()
        case .openOperation(let id), .next(let id):
            if let assignment = content.assignment { showPanel(.operation(id, in: assignment)) }
        case .deploy(let id):
            guard case .operation(let shown, let owner) = content, shown == id else { return }
            deploy(id, in: owner)
        case .edit: editShownPanel(content)
        case .delete: askDelete(content)
        case .addOperation(let title):
            guard case .assignment(let id) = content else { return }
            operations.edit { $0.addOperation(title: title, to: id) }
        case .toggle(let item):
            guard case .operation(let id, let owner) = content else { return }
            showResults(operations.edit { $0.toggle(item: item, of: id, in: owner, now: Date(), zone: zone) } ?? [])
        case .removeItem(let item):
            guard case .operation(let id, let owner) = content else { return }
            showResults(operations.edit { $0.removeChecklistItem(at: item, of: id, in: owner, now: Date(), zone: zone) } ?? [])
        case .addItem(let text):
            guard case .operation(let id, let owner) = content else { return }
            operations.edit { $0.addChecklistItem(text, to: id, in: owner) }
        case .focus(let seconds):
            guard case .operation(let id, let owner) = content else { return }
            operations.edit { $0.setFocus(seconds, of: id, in: owner) }
        case .move(let id, let intent):
            // A drop: the model's change relabels and lays out the rows, and the route follows.
            guard case .assignment(let owner) = content, !isCancellingGestures else { return }
            operations.edit { $0.moveOperation(id, relativeTo: intent.target, mode: intent.mode, in: owner) }
        case .submit: submitForm(content)
        case .pickSector(let anchor): pickSector(anchor)
        case .pickDeadline(let anchor): pickDeadline(anchor)
        case .draft(let draft):
            let retitled = draft.title != panelDraft?.title
            panelDraft = draft
            if content == .newAssignment, retitled { requestCode(draft.title) }
        }
    }

    /// A new assignment's code follows its title (DESIGN §4): worked out on
    /// a worker (the tokenizer's first use reads its word data), landing only
    /// while that form still shows that title.
    private func requestCode(_ title: String) {
        guard let codes = terra.data?.codes else { return }
        let generation = panelGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let code = MapOperationForm.code(title, codes: codes)
            DispatchQueue.main.async {
                guard let self, !self.isTransitioning, self.panelGeneration == generation, self.panelContent == .newAssignment,
                      self.panelDraft?.title == title else { return }
                self.panel?.setCode(code, for: title)
            }
        }
    }

    /// EDIT: the assignment's form (title, codename, deadline) or the operation's (title, focus).
    private func editShownPanel(_ content: MapOperationPanel.Content) {
        guard !context.recordingMode, let id = content.assignment, let assignment = operations.state.assignments.first(where: { $0.id == id }) else { return }
        var draft = MapOperationPanel.Draft(sector: assignment.sector, deadline: assignment.deadline)
        switch content {
        case .assignment:
            draft.title = assignment.title; draft.codename = assignment.codename
            showPanel(.editAssignment(id), draft: draft)
        case .operation(let operationID, _):
            guard let operation = assignment.operations.first(where: { $0.id == operationID }) else { return }
            draft.title = operation.title; draft.focus = operation.focusSeconds
            showPanel(.editOperation(operationID, in: id), draft: draft)
        default: return
        }
    }

    /// DELETE, or a card's × (`fromList`), asks first (the assignment's
    /// question shows its emblem); a confirm that lands after the target is
    /// gone, or once a panel opened or closed meanwhile, does nothing.
    private func askDelete(_ content: MapOperationPanel.Content, fromList: Bool = false) {
        guard let id = content.assignment, let assignment = operations.state.assignments.first(where: { $0.id == id }) else { return }
        let request: HUDConfirmRequest
        if case .operation = content {
            request = HUDConfirmRequest(id: "map.deleteOperation", title: L10n.text("Delete this operation?", "删除这个作战？"),
                                        message: L10n.text("Operations that follow it move up to its place in the route", "其后的作战将接到它在路线中的位置"),
                                        confirmTitle: L10n.text("Delete", "删除"), danger: true)
        } else {
            request = HUDConfirmRequest(id: "map.deleteAssignment", title: L10n.text("Delete this assignment?", "删除这个委托？"),
                                        message: L10n.text("Its operations and checklist items are removed. Survey already earned stays",
                                                           "其中的作战与检查项将被移除，已获得的勘测点保留"),
                                        confirmTitle: L10n.text("Delete", "删除"), danger: true, image: terra.smallEmblem(assignment.sector, dark: HUDColor.isLight))
        }
        confirm(request) { [weak self] in self?.delete(content, code: assignment.code, fromList: fromList) }
    }

    private func delete(_ content: MapOperationPanel.Content, code: String, fromList: Bool) {
        guard !isTransitioning, panelContent == (fromList ? nil : content), canEdit, let id = content.assignment else { return }
        if case .operation(let operationID, _) = content {
            // The assignment's panel shows first, so the edit relabels its rows in
            // place (the demo's `deleteOp`); the last operation takes the assignment, and the panel, with it.
            showPanel(.assignment(id))
            // Its focus session ends with it in the edit's pass (the demo's `renderFocus`, `operationsChanged`).
            guard let events = operations.edit({ $0.deleteOperation(operationID, in: id, zone: .current) }) else { return }
            toast(HUDToastRequest(icon: .trash, title: L10n.text("DELETED", "已删除"), caption: code))
            showResults(events)
        } else {
            guard operations.edit({ $0.deleteAssignment(id) }) != nil else { return }
            toast(HUDToastRequest(icon: .trash, title: L10n.text("DELETED", "已删除"), caption: code))
        }
    }

    /// The result popup for a clear (the demo's `clearOp`): the operation's,
    /// replaced by the assignment's when it cleared too, with the hex badge.
    /// The clear has already ended that operation's running or paused focus
    /// session in the edit's pass (the demo's `clearOp`: the timer stops when
    /// the operation clears; `operationsChanged`).
    private func showResults(_ events: [MapOperationEvent]) {
        guard let event = events.last, let progress = operations.progress else { return }
        let badge = resultBadge
        switch event {
        case .assignmentCleared(_, let onTime, let points):
            let timing = onTime ? L10n.text("ON SCHEDULE", "按时完成") : L10n.text("LATE", "逾期")
            let award = points > 0 ? L10n.text("+\(points) SURVEY", "+\(points)勘测点") : L10n.text("POINTS ARE AWARDED ONCE PER ASSIGNMENT", "每个委托仅首次完成时获得勘测点")
            toast(HUDToastRequest(icon: .check, title: L10n.text("ASSIGNMENT CLEARED", "委托完成"), caption: MapOperationFormat.joined(timing, award), image: badge(onTime)))
        case .operationCleared(let owner, let id, let surveyed, let onTime):
            let label = progress.state.assignments.first { $0.id == owner }.flatMap { MapOperationAssignments.labels($0)[id] } ?? ""
            let caption = surveyed > 0 ? MapOperationFormat.joined(label, L10n.text("+\(surveyed) SURVEYED", "+\(surveyed)已勘测")) : label
            toast(HUDToastRequest(icon: .check, title: L10n.text("OPERATION CLEARED", "作战完成"), caption: caption, image: badge(onTime)))
        }
    }

    /// The result popups' hex badges, on time and late, for the theme colour,
    /// the backing scale and the language in `key` (`resultBadgeKey`):
    /// painted on a worker once the Terra page is built (`prepareResultBadges`),
    /// so a clear only shows them.
    private var resultBadges: (key: String, onTime: CGImage?, late: CGImage?)?

    /// The on-time or late badge, from `resultBadges` when ready.
    private func resultBadge(_ onTime: Bool) -> CGImage? {
        if let ready = resultBadges, ready.key == resultBadgeKey { return onTime ? ready.onTime : ready.late }
        let made = Self.paintResultBadges(inks: .current, scale: env.renderScale, language: HUDTextLanguage.tag())
        resultBadges = (resultBadgeKey, made.onTime, made.late)
        return onTime ? made.onTime : made.late
    }
    private var resultBadgeKey: String { "\(HUDColor.paletteGeneration)|\(env.renderScale)|\(HUDTextLanguage.tag())" }

    private static func paintResultBadges(inks: TerraOperationTag.Inks, scale: CGFloat, language: String) -> (onTime: CGImage?, late: CGImage?) {
        let paint = { (badge: TerraSurface.Tag.Badge) in
            TerraOperationTag.badgeImage(badge, inks: inks, side: HUDToast.pictureSide, scale: scale, language: language)
        }
        return (paint(.onTime), paint(.late))
    }

    private func prepareResultBadges() {
        let key = resultBadgeKey
        guard resultBadges?.key != key else { return }
        let inks = TerraOperationTag.Inks.current, scale = env.renderScale, language = HUDTextLanguage.tag()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let made = Self.paintResultBadges(inks: inks, scale: scale, language: language)
            DispatchQueue.main.async {
                guard let self, self.resultBadgeKey == key else { return }
                self.resultBadges = (key, made.onTime, made.late)
            }
        }
    }

    /// ESTABLISH or SAVE: a title is needed (an empty one shakes, the demo's `commitForm`).
    private func submitForm(_ content: MapOperationPanel.Content) {
        guard let draft = panelDraft, let progress = operations.progress else { return }
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        switch content {
        case .newAssignment:
            guard !title.isEmpty, let codes = terra.data?.codes else { panel?.refuseTitle(); return }
            let code = panel?.code(for: draft.title) ?? MapOperationCode.make(title: title, table: codes)
            guard let made = operations.edit({ $0.addAssignment(title: title, code: code, codename: draft.codename, deadline: draft.deadline,
                                                                sector: draft.sector, operationTitles: draft.operations, now: Date()) }),
                  let id = made, let sector = progress.map.sectorIndex(id: draft.sector) else { return }
            toast(HUDToastRequest(icon: .plus, title: L10n.text("ASSIGNMENT ESTABLISHED", "委托已建立"), caption: code))
            openLevel(country: sector, assignment: id, panel: .assignment(id))
        case .editAssignment(let id):
            guard !title.isEmpty else { panel?.refuseTitle(); return }
            guard operations.edit({ $0.updateAssignment(id, title: title, codename: draft.codename, deadline: draft.deadline) }) != nil else { return }
            showPanel(.assignment(id))
        case .editOperation(let id, let owner):
            guard !title.isEmpty else { panel?.refuseTitle(); return }
            guard operations.edit({ (progress: inout MapOperationProgress) -> Void in
                progress.renameOperation(id, in: owner, title: title)
                progress.setFocus(draft.focus, of: id, in: owner)
            }) != nil else { return }
            showPanel(.operation(id, in: owner))
        case .assignment, .operation: return
        }
    }

    /// SECTOR: a menu of the held sectors under the dropdown.
    private func pickSector(_ anchor: HUDControl) {
        guard let progress = operations.progress, let draft = panelDraft else { return }
        let items = progress.state.progress.unlocked.filter { progress.isHeld($0) }.map { id in
            HUDMenu.Item(id: id, title: TerraNames.sector(id) ?? id, selected: id == draft.sector)
        }
        openMenu(id: "map.form.sectors", items: items, anchor: anchor) { [weak self] item in
            guard let self, !self.isTransitioning else { return }
            self.panel?.setSector(item.id, name: item.title)
        }
    }

    /// DEADLINE: the day picker; a picked day closes it and sets the field (D2).
    private func pickDeadline(_ anchor: HUDControl) {
        guard let draft = panelDraft else { return }
        let (popover, controls) = HUDDayPicker.popover(selected: draft.deadline, today: HUDCalendarDay(Date()), zone: .current, onPick: { [weak self] day in
            guard let self, !self.isTransitioning else { return }
            self.closePopover()
            self.panel?.setDeadline(day, zone: .current)
        }, onControlsChanged: { [weak self] all in self?.shownPopoverControls(all) }, env: env)
        openPopover(popover, anchor: anchor, controls: controls)
        dayPicker = popover
    }

    /// The day picker built its month grid: the router takes its controls.
    private func shownPopoverControls(_ controls: [HUDControl]) {
        guard let dayPicker else { return }
        setPopoverControls(controls, of: dayPicker)
    }

    /// QUICK SWITCH and Q / E in a country view (the demo's `quickSwitch`):
    /// the held sector after (or before) the open country, else after the one
    /// nearest the camera (never the hovered one), in the unlock order.
    private func quickSwitch(_ direction: Int) {
        guard shownMode == .terra, !isTransitioning, let progress = operations.progress else { return }
        let current = openCountry ?? MapOperationLocation.nearest(to: terra.camera.center, held: heldSectors(progress), map: progress.map)
        guard let next = MapOperationLocation.next(after: current.map { progress.map.sectors[$0].id }, direction: direction,
                                                   held: progress.state.progress.unlocked),
              let sector = progress.map.sectorIndex(id: next), progress.isHeld(index: sector) else { return }
        openCountryView(sector)
    }

    private func heldSectors(_ progress: MapOperationProgress) -> [Int] { progress.map.sectors.indices.filter(progress.isHeld(index:)) }

    /// The LOCATION block shows the open country, else the hovered sector,
    /// else the held one nearest the camera.
    private func refreshLocation(animated: Bool, today: HUDCalendarDay = HUDCalendarDay(Date())) {
        guard let location, !location.isConcealed, let progress = operations.progress,
              let sector = MapOperationLocation.sector(open: openCountry, hovered: terra.hovered, camera: terra.camera,
                                                       held: heldSectors(progress), map: progress.map) else { return }
        let look = MapOperationLocation.look(sector: sector, progress: progress, today: today)
        location.update(look, emblem: terra.smallEmblem(look.sector, dark: openCountry != nil), animated: animated)
    }

    /// The block follows the hover on the next run-loop turn, outside the
    /// hover event, once per turn: a quick sector, sea, sector move draws it
    /// once, with the sector hovered when it runs.
    private func queueLocationRefresh() {
        guard !locationRefreshQueued, !isTransitioning else { return }
        locationRefreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.locationRefreshQueued = false
            guard self.isActive, !self.isTransitioning, self.shownMode == .terra else { return }
            self.refreshLocation(animated: true)
        }
    }

    /// The camera came to rest: the block's nearest sector may have changed.
    private func terraCameraSettled() {
        guard shownMode == .terra, !isTransitioning else { return }
        refreshLocation(animated: true)
    }

    /// The small emblems landed: the cards, the block and the panel show them in place.
    private func smallEmblemsArrived() {
        guard !isTransitioning else { return }
        column?.refreshEmblems()
        if let look = location?.look { location?.setEmblem(terra.smallEmblem(look.sector, dark: openCountry != nil)) }
        // The assignment panel's emblem fills in with its values.
        if let panel, let progress = operations.progress { panel.update(panelContext(progress)) }
    }

    /// A hovered card raises its sector on the wider map (the demo's `#ui`
    /// mouseover); in a country view it does nothing.
    private func listHoverChanged(_ sector: String?) {
        // Nothing is raised under the briefing (a hover that ends still lowers its sector).
        guard shownMode == .terra, !isTransitioning, openCountry == nil, sector == nil || !briefingHoldsInput,
              let map = operations.progress?.map else { return }
        terra.setHoveredSector(sector.flatMap(map.sectorIndex(id:)))
    }

    private func toggleList() {
        guard !isTransitioning, let column else { return }
        listFolded.toggle()
        column.setFolded(listFolded)
    }

    /// ACTIVE / CLEARED: the other list's cards in place, from the window's
    /// top, with the tab switch's motion (D75); the window below them is built
    /// on the next run-loop turn, as after a level change (`showList`).
    private func switchListTab(to tab: MapOperationListColumn.Tab, direction: CGFloat) {
        guard !isTransitioning, tab != listTab, let column, let progress = operations.progress else { return }
        listTab = tab
        column.switchTab(tab, cards: listCards(progress, today: HUDCalendarDay(Date())), direction: direction)
        DispatchQueue.main.async { [weak self, weak column] in
            guard let self, let column, column === self.column, !self.isTransitioning, self.isActive, !column.isConcealed else { return }
            column.buildAhead()
        }
    }

    /// A pin or tag dragged in the country levels is saved once, where the
    /// drag left it (stored world point, normalised). A pin never moves its
    /// operations, and a tag never moves its pin.
    private func saveMark(_ mark: TerraSurface.Mark, at point: CGPoint) {
        guard let map = operations.progress?.map else { return }
        let spot = map.normalised(point)
        let saved: Void?
        switch mark {
        case .pin(let id):
            saved = operations.edit { $0.setPin(spot, of: id) }
        case .tag(let id):
            guard let assignment = openAssignment else { return }
            saved = operations.edit { $0.setPosition(spot, of: id, in: assignment) }
        }
        // A store that stopped taking edits during the drag (read-only, or
        // Archive saving a cycle) saves nothing: the mark goes back to its stored spot.
        if saved == nil { refreshTerraModel() }
    }

    /// Leaves the country view: the surface flies out (and lands at once under Reduce Motion).
    private func closeCountry() {
        guard clearLevels() else { return }
        refreshTerraModel()
        showLevel()
    }

    /// Closes the level a module leave or the HUD's close kept for its
    /// leaving picture, while the map is not shown: the surface lands at the
    /// top level at once and lets go of the country art, and the page drops
    /// the level and any panel in place (`showLevel`: Back goes, the list
    /// and the LOCATION block come back). A panel or form on the wider map
    /// changes no level, so the next show would not build the page again.
    private func closeLeftLevel() {
        guard let close = leftLevelClose else { return }
        close.cancel(); leftLevelClose = nil
        guard !isActive, clearLevels() else { return }
        refreshTerraModel()
        terra.releaseCountryArt(keepingShown: false)
        if builtMode == .terra { showLevel() }
    }

    /// Clears the levels and the panel; returns whether one was open.
    @discardableResult private func clearLevels() -> Bool {
        guard openCountry != nil || openAssignment != nil || panelContent != nil else { return false }
        openCountry = nil; openAssignment = nil
        forgetPanel()
        return true
    }

    /// A click on the Terra map: a pickable sector asks to start or unlock
    /// there; a held sector opens its country view. A press on a shown
    /// assignment dot on the wider map counts as a press on its sector (it
    /// enters the country view, not the assignment), and the country view
    /// takes no sector clicks (a pin opens its assignment).
    private func terraClick(at point: CGPoint) {
        if openCountry != nil {
            // A store that takes no edits, or a focus session, holds no mark:
            // a click on a pin still opens its assignment, on a tag its panel.
            switch terra.mark(at: point) {
            case .pin(let id)?: openAssignmentLevel(id)
            case .tag(let id)?: tagPressed(id)
            case nil: break
            }
            return
        }
        guard let sector = terra.shownDot(at: point)?.sector ?? terra.sector(at: point) else { return }
        activateSector(sector)
    }

    private func activateSector(_ sector: Int) {
        guard let progress = operations.progress, progress.map.sectors.indices.contains(sector) else { return }
        let target = progress.map.sectors[sector]
        // Every sector of the bundled data is named (TerraNames).
        let name = TerraNames.sector(target.id)!
        if let pick = currentPick {
            let allowed = pick == .start ? progress.canStart(target.id) : progress.canUnlock(target.id)
            guard allowed else { return }
            let request = pick == .start
                ? HUDConfirmRequest(id: "map.start", title: L10n.text("Start in \(name)?", "起始于\(name)？"),
                                    message: L10n.text("Your assignments begin here. This starting pick is free; every later sector costs survey points and must border one you hold",
                                                       "你的委托从这里开始。起始区域免费选择，之后的每个区域都需消耗勘测点解锁，且必须与已持有的区域相邻"),
                                    confirmTitle: L10n.text("Confirm", "确认"), image: terra.smallEmblem(target.id, dark: HUDColor.isLight))
                : HUDConfirmRequest(id: "map.unlock", title: L10n.text("Unlock \(name)?", "解锁\(name)？"),
                                    message: L10n.text("Spend \(target.cost) survey points", "消耗\(target.cost)点勘测点"),
                                    confirmTitle: L10n.text("Confirm", "确认"), image: terra.smallEmblem(target.id, dark: HUDColor.isLight))
            confirm(request) { [weak self] in self?.takeSector(sector, start: pick == .start) }
            return
        }
        guard progress.isHeld(index: sector) else { return }
        openCountryView(sector)
    }

    /// Holds the picked sector (no toast: the map changes) and frames it.
    /// The pick ends before the edit, so its change rebuilds the page once.
    private func takeSector(_ sector: Int, start: Bool) {
        guard let id = operations.progress?.map.sectors[sector].id else { return }
        let picking = unlockPicking
        unlockPicking = false
        let taken = operations.edit { start ? $0.start(id) : $0.unlock(id) } ?? false
        guard taken else { unlockPicking = picking; return }
        terra.fly(toSector: sector)
    }

    // MARK: Focus session (DESIGN §4, Focus timer)

    /// The operation and its assignment, by the operation's ID.
    private func locateOperation(_ id: UUID) -> (assignment: MapAssignment, operation: MapOperation)? {
        for assignment in operations.state.assignments {
            if let operation = assignment.operations.first(where: { $0.id == id }) { return (assignment, operation) }
        }
        return nil
    }

    /// DEPLOY on an open operation (active or overdue): the panel closes and
    /// its countdown starts at once; while another Work Mode session runs or
    /// is paused, the confirm band asks first (D34). A confirm that lands
    /// after the operation cleared, locked, went or left the panel does nothing.
    private func deploy(_ id: UUID, in owner: UUID) {
        guard !isTransitioning, let found = deployable(id, in: owner) else { return }
        let code = MapOperationAssignments.label(of: id, in: found.assignment)
        guard focus.snapshot.isActive else {
            closePanel()
            // Started first: Work Mode notifies the start at once, and both the bar and System Focus wait for the briefing.
            startBriefing(found.operation, in: found.assignment, code: code)
            focus.replaceAndDeploy(found.operation, code: code, sector: found.assignment.sector)
            return
        }
        guard focus.session?.id != id else { return }
        confirm(HUDConfirmRequest(id: "map.replaceTimer", title: L10n.text("Replace the running timer?", "替换正在运行的计时？"),
                                  message: L10n.text("The current Work Mode session ends and this operation's focus block starts",
                                                     "当前的工作模式计时将结束，并开始这个作战的专注时长"),
                                  confirmTitle: L10n.text("Deploy", "开始行动"))) { [weak self] in
            guard let self, !self.isTransitioning, self.panelContent == .operation(id, in: owner),
                  let again = self.deployable(id, in: owner) else { return }
            let label = MapOperationAssignments.label(of: id, in: again.assignment)
            self.closePanel()
            self.startBriefing(again.operation, in: again.assignment, code: label)
            self.focus.replaceAndDeploy(again.operation, code: label, sector: again.assignment.sector)
        }
    }

    static let briefingItem = "map.briefing"

    /// DEPLOY's briefing, started before Work Mode's session (so the bar
    /// and System Focus wait for it); not under Reduce Motion or when its
    /// programs failed (D82), where DEPLOY goes straight to the bar. The
    /// input is captured here: Recording mode hides the user's text (D85).
    private func startBriefing(_ operation: MapOperation, in assignment: MapAssignment, code: String) {
        briefing?.remove()
        briefing = nil
        guard !env.reducesMotion, !briefingHooks.failed(), let data = terra.data, let sector = data.map.sectorIndex(id: assignment.sector) else { return }
        let recording = context.recordingMode, redacted = L10n.text("REDACTED", "已隐藏")
        var items = operation.checklist.map(\.text)
        if items.isEmpty { items = [operation.title] }
        items = Array(items.prefix(MapOperationMetric.Briefing.maximumShots))
        if recording { items = items.map { _ in "[ " + redacted + " ]" } }
        var words = MapOperationBriefingWords()
        words.operation = L10n.text("OPERATION", "OPERATION")
        words.focusTime = L10n.text("FOCUS TIME", "专注时间")
        words.code = code
        words.codename = recording ? redacted : assignment.codename
        words.title = recording ? redacted : assignment.title
        words.time = HUDFormat.clock(seconds: Int(operation.focusSeconds))
        words.chinese = [.simplifiedChinese, .traditionalChinese].contains(L10n.resolvedLanguage)
        words.redacted = recording
        words.language = HUDTextLanguage.tag()
        let input = MapOperationBriefingInput(map: data.map, sector: sector, relief: terra.reliefImage, operationID: operation.id, items: items,
                                              colour: data.sectors[sector].colour, contour: HUDColor.yellowLow,
                                              side: MapOperationBriefingTargets.side(renderScale: env.renderScale), words: words)
        let name = recording ? L10n.text("Redacted", "已隐藏") : assignment.codename.isEmpty ? assignment.title : assignment.codename
        let summary = [words.operation, code, name].filter { !$0.isEmpty }.joined(separator: " ")
        let made = MapOperationBriefing(input: input, operation: operation.id, summary: summary, hooks: briefingHooks,
                                        interval: HUDRuntimeAppearance.currentFrameInterval,
                                        time: { [weak self] in self.map { WorkModeCanvas.timeText($0.focus.snapshot) } ?? "" }, env: env)
        made.onFinish = { [weak self, weak made] in
            guard let self, let made, self.briefing === made else { return }
            self.briefingFinished()
        }
        // Removed (after its fade, or after a stop), it is let go of with its layer and drawables.
        made.onRemoved = { [weak self, weak made] in
            guard let self, let made, self.briefing === made else { return }
            self.briefing = nil
            self.coverPage(false)
        }
        // A replaced session's bar goes at once under the briefing (no
        // waveform or ticks under it); the new one wipes in at the hand-over.
        if let bar = focusBar {
            focusBar = nil; shownFocus = nil
            bar.dismiss(animated: false)
            applyFocusChrome(animated: false)
        }
        HUDMotion.perform { root.insertSublayer(made.host, below: top) }
        briefing = made
        coverPage(true)
        holdsSystemFocus = true
        made.begin()
        context.onInputStateChange?()
    }

    /// The hand-over: the focus bar wipes in under the fading briefing (the
    /// demo's `finishBriefing`, then `startFocus`), the header fades out, the
    /// list dims; System Focus starts.
    private func briefingFinished() {
        coverPage(false)
        holdsSystemFocus = false
        reconcileFocus(animated: true)
        context.onInputStateChange?()
    }

    /// Hides the page and the header under the briefing, or shows them again
    /// under its fade (D108); Terra's idle loops follow.
    private func coverPage(_ covered: Bool) {
        guard covered != pageCovered else { return }
        pageCovered = covered
        HUDMotion.perform {
            page.layer.isHidden = covered
            header.layer.isHidden = covered || !showsHeader
        }
        terra.pulsesHeld = covered
    }

    /// The operation when it can be deployed now: open, in its assignment.
    private func deployable(_ id: UUID, in owner: UUID) -> (assignment: MapAssignment, operation: MapOperation)? {
        guard let assignment = operations.state.assignments.first(where: { $0.id == owner }),
              let operation = assignment.operations.first(where: { $0.id == id }) else { return nil }
        let status = MapOperationAssignments.status(operation, in: assignment, today: HUDCalendarDay(Date()))
        return status.isOpen ? (assignment, operation) : nil
    }

    /// The shared session changed: a countdown that ran out shows SESSION
    /// COMPLETE (whatever module shows, while the HUD is on screen, as Work
    /// Mode's toast does); on the built Terra page a tick changes the
    /// digits and the waveform's lit part, and a start, pause, resume or end changes the
    /// page in place. Nothing is written during a sub-page swap or while the
    /// module is not active: `didActivate` and the next page read it afresh.
    private func focusChanged(finished: WorkModeOwner?) {
        if let finished { showSessionComplete(finished) }
        // During the briefing a session that ended or changed owner ends it (D86); a pause only stops its digits.
        if let briefing, briefing.holdsInput {
            if focus.session?.id != briefing.operation { briefing.finish() }
            return
        }
        guard isActive, !isTransitioning, !buildingTerra, builtMode == .terra else { return }
        let value = focus.snapshot
        if let bar = focusBar, let shown = shownFocus, let owner = focus.session, owner.id == shown.owner.id, (value.phase == .paused) == shown.paused {
            var look = bar.look
            look.time = WorkModeCanvas.timeText(value)
            look.progress = CGFloat(value.progress)
            bar.update(look)
            return
        }
        reconcileFocus(animated: true)
    }

    /// The bar, the header, the pick banner and the list follow the session:
    /// the bar comes in (or fades out) in place, without a page build.
    private func reconcileFocus(animated: Bool) {
        guard builtMode == .terra, !isTransitioning, !buildingTerra, !briefingHoldsInput else { return }
        let before = shownFocus?.owner
        if let owner = focus.session {
            if focusBar == nil { installFocusBar(on: page, animated: animated) }
            else { shownFocus = (owner, focus.snapshot.phase == .paused); focusBar?.update(focusLook(owner)) }
        } else if let bar = focusBar {
            focusBar = nil; shownFocus = nil
            bar.dismiss(animated: animated)
        }
        let headerWas = headerConcealed
        applyFocusChrome(animated: animated)
        guard before?.id != shownFocus?.owner.id || modelFocus != focus.session?.id else { return }
        // Pins and tags hold still while a session runs; DEPLOY follows the
        // session. A session an edit ended has both done by the edit's own pass next.
        if !endingFocusInEdit {
            refreshTerraModel()
            if let panel, let progress = operations.progress { panel.update(panelContext(progress)) }
        }
        // A bar that came or went turned the header, whose conceal refreshed
        // the router once the bar's and the banner's controls had changed.
        if headerConcealed == headerWas { refreshRouter() }
    }

    /// Ends the session of an operation an edit cleared or removed, inside
    /// that edit's `operationsChanged`: the bar goes and the chrome comes back
    /// at once, and the edit's own pass then updates the map and the panel
    /// once for both.
    private func endFocusInEdit(_ id: UUID) {
        endingFocusInEdit = true
        focus.end(id)
        endingFocusInEdit = false
    }

    /// Builds the bar for the running or paused session on `page` in one pass.
    private func installFocusBar(on page: HUDDesignPage, animated: Bool) {
        guard let owner = focus.session else { return }
        let bar = MapOperationFocusBar(page: page, look: focusLook(owner), env: env)
        bar.onStep = { [weak self] in self?.completeStep() }
        bar.onEnd = { [weak self] in self?.endFocus() }
        bar.onWarning = { [weak self] in self?.focusWarningPressed() }
        bar.onControlsChanged = { [weak self] in self?.refreshRouter() }
        HUDMotion.perform { page.layer.addSublayer(bar.layer) }
        focusBar = bar
        shownFocus = (owner, focus.snapshot.phase == .paused)
        // Added to a page on screen it wipes in; built with the page it
        // enters with the page's rows (after the Terra intro's marks), so it
        // never stands over the intro or ahead of the list.
        if animated { bar.playEntrance() } else { page.stagger(bar.layer) }
    }

    /// While the bar shows, the header and a pick banner fade out and take no
    /// input and the list dims (D29); an open panel hides the bar. The
    /// canvas takes one-second ticks only while the bar is on screen and the
    /// countdown runs.
    private func applyFocusChrome(animated: Bool, on target: HUDDesignPage? = nil) {
        let running = focusBar != nil
        concealPickBanner(running, animated: animated, on: target ?? page)
        column?.setDimmed(running, animated: animated)
        focusBar?.setConcealed(panel != nil, animated: animated)
        // Last: turning, it refreshes the router with the controls above as they now are.
        setHeaderConcealed(running, duration: animated ? MapOperationDuration.listFade : 0)
        setFocusViewing(isActive && focusBar.map { !$0.isConcealed } == true && focus.snapshot.phase == .running)
    }

    /// Reduce Motion changed: the bar's waveform plays or stands still as
    /// the countdown on screen allows (a briefing ends at its next tick).
    /// Turned on, it ends a Terra intro still playing, as a skip does.
    func refreshMotionPreference() {
        focusBar?.setWaving(viewingFocus && HUDRuntimeAppearance.ambientEnabled)
        if env.reducesMotion { skipIntro() }
    }

    /// The countdown runs on screen: Work Mode's ticks, and the bar's
    /// waveform with ambient motion on (D77); a bar built afresh while
    /// viewing (a page's rebuild) starts its waveform here too.
    private func setFocusViewing(_ viewing: Bool) {
        focusBar?.setWaving(viewing && HUDRuntimeAppearance.ambientEnabled)
        guard viewing != viewingFocus else { return }
        viewingFocus = viewing
        focus.setViewing(viewing, by: self)
    }

    /// The pick banner fades out with the header; a sector can still be picked on the map.
    private func concealPickBanner(_ concealed: Bool, animated: Bool, on target: HUDDesignPage) {
        guard let banner = pickBanner, concealed != pickBannerConcealed else { return }
        pickBannerConcealed = concealed
        HUDMotion.animate(banner.layer, "opacity", to: Float(concealed ? 0 : 1), duration: animated ? MapOperationDuration.listFade : 0,
                          timing: HUDEasing.ease, env: env)
        if concealed { chrome.removeAll { $0 === banner.layer } } else { chrome.append(banner.layer) }
        if let cancel = banner.cancel {
            if concealed { cancel.clearInteractionState(); target.remove(cancel) } else { target.add(cancel) }
        }
    }

    /// What the bar shows for `owner`: the operation's current code (a
    /// reorder relabels it), its title and its first open step; while the
    /// file is still loading, the code at deploy and the time only.
    private func focusLook(_ owner: WorkModeOwner) -> MapOperationFocusBar.Look {
        let value = focus.snapshot
        var look = MapOperationFocusBar.Look(code: owner.code, title: "", time: WorkModeCanvas.timeText(value), progress: CGFloat(value.progress),
                                             paused: value.phase == .paused, stepKey: "", stepText: "", stepIsItem: false, canStep: false,
                                             redacted: context.recordingMode, warning: focusWarning)
        guard let found = locateOperation(owner.id) else { return look }
        let operation = found.operation, step = L10n.text("STEP", "步骤")
        look.code = MapOperationAssignments.label(of: operation.id, in: found.assignment)
        look.title = operation.title
        if let index = operation.checklist.firstIndex(where: { !$0.done }) {
            look.stepKey = step + " " + HUDFormat.pad2(index + 1) + "/" + HUDFormat.pad2(operation.checklist.count) + "  "
                + HUDFormat.percent(MapOperationAssignments.progress(operation))
            look.stepText = operation.checklist[index].text
            look.stepIsItem = true
        } else {
            look.stepKey = step + " " + HUDFormat.pad2(1) + "/" + HUDFormat.pad2(1)
            look.stepText = L10n.text("Mark as cleared", "标记为完成")
        }
        // Off where the check would change nothing: an assignment waiting for a new cycle's start, a locked or cleared operation.
        let status = MapOperationAssignments.status(operation, in: found.assignment, today: HUDCalendarDay(Date()))
        look.canStep = operations.isLoaded && canEdit
            && operations.progress?.canEdit(operation.id, in: found.assignment.id) == true && status.isOpen
        return look
    }

    /// STEP COMPLETE: the panel's check on the first open item, or Mark as
    /// cleared (the demo's `stepdone`); the clear that follows ends the session.
    private func completeStep() {
        guard !isTransitioning, let owner = focus.session, let found = locateOperation(owner.id) else { return }
        let item = found.operation.checklist.firstIndex { !$0.done }
        guard item != nil || found.operation.checklist.isEmpty else { return }
        showResults(operations.edit { $0.toggle(item: item, of: owner.id, in: found.assignment.id, now: Date(), zone: .current) } ?? [])
    }

    /// END: the session ends, and the operation's panel opens on the next
    /// run-loop turn, once the bar has gone (the demo's `endFocus`).
    private func endFocus() {
        guard !isTransitioning, let owner = focus.session else { return }
        focus.end(owner.id)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isActive, !self.isTransitioning, self.shownMode == .terra, let progress = self.operations.progress,
                  let found = self.locateOperation(owner.id), self.deployable(owner.id, in: found.assignment.id) != nil,
                  let sector = progress.map.sectorIndex(id: found.assignment.sector), progress.isHeld(index: sector) else { return }
            self.openLevel(country: sector, assignment: found.assignment.id, panel: .operation(owner.id, in: found.assignment.id))
        }
    }

    /// SESSION COMPLETE with the late hex badge and the operation's code
    /// (D35); the operation stays open, so DEPLOY is on again.
    private func showSessionComplete(_ owner: WorkModeOwner) {
        guard context.host?.window?.isVisible == true else { return }
        // The owner carries the operation's current code (`operationsChanged` relabels it).
        toast(HUDToastRequest(icon: .timer, title: L10n.text("SESSION COMPLETE", "专注结束"), caption: owner.code, image: resultBadge(false)))
    }

    /// Esc is held while the bar can show: Terra on the active module, the session the map's.
    private var focusBlocksEsc: Bool { isActive && shownMode == .terra && focus.session != nil }

    /// Work Mode's Focus problems, from the app owner (as `WorkModeCanvas`):
    /// the bar's chip gives way to the warning button.
    func setFocusStatusMessage(_ value: String?, needsAccessibilityPermission: Bool = false) {
        focusWarning = WorkModeCanvas.FocusWarning(value, needsAccessibilityPermission: needsAccessibilityPermission)
        guard !isTransitioning, let bar = focusBar else { return }
        var look = bar.look
        look.warning = focusWarning
        bar.update(look)
    }

    private func focusWarningPressed() { focusWarning?.press(on: self, requestAccess: onRequestFocusAccess) }

    // MARK: New cycle

    /// The points button: the unlock pick, or with every sector held, NEW CYCLE.
    private func pointsPressed() {
        guard let progress = operations.progress else { return }
        if progress.heldMask == progress.map.allSectorsMask { askNewCycle() } else { startUnlockPick() }
    }

    /// NEW CYCLE asks first (the demo's texts), then hands the cleared
    /// assignments to Archive; the controls wait meanwhile (`isArchiving`).
    private func askNewCycle() {
        guard !isTransitioning, operations.progress?.canStartNewCycle == true, canEdit else { return }
        let request = HUDConfirmRequest(id: "map.newCycle", title: L10n.text("Start a new cycle?", "开始新周期？"),
                                        message: L10n.text("Cleared assignments go to Archive, the rest to your new start. Points and sectors reset and the start is free",
                                                           "已完成的委托存入档案库，其余移至新起点。勘测点与区域重置，新起点免费"),
                                        confirmTitle: L10n.text("Start", "开始"))
        confirm(request) { [weak self] in self?.startNewCycle() }
    }

    /// The hand-off; its completion may run at once (nothing cleared) or
    /// after Archive saved. The page follows the reset through `operationsChanged`.
    private func startNewCycle() {
        guard !isTransitioning else { return }
        let cycle = operations.state.progress.cycle
        operations.startNewCycle(using: archiver) { [weak self] result in self?.newCycleFinished(result, cycle: cycle) }
    }

    /// STORED IN ARCHIVE / OPERATIONS / CYCLE 01, CYCLE / 02 when nothing was
    /// archived, or NEW CYCLE NOT STARTED with the reason (the cycle is kept).
    /// A write landing after the HUD closed finds no canvas: no popup.
    private func newCycleFinished(_ result: Result<Bool, Error>, cycle: Int) {
        switch result {
        case .success(true):
            toast(HUDToastRequest(icon: .check, title: L10n.text("STORED IN ARCHIVE", "已存入档案库"), caption: MapOperationArchiveDocument.title(cycle: cycle)))
        case .success(false):
            toast(HUDToastRequest(icon: .check, title: L10n.text("CYCLE", "周期"), caption: HUDFormat.pad2(cycle + 1)))
        case .failure(let failure):
            toast(HUDToastRequest(icon: .warn, title: L10n.text("NEW CYCLE NOT STARTED", "未能开始新周期"), caption: failure.localizedDescription))
        }
    }

    // MARK: Live chrome (in place; no re-render on camera or pin changes)

    private func cameraChanged(animated: Bool) {
        zoomIn?.isEnabled = surface.canZoomIn
        zoomOut?.isEnabled = surface.canZoomOut
        guard let readout else { return }
        let value = String(format: "%.1f×", surface.camera.zoom)
        guard readout.text.text != value else { return }
        HUDMotion.perform {
            readout.text.text = value
            // Tabular figures: the width depends only on the length.
            let width = readoutWidths[value.count] ?? ceil(readout.text.preferredWidth)
            readoutWidths[value.count] = width
            readout.plate.frame = CGRect(x: Self.mapCenter.x - (width + 14) / 2, y: Self.readoutTop, width: width + 14, height: 21)
            readout.text.lineFrame = CGRect(x: 7, y: 4, width: width, height: 13)
        }
    }

    private func pinsChanged() {
        if shownMode == .earth, !isTransitioning { header.setCounter(counterText) }
        context.onInputStateChange?()
    }

    // MARK: Actions

    private func zoomStep(_ factor: Double) {
        gesture.release(commit: true)
        if shownMode == .earth {
            surface.zoom(at: WorldMapSurface.center, factor: factor, animated: true)
            surface.endGesture()
        } else {
            terra.zoom(at: TerraProjection.groundCentre, factor: CGFloat(factor))
            terra.endGesture()
        }
    }

    private func resetView() {
        gesture.release(commit: false)
        surface.reset()
    }

    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - Self.mapFrame.minX, y: point.y - Self.mapFrame.minY)
    }

    // MARK: Pointer, wheel and keyboard

    override func handlePointerDown(at point: CGPoint, event: NSEvent?) -> Bool {
        guard onTerrain(point) else { return false }
        gesture.release(commit: true)
        // A double-click on empty map goes up a level from the country view
        // (the demo's `dblclick`). One whose first click opened a level (a
        // country, or a pin's assignment) does nothing more: the fly-in plays on.
        let clicks = event?.clickCount ?? 0
        if clicks <= 1 { levelAtFirstClick = (openCountry, openAssignment) }
        if shownMode == .terra, clicks >= 2 {
            if levelAtFirstClick?.country != openCountry || levelAtFirstClick?.assignment != openAssignment { return true }
            if openCountry != nil, terra.mark(at: local(point)) == nil {
                goUp()
                return true
            }
        }
        if shownMode == .earth { surface.beginDrag(at: local(point)) } else { terra.beginDrag(at: local(point)) }
        context.onLockParallax?()
        return true
    }

    override func handlePointerDragged(to point: CGPoint) {
        if shownMode == .earth { surface.drag(to: local(point)) } else { terra.drag(to: local(point)) }
    }

    override func handlePointerUp(at point: CGPoint) {
        if shownMode == .terra {
            guard terra.isDragging else { return }
            switch terra.endDrag() {
            case .click(let press)?: terraClick(at: press)
            // A press on a pin opens its assignment; on a tag, its operation's
            // panel, and on the selected tag, the assignment's (the demo's `op` click).
            case .markClick(.pin(let id))?: openAssignmentLevel(id)
            case .markClick(.tag(let id))?: tagPressed(id)
            case .markMoved(let mark, let point)?: saveMark(mark, at: point)
            case nil: break
            }
            context.onInputStateChange?()
            return
        }
        guard surface.isDragging else { return }
        if let press = surface.endDrag() {
            if let pin = surface.pin(at: press) { surface.activatePin(id: pin.id) }
            else if surface.selectedPinID != nil { surface.deselect() }
            else { surface.recenter(at: press) }
        }
        context.onInputStateChange?()
    }

    private func tagPressed(_ id: UUID) {
        guard let assignment = openAssignment else { return }
        showPanel(selectedTag == id ? .assignment(assignment) : .operation(id, in: assignment))
    }

    /// Hover raises the sector under the pointer (Terra); not while a
    /// wheel, pinch or key gesture holds the camera, nor during the intro
    /// (the demo's loader takes the pointer; input only skips it).
    override func handlePointerMoved(at point: CGPoint?) {
        guard shownMode == .terra, !isTransitioning, !gesture.isHeld, !briefingHoldsInput else { return }
        if introTakesInput { terra.hover(at: nil); return }
        // A card keeps the sector it raised (its hover came first, from the host's highlight pass).
        if let point, column?.coversCard(point) == true { return }
        terra.hover(at: point.flatMap { onTerrain($0) ? local($0) : nil })
    }

    /// The host asks for the pointer again only when its kind changes (the
    /// pointing hand over a sector that can be opened or picked). The
    /// LOCATION block follows the hover.
    private func terraHoverChanged(_ sector: Int?) {
        queueLocationRefresh()
        let points = sector.map(terra.model.acts) ?? false
        guard points != pointsAtSector else { return }
        pointsAtSector = points
        context.onInputStateChange?()
    }

    /// A right press skips the briefing too and does nothing else (the
    /// canvas's capture would only close its popups); during its fade it does nothing.
    override func rightPointerDown(at point: CGPoint) -> Bool {
        if isActive, briefingTakesPresses { briefing?.finish(); return true }
        return super.rightPointerDown(at: point)
    }

    /// Terra's sector menu; on Earth a right-click does nothing (pins come only from ADD CLOCK).
    override func handleRightPointerDown(at point: CGPoint) -> Bool {
        guard onTerrain(point) else { return false }
        if shownMode == .terra { sectorMenu(at: point) }
        return true
    }

    /// The sector menu (the demo's `contextmenu`): the sector's code and the
    /// world point, then New assignment here and Open this sector, or LOCKED;
    /// nothing during a pick or the intro (which the press only skips).
    private func sectorMenu(at point: CGPoint) {
        if introTakesInput { skipIntro(); return }
        guard currentPick == nil, !isTransitioning, let progress = operations.progress,
              let sector = openCountry ?? terra.sector(at: local(point)), progress.map.sectors.indices.contains(sector) else { return }
        let target = progress.map.sectors[sector], world = terra.world(at: local(point)) ?? target.centroid
        let x = Int(world.x.rounded()), y = Int(world.y.rounded())
        var items = [HUDMenu.Item(id: "header", title: L10n.text("\(target.code)_SECTOR / \(x).\(y)", "\(target.code)_SECTOR / \(x).\(y)"), enabled: false)]
        if progress.isHeld(index: sector) {
            items.append(HUDMenu.Item(id: "new", title: L10n.text("New assignment here", "在此建立委托"), separatorBefore: true, enabled: canCreateAssignment))
            items.append(HUDMenu.Item(id: "open", title: L10n.text("Open this sector", "进入该区域")))
        } else {
            items.append(HUDMenu.Item(id: "locked", title: L10n.text("LOCKED", "未解锁"), separatorBefore: true, enabled: false))
        }
        openMenu(id: "map.sector", items: items, anchorRect: CGRect(origin: point, size: .zero)) { [weak self] item in
            guard let self, !self.isTransitioning else { return }
            switch item.id {
            case "new": self.newAssignment(in: target.id)
            case "open": if self.openCountry != sector { self.openCountryView(sector) }
            default: break
            }
        }
    }

    /// The wheel zooms at the pointer (`HUDMapGestures.wheelFactor`).
    override func handleScroll(at point: CGPoint, delta: CGPoint, event: NSEvent?) -> Bool {
        // The wheel does nothing while the briefing plays.
        if briefingHoldsInput { return true }
        // The new assignment form's operation fields scroll under the wheel.
        if shownMode == .terra, let panel, panel.scroll(at: point, by: delta.y) { return true }
        // The card window scrolls itself, never the map through a gap
        // between cards; a wheel gesture stays with the list or the map that
        // took its first event until it ends.
        if shownMode == .terra, !gesture.isHeld, !introTakesInput, let column {
            let now = ProcessInfo.processInfo.systemUptime
            let ends = HUDMapGestures.endsGesture(event)
            // A list hidden behind a panel or folded mid-gesture lets the rest of the gesture go to the map.
            if column.isConcealed || column.isFolded { listWheelDeadline = 0 }
            if now < listWheelDeadline || column.windowTakes(point) {
                column.scroll(by: delta.y)
                listWheelDeadline = ends ? 0 : now + HUDMapGestures.pause
                return true
            }
        }
        guard shownMode == .earth ? Self.onMap(point) : (gesture.isHeld ? Self.onMap(point) : onTerrain(point)) else { return false }
        if introTakesInput { skipIntro(); return true }
        if let factor = HUDMapGestures.wheelFactor(event, delta: delta) {
            if shownMode == .earth { surface.zoom(at: local(point), factor: factor) } else { terra.zoom(at: local(point), factor: CGFloat(factor)) }
            gesture.hold()
        }
        if HUDMapGestures.endsGesture(event) { gesture.release(commit: true) }
        return true
    }

    override func handleMagnify(at point: CGPoint, magnification: CGFloat) -> Bool {
        if briefingHoldsInput { return true }
        guard shownMode == .earth ? Self.onMap(point) : onTerrain(point) else { return false }
        if introTakesInput { skipIntro(); return true }
        if let factor = HUDMapGestures.pinchFactor(magnification) {
            if shownMode == .earth { surface.zoom(at: local(point), factor: factor) } else { terra.zoom(at: local(point), factor: CGFloat(factor)) }
            gesture.hold()
        }
        return true
    }

    /// Arrows pan, + / − zoom (`HUDMapGestures.keyStep`); on Earth, Esc
    /// deselects the selected pin (a pin goes only with its clock). Esc
    /// leaves the unlock pick through the back action.
    /// During the Terra intro every key only skips it (Esc does not close the HUD).
    override func handleKey(_ event: NSEvent) -> Bool {
        // Any key skips the briefing and does nothing else.
        if briefingHoldsInput { briefing?.finish(); return true }
        if introTakesInput { skipIntro(); return true }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        // Esc does nothing during a focus session (D6): no level change and
        // the HUD stays open; a lifted operation row still goes back.
        if event.keyCode == 53, focusBlocksEsc {
            _ = panel?.cancelRowDrag()
            return true
        }
        // Q / E: in a country view they switch countries (the list's tabs
        // stay), also with an assignment or operation panel open, which the
        // switch closes (the demo's `quickSwitch`); on the wider map the
        // page's tabs cycle them, except while the list is folded with its
        // tabs (the page has none then, D76). During a sub-page swap they do
        // nothing, so the leaving page's tabs never cycle.
        if shownMode == .terra, let key = event.charactersIgnoringModifiers?.lowercased(), key == "q" || key == "e" {
            if isTransitioning { return true }
            if openCountry != nil, panelContent?.isForm != true, panel?.isDraggingRow != true {
                quickSwitch(key == "q" ? -1 : 1)
                return true
            }
            // A form (its draft would be lost), a lifted row, or the wider
            // map's panel hiding the list's tabs: nothing.
            return panelContent != nil
        }
        switch HUDMapGestures.keyStep(event.keyCode) {
        case .pan(let pan)?:
            if shownMode == .earth { surface.pan(by: pan) } else { terra.pan(by: pan) }
            gesture.hold()
        case .zoom(let factor)?:
            zoomStep(factor)
        case nil:
            guard event.keyCode == 53, shownMode == .earth, surface.selectedPinID != nil else { return false }
            surface.deselect()
        }
        return true
    }

    /// A wheel, pinch or key gesture ended (`gesture`): a pause, the wheel's
    /// end, a press, a zoom step or the TERRA / EARTH switch commits the
    /// camera (one archive write, final detail); the HUD's close, a module
    /// leave, a sub-page swap and a reset leave it where it is.
    private func gestureEnded(commit: Bool) {
        if commit { if shownMode == .earth { surface.endGesture() } else { terra.endGesture() } }
        context.onInputStateChange?()
    }

    /// The map's pointer (spec: grab, grabbing while panning; a pointing hand
    /// over a Terra sector that can be opened or picked); nil leaves the
    /// HUD's own cursor. Box px; the host asks on cursor updates and presses.
    override func cursor(at point: CGPoint?) -> NSCursor? {
        if surface.isDragging || terra.isDragging { return .closedHand }
        // The panel's operation rows: the closed hand while one is lifted, the open hand over a grip.
        if let panel, isActive, let hand = HUDDragGrip.cursor(lifted: panel.isDraggingRow, grips: panel.dragGrips, at: point, in: root) { return hand }
        guard isActive, let point, onTerrain(point) else { return nil }
        if shownMode == .terra, !introTakesInput, let sector = terra.hovered, terra.model.acts(sector) {
            return .pointingHand
        }
        return .openHand
    }

    // MARK: Accessibility

    /// Pins are accessibility actions too (they are drawn by the map rather
    /// than controls), each named with its clock's city and time; a clock
    /// row's × is offered while it is transparent.
    /// On Terra, a sector whose name lies inside the input circle is a button
    /// while a click there does something (start, unlock or open it).
    override var accessibilityItems: [HUDAccessibilityItem] {
        // The briefing is one item; its press skips it.
        if isActive, let briefing, briefing.holdsInput {
            return [HUDAccessibilityItem(id: Self.briefingItem, label: briefing.summary, role: .button, rect: Self.circleFrame)]
        }
        var items = super.accessibilityItems
        guard isActive, !isTransitioning else { return items }
        let origin = Self.mapFrame.origin
        if shownMode == .terra {
            // A label stands on its bottom centre.
            for label in terra.sectorLabels
            where terra.model.acts(label.sector) && Self.circleContains(CGPoint(x: label.rect.midX, y: label.rect.maxY)) {
                items.append(HUDAccessibilityItem(id: "terra.sector:\(label.sector)", label: label.name, role: .button,
                                                  rect: label.rect.offsetBy(dx: origin.x, dy: origin.y)))
            }
            // In the country view each pin opens its assignment (a redacted title is named so).
            for pin in terra.pinTargets where Self.circleContains(CGPoint(x: pin.rect.midX, y: pin.rect.midY)) {
                items.append(HUDAccessibilityItem(id: "terra.pin:" + pin.id.uuidString, label: pin.title.isEmpty ? L10n.text("Redacted", "已隐藏") : pin.title,
                                                  role: .button, rect: pin.rect.offsetBy(dx: origin.x, dy: origin.y)))
            }
            // VoiceOver cannot drag: each operation row of the assignment panel offers its moves.
            items += rowMoveItems
            if let bar = focusBar, !bar.isConcealed {
                // The running operation and whether it is paused, as the bar's top row shows them.
                items.append(HUDAccessibilityItem(id: "map.focus.operation", label: bar.summary, role: .text(bar.look.code),
                                                  rect: bar.layer.convert(bar.topRow, to: root)))
                let time = bar.look.time
                items.append(HUDAccessibilityItem(id: "map.focus.time", label: L10n.text("Focus time \(time)", "专注时间 \(time)"), role: .text(time),
                                                  rect: bar.digitsLayer.convert(bar.digitsLayer.bounds, to: root)))
            }
            // The list's cards not built yet open their assignments too, and delete them while the store takes edits.
            for card in column?.unbuiltCards ?? [] {
                items.append(HUDAccessibilityItem(id: "map.card:" + card.id.uuidString, label: card.title, role: .button, rect: card.rect))
                if canEdit {
                    items.append(HUDAccessibilityItem(id: MapOperationListColumn.deletePrefix + card.id.uuidString, label: L10n.text("Delete: ", "删除：") + card.title,
                                                      role: .button, rect: card.rect))
                }
            }
            return items
        }
        for (index, pin) in surface.pins.enumerated() {
            let point = surface.screen(surface.pinPoint(pin))
            guard Self.circleContains(point) else { continue }
            items.append(HUDAccessibilityItem(id: "map.pin:" + pin.id.uuidString,
                label: WorldMapPinArtwork.title(for: pin.style) + " " + HUDFormat.pad2(index + 1) + (earth.spoken(pin).map { ", " + $0 } ?? ""),
                role: .button, rect: CGRect(origin: CGPoint(x: origin.x + point.x, y: origin.y + point.y), size: .zero)
                    .insetBy(dx: -WorldMapPinMarker.pinHitRadius(pin.style), dy: -WorldMapPinMarker.pinHitRadius(pin.style))))
        }
        return items + earth.accessibilityItems(in: root)
    }

    /// The open assignment panel's row moves (`MapOperationPanel.rowMoves`), on each row's grip, while the store takes edits.
    private var rowMoveItems: [HUDAccessibilityItem] {
        guard case .assignment(let owner)? = panelContent, let panel, canEdit,
              let assignment = operations.state.assignments.first(where: { $0.id == owner }) else { return [] }
        let labels = MapOperationAssignments.labels(assignment)
        return MapOperationPanel.rowMoves(assignment).compactMap { move in
            guard let grip = panel.operationGrip(move.id), grip.layer.isVisible(in: root), let code = labels[move.id] else { return nil }
            return HUDAccessibilityItem(id: "map.move:" + move.id.uuidString + ":" + move.move.rawValue,
                                        label: MapOperationPanel.label(move.move, code: code), role: .button, rect: grip.rect(in: root))
        }
    }

    /// A VoiceOver row move (`map.move:<operation>:<move>`): the same model move as the drop.
    private func performRowMove(_ id: String) {
        let parts = id.split(separator: ":")
        guard !isTransitioning, parts.count == 3, let operation = UUID(uuidString: String(parts[1])),
              let kind = MapOperationPanel.RowMove(rawValue: String(parts[2])), case .assignment(let owner)? = panelContent,
              let assignment = operations.state.assignments.first(where: { $0.id == owner }),
              let index = assignment.operations.firstIndex(where: { $0.id == operation }),
              let intent = MapOperationPanel.rowMove(kind, at: index, in: assignment) else { return }
        operations.edit { $0.moveOperation(operation, relativeTo: intent.target, mode: intent.mode, in: owner) }
    }

    override func performAccessibilityAction(_ id: String) {
        if id == Self.briefingItem { if briefingHoldsInput { briefing?.finish() }; return }
        if id.hasPrefix("map.pin:"), let uuid = UUID(uuidString: String(id.dropFirst(8))) { surface.activatePin(id: uuid); return }
        if id.hasPrefix("terra.sector:"), let sector = Int(id.dropFirst(13)) { activateSector(sector); return }
        if id.hasPrefix("terra.pin:"), let uuid = UUID(uuidString: String(id.dropFirst(10))) { openAssignmentLevel(uuid); return }
        if id.hasPrefix("map.card:"), let uuid = UUID(uuidString: String(id.dropFirst(9))) { openAssignmentFromList(uuid); return }
        // A card not built yet has no × control: its delete item asks here.
        let deletePrefix = MapOperationListColumn.deletePrefix
        if id.hasPrefix(deletePrefix), let uuid = UUID(uuidString: String(id.dropFirst(deletePrefix.count))), column?.builtCard(uuid) == nil {
            if canEdit { askDelete(.assignment(uuid), fromList: true) }
            return
        }
        if id.hasPrefix("map.move:") { performRowMove(id); return }
        super.performAccessibilityAction(id)
    }

    /// VoiceOver moves the meeting window's preview (its slider).
    override func adjustAccessibilitySlider(_ id: String, value: Double) {
        guard id == "map.meeting", shownMode == .earth, !isTransitioning, let meeting = earth.meeting else {
            super.adjustAccessibilitySlider(id, value: value); return
        }
        meeting.onPreview?(value)
    }
}
