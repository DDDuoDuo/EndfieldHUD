import AppKit
import QuartzCore

/// The world map of the Map module, in map px (content-box px from the
/// square's corner). It fills the whole centre backdrop (HUDCentreBackdrop,
/// the disc Personal ID's art fills) and fades out with its ramp; the camera
/// centre is the disc's centre. The v1.2.0 viewport (WorldMapGeometry, 440
/// units, a 216-unit circle) keeps its scale `unitScale`: its circle, at the
/// shell's inner rim, is where presses, the wheel and pins count, and the pins
/// (yellow, green and the player arrow) keep their v1.2.0 sizes, colours and
/// pulses. It holds the retained raster of WorldMapRasterController (its
/// padded detail image already covers the whole disc), the pins and the
/// camera. Pointer events only move retained layers. While active, up to 12
/// pins pulse as in v1.2.0 (Reduce Motion and disabled ambient motion stop
/// them; nothing animates while hidden). The layer is decorative to the hover pass.
///
/// Earth's pins are clocks (DESIGN §2): `pinPoint` places each at its
/// clock's city (this computer's clock follows its zone), `setPlates` shows
/// a clock plate beside each, and `setNight` draws day and night: four
/// night bands and the dashed terminator in `nightHost` under the header
/// veil and the pins, mapped to the camera at each settle and moved by one
/// transform per camera event in between, and the sun's mark.
final class WorldMapSurface {
    /// Content-box px per v1.2.0 map unit: its 440-unit viewport was scaled
    /// 1.14 on the source shell's plane, where one box px is
    /// HUDDesignGeometry.baseUnit design units.
    static let unitScale: CGFloat = 1.14 * 1920 * 1.15 / 1470
    /// The backdrop disc's square.
    static let size = HUDCentreBackdrop.frame.size
    static let center = CGPoint(x: size.width / 2, y: size.height / 2)
    /// The input circle (v1.2.0's round map), concentric with the disc.
    static let radius = WorldMapGeometry.radius * unitScale
    /// Pins are drawn out to here; beyond it the disc has faded out.
    static let visibleRadius = HUDCentreBackdrop.radius
    /// Map px per raster point (the v1.2.0 scale).
    static let rasterScale = unitScale
    /// The demo's 1× (whole world) up to the archive's 128× street level.
    static let zoomRange = WorldMapViewport.minZoom...WorldMapViewport.maxZoom
    /// v1.2.0 hit radius: the player arrow is larger than the round pins.
    static func pinHitRadius(_ style: MapPinStyle) -> CGFloat { (style == .player ? 13 : 9) * unitScale }
    /// Manhattan distance a press must travel before it pans (spec: > 3 px).
    static let dragThreshold: CGFloat = 3
    /// Pins that pulse at once (v1.2.0): the selected one first, then the newest.
    static let pulsingPinLimit = 12

