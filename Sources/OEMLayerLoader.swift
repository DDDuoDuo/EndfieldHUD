import Foundation

/// A 3D Map area ready to build: its checked level, its floor meshes and,
/// when asked for, its landmark models.
struct OEMLayerArea {
    let place: OEMLayerPlace
    let level: OEMLayerLevel
    let floors: OEMLayerMesh
    let landmarks: OEMLayerMesh?
}

/// A region's Overview files, checked and ready to build: its scene file,
/// its mesh pack's bytes and its drawn textures' bytes by name.
struct OEMOverviewDownload {
    let file: OEMOverviewFile
    let pack: Data
    let textures: [String: Data]
}

/// What an area's first open waits on: bytes received out of the total, nil
/// while the total is unknown (the page's loader then repeats its count).
struct OEMLayerProgress: Equatable {
    let received: Int
    let total: Int?

    var fraction: Double? { total.map { $0 > 0 ? min(1, Double(received) / Double($0)) : 1 } }
}

/// Why an area has no 3D view; the page shows these.
enum OEMLayerFailure: Error, Equatable {
    /// Nothing kept and no connection (the page's loader reads UPLINK FAILED).
    case offline
    /// A download or a check failed, the server asked for a
    /// pause, or requests stopped after failures (UPLINK FAILED too).
    case unavailable
    /// The index lists no such area ("No 3D map for this area").
    case notInIndex
}

/// The 3D loader's time and its delayed calls on the main thread; tests move both by hand.
struct OEMLayerClock {
    var now: () -> Date
    var after: (TimeInterval, @escaping () -> Void) -> Void

    static func live(now: @escaping () -> Date) -> OEMLayerClock {
        OEMLayerClock(now: now) { delay, block in HUDMainRunLoop.add(Timer(timeInterval: delay, repeats: false) { _ in block() }) }
    }
}

/// The 3D Map's downloads (OEM's Layered preview files). Main thread only,
/// except where noted. One instance lives as long as the app (`OEMLoader.layers`).
///
/// - Areas use only the active SDK catalog. Metadata and meshes are
///   checked against its sizes and digests, including on cache hits.
///   Overview packs remain on Atlos. Requests run one at a time with
///   a gap, only for the area or overview being opened.
/// - A 429 or 503 pauses every request for its `Retry-After` (at most
///   `maximumPause`), else `retryAfter`; after `maximumFailuresInARow`
///   failed requests in a row none runs until the next launch. A failed area
///   is tried again at the next area change or after `retryAfter`, at most
///   `maximumAttempts` times per launch. Only a server's answer counts (an
///   error status, a body refused or too large, a failed check): an
///   offline Mac, and a request the pause held back, count toward neither.
///   Kept files keep working through all of it.
/// - Disk reads, checks and parsing run on one utility queue; results land
///   on the main run loop. `cancel` drops one load (an area change, a map
///   leaving): its requests stop once no other waiter needs them, and every
///   other load and the index read go on. `close` (the HUD closing) drops
///   all waiting work: nothing started before lands.
final class OEMLayerLoader {
    let environment: OEMLoaderEnvironment
    private let clock: OEMLayerClock
    private let transport: OEMTransport
    private let io = DispatchQueue(label: "EndfieldHUD.OEMLayerLoader", qos: .utility)
    /// Used only on `io`.
    private let disk: OEMDiskCache

    /// Installed on main with the release. Changing the catalog retires
    /// outstanding area requests and their backoff state.
    var index: OEMLayerIndex? {
        didSet {
            guard oldValue != index else { return }
            for key in Array(waiters.keys) { drop(key) }
            waiters.removeAll()
            failures.removeAll()
        }
    }
    private var generation = 0
    /// Raised by `close` only: the transport refuses fetches of earlier ones.
    private var sessionGeneration = 0
    private var waiting: [Request] = []
    private var running: Request?
    private var readyAt = Date.distantPast
    private var pumpScheduled = false
    private var pausedUntil: Date?
    private var failuresInARow = 0
    private var failures: [String: AreaFailure] = [:]
    private var waiters: [String: [(ticket: Ticket, completion: (Result<OEMLayerArea, OEMLayerFailure>) -> Void)]] = [:]
    private var overviewWaiters: [String: [(ticket: Ticket, completion: (Result<OEMOverviewDownload, OEMLayerFailure>) -> Void)]] = [:]
    /// Each load under way, by its waiters' key: its meter, which its requests carry.
    private var chains: [String: Meter] = [:]

