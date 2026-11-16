import Foundation

/// The Archive document of one cycle (DESIGN §3, Archive on a new cycle): a
/// journal entry titled `OPERATIONS / CYCLE 01` whose body has one block per
/// cleared assignment (code and title, codename, sector, deadline, when it
/// cleared and whether on schedule, then each operation with its checklist),
/// in the app language of the press. Pure: the words and the language are
/// captured on the main thread and the text is built on a worker.
enum MapOperationArchiveDocument {
    /// `OPERATIONS / CYCLE 01`: the document's title, and the caption of
    /// the popup that reports it stored (main thread).
    static func title(cycle: Int) -> String {
        MapOperationFormat.joined(L10n.text("OPERATIONS", "作战"), L10n.text("CYCLE", "周期") + " " + HUDFormat.pad2(cycle))
    }

    /// Everything localised the text needs, captured on the main thread.
    struct Words: Equatable {
        let title: String
        let codename: String
        let sector: String
        let deadline: String
        let cleared: String
        let onSchedule: String
        let late: String
        /// The names of the snapshot's sectors (`TerraNames`), by ID.
        let sectorNames: [String: String]
        let zone: TimeZone
        /// The resolved app language, for the parts the worker joins.
        let language: AppLanguage

        static func current(for snapshot: MapOperationCycleSnapshot, zone: TimeZone = .current) -> Words {
            var names: [String: String] = [:]
            for assignment in snapshot.assignments { names[assignment.sector] = TerraNames.sector(assignment.sector) ?? assignment.sector }
            return Words(title: MapOperationArchiveDocument.title(cycle: snapshot.cycle),
                         codename: L10n.text("CODENAME", "行动名"), sector: L10n.text("SECTOR", "区域"),
                         deadline: L10n.text("DEADLINE", "截止时间"), cleared: L10n.text("CLEARED", "已完成"),
                         onSchedule: L10n.text("ON SCHEDULE", "按时完成"), late: L10n.text("LATE", "逾期"),
                         sectorNames: names, zone: zone, language: L10n.resolvedLanguage)
        }
    }

    /// Between a key and its value, and between a line's parts.
    private static let gap = "  "
    /// A checklist item's indent under its operation.
    private static let indent = "    "

    /// The document for `snapshot`, under the cycle's own document ID (a
    /// retry replaces it).
    static func entry(_ snapshot: MapOperationCycleSnapshot, words: Words, now: Date) -> ArchiveEntry {
        ArchiveEntry(id: snapshot.documentID, template: .journal, title: words.title, date: now,
                     body: body(snapshot, words: words), modified: now)
    }

    static func body(_ snapshot: MapOperationCycleSnapshot, words: Words) -> String {
        snapshot.assignments.map { block($0, words: words) }.joined(separator: "\n\n")
    }

    private static func block(_ assignment: MapAssignment, words: Words) -> String {
        let zone = words.zone
        func day(_ date: Date) -> String { HUDFormat.dotted(date, calendar: HUDCalendarDay.calendar(zone)) }
        var lines = [assignment.code + gap + assignment.title]
        if !assignment.codename.isEmpty { lines.append(words.codename + gap + assignment.codename) }
        lines.append(words.sector + gap + (words.sectorNames[assignment.sector] ?? assignment.sector))
        lines.append(words.deadline + gap + MapOperationFormat.date(assignment.deadline, zone: zone))
        if let cleared = assignment.cleared {
            let timing = MapOperationAssignments.isOnTime(cleared, deadline: assignment.deadline, zone: zone) ? words.onSchedule : words.late
            lines.append(words.cleared + gap + MapOperationFormat.joined(day(cleared), timing, language: words.language))
        }
        let labels = MapOperationAssignments.labels(assignment)
        for operation in assignment.operations {
            var line = (labels[operation.id] ?? assignment.code) + gap + operation.title
            if let cleared = operation.clearedAt { line += gap + words.cleared + " " + day(cleared) }
            lines.append(line)
            for item in operation.checklist { lines.append(indent + (item.done ? "[x] " : "[ ] ") + item.text) }
        }
        return lines.joined(separator: "\n")
    }
}

/// Map & Operation's hand-off to Archive (`MapOperationArchiving`): the
/// words are captured on the main thread, the document is built on a worker
/// (the largest cycle's text stays under Archive's body cap,
/// `MapOperationArchiveTests`) and saved through
/// `ArchiveController.saveDocument` on Archive's own queue, in the
/// Operations category (found by its saved ID, then by name, else made).
final class MapOperationArchiver: MapOperationArchiving {
    typealias Executor = (@escaping () -> Void) -> Void
    let controller: ArchiveController
    private let work: Executor, deliver: Executor

    /// Injected executors keep tests deterministic.
    init(archive: ArchiveController, work: Executor? = nil, deliver: Executor? = nil) {
        controller = archive
        self.work = work ?? { DispatchQueue.global(qos: .utility).async(execute: $0) }
        self.deliver = deliver ?? HUDMainRunLoop.perform
    }

    func archive(_ snapshot: MapOperationCycleSnapshot, categoryID: UUID?, completion: @escaping (Result<UUID, Error>) -> Void) {
        precondition(Thread.isMainThread)
        let words = MapOperationArchiveDocument.Words.current(for: snapshot), now = Date()
        let name = L10n.text("Operations", "作战")
        // The archiver lives until the save lands (the HUD may close meanwhile).
        work { [self] in
            let entry = MapOperationArchiveDocument.entry(snapshot, words: words, now: now)
            deliver { [self] in controller.saveDocument(entry, in: categoryID, named: name, completion: completion) }
        }
    }
}
