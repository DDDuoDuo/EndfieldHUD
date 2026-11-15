import Foundation

/// `WorldMap/operations.json`: Map & Operation's progress and assignments, beside
/// `map.json` and through `WorldMapStore`'s shared steps (open, version check,
/// changed-on-disk refusal, atomic writes, a size cap). Synchronous: create and
/// use it on one serial queue only (`MapOperationController`'s worker).
final class MapOperationStore {
    static let fileName = "operations.json"
    private(set) var state = MapOperationState()
    private let fileURL: URL
    private var persistedData: Data?

    /// A newer or unreadable file throws, so no store exists to write over it.
    init(directory: URL) throws {
        fileURL = directory.appendingPathComponent(Self.fileName)
        guard let data = try WorldMapStore.openArchive(at: fileURL, maximumBytes: MapOperationRules.maximumFileBytes) else { return }
        state = try Self.decode(data)
        persistedData = data
    }

    /// Encodes and atomically replaces the file. Identical bytes are not
    /// written; a file changed by anyone else since the last write is refused.
    /// Returns whether the file was written.
    @discardableResult
    func write(_ next: MapOperationState) throws -> Bool {
        guard next.isValid else { throw WorldMapStoreError.invalidRecord }
        let data = try Self.encode(next)
        guard data != persistedData else { state = next; return false }
        try WorldMapStore.commitArchive(data, to: fileURL, persisted: persistedData, maximumBytes: MapOperationRules.maximumFileBytes)
        // Memory follows only after the atomic replacement succeeds.
        state = next
        persistedData = data
        return true
    }

    static func encode(_ state: MapOperationState) throws -> Data {
        try WorldMapStore.encodeArchive(state)
    }

    static func decode(_ data: Data) throws -> MapOperationState {
        try WorldMapStore.decodeArchive(data, currentVersion: MapOperationRules.fileVersion) { (state: MapOperationState, _) in state.isValid }
    }
}

/// Owns the module's state on the main thread and saves it off it, in the
/// manner of `HUDCalendarController` and `ArchiveController`: one serial
/// utility queue creates and uses the store; results return through
/// `HUDMainRunLoop`. Edits change memory at once; saves within
/// `MapOperationRules.saveMergeWindow` merge into one, at most one write runs
/// and one waits (a newer edit replaces the waiting one). A
/// failed write leaves the module read-only with its memory kept. Nothing runs while idle.
final class MapOperationController {
    typealias Executor = (@escaping () -> Void) -> Void
    typealias Scheduler = (TimeInterval, DispatchWorkItem) -> Void

    private let loadStore: () throws -> MapOperationStore
    private let work: Executor, deliver: Executor, schedule: Scheduler
    // Accessed only by work submitted to `work`.
    private var store: MapOperationStore?
    /// The loaded state until the map attaches; from then on `progress` holds it.
    private var baseState = MapOperationState()
    private var map: TerraMap?
    private(set) var progress: MapOperationProgress?
    private(set) var isLoaded = false, isLoading = false, isReadOnly = false
    /// Why the module turned read-only.
    private(set) var failure: Error?
    var error: String? { failure?.localizedDescription }
    private var revision: UInt64 = 0, savedRevision: UInt64 = 0
    private var placing = false
    /// TERRA / EARTH chosen while the file was still being read.
    private var pendingMode: MapOperationMode?
    /// The revision the write in flight saves; nil while nothing is written.
    private var writingRevision: UInt64?
    private var writing: Bool { writingRevision != nil }
    /// True while Archive saves a cycle: edits wait, so nothing archived changes meanwhile.
    private(set) var isArchiving = false
    /// NEW CYCLE's call to Archive, waiting for the write in flight.
    private var afterWrites: (() -> Void)?
    private var waiting: (state: MapOperationState, revision: UInt64)?
    private var saveWork: DispatchWorkItem?
    private let drains = HUDDrainBarrier()
    var onChange: (() -> Void)?
    /// Called once when the module turns read-only; the listener shows the
    /// notice it takes with `takeNotice` (one toast).
    var onError: (() -> Void)?
    /// Why the module turned read-only, until a canvas has shown it: the
    /// controller outlives each HUD, so a failure at launch, or one landing
    /// after its HUD closed, waits for the next Map canvas.
    private var notice: String?

    var state: MapOperationState { progress?.state ?? baseState }
    var hasUnsavedChanges: Bool { revision != savedRevision }
    /// The folder the store's file lives in, where the Terra map keeps its
    /// built clouds too (`TerraFogCache`); nil keeps nothing beside it.
    let directory: URL?

