import Foundation
import CoreGraphics

/// Pure rules for one assignment's operations (the demo's assignment model). Order and branches live in `seq` and `under`: the main line is the
/// operations without `under`, by `seq`; each main-line operation may carry one
/// branch line, by `seq`; there is no branch of a branch and branches never rejoin.
enum MapOperationAssignments {
    enum MoveMode: Equatable { case before, after, branch }

    struct DropIntent: Equatable {
        let target: UUID
        let mode: MoveMode
    }

    enum Status: Equatable { case active, overdue, cleared }

    enum OperationStatus: Equatable {
        case active, locked, overdue, cleared
        /// Open: it can be deployed, stepped and is a NEXT target (active or overdue).
        var isOpen: Bool { self == .active || self == .overdue }
    }

    // MARK: Order

    /// Main line first, then each host's branch line in order; `seq` renumbered.
    static func normalized(_ operations: [MapOperation]) -> [MapOperation] {
        normalized(operations, keys: Dictionary(uniqueKeysWithValues: operations.map { ($0.id, Double($0.seq)) }))
    }

    private static func normalized(_ operations: [MapOperation], keys: [UUID: Double]) -> [MapOperation] {
        var byID = Dictionary(uniqueKeysWithValues: operations.map { ($0.id, $0) })
        // One level: a branch of a branch joins its host's line; a missing or
        // circular host puts the operation back on the main line.
        for operation in operations {
            var host = operation.under.flatMap { byID[$0] }, seen: Set<UUID> = [operation.id]
            while let current = host, let next = current.under, seen.insert(current.id).inserted { host = byID[next] }
            let resolved = host.flatMap { $0.under == nil && $0.id != operation.id ? $0.id : nil }
            byID[operation.id]?.under = resolved
        }
        let ordered = operations.compactMap { byID[$0.id] }
        let key = { (operation: MapOperation) in keys[operation.id] ?? Double(operation.seq) }
        let sorted = { (list: [MapOperation]) in list.enumerated().sorted {
            key($0.element) == key($1.element) ? $0.offset < $1.offset : key($0.element) < key($1.element)
        }.map(\.element) }
        var result: [MapOperation] = []
        for host in sorted(ordered.filter { $0.under == nil }) {
            result.append(host)
            result += sorted(ordered.filter { $0.under == host.id })
        }
        for index in result.indices { result[index].seq = index }
        return result
    }

    /// `QR-4`, then `QR-4-1` for its branch line.
    static func labels(_ assignment: MapAssignment) -> [UUID: String] {
        var labels: [UUID: String] = [:]
        for (index, host) in assignment.operations.filter({ $0.under == nil }).enumerated() {
            let label = "\(assignment.code)-\(index + 1)"
            labels[host.id] = label
            for (branch, operation) in assignment.operations.filter({ $0.under == host.id }).enumerated() {
                labels[operation.id] = "\(label)-\(branch + 1)"
            }
        }
        return labels
    }

    /// One operation's current label (`labels`), or the assignment's code
    /// when it is not in the assignment.
    static func label(of id: UUID, in assignment: MapAssignment) -> String { labels(assignment)[id] ?? assignment.code }

    /// The operation that must clear first: the one before it on its line (for
    /// the first of a branch line, its host). Nil for the first main-line operation.
    static func predecessor(of operation: MapOperation, in operations: [MapOperation]) -> MapOperation? {
        let line = operations.filter { $0.under == operation.under }
        if let index = line.firstIndex(where: { $0.id == operation.id }), index > 0 { return line[index - 1] }
        return operation.under.flatMap { host in operations.first { $0.id == host } }
    }

    /// Moves one operation just before or after `target` (on that one's line), or
    /// into a branch line: onto a main-line operation it joins the end of that
    /// one's line, onto a branch it goes right after it. An operation leaving the
    /// main line brings its own branch line along. Returns false when nothing moves.
    static func move(_ id: UUID, relativeTo target: UUID, mode: MoveMode, in operations: inout [MapOperation]) -> Bool {
        guard id != target, operations.contains(where: { $0.id == id }),
              let goal = operations.first(where: { $0.id == target }), goal.under != id else { return false }
        var keys = Dictionary(uniqueKeysWithValues: operations.map { ($0.id, Double($0.seq)) })
        var under: [UUID: UUID?] = [:]
        let branches = operations.filter { $0.under == id }.sorted { $0.seq < $1.seq }
        if mode == .branch {
            let host = goal.under.flatMap { host in operations.first { $0.id == host } } ?? goal
            guard host.id != id else { return false }
            under[id] = host.id
            let line = operations.filter { $0.under == host.id && $0.id != id }.map { Double($0.seq) }
            keys[id] = goal.id == host.id ? (line + [Double(host.seq)]).max()! + 0.5 : Double(goal.seq) + 0.5
        } else {
            under[id] = goal.under
            keys[id] = Double(goal.seq) + (mode == .before ? -0.5 : 0.5)
        }
        if let line = under[id] ?? nil {
            for (index, branch) in branches.enumerated() {
                under[branch.id] = line
                keys[branch.id] = keys[id]! + 0.01 * Double(index + 1)
            }
        }
        var moved = operations
        for index in moved.indices { if let value = under[moved[index].id] { moved[index].under = value } }
        moved = normalized(moved, keys: keys)
        guard moved.map(\.id) != operations.map(\.id) || moved.map(\.under) != operations.map(\.under) else { return false }
        operations = moved
        return true
    }