    /// Requests stop after `maximumFailuresInARow` failures until the next launch.
    private(set) var isStopped = false

    /// One caller's wait on a load (`load`, `loadOverview`): `cancel(_:)` drops that wait only.
    final class Ticket {}

    /// The last ticket of a map's loads (its hooks hold one: the map cancels its own load only).
    final class Claim {
        var ticket: Ticket?
    }

    private final class Request {
        let url: URL, kind: OEMTransport.Kind, cap: Int
        let meter: Meter
        let completion: (Result<OEMTransport.Response, OEMLoadError>) -> Void
        var ticket: OEMTransport.Ticket?
        init(url: URL, kind: OEMTransport.Kind, cap: Int, meter: Meter,
             completion: @escaping (Result<OEMTransport.Response, OEMLoadError>) -> Void) {
            self.url = url; self.kind = kind; self.cap = cap
            self.meter = meter; self.completion = completion
        }
    }

    private struct AreaFailure {
        var failure: OEMLayerFailure
        var attempts: Int
        var at: Date
        /// Another area was asked for since (an area change allows a new attempt).
        var changed = false
    }

    init(environment: OEMLoaderEnvironment, clock: OEMLayerClock? = nil) {
        self.environment = environment
        self.clock = clock ?? .live(now: environment.now)
        transport = OEMTransport(configuration: environment.configuration, userAgent: OEMLoader.userAgent,
                                 resourceTimeout: OEMRules.Layer.resourceTimeout)
        disk = OEMDiskCache(root: environment.cacheDirectory)
    }

    deinit { transport.invalidate() }

    func loadIndex(completion: @escaping (Result<OEMLayerIndex, OEMLayerFailure>) -> Void) {
        completion(index.map { .success($0) } ?? .failure(.notInIndex))
    }

    /// The active metadata and requested mesh files must all be present.
    func isKept(_ place: OEMLayerPlace, landmarks: Bool, completion: @escaping (Bool) -> Void) {
        precondition(Thread.isMainThread)
        guard let entry = index?.files[place.level], entry.subregion == place.area else { completion(false); return }
        io.async { [disk] in
            let kept = disk.layerJSON(place.level).map { OEMDiskCache.matches($0.body, entry.metadata) } == true
                && disk.hasLayerBinary(entry.terrain.filename)
                && (!landmarks || entry.landmark.map { disk.hasLayerBinary($0.filename) } ?? true)
            HUDMainRunLoop.perform { completion(kept) }
        }
    }

    // MARK: Areas