    let layer = HUDDecorativeContentLayer()
    var onCamera: ((_ animated: Bool) -> Void)?
    var onPins: (() -> Void)?
    var onError: ((String) -> Void)?
    var onRecenter: (() -> Void)?
    var onPinStyleChanged: ((MapPinStyle) -> Void)?
    /// The Earth clock cities landed (`requestData`).
    var onCities: ((EarthCities) -> Void)?
    /// Where a pin is drawn and hit (normalised world units); the canvas
    /// places this computer's clock at its zone's place.
    var pinPoint: (MapPin) -> CGPoint = { CGPoint(x: $0.x, y: $0.y) }
    private(set) var camera: WorldMapViewport
    private(set) var selectedPinID: UUID?
    var pins: [MapPin] { store?.pins ?? [] }
    var isDragging: Bool { drag != nil }
    var isRasterSettledForVerification: Bool { raster.isSettled }
    /// v1.2.0's pin pulses now running: a live loop while the map is shown.
    var pulseAnimationCount: Int { WorldMapPinMarker.pulseCount(in: pinLayer) }
    private let store: WorldMapStore?
    private var accent: CGColor
    private let reduceMotion: () -> Bool
    private let ambient: () -> Bool
    private let loadsTerrain: Bool
    private let raster = WorldMapRasterController()
    private let rasterHost = CALayer()
    private let scrim = CALayer()
    private let pinLayer = CALayer()
    /// The clocks' plates, under every marker: a plate never covers a pin,
    /// though plates may overlap each other (the selected pin's on top).
    private let plateLayer = CALayer()
    private let fade = CALayer()
    /// Day and night (`setNight`): the bands and the terminator in map px for
    /// `nightCamera`, and the sun's mark, moved like a pin.
    private let nightHost = CALayer()
    private let nightBands: [CAShapeLayer]
    private let terminator = CAShapeLayer()
    private let sunMark = CAShapeLayer()
    private(set) var night: EarthNight?
    private var nightCamera: WorldMapViewport?
    private var nightSettle: DispatchWorkItem?
    /// Each clock's plate beside its marker, which side it stands on and
    /// its picture's origin (the hard shadow reaches left of the plate).
    private var plates: [UUID: CALayer] = [:]
    private var plateFlipped: [UUID: Bool] = [:]
    private var plateOrigins: [UUID: CGPoint] = [:]
    private var markers: [UUID: CALayer] = [:]
    private var markerStyles: [UUID: MapPinStyle] = [:]
    private var pulsingIDs: Set<UUID> = []
    /// What the pulses were last set up for; camera events that keep it skip them.
    private var pulseKey: (visible: Set<UUID>, selected: UUID?, running: Bool)?
    private var active = false
    private var terrain: WorldMapTerrain?
    private var countries: WorldMapCountries?
    private(set) var cities: EarthCities?
    private var terrainRequested = false
    private var contentsScale: CGFloat = 2
    private var drag: (start: CGPoint, camera: WorldMapViewport, moved: Bool)?
    private var relievedPaintCount = 0
    /// The one off-main loader of the maps' bundled data (Earth's terrain,
    /// countries and clock cities, the Terra map and its relief) and of
    /// Earth's clock plates; `releaseSharedData` empties its caches.
    static let loaderQueue = DispatchQueue(label: "EndfieldHUD.world-map", qos: .utility)
    private static var cachedTerrain: Result<WorldMapTerrain, Error>?
    private static var cachedCountries: Result<WorldMapCountries, Error>?
    private static var cachedCities: Result<EarthCities, Error>?

    init(store: WorldMapStore?, terrain: WorldMapTerrain? = nil, countries: WorldMapCountries? = nil, cities: EarthCities? = nil,
         loadsTerrain: Bool = true, accent: CGColor, reduceMotion: @escaping () -> Bool, ambient: @escaping () -> Bool) {
        self.store = store; self.terrain = terrain; self.countries = countries; self.cities = cities
        nightBands = MapOperationMetric.Earth.bandAlphas.indices.map { _ in CAShapeLayer() }
        self.loadsTerrain = loadsTerrain; self.accent = accent; self.reduceMotion = reduceMotion; self.ambient = ambient
        camera = Self.constrained(store?.viewport ?? WorldMapViewport())
        withoutActions {
            layer.name = "map.surface"; layer.bounds = CGRect(origin: .zero, size: Self.size); layer.masksToBounds = true
            fade.name = "map.fade"; fade.frame = layer.bounds; fade.contentsGravity = .resize
            layer.mask = fade
            rasterHost.name = "map.raster.host"; rasterHost.bounds = CGRect(origin: .zero, size: WorldMapGeometry.size)
            scrim.name = "map.scrim"; scrim.contentsGravity = .resize; scrim.isHidden = true
            pinLayer.name = "map.pins"; pinLayer.frame = layer.bounds
            plateLayer.name = "map.pins.plates"; plateLayer.frame = layer.bounds
            nightHost.name = "map.night"; nightHost.frame = layer.bounds; nightHost.isHidden = true
            for (index, band) in nightBands.enumerated() {
                band.name = "map.night.band"; band.frame = layer.bounds
                band.fillColor = MapOperationPalette.Earth.night.copy(alpha: MapOperationMetric.Earth.bandAlphas[index])
                nightHost.addSublayer(band)
            }
            terminator.name = "map.night.terminator"; terminator.frame = layer.bounds; terminator.fillColor = nil
            terminator.lineWidth = MapOperationMetric.Earth.terminatorWidth; terminator.lineDashPattern = MapOperationMetric.Earth.terminatorDash
            nightHost.addSublayer(terminator)
            sunMark.name = "map.night.sun"; sunMark.isHidden = true; sunMark.fillColor = nil
            rasterHost.addSublayer(raster.layer)
            [rasterHost, nightHost, sunMark, scrim, plateLayer, pinLayer].forEach(layer.addSublayer)
        }
        raster.setData(terrain: terrain, countries: countries)
        raster.configure(dark: true, accent: accent, contentsScale: contentsScale * Self.rasterScale)
        applyNightAccent(accent)
        applyCamera(animated: false, notify: false)
    }

