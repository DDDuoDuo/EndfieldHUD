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

/// What OEM keeps between launches: the user's Collected ticks, the filter
/// panel, and live-location consent. Position is never part of it.
struct OEMProgressState: Equatable, Codable {
    /// Collected point IDs.
    var collected: Set<String> = []
    /// The shown filter groups' raw values, nil until the user first changes
    /// them (then `OEMFilterGroup.firstOpen` shows, D8). Values this build
    /// does not know are kept for the build that wrote them.
    var filters: [String]?
    /// The shown types' keys, nil until the user first changes them (then
    /// every type of `OEMRules.Panel.firstOpenSections` shows, D8). Keys the
    /// shown release does not know are kept: a later release may bring them back.
    var shownTypes: [String]?
    /// The filter panel's open cards (sub-categories), remembered between launches (Q13).
    var openSections: [String]?
    var hidesCollected = false
    /// The filter panel's "Share live location" switch.
    var sharesLiveLocation = false
    var agreedRoles: [OEMAgreedRole] = []

    init() {}

    var shownGroups: Set<OEMFilterGroup> {
        filters.map { Set($0.compactMap(OEMFilterGroup.init(rawValue:))) } ?? OEMFilterGroup.firstOpen
    }

    /// Shows `groups` (in panel order), keeping values this build does not know.
    mutating func show(_ groups: Set<OEMFilterGroup>) {
        let unknown = (filters ?? []).filter { OEMFilterGroup(rawValue: $0) == nil }
        filters = OEMFilterGroup.allCases.filter(groups.contains).map(\.rawValue) + unknown
    }

    /// The shown types among `types`.
    func shown(in types: OEMTypes) -> Set<String> {
        guard let shownTypes else {
            return Set(types.all.values.filter { OEMRules.Panel.firstOpenSections.contains($0.sub) }.map(\.key))
        }
        return Set(shownTypes.filter { types[$0] != nil })
    }

    /// Shows `shown` among `types` (sorted, so equal sets save equal files),
    /// keeping the keys `types` does not know.
    mutating func setShown(_ shown: Set<String>, in types: OEMTypes) {
        let unknown = (shownTypes ?? []).filter { types[$0] == nil }
        shownTypes = shown.filter { types[$0] != nil && Self.isValidTag($0) }.sorted() + unknown
    }

    func isOpen(_ section: String) -> Bool { openSections?.contains(section) ?? false }

    mutating func setOpen(_ section: String, _ open: Bool) {
        var sections = (openSections ?? []).filter { $0 != section }
        if open { sections.append(section) }
        openSections = sections
    }

    mutating func setCollected(_ id: String, _ collected: Bool) {
        if collected { self.collected.insert(id) } else { self.collected.remove(id) }
    }

    func hasAgreed(_ role: OEMAgreedRole) -> Bool { agreedRoles.contains(role) }

    mutating func agree(_ role: OEMAgreedRole) {
        if !agreedRoles.contains(role) { agreedRoles.append(role) }
    }

    /// Within the file's limits: IDs and tags of 1 to 64 printable ASCII
    /// characters without spaces, and bounded counts.
    var isValid: Bool {
        collected.count <= OEMRules.Progress.maximumCollected && collected.allSatisfy(Self.isValidTag)
            && (filters?.count ?? 0) <= OEMRules.Progress.maximumFilters && (filters ?? []).allSatisfy(Self.isValidTag)
            && (shownTypes?.count ?? 0) <= OEMRules.Progress.maximumFilters && (shownTypes ?? []).allSatisfy(Self.isValidTag)
            && (openSections?.count ?? 0) <= OEMRules.Progress.maximumOpenSections && (openSections ?? []).allSatisfy(Self.isValidTag)
            && agreedRoles.count <= OEMRules.Progress.maximumRoles && agreedRoles.allSatisfy(\.isValid)
            && Set(agreedRoles).count == agreedRoles.count
    }

    static func isValidTag(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    private enum CodingKeys: String, CodingKey {
        case version, collected, filters, shownTypes, openSections, hidesCollected, sharesLiveLocation, agreedRoles
    }

    /// Fields a file lacks keep their defaults and unknown fields are ignored,
    /// so a later version-1 build can add optional fields.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        collected = Set(try container.decodeIfPresent([String].self, forKey: .collected) ?? [])
        filters = try container.decodeIfPresent([String].self, forKey: .filters)
        shownTypes = try container.decodeIfPresent([String].self, forKey: .shownTypes)
        openSections = try container.decodeIfPresent([String].self, forKey: .openSections)
        hidesCollected = try container.decodeIfPresent(Bool.self, forKey: .hidesCollected) ?? false
        sharesLiveLocation = try container.decodeIfPresent(Bool.self, forKey: .sharesLiveLocation) ?? false
        agreedRoles = try container.decodeIfPresent([OEMAgreedRole].self, forKey: .agreedRoles) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(OEMRules.Progress.fileVersion, forKey: .version)
        try container.encode(collected.sorted(), forKey: .collected)
        try container.encodeIfPresent(filters, forKey: .filters)
        try container.encodeIfPresent(shownTypes, forKey: .shownTypes)
        try container.encodeIfPresent(openSections, forKey: .openSections)
        try container.encode(hidesCollected, forKey: .hidesCollected)
        try container.encode(sharesLiveLocation, forKey: .sharesLiveLocation)
        try container.encode(agreedRoles, forKey: .agreedRoles)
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
