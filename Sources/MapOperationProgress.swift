import Foundation
import CoreGraphics

/// The cleared assignments of one cycle, written to Archive before a new cycle starts.
struct MapOperationCycleSnapshot: Equatable {
    let cycle: Int
    /// The cycle's Archive document (`MapProgress.archiveDocumentID`).
    let documentID: UUID
    let assignments: [MapAssignment]
}

/// Writes the Archive document `snapshot.documentID` for a cycle, replacing a
/// document already saved under that ID, so a cycle never gets two
/// (`MapOperationArchiver`, through `ArchiveController.saveDocument`). On
/// success it returns the Operations category it used, kept as
/// `MapProgress.archiveCategoryID`. The new cycle starts only after success.
protocol MapOperationArchiving: AnyObject {
    func archive(_ snapshot: MapOperationCycleSnapshot, categoryID: UUID?, completion: @escaping (Result<UUID, Error>) -> Void)
}

/// Results of a checklist change, for the result toasts.
enum MapOperationEvent: Equatable {
    case operationCleared(assignment: UUID, operation: UUID, surveyed: Int, onTime: Bool)
    case assignmentCleared(assignment: UUID, onTime: Bool, points: Int)
}

/// Progression and edits over the saved state, with the survey counts kept up
/// to date in place. A value type edited only on the main thread; every method
/// is bounded by the limits in `MapOperationRules`.
struct MapOperationProgress {
    let map: TerraMap
    private(set) var state: MapOperationState
    /// Bit `n` is set while sector `n` is held.
    private(set) var heldMask: UInt32 = 0
    /// Surveyed cells per sector index.
    private var surveyedCounts: [Int]

    init(map: TerraMap, state: MapOperationState) {
        self.map = map
        self.state = state
        surveyedCounts = [Int](repeating: 0, count: map.sectors.count)
        recount()
    }

    private mutating func recount() {
        heldMask = map.heldMask(of: state.progress.unlocked)
        surveyedCounts = [Int](repeating: 0, count: map.sectors.count)
        for id in state.progress.revealed {
            if let index = map.cellIndex(id: id), let sector = map.cells[index].kind.sectorIndex { surveyedCounts[sector] += 1 }
        }
    }

    func isHeld(_ id: String) -> Bool { map.sectorIndex(id: id).map(isHeld(index:)) ?? false }
    func isHeld(index: Int) -> Bool { heldMask & (1 << UInt32(index)) != 0 }

    // MARK: Sectors

    /// The free start: nothing held yet, and any sector may be picked, wherever it is.
    func canStart(_ id: String) -> Bool { heldMask == 0 && map.sector(id: id) != nil }

    /// Holds the starting sector and makes it home. Every assignment moves to it
    /// and waits to be placed again (`needsPlacement`).
    @discardableResult
    mutating func start(_ id: String) -> Bool {
        guard canStart(id) else { return false }
        state.progress.unlocked = [id]
        state.progress.home = id
        for a in state.assignments.indices {
            state.assignments[a].sector = id
            state.assignments[a].pin = nil
            for o in state.assignments[a].operations.indices { state.assignments[a].operations[o].position = nil }
        }
        recount()
        return true
    }

    /// Not held, borders a held sector, and the survey points cover its cost.
    func canUnlock(_ id: String) -> Bool {
        guard let index = map.sectorIndex(id: id), !isHeld(index: index) else { return false }
        return map.sectors[index].neighbours & heldMask != 0 && state.progress.surveyPoints >= map.sectors[index].cost
    }

    @discardableResult
    mutating func unlock(_ id: String) -> Bool {
        guard canUnlock(id), let index = map.sectorIndex(id: id) else { return false }
        state.progress.surveyPoints -= map.sectors[index].cost
        state.progress.unlocked.append(id)
        heldMask |= 1 << UInt32(index)
        return true
    }

    /// Called whenever a country is opened.
    mutating func setHome(_ id: String) {
        guard isHeld(id), state.progress.home != id else { return }
        state.progress.home = id
    }

    mutating func setMode(_ mode: MapOperationMode) {
        state.mode = mode
    }

    /// Held sector cells, and wild ground whose region or local rule is fully
    /// held (`TerraMap.isCleared`, which the clouds use too).
    func isCleared(cell index: Int) -> Bool { map.isCleared(cell: index, held: heldMask) }

