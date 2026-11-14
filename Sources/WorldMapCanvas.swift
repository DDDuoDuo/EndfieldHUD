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
/// disc at the shell's inner rim. The zoom column, the centre placement
/// button, the zoom readout and the coordinates box of the selected pin sit
/// where v1.2.0 had its controls; the pins are v1.2.0's yellow, green and
/// player markers. The map names no countries; the painter still highlights
/// the one under the centre. Geography, pins and camera live in WorldMapSurface.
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
final class WorldMapCanvas: HUDDesignCanvas {
    var onPinStyleChanged: ((MapPinStyle) -> Void)?
    var onRecenter: (() -> Void)?
    let surface: WorldMapSurface
    let terra: TerraSurface
    let operations: MapOperationController
    private let storeAvailable: Bool
    /// Why the map archive could not be opened; shown once as a notice.
    private let message: String?
    private var messageShown = false
    private var zoomIn: HUDIconButton?, zoomOut: HUDIconButton?, placePin: HUDIconButton?
    /// Buttons and plates drawn on the map: presses there are not map presses.
    private var chrome: [CALayer] = []
    private var readout: (plate: CALayer, text: HUDTextLayer)?
    private var coordinates: (plate: CALayer, lines: [HUDTextLayer])?
    private var readoutWidths: [Int: CGFloat] = [:]
    private var gestureHeld = false
    private var gestureDeadline: TimeInterval = 0
    private var gestureEnd: DispatchWorkItem?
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
    /// Each map sits in its own host in the well: the TERRA / EARTH wipe
    /// masks the host, never the map's own disc fade (its layer's mask).
    private let earthHost = HUDLayer.plain("map.earth"), terraHost = HUDLayer.plain("map.terra")
    /// What the Terra page shows of the progress (the pick, the points
    /// button, the counter): an edit that leaves it alone rebuilds no page.
    private var builtTerraPage: String?
    /// The pointer shows the pointing hand over the hovered Terra sector.
    private var pointsAtSector = false

