import AppKit
import QuartzCore

/// The OEM module: Open Endfield Map in the centre disc (MOD-17, PLAN.md
/// sections 1 and 2, D3 to D18). The map (`OEMSurface`) fills the disc like
/// Map's, dark in both themes (D17), and takes input only inside Map's input
/// circle; the 3D Map (`OEMSurface3D`) stands over it in the same disc while
/// it shows, and its Overview (`OEMOverview3D`, OEM's white-model Diorama,
/// owner decision 1) over both while its switch is on: off by default, kept
/// per region, in the panel's 3D card; a press on one of its levels opens
/// that area in the 3D Map, and it lights the player's area. The header's
/// switch picks the view: 3D Map (where OEM's 3D index lists one of the
/// region's areas), 2D Map and, where the region has
/// satellite images, Satellite; each region keeps its own (owner decision
/// 10), a region with none opening in 3D Map. Until the 3D Map's area is
/// there the disc stays dark: the 2D map shows only as the chosen view,
/// never under a 3D view; while Follow stands where OEM has no 3D data,
/// the 2D Map shows by itself (owner decision 8). Over them stand
/// the region tabs (Q / E), the floor strip on the right (in 3D, the shown
/// area's floors, M all of them), the area strip on the left (`[` / `]`),
/// the Filter button and its panel at the lower left, Follow (or the
/// account line) at the lower right, the credit between them (a button to
/// OEM's site), the map-view switch in the header, and the point card.
/// While OEM loads past a quiet wait, or a load failed, the map intro's
/// loader stands in the map's place (`syncLoader`); an answer no retry
/// changes (an Intel Mac on macOS 10.15 (D3), a manifest this build cannot
/// read, no 3D map for the area, the place or on this Mac) is said in its
/// place instead. Whatever stands over
/// the map takes presses, hover, the wheel and pinches before a marker under
/// it (`chromeRects`). While the 3D Map shows, the map's gestures move its
/// camera (a drag turns and tilts, Shift pans, Shift and the arrows turn and
/// tilt); only a pan is a manual move, so a turn, a tilt or a zoom keeps Follow.
/// On the 2D map and Satellite too a zoom keeps Follow: with Follow on it
/// pivots on the player, with Follow off at the pointer; a pan ends Follow.
///
/// A click on any point's icon moves the point to its next state, as on
/// OEM's site (not collected, next goal, collected, then not collected
/// again), and opens its card; the card's tick collects or uncollects it,
/// and Space and VoiceOver's marker items do what the click does.
///
/// The loader and the progress outlive each HUD (`OverlayController` owns
/// them); the canvas asks for the release when it is first shown, and a new
/// HUD's page opens as the last one was left (`OEMPageMemory`, in memory
/// with the progress until the app quits). Regions, floors, filters and
/// the card change in place, never by a sub-page swap.
/// Whatever lands from a worker or the account (a release, a region's points,
/// a live position, a consent answer) while the page may be leaving (input
/// stopped at `suspendInput`: a module switch or the HUD's close; or a
/// sub-page swap in flight) is kept, and the next showing (`makeContent`,
/// `didActivate`) builds from it. Esc closes the point card, then a group's
/// ring, then the filter panel, then the HUD.
///
/// OEM's first loading showing of each day opens with Map & Operation's
/// intro (`MapIntro`'s cover with OEM's lines, then `OEMIntro`'s build): the
/// cover waits for the chosen view's load, with UPLINK FAILED on a failed
/// one, and the header, the region tabs and the map's controls come in
/// behind it (`playEntrance`, `syncIntro`). Every other load shows the same
/// cover from its loader on, in the map's place under the page's controls.
final class OEMCanvas: HUDDesignCanvas, HUDDiscMapContent {
    /// What the page shows.
    enum Phase: Equatable {
        /// The release is loading (or not asked for yet).
        case loading
        /// The release landed; its regions are listed.
        case ready
        /// Nothing usable on disk and nothing downloaded (offline, a diagnostic run).
        case unavailable
        /// ImageIO reads WebP only from macOS 11, and every OEM image is WebP (D3).
        case unsupported
        /// OEM's manifest has a schema this build does not read.
        case updateNeeded
    }

    let loader: OEMLoader
    let progress: OEMProgressController
    /// The OEM role and its live location; the HUD sets OEM's showing
    /// (`setOEMVisible`), and the app (OverlayController) sets Recording mode.
    let account: HypergryphAccountController
    let surface: OEMSurface
    /// The 3D Map, over the 2D map in the same disc; the page shows one of them.
    let surface3D: OEMSurface3D
    /// The 3D Map's Overview (OEM's Diorama, owner decision 1), over the 3D Map in the same disc while its switch is on.
    let overview: OEMOverview3D
    private(set) var phase: Phase
    private(set) var release: OEMRelease?
    /// The region shown: the last chosen one, else the manifest's default.
    private(set) var regionID: String?
    private var loading = false
    /// Input stopped at `suspendInput`: the page may be leaving, so what
    /// lands waits for the next showing.
    private var inputSuspended = false
    /// The state the installed page was built from.
    private var renderedState: RenderedState?
    private struct RenderedState: Equatable {
        let phase: Phase
        let releaseID: String?
    }
    private var currentState: RenderedState { RenderedState(phase: phase, releaseID: release?.manifest.releaseId) }
    /// Opens a point's OEM page (D15); tests replace it.
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    // MARK: State: the map

    /// One disc carries the map and the backdrop's rim fade, as Map's.
    private let disc = HUDLayer.plain("oem.disc"), discFade = HUDLayer.plain("oem.disc.fade")
    /// A wheel, pinch or key gesture held until input pauses.
    private let gesture = HUDMapGestures.Hold()
    /// `suspendInput` ended a press or a gesture before the camera came to rest.
    private var cameraUnsettled = false
    /// Loaded regions' points and names, for this HUD.
    private var contents: [String: OEMRegionContent] = [:]
    private var regionRequest = 0
    private var regionLoading: String?
    /// Regions whose points could not load (offline with nothing kept): the
    /// loader reads UPLINK FAILED in the map's place (a line, for data that
    /// needs an app update); the next showing of the region tries again.
    private var regionFailures: [String: OEMLoadError] = [:]
    /// Each region's camera when it was left, so coming back keeps the view.
    private var cameras: [String: OEMCamera] = [:]
    /// The page let go of its images after a module leave (`releaseRasterWorkingSet`).
    private var imagesRelease: DispatchWorkItem?
    /// A hidden 3D view's frames go once the switch's fade has passed (`syncMaps`).
    private var framesRelease: DispatchWorkItem?

    // MARK: State: chrome

    /// Page content over the map, each group in its own host so it can be
    /// built again in place (a region, a floor, the account's card).
    private let floorHost = HUDLayer.plain("oem.floors"), areaHost = HUDLayer.plain("oem.areas"), lowerHost = HUDLayer.plain("oem.lower")
    private let emptyHost = HUDLayer.plain("oem.empty"), panelHost = HUDLayer.plain("oem.panel"), cardHost = HUDLayer.plain("oem.card")
    /// Over everything else: the area chip shows above the point card.
    private let chipHost = HUDLayer.plain("oem.chip")
    /// The hosts share the page's coordinates. The filter clips its slide at the inner rim.
    private var hosts: [CALayer] { [floorHost, areaHost, lowerHost, emptyHost, panelHost, cardHost, chipHost] }
    private var regionTabs: HUDTabs?
    /// The header's map-view switch and the views it lists, in its order.
    private var mapViewSwitch: HUDSegmentedControl?
    private var mapViewOptions: [OEMMapView] = []
    /// The switches this page built, by the views they list: a change between
    /// regions with two and three views swaps them instead of building one.
    private var mapViewSwitches: [[OEMMapView]: HUDSegmentedControl] = [:]
    private var filterButton: HUDButton?
    /// The credit on the Filter button's row: a button to OEM's site.
    private(set) var creditButton: HUDButton?
    private var floorStrip: HUDSegmentedControl?
    private var floorArea: HUDScrollArea?
    /// The floor strip's floors, top to bottom (the 3D Map's tiers while it shows).
    private var floorIDs: [String] = []
    /// The area strip on the left (Valley IV, Wuling): OEM's jump to an area.
    private var areaStrip: HUDSegmentedControl?
    private var areaScroll: HUDScrollArea?
    /// The region's areas the strip lists, and the one last jumped to (it
    /// stays marked until the region changes, OEM's way).
    private var jumpAreas: [OEMSubregion] = []
    private(set) var markedArea: String?
    /// The area's full name beside the strip while the pointer is over its button.
    private var areaChip: HUDChip?
    private var lowerControls: [HUDControl] = []
    private var panelControls: [HUDControl] = []
    private var cardControls: [HUDControl] = []
    private(set) var followButton: HUDButton?
    /// The account line in Follow's place, "Link an account" or no Endfield
    /// role (a dark chip, legible over bright images).
    private(set) var accountLine: HUDChip?
    /// "Map data needs an app update" over Follow or the account line (Q19).
    private(set) var updateNotice: HUDChip?
    /// The open filter panel.
    private(set) var panel: OEMFilterPanel?
    /// The panel on its way out: out of the router at once, removed when its
    /// slide ends (at once on a leave); opening again turns it round.
    private var leavingPanel: OEMFilterPanel?
    /// The panel's open cards: the saved ones once the progress loaded,
    /// kept here too so a read-only progress still opens and closes them.
    private var openSections: Set<String>?
    /// Collected points per type in the shown region, counted for the cells
    /// built and dropped when the ticks or the region change.
    private var collectedCounts: [String: Int] = [:]
    private var countedCollected: Set<String> = []
    /// The open card's parts that follow its point's state in place.
    private var cardState: CardState?
    private struct CardState {
        let tick: OEMPointTick
        let status: HUDTextLayer
        /// VoiceOver reads the status (the type's name, then the state).
        let readout: HUDReadout
        let regionCount: HUDTextLayer
        let areaCount: HUDTextLayer
    }
    /// The open card's icon, filled when the icon lands after the card opened.
    private var cardIcon: (layer: CALayer, path: String)?
    /// The open card's route ends (OEM's other end of its relations): drawn
    /// while the card is open, even when their type is hidden (X6).
    private var cardEnds: Set<Int> = []
    /// The card's plate on the page; any other plate in `cardHost` is a card
    /// on its way out (closed, or swapped for another point's).
    private var cardPlate: CALayer?
    /// The page's layer holding the map; every other layer of the page stands over it.
    private var well: CALayer?
    private(set) var isFilterPanelOpen = false
    /// The point whose card is open (an index into the region's points).
    private(set) var cardPoint: Int?

    // MARK: State: the map view

    /// Views chosen while the progress takes no edits: this session's only.
    private var sessionViews: [String: OEMMapView] = [:]
    /// Overview switches turned while the progress takes no edits: this session's only.
    private var sessionOverviews: [String: Bool] = [:]
    /// Follow stands where OEM has no 3D data: the 2D Map shows by itself
    /// (owner decision 8); the saved view stays, and comes back at the next
    /// reading once Follow is off (`showPosition3D`).
    private(set) var flatForPlayer = false
    /// The disc stays empty while the 3D Map's area may be kept on disk, at
    /// most `preparingDelay` (no 2D flash on open), and while OEM's data
    /// loads from the moment the page appears (no loader on a quick reopen).
    private var emptyWait: WorkModeTimer?
    /// The page appeared in this showing (its entrance, else its activation).
    private var appeared = false
    /// Another region's scene is leaving for the next one: the page reads
    /// the 3D Map's status once both are done (`open3D`).
    private var holdsLayerStatus = false
    private var indexAsked = false
    /// 3D Map was pressed on the 2D map before OEM's 3D index was read: the
    /// index's landing opens it as from the 2D map (its area and floor)
    private var opensFromFlat = false
    /// A floor was chosen on the 2D map (its strip, a point on another
    /// floor) since the 3D Map last handed over to it: 3D Map then shows the
    /// 2D floor (`chosenFlatTier`). A region change drops it with the 2D floor
    private var flatFloorChosen = false
    /// The wait before a failed 3D index or area is asked for again.
    private var layerRetry: WorkModeTimer?
    /// The floor strip's level while the 3D Map shows (it lists that level's floors), and whether the Overview showed (it has none).
    private var stripLevel: String?
    private var stripOverview = false
    /// A region change builds its chrome at its end (`switchRegion`).
    private var buildsRegionChrome = false
    /// The final answer the disc's line shows.
    private var emptyMessage: String?

    // MARK: State: the intro

    /// The intro's cover and its scan line (`MapIntro`, `OEMIntro`), the top
    /// two layers of the disc: over the 2D map (its names and player too),
    /// the 3D Map and the Overview, under every control host (they stand on
    /// the page over the disc's well). Both move with the disc into each
    /// rebuilt page (the release landing) and share its rim fade.
    private let cover = HUDLayer.plain("map.intro"), scan = HUDLayer.gradient("oem.intro.scan")
    /// The cover's showing and its mode, while it is up.
    private var intro: (showing: MapIntro.Showing, mode: IntroMode)?
    private enum IntroMode {
        /// The day's opening: the page waits behind it (`opening`).
        case opening
        /// In the map's place, under the page's controls (`showCoverInPlace`).
        case inPlace
    }
    /// Raised by each showing: the end of an older one no longer reaches the page.
    private var introToken = 0
    /// The opening's hold on the page: its entrance's offset, when the
    /// header and the region tabs enter, and (once loaded) when the map's
    /// controls do (`holdPage`).
    private var opening: (offset: CGPoint, headerAt: CFTimeInterval, controlsAt: CFTimeInterval?)?
    /// The page's last module entrance came with the opening, which shows
    /// the disc at once: what is left of that entrance never brings the
    /// disc's well in (`playPageEntrance`).
    private var openedWithIntro = false
    /// The build under the scan line and the view it builds: once it has
    /// started, any other view ends the intro.
    private var introBuild: (build: OEMIntro.Build, view: IntroView)?
    /// The view the cover in the map's place waits for: another view,
    /// region or area ends it (`syncLoader`).
    private var loaderView: IntroView?
    /// A view of the page: its region, its map view (nil until OEM's data
    /// is in) and the Overview, and on the 3D Map the area asked for (nil
    /// until known).
    private struct IntroView: Equatable {
        let region: String?
        let view: OEMMapView?
        let overview: Bool
        let area: String?

        /// `next` only tells what this one did not know yet: the view once
        /// OEM's data is in, or then the 3D Map's area.
        func learns(_ next: IntroView) -> Bool {
            view == nil || area == nil && region == next.region && view == next.view && overview == next.overview
        }
    }
    /// The day the opening was last used (one date string, `OEMRules.Intro`).
    private let openingDay: HUDDailyMark
    /// The page left while a cover played: the disc is paused on that frame.
    private var introHeld = false
    /// A sub-page swap is under way: its entrance is no module entrance.
    private var swapsPage = false
    /// The state box (an older macOS, an app update needed) on the page,
    /// which waits behind a cover until it ends.
    private weak var stateBox: CALayer?
    /// The key of the cover's holds on the page (kept through the HUD's open, `keepsEntranceAnimation`).
    private static let introHoldKey = MapIntro.key + ".hold"

    // MARK: State: live position

    /// Follow keeps the player centred (D13): on when OEM first shows in
    /// this run while sharing, kept as it was left at every later showing
    /// (a new HUD's too) while sharing, off on any manual move, on again
    /// with the button.
    private(set) var following = false
    /// Follow was chosen in this run: from sharing once the progress has
    /// loaded, or by a manual move or the button (the page memory carries
    /// it to a new HUD's page). Until then the progress's first load chooses it.
    private var followDecided = false
    /// The player's level in OEM's 3D files (memory only) and the guess's agreement (OEM's two readings).
    private var playerPlace: OEMLayerPlace?
    private var agreement = OEMLayerResolver.Agreement()
    /// The player's reading resolves to no 3D level (the line while Follow is off).
    private var playerOff3D = false
    /// The last reading on the maps (its game level, position and time) and
    /// the way the player walked (`OEMScenePlayer.heading`, nil before the
    /// first walk), both as the game reads them (each map takes them into
    /// OEM's data frame, `OEMGameTransform.game(reading:)`): decided here
    /// once, so the 2D and 3D arrows always agree.
    /// Memory only, and both go when the account drops the reading (sharing
    /// off, Recording mode, a sign-out, another role: `dropPlayerTrack`).
    private var playerTrack: OEMScenePlayer.Reading?
    private var playerHeading: SIMD2<Double>?
    private var positionObserver: UUID?
    private var accountObserver: UUID?
    /// A position or account change that landed while input was stopped.
    private var positionPending = false
    private var accountPending = false
    /// The consent's POST runs (the share switch waits for it).
    private(set) var agreeing = false

    // MARK: State: the page memory

    /// The page showed in this HUD: only then does its leave write the page
    /// memory (`remember`), so a HUD that never opened OEM leaves it as it was.
    private var hasShown = false
    /// What a new HUD's page takes from the last one's memory once it can
    /// (`restore`): the 2D map's floor when its region shows; the filter
    /// panel, open once the release is here (`buildPage`), and its scroll,
    /// or the card, once the region's points are (`restoreKept`).
    private var keptFloor: OEMPageMemory.Floor?
    private var keptPanelOffset: CGFloat?
    private var keptCard: OEMPageMemory.Card?

    /// - decodesWebP: whether this Mac reads OEM's images (`OEMLoader.decodesWebP`); tests pass false for D3.
    /// - layerHooks, overviewHooks: the 3D Map's and its Overview's loads and frames (tests); the app's read `loader.layers`.
    /// - openingDay: the day the opening was last used: the app's is in the
    ///   user's defaults, others (tests, previews) keep theirs in memory.
    init(context: HUDDesignContext, loader: OEMLoader, progress: OEMProgressController, account: HypergryphAccountController,
         decodesWebP: Bool = OEMLoader.decodesWebP, layerHooks: OEMSurface3D.Hooks? = nil, overviewHooks: OEMOverview3D.Hooks? = nil,
         openingDay: HUDDailyMark = .memory()) {
        self.loader = loader
        self.progress = progress
        self.account = account
        self.openingDay = openingDay
        // The disc's size on screen sets which names show (OEM's rule is in its site's zoom), read along its middle
        // row: the parallax tilt and turn barely change that row's length, but widen the box around the whole disc
        surface = OEMSurface(env: context.env, loader: loader, screenScale: {
            let frame = HUDCentreBackdrop.frame
            let row = context.projected(CGRect(x: frame.minX, y: HUDCentreBackdrop.centre.y, width: frame.width, height: 0))
            return hypot(row.width, row.height) / frame.width
        })
        surface3D = OEMSurface3D(hooks: layerHooks ?? .live(loader.layers), contentsScale: context.env.renderScale)
        overview = OEMOverview3D(hooks: overviewHooks ?? .live(loader.layers), contentsScale: context.env.renderScale)
        phase = decodesWebP ? .loading : .unsupported
        super.init(module: .oem, context: context)
        gesture.onBegin = { [weak self] in self?.context.onLockParallax?() }
        gesture.onEnd = { [weak self] commit in self?.gestureEnded(commit: commit) }
        surface.onPicture = { [weak self] in self?.pictureLanded() }
        surface.onLocalImages = { [weak self] in self?.syncIntro() }
        surface.onIconsLanded = { [weak self] in self?.iconsLanded() }
        surface3D.onStatusChange = { [weak self] in self?.layerStatusChanged() }
        surface3D.reducesMotion = { [env = context.env] in env.reducesMotion }
        surface3D.ambient = { HUDRuntimeAppearance.ambientEnabled }
        surface3D.onOverlay = { [weak self] in self?.pictureLanded() }
        surface3D.onCameraSettled = { [weak self] in self?.cameraSettled3D() }
        // A floor chosen on the 2D map shows in the 3D Map: Follow ends, as when it is picked on the strip (owner decision 9)
        surface3D.onWantedTierShown = { [weak self] in if self?.following == true { self?.manualMove() } }
        overview.onStatusChange = { [weak self] in self?.layerStatusChanged() }
        overview.applyScale = { [env = context.env] in env.applyScale(to: $0) }
        progress.onChange = { [weak self] in self?.progressChanged() }
        positionObserver = account.observePosition { [weak self] in self?.positionChanged() }
        accountObserver = account.observe { [weak self] in self?.accountChanged() }
        HUDMotion.perform {
            disc.frame = WorldMapCanvas.mapFrame
            discFade.frame = disc.bounds; discFade.contentsGravity = .resize
            disc.mask = discFade
            surface.layer.frame = disc.bounds
            disc.addSublayer(surface.layer)
            disc.addSublayer(surface3D.layer)
            disc.addSublayer(overview.layer)
            cover.isHidden = true; scan.isHidden = true
            disc.addSublayer(scan)
            disc.addSublayer(cover)
            for host in hosts where host !== panelHost { host.frame = CGRect(origin: .zero, size: HUDMetric.box) }
            MapOperationPanel.clipSlides(in: panelHost, to: WorldMapCanvas.circleFrame)
        }
        env.applyScale(to: scan)
        if let memory = progress.pageMemory { restore(memory) }
        if progress.isLoaded { applyFilter() }
    }

    /// A page a new HUD builds opens as the last one was left (`OEMPageMemory`).
    private func restore(_ memory: OEMPageMemory) {
        regionID = memory.regionID
        cameras = memory.cameras
        keptFloor = memory.floor
        flatFloorChosen = memory.flatFloorChosen
        surface3D.restore(memory.scenes)
        overview.restore(memory.overviews)
        markedArea = memory.markedArea
        keptPanelOffset = memory.panelOffset
        keptCard = memory.card
        openSections = memory.openSections
        sessionViews = memory.sessionViews
        sessionOverviews = memory.sessionOverviews
        followDecided = memory.followDecided
        // The 3D Map hears it too; the first showing keeps it only while sharing (`didActivate`).
        setFollowing(memory.following)
    }

    /// The page as it leaves, for the next HUD's page: every leave (the
    /// HUD's close, a module leave) stops input first (`suspendInput`).
    /// What this page kept and has not shown yet goes on with it.
    private func remember() {
        guard hasShown else { return }
        if let regionID, surface.region?.id == regionID { cameras[regionID] = surface.camera }
        var card = keptCard
        if let cardPoint, let content = surface.content, content.points.indices.contains(cardPoint) {
            card = OEMPageMemory.Card(region: content.regionID, point: content.points[cardPoint].id)
        }
        progress.pageMemory = OEMPageMemory(
            regionID: regionID, cameras: cameras,
            floor: surface.region.map { OEMPageMemory.Floor(region: $0.id, id: surface.floorID) } ?? keptFloor, flatFloorChosen: flatFloorChosen,
            scenes: surface3D.memory, overviews: overview.memory, markedArea: markedArea,
            panelOffset: keptPanelOffset ?? (isFilterPanelOpen ? panel?.offset ?? 0 : nil), card: card,
            openSections: openSections, sessionViews: sessionViews, sessionOverviews: sessionOverviews,
            following: following, followDecided: followDecided)
    }

    /// What the last page left open comes back once the region's points are
    /// on the showing page: the filter panel's scroll, or the card (its point
    /// found by ID, unless the filters hide its type since).
    private func restoreKept() {
        guard keptPanelOffset != nil || keptCard != nil, renderedLanguage != nil, !inputSuspended, !isTransitioning, isActive,
              phase == .ready, let content = surface.content, content.regionID == regionID else { return }
        if let offset = keptPanelOffset {
            keptPanelOffset = nil
            reloadPanel(offset: offset)
        }
        guard let kept = keptCard else { return }
        keptCard = nil
        guard kept.region == content.regionID, let index = content.points.firstIndex(where: { $0.id == kept.point }),
              shownTypes.contains(content.points[index].type) else { return }
        openCard(index, animated: false)
    }