    /// The row drag as a pure function. `source` is the dragged row,
    /// `hovered` the row the dragged one is over, other than its own (nil when
    /// none), `shift` the horizontal drag distance and `fraction` how far down the
    /// hovered row the dragged row's middle is (0 at its top, 1 at its bottom). Rows are the
    /// normalised operations. `previous` is the drag's drop before this
    /// event: a drag in a branch, or out of one by the left nudge, keeps it
    /// until the shift comes back `branchRelease` past the edge.
    /// `HUDDragGrip.liftDistance` still separates a press from a drag.
    static func dropIntent(source: Int, hovered: Int?, shift: CGFloat, fraction: CGFloat,
                           in operations: [MapOperation], previous: DropIntent? = nil) -> DropIntent? {
        guard operations.indices.contains(source), hovered.map({ operations.indices.contains($0) && $0 != source }) ?? true else { return nil }
        let moving = operations[source]
        let host = moving.under.flatMap { id in operations.first { $0.id == id } }
        let release = MapOperationMetric.branchRelease
        let right = shift > MapOperationMetric.branchShift - (previous?.mode == .branch ? release : 0)
        if let host, !right {
            let nudged = hovered == nil && previous == DropIntent(target: host.id, mode: .after)
            let ontoParent = hovered.map { operations[$0].id == host.id && fraction > MapOperationMetric.unbranchFraction }
                ?? (shift < -(MapOperationMetric.unbranchShift - (nudged ? release : 0)))
            if ontoParent { return DropIntent(target: host.id, mode: .after) }
        }
        let candidate = hovered ?? (right && source > 0 ? source - 1 : nil)
        guard let index = candidate else { return nil }
        let target = operations[index]
        guard target.id != moving.id, target.under != moving.id else { return nil }
        let mode: MoveMode = right ? .branch : (index < source ? .before : .after)
        if hovered == nil && mode != .branch { return nil }
        if mode == .branch && (target.under ?? target.id) == moving.id { return nil }
        return DropIntent(target: target.id, mode: mode)
    }

    /// Removes one operation; its branches move up to its place.
    static func delete(_ id: UUID, from operations: [MapOperation]) -> [MapOperation] {
        guard let removed = operations.first(where: { $0.id == id }) else { return operations }
        var rest = operations.filter { $0.id != id }
        for index in rest.indices where rest[index].under == id { rest[index].under = removed.under }
        return normalized(rest)
    }

    /// A new operation at the end of the main line, or nil at the limit.
    static func add(title: String, id: UUID = UUID(), to operations: [MapOperation]) -> [MapOperation]? {
        let name = MapOperationText.sanitized(title, limit: MapOperationRules.maximumTitleLength)
        guard operations.count < MapOperationRules.maximumOperations, !name.isEmpty else { return nil }
        let operation = MapOperation(id: id, seq: (operations.map(\.seq).max() ?? -1) + 1, under: nil, title: name,
                                     focusSeconds: MapOperationRules.defaultFocus, markedCleared: false, clearedAt: nil,
                                     position: nil, checklist: [])
        return normalized(operations + [operation])
    }

    // MARK: Progress

    /// Checked items over all items; without items, the implicit "Mark as cleared".
    static func progress(_ operation: MapOperation) -> Double {
        guard !operation.checklist.isEmpty else { return operation.markedCleared ? 1 : 0 }
        return Double(operation.checklist.reduce(0) { $0 + ($1.done ? 1 : 0) }) / Double(operation.checklist.count)
    }

    /// `progress` at 1, without counting or copying an item: the map's model
    /// reads it for every assignment on each edit.
    static func isCleared(_ operation: MapOperation) -> Bool {
        operation.checklist.isEmpty ? operation.markedCleared : operation.checklist.indices.allSatisfy { operation.checklist[$0].done }
    }

    /// Read through the arrays in place (no operation or item is copied):
    /// the map's model reads it for every assignment on each edit.
    static func progress(_ assignment: MapAssignment) -> Double {
        var done = 0, all = 0
        let operations = assignment.operations
        for index in operations.indices {
            let count = operations[index].checklist.count
            if count == 0 {
                all += 1; done += operations[index].markedCleared ? 1 : 0
            } else {
                all += count
                for item in 0..<count where operations[index].checklist[item].done { done += 1 }
            }
        }
        return all == 0 ? 0 : Double(done) / Double(all)
    }