    /// Opens `place` of `region`: its JSON, its floor meshes and (with
    /// `landmarks`) its landmark models, kept or downloaded, each checked.
    /// `progress` reports the bytes of what has to be downloaded, at most
    /// once per `progressInterval`. A later `cancel` of the returned ticket,
    /// or `close`, drops the completion.
    @discardableResult
    func load(_ place: OEMLayerPlace, region: String, landmarks: Bool, progress: @escaping (OEMLayerProgress) -> Void,
              completion: @escaping (Result<OEMLayerArea, OEMLayerFailure>) -> Void) -> Ticket {
        precondition(Thread.isMainThread)
        let ticket = Ticket()
        guard let files = index?.files[place.level], files.subregion == place.area else {
            completion(.failure(.notInIndex)); return ticket
        }
        for key in failures.keys where key != place.level { failures[key]?.changed = true }
        if let refused = refusal(place.level) { completion(.failure(refused)); return ticket }
        let key = place.level + (landmarks ? "+landmarks" : "")
        waiters[key, default: []].append((ticket, completion))
        guard waiters[key]?.count == 1 else { return ticket }
        let generation = self.generation
        let meter = Meter(clock: clock, report: progress)
        chains[key] = meter
        func finish(_ result: Result<OEMLayerArea, OEMLayerFailure>) {
            guard isLive(generation, meter) else { return }
            meter.finish()
            chains[key] = nil
            switch result {
            case .success: failures[place.level] = nil
            case .failure(.notInIndex): break
            case .failure(let failure): recordFailure(failure, of: place.level)
            }
            waiters.removeValue(forKey: key)?.forEach { $0.completion(result) }
        }
        let metadata = files.metadata
        let meshes = [files.terrain.filename] + (files.landmark.map { [$0.filename] } ?? [])
        fetch(place.level, url: OEMPath.url(metadata.path), kind: .json, cap: metadata.bytes, counted: false,
              meter: meter, generation: generation, source: metadata.sha256, meshes: { _ in meshes }, decode: { data -> OEMLayerLevel? in
            guard OEMDiskCache.matches(data, metadata),
                  let level = try? OEMLayerLevel.decode(data, level: place.level, subregion: place.area, region: region, files: files),
                  files.matches(level) else { return nil }
            return level
        }) { [self] result in
            switch result {
            case .failure(let error): finish(.failure(error))
            case .success(let level):
                meter.expect(level.floorBytes + (landmarks ? level.landmarkBytes ?? 0 : 0))
                mesh(files.terrain, parts: level.floorParts, floors: true, meter: meter, generation: generation) { [self] result in
                    switch result {
                    case .failure(let error): finish(.failure(error))
                    case .success(let floors):
                        guard landmarks, let landmark = level.landmark, let asset = files.landmark else {
                            finish(.success(OEMLayerArea(place: place, level: level, floors: floors, landmarks: nil)))
                            return
                        }
                        mesh(asset, parts: landmark.parts, floors: false, meter: meter, generation: generation) { models in
                            finish(models.map { OEMLayerArea(place: place, level: level, floors: floors, landmarks: $0) })
                        }
                    }
                }
            }
        }
        return ticket
    }

    /// A load's steps go on while the HUD stays open and a waiter wants it.
    private func isLive(_ generation: Int, _ meter: Meter) -> Bool { generation == self.generation && !meter.isCancelled }

    /// An area's (or an Overview's) failed attempt: one more toward
    /// `maximumAttempts` only once a server answered (an offline Mac, and the
    /// server's pause holding requests back, count none); the wait before
    /// the next attempt starts either way.
    private func recordFailure(_ failure: OEMLayerFailure, of key: String) {
        let answered = failure != .offline && !isPaused
        failures[key] = AreaFailure(failure: failure, attempts: (failures[key]?.attempts ?? 0) + (answered ? 1 : 0), at: clock.now())
    }

    // MARK: Overview

    /// Opens `region`'s Overview pack (OEM's Diorama): its scene file, then
    /// the textures its drawn looks read, then its mesh pack, each kept or
    /// downloaded once and checked (a texture's SHA-256 is its name, the
    /// pack's starts with the digits in its name and its size is its
    /// manifest's). The folder is content-addressed: a kept file is never
    /// asked for again. `progress` reports the bytes to download (the pack's
    /// from its manifest, each texture's as its answer comes). Paced, refused
    /// and retried as an area is; a later `cancel` of the returned ticket, or
    /// `close`, drops the completion.
    @discardableResult
    func loadOverview(_ region: String, progress: @escaping (OEMLayerProgress) -> Void,
                      completion: @escaping (Result<OEMOverviewDownload, OEMLayerFailure>) -> Void) -> Ticket {
        precondition(Thread.isMainThread)
        let ticket = Ticket()
        guard let pack = OEMRules.Overview.packs[region], let url = OEMOverviewSource.file(pack.file) else {
            completion(.failure(.notInIndex)); return ticket
        }
        let key = OEMOverviewSource.diskName(region: region)
        for name in failures.keys where name != key { failures[name]?.changed = true }
        if let refused = refusal(key) { completion(.failure(refused)); return ticket }
        overviewWaiters[key, default: []].append((ticket, completion))
        guard overviewWaiters[key]?.count == 1 else { return ticket }
        let generation = self.generation
        let meter = Meter(clock: clock, report: progress, growing: true)
        chains[key] = meter
        func finish(_ result: Result<OEMOverviewDownload, OEMLayerFailure>) {
            guard isLive(generation, meter) else { return }
            meter.finish()
            chains[key] = nil
            switch result {
            case .success: failures[key] = nil
            case .failure(let failure): recordFailure(failure, of: key)
            }
            overviewWaiters.removeValue(forKey: key)?.forEach { $0.completion(result) }
        }
        fetch(key, url: url, kind: .json, cap: OEMRules.Layer.jsonMaximumBytes, counted: false, meter: meter,
              generation: generation, source: OEMOverviewSource.key, meshes: { file in
            [OEMOverviewSource.diskName(region: region, pack: file.binary)]
                + file.drawnTextures.values.map { OEMOverviewSource.diskName(region: region, texture: $0.file) }
        }, decode: { try? OEMOverviewFile.decode($0, region: region) }) { [self] result in
            switch result {
            case .failure(let error): finish(.failure(error))
            case .success(let file): overviewFiles(file, key: key, meter: meter, generation: generation, finish: finish)
            }
        }
        return ticket
    }