    /// Marks the held sector cells within `radius` (world units) of `point` as
    /// surveyed and returns how many were new.
    @discardableResult
    mutating func reveal(around point: CGPoint, radius: CGFloat) -> Int {
        var added = 0
        let map = self.map
        map.forEachCell(near: point, radius: radius) { index, _ in
            guard let sector = map.cells[index].kind.sectorIndex, isHeld(index: sector),
                  state.progress.revealed.insert(map.cells[index].id).inserted else { return }
            surveyedCounts[sector] += 1
            added += 1
        }
        return added
    }

    /// Surveyed cells over the sector's cells.
    func surveyed(_ id: String) -> Double {
        guard let index = map.sectorIndex(id: id) else { return 0 }
        return Double(surveyedCounts[index]) / Double(map.sectors[index].cellCount)
    }

    /// Every sector held, below the last cycle.
    var canStartNewCycle: Bool { heldMask == map.allSectorsMask && state.progress.cycle < MapOperationRules.maximumCycle }

    /// The cleared assignments of this cycle, for Archive (none: nothing to
    /// archive). The first call names the cycle's Archive document, and later
    /// calls keep that name; nothing else changes yet.
    mutating func prepareNewCycle() -> MapOperationCycleSnapshot? {
        guard canStartNewCycle else { return nil }
        let documentID = state.progress.archiveDocumentID ?? UUID()
        state.progress.archiveDocumentID = documentID
        return MapOperationCycleSnapshot(cycle: state.progress.cycle, documentID: documentID, assignments: state.assignments.filter {
            $0.operations.allSatisfy(MapOperationAssignments.isCleared)
        })
    }

    /// After Archive saved the snapshot: its assignments leave the map, every
    /// sector returns under cloud and the next start is free. Unfinished
    /// assignments wait for that start, without operation or checklist edits
    /// (`heldAssignment`). `categoryID` is Archive's Operations
    /// category, nil when nothing was archived (the saved one stays).
    @discardableResult
    mutating func commitNewCycle(_ snapshot: MapOperationCycleSnapshot, categoryID: UUID?) -> Bool {
        guard snapshot.cycle == state.progress.cycle, snapshot.documentID == state.progress.archiveDocumentID else { return false }
        let archived = Set(snapshot.assignments.map(\.id))
        state.assignments.removeAll { archived.contains($0.id) }
        state.progress.cycle += 1
        state.progress.unlocked = []
        state.progress.revealed = []
        state.progress.home = nil
        state.progress.surveyPoints = 0
        state.progress.archiveDocumentID = nil
        if let categoryID { state.progress.archiveCategoryID = categoryID }
        recount()
        return true
    }

    // MARK: Assignments

    var canAddAssignment: Bool { state.assignments.count < MapOperationRules.maximumAssignments }

    /// Below the limit and not cleared: a cleared assignment takes no new
    /// operation (the demo hides + ADD OPERATION then) until one of its
    /// operations is reopened.
    func canAddOperation(to assignment: UUID) -> Bool {
        heldAssignment(assignment).map { a in
            let operations = state.assignments[a].operations
            return operations.count < MapOperationRules.maximumOperations && !operations.allSatisfy(MapOperationAssignments.isCleared)
        } ?? false
    }

    /// Within the caps, on an operation whose checklist can change (`isEditable`).
    func canAddChecklistItem(to operation: UUID, in assignment: UUID) -> Bool {
        guard let (a, o) = locate(operation, in: assignment), isEditable(a, o) else { return false }
        return state.assignments[a].operations[o].checklist.count < MapOperationRules.maximumChecklistItemsPerOperation
    }

    /// The assignment's index while its sector is held. After a new cycle
    /// nothing is held until the free start, so the unfinished assignments
    /// waiting for it take no operation, checklist or pin edits: none of them
    /// can clear, survey or bring points into a cycle that begins at 0.
    private func heldAssignment(_ id: UUID) -> Int? {
        guard let a = state.assignments.firstIndex(where: { $0.id == id }), isHeld(state.assignments[a].sector) else { return nil }
        return a
    }

