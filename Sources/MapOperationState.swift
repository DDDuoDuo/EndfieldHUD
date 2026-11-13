import Foundation

/// A point on the Terra map, normalised to 0...1 of `TerraMap.worldSize` (like `MapPin`).
struct MapOperationPoint: Codable, Equatable {
    var x: Double
    var y: Double

    var isValid: Bool { x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y) }

    /// Kept within 0...1 (finite values only).
    var clamped: MapOperationPoint { MapOperationPoint(x: min(1, max(0, x)), y: min(1, max(0, y))) }
}

/// Which map the module shows. Kept apart from progress, so it survives a new cycle.
enum MapOperationMode: String, Codable {
    case terra, earth
}

struct MapOperationChecklistItem: Codable, Equatable {
    var text: String
    var done: Bool
    var at: Date?
}

/// One operation of an assignment. Order and branches are derived from `seq`
/// and `under` (see `MapOperationAssignments.normalized`); every operation is
/// due at its assignment's deadline.
struct MapOperation: Codable, Equatable, Identifiable {
    var id: UUID
    var seq: Int
    /// The main-line operation whose branch line this one belongs to.
    var under: UUID?
    var title: String
    /// Seconds, within `WorkModeDuration`'s limits (the shared Work Mode picker).
    var focusSeconds: TimeInterval
    /// The implicit "Mark as cleared" of an operation without checklist items.
    var markedCleared: Bool
    var clearedAt: Date?
    /// Absent until the operation is placed on its sector.
    var position: MapOperationPoint?
    var checklist: [MapOperationChecklistItem]
}

struct MapAssignment: Codable, Equatable, Identifiable {
    var id: UUID
    /// Two letters from the title, stored when the assignment is created.
    var code: String
    var title: String
    var codename: String
    var sector: String
    /// Date only: on time means cleared on or before this local day.
    var deadline: HUDCalendarDay
    var created: Date
    var cleared: Date?
    /// Survey points are given only on the first full clear.
    var pointsAwarded: Bool
    /// The pin's own spot; absent means it stands on the first operation.
    var pin: MapOperationPoint?
    var operations: [MapOperation]
}

/// Sector progress for the current cycle.
struct MapProgress: Codable, Equatable {
    var cycle = 1
    var surveyPoints = 0
    var unlocked: [String] = []
    /// Stable Terra cell IDs counted as surveyed; saved sorted.
    var revealed: Set<UInt32> = []
    /// The country opened last, where the player marker stands.
    var home: String?
    /// The Operations category in Archive.
    var archiveCategoryID: UUID?
    /// The Archive document of this cycle's NEW CYCLE, saved before Archive
    /// writes it and cleared by the reset, so a retry replaces that document.
    var archiveDocumentID: UUID?

    init() {}

    private enum CodingKeys: String, CodingKey { case cycle, surveyPoints, unlocked, revealed, home, archiveCategoryID, archiveDocumentID }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cycle = try values.decode(Int.self, forKey: .cycle)
        surveyPoints = try values.decode(Int.self, forKey: .surveyPoints)
        unlocked = try values.decode([String].self, forKey: .unlocked)
        let cells = try values.decode([UInt32].self, forKey: .revealed)
        revealed = Set(cells)
        guard revealed.count == cells.count else {
            throw DecodingError.dataCorruptedError(forKey: .revealed, in: values, debugDescription: "Repeated cell")
        }
        home = try values.decodeIfPresent(String.self, forKey: .home)
        archiveCategoryID = try values.decodeIfPresent(UUID.self, forKey: .archiveCategoryID)
        archiveDocumentID = try values.decodeIfPresent(UUID.self, forKey: .archiveDocumentID)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(cycle, forKey: .cycle)
        try values.encode(surveyPoints, forKey: .surveyPoints)
        try values.encode(unlocked, forKey: .unlocked)
        try values.encode(revealed.sorted(), forKey: .revealed)
        try values.encodeIfPresent(home, forKey: .home)
        try values.encodeIfPresent(archiveCategoryID, forKey: .archiveCategoryID)
        try values.encodeIfPresent(archiveDocumentID, forKey: .archiveDocumentID)
    }
}

/// The whole of `WorldMap/operations.json`.
struct MapOperationState: Codable, Equatable {
    var version = MapOperationRules.fileVersion
    var mode = MapOperationMode.terra
    var progress = MapProgress()
    var assignments: [MapAssignment] = []

    var checklistItemCount: Int { assignments.reduce(0) { $0 + $1.operations.reduce(0) { $0 + $1.checklist.count } } }

