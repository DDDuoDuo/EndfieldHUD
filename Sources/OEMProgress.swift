import Foundation

/// A game role whose live location the user agreed to share: SKPORT's map
/// location policy was accepted for it after the user's confirm.
struct OEMAgreedRole: Codable, Hashable {
    /// The account region (`HypergryphAccountRegion` raw value, "global" or
    /// "mainland"); kept as text so a newer build's region survives a save here.
    let region: String
    let roleID: String
    let serverID: String

    init(region: String, roleID: String, serverID: String) {
        self.region = region; self.roleID = roleID; self.serverID = serverID
    }

    init(region: HypergryphAccountRegion, roleID: String, serverID: String) {
        self.init(region: region.rawValue, roleID: roleID, serverID: serverID)
    }

    var isValid: Bool { [region, roleID, serverID].allSatisfy(OEMProgressState.isValidTag) }
}

/// A point's state, changed by a click on its map icon as on OEM's site:
/// not collected, then next goal, then collected, then not collected again.
enum OEMPointState: Equatable {
    case notCollected, goal, collected
}

enum OEMLighting: String, Codable, CaseIterable {
    case day, night, theme

    var title: String {
        switch self {
        case .day: return L10n.text("Day", "日景")
        case .night: return L10n.text("Night", "夜景")
        case .theme: return L10n.text("Follow Theme", "跟随主题")
        }
    }

    var usesNight: Bool { self == .night || (self == .theme && !HUDColor.isLight) }
}

/// Map display preferences, shared across regions.
struct OEMDisplay: Equatable {
    /// One marker per type per spot with a count; off, every point is drawn on its own.
    var stacks = OEMRules.Display.stacks
    /// Every area of the shown region outlined.
    var showsBorders = OEMRules.Display.showsBorders
    /// Area and place names on the map.
    var showsNames = OEMRules.Display.showsNames
    var lighting: OEMLighting = .theme
}

/// The header's map views (OEM's Layered preview, its map and its satellite
/// images), saved by their raw values.
enum OEMMapView: String, CaseIterable {
    case threeD = "3d", twoD = "2d", satellite
}

/// What OEM keeps between launches: the points' states, the filter panel,
/// the map switches, each region's map view, the 3D Map's links and
/// landmarks, and live-location consent. Position is never part of it.
struct OEMProgressState: Equatable, Codable {
    /// Collected point IDs.
    var collected: Set<String> = []
    /// Next goals (OEM's `selectedPoints`): never collected as well, and never
    /// counted as collected.
    var goals: Set<String> = []
    /// The map switches.
    var display = OEMDisplay()
    /// The hidden types' keys (D8): every other type shows, so a first open
    /// shows every type, and a type a later release adds shows until it is
    /// hidden. Keys the shown release does not know are kept (a type that
    /// leaves and comes back stays hidden) while they fit under the cap.
    var hiddenTypes: [String] = []
    /// The filter panel's open cards (sub-categories), remembered between launches (Q13).
    var openSections: [String]?
    var hidesCollected = false
    /// The filter panel's "Share live location" switch.
    var sharesLiveLocation = false
    var agreedRoles: [OEMAgreedRole] = []
    /// Each region's map view (OEM's way, owner decision 10); a region with
    /// none opens in `OEMRules.Scene.startView`.
    var mapViews: [String: OEMMapView] = [:]
    /// The 3D Map's link kinds left out (`OEMLayerLevel.LinkKind` raw values,
    /// `OEMRules.Scene.mechanismPathsKey` for the mechanisms' paths).
    var hiddenLinks: [String] = []
    /// The 3D Map's landmarks are hidden (they show by default).
    var hidesLandmarks = false
    /// The regions whose 3D Map shows its Overview (owner decision 1: off
    /// by default, kept per region), sorted.
    var overviews: [String] = []

    init() {}

    func showsOverview(in region: String) -> Bool { overviews.contains(region) }

    /// The Overview on or off for `region`; past `maximumMapViews` regions none is added.
    mutating func setOverview(_ on: Bool, in region: String) {
        guard Self.isValidTag(region), on != showsOverview(in: region), !on || overviews.count < OEMRules.Progress.maximumMapViews else { return }
        if on { overviews = (overviews + [region]).sorted() } else { overviews.removeAll { $0 == region } }
    }

    func mapView(in region: String) -> OEMMapView { mapViews[region] ?? OEMRules.Scene.startView }