    deinit {
        imagesRelease?.cancel()
        if let positionObserver { account.removePositionObserver(positionObserver) }
        if let accountObserver { account.removeObserver(accountObserver) }
    }

    /// The region tabs and the floor strip (tests).
    var regionTabsForTesting: HUDTabs? { regionTabs }
    var floorStripForTesting: HUDSegmentedControl? { floorStrip }
    var mapViewSwitchForTesting: HUDSegmentedControl? { mapViewSwitch }
    var areaStripForTesting: HUDSegmentedControl? { areaStrip }
    var areaChipForTesting: HUDChip? { areaChip }
    /// The intro's showing while a cover is up, and whether it stands in the map's place (tests).
    var introForTesting: (showing: MapIntro.Showing, inPlace: Bool)? { intro.map { ($0.showing, $0.mode == .inPlace) } }

    // MARK: HUDDiscMapContent

    /// The player's pulse ring while it shows (Map's gate), on either map;
    /// and while a cover waits for the load, its loader's loops and the
    /// page's layers it holds meanwhile (they run until the outcome).
    var pulseAnimationCount: Int { surface.pulseAnimationCount + surface3D.pulseAnimationCount + introWaitCount }

    private var introWaitCount: Int {
        guard let intro, intro.showing.isShown, !intro.showing.isLoaded else { return 0 }
        func count(_ layer: CALayer) -> Int {
            (layer.animationKeys()?.count ?? 0) + (layer.mask.map(count) ?? 0) + (layer.sublayers ?? []).reduce(0) { $0 + count($1) }
        }
        return count(cover) + (introControls + [stateBox].compactMap { $0 }).filter { $0.animation(forKey: Self.introHoldKey) != nil }.count
    }

    /// Starts the release while the shell deploys; the rim fade is made
    /// ready, and the 3D Map's programs compile (once a run) when the shown
    /// region opens in it (`applyMapView` starts them for a later one). A
    /// cover held since the page left ends.
    func prepareForPresentation() {
        endHeldIntro()
        if discFade.contents == nil { HUDMotion.perform { discFade.contents = HUDCentreBackdrop.mask } }
        if wants3D { surface3D.prepare() }
        requestRelease()
    }