    /// A new assignment in a held sector, placed at once. Without operation
    /// titles it gets one operation named like itself.
    @discardableResult
    mutating func addAssignment(title: String, code: String, codename: String, deadline: HUDCalendarDay, sector: String,
                                operationTitles: [String], now: Date, id: UUID = UUID()) -> UUID? {
        let name = MapOperationText.sanitized(title, limit: MapOperationRules.maximumTitleLength)
        let titles = operationTitles.map { MapOperationText.sanitized($0, limit: MapOperationRules.maximumTitleLength) }
            .filter { !$0.isEmpty }.prefix(MapOperationRules.maximumOperations)
        guard canAddAssignment, isHeld(sector), !name.isEmpty, deadline.isValid, MapOperationCode.isValid(code) else { return nil }
        let operations = (titles.isEmpty ? [name] : Array(titles)).enumerated().map { index, title in
            MapOperation(id: UUID(), seq: index, under: nil, title: title, focusSeconds: MapOperationRules.defaultFocus,
                         markedCleared: false, clearedAt: nil, position: nil, checklist: [])
        }
        var assignment = MapAssignment(id: id, code: code, title: name,
                                       codename: MapOperationText.codename(codename),
                                       sector: sector, deadline: deadline, created: now, cleared: nil, pointsAwarded: false,
                                       pin: nil, operations: operations)
        MapOperationAssignments.place(&assignment, on: map)
        state.assignments.append(assignment)
        return id
    }

    /// Rename, codename and deadline. The code stays as created.
    mutating func updateAssignment(_ id: UUID, title: String? = nil, codename: String? = nil, deadline: HUDCalendarDay? = nil) {
        guard let a = state.assignments.firstIndex(where: { $0.id == id }) else { return }
        if let title {
            let name = MapOperationText.sanitized(title, limit: MapOperationRules.maximumTitleLength)
            if !name.isEmpty { state.assignments[a].title = name }
        }
        if let codename { state.assignments[a].codename = MapOperationText.codename(codename) }
        if let deadline, deadline.isValid { state.assignments[a].deadline = deadline }
    }

    mutating func deleteAssignment(_ id: UUID) {
        state.assignments.removeAll { $0.id == id }
    }

    /// Joins the end of the main line and is placed at once. Nil where
    /// `canAddOperation` is false.
    @discardableResult
    mutating func addOperation(title: String, to assignment: UUID) -> UUID? {
        guard canAddOperation(to: assignment), let a = heldAssignment(assignment) else { return nil }
        let id = UUID()
        guard let operations = MapOperationAssignments.add(title: title, id: id, to: state.assignments[a].operations) else { return nil }
        state.assignments[a].operations = operations
        state.assignments[a].cleared = nil
        MapOperationAssignments.place(&state.assignments[a], on: map)
        return id
    }

    /// Its branches move up to its place; the last operation takes its assignment
    /// with it. Deleting the last open operation clears the assignment.
    @discardableResult
    mutating func deleteOperation(_ id: UUID, in assignment: UUID, zone: TimeZone) -> [MapOperationEvent] {
        guard let a = heldAssignment(assignment) else { return [] }
        let rest = MapOperationAssignments.delete(id, from: state.assignments[a].operations)
        if rest.isEmpty { state.assignments.remove(at: a); return [] }
        state.assignments[a].operations = rest
        return settleAssignment(a, zone: zone)
    }

    /// A move changes no operation's clear (each depends on its own checklist
    /// only), so it clears nothing, as in the demo's `moveOp`.
    @discardableResult
    mutating func moveOperation(_ id: UUID, relativeTo target: UUID, mode: MapOperationAssignments.MoveMode, in assignment: UUID) -> Bool {
        guard let a = heldAssignment(assignment) else { return false }
        return MapOperationAssignments.move(id, relativeTo: target, mode: mode, in: &state.assignments[a].operations)
    }

    mutating func renameOperation(_ id: UUID, in assignment: UUID, title: String) {
        let name = MapOperationText.sanitized(title, limit: MapOperationRules.maximumTitleLength)
        guard !name.isEmpty, let (a, o) = locate(id, in: assignment) else { return }
        state.assignments[a].operations[o].title = name
    }

    mutating func setFocus(_ seconds: TimeInterval, of id: UUID, in assignment: UUID) {
        guard MapOperationText.isFocusLength(seconds), let (a, o) = locate(id, in: assignment) else { return }
        state.assignments[a].operations[o].focusSeconds = seconds
    }

    /// Dragged operation tags and pins, normalised (the clearing rule is the view's).
    mutating func setPosition(_ point: MapOperationPoint, of id: UUID, in assignment: UUID) {
        guard point.x.isFinite, point.y.isFinite, let (a, o) = locate(id, in: assignment) else { return }
        state.assignments[a].operations[o].position = point.clamped
    }