    /// Saves `view` for `region`; a region past `maximumMapViews` others is not kept.
    mutating func setMapView(_ view: OEMMapView, in region: String) {
        guard Self.isValidTag(region), mapViews[region] != nil || mapViews.count < OEMRules.Progress.maximumMapViews else { return }
        mapViews[region] = view
    }

    /// The shown types among `types`: every one that is not hidden.
    func shown(in types: OEMTypes) -> Set<String> {
        Set(types.all.keys).subtracting(hiddenTypes)
    }

    /// Shows `shown` among `types` and hides the rest (sorted, so equal sets
    /// save equal files). Hidden keys `types` does not know are kept after
    /// them and dropped first, so the list never passes
    /// `OEMRules.Progress.maximumFilters` (which would make the whole file,
    /// Collected ticks included, read-only).
    mutating func setShown(_ shown: Set<String>, in types: OEMTypes) {
        let hidden = types.all.keys.filter { !shown.contains($0) && Self.isValidTag($0) }.sorted()
        let unknown = hiddenTypes.filter { types[$0] == nil }
        hiddenTypes = Array((hidden + unknown).prefix(OEMRules.Progress.maximumFilters))
    }

    func isOpen(_ section: String) -> Bool { openSections?.contains(section) ?? false }

    mutating func setOpen(_ section: String, _ open: Bool) {
        var sections = (openSections ?? []).filter { $0 != section }
        if open { sections.append(section) }
        openSections = sections
    }

    func state(of id: String) -> OEMPointState {
        collected.contains(id) ? .collected : goals.contains(id) ? .goal : .notCollected
    }

    /// The map icon's click (OEM's `TB`): not collected → next goal →
    /// collected → not collected.
    mutating func advance(_ id: String) {
        switch state(of: id) {
        case .notCollected: goals.insert(id)
        case .goal: goals.remove(id); collected.insert(id)
        case .collected: collected.remove(id)
        }
    }

    /// The card's tick: collected or not collected, from any state (a next
    /// goal stops being one). OEM's tick leaves a goal marked while it is
    /// collected; here collected wins, so a point has one state.
    mutating func setCollected(_ id: String, _ collected: Bool) {
        goals.remove(id)
        if collected { self.collected.insert(id) } else { self.collected.remove(id) }
    }

    func hasAgreed(_ role: OEMAgreedRole) -> Bool { agreedRoles.contains(role) }

    mutating func agree(_ role: OEMAgreedRole) {
        if !agreedRoles.contains(role) { agreedRoles.append(role) }
    }

    /// Within the file's limits: IDs and tags of 1 to 64 printable ASCII
    /// characters without spaces, bounded counts (collected points and goals
    /// share one cap), and no point both collected and a goal.
    var isValid: Bool {
        collected.count + goals.count <= OEMRules.Progress.maximumCollected && collected.allSatisfy(Self.isValidTag)
            && goals.allSatisfy(Self.isValidTag) && goals.isDisjoint(with: collected)
            && Self.isValidFilter(hiddenTypes)
            && (openSections?.count ?? 0) <= OEMRules.Progress.maximumOpenSections && (openSections ?? []).allSatisfy(Self.isValidTag)
            && agreedRoles.count <= OEMRules.Progress.maximumRoles && agreedRoles.allSatisfy(\.isValid)
            && Set(agreedRoles).count == agreedRoles.count
            && mapViews.count <= OEMRules.Progress.maximumMapViews && mapViews.keys.allSatisfy(Self.isValidTag)
            && Self.isValidFilter(hiddenLinks)
            && overviews.count <= OEMRules.Progress.maximumMapViews && overviews.allSatisfy(Self.isValidTag)
    }