    // MARK: Camera geometry (map px)

    /// Map px per world unit at `zoom` (the world is 2 : 1).
    static func unit(_ zoom: Double) -> CGSize {
        CGSize(width: 440 * zoom * Double(rasterScale), height: 220 * zoom * Double(rasterScale))
    }

    /// Zoom within `zoomRange`, west/east wrap; the poles stay inside
    /// v1.2.0's viewport square once the world is taller than it, so the
    /// camera moves as it did there (the disc's faded rim may show past a pole).
    static func constrained(_ value: WorldMapViewport) -> WorldMapViewport {
        var next = (try? value.normalized()) ?? WorldMapViewport()
        next.zoom = min(zoomRange.upperBound, max(zoomRange.lowerBound, next.zoom))
        let half = Double(WorldMapGeometry.center.y * unitScale) / Double(unit(next.zoom).height)
        next.centerY = half >= 0.5 ? 0.5 : min(1 - half, max(half, next.centerY))
        return next
    }

    static func screen(x: Double, y: Double, camera: WorldMapViewport) -> CGPoint {
        let unit = unit(camera.zoom)
        var dx = x - camera.centerX; dx -= dx.rounded()
        return CGPoint(x: center.x + dx * unit.width, y: center.y + (y - camera.centerY) * unit.height)
    }

    static func world(at point: CGPoint, camera: WorldMapViewport) -> CGPoint {
        let unit = unit(camera.zoom)
        return CGPoint(x: camera.centerX + Double(point.x - center.x) / unit.width,
                       y: camera.centerY + Double(point.y - center.y) / unit.height)
    }

    static func panned(_ camera: WorldMapViewport, by delta: CGPoint) -> WorldMapViewport {
        guard delta.x.isFinite, delta.y.isFinite else { return camera }
        let unit = unit(camera.zoom)
        var next = camera
        next.centerX -= Double(delta.x) / unit.width; next.centerY -= Double(delta.y) / unit.height
        return constrained(next)
    }

    /// Keeps the world point under `point` in place (unless a pole stops it).
    static func zoomed(_ camera: WorldMapViewport, at point: CGPoint, factor: Double) -> WorldMapViewport {
        guard point.x.isFinite, point.y.isFinite, factor.isFinite, factor > 0 else { return camera }
        let anchor = world(at: point, camera: camera)
        var next = camera
        next.zoom = min(zoomRange.upperBound, max(zoomRange.lowerBound, camera.zoom * factor))
        let unit = unit(next.zoom)
        next.centerX = anchor.x - Double(point.x - center.x) / unit.width
        next.centerY = anchor.y - Double(point.y - center.y) / unit.height
        return constrained(next)
    }

    /// Inside the input circle (map px): only there do presses, wheel and pins count.
    static func contains(_ point: CGPoint) -> Bool { contains(point, within: radius) }

    private static func contains(_ point: CGPoint, within limit: CGFloat) -> Bool {
        point.x.isFinite && point.y.isFinite && hypot(point.x - center.x, point.y - center.y) <= limit
    }

    func screen(_ world: CGPoint) -> CGPoint { Self.screen(x: world.x, y: world.y, camera: camera) }
    func world(at point: CGPoint) -> CGPoint { Self.world(at: point, camera: camera) }
    var canZoomIn: Bool { camera.zoom < Self.zoomRange.upperBound }
    var canZoomOut: Bool { camera.zoom > Self.zoomRange.lowerBound }

    // MARK: Lifecycle

    /// Backing scale of a map px; the raster is painted at its own point scale.
    func setContentsScale(_ value: CGFloat) {
        guard value.isFinite, value > 0, value != contentsScale else { return }
        contentsScale = value
        raster.configure(dark: true, accent: accent, contentsScale: value * Self.rasterScale)
        withoutActions { markers.values.forEach { $0.sublayers?.forEach { $0.contentsScale = value } } }
    }

    /// The theme colour of the highlighted country, the terminator and the
    /// sun's mark (a page build passes the current accent; an unchanged one costs nothing).
    func setAccent(_ value: CGColor) {
        applyNightAccent(value)
        guard value != accent else { return }
        accent = value
        raster.configure(dark: true, accent: value, contentsScale: contentsScale * Self.rasterScale)
    }