    /// Structural limits (`MapOperationRules`). Sector and cell IDs are checked against the map
    /// by `MapOperationProgress`, so a map revision never makes a save unreadable.
    var isValid: Bool {
        guard version == MapOperationRules.fileVersion, (1...MapOperationRules.maximumCycle).contains(progress.cycle),
              (0...MapOperationRules.maximumSurveyPoints).contains(progress.surveyPoints),
              progress.revealed.count <= TerraMap.maximumCells,
              progress.unlocked.count <= TerraMap.maximumSectors, Set(progress.unlocked).count == progress.unlocked.count,
              progress.unlocked.allSatisfy(TerraMap.isIdentifier), progress.home.map(TerraMap.isIdentifier) ?? true,
              assignments.count <= MapOperationRules.maximumAssignments,
              checklistItemCount <= MapOperationRules.maximumChecklistItems else { return false }
        var identifiers = Set<UUID>()
        for assignment in assignments {
            guard identifiers.insert(assignment.id).inserted, MapOperationCode.isValid(assignment.code),
                  MapOperationText.isValid(assignment.title, limit: MapOperationRules.maximumTitleLength),
                  MapOperationText.codename(assignment.codename) == assignment.codename,
                  TerraMap.isIdentifier(assignment.sector), assignment.deadline.isValid,
                  assignment.created.timeIntervalSinceReferenceDate.isFinite,
                  assignment.cleared?.timeIntervalSinceReferenceDate.isFinite ?? true,
                  assignment.pin?.isValid ?? true,
                  (1...MapOperationRules.maximumOperations).contains(assignment.operations.count) else { return false }
            let hosts = Set(assignment.operations.filter { $0.under == nil }.map(\.id))
            for operation in assignment.operations {
                guard identifiers.insert(operation.id).inserted, (0..<MapOperationRules.maximumOperations).contains(operation.seq),
                      operation.under.map({ hosts.contains($0) && $0 != operation.id }) ?? true,
                      MapOperationText.isValid(operation.title, limit: MapOperationRules.maximumTitleLength),
                      MapOperationText.isFocusLength(operation.focusSeconds),
                      operation.clearedAt?.timeIntervalSinceReferenceDate.isFinite ?? true,
                      operation.position?.isValid ?? true,
                      operation.checklist.count <= MapOperationRules.maximumChecklistItemsPerOperation,
                      operation.checklist.allSatisfy({
                          MapOperationText.isValid($0.text, limit: MapOperationRules.maximumItemLength)
                              && ($0.at?.timeIntervalSinceReferenceDate.isFinite ?? true)
                      }) else { return false }
            }
            // Stored in order (main line, each host followed by its branch line,
            // `seq` counting up), as every edit leaves it: labels and locks read
            // the array, a drag reads `seq`, so the two must agree.
            guard MapOperationAssignments.normalized(assignment.operations) == assignment.operations else { return false }
        }
        return true
    }
}

/// Text rules for saved titles, codenames and checklist items.
enum MapOperationText {
    /// Trimmed, without control characters (category Cc; format characters such
    /// as the joiner inside emoji stay), cut to `limit` Unicode scalars at a character boundary.
    static func sanitized(_ text: String, limit: Int) -> String {
        var result = "", scalars = 0
        for character in text.trimmingCharacters(in: .whitespacesAndNewlines)
            where !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            let count = character.unicodeScalars.count
            guard scalars + count <= limit else { break }
            result.append(character); scalars += count
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isValid(_ text: String, limit: Int) -> Bool {
        !text.isEmpty && sanitized(text, limit: limit) == text
    }

    /// A codename as the field keeps it (the demo's `cleanCodename`): one word
    /// in one script. Kana present: kana and kanji, up to 10; Hangul: up to 10;
    /// Han only: 2; otherwise ASCII letters and digits, up to 14. Other
    /// characters are dropped. Empty means no codename. The rule runs again on
    /// its own result until nothing changes, so every result is kept as it is
    /// (`MapOperationState.isValid` relies on that): when the cut leaves no
    /// kana, the kanji left follow the Han rule (東京都庁舎展望台見学会へ gives
    /// 東京, where the demo keeps ten kanji). The Windows port repeats this.
    static func codename(_ text: String) -> String {
        var result = codenamePass(text)
        // After the first pass, a pass that changes the text drops scalars, so this ends within a few passes.
        while true {
            let again = codenamePass(result)
            guard again.unicodeScalars.count < result.unicodeScalars.count else { return again }
            result = again
        }
    }

    private static func codenamePass(_ text: String) -> String {
        let scalars = text.precomposedStringWithCanonicalMapping.unicodeScalars
        func within(_ ranges: [ClosedRange<UInt32>]) -> (Unicode.Scalar) -> Bool {
            { scalar in ranges.contains { $0.contains(scalar.value) } }
        }
        let rules = MapOperationRules.self
        let kana = within(rules.codenameKana), han = within(rules.codenameHan), hangul = within(rules.codenameHangul)
        let keeps: (Unicode.Scalar) -> Bool, limit: Int
        if scalars.contains(where: kana) {
            keeps = { kana($0) || han($0) }; limit = rules.codenameKanaHangulLength
        } else if scalars.contains(where: hangul) {
            keeps = hangul; limit = rules.codenameKanaHangulLength
        } else if scalars.contains(where: han) {
            keeps = han; limit = rules.codenameHanLength
        } else {
            keeps = { $0.isASCII && CharacterSet.alphanumerics.contains($0) }; limit = rules.codenameLatinLength
        }
        var result = String.UnicodeScalarView()
        result.append(contentsOf: scalars.lazy.filter(keeps).prefix(limit))
        return String(result)
    }

    /// A length the shared Work Mode picker accepts (`WorkModeDuration`'s whole-second range).
    static func isFocusLength(_ seconds: TimeInterval) -> Bool {
        seconds.isFinite && WorkModeDuration.parse(WorkModeDuration.editText(seconds)) == seconds
    }
}
