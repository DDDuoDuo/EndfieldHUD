import AppKit
import QuartzCore

/// The OEM module: Open Endfield Map in the centre disc (MOD-17, PLAN.md
/// sections 1 and 2, D3 to D18). The map (`OEMSurface`) fills the disc like
/// Map's, dark in both themes (D17), and takes input only inside Map's input
/// circle; the 3D Map (`OEMSurface3D`) stands over it in the same disc while
/// the page shows it, its line in the empty line's place. Over them stand
/// the region tabs (Q / E), the floor strip on the right, the area strip on
/// the left (`[` / `]`), the Filter button and its panel at the lower left,
/// Follow (or the account line) and the region progress chips at the lower
/// right, the satellite switch in the header, the point card, and the credit
/// line along the lower rim. One state line stands in place of the map while
/// there is none to show (loading, nothing kept offline, an Intel Mac on
/// macOS 10.15 (D3), a manifest this build cannot read). Whatever stands over
/// the map takes presses, hover, the wheel and pinches before a marker under
/// it (`chromeRects`). While the 3D Map shows, the map's gestures move its
/// camera (a drag turns and tilts, Shift pans, Shift and the arrows turn and
/// tilt); only a pan is a manual move, so a turn, a tilt or a zoom keeps Follow.
///
/// A click on any point's icon moves the point to its next state, as on
/// OEM's site (not collected, next goal, collected, then not collected
/// again), and opens its card; the card's tick collects or uncollects it,
/// and Space and VoiceOver's marker items do what the click does.
///
/// The loader and the progress outlive each HUD (`OverlayController` owns
/// them); the canvas asks for the release when it is first shown. Regions,
/// floors, filters and the card change in place, never by a sub-page swap.
/// Whatever lands from a worker or the account (a release, a region's points,
/// a live position, a consent answer) while the page may be leaving (input
/// stopped at `suspendInput`: a module switch or the HUD's close; or a
/// sub-page swap in flight) is kept, and the next showing (`makeContent`,
/// `didActivate`) builds from it. Esc closes the point card, then a group's
/// ring, then the filter panel, then the HUD.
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
    /// The OEM role's card and live location; the host sets its OEM demand
    /// (`setOEMVisible`) and its Recording mode.
    let account: HypergryphAccountController
    let surface: OEMSurface
    /// The 3D Map, over the 2D map in the same disc; the page shows one of them.
    let surface3D: OEMSurface3D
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
    /// Regions whose points could not load (offline with nothing kept): a
    /// line says so over the map; the next showing of the region tries again.
    private var regionFailures: [String: OEMLoadError] = [:]
    /// Each region's camera when it was left, so coming back keeps the view.
    private var cameras: [String: OEMCamera] = [:]
    /// The page let go of its images after a module leave (`releaseRasterWorkingSet`).
    private var imagesRelease: DispatchWorkItem?

    // MARK: State: chrome

    /// Page content over the map, each group in its own host so it can be
    /// built again in place (a region, a floor, the account's card).
    private let floorHost = HUDLayer.plain("oem.floors"), areaHost = HUDLayer.plain("oem.areas"), lowerHost = HUDLayer.plain("oem.lower")
    private let emptyHost = HUDLayer.plain("oem.empty"), panelHost = HUDLayer.plain("oem.panel"), cardHost = HUDLayer.plain("oem.card")
    /// Over everything else: the area chip shows above the point card.
    private let chipHost = HUDLayer.plain("oem.chip")
    /// The hosts, each the whole box: their layers stand over the map one by one.
    private var hosts: [CALayer] { [floorHost, areaHost, lowerHost, emptyHost, panelHost, cardHost, chipHost] }
    private var regionTabs: HUDTabs?
    private var satelliteSwitch: HUDSegmentedControl?
    private var filterButton: HUDButton?
    private var floorStrip: HUDSegmentedControl?
    private var floorArea: HUDScrollArea?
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
    private(set) var progressChips: [HUDChip] = []
    /// "Map data needs an app update" over the lower-right column (Q19).
    private(set) var updateNotice: HUDChip?
    /// The open filter panel.
    private(set) var panel: OEMFilterPanel?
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
    /// The page's layer holding the map; every other layer of the page stands over it.
    private var well: CALayer?
    private(set) var isFilterPanelOpen = false
    /// The point whose card is open (an index into the region's points).
    private(set) var cardPoint: Int?

    // MARK: State: live position

    /// Follow keeps the player centred (D13): on when OEM opens while
    /// sharing, off on any manual move, on again with the button.
    private(set) var following = false
    /// Follow was chosen for this showing: from sharing once the progress
    /// has loaded, or by a manual move or the button. Until then the
    /// progress's first load chooses it.
    private var followDecided = false
    private var positionObserver: UUID?
    private var accountObserver: UUID?
    /// A position or account change that landed while input was stopped.
    private var positionPending = false
    private var accountPending = false
    /// The consent's POST runs (the share switch waits for it).
    private(set) var agreeing = false

    /// - decodesWebP: whether this Mac reads OEM's images (`OEMLoader.decodesWebP`); tests pass false for D3.
    /// - layerHooks: the 3D Map's loads and frames (tests); the app's read `loader.layers`.
    init(context: HUDDesignContext, loader: OEMLoader, progress: OEMProgressController, account: HypergryphAccountController,
         decodesWebP: Bool = OEMLoader.decodesWebP, layerHooks: OEMSurface3D.Hooks? = nil) {
        self.loader = loader
        self.progress = progress
        self.account = account
        surface = OEMSurface(env: context.env, loader: loader)
        surface3D = OEMSurface3D(hooks: layerHooks ?? .live(loader.layers), contentsScale: context.env.renderScale)
        phase = decodesWebP ? .loading : .unsupported
        super.init(module: .oem, context: context)
        gesture.onBegin = { [weak self] in self?.context.onLockParallax?() }
        gesture.onEnd = { [weak self] commit in self?.gestureEnded(commit: commit) }
        surface.onPicture = { [weak self] in self?.pictureLanded() }
        surface.onIconsLanded = { [weak self] in self?.iconsLanded() }
        surface3D.onStatusChange = { [weak self] in self?.layerStatusChanged() }
        surface3D.reducesMotion = { [env = context.env] in env.reducesMotion }
        surface3D.onOverlay = { [weak self] in self?.pictureLanded() }
        surface3D.onCameraSettled = { [weak self] in self?.cameraSettled3D() }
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
            for host in hosts { host.frame = CGRect(origin: .zero, size: HUDMetric.box) }
        }
        if progress.isLoaded { applyFilter() }
    }

    deinit {
        imagesRelease?.cancel()
        if let positionObserver { account.removePositionObserver(positionObserver) }
        if let accountObserver { account.removeObserver(accountObserver) }
    }

    /// The region tabs and the floor strip (tests).
    var regionTabsForTesting: HUDTabs? { regionTabs }
    var floorStripForTesting: HUDSegmentedControl? { floorStrip }
    var satelliteSwitchForTesting: HUDSegmentedControl? { satelliteSwitch }
    var areaStripForTesting: HUDSegmentedControl? { areaStrip }
    var areaChipForTesting: HUDChip? { areaChip }

    // MARK: HUDDiscMapContent

    /// The player's pulse ring while it shows (Map's gate).
    var pulseAnimationCount: Int { surface.pulseAnimationCount }

    /// Starts the release while the shell deploys; the rim fade is made
    /// ready, and the 3D Map's programs compile (once a run).
    func prepareForPresentation() {
        if discFade.contents == nil { HUDMotion.perform { discFade.contents = HUDCentreBackdrop.mask } }
        surface3D.prepare()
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
            self.surface.releaseImages()
            self.surface3D.releaseFrames()
        }
        imagesRelease = work
        DispatchQueue.main.asyncAfter(deadline: .now() + HUDModuleContent.transitionDuration, execute: work)
    }

    func refreshMotionPreference() { surface.refreshMotionPreference() }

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
        inputSuspended = false
        imagesRelease?.cancel(); imagesRelease = nil
        // D12: edits a failed write kept are written again when OEM shows.
        progress.retryPendingSaves()
        requestRelease()
        refresh()
        prepareForPresentation()
        showRegionIfNeeded()
        surface.activate()
        if surface3D.isShown { surface3D.activate() }
        // Place names that landed while the page was away, then the UI language's.
        applyPlaces()
        refreshPlaces()
        // D13: Follow is on when OEM opens while sharing (the progress's first load decides it when it lands later).
        syncSharing()
        followDecided = progress.isLoaded
        following = isSharing
        applyFollowLook()
        if accountPending { accountPending = false; accountChanged() }
        positionPending = false
        applyPosition(animated: false)
        // The card and the panel follow a progress that changed while the page was away (a failed write, a retry).
        if let cardPoint { refreshCard(cardPoint, animated: false) }
        syncPanel(counts: true)
    }

    override func didDeactivate() {
        gesture.release(commit: false)
        if let regionID, surface.region?.id == regionID { cameras[regionID] = surface.camera }
        surface.deactivate()
        surface3D.deactivate()
        cameraUnsettled = false
        progress.flush()
    }

    override func willLeave() { didDeactivate() }

    /// The HUD's close, a module leave and a sub-page swap end the map's own
    /// input: a press and a held gesture end where the camera is, a move in
    /// flight lands, and no tile, paint or name work installs into the leaving page.
    override func suspendInput() {
        inputSuspended = true
        hideAreaChip()
        let ended = [gesture.release(commit: false), surface.cancelDrag(), surface3D.cancelDrag()]
        if ended.contains(true) { cameraUnsettled = true }
        if surface.isActive { surface.deactivate() }
        surface3D.deactivate()
        super.suspendInput()
    }

    /// Input came back without a deactivation (the page was not leaving).
    private func resumeInput() {
        guard inputSuspended, isActive, !isTransitioning else { return }
        inputSuspended = false
        surface.activate()
        if surface3D.isShown { surface3D.activate() }
        if cameraUnsettled { cameraUnsettled = false; settleCamera() }
        if positionPending { positionPending = false; applyPosition(animated: false) }
    }

    /// `navigate` stops input too; the page it installs (now, or when the
    /// swap lands from the latest state) is not leaving.
    override func navigate(dx: CGFloat, dy: CGFloat = 0) {
        super.navigate(dx: dx, dy: dy)
        inputSuspended = false
        if isActive {
            surface.activate()
            if surface3D.isShown { surface3D.activate() }
        }
    }

    /// The map sets its own scales.
    override func renderScaleChanged() {
        surface.setContentsScale(env.renderScale)
        surface3D.setContentsScale(env.renderScale)
        super.renderScaleChanged()
    }

    /// Recording mode hides the player marker and freezes Follow; the host
    /// stops the reads (`setRecordingMode`). Nothing else on the page is private.
    override func recordingModeChanged() {
        guard renderedLanguage != nil else { return }
        if context.recordingMode { surface.setPlayer(nil, online: false, animated: false) } else { positionChanged() }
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
                  shown.manifest.releaseId == release.manifest.releaseId else { return }
            // Kept always; drawn only on a page that is not leaving (the next showing draws it).
            self.release = shown.with(places: places)
            guard !self.inputSuspended, !self.isTransitioning, self.isActive else { return }
            self.applyPlaces()
        }
    }

    /// The map's names follow the release's place names.
    private func applyPlaces() {
        guard let places = release?.places, surface.placesLocale != places.locale else { return }
        surface.setPlaces(places)
        surface3D.setPlaces(places)
        if let region, let manifest = release?.manifest { surface3D.setRegion(region, locale: manifest.locale(for: OEMLocale.requested())) }
    }

    // MARK: Regions

    private var region: OEMRegion? { regionID.flatMap { release?.manifest.region($0) } }

    /// The surface shows the chosen region and its points once they are here,
    /// and never before the saved filters have loaded (a failed load counts:
    /// it loads the defaults), so hidden types never flash on the map.
    private func showRegionIfNeeded() {
        guard phase == .ready, progress.isLoaded, let release, let region else { return }
        if surface.region?.id != region.id {
            surface.show(region: region, types: release.types, places: release.places, camera: cameras[region.id])
            surface3D.setRegion(region, locale: release.manifest.locale(for: OEMLocale.requested()))
            surface3D.setPlaces(release.places)
            surface3D.setContent(nil, types: release.types)
            applyFilter()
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
            if self.isFilterPanelOpen { self.reloadPanel(offset: 0) }
        }
    }

    /// The region's points and names landed: both maps show them.
    private func setContent(_ content: OEMRegionContent) {
        surface.setContent(content)
        if let release { surface3D.setContent(content, types: release.types) }
    }

    /// A region tab: the tab bar already shows the choice, and the region's
    /// content follows in place. Choosing a region is a manual move (Follow off).
    private func selectRegion(at index: Int) {
        guard !isTransitioning, !inputSuspended, let regions = release?.manifest.regions, regions.indices.contains(index) else { return }
        manualMove()
        switchRegion(to: regions[index].id)
    }

    private func switchRegion(to id: String) {
        guard id != regionID else { return }
        if let regionID, surface.region?.id == regionID { cameras[regionID] = surface.camera }
        regionID = id
        closeCard()
        collectedCounts = [:]
        markedArea = nil
        showRegionIfNeeded()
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
        renderedState = currentState
        // The map stays dark in either Theme (D17): the header's text keeps the dark Theme's colours.
        header.staysOnDark = true
        satelliteSwitch = phase == .ready ? makeSatelliteSwitch() : nil
        // OEM's own name is the crumb and the title in every language (D10).
        header.configure(crumbs: ["OPEN ENDFIELD MAP"], code: "MOD-17", title: HUDModuleTitle("OEM", "OEM"),
                         counter: counterText, showsBack: false, actions: satelliteSwitch.map { [$0] } ?? [])
        let well = HUDLayer.plain("oem.well")
        HUDMotion.perform {
            well.frame = CGRect(origin: .zero, size: HUDMetric.box)
            well.addSublayer(disc)
            page.layer.addSublayer(well)
        }
        self.well = well
        page.stagger(well)
        regionTabs = nil; filterButton = nil; isFilterPanelOpen = isFilterPanelOpen && phase == .ready
        guard phase == .ready, let manifest = release?.manifest else {
            hosts.forEach { host in HUDMotion.perform { host.removeFromSuperlayer() } }
            buildState(page)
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
        if let scrim = WorldMapSurface.headerScrim(bottom: HUDMetric.headerHeight + tabs.layer.bounds.height - WorldMapCanvas.mapFrame.minY,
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
        let credit = makeCredit(manifest, locale: locale)
        HUDMotion.perform {
            [floorHost, areaHost, lowerHost].forEach(page.layer.addSublayer)
            page.layer.addSublayer(filter.layer)
            page.layer.addSublayer(credit.layer)
            [emptyHost, panelHost, cardHost, chipHost].forEach(page.layer.addSublayer)
        }
        [floorHost, areaHost, filter.layer, lowerHost, credit.layer].forEach(page.stagger)
        if let satelliteSwitch { page.add(satelliteSwitch.segments) }
        page.add(tabs.controls)
        buildRegionChrome(on: page)
        // A Theme or language rebuild keeps the panel's scroll position.
        if isFilterPanelOpen { buildPanel(offset: panel?.offset ?? 0) }
        if let cardPoint { buildCard(cardPoint) }
        syncControls(page)
    }

    /// The one line shown in place of the map.
    private func buildState(_ page: HUDDesignPage) {
        let title: String, detail: String?
        switch phase {
        case .loading, .ready:
            title = L10n.text("Loading…", "正在载入…"); detail = nil
        case .unavailable:
            title = L10n.text("Unavailable", "不可用")
            detail = L10n.text("Connect to the internet to download the map", "连接网络以下载地图")
        case .unsupported:
            title = L10n.text("Unavailable", "不可用")
            detail = L10n.text("OEM requires macOS 11 or later", "OEM 需要 macOS 11 或更新版本")
        case .updateNeeded:
            title = L10n.text("Unavailable", "不可用")
            detail = L10n.text("Map data needs an app update", "地图数据需要新版应用")
        }
        let state = HUDEmptyState.make(title: title.uppercased(), subtitle: detail, env: env)
        HUDMotion.perform {
            state.frame.origin = CGPoint(x: 0, y: HUDMetric.headerHeight + (HUDMetric.bodyHeight - state.bounds.height) / 2)
            page.layer.addSublayer(state)
        }
        page.stagger(state)
    }

    /// The switch between OEM's map and its satellite view, with OEM's layer
    /// and globe icons, where the region has the view. Satellite shows on
    /// the main floor only, so pressing it on another floor goes to the main
    /// floor (OEM's way); Map, pressed again while another floor shows it,
    /// turns the satellite choice off.
    private func makeSatelliteSwitch() -> HUDSegmentedControl? {
        guard let region, region.satellite != nil else { return nil }
        let control = HUDSegmentedControl(id: "oem.satellite", label: L10n.text("Satellite", "卫星"),
                                          options: [L10n.text("Map", "地图"), L10n.text("Satellite", "卫星")], icons: [.oemLayer, .oemSatellite],
                                          selectedIndex: surface.showsSatellite ? 1 : 0, width: OEMRules.Layout.satelliteWidth, fitsLabels: true,
                                          staysOnDark: true, env: env)
        control.onChange = { [weak self] index in self?.setSatellite(index == 1) }
        control.onReselect = { [weak self] index in if index == 0 { self?.setSatellite(false) } }
        return control
    }

    /// The credit line along the lower rim, OEM's map data in OEM's own
    /// name (HYPERGRYPH's game imagery is credited in CREDITS.md): a dark
    /// chip, legible over bright images and markers.
    private func makeCredit(_ manifest: OEMManifest, locale: String) -> HUDChip {
        let brand = manifest.controls?[locale]?.brandName ?? manifest.controls?[OEMRules.Channel.fallbackLocale]?.brandName
            ?? OEMRules.Channel.brandName
        let chip = HUDChip(L10n.text("Map data \(OEMText.display(brand))", "地图数据 \(OEMText.display(brand))"), variant: .dark, env: env)
        let size = chip.layer.bounds.size
        HUDMotion.perform {
            chip.layer.frame.origin = CGPoint(x: ((HUDMetric.box.width - size.width) / 2).rounded(), y: OEMRules.Layout.creditCentreY - size.height / 2)
        }
        return chip
    }

    /// The region's own chrome, in place: the floor strip, the satellite
    /// switch, the lower-right column and the filters' line. No page is built
    /// (a region change stays within the level-change budget).
    private func buildRegionChrome(on target: HUDDesignPage? = nil) {
        guard phase == .ready else { return }
        let page = target ?? self.page
        buildFloorStrip()
        buildAreaStrip()
        if target == nil {
            // The header's switch follows the region (its text is unchanged).
            let next = makeSatelliteSwitch()
            satelliteSwitch.map { old in old.segments.forEach { page.remove($0) } }
            satelliteSwitch = next
            header.configure(crumbs: ["OPEN ENDFIELD MAP"], code: "MOD-17", title: HUDModuleTitle("OEM", "OEM"),
                             counter: counterText, showsBack: false, actions: next.map { [$0] } ?? [])
            if let next { page.add(next.segments) }
        }
        buildLowerRight()
        refreshEmptyLine()
        if target == nil { syncControls(page) }
    }

    /// The vertical floor strip (top to bottom as OEM lists the floors); it
    /// scrolls when the region has more floors than fit (Wuling's 11).
    private func buildFloorStrip() {
        HUDMotion.perform { floorHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        floorStrip = nil; floorArea = nil
        guard let region, region.floors.count > 1 else { return }
        let frame = OEMRules.Layout.floorStrip
        let strip = HUDSegmentedControl(id: "oem.floor", label: L10n.text("Floor", "楼层"), options: region.floors.map(\.id),
                                        selectedIndex: region.floors.firstIndex { $0.id == surface.floorID } ?? 0, width: frame.width,
                                        staysOnDark: true, vertical: true, env: env)
        strip.onChange = { [weak self, weak strip] index in
            guard let self, let floors = self.region?.floors, floors.indices.contains(index) else { return }
            self.setFloor(floors[index].id)
            strip?.select(floors.firstIndex { $0.id == self.surface.floorID } ?? index, notify: false)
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
        floorStrip = strip; floorArea = area
    }

    /// The area strip on the left, the floor strip's mirror: OEM's short
    /// names (VoiceOver reads the full ones); it scrolls past `floorRows`
    /// (Wuling's 12). Regions with one area have none (OEM's rule). Hidden
    /// while the filter panel covers it.
    private func buildAreaStrip() {
        hideAreaChip()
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
            areaHost.isHidden = isFilterPanelOpen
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
    /// Floor and satellite stay as they are.
    private func jump(to index: Int) {
        guard !isTransitioning, !inputSuspended, phase == .ready, let region, jumpAreas.indices.contains(index),
              let centre = region.centre(of: jumpAreas[index]) else { return }
        let area = jumpAreas[index]
        closeCard()
        surface.closeSpread()
        gesture.release(commit: false)
        manualMove()
        surface.setCamera(OEMCamera(center: centre, zoom: OEMRules.Subarea.zoom), animated: true)
        surface.flashOutline(surface.areaRings(area))
        markedArea = area.id
        if let areaStrip {
            areaStrip.select(index, notify: false)
            areaScroll?.reveal(areaStrip.segments[index].layer.frame)
        }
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
        HUDMotion.perform {
            chip.layer.frame.origin = CGPoint(x: areaScroll.layer.frame.maxX + HUDMetric.rowGap,
                                              y: areaScroll.layer.frame.minY + segment.midY - areaScroll.offset - size.height / 2)
            chip.layer.isHidden = false
            if chip.layer.superlayer !== chipHost { chipHost.addSublayer(chip.layer) }
        }
        if areaChip == nil { env.applyScale(to: chip.layer); areaChip = chip }
    }

    private func hideAreaChip() {
        guard let areaChip, !areaChip.layer.isHidden else { return }
        HUDMotion.perform { areaChip.layer.isHidden = true }
    }

    /// The lower-right column: the region progress chips, and Follow (or the
    /// account line when SKPORT / Skland has no Endfield role); over
    /// them, while OEM's data needs an app update (Q19), a note saying so.
    private func buildLowerRight() {
        HUDMotion.perform { lowerHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        lowerControls = []; followButton = nil; accountLine = nil; progressChips = []; updateNotice = nil
        let layout = OEMRules.Layout.self
        if let counts = regionCounts {
            var right = layout.lowerRight
            let chips = [(L10n.text("Puzzles", "谜题"), counts.puzzles), (L10n.text("Chests", "宝箱"), counts.chests),
                         (L10n.text("Pieces", "碎片"), counts.pieces), (L10n.text("Black boxes", "黑匣子"), counts.blackboxes)]
                .reversed().map { HUDChip($0.0 + " " + String($0.1), variant: .dark, env: env) }
            HUDMotion.perform {
                for chip in chips {
                    right -= chip.layer.bounds.width
                    chip.layer.frame.origin = CGPoint(x: right, y: layout.chipsTop)
                    // The open filter panel covers the column's left part: the chips wait under it.
                    chip.layer.isHidden = isFilterPanelOpen
                    lowerHost.addSublayer(chip.layer)
                    right -= MapOperationMetric.Location.chipGap
                }
            }
            progressChips = chips.reversed()
        }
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
            HUDMotion.perform {
                line.layer.frame.origin = CGPoint(x: layout.lowerRight - size.width, y: layout.followTop + (HUDButton.Size.small.height - size.height) / 2)
                lowerHost.addSublayer(line.layer)
            }
            accountLine = line
        }
        buildUpdateNotice()
        env.applyScale(to: lowerHost)
    }

    /// "Map data needs an app update" while the map shows the last release
    /// this build reads: a dark chip, right-aligned one row over the column
    /// (over the progress chips, else over Follow or the account line); the
    /// open filter panel covers it, as the chips.
    private func buildUpdateNotice() {
        guard release?.updateNeeded == true else { return }
        let layout = OEMRules.Layout.self, row = layout.followTop - layout.chipsTop
        let notice = HUDChip(L10n.text("Map data needs an app update", "地图数据需要新版应用"), variant: .dark, env: env)
        let size = notice.layer.bounds.size
        HUDMotion.perform {
            notice.layer.frame.origin = CGPoint(x: layout.lowerRight - size.width, y: progressChips.isEmpty ? layout.chipsTop : layout.chipsTop - row)
            notice.layer.isHidden = isFilterPanelOpen
            lowerHost.addSublayer(notice.layer)
        }
        updateNotice = notice
    }

    /// Follow sized to its title, right-aligned in the lower-right column
    /// (`restyle` keeps a button's centre and never narrows it).
    private func placeFollowButton(_ button: HUDButton) {
        let layout = OEMRules.Layout.self
        button.place(at: .zero)
        HUDMotion.perform { button.layer.frame.origin = CGPoint(x: layout.lowerRight - button.layer.bounds.width, y: layout.followTop) }
    }

    /// The four counts of the shown region on the OEM role's card: its
    /// levels' counts summed (levels map to regions by `OEMLevelTable`);
    /// nil while the card carries none for it.
    private var regionCounts: (puzzles: Int, chests: Int, pieces: Int, blackboxes: Int)? {
        guard account.record.linked, let regionID, let domains = account.oemSnapshot?.domains else { return nil }
        return OEMRegionCounts.counts(domains, regionID: regionID).map { ($0.puzzles, $0.chests, $0.pieces, $0.blackboxes) }
    }

    /// The line at the disc's centre while the filters hide every point of
    /// a region that has some, or while the region's points could not load
    /// (nothing kept offline). The open filter panel shows both in its grid.
    /// The 3D Map's status changed: its line follows, unless the page may be
    /// leaving (the next showing builds it).
    private func layerStatusChanged() {
        guard renderedLanguage != nil, !inputSuspended, !isTransitioning, isActive else { return }
        refreshEmptyLine()
    }

    private func refreshEmptyLine() {
        HUDMotion.perform { emptyHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        guard !isFilterPanelOpen else { return }
        let message: String
        if surface3D.isShown, let line = surface3D.status.line {
            message = line
        } else if surface.content == nil, let regionID, let failure = regionFailures[regionID] {
            message = failure == .updateNeeded ? L10n.text("Map data needs an app update", "地图数据需要新版应用")
                : L10n.text("Connect to the internet to download the map", "连接网络以下载地图")
        } else {
            guard let content = surface.content, !content.points.isEmpty, let shown = surface.shown, shown.revision >= 0,
                  shown.filteredCount == 0 else { return }
            message = L10n.text("The filters hide every point", "筛选已隐藏全部点位")
        }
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
    /// tabs, the floor strip, Filter, the lower-right column, the panel, the
    /// card; and the areas that take their own presses.
    private func syncControls(_ page: HUDDesignPage) {
        var mapControls: [HUDControl] = []
        if let floorStrip { mapControls += floorStrip.segments }
        if let areaStrip, showsAreaStrip { mapControls += areaStrip.segments }
        if let filterButton { mapControls.append(filterButton) }
        mapControls += lowerControls + panelControls + cardControls
        for control in page.controls where control.id.hasPrefix("oem.") && !(regionTabs?.controls.contains { $0 === control } ?? false)
            && !(satelliteSwitch?.segments.contains { $0 === control } ?? false) {
            page.remove(control)
        }
        page.add(mapControls)
        refreshRouter()
    }

    /// Every layer drawn over the map, in box px (the owner's layer rule:
    /// it takes presses, hover, the wheel and pinches before any marker
    /// under it): the header with the region tabs, each shown layer the page
    /// stacks over the map's well (Filter, the credit line), and each shown
    /// layer of the hosts (the strips, the area chip, the lower-right column,
    /// the empty line, the panel, the card). Read from the layers at every
    /// use, so an overlay added later is covered without being listed, and a
    /// frame changed in place (a restyled button) is never stale.
    private var chromeRects: [CGRect] {
        guard phase == .ready else { return [] }
        var rects = [CGRect(x: 0, y: 0, width: HUDMetric.box.width, height: HUDMetric.headerHeight + (regionTabs?.layer.bounds.height ?? 0))]
        let pageLayer = page.layer, hosts = self.hosts
        for layer in pageLayer.sublayers ?? [] where layer !== well && layer.isVisible(in: pageLayer) {
            guard hosts.contains(where: { $0 === layer }) else { rects.append(layer.frame); continue }
            // A host fills the box at its origin: its layers' frames are box px.
            rects += (layer.sublayers ?? []).filter { $0.isVisible(in: pageLayer) }.map(\.frame)
        }
        return rects
    }

    // MARK: Floors and satellite

    /// Another floor: its images over the dimmed main floor; points on other
    /// floors turn grey. The satellite view shows on the main floor only: the
    /// switch shows Map elsewhere.
    private func setFloor(_ id: String, keepsRing: Bool = false) {
        guard !isTransitioning, phase == .ready else { return }
        surface.setFloor(id, keepsRing: keepsRing)
        satelliteSwitch?.select(surface.showsSatellite ? 1 : 0, notify: false)
    }

    /// Satellite on another floor goes to the main floor first (OEM).
    private func setSatellite(_ on: Bool) {
        guard !isTransitioning, phase == .ready, let region else { return }
        if on, surface.floorID != region.mainFloor.id {
            surface.setFloor(region.mainFloor.id)
            if let index = region.floors.firstIndex(where: { $0.id == region.mainFloor.id }) { floorStrip?.select(index, notify: false) }
        }
        surface.setSatellite(on)
        satelliteSwitch?.select(surface.showsSatellite ? 1 : 0, notify: false)
    }

    // MARK: Filter panel

    private func toggleFilterPanel() {
        guard !isTransitioning, phase == .ready else { return }
        if isFilterPanelOpen { closePanel() } else { openPanel() }
    }

    /// The panel and the card share the disc's left side: each one closes
    /// the other. An open ring closes too (the panel would cover it).
    private func openPanel() {
        if cardPoint != nil { closeCard() }
        surface.closeSpread()
        isFilterPanelOpen = true
        restyleFilterButton()
        buildPanel(offset: 0)
        panelChanged()
    }

    func closePanel() {
        guard isFilterPanelOpen else { return }
        isFilterPanelOpen = false
        restyleFilterButton()
        HUDMotion.perform { panelHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        panelControls.forEach { $0.clearInteractionState() }
        panelControls = []; panel = nil
        panelChanged()
    }

    /// Filter's look follows the panel, at its own left edge (`restyle`
    /// keeps a button's centre and never narrows it).
    private func restyleFilterButton() {
        filterButton?.restyle(kind: isFilterPanelOpen ? .primary : .secondary, title: L10n.text("FILTERS", "筛选"))
        filterButton?.place(at: OEMRules.Layout.filterButton)
    }

    /// The panel opened or closed: the progress chips under it hide, the
    /// filters' line goes, and the controls follow.
    private func panelChanged() {
        HUDMotion.perform {
            progressChips.forEach { $0.layer.isHidden = isFilterPanelOpen }
            updateNotice?.layer.isHidden = isFilterPanelOpen
            // The panel covers the area strip: it hides while the panel is open.
            areaHost.isHidden = isFilterPanelOpen
        }
        hideAreaChip()
        refreshEmptyLine()
        syncControls(page)
    }

    /// The panel's state from the progress, the account and the region's points.
    private var panelModel: OEMFilterPanel.Model {
        let state = progress.state, locale = OEMLocale.requested()
        var sections: [OEMFilterPanel.Section] = [], message: String?
        if let content = surface.content, let release {
            sections = OEMFilterPanel.sections(content, release: release, locale: locale)
        } else if let regionID, let failure = regionFailures[regionID] {
            message = failure == .updateNeeded ? L10n.text("Map data needs an app update", "地图数据需要新版应用")
                : L10n.text("Connect to the internet to download the map", "连接网络以下载地图")
        } else {
            message = L10n.text("Loading…", "正在载入…")
        }
        return OEMFilterPanel.Model(sections: sections, message: message, open: currentOpenSections, shown: shownTypes, editable: progressEditable,
                                    display: state.display, hidesCollected: state.hidesCollected, sharing: isSharing, canShare: canShare)
    }

    private var currentOpenSections: Set<String> { openSections ?? Set(progress.state.openSections ?? []) }

    /// The types the filters show, among the release's.
    private var shownTypes: Set<String> { release.map { progress.state.shown(in: $0.types) } ?? [] }

    /// The filter panel (it follows Theme), scrolled to `offset`.
    private func buildPanel(offset: CGFloat) {
        HUDMotion.perform { panelHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        panelControls.forEach { $0.clearInteractionState() }
        let locale = OEMLocale.requested()
        let built = OEMFilterPanel(
            model: panelModel, offset: offset,
            names: { [weak self] key in self?.release?.typeName(key, locale: locale) ?? OEMText.display(key) },
            totals: { [weak self] key in self?.surface.content?.totals[key] ?? 0 },
            collected: { [weak self] key in self?.collectedCount(key) ?? 0 },
            icon: { [weak self] key in self?.release?.types[key].flatMap { self?.surface.icon($0.icon) } }, env: env)
        built.onToggleType = { [weak self] key in self?.toggleType(key) }
        built.onSetSection = { [weak self] sub, shown in self?.setSection(sub, shown: shown) }
        built.onToggleOpen = { [weak self] sub in self?.toggleOpen(sub) }
        built.onSetDisplay = { [weak self] display in self?.setDisplay(display) }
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
        panel.sync(shown: shownTypes, editable: progressEditable, display: progress.state.display, hidesCollected: progress.state.hidesCollected,
                   sharing: isSharing, canShare: canShare, counts: counts)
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

    /// A card's eye: every type of the card in this region shows, or hides.
    private func setSection(_ sub: String, shown on: Bool) {
        guard !isTransitioning, phase == .ready, let release, let types = surface.content?.sections[sub] else { return }
        var shown = shownTypes
        if on { shown.formUnion(types) } else { shown.subtract(types) }
        if !progress.edit({ $0.setShown(shown, in: release.types) }) { applyFilter(); syncPanel() }
    }

    /// A card's header opens or closes it (remembered between launches,
    /// Q13); an opened card scrolls into view with its first row.
    private func toggleOpen(_ sub: String) {
        guard !isTransitioning, phase == .ready, let panel else { return }
        var open = currentOpenSections
        let opens = !open.contains(sub)
        if opens { open.insert(sub) } else { open.remove(sub) }
        openSections = open
        if progressEditable { progress.edit { $0.setOpen(sub, opens) } }
        panel.reload(panelModel, offset: panel.offset)
        if opens { panel.reveal(sub) }
    }

    /// The Archives card's OEM Intel Hub, in the browser (as Open in OEM, D15).
    private func openIntelHub() {
        guard !isTransitioning, phase == .ready, let url = URL(string: OEMRules.Channel.pointLinkBase + OEMRules.Panel.intelHubPath) else { return }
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
        surface.setBorders(state.display.showsBorders)
        surface.setShowsNames(state.display.showsNames)
        surface3D.setFilter(surface.filter)
        surface3D.setShowsNames(state.display.showsNames)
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
        if surface.region == nil, phase == .ready, progress.isLoaded, isActive, !inputSuspended, !isTransitioning {
            showRegionIfNeeded()
            applyPosition(animated: false)
        }
        // D13: a progress that loaded after OEM opened decides Follow, unless a manual move did first.
        if !followDecided, progress.isLoaded, isActive, !inputSuspended, !isTransitioning {
            followDecided = true
            if isSharing { setFollowing(true); applyPosition(animated: false) }
        }
        guard renderedLanguage != nil, !inputSuspended, !isTransitioning, phase == .ready else { return }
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
    private func openCard(_ index: Int) {
        guard !isTransitioning, let point = point(index) else { return }
        if isFilterPanelOpen { closePanel() }
        cardPoint = index
        cardEnds = routeEnds(of: point)
        surface.select(index)
        surface3D.select(index)
        applyFilter()
        buildCard(index)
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
        guard !surface3D.isShown, let ring = ringFrame(around: index), let card = cardHost.sublayers?.first?.frame,
              ring.intersects(card.insetBy(dx: -HUDMetric.rowGap, dy: -HUDMetric.rowGap)) else { return }
        let shift = card.midX > ring.midX ? card.minX - HUDMetric.rowGap - ring.maxX : card.maxX + HUDMetric.rowGap - ring.minX
        let camera = surface.camera, k = surface.scale
        surface.setCamera(OEMCamera(center: CGPoint(x: camera.center.x - shift / k, y: camera.center.y), zoom: camera.zoom), animated: true)
    }

    /// The point card's frame on the page (tests).
    var cardFrame: CGRect? { cardHost.sublayers?.first?.frame }
    /// The open card's tick and status line (tests and previews).
    var cardTickForTesting: OEMPointTick? { cardState?.tick }
    var cardStatusForTesting: String? { cardState?.status.text }

    func closeCard() {
        guard cardPoint != nil else { return }
        cardPoint = nil
        surface.select(nil)
        surface3D.select(nil)
        if !cardEnds.isEmpty { cardEnds = []; applyFilter() }
        HUDMotion.perform { cardHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        cardControls.forEach { $0.clearInteractionState() }
        cardControls = []; cardState = nil; cardIcon = nil
        syncControls(page)
    }

    /// The card follows Theme: OEM's tick (the point's icon in corner
    /// brackets), the type's name, its category and floor, its area, the
    /// point's state, the type's collected / total in the region and in the
    /// area (OEM's 主区域 and 子区域, X8), and Open in OEM (D12, D15).
    private func buildCard(_ index: Int) {
        HUDMotion.perform { cardHost.sublayers?.forEach { $0.removeFromSuperlayer() } }
        cardControls = []; cardState = nil; cardIcon = nil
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
        let titleLines = HUDText.width(name, titleStyle) * HUDMetric.denseRowSublabelMinimumScale <= textWidth ? 1
            : max(1, HUDText.lines(HUDText.attributed([HUDText.Run(name, titleStyle)], language: HUDTextLanguage.tag()), width: textWidth,
                                   maximumLines: layout.cardTitleLines, truncate: true).count)
        if titleLines == 1 { title.minimumScale = HUDMetric.denseRowSublabelMinimumScale } else { title.maximumLines = titleLines }
        // The floor the shown map puts it on (on the 3D Map, its 3D tier).
        let floorID = surface3D.isShown ? surface3D.tier(of: index).map(OEMFloorID.from(tier:)) ?? point.floorID : point.floorID
        let floor = L10n.text("Floor \(floorID)", "楼层 \(floorID)")
        let category = type.map { release.categoryName($0.sub, locale: requested) }
        let detail = HUDTextLayer(([category, floor].compactMap { $0 }).joined(separator: " / "), style: detailStyle)
        let area = region.subregions.first { $0.id == point.subregion }?.name(locale: locale).map { HUDTextLayer($0, style: detailStyle) }
        // The counts shrink a little before they are cut (a long word, a four-digit total).
        let status = HUDTextLayer("", style: detailStyle), regionCount = HUDTextLayer("", style: detailStyle), areaCount = HUDTextLayer("", style: detailStyle)
        [regionCount, areaCount].forEach { $0.minimumScale = HUDMetric.denseRowSublabelMinimumScale }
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
        cardState = CardState(tick: tick, status: status, readout: readout, regionCount: regionCount, areaCount: areaCount)
        cardIcon = type.map { (tick.icon, $0.icon) }
        cardControls = [tick, readout, open]
        refreshCard(index, animated: false)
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
        // The account's own cadence (D5), in whole seconds.
        let seconds = String(Int(HypergryphAccountController.positionInterval.rounded()))
        let request = HUDConfirmRequest(
            id: "oem.share", title: L10n.text("Share live location", "共享实时位置"),
            message: L10n.text("EndfieldHUD will accept SKPORT's map location policy for this game role and read your position every \(seconds) seconds while OEM is open. Your position is never saved. EndfieldHUD cannot withdraw the policy on your account; turn sharing off here at any time",
                               "EndfieldHUD 将为此游戏角色接受森空岛 / SKPORT 的地图位置政策，并在 OEM 打开时每 \(seconds) 秒读取一次你的位置。你的位置不会被保存。EndfieldHUD 无法撤回你账号上的该政策；你可随时在此关闭共享"),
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
        if !on { surface.setPlayer(nil, online: false, animated: false) }
    }

    /// Follow's button: on (it glides to the player); while nothing is shared it asks for sharing first.
    private func followPressed() {
        guard !isTransitioning else { return }
        guard isSharing else { shareChanged(true); return }
        followDecided = true
        setFollowing(!following)
        if following { applyPosition(animated: true, zoomIn: true) }
    }

    private func setFollowing(_ on: Bool) {
        guard following != on else { return }
        following = on
        applyFollowLook()
    }

    private func applyFollowLook() {
        guard let followButton, !isTransitioning, !inputSuspended else { return }
        followButton.restyle(kind: following ? .primary : .secondary, title: L10n.text("FOLLOW", "跟随"))
        placeFollowButton(followButton)
    }

    /// Any manual move turns Follow off (D13) and decides it for this showing.
    private func manualMove() {
        followDecided = true
        setFollowing(false)
    }

    /// The live position changed (or stopped): applied unless the page may be leaving.
    private func positionChanged() {
        guard isActive, !isTransitioning, !inputSuspended else { positionPending = true; return }
        applyPosition(animated: true)
    }

    /// The player marker for the OEM role's last reading: hidden for unknown
    /// map or level IDs (it never guesses), dimmed while offline in game,
    /// hidden under Recording mode. Follow centres it, and switches to its
    /// region while no gesture holds the map and no card is open.
    private func applyPosition(animated: Bool, zoomIn: Bool = false) {
        showPosition(account.mapPosition, animated: animated, zoomIn: zoomIn)
    }

    /// One reading on the map (the account's last; the benchmark times it with its own).
    func showPosition(_ reading: HypergryphMapPosition?, animated: Bool, zoomIn: Bool = false) {
        guard phase == .ready, let manifest = release?.manifest, !context.recordingMode, let position = reading,
              account.oemRole?.id == position.roleID,
              let location = manifest.locate(mapID: position.mapID, levelID: position.levelID, gameX: position.x, gameZ: position.z),
              let target = manifest.region(location.regionID) else {
            surface.setPlayer(nil, online: false, animated: false)
            return
        }
        let free = !gesture.isHeld && !surface.isDragging && !surface3D.isDragging && cardPoint == nil
        if target.id != regionID {
            guard following, free, let index = manifest.regions.firstIndex(where: { $0.id == target.id }) else {
                surface.setPlayer(nil, online: false, animated: false)
                return
            }
            regionTabs?.select(index, notify: false)
            switchRegion(to: target.id)
        }
        let plane = target.plane(location.point)
        let follows = following && free
        let zoom = follows && zoomIn ? max(surface.camera.zoom, OEMRules.Follow.zoom) : surface.camera.zoom
        // Follow's pan runs with the marker's glide (same time and pace), so
        // the player stays at the centre; a zoom keeps the camera's own move.
        let glide = zoom == surface.camera.zoom ? OEMRules.Follow.glide : WorldMapLayerCoordinates.moveDuration
        // Reads that stopped after failures leave the last reading dimmed, as offline in game.
        surface.setPlayer(plane, online: position.isOnline && !account.livePositionStopped, animated: animated, duration: glide)
        guard follows else { return }
        surface.setCamera(OEMCamera(center: plane, zoom: zoom), animated: animated, duration: glide)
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
        // The 3D Map draws its markers with the same icons (kept, so the next showing has them).
        surface3D.setIcons(surface.iconImages)
        guard !inputSuspended, !isTransitioning, phase == .ready else { return }
        panel?.refreshIcons()
        if let cardIcon, cardIcon.layer.contents == nil, let image = surface.icon(cardIcon.path) {
            HUDMotion.perform { cardIcon.layer.contents = image }
        }
    }

    /// A points picture landed: the filters' line, and the card of a point
    /// whose type the filters now hide closes. A point Hide collected hides
    /// keeps its card, so its tick can bring it back (OEM).
    private func pictureLanded() {
        guard !inputSuspended, !isTransitioning, phase == .ready else { return }
        refreshEmptyLine()
        if let cardPoint, let point = point(cardPoint), !shownTypes.contains(point.type) { closeCard() }
    }

    // MARK: Input

    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - WorldMapCanvas.mapFrame.minX, y: point.y - WorldMapCanvas.mapFrame.minY)
    }

    /// Inside Map's input circle and off every layer drawn over the map.
    private func onMap(_ point: CGPoint) -> Bool {
        phase == .ready && WorldMapCanvas.onMap(point) && !chromeRects.contains { $0.contains(point) }
    }

    /// The input circle, which overflows the content box.
    override var hitBounds: CGRect { super.hitBounds.union(WorldMapCanvas.circleFrame) }
    override var isDragging: Bool { super.isDragging || surface.isDragging || surface3D.isDragging }
    override var isInputLocked: Bool { super.isInputLocked || gesture.isHeld }

    /// A press on the map. On the 3D Map it turns and tilts about the floor
    /// under it, or pans with Shift (or Command) held, as OEM's site.
    override func handlePointerDown(at point: CGPoint, event: NSEvent?) -> Bool {
        guard onMap(point) else { return false }
        resumeInput()
        gesture.release(commit: true)
        if surface3D.isShown {
            surface3D.beginDrag(at: local(point), panning: !(event?.modifierFlags.intersection([.shift, .command]).isEmpty ?? true))
        } else {
            surface.beginDrag(at: local(point))
        }
        context.onLockParallax?()
        return true
    }

    /// A drag pans the 2D map; on the 3D Map only a pan is a manual move
    /// (a turn or tilt keeps Follow, owner decision 7).
    override func handlePointerDragged(to point: CGPoint) {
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
    /// camera (OEM's Layered preview): a single moves to its next state and
    /// opens its card, a group spreads in a ring (the ring's members are
    /// then singles); a portal's name opens its level; the empty map closes
    /// the card and the ring.
    private func click3D(at press: CGPoint) {
        guard !isTransitioning, phase == .ready else { return }
        if let marker = surface3D.marker(at: press) {
            if marker.members.count > 1 {
                closeCard()
                surface3D.spread(marker)
            } else {
                advance(marker.members[0])
            }
            return
        }
        if let portal = surface3D.portal(at: press) { openPortal(portal); return }
        surface3D.closeSpread()
        closeCard()
    }

    /// A portal's name pressed: its level opens (an inside level within its
    /// area), framed so its arrival shows; the card and the ring close, and
    /// Follow turns off, as an area jump does.
    private func openPortal(_ portal: OEMLayerLevel.Portal) {
        guard !isTransitioning, !inputSuspended, let regionID, let area = portal.subregion ?? surface3D.scene?.area else { return }
        closeCard()
        surface3D.closeSpread()
        gesture.release(commit: false)
        manualMove()
        surface3D.open(OEMLayerPlace(level: portal.target, area: area, exact: true), region: regionID, arrival: portal.arrival)
    }

    /// The 3D Map's camera rests: the card stays on the side away from its point.
    private func cameraSettled3D() {
        guard !inputSuspended, !isTransitioning, isActive, let cardPoint, let plate = cardHost.sublayers?.first else { return }
        let x = cardSide(for: cardPoint)
        guard plate.frame.minX != x else { return }
        HUDMotion.perform { plate.frame.origin.x = x }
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
    /// hovered only once the chip has gone).
    override func handlePointerMoved(at point: CGPoint?) {
        guard phase == .ready, !isTransitioning, !gesture.isHeld else { return }
        updateAreaChip(at: point)
        let onDisc = point.flatMap { onMap($0) ? local($0) : nil }
        if surface3D.isShown { surface3D.hover(at: onDisc) } else { surface.hover(at: onDisc) }
    }

    /// The wheel zooms at the pointer; over the floor strip or the open panel it scrolls them.
    override func handleScroll(at point: CGPoint, delta: CGPoint, event: NSEvent?) -> Bool {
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
        guard gesture.isHeld ? WorldMapCanvas.onMap(point) && phase == .ready : onMap(point) else { return false }
        resumeInput()
        if let factor = HUDMapGestures.wheelFactor(event, delta: delta) { zoom(at: local(point), factor: factor) }
        if HUDMapGestures.endsGesture(event) { gesture.release(commit: true) }
        return true
    }

    override func handleMagnify(at point: CGPoint, magnification: CGFloat) -> Bool {
        guard onMap(point) else { return false }
        resumeInput()
        if let factor = HUDMapGestures.pinchFactor(magnification) { zoom(at: local(point), factor: factor) }
        return true
    }

    /// A wheel or pinch step, held until input pauses: the shown map zooms
    /// at the pointer. On the 2D map it is a manual move; on the 3D Map a
    /// zoom keeps Follow (owner decision 7).
    private func zoom(at point: CGPoint, factor: Double) {
        if surface3D.isShown {
            surface3D.zoom(at: point, factor: factor)
        } else {
            surface.zoom(at: point, factor: factor)
            manualMove()
        }
        gesture.hold()
    }

    /// Esc closes the card, then the ring, then the panel, then (unhandled)
    /// the HUD. Space moves the open card's point to its next state. Arrows
    /// pan and + / − zoom (`HUDMapGestures.keyStep`); Q / E reach the region
    /// tabs; the two keys right of P (`[` / `]` on US) jump to the previous
    /// or next area, wrapping, while the area strip shows.
    override func handleKey(_ event: NSEvent) -> Bool {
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
        if surface3D.isShown, event.modifierFlags.contains(.shift), let turn = Self.keyTurn(event.keyCode) {
            // Shift and the arrows turn and tilt the 3D Map (a turn keeps Follow).
            resumeInput()
            surface3D.turn(yaw: turn.x, elevation: turn.y)
            gesture.hold()
            return true
        }
        switch HUDMapGestures.keyStep(event.keyCode) {
        case .pan(let pan)?:
            resumeInput()
            if surface3D.isShown { surface3D.pan(by: pan) } else { surface.pan(by: pan) }
            gesture.hold()
            manualMove()
        case .zoom(let factor)?:
            resumeInput()
            gesture.release(commit: true)
            if surface3D.isShown {
                surface3D.zoom(at: OEMProjection.centre, factor: factor)
                surface3D.endGesture()
            } else {
                surface.zoom(at: OEMProjection.centre, factor: factor)
                surface.endGesture()
                manualMove()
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
        if surface3D.isShown { surface3D.endGesture() } else { surface.endGesture() }
    }

    /// Grab and grabbing over the map, a pointing hand over a marker (the
    /// hover the last pointer move found, as Map's: no second hit test).
    override func cursor(at point: CGPoint?) -> NSCursor? {
        if surface.isDragging || surface3D.isDragging { return .closedHand }
        guard isActive, let point, onMap(point) else { return nil }
        if surface3D.isShown { return surface3D.hovered != nil || surface3D.portal(at: local(point)) != nil ? .pointingHand : .openHand }
        return surface.hovered != nil ? .pointingHand : .openHand
    }

    // MARK: VoiceOver

    private static let pointItem = "oem.point:", groupItem = "oem.group:"

    /// The map's markers are drawn by the map rather than controls: the ones
    /// on the disc and clear of the page's overlays, nearest the centre first
    /// (at most `OEMRules.Points.accessibilityItems`), are buttons too. A
    /// single reads its type and state and moves to its next state; a group
    /// reads its type and count and zooms in or spreads, as their clicks.
    override var accessibilityItems: [HUDAccessibilityItem] {
        var items = super.accessibilityItems
        // The 3D Map's markers stay out of VoiceOver (the plan's section 10.6).
        guard isActive, !isTransitioning, phase == .ready, !surface3D.isShown, let shown = surface.shown, let content = surface.content, let release else {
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

    /// A marker's item runs its click (on the marker the shown picture has for it now).
    override func performAccessibilityAction(_ id: String) {
        let markers = surface.shown?.markers ?? []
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

/// The four counts SKPORT's card gives per level, summed for one OEM region
/// (levels map to regions by `OEMLevelTable`, the game's map and level IDs).
enum OEMRegionCounts {
    struct Counts: Equatable {
        var puzzles = 0, chests = 0, pieces = 0, blackboxes = 0
    }

    /// Nil when no level of the card belongs to the region or none carries a count.
    static func counts(_ domains: [HypergryphDomain], regionID: String) -> Counts? {
        var total = Counts(), found = false
        for collection in domains.flatMap(\.collections)
        where OEMLevelTable.place(mapID: nil, levelID: collection.levelID)?.regionID == regionID {
            let values = [collection.puzzleCount, collection.chestCount, collection.pieceCount, collection.blackboxCount]
            guard values.contains(where: { $0 != nil }) else { continue }
            found = true
            total.puzzles += collection.puzzleCount ?? 0; total.chests += collection.chestCount ?? 0
            total.pieces += collection.pieceCount ?? 0; total.blackboxes += collection.blackboxCount ?? 0
        }
        return found ? total : nil
    }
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
