import CoreGraphics
import CryptoKit
import Foundation

/// Where the OEM loader keeps its files, what is built in and whether it may download.
struct OEMLoaderEnvironment {
    /// The download session's configuration; tests pass URLProtocol fixtures.
    var configuration: () -> URLSessionConfiguration
    var cacheDirectory: URL
    var allowsNetwork: Bool
    /// The built-in snapshot, read before the disk cache; with none, only
    /// the cache and the network (the HUD's tests and previews by default).
    var bundle: OEMBundle? = nil
    /// The release check's clock (`OEMRules.Channel.checkInterval`).
    var now: () -> Date = Date.init

    /// The app's: `~/Library/Caches/com.ddduoduo.EndfieldHUD/OEM` (D4) over
    /// the app's built-in snapshot. A diagnostic run (UI test, smoke test,
    /// renders) makes no network calls and keeps its files in a temporary
    /// folder of its own; it still opens the built-in snapshot.
    static func live(arguments: [String] = CommandLine.arguments) -> OEMLoaderEnvironment {
        let diagnostic = ArchiveStore.isDiagnostic(arguments)
        return OEMLoaderEnvironment(configuration: { .ephemeral },
                                    cacheDirectory: diagnostic ? diagnosticDirectory : applicationDirectory(), allowsNetwork: !diagnostic,
                                    bundle: OEMBundle.app())
    }

    static func applicationDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        return caches.appendingPathComponent(OEMRules.Cache.folder, isDirectory: true)
    }

    private static let diagnosticDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("EndfieldHUD-OEM-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
}

/// One image the map wants: a tile or an icon at a decoded size.
struct OEMImageRequest: Hashable {
    /// Where the built-in snapshot keeps the image (`OEMBundle`).
    enum Local: Hashable {
        case icon(sha256: String)
        case tile(region: String, floor: String, tile: OEMTile, version: String)
    }

    let url: URL
    /// The decoded image's longest side in pixels (smaller images keep their size).
    let maximumPixelSize: Int
    /// The downloaded bytes' key on disk. A tile with a `?v=` key (a hash of
    /// its content) is kept by its region, layer, tile and key, so an
    /// unchanged tile keeps its copy across OEM releases although its URL
    /// names the game build; anything else by its URL (an icon's path holds
    /// its own SHA-256, and a tile without a key may change under one URL).
    let storeKey: String
    let local: Local?

    init(url: URL, maximumPixelSize: Int, storeKey: String? = nil, local: Local? = nil) {
        self.url = url; self.maximumPixelSize = maximumPixelSize
        self.storeKey = storeKey ?? url.absoluteString
        self.local = local
    }

    /// The in-memory key.
    var key: String { storeKey + "#" + String(maximumPixelSize) }

    static func tile(_ tile: OEMTile, of layer: OEMTileLayer, maximumPixelSize: Int = OEMRules.Tile.imagePixels) -> OEMImageRequest? {
        guard let address = layer.address(for: tile) else { return nil }
        guard let version = address.version else { return OEMImageRequest(url: address.url, maximumPixelSize: maximumPixelSize) }
        let storeKey = ["tile", layer.regionID, layer.isSatellite ? "satellite" : "floor", layer.id,
                        String(tile.z), String(tile.x), String(tile.y), version].joined(separator: "/")
        let builtIn = !layer.isSatellite && OEMRules.Bundle.tileZooms.contains(tile.z) && OEMRelease.isSafeIdentifier(version)
        return OEMImageRequest(url: address.url, maximumPixelSize: maximumPixelSize, storeKey: storeKey,
                               local: builtIn ? .tile(region: layer.regionID, floor: layer.id, tile: tile, version: version) : nil)
    }

    static func icon(_ path: String, maximumPixelSize: Int) -> OEMImageRequest? {
        OEMPath.url(path).map { icon($0, maximumPixelSize: maximumPixelSize) }
    }

    /// An icon whose address was checked already (`OEMType.iconURL`).
    static func icon(_ url: URL, maximumPixelSize: Int) -> OEMImageRequest {
        OEMImageRequest(url: url, maximumPixelSize: maximumPixelSize, local: OEMBundle.iconSHA256(url.path).map { .icon(sha256: $0) })
    }
}

/// The built-in snapshot (`Resources/OEM`, `OEMRules.Bundle`), read-only and
/// read on the loader's queue only. Release apps read their own signed
/// bundle; development builds, the HUD's tests and the previews read the
/// source folder (`HUDResources`). Files are found by their content, so a
/// snapshot older than the live release still serves whatever did not change:
/// JSON by its SHA-256 (checked on every read), icons by the SHA-256 in OEM's
/// path (PNG, which macOS 10.15 reads), map images by their region, floor,
/// tile and `?v=` key.
struct OEMBundle {
    let root: URL

    /// The app's snapshot, or nil when it has none.
    static func app() -> OEMBundle? { HUDResources.url(for: OEMRules.Bundle.folder).map { OEMBundle(root: $0) } }

    /// The SHA-256 in an icon's path (`/marker/assets/<sha256>/…`).
    static func iconSHA256(_ path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let index = parts.firstIndex(of: "assets"), index + 1 < parts.count else { return nil }
        let sha = String(parts[index + 1])
        return OEMAsset.isSHA256(sha) ? sha : nil
    }

    /// The channel as it was served for the snapshot, as a record that is
    /// due for its check: the first run opens the built-in release, and the
    /// online check then decides.
    func channelRecord() -> OEMDiskCache.ChannelRecord? {
        guard let body = read(OEMRules.Bundle.channelFile, maximum: OEMRules.Network.channelMaximumBytes) else { return nil }
        return OEMDiskCache.ChannelRecord(etag: nil, body: body, checked: .distantPast)
    }

    /// A release file with the asset's size and SHA-256.
    func json(_ asset: OEMAsset) -> Data? {
        guard OEMAsset.isSHA256(asset.sha256),
              let data = try? WorldMapBinaryReader.data(at: root.appendingPathComponent("data/" + asset.sha256 + ".json"),
                                                         bytes: asset.bytes...asset.bytes),
              OEMDiskCache.matches(data, asset) else { return nil }
        return data
    }

    func icon(sha256: String) -> Data? {
        OEMAsset.isSHA256(sha256) ? read("icons/" + sha256 + ".png", maximum: OEMRules.Network.imageMaximumBytes) : nil
    }

    func tile(region: String, floor: String, tile: OEMTile, version: String) -> Data? {
        guard [region, floor, version].allSatisfy(OEMRelease.isSafeIdentifier) else { return nil }
        let name = "tiles/\(region)/\(floor)/\(tile.z)/\(tile.x)_\(tile.y)_\(version).webp"
        return read(name, maximum: OEMRules.Network.imageMaximumBytes)
    }

    func image(_ local: OEMImageRequest.Local) -> Data? {
        switch local {
        case .icon(let sha): return icon(sha256: sha)
        case .tile(let region, let floor, let tile, let version): return self.tile(region: region, floor: floor, tile: tile, version: version)
        }
    }

    /// Small Atlos tables only. The imagery and meshes stay on demand.
    func atlos(_ name: String) -> Data? {
        guard OEMRelease.isSafeIdentifier(name) else { return nil }
        return read(OEMRules.Bundle.atlos + name + ".json", maximum: OEMRules.Layer.jsonMaximumBytes)
    }

    private func read(_ name: String, maximum: Int) -> Data? {
        try? WorldMapBinaryReader.data(at: root.appendingPathComponent(name), bytes: 1...maximum)
    }
}