    static func isValidTag(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    /// A hidden-types list within the file's limits.
    static func isValidFilter(_ keys: [String]) -> Bool {
        keys.count <= OEMRules.Progress.maximumFilters && keys.allSatisfy(isValidTag)
    }

    private enum CodingKeys: String, CodingKey {
        case version, collected, goals, stacks, showsBorders, showsNames, lighting, hiddenTypes, openSections, hidesCollected, sharesLiveLocation, agreedRoles
        case mapViews, hiddenLinks, hidesLandmarks, overviews
    }

    /// Fields a file lacks keep their defaults and unknown fields are ignored,
    /// so a later version-1 build can add optional fields. The shown-type
    /// list of earlier test builds (`shownTypes`) is one of them: such a file
    /// shows every type once. Goals and the map switches were added that way:
    /// a file without them has no goals and OEM's switch defaults. The map
    /// views, links, landmarks and Overviews came the same way.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        collected = Set(try container.decodeIfPresent([String].self, forKey: .collected) ?? [])
        // Goals and switches never make the file, and so its Collected ticks,
        // unreadable: a malformed list or switch keeps its default, a bad ID
        // is dropped, a collected point is no goal, and the goals keep only
        // the room the shared cap leaves.
        let room = max(0, OEMRules.Progress.maximumCollected - collected.count)
        var goals = Set<String>()
        for id in (try? container.decodeIfPresent([String].self, forKey: .goals)) ?? []
        where goals.count < room && Self.isValidTag(id) && !collected.contains(id) { goals.insert(id) }
        self.goals = goals
        display = OEMDisplay(stacks: (try? container.decodeIfPresent(Bool.self, forKey: .stacks)) ?? OEMRules.Display.stacks,
                             showsBorders: (try? container.decodeIfPresent(Bool.self, forKey: .showsBorders)) ?? OEMRules.Display.showsBorders,
                             showsNames: (try? container.decodeIfPresent(Bool.self, forKey: .showsNames)) ?? OEMRules.Display.showsNames,
                             lighting: (try? container.decode(OEMLighting.self, forKey: .lighting)) ?? .theme)
        // A malformed hidden list shows every type instead of making the
        // file, and so its Collected ticks, unreadable.
        let hidden = (try? container.decodeIfPresent([String].self, forKey: .hiddenTypes)) ?? []
        hiddenTypes = Self.isValidFilter(hidden) ? hidden : []
        openSections = try container.decodeIfPresent([String].self, forKey: .openSections)
        hidesCollected = try container.decodeIfPresent(Bool.self, forKey: .hidesCollected) ?? false
        sharesLiveLocation = try container.decodeIfPresent(Bool.self, forKey: .sharesLiveLocation) ?? false
        agreedRoles = try container.decodeIfPresent([OEMAgreedRole].self, forKey: .agreedRoles) ?? []
        // The 3D Map's choices never make the file unreadable either: an
        // unknown view or a bad region is dropped, a malformed list or switch
        // keeps its default, and each list keeps what fits under its cap.
        var views: [String: OEMMapView] = [:]
        let saved = (try? container.decodeIfPresent([String: String].self, forKey: .mapViews)) ?? [:]
        for (region, raw) in saved.sorted(by: { $0.key < $1.key })
        where views.count < OEMRules.Progress.maximumMapViews && Self.isValidTag(region) {
            if let view = OEMMapView(rawValue: raw) { views[region] = view }
        }
        mapViews = views
        let links = (try? container.decodeIfPresent([String].self, forKey: .hiddenLinks)) ?? []
        hiddenLinks = Array(links.filter(Self.isValidTag).prefix(OEMRules.Progress.maximumFilters))
        hidesLandmarks = (try? container.decodeIfPresent(Bool.self, forKey: .hidesLandmarks)) ?? false
        let shown = (try? container.decodeIfPresent([String].self, forKey: .overviews)) ?? []
        overviews = Array(Set(shown.filter(Self.isValidTag))).sorted().prefix(OEMRules.Progress.maximumMapViews).map { $0 }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(OEMRules.Progress.fileVersion, forKey: .version)
        try container.encode(collected.sorted(), forKey: .collected)
        try container.encode(goals.sorted(), forKey: .goals)
        try container.encode(display.stacks, forKey: .stacks)
        try container.encode(display.showsBorders, forKey: .showsBorders)
        try container.encode(display.showsNames, forKey: .showsNames)
        try container.encode(display.lighting, forKey: .lighting)
        try container.encode(hiddenTypes, forKey: .hiddenTypes)
        try container.encodeIfPresent(openSections, forKey: .openSections)
        try container.encode(hidesCollected, forKey: .hidesCollected)
        try container.encode(sharesLiveLocation, forKey: .sharesLiveLocation)
        try container.encode(agreedRoles, forKey: .agreedRoles)
        try container.encode(mapViews.mapValues(\.rawValue), forKey: .mapViews)
        try container.encode(hiddenLinks, forKey: .hiddenLinks)
        try container.encode(hidesLandmarks, forKey: .hidesLandmarks)
        try container.encode(overviews, forKey: .overviews)
    }
}