    mutating func setPin(_ point: MapOperationPoint, of assignment: UUID) {
        guard point.x.isFinite, point.y.isFinite, let a = heldAssignment(assignment) else { return }
        state.assignments[a].pin = point.clamped
    }

    // MARK: Checklist

    @discardableResult
    mutating func addChecklistItem(_ text: String, to id: UUID, in assignment: UUID) -> Bool {
        let item = MapOperationText.sanitized(text, limit: MapOperationRules.maximumItemLength)
        guard !item.isEmpty, canAddChecklistItem(to: id, in: assignment), let (a, o) = locate(id, in: assignment) else { return false }
        let was = MapOperationAssignments.isCleared(state.assignments[a].operations[o])
        let wasEmpty = state.assignments[a].operations[o].checklist.isEmpty
        state.assignments[a].operations[o].checklist.append(MapOperationChecklistItem(text: item, done: false, at: nil))
        if was {
            // A "Mark as cleared" gives way to the new item, so removing it later does not clear again.
            if wasEmpty { state.assignments[a].operations[o].markedCleared = false }
            state.assignments[a].operations[o].clearedAt = nil
            state.assignments[a].cleared = nil
        }
        return true
    }

    /// DESIGN: × removes, on an operation whose checklist can change
    /// (`isEditable`). Removing the last open item clears the operation.
    @discardableResult
    mutating func removeChecklistItem(at item: Int, of id: UUID, in assignment: UUID, now: Date, zone: TimeZone) -> [MapOperationEvent] {
        guard let (a, o) = locate(id, in: assignment), isEditable(a, o),
              state.assignments[a].operations[o].checklist.indices.contains(item) else { return [] }
        let was = MapOperationAssignments.isCleared(state.assignments[a].operations[o])
        state.assignments[a].operations[o].checklist.remove(at: item)
        return settle(a, o, was: was, now: now, zone: zone)
    }

    /// Checks or unchecks one item (nil: the implicit "Mark as cleared" of an
    /// operation without items). A locked operation does not change until it is
    /// unlocked, but a cleared one can always be reopened, also once an earlier
    /// operation reopened or moved after it (the demo's `toggleCheck`). Survey
    /// points come only with an assignment's first full clear.
    @discardableResult
    mutating func toggle(item: Int?, of id: UUID, in assignment: UUID, now: Date, zone: TimeZone) -> [MapOperationEvent] {
        guard let (a, o) = locate(id, in: assignment) else { return [] }
        let operations = state.assignments[a].operations
        let was = MapOperationAssignments.isCleared(operations[o])
        guard isEditable(a, o) else { return [] }
        if let item {
            guard operations[o].checklist.indices.contains(item) else { return [] }
            let done = !operations[o].checklist[item].done
            state.assignments[a].operations[o].checklist[item].done = done
            state.assignments[a].operations[o].checklist[item].at = done ? now : nil
        } else {
            guard operations[o].checklist.isEmpty else { return [] }
            state.assignments[a].operations[o].markedCleared.toggle()
        }
        return settle(a, o, was: was, now: now, zone: zone)
    }

    /// Whether a check of the operation's items (or its Mark as cleared)
    /// would change it: its assignment's sector is held (`heldAssignment`;
    /// after a new cycle the unfinished assignments wait for the next start)
    /// and the operation is cleared or not locked (`isEditable`).
    func canEdit(_ operation: UUID, in assignment: UUID) -> Bool {
        locate(operation, in: assignment).map { isEditable($0.0, $0.1) } ?? false
    }

    /// Cleared, or not locked: the demo's panel offers no check, × or added
    /// item while an operation is locked (`opState` is "lock").
    private func isEditable(_ a: Int, _ o: Int) -> Bool {
        let operations = state.assignments[a].operations
        return MapOperationAssignments.isCleared(operations[o]) || !MapOperationAssignments.isLocked(operations[o], in: operations)
    }

    /// An operation of an assignment in a held sector (`heldAssignment`).
    private func locate(_ id: UUID, in assignment: UUID) -> (Int, Int)? {
        guard let a = heldAssignment(assignment),
              let o = state.assignments[a].operations.firstIndex(where: { $0.id == id }) else { return nil }
        return (a, o)
    }