    static func isLocked(_ operation: MapOperation, in operations: [MapOperation]) -> Bool {
        guard let previous = predecessor(of: operation, in: operations) else { return false }
        return !isCleared(previous)
    }

    /// On time: cleared on or before the deadline's local day.
    static func isOnTime(_ date: Date, deadline: HUDCalendarDay, zone: TimeZone) -> Bool {
        HUDCalendarDay(date, zone: zone) <= deadline
    }

    /// Four hexes: a third, two thirds, cleared, cleared on schedule.
    static func stars(_ operation: MapOperation, deadline: HUDCalendarDay, zone: TimeZone) -> [Bool] {
        let value = progress(operation), cleared = value >= 1
        let onTime = cleared && (operation.clearedAt.map { isOnTime($0, deadline: deadline, zone: zone) } ?? false)
        let stars = [value >= 1.0 / 3, value >= 2.0 / 3, cleared, onTime]
        assert(stars.count == MapOperationRules.starCount)
        return stars
    }

    static func status(_ assignment: MapAssignment, today: HUDCalendarDay) -> Status {
        // In place, as `progress`.
        if assignment.operations.indices.allSatisfy({ isCleared(assignment.operations[$0]) }) { return .cleared }
        return today > assignment.deadline ? .overdue : .active
    }

    static func status(_ operation: MapOperation, in assignment: MapAssignment, today: HUDCalendarDay) -> OperationStatus {
        if isCleared(operation) { return .cleared }
        if isLocked(operation, in: assignment.operations) { return .locked }
        return today > assignment.deadline ? .overdue : .active
    }

    // MARK: Placement

    /// Places the operations that have no position yet (the demo's `placeOps`):
    /// random spots on the sector's cells, seeded by the assignment ID, kept
    /// apart at country-view spacing, each near the one before it. The same ID
    /// always gives the same spots.
    static func place(_ assignment: inout MapAssignment, on map: TerraMap) {
        guard assignment.operations.contains(where: { $0.position == nil }),
              let sector = map.sector(id: assignment.sector), !sector.cells.isEmpty else { return }
        var random = SeededRandom(seed: SeededRandom.hash(assignment.id.uuidString))
        let gap = MapOperationMetric.placementSpacing(in: sector)
        let jitter = map.cellRadius * MapOperationRules.Placement.jitter
        var used = assignment.operations.compactMap { $0.position.map(map.worldPoint) }
        var placed = assignment.operations.map { $0.position.map(map.worldPoint) }
        let operations = assignment.operations
        let predecessors = operations.map { operation in predecessor(of: operation, in: operations).flatMap { previous in operations.firstIndex { $0.id == previous.id } } }
        // The demo's walk: each first main-line operation, then everything that follows it.
        var order: [Int] = []
        func walk(_ index: Int) {
            order.append(index)
            for next in operations.indices where predecessors[next] == index { walk(next) }
        }
        for index in operations.indices where predecessors[index] == nil { walk(index) }
        let rules = MapOperationRules.Placement.self
        for index in order where placed[index] == nil {
            let previous = predecessors[index].flatMap { placed[$0] }
            var best: (score: CGFloat, point: CGPoint)?
            for _ in 0..<rules.tries {
                let cell = map.cells[sector.cells[Int(random.next() * Double(sector.cells.count))]].position
                let angle = CGFloat(random.next()) * 2 * .pi, reach = CGFloat(random.next()).squareRoot() * jitter
                let point = CGPoint(x: cell.x + cos(angle) * reach, y: cell.y + sin(angle) * reach)
                let nearest = used.reduce(CGFloat(1e9)) { min($0, hypot($1.x - point.x, $1.y - point.y)) }
                let follow = previous.map { hypot($0.x - point.x, $0.y - point.y) } ?? gap * rules.unplacedFollowDistance
                let spacing = nearest >= gap ? 1 : nearest / gap
                let score = spacing * rules.spacingWeight
                    - (predecessors[index] != nil ? abs(follow - gap * rules.followDistance) / gap : 0)
                    + CGFloat(random.next()) * rules.noise
                if best == nil || score > best!.score { best = (score, point) }
            }
            guard let spot = best?.point else { continue }
            placed[index] = spot
            used.append(spot)
            assignment.operations[index].position = map.normalised(spot)
        }
    }
}

/// mulberry32 seeded with 32-bit FNV-1a over UTF-16 code units: the demo's
/// `mulberry(strSeed(id))`, so the Windows port places operations identically.
struct SeededRandom {
    private var state: UInt32

    init(seed: UInt32) { state = seed }

    static func hash(_ text: String) -> UInt32 {
        text.utf16.reduce(UInt32(2166136261)) { ($0 ^ UInt32($1)) &* 16777619 }
    }

    /// The next value in 0..<1.
    mutating func next() -> Double {
        state &+= 0x6D2B79F5
        var t = (state ^ (state >> 15)) &* (1 | state)
        t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
        return Double(t ^ (t >> 14)) / 4294967296
    }
}
