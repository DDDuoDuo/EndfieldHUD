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
/// while the total is unknown (the bar is then indeterminate).
struct OEMLayerProgress: Equatable {
    let received: Int
    let total: Int?

    var fraction: Double? { total.map { $0 > 0 ? min(1, Double(received) / Double($0)) : 1 } }
}

/// Why an area has no 3D view; the page words these.
enum OEMLayerFailure: Error, Equatable {
    /// Nothing kept and no connection ("Connect to the internet to download the 3D map").
    case offline
    /// A download, a check or discovery failed, the server asked for a
    /// pause, or requests stopped after failures ("3D map data could not be loaded").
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
/// - Where: `source`, the data channel's entry when `stable.json` names one
///   (`observeChannel`, called on each read of the channel), else the
///   temporary path's folder from `OEMLayerRecord`, else
///   `OEMRules.Layer.knownFolder`.
/// - Discovery (temporary path only): at most once per
///   `discoveryInterval`, when an area opens, OEM's home page is read with
///   its last validators; only a new build id reads the main script, also
///   conditionally. Once per launch an `index.json` that answers 404 runs it
///   again at once.
/// - Requests: one at a time (`concurrency`), `requestGap` apart, only for
///   an area being opened: the index once per source, the level's JSON
///   (re-checked with its ETag at most once per `discoveryInterval`), its
///   floor meshes and, when landmarks show, its landmark models. Meshes are
///   content-addressed: each name downloads once. Nothing runs on a timer.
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