    /// The camera centre in content-box px: the backdrop disc's centre.
    static let mapCenter = HUDCentreBackdrop.centre
    /// The map square, the backdrop disc's; it overflows the box on every side.
    static let mapFrame = HUDCentreBackdrop.frame
    /// The input circle's bounding square: the module takes input there.
    static let circleFrame = CGRect(x: mapCenter.x - WorldMapSurface.radius, y: mapCenter.y - WorldMapSurface.radius,
                                    width: 2 * WorldMapSurface.radius, height: 2 * WorldMapSurface.radius)
    /// v1.2.0's map viewport (its 440 units) in content-box px: the source
    /// shell drew its centre 23 design units above the disc centre (box 295,
    /// 305). The controls keep v1.2.0's places in it.
    private static let v1Frame = CGRect(x: 295 - WorldMapGeometry.center.x * WorldMapSurface.unitScale,
                                        y: 305 - 23 / HUDDesignGeometry.baseUnit - WorldMapGeometry.center.y * WorldMapSurface.unitScale,
                                        width: WorldMapGeometry.size.width * WorldMapSurface.unitScale,
                                        height: WorldMapGeometry.size.height * WorldMapSurface.unitScale)
    /// A point of v1.2.0's map viewport (its 440 units) in content-box px.
    static func v1(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: v1Frame.minX + x * WorldMapSurface.unitScale, y: v1Frame.minY + y * WorldMapSurface.unitScale)
    }
    /// v1.2.0's dark well under both maps (the Terra map stays dark too).
    static let well = HUDColor.rgb(0x1F1F1F, 0.89)
    /// Zoom per wheel notch, per zoom button or key step, and the arrow keys' pan.
    static let wheelZoomStep: Double = 1.12
    static let buttonZoomStep: Double = 1.5
    static let keyPanStep: CGFloat = 40
    private static var readoutStyle: HUDTextStyle { HUDTextStyle(size: 11, weight: .bold, color: HUDColor.yellow, tabular: true) }
    private static let coordinateStyle = HUDTextStyle(size: 11, weight: .bold, color: HUDColor.onDarkTag, lineHeight: 1.5, tabular: true)

    init(context: HUDDesignContext, store: WorldMapStore?, error: String? = nil, terrain: WorldMapTerrain? = nil,
         countries: WorldMapCountries? = nil, loadsTerrain: Bool = true, operations: MapOperationController,
         terraData: TerraSurfaceData? = nil, terraRelief: CGImage? = nil) {
        storeAvailable = store != nil; message = error
        surface = WorldMapSurface(store: store, terrain: terrain, countries: countries, loadsTerrain: loadsTerrain,
                                  accent: HUDColor.yellow, reduceMotion: { [env = context.env] in env.reducesMotion },
                                  ambient: { HUDRuntimeAppearance.ambientEnabled })
        terra = TerraSurface(env: context.env, accent: HUDColor.yellow, data: terraData, relief: terraRelief, loadsData: loadsTerrain,
                             ambient: { HUDRuntimeAppearance.ambientEnabled })
        self.operations = operations
        shownMode = operations.state.mode
        followedSavedMode = operations.isLoaded
        super.init(module: .map, context: context)
        surface.onCamera = { [weak self] animated in self?.cameraChanged(animated: animated) }
        surface.onPins = { [weak self] in self?.pinsChanged() }
        surface.onError = { [weak self] text in self?.toast(icon: .warn, "Notice", "提示", detail: text) }
        surface.onRecenter = { [weak self] in self?.onRecenter?() }
        surface.onPinStyleChanged = { [weak self] style in self?.onPinStyleChanged?(style) }
        terra.onError = { [weak self] text in self?.toast(icon: .warn, "Notice", "提示", detail: text) }
        terra.onData = { [weak self] data in self?.terraDataArrived(data) }
        terra.onHover = { [weak self] sector in self?.terraHoverChanged(sector) }
        operations.onChange = { [weak self] in self?.operationsChanged() }
        operations.onError = { [weak self] in self?.showOperationsNotice() }
        HUDMotion.perform {
            for (host, map) in [(earthHost, surface.layer), (terraHost, terra.layer)] {
                host.frame = Self.mapFrame; map.frame = host.bounds; host.addSublayer(map)
            }
            host(of: shownMode == .earth ? .terra : .earth).isHidden = true
        }
        operations.load()
        if let terraData { terraDataArrived(terraData) }
    }

    deinit { gestureEnd?.cancel() }

    // MARK: Host compatibility (SystemHUDView, verification)

    var layer: CALayer { root }
    var pins: [MapPin] { surface.pins }
    var viewport: WorldMapViewport { surface.camera }
    var showsPinCoordinates: Bool { surface.selectedPin != nil }
    var isRasterSettledForVerification: Bool {
        shownMode == .earth ? surface.isRasterSettledForVerification : terra.isRasterSettledForVerification
    }
    /// Both maps' idle pulse loops.
    var pulseAnimationCount: Int { surface.pulseAnimationCount + terra.pulseAnimationCount }
    /// Starts the shown map's data (and Earth's bounded painter) while the shell deploys, before input is enabled.
    func prepareForPresentation() {
        if shownMode == .earth { surface.prepareForPresentation() } else { terra.prepareForPresentation() }
    }
    /// Module input stopped (the host calls this for every module switch and
    /// at the end of the opening): the painter's working set is released.
    func releaseRasterWorkingSet() { if !isActive { surface.releaseWorkingSet() } }

    override var isDragging: Bool { super.isDragging || surface.isDragging || terra.isDragging }
    override var isInputLocked: Bool { super.isInputLocked || gestureHeld }
    /// The input circle, for both maps; it overflows the content box.
    override var hitBounds: CGRect { super.hitBounds.union(Self.circleFrame) }

    /// Inside the input circle (content-box px): only there do presses, the
    /// wheel, pinch and Terra's hover count, on either map.
    static func onMap(_ point: CGPoint) -> Bool {
        WorldMapSurface.contains(CGPoint(x: point.x - mapFrame.minX, y: point.y - mapFrame.minY))
    }

    /// On the input circle and not on a control or plate drawn over it.
    private func onTerrain(_ point: CGPoint) -> Bool {
        Self.onMap(point) && !chrome.contains { !$0.isHidden && $0.frame.contains(point) }
    }

    // MARK: Lifecycle

    override func makeContent(for module: HUDModule, style: HUDModuleContentStyle) -> CALayer {
        let content = super.makeContent(for: module, style: style)
        prepareForPresentation()
        return content
    }

    override func didActivate() {
        prepareForPresentation()
        if shownMode == .earth {
            surface.activate()
            cameraChanged(animated: false)
        } else { terra.activate() }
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
        releaseGesture(commit: false)
        surface.deactivate()
        terra.deactivate()
        subpageEntrance = false
        cameraUnsettled = false
        operations.flush()
    }

    /// The HUD's close, a module leave and a sub-page swap end the map's own
    /// input: a press, and a wheel, pinch or key gesture still held, end where
    /// the camera is, with no paint or label render while the page leaves. A
    /// map that stays shown (a sub-page swap) settles once the next page is in.
    override func suspendInput() {
        // Each one is ended, so the results are read without short-circuiting.
        let ended = [releaseGesture(commit: false), surface.cancelDrag(), terra.cancelDrag()]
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
        super.keepsEntranceAnimation(key) || TerraIntro.owns(key)
    }

    /// Nothing on the map is private content (spec §3.26).
    override func recordingModeChanged() {}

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
    /// the page enter at once unless they already began with the marks.
    private func skipIntro() {
        guard terra.isIntroPlaying else { return }
        let waiting = terra.introHoldsEntrance
        terra.skipIntro()
        if waiting { super.playEntrance(from: .zero, delay: 0) }
    }

    /// Any press skips the intro. As `HUDBootLog` takes one, a press on the
    /// map, or on a header control still held back, does nothing else; a
    /// header control already shown and the shell around the disc act as usual.
    @discardableResult
    override func pointerDown(at point: CGPoint, event: NSEvent? = nil) -> Bool {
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
        let modeSwitch = HUDSegmentedControl(id: "map.mode", label: L10n.text("Map", "地图"),
                                             options: [L10n.text("TERRA", "泰拉"), L10n.text("EARTH", "地球")],
                                             selectedIndex: shownMode == .terra ? 0 : 1, width: MapOperationMetric.modeSwitchWidth, env: env)
        modeSwitch.onChange = { [weak self] index in self?.switchMode(to: index == 0 ? .terra : .earth) }
        // The header holds the group; its segments take the presses.
        page.add(modeSwitch.segments)
        builtMode = shownMode
        if shownMode == .earth { buildEarth(page, modeSwitch: modeSwitch) } else { buildTerra(page, modeSwitch: modeSwitch) }
    }

    private func buildEarth(_ page: HUDDesignPage, modeSwitch: HUDSegmentedControl) {
        header.configure(crumbs: ["MAP"], code: "MOD-13", title: HUDModuleTitle("Map", "地图"), counter: counterText, showsBack: false,
                         actions: [modeSwitch])
        let well = HUDLayer.plain("map.well")
        let crosshair = HUDEmptyState.crosshair()
        let plate = HUDLayer.plain("map.zoom.plate"), text = HUDTextLayer(style: Self.readoutStyle, alignment: .center)
        text.language = HUDTextLanguage.tag()
        let coordinatePlate = HUDLayer.plain("map.coordinates")
        let lines = (0..<3).map { HUDTextLayer(style: $0 == 0 ? Self.coordinateStyle.colored(HUDColor.yellow) : Self.coordinateStyle) }
        HUDMotion.perform {
            well.frame = CGRect(origin: .zero, size: HUDMetric.box)
            // v1.2.0's dark well; it fades out with the map (the disc's mask).
            surface.layer.backgroundColor = Self.well
            crosshair.position = Self.mapCenter
            plate.backgroundColor = HUDColor.counterBackground; plate.addSublayer(text)
            coordinatePlate.backgroundColor = HUDColor.rgb(0x121212, 0.92)
            coordinatePlate.borderWidth = 1; coordinatePlate.borderColor = HUDColor.rgb(0x444444)
            lines.forEach(coordinatePlate.addSublayer)
            [terraHost, earthHost, crosshair, plate, coordinatePlate].forEach(well.addSublayer)
            page.layer.addSublayer(well)
        }
        // The header is drawn over the map's top: a dark veil keeps it legible on light terrain.
        surface.setHeaderScrim(bottom: HUDMetric.headerHeight - Self.mapFrame.minY)
        surface.setContentsScale(env.renderScale)
        surface.setAccent(HUDColor.yellow)
        readout = (plate, text)
        coordinates = (coordinatePlate, lines)
        // v1.2.0's controls inside the circle, as redesign buttons at its
        // centres: the zoom column on the left (the spec's 4 px gap), the
        // centre placement on the right.
        let column = Self.v1(37, 223), pitch: CGFloat = 34
        let buttons: [(String, String, HUDIcon, CGPoint, () -> Void)] = [
            ("map.zoomIn", L10n.text("Zoom in", "放大"), .plus, CGPoint(x: column.x, y: column.y - pitch),
             { [weak self] in self?.zoomStep(Self.buttonZoomStep) }),
            ("map.zoomOut", L10n.text("Zoom out", "缩小"), .minus, column, { [weak self] in self?.zoomStep(1 / Self.buttonZoomStep) }),
            ("map.reset", L10n.text("Reset view", "重置视图"), .reset, CGPoint(x: column.x, y: column.y + pitch), { [weak self] in self?.resetView() }),
            ("map.addPin", L10n.text("Place pin at map center", "在地图中心放置标记"), .rec, Self.v1(403, 218), { [weak self] in self?.addCenterPin() })
        ]
        let controls = buttons.map { item -> HUDIconButton in
            let button = HUDIconButton(id: item.0, label: item.1, icon: item.2, round: item.0 == "map.addPin", env: env)
            button.onActivate = item.4
            HUDMotion.perform { button.layer.position = item.3; well.addSublayer(button.layer) }
            page.add(button)
            return button
        }
        zoomIn = controls[0]; zoomOut = controls[1]; placePin = controls[3]
        placePin?.isEnabled = canPlacePin
        chrome = controls.map(\.layer) + [plate, coordinatePlate]
        pointsButton = nil
        page.stagger(well)
        updateCoordinates()
        cameraChanged(animated: false)
    }

    /// Terra: the map, the pick banner while a sector is picked, and the
    /// points button in the header once a sector is held.
    private func buildTerra(_ page: HUDDesignPage, modeSwitch: HUDSegmentedControl) {
        let pick = currentPick
        var actions: [HUDControl] = []
        // The unlock pick keeps the points it spends in view (not ready).
        if let points = makePointsButton() { actions.append(points) }
        actions.append(modeSwitch)
        header.configure(crumbs: ["MAP", L10n.text("TERRA", "泰拉")], code: "MOD-13", title: HUDModuleTitle("Map", "地图"),
                         counter: counterText, showsBack: pick == .unlock, actions: actions)
        if pick == .unlock { wireBack(page) { [weak self] in self?.cancelPick() } }
        let well = HUDLayer.plain("map.well")
        HUDMotion.perform {
            well.frame = CGRect(origin: .zero, size: HUDMetric.box)
            terra.layer.backgroundColor = Self.well
            [earthHost, terraHost].forEach(well.addSublayer)
            page.layer.addSublayer(well)
        }
        terra.setContentsScale(env.renderScale)
        terra.setAccent(HUDColor.yellow)
        readout = nil; coordinates = nil; zoomIn = nil; zoomOut = nil; placePin = nil
        chrome = []
        let banner = pick.map { buildPickBanner($0, page: page, well: well) }
        if let banner { chrome.append(banner) }
        // Terra's relief is bright: its veil follows the demo's horizon, longer and denser than Earth's.
        let metric = MapOperationMetric.self
        let headerBottom = HUDMetric.headerHeight - Self.mapFrame.minY
        if let scrim = WorldMapSurface.headerScrim(bottom: headerBottom,
                                                   feather: metric.headerVeilFeather * metric.demoScale, alpha: metric.headerVeilAlpha,
                                                   shoulder: (metric.headerVeilShoulderRise * metric.demoScale, metric.headerVeilShoulderAlpha)) {
            // The names the header band and the banner cover fade out (map px).
            let header = CGRect(x: scrim.frame.minX, y: 0, width: scrim.frame.width, height: headerBottom)
            let covers = [header] + (banner.map { [$0.frame.offsetBy(dx: -Self.mapFrame.minX, dy: -Self.mapFrame.minY)] } ?? [])
            terra.setHeaderScrim(scrim.image, frame: scrim.frame, covering: covers)
        }
        builtTerraPage = terraPageState
        refreshTerraModel()
    }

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
        }
        env.applyScale(to: banner)
        page.stagger(banner)
        return banner
    }

    /// SURVEY 03, NEW SECTOR AVAILABLE 03 (which opens the unlock pick), or TERRA SURVEYED / NEW CYCLE.
    private func makePointsButton() -> HUDButton? {
        guard let state = pointsButtonState else { pointsButton = nil; return nil }
        let title = state.title, ready = state.ready
        let button = HUDButton(id: "map.points", title: title, kind: ready ? .primary : .secondary, size: .small, env: env)
        button.onActivate = { [weak self] in self?.startUnlockPick() }
        // NEW CYCLE (Archive) comes with the assignments; until then the chip only reports.
        button.isEnabled = ready
        button.place(at: .zero)
        pointsButton = button
        return button
    }

    /// The points button's title and whether it opens the unlock pick (never
    /// during it); nil before a sector is held.
    private var pointsButtonState: (title: String, ready: Bool)? {
        guard let progress = operations.progress, progress.heldMask != 0 else { return nil }
        let points = HUDFormat.pad2(progress.state.progress.surveyPoints)
        let all = progress.heldMask == progress.map.allSectorsMask
        let ready = currentPick == nil && !all && progress.map.sectors.contains { progress.canUnlock($0.id) } && !operations.isReadOnly
        let title = all ? L10n.text("TERRA SURVEYED / NEW CYCLE", "泰拉已全部勘测 / 新周期")
            : (ready ? L10n.text("NEW SECTOR AVAILABLE", "可解锁新区域") : L10n.text("SURVEY", "勘测点")) + "  " + points
        return (title, ready)
    }

    /// Everything of the progress the Terra page draws.
    private var terraPageState: String {
        let pick = currentPick.map { "\($0)" } ?? "", points = pointsButtonState.map { "\($0.title)|\($0.ready)" } ?? ""
        return pick + "|" + points + "|" + counterText
    }

    /// v1.2.0's title and readout sat centred at the top of the circle; the
    /// readout now sits just under the header that replaced its title.
    private static let readoutTop = HUDMetric.headerHeight + 10

    /// Terra's counter names the cycle at once (the saved state outlives the
    /// map); the held and total sectors follow when the map is attached.
    private var counterText: String {
        if shownMode == .earth { return HUDFormat.pad2(surface.pins.count) + " " + L10n.text("PINS", "标记") }
        let cycle = L10n.text("CYCLE", "周期") + " " + HUDFormat.pad2(operations.state.progress.cycle)
        guard let progress = operations.progress else { return cycle }
        return cycle + "  " + HUDFormat.pad2(progress.heldMask.nonzeroBitCount) + "/" + HUDFormat.pad2(progress.map.sectors.count)
    }

    // MARK: TERRA / EARTH

    /// The other map shows at once and is revealed with the title's wipe; the
    /// map it covers is hidden when the wipe ends, and lets go of its images.
    /// A page built meanwhile (the Terra data arriving) leaves the hosts'
    /// visibility alone: only the switch, `adoptMode` and `init` set it. The mode is saved.
    private func switchMode(to mode: MapOperationMode) {
        guard mode != shownMode, !isTransitioning else { return }
        // The user's choice wins over a file still being read.
        followedSavedMode = true
        releaseGesture(commit: true)
        let leaving = host(of: shownMode)
        // The header and the page enter now, not after Terra's intro, whose
        // frame holds on the leaving map until the wipe hides it.
        let releasesEntrance = shownMode == .terra && terra.introHoldsEntrance
        if shownMode == .earth { surface.deactivate() } else { terra.deactivate() }
        if releasesEntrance { super.playEntrance(from: .zero, delay: 0) }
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
        CATransaction.commit()
        if env.reducesMotion { hideMap(left) }
        if mode == .earth { cameraChanged(animated: false) }
        context.onInputStateChange?()
    }

    private func host(of mode: MapOperationMode) -> CALayer { mode == .earth ? earthHost : terraHost }

    /// The map behind the other one is hidden (unless a later switch showed
    /// it again). Terra lets go of its relief, outlines and blocks
    /// (FEASIBILITY 2.8); Earth keeps its image as today until Phase 6.
    private func hideMap(_ mode: MapOperationMode) {
        guard mode != shownMode else { return }
        HUDMotion.perform { host(of: mode).isHidden = true; host(of: mode).zPosition = 0 }
        if mode == .terra { terra.releaseImages() }
    }

    /// The diagnostic HUD runs v1.2.0's Earth checks (`MapInteractionHUDVerification`).
    func showModeForVerification(_ mode: MapOperationMode) {
        precondition(CommandLine.arguments.contains("--ui-test"))
        switchMode(to: mode)
    }

    // MARK: Terra progress

    /// The pick on screen: the free start while nothing is held, or the unlock pick.
    private var currentPick: TerraSurface.Pick? {
        guard let progress = operations.progress, !operations.isReadOnly, !operations.isArchiving else { return nil }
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
        if operations.isLoaded, !followedSavedMode {
            followedSavedMode = true
            if operations.state.mode != shownMode { adoptMode(operations.state.mode) }
        }
        refreshTerraModel()
        placeTerraCamera()
        guard shownMode == .terra, !isTransitioning else { return }
        // The pick, the points button and the counter are page content; an
        // edit that changes none of them (a new home) only moves the map.
        if builtMode == .terra, terraPageState != builtTerraPage { rerender() }
    }

    /// The file read after the canvas was made names the other map: it is
    /// shown at once, without the switch's wipe (and nothing is saved). An
    /// intro still holding the header and the page back lets them in now.
    private func adoptMode(_ mode: MapOperationMode) {
        skipIntro()
        if isActive { if shownMode == .earth { surface.deactivate() } else { terra.deactivate() } }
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
        let today = HUDCalendarDay(Date())
        for assignment in progress.state.assignments {
            guard let sector = map.sectorIndex(id: assignment.sector), progress.isHeld(index: sector) else { continue }
            let status = MapOperationAssignments.status(assignment, today: today)
            if status == .overdue { model.overdue |= 1 << UInt32(sector) }
            guard let spot = assignment.pin ?? assignment.operations.first?.position else { continue }
            model.dots.append(TerraSurface.Dot(id: assignment.id, sector: sector, point: map.worldPoint(spot), cleared: status == .cleared,
                                               created: assignment.created))
        }
        terra.setModel(model)
    }

    private func startUnlockPick() {
        guard shownMode == .terra, !isTransitioning, operations.progress != nil else { return }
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

    /// A click on the Terra map: a pickable sector asks to start or unlock
    /// there; a held sector becomes home and is framed (the country view comes
    /// with the next phase). A press on a shown assignment dot does nothing
    /// in the world view, as in the demo.
    private func terraClick(at point: CGPoint) {
        guard terra.shownDot(at: point) == nil, let sector = terra.sector(at: point) else { return }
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
                                    confirmTitle: L10n.text("Confirm", "确认"))
                : HUDConfirmRequest(id: "map.unlock", title: L10n.text("Unlock \(name)?", "解锁\(name)？"),
                                    message: L10n.text("Spend \(target.cost) survey points", "消耗\(target.cost)点勘测点"),
                                    confirmTitle: L10n.text("Confirm", "确认"))
            confirm(request) { [weak self] in self?.takeSector(sector, start: pick == .start) }
            return
        }
        guard progress.isHeld(index: sector) else { return }
        operations.edit { $0.setHome(target.id) }
        terra.fly(toSector: sector)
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

    private var canPlacePin: Bool { storeAvailable && surface.pins.count < WorldMapStore.maximumPinCount }

    private func pinsChanged() {
        placePin?.isEnabled = canPlacePin
        if shownMode == .earth { header.setCounter(counterText) }
        updateCoordinates()
        context.onInputStateChange?()
    }

    private func updateCoordinates() {
        guard let coordinates else { return }
        let pins = surface.pins
        guard let index = pins.firstIndex(where: { $0.id == surface.selectedPinID }) else {
            HUDMotion.perform { coordinates.plate.isHidden = true }; return
        }
        let pin = pins[index]
        let latitude = 90 - pin.y * 180, longitude = WorldMapStore.wrappedX(pin.x) * 360 - 180
        let texts = [L10n.text("PIN", "标记") + " " + HUDFormat.pad2(index + 1),
                     String(format: "%@ %.2f", latitude < 0 ? "S" : "N", abs(latitude)),
                     String(format: "%@ %.2f", longitude < 0 ? "W" : "E", abs(longitude))]
        HUDMotion.perform {
            zip(coordinates.lines, texts).forEach { $0.text = $1 }
            let width = ceil(coordinates.lines.map(\.preferredWidth).max() ?? 0)
            let size = CGSize(width: width + 20, height: 3 * 16.5 + 12)
            // Where v1.2.0 showed the selected pin's coordinates: centred above the bottom plates.
            coordinates.plate.frame = CGRect(x: Self.mapCenter.x - size.width / 2, y: Self.v1(0, 301).y, width: size.width, height: size.height)
            for (row, line) in coordinates.lines.enumerated() {
                line.lineFrame = CGRect(x: 10, y: 6 + CGFloat(row) * 16.5, width: width + 1, height: 16.5)
            }
            coordinates.plate.isHidden = false
        }
        env.applyScale(to: coordinates.plate)
    }

    // MARK: Actions

    private func zoomStep(_ factor: Double) {
        releaseGesture(commit: true)
        if shownMode == .earth {
            surface.zoom(at: WorldMapSurface.center, factor: factor, animated: true)
            surface.endGesture()
        } else {
            terra.zoom(at: TerraProjection.groundCentre, factor: CGFloat(factor))
            terra.endGesture()
        }
    }

    private func resetView() {
        releaseGesture(commit: false)
        surface.reset()
    }

    private func deletePin(_ id: UUID) {
        guard surface.removePin(id: id) else { return }
        toast(icon: .trash, "PIN DELETED", "标记已删除")
    }

    private func addCenterPin() { if canPlacePin { addPin(at: WorldMapSurface.center) } }

    private func addPin(at point: CGPoint) {
        guard storeAvailable else {
            toast(icon: .warn, "Notice", "提示", detail: message ?? L10n.text("Map", "地图")); return
        }
        surface.addPin(at: point)
    }

    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - Self.mapFrame.minX, y: point.y - Self.mapFrame.minY)
    }

    // MARK: Pointer, wheel and keyboard

    override func handlePointerDown(at point: CGPoint, event: NSEvent?) -> Bool {
        guard onTerrain(point) else { return false }
        releaseGesture(commit: true)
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
            if let press = terra.endDrag() { terraClick(at: press) }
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

    /// Hover raises the sector under the pointer (Terra); not while a
    /// wheel, pinch or key gesture holds the camera, nor during the intro
    /// (the demo's loader takes the pointer; input only skips it).
    override func handlePointerMoved(at point: CGPoint?) {
        guard shownMode == .terra, !isTransitioning, !gestureHeld else { return }
        if introTakesInput { terra.hover(at: nil); return }
        terra.hover(at: point.flatMap { onTerrain($0) ? local($0) : nil })
    }

    /// The host asks for the pointer again only when its kind changes (the
    /// pointing hand over a sector that can be opened or picked).
    private func terraHoverChanged(_ sector: Int?) {
        let points = sector.map(terra.model.acts) ?? false
        guard points != pointsAtSector else { return }
        pointsAtSector = points
        context.onInputStateChange?()
    }

    override func handleRightPointerDown(at point: CGPoint) -> Bool {
        guard onTerrain(point) else { return false }
        // The Terra map's menu comes with the assignments; a right-click there does nothing yet.
        guard shownMode == .earth else { skipIntro(); return true }
        guard !surface.isDragging else { return true }
        let target = local(point)
        if let pin = surface.pin(at: target) { deletePin(pin.id) } else { addPin(at: target) }
        return true
    }

    /// ×1.12 per wheel notch (a trackpad's ten points count as one), at the pointer.
    override func handleScroll(at point: CGPoint, delta: CGPoint, event: NSEvent?) -> Bool {
        guard shownMode == .earth ? Self.onMap(point) : onTerrain(point) else { return false }
        if introTakesInput { skipIntro(); return true }
        let notches: Double
        if let event { notches = Double(event.scrollingDeltaY) / (event.hasPreciseScrollingDeltas ? 10 : 1) }
        else { notches = Double(-delta.y) / 12 }
        if notches.isFinite, notches != 0 {
            let factor = pow(Self.wheelZoomStep, min(6, max(-6, notches)))
            if shownMode == .earth { surface.zoom(at: local(point), factor: factor) } else { terra.zoom(at: local(point), factor: CGFloat(factor)) }
            holdGesture()
        }
        if let event, !event.phase.isDisjoint(with: [.ended, .cancelled]) || !event.momentumPhase.isDisjoint(with: [.ended, .cancelled]) {
            releaseGesture(commit: true)
        }
        return true
    }

    override func handleMagnify(at point: CGPoint, magnification: CGFloat) -> Bool {
        guard shownMode == .earth ? Self.onMap(point) : onTerrain(point) else { return false }
        if introTakesInput { skipIntro(); return true }
        let amount = Double(magnification)
        if amount.isFinite, amount != 0 {
            let factor = min(2, max(0.5, 1 + amount))
            if shownMode == .earth { surface.zoom(at: local(point), factor: factor) } else { terra.zoom(at: local(point), factor: CGFloat(factor)) }
            holdGesture()
        }
        return true
    }

    /// Arrows pan, + / − zoom; on Earth, Delete removes the selected pin and
    /// Esc deselects it. Esc leaves the unlock pick through the back action.
    /// During the Terra intro every key only skips it (Esc does not close the HUD).
    override func handleKey(_ event: NSEvent) -> Bool {
        if introTakesInput { skipIntro(); return true }
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        let step = Self.keyPanStep
        let pan: CGPoint?
        switch event.keyCode {
        case 123: pan = CGPoint(x: step, y: 0)
        case 124: pan = CGPoint(x: -step, y: 0)
        case 125: pan = CGPoint(x: 0, y: -step)
        case 126: pan = CGPoint(x: 0, y: step)
        default: pan = nil
        }
        if let pan {
            if shownMode == .earth { surface.pan(by: pan) } else { terra.pan(by: pan) }
            holdGesture()
            return true
        }
        switch event.keyCode {
        case 24, 69: zoomStep(Self.buttonZoomStep)
        case 27, 78: zoomStep(1 / Self.buttonZoomStep)
        case 51, 117:
            guard shownMode == .earth, let id = surface.selectedPinID else { return false }
            deletePin(id)
        case 53:
            guard shownMode == .earth, surface.selectedPinID != nil else { return false }
            surface.deselect()
        default: return false
        }
        return true
    }

    /// Wheel, pinch and key steps send no end event: the camera is committed
    /// (one archive write, final detail) once input pauses for .18 s. One
    /// bounded task is re-armed instead of allocating one per event.
    private func holdGesture() {
        if !gestureHeld { gestureHeld = true; context.onLockParallax?() }
        gestureDeadline = ProcessInfo.processInfo.systemUptime + 0.18
        scheduleGestureEnd()
    }

    private func scheduleGestureEnd() {
        guard gestureEnd == nil, gestureHeld else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.gestureEnd = nil
            if ProcessInfo.processInfo.systemUptime < self.gestureDeadline { self.scheduleGestureEnd() }
            else { self.releaseGesture(commit: true) }
        }
        gestureEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, gestureDeadline - ProcessInfo.processInfo.systemUptime), execute: work)
    }

    /// Returns whether a gesture was held.
    @discardableResult
    private func releaseGesture(commit: Bool) -> Bool {
        gestureEnd?.cancel(); gestureEnd = nil
        guard gestureHeld else { return false }
        gestureHeld = false
        if commit { if shownMode == .earth { surface.endGesture() } else { terra.endGesture() } }
        context.onInputStateChange?()
        return true
    }

    /// The map's pointer (spec: grab, grabbing while panning; a pointing hand
    /// over a Terra sector that can be opened or picked); nil leaves the
    /// HUD's own cursor. Box px; the host asks on cursor updates and presses.
    override func cursor(at point: CGPoint?) -> NSCursor? {
        if surface.isDragging || terra.isDragging { return .closedHand }
        guard isActive, let point, onTerrain(point) else { return nil }
        if shownMode == .terra, !introTakesInput, let sector = terra.hovered, terra.model.acts(sector) {
            return .pointingHand
        }
        return .openHand
    }

    // MARK: Accessibility

    /// Pins and the centre placement are accessibility actions too: VoiceOver
    /// cannot right-click, and pins are drawn by the map rather than controls.
    /// On Terra, a sector whose name lies inside the input circle is a button
    /// while a click there does something (start, unlock or open it).
    override var accessibilityItems: [HUDAccessibilityItem] {
        var items = super.accessibilityItems
        guard isActive, !isTransitioning else { return items }
        let origin = Self.mapFrame.origin
        if shownMode == .terra {
            // A label stands on its bottom centre.
            for label in terra.sectorLabels
            where terra.model.acts(label.sector) && WorldMapSurface.contains(CGPoint(x: label.rect.midX, y: label.rect.maxY)) {
                items.append(HUDAccessibilityItem(id: "terra.sector:\(label.sector)", label: label.name, role: .button,
                                                  rect: label.rect.offsetBy(dx: origin.x, dy: origin.y)))
            }
            return items
        }
        for (index, pin) in surface.pins.enumerated() {
            let point = surface.screen(CGPoint(x: pin.x, y: pin.y))
            guard WorldMapSurface.contains(point) else { continue }
            items.append(HUDAccessibilityItem(id: "map.pin:" + pin.id.uuidString,
                label: WorldMapPinArtwork.title(for: pin.style) + " " + HUDFormat.pad2(index + 1) + ", "
                    + WorldMapGeometry.coordinateDescription(x: pin.x, y: pin.y),
                role: .button, rect: CGRect(origin: CGPoint(x: origin.x + point.x, y: origin.y + point.y), size: .zero)
                    .insetBy(dx: -WorldMapSurface.pinHitRadius(pin.style), dy: -WorldMapSurface.pinHitRadius(pin.style))))
        }
        if surface.selectedPinID != nil, let plate = coordinates?.plate {
            items.append(HUDAccessibilityItem(id: "map.removePin", label: L10n.text("Remove selected pin", "移除选中标记"),
                                              role: .button, rect: plate.convert(plate.bounds, to: root)))
        }
        return items
    }

    override func performAccessibilityAction(_ id: String) {
        if id.hasPrefix("map.pin:"), let uuid = UUID(uuidString: String(id.dropFirst(8))) { surface.activatePin(id: uuid); return }
        if id.hasPrefix("terra.sector:"), let sector = Int(id.dropFirst(13)) { activateSector(sector); return }
        switch id {
        case "map.removePin": if let selected = surface.selectedPinID { deletePin(selected) }
        default: super.performAccessibilityAction(id)
        }
    }
}