    /// The Overview's textures, then its pack (`loadOverview`).
    private func overviewFiles(_ file: OEMOverviewFile, key: String, meter: Meter, generation: Int,
                               finish: @escaping (Result<OEMOverviewDownload, OEMLayerFailure>) -> Void) {
        guard let packBytes = file.packBytes else { finish(.failure(.unavailable)); return }
        meter.expect(packBytes)
        let textures = file.drawnTextures.sorted { $0.key < $1.key }
        var loaded: [String: Data] = [:]
        func next(_ index: Int) {
            guard index < textures.count else { packFile(); return }
            let (name, texture) = textures[index]
            let stored = OEMOverviewSource.diskName(region: file.region, texture: texture.file), hash = String(texture.file.prefix(64))
            fetch(stored, url: OEMOverviewSource.texture(texture.file), kind: .image, cap: OEMRules.Overview.textureMaximumBytes, counted: false,
                  meter: meter, generation: generation, decode: { OEMDiskCache.sha256($0) == hash ? $0 : nil }) { result in
                switch result {
                case .success(let data): loaded[name] = data; next(index + 1)
                case .failure(let failure): finish(.failure(failure))
                }
            }
        }
        func packFile() {
            let stored = OEMOverviewSource.diskName(region: file.region, pack: file.binary)
            let prefix = String(file.binary.dropFirst(file.pack.stem.count + 1).prefix(OEMRules.Layer.hashDigits))
            fetch(stored, url: OEMOverviewSource.file(file.binary), kind: .binary, cap: packBytes, counted: true, meter: meter, generation: generation,
                  decode: { $0.count == packBytes && OEMDiskCache.sha256($0).hasPrefix(prefix) ? $0 : nil }) { result in
                switch result {
                case .success(let data): finish(.success(OEMOverviewDownload(file: file, pack: data, textures: loaded)))
                case .failure(let failure): finish(.failure(failure))
                }
            }
        }
        next(0)
    }

    /// Areas and Overview share cache reads, validation, pacing and cancellation.
    /// JSON records own the list of meshes to retain. A binary is its own key.
    private func fetch<Value>(_ stored: String, url: URL?, kind: OEMTransport.Kind, cap: Int, counted: Bool,
                              meter: Meter, generation: Int, source: String? = nil, meshes: @escaping (Value) -> [String] = { _ in [] },
                              decode: @escaping (Data) -> Value?, completion: @escaping (Result<Value, OEMLayerFailure>) -> Void) {
        io.async { [self] in
            let data: Data?
            if let source {
                data = disk.layerJSON(stored).flatMap { $0.source == source ? $0.body : nil }
            } else {
                data = disk.layerBinary(stored)
            }
            let kept = data.flatMap(decode)
            HUDMainRunLoop.perform { [self] in
                guard isLive(generation, meter) else { return }
                if let kept {
                    if counted { meter.skip(cap) }
                    completion(.success(kept)); return
                }
                guard canRequest, let url else { completion(.failure(environment.allowsNetwork ? .unavailable : .offline)); return }
                request(url, kind: kind, cap: cap, meter: meter) { [self] result in
                    switch result {
                    case .failure(let error): completion(.failure(error == .offline ? .offline : .unavailable))
                    case .success(let response):
                        io.async { [self] in
                            let value = decode(response.data)
                            if let value {
                                if let source {
                                    disk.storeLayerJSON(.init(source: source, validators: response.validators, checked: clock.now(), body: response.data),
                                                        name: stored, meshes: meshes(value))
                                } else {
                                    disk.storeLayerBinary(response.data, name: stored)
                                }
                            }
                            HUDMainRunLoop.perform { [self] in
                                guard isLive(generation, meter) else { return }
                                guard let value else { failed(); completion(.failure(.unavailable)); return }
                                completion(.success(value))
                            }
                        }
                    }
                }
            }
        }
    }