/// `Application Support/EndfieldCharge/OEM/progress.json`, through
/// `WorldMapStore`'s shared steps (open, version check, changed-on-disk
/// refusal, atomic writes, a size cap), as `MapOperationStore` uses them.
/// Synchronous: create and use it on one serial queue only (`OEMProgressController`'s).
final class OEMProgressStore {
    private(set) var state = OEMProgressState()
    private let fileURL: URL
    private var persistedData: Data?

    /// A newer or unreadable file throws, so no store exists to write over it.
    init(directory: URL) throws {
        fileURL = directory.appendingPathComponent(OEMRules.Progress.fileName)
        guard let data = try WorldMapStore.openArchive(at: fileURL, maximumBytes: OEMRules.Progress.maximumFileBytes) else { return }
        state = try Self.decode(data)
        persistedData = data
    }

    /// `EndfieldCharge/OEM` beside the app's other folders; a diagnostic run
    /// (UI test, smoke test, renders) uses a temporary folder of its own.
    static func applicationDirectory(arguments: [String] = CommandLine.arguments) -> URL {
        if ArchiveStore.isDiagnostic(arguments) { return diagnosticDirectory }
        return UserProfileStore.applicationDirectory().deletingLastPathComponent().appendingPathComponent("OEM", isDirectory: true)
    }

    private static let diagnosticDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("EndfieldHUD-OEMProgress-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)

    /// Encodes and atomically replaces the file. Identical bytes are not
    /// written; a file changed by anyone else since the last write is refused.
    /// Returns whether the file was written.
    @discardableResult
    func write(_ next: OEMProgressState) throws -> Bool {
        guard next.isValid else { throw WorldMapStoreError.invalidRecord }
        let data = try Self.encode(next)
        guard data != persistedData else { state = next; return false }
        try WorldMapStore.commitArchive(data, to: fileURL, persisted: persistedData, maximumBytes: OEMRules.Progress.maximumFileBytes)
        // Memory follows only after the atomic replacement succeeds.
        state = next
        persistedData = data
        return true
    }

    static func encode(_ state: OEMProgressState) throws -> Data {
        try WorldMapStore.encodeArchive(state)
    }

    static func decode(_ data: Data) throws -> OEMProgressState {
        try WorldMapStore.decodeArchive(data, currentVersion: OEMRules.Progress.fileVersion) { (state: OEMProgressState, _) in state.isValid }
    }
}

/// Owns OEM's progress on the main thread and saves it off it, as
/// `MapOperationController` does (a smaller version: no Archive cycle): one
/// serial utility queue opens and writes the store; results return through
/// `HUDMainRunLoop`. Edits change memory at once; edits within
/// `OEMRules.Progress.saveMergeWindow` merge into one write, at most one write
/// runs and one waits. A failed load or write turns the store read-only with
/// its memory kept; a write that may succeed later (a full disk, a
/// permission) is retried when OEM is shown again and before the app quits,
/// and the quit waits for it, as Map & Operation's (MAC-PLAN D12). Nothing
/// runs while idle.
final class OEMProgressController {
    typealias Executor = (@escaping () -> Void) -> Void
    typealias Scheduler = (TimeInterval, DispatchWorkItem) -> Void

    private let loadStore: () throws -> OEMProgressStore
    private let work: Executor, deliver: Executor, schedule: Scheduler
    // Accessed only by work submitted to `work`.
    private var store: OEMProgressStore?
    private(set) var state = OEMProgressState()
    private(set) var isLoaded = false, isLoading = false, isReadOnly = false
    private(set) var failure: Error?
    /// The failure was a write that may succeed later
    /// (`MapOperationController.isRetryable`); a load failure, a file changed
    /// on disk or an invalid record stays read-only for good.
    private(set) var isRetryable = false
    private var revision: UInt64 = 0, savedRevision: UInt64 = 0
    private var writingRevision: UInt64?
    private var waiting: (state: OEMProgressState, revision: UInt64)?
    private var saveWork: DispatchWorkItem?
    private let drains = HUDDrainBarrier()
    var onChange: (() -> Void)?
    /// The OEM page as it last left (`OEMPageMemory`): kept in memory only,
    /// never written. It outlives each HUD with the progress, so the next
    /// HUD's page opens as the last one was left; quitting the app drops it.
    var pageMemory: OEMPageMemory?