    /// A subtle dark veil over the top of the circle, behind the module
    /// header drawn there, down to `bottom` (map px) and fading out over
    /// `headerScrim`'s feather below it. One cached column image, stretched across.
    func setHeaderScrim(bottom: CGFloat) {
        guard let scrimImage = Self.headerScrim(bottom: bottom) else { return }
        withoutActions { scrim.frame = scrimImage.frame; scrim.contents = scrimImage.image; scrim.isHidden = false }
    }

    /// The header veil's column image and its frame in map px (the Terra map
    /// shows the same, denser): `alpha` down to `bottom`, or with a
    /// `shoulder` from `alpha` at the top to the shoulder's alpha `rise` px
    /// above `bottom`; then a fade to clear over `feather` below `bottom`.
    static func headerScrim(bottom: CGFloat, feather: CGFloat = 32, alpha: CGFloat = 0.5,
                            shoulder: (rise: CGFloat, alpha: CGFloat)? = nil) -> (image: CGImage?, frame: CGRect)? {
        let frame = CGRect(x: 0, y: 0, width: size.width, height: bottom + feather)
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

    /// Starts the bounded painter (and the one-time data load) before input is enabled.
    func prepareForPresentation() {
        if fade.contents == nil { withoutActions { fade.contents = HUDCentreBackdrop.mask } }
        raster.activate()
        requestData()
    }

    /// The module is shown and takes input: pins may pulse.
    func activate() {
        guard !active else { return }
        active = true
        withoutActions { updatePins(animated: false) }
    }

    func deactivate() {
        cancelDrag()
        endGesture()
        releaseWorkingSet()
        active = false; pulseKey = nil
        withoutActions { HUDMotion.removeAnimations(in: layer) }
    }

    /// Ends the painter's geographic working set while the map takes no
    /// input, as the 1.2 map did whenever module input stopped (including at
    /// the end of the opening). The image on screen stays; the next paint
    /// (a gesture, a style change) builds the working set again.
    func releaseWorkingSet() {
        raster.deactivate()
        // A painter's geometry spans tens of MB of short-lived allocations.
        // Once it is released (on the paint queue), return those free pages
        // once, off the main thread, as the closed HUD does for its views.
        guard raster.completedPaintCount != relievedPaintCount else { return }
        relievedPaintCount = raster.completedPaintCount
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { _ = malloc_zone_pressure_relief(nil, 0) }
    }

    /// The closed HUD keeps no map: the decoded terrain and country paths
    /// (about 10 MB), and the Terra map's relief and sector geometry (about
    /// 35 MB), are dropped and decoded again, off the main thread, when a map
    /// is next shown. Call off the main thread; it waits for a load.
    static func releaseSharedData() {
        loaderQueue.sync { cachedTerrain = nil; cachedCountries = nil; cachedCities = nil; TerraSurface.releaseCachedData() }
    }

    private func requestData() {
        guard terrain == nil || countries == nil || cities == nil, !terrainRequested, loadsTerrain else { return }
        terrainRequested = true
        Self.loaderQueue.async { [weak self] in
            if Self.cachedTerrain == nil { Self.cachedTerrain = Result { try WorldMapTerrain.load() } }
            if Self.cachedCountries == nil { Self.cachedCountries = Result { try WorldMapCountries.load() } }
            if Self.cachedCities == nil { Self.cachedCities = Result { try EarthCities.load() } }
            let terrain = Self.cachedTerrain!, countries = Self.cachedCountries!, cities = Self.cachedCities!
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                switch terrain {
                case .success(let data): self.terrain = data
                case .failure: self.onError?(L10n.text("Terrain data could not be loaded", "无法载入地形数据"))
                }
                switch countries {
                case .success(let data): self.countries = data
                case .failure: self.onError?(L10n.text("Country shapes could not be loaded", "无法载入地图轮廓"))
                }
                self.raster.setData(terrain: self.terrain, countries: self.countries)
                switch cities {
                case .success(let data):
                    guard self.cities == nil else { break }
                    self.cities = data
                    self.onCities?(data)
                case .failure: self.onError?(L10n.text("City data could not be loaded", "无法载入城市数据"))
                }
            }
        }
    }

    // MARK: Pointer and keyboard (map px)

    func beginDrag(at point: CGPoint) { drag = (point, camera, false) }