    private func mesh(_ asset: OEMAsset, parts: [OEMLayerLevel.Part], floors: Bool, meter: Meter, generation: Int,
                      completion: @escaping (Result<OEMLayerMesh, OEMLayerFailure>) -> Void) {
        fetch(asset.filename, url: OEMPath.url(asset.path), kind: .binary, cap: asset.bytes, counted: true, meter: meter,
              generation: generation, decode: { bytes in
            guard bytes.count == asset.bytes else { return nil }
            return try? OEMLayerMesh.decode(bytes, name: asset.filename, parts: parts, floors: floors, sha256: asset.sha256)
        }, completion: completion)
    }

    /// A map's area change or leave: `ticket`'s wait is dropped. A load no
    /// one waits for any more stops: its queued requests go and its running
    /// one is cancelled. Other loads, discovery and the index read go on.
    func cancel(_ ticket: Ticket) {
        precondition(Thread.isMainThread)
        for (key, list) in waiters where list.contains(where: { $0.ticket === ticket }) {
            let rest = list.filter { $0.ticket !== ticket }
            waiters[key] = rest.isEmpty ? nil : rest
            if rest.isEmpty { drop(key) }
        }
        for (key, list) in overviewWaiters where list.contains(where: { $0.ticket === ticket }) {
            let rest = list.filter { $0.ticket !== ticket }
            overviewWaiters[key] = rest.isEmpty ? nil : rest
            if rest.isEmpty { drop(key) }
        }
    }

    /// The load of `key` stops: its steps land nowhere, its requests go.
    private func drop(_ key: String) {
        guard let meter = chains.removeValue(forKey: key) else { return }
        meter.cancel()
        waiting.removeAll { $0.meter === meter }
        guard let running, running.meter === meter else { return }
        running.ticket?.cancel()
        self.running = nil
        readyAt = clock.now().addingTimeInterval(OEMRules.Layer.requestGap)
        pump()
    }

    /// The HUD closing: every load, discovery and the index read are
    /// dropped, the running download is cancelled and the session closes.
    func close() {
        precondition(Thread.isMainThread)
        generation &+= 1
        waiters.removeAll()
        overviewWaiters.removeAll()
        chains.values.forEach { $0.cancel() }
        chains.removeAll()
        waiting.removeAll()
        if let running {
            running.ticket?.cancel()
            self.running = nil
            readyAt = clock.now().addingTimeInterval(OEMRules.Layer.requestGap)
        }
        sessionGeneration &+= 1
        transport.invalidate(generation: sessionGeneration)
    }

    // MARK: Steps

    /// No new attempt for an area that failed: until another area was asked
    /// for or `retryAfter` passed, and never past `maximumAttempts`.
    private func refusal(_ level: String) -> OEMLayerFailure? {
        guard let failed = failures[level] else { return nil }
        if failed.attempts >= OEMRules.Layer.maximumAttempts { return failed.failure }
        let waited = clock.now().timeIntervalSince(failed.at)
        return failed.changed || waited >= OEMRules.Layer.retryAfter || waited < 0 ? nil : failed.failure
    }

    private var canRequest: Bool { environment.allowsNetwork && !isStopped && !isPaused }

    private var isPaused: Bool { pausedUntil.map { clock.now() < $0 } ?? false }

    // MARK: Requests

    /// Queues one GET; it starts when the one before has finished and the gap
    /// has passed. The completion runs on main for this session only.
    private func request(_ url: URL, kind: OEMTransport.Kind, cap: Int, meter: Meter,
                         completion: @escaping (Result<OEMTransport.Response, OEMLoadError>) -> Void) {
        waiting.append(Request(url: url, kind: kind, cap: cap, meter: meter, completion: completion))
        pump()
    }

