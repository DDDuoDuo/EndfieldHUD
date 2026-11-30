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

/// A fixture controller's temporary folder ("EndfieldHUD-<name>-Fixture-<UUID>"),
/// held by the controller's `loadStore`, so it lives as long as the controller
/// and is removed with it (`MapOperationController.fixture`, `OEMProgressController.fixture`).
final class HUDFixtureFolder {
    let url: URL
    init(_ name: String) {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("EndfieldHUD-\(name)-Fixture-" + UUID().uuidString)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Owns the module's state on the main thread and saves it off it, in the
/// manner of `HUDCalendarController` and `ArchiveController`: one serial
/// utility queue creates and uses the store; results return through
/// `HUDMainRunLoop`. Edits change memory at once; saves within
/// `MapOperationRules.saveMergeWindow` merge into one, at most one write runs
/// and one waits (a newer edit replaces the waiting one). A
/// failed write leaves the module read-only with its memory kept; a write
/// that may succeed later (a full disk, a permission) is retried when the
/// module is shown again and before the app quits (MAC-PLAN D12, as
/// `ArchiveController.retryPendingSaves`). Nothing runs while idle.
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
    /// The failure was a write that may succeed later; a load failure, a file
    /// changed on disk or an invalid record stays read-only for good (D21).
    private(set) var isRetryable = false
    /// A failure's notice was shown: a retry that fails again for a
    /// retryable reason shows no second one until a write succeeds.
    private var noticeShown = false
    var error: String? { failure?.localizedDescription }
    private var revision: UInt64 = 0, savedRevision: UInt64 = 0
    private var placing = false
    /// TERRA / EARTH chosen while the file was still being read.
    private var pendingMode: MapOperationMode?
    /// The revision the write in flight saves; nil while nothing is written.
    private var writingRevision: UInt64?
    private var writing: Bool { writingRevision != nil }
    /// True while Archive saves a cycle: edits wait, so nothing archived
    /// changes meanwhile. The listener hears each change (it turns its edit
    /// controls off and back on), in the same call as the edit beside it
    /// (`notifying`); no save is scheduled for it.
    private(set) var isArchiving = false { didSet { if isArchiving != oldValue { notify() } } }
    /// Inside `notifying`: the changes are reported once, at its end.
    private var holdsNotice = false, heldNotice = false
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
    /// Edits a retryable failure kept from the disk: the quit waits for them
    /// (the drain retries once and answers false while they stay unsaved).
    var blocksQuit: Bool { isReadOnly && isRetryable && hasUnsavedChanges }
    /// The quit's answer for a drain that answered `drained`: a store that
    /// still takes edits waits for them (a write, a load or a cycle Archive
    /// is saving still running at the deadline cancels the quit, as Archive's
    /// and Calendar's do); a module read-only for good (a newer or unreadable
    /// file, a file changed on disk) holds no edits it could write and never
    /// blocks the quit (D12).
    func allowsQuit(drained: Bool) -> Bool { drained || (isReadOnly && !blocksQuit) }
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
        let folder = HUDFixtureFolder("MapOperation")
        return MapOperationController(loadStore: { try MapOperationStore(directory: folder.url) }, directory: folder.url)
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
                    enterReadOnly(failure, retryable: false)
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
        notify()
        placeIfNeeded()
    }

    /// The listener hears a change: at once, or at the end of `notifying`.
    private func notify() {
        if holdsNotice { heldNotice = true } else { onChange?() }
    }