    private mutating func settle(_ a: Int, _ o: Int, was: Bool, now: Date, zone: TimeZone) -> [MapOperationEvent] {
        let cleared = MapOperationAssignments.isCleared(state.assignments[a].operations[o])
        if !cleared {
            if was { state.assignments[a].operations[o].clearedAt = nil; state.assignments[a].cleared = nil }
            return []
        }
        guard !was else { return [] }
        let event = clearOperation(a, o, at: now, zone: zone)
        guard state.assignments[a].operations.allSatisfy(MapOperationAssignments.isCleared) else { return [event] }
        return [event, clearAssignment(a, at: now, zone: zone)]
    }

    /// Records an operation's clear at `date` and surveys around it.
    private mutating func clearOperation(_ a: Int, _ o: Int, at date: Date, zone: TimeZone) -> MapOperationEvent {
        state.assignments[a].operations[o].clearedAt = date
        let surveyed = state.assignments[a].operations[o].position.map {
            reveal(around: map.worldPoint($0), radius: MapOperationRules.operationSurveyRadius * map.cellWidth)
        } ?? 0
        return .operationCleared(assignment: state.assignments[a].id, operation: state.assignments[a].operations[o].id, surveyed: surveyed,
                                 onTime: MapOperationAssignments.isOnTime(date, deadline: state.assignments[a].deadline, zone: zone))
    }

    /// After a delete: an assignment whose operations are all cleared and that
    /// was not yet takes the latest operation clear as its own, with the same
    /// first-clear points and survey as `settle`.
    private mutating func settleAssignment(_ a: Int, zone: TimeZone) -> [MapOperationEvent] {
        let operations = state.assignments[a].operations
        guard operations.allSatisfy(MapOperationAssignments.isCleared) else { state.assignments[a].cleared = nil; return [] }
        guard state.assignments[a].cleared == nil, let latest = operations.compactMap(\.clearedAt).max() else { return [] }
        return [clearAssignment(a, at: latest, zone: zone)]
    }

    /// A full clear at `date`. The first one gives the survey points (on time
    /// by `date`) and surveys around every operation.
    private mutating func clearAssignment(_ a: Int, at date: Date, zone: TimeZone) -> MapOperationEvent {
        let onTime = MapOperationAssignments.isOnTime(date, deadline: state.assignments[a].deadline, zone: zone)
        state.assignments[a].cleared = date
        var points = 0
        if !state.assignments[a].pointsAwarded {
            points = onTime ? MapOperationRules.onTimeAward : MapOperationRules.lateAward
            state.progress.surveyPoints = min(MapOperationRules.maximumSurveyPoints, state.progress.surveyPoints + points)
            state.assignments[a].pointsAwarded = true
            for position in state.assignments[a].operations.compactMap(\.position) {
                reveal(around: map.worldPoint(position), radius: MapOperationRules.assignmentSurveyRadius * map.cellWidth)
            }
        }
        return .assignmentCleared(assignment: state.assignments[a].id, onTime: onTime, points: points)
    }

    // MARK: Placement

    /// True while an assignment in a held sector has an operation without a position.
    /// Every edit asks (`MapOperationController.placeIfNeeded`), so it reads
    /// the positions in place, without copying an assignment, and looks the
    /// sector up only for an assignment with an unplaced operation.
    var needsPlacement: Bool {
        let assignments = state.assignments
        for a in assignments.indices where assignments[a].operations.indices.contains(where: { assignments[a].operations[$0].position == nil }) {
            if isHeld(assignments[a].sector) { return true }
        }
        return false
    }

    /// Places every unplaced operation in held sectors. Run it on a worker for a
    /// whole start pick, and apply the result with `applyPlacement` on the main thread.
    static func placed(_ assignments: [MapAssignment], on map: TerraMap, held: Set<String>) -> [MapAssignment] {
        assignments.map { assignment in
            guard held.contains(assignment.sector) else { return assignment }
            var placed = assignment
            MapOperationAssignments.place(&placed, on: map)
            return placed
        }
    }

    /// Takes the positions from a placement made of `basis`, if the assignments
    /// have not changed since. Returns false when the placement is stale.
    @discardableResult
    mutating func applyPlacement(_ placed: [MapAssignment], basis: [MapAssignment]) -> Bool {
        guard state.assignments == basis, placed.map(\.id) == basis.map(\.id) else { return false }
        state.assignments = placed
        return true
    }
}