    private func pump() {
        guard running == nil, !waiting.isEmpty else { return }
        guard canRequest else {
            let refused = waiting
            waiting.removeAll()
            refused.forEach { $0.completion(.failure(environment.allowsNetwork ? .refused : .offline)) }
            return
        }
        let wait = readyAt.timeIntervalSince(clock.now())
        guard wait <= 0 else {
            guard !pumpScheduled else { return }
            pumpScheduled = true
            clock.after(wait) { [self] in pumpScheduled = false; pump() }
            return
        }
        let job = waiting.removeFirst()
        running = job
        var retryAfter: TimeInterval?
        let meter = job.meter
        let observer = OEMTransport.Observer(answer: { response in
            retryAfter = Self.retryAfter(response)
            meter.answer(response)
        }, received: { meter.receive($0) })
        job.ticket = transport.fetch(job.url, cap: job.cap, kind: job.kind, generation: sessionGeneration, observer: observer) { [self] result in
            HUDMainRunLoop.perform { [self] in
                guard running === job else { return }
                running = nil
                let now = clock.now()
                readyAt = now.addingTimeInterval(OEMRules.Layer.requestGap)
                switch result {
                case .success: failuresInARow = 0
                // No server answered: an offline Mac (or a cancel) counts toward no stop.
                case .failure(.cancelled), .failure(.offline): break
                case .failure(let error):
                    if case .http(let status) = error, status == 429 || status == 503 {
                        pausedUntil = now.addingTimeInterval(min(retryAfter ?? OEMRules.Layer.retryAfter, OEMRules.Layer.maximumPause))
                    }
                    failed()
                }
                job.completion(result)
                pump()
            }
        }
    }

    /// One more failed request in a row (a refused answer or a file that failed its checks).
    private func failed() {
        failuresInARow += 1
        if failuresInARow >= OEMRules.Layer.maximumFailuresInARow { isStopped = true }
    }

    /// `Retry-After` in seconds or as an HTTP date (delegate queue).
    static func retryAfter(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }

    /// Bytes of one area's downloads, reported at most once per
    /// `progressInterval` (main thread; byte counts arrive from the delegate queue).
    private final class Meter {
        private let clock: OEMLayerClock
        private let report: (OEMLayerProgress) -> Void
        private let lock = NSLock()
        /// Bytes of finished downloads, and of the running one.
        private var done = 0, current = 0
        private var total: Int?
        private var reported: Date?
        private var scheduled = false, finished = false

        /// Each answer's length joins the total (the Overview's textures, whose sizes no manifest gives).
        private let growing: Bool

        init(clock: OEMLayerClock, report: @escaping (OEMLayerProgress) -> Void, growing: Bool = false) {
            self.clock = clock; self.report = report; self.growing = growing
        }

        /// The remaining files are known: their bytes join the total.
        func expect(_ bytes: Int) {
            lock.lock(); total = done + current + bytes; lock.unlock()
        }

        /// A file already kept: its bytes leave the total.
        func skip(_ bytes: Int) {
            lock.lock(); total = total.map { max(done + current, $0 - bytes) }; lock.unlock()
        }

        /// A download's answer: a JSON file's length, before the rest is known.
        func answer(_ response: HTTPURLResponse) {
            lock.lock()
            done += current; current = 0
            if growing, let known = total, response.expectedContentLength > 0 {
                total = known + Int(response.expectedContentLength)
            } else if total == nil, response.expectedContentLength > 0 {
                total = done + Int(response.expectedContentLength)
            }
            lock.unlock()
        }

        func receive(_ bytes: Int) {
            lock.lock(); current = bytes; lock.unlock()
            HUDMainRunLoop.perform { [self] in post() }
        }

        func finish() { finished = true }

        /// No one waits for the load any more: it reports nothing and its steps stop.
        private(set) var isCancelled = false
        func cancel() { isCancelled = true; finished = true }

        private func post() {
            guard !finished else { return }
            let now = clock.now()
            if let reported, now.timeIntervalSince(reported) < OEMRules.Layer.progressInterval, now >= reported {
                guard !scheduled else { return }
                scheduled = true
                clock.after(OEMRules.Layer.progressInterval - now.timeIntervalSince(reported)) { [self] in scheduled = false; post() }
                return
            }
            reported = now
            lock.lock()
            let progress = OEMLayerProgress(received: done + current, total: total.map { max($0, done + current) })
            lock.unlock()
            report(progress)
        }
    }
}