    func drag(to point: CGPoint) {
        guard var current = drag, point.x.isFinite, point.y.isFinite else { return }
        let delta = CGPoint(x: point.x - current.start.x, y: point.y - current.start.y)
        guard current.moved || abs(delta.x) + abs(delta.y) > Self.dragThreshold else { return }
        current.moved = true; drag = current
        let next = Self.panned(current.camera, by: delta)
        guard next != camera else { return }
        camera = next
        applyCamera(animated: false)
    }

    /// Ends a press. Returns its start point when it was a click, not a pan.
    @discardableResult func endDrag() -> CGPoint? {
        guard let current = drag else { return nil }
        drag = nil
        if current.moved { endGesture(); return nil }
        return current.start
    }

    /// An interrupted press neither pans further nor counts as a click. It
    /// ends without a settle (`deactivate` settles, and so does the canvas
    /// after `suspendInput` when the map stays shown); returns whether it moved the camera.
    @discardableResult func cancelDrag() -> Bool {
        guard let current = drag else { return false }
        drag = nil
        return current.moved
    }

    func zoom(at point: CGPoint, factor: Double, animated: Bool = false) {
        let next = Self.zoomed(camera, at: point, factor: factor)
        guard next != camera else { return }
        camera = next
        applyCamera(animated: animated && !reduceMotion())
    }

    func pan(by delta: CGPoint) {
        let next = Self.panned(camera, by: delta)
        guard next != camera else { return }
        camera = next
        applyCamera(animated: false)
    }

    /// Default zoom and centre (spec "Reset").
    func reset() {
        let next = Self.constrained(WorldMapViewport())
        guard next != camera else { return }
        camera = next
        applyCamera(animated: !reduceMotion())
        endGesture()
    }

    /// Centres the clicked terrain without changing zoom. The camera is
    /// committed first, so a failed save never claims a recenter.
    func recenter(at point: CGPoint) {
        let target = world(at: point)
        let next = Self.constrained(WorldMapViewport(centerX: target.x, centerY: target.y, zoom: camera.zoom))
        guard next != camera, let store else { return }
        do {
            try store.setViewport(next)
            camera = next
            applyCamera(animated: !reduceMotion())
            raster.finishGesture()
            settleNight()
            onRecenter?()
        } catch { onError?(error.localizedDescription) }
    }

    /// Final detail and one archive write once a gesture or key step settles.
    func endGesture() {
        raster.finishGesture()
        settleNight()
        guard let store else { return }
        do { try store.setViewport(camera) } catch { onError?(error.localizedDescription) }
    }

    // MARK: Pins

    /// The nearest pin within its hit radius of `point`; pins beyond the input circle are not hittable.
    func pin(at point: CGPoint) -> MapPin? {
        var best: (pin: MapPin, distance: CGFloat)?
        for pin in pins {
            let world = pinPoint(pin), p = Self.screen(x: world.x, y: world.y, camera: camera)
            guard Self.contains(p) else { continue }
            let distance = hypot(p.x - point.x, p.y - point.y)
            if distance < Self.pinHitRadius(pin.style), distance < best?.distance ?? .infinity { best = (pin, distance) }
        }
        return best?.pin
    }

    /// Adds a clock's yellow pin at its place (`MapPin.zone`, `MapPin.city`),
    /// selected (a picked city, so it is found) or not (this computer's
    /// first clock); nil when the store is missing or refuses it.
    @discardableResult func addClock(zone: String, city: String?, at place: CGPoint, select: Bool) -> MapPin? {
        guard let store else { return nil }
        do {
            let pin = try store.addClock(zone: zone, city: city, x: place.x, y: place.y)
            if select { selectedPinID = pin.id }
            pinsChanged()
            return pin
        } catch { onError?(error.localizedDescription); return nil }
    }

    @discardableResult func removePin(id: UUID) -> Bool {
        guard let store, pins.contains(where: { $0.id == id }) else { return false }
        do {
            try store.removePin(id: id)
            if selectedPinID == id { selectedPinID = nil }
            plates.removeValue(forKey: id)?.removeFromSuperlayer(); plateFlipped[id] = nil; plateOrigins[id] = nil
            pinsChanged()
            return true
        } catch { onError?(error.localizedDescription); return false }
    }

    /// Selects a pin; the selected pin cycles yellow → green → player arrow,
    /// with v1.2.0's short turn-in (Reduce Motion: an instant change).
    func activatePin(id: UUID) {
        guard pins.contains(where: { $0.id == id }) else { return }
        guard selectedPinID == id else { selectedPinID = id; pinsChanged(); return }
        guard let store else { return }
        do {
            guard let updated = try store.cyclePinStyle(id: id) else { return }
            pinsChanged()
            if active, !reduceMotion(), let marker = markers[id] { WorldMapPinMarker.playStyleChange(marker) }
            onPinStyleChanged?(updated.style)
        } catch { onError?(error.localizedDescription) }
    }