    var hasUnsavedChanges: Bool { revision != savedRevision }
    /// Edits a retryable failure kept from the disk: the quit waits for them.
    var blocksQuit: Bool { isReadOnly && isRetryable && hasUnsavedChanges }
    /// The quit's answer for a drain that answered `drained`: a progress
    /// read-only for good holds no edits it could write and never blocks the quit.
    func allowsQuit(drained: Bool) -> Bool { drained || (isReadOnly && !blocksQuit) }

    convenience init() {
        let directory = OEMProgressStore.applicationDirectory()
        self.init(loadStore: { try OEMProgressStore(directory: directory) })
    }

    /// Injected executors keep tests deterministic; a supplied worker must keep FIFO order.
    init(loadStore: @escaping () throws -> OEMProgressStore, work: Executor? = nil, deliver: Executor? = nil, schedule: Scheduler? = nil) {
        self.loadStore = loadStore
        let queue = DispatchQueue(label: "EndfieldHUD.OEMProgress", qos: .utility)
        self.work = work ?? { queue.async(execute: $0) }
        self.deliver = deliver ?? HUDMainRunLoop.perform
        self.schedule = schedule ?? { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
    }

    /// Reads the file on the worker once.
    func load() {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        work { [self] in
            let result = Result { () throws -> OEMProgressState in
                let opened = try loadStore()
                store = opened
                return opened.state
            }
            deliver { [self] in
                isLoading = false
                isLoaded = true
                switch result {
                case .success(let loaded): state = loaded
                case .failure(let error): isReadOnly = true; failure = error
                }
                onChange?()
                finishDrainsIfIdle()
            }
        }
    }

    /// One edit, saved after the merge window. False while unloaded or read-only.
    @discardableResult
    func edit(_ body: (inout OEMProgressState) -> Void) -> Bool {
        guard isLoaded, !isReadOnly else { return false }
        var next = state
        body(&next)
        guard next != state else { return true }
        guard next.isValid else { return false }
        state = next
        revision &+= 1
        saveWork?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        saveWork = item
        schedule(OEMRules.Progress.saveMergeWindow, item)
        onChange?()
        return true
    }

    /// Saves now (module deactivation, drain).
    func flush() {
        saveWork?.cancel()
        saveWork = nil
        guard isLoaded, !isReadOnly, revision != savedRevision, revision != writingRevision else { return }
        let snapshot = (state: state, revision: revision)
        if writingRevision != nil { waiting = snapshot } else { write(snapshot) }
    }

    private func write(_ snapshot: (state: OEMProgressState, revision: UInt64)) {
        writingRevision = snapshot.revision
        work { [self] in
            let result = Result { () throws -> Void in
                guard let store else { throw WorldMapStoreError.invalidRecord }
                try store.write(snapshot.state)
            }
            deliver { [self] in
                writingRevision = nil
                switch result {
                case .success: savedRevision = max(savedRevision, snapshot.revision)
                case .failure(let error):
                    let wasReadOnly = isReadOnly
                    isReadOnly = true; failure = error; waiting = nil
                    isRetryable = MapOperationController.isRetryable(error)
                    // The listener turns its switches off.
                    if !wasReadOnly { onChange?() }
                }
                if let next = waiting, !isReadOnly { waiting = nil; write(next); return }
                finishDrainsIfIdle()
            }
        }
    }

    /// D12: a retryable failure clears and the kept edits are written again
    /// (OEM shown again, and the drain before a quit); failing again turns
    /// the progress read-only again.
    func retryPendingSaves() {
        guard isReadOnly, isRetryable else { return }
        isReadOnly = false; failure = nil; isRetryable = false
        // The listener turns its switches on before the write, which may turn them off again.
        onChange?()
        flush()
    }

    /// Flushes, then reports whether every edit reached the disk within
    /// `timeout`; the quit asks `allowsQuit(drained:)`. Edits a retryable
    /// failure kept are retried once first; while they stay unsaved the
    /// answer is false and the quit is cancelled.
    func drainPendingWrites(timeout: TimeInterval = HUDDrainBarrier.defaultSeconds, completion: @escaping (Bool) -> Void) {
        if blocksQuit { retryPendingSaves() }
        flush()
        guard isLoading || writingRevision != nil else { completion(!hasUnsavedChanges); return }
        drains.wait(seconds: timeout, completion: completion)
    }

    private func finishDrainsIfIdle() {
        guard !isLoading, writingRevision == nil, !drains.isEmpty else { return }
        flush()
        if writingRevision == nil { drains.finish(!hasUnsavedChanges) }
    }
}
