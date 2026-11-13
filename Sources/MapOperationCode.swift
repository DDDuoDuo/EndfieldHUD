import Foundation

/// The initial-letter tables behind assignment codes (`Resources/WorldMap/OperationCodes.bin`):
/// one letter per Han character, the romaji initial of each kana, and the
/// Hangul initial and vowel letters. Shared with the Windows port, so a
/// character gets the same initial on both. The file is made by a local
/// generator that is not published; `init(data:)` defines its layout:
/// `magic`, then four tables (Han, kana, Hangul initials, Hangul vowels), each
/// a little-endian UInt32 first scalar, a UInt32 count and that many bytes,
/// one per scalar from the first: an ASCII capital letter, or 0 for none.
struct MapOperationCodeTable {
    static let resourcePath = "WorldMap/OperationCodes.bin"
    static let magic = Data("EHUDOPC1".utf8)
    static let maximumBytes = 64 * 1024
    /// Hangul syllables: initial = index / 588, vowel = index % 588 / 28.
    static let hangulFirst: UInt32 = 0xAC00, hangulLast: UInt32 = 0xD7A3
    /// The Han block the table covers (the generator's `hanFirst` and `hanLast`)
    /// and the hiragana and katakana blocks that mark a Japanese title.
    static let hanScalars: ClosedRange<UInt32> = 0x3400...0x9FFF
    static let kanaScalars: ClosedRange<UInt32> = 0x3040...0x30FF
    private static let hangulInitialSpan: UInt32 = 588, hangulVowelSpan: UInt32 = 28
    private static let hangulInitialCount = 19, hangulVowelCount = 21
    /// Katakana is read as the hiragana 0x60 below it.
    private static let katakanaFirst: UInt32 = 0x30A1, katakanaLast: UInt32 = 0x30F6, katakanaOffset: UInt32 = 0x60

    private let han: Table, kana: Table
    private let hangulInitials: [UInt8], hangulVowels: [UInt8]

    private struct Table {
        let first: UInt32
        let letters: [UInt8]
        func letter(_ value: UInt32) -> UInt8 {
            guard value >= first, value - first < UInt32(letters.count) else { return 0 }
            return letters[Int(value - first)]
        }
    }

    static func load() throws -> MapOperationCodeTable {
        try MapOperationCodeTable(data: WorldMapBinaryReader.bundledData(resourcePath, bytes: magic.count...maximumBytes))
    }

    init(data: Data) throws {
        let invalid = WorldMapResourceError.invalidData
        guard (Self.magic.count...Self.maximumBytes).contains(data.count), data.prefix(Self.magic.count) == Self.magic else { throw invalid }
        var reader = WorldMapBinaryReader(data: data, offset: Self.magic.count, failure: invalid)
        func table() throws -> Table {
            let first = try reader.uint32(), count = Int(try reader.uint32())
            guard count <= Self.maximumBytes, UInt64(first) + UInt64(count) <= 0x10000 else { throw invalid }
            let letters = try reader.bytes(count)
            guard letters.allSatisfy({ $0 == 0 || MapOperationCode.isLetter(UInt32($0)) }) else { throw invalid }
            return Table(first: first, letters: letters)
        }
        han = try table()
        kana = try table()
        let initials = try table(), vowels = try table()
        guard initials.first == 0, vowels.first == 0, initials.letters.count == Self.hangulInitialCount,
              vowels.letters.count == Self.hangulVowelCount, reader.offset == data.count else { throw invalid }
        hangulInitials = initials.letters
        hangulVowels = vowels.letters
    }

    /// The romanised initial of one character, or nil when it has none
    /// (punctuation, digits, small kana, an unread Han character).
    func initial(of character: Character) -> Character? {
        guard let scalar = character.unicodeScalars.first else { return nil }
        let value = scalar.value
        var letter: UInt8 = 0
        if Self.hangulFirst...Self.hangulLast ~= value {
            let index = value - Self.hangulFirst
            letter = hangulInitials[Int(index / Self.hangulInitialSpan)]
            if letter == 0 { letter = hangulVowels[Int(index % Self.hangulInitialSpan / Self.hangulVowelSpan)] }
        } else if Self.katakanaFirst...Self.katakanaLast ~= value {
            letter = kana.letter(value - Self.katakanaOffset)
        } else if kana.letter(value) != 0 {
            letter = kana.letter(value)
        } else if han.letter(value) != 0 {
            letter = han.letter(value)
        } else if !MapOperationCode.isCJK(scalar) {
            // Latin letters, with diacritics and full width folded (É and Ｅ give E).
            // The demo drops such initials instead; Windows folds as here.
            let folded = String(character).folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil).uppercased()
            if let first = folded.unicodeScalars.first, MapOperationCode.isLetter(first.value) { letter = UInt8(first.value) }
        }
        return letter == 0 ? nil : Character(Unicode.Scalar(letter))
    }
}