    convenience init() {
        let directory = WorldMapStore.applicationDirectory()
        self.init(loadStore: { try MapOperationStore(directory: directory) }, directory: directory)
    }

    /// A controller over an empty temporary folder, for hosts built without
    /// the app's own (the HUD's tests and previews), as `HUDCalendarController.fixture`.
    /// The store creates the folder when it opens; it is removed once the controller is released.
    static func fixture() -> MapOperationController {
        let folder = FixtureFolder()
        return MapOperationController(loadStore: { try MapOperationStore(directory: folder.url) }, directory: folder.url)
    }

    /// The fixture's folder, held by its `loadStore`, so it lives as long as the controller.
    private final class FixtureFolder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("EndfieldHUD-MapOperation-Fixture-" + UUID().uuidString)
        deinit { try? FileManager.default.removeItem(at: url) }
    }

    /// Injected executors keep tests deterministic; a supplied worker must keep FIFO order.
    init(loadStore: @escaping () throws -> MapOperationStore, directory: URL? = nil, work: Executor? = nil, deliver: Executor? = nil,
         schedule: Scheduler? = nil) {
        self.loadStore = loadStore
        self.directory = directory
        let queue = DispatchQueue(label: "EndfieldHUD.MapOperation", qos: .utility)
        self.work = work ?? { queue.async(execute: $0) }
        self.deliver = deliver ?? HUDMainRunLoop.perform
        self.schedule = schedule ?? { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
    }

    /// Reads the file on the worker once.
    func load() {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        work { [self] in
            let result = Result { () throws -> MapOperationState in
                let opened = try loadStore()
                store = opened
                return opened.state
            }
            deliver { [self] in
                isLoading = false
                isLoaded = true
                switch result {
                case .success(let loaded):
                    if let map { progress = MapOperationProgress(map: map, state: loaded) } else { baseState = loaded }
                    // The user's choice wins over the file's, and is saved.
                    if let mode = pendingMode, mode != loaded.mode { applyMode(mode); scheduleSave() }
                case .failure(let failure):
                    enterReadOnly(failure)
                }
                pendingMode = nil
                onChange?()
                placeIfNeeded()
                finishDrainsIfIdle()
            }
        }
    }

    /// The prepared Terra map, loaded elsewhere off the main thread.
    func attach(map: TerraMap) {
        self.map = map
        if isLoaded {
            progress = MapOperationProgress(map: map, state: state)
            baseState = MapOperationState()
        }
        placeIfNeeded()
    }

    /// The HUD closed and released the Terra data: the controller lets go of
    /// its map too, keeping the state for the next HUD's `attach`. A cycle
    /// Archive is saving keeps the map until it lands.
    func detachMap() {
        guard map != nil, !isArchiving else { return }
        if let progress { baseState = progress.state }
        progress = nil; map = nil
    }

    /// One edit of the in-memory state, saved after the merge window. Nil while
    /// unloaded, without a map, read-only or archiving.
    @discardableResult
    func edit<T>(_ body: (inout MapOperationProgress) -> T) -> T? {
        guard isLoaded, !isReadOnly, !isArchiving, progress != nil else { return nil }
        let before = progress!.state
        let result = body(&progress!)
        if progress!.state != before { changed() }
        return result
    }

    /// TERRA / EARTH; Earth mode never loads the Terra map. Like every edit, it
    /// waits while Archive saves a cycle. A choice made before the file is
    /// read is kept and applied once it is.
    func setMode(_ mode: MapOperationMode) {
        guard isLoaded else { pendingMode = mode; return }
        guard !isReadOnly, !isArchiving, state.mode != mode else { return }
        applyMode(mode)
        changed()
    }

    private func applyMode(_ mode: MapOperationMode) {
        if progress != nil { progress!.setMode(mode) } else { baseState.mode = mode }
    }

    private func changed() {
        scheduleSave()
        onChange?()
        placeIfNeeded()
    }

    /// A new revision, written after the merge window.
    private func scheduleSave() {
        revision &+= 1
        saveWork?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.flush() }
        saveWork = item
        schedule(MapOperationRules.saveMergeWindow, item)
    }

    /// Saves now (module deactivation, drain).
    func flush() {
        saveWork?.cancel()
        saveWork = nil
        // A revision already saved or being written needs no second write.
        guard isLoaded, !isReadOnly, revision != savedRevision, revision != writingRevision else { return }
        let snapshot = (state: state, revision: revision)
        if writing { waiting = snapshot } else { write(snapshot) }
    }

    private func write(_ snapshot: (state: MapOperationState, revision: UInt64)) {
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
                case .failure(let failure): enterReadOnly(failure)
                }
                if let next = waiting {
                    waiting = nil
                    if !isReadOnly { write(next); return }
                }
                if let start = afterWrites { afterWrites = nil; start() }
                finishDrainsIfIdle()
            }
        }
    }

    private func enterReadOnly(_ failure: Error) {
        let first = !isReadOnly
        isReadOnly = true
        self.failure = failure
        guard first else { return }
        notice = failure.localizedDescription
        onError?()
    }

    /// The read-only notice not shown yet, once.
    func takeNotice() -> String? {
        defer { notice = nil }
        return notice
    }

    /// Places operations that have no position on the worker (a start pick
    /// moves every assignment) and applies the result only if nothing changed meanwhile.
    private func placeIfNeeded() {
        guard !placing, !isReadOnly, !isArchiving, let progress, progress.needsPlacement else { return }
        placing = true
        let basis = progress.state.assignments, map = progress.map, held = Set(progress.state.progress.unlocked)
        work { [self] in
            let placed = MapOperationProgress.placed(basis, on: map, held: held)
            deliver { [self] in
                placing = false
                if edit({ $0.applyPlacement(placed, basis: basis) }) != true { placeIfNeeded() }
            }
        }
    }

    /// NEW CYCLE: pending saves land first, together with the cycle's Archive
    /// document ID, then Archive saves the cleared assignments under that ID,
    /// and the cycle resets only after both succeed, so a failed save stops the
    /// cycle before Archive holds it. The reset is written at once. Should it
    /// never reach the disk, the file still offers this cycle's NEW CYCLE with
    /// the same ID, so Archive replaces its document instead of adding a second.
    /// Nothing is written while Archive saves (edits wait). A cycle without
    /// cleared assignments resets at once, with nothing for Archive. Returns
    /// false when no new cycle can start now.
    @discardableResult
    func startNewCycle(using archiver: MapOperationArchiving, completion: @escaping (Result<Void, Error>) -> Void) -> Bool {
        guard !isArchiving, isLoaded, !isReadOnly, let prepared = edit({ $0.prepareNewCycle() }), let snapshot = prepared else {
            return false
        }
        guard !snapshot.assignments.isEmpty else {
            completion(commitNewCycle(snapshot, categoryID: nil))
            return true
        }
        isArchiving = true
        let category = state.progress.archiveCategoryID
        let archive = { [self] in
            if let failure {
                isArchiving = false
                completion(.failure(failure))
                finishDrainsIfIdle()
                return
            }
            archiver.archive(snapshot, categoryID: category) { [self] result in
                deliver { [self] in
                    isArchiving = false
                    switch result {
                    case .failure(let failure):
                        completion(.failure(failure))
                        placeIfNeeded()
                    case .success(let category):
                        completion(commitNewCycle(snapshot, categoryID: category))
                    }
                    finishDrainsIfIdle()
                }
            }
        }
        flush()
        if writing { afterWrites = archive } else { archive() }
        return true
    }

    /// The reset after Archive, saved at once without the merge window, or why it could not be made.
    private func commitNewCycle(_ snapshot: MapOperationCycleSnapshot, categoryID: UUID?) -> Result<Void, Error> {
        if let failure { return .failure(failure) }
        guard edit({ $0.commitNewCycle(snapshot, categoryID: categoryID) }) == true else { return .failure(WorldMapStoreError.changedOnDisk) }
        flush()
        return .success(())
    }

    /// The finite shutdown barrier: flushes, then reports whether every edit
    /// reached the disk within `timeout`. A cycle Archive is saving belongs to
    /// the drain too, so its reset is written before the app quits. It joins
    /// `OverlayController.drainDocumentWrites` beside the Archive, Reader and
    /// Calendar controllers. A module made read-only by a failed write answers
    /// false here for the rest of the session; until MAC-PLAN decision D12
    /// gives it a retry, the quit sequence does not let that cancel the quit.
    func drainPendingWrites(timeout: TimeInterval = HUDDrainBarrier.defaultSeconds, completion: @escaping (Bool) -> Void) {
        flush()
        guard writing || isLoading || isArchiving else { completion(!hasUnsavedChanges); return }
        drains.wait(seconds: timeout, completion: completion)
    }

    private func finishDrainsIfIdle() {
        guard !writing, !isLoading, !isArchiving, waiting == nil, !drains.isEmpty else { return }
        // A save that is still merging belongs to the drain too.
        if hasUnsavedChanges, !isReadOnly { flush(); if writing { return } }
        drains.finish(!hasUnsavedChanges)
    }
}