    /// Runs `body` and reports its changes (an edit and `isArchiving`) to the
    /// listener once, so the map follows both in one pass.
    private func notifying<T>(_ body: () -> T) -> T {
        holdsNotice = true
        let result = body()
        holdsNotice = false
        if heldNotice { heldNotice = false; onChange?() }
        return result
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
                case .success: savedRevision = max(savedRevision, snapshot.revision); noticeShown = false
                case .failure(let failure):
                    let wasReadOnly = isReadOnly
                    enterReadOnly(failure, retryable: Self.isRetryable(failure))
                    // The listener turns its edit controls off (a retried write that failed again shows no second notice).
                    if !wasReadOnly { onChange?() }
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

    private func enterReadOnly(_ failure: Error, retryable: Bool) {
        let first = !isReadOnly
        isReadOnly = true
        self.failure = failure
        isRetryable = retryable
        // A retried write failing again for the same kind of reason shows no
        // second notice; one that can no longer be retried says so.
        guard first, !(noticeShown && retryable) else { return }
        noticeShown = true
        notice = failure.localizedDescription
        onError?()
    }

    /// A write failure other than the file changing on disk or an invalid
    /// record (OEM's progress file uses the same rule).
    static func isRetryable(_ failure: Error) -> Bool {
        guard let failure = failure as? WorldMapStoreError else { return true }
        if case .persistence = failure { return true }
        return false
    }

    /// D12: a retryable failure clears and the kept edits are written again
    /// (the Map module shown again, and the drain before a quit). A second
    /// retryable failure turns read-only again without a second notice; a
    /// permanent one (the file changed on disk) shows its own.
    func retryPendingSaves() {
        guard isReadOnly, isRetryable else { return }
        isReadOnly = false
        failure = nil
        isRetryable = false
        // The listener turns its edit controls on before the write, which may turn them off again.
        onChange?()
        flush()
        // A placement that landed while read-only was dropped: it runs again.
        placeIfNeeded()
    }

    /// The read-only notice not shown yet, once.
    func takeNotice() -> String? {
        defer { notice = nil }
        return notice
    }

    /// Places operations that have no position on the worker (a start pick
    /// moves every assignment) and applies the result only if nothing changed meanwhile.
    private func placeIfNeeded() {
        // Asked on every edit: the progress is copied only when something waits to be placed.
        guard !placing, !isReadOnly, !isArchiving, progress?.needsPlacement == true, let progress else { return }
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
    /// cleared assignments resets at once, with nothing for Archive. The
    /// listener hears the press once (the prepared ID and `isArchiving`) and
    /// the landing once (the reset). `completion` gets whether Archive stored
    /// a document; returns false when no new cycle can start now.
    @discardableResult
    func startNewCycle(using archiver: MapOperationArchiving, completion: @escaping (Result<Bool, Error>) -> Void) -> Bool {
        var snapshot: MapOperationCycleSnapshot?, reset: Result<Bool, Error>?
        notifying { () -> Void in
            guard !isArchiving, isLoaded, !isReadOnly, let prepared = edit({ $0.prepareNewCycle() }) else { return }
            snapshot = prepared
            guard let prepared else { return }
            if prepared.assignments.isEmpty { reset = commitNewCycle(prepared, categoryID: nil).map { false } } else { isArchiving = true }
        }
        guard let snapshot else { return false }
        if let reset { completion(reset); return true }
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
                    switch result {
                    case .failure(let failure):
                        isArchiving = false
                        completion(.failure(failure))
                        placeIfNeeded()
                    case .success(let category):
                        // The controls come back with the reset, in one pass.
                        let reset = notifying { () -> Result<Bool, Error> in
                            isArchiving = false
                            return commitNewCycle(snapshot, categoryID: category).map { true }
                        }
                        completion(reset)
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
    /// Calendar controllers. Edits a retryable failure kept are retried once
    /// first (D12); while they stay unsaved the answer is false and the quit
    /// is cancelled, as Archive's and Calendar's are. A module read-only for
    /// good (a newer or unreadable file, a file changed on disk) holds no
    /// edits it could write, so it never blocks the quit (`blocksQuit`).
    func drainPendingWrites(timeout: TimeInterval = HUDDrainBarrier.defaultSeconds, completion: @escaping (Bool) -> Void) {
        if blocksQuit { retryPendingSaves() }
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