/// Two-letter assignment codes: the initials of the title's first two words.
/// Chinese, Japanese and Korean words come from the platform's word breaker
/// (`CFStringTokenizer` here), so the code of such a title depends on the
/// platform. ICU, which the demo's `Intl.Segmenter` uses and the Windows port
/// is planned on, splits ordinary Japanese titles differently in both
/// directions: this breaker cuts kanji compounds smaller and keeps kana words
/// whole, ICU does the opposite. Mac against the demo: 日本語の勉強 RY against
/// RN, 東京タワー見学 DT against DJ, 大学院の研究 DY against DN, がっこう GK
/// against GX, ゆうびんきょく YK against YB. Chinese and Korean titles have not
/// been compared. The per-character tables are shared, so only the word split
/// differs. The code is stored when the assignment is created and never
/// recomputed, so a save reads the same on both platforms. One rule on top, which
/// the Windows port repeats: a run of Latin letters and digits is one word of
/// its own, across the tokenizer's splits (Q3 报告 gives QB, 1월 계획 gives WX).
/// On a Latin title a word whose first character has no initial is skipped, as
/// in the demo (3D printer setup gives PS). On a CJK title only the first two
/// words count, each by its first character that has an initial, so a word
/// without any still uses up one of the two. A single word gives its first two
/// syllables (旅行 gives LX); short codes are padded with X.
enum MapOperationCode {
    /// The code letters, A to Z.
    static func isLetter(_ value: UInt32) -> Bool { (0x41...0x5A).contains(value) }

    /// A stored code: `MapOperationRules.codeLength` letters.
    static func isValid(_ code: String) -> Bool {
        code.unicodeScalars.count == MapOperationRules.codeLength && code.unicodeScalars.allSatisfy { isLetter($0.value) }
    }

    static func make(title: String, table: MapOperationCodeTable) -> String {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let scalars = text.unicodeScalars
        var initials: [Character] = []
        if !scalars.contains(where: isCJK) {
            for word in text.split(whereSeparator: { $0.isWhitespace }) {
                if let first = word.first, let letter = table.initial(of: first) { initials.append(letter) }
            }
        } else {
            let language = scalars.contains(where: isKana) ? "ja" : scalars.contains(where: isHangul) ? "ko" : "zh"
            var words = self.words(text, language: language)
            if words.count < 2 {
                words = (words.first ?? text).filter { table.initial(of: $0) != nil }.map { String($0) }
            }
            for word in words.prefix(MapOperationRules.codeLength) {
                if let letter = word.lazy.compactMap(table.initial(of:)).first { initials.append(letter) }
            }
        }
        let code = String(initials.prefix(MapOperationRules.codeLength))
        return code + String(repeating: MapOperationRules.codePadding, count: MapOperationRules.codeLength - code.count)
    }

    static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        isKana(scalar) || MapOperationCodeTable.hanScalars.contains(scalar.value) || isHangul(scalar)
    }

    private static func isKana(_ scalar: Unicode.Scalar) -> Bool { MapOperationCodeTable.kanaScalars.contains(scalar.value) }
    private static func isHangul(_ scalar: Unicode.Scalar) -> Bool {
        (MapOperationCodeTable.hangulFirst...MapOperationCodeTable.hangulLast).contains(scalar.value)
    }

    /// Word tokens with at least one letter or digit, in order. Each token is
    /// cut where Chinese, Japanese or Korean text meets other characters, and
    /// touching runs of other letters and digits join into one word.
    private static func words(_ text: String, language: String) -> [String] {
        let string = text as NSString
        guard let tokenizer = CFStringTokenizerCreate(nil, string, CFRange(location: 0, length: string.length),
                                                      kCFStringTokenizerUnitWord, Locale(identifier: language) as CFLocale) else { return [] }
        // UTF-16 units: every CJK scalar here is in the BMP, and surrogate halves count as other characters.
        func cjk(_ unit: unichar) -> Bool { Unicode.Scalar(unit).map(isCJK) ?? false }
        func alphanumeric(_ scalar: Unicode.Scalar) -> Bool { CharacterSet.alphanumerics.contains(scalar) }
        var runs: [(text: String, end: Int, joins: Bool)] = []
        while CFStringTokenizerAdvanceToNextToken(tokenizer).rawValue != 0 {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            var start = range.location
            let end = range.location + range.length
            while start < end {
                let kind = cjk(string.character(at: start))
                var stop = start + 1
                while stop < end, cjk(string.character(at: stop)) == kind { stop += 1 }
                let run = string.substring(with: NSRange(location: start, length: stop - start))
                let joins = !kind && run.unicodeScalars.allSatisfy(alphanumeric)
                if joins, let last = runs.last, last.joins, last.end == start {
                    runs[runs.count - 1] = (last.text + run, stop, true)
                } else {
                    runs.append((run, stop, joins))
                }
                start = stop
            }
        }
        return runs.map(\.text).filter { $0.unicodeScalars.contains(where: alphanumeric) }
    }
}