/// OEM's downloads: the release (channel, manifest, types, place names), a
/// region's points and labels, and the map's images. Main thread only, except
/// where noted.
///
/// - One long-lived `OEMTransport` session to OEM's host only, at most
///   `OEMRules.Network.concurrency` files at a time (JSON first, then images).
/// - Images follow the wanted set (as `ArchiveGalleryThumbnails` does for
///   posters): each `setWanted` replaces it, newest view first; requests it no
///   longer holds are cancelled, in flight or waiting. Decoded images are held in
///   memory within `OEMRules.Cache.memoryBytes`.
/// - Every file is looked for in memory, then in the built-in snapshot
///   (`OEMBundle`), then in `OEMDiskCache`, and only then downloaded, so the
///   built-in or last release and their images work offline.
/// - The channel is asked at most once per `OEMRules.Channel.checkInterval`;
///   with no channel kept, or a kept one older than the built-in release (or
///   whose manifest is gone after an app update), the built-in channel opens
///   the built-in release first and is checked at once.
/// - Disk reads, checks and decodes run on one utility queue; results land on
///   the main run loop (`HUDMainRunLoop`). After `close`, nothing more lands.
///   A listener on a page that may be leaving checks `isTransitioning` (or has
///   stopped at `suspendInput`) before it draws what lands. Memory keeps an
///   image only while its cache does (after a memory note from macOS it can
///   keep nothing at all), so a listener keeps the image it is handed until
///   it draws it, never counting on `image(for:)` to find it later
final class OEMLoader {
    /// ImageIO reads WebP from macOS 11; every OEM image is WebP, so on older
    /// systems the module shows that it needs macOS 11 or later (D3).
    static let decodesWebP = HUDImageDecoder.canDecode("org.webmproject.webp")
    static var userAgent: String { OEMRules.Network.userAgentProduct + "/" + HUDAboutInformation.current().version }

    /// An image landed (or one wanted failed: the request is dropped, a
    /// missing tile stays transparent). Main thread.
    var onImage: ((OEMImageRequest, Result<CGImage, OEMLoadError>) -> Void)?

    private(set) var satellitePairs: [String: OEMSatellite.Pair] = [:]
    private var satelliteChecked: Date?
    private var checkingSatellite = false
    var onSatelliteChange: (() -> Void)?