    func deselect() {
        guard selectedPinID != nil else { return }
        selectedPinID = nil
        pinsChanged()
    }

    var selectedPin: MapPin? { pins.first { $0.id == selectedPinID } }

    /// Places the pins again (`pinPoint` changed: this computer's zone moved).
    func placePins() { withoutActions { updatePins(animated: false) } }

    private func pinsChanged() {
        withoutActions { updatePins(animated: false); onPins?() }
    }

    // MARK: Earth clocks: plates and day and night

    /// Each clock's plate picture (painted on `loaderQueue`), beside its
    /// marker; a pin left out loses its plate. Installed without actions.
    func setPlates(_ pictures: [UUID: TerraMarkPicture]) {
        withoutActions {
            for (id, plate) in plates where pictures[id] == nil {
                plate.removeFromSuperlayer(); plates[id] = nil; plateFlipped[id] = nil; plateOrigins[id] = nil
            }
            for (id, picture) in pictures {
                let plate = plates[id] ?? {
                    let made = CALayer()
                    made.name = "map.pin.plate." + id.uuidString; made.isHidden = true
                    plateLayer.addSublayer(made); plates[id] = made
                    return made
                }()
                plate.contents = picture.image
                plate.contentsScale = CGFloat(picture.image.width) / max(1, picture.rect.width)
                plate.bounds = CGRect(origin: .zero, size: picture.rect.size)
                plateOrigins[id] = picture.rect.origin
                plateFlipped[id] = nil
            }
            updatePins(animated: false)
        }
    }

    /// The plates shown now, for verification and renders.
    var plateLayers: [CALayer] { Array(plates.values) }

    /// Beside the pin at `point` (map px): to its right, or to its left on
    /// the right part of the disc (the demo's `flip`); the side's frame
    /// changes only when the side does. The offset places the plate itself:
    /// its picture starts at the shadow left of it (the picture's origin),
    /// and on the left side the plate's right edge is the picture's.
    private func place(_ plate: CALayer, of id: UUID, at point: CGPoint, depth: CGFloat, animated: Bool) {
        typealias E = MapOperationMetric.Earth
        let ds = MapOperationMetric.demoScale
        let flipped = point.x > Self.size.width * E.plateFlipShare
        if plateFlipped[id] != flipped {
            plateFlipped[id] = flipped
            let origin = plateOrigins[id] ?? .zero, width = max(1, plate.bounds.width)
            plate.anchorPoint = CGPoint(x: flipped ? 1 + E.plateOffset.x * ds / width : -(E.plateOffset.x * ds + origin.x) / width,
                                        y: -(E.plateOffset.y * ds + origin.y) / max(1, plate.bounds.height))
        }
        if plate.zPosition != depth { plate.zPosition = depth }
        if plate.isHidden { plate.isHidden = false }
        Self.move(plate, to: point, animated: animated)
    }

    /// Day and night at `night`'s time (nil hides them): mapped to the camera at once.
    func setNight(_ value: EarthNight?) {
        night = value
        withoutActions {
            nightHost.isHidden = value == nil; sunMark.isHidden = value == nil
            if value == nil { nightBands.forEach { $0.path = nil }; terminator.path = nil; nightCamera = nil }
        }
        guard value != nil else { nightSettle?.cancel(); nightSettle = nil; return }
        mapNight()
    }

    /// Earth hidden: the night's paths and the plates go (the raster image stays, D56).
    func releaseNight() {
        setNight(nil)
        withoutActions { plates.values.forEach { $0.removeFromSuperlayer() } }
        plates = [:]; plateFlipped = [:]; plateOrigins = [:]
    }

    private func applyNightAccent(_ value: CGColor) {
        let ink = value.copy(alpha: MapOperationMetric.Earth.terminatorAlpha)
        guard terminator.strokeColor != ink else { return }
        withoutActions {
            terminator.strokeColor = ink
            sunMark.strokeColor = value
            (sunMark.sublayers?.first as? CAShapeLayer)?.fillColor = value
        }
    }