    /// Module input stopped: an inactive page wants no images, and its layers
    /// let go of theirs once the module transition has played (the leaving
    /// picture keeps them until then).
    func releaseRasterWorkingSet() {
        guard !isActive else { return }
        loader.setWanted([])
        imagesRelease?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isActive else { return }
            self.imagesRelease = nil
            self.endHeldIntro()
            self.surface.releaseImages()
            self.surface3D.releaseFrames()
            self.overview.releaseFrames()
        }
        imagesRelease = work
        DispatchQueue.main.asyncAfter(deadline: .now() + HUDModuleContent.transitionDuration, execute: work)
    }

    /// Reduce Motion turned on ends the opening as a skip does (the header
    /// and the controls show at once) and a build in the map's place (the
    /// view shows as it is); a cover still waiting in the map's place stands still.
    func refreshMotionPreference() {
        surface.refreshMotionPreference()
        surface3D.refreshMotionPreference()
        guard env.reducesMotion, let intro else { return }
        if intro.mode == .opening || intro.showing.isLoaded {
            endAnimation()
        } else if intro.showing.form != .still {
            showCoverInPlace()
            syncIntro()
        }
    }

    // MARK: Lifecycle

    override func makeContent(for module: HUDModule, style: HUDModuleContentStyle) -> CALayer {
        // The page enters again: a release the last leave scheduled must not
        // reach the entering picture (a quick switch away and back).
        imagesRelease?.cancel(); imagesRelease = nil
        requestRelease()
        prepareForPresentation()
        let content = super.makeContent(for: module, style: style)
        // The page entering shows what landed while it was away.
        if renderedLanguage != nil, !isTransitioning, renderedState != currentState { rerender() }
        return content
    }

    override func didActivate() {
        hasShown = true
        inputSuspended = false
        appear(after: 0)
        imagesRelease?.cancel(); imagesRelease = nil
        // D12: edits a failed write kept are written again when OEM shows.
        progress.retryPendingSaves()
        loader.onSatelliteChange = { [weak self] in
            guard let self, self.isActive, !self.inputSuspended, !self.isTransitioning else { return }
            self.showRegionIfNeeded()
        }
        loader.checkSatellite()
        requestRelease()
        refresh()
        prepareForPresentation()
        showRegionIfNeeded()
        // D13: Follow is on when OEM first shows in this run while sharing (the progress's first load decides it
        // when it lands later); every later showing, a new HUD's too, keeps it as it was left while sharing.
        // Decided first, the 3D Map hears it too: every floor, turns about the player, its level centred.
        syncSharing()
        if followDecided {
            setFollowing(following && isSharing)
        } else {
            followDecided = progress.isLoaded
            setFollowing(isSharing)
        }
        applyFollowLook()
        if accountPending { accountPending = false; accountChanged() }
        positionPending = false
        // The reading, then the region's view, before the maps start: with Follow on the 3D Map opens the
        // player's level directly, never the one shown last first; a 3D Map's region asks for no 2D tile.
        applyPosition(animated: false)
        applyMapView(animated: false)
        syncMaps()
        // Place names that landed while the page was away, then the UI language's.
        applyPlaces()
        refreshPlaces()
        // The card and the panel follow a progress that changed while the page was away (a failed write, a retry).
        if let cardPoint { refreshCard(cardPoint, animated: false) }
        syncPanel(counts: true)
        restoreKept()
    }

    override func didDeactivate() {
        gesture.release(commit: false)
        if let regionID, surface.region?.id == regionID { cameras[regionID] = surface.camera }
        surface.deactivate()
        surface3D.deactivate()
        overview.deactivate()
        endEmptyWait()
        appeared = false
        stopLayerRetry()
        opensFromFlat = false
        cameraUnsettled = false
        progress.flush()
        holdIntro()
    }

    override func willLeave() { didDeactivate() }

    /// The HUD's close, a module leave and a sub-page swap end the map's own
    /// input: a press and a held gesture end where the camera is, a move in
    /// flight lands, and no tile, paint or name work installs into the leaving
    /// page. The page as it stands then is the next HUD's (`remember`).
    override func suspendInput() {
        inputSuspended = true
        hideAreaChip()
        // A panel or a card on its way out goes now.
        finishPanelLeave()
        finishCardLeaves()
        let ended = [gesture.release(commit: false), surface.cancelDrag(), surface3D.cancelDrag(), overview.cancelDrag()]
        if ended.contains(true) { cameraUnsettled = true }
        if surface.isActive { surface.deactivate() }
        surface3D.deactivate()
        overview.deactivate()
        endEmptyWait()
        stopLayerRetry()
        remember()
        super.suspendInput()
    }

    /// Input came back without a deactivation (the page was not leaving).
    private func resumeInput() {
        guard inputSuspended, isActive, !isTransitioning else { return }
        inputSuspended = false
        syncMaps()
        if cameraUnsettled { cameraUnsettled = false; settleCamera() }
        if positionPending { positionPending = false; applyPosition(animated: false) }
    }

    /// `navigate` stops input too; the page it installs (now, or when the
    /// swap lands from the latest state) is not leaving.
    override func navigate(dx: CGFloat, dy: CGFloat = 0) {
        swapsPage = true
        super.navigate(dx: dx, dy: dy)
        // Reduce Motion installs the page at once, without an entrance.
        if !isTransitioning { swapsPage = false }
        inputSuspended = false
        if isActive { syncMaps() }
    }

    /// The map sets its own scales.
    override func renderScaleChanged() {
        surface.setContentsScale(env.renderScale)
        surface3D.setContentsScale(env.renderScale)
        overview.setContentsScale(env.renderScale)
        super.renderScaleChanged()
    }

    /// Recording mode hides the player marker and freezes Follow; the app
    /// (OverlayController) stops the reads (`setRecordingMode`). Nothing else
    /// on the page is private.
    override func recordingModeChanged() {
        // The page's copy of the reading goes as Recording mode starts, as the account's does.
        if context.recordingMode { dropPlayerTrack() }
        guard renderedLanguage != nil else { return }
        if context.recordingMode {
            surface.setPlayer(nil, online: false, animated: false)
            surface3D.setPlayer(nil, animated: false)
            overview.setPlayer(area: nil)
        } else {
            positionChanged()
        }
    }

    // MARK: Intro

    /// The end of the HUD's open keeps the intro's tracks, and its holds on the page, running with the entrance.
    override func keepsEntranceAnimation(_ key: String) -> Bool {
        super.keepsEntranceAnimation(key) || MapIntro.owns(key)
    }

    /// OEM's module entrance (the HUD's open, a switch in, the one after
    /// the boot log) opens with the intro when it is the day's (`opensWithIntro`):
    /// the header and the region tabs enter when a run loaded in time
    /// reaches its marks, the map's controls with the build itself
    /// (`holdPage`). A sub-page swap's entrance, and every other, is the
    /// standard one; a module entrance without the opening is where the
    /// page appears (`appear`).
    override func playEntrance(from offset: CGPoint, delay: CFTimeInterval) {
        let subpage = swapsPage
        swapsPage = false
        openedWithIntro = !subpage && opensWithIntro()
        guard openedWithIntro else {
            if !subpage { appear(after: delay) }
            super.playEntrance(from: offset, delay: delay)
            return
        }
        // The opening stands for the data's load: no quiet wait.
        appeared = true
        endIntro()
        playCover(.opening, mode: .opening, delay: delay)
        opening = (offset, CACurrentMediaTime() + delay + MapOperationDuration.introMarks, nil)
        holdPage()
        super.playEntrance(from: offset, delay: delay + MapOperationDuration.introMarks)
        syncIntro()
    }

    /// The day's opening plays: motion is not reduced, OEM is still loading,
    /// and neither its chosen view nor its failure has shown on a page today
    /// (the day read afresh, so a page left open past midnight sees the new one).
    private func opensWithIntro() -> Bool {
        guard !env.reducesMotion, introOutcome == .loading else { return false }
        return !openingDay.isUsedToday
    }

    /// The page appears in this showing, `delay` from now: while OEM's data
    /// still loads, the loader waits quietly from then (`startEmptyWait`),
    /// so a quick reopen shows nothing in the map's place. Once a showing.
    private func appear(after delay: CFTimeInterval) {
        guard !appeared else { return }
        appeared = true
        if phase == .loading { startEmptyWait(after: delay) }
    }

    /// A cover of `form` on the disc, with OEM's lines.
    private func playCover(_ form: MapIntro.Form, mode: IntroMode, delay: CFTimeInterval = 0) {
        introToken += 1
        let token = introToken
        let showing = MapIntro.playCover(form, on: cover, frame: disc.bounds, texts: .oem, delay: delay, env: env) { [weak self] in
            self?.introEnded(token)
        }
        intro = (showing, mode)
    }

    /// While the opening plays, only the region tabs enter, with the header;
    /// the map's controls wait for the build (`holdPage`). The disc shows at
    /// once under the opening's cover, so no part of an entrance that began
    /// with the opening brings its well in (`openedWithIntro`): not a skip's,
    /// nor an in-place re-render's in phase (an entrance would hide the
    /// cover, or the map in it, with it). While any cover is up, the state
    /// box waits behind it.
    override func playPageEntrance(from offset: CGPoint, delay: CFTimeInterval) {
        var waiting = opening != nil ? introControls : []
        if openedWithIntro, let well { waiting.append(well) }
        if intro != nil, let stateBox { waiting.append(stateBox) }
        guard !waiting.isEmpty else { super.playPageEntrance(from: offset, delay: delay); return }
        HUDMotion.stagger(page.staggered.filter { row in !waiting.contains { $0 === row } }, from: offset, delay: delay, env: env)
    }

    /// The page's layers over the map that the opening keeps back until its
    /// build, in their entrance order: the strips, Filter, the lower right
    /// and the credit, then the line's, the panel's, the card's and the
    /// chip's hosts (a kept panel or card comes back with them).
    private var introControls: [CALayer] {
        [floorHost, areaHost] + [filterButton?.layer].compactMap { $0 } + [lowerHost] + [creditButton?.layer].compactMap { $0 }
            + [emptyHost, panelHost, cardHost, chipHost]
    }

    /// What a cover keeps back on the page, at each page build and as the
    /// opening starts: the opening holds the map's controls until it is
    /// loaded, then they enter as its build reaches its marks; any cover
    /// holds the state box (a final answer that came while it waited)
    /// until it ends. A hold is no motion, so it applies under Reduce Motion too.
    private func holdPage() {
        if let opening {
            if let at = opening.controlsAt {
                enterControls(from: opening.offset, delay: at - CACurrentMediaTime())
            } else {
                introControls.forEach { HUDMotion.hold($0, key: Self.introHoldKey) }
            }
        }
        if intro != nil, let stateBox { HUDMotion.hold(stateBox, key: Self.introHoldKey) }
    }

    /// The map's controls come in one after another from `delay`, as any
    /// page's rows do (at once under Reduce Motion).
    private func enterControls(from offset: CGPoint, delay: CFTimeInterval) {
        let layers = introControls
        layers.forEach { $0.removeAnimation(forKey: Self.introHoldKey) }
        HUDMotion.stagger(layers, from: offset, delay: delay, env: env)
    }

    /// Nothing on the page waits for a cover any more.
    private func releasePage() {
        (introControls + [stateBox].compactMap { $0 }).forEach { $0.removeAnimation(forKey: Self.introHoldKey) }
    }

    /// Where the chosen view's load stands, for the cover.
    private enum IntroOutcome {
        case loading
        /// The view shows: on the 2D Map and Satellite the region's points
        /// drawn over the view's local images, on the 3D Map its area's
        /// scene, with the Overview on the region's Overview.
        case loaded
        /// A load OEM tries again: its data, the region's points, the 3D
        /// Map's or the Overview's files (offline, or could not be loaded).
        case failed
        /// An answer no retry changes (an app update needed, no 3D map for
        /// the area, none on this Mac): the intro carries on as if loaded,
        /// with nothing to build.
        case final
    }

    private var introOutcome: IntroOutcome {
        switch phase {
        case .loading: return .loading
        case .unavailable: return .failed
        case .unsupported, .updateNeeded: return .final
        case .ready: break
        }
        guard progress.isLoaded, let region, surface.region?.id == region.id else { return .loading }
        if wants3D {
            let status = wantsOverview ? overview.status : surface3D.status, shown = wantsOverview ? overview.isShown : surface3D.isShown
            switch status {
            case .ready: return shown ? .loaded : .loading
            case .failed(.offline), .failed(.unavailable): return .failed
            case .failed: return .final
            case .idle, .preparing: return .loading
            }
        }
        if surface.content == nil, let failure = regionFailures[region.id] { return failure == .updateNeeded ? .final : .failed }
        return surface.content?.regionID == region.id && surface.shown != nil && surface.showsLocalImages ? .loaded : .loading
    }

    /// The share of the chosen 3D view's download that is in, while its size is known.
    private var introShare: Double? {
        guard wants3D, case .preparing(let download?) = wantsOverview ? overview.status : surface3D.status else { return nil }
        return download.fraction
    }

    /// The view the page shows now.
    private var shownIntroView: IntroView {
        IntroView(region: regionID, view: region.map(chosenView), overview: wantsOverview,
                  area: wants3D && !wantsOverview ? surface3D.place?.area : nil)
    }

    /// The page's state is a load the loader stands for in the map's place:
    /// OEM's data still loading past the quiet wait, or failed; OEM's 3D
    /// index read for the 3D Map, or the 3D Map's or the Overview's area
    /// downloading or put together, past the quiet wait (a download needs
    /// none, `open3D`), over a shown scene too, or failed where OEM tries
    /// again; the 2D map's region failed. No area asked for yet is no load
    /// (a reading placed before the view opens its area). The final answers
    /// keep their lines (`emptyLineMessage`).
    private var wantsLoader: Bool {
        switch phase {
        case .loading: return emptyWait == nil
        case .unavailable: return true
        case .unsupported, .updateNeeded: return false
        case .ready: break
        }
        guard let region else { return false }
        if wants3D {
            if wantsOverview, overview.isShown { return false }
            switch wantsOverview ? overview.status : surface3D.status {
            // The Overview draws with no index: only the 3D Map waits for it.
            case .idle: return emptyWait == nil && !wantsOverview && readsIndex
            case .preparing: return emptyWait == nil
            case .failed(.offline), .failed(.unavailable): return true
            case .ready, .failed: return false
            }
        }
        guard surface.content == nil, let failure = regionFailures[region.id] else { return false }
        return failure != .updateNeeded
    }

    /// OEM's 3D index was asked for and is not known yet (while the 3D Map
    /// is idle, it is being read; a failed read shows in the status).
    private var readsIndex: Bool { indexAsked && surface3D.index == nil }

    /// What builds for the view that shows (`OEMIntro`).
    private var introTargets: OEMIntro.Targets {
        if overview.isShown {
            let parts = overview.introTargets
            return OEMIntro.Targets(wiped: [parts.picture].compactMap { $0 }, outlines: [parts.names])
        }
        if surface3D.isShown {
            let parts = surface3D.introTargets
            return OEMIntro.Targets(wiped: [parts.picture].compactMap { $0 }, marks: [parts.pulse].compactMap { $0 })
        }
        let parts = surface.introTargets
        return OEMIntro.Targets(wiped: [parts.build], outlines: parts.outlines, marks: parts.marks)
    }

    /// The cover follows the chosen view's load, the view read again each
    /// time (one chosen anew while loading is the one waited for): a
    /// download's share moves its count; a failure shows UPLINK FAILED; loaded,
    /// or a final answer, it carries on to its end with the view building
    /// under the scan line (nothing builds for a final answer), and the
    /// opening's controls enter at the build's marks (`followLoad`). Once a
    /// build has started, any other view ends the intro, and the new state
    /// decides what shows (`syncLoader`). The first time today that the
    /// chosen view or its failure shows on a page, with or without a cover,
    /// the day is used: the mark is read each time, so a page left open
    /// past midnight uses the new day too (`use` writes only a new day).
    private func syncIntro() {
        guard renderedLanguage != nil, isActive, !inputSuspended, !isTransitioning else { return }
        if introOutcome != .loading { openingDay.use() }
        guard !introHeld else { return }
        if let built = introBuild, built.view != shownIntroView { endAnimation() }
        syncLoader()
        followLoad()
    }

    /// The cover that waits follows its view's load (as `syncIntro` says).
    private func followLoad() {
        guard let intro, intro.showing.isShown, introBuild == nil else { return }
        let showing = intro.showing, outcome = introOutcome
        switch outcome {
        case .loading:
            if let share = introShare { showing.share(share) }
        case .failed:
            showing.failed()
        case .loaded, .final:
            showing.loaded()
            guard let start = showing.buildStart else { return }
            introBuild = (OEMIntro.play(outcome == .loaded ? introTargets : OEMIntro.Targets(), scan: scan, over: disc.bounds, start: start, env: env),
                          shownIntroView)
            if let opening {
                let at = start + MapOperationDuration.introMarks
                self.opening = (opening.offset, opening.headerAt, at)
                enterControls(from: opening.offset, delay: at - CACurrentMediaTime())
            }
        }
    }

    /// The loader in the map's place follows the page's state, wherever the
    /// disc's state may change (`refreshEmptyLine`, `syncIntro`): it waits
    /// for one view, and a change of that view, its region or its area
    /// ends it (the disc cross-fading as between views; what the view did
    /// not know yet, it learns). With no cover up, a load the loader stands
    /// for shows it (`wantsLoader`) and follows that load at once: still
    /// loading or failed, as a loaded view wants none. A load that ends
    /// later is `syncIntro`'s, once the view has its frames.
    private func syncLoader() {
        guard renderedLanguage != nil, isActive, !inputSuspended, !isTransitioning, !introHeld else { return }
        if let intro, intro.mode == .inPlace, intro.showing.isShown, !intro.showing.isLoaded, let waited = loaderView {
            let shown = shownIntroView
            if waited.learns(shown) {
                loaderView = shown
            } else if waited != shown {
                endIntro()
                if showsMotion { crossFadeDisc() }
            }
        }
        guard !coverUp, wantsLoader else { return }
        showCoverInPlace()
        followLoad()
    }

    /// The cover played to its end and went: the page shows as it is, its line too.
    private func introEnded(_ token: Int) {
        guard token == introToken else { return }
        intro = nil; introBuild = nil; opening = nil; loaderView = nil
        releasePage()
        if phase == .ready { refreshEmptyLine() }
    }

    /// The opening is up: input only ends it (a press on a control already in also acts).
    private var introTakesInput: Bool { intro?.mode == .opening }

    /// A cover stands over the map: the map under it takes no hover, press or pointer.
    private var coverUp: Bool { intro?.showing.isShown == true }

    /// Any press, key, wheel or pinch ends the opening, as with Map &
    /// Operation's: the build stops where it stands and the view shows as
    /// it is; the header, the region tabs and the map's controls that still
    /// wait come in now (at once under Reduce Motion), and those already
    /// coming in carry on. The disc stays as it stands (`playPageEntrance`).
    /// While OEM still loads or has failed, the cover carries on in the
    /// map's place (`showCoverInPlace`): there is no map to show yet.
    private func skipIntro() {
        guard let intro, intro.mode == .opening, let opening else { return }
        let now = CACurrentMediaTime()
        let headerWaits = now < opening.headerAt, controlsWait = opening.controlsAt.map { now < $0 } ?? true
        self.opening = nil
        endBuild()
        if intro.showing.isLoaded { endCover() } else { showCoverInPlace() }
        if controlsWait { enterControls(from: .zero, delay: 0) }
        if headerWaits { if env.reducesMotion { endEntrance() } else { super.playEntrance(from: .zero, delay: 0) } }
        // A cover still standing in the map's place (a still one new) follows the load.
        guard self.intro == nil else { syncIntro(); return }
        releasePage()
        if phase == .ready { refreshEmptyLine() }
    }

    /// The intro ends where it stands: the opening as a skip ends it, a cover in the map's place at once.
    private func endAnimation() {
        if introTakesInput { skipIntro(); return }
        endIntro()
        if phase == .ready { refreshEmptyLine() }
    }

    /// The cover in the map's place, under the page's controls, and the
    /// one way to show it: a skipped opening's cover carries on there;
    /// otherwise one comes in over `switchFade` (`MapIntro.Form.inPlace`),
    /// standing still under Reduce Motion (`.still`). It waits for the view
    /// that shows now (`loaderView`). Its outcomes and build follow
    /// `syncIntro`, as the opening's do, which the caller runs after it.
    private func showCoverInPlace() {
        let still = env.reducesMotion
        if let intro, intro.showing.isShown, intro.mode == .opening, !still {
            self.intro = (intro.showing, .inPlace)
            loaderView = shownIntroView
            return
        }
        if let intro, intro.showing.isShown, intro.mode == .inPlace, (intro.showing.form == .still) == still { return }
        endBuild()
        endCover()
        playCover(still ? .still : .inPlace, mode: .inPlace)
        loaderView = shownIntroView
        holdPage()
    }

    /// The build's tracks go: the view shows as it is.
    private func endBuild() {
        introBuild?.build.end()
        introBuild = nil
    }

    /// The cover goes now; its own end no longer reaches the page.
    private func endCover() {
        introToken += 1
        intro = nil
        loaderView = nil
        MapIntro.remove(from: [cover, scan])
        MapIntro.hide(cover)
        HUDMotion.perform { scan.isHidden = true }
    }

    /// The intro ends at once, whatever its mode: no cover, no build, nothing held on the page.
    private func endIntro() {
        endBuild()
        endCover()
        opening = nil
        releasePage()
    }

    /// The page leaves while a cover plays (a module switch): the disc holds
    /// that frame, paused, so nothing half-built shows through the leave.
    /// The next showing (`prepareForPresentation`) or the release of the
    /// page's images ends it.
    private func holdIntro() {
        guard coverUp, !introHeld else { return }
        introHeld = true
        HUDMotion.perform { disc.timeOffset = disc.convertTime(CACurrentMediaTime(), from: nil); disc.speed = 0 }
    }

    /// The frame held since the page left ends: the disc plays again, without the intro.
    private func endHeldIntro() {
        guard introHeld else { return }
        introHeld = false
        HUDMotion.perform { disc.speed = 1; disc.timeOffset = 0 }
        endIntro()
    }

    /// Any press ends the opening. As with Map & Operation's intro, a press
    /// on the map, or on a control the opening still holds back, does
    /// nothing else; a control already in and the shell around the disc act
    /// as usual. So does any press during the build in the map's place.
    @discardableResult
    override func pointerDown(at point: CGPoint, event: NSEvent? = nil) -> Bool {
        guard isActive, !isTransitioning, introTakesInput || buildsInPlace else { return super.pointerDown(at: point, event: event) }
        let pressed = self.control(atBox: point)
        guard let opening else {
            endAnimation()
            if pressed == nil, onMap(point) { return true }
            return super.pointerDown(at: point, event: event)
        }
        let held = pressed.map { holdsBack($0, headerAt: opening.headerAt, controlsAt: opening.controlsAt) } ?? false
        skipIntro()
        if pressed != nil ? held : WorldMapCanvas.onMap(point) { return true }
        return super.pointerDown(at: point, event: event)
    }

    /// The view builds under the cover in the map's place (loaded, or a
    /// final answer playing out): a press, key, wheel or pinch on the map ends it.
    private var buildsInPlace: Bool { intro?.mode == .inPlace && introBuild != nil }

    /// The opening still holds `control` back: the header's and the region
    /// tabs' until they enter, the map's until the build's marks.
    private func holdsBack(_ control: HUDControl, headerAt: CFTimeInterval, controlsAt: CFTimeInterval?) -> Bool {
        let now = CACurrentMediaTime()
        guard now >= headerAt else { return true }
        let inHeader = header.controls.contains { $0 === control } || regionTabs?.controls.contains { $0 === control } == true
        return !inHeader && (controlsAt.map { now < $0 } ?? true)
    }

    /// A right press only ends the opening, or the build in the map's place (OEM's map has no menu).
    override func handleRightPointerDown(at point: CGPoint) -> Bool {
        guard introTakesInput || buildsInPlace else { return false }
        endAnimation()
        return WorldMapCanvas.onMap(point)
    }

    // MARK: Release

    /// Once per showing until a release lands: a failed load is tried again
    /// the next time the module shows; a manifest this build cannot read and
    /// an older macOS are final for this HUD.
    private func requestRelease() {
        guard !loading, phase == .loading || phase == .unavailable else { return }
        loading = true
        // Collected ticks, filters and agreed roles load with the first showing.
        progress.load()
        loader.loadRelease(locale: OEMLocale.requested()) { [weak self] result in self?.releaseLanded(result) }
    }

    private func releaseLanded(_ result: Result<OEMRelease, OEMLoadError>) {
        loading = false
        switch result {
        case .success(let landed):
            release = landed
            regionID = regionID.flatMap { landed.manifest.region($0)?.id } ?? landed.manifest.defaultRegion.id
            phase = .ready
        case .failure(.updateNeeded): phase = .updateNeeded
        case .failure: phase = .unavailable
        }
        refresh()
        guard !inputSuspended, !isTransitioning, isActive else { return }
        showRegionIfNeeded()
        applyPosition(animated: false)
        applyMapView(animated: false)
        syncMaps()
    }

    /// Builds the page in place from the latest state, unless it may be leaving.
    private func refresh() {
        guard renderedLanguage != nil, !inputSuspended, !isTransitioning, renderedState != currentState else { return }
        rerender()
    }

    /// Place names in the UI language's locale, when it changed since the release landed.
    private func refreshPlaces() {
        guard let release, release.places?.locale != release.manifest.locale(for: OEMLocale.requested()) else { return }
        loader.loadPlaces(locale: OEMLocale.requested(), release: release) { [weak self] result in
            guard let self, case .success(let places) = result, let shown = self.release,
                  shown.manifest.releaseId == release.manifest.releaseId,
                  places.locale == shown.manifest.locale(for: OEMLocale.requested()) else { return }
            // Kept always; drawn only on a page that is not leaving (the next showing draws it).
            self.release = shown.with(places: places)
            guard !self.inputSuspended, !self.isTransitioning, self.isActive else { return }
            self.applyPlaces()
            self.reloadPanel(offset: self.panel?.offset ?? 0)
            if let card = self.cardPoint { self.refreshCard(card, animated: false) }
        }
    }

    /// The map's names follow the release's place names.
    private func applyPlaces() {
        guard let places = release?.places, surface.placesLocale != places.locale else { return }
        surface.setPlaces(places)
        // The 3D Map's names follow while it holds the region (`sync3DRegion` gives a later one its names).
        if let region, surface3D.regionID == region.id, let manifest = release?.manifest {
            surface3D.setPlaces(places)
            surface3D.setRegion(region, locale: manifest.locale(for: OEMLocale.requested()))
        }
        if let region { refreshOverviewAreas(region) }
    }

    // MARK: Regions

    private var region: OEMRegion? {
        guard let regionID, var region = release?.manifest.region(regionID) else { return nil }
        if let pair = loader.satellitePairs[regionID] { region.lighting = pair }
        return region
    }

    /// The surface shows the chosen region and its points once they are here,
    /// and never before the saved filters have loaded (a failed load counts:
    /// it loads the defaults), so hidden types never flash on the map.
    private func showRegionIfNeeded() {
        guard phase == .ready, progress.isLoaded, let release, let region else { return }
        if surface.region?.id != region.id {
            // A region opening in the 3D Map asks for no 2D tile before its scene (`applyMapView` decides).
            if chosenView(region) == .threeD, surface.isActive { surface.deactivate() }
            // A page a new HUD built opens on the floor the last page left the region on; the camera then keeps to that
            // floor's pan area (the main floor's under another floor, where the satellite view never shows).
            let floor = keptFloor.flatMap { $0.region == region.id ? $0.id : nil }
            surface.show(region: region, types: release.types, places: release.places, camera: cameras[region.id], floor: floor,
                         satellite: satelliteChosen(region), night: progress.state.display.lighting.usesNight)
            if floor != nil { syncFloorStrip() }
            keptFloor = nil
            applyFilter()
        } else if surface.region?.lighting?.day != region.lighting?.day {
            let gainedLighting = surface.region?.lighting == nil
            surface.updateSatellite(region)
            if gainedLighting {
                refreshMapViewSwitch()
                if isFilterPanelOpen { reloadPanel(offset: panel?.offset ?? 0) }
            }
        }
        if surface.content == nil {
            if let content = contents[region.id] { setContent(content) } else { loadRegion(region, release: release) }
        }
    }

    private func loadRegion(_ region: OEMRegion, release: OEMRelease) {
        guard regionLoading != region.id else { return }
        regionRequest += 1
        let token = regionRequest
        regionLoading = region.id
        loader.loadRegion(region, release: release) { [weak self] result in
            guard let self, self.regionRequest == token else { return }
            self.regionLoading = nil
            switch result {
            case .success(let content):
                self.contents[region.id] = content
                self.regionFailures[region.id] = nil
            case .failure(.cancelled): return
            case .failure(let error): self.regionFailures[region.id] = error
            }
            // The leaving page keeps what it shows; the next showing installs it.
            guard !self.inputSuspended, !self.isTransitioning, self.regionID == region.id else { return }
            if let content = self.contents[region.id] { self.setContent(content) }
            self.collectedCounts = [:]
            self.refreshEmptyLine()
            // The open panel lists the region's cards from the top, or where the last page left it (`restoreKept`).
            if self.isFilterPanelOpen, self.keptPanelOffset == nil { self.reloadPanel(offset: 0) }
            self.restoreKept()
            self.syncIntro()
        }
    }

    /// The region's points and names landed: both maps show them (the 3D
    /// Map's markers once the 2D map's icon batch for them has landed, and
    /// only once the region is saved on it).
    private func setContent(_ content: OEMRegionContent) {
        surface.setContent(content)
        guard let release, surface3D.regionID == content.regionID else { return }
        surface3D.setIcons(surface.iconImages, ready: surface.iconsLanded)
        surface3D.setContent(content, types: release.types)
    }

    /// The 3D Map takes the shown region (its zoom, names, points and icons)
    /// once the region is saved on it: a region shown on the 2D map costs it nothing.
    private func sync3DRegion(_ region: OEMRegion) {
        guard let release else { return }
        let joins = surface3D.regionID != region.id
        // The names follow a language changed while it held another region (each setter returns at once when nothing changed).
        surface3D.setRegion(region, locale: release.manifest.locale(for: OEMLocale.requested()))
        surface3D.setPlaces(release.places)
        guard joins else { return }
        surface3D.setIcons(surface.iconImages, ready: surface.iconsLanded)
        surface3D.setContent(surface.content?.regionID == region.id ? surface.content : nil, types: release.types)
    }

    /// A region tab: the tab bar already shows the choice, and the region's
    /// content follows in place. Choosing a region is a manual move (Follow off).
    private func selectRegion(at index: Int) {
        guard !isTransitioning, !inputSuspended, let regions = release?.manifest.regions, regions.indices.contains(index) else { return }
        manualMove()
        flatForPlayer = false
        switchRegion(to: regions[index].id)
    }

    private func switchRegion(to id: String) {
        guard id != regionID else { return }
        // The disc cross-fades to the next region as it does between map views.
        if showsMotion { crossFadeDisc() }
        if let regionID, surface.region?.id == regionID { cameras[regionID] = surface.camera }
        regionID = id
        closeCard()
        // The last page's panel scroll was the old region's.
        keptPanelOffset = nil
        collectedCounts = [:]
        markedArea = nil
        opensFromFlat = false
        // The 2D map opens the next region on its main floor (`OEMSurface.show`): no floor is chosen there
        flatFloorChosen = false
        showRegionIfNeeded()
        // The region's chrome is built once, at the end: the view's own strip, line and switch syncs wait for it.
        buildsRegionChrome = true
        applyMapView(animated: false)
        syncMaps()
        buildsRegionChrome = false
        buildRegionChrome()
        // The open panel lists the new region's cards from the top, the open cards kept.
        if isFilterPanelOpen { reloadPanel(offset: 0) }
    }

    // MARK: Page

    private var counterText: String {
        guard phase == .ready, let regions = release?.manifest.regions else { return TelemetryFormat.missing }
        return HUDFormat.pad2(regions.count)
    }

    override func buildPage(_ page: HUDDesignPage) {
        isBuildingPage = true
        defer { isBuildingPage = false }
        renderedState = currentState
        stateBox = nil
        // Palette changes rebuild the page, retaining its map and camera.
        if !isTransitioning { surface.setSatellite(surface.satellite, night: progress.state.display.lighting.usesNight) }
        // The map stays dark in either Theme (D17): the header's text keeps the dark Theme's colours.
        header.staysOnDark = true
        mapViewSwitches = [:]
        mapViewSwitch = phase == .ready ? makeMapViewSwitch() : nil
        // OEM's own name is the crumb and the title in every language (D10).
        header.configure(crumbs: ["OPEN ENDFIELD MAP"], code: "MOD-17", title: HUDModuleTitle("OEM", "OEM"),
                         counter: counterText, showsBack: false, actions: mapViewSwitch.map { [$0] } ?? [])
        let well = HUDLayer.plain("oem.well")
        HUDMotion.perform {
            well.frame = CGRect(origin: .zero, size: HUDMetric.box)
            well.addSublayer(disc)
            page.layer.addSublayer(well)
        }
        self.well = well
        page.stagger(well)
        regionTabs = nil; filterButton = nil; creditButton = nil
        // A new HUD's page opens the panel the last one left open (its scroll comes back with the region's points).
        isFilterPanelOpen = (isFilterPanelOpen || keptPanelOffset != nil) && phase == .ready
        guard phase == .ready, let manifest = release?.manifest else {
            hosts.forEach { host in HUDMotion.perform { host.removeFromSuperlayer() } }
            buildState(page)
            holdPage()
            return
        }
        // Region names are OEM's data, in the place-name locale for the UI language.
        let locale = manifest.locale(for: OEMLocale.requested())
        let regions = manifest.regions
        // OEM's region logos beside the names; every tab takes the compact titles when one name does not fit.
        let titles = regions.map { ($0.name(locale: locale), OEMGlyphs.regionLogo($0.id)) }, logo = OEMRules.Layout.regionLogoSize
        let tabs = HUDTabs(id: "oem.region", titles: titles, selectedIndex: regions.firstIndex { $0.id == regionID } ?? 0, width: HUDMetric.box.width,
                           compact: HUDTabs.needsCompact(titles, width: HUDMetric.box.width, keycaps: true, iconSize: logo),
                           staysOnDark: true, iconSize: logo, env: env)
        tabs.onSelect = { [weak self] index, _ in self?.selectRegion(at: index) }
        HUDMotion.perform { tabs.layer.frame.origin = CGPoint(x: 0, y: HUDMetric.headerHeight); page.layer.addSublayer(tabs.layer) }
        page.tabs = tabs; page.stagger(tabs.layer)
        regionTabs = tabs
        surface.setAccent(HUDColor.yellow)
        surface3D.setAccent(HUDColor.yellow)
        // The header and the tabs stand over the map's top, whose images and
        // points are bright: Terra's denser veil keeps them legible. The
        // names and the player stand over it (D47).
        let metric = MapOperationMetric.self
        if let scrim = WorldMapCanvas.headerScrim(bottom: HUDMetric.headerHeight + tabs.layer.bounds.height - WorldMapCanvas.mapFrame.minY,
                                                  feather: metric.headerVeilFeather * metric.demoScale, alpha: metric.headerVeilAlpha,
                                                  shoulder: (metric.headerVeilShoulderRise * metric.demoScale, metric.headerVeilShoulderAlpha)) {
            surface.setHeaderScrim(scrim.image, frame: scrim.frame)
            surface3D.setHeaderScrim(scrim.image, frame: scrim.frame)
        }
        let filter = HUDButton(id: "oem.filter", title: L10n.text("FILTERS", "筛选"), icon: .filter, kind: isFilterPanelOpen ? .primary : .secondary,
                               size: .small, staysOnDark: true, env: env)
        filter.onActivate = { [weak self] in self?.toggleFilterPanel() }
        filter.place(at: OEMRules.Layout.filterButton)
        filterButton = filter
        let credit = makeCredit(manifest)
        creditButton = credit
        HUDMotion.perform {
            [floorHost, areaHost, lowerHost].forEach(page.layer.addSublayer)
            page.layer.addSublayer(filter.layer)
            page.layer.addSublayer(credit.layer)
            [emptyHost, panelHost, cardHost, chipHost].forEach(page.layer.addSublayer)
        }
        [floorHost, areaHost, filter.layer, lowerHost, credit.layer].forEach(page.stagger)
        if let mapViewSwitch { page.add(mapViewSwitch.segments) }
        page.add(tabs.controls)
        buildRegionChrome(on: page)
        // A Theme or language rebuild keeps the panel's scroll position.
        if isFilterPanelOpen { buildPanel(offset: panel?.offset ?? 0) }
        if let cardPoint { buildCard(cardPoint) }
        syncControls(page)
        holdPage()
    }

    /// The final answer shown in place of the page while OEM cannot show
    /// at all; while its data loads or failed to, the loader stands in the
    /// map's place instead (`syncLoader`).
    private func buildState(_ page: HUDDesignPage) {
        let detail: String
        switch phase {
        case .loading, .ready, .unavailable: return
        case .unsupported: detail = L10n.text("OEM requires macOS 11 or later", "OEM 需要 macOS 11 或更新版本")
        case .updateNeeded: detail = L10n.text("Map data needs an app update", "地图数据需要新版应用")
        }
        let state = HUDEmptyState.make(title: L10n.text("Unavailable", "不可用").uppercased(), subtitle: detail, env: env)
        HUDMotion.perform {
            state.frame.origin = CGPoint(x: 0, y: HUDMetric.headerHeight + (HUDMetric.bodyHeight - state.bounds.height) / 2)
            page.layer.addSublayer(state)
        }
        page.stagger(state)
        stateBox = state
    }

    /// The header's map-view switch with OEM's icons (its 3D view, layers
    /// and globe): 3D Map where OEM's 3D index lists one of the region's
    /// areas, 2D Map, and Satellite where the region has satellite images
    /// (none with one view only). Each press is saved for the region.
    /// Satellite shows on the main floor only, so pressing it on another
    /// floor goes to the main floor (OEM's way); Satellite pressed again shows
    /// 2D Map (OEM's way too); 2D Map pressed again turns a saved Satellite
    /// off; 3D Map pressed again turns the view back to its start.
    private func makeMapViewSwitch() -> HUDSegmentedControl? {
        guard let region else { mapViewOptions = []; return nil }
        let views = mapViews(region)
        mapViewOptions = views
        guard views.count > 1 else { return nil }
        let selected = views.firstIndex(of: chosenView(region)) ?? 0
        if let built = mapViewSwitches[views] {
            built.select(selected, notify: false)
            return built
        }
        let control = HUDSegmentedControl(id: "oem.mapView", label: L10n.text("Map view", "地图视图"), options: views.map(Self.title),
                                          icons: views.map(Self.icon), selectedIndex: selected,
                                          width: OEMRules.Layout.mapViewSegment * CGFloat(views.count), fitsLabels: true, staysOnDark: true, env: env)
        control.onChange = { [weak self] index in self?.mapViewPressed(index) }
        control.onReselect = { [weak self] index in self?.mapViewReselected(index) }
        mapViewSwitches[views] = control
        return control
    }

    /// The views the switch lists for a region, in its order.
    private func mapViews(_ region: OEMRegion) -> [OEMMapView] {
        (surface3D.offers3D(region) ? [.threeD, .twoD] : [.twoD]) + (region.hasSatellite ? [.satellite] : [])
    }

    private static func title(_ view: OEMMapView) -> String {
        switch view {
        case .threeD: return L10n.text("3D Map", "3D 地图")
        case .twoD: return L10n.text("2D Map", "2D 地图")
        case .satellite: return L10n.text("Satellite", "卫星")
        }
    }

    private static func icon(_ view: OEMMapView) -> HUDIcon {
        switch view {
        case .threeD: return .oemLayerPreview
        case .twoD: return .oemLayer
        case .satellite: return .oemSatellite
        }
    }

    /// The credit, "Powered by" and OEM's English name in every language
    /// (the manifest's English brand, else `OEMRules.Channel.brandName`;
    /// HYPERGRYPH's game imagery is credited in CREDITS.md): a button like
    /// Filter and Follow, placed on their row with them (`placeCredit`),
    /// that opens OEM's site.
    private func makeCredit(_ manifest: OEMManifest) -> HUDButton {
        let brand = OEMText.display(manifest.controls?[OEMRules.Channel.fallbackLocale]?.brandName ?? OEMRules.Channel.brandName)
        let button = HUDButton(id: "oem.credit", title: L10n.text("Powered by \(brand)", "Powered by \(brand)"),
                               icon: .ext, kind: .secondary, size: .small, staysOnDark: true, env: env)
        button.onActivate = { [weak self] in self?.openSite() }
        button.place(at: .zero)
        return button
    }

    /// The credit on the Filter button's row, centred on the page; where
    /// the lower right's control on the row (Follow, or the account line)
    /// leaves too little room for that, centred in the room between Filter
    /// and it, `rowGap` clear of each.
    private func placeCredit() {
        guard let credit = creditButton, let filter = filterButton else { return }
        let width = credit.layer.bounds.width, gap = HUDMetric.rowGap
        let left = filter.layer.frame.maxX + gap
        let lower = [followButton?.layer.frame, accountLine?.layer.frame].compactMap { $0 }.filter { $0.maxY > OEMRules.Layout.followTop }
        let right = (lower.map(\.minX).min() ?? OEMRules.Layout.lowerRight) - gap
        let centred = ((HUDMetric.box.width - width) / 2).rounded()
        let x = centred >= left && centred + width <= right ? centred : (left + (right - left - width) / 2).rounded()
        credit.place(at: CGPoint(x: x, y: OEMRules.Layout.filterButton.y))
    }

    /// The room on Filter's row between Filter and a control whose left edge is `right`, `rowGap` clear of each.
    private func creditRoom(right: CGFloat) -> CGFloat {
        guard let filter = filterButton else { return .infinity }
        return right - HUDMetric.rowGap - (filter.layer.frame.maxX + HUDMetric.rowGap)
    }

    /// The credit pressed: OEM's site in the browser (`OEMRules.Site`, by the HUD's language).
    private func openSite() {
        guard !isTransitioning, let url = URL(string: OEMRules.Site.addresses().home) else { return }
        openURL(url)
    }

    /// The region's own chrome, in place: the floor and area strips, the
    /// map-view switch, the lower right (Follow or the account line, the
    /// update notice) and the disc's line. No page is built (a region change
    /// stays within the level-change budget).
    private func buildRegionChrome(on target: HUDDesignPage? = nil) {
        guard phase == .ready else { return }
        let page = target ?? self.page
        buildFloorStrip()
        buildAreaStrip()
        // A region change: the view switch may already list the region's views (`applyMapView` syncs it).
        if target == nil { refreshMapViewSwitch() }
        buildLowerRight()
        refreshEmptyLine()
        if target == nil { syncControls(page) }
    }

    /// The vertical floor strip (top to bottom as OEM lists the floors); it
    /// scrolls when the region has more floors than fit (Wuling's 11). While
    /// the 3D Map shows it lists the shown level's floors instead, M meaning
    /// every floor there (OEM's), where in 2D it is the main floor. The
    /// Overview has none (it shows whole areas, not their floors).
    private func buildFloorStrip() {
        // Another region's or level's floors cross-fade in place of the last (`switchFade`).
        if showsMotion { HUDMotion.crossFade(floorHost, duration: OEMRules.Scene.switchFade, env: env) }
        HUDMotion.perform { floorHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        floorStrip = nil; floorArea = nil; floorIDs = []
        stripLevel = surface3D.isShown ? surface3D.scene?.level : nil
        stripOverview = overview.isShown
        guard let region, !overview.isShown else { return }
        let ids: [String], selected: String
        if surface3D.isShown {
            ids = surface3D.tiers.map(OEMFloorID.from(tier:))
            selected = OEMFloorID.from(tier: surface3D.tier ?? 0)
        } else {
            ids = region.floors.map(\.id)
            selected = surface.floorID
        }
        guard ids.count > 1 else { return }
        let frame = OEMRules.Layout.floorStrip
        let strip = HUDSegmentedControl(id: "oem.floor", label: L10n.text("Floor", "楼层"), options: ids,
                                        selectedIndex: ids.firstIndex(of: selected) ?? 0, width: frame.width,
                                        staysOnDark: true, vertical: true, env: env)
        strip.onChange = { [weak self, weak strip] index in
            guard let self, ids.indices.contains(index) else { return }
            if self.surface3D.isShown {
                let tier = OEMFloorID.tier(of: ids[index])
                self.pickTier(tier == 0 ? nil : tier)
                strip?.select(ids.firstIndex(of: OEMFloorID.from(tier: self.surface3D.tier ?? 0)) ?? index, notify: false)
                return
            }
            self.setFloor(ids[index])
            strip?.select(ids.firstIndex(of: self.surface.floorID) ?? index, notify: false)
        }
        let height = min(frame.height, strip.layer.bounds.height)
        let area = HUDScrollArea(frame: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: height))
        HUDMotion.perform {
            strip.layer.frame.origin = .zero
            area.content.addSublayer(strip.layer)
            floorHost.addSublayer(area.layer)
        }
        area.setContentHeight(strip.layer.bounds.height)
        if strip.segments.indices.contains(strip.selectedIndex) { area.reveal(strip.segments[strip.selectedIndex].layer.frame) }
        env.applyScale(to: area.layer)
        floorStrip = strip; floorArea = area; floorIDs = ids
    }

    /// The floor strip selects the shown map's floor in place (nothing is built).
    private func syncFloorStrip() {
        guard let floorStrip else { return }
        let selected = surface3D.isShown ? OEMFloorID.from(tier: surface3D.tier ?? 0) : surface.floorID
        guard let index = floorIDs.firstIndex(of: selected), index != floorStrip.selectedIndex else { return }
        floorStrip.select(index, notify: false)
        if floorStrip.segments.indices.contains(index) { floorArea?.reveal(floorStrip.segments[index].layer.frame) }
    }

    /// The area strip on the left, the floor strip's mirror: OEM's short
    /// names (VoiceOver reads the full ones); it scrolls past `floorRows`
    /// (Wuling's 12). Regions with one area have none (OEM's rule). Hidden
    /// while the filter panel covers it.
    private func buildAreaStrip() {
        hideAreaChip()
        MapOperationPanel.stepAside(areaHost, isFilterPanelOpen, shift: OEMRules.Panel.areaStripAside, animated: false, env: env)
        // Another region's areas cross-fade in place of the last, as the floor strip does.
        if showsMotion { HUDMotion.crossFade(areaHost, duration: OEMRules.Scene.switchFade, env: env) }
        HUDMotion.perform { areaHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        areaStrip = nil; areaScroll = nil; jumpAreas = []
        guard let region, let manifest = release?.manifest else { return }
        let areas = region.jumpAreas
        guard !areas.isEmpty else { return }
        let locale = manifest.locale(for: OEMLocale.requested()), frame = OEMRules.Layout.areaStrip
        let shorts = areas.map { $0.shortLabel(locale: locale) }
        let strip = HUDSegmentedControl(id: "oem.area", label: L10n.text("Areas", "区域"), options: shorts,
                                        labels: zip(areas, shorts).map { $0.name(locale: locale) ?? $1 },
                                        selectedIndex: areas.firstIndex { $0.id == markedArea } ?? -1, width: frame.width,
                                        staysOnDark: true, vertical: true, env: env)
        strip.onChange = { [weak self] index in self?.jump(to: index) }
        strip.onReselect = { [weak self] index in self?.jump(to: index) }
        let height = min(frame.height, strip.layer.bounds.height)
        let area = HUDScrollArea(frame: CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: height))
        HUDMotion.perform {
            strip.layer.frame.origin = .zero
            area.content.addSublayer(strip.layer)
            areaHost.addSublayer(area.layer)
        }
        area.setContentHeight(strip.layer.bounds.height)
        if strip.segments.indices.contains(strip.selectedIndex) { area.reveal(strip.segments[strip.selectedIndex].layer.frame) }
        env.applyScale(to: area.layer)
        areaStrip = strip; areaScroll = area; jumpAreas = areas
    }

    /// The area strip shows (the region has areas and the panel is closed).
    private var showsAreaStrip: Bool { areaScroll != nil && !isFilterPanelOpen }

    /// Jumps to an area like OEM's website: the card and the ring close,
    /// Follow turns off, the map glides to the area at OEM's zoom and its
    /// outline flashes; the area stays marked until the region changes.
    /// Floor and satellite stay as they are. While the 3D Map is chosen the
    /// area's scene opens instead (its last view or OEM's; from the Overview,
    /// whose switch then turns off), no outline flashes, and the 2D map waits
    /// at the area for the way back.
    private func jump(to index: Int) {
        guard !isTransitioning, !inputSuspended, phase == .ready, let region, jumpAreas.indices.contains(index),
              let centre = region.centre(of: jumpAreas[index]) else { return }
        let area = jumpAreas[index]
        closeCard()
        surface.closeSpread()
        surface3D.closeSpread()
        gesture.release(commit: false)
        manualMove()
        markedArea = area.id
        if wantsOverview, surface3D.index != nil {
            surface.setCamera(OEMCamera(center: centre, zoom: OEMRules.Subarea.zoom), animated: false)
            leaveOverview(opening: area.id)
        } else if wants3D, surface3D.index != nil {
            surface.setCamera(OEMCamera(center: centre, zoom: OEMRules.Subarea.zoom), animated: false)
            let level = surface3D.levels(in: region).first { $0.area.id == area.id }?.level
            open3D(level.map { OEMLayerPlace(level: $0, area: area.id, exact: true) }, region: region)
            refresh3D(animated: false)
            syncMaps()
        } else {
            surface.setCamera(OEMCamera(center: centre, zoom: OEMRules.Subarea.zoom), animated: true)
            surface.flashOutline(surface.areaRings(area))
        }
        if let areaStrip {
            areaStrip.select(index, notify: false)
            areaScroll?.reveal(areaStrip.segments[index].layer.frame)
        }
    }

    /// The area strip marks the area the 3D Map shows (its default open,
    /// Follow, a portal), as a jump does: `[` and `]` go on from it.
    private func markShownArea() {
        guard surface3D.isShown, let region, let area = surface3D.scene?.area, area != markedArea,
              region.subregions.contains(where: { $0.id == area }) else { return }
        markedArea = area
        guard let areaStrip, let index = jumpAreas.firstIndex(where: { $0.id == area }) else { return }
        areaStrip.select(index, notify: false)
        areaScroll?.reveal(areaStrip.segments[index].layer.frame)
    }

    /// The area under the pointer on the strip: its full name in a dark chip beside it.
    private func updateAreaChip(at point: CGPoint?) {
        guard let point, showsAreaStrip, let areaStrip, let areaScroll, areaScroll.layer.frame.contains(point) else { hideAreaChip(); return }
        let local = CGPoint(x: point.x - areaScroll.layer.frame.minX, y: point.y - areaScroll.layer.frame.minY + areaScroll.offset)
        guard let index = areaStrip.segments.firstIndex(where: { $0.layer.frame.contains(local) }) else { hideAreaChip(); return }
        let chip = areaChip ?? HUDChip("", variant: .dark, env: env)
        chip.setTitle(areaStrip.segments[index].label)
        let segment = areaStrip.segments[index].layer.frame
        let size = chip.layer.bounds.size
        let appears = areaChip == nil || chip.layer.opacity == 0
        HUDMotion.perform {
            if areaChip == nil { chip.layer.opacity = 0 }
            chip.layer.frame.origin = CGPoint(x: areaScroll.layer.frame.maxX + HUDMetric.rowGap,
                                              y: areaScroll.layer.frame.minY + segment.midY - areaScroll.offset - size.height / 2)
            if chip.layer.superlayer !== chipHost { chipHost.addSublayer(chip.layer) }
        }
        if areaChip == nil { env.applyScale(to: chip.layer); areaChip = chip }
        // It fades in as the HUD's slider bubble does; moving along the strip it follows at once.
        if appears { fadeAreaChip(in: true) }
    }

    private func hideAreaChip() {
        guard let areaChip, areaChip.layer.opacity > 0 else { return }
        fadeAreaChip(in: false)
    }

    /// The chip fades in or out over the bubble's fade (at once while the page may be leaving).
    private func fadeAreaChip(in shows: Bool) {
        guard let areaChip else { return }
        HUDMotion.animate(areaChip.layer, "opacity", to: Float(shows ? 1 : 0), duration: showsMotion ? HUDDuration.bubbleFade : 0, timing: HUDEasing.ease,
                          env: env)
    }

    /// The lower right: Follow (or the account line when SKPORT / Skland has
    /// no Endfield role, one row up where it leaves the credit too little
    /// room on the row); over it, while OEM's data needs an app update
    /// (Q19), a note saying so.
    private func buildLowerRight() {
        HUDMotion.perform { lowerHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        lowerControls = []; followButton = nil; accountLine = nil; updateNotice = nil
        let layout = OEMRules.Layout.self
        if account.record.linked, account.oemRole != nil {
            let button = HUDButton(id: "oem.follow", title: L10n.text("FOLLOW", "跟随"), icon: .pin, kind: following ? .primary : .secondary,
                                   size: .small, staysOnDark: true, env: env)
            button.onActivate = { [weak self] in self?.followPressed() }
            placeFollowButton(button)
            HUDMotion.perform { lowerHost.addSublayer(button.layer) }
            followButton = button
            lowerControls = [button]
        } else {
            // Linked without an Endfield role, the account has nothing OEM can show.
            let text = account.record.linked ? L10n.text("No Endfield role on this account", "此账号没有终末地角色")
                : L10n.text("Link an account", "关联账号")
            let line = HUDChip(text, variant: .dark, env: env)
            let size = line.layer.bounds.size
            // On Filter's row beside the credit where both fit; one row up where they do not (a long line).
            let onRow = creditRoom(right: layout.lowerRight - size.width) >= (creditButton?.layer.bounds.width ?? 0)
            HUDMotion.perform {
                line.layer.frame.origin = CGPoint(x: layout.lowerRight - size.width,
                                                  y: onRow ? layout.followTop + (HUDButton.Size.small.height - size.height) / 2 : layout.noticeTop)
                lowerHost.addSublayer(line.layer)
            }
            accountLine = line
        }
        buildUpdateNotice()
        env.applyScale(to: lowerHost)
        placeCredit()
    }

    /// "Map data needs an app update" while the map shows the last release
    /// this build reads: a dark chip, right-aligned one row over Follow or
    /// the account line; the open filter panel covers it.
    private func buildUpdateNotice() {
        guard release?.updateNeeded == true else { return }
        let layout = OEMRules.Layout.self, row = layout.followTop - layout.noticeTop
        let raised = accountLine.map { $0.layer.frame.maxY <= layout.followTop } ?? false
        let notice = HUDChip(L10n.text("Map data needs an app update", "地图数据需要新版应用"), variant: .dark, env: env)
        let size = notice.layer.bounds.size
        HUDMotion.perform {
            notice.layer.frame.origin = CGPoint(x: layout.lowerRight - size.width, y: raised ? layout.noticeTop - row : layout.noticeTop)
            lowerHost.addSublayer(notice.layer)
        }
        MapOperationPanel.stepAside(notice.layer, isFilterPanelOpen, shift: OEMRules.Panel.noticeAside, animated: false, env: env)
        updateNotice = notice
    }

    /// Follow sized to its title, right-aligned in the lower right
    /// (`restyle` keeps a button's centre and never narrows it).
    private func placeFollowButton(_ button: HUDButton) {
        let layout = OEMRules.Layout.self
        button.place(at: .zero)
        HUDMotion.perform { button.layer.frame.origin = CGPoint(x: layout.lowerRight - button.layer.bounds.width, y: layout.followTop) }
    }

    /// The 3D Map's status changed: the disc shows it, its loader or its line, unless
    /// the page may be leaving (the next showing builds it).
    private func layerStatusChanged() {
        guard !holdsLayerStatus else { return }
        if case .failed(let failure) = surface3D.status, failure == .offline || failure == .unavailable { scheduleLayerRetry() }
        if wantsOverview, case .failed(let failure) = overview.status, failure == .offline || failure == .unavailable { scheduleLayerRetry() }
        guard renderedLanguage != nil, !inputSuspended, !isTransitioning, isActive else { return }
        // A load that starts with nothing to download yet (an area or a pack that may be kept, a scene built again)
        // waits quietly before the loader shows; bytes to download end the wait (`refresh3D`).
        if wants3D, case .preparing(nil) = (wantsOverview ? overview.status : surface3D.status) { startEmptyWait() }
        refresh3D(animated: true)
        syncMaps()
        markShownArea()
        // A card opened before the level showed (a new HUD's page reopening it) moves to the side away from its point.
        if surface3D.isShown { cameraSettled3D() }
        // The panel's 3D card lists the shown level's links.
        if isFilterPanelOpen, case .ready = surface3D.status { reloadPanel(offset: panel?.offset ?? 0) }
    }

    /// The disc's state in the map's place: first the loader, for a load
    /// (`syncLoader`, which the open filter panel never hides: it stands in
    /// the map's place, under the panel); then the line at the disc's centre
    /// for a final answer. The 3D Map's come first: while it is chosen and
    /// cannot draw its area because none is there or this Mac cannot draw
    /// it; once it shows, "No 3D map for this place" while the player stands
    /// where OEM has none and Follow is off. The Overview's stands in for
    /// the 3D Map's while its switch is on. Then the 2D map's region whose
    /// data needs an app update; the open filter panel shows that in its
    /// grid instead. The disc's empty wait shows none.
    private func refreshEmptyLine() {
        syncLoader()
        guard !isFilterPanelOpen, let message = emptyLineMessage else { clearEmptyLine(); return }
        if message != emptyMessage { buildEmptyLine(message) }
    }

    /// The line cross-fades as it comes, changes and goes, as the disc does between views.
    private func clearEmptyLine() {
        if emptyMessage != nil, showsMotion { HUDMotion.crossFade(emptyHost, duration: OEMRules.Scene.switchFade, env: env) }
        HUDMotion.perform { emptyHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        emptyMessage = nil
    }

    /// The final answer the line says now, nil for none (none while a cover
    /// stands over the map, nor for a load, which the loader stands for).
    private var emptyLineMessage: String? {
        guard !coverUp else { return nil }
        if wantsOverview {
            return overview.isShown || emptyWait != nil ? nil : overview.status.line
        }
        if wants3D, !surface3D.isShown {
            return emptyWait == nil ? surface3D.status.line : nil
        }
        if wants3D, surface3D.isShown {
            return playerOff3D && !following ? L10n.text("No 3D map for this place", "此处没有 3D 地图") : nil
        }
        guard surface.content == nil, let regionID, regionFailures[regionID] == .updateNeeded else { return nil }
        return L10n.text("Map data needs an app update", "地图数据需要新版应用")
    }

    /// The line's plate at the disc's centre (dark in either Theme), so it reads over a bright map.
    private func buildEmptyLine(_ message: String) {
        clearEmptyLine()
        if showsMotion { HUDMotion.crossFade(emptyHost, duration: OEMRules.Scene.switchFade, env: env) }
        emptyMessage = message
        let layout = OEMRules.Layout.self, style = HUDType.labelCJK.colored(HUDTheme.dark.textOnDark)
        let plate = HUDLayer.plain("oem.empty.plate"), text = HUDTextLayer(message, style: style, alignment: .center)
        let height = style.size * 2, centre = HUDCentreBackdrop.centre
        HUDMotion.perform {
            plate.frame = CGRect(x: centre.x - layout.emptyLineWidth / 2, y: centre.y - height / 2, width: layout.emptyLineWidth, height: height)
            plate.backgroundColor = HUDColor.counterBackground
            text.lineFrame = CGRect(x: 0, y: (height - style.size) / 2, width: layout.emptyLineWidth, height: style.size)
            plate.addSublayer(text)
            emptyHost.addSublayer(plate)
        }
        env.applyScale(to: plate)
    }

    /// The page's controls in their stacking order (later on top): the
    /// tabs, the floor strip, Filter, the credit, the lower right, the panel,
    /// the card; and the areas that take their own presses.
    private func syncControls(_ page: HUDDesignPage) {
        var mapControls: [HUDControl] = []
        if let floorStrip { mapControls += floorStrip.segments }
        if let areaStrip, showsAreaStrip { mapControls += areaStrip.segments }
        if let filterButton { mapControls.append(filterButton) }
        if let creditButton { mapControls.append(creditButton) }
        mapControls += lowerControls + panelControls + cardControls
        for control in page.controls where control.id.hasPrefix("oem.") && !(regionTabs?.controls.contains { $0 === control } ?? false)
            && !(mapViewSwitch?.segments.contains { $0 === control } ?? false) {
            page.remove(control)
        }
        page.add(mapControls)
        refreshRouter()
    }

    /// Every layer drawn over the map, in box px (the owner's layer rule:
    /// it takes presses, hover, the wheel and pinches before any marker
    /// under it): the header with the region tabs, each shown layer the page
    /// stacks over the map's well (Filter, the credit), and each shown
    /// layer of the hosts (the strips, the area chip, the lower right,
    /// the empty line, the panel, the card). Read from the layers at every
    /// use, so an overlay added later is covered without being listed, and a
    /// frame changed in place (a restyled button) is never stale.
    private var chromeRects: [CGRect] {
        guard phase == .ready else { return [] }
        var rects = [CGRect(x: 0, y: 0, width: HUDMetric.box.width, height: HUDMetric.headerHeight + (regionTabs?.layer.bounds.height ?? 0))]
        let pageLayer = page.layer, hosts = self.hosts
        for layer in pageLayer.sublayers ?? [] where layer !== well && layer.isVisible(in: pageLayer) {
            guard hosts.contains(where: { $0 === layer }) else { rects.append(layer.frame); continue }
            // All hosts keep their child frames in box px.
            rects += (layer.sublayers ?? []).filter { $0.isVisible(in: pageLayer) }.map(\.frame)
        }
        return rects
    }

    // MARK: Floors and the map view

    /// Another floor chosen on the 2D map (its strip, a point's floor): its
    /// images over the dimmed main floor; points on other floors turn grey;
    /// 3D Map shows it next (`chosenFlatTier`). The satellite view shows on
    /// the main floor only: the switch shows 2D Map elsewhere, the saved choice kept
    private func setFloor(_ id: String, keepsRing: Bool = false) {
        guard !isTransitioning, phase == .ready else { return }
        surface.setFloor(id, keepsRing: keepsRing)
        flatFloorChosen = true
        syncMapViewSwitch()
    }

    /// A floor picked while the 3D Map shows: its tier, fitted (M: every
    /// floor, back to the view before); the 2D map keeps the same floor
    /// where it has it, else its main one. Picking a floor ends Follow, as
    /// on OEM's site (owner decision 9).
    private func pickTier(_ tier: Int?) {
        guard !isTransitioning, phase == .ready, let region else { return }
        if following { manualMove() }
        surface3D.pickTier(tier)
        surface.setFloor(flatFloor(tier, in: region))
    }

    /// The 2D map's floor for a 3D floor tier (nil: every floor): the same
    /// floor where the region has it, else its main one
    private func flatFloor(_ tier: Int?, in region: OEMRegion) -> String {
        tier.map(OEMFloorID.from(tier:)).flatMap { region.floor($0)?.id } ?? region.mainFloor.id
    }

    /// The 2D map's floor as a 3D floor tier (0 is M) when it was chosen
    /// there since the 3D Map last handed over to it; nil when none was, so
    /// 3D Map comes back with its own floor
    private var chosenFlatTier: Int? { flatFloorChosen ? OEMFloorID.tier(of: surface.floorID) : nil }

    /// The region's saved view (this session's while the progress takes no edits).
    private func savedView(_ region: OEMRegion) -> OEMMapView { sessionViews[region.id] ?? progress.state.mapView(in: region.id) }

    /// Satellite is the region's saved view and the region has it (the 2D
    /// map's choice; it shows on the main floor only).
    private func satelliteChosen(_ region: OEMRegion) -> Bool { savedView(region) == .satellite && region.hasSatellite }

    /// The view the region shows: its saved one, but the 2D Map where OEM's
    /// 3D index lists none of its areas or Follow stands where OEM has no 3D
    /// data, and where Satellite has no images or another floor shows.
    private func chosenView(_ region: OEMRegion) -> OEMMapView {
        switch savedView(region) {
        case .threeD: return surface3D.offers3D(region) && !flatForPlayer ? .threeD : .twoD
        case .satellite: return region.hasSatellite && surface.floorID == region.mainFloor.id ? .satellite : .twoD
        case .twoD: return .twoD
        }
    }

    /// The 3D Map is the chosen view of the shown region.
    private var wants3D: Bool { phase == .ready && region.map { chosenView($0) == .threeD } == true }

    /// The region's Overview switch (this session's while the progress takes no edits).
    private func savedOverview(_ region: OEMRegion) -> Bool { sessionOverviews[region.id] ?? progress.state.showsOverview(in: region.id) }

    /// The 3D Map shows its Overview: chosen, its switch on, and the region has one (Weekraid has none).
    private var wantsOverview: Bool { wants3D && region.map { OEMOverview3D.offers($0.id) && savedOverview($0) } == true }

    /// A segment pressed: the view shows at once, then is saved for the
    /// region (the save tells the page, which only re-syncs the switch). Not
    /// before the progress loaded, nor while the page changes; while the
    /// progress takes no edits it holds for this session only.
    private func mapViewPressed(_ index: Int) {
        guard !isTransitioning, !inputSuspended, phase == .ready, progress.isLoaded, let region, mapViewOptions.indices.contains(index) else {
            syncMapViewSwitch(); return
        }
        let view = mapViewOptions[index]
        gesture.release(commit: true)
        // 3D Map pressed while Follow stands where OEM has no 3D data: the press wins, Follow ends.
        if view == .threeD, flatForPlayer { flatForPlayer = false; manualMove() }
        // Satellite on another floor goes to the main floor first (OEM).
        if view == .satellite, surface.floorID != region.mainFloor.id { surface.setFloor(region.mainFloor.id) }
        sessionViews[region.id] = view
        // The 3D Map reads the position only where it is saved: it hears the reading first (with Follow on its level opens).
        if view == .threeD { applyPosition(animated: false) }
        // The view and its strip, line and switch (`refresh3D` builds the strip when the shown level changes).
        applyMapView(animated: true, fromFlat: view == .threeD)
        syncMaps()
        syncFloorStrip()
        if progressEditable, progress.edit({ $0.setMapView(view, in: region.id) }) { sessionViews[region.id] = nil }
        // The panel's 3D card comes or goes with the 3D Map, and its borders switch with it.
        if isFilterPanelOpen { reloadPanel(offset: panel?.offset ?? 0); syncPanel() }
    }

    /// The selected segment pressed again: 3D Map turns the view back to its
    /// start (every floor, OEM's default view); 2D Map, while a saved
    /// Satellite waits on another floor, turns that choice off; Satellite
    /// does what a press on 2D Map does (shown, saved), as on OEM's site.
    private func mapViewReselected(_ index: Int) {
        guard !isTransitioning, !inputSuspended, phase == .ready, let region, mapViewOptions.indices.contains(index) else { return }
        switch mapViewOptions[index] {
        case .threeD:
            if overview.isShown { overview.resetView(); return }
            guard surface3D.isShown else { return }
            if following { manualMove() }
            surface3D.resetView()
            surface.setFloor(region.mainFloor.id)
            syncFloorStrip()
        case .twoD:
            guard savedView(region) == .satellite else { return }
            sessionViews[region.id] = .twoD
            applyMapView(animated: false)
            if progressEditable, progress.edit({ $0.setMapView(.twoD, in: region.id) }) { sessionViews[region.id] = nil }
        case .satellite:
            if let twoD = mapViewOptions.firstIndex(of: .twoD) { mapViewPressed(twoD) }
        }
    }

    /// The header's switch for the shown region, built again in place (its options follow the region and OEM's 3D index).
    private func rebuildMapViewSwitch() {
        let next = makeMapViewSwitch()
        // A switch kept for a later swap comes back with no hover or press.
        mapViewSwitch.map { old in old.segments.forEach { $0.clearInteractionState(); page.remove($0) } }
        mapViewSwitch = next
        header.configure(crumbs: ["OPEN ENDFIELD MAP"], code: "MOD-17", title: HUDModuleTitle("OEM", "OEM"),
                         counter: counterText, showsBack: false, actions: next.map { [$0] } ?? [])
        if let next { page.add(next.segments) }
    }

    /// The switch shows the region's view (rebuilt when its options changed).
    private func syncMapViewSwitch() {
        guard renderedLanguage != nil, !inputSuspended, !isTransitioning, region != nil, !buildsRegionChrome else { return }
        if refreshMapViewSwitch() { syncControls(page) }
    }

    /// The switch lists the region's views and shows its view; it is built
    /// again only when the views changed. Says whether it was rebuilt.
    @discardableResult
    private func refreshMapViewSwitch() -> Bool {
        guard let region else { return false }
        let views = mapViews(region)
        guard views == mapViewOptions else { rebuildMapViewSwitch(); return true }
        mapViewSwitch?.select(views.firstIndex(of: chosenView(region)) ?? 0, notify: false)
        return false
    }

    /// The disc shows the region's view (`chosenView`): the 2D map's
    /// satellite choice follows the saved one, and for the 3D Map its level
    /// opens (the player's while following; from the 2D map, the area under
    /// its centre; else the region's last), from the 2D map on a floor
    /// chosen there since the 3D Map handed over. The 3D Map then shows once
    /// its scene is there (`refresh3D`)
    private func applyMapView(animated: Bool, fromFlat: Bool = false) {
        guard phase == .ready, progress.isLoaded, let region, surface.region?.id == region.id else { return }
        if savedView(region) == .threeD { sync3DRegion(region) }
        let satellite = surface.showsSatellite
        surface.setSatellite(satelliteChosen(region), night: progress.state.display.lighting.usesNight)
        // 2D Map and Satellite cross-fade as the 3D Map and the 2D map do (`refresh3D`).
        if animated, showsMotion, surface.showsSatellite != satellite { crossFadeDisc() }
        if chosenView(region) == .threeD {
            // The 3D Map's programs compile once a run, from its first use.
            surface3D.prepare()
            if wantsOverview {
                // The Overview needs no index to draw; its names and presses wait for it.
                if surface3D.index == nil { requestLayerIndex() }
                openOverview(region)
            } else if surface3D.index == nil {
                if fromFlat { opensFromFlat = true }
                requestLayerIndex()
            } else if fromFlat || !holds3D(region) {
                // From the 2D map a floor chosen there shows in 3D, M as every floor (checked when the level lands)
                let tier = fromFlat ? chosenFlatTier : nil
                open3D(place3D(in: region, fromFlat: fromFlat), region: region, tier: tier)
            } else {
                // A first download a leave cut short goes on.
                surface3D.resumeLoad()
            }
        } else {
            endEmptyWait()
            surface3D.deactivate()
        }
        refresh3D(animated: animated)
        syncMapViewSwitch()
    }

    // MARK: Overview

    /// Opens `region`'s Overview (its pack kept, else downloaded on this first
    /// use, under the loader); while it may be kept the page waits quietly.
    private func openOverview(_ region: OEMRegion) {
        refreshOverviewAreas(region)
        overview.open(region.id, areaStrip: !region.jumpAreas.isEmpty)
        if case .preparing = overview.status { startEmptyWait() }
    }

    /// The Overview's areas (OEM's 3D index's levels) and their names in
    /// the manifest's locale (the region's for an area with none of its own).
    private func refreshOverviewAreas(_ region: OEMRegion) {
        guard let manifest = release?.manifest, OEMOverview3D.offers(region.id) else { return }
        let locale = manifest.locale(for: OEMLocale.requested())
        let levels = Dictionary(surface3D.levels(in: region).map { ($0.level, $0.area.id) }) { first, _ in first }
        let names = Dictionary(region.subregions.map { ($0.id, $0.name(locale: locale) ?? region.name(locale: locale)) }) { first, _ in first }
        overview.setAreas(levels, names: names)
    }

    /// The Overview switch pressed (the panel's 3D card): the view shows at
    /// once, then is saved for the region (this session's while the progress
    /// takes no edits). Turned off, the 3D Map shows the region's last area.
    private func setOverview(_ on: Bool) {
        guard !isTransitioning, !inputSuspended, phase == .ready, progress.isLoaded, let region, OEMOverview3D.offers(region.id), wants3D else { return }
        gesture.release(commit: true)
        sessionOverviews[region.id] = on
        showOverviewChange(region)
        if progressEditable, progress.edit({ $0.setOverview(on, in: region.id) }) { sessionOverviews[region.id] = nil }
    }

    /// The Overview leaves for the 3D Map (a level pressed, an area jump,
    /// Follow): its switch turns off for the region, `area` opens if given.
    private func leaveOverview(opening area: String?) {
        guard let region, wantsOverview else { return }
        sessionOverviews[region.id] = false
        if let area, surface3D.index != nil {
            let level = surface3D.levels(in: region).first { $0.area.id == area }?.level
            open3D(level.map { OEMLayerPlace(level: $0, area: area, exact: true) }, region: region)
        }
        showOverviewChange(region)
        if progressEditable, progress.edit({ $0.setOverview(false, in: region.id) }) { sessionOverviews[region.id] = nil }
    }

    /// The disc, the strips and the panel follow the Overview switch
    /// (`refresh3D` builds the strip when the Overview comes or goes).
    private func showOverviewChange(_ region: OEMRegion) {
        surface3D.closeSpread()
        surface3D.hover(at: nil); overview.hover(at: nil)
        applyMapView(animated: true)
        syncMaps()
        if isFilterPanelOpen { reloadPanel(offset: panel?.offset ?? 0); syncPanel() }
    }

    /// A press on the Overview: the level under it opens in the 3D Map (OEM's
    /// `select`); Follow turns off, as an area jump does.
    private func clickOverview(at press: CGPoint) {
        guard !isTransitioning, phase == .ready, let area = overview.area(at: press) else { return }
        manualMove()
        markedArea = area
        if let areaStrip, let index = jumpAreas.firstIndex(where: { $0.id == area }) {
            areaStrip.select(index, notify: false)
            areaScroll?.reveal(areaStrip.segments[index].layer.frame)
        }
        leaveOverview(opening: area)
    }

    /// The 3D Map's area asked for is one of `region`'s.
    private func holds3D(_ region: OEMRegion) -> Bool {
        guard let area = surface3D.place?.area ?? (surface3D.status == .failed(.notInIndex) ? markedArea : nil) else { return false }
        return region.subregions.contains { $0.id == area }
    }

    /// OEM's 3D index, read once: the switch and the 3D Map follow when it
    /// lands. When none can be had the loader reads UPLINK FAILED (offline,
    /// could not be loaded), and it is asked for again after
    /// `OEMRules.Layer.retryAfter` (`retryLayer`) or at the next showing.
    private func requestLayerIndex() {
        guard !indexAsked else { return }
        indexAsked = true
        startEmptyWait()
        surface3D.loadIndex { [weak self] result in
            guard let self else { return }
            if case .failure(let reason) = result {
                self.surface3D.indexFailed(reason)
                self.scheduleLayerRetry()
                guard !self.inputSuspended, !self.isTransitioning, self.isActive else { return }
                self.endEmptyWait()
                self.refresh3D(animated: false)
                self.syncMaps()
                return
            }
            guard !self.inputSuspended, !self.isTransitioning, self.isActive else { return }
            self.endEmptyWait()
            // The reading first: with Follow on the player's level opens, never another first.
            self.applyPosition(animated: false)
            let fromFlat = self.opensFromFlat
            self.opensFromFlat = false
            self.applyMapView(animated: false, fromFlat: fromFlat)
            self.syncMaps()
            self.buildFloorStrip()
            self.refreshEmptyLine()
            self.syncControls(self.page)
        }
    }

    /// A failed index or area is asked for again after `retryAfter` while the
    /// 3D Map is chosen and the page shows (never in a loop: the loader
    /// paces and caps its attempts); a page leave stops the wait.
    private func scheduleLayerRetry() {
        guard layerRetry == nil else { return }
        layerRetry = surface3D.schedule(OEMRules.Layer.retryAfter) { [weak self] in
            guard let self, self.layerRetry != nil else { return }
            self.layerRetry?.invalidate()
            self.layerRetry = nil
            self.retryLayer()
        }
    }

    /// The page leaves: no retry waits, and an index that could not be had is asked for at the next showing.
    private func stopLayerRetry() {
        layerRetry?.invalidate()
        layerRetry = nil
        if surface3D.index == nil { indexAsked = false }
    }

    private func retryLayer() {
        guard wants3D, !inputSuspended, !isTransitioning, isActive, let region else { return }
        if wantsOverview {
            guard case .failed(let failure) = overview.status, failure == .offline || failure == .unavailable else { return }
            openOverview(region)
            refresh3D(animated: false)
            syncMaps()
            return
        }
        guard case .failed(let failure) = surface3D.status, failure != .notInIndex, failure != .unsupported else { return }
        if surface3D.index == nil {
            indexAsked = false
            requestLayerIndex()
        } else {
            // The level that failed, with the floor it was asked with
            surface3D.retry()
            waitForLevel()
            refresh3D(animated: false)
            syncMaps()
        }
    }

    /// The level the 3D Map opens in `region`: the player's while Follow is
    /// on, else (from the 2D map) the area under its centre, else the
    /// region's last, else the area under its first view, else its first
    /// area with a level (OEM's `tw`); nil when the index lists none.
    private func place3D(in region: OEMRegion, fromFlat: Bool) -> OEMLayerPlace? {
        let levels = surface3D.levels(in: region)
        func place(_ area: OEMSubregion?) -> OEMLayerPlace? {
            area.flatMap { area in levels.first { $0.area.id == area.id }.map { OEMLayerPlace(level: $0.level, area: area.id, exact: true) } }
        }
        if following, let player = playerPlace, region.subregions.contains(where: { $0.id == player.area }) { return player }
        if fromFlat, let found = place(area(at: surface.camera.center, in: region)) { return found }
        if let kept = surface3D.rememberedPlace(in: region.id) { return kept }
        if let found = place(area(at: OEMProjection.initial(region).center, in: region)) { return found }
        return levels.first.map { OEMLayerPlace(level: $0.level, area: $0.area.id, exact: true) }
    }

    /// The area whose outline (else bounds) holds a plane point.
    private func area(at point: CGPoint, in region: OEMRegion) -> OEMSubregion? {
        let outlines = contents[region.id]?.outlines ?? [:]
        return region.subregions.first { area in
            guard let rings = outlines[area.id], !rings.isEmpty else { return region.planeBounds(of: area)?.contains(point) ?? false }
            let path = CGMutablePath()
            for ring in rings where ring.count >= 3 { path.addLines(between: ring); path.closeSubpath() }
            return path.contains(point, using: .evenOdd)
        }
    }

    /// Opens a 3D level (nil: an area the index has none for, or none at
    /// all); another region's scene leaves the disc first. While the area
    /// may be kept on disk the page waits quietly (`startEmptyWait`).
    private func open3D(_ place: OEMLayerPlace?, region: OEMRegion, arrival: SIMD3<Double>? = nil, tier: Int? = nil) {
        // Another region's scene leaves and the next opens as one change, so a
        // kept scene's swap never wakes the 2D map (its names and tiles) in between.
        let leaving = surface3D.scene.map { scene in !region.subregions.contains { $0.id == scene.area } } ?? false
        if leaving {
            holdsLayerStatus = true
            surface3D.leaveScene()
        }
        defer {
            if leaving {
                holdsLayerStatus = false
                layerStatusChanged()
            }
        }
        guard let place else {
            surface3D.openMissing(area: markedArea ?? region.subregions.first?.id ?? "", region: region.id)
            return
        }
        surface3D.open(place, region: region.id, arrival: arrival, tier: tier)
        waitForLevel()
    }

    /// The level asked for prepares: the page waits quietly while it may be
    /// kept on disk, and shows the loader at once when it must download
    private func waitForLevel() {
        guard case .preparing = surface3D.status, let place = surface3D.place else { return }
        startEmptyWait()
        surface3D.isKept(place) { [weak self] kept in
            // A download is needed: the loader shows at once.
            guard let self, !kept, self.surface3D.place == place else { return }
            self.endEmptyWait()
            self.refresh3D(animated: false)
            self.syncMaps()
        }
    }

    /// The quiet wait while a kept area builds, or OEM's data loads as the
    /// page appears `delay` from now (at most `preparingDelay` after that):
    /// no loader on the empty disc; a download ends it at once.
    private func startEmptyWait(after delay: TimeInterval = 0) {
        guard emptyWait == nil else { return }
        emptyWait = surface3D.schedule(delay + OEMRules.Scene.preparingDelay) { [weak self] in
            guard let self, self.emptyWait != nil else { return }
            self.endEmptyWait()
            guard !self.inputSuspended, !self.isTransitioning, self.isActive else { return }
            self.refresh3D(animated: false)
            self.syncMaps()
        }
    }

    private func endEmptyWait() {
        emptyWait?.invalidate()
        emptyWait = nil
    }

    /// The 3D Map shows while it is chosen and its area's scene is there (a
    /// region's scene stays while the next area loads), and while the disc
    /// waits empty for a kept area; otherwise the dark disc shows its loader
    /// or its line while it is chosen, and the 2D map while it is not. With its
    /// Overview switch on, the Overview shows in its place once the region's is there.
    private func refresh3D(animated: Bool) {
        guard phase == .ready, let region else { return }
        var show = false, showOverview = false
        // A quiet wait keeps the disc empty while a 3D view already showed or the 2D map is not working.
        let quiet = emptyWait != nil && (surface3D.isShown || overview.isShown || !surface.isActive)
        if wantsOverview {
            switch overview.status {
            case .ready: showOverview = true; endEmptyWait()
            case .preparing(let download):
                if download != nil { endEmptyWait() }
                showOverview = download == nil && quiet
            case .idle: showOverview = quiet
            case .failed: endEmptyWait()
            }
        } else if wants3D {
            switch surface3D.status {
            case .ready: show = true; endEmptyWait()
            case .preparing(let download):
                // A download needs no quiet wait: the loader shows at once.
                if download != nil { endEmptyWait() }
                let waits = emptyWait != nil && (surface3D.isShown || !surface.isActive)
                show = waits || (holds3D(region) && surface3D.isShown && surface3D.scene.map { scene in region.subregions.contains { $0.id == scene.area } } == true)
            case .idle:
                show = emptyWait != nil && (surface3D.isShown || !surface.isActive)
            case .failed: show = false; endEmptyWait()
            }
        }
        // The 2D map shows only as the chosen view (2D Map, Satellite): never
        // under the 3D Map or its Overview, nor in their place while they prepare.
        let hidesFlat = wants3D
        if show != surface3D.isShown || showOverview != overview.isShown || hidesFlat != surface.layer.isHidden {
            if animated { crossFadeDisc() }
            // The ring, the hover and a gesture end with the switch.
            surface.closeSpread(); surface3D.closeSpread()
            surface.hover(at: nil); surface3D.hover(at: nil); overview.hover(at: nil)
            if !show, surface3D.isShown { syncFlatCamera() }
            surface3D.setShown(show)
            overview.setShown(showOverview)
            surface.setHidden(hidesFlat)
        }
        guard !buildsRegionChrome else { return }
        refreshEmptyLine()
        if stripLevel != (surface3D.isShown ? surface3D.scene?.level : nil) || stripOverview != overview.isShown { buildFloorStrip(); syncControls(page) }
    }

    /// The disc cross-fades to what it shows next over `switchFade`, except
    /// under a cover, which hides the swap already (a fade would draw a still
    /// copy of its loader over the moving one).
    private func crossFadeDisc() {
        guard !coverUp else { return }
        HUDMotion.crossFade(disc, duration: OEMRules.Scene.switchFade, env: env)
    }

    /// Each map works while it shows and the page is live: the hidden 2D
    /// map loads only its icons while the 3D Map is chosen (the 3D markers
    /// draw with them). A 3D view that no longer shows lets go of its frames
    /// (drawables, targets, shadow map, atlas) once the switch's fade has
    /// passed: one 3D view holds GPU memory at a time.
    private func syncMaps() {
        // The intro reads the views as they stand now (a 3D view's Metal layer is made as it activates).
        defer { releaseHiddenFrames(); syncIntro() }
        let live = isActive && !inputSuspended && !isTransitioning
        // The Overview keeps loading while it waits under the loader; it stops when its switch or the 3D Map is left.
        if !wantsOverview { overview.deactivate() }
        if overview.isShown {
            if surface.isActive { surface.deactivate() }
            surface3D.deactivate()
            if live { overview.activate() }
        } else if surface3D.isShown || wants3D {
            if surface.isActive { surface.deactivate() }
            surface.loadIconsOnly()
            if live, surface3D.isShown { surface3D.activate() }
        } else if live {
            surface.activate()
        }
    }

    /// The 2D map is the chosen view: only then does it take the map's
    /// input (with the 3D Map chosen, the disc waits for it under its loader).
    private var showsFlat: Bool { !wants3D }

    private func releaseHiddenFrames() {
        guard isActive, !surface3D.isActive && surface3D.holdsFrames || !overview.isActive && overview.holdsFrames, framesRelease == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.framesRelease = nil
            if !self.surface3D.isActive { self.surface3D.releaseFrames() }
            if !self.overview.isActive { self.overview.releaseFrames() }
        }
        framesRelease = work
        DispatchQueue.main.asyncAfter(deadline: .now() + OEMRules.Scene.switchFade, execute: work)
    }

    /// The 2D map takes the 3D Map's place as the 3D Map goes: the ground
    /// the 3D view shows at its middle (`centreFloor`: the player while
    /// Follow is on; where its middle meets no floor and passes under none,
    /// the floor drawn nearest it; where no floor draws on the disc, its
    /// target, the only point the view has) at the same width (within the
    /// pan area of the images it shows), on the picked floor, else on the
    /// floor of that ground (the player's with Follow; M where there is
    /// none), where the region has it. Shown in the 3D Map's place, it then
    /// zooms out to OEM's picture where its middle shows too little of it
    /// (`OEMSurface.zoomOutToPicture`). Follow showing the 2D Map by itself
    /// (`flatForPlayer`) keeps the player where 2D's Follow put it, on the
    /// main floor, and takes no zoom out: the 3D arrow still stands for the
    /// last reading, and no floor is known where OEM has no 3D data. Satellite
    /// keeps the main floor, the only one it shows on (OEM's site goes to the
    /// main floor with Satellite). A floor chosen on the 2D map before is let
    /// go: 3D Map shows the 2D floor only once one is chosen since (`chosenFlatTier`)
    private func syncFlatCamera() {
        flatFloorChosen = false
        guard let region, let scene = surface3D.scene, let camera = surface3D.camera, region.subregions.contains(where: { $0.id == scene.area }),
              let transform = OEMLayerResolver.transform(of: scene.level, in: region), let zoom = surface3D.zoom(of: camera, scene) else { return }
        // Follow showing the 2D Map by itself takes nothing from the 3D middle: every floor shows while following, so its floor is the main one
        let centre = flatForPlayer ? nil : surface3D.centreFloor
        let point: CGPoint
        if flatForPlayer {
            point = surface.camera.center
        } else {
            let game = scene.placement.game(centre?.point ?? camera.target)
            point = region.plane(transform.map(gameX: game.x, gameZ: game.z))
        }
        guard point.x.isFinite, point.y.isFinite else { return }
        surface.setCamera(OEMCamera(center: point, zoom: zoom), animated: false)
        if !surface.showsSatellite { surface.setFloor(flatFloor(surface3D.tier ?? centre?.tier, in: region)) }
        if !flatForPlayer, showsFlat { surface.zoomOutToPicture() }
    }

    // MARK: Filter panel

    private func toggleFilterPanel() {
        guard !isTransitioning, phase == .ready else { return }
        if isFilterPanelOpen { closePanel() } else { openPanel() }
    }

    /// The panel and the card share the disc's left side: each one closes
    /// the other (a card the last page left open no longer comes back). An
    /// open ring closes too (the panel would cover it).
    /// It slides in from the left as Map & Operation's panel does from the
    /// right, its cards and footer rows following one after another; one
    /// still sliding out turns round from where it shows instead.
    private func openPanel() {
        closeCard()
        surface.closeSpread()
        isFilterPanelOpen = true
        restyleFilterButton()
        if let back = leavingPanel, showsMotion {
            leavingPanel = nil
            // Laid out before it is the panel again, so its controls are routed once, by panelChanged
            back.reload(panelModel, offset: back.offset)
            panel = back
            panelControls = back.controls
            MapOperationPanel.slideIn(back.layer, side: OEMRules.Panel.side, env: env)
        } else {
            buildPanel(offset: 0)
            if let panel, showsMotion {
                MapOperationPanel.slideIn(panel.layer, side: OEMRules.Panel.side, env: env)
                MapOperationPanel.staggerRows(panel.enteringRows, side: OEMRules.Panel.side, env: env)
            }
        }
        panelChanged(animated: showsMotion)
    }

    /// The panel slides back out to the left as it fades; its controls leave at once.
    func closePanel() {
        guard isFilterPanelOpen else { return }
        closeMenu()
        isFilterPanelOpen = false
        keptPanelOffset = nil
        restyleFilterButton()
        panelControls.forEach { $0.clearInteractionState() }
        panelControls = []
        if let shown = panel { dismissPanel(shown) }
        panel = nil
        panelChanged(animated: showsMotion)
    }

    /// The page shows and takes input: changes move (Reduce Motion aside);
    /// otherwise, and on a page build (the first, a Theme or language
    /// rebuild), they land at once.
    private var showsMotion: Bool { renderedLanguage != nil && isActive && !inputSuspended && !isTransitioning && !isBuildingPage }
    private var isBuildingPage = false

    private func dismissPanel(_ leaving: OEMFilterPanel) {
        leaving.controls.forEach { $0.clearInteractionState() }
        finishPanelLeave()
        guard showsMotion else { HUDMotion.perform { leaving.layer.removeFromSuperlayer() }; return }
        leavingPanel = leaving
        MapOperationPanel.slideOut(leaving.layer, side: OEMRules.Panel.side, env: env) { [weak self, weak leaving] in
            // Turned round, it stays.
            guard let self, let leaving, self.leavingPanel === leaving else { return }
            self.finishPanelLeave()
        }
    }

    /// The panel on its way out goes now (its slide ended, a leave, a rebuild).
    private func finishPanelLeave() {
        guard let leaving = leavingPanel else { return }
        leavingPanel = nil
        HUDMotion.perform { leaving.layer.removeFromSuperlayer() }
    }

    /// Filter's look follows the panel, at its own left edge (`restyle`
    /// keeps a button's centre and never narrows it).
    private func restyleFilterButton() {
        guard let filterButton else { return }
        restyle(filterButton, on: isFilterPanelOpen, title: L10n.text("FILTERS", "筛选"))
        filterButton.place(at: OEMRules.Layout.filterButton)
    }

    /// Filters and Follow turn yellow while on, at once, as Map & Operation's
    /// points button does: the two looks lay out their parts apart, so a
    /// fade between them would draw both.
    private func restyle(_ button: HUDButton, on: Bool, title: String) {
        button.restyle(kind: on ? .primary : .secondary, title: title)
    }

    /// The panel opened or closed: the area strip it covers and the update
    /// notice step aside (`stepAside`), the disc's line goes, and the controls follow.
    private func panelChanged(animated: Bool) {
        stepAside(animated: animated)
        hideAreaChip()
        refreshEmptyLine()
        syncControls(page)
    }

    /// While the panel is open the area strip it covers steps aside to the
    /// left, as Map & Operation's list does for its panel, and the update
    /// notice to the right, as its LOCATION block; they come back as it closes.
    private func stepAside(animated: Bool) {
        let panel = OEMRules.Panel.self
        MapOperationPanel.stepAside(areaHost, isFilterPanelOpen, shift: panel.areaStripAside, animated: animated, env: env)
        if let notice = updateNotice { MapOperationPanel.stepAside(notice.layer, isFilterPanelOpen, shift: panel.noticeAside, animated: animated, env: env) }
    }

    /// The panel's state from the progress, the account and the region's points.
    private var panelModel: OEMFilterPanel.Model {
        let state = progress.state, locale = OEMLocale.requested()
        var sections: [OEMFilterPanel.Section] = [], message: String?
        if let content = surface.content, let release {
            sections = layerSection.map { [$0] } ?? []
            sections += OEMFilterPanel.sections(content, release: release, locale: locale)
        } else if let regionID, let failure = regionFailures[regionID] {
            message = failure == .updateNeeded ? L10n.text("Map data needs an app update", "地图数据需要新版应用")
                : L10n.text("Connect to the internet to download the map", "连接网络以下载地图")
        } else {
            message = L10n.text("Loading…", "正在载入…")
        }
        return OEMFilterPanel.Model(sections: sections, message: message, open: currentOpenSections.union([OEMRules.Panel.layerSection]),
                                    shown: panelShown, editable: progressEditable, display: state.display, hidesCollected: state.hidesCollected,
                                    sharing: isSharing, canShare: canShare, bordersApply: !wants3D, hasLighting: region?.lighting != nil)
    }

    /// The 3D Map's card while it is chosen: the Overview switch where the
    /// region has one, then, while its level shows (not the Overview), the
    /// landmarks, the level's link kinds in OEM's legend order and the
    /// mechanisms' paths where it has mechanisms (OEM's legend does nothing in its Diorama).
    private var layerSection: OEMFilterPanel.Section? {
        guard wants3D, let region else { return nil }
        var items = OEMOverview3D.offers(region.id) ? [OEMRules.Panel.overviewItem] : []
        if !wantsOverview, let scene = surface3D.scene {
            let kinds = Set(scene.source.links.map(\.kind))
            items += [OEMRules.Panel.landmarksItem] + OEMLayerLevel.LinkKind.allCases.filter(kinds.contains).map(\.rawValue)
            if scene.lines.contains(where: { $0.kind == nil }) { items.append(OEMRules.Scene.mechanismPathsKey) }
        }
        guard !items.isEmpty else { return nil }
        // The Overview is a view, no layer: the card's eye leaves it alone.
        return OEMFilterPanel.Section(sub: OEMRules.Panel.layerSection, title: L10n.text("3D Map", "3D 地图"), icon: .oemLayerPreview,
                                      types: items.map(Self.layerKey), counted: false, switches: [Self.layerKey(OEMRules.Panel.overviewItem)])
    }

    /// A 3D card cell's key, and the item a key names (nil for a type's key).
    private static func layerKey(_ item: String) -> String { OEMRules.Panel.layerSection + "." + item }
    private static func layerItem(_ key: String) -> String? {
        let prefix = OEMRules.Panel.layerSection + "."
        return key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : nil
    }

    /// The 3D card's items shown now (the Overview while on, the landmarks, the link kinds and paths not hidden).
    private var shownLayerItems: Set<String> {
        let state = progress.state, hidden = Set(state.hiddenLinks)
        var shown = Set(OEMLayerLevel.LinkKind.allCases.map(\.rawValue) + [OEMRules.Scene.mechanismPathsKey]).subtracting(hidden)
        if !state.hidesLandmarks { shown.insert(OEMRules.Panel.landmarksItem) }
        if wantsOverview { shown.insert(OEMRules.Panel.overviewItem) }
        return shown
    }

    /// The cells shown: the types the filters show, and the 3D card's items shown.
    private var panelShown: Set<String> { shownTypes.union(shownLayerItems.map(Self.layerKey)) }

    /// A 3D card cell's name: OEM's marker type names where it has them, else its 3D legend's words.
    private func layerName(_ item: String, locale: String) -> String {
        if let type = OEMRules.Panel.linkTypeNames[item], let release { return release.typeName(type, locale: locale) }
        switch item {
        case OEMRules.Panel.overviewItem: return L10n.text("Overview", "白模预览")
        case OEMRules.Panel.landmarksItem: return L10n.text("Landmarks", "地标")
        case OEMRules.Scene.mechanismPathsKey: return L10n.text("Mechanism paths", "机关轨迹")
        case OEMLayerLevel.LinkKind.lift.rawValue: return L10n.text("Lift", "电梯")
        case OEMLayerLevel.LinkKind.waterLift.rawValue: return L10n.text("Lift platforms", "升降台")
        case OEMLayerLevel.LinkKind.bridge.rawValue: return L10n.text("Bridge", "桥梁")
        case OEMLayerLevel.LinkKind.rainbowBridge.rawValue: return L10n.text("Hyphal Rainbow Bridge", "菌丝彩虹桥")
        default: return OEMText.display(item)
        }
    }

    /// A 3D card cell pressed: its item shows or hides (saved; this session's while the progress takes no edits).
    private func toggleLayerItem(_ item: String) {
        guard !isTransitioning, phase == .ready else { return }
        if item == OEMRules.Panel.overviewItem { setOverview(!wantsOverview); return }
        setLayerItems([item], shown: !shownLayerItems.contains(item))
    }

    private func setLayerItems(_ items: [String], shown on: Bool) {
        let edited = progress.edit { state in
            for item in items {
                if item == OEMRules.Panel.landmarksItem { state.hidesLandmarks = !on; continue }
                state.hiddenLinks.removeAll { $0 == item }
                if !on { state.hiddenLinks.append(item) }
            }
            state.hiddenLinks.sort()
        }
        if !edited { applyFilter(); syncPanel() }
    }

    private var currentOpenSections: Set<String> { openSections ?? Set(progress.state.openSections ?? []) }

    /// The types the filters show, among the release's.
    private var shownTypes: Set<String> { release.map { progress.state.shown(in: $0.types) } ?? [] }

    /// The filter panel (it follows Theme), scrolled to `offset`.
    private func buildPanel(offset: CGFloat) {
        leavingPanel = nil
        HUDMotion.perform { panelHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        panelControls.forEach { $0.clearInteractionState() }
        let locale = OEMLocale.requested()
        let built = OEMFilterPanel(
            model: panelModel, offset: offset,
            names: { [weak self] key in
                guard let self else { return OEMText.display(key) }
                if let item = Self.layerItem(key) { return self.layerName(item, locale: locale) }
                return self.release?.typeName(key, locale: locale) ?? OEMText.display(key)
            },
            totals: { [weak self] key in self?.surface.content?.totals[key] ?? 0 },
            collected: { [weak self] key in self?.collectedCount(key) ?? 0 },
            icon: { [weak self] key in
                guard let self else { return nil }
                if let item = Self.layerItem(key) { return self.layerSwatch(item) }
                return self.release?.types[key].flatMap { self.surface.icon($0.icon) }
            }, env: env)
        built.onToggleType = { [weak self] key in
            if let item = Self.layerItem(key) { self?.toggleLayerItem(item) } else { self?.toggleType(key) }
        }
        built.onSetSection = { [weak self] sub, shown in self?.setSection(sub, shown: shown) }
        built.onToggleOpen = { [weak self] sub in self?.toggleOpen(sub) }
        built.onSetDisplay = { [weak self] display in self?.setDisplay(display) }
        built.lighting.onActivate = { [weak self, weak built] in
            guard let self, let built, self.panel === built, !self.isTransitioning, !self.inputSuspended else { return }
            let current = self.progress.state.display.lighting
            let items = OEMLighting.allCases.map { HUDMenu.Item(id: $0.rawValue, title: $0.title, selected: $0 == current) }
            self.openMenu(id: "oem.filter.lighting.options", items: items, anchor: built.lighting) { [weak self, weak built] item in
                guard let self, let built, self.panel === built, !self.isTransitioning, !self.inputSuspended,
                      let choice = OEMLighting(rawValue: item.id) else { return }
                var display = self.progress.state.display
                display.lighting = choice
                self.setDisplay(display)
            }
        }
        built.onHideCollected = { [weak self] on in self?.setHidesCollected(on) }
        built.onShare = { [weak self] on in self?.shareChanged(on) }
        built.onOpenIntelHub = { [weak self] in self?.openIntelHub() }
        built.onControlsChanged = { [weak self] in self?.panelControlsChanged() }
        HUDMotion.perform { panelHost.addSublayer(built.layer) }
        panel = built
        panelControls = built.controls
    }

    /// The open panel lays its cards out again (a region, its points landing, a card opened or closed).
    private func reloadPanel(offset: CGFloat) {
        guard isFilterPanelOpen, let panel else { return }
        panel.reload(panelModel, offset: offset)
    }

    private func panelControlsChanged() {
        guard let panel, isFilterPanelOpen else { return }
        panelControls = panel.controls
        syncControls(page)
    }

    /// The progress takes edits: loaded, and not read-only (a failed write
    /// turns it read-only; the switches wait until a retry succeeds).
    private var progressEditable: Bool { progress.isLoaded && !progress.isReadOnly }

    /// The share switch works: the progress takes the agreement and the
    /// switch, an Endfield role is linked, and no consent POST is running.
    private var canShare: Bool { progressEditable && account.record.linked && account.oemRole != nil && !agreeing }

    /// The open panel follows the progress and the account in place: the
    /// pressed cell or switch keeps its look and hover, nothing is built.
    private func syncPanel(counts: Bool = false) {
        guard isFilterPanelOpen, let panel else { return }
        panel.sync(shown: panelShown, editable: progressEditable, display: progress.state.display, hidesCollected: progress.state.hidesCollected,
                   sharing: isSharing, canShare: canShare, bordersApply: !wants3D, counts: counts)
    }

    /// A type's points ticked Collected in the shown region (counted once per change of the ticks).
    private func collectedCount(_ key: String) -> Int {
        if let known = collectedCounts[key] { return known }
        guard let content = surface.content else { return 0 }
        let collected = progress.state.collected
        let count = (content.indicesByType[key] ?? []).reduce(0) { $0 + (collected.contains(content.points[$1].id) ? 1 : 0) }
        collectedCounts[key] = count
        return count
    }

    /// A cell: its type shows or hides on the map (saved).
    private func toggleType(_ key: String) {
        guard !isTransitioning, phase == .ready, let release else { return }
        var shown = shownTypes
        if shown.contains(key) { shown.remove(key) } else { shown.insert(key) }
        if !progress.edit({ $0.setShown(shown, in: release.types) }) { applyFilter(); syncPanel() }
    }

    /// A card's eye: every type of its category shows, or hides, in every
    /// region (the release's types, as the saved filter is one for all
    /// regions); the 3D card's: every one of its items but the Overview, a
    /// view and no layer.
    private func setSection(_ sub: String, shown on: Bool) {
        if sub == OEMRules.Panel.layerSection, let items = layerSection?.types.compactMap(Self.layerItem) {
            guard !isTransitioning, phase == .ready else { return }
            setLayerItems(items.filter { $0 != OEMRules.Panel.overviewItem }, shown: on)
            return
        }
        guard !isTransitioning, phase == .ready, let release else { return }
        let types = release.types.all.values.filter { $0.sub == sub }.map(\.key)
        var shown = shownTypes
        if on { shown.formUnion(types) } else { shown.subtract(types) }
        if !progress.edit({ $0.setShown(shown, in: release.types) }) { applyFilter(); syncPanel() }
    }

    /// A card's header opens or closes it (remembered between launches,
    /// Q13); an opened card scrolls into view with its first row.
    private func toggleOpen(_ sub: String) {
        // The 3D card never closes.
        guard !isTransitioning, phase == .ready, let panel, sub != OEMRules.Panel.layerSection else { return }
        var open = currentOpenSections
        let opens = !open.contains(sub)
        if opens { open.insert(sub) } else { open.remove(sub) }
        openSections = open
        if progressEditable { progress.edit { $0.setOpen(sub, opens) } }
        panel.reload(panelModel, offset: panel.offset, animated: showsMotion, reveal: opens ? sub : nil)
    }

    /// The Archives card's OEM Intel Hub, in the browser (as Open in OEM, D15).
    private func openIntelHub() {
        guard !isTransitioning, phase == .ready, let url = URL(string: OEMRules.Site.addresses().intelHub) else { return }
        openURL(url)
    }

    private func setHidesCollected(_ on: Bool) {
        guard !isTransitioning, phase == .ready else { return }
        if !progress.edit({ $0.hidesCollected = on }) { applyFilter(); syncPanel() }
    }

    /// A map switch (stacking, area borders, place names): saved, and the map follows.
    private func setDisplay(_ next: OEMDisplay) {
        guard !isTransitioning, phase == .ready else { return }
        if !progress.edit({ $0.display = next }) { applyFilter(); syncPanel() }
    }

    /// The surface shows the saved filters, point states and map switches,
    /// and the open card's route ends (X6). Borders and names change only
    /// when their switch does, so this runs on every click.
    private func applyFilter() {
        let state = progress.state
        surface.setFilter(OEMSurface.Filter(types: shownTypes, collected: state.collected, hidesCollected: state.hidesCollected,
                                            goals: state.goals, stacks: state.display.stacks, extras: cardEnds))
        if !isTransitioning, !inputSuspended { surface.setSatellite(surface.satellite, night: state.display.lighting.usesNight) }
        surface.setBorders(state.display.showsBorders)
        surface.setShowsNames(state.display.showsNames)
        surface3D.setFilter(surface.filter)
        surface3D.setShowsNames(state.display.showsNames)
        overview.setShowsNames(state.display.showsNames)
        // The 3D Map's links and landmarks (unknown saved kinds are kept and ignored).
        let hidden = state.hiddenLinks.compactMap { key -> OEMLayerLevel.LinkKind?? in
            key == OEMRules.Scene.mechanismPathsKey ? .some(nil) : OEMLayerLevel.LinkKind(rawValue: key).map { .some($0) }
        }
        surface3D.setHiddenLinks(Set(hidden))
        surface3D.setLandmarks(!state.hidesLandmarks)
    }

    /// The 3D card's cell pictures, drawn once per scale.
    private var layerSwatches: [String: CGImage] = [:]
    private func layerSwatch(_ item: String) -> CGImage? {
        let key = item + "@" + String(Double(env.renderScale))
        if let kept = layerSwatches[key] { return kept }
        let image = OEMFilterPanel.layerSwatch(item, side: OEMRules.Layout.cardIcon, scale: env.renderScale)
        layerSwatches[key] = image
        return image
    }

    /// The progress loaded or changed: the map follows at once; the panel's
    /// switches and the card's tick, status and counts follow unless the
    /// page may be leaving.
    private func progressChanged() {
        let ticksChanged = progress.state.collected != countedCollected
        if ticksChanged { collectedCounts = [:]; countedCollected = progress.state.collected }
        applyFilter()
        syncSharing()
        // The first load shows the region a landed release waits with, as
        // `releaseLanded` does. Never on a later edit: placing the player and
        // the camera again would cut a running Follow glide short.
        // D13: a progress that loaded after OEM opened decides Follow, unless a manual move did first
        // (before the region shows, so with Follow on the 3D Map opens the player's level first).
        let decides = !followDecided && progress.isLoaded && isActive && !inputSuspended && !isTransitioning
        if decides {
            followDecided = true
            if isSharing { setFollowing(true) }
        }
        if surface.region == nil, phase == .ready, progress.isLoaded, isActive, !inputSuspended, !isTransitioning {
            showRegionIfNeeded()
            applyPosition(animated: false)
            applyMapView(animated: false)
            syncMaps()
        } else if decides, isSharing {
            applyPosition(animated: false)
        }
        guard renderedLanguage != nil, !inputSuspended, !isTransitioning, phase == .ready else { return }
        // A saved view never changes the view here (the press applied it first): the switch only follows.
        syncMapViewSwitch()
        syncPanel(counts: ticksChanged)
        if let cardPoint { refreshCard(cardPoint, animated: true) }
    }

    // MARK: Point card

    private func point(_ index: Int) -> OEMPoint? {
        guard let content = surface.content, content.points.indices.contains(index) else { return nil }
        return content.points[index]
    }

    /// The card for a point, on the side of the disc away from it (from an
    /// open ring, away from the ring, which then glides clear of the card);
    /// an open filter panel closes for it. Its route ends show while it is
    /// open, even when their type is hidden (X6); its routes are the surface's.
    /// `animated`, it enters from its side (a card already open leaves).
    private func openCard(_ index: Int, animated: Bool = true) {
        guard !isTransitioning, let point = point(index) else { return }
        if isFilterPanelOpen { closePanel() }
        cardPoint = index
        cardEnds = routeEnds(of: point)
        surface.select(index)
        surface3D.select(index)
        applyFilter()
        buildCard(index, entering: animated)
        clearRing(of: index)
        syncControls(page)
    }

    /// The points at the other end of a point's relations (a butterfly's
    /// chest, a chest's butterflies), as indices into the region's points.
    private func routeEnds(of point: OEMPoint) -> Set<Int> {
        guard let content = surface.content, content.routes.hasRoutes(point.id) else { return [] }
        let ends = Set(OEMRouteScene.make(for: point.id, in: content.routes).ends)
        guard !ends.isEmpty else { return [] }
        return Set(content.points.indices.filter { ends.contains(content.points[$0].id) })
    }

    /// The open ring around the card's point, on the page (box px), or nil.
    private func ringFrame(around index: Int) -> CGRect? {
        let ring = surface3D.isShown ? (surface3D.spread?.members.contains(index) == true ? surface3D.ringFrame : nil)
            : (surface.spread?.members.contains(index) == true ? surface.ringFrame : nil)
        return ring?.offsetBy(dx: WorldMapCanvas.mapFrame.minX, dy: WorldMapCanvas.mapFrame.minY)
    }

    /// The card's left edge: on the side of the disc away from its point,
    /// or from the open ring it stands in (on the 3D Map, the point as the
    /// disc shows it now).
    private func cardSide(for index: Int) -> CGFloat {
        let sides = OEMRules.Layout.cardSides
        let shown = surface3D.isShown ? surface3D.screenPoint(of: index)?.x
            : point(index).flatMap { point in region.map { surface.surfacePoint($0.plane(point.position)).x } }
        guard let anchor = ringFrame(around: index)?.midX ?? shown.map({ $0 + WorldMapCanvas.mapFrame.minX }) else { return sides.left }
        return anchor < HUDCentreBackdrop.centre.x ? sides.right : sides.left
    }

    /// A ring the card covers in part glides sideways until it stands clear
    /// of the card (the zoom stays, so the ring stays open). The 3D Map's
    /// camera never moves for a card (OEM's).
    private func clearRing(of index: Int) {
        guard !surface3D.isShown, let ring = ringFrame(around: index), let card = cardPlate?.frame,
              ring.intersects(card.insetBy(dx: -HUDMetric.rowGap, dy: -HUDMetric.rowGap)) else { return }
        let shift = card.midX > ring.midX ? card.minX - HUDMetric.rowGap - ring.maxX : card.maxX + HUDMetric.rowGap - ring.minX
        let camera = surface.camera, k = surface.scale
        surface.setCamera(OEMCamera(center: CGPoint(x: camera.center.x - shift / k, y: camera.center.y), zoom: camera.zoom), animated: true)
    }

    /// The point card's frame on the page (tests).
    var cardFrame: CGRect? { cardPlate?.frame }
    /// The open card's tick and status line (tests and previews).
    var cardTickForTesting: OEMPointTick? { cardState?.tick }
    var cardStatusForTesting: String? { cardState?.status.text }

    /// Closes the card, which leaves toward its side; one the last page
    /// left open no longer comes back either.
    func closeCard() {
        keptCard = nil
        guard cardPoint != nil else { return }
        cardPoint = nil
        surface.select(nil)
        surface3D.select(nil)
        if !cardEnds.isEmpty { cardEnds = []; applyFilter() }
        dropCard(animated: true)
        syncControls(page)
    }

    /// The shown card goes: its controls at once, its plate folding out
    /// toward its side as Map & Operation's list cards do (removed when that
    /// ends), or at once without motion.
    private func dropCard(animated: Bool) {
        cardControls.forEach { $0.clearInteractionState() }
        cardControls = []; cardState = nil; cardIcon = nil
        guard let plate = cardPlate else { return }
        cardPlate = nil
        guard animated, showsMotion, !env.reducesMotion else { HUDMotion.perform { plate.removeFromSuperlayer() }; return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak plate] in HUDMotion.perform { plate?.removeFromSuperlayer() } }
        MapOperationListColumn.foldOut(plate, side: Self.side(of: plate), env: env)
        CATransaction.commit()
    }

    /// The disc's side a card stands at: −1 the left, 1 the right.
    private static func side(of plate: CALayer) -> CGFloat { plate.frame.midX < HUDCentreBackdrop.centre.x ? -1 : 1 }

    /// The cards on their way out go now (a leave).
    private func finishCardLeaves() {
        HUDMotion.perform { cardHost.sublayers?.filter { $0 !== cardPlate }.forEach { $0.removeFromSuperlayer() } }
    }

    /// The card follows Theme: OEM's tick (the point's icon in corner
    /// brackets), the type's name, its category and floor, its area, the
    /// point's state, the type's collected / total in the region and in the
    /// area (OEM's 主区域 and 子区域, X8), and Open in OEM (D12, D15).
    /// `entering` (a point clicked), it comes in from its side as Map &
    /// Operation's list cards do while the card it replaces leaves toward its
    /// own; otherwise (a page build) it stands at once.
    private func buildCard(_ index: Int, entering: Bool = false) {
        let moves = entering && showsMotion
        dropCard(animated: moves)
        guard let point = point(index), let release, let region else { return }
        let layout = OEMRules.Layout.self, size = layout.cardSize, inset = layout.cardInset
        let type = release.types[point.type]
        let x = cardSide(for: index)
        let plate = HUDLayer.plain("oem.card.plate")
        let titleStyle = HUDType.toastTitle
        let detailStyle = HUDType.labelCJK.colored(HUDColor.caption)
        // The type's own name in OEM's words (Archives and NPC points: their
        // category's), shrunk a little to fit, else on two lines (cut only
        // past them); then category / floor, the area, the state and the
        // two counts, each on a line of its own.
        let requested = OEMLocale.requested(), locale = release.manifest.locale(for: requested)
        let textX = inset + layout.cardIcon + inset, textWidth = size.width - textX - inset
        let name = release.typeName(point.type, locale: requested), title = HUDTextLayer(name, style: titleStyle)
        let titleLines = HUDText.width(name, titleStyle) * HUDMetric.lineFitMinimumScale <= textWidth ? 1
            : max(1, HUDText.lines(HUDText.attributed([HUDText.Run(name, titleStyle)], language: HUDTextLanguage.tag()), width: textWidth,
                                   maximumLines: layout.cardTitleLines, truncate: true).count)
        if titleLines == 1 { title.minimumScale = HUDMetric.lineFitMinimumScale } else { title.maximumLines = titleLines }
        // The floor the shown map puts it on (on the 3D Map, its 3D tier).
        let floorID = surface3D.isShown ? surface3D.tier(of: index).map(OEMFloorID.from(tier:)) ?? point.floorID : point.floorID
        let floor = L10n.text("Floor \(floorID)", "楼层 \(floorID)")
        let category = type.map { release.categoryName($0.sub, locale: requested) }
        let detail = HUDTextLayer(([category, floor].compactMap { $0 }).joined(separator: " / "), style: detailStyle)
        let area = region.subregions.first { $0.id == point.subregion }?.name(locale: locale).map { HUDTextLayer($0, style: detailStyle) }
        // The counts shrink a little before they are cut (a long word, a four-digit total).
        let status = HUDTextLayer("", style: detailStyle), regionCount = HUDTextLayer("", style: detailStyle), areaCount = HUDTextLayer("", style: detailStyle)
        [regionCount, areaCount].forEach { $0.minimumScale = HUDMetric.lineFitMinimumScale }
        let tick = OEMPointTick(id: "oem.card.collected", label: L10n.text("Collected", "已收集"), icon: type.flatMap { surface.icon($0.icon) }, env: env)
        tick.onActivate = { [weak self] in self?.toggleCollected(index) }
        let open = HUDButton(id: "oem.card.open", title: L10n.text("Open in OEM", "在 OEM 中打开"), icon: .ext, kind: .secondary, size: .small, env: env)
        open.onActivate = { [weak self] in self?.openInOEM(index) }
        open.isEnabled = OEMPointLink.url(for: point.id) != nil
        let lines = [detail] + (area.map { [$0] } ?? []) + [status, regionCount, areaCount]
        var y = inset
        HUDMotion.perform {
            tick.layer.frame.origin = CGPoint(x: inset, y: y)
            title.lineFrame = CGRect(x: textX, y: y + 2, width: textWidth, height: titleStyle.size * titleStyle.lineHeight * CGFloat(titleLines))
            var lineTop = title.lineFrame.maxY + HUDMetric.rowGap
            for line in lines {
                line.lineFrame = CGRect(x: textX, y: lineTop, width: textWidth, height: detailStyle.size)
                lineTop = line.lineFrame.maxY + HUDMetric.rowGap / 2
            }
            y = max(tick.layer.frame.maxY, areaCount.lineFrame.maxY) + inset
            open.place(at: CGPoint(x: inset, y: y), width: size.width - 2 * inset)
            y += HUDButton.Size.small.height + inset
            plate.frame = CGRect(x: x, y: layout.cardTop, width: size.width, height: y)
            plate.backgroundColor = HUDColor.panel
            plate.borderWidth = 1; plate.borderColor = HUDColor.ringField
            ([tick.layer, title] + lines + [open.layer]).forEach(plate.addSublayer)
            cardHost.addSublayer(plate)
        }
        let readout = HUDReadout(id: "oem.card.status", label: name, frame: status.lineFrame, env: env)
        HUDMotion.perform { plate.addSublayer(readout.layer) }
        env.applyScale(to: plate)
        cardPlate = plate
        cardState = CardState(tick: tick, status: status, readout: readout, regionCount: regionCount, areaCount: areaCount)
        cardIcon = type.map { (tick.icon, $0.icon) }
        cardControls = [tick, readout, open]
        refreshCard(index, animated: false)
        if moves { MapOperationListColumn.foldIn(plate, side: Self.side(of: plate), env: env) }
    }

    /// The card's tick, state and counts follow its point (a click, the
    /// tick, Space, VoiceOver); the tick takes presses while the progress does.
    private func refreshCard(_ index: Int, animated: Bool) {
        guard let cardState, let point = point(index) else { return }
        let state = progress.state.state(of: point.id), counts = typeCounts(point), status = Self.statusText(state)
        cardState.tick.setCollected(state == .collected, animated: animated)
        cardState.tick.isEnabled = progressEditable
        cardState.readout.value = status
        let region = counts.region, area = counts.area
        HUDMotion.perform {
            cardState.status.text = status
            cardState.status.color = state == .goal ? HUDColor.accentInk : HUDColor.caption
            cardState.regionCount.text = L10n.text("Region \(region.collected)/\(region.total)", "主区域 \(region.collected)/\(region.total)")
            cardState.areaCount.text = L10n.text("Area \(area.collected)/\(area.total)", "子区域 \(area.collected)/\(area.total)")
        }
    }

    /// A point's state in words (the card's status line, VoiceOver's markers).
    private static func statusText(_ state: OEMPointState) -> String {
        switch state {
        case .notCollected: return L10n.text("Not collected", "未收集")
        case .goal: return L10n.text("Next goal", "下一个目标")
        case .collected: return L10n.text("Collected", "已收集")
        }
    }

    /// The point's type collected / total in the shown region and in the
    /// point's area (at most a type's points, about 1,500); goals never count.
    private func typeCounts(_ point: OEMPoint) -> (region: (collected: Int, total: Int), area: (collected: Int, total: Int)) {
        guard let content = surface.content else { return ((0, 0), (0, 0)) }
        let collected = progress.state.collected, indices = content.indicesByType[point.type] ?? []
        var inRegion = 0, inArea = 0, areaTotal = 0
        for index in indices {
            let other = content.points[index], done = collected.contains(other.id)
            if done { inRegion += 1 }
            if other.subregion == point.subregion { areaTotal += 1; if done { inArea += 1 } }
        }
        return ((inRegion, indices.count), (inArea, areaTotal))
    }

    /// The card's tick (OEM's): collected or not collected, whatever the
    /// state; a next goal stops being one.
    private func toggleCollected(_ index: Int) {
        guard !isTransitioning, phase == .ready, let point = point(index) else { return }
        let collected = progress.state.collected.contains(point.id)
        if !progress.edit({ $0.setCollected(point.id, !collected) }) { refreshCard(index, animated: false) }
    }

    private func openInOEM(_ index: Int) {
        guard let point = point(index), let url = OEMPointLink.url(for: point.id) else { return }
        openURL(url)
    }

    // MARK: Live position

    /// The OEM role as the progress file keys its consent; nil without a server.
    private func agreedRole(_ role: HypergryphRole) -> OEMAgreedRole? {
        guard let server = role.serverID, !server.isEmpty else { return nil }
        let agreed = OEMAgreedRole(region: role.region, roleID: role.roleID, serverID: server)
        return agreed.isValid ? agreed : nil
    }

    /// The OEM role shares its location: agreed once, and the switch is on.
    var isSharing: Bool {
        guard progress.isLoaded, progress.state.sharesLiveLocation, account.record.linked, let role = account.oemRole,
              let agreed = agreedRole(role) else { return false }
        return progress.state.hasAgreed(agreed)
    }

    /// The account's memory copy of the consent follows the progress file;
    /// the player marker is made ready while the role shares.
    private func syncSharing() {
        guard let role = account.oemRole else { return }
        let sharing = isSharing
        account.setLivePosition(role: role, enabled: sharing)
        // No layer is added to a page that may be leaving (`didActivate` makes the marker then).
        if sharing, !inputSuspended, !isTransitioning { surface.preparePlayer() }
    }

    /// The panel's switch. On: a role agreed before shares at once; otherwise
    /// the consent is asked (once per role), then SKPORT's policy is accepted
    /// and sharing starts. Off stops the reads. Both are logged as an account
    /// settings change, with no location (D18).
    private func shareChanged(_ on: Bool) {
        guard !isTransitioning else { return }
        guard on else { setSharing(false); return }
        guard let role = account.oemRole, let agreed = agreedRole(role) else { syncPanel(); return }
        if progress.state.hasAgreed(agreed) { setSharing(true); return }
        // The switch waits off for the answer.
        syncPanel()
        askConsent(role, agreed: agreed)
    }

    private func askConsent(_ role: HypergryphRole, agreed: OEMAgreedRole) {
        // The account's own cadence (D5) in whole seconds, and its Follow window in whole minutes.
        let seconds = String(Int(HypergryphAccountController.positionInterval.rounded()))
        let minutes = String(Int((HypergryphAccountController.positionLinger / 60).rounded()))
        let request = HUDConfirmRequest(
            id: "oem.share", title: L10n.text("Share live location", "共享实时位置"),
            message: L10n.text("EndfieldHUD will accept SKPORT's map location policy for this game role and read your position every \(seconds) seconds while OEM is open, and for \(minutes) minutes after it closes while Follow is on. Your position is never saved. EndfieldHUD cannot withdraw the policy on your account; turn sharing off here at any time",
                               "EndfieldHUD 将为此游戏角色接受森空岛 / SKPORT 的地图位置政策，并在 OEM 打开时每 \(seconds) 秒读取一次你的位置；开启跟随时，OEM 关闭后还会继续读取 \(minutes) 分钟。你的位置不会被保存。EndfieldHUD 无法撤回你账号上的该政策；你可随时在此关闭共享"),
            confirmTitle: L10n.text("Share", "共享"), icon: .pin)
        confirm(request, onConfirm: { [weak self] in self?.agree(role, agreed: agreed) })
    }

    /// The confirmed consent: the POST is sent once (never retried). The
    /// agreement is recorded in the long-lived progress even when the answer
    /// lands after the HUD closed, so the role is never asked (or POSTed) again.
    private func agree(_ role: HypergryphRole, agreed: OEMAgreedRole) {
        guard !agreeing, progressEditable else { return }
        agreeing = true
        syncPanel()
        let progress = self.progress
        account.agreeMapPolicy(role: role) { [weak self] result in
            if case .success = result { progress.edit { $0.agree(agreed) } }
            guard let self else { return }
            self.agreeing = false
            switch result {
            case .success:
                self.setSharing(true)
            case .failure(let error):
                if error != .cancelled, !self.inputSuspended, !self.isTransitioning, self.isActive {
                    self.toast(icon: .warn, "Live location could not start", "无法开始共享位置")
                }
            }
            guard !self.inputSuspended, !self.isTransitioning else { return }
            self.syncPanel()
        }
    }

    private func setSharing(_ on: Bool) {
        guard progress.state.sharesLiveLocation != on || isSharing != on else { return }
        guard progress.edit({ $0.sharesLiveLocation = on }) else { syncPanel(); return }
        syncSharing()
        account.onEvent?("settings")
        setFollowing(on && isSharing)
        if !on {
            surface.setPlayer(nil, online: false, animated: false)
            surface3D.setPlayer(nil, animated: false)
            overview.setPlayer(area: nil)
            playerPlace = nil
            dropPlayerTrack()
        }
    }

    /// Follow's button: on (it glides to the player; from the Overview, the
    /// 3D Map opens the player's area and the Overview's switch turns off);
    /// while nothing is shared it asks for sharing first.
    private func followPressed() {
        guard !isTransitioning else { return }
        guard isSharing else { shareChanged(true); return }
        // Follow's press ends the 2D map's zoom out to OEM's picture, on or off
        surface.stopPictureZoom()
        followDecided = true
        if !following { leaveOverview(opening: nil) }
        setFollowing(!following)
        if following { applyPosition(animated: true, zoomIn: true) }
    }

    private func setFollowing(_ on: Bool) {
        guard following != on else { return }
        following = on
        // The reads go on for a while after OEM stops showing only while Follow is on (`positionLinger`).
        account.setFollowsPosition(on)
        // While following, the 3D Map shows every floor (owner decision 9).
        surface3D.setFollowing(on)
        applyFollowLook()
        if on, surface3D.isShown, !isTransitioning, !inputSuspended, renderedLanguage != nil { syncFloorStrip() }
    }

    private func applyFollowLook() {
        guard let followButton, !isTransitioning, !inputSuspended else { return }
        restyle(followButton, on: following, title: L10n.text("FOLLOW", "跟随"))
        placeFollowButton(followButton)
    }

    /// Any manual move turns Follow off (D13) and decides it for this run.
    private func manualMove() {
        followDecided = true
        setFollowing(false)
    }

    /// The live position changed (or stopped): applied unless the page may be leaving.
    private func positionChanged() {
        // A dropped reading takes the page's copy with it at once, even while the change waits.
        if account.mapPosition == nil { dropPlayerTrack() }
        guard isActive, !isTransitioning, !inputSuspended else { positionPending = true; return }
        applyPosition(animated: true)
    }

    /// The account dropped the reading: the page's copy and the way it gave
    /// go with it, so the next reading's arrow points up until a walk.
    private func dropPlayerTrack() {
        playerTrack = nil
        playerHeading = nil
    }

    /// The player marker for the OEM role's last reading: hidden for unknown
    /// map or level IDs (it never guesses), dimmed while offline in game,
    /// hidden under Recording mode. Its arrow points the way the player
    /// walked, the same way on both maps. Follow centres it, and switches to
    /// its region while no gesture holds the map and no card is open.
    private func applyPosition(animated: Bool, zoomIn: Bool = false) {
        showPosition(account.mapPosition, animated: animated, zoomIn: zoomIn)
    }

    /// One reading on the map (the account's last; the benchmark times it with its own).
    func showPosition(_ reading: HypergryphMapPosition?, animated: Bool, zoomIn: Bool = false) {
        let current = reading.flatMap { !context.recordingMode && account.oemRole?.id == $0.roleID ? $0 : nil }
        // No reading for the OEM role (dropped, Recording mode, another role's): the page's copy goes too. An
        // unknown map or level keeps it, so the arrow keeps the last way.
        if current == nil { dropPlayerTrack() }
        guard phase == .ready, let manifest = release?.manifest, let position = current,
              let location = manifest.locate(mapID: position.mapID, levelID: position.levelID, gameX: position.x, gameZ: position.z),
              let target = manifest.region(location.regionID) else {
            surface.setPlayer(nil, online: false, animated: false)
            surface3D.setPlayer(nil, animated: false)
            overview.setPlayer(area: nil)
            playerOff3D = false
            return
        }
        // The way the player walked, for both maps (SKPORT gives none): the move between two readings of one game level.
        let walked = OEMScenePlayer.Reading(level: [position.mapID ?? "", position.levelID ?? ""].joined(separator: "/"),
                                            game: SIMD3(position.x, position.y, position.z), online: position.isOnline,
                                            time: position.observedAt.timeIntervalSinceReferenceDate)
        playerHeading = OEMScenePlayer.heading(from: playerTrack, to: walked, kept: playerHeading)
        playerTrack = walked
        let free = !gesture.isHeld && !surface.isDragging && !surface3D.isDragging && !overview.isDragging && cardPoint == nil
        if target.id != regionID {
            guard following, free, let index = manifest.regions.firstIndex(where: { $0.id == target.id }) else {
                surface.setPlayer(nil, online: false, animated: false)
                surface3D.setPlayer(nil, animated: false)
                overview.setPlayer(area: nil)
                // The line about the player's place is for the region it stands in.
                playerOff3D = false
                return
            }
            regionTabs?.select(index, notify: false)
            switchRegion(to: target.id)
        }
        let plane = target.plane(location.point)
        // The reading and its way in OEM's data frame (Dijiang's ship turns them a quarter), where both maps meet them.
        let transform = target.transform(subregion: location.subregionID), game = transform.game(reading: SIMD2(position.x, position.z))
        let heading = playerHeading.map(transform.game(reading:))
        let way = heading.flatMap { OEMScenePlayer.plane($0, at: game, transform: transform, region: target) }
        let follows = following && free
        let zoom = follows && zoomIn ? max(surface.camera.zoom, OEMRules.Follow.zoom) : surface.camera.zoom
        // Follow's pan runs with the marker's glide (same time and pace), so
        // the player stays at the centre; a zoom keeps the camera's own move.
        let glide = zoom == surface.camera.zoom ? OEMRules.Follow.glide : WorldMapLayerCoordinates.moveDuration
        // Reads that stopped after failures leave the last reading dimmed, as offline in game.
        let online = position.isOnline && !account.livePositionStopped
        surface.setPlayer(plane, heading: way, online: online, animated: animated, duration: glide)
        // The 2D map follows under the 3D Map too, for the way back.
        if follows { surface.setCamera(OEMCamera(center: plane, zoom: zoom), animated: animated, duration: glide, follows: true) }
        // The 3D Map and its Overview read it only where the region's saved view is the 3D Map (pressing it reads it then).
        guard savedView(target) == .threeD else { playerOff3D = false; return }
        showPosition3D(position, game: SIMD3(game.x, position.y, game.y), heading: heading, region: target, plane: plane, online: online,
                       animated: animated, follows: follows, free: free, zoomIn: zoomIn)
    }

    /// The reading on the 3D Map: OEM's level for it (an exact level at once,
    /// a guessed area once two readings agree; an inside level once its
    /// area's main level shows its portals). With Follow on and the map free
    /// the 3D Map opens the player's level; where OEM has no 3D data, Follow
    /// shows the 2D Map by itself, and the 3D Map again once it has (owner
    /// decision 8; the saved view stays); once Follow is off, the next
    /// reading with the map free brings the 3D Map back, under its line
    /// where OEM has none. The Overview lights the player's area and opens
    /// nothing. `game` and `heading` are the reading and the way walked in
    /// OEM's data frame, as its 3D files. Memory only, as the reading.
    private func showPosition3D(_ position: HypergryphMapPosition, game: SIMD3<Double>, heading way: SIMD2<Double>?, region: OEMRegion,
                                plane: CGPoint, online: Bool, animated: Bool, follows: Bool, free: Bool, zoomIn: Bool) {
        guard let index = surface3D.index, let manifest = release?.manifest else {
            if wants3D { requestLayerIndex() }
            surface3D.setPlayer(nil, animated: false)
            overview.setPlayer(area: nil)
            return
        }
        let resolution = OEMLayerResolver.resolve(
            mapID: position.mapID, levelID: position.levelID, index: index,
            regionOf: { area in manifest.regions.first { $0.subregions.contains { $0.id == area } }?.id },
            outlineArea: { [weak self] in self?.area(at: plane, in: region)?.id })
        switch resolution {
        case .place(let found):
            // A guessed level waits for a second reading to agree: until then the arrow, the line and Follow's view stay as they are.
            guard let accepted = agreement.accept(found) else { return }
            playerPlace = accepted
            overview.setPlayer(area: accepted.area)
        case .none:
            playerPlace = nil
            overview.setPlayer(area: nil)
        }
        playerOff3D = playerPlace == nil
        let flat = following && playerOff3D
        if flat != flatForPlayer, following || free {
            flatForPlayer = flat
            applyMapView(animated: animated)
            syncMaps()
        }
        guard let place = playerPlace else {
            surface3D.setPlayer(nil, animated: false)
            // Follow's press: the 3D Map comes in to 2D's Follow zoom where the arrow first shows
            if follows, zoomIn { surface3D.followPlayer() }
            refreshEmptyLine()
            return
        }
        let reading = OEMScenePlayer.Reading(level: place.level, game: game, online: online, time: position.observedAt.timeIntervalSinceReferenceDate)
        surface3D.setPlayer(reading, heading: way, animated: animated, follows: follows)
        if follows, wants3D, !wantsOverview, surface3D.place?.level != place.level {
            open3D(place, region: region)
            refresh3D(animated: animated)
            syncMaps()
        }
        // Follow's press: the view glides to the player, or comes in to 2D's Follow zoom once the player's level shows
        if follows, zoomIn { surface3D.followPlayer() }
        refreshEmptyLine()
    }

    /// The account changed (its card, a sign-in, a role): the lower-right
    /// column and the panel's switch follow in place.
    private func accountChanged() {
        syncSharing()
        guard renderedLanguage != nil, phase == .ready else { return }
        guard !inputSuspended, !isTransitioning, isActive else { accountPending = true; return }
        buildLowerRight()
        syncPanel()
        syncControls(page)
    }

    // MARK: Points

    /// Icons landed after the card opened: its icon fills in (the page may be leaving: the next showing builds with them).
    private func iconsLanded() {
        // The 3D Map draws its markers with the same icons (kept, so the next showing has them), once the batch is here.
        if surface3D.regionID == surface.region?.id { surface3D.setIcons(surface.iconImages, ready: surface.iconsLanded) }
        guard !inputSuspended, !isTransitioning, phase == .ready else { return }
        panel?.refreshIcons()
        if let cardIcon, cardIcon.layer.contents == nil, let image = surface.icon(cardIcon.path) {
            HUDMotion.perform { cardIcon.layer.contents = image }
        }
    }

    /// A points picture landed: the card of a point whose type the filters
    /// now hide closes. A point Hide collected hides keeps its card, so its
    /// tick can bring it back (OEM).
    private func pictureLanded() {
        guard !inputSuspended, !isTransitioning, phase == .ready else { return }
        if let cardPoint, let point = point(cardPoint), !shownTypes.contains(point.type) { closeCard() }
        syncIntro()
    }

    // MARK: Input

    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - WorldMapCanvas.mapFrame.minX, y: point.y - WorldMapCanvas.mapFrame.minY)
    }

    /// Inside Map's input circle and off every layer drawn over the map.
    private func onMap(_ point: CGPoint) -> Bool {
        phase == .ready && WorldMapCanvas.onMap(point) && !chromeRects.contains { $0.contains(point) }
    }

    /// On the disc while a cover stands in the map's place (OEM's data
    /// loading or failed too): there is no map there to take input.
    private func onCover(_ point: CGPoint) -> Bool {
        coverUp && WorldMapCanvas.onMap(point) && !chromeRects.contains { $0.contains(point) }
    }

    /// The input circle, which overflows the content box.
    override var hitBounds: CGRect { super.hitBounds.union(WorldMapCanvas.circleFrame) }
    override var isDragging: Bool { super.isDragging || surface.isDragging || surface3D.isDragging || overview.isDragging }
    override var isInputLocked: Bool { super.isInputLocked || gesture.isHeld }

    /// A press on the map. On the 3D Map it turns and tilts about the floor
    /// under it, or pans with Shift (or Command) held, as OEM's site.
    override func handlePointerDown(at point: CGPoint, event: NSEvent?) -> Bool {
        // Under a cover a press on the disc finds no map and does nothing.
        if coverUp { return onCover(point) }
        guard onMap(point) else { return false }
        resumeInput()
        gesture.release(commit: true)
        let panning = !(event?.modifierFlags.intersection([.shift, .command]).isEmpty ?? true)
        if overview.isShown {
            overview.beginDrag(at: local(point), panning: panning)
        } else if surface3D.isShown {
            surface3D.beginDrag(at: local(point), panning: panning)
        } else if showsFlat {
            surface.beginDrag(at: local(point))
        } else {
            return false
        }
        context.onLockParallax?()
        return true
    }

    /// A drag pans the 2D map; on the 3D Map only a pan is a manual move
    /// (a turn or tilt keeps Follow, owner decision 7).
    override func handlePointerDragged(to point: CGPoint) {
        // The Overview's moves never touch Follow (it follows no one).
        if overview.isDragging { overview.drag(to: local(point)); return }
        if surface3D.isDragging {
            if surface3D.drag(to: local(point)) == .pan { manualMove() }
            return
        }
        guard surface.isDragging else { return }
        if surface.drag(to: local(point)) { manualMove() }
    }

    /// A click on a single marker moves its point to its next state and opens
    /// its card (`advance`); a group zooms in until it parts, or spreads in a
    /// ring at the top zoom; a click on the empty map closes the card and the ring.
    override func handlePointerUp(at point: CGPoint) {
        if overview.isDragging {
            if let press = overview.endDrag() { clickOverview(at: press) }
            context.onInputStateChange?()
            return
        }
        if surface3D.isDragging {
            if let press = surface3D.endDrag() { click3D(at: press) }
            context.onInputStateChange?()
            return
        }
        guard surface.isDragging else { return }
        if let press = surface.endDrag() { click(at: press) }
        context.onInputStateChange?()
    }

    /// A click on the 3D Map does what the 2D map's does, never moving the
    /// camera (OEM's Layered preview): a portal's name (drawn over the
    /// markers) opens its level; a single moves to its next state and opens
    /// its card, a group spreads in a ring (the ring's members are then
    /// singles); the empty map closes the card and the ring.
    private func click3D(at press: CGPoint) {
        guard !isTransitioning, phase == .ready else { return }
        if let portal = surface3D.portal(at: press) { openPortal(portal); return }
        if let marker = surface3D.marker(at: press) {
            if marker.members.count > 1 {
                closeCard()
                surface3D.spread(marker)
            } else {
                advance(marker.members[0])
            }
            return
        }
        surface3D.closeSpread()
        closeCard()
    }

    /// A portal's name pressed: its level opens (an inside level within its
    /// area), framed so its arrival shows; the card and the ring close, and
    /// Follow turns off, as an area jump does.
    private func openPortal(_ portal: OEMLayerLevel.Portal) {
        guard !isTransitioning, !inputSuspended, let region, let area = portal.subregion ?? surface3D.scene?.area else { return }
        closeCard()
        surface3D.closeSpread()
        gesture.release(commit: false)
        manualMove()
        // As an area jump: its first download shows the loader over the shown scene.
        open3D(OEMLayerPlace(level: portal.target, area: area, exact: true), region: region, arrival: portal.arrival)
        refresh3D(animated: false)
        syncMaps()
    }

    /// The 3D Map's camera rests: the card stays on the side away from its
    /// point, crossing over as it does for another point.
    private func cameraSettled3D() {
        guard !inputSuspended, !isTransitioning, isActive, let cardPoint, let plate = cardPlate, plate.frame.minX != cardSide(for: cardPoint) else { return }
        buildCard(cardPoint, entering: true)
        syncControls(page)
    }

    private func click(at press: CGPoint) {
        guard !isTransitioning, phase == .ready else { return }
        guard let marker = surface.marker(at: press) else { surface.closeSpread(); closeCard(); return }
        if marker.members.count > 1 { clickGroup(marker) } else { advance(marker.members[0]) }
    }

    /// A group changes no state: it zooms in until it parts, else spreads in a ring.
    private func clickGroup(_ marker: OEMPointsPicture.Marker) {
        closeCard()
        manualMove()
        if let zoom = surface.splitZoom(of: marker) {
            surface.setCamera(OEMCamera(center: marker.plane, zoom: zoom), animated: true)
        } else {
            surface.spread(marker)
        }
    }

    /// A point's icon pressed (or Space on its card, or VoiceOver), as on
    /// OEM's site: in one edit its type shows again if it was hidden (a
    /// route's far end, X6; OEM's `CB`) and it moves to its next state (not
    /// collected, next goal, collected, then not collected again); its card
    /// opens, or stays open and follows; the map goes to its floor (X9), an
    /// open ring it stands in staying open. While the progress takes no edits
    /// the card still opens and nothing else changes.
    private func advance(_ index: Int) {
        guard !isTransitioning, phase == .ready, let point = point(index), let release else { return }
        if progressEditable {
            let shown = shownTypes
            progress.edit { state in
                if !shown.contains(point.type) { state.setShown(shown.union([point.type]), in: release.types) }
                state.advance(point.id)
            }
        }
        if cardPoint != index { openCard(index) }
        // The 3D Map keeps its camera and floor (OEM's Layered preview).
        if !surface3D.isShown, point.floorID != surface.floorID, let floors = region?.floors, let floor = floors.firstIndex(where: { $0.id == point.floorID }) {
            setFloor(point.floorID, keepsRing: surface.spread?.members.contains(index) == true)
            floorStrip?.select(floor, notify: false)
            if let floorStrip, floorStrip.segments.indices.contains(floor) { floorArea?.reveal(floorStrip.segments[floor].layer.frame) }
        }
    }

    /// The area chip follows the pointer first, so the hover sees the
    /// overlays as they stand after the move (a marker under the chip is
    /// hovered only once the chip has gone). The opening takes no hover (its
    /// strip waits behind it); under a cover in the map's place the strip
    /// shows its chip and the covered map hovers nothing.
    override func handlePointerMoved(at point: CGPoint?) {
        guard phase == .ready, !isTransitioning, !gesture.isHeld, !introTakesInput else { return }
        updateAreaChip(at: point)
        let onDisc = point.flatMap { onMap($0) && !coverUp ? local($0) : nil }
        if overview.isShown { overview.hover(at: onDisc) } else if surface3D.isShown { surface3D.hover(at: onDisc) } else if showsFlat { surface.hover(at: onDisc) }
    }

    /// The wheel zooms at the pointer; over the floor strip or the open panel it scrolls them.
    override func handleScroll(at point: CGPoint, delta: CGPoint, event: NSEvent?) -> Bool {
        // During the opening the wheel over the disc only ends it, the data loaded or not; so it does
        // the build in the map's place.
        if introTakesInput, WorldMapCanvas.onMap(point) { skipIntro(); return true }
        if buildsInPlace, onMap(point) { endAnimation(); return true }
        if isFilterPanelOpen, let panel, panel.frame.contains(point), !gesture.isHeld {
            guard !isTransitioning else { return true }
            panel.scroll(by: delta.y)
            return true
        }
        if showsAreaStrip, let areaScroll, areaScroll.layer.frame.contains(point), !gesture.isHeld {
            guard !isTransitioning else { return true }
            areaScroll.scroll(by: delta.y)
            hideAreaChip()
            return true
        }
        if let floorArea, floorArea.layer.frame.contains(point), !gesture.isHeld {
            floorArea.scroll(by: delta.y)
            return true
        }
        // A waiting cover takes the wheel on the disc: no map zooms under it.
        if onCover(point) { return true }
        guard gesture.isHeld ? WorldMapCanvas.onMap(point) && phase == .ready : onMap(point) else { return false }
        resumeInput()
        if let factor = HUDMapGestures.wheelFactor(event, delta: delta) { zoom(at: local(point), factor: factor) }
        if HUDMapGestures.endsGesture(event) { gesture.release(commit: true) }
        return true
    }

    override func handleMagnify(at point: CGPoint, magnification: CGFloat) -> Bool {
        // During the opening a pinch over the disc only ends it; so it does the build in the map's place.
        if introTakesInput, WorldMapCanvas.onMap(point) { skipIntro(); return true }
        if buildsInPlace, onMap(point) { endAnimation(); return true }
        // A waiting cover takes it: no map zooms under it.
        if onCover(point) { return true }
        guard onMap(point) else { return false }
        resumeInput()
        if let factor = HUDMapGestures.pinchFactor(magnification) { zoom(at: local(point), factor: factor) }
        return true
    }

    /// A wheel or pinch step, held until input pauses: the shown map zooms
    /// at the pointer. A zoom keeps Follow on every map: while it is on, the
    /// 3D Map pivots on the player (owner decision 7), and so does the 2D map.
    private func zoom(at point: CGPoint, factor: Double) {
        if overview.isShown {
            overview.zoom(at: point, factor: factor)
        } else if surface3D.isShown {
            surface3D.zoom(at: point, factor: factor)
        } else if showsFlat {
            zoomFlat(at: point, factor: factor)
        } else {
            return
        }
        gesture.hold()
    }

    /// The 2D map's zoom: with Follow on and the player shown, about the
    /// arrow as drawn, which stays where it is on screen, and Follow's move
    /// still running goes on to centre it (as on the 3D Map); otherwise at
    /// `point`.
    private func zoomFlat(at point: CGPoint, factor: Double) {
        guard following, surface.zoomAboutPlayer(factor: factor) else { surface.zoom(at: point, factor: factor); return }
    }

    /// Esc closes the card, then the ring, then the panel, then (unhandled)
    /// the HUD. Space moves the open card's point to its next state. Arrows
    /// pan and + / − zoom (`HUDMapGestures.keyStep`); Q / E reach the region
    /// tabs; the two keys right of P (`[` / `]` on US) jump to the previous
    /// or next area, wrapping, while the area strip shows.
    override func handleKey(_ event: NSEvent) -> Bool {
        // During the opening every key only ends it (Esc too: the HUD stays open), the data loaded or not;
        // so does every key during the build in the map's place.
        if introTakesInput || buildsInPlace { endAnimation(); return true }
        guard phase == .ready, event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if event.keyCode == 53 {
            if cardPoint != nil { closeCard(); return true }
            if surface3D.isShown ? surface3D.closeSpread() : surface.closeSpread() { return true }
            if isFilterPanelOpen { closePanel(); return true }
            return false
        }
        if event.keyCode == OEMRules.Points.advanceKeyCode {
            // Space moves the open card's point on, as a click on its icon; a held key never spins it through its states.
            guard let cardPoint, !isTransitioning, !inputSuspended else { return false }
            if !event.isARepeat { advance(cardPoint) }
            return true
        }
        let keys = OEMRules.Subarea.self
        if event.keyCode == keys.previousKeyCode || event.keyCode == keys.nextKeyCode {
            // Only while the strip shows (the open filter panel hides it).
            guard showsAreaStrip, !jumpAreas.isEmpty, !isTransitioning, !inputSuspended else { return false }
            let count = jumpAreas.count, current = jumpAreas.firstIndex { $0.id == markedArea }
            jump(to: event.keyCode == keys.nextKeyCode ? ((current ?? -1) + 1) % count : ((current ?? count) - 1 + count) % count)
            return true
        }
        // Under a cover in the map's place the keys move no map: there is none to show yet.
        if coverUp { return false }
        if surface3D.isShown || overview.isShown, event.modifierFlags.contains(.shift), let turn = Self.keyTurn(event.keyCode) {
            // Shift and the arrows turn and tilt the 3D Map (a turn keeps Follow).
            resumeInput()
            if overview.isShown { overview.turn(yaw: turn.x, elevation: turn.y) } else { surface3D.turn(yaw: turn.x, elevation: turn.y) }
            gesture.hold()
            return true
        }
        let step = HUDMapGestures.keyStep(event.keyCode)
        // With the 3D Map chosen and nothing drawn yet, the keys move no map.
        if step != nil, !overview.isShown, !surface3D.isShown, !showsFlat { return false }
        switch step {
        case .pan(let pan)?:
            resumeInput()
            if overview.isShown {
                overview.pan(by: pan)
            } else {
                if surface3D.isShown { surface3D.pan(by: pan) } else { surface.pan(by: pan) }
                manualMove()
            }
            gesture.hold()
        case .zoom(let factor)?:
            resumeInput()
            gesture.release(commit: true)
            if overview.isShown {
                overview.zoom(at: OEMProjection.centre, factor: factor)
                overview.endGesture()
            } else if surface3D.isShown {
                surface3D.zoom(at: OEMProjection.centre, factor: factor)
                surface3D.endGesture()
            } else {
                zoomFlat(at: OEMProjection.centre, factor: factor)
                surface.endGesture()
            }
        case nil:
            return false
        }
        return true
    }

    /// Shift + Left and Right turn the 3D Map by `keyTurn` (as a drag that
    /// way would), Shift + Up and Down tilt it by `tiltStep`.
    private static func keyTurn(_ keyCode: UInt16) -> SIMD2<Float>? {
        let rules = OEMRules.Scene.self
        switch keyCode {
        case 123: return SIMD2(rules.keyTurn, 0)
        case 124: return SIMD2(-rules.keyTurn, 0)
        case 125: return SIMD2(0, rules.tiltStep)
        case 126: return SIMD2(0, -rules.tiltStep)
        default: return nil
        }
    }

    /// A wheel, pinch or key gesture ended: a pause or the wheel's end
    /// settles the camera; the HUD's close and a module leave leave it where it is.
    private func gestureEnded(commit: Bool) {
        if commit { settleCamera() }
        context.onInputStateChange?()
    }

    /// The shown map's camera rests.
    private func settleCamera() {
        if overview.isShown { overview.endGesture() } else if surface3D.isShown { surface3D.endGesture() } else { surface.endGesture() }
    }

    /// Grab and grabbing over the map, a pointing hand over a marker (the
    /// hover the last pointer move found, as Map's: no second hit test).
    override func cursor(at point: CGPoint?) -> NSCursor? {
        if surface.isDragging || surface3D.isDragging || overview.isDragging { return .closedHand }
        guard isActive, let point, onMap(point), !coverUp else { return nil }
        if overview.isShown { return overview.hovered != nil ? .pointingHand : .openHand }
        if surface3D.isShown { return surface3D.hovered != nil || surface3D.portal(at: local(point)) != nil ? .pointingHand : .openHand }
        guard showsFlat else { return nil }
        return surface.hovered != nil ? .pointingHand : .openHand
    }

    // MARK: VoiceOver

    private static let pointItem = "oem.point:", groupItem = "oem.group:"
    private static let rotationItem = "oem.map.rotation", tiltItem = "oem.map.tilt"

    /// The map's markers are drawn by the map rather than controls: the ones
    /// on the disc and clear of the page's overlays, nearest the centre first
    /// (at most `OEMRules.Points.accessibilityItems`), are buttons too. A
    /// single reads its type and state and moves to its next state; a group
    /// reads its type and count and zooms in or spreads, as their clicks.
    override var accessibilityItems: [HUDAccessibilityItem] {
        var items = super.accessibilityItems
        // The 3D Map's markers stay out of VoiceOver (the plan's section 10.6); its turn and tilt (the Overview's too) are two sliders.
        if isActive, !isTransitioning, phase == .ready, let camera = camera3D, let limits = overview.isShown ? overview.limits : surface3D.limits {
            let rules = OEMRules.Scene.self, frame = WorldMapCanvas.mapFrame
            let step = Double(rules.keyTurn) * 180 / .pi, tiltStep = Double(rules.tiltStep) * 180 / .pi
            let yaw = limits.yaw == nil ? Self.degrees(camera.yaw) : Double(camera.yaw) * 180 / .pi, tilt = Double(camera.elevation) * 180 / .pi
            let turn = limits.yaw.map { (Double($0.lowerBound) * 180 / .pi, Double($0.upperBound) * 180 / .pi) } ?? (0, 360 - step)
            items.append(HUDAccessibilityItem(id: Self.rotationItem, label: L10n.text("Map rotation", "地图旋转"),
                                              role: .slider(value: yaw, minimum: turn.0, maximum: turn.1, step: step, description: String(Int(yaw.rounded())) + "°"),
                                              rect: frame))
            items.append(HUDAccessibilityItem(id: Self.tiltItem, label: L10n.text("Map tilt", "地图倾斜"),
                                              role: .slider(value: tilt, minimum: Double(limits.elevation.lowerBound) * 180 / .pi,
                                                            maximum: Double(limits.elevation.upperBound) * 180 / .pi, step: tiltStep,
                                                            description: String(Int(tilt.rounded())) + "°"), rect: frame))
        }
        guard isActive, !isTransitioning, phase == .ready, showsFlat, !surface3D.isShown, !overview.isShown, let shown = surface.shown, let content = surface.content,
              let release else {
            return items
        }
        let origin = WorldMapCanvas.mapFrame.origin, centre = OEMProjection.centre, overlays = chromeRects
        var near: [(marker: OEMPointsPicture.Marker, at: CGPoint, distance: CGFloat)] = []
        for marker in shown.markers {
            let at = surface.surfacePoint(marker.plane), onPage = CGPoint(x: at.x + origin.x, y: at.y + origin.y)
            guard WorldMapCanvas.onMap(onPage), !overlays.contains(where: { $0.contains(onPage) }) else { continue }
            near.append((marker, onPage, hypot(at.x - centre.x, at.y - centre.y)))
        }
        near.sort { $0.distance < $1.distance }
        let locale = OEMLocale.requested(), state = progress.state
        for (marker, at, _) in near.prefix(OEMRules.Points.accessibilityItems) {
            guard let first = marker.members.first, content.points.indices.contains(first) else { continue }
            let name = release.typeName(marker.type, locale: locale), rect = OEMPointsPainter.hitBox(framed: marker.framed).offsetBy(dx: at.x, dy: at.y)
            if marker.members.count == 1 {
                let words = Self.statusText(state.state(of: content.points[first].id))
                items.append(HUDAccessibilityItem(id: Self.pointItem + String(first), label: name + ", " + words, role: .button, rect: rect))
            } else {
                let count = marker.members.count
                items.append(HUDAccessibilityItem(id: Self.groupItem + String(first), label: name + ", " + L10n.text("\(count) points", "\(count) 个点位"),
                                                  role: .button, rect: rect))
            }
        }
        return items
    }

    /// The camera of the 3D view that shows (the Overview's or the 3D Map's), nil on the 2D map.
    private var camera3D: OEMOrbitCamera? { overview.isShown ? overview.camera : surface3D.isShown ? surface3D.camera : nil }

    /// A turn in degrees, 0 to under 360.
    private static func degrees(_ yaw: Float) -> Double {
        let value = (Double(yaw) * 180 / .pi).truncatingRemainder(dividingBy: 360)
        return value < 0 ? value + 360 : value
    }

    /// VoiceOver's rotation and tilt sliders turn and tilt the 3D Map (about
    /// the disc's centre, or the player while Follow is on), or the Overview within OEM's turn.
    override func adjustAccessibilitySlider(_ id: String, value: Double) {
        // VoiceOver's use of a control ends the opening, then the control acts.
        if introTakesInput { skipIntro() }
        guard id == Self.rotationItem || id == Self.tiltItem, !isTransitioning, phase == .ready, let camera = camera3D, value.isFinite else {
            super.adjustAccessibilitySlider(id, value: value); return
        }
        resumeInput()
        let target = Float(value * .pi / 180)
        if overview.isShown {
            overview.turn(yaw: id == Self.rotationItem ? target - camera.yaw : 0, elevation: id == Self.tiltItem ? target - camera.elevation : 0)
            overview.endGesture()
            return
        }
        if id == Self.rotationItem {
            surface3D.turn(yaw: Float(remainder((value - Self.degrees(camera.yaw)) * .pi / 180, 2 * .pi)), elevation: 0)
        } else {
            surface3D.turn(yaw: 0, elevation: target - camera.elevation)
        }
        surface3D.endGesture()
    }

    /// A marker's item runs its click (on the marker the shown picture has for it now).
    override func performAccessibilityAction(_ id: String) {
        // VoiceOver's use of a control ends the opening, then the control acts.
        if introTakesInput { skipIntro() }
        let markers = showsFlat ? surface.shown?.markers ?? [] : []
        if id.hasPrefix(Self.pointItem), let index = Int(id.dropFirst(Self.pointItem.count)) {
            if markers.contains(where: { $0.members == [index] }) { advance(index) }
            return
        }
        if id.hasPrefix(Self.groupItem), let index = Int(id.dropFirst(Self.groupItem.count)) {
            guard !isTransitioning, phase == .ready, let marker = markers.first(where: { $0.members.count > 1 && $0.members.contains(index) }) else { return }
            clickGroup(marker)
            return
        }
        super.performAccessibilityAction(id)
    }
}

