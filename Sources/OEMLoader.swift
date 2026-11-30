import CoreGraphics
import CryptoKit
import Foundation

/// Where the OEM loader keeps its files and whether it may download.
struct OEMLoaderEnvironment {
    /// The download session's configuration; tests pass URLProtocol fixtures.
    var configuration: () -> URLSessionConfiguration
    var cacheDirectory: URL
    var allowsNetwork: Bool

    /// The app's: `~/Library/Caches/com.ddduoduo.EndfieldHUD/OEM` (D4). A
    /// diagnostic run (UI test, smoke test, renders) makes no network calls
    /// and keeps its files in a temporary folder of its own.
    static func live(arguments: [String] = CommandLine.arguments) -> OEMLoaderEnvironment {
        let diagnostic = ArchiveStore.isDiagnostic(arguments)
        return OEMLoaderEnvironment(configuration: { .ephemeral },
                                    cacheDirectory: diagnostic ? diagnosticDirectory : applicationDirectory(), allowsNetwork: !diagnostic)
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
    let url: URL
    /// The decoded image's longest side in pixels (smaller images keep their size).
    let maximumPixelSize: Int

    /// The in-memory key; the disk keeps the downloaded bytes by `url` alone.
    var key: String { url.absoluteString + "#" + String(maximumPixelSize) }

    static func tile(_ tile: OEMTile, of layer: OEMTileLayer, maximumPixelSize: Int = OEMRules.Tile.imagePixels) -> OEMImageRequest? {
        layer.url(for: tile).map { OEMImageRequest(url: $0, maximumPixelSize: maximumPixelSize) }
    }

    static func icon(_ path: String, maximumPixelSize: Int) -> OEMImageRequest? {
        OEMPath.url(path).map { OEMImageRequest(url: $0, maximumPixelSize: maximumPixelSize) }
    }

    /// An icon whose address was checked already (`OEMType.iconURL`).
    static func icon(_ url: URL, maximumPixelSize: Int) -> OEMImageRequest {
        OEMImageRequest(url: url, maximumPixelSize: maximumPixelSize)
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
/// - Every file passes through `OEMDiskCache` first, so the last release and its
///   images work offline.
/// - Disk reads, checks and decodes run on one utility queue; results land on
///   the main run loop (`HUDMainRunLoop`). After `close`, nothing more lands.
///   A listener on a page that may be leaving checks `isTransitioning` (or has
///   stopped at `suspendInput`) before it draws what lands; images stay in
///   memory, so a later `image(for:)` still finds them.
final class OEMLoader {
    /// ImageIO reads WebP from macOS 11; every OEM image is WebP, so on older
    /// systems the module shows that it needs macOS 11 or later (D3).
    static let decodesWebP = HUDImageDecoder.canDecode("org.webmproject.webp")
    static var userAgent: String { OEMRules.Network.userAgentProduct + "/" + HUDAboutInformation.current().version }

    /// An image landed (or one wanted failed: the request is dropped, a
    /// missing tile stays transparent). Main thread.
    var onImage: ((OEMImageRequest, Result<CGImage, OEMLoadError>) -> Void)?

    let environment: OEMLoaderEnvironment
    private let transport: OEMTransport
    private let io = DispatchQueue(label: "EndfieldHUD.OEMLoader", qos: .utility)
    /// Used only on `io`.
    private let disk: OEMDiskCache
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
        memory.removeAllObjects()
        transport.invalidate(generation: generation)
    }

    // MARK: Release and region data

    /// The current release: the channel (revalidated with its ETag), its
    /// manifest (checked against the channel's SHA-256 and size), the types
    /// and the place names for `locale` (an OEM locale, `OEMLocale.requested`).
    /// Offline, the last release on disk is used; with nothing on disk the
    /// result is `unavailable`. A manifest of another schema is `updateNeeded`.
    func loadRelease(locale: String, completion: @escaping (Result<OEMRelease, OEMLoadError>) -> Void) {
        precondition(Thread.isMainThread)
        releaseWaiters.append(completion)
        guard releaseWaiters.count == 1 else { return }
        let generation = self.generation
        loadManifest { [self] result in
            guard generation == self.generation else { return }
            switch result {
            case .failure(let error): finishRelease(.failure(error))
            case .success(let manifest):
                let release = manifest.releaseId
                var types: Result<OEMTypes, OEMLoadError>?, places: Result<OEMPlaces, OEMLoadError>?
                let resolved = manifest.locale(for: locale)
                func combine() {
                    guard let types, places != nil || manifest.locales[resolved] == nil else { return }
                    // Place names that fail leave the labels on their IDs' last segments.
                    finishRelease(types.map { OEMRelease(manifest: manifest, types: $0, places: try? places?.get()) })
                }
                file(manifest.types, release: release, parse: OEMTypes.decode) { types = $0; combine() }
                if let asset = manifest.locales[resolved] {
                    file(asset, release: release, parse: { try OEMPlaces.decode($0, locale: resolved) }) { places = $0; combine() }
                }
            }
        }
    }

    /// Place names in another locale for a loaded release (the app language changed).
    func loadPlaces(locale: String, release: OEMRelease, completion: @escaping (Result<OEMPlaces, OEMLoadError>) -> Void) {
        precondition(Thread.isMainThread)
        let resolved = release.manifest.locale(for: locale)
        guard let asset = release.manifest.locales[resolved] else { completion(.failure(.unavailable)); return }
        file(asset, release: release.manifest.releaseId, parse: { try OEMPlaces.decode($0, locale: resolved) }, completion: completion)
    }

    /// Every point file and the label file of `region`, all or nothing.
    func loadRegion(_ region: OEMRegion, release: OEMRelease, completion: @escaping (Result<OEMRegionContent, OEMLoadError>) -> Void) {
        precondition(Thread.isMainThread)
        let key = release.manifest.releaseId + "/" + region.id
        regionWaiters[key, default: []].append(completion)
        guard regionWaiters[key]?.count == 1 else { return }
        var points: [Int: [OEMPoint]] = [:], typeKeys = Set<String>(), labels: [OEMLabel]?, failure: OEMLoadError?
        var remaining = region.points.count + 1
        let finish = { [self] in
            remaining -= 1
            guard remaining == 0, let waiters = regionWaiters.removeValue(forKey: key) else { return }
            let result: Result<OEMRegionContent, OEMLoadError> = failure.map { .failure($0) }
                ?? .success(OEMRegionContent(regionID: region.id, points: region.points.indices.flatMap { points[$0] ?? [] },
                                             labels: labels ?? [], typeKeys: typeKeys.sorted()))
            waiters.forEach { $0(result) }
        }
        for (index, asset) in region.points.enumerated() {
            // The file's types are gathered where it is parsed (on `io`), not on the main thread.
            let parse = { (data: Data) throws -> (rows: [OEMPoint], types: Set<String>) in
                let rows = try OEMPoint.decodeFile(data, subregion: asset.stem)
                return (rows, Set(rows.map(\.type)))
            }
            file(asset, release: release.manifest.releaseId, parse: parse) { result in
                switch result {
                case .success(let parsed): points[index] = parsed.rows; typeKeys.formUnion(parsed.types)
                case .failure(let error): failure = failure ?? error
                }
                finish()
            }
        }
        if let asset = region.labels {
            file(asset, release: release.manifest.releaseId, parse: { try OEMLabels.decode($0, regionID: region.id) }) { result in
                switch result {
                case .success(let rows): labels = rows
                case .failure(let error): failure = failure ?? error
                }
                finish()
            }
        } else { finish() }
    }

    private func finishRelease(_ result: Result<OEMRelease, OEMLoadError>) {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0(result) }
    }

    /// The channel, then its manifest, in one download slot.
    private func loadManifest(_ completion: @escaping (Result<OEMManifest, OEMLoadError>) -> Void) {
        enqueueJSON { [self] generation, done in
            let work = Work()
            io.async { [self] in
                let record = disk.channelRecord()
                guard environment.allowsNetwork, let url = OEMPath.url(OEMRules.Channel.path) else {
                    resolveManifest(fresh: nil, record: record, work: work, generation: generation, done: done, completion: completion)
                    return
                }
                let ticket = transport.fetch(url, cap: OEMRules.Network.channelMaximumBytes, kind: .json, etag: record?.etag,
                                             generation: generation) { [self] result in
                    io.async { [self] in
                        var fresh: OEMDiskCache.ChannelRecord?
                        switch result {
                        case .success(let response) where response.notModified: fresh = record
                        case .success(let response): fresh = OEMDiskCache.ChannelRecord(etag: response.etag, body: response.data)
                        case .failure: fresh = nil
                        }
                        resolveManifest(fresh: fresh, record: record, work: work, generation: generation, done: done, completion: completion)
                    }
                }
                work.attach(ticket)
            }
        }
    }

    /// On `io`: the manifest the fresh channel names (stored with the channel
    /// once it passes its checks), else the last stored one.
    private func resolveManifest(fresh: OEMDiskCache.ChannelRecord?, record: OEMDiskCache.ChannelRecord?, work: Work, generation: Int,
                                 done: @escaping () -> Void, completion: @escaping (Result<OEMManifest, OEMLoadError>) -> Void) {
        func land(_ result: Result<OEMManifest, OEMLoadError>) {
            HUDMainRunLoop.perform { [self] in
                guard generation == self.generation else { return }
                done()
                completion(result)
            }
        }
        func stored() -> Result<OEMManifest, OEMLoadError> {
            guard let record, let found = try? self.manifest(in: record, downloaded: nil) else { return .failure(.unavailable) }
            return .success(found)
        }
        guard let fresh else { land(stored()); return }
        guard let channel = try? OEMChannel.decode(fresh.body) else { land(record == nil ? .failure(.invalidData) : stored()); return }
        if case .pointer(let asset) = channel, disk.manifest(asset) == nil {
            guard let url = OEMPath.url(asset.path) else { land(.failure(.refused)); return }
            let ticket = transport.fetch(url, cap: asset.bytes, kind: .json, generation: generation) { [self] result in
                io.async { [self] in
                    switch result {
                    case .failure(let error): land(record == nil ? .failure(error == .cancelled ? .cancelled : .unavailable) : stored())
                    case .success(let response):
                        do { land(.success(try adopt(fresh, downloaded: response.data, replacing: record))) }
                        catch let error as OEMLoadError { land(error == .updateNeeded || record == nil ? .failure(error) : stored()) }
                        catch { land(.failure(.invalidData)) }
                    }
                }
            }
            work.attach(ticket)
            return
        }
        do { land(.success(try adopt(fresh, downloaded: nil, replacing: record))) }
        catch let error as OEMLoadError { land(error == .updateNeeded || record == nil ? .failure(error) : stored()) }
        catch { land(.failure(.invalidData)) }
    }

    /// On `io`: the channel's manifest checked and decoded; a channel that
    /// differs from the stored one is then stored as the last good one, and
    /// other releases' files are dropped.
    private func adopt(_ channel: OEMDiskCache.ChannelRecord, downloaded: Data?, replacing record: OEMDiskCache.ChannelRecord?) throws -> OEMManifest {
        let manifest = try self.manifest(in: channel, downloaded: downloaded)
        guard channel != record else { return manifest }
        disk.storeChannel(channel)
        disk.keepOnly(release: manifest.releaseId, manifest: try? OEMChannel.decode(channel.body))
        return manifest
    }

    /// On `io`: the manifest a channel names (`downloaded`, checked, then
    /// stored; else from the disk), or the channel itself when it is the manifest.
    private func manifest(in channel: OEMDiskCache.ChannelRecord, downloaded: Data?) throws -> OEMManifest {
        switch try OEMChannel.decode(channel.body) {
        case .inline: return try OEMManifest.decode(channel.body)
        case .pointer(let asset):
            if let downloaded {
                guard OEMDiskCache.matches(downloaded, asset) else { throw OEMLoadError.invalidData }
                let manifest = try OEMManifest.decode(downloaded)
                disk.storeManifest(downloaded, asset: asset)
                return manifest
            }
            guard let data = disk.manifest(asset) else { throw OEMLoadError.unavailable }
            return try OEMManifest.decode(data)
        }
    }

    /// One release JSON file: from the disk, else downloaded within its size,
    /// checked against its SHA-256 and stored; parsed on `io`; lands on main.
    private func file<Value>(_ asset: OEMAsset, release: String, parse: @escaping (Data) throws -> Value,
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
                if let data = disk.json(asset, release: release) { land(.success(data)); return }
                guard environment.allowsNetwork else { land(.failure(.unavailable)); return }
                guard let url = OEMPath.url(asset.path) else { land(.failure(.refused)); return }
                let ticket = transport.fetch(url, cap: asset.bytes, kind: .json, generation: generation) { [self] result in
                    io.async { [self] in
                        land(result.flatMap { response in
                            guard OEMDiskCache.matches(response.data, asset) else { return .failure(.invalidData) }
                            disk.storeJSON(response.data, asset: asset, release: release)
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
        let key = request.url.absoluteString
        io.async { [self] in
            guard !work.isCancelled else { land(.failure(.cancelled)); return }
            if let data = disk.image(for: key) { land(decode(data)); return }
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

/// The one long-lived download session: OEM's data host over HTTPS only, no
/// redirects, cookies, credentials or URL cache, a byte cap per file, the
/// User-Agent "EndfieldHUD/<version>". Thread-safe; completions run on its
/// delegate queue.
final class OEMTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Kind { case json, image }
    struct Response { let data: Data; let notModified: Bool; let etag: String? }
    typealias Completion = (Result<Response, OEMLoadError>) -> Void

    /// Cancels its download.
    final class Ticket {
        private let task: URLSessionTask
        fileprivate init(_ task: URLSessionTask) { self.task = task }
        func cancel() { task.cancel() }
    }

    private final class Job {
        let cap: Int, kind: Kind, conditional: Bool
        var buffer = Data(), etag: String?, notModified = false
        var completion: Completion?
        init(cap: Int, kind: Kind, conditional: Bool, completion: @escaping Completion) {
            self.cap = cap; self.kind = kind; self.conditional = conditional; self.completion = completion
        }
    }

    private let configuration: () -> URLSessionConfiguration
    private let userAgent: String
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

    init(configuration: @escaping () -> URLSessionConfiguration, userAgent: String) {
        self.configuration = configuration; self.userAgent = userAgent
    }

    /// HTTPS on OEM's data host, no user, password or other port.
    static func isAllowed(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == OEMRules.Channel.host
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }

    /// Starts one GET, or completes at once with `refused` for any other
    /// address, and with `cancelled` for work of a `generation` before the
    /// last `invalidate` (the HUD closed after it was queued: no new session
    /// opens for it). `etag` asks the server to answer 304 when it still matches.
    @discardableResult
    func fetch(_ url: URL, cap: Int, kind: Kind, etag: String? = nil, generation: Int, completion: @escaping Completion) -> Ticket? {
        guard Self.isAllowed(url), cap > 0 else { completion(.failure(.refused)); return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(kind == .json ? "application/json" : "image/webp,image/*", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        lock.lock()
        guard generation == self.generation else { lock.unlock(); completion(.failure(.cancelled)); return nil }
        let session = self.session ?? makeSession()
        self.session = session
        let task = session.dataTask(with: request)
        jobs[ObjectIdentifier(task)] = Job(cap: cap, kind: kind, conditional: etag != nil, completion: completion)
        lock.unlock()
        task.resume()
        return Ticket(task)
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
        configuration.timeoutIntervalForResource = OEMRules.Network.timeout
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
        if http.statusCode == 304, job.conditional {
            lock.lock(); job.notModified = true; job.etag = http.value(forHTTPHeaderField: "ETag"); lock.unlock()
            completionHandler(.allow); return
        }
        guard (200...299).contains(http.statusCode) else {
            completionHandler(.cancel); finish(dataTask, .failure(.http(http.statusCode))); return
        }
        guard http.expectedContentLength <= Int64(job.cap) else {
            completionHandler(.cancel); finish(dataTask, .failure(.tooLarge)); return
        }
        let mime = http.mimeType?.lowercased() ?? ""
        let accepted = job.kind == .json
            ? mime.isEmpty || mime.contains("json") || mime == "text/plain" || mime == "application/octet-stream"
            : mime.isEmpty || mime.hasPrefix("image/") || mime == "application/octet-stream"
        guard accepted else { completionHandler(.cancel); finish(dataTask, .failure(.invalidData)); return }
        lock.lock(); job.etag = http.value(forHTTPHeaderField: "ETag"); lock.unlock()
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
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let job = jobs[ObjectIdentifier(task)]
        let response = job.map { Response(data: $0.buffer, notModified: $0.notModified, etag: $0.etag) }
        lock.unlock()
        guard let response else { return }
        if let error {
            finish(task, .failure((error as? URLError)?.code == .cancelled ? .cancelled : .transport))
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

/// OEM's files on disk (one folder, D4). Not thread-safe: the loader uses it
/// on one serial queue only.
///
/// - `channel.bin`: the last good channel file and its ETag.
/// - `manifests/<sha256>.json`: that channel's manifest.
/// - `data/<releaseId>/<sha256>.json`: the release's JSON, within
///   `OEMRules.Cache.dataReserveBytes`; other releases are dropped.
/// - `images/<aa>/<sha256 of the URL>.bin`: downloaded images keyed by their
///   full versioned URL, evicted oldest first above the image budget.
///
/// JSON is checked against its SHA-256 and size on every read. Images and the
/// channel are kept in `TerraFogCache`'s manner: a magic header, the format
/// version, the key, the length and a CRC-32 of the bytes, written atomically,
/// so a damaged, swapped or foreign file is never used.
final class OEMDiskCache {
    struct ChannelRecord: Codable, Equatable {
        let etag: String?
        let body: Data
    }

    static let magic = Data("EHUDOEM1".utf8)
    static let formatVersion: UInt32 = 1
    static let channelKey = "channel"

    let root: URL
    let imageBudget: Int
    let dataBudget: Int
    private struct Entry { var size: Int; var date: Date }
    private var index: [String: Entry]?
    private var imageBytes = 0
    private var images: URL { root.appendingPathComponent("images", isDirectory: true) }
    private var manifests: URL { root.appendingPathComponent("manifests", isDirectory: true) }
    private var releases: URL { root.appendingPathComponent("data", isDirectory: true) }

    init(root: URL, imageBudget: Int = OEMRules.Cache.diskBytes - OEMRules.Cache.dataReserveBytes,
         dataBudget: Int = OEMRules.Cache.dataReserveBytes) {
        self.root = root; self.imageBudget = imageBudget; self.dataBudget = dataBudget
    }

    /// The bytes held for images (from a scan of the folder on first use).
    var imageBytesHeld: Int { loadIndex(); return imageBytes }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The asset's own size and SHA-256.
    static func matches(_ data: Data, _ asset: OEMAsset) -> Bool {
        data.count == asset.bytes && sha256(data) == asset.sha256
    }

    // MARK: Channel and JSON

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

    func json(_ asset: OEMAsset, release: String) -> Data? {
        guard OEMRelease.isSafeIdentifier(release) else { return nil }
        return checked(releases.appendingPathComponent(release, isDirectory: true).appendingPathComponent(asset.sha256 + ".json"), asset)
    }

    /// Kept while the release's files stay within `dataBudget`.
    func storeJSON(_ data: Data, asset: OEMAsset, release: String) {
        guard OEMRelease.isSafeIdentifier(release), Self.matches(data, asset) else { return }
        let folder = releases.appendingPathComponent(release, isDirectory: true)
        let held = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey]))?
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) } ?? 0
        guard held + data.count <= dataBudget else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: folder.appendingPathComponent(asset.sha256 + ".json"), options: .atomic)
    }

    /// Drops every other release's JSON and every other manifest.
    func keepOnly(release: String, manifest channel: OEMChannel?) {
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: releases, includingPropertiesForKeys: nil)) ?? []
        where folder.lastPathComponent != release { try? fm.removeItem(at: folder) }
        let kept: String? = { if case .pointer(let asset)? = channel { return asset.sha256 + ".json" }; return nil }()
        for file in (try? fm.contentsOfDirectory(at: manifests, includingPropertiesForKeys: nil)) ?? []
        where file.lastPathComponent != kept { try? fm.removeItem(at: file) }
    }

    private func checked(_ url: URL, _ asset: OEMAsset) -> Data? {
        guard let data = try? WorldMapBinaryReader.data(at: url, bytes: asset.bytes...asset.bytes), Self.matches(data, asset) else { return nil }
        return data
    }

    // MARK: Images

    func image(for key: String) -> Data? {
        let (url, name) = location(for: key)
        guard let payload = read(url, key: key, maximum: OEMRules.Network.imageMaximumBytes) else { return nil }
        // The file's date is its last use, so eviction drops the least recently used first.
        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        index?[name]?.date = now
        return payload
    }

    func storeImage(_ data: Data, for key: String) {
        guard !data.isEmpty, data.count <= OEMRules.Network.imageMaximumBytes else { return }
        let (url, name) = location(for: key)
        loadIndex()
        guard let size = write(data, key: key, to: url) else { return }
        imageBytes += size - (index?[name]?.size ?? 0)
        index?[name] = Entry(size: size, date: Date())
        evictIfNeeded()
    }

    /// Oldest first, down to `OEMRules.Cache.evictionTarget` of the budget.
    private func evictIfNeeded() {
        guard imageBytes > imageBudget, let entries = index else { return }
        let target = Int(Double(imageBudget) * OEMRules.Cache.evictionTarget)
        for (name, entry) in entries.sorted(by: { $0.value.date < $1.value.date }) {
            guard imageBytes > target else { break }
            try? FileManager.default.removeItem(at: images.appendingPathComponent(name))
            index?[name] = nil
            imageBytes -= entry.size
        }
    }

    private func loadIndex() {
        guard index == nil else { return }
        var entries: [String: Entry] = [:], total = 0
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        let prefix = images.standardizedFileURL.path + "/"
        if let walk = FileManager.default.enumerator(at: images, includingPropertiesForKeys: keys) {
            for case let url as URL in walk {
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
                let path = url.standardizedFileURL.path
                guard path.hasPrefix(prefix) else { continue }
                let size = values.fileSize ?? 0
                entries[String(path.dropFirst(prefix.count))] = Entry(size: size, date: values.contentModificationDate ?? .distantPast)
                total += size
            }
        }
        index = entries
        imageBytes = total
    }

    private func location(for key: String) -> (URL, String) {
        let hash = Self.sha256(Data(key.utf8))
        let name = String(hash.prefix(2)) + "/" + hash + ".bin"
        return (images.appendingPathComponent(name), name)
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