    /// Maps the bands and the terminator to the camera (map px): the
    /// longitudes the disc shows, sampled finer when zoomed in, and a margin
    /// for the gesture until the next settle, so a drag or a zoom-out never
    /// uncovers the night's end (`MapOperationRules.Earth.nightMarginCoarsening`).
    private func mapNight() {
        guard let night else { return }
        typealias Rules = MapOperationRules.Earth
        let unit = Self.unit(camera.zoom)
        // The disc's longitudes in the camera's unwrapped frame.
        let west = EarthPlace.longitude(worldX: camera.centerX - Double(Self.center.x) / unit.width)
        let east = EarthPlace.longitude(worldX: camera.centerX + Double(Self.size.width - Self.center.x) / unit.width)
        let step = min(Rules.terminatorStep, (east - west) / Rules.terminatorSamples)
        let marginStep = min(Rules.terminatorStep, step * Rules.nightMarginCoarsening)
        let margin = east - west
        // Half the widest view's longitudes: a zoom-out about any point of the disc stays inside.
        let reach = max(margin, Double(Self.size.width / Self.unit(Self.zoomRange.lowerBound).width) * Rules.halfTurn)
        let spans: [(west: Double, east: Double, step: Double)] = [
            (west - reach, west - margin, Rules.nightReachStep), (west - margin, west, marginStep), (west, east, step),
            (east, east + margin, marginStep), (east + margin, east + reach, Rules.nightReachStep)]
        func mapped(_ points: [CGPoint], closed: Bool) -> CGPath {
            let path = CGMutablePath()
            path.addLines(between: points.map { CGPoint(x: Self.center.x + ($0.x - camera.centerX) * unit.width,
                                                        y: Self.center.y + ($0.y - camera.centerY) * unit.height) })
            if closed { path.closeSubpath() }
            return path
        }
        withoutActions {
            for (index, band) in nightBands.enumerated() {
                band.path = mapped(night.outline(night.edge(band: Rules.nightBandDegrees[index], spans: spans)), closed: true)
            }
            terminator.path = mapped(night.edge(band: 0, spans: spans), closed: false)
            nightHost.removeAllAnimations()
            nightHost.position = Self.center; nightHost.setAffineTransform(.identity)
            let ds = MapOperationMetric.demoScale, E = MapOperationMetric.Earth.self
            let mark = CGMutablePath()
            mark.addEllipse(in: CGRect(x: -E.sunRadius * ds, y: -E.sunRadius * ds, width: 2 * E.sunRadius * ds, height: 2 * E.sunRadius * ds))
            sunMark.path = mark
            sunMark.lineWidth = E.sunLine * ds
            let dot = sunMark.sublayers?.first as? CAShapeLayer ?? {
                let made = CAShapeLayer(); sunMark.addSublayer(made); return made
            }()
            dot.path = CGPath(rect: CGRect(x: -E.sunDot * ds / 2, y: -E.sunDot * ds / 2, width: E.sunDot * ds, height: E.sunDot * ds), transform: nil)
            dot.fillColor = sunMark.strokeColor
        }
        nightCamera = camera
        moveNight(animated: false)
    }

    /// The night follows a pan or zoom with one transform from the camera
    /// it was mapped for (as the raster does) and the sun's mark moves like a pin.
    private func moveNight(animated: Bool) {
        guard let night, let basis = nightCamera else { return }
        let scale = CGFloat(camera.zoom / basis.zoom), unit = Self.unit(camera.zoom)
        var dx = basis.centerX - camera.centerX; dx -= dx.rounded()
        let position = CGPoint(x: Self.center.x + dx * unit.width, y: Self.center.y + (basis.centerY - camera.centerY) * unit.height)
        WorldMapLayerCoordinates.apply(nightHost, position: position, transform: CGAffineTransform(scaleX: scale, y: scale),
                                       from: animated ? WorldMapLayerCoordinates.capture(nightHost) : nil)
        Self.move(sunMark, to: screen(night.sun), animated: animated)
    }