/// The point card's Collected tick, OEM's: the point's icon (at
/// `tickIconAlpha`, `tickIconInset` inside the box) in four corner brackets,
/// and a check the size of the icon's box (inside the brackets, and on the
/// light Theme inside the dark well). Not collected, the brackets and the
/// check are caption grey and the check stands behind the icon; collected,
/// the brackets take the accent's ink and the check comes in front at
/// `tickCheckScale` in the theme's yellow, over `HUDDuration.hover`. A press
/// collects or uncollects the point (the canvas edits the progress; the tick follows).
final class OEMPointTick: HUDControl {
    /// The point's icon (filled in place when it lands after the card opened).
    let icon = HUDLayer.plain("oem.tick.icon")
    /// OEM's icons are drawn for its dark map: on the light Theme's card they sit on the map's dark well, the check over it.
    private let well = HUDLayer.plain("oem.tick.well")
    private let brackets = HUDLayer.shape("oem.tick.brackets")
    private let check: HUDIconLayer
    private(set) var isCollected = false

    init(id: String, label: String, icon image: CGImage?, env: HUDDesignEnvironment) {
        let layout = OEMRules.Layout.self, side = layout.cardIcon, box = CGRect(x: 0, y: 0, width: side, height: side)
        let inner = box.insetBy(dx: layout.tickIconInset, dy: layout.tickIconInset)
        check = HUDIconLayer(.check, size: inner.width, color: HUDColor.caption)
        super.init(id: id, label: label, env: env)
        let path = CGMutablePath()
        for corner: HUDShape.Corners in [.topLeft, .topRight, .bottomLeft, .bottomRight] {
            path.addPath(HUDShape.cornerMark(box, length: layout.tickBracket, width: layout.tickLineWidth, corner: corner))
        }
        HUDMotion.perform {
            layer.bounds = box
            well.frame = inner
            well.backgroundColor = HUDColor.isLight ? WorldMapCanvas.well : nil
            icon.frame = inner
            icon.contents = image
            icon.contentsGravity = .resizeAspect
            icon.opacity = Float(layout.tickIconAlpha)
            brackets.frame = box
            brackets.path = path
            check.position = CGPoint(x: box.midX, y: box.midY)
            [well, check, icon, brackets].forEach(layer.addSublayer)
        }
        setTarget(box)
        render(animated: false)
    }