    let environment: OEMLoaderEnvironment
    /// The 3D Map's files (OEM's Layered preview), with their own session and pacing.
    let layers: OEMLayerLoader
    private let transport: OEMTransport
    private let io = DispatchQueue(label: "EndfieldHUD.OEMLoader", qos: .utility)
    /// Used only on `io`.
    private let disk: OEMDiskCache
    private let bundle: OEMBundle?
    private let memory: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = OEMRules.Cache.memoryCount
        cache.totalCostLimit = OEMRules.Cache.memoryBytes
        return cache
    }()
    private final class Box { let image: CGImage; init(_ image: CGImage) { self.image = image } }

    /// Raised by `close`: work started before it lands nowhere.
    private var generation = 0
    private var active = 0
    private var jsonQueue: [(Int) -> Void] = []
    private var wanted: [OEMImageRequest] = [], wantedKeys: Set<String> = []
    private var pending: [OEMImageRequest] = []
    private var inFlight: [String: Work] = [:]
    /// Images the host lacks (4xx), that could not be read, or (with no
    /// network) are not on disk, until `close`; server errors and a lost
    /// connection are tried again by the next `setWanted`.
    private var failed: Set<String> = []
    private var releaseWaiters: [(Result<OEMRelease, OEMLoadError>) -> Void] = []
    private var regionWaiters: [String: [(Result<OEMRegionContent, OEMLoadError>) -> Void]] = [:]

    var pendingCount: Int { pending.count }
    var inFlightCount: Int { inFlight.count }
    var wantedCount: Int { wanted.count }
    /// Files downloading, reading or decoding (JSON and images).
    var activeCount: Int { active }

    init(environment: OEMLoaderEnvironment = .live()) {
        self.environment = environment
        transport = OEMTransport(configuration: environment.configuration, userAgent: Self.userAgent)
        disk = OEMDiskCache(root: environment.cacheDirectory)
        bundle = environment.bundle
        layers = OEMLayerLoader(environment: environment)
    }

    deinit { transport.invalidate() }

    /// HUD close: every request is cancelled, held images are released and
    /// the session is closed (a later request opens a new one). Waiting
    /// completions are dropped; nothing started before lands, and work
    /// already queued on `io` (a JSON file or an image waiting behind a
    /// decode) can no longer start a download: the transport refuses every
    /// fetch of an earlier generation.
    func close() {
        precondition(Thread.isMainThread)
        generation &+= 1
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll(); active = 0
        jsonQueue.removeAll(); wanted.removeAll(); wantedKeys.removeAll(); pending.removeAll(); failed.removeAll()
        releaseWaiters.removeAll(); regionWaiters.removeAll()
        checkingSatellite = false
        onSatelliteChange = nil
        memory.removeAllObjects()
        transport.invalidate(generation: generation)
        layers.close()
    }

    /// Check the website independently of SDK releases. Never hold up the
    /// map for either request. A new bundled snapshot supersedes old records.
    func checkSatellite() {
        precondition(Thread.isMainThread)
        let now = environment.now()
        guard let bundle, !checkingSatellite, OEMRules.Channel.due(since: satelliteChecked, now: now) else { return }
        checkingSatellite = true
        enqueueJSON { [self] generation, done in
            io.async { [self] in
                let base = bundle.atlos("sources").flatMap { OEMSatellite.entry(in: $0) }
                let record = base.flatMap { disk.satelliteRecord(bundled: $0) }
                let saved = record.flatMap { OEMSatellite.pairs($0.tables, replacing: OEMSatellite.bundledPairs) }
                let current = saved != nil || record?.script == base ? record : nil
                DispatchQueue.main.async { [self] in
                    guard generation == self.generation else { return }
                    if let saved, satellitePairs.isEmpty {
                        satellitePairs = saved
                        onSatelliteChange?()
                    }
                    guard let base, environment.allowsNetwork, OEMRules.Channel.due(since: current?.checked, now: now) else {
                        satelliteChecked = current?.checked ?? now
                        checkingSatellite = false
                        done()
                        return
                    }
                    fetchSatellite(bundled: base, current: current, now: now, generation: generation, done: done)
                }
            }
        }
    }

    private func fetchSatellite(bundled: URL, current: OEMSatellite.Record?, now: Date, generation: Int, done: @escaping () -> Void) {
        typealias Site = OEMRules.Atlos
        let previous = satellitePairs
        func finish(_ record: OEMSatellite.Record?, pairs: [String: OEMSatellite.Pair]? = nil) {
            DispatchQueue.main.async { [self] in
                guard generation == self.generation else { return }
                checkingSatellite = false
                satelliteChecked = now
                if let record { io.async { [self] in disk.storeSatellite(record) } }
                if let pairs {
                    satellitePairs = pairs
                    onSatelliteChange?()
                }
                done()
            }
        }
        transport.fetch(Site.page, cap: Site.pageMaximumBytes, kind: .page, etag: current?.validators.etag,
                        lastModified: current?.validators.lastModified, generation: generation) { [self] result in
            guard case .success(let page) = result else { finish(nil); return }
            let existing = current?.script ?? bundled
            guard let script = page.notModified ? current?.script : OEMSatellite.entry(in: page.data) else { finish(nil); return }
            let validators = page.notModified ? current?.validators ?? page.validators : page.validators
            func updated(_ tables: [String: OEMSatellite.Table]) -> OEMSatellite.Record {
                OEMSatellite.Record(bundled: bundled, script: script, validators: validators, checked: now, tables: tables)
            }
            if script == existing {
                finish(updated(current?.tables ?? [:]))
                return
            }
            transport.fetch(script, cap: Site.scriptMaximumBytes, kind: .script, generation: generation) { [self] result in
                guard case .success(let response) = result else { finish(nil); return }
                io.async {
                    guard let tables = OEMSatellite.tables(in: response.data),
                          let pairs = OEMSatellite.pairs(tables, replacing: previous.isEmpty ? OEMSatellite.bundledPairs : previous) else { finish(nil); return }
                    finish(updated(tables), pairs: pairs)
                }
            }
        }
    }

    // MARK: Release and region data

    /// The current release: the channel (revalidated with its ETag, at most
    /// once per `OEMRules.Channel.checkInterval`), its manifest (checked
    /// against the channel's SHA-256 and size), the types, the place names
    /// for `locale` (an OEM locale, `OEMLocale.requested`) and the built-in
    /// type names (`OEMTypeNames`). Offline, or between
    /// checks, the last release kept (the built-in one when it is newer, or
    /// when nothing is kept) is used; with neither the result is
    /// `unavailable`. A manifest of another schema keeps the last release
    /// this build reads, marked `updateNeeded` (Q19) until a check finds one
    /// it reads, or is the `updateNeeded` failure when there is none.
    func loadRelease(locale: String, completion: @escaping (Result<OEMRelease, OEMLoadError>) -> Void) {
        precondition(Thread.isMainThread)
        releaseWaiters.append(completion)
        guard releaseWaiters.count == 1 else { return }
        let generation = self.generation
        loadManifest { [self] result in
            guard generation == self.generation else { return }
            switch result {
            case .failure(let error): finishRelease(.failure(error))
            case .success(let found):
                let manifest = found.manifest
                layers.index = manifest.layers ?? .empty
                var types: Result<(OEMTypes, OEMTypeNames?), OEMLoadError>?, places: Result<OEMPlaces, OEMLoadError>?
                let resolved = manifest.locale(for: locale)
                func combine() {
                    guard let types, places != nil || manifest.locales[resolved] == nil else { return }
                    // Place names that fail leave the labels on their IDs' last segments.
                    finishRelease(types.map {
                        OEMRelease(manifest: manifest, types: $0.0, places: try? places?.get(), names: $0.1, updateNeeded: found.updateNeeded)
                    })
                }
                // The built-in type names are read with the types, on `io`.
                file(manifest.types, parse: { (try OEMTypes.decode($0), OEMTypeNames.builtIn()) }) { types = $0; combine() }
                if let asset = manifest.locales[resolved] {
                    file(asset, parse: { try OEMPlaces.decode($0, locale: resolved) }) { places = $0; combine() }
                }
            }
        }
    }

    /// Place names in another locale for a loaded release (the app language changed).
    func loadPlaces(locale: String, release: OEMRelease, completion: @escaping (Result<OEMPlaces, OEMLoadError>) -> Void) {
        precondition(Thread.isMainThread)
        let resolved = release.manifest.locale(for: locale)
        guard let asset = release.manifest.locales[resolved] else { completion(.failure(.unavailable)); return }
        file(asset, parse: { try OEMPlaces.decode($0, locale: resolved) }, completion: completion)
    }

    /// Every point file and the label file of `region`, all or nothing, and
    /// its area outlines and routes (a failed outline file leaves the areas
    /// without one, a failed route file its area without routes). Each file
    /// is parsed on `io`; once the last lands, the content is assembled on
    /// `io` too (duplicates, the panel's sections and totals, the route index
    /// and its trails) and lands on main in one step, unless the loader
    /// closed meanwhile.
    func loadRegion(_ region: OEMRegion, release: OEMRelease, completion: @escaping (Result<OEMRegionContent, OEMLoadError>) -> Void) {
        precondition(Thread.isMainThread)
        let key = release.manifest.releaseId + "/" + region.id
        regionWaiters[key, default: []].append(completion)
        guard regionWaiters[key]?.count == 1 else { return }
        // The route files of the region's areas, in the manifest's area order.
        var seen = Set<String>()
        let routeFiles = release.manifest.behaviors.map { index in
            region.subregions.compactMap { seen.insert($0.id).inserted ? index.files[$0.id].map { (index, $0) } : nil }
        } ?? []
        var points: [Int: [OEMPoint]] = [:], labels: [OEMLabel]?, outlines: [String: [[CGPoint]]] = [:], failure: OEMLoadError?
        var routes: [Int: [OEMBehaviorRecord]] = [:]
        var remaining = region.points.count + 2 + routeFiles.count
        let generation = self.generation
        let finish = { [self] in
            remaining -= 1
            guard remaining == 0 else { return }
            if let failure {
                regionWaiters.removeValue(forKey: key)?.forEach { $0(.failure(failure)) }
                return
            }
            let (parts, labels, outlines, routeParts) = (points, labels ?? [], outlines, routes)
            io.async { [self] in
                let records = routeFiles.indices.flatMap { routeParts[$0] ?? [] }
                let content = OEMRegionContent(regionID: region.id, points: region.points.indices.flatMap { parts[$0] ?? [] }, labels: labels,
                                               types: release.types, names: release.names, outlines: outlines,
                                               routes: OEMRouteIndex(records: records, pixelScale: region.pixelScale,
                                                                     unlockIcon: release.manifest.behaviors?.unlockIcon))
                HUDMainRunLoop.perform { [self] in
                    guard generation == self.generation else { return }
                    regionWaiters.removeValue(forKey: key)?.forEach { $0(.success(content)) }
                }
            }
        }
        for (index, asset) in region.points.enumerated() {
            file(asset, parse: { try OEMPoint.decodeFile($0, subregion: asset.stem) }) { result in
                switch result {
                case .success(let rows): points[index] = rows
                case .failure(let error): failure = failure ?? error
                }
                finish()
            }
        }
        if let asset = region.labels {
            file(asset, parse: { try OEMLabels.decode($0, regionID: region.id) }) { result in
                switch result {
                case .success(let rows): labels = rows
                case .failure(let error): failure = failure ?? error
                }
                finish()
            }
        } else { finish() }
        if let asset = region.boundaries {
            file(asset, parse: { try OEMBoundaries.decode($0, region: region) }) { result in
                outlines = (try? result.get()) ?? [:]
                finish()
            }
        } else { finish() }
        for (position, (index, asset)) in routeFiles.enumerated() {
            file(asset, parse: { try OEMBehaviors.decode($0, index: index, region: region) }) { result in
                routes[position] = (try? result.get()) ?? []
                finish()
            }
        }
    }

    private func finishRelease(_ result: Result<OEMRelease, OEMLoadError>) {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0(result) }
    }

    /// The manifest found, and whether it stands in for a newer one this build cannot read.
    private typealias Found = (manifest: OEMManifest, updateNeeded: Bool)

    /// The channel, then its manifest, in one download slot. The channel is
    /// asked only when the network is allowed and the record it starts from
    /// (`currentRecord`) is due (`OEMRules.Channel.checkInterval`, or a clock
    /// set back); the built-in channel is due at once.
    private func loadManifest(_ completion: @escaping (Result<Found, OEMLoadError>) -> Void) {
        enqueueJSON { [self] generation, done in
            let work = Work()
            io.async { [self] in
                let record = currentRecord()
                let now = environment.now()
                let due = OEMRules.Channel.due(since: record?.checked, now: now)
                guard environment.allowsNetwork, due, let url = OEMPath.url(OEMRules.Channel.path) else {
                    resolveManifest(fresh: nil, record: record, work: work, generation: generation, done: done, completion: completion)
                    return
                }
                let ticket = transport.fetch(url, cap: OEMRules.Network.channelMaximumBytes, kind: .json, etag: record?.etag,
                                             generation: generation) { [self] result in
                    io.async { [self] in
                        var fresh: OEMDiskCache.ChannelRecord?
                        switch result {
                        case .success(let response) where response.notModified:
                            // Unchanged: a channel that named a newer schema still does.
                            fresh = record.map { OEMDiskCache.ChannelRecord(etag: response.etag ?? $0.etag, body: $0.body, checked: now,
                                                                            newerSchema: $0.newerSchema) }
                        case .success(let response): fresh = OEMDiskCache.ChannelRecord(etag: response.etag, body: response.data, checked: now)
                        case .failure: fresh = nil
                        }
                        resolveManifest(fresh: fresh, record: record, work: work, generation: generation, done: done, completion: completion)
                    }
                }
                work.attach(ticket)
            }
        }
    }

    /// On `io`: the channel record a release check starts from. The kept
    /// one, unless the built-in snapshot holds a newer release than it (the
    /// app was updated since the last check) or the kept release's manifest
    /// is found nowhere here any more (a newer app's snapshot dropped it and
    /// it was never downloaded); then the built-in one, which is due for its
    /// check at once. With nothing kept, the built-in one.
    private func currentRecord() -> OEMDiskCache.ChannelRecord? {
        let builtIn = bundle?.channelRecord()
        guard let kept = disk.channelRecord() else { return builtIn }
        guard let builtIn, builtIn.body != kept.body else { return kept }
        guard let keptManifest = manifestData(kept) else { return builtIn }
        guard let builtInManifest = manifestData(builtIn), let builtInDate = OEMManifest.generated(builtInManifest),
              let keptDate = OEMManifest.generated(keptManifest) else { return kept }
        return builtInDate > keptDate ? builtIn : kept
    }

    /// On `io`: the manifest a channel names, built in or kept on disk (an
    /// inline channel is its own manifest), or nil when it is found nowhere here.
    private func manifestData(_ record: OEMDiskCache.ChannelRecord) -> Data? {
        switch try? OEMChannel.decode(record.body) {
        case .inline?: return record.body
        case .pointer(let asset)?: return storedManifest(asset)
        case nil: return nil
        }
    }

    /// On `io`: the manifest the fresh channel names (stored with the channel
    /// once it passes its checks), else the kept one. A fresh manifest of
    /// another schema keeps the kept one, marked, and its record (with the
    /// fresh channel's ETag, so an unchanged channel answers 304 and the
    /// newer manifest is not downloaded again) counts as checked, so the next
    /// check waits for the interval; until a check finds a manifest this
    /// build reads, the kept release opens marked as well.
    private func resolveManifest(fresh: OEMDiskCache.ChannelRecord?, record: OEMDiskCache.ChannelRecord?, work: Work, generation: Int,
                                 done: @escaping () -> Void, completion: @escaping (Result<Found, OEMLoadError>) -> Void) {
        func land(_ result: Result<Found, OEMLoadError>) {
            HUDMainRunLoop.perform { [self] in
                guard generation == self.generation else { return }
                done()
                completion(result)
            }
        }
        func stored() -> Result<Found, OEMLoadError> {
            guard let record, let found = try? self.manifest(in: record, downloaded: nil) else { return .failure(.unavailable) }
            return .success((found, record.newerSchema))
        }
        func refused(_ error: OEMLoadError) -> Result<Found, OEMLoadError> {
            guard error == .updateNeeded else { return record == nil ? .failure(error) : stored() }
            guard let record, case .success(let kept) = stored() else { return .failure(.updateNeeded) }
            disk.storeChannel(OEMDiskCache.ChannelRecord(etag: fresh?.etag ?? record.etag, body: record.body,
                                                         checked: fresh?.checked ?? record.checked, newerSchema: true))
            return .success((kept.manifest, true))
        }
        guard let fresh else { land(stored()); return }
        guard let channel = try? OEMChannel.decode(fresh.body) else { land(record == nil ? .failure(.invalidData) : stored()); return }
        if case .pointer(let asset) = channel, storedManifest(asset) == nil {
            guard let url = OEMPath.url(asset.path) else { land(.failure(.refused)); return }
            let ticket = transport.fetch(url, cap: asset.bytes, kind: .json, generation: generation) { [self] result in
                io.async { [self] in
                    switch result {
                    case .failure(let error): land(record == nil ? .failure(error == .cancelled ? .cancelled : .unavailable) : stored())
                    case .success(let response):
                        do { land(.success((try adopt(fresh, downloaded: response.data), false))) }
                        catch let error as OEMLoadError { land(refused(error)) }
                        catch { land(.failure(.invalidData)) }
                    }
                }
            }
            work.attach(ticket)
            return
        }
        // An unchanged channel (304) that named a newer schema keeps its mark.
        do { land(.success((try adopt(fresh, downloaded: nil), fresh.newerSchema))) }
        catch let error as OEMLoadError { land(refused(error)) }
        catch { land(.failure(.invalidData)) }
    }

    /// On `io`: the channel's manifest checked and decoded; a channel record
    /// that differs from the one on disk (a new release, the built-in one
    /// after an app update, or only its check time) is then stored, and
    /// another release drops the kept JSON its manifest no longer names.
    private func adopt(_ channel: OEMDiskCache.ChannelRecord, downloaded: Data?) throws -> OEMManifest {
        let manifest = try self.manifest(in: channel, downloaded: downloaded)
        let kept = disk.channelRecord()
        guard channel != kept else { return manifest }
        disk.storeChannel(channel)
        if channel.body != kept?.body { disk.keepOnly(manifest, channel: try? OEMChannel.decode(channel.body)) }
        return manifest
    }

    /// On `io`: the manifest a channel names (`downloaded`, checked, then
    /// stored; else built in or kept), or the channel itself when it is the
    /// manifest.
    private func manifest(in channel: OEMDiskCache.ChannelRecord, downloaded: Data?) throws -> OEMManifest {
        let data: Data
        switch try OEMChannel.decode(channel.body) {
        case .inline: data = channel.body
        case .pointer(let asset):
            if let downloaded {
                guard OEMDiskCache.matches(downloaded, asset) else { throw OEMLoadError.invalidData }
                data = downloaded
            } else {
                guard let stored = storedManifest(asset) else { throw OEMLoadError.unavailable }
                data = stored
            }
            let manifest = try OEMManifest.decode(data)
            if downloaded != nil { disk.storeManifest(data, asset: asset) }
            return manifest
        }
        return try OEMManifest.decode(data)
    }

    /// On `io`: a manifest built in, else kept on disk.
    private func storedManifest(_ asset: OEMAsset) -> Data? { bundle?.json(asset) ?? disk.manifest(asset) }

    /// One release JSON file: built in, else from the disk, else downloaded
    /// within its size, checked against its SHA-256 and stored; parsed on
    /// `io`; lands on main.
    private func file<Value>(_ asset: OEMAsset, parse: @escaping (Data) throws -> Value,
                             completion: @escaping (Result<Value, OEMLoadError>) -> Void) {
        enqueueJSON { [self] generation, done in
            let work = Work()
            func land(_ result: Result<Data, OEMLoadError>) {
                let parsed = result.flatMap { data in
                    Result { try parse(data) }.mapError { $0 as? OEMLoadError ?? .invalidData }
                }
                HUDMainRunLoop.perform { [self] in
                    guard generation == self.generation else { return }
                    done()
                    completion(parsed)
                }
            }
            io.async { [self] in
                if let data = bundle?.json(asset) ?? disk.json(asset) { land(.success(data)); return }
                guard environment.allowsNetwork else { land(.failure(.unavailable)); return }
                guard let url = OEMPath.url(asset.path) else { land(.failure(.refused)); return }
                let ticket = transport.fetch(url, cap: asset.bytes, kind: .json, generation: generation) { [self] result in
                    io.async { [self] in
                        land(result.flatMap { response in
                            guard OEMDiskCache.matches(response.data, asset) else { return .failure(.invalidData) }
                            disk.storeJSON(response.data, asset: asset)
                            return .success(response.data)
                        })
                    }
                }
                work.attach(ticket)
            }
        }
    }

    // MARK: Images

    /// The decoded image when it is held in memory (no disk or network).
    func image(for request: OEMImageRequest) -> CGImage? {
        memory.object(forKey: request.key as NSString)?.image
    }

    /// A wanted image still on its way: waiting for a slot, or reading,
    /// downloading or decoding. One that landed, failed or is not wanted is not
    func isLoading(_ request: OEMImageRequest) -> Bool {
        inFlight[request.key] != nil || pending.contains { $0.key == request.key }
    }

    /// Every image of `requests` found without the network, in one batch: on
    /// `io`, each from memory, else built in, else from the disk, decoded at
    /// its size. Lands on main once, with the found images by request key
    /// (also put in memory, which may not keep them) and the requests found
    /// nowhere. Uses no download slot, is not capped by the wanted list and
    /// does not report through `onImage`. Nothing lands after `close`
    func loadLocal(_ requests: [OEMImageRequest], completion: @escaping (_ found: [String: CGImage], _ misses: [OEMImageRequest]) -> Void) {
        precondition(Thread.isMainThread)
        let generation = self.generation
        io.async { [self] in
            var found: [String: CGImage] = [:], read: Set<String> = [], misses: [OEMImageRequest] = []
            for request in requests where !read.contains(request.key) {
                read.insert(request.key)
                if let held = image(for: request) { found[request.key] = held; continue }
                guard let data = request.local.flatMap({ bundle?.image($0) }) ?? disk.image(for: request.storeKey),
                      let image = HUDImageDecoder.decode(data, maximumPixelSize: request.maximumPixelSize,
                                                         maximumPixels: OEMRules.Network.imageMaximumPixels) else {
                    misses.append(request)
                    continue
                }
                found[request.key] = image
            }
            HUDMainRunLoop.perform { [self] in
                guard generation == self.generation else { return }
                for (key, image) in found { memory.setObject(Box(image), forKey: key as NSString, cost: image.bytesPerRow * image.height) }
                completion(found, misses)
            }
        }
    }

    /// The images the view wants now, most important first (at most
    /// `OEMRules.Cache.wantedLimit`). Wanted images not held start loading;
    /// images no longer wanted are cancelled. Images already in memory are
    /// not reported again; read them with `image(for:)`.
    func setWanted(_ requests: [OEMImageRequest]) {
        precondition(Thread.isMainThread)
        var keys = Set<String>(), next: [OEMImageRequest] = []
        for request in requests where next.count < OEMRules.Cache.wantedLimit && keys.insert(request.key).inserted { next.append(request) }
        wanted = next; wantedKeys = keys
        for (key, work) in inFlight where !keys.contains(key) {
            work.cancel()
            inFlight.removeValue(forKey: key)
            active -= 1
        }
        pending = next.filter { inFlight[$0.key] == nil && !failed.contains($0.key) && image(for: $0) == nil }
        pump()
    }

    private func enqueueJSON(_ start: @escaping (Int, @escaping () -> Void) -> Void) {
        jsonQueue.append { [self] generation in
            start(generation) { [self] in
                guard generation == self.generation else { return }
                active -= 1
                pump()
            }
        }
        pump()
    }

    /// Starts waiting work while a slot is free: JSON first, then images in wanted order.
    private func pump() {
        while active < OEMRules.Network.concurrency {
            if !jsonQueue.isEmpty {
                active += 1
                jsonQueue.removeFirst()(generation)
            } else if !pending.isEmpty {
                start(pending.removeFirst())
            } else { return }
        }
    }

    private func start(_ request: OEMImageRequest) {
        let work = Work(), generation = self.generation
        inFlight[request.key] = work
        active += 1
        func land(_ result: Result<CGImage, OEMLoadError>) {
            HUDMainRunLoop.perform { [self] in
                guard generation == self.generation, inFlight[request.key] === work else { return }
                inFlight.removeValue(forKey: request.key)
                active -= 1
                switch result {
                case .success(let image): memory.setObject(Box(image), forKey: request.key as NSString, cost: image.bytesPerRow * image.height)
                case .failure(.http(400..<500)), .failure(.invalidData), .failure(.tooLarge), .failure(.refused): failed.insert(request.key)
                case .failure(.unavailable) where !environment.allowsNetwork: failed.insert(request.key)
                case .failure: break
                }
                if wantedKeys.contains(request.key) { onImage?(request, result) }
                pump()
            }
        }
        func decode(_ data: Data) -> Result<CGImage, OEMLoadError> {
            guard !work.isCancelled else { return .failure(.cancelled) }
            return HUDImageDecoder.decode(data, maximumPixelSize: request.maximumPixelSize,
                                          maximumPixels: OEMRules.Network.imageMaximumPixels).map { .success($0) } ?? .failure(.invalidData)
        }
        let key = request.storeKey
        io.async { [self] in
            guard !work.isCancelled else { land(.failure(.cancelled)); return }
            if let data = request.local.flatMap({ bundle?.image($0) }) ?? disk.image(for: key) { land(decode(data)); return }
            guard environment.allowsNetwork else { land(.failure(.unavailable)); return }
            let ticket = transport.fetch(request.url, cap: OEMRules.Network.imageMaximumBytes, kind: .image, generation: generation) { [self] result in
                io.async { [self] in
                    land(result.flatMap { response in
                        let image = decode(response.data)
                        // Only bytes that decode are kept on disk.
                        if case .success = image { disk.storeImage(response.data, for: key) }
                        return image
                    })
                }
            }
            work.attach(ticket)
        }
    }

    /// One started file's cancellation: its download, and any result it would land.
    private final class Work {
        private let lock = NSLock()
        private var cancelled = false
        private var ticket: OEMTransport.Ticket?
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

        func attach(_ ticket: OEMTransport.Ticket?) {
            lock.lock()
            guard !cancelled else { lock.unlock(); ticket?.cancel(); return }
            self.ticket = ticket
            lock.unlock()
        }

        func cancel() {
            lock.lock(); cancelled = true
            let ticket = self.ticket; self.ticket = nil
            lock.unlock()
            ticket?.cancel()
        }
    }
}