    /// Maps the night again once the camera settles; after an animated
    /// camera (a zoom button, Reset, a recentre) once its motion has played.
    private func settleNight() {
        nightSettle?.cancel(); nightSettle = nil
        guard night != nil else { return }
        let now = CACurrentMediaTime()
        let ends = (nightHost.animationKeys() ?? []).compactMap { nightHost.animation(forKey: $0) }
            .map { ($0.beginTime > 0 ? $0.beginTime : now) + $0.duration }.max() ?? now
        // Nothing moved since the night was mapped (a HUD close, a module leave): it stays as it is.
        guard ends > now else { if nightCamera != camera { mapNight() }; return }
        let work = DispatchWorkItem { [weak self] in self?.nightSettle = nil; self?.mapNight() }
        nightSettle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (ends - now), execute: work)
    }

    // MARK: Layers

    /// The raster square follows its own constrained camera; the host maps it
    /// onto the map camera (scale, wrap and the vertical polar offset). The
    /// owner's chrome updates join the same transaction: one commit per event.
    private func applyCamera(animated: Bool, notify: Bool = true) {
        let r = WorldMapGeometry.constrained(camera), unit = Self.unit(camera.zoom)
        var dx = r.centerX - camera.centerX; dx -= dx.rounded()
        let scale = Self.rasterScale * CGFloat(camera.zoom / r.zoom)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        raster.update(viewport: r, animated: animated)
        WorldMapLayerCoordinates.apply(rasterHost,
            position: CGPoint(x: Self.center.x + dx * unit.width, y: Self.center.y + (r.centerY - camera.centerY) * unit.height),
            transform: CGAffineTransform(scaleX: scale, y: scale),
            from: animated ? WorldMapLayerCoordinates.capture(rasterHost) : nil)
        updatePins(animated: animated)
        moveNight(animated: animated)
        if notify { onCamera?(animated) }
        CATransaction.commit()
    }

    /// v1.2.0's pins: those on the disc are drawn and fade out with it. The
    /// selected pin is above the others with a brighter ring; up to 12 pins pulse.
    private func updatePins(animated: Bool) {
        var visible: [MapPin] = []
        for pin in pins {
            let world = pinPoint(pin), point = Self.screen(x: world.x, y: world.y, camera: camera)
            guard Self.contains(point, within: Self.visibleRadius) else { continue }
            visible.append(pin)
            let marker = markers[pin.id] ?? makeMarker(pin.id)
            if markerStyles[pin.id] != pin.style {
                WorldMapPinMarker.style(marker, as: pin.style, contentsScale: contentsScale); markerStyles[pin.id] = pin.style
            }
            let z: CGFloat = pin.id == selectedPinID ? 1 : 0
            if marker.zPosition != z { marker.zPosition = z }
            Self.move(marker, to: point, animated: animated)
            if let plate = plates[pin.id] { place(plate, of: pin.id, at: point, depth: z, animated: animated) }
        }
        let ids = Set(visible.map(\.id))
        for id in Array(markers.keys) where !ids.contains(id) {
            markers.removeValue(forKey: id)?.removeFromSuperlayer(); markerStyles.removeValue(forKey: id)
        }
        // A plate off the disc hides with its marker and keeps its picture.
        for (id, plate) in plates where !ids.contains(id) && !plate.isHidden { plate.isHidden = true }
        let pulses = active && !reduceMotion() && ambient()
        if let key = pulseKey, key.visible == ids, key.selected == selectedPinID, key.running == pulses { return }
        if pulseKey.map({ $0.visible != ids || $0.selected != selectedPinID }) ?? true {
            pulsingIDs = WorldMapPinMarker.pulsing(visible.map { ($0.id, $0.id == selectedPinID, $0.createdAt) }, limit: Self.pulsingPinLimit)
        }
        pulseKey = (ids, selectedPinID, pulses)
        for pin in visible {
            guard let marker = markers[pin.id] else { continue }
            WorldMapPinMarker.setPulse(marker, pulsing: pulses && pulsingIDs.contains(pin.id), selected: pin.id == selectedPinID)
        }
    }

    /// Moves a marker with the camera. Pointer events only set the
    /// position; an animated camera eases from what is on screen now.
    static func move(_ item: CALayer, to point: CGPoint, animated: Bool) {
        if animated {
            WorldMapLayerCoordinates.apply(item, position: point, transform: .identity, from: WorldMapLayerCoordinates.capture(item))
            return
        }
        if item.animation(forKey: "position") != nil { item.removeAnimation(forKey: "position") }
        if item.position != point { item.position = point }
    }

    /// A v1.2.0 marker (`WorldMapPinMarker`) in the pin layer.
    private func makeMarker(_ id: UUID) -> CALayer {
        let marker = WorldMapPinMarker.make(name: "map.pin." + id.uuidString, contentsScale: contentsScale)
        pinLayer.addSublayer(marker); markers[id] = marker
        return marker
    }

    private func withoutActions(_ body: () -> Void) {
        CATransaction.begin(); CATransaction.setDisableActions(true); body(); CATransaction.commit()
    }
}