    /// The index for `indexSource`, once read.
    private(set) var index: OEMLayerIndex?
    private var indexSource: String?
    private var channelEntry: OEMLayerChannelEntry?
    private var record = OEMLayerRecord()
    private var recordLoaded = false
    /// Raised by `close`: loads started before land nowhere.
    private var generation = 0
    /// Raised by `close` only: the transport refuses fetches of earlier ones.
    private var sessionGeneration = 0
    private var waiting: [Request] = []
    private var running: Request?
    private var readyAt = Date.distantPast
    private var pumpScheduled = false
    private var pausedUntil: Date?
    private var failuresInARow = 0
    private var rediscovered = false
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
        let url: URL, kind: OEMTransport.Kind, cap: Int, validators: OEMTransport.Validators?
        /// The load it is for (nil: discovery and the index, which every load shares).
        let meter: Meter?
        let completion: (Result<OEMTransport.Response, OEMLoadError>) -> Void
        var ticket: OEMTransport.Ticket?
        init(url: URL, kind: OEMTransport.Kind, cap: Int, validators: OEMTransport.Validators?, meter: Meter?,
             completion: @escaping (Result<OEMTransport.Response, OEMLoadError>) -> Void) {
            self.url = url; self.kind = kind; self.cap = cap; self.validators = validators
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

    /// Where the files are read from now.
    var source: OEMLayerSource {
        channelEntry.map { .channel($0) } ?? .temporaryPath(folder: record.folder ?? OEMRules.Layer.knownFolder)
    }

    /// A region offers the 3D Map when the index lists one of its areas;
    /// before the index is known, it is assumed to.
    func offers3D(_ region: OEMRegion) -> Bool { index?.covers(region) ?? true }

    // MARK: The data channel's entry

    /// HOOK, called each time the 2D loader reads `stable.json` and its
    /// manifest (`OEMLayerChannelEntry.find`; any thread). An entry switches
    /// to the channel at once: discovery stops and its stored state is
    /// dropped. With none, the temporary path stays.
    func observeChannel(_ entry: OEMLayerChannelEntry?) {
        HUDMainRunLoop.perform { [self] in
            guard entry != channelEntry else { return }
            channelEntry = entry
            index = nil; indexSource = nil
            guard entry != nil else { return }
            record = OEMLayerRecord(); recordLoaded = true
            io.async { [disk] in disk.storeLayerRecord(nil) }
        }
    }

    // MARK: Index

    /// The index of the current source: kept, else downloaded when allowed
    /// (after discovery when it is due); else why none can be had (the page's line).
    func loadIndex(completion: @escaping (Result<OEMLayerIndex, OEMLayerFailure>) -> Void) {
        precondition(Thread.isMainThread)
        let generation = self.generation
        prepare(generation) { [self] result in
            guard generation == self.generation else { return }
            switch result {
            case .success: completion(index.map { .success($0) } ?? .failure(.unavailable))
            case .failure(let failure): completion(.failure(failure))
            }
        }
    }

    /// Whether `place` opens with no download (its JSON and meshes are kept).
    func isKept(_ place: OEMLayerPlace, landmarks: Bool, completion: @escaping (Bool) -> Void) {
        precondition(Thread.isMainThread)
        io.async { [disk] in
            var kept = false
            if let json = disk.layerJSON(place.level),
               let object = (try? JSONSerialization.jsonObject(with: json.body)) as? [String: Any], let floors = object["binary"] as? String {
                let landmark = (object["landmark"] as? [String: Any])?["binary"] as? String
                kept = disk.hasLayerBinary(floors) && (!landmarks || landmark.map(disk.hasLayerBinary) ?? true)
            }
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
        guard OEMLayerJSON.matches(place.level, OEMRules.Layer.levelPattern), OEMLayerJSON.matches(place.area, OEMRules.Layer.subregionPattern) else {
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
        prepare(generation) { [self] prepared in
            guard isLive(generation, meter) else { return }
            guard case .success(let source) = prepared else {
                if case .failure(let failure) = prepared { finish(.failure(failure)) }
                return
            }
            guard index?.level(of: place.area) != nil else { finish(.failure(.notInIndex)); return }
            levelJSON(place, region: region, source: source, meter: meter, generation: generation) { [self] result in
                guard case .success(let level) = result else {
                    if case .failure(let failure) = result { finish(.failure(failure)) }
                    return
                }
                meter.expect(level.floorBytes + (landmarks ? level.landmarkBytes ?? 0 : 0))
                mesh(level.binary, parts: level.floorParts, floors: true, source: source, meter: meter, generation: generation) { [self] floors in
                    guard case .success(let floors) = floors else {
                        if case .failure(let failure) = floors { finish(.failure(failure)) }
                        return
                    }
                    guard landmarks, let landmark = level.landmark else {
                        finish(.success(OEMLayerArea(place: place, level: level, floors: floors, landmarks: nil)))
                        return
                    }
                    mesh(landmark.binary, parts: landmark.parts, floors: false, source: source, meter: meter, generation: generation) { models in
                        finish(models.map { OEMLayerArea(place: place, level: level, floors: floors, landmarks: $0) })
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
        func unavailable(_ error: OEMLoadError?) -> OEMLayerFailure {
            error == .offline || (error == nil && !environment.allowsNetwork) ? .offline : .unavailable
        }
        io.async { [self] in
            let kept = disk.layerJSON(key).flatMap { $0.source == OEMOverviewSource.key ? $0 : nil }
            let parsed = kept.flatMap { try? OEMOverviewFile.decode($0.body, region: region) }
            HUDMainRunLoop.perform { [self] in
                guard isLive(generation, meter) else { return }
                if let parsed { overviewFiles(parsed, key: key, meter: meter, generation: generation, finish: finish); return }
                guard canRequest else { finish(.failure(unavailable(nil))); return }
                request(url, kind: .json, cap: OEMRules.Layer.jsonMaximumBytes, validators: nil, meter: meter) { [self] result in
                    guard case .success(let response) = result else {
                        if case .failure(let error) = result { finish(.failure(unavailable(error))) }
                        return
                    }
                    io.async { [self] in
                        let file = try? OEMOverviewFile.decode(response.data, region: region)
                        if let file {
                            let names = [OEMOverviewSource.diskName(region: region, pack: file.binary)]
                                + file.drawnTextures.values.map { OEMOverviewSource.diskName(region: region, texture: $0.file) }
                            disk.storeLayerJSON(OEMDiskCache.LayerJSON(source: OEMOverviewSource.key, validators: response.validators, checked: clock.now(),
                                                                       body: response.data), name: key, meshes: names)
                        }
                        HUDMainRunLoop.perform { [self] in
                            guard isLive(generation, meter) else { return }
                            guard let file else { failed(); finish(.failure(.unavailable)); return }
                            overviewFiles(file, key: key, meter: meter, generation: generation, finish: finish)
                        }
                    }
                }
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
                  meter: meter, generation: generation, check: { OEMDiskCache.sha256($0) == hash }) { result in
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
                  check: { $0.count == packBytes && OEMDiskCache.sha256($0).hasPrefix(prefix) }) { result in
                switch result {
                case .success(let data): finish(.success(OEMOverviewDownload(file: file, pack: data, textures: loaded)))
                case .failure(let failure): finish(.failure(failure))
                }
            }
        }
        next(0)
    }

    /// One Overview file: kept and passing `check`, else downloaded, checked
    /// and kept under `stored`. A `counted` file's bytes are in the meter's
    /// total already (kept, they leave it).
    private func fetch(_ stored: String, url: URL?, kind: OEMTransport.Kind, cap: Int, counted: Bool, meter: Meter, generation: Int,
                       check: @escaping (Data) -> Bool, completion: @escaping (Result<Data, OEMLayerFailure>) -> Void) {
        io.async { [self] in
            let kept = disk.layerBinary(stored).flatMap { check($0) ? $0 : nil }
            HUDMainRunLoop.perform { [self] in
                guard isLive(generation, meter) else { return }
                if let kept {
                    if counted { meter.skip(kept.count) }
                    completion(.success(kept)); return
                }
                guard canRequest, let url else { completion(.failure(environment.allowsNetwork ? .unavailable : .offline)); return }
                request(url, kind: kind, cap: cap, validators: nil, meter: meter) { [self] result in
                    switch result {
                    case .failure(let error): completion(.failure(error == .offline ? .offline : .unavailable))
                    case .success(let response):
                        io.async { [self] in
                            let good = check(response.data)
                            if good { disk.storeLayerBinary(response.data, name: stored) }
                            HUDMainRunLoop.perform { [self] in
                                guard isLive(generation, meter) else { return }
                                guard good else { failed(); completion(.failure(.unavailable)); return }
                                completion(.success(response.data))
                            }
                        }
                    }
                }
            }
        }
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

    /// The record, discovery when due, then the source's index.
    private func prepare(_ generation: Int, completion: @escaping (Result<OEMLayerSource, OEMLayerFailure>) -> Void) {
        loadRecord { [self] in
            discover(force: false) { [self] in
                guard generation == self.generation else { return }
                loadSourceIndex(generation, completion: completion)
            }
        }
    }

    private func loadRecord(_ then: @escaping () -> Void) {
        guard !recordLoaded else { then(); return }
        io.async { [self] in
            let kept = disk.layerRecord()
            HUDMainRunLoop.perform { [self] in
                if !recordLoaded, channelEntry == nil { record = kept ?? OEMLayerRecord() }
                recordLoaded = true
                then()
            }
        }
    }

    private var canRequest: Bool { environment.allowsNetwork && !isStopped && !isPaused }

    /// A 429 or 503's pause still runs.
    private var isPaused: Bool { pausedUntil.map { clock.now() < $0 } ?? false }

    /// Reads OEM's home page, and its main script only for a new build id,
    /// when discovery is due (or `force`d once per launch); keeps the last
    /// folder unless the script names exactly one. The page's validators are
    /// kept only once its build needs no script read, or the script named
    /// the build's folder: after a script read that failed, the next
    /// discovery reads the page whole and the script again. The HUD closing
    /// stops it between steps.
    private func discover(force: Bool, then: @escaping () -> Void) {
        let now = clock.now()
        let due = record.checked.map { now.timeIntervalSince($0) >= OEMRules.Layer.discoveryInterval || $0 > now } ?? true
        guard channelEntry == nil, canRequest, force || due else { then(); return }
        let generation = self.generation
        func save() {
            let kept = record
            io.async { [disk] in disk.storeLayerRecord(kept) }
            then()
        }
        request(OEMRules.Layer.siteURL, kind: .page, cap: OEMRules.Layer.siteMaximumBytes, validators: record.page) { [self] result in
            guard generation == self.generation else { return }
            switch result {
            case .failure(.offline), .failure(.transport), .failure(.cancelled): then(); return
            case .failure: record.checked = now; save(); return
            case .success(let response):
                record.checked = now
                guard !response.notModified else { save(); return }
                io.async { [self] in
                    let entry = OEMLayerDiscovery.entry(inPage: response.data)
                    HUDMainRunLoop.perform { [self] in
                        guard generation == self.generation else { return }
                        guard let entry, entry.build != record.build else { record.page = response.validators; save(); return }
                        let validators = record.scriptBuild == entry.build ? record.script : nil
                        request(entry.url, kind: .script, cap: OEMRules.Layer.bundleMaximumBytes, validators: validators) { [self] result in
                            guard generation == self.generation else { return }
                            guard case .success(let script) = result, !script.notModified else { save(); return }
                            record.script = script.validators; record.scriptBuild = entry.build
                            io.async { [self] in
                                let folder = OEMLayerDiscovery.folder(inScript: script.data)
                                HUDMainRunLoop.perform { [self] in
                                    guard generation == self.generation else { return }
                                    if let folder { record.folder = folder; record.build = entry.build; record.page = response.validators }
                                    save()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// The index of `source`: in memory, else kept for that source, else
    /// downloaded (conditional on any kept index). A 404 runs discovery once
    /// per launch; any other failure keeps a kept index of an earlier source.
    private func loadSourceIndex(_ generation: Int, completion: @escaping (Result<OEMLayerSource, OEMLayerFailure>) -> Void) {
        let source = self.source
        guard indexSource != source.key || index == nil else { completion(.success(source)); return }
        io.async { [self] in
            let kept = disk.layerJSON(OEMDiskCache.layerIndexName)
            let parsed = kept.flatMap { try? OEMLayerIndex.decode($0.body) }
            HUDMainRunLoop.perform { [self] in
                guard generation == self.generation else { return }
                if let kept, let parsed, kept.source == source.key {
                    index = parsed; indexSource = source.key
                    completion(.success(source)); return
                }
                func keep(_ failure: OEMLayerFailure) {
                    guard let parsed else { completion(.failure(failure)); return }
                    index = parsed; indexSource = kept?.source
                    completion(.success(source))
                }
                guard canRequest, let url = source.json(OEMRules.Layer.indexFile) else {
                    keep(environment.allowsNetwork ? .unavailable : .offline); return
                }
                request(url, kind: .json, cap: OEMRules.Layer.jsonMaximumBytes, validators: parsed == nil ? nil : kept?.validators) { [self] result in
                    switch result {
                    case .failure(.http(404)) where !rediscovered && channelEntry == nil:
                        rediscovered = true
                        discover(force: true) { [self] in loadSourceIndex(generation, completion: completion) }
                    case .failure(let error): keep(error == .offline ? .offline : .unavailable)
                    case .success(let response):
                        let body = response.notModified ? kept?.body : response.data
                        io.async { [self] in
                            let fresh = body.flatMap { source.vouches(forIndex: $0) ? try? OEMLayerIndex.decode($0) : nil }
                            if let body, fresh != nil {
                                disk.storeLayerJSON(OEMDiskCache.LayerJSON(source: source.key, validators: Self.validators(response, kept: kept),
                                                                           checked: clock.now(), body: body), name: OEMDiskCache.layerIndexName)
                            }
                            HUDMainRunLoop.perform { [self] in
                                guard generation == self.generation else { return }
                                guard let fresh else { failed(); keep(.unavailable); return }
                                index = fresh; indexSource = source.key
                                completion(.success(source))
                            }
                        }
                    }
                }
            }
        }
    }

    /// The level's JSON: kept and checked within `discoveryInterval` for this
    /// source, else re-checked with its ETag (a 304 keeps it), else
    /// downloaded; kept files serve when the network fails.
    private func levelJSON(_ place: OEMLayerPlace, region: String, source: OEMLayerSource, meter: Meter, generation: Int,
                           completion: @escaping (Result<OEMLayerLevel, OEMLayerFailure>) -> Void) {
        func decode(_ body: Data) throws -> OEMLayerLevel { try OEMLayerLevel.decode(body, level: place.level, subregion: place.area, region: region) }
        io.async { [self] in
            let kept = disk.layerJSON(place.level)
            let parsed = kept.flatMap { try? decode($0.body) }
            HUDMainRunLoop.perform { [self] in
                guard isLive(generation, meter) else { return }
                let now = clock.now()
                if let kept, let parsed, kept.source == source.key, kept.checked <= now,
                   now.timeIntervalSince(kept.checked) < OEMRules.Layer.discoveryInterval {
                    completion(.success(parsed)); return
                }
                func keep(_ failure: OEMLayerFailure) { completion(parsed.map { .success($0) } ?? .failure(failure)) }
                guard canRequest, let url = source.json(place.level + ".json") else {
                    keep(environment.allowsNetwork ? .unavailable : .offline); return
                }
                request(url, kind: .json, cap: OEMRules.Layer.jsonMaximumBytes, validators: parsed == nil ? nil : kept?.validators,
                        meter: meter) { [self] result in
                    switch result {
                    case .failure(let error): keep(error == .offline ? .offline : .unavailable)
                    case .success(let response):
                        let body = response.notModified ? kept?.body : response.data
                        io.async { [self] in
                            let fresh = body.flatMap { try? decode($0) }
                            if let body, let fresh {
                                disk.storeLayerJSON(OEMDiskCache.LayerJSON(source: source.key, validators: Self.validators(response, kept: kept),
                                                                           checked: now, body: body),
                                                    name: place.level, meshes: [fresh.binary] + (fresh.landmark.map { [$0.binary] } ?? []))
                            }
                            HUDMainRunLoop.perform { [self] in
                                guard isLive(generation, meter) else { return }
                                guard let fresh else { failed(); keep(.unavailable); return }
                                completion(.success(fresh))
                            }
                        }
                    }
                }
            }
        }
    }

    /// A mesh: kept, else downloaded once by its name; checked either way.
    private func mesh(_ name: String, parts: [OEMLayerLevel.Part], floors: Bool, source: OEMLayerSource, meter: Meter, generation: Int,
                      completion: @escaping (Result<OEMLayerMesh, OEMLayerFailure>) -> Void) {
        let bytes = parts.reduce(0) { $0 + $1.bytes }
        io.async { [self] in
            let kept = disk.layerBinary(name).flatMap { try? OEMLayerMesh.decode($0, name: name, parts: parts, floors: floors) }
            HUDMainRunLoop.perform { [self] in
                guard isLive(generation, meter) else { return }
                if let kept { meter.skip(bytes); completion(.success(kept)); return }
                guard canRequest, let url = source.binary(name) else {
                    completion(.failure(environment.allowsNetwork ? .unavailable : .offline)); return
                }
                request(url, kind: .binary, cap: bytes, validators: nil, meter: meter) { [self] result in
                    switch result {
                    case .failure(let error): completion(.failure(error == .offline ? .offline : .unavailable))
                    case .success(let response):
                        io.async { [self] in
                            let mesh = try? OEMLayerMesh.decode(response.data, name: name, parts: parts, floors: floors)
                            if mesh != nil { disk.storeLayerBinary(response.data, name: name) }
                            HUDMainRunLoop.perform { [self] in
                                guard isLive(generation, meter) else { return }
                                guard let mesh else { failed(); completion(.failure(.unavailable)); return }
                                completion(.success(mesh))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Requests

    /// Queues one GET; it starts when the one before has finished and the gap
    /// has passed. The completion runs on main for this session only.
    private func request(_ url: URL, kind: OEMTransport.Kind, cap: Int, validators: OEMTransport.Validators?, meter: Meter? = nil,
                         completion: @escaping (Result<OEMTransport.Response, OEMLoadError>) -> Void) {
        waiting.append(Request(url: url, kind: kind, cap: cap, validators: validators, meter: meter, completion: completion))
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
            meter?.answer(response)
        }, received: meter.map { meter in { meter.receive($0) } })
        job.ticket = transport.fetch(job.url, cap: job.cap, kind: job.kind, etag: job.validators?.etag, lastModified: job.validators?.lastModified,
                                     generation: sessionGeneration, observer: observer) { [self] result in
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

    /// A 304 may leave out what did not change; it keeps the kept file's validators.
    private static func validators(_ response: OEMTransport.Response, kept: OEMDiskCache.LayerJSON?) -> OEMTransport.Validators {
        guard response.notModified, let kept else { return response.validators }
        return OEMTransport.Validators(etag: response.etag ?? kept.validators.etag, lastModified: response.lastModified ?? kept.validators.lastModified)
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