    func setCollected(_ collected: Bool, animated: Bool) {
        guard collected != isCollected else { return }
        isCollected = collected
        render(animated: animated)
    }

    private func render(animated: Bool) {
        let duration = animated ? HUDDuration.hover : 0, scale = isCollected ? OEMRules.Layout.tickCheckScale : 1
        HUDMotion.perform {
            check.color = isCollected ? HUDColor.yellow : HUDColor.caption
            // In front of the icon once collected; before, in its place between the well and the icon.
            check.zPosition = isCollected ? 1 : 0
        }
        HUDMotion.animate(brackets, "fillColor", to: isCollected ? HUDColor.accentInk : HUDColor.caption, duration: duration, timing: HUDEasing.ease, env: env)
        HUDMotion.animate(check, "transform", to: NSValue(caTransform3D: CATransform3DMakeScale(scale, scale, 1)), duration: duration, timing: HUDEasing.ease, env: env)
    }

    override func enabledChanged() { HUDMotion.perform { layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity } }
    override var accessibilityRole: HUDAccessibilityItem.Role? { .toggle(isCollected) }
}

/// What OEM's page showed when it last left (the HUD's close, a module
/// leave), so the next HUD's page opens exactly as it was left: the region,
/// each region's 2D camera and the 2D floor (and whether it was chosen there
/// since the 3D Map last handed over), the 3D Map's levels, views and floors, the
/// Overviews' views, the area mark, the open card, the open filter panel
/// with its scroll and its open cards, views chosen while the progress
/// takes no edits, and Follow. In memory only, with the progress
/// (`OEMProgressController.pageMemory`); quitting the app drops it
struct OEMPageMemory {
    /// The 2D map's floor in its region.
    struct Floor {
        let region: String
        let id: String
    }
    /// The open card's point, by its ID in its region.
    struct Card {
        let region: String
        let point: String
    }
    let regionID: String?
    let cameras: [String: OEMCamera]
    let floor: Floor?
    let flatFloorChosen: Bool
    let scenes: OEMSurface3D.Memory
    let overviews: [String: OEMOrbitCamera]
    let markedArea: String?
    /// The open filter panel's scroll (nil: the panel is closed).
    let panelOffset: CGFloat?
    let card: Card?
    let openSections: Set<String>?
    let sessionViews: [String: OEMMapView]
    let sessionOverviews: [String: Bool]
    /// Follow as it was left, and whether this run decided it already (D13 decides only the first showing).
    let following: Bool
    let followDecided: Bool
}

extension OEMLoader {
    /// No network, over a temporary folder that is never written (nothing
    /// downloads, so nothing is kept): hosts built without the app's own (the
    /// HUD's tests and previews) show the offline state.
    static func fixture() -> OEMLoader {
        OEMLoader(environment: OEMLoaderEnvironment(configuration: { .ephemeral },
            cacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("EndfieldHUD-OEM-Fixture-" + UUID().uuidString, isDirectory: true),
            allowsNetwork: false))
    }
}

extension OEMProgressController {
    /// A controller over an empty temporary folder, for hosts built without
    /// the app's own (the HUD's tests and previews), as `MapOperationController.fixture`.
    static func fixture() -> OEMProgressController {
        let folder = HUDFixtureFolder("OEMProgress")
        return OEMProgressController(loadStore: { try OEMProgressStore(directory: folder.url) })
    }
}