/// A long-lived download session: OEM's addresses over HTTPS only
/// (`isAllowed`), no redirects, cookies, credentials or URL cache, a byte cap
/// per file, the User-Agent "EndfieldHUD/<version>". Thread-safe; completions
/// and observers run on its delegate queue.
final class OEMTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// What a file is: it sets the Accept header and the content types accepted.
    enum Kind {
        case json, image, page, script
        /// A 3D Map mesh (`application/octet-stream`).
        case binary
    }
    /// A file's last validators: a conditional read sends them, and a 304 keeps what is held.
    struct Validators: Codable, Equatable {
        var etag: String?
        var lastModified: String?
    }
    struct Response {
        let data: Data
        let notModified: Bool
        let etag: String?
        var lastModified: String? = nil
        var validators: Validators { Validators(etag: etag, lastModified: lastModified) }
    }
    /// One download's hooks, on the delegate queue: the server's answer
    /// before its body (its status, `Retry-After` and length), then the bytes received so far.
    struct Observer {
        var answer: ((HTTPURLResponse) -> Void)?
        var received: ((Int) -> Void)?
    }
    typealias Completion = (Result<Response, OEMLoadError>) -> Void

    /// Cancels its download.
    final class Ticket {
        private let task: URLSessionTask
        fileprivate init(_ task: URLSessionTask) { self.task = task }
        func cancel() { task.cancel() }
    }

    private final class Job {
        let cap: Int, kind: Kind, conditional: Bool, observer: Observer?
        var buffer = Data(), etag: String?, lastModified: String?, notModified = false
        var completion: Completion?
        init(cap: Int, kind: Kind, conditional: Bool, observer: Observer?, completion: @escaping Completion) {
            self.cap = cap; self.kind = kind; self.conditional = conditional; self.observer = observer; self.completion = completion
        }
    }

    private let configuration: () -> URLSessionConfiguration
    private let userAgent: String
    private let resourceTimeout: TimeInterval
    private let lock = NSLock()
    private var session: URLSession?
    /// The loader's generation the session serves; `invalidate` raises it.
    private var generation = 0
    private var jobs: [ObjectIdentifier: Job] = [:]
    private let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }()

    /// `resourceTimeout` bounds a whole download (the 3D Map's files are larger than the 2D map's).
    init(configuration: @escaping () -> URLSessionConfiguration, userAgent: String, resourceTimeout: TimeInterval = OEMRules.Network.timeout) {
        self.configuration = configuration; self.userAgent = userAgent; self.resourceTimeout = resourceTimeout
    }

    /// HTTPS, no user, password or other port, and one of OEM's addresses:
    /// the data host, the Overview directory, or a versioned satellite tile.
    /// The two discovery requests are scoped to their own resource kinds.
    static func isAllowed(_ url: URL, kind: Kind? = nil) -> Bool {
        if kind == .page { return url == OEMRules.Atlos.page }
        if kind == .script { return OEMLayerJSON.matches(url.absoluteString, "^" + OEMRules.Atlos.scriptPattern + "$") }
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        if host == OEMRules.Channel.host { return true }
        let path = url.path
        guard host == OEMRules.Atlos.base.host, url.fragment == nil, !path.contains("\\"),
              !path.split(separator: "/").contains("..") else { return false }
        let overview = OEMRules.Layer.base.path + "/" + OEMRules.Overview.path
        if path.hasPrefix(overview) { return url.query == nil && path.count > overview.count }
        let prefix = OEMRules.Atlos.satellite.path + "/"
        guard path.hasPrefix(prefix), let version = url.query, version.hasPrefix("v="),
              OEMRelease.isSafeIdentifier(String(version.dropFirst(2))) else { return false }
        return OEMLayerJSON.matches(String(path.dropFirst(prefix.count)), OEMRules.Atlos.tilePattern)
    }

    /// Starts one GET, or completes at once with `refused` for any other
    /// address, and with `cancelled` for work of a `generation` before the
    /// last `invalidate` (the HUD closed after it was queued: no new session
    /// opens for it). `etag` and `lastModified` ask the server to answer 304
    /// when they still match.
    @discardableResult
    func fetch(_ url: URL, cap: Int, kind: Kind, etag: String? = nil, lastModified: String? = nil, generation: Int,
               observer: Observer? = nil, completion: @escaping Completion) -> Ticket? {
        guard Self.isAllowed(url, kind: kind), cap > 0 else { completion(.failure(.refused)); return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(Self.accept(kind), forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let lastModified { request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since") }
        lock.lock()
        guard generation == self.generation else { lock.unlock(); completion(.failure(.cancelled)); return nil }
        let session = self.session ?? makeSession()
        self.session = session
        let task = session.dataTask(with: request)
        jobs[ObjectIdentifier(task)] = Job(cap: cap, kind: kind, conditional: etag != nil || lastModified != nil, observer: observer,
                                           completion: completion)
        lock.unlock()
        task.resume()
        return Ticket(task)
    }

    private static func accept(_ kind: Kind) -> String {
        switch kind {
        case .page: return "text/html"
        case .script: return "application/javascript, text/javascript"
        case .json: return "application/json"
        case .image: return "image/webp,image/*"
        case .binary: return "application/octet-stream"
        }
    }

    /// The content types each kind accepts (none, as some hosts send, for JSON, images and binaries).
    static func accepts(_ mime: String, for kind: Kind) -> Bool {
        switch kind {
        case .page: return mime == "text/html"
        case .script: return mime == "application/javascript" || mime == "text/javascript"
        case .json: return mime.isEmpty || mime.contains("json") || mime == "text/plain" || mime == "application/octet-stream"
        case .image: return mime.isEmpty || mime.hasPrefix("image/") || mime == "application/octet-stream"
        case .binary: return mime.isEmpty || mime == "application/octet-stream"
        }
    }

    /// The connection is down (the Mac is offline), as opposed to OEM's server failing.
    static func isOffline(_ error: URLError) -> Bool {
        [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff].contains(error.code)
    }

    /// Cancels every download and closes the session; the next fetch of
    /// `generation` (the loader's, raised by its `close`) opens a new one.
    func invalidate(generation next: Int? = nil) {
        lock.lock()
        if let next { generation = next }
        let session = self.session
        self.session = nil
        jobs.removeAll()
        lock.unlock()
        session?.invalidateAndCancel()
    }

    private func makeSession() -> URLSession {
        let configuration = self.configuration()
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpAdditionalHeaders = [:]
        configuration.httpMaximumConnectionsPerHost = OEMRules.Network.concurrency
        configuration.timeoutIntervalForRequest = OEMRules.Network.timeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
    }

    private func job(_ task: URLSessionTask) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs[ObjectIdentifier(task)]
    }

    /// Ends a job once: later events of its task are ignored.
    private func finish(_ task: URLSessionTask, _ result: Result<Response, OEMLoadError>, cancelTask: Bool = false) {
        lock.lock()
        let job = jobs.removeValue(forKey: ObjectIdentifier(task))
        let completion = job?.completion
        job?.completion = nil; job?.buffer = Data()
        lock.unlock()
        if cancelTask { task.cancel() }
        completion?(result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let job = job(dataTask) else { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); finish(dataTask, .failure(.transport)); return
        }
        job.observer?.answer?(http)
        if http.statusCode == 304, job.conditional {
            lock.lock()
            job.notModified = true; job.etag = http.value(forHTTPHeaderField: "ETag"); job.lastModified = http.value(forHTTPHeaderField: "Last-Modified")
            lock.unlock()
            completionHandler(.allow); return
        }
        guard (200...299).contains(http.statusCode) else {
            completionHandler(.cancel); finish(dataTask, .failure(.http(http.statusCode))); return
        }
        guard http.expectedContentLength <= Int64(job.cap) else {
            completionHandler(.cancel); finish(dataTask, .failure(.tooLarge)); return
        }
        guard Self.accepts(http.mimeType?.lowercased() ?? "", for: job.kind) else {
            completionHandler(.cancel); finish(dataTask, .failure(.invalidData)); return
        }
        lock.lock(); job.etag = http.value(forHTTPHeaderField: "ETag"); job.lastModified = http.value(forHTTPHeaderField: "Last-Modified"); lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let job = jobs[ObjectIdentifier(dataTask)] else { lock.unlock(); return }
        guard !job.notModified else { lock.unlock(); return }
        guard data.count <= job.cap - job.buffer.count else {
            lock.unlock(); finish(dataTask, .failure(.tooLarge), cancelTask: true); return
        }
        job.buffer.append(data)
        let received = job.buffer.count, observer = job.observer
        lock.unlock()
        observer?.received?(received)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let job = jobs[ObjectIdentifier(task)]
        let response = job.map { Response(data: $0.buffer, notModified: $0.notModified, etag: $0.etag, lastModified: $0.lastModified) }
        lock.unlock()
        guard let response else { return }
        if let error {
            let failure: OEMLoadError = (error as? URLError).map { $0.code == .cancelled ? .cancelled : Self.isOffline($0) ? .offline : .transport } ?? .transport
            finish(task, .failure(failure))
        } else {
            finish(task, .success(response))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
        finish(task, .failure(.redirect), cancelTask: true)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                          ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
    }
}

/// OEM's downloads on disk (one folder, D4). Not thread-safe: each loader
/// uses its own instance on one serial queue only (the 2D loader never
/// touches `layer/`, the 3D Map's loader only `layer/`). Files of the
/// built-in snapshot are never written here (`OEMBundle`).
///
/// - `channel.bin`: the last good channel file, its ETag and when it was last checked.
/// - `manifests/<sha256>.json`: that channel's manifest.
/// - `data/<sha256>.json`: release JSON by content, within
///   `OEMRules.Cache.dataReserveBytes`, so a file a new release did not
///   change is kept; files the current manifest does not name are dropped.
/// - `images/<aa>/<sha256 of the store key>.bin`: downloaded images by
///   `OEMImageRequest.storeKey`, evicted oldest first above the image budget.
/// - `layer/`: the 3D Map's files within their own budget
///   (`OEMRules.Layer.diskBytes`). The least recently used area goes first,
///   its JSON and content-addressed meshes together.
///
/// JSON is checked against its SHA-256 and size on every read. Images, the
/// channel and the 3D files are kept in `TerraFogCache`'s manner: a magic
/// header, the format version, the key, the length and a CRC-32 of the bytes,
/// written atomically, so a damaged, swapped or foreign file is never used.
final class OEMDiskCache {
    struct ChannelRecord: Codable, Equatable {
        let etag: String?
        let body: Data
        /// The last time the channel answered (`OEMRules.Channel.checkInterval`).
        let checked: Date
        /// The channel (at `etag`) names a manifest of a schema this build
        /// cannot read: `body` stays the last channel whose release it reads,
        /// and that release opens marked as needing an app update (Q19) until
        /// a check finds a manifest this build reads.
        var newerSchema = false
    }

    /// A 3D Map JSON file as kept: the metadata digest or Overview folder,
    /// its validators, when it was last checked and its body.
    struct LayerJSON: Equatable {
        let source: String
        let validators: OEMTransport.Validators
        let checked: Date
        let body: Data
    }

    static let magic = Data("EHUDOEM1".utf8)
    static let formatVersion: UInt32 = 1
    static let channelKey = "channel"

    let root: URL
    let imageBudget: Int
    let dataBudget: Int
    let layerBudget: Int
    private var images: Shelf
    private var layer: Shelf
    private var manifests: URL { root.appendingPathComponent("manifests", isDirectory: true) }
    private var data: URL { root.appendingPathComponent("data", isDirectory: true) }

    init(root: URL, imageBudget: Int = OEMRules.Cache.diskBytes - OEMRules.Cache.dataReserveBytes,
         dataBudget: Int = OEMRules.Cache.dataReserveBytes, layerBudget: Int = OEMRules.Layer.diskBytes) {
        self.root = root; self.imageBudget = imageBudget; self.dataBudget = dataBudget; self.layerBudget = layerBudget
        images = Shelf(folder: root.appendingPathComponent("images", isDirectory: true))
        layer = Shelf(folder: root.appendingPathComponent("layer", isDirectory: true))
    }

    /// The bytes held for images (from a scan of the folder on first use).
    var imageBytesHeld: Int { images.load(); return images.bytes }
    /// The bytes held for the 3D Map (from a scan of `layer/` on first use).
    var layerBytesHeld: Int { layer.load(); return layer.bytes }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The asset's own size and SHA-256.
    static func matches(_ data: Data, _ asset: OEMAsset) -> Bool {
        data.count == asset.bytes && sha256(data) == asset.sha256
    }

    // MARK: Channel and JSON

    func satelliteRecord(bundled: URL) -> OEMSatellite.Record? {
        guard let data = read(root.appendingPathComponent("satellite.bin"), key: "satellite", maximum: OEMRules.Atlos.pageMaximumBytes),
              let record = try? JSONDecoder().decode(OEMSatellite.Record.self, from: data),
              record.bundled == bundled, OEMTransport.isAllowed(record.script, kind: .script) else { return nil }
        return record
    }

    func storeSatellite(_ record: OEMSatellite.Record) {
        guard let data = try? JSONEncoder().encode(record), data.count <= OEMRules.Atlos.pageMaximumBytes else { return }
        write(data, key: "satellite", to: root.appendingPathComponent("satellite.bin"))
    }

    func channelRecord() -> ChannelRecord? {
        guard let payload = read(root.appendingPathComponent("channel.bin"), key: Self.channelKey,
                                 maximum: OEMRules.Network.channelMaximumBytes * 2) else { return nil }
        return try? JSONDecoder().decode(ChannelRecord.self, from: payload)
    }

    func storeChannel(_ record: ChannelRecord) {
        guard let payload = try? JSONEncoder().encode(record) else { return }
        write(payload, key: Self.channelKey, to: root.appendingPathComponent("channel.bin"))
    }

    func manifest(_ asset: OEMAsset) -> Data? {
        checked(manifests.appendingPathComponent(asset.sha256 + ".json"), asset)
    }

    func storeManifest(_ data: Data, asset: OEMAsset) {
        guard Self.matches(data, asset) else { return }
        try? FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true)
        try? data.write(to: manifests.appendingPathComponent(asset.sha256 + ".json"), options: .atomic)
    }

    func json(_ asset: OEMAsset) -> Data? {
        guard OEMAsset.isSHA256(asset.sha256) else { return nil }
        return checked(data.appendingPathComponent(asset.sha256 + ".json"), asset)
    }

    /// Kept while the JSON folder stays within `dataBudget`.
    func storeJSON(_ bytes: Data, asset: OEMAsset) {
        guard OEMAsset.isSHA256(asset.sha256), Self.matches(bytes, asset) else { return }
        let held = (try? FileManager.default.contentsOfDirectory(at: data, includingPropertiesForKeys: [.fileSizeKey]))?
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } ?? 0
        guard held + bytes.count <= dataBudget else { return }
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try? bytes.write(to: data.appendingPathComponent(asset.sha256 + ".json"), options: .atomic)
    }

    /// Keeps the JSON `manifest` names and the manifest `channel` names, and
    /// drops everything else in those two folders (older releases' files,
    /// and any other folder left there).
    func keepOnly(_ manifest: OEMManifest, channel: OEMChannel?) {
        let fm = FileManager.default
        let named = Set(manifest.files.map { $0.sha256 + ".json" })
        for file in (try? fm.contentsOfDirectory(at: data, includingPropertiesForKeys: nil)) ?? []
        where !named.contains(file.lastPathComponent) { try? fm.removeItem(at: file) }
        let kept: String? = { if case .pointer(let asset)? = channel { return asset.sha256 + ".json" }; return nil }()
        for file in (try? fm.contentsOfDirectory(at: manifests, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent != kept { try? fm.removeItem(at: file) }
    }

    private func checked(_ url: URL, _ asset: OEMAsset) -> Data? {
        guard let bytes = try? WorldMapBinaryReader.data(at: url, bytes: asset.bytes...asset.bytes), Self.matches(bytes, asset) else { return nil }
        return bytes
    }

    // MARK: Images

    func image(for key: String) -> Data? {
        let name = imageName(for: key)
        guard let payload = read(images.url(name), key: key, maximum: OEMRules.Network.imageMaximumBytes) else { return nil }
        images.touch(name)
        return payload
    }

    func storeImage(_ data: Data, for key: String) {
        guard !data.isEmpty, data.count <= OEMRules.Network.imageMaximumBytes else { return }
        let name = imageName(for: key)
        images.load()
        guard let size = write(data, key: key, to: images.url(name)) else { return }
        images.stored(name, size: size)
        images.evict(budget: imageBudget)
    }

    private func imageName(for key: String) -> String {
        let hash = Self.sha256(Data(key.utf8))
        return String(hash.prefix(2)) + "/" + hash + ".bin"
    }

    // MARK: Layer (3D Map)

    /// `name` is `index` or a level id.
    func layerJSON(_ name: String) -> LayerJSON? {
        guard Self.isLayerName(name) else { return nil }
        let file = "json/" + name + ".bin"
        guard let payload = read(layer.url(file), key: "layer.json." + name, maximum: OEMRules.Layer.jsonMaximumBytes + OEMRules.Layer.headerMaximumBytes + 4) else {
            return nil
        }
        var reader = WorldMapBinaryReader(data: payload, offset: 0, failure: OEMLoadError.invalidData)
        guard let length = try? reader.uint32(), Int(length) <= payload.count - reader.offset,
              let header = try? JSONDecoder().decode(LayerJSONHeader.self, from: Data(payload[reader.offset..<(reader.offset + Int(length))])) else { return nil }
        layer.touch(file)
        return LayerJSON(source: header.source, validators: header.validators, checked: header.checked,
                         body: Data(payload.suffix(from: reader.offset + Int(length))))
    }

    /// Keeps a level's JSON (or the index); a level's meshes other than
    /// `meshes` (the ones its new JSON names) are dropped, and the shelf is
    /// brought within its budget, `name`'s area last.
    func storeLayerJSON(_ json: LayerJSON, name: String, meshes: [String] = []) {
        guard Self.isLayerName(name), json.body.count <= OEMRules.Layer.jsonMaximumBytes,
              let header = try? JSONEncoder().encode(LayerJSONHeader(source: json.source, validators: json.validators, checked: json.checked)),
              header.count <= OEMRules.Layer.headerMaximumBytes else { return }
        var payload = Data()
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { payload.append(contentsOf: $0) }
        payload.append(header)
        payload.append(json.body)
        layer.load()
        let file = "json/" + name + ".bin"
        guard let size = write(payload, key: "layer.json." + name, to: layer.url(file)) else { return }
        layer.stored(file, size: size)
        if name != Self.layerIndexName {
            let kept = Set(meshes.map { "bin/" + $0 + ".bin" })
            for other in layer.names where Self.layerArea(other) == name && other.hasPrefix("bin/") && !kept.contains(other) {
                try? FileManager.default.removeItem(at: layer.url(other))
                layer.removed(other)
            }
        }
        layer.evict(budget: layerBudget, group: Self.layerArea, keep: name)
    }

    /// A mesh by its name (`<level>-…bin`), or nil.
    func layerBinary(_ name: String) -> Data? {
        guard Self.isLayerName(name) else { return nil }
        let file = "bin/" + name + ".bin"
        guard let payload = read(layer.url(file), key: "layer.bin." + name, maximum: OEMRules.Layer.binaryMaximumBytes) else { return nil }
        layer.touch(file)
        return payload
    }

    /// Whether a mesh is kept (its file exists; reading it checks it).
    func hasLayerBinary(_ name: String) -> Bool {
        Self.isLayerName(name) && FileManager.default.fileExists(atPath: layer.url("bin/" + name + ".bin").path)
    }

    func storeLayerBinary(_ data: Data, name: String) {
        guard Self.isLayerName(name), !data.isEmpty, data.count <= OEMRules.Layer.binaryMaximumBytes else { return }
        layer.load()
        let file = "bin/" + name + ".bin"
        guard let size = write(data, key: "layer.bin." + name, to: layer.url(file)) else { return }
        layer.stored(file, size: size)
        layer.evict(budget: layerBudget, group: Self.layerArea, keep: Self.layerArea(file))
    }

    static let layerIndexName = "index"
    private struct LayerJSONHeader: Codable {
        let source: String
        let validators: OEMTransport.Validators
        let checked: Date
    }

    /// A file name the 3D Map may keep: letters, digits, "_", "-" and "." with no "..".
    private static func isLayerName(_ name: String) -> Bool { OEMRelease.isSafeIdentifier(name) && !name.contains("..") }

    /// The area (level id) a `layer/` file belongs to, or nil for the record and the index, which stay.
    private static func layerArea(_ file: String) -> String? {
        let parts = file.split(separator: "/")
        guard parts.count == 2, parts[0] == "json" || parts[0] == "bin", parts[1].hasSuffix(".bin") else { return nil }
        let stem = parts[1].dropLast(4)
        let level = stem.split(separator: "-", maxSplits: 1).first.map(String.init) ?? String(stem)
        return level == layerIndexName ? nil : level
    }

    // MARK: Shelf

    /// The files under one folder with their sizes and last-use dates (a scan
    /// of the folder on first use), evicted oldest-used first.
    private struct Shelf {
        struct Entry { var size: Int; var date: Date }
        let folder: URL
        private(set) var entries: [String: Entry]?
        private(set) var bytes = 0

        init(folder: URL) { self.folder = folder }

        var names: [String] { entries.map { Array($0.keys) } ?? [] }

        func url(_ name: String) -> URL { folder.appendingPathComponent(name) }

        mutating func load() {
            guard entries == nil else { return }
            var found: [String: Entry] = [:], total = 0
            let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
            let prefix = folder.standardizedFileURL.path + "/"
            if let walk = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) {
                for case let url as URL in walk {
                    guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                    let path = url.standardizedFileURL.path
                    guard path.hasPrefix(prefix) else { continue }
                    let size = values.fileSize ?? 0
                    found[String(path.dropFirst(prefix.count))] = Entry(size: size, date: values.contentModificationDate ?? .distantPast)
                    total += size
                }
            }
            entries = found
            bytes = total
        }

        /// The file's date is its last use, so eviction drops the least recently used first.
        mutating func touch(_ name: String) {
            let now = Date()
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url(name).path)
            entries?[name]?.date = now
        }

        mutating func stored(_ name: String, size: Int) {
            bytes += size - (entries?[name]?.size ?? 0)
            entries?[name] = Entry(size: size, date: Date())
        }

        mutating func removed(_ name: String) {
            bytes -= entries?[name]?.size ?? 0
            entries?[name] = nil
        }

        /// Above `budget`, removes the oldest-used groups (`group` of a name;
        /// each file alone by default, nil keeps it) down to
        /// `OEMRules.Cache.evictionTarget` of the budget, `keep` last of all.
        mutating func evict(budget: Int, group: (String) -> String? = { $0 }, keep: String? = nil) {
            guard bytes > budget, let current = entries else { return }
            let target = Int(Double(budget) * OEMRules.Cache.evictionTarget)
            var groups: [String: (names: [String], date: Date)] = [:]
            for (name, entry) in current {
                guard let key = group(name) else { continue }
                groups[key, default: ([], .distantPast)].names.append(name)
                groups[key]!.date = max(groups[key]!.date, entry.date)
            }
            for (key, held) in groups.sorted(by: { ($0.key == keep ? 1 : 0, $0.value.date) < ($1.key == keep ? 1 : 0, $1.value.date) }) {
                guard bytes > target, key != keep else { break }
                for name in held.names {
                    try? FileManager.default.removeItem(at: url(name))
                    removed(name)
                }
            }
        }
    }

    // MARK: Container

    /// Writes `payload` under `key` atomically; the file's size, or nil.
    @discardableResult
    private func write(_ payload: Data, key: String, to url: URL) -> Int? {
        let keyBytes = Data(key.utf8)
        guard keyBytes.count <= Int(UInt16.max) else { return nil }
        var file = Self.magic
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        func append(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { file.append(contentsOf: $0) } }
        append(Self.formatVersion)
        append(UInt16(keyBytes.count))
        file.append(keyBytes)
        append(UInt32(payload.count))
        append(TerraFogCache.checksum([UInt8](payload)))
        file.append(payload)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try file.write(to: url, options: .atomic)
            return file.count
        } catch { return nil }
    }

    /// The payload stored under `key`, or nil when the file is missing, over
    /// the cap, damaged or written for another key.
    private func read(_ url: URL, key: String, maximum: Int) -> Data? {
        let keyBytes = [UInt8](key.utf8)
        let header = Self.magic.count + 4 + 2 + keyBytes.count + 4 + 4
        guard let data = try? WorldMapBinaryReader.data(at: url, bytes: (header + 1)...(header + maximum)),
              data.prefix(Self.magic.count) == Self.magic else { return nil }
        var reader = WorldMapBinaryReader(data: data, offset: Self.magic.count, failure: OEMLoadError.invalidData)
        guard let version = try? reader.uint32(), version == Self.formatVersion,
              let length = try? reader.uint16(), Int(length) == keyBytes.count,
              let stored = try? reader.bytes(Int(length)), stored == keyBytes,
              let count = try? reader.uint32(), Int(count) == data.count - reader.offset - 4,
              let checksum = try? reader.uint32() else { return nil }
        let payload = Data(data.suffix(Int(count)))
        guard TerraFogCache.checksum([UInt8](payload)) == checksum else { return nil }
        return payload
    }
}
