import CoreText
import CoreGraphics
import Foundation
import Metal
import simd

/// The briefing's words, captured on the main thread at DEPLOY (C.4): the
/// fixed words in the UI language, the operation's code, the assignment's
/// codename and title (the redacted word under Recording mode), the focus
/// length as Work Mode shows it, and the language the text is shaped in.
/// No `L10n` call or Theme read happens on the worker.
struct MapOperationBriefingWords {
    var operation = ""
    var focusTime = ""
    var code = ""
    var codename = ""
    var title = ""
    /// The time at DEPLOY (`WorkModeCanvas.timeText`): its length sizes the digits' plane (D89).
    var time = ""
    /// A Chinese UI splits the title's words left and right when there is no codename (the demo's `deploy`).
    var chinese = false
    /// Recording mode (D85): the codename is the redacted word, always stacked; no tag text.
    var redacted = false
    var language = HUDTextLanguage.simplifiedChinese

    var isEmpty: Bool { operation.isEmpty }
}

/// The briefing's text, worked out on the worker with the scene (C.1): the
/// glyph atlas, the title card and its fit, FOCUS TIME's spot, each task's
/// placement, and the marks' words. `frame(at:time:timeline:)` composes a
/// frame's text on the render queue from glyph indices (no strings are
/// built per frame).
final class MapOperationBriefingScript {
    typealias M = MapOperationMetric.Briefing
    typealias D = MapOperationDuration.Briefing
    typealias P = MapOperationPalette.Briefing
    typealias Shaders = MapOperationBriefingShaders

    /// The atlas's type faces: the title (at its own device size), world
    /// text and the label (black and bold), the digits, and the frame numbers.
    enum Face: Int, CaseIterable {
        case title, world, label, digits, light
        var weight: HUDFontWeight {
            switch self {
            case .title, .world, .digits: return .black
            case .label: return .bold
            case .light: return .light
            }
        }
    }
    /// One glyph in the atlas: its picture (uv, top row first), its quad
    /// around the pen at the baseline (em, y down) and its advance (em).
    struct Glyph { let uv: SIMD4<Float>; let quad: SIMD4<Float>; let advance: Float }
    /// A line of text: per character its glyph (-1 for a space), the centre
    /// of its advance (em, from the line's start) and the line's width.
    struct Run {
        let face: Face
        let glyphs: [Int32]
        let centres: [Float]
        let width: Float
        let han: Bool
    }
    struct TitleLine { var run: Run; var size: Double; var latin: Bool; var x: Double; var y: Double }
    /// FOCUS TIME's plane: origin, its axes (east of the camera, toward it),
    /// the type size, the ground under it, dark digits over the model.
    struct Timer { let origin: SIMD3<Double>; let across: SIMD2<Double>; let toward: SIMD2<Double>; let size: Double; let ground: Double; let dark: Bool }
    enum Align { case left, centre, right }
    /// A task's text in the scene: lying on the ground or standing on it.
    struct Placement {
        let origin: SIMD3<Double>, across: SIMD3<Double>, down: SIMD3<Double>
        let align: Align, standing: Bool, size: Double
        let lines: [Run]
        let direction: Double, distance: Double
        /// Its box on screen from its shot's camera, and the site's (demo px).
        let box: CGRect, site: CGRect
    }

    let wide: MapOperationBriefingCamera
    let title: [TitleLine]
    /// The title's boxes in the opening view (demo px), kept clear by FOCUS TIME.
    let titleBoxes: [CGRect]
    /// How much of the title the tile covers in the opening view, and the pull-back used.
    let titleCover: Double, pullBack: Double
    let code: Run?
    let label: Run?
    let timer: Timer?
    /// Per shot: FOCUS TIME would block its view (it fades out for that shot).
    let timerBlocks: [Bool]
    let placements: [Placement]
    /// Per shot: its tag's short text (none under Recording mode), its number, the frame's number and micro codes.
    let shorts: [Run?]
    let numbers: [Run], frameNumbers: [Run]
    let micro: (radius: Run, mark: Run)?
    let glyphs: [Glyph]
    private let pools: [Face: (latin: [Int32], han: [Int32])]
    private let digits: [Character: Int32]
    private let sites: [(centre: SIMD2<Double>, radius: Double, base: Double, top: Double)]
    private let size: Double
    private let colours: Colours
    /// The atlas's side (R8, square). Its pixels come with the script from
    /// `make` once, for the scene's upload; the script does not keep them.
    let atlasSide: Int
    /// The world text's em, and the sides tried (the harness reports them).
    let worldEm: CGFloat

    private struct Colours {
        let title, code, darkDigits, lightDigits, shadowDark, shadowLight, labelDark, labelLight: UInt32
        let stick, glow, tip, frame, frameText, plate, numberBox, numberText, shortText, connector, lying, standing: UInt32
    }

    // MARK: Building (worker)

    /// The script for `layout` with its atlas's pixels (R8, top row first,
    /// `atlasSide` a side), which the builder uploads and lets go; nil
    /// without words, when its glyphs pass the atlas's limit, or once
    /// `isCancelled` (asked after the title's fit, the timer's spot and each
    /// task's placement).
    static func make(_ layout: MapOperationBriefingLayout, input: MapOperationBriefingInput,
                     isCancelled: () -> Bool = { false }) -> (script: MapOperationBriefingScript, atlas: [UInt8])? {
        let words = input.words
        guard !words.isEmpty else { return nil }
        let ppd = CGFloat(input.side) / MapOperationMetric.demoDisc
        let lines = titleLines(words)
        let titleEm = max(1, (CGFloat(lines.map(\.size).max() ?? M.titleCJKCap) * ppd).rounded())
        for worldEm in M.worldEms {
            let type = Typesetter(language: words.language, ems: [.title: titleEm, .world: worldEm, .label: worldEm, .digits: M.digitEm, .light: worldEm])
            var atlas: [UInt8] = []
            if let script = MapOperationBriefingScript(layout, input: input, lines: lines, type: type, worldEm: worldEm, atlas: &atlas,
                                                       isCancelled: isCancelled) {
                return (script, atlas)
            }
            guard !isCancelled() else { return nil }
        }
        return nil
    }

    private init?(_ layout: MapOperationBriefingLayout, input: MapOperationBriefingInput, lines: [(text: String, size: Double, latin: Bool, x: Double, y: Double)],
                  type: Typesetter, worldEm: CGFloat, atlas: inout [UInt8], isCancelled: () -> Bool) {
        let words = input.words, tile = layout.tile
        self.worldEm = worldEm
        size = tile.size
        sites = layout.shots.map { ($0.centre, $0.radius, $0.base, $0.top) }
        // The title: OPERATION over the codename, or a Han codename split left and right; then it makes room.
        let titleRuns = lines.map { type.run($0.text, .title) }
        let titleWidths = zip(lines, titleRuns).map { Double($1.width) * $0.size * ($0.latin ? M.titleLatinScale : 1) }
        let fit = Self.titleFit(layout, lines: lines, widths: titleWidths, spans: titleRuns.map(Self.characterSpans))
        guard !isCancelled() else { return nil }
        wide = fit.wide
        title = zip(fit.lines, titleRuns).map { TitleLine(run: $1, size: $0.size, latin: $0.latin, x: $0.x, y: $0.y) }
        titleBoxes = fit.boxes
        titleCover = fit.cover
        pullBack = fit.pullBack
        code = words.code.isEmpty ? nil : type.run("[" + words.code + "]", .label)
        label = type.run(words.focusTime, .label)
        timer = Self.timerSpot(layout, wide: wide, avoid: fit.boxes, time: words.time)
        timerBlocks = Self.timerBlocks(layout, timer: timer, wide: wide, time: words.time)
        // The tasks: lying or standing, all round their sites.
        var placed: [Placement] = []
        for (k, shot) in layout.shots.enumerated() {
            guard !isCancelled() else { return nil }
            let lit = MapOperationBriefingTileCover(layout, camera: shot.camera, walls: MapOperationBriefingTileCover.lit)
            placed.append(Self.placement(shot, k: k, tile: tile, lit: lit, earlier: Array(layout.shots[..<k]), previous: placed.last,
                                         offset: Int(layout.textOffset * Double(M.textDirections)), type: type, language: words.language))
        }
        placements = placed
        shorts = layout.shots.map { shot in
            guard !words.redacted else { return nil }
            let text = shot.text.count > M.shortLimit ? String(shot.text.prefix(M.shortKeep)) + "…" : shot.text
            return type.run(text, .label)
        }
        numbers = layout.shots.indices.map { type.run(HUDFormat.pad2($0 + 1), .label) }
        frameNumbers = layout.shots.indices.map { type.run(HUDFormat.pad2($0 + 1), .light) }
        let unit = tile.size * M.unit
        micro = layout.shots.first.map { shot in
            (radius: type.run("\(Int((shot.radius / unit * M.microRadiusScale).rounded()))" + M.microRadiusSuffix, .label), mark: type.run(M.microMark, .label))
        }
        // Every glyph a frame may draw: the texts, the decode pools their faces need (Han text decodes from the Han pool), the digits.
        let pooled = type.pools
        for pool in pooled { _ = type.run(String(pool.han ? M.hanPool : M.latinPool), pool.face) }
        _ = type.run("0123456789:", .digits)
        guard let packed = type.pack() else { return nil }
        glyphs = packed.glyphs
        atlas = packed.pixels
        atlasSide = packed.side
        var pools: [Face: (latin: [Int32], han: [Int32])] = [:]
        for pool in pooled {
            let indices = (pool.han ? M.hanPool : M.latinPool).map { type.index(of: $0, pool.face) }
            if pool.han { pools[pool.face, default: ([], [])].han = indices } else { pools[pool.face, default: ([], [])].latin = indices }
        }
        self.pools = pools
        digits = Dictionary(uniqueKeysWithValues: Array("0123456789:").map { ($0, type.index(of: $0, .digits)) })
        let dark = HUDTheme.dark, colour = input.colour, packedColour = Shaders.packed
        func tint(_ amount: CGFloat, _ alpha: CGFloat = 1) -> UInt32 { packedColour(MapOperationBriefingBuilder.tint(colour, amount, alpha)) }
        colours = Colours(title: packedColour(dark.titleText), code: packedColour(dark.segmentedText),
                          darkDigits: packedColour(HUDColor.microTagBlack), lightDigits: packedColour(dark.titleText),
                          shadowDark: packedColour(HUDColor.black(P.timerShadow.dark)), shadowLight: packedColour(HUDColor.black(P.timerShadow.light)),
                          labelDark: packedColour(HUDTheme.darkened(colour, by: P.labelDark)), labelLight: tint(P.labelLight),
                          stick: tint(P.markerTint, P.markerAlpha), glow: tint(P.markerGlowTint, P.markerGlowAlpha), tip: packedColour(HUDColor.white(1)),
                          frame: packedColour(dark.textOnDark.copy(alpha: P.frameAlpha) ?? dark.textOnDark), frameText: packedColour(HUDColor.microTagText),
                          plate: packedColour(HUDColor.nearBlack.copy(alpha: P.plateAlpha) ?? HUDColor.nearBlack), numberBox: tint(P.tagTint),
                          numberText: packedColour(HUDColor.nearBlack), shortText: packedColour(dark.textOnDark),
                          connector: packedColour(dark.textOnDark.copy(alpha: P.connectorAlpha) ?? dark.textOnDark),
                          lying: packedColour(HUDColor.charcoal.copy(alpha: P.lyingAlpha) ?? HUDColor.charcoal), standing: packedColour(dark.titleText))
    }

    // MARK: The title (the demo's `deploy` and `titleFit`)

    static func scalars(_ text: String, in range: ClosedRange<UInt32>) -> Bool { text.unicodeScalars.contains { range.contains($0.value) } }
    static func isHan(_ text: String) -> Bool { scalars(text, in: MapOperationCodeTable.hanScalars) }
    /// No kana, Han or Hangul: the title's Latin rule (narrow type, its own cap).
    static func isLatin(_ text: String) -> Bool {
        !isHan(text) && !scalars(text, in: MapOperationCodeTable.kanaScalars)
            && !scalars(text, in: MapOperationCodeTable.hangulFirst...MapOperationCodeTable.hangulLast)
    }

    /// OPERATION over the codename (or the title's first word), upper-cased;
    /// a Han codename (no kana) split left and right of the tile, read left
    /// to right; a Chinese UI without a codename splits the title's words,
    /// or a Han title without spaces by its characters (a single other word
    /// stays under OPERATION). The redacted word is always stacked (D85).
    /// Sizes by the demo's rule.
    static func titleLines(_ words: MapOperationBriefingWords) -> [(text: String, size: Double, latin: Bool, x: Double, y: Double)] {
        let name = words.codename.trimmingCharacters(in: .whitespacesAndNewlines)
        func hanOnly(_ text: String) -> Bool { isHan(text) && !scalars(text, in: MapOperationCodeTable.kanaScalars) }
        /// Read left to right: the first half (the longer one when odd) on the left.
        func halves(_ items: [String], joined separator: String) -> (String, String)? {
            guard items.count > 1 else { return nil }
            let k = (items.count + 1) / 2
            return (items[..<k].joined(separator: separator), items[k...].joined(separator: separator))
        }
        var split: (String, String)?
        if !words.redacted && hanOnly(name) {
            split = halves(name.map(String.init), joined: "")
        } else if !words.redacted && name.isEmpty && words.chinese {
            let title = words.title.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            split = halves(title.split(whereSeparator: \.isWhitespace).map(String.init), joined: " ")
                ?? (hanOnly(title) ? halves(title.map(String.init), joined: "") : nil)
        }
        let left: String, right: String
        if let split {
            (left, right) = split
        } else {
            left = words.operation
            right = (name.isEmpty ? words.title.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "" : name).uppercased()
        }
        let side = split != nil, centre = M.centre
        func size(_ text: String, _ width: Double) -> Double {
            let count = Double(max(1, text.count))
            return isLatin(text) ? min(M.titleLatinCap, width / max(1, count * M.titleLatinAdvance)) : min(M.titleCJKCap, width / count)
        }
        let f1 = size(left, side ? M.titleWidths.split : M.titleWidths.operation), f2 = size(right, side ? M.titleWidths.split : M.titleWidths.codename)
        let lines: [(text: String, size: Double, latin: Bool, x: Double, y: Double)]
        if side {
            let fs = min(f1, f2), y = Double(centre.y) + fs * M.titleSplitBaseline
            lines = [(left, fs, isLatin(left), Double(centre.x) - M.titleSplit, y), (right, fs, isLatin(right), Double(centre.x) + M.titleSplit, y)]
        } else {
            let gap = M.titleGap
            lines = [(left, f1, isLatin(left), Double(centre.x), Double(centre.y) - f2 * gap.share - gap.margin),
                     (right, f2, isLatin(right), Double(centre.x), Double(centre.y) + f2 * (1 - gap.share) + gap.margin)]
        }
        return lines.filter { !$0.text.isEmpty }
    }

    /// A title line's box on the canvas (demo px).
    static func box(x: Double, y: Double, size: Double, latin: Bool, width: Double) -> CGRect {
        let top = size * (latin ? M.titleTop.latin : M.titleTop.cjk)
        return CGRect(x: x - width / 2, y: y - top, width: width, height: top + size * M.titleFoot)
    }

    /// Each character's stretch of its line, from its run's advance centres,
    /// as shares of the line's width (a space has none).
    static func characterSpans(_ run: Run) -> [ClosedRange<Double>] {
        guard run.width > 0 else { return [] }
        var spans: [ClosedRange<Double>] = [], start = 0.0
        for (glyph, centre) in zip(run.glyphs, run.centres) {
            let end = 2 * Double(centre) - start
            if glyph >= 0 { spans.append(start / Double(run.width)...end / Double(run.width)) }
            start = end
        }
        return spans
    }

    /// How much of `rect` the tile's `cover` hides, sampled on `samples`:
    /// the share of all samples, and of the most hidden inner sample row or
    /// column (the outer ones lie on the box's edges: a cover that only
    /// grazes a character's top, foot or sides takes no stroke).
    static func covered(_ rect: CGRect, by cover: MapOperationBriefingTileCover, samples: (across: Int, down: Int)) -> (share: Double, band: Double) {
        var rows = [Int](repeating: 0, count: samples.down + 1), columns = [Int](repeating: 0, count: samples.across + 1)
        for a in 0...samples.across { for c in 0...samples.down {
            let p = CGPoint(x: rect.minX + rect.width * CGFloat(a) / CGFloat(samples.across), y: rect.minY + rect.height * CGFloat(c) / CGFloat(samples.down))
            if cover.covers(p) { rows[c] += 1; columns[a] += 1 }
        } }
        let row = Double(rows.dropFirst().dropLast().max() ?? 0) / Double(samples.across + 1)
        let column = Double(columns.dropFirst().dropLast().max() ?? 0) / Double(samples.down + 1)
        return (Double(rows.reduce(0, +)) / Double((samples.across + 1) * (samples.down + 1)), max(row, column))
    }

    /// How much of the title (its lines' `boxes`) the tile's `cover` hides:
    /// the most covered line (sampled on `titleSamples`), and the most covered
    /// character of any line and its most covered band (its own stretch,
    /// sampled on `titleGlyphSamples`).
    static func titleCovers(_ cover: MapOperationBriefingTileCover, boxes: [CGRect], spans: [[ClosedRange<Double>]]) -> (line: Double, character: Double, band: Double) {
        var line = 0.0, character = 0.0, band = 0.0
        for (b, spans) in zip(boxes, spans) {
            line = max(line, covered(b, by: cover, samples: M.titleSamples).share)
            for span in spans {
                let slice = CGRect(x: b.minX + b.width * CGFloat(span.lowerBound), y: b.minY, width: b.width * CGFloat(span.upperBound - span.lowerBound), height: b.height)
                let hidden = covered(slice, by: cover, samples: M.titleGlyphSamples)
                character = max(character, hidden.share); band = max(band, hidden.band)
            }
        }
        return (line, character, band)
    }

    /// Whether the title card is on screen at `t`: from the start through the
    /// opening orbit, fading over its last `titleFade` (the opening's end
    /// itself counts, as the fit judges it).
    static func titleShows(at t: TimeInterval) -> Bool { t <= D.opening }

    /// The moments the title is judged at: every `titleJudgeStep` from its
    /// first line, and the opening's end, as the opening orbit turns (the
    /// whole time it shows).
    static func titleCameras(_ wide: MapOperationBriefingCamera) -> [MapOperationBriefingCamera] {
        (Array(stride(from: D.titleLineDelay, to: D.opening, by: D.titleJudgeStep)) + [D.opening]).map { t in
            var camera = wide
            camera.yaw += M.openingYaw * t / D.opening
            return camera
        }
    }

    /// While the title shows, the tile may cover at most a quarter of each
    /// line (a short codename line is never half hidden behind a clear
    /// OPERATION) and at most `titleGlyphCoverLimit` of any one character,
    /// nor `titleGlyphBandLimit` of any one inner sample row or column of it
    /// (no letter loses a stroke): it makes room first (the halves move apart,
    /// or the lines spread, each while it stays inside the disc and above the
    /// HUD's plates, so the codename may go on down after OPERATION stops), then the wide
    /// camera pulls back, at most `titlePullBacks.last` times; at the cap the
    /// least covered fit wins. The cover reported is the most covered line's.
    static func titleFit(_ layout: MapOperationBriefingLayout, lines: [(text: String, size: Double, latin: Bool, x: Double, y: Double)], widths: [Double],
                         spans: [[ClosedRange<Double>]])
        -> (wide: MapOperationBriefingCamera, lines: [(text: String, size: Double, latin: Bool, x: Double, y: Double)], boxes: [CGRect], cover: Double, pullBack: Double) {
        typealias Line = (text: String, size: Double, latin: Bool, x: Double, y: Double)
        let side = lines.count == 2 && lines[0].y == lines[1].y, centre = Double(M.centre.x)
        let disc = Double(MapOperationMetric.demoDisc) / 2
        func moved(_ index: Int, _ spread: Double) -> Line? {
            var line = lines[index]
            if side {
                guard spread <= M.titleSplitSpreadLimit else { return nil }
                line.x = centre + (line.x < centre ? -1 : 1) * (M.titleSplit + M.titleSplitStep * spread)
            } else { line.y += (index > 0 ? 1 : -1) * M.titleSpreadStep * spread }
            guard spread > 0 else { return line }
            // A line that moved stays inside the disc and above the HUD's plates.
            let b = box(x: line.x, y: line.y, size: line.size, latin: line.latin, width: widths[index])
            let inside = [CGPoint(x: b.minX, y: b.minY), CGPoint(x: b.maxX, y: b.minY), CGPoint(x: b.minX, y: b.maxY), CGPoint(x: b.maxX, y: b.maxY)]
                .allSatisfy { hypot(Double($0.x) - disc, Double($0.y) - disc) <= disc }
            return inside && Double(b.maxY) <= M.timerViewBottom ? line : nil
        }
        // Each line moves as far as the spread asks while it may (the halves,
        // or OPERATION, stop at the disc; the codename may go on down).
        let limits = lines.indices.map { index in M.titleSpreads.last { moved(index, $0) != nil } ?? 0 }
        // A fit is judged by its line share, its character share and its
        // character band, each against its own limit (1 = at the limit), at its
        // most covered moment: it passes when none is past 1. Fits that fail
        // are ranked by the sum (a band hidden whole reads the same however
        // much more of the character goes, so the worst alone cannot rank them).
        var best: (total: Double, cover: Double, pullBack: Double, lines: [Line])?
        search: for pullBack in M.titlePullBacks {
            var camera = layout.wide
            camera.distance *= pullBack
            let covers = titleCameras(camera).map { MapOperationBriefingTileCover(layout, camera: $0) }
            for spread in M.titleSpreads {
                let candidate = lines.indices.compactMap { moved($0, min(spread, limits[$0])) }
                let boxes = candidate.enumerated().map { index, line in box(x: line.x, y: line.y, size: line.size, latin: line.latin, width: widths[index]) }
                var share = 0.0, glyph = 0.0, band = 0.0
                var ratios: [Double] { [share / M.titleCoverLimit, glyph / M.titleGlyphCoverLimit, band / M.titleGlyphBandLimit] }
                for cover in covers {
                    let hidden = titleCovers(cover, boxes: boxes, spans: spans)
                    share = max(share, hidden.line); glyph = max(glyph, hidden.character); band = max(band, hidden.band)
                    // A fit that already fails and can no longer beat the best so far needs no more moments.
                    if let best, ratios.contains(where: { $0 > 1 }), ratios.reduce(0, +) >= best.total - M.titleCoverGain / M.titleCoverLimit { break }
                }
                let total = ratios.reduce(0, +)
                if ratios.allSatisfy({ $0 <= 1 }) { best = (total, share, pullBack, candidate); break search }
                if best == nil || total < best!.total - M.titleCoverGain / M.titleCoverLimit { best = (total, share, pullBack, candidate) }
            }
        }
        let chosen = best.map { (cover: $0.cover, pullBack: $0.pullBack, lines: $0.lines) } ?? (cover: 0, pullBack: 1, lines: lines)
        var wide = layout.wide
        wide.distance *= chosen.pullBack
        let boxes = chosen.lines.enumerated().map { index, line in
            box(x: line.x, y: line.y, size: line.size, latin: line.latin, width: widths[index]).insetBy(dx: -M.titleClear, dy: -M.titleClear)
        }
        return (wide, chosen.lines, boxes, chosen.cover, chosen.pullBack)
    }

    // MARK: FOCUS TIME's spot (the demo's `timerSpot`)

    /// The digits' width in sizes for `time` (a colon is narrower; D89: a
    /// focus of 100 minutes has three minute digits).
    static func timerWidth(_ time: String) -> Double {
        time.reduce(0) { $0 + ($1 == ":" ? M.timerAdvance * M.timerColon : M.timerAdvance) }
    }

    /// Whether a point on screen lies outside FOCUS TIME's view: past
    /// `timerViewRadius` from the centre or below `timerViewBottom`.
    static func outsideTimerView(_ p: CGPoint) -> Bool {
        hypot(Double(p.x - M.centre.x), Double(p.y - M.centre.y)) > M.timerViewRadius || Double(p.y) > M.timerViewBottom
    }

    /// Where FOCUS TIME's shadow falls from a point `drop` above the ground:
    /// along the light, down onto the ground.
    static func timerShadowOffset(drop: Double) -> SIMD3<Double> {
        let light = MapOperationBriefingBuilder.light
        return SIMD3(-light.x / light.z * drop, -light.y / light.z * drop, -drop)
    }

    /// How strong FOCUS TIME's shadow is: whole while its plane hovers at
    /// most `timerDropLimit` of the size over the surface under it, fading
    /// out over `timerShadowFade` further up (a shadow cast from higher up
    /// is softer, so it never reads as a second time on the ground).
    static func timerShadowStrength(_ timer: Timer) -> Double {
        1 - clamp(((timer.origin.z - timer.ground) / timer.size - M.timerDropLimit) / M.timerShadowFade)
    }

    /// The flat plane FOCUS TIME hovers on, scored at the moments it shows
    /// in the opening (once its digits have slid in, and the opening's end)
    /// and in the overview (once the camera has arrived, and the end):
    /// inside the view and above the HUD's plates, clear of the title while
    /// it shows (its shadow too, where the tile does not hide the title), on
    /// the lit model where possible; lifted over the model's surface and any
    /// building under it, and low over that surface where possible (past
    /// `timerDropLimit` its shadow lies far off: `timerScores.drop`). Its digits are dark only when they lie on the lit model at
    /// every moment (but `timerDarkMisses` samples), light when they lie off
    /// it at every moment; a spot that is neither scores `timerScores.mixed`.
    static func timerSpot(_ layout: MapOperationBriefingLayout, wide: MapOperationBriefingCamera, avoid: [CGRect], time: String) -> Timer? {
        let tile = layout.tile, s = tile.size, view = wide.view
        let timeline = MapOperationBriefingTimeline(wide: wide, shots: layout.shots.map(\.camera))
        let moments = [D.timerIn + D.timerSlide, D.opening, timeline.overview + D.overviewMove, timeline.end]
        // Per moment: its camera, the lit model under it and, while the title shows, the whole tile (which hides the title).
        let views = moments.map { t -> (camera: MapOperationBriefingProjection, lit: MapOperationBriefingTileCover, title: MapOperationBriefingTileCover?) in
            let camera = timeline.camera(at: t)
            return (camera.projection, MapOperationBriefingTileCover(layout, camera: camera, walls: MapOperationBriefingTileCover.lit),
                    titleShows(at: t) ? MapOperationBriefingTileCover(layout, camera: camera) : nil)
        }
        let right = simd_normalize(SIMD2(Double(view.right.x), Double(view.right.y)))
        let flat = SIMD2(Double(view.forward.x), Double(view.forward.y))
        let back = simd_length(flat) > 0 ? -simd_normalize(flat) : SIMD2(0, 1)
        /// The model's surface at `p`, nil over the floor.
        func ground(_ p: SIMD2<Double>) -> Double? {
            let i = Int(((p.x - tile.origin.x) / tile.step).rounded()), j = Int(((p.y - tile.origin.y) / tile.step).rounded())
            guard i >= 0, j >= 0, i < tile.columns, j < tile.rows, tile.inside[j * tile.columns + i] else { return nil }
            return tile.height(p)
        }
        let scores = M.timerScores
        let samples = (M.timerView.across + 1) * (M.timerView.down + 1)
        var best: (score: Int, timer: Timer)?
        for attempt in 0..<M.timerTries {
            let fs = s * M.timerSize * pow(M.timerShrink, Double(attempt)), w = fs * timerWidth(time)
            for b in M.timerAcross { for a in M.timerAlong {
                let o = tile.centre + right * s * a + back * s * b
                // The model's surface under the plane (the floor where none of it is): its highest point and its average.
                var top = -Double.greatestFiniteMagnitude, sum = 0.0, n = 0.0
                for iu in 0...M.timerGround.across { for iv in 0...M.timerGround.down {
                    let u = w * Double(iu) / Double(M.timerGround.across)
                    let v = -fs * M.timerTop + fs * (M.timerTop + M.timerFoot) * Double(iv) / Double(M.timerGround.down)
                    guard let h = ground(o + right * u + back * v) else { continue }
                    top = max(top, h); sum += h; n += 1
                } }
                if n == 0 { top = tile.floor; sum = tile.floor; n = 1 }
                // Above any building under it: a site whose ground reaches the plane's footprint (widened by `timerBuildingReach` of the size).
                let reach = fs * M.timerBuildingReach, foot = (min: -fs * M.timerTop - reach, max: fs * M.timerFoot + reach)
                var z = top + s * M.timerLift
                for site in layout.shots {
                    let d = site.centre - o, u = simd_dot(d, right), v = simd_dot(d, back)
                    let gap = hypot(max(0, -reach - u, u - w - reach), max(0, foot.min - v, v - foot.max))
                    if gap < site.radius { z = max(z, site.base + site.top + s * M.timerBuildingLift) }
                }
                // The shadow lies on that surface under the light (`timerShadowOffset`, as `composeTimer` draws it).
                let groundBelow = sum / n, offset = Self.timerShadowOffset(drop: z - groundBelow), shadowShift = SIMD2(offset.x, offset.y)
                var score = attempt * scores.tryStep, onModel: [Int] = []
                // A plane high over the surface under it (over a building) casts its shadow far from its digits.
                let excess = (z - groundBelow) / fs - M.timerDropLimit
                if excess > 0 { score += Int((excess / M.timerDropStep).rounded(.up)) * scores.drop }
                for (camera, lit, title) in views {
                    var on = 0
                    for iu in 0...M.timerView.across { for iv in 0...M.timerView.down {
                        let u = w * Double(iu) / Double(M.timerView.across)
                        let v = -fs * M.timerTop + fs * (M.timerTop + M.timerFoot) * Double(iv) / Double(M.timerView.down)
                        let q = o + right * u + back * v
                        guard let p = camera.project(SIMD3(q.x, q.y, z)) else { score += scores.unseen; continue }
                        let over = lit.covers(p)
                        if over { on += 1 }
                        if Self.outsideTimerView(p) { score += scores.outside }
                        else if title != nil && avoid.contains(where: { $0.contains(p) }) { score += scores.onTitle }
                        else if !over { score += scores.offTile }
                    } }
                    onModel.append(on)
                    // The title shows through the floor, so the shadow may lie over it only where the tile hides it.
                    guard let whole = title else { continue }
                    for iu in 0...M.timerShadowView.across { for iv in 0...M.timerShadowView.down {
                        let u = w * Double(iu) / Double(M.timerShadowView.across)
                        let v = -fs * M.timerTop + fs * (M.timerTop + M.timerFoot) * Double(iv) / Double(M.timerShadowView.down)
                        let q = o + right * u + back * v + shadowShift
                        if let shadow = camera.project(SIMD3(q.x, q.y, groundBelow)), avoid.contains(where: { $0.contains(shadow) }),
                           !whole.covers(shadow) { score += scores.shadowOnTitle }
                    } }
                }
                // Dark digits vanish over the floor and light ones over the model: one or the other at every moment.
                // A spot partly on the model (only where no spot is wholly on or off it) takes the colour of most of it.
                let onModelAlways = onModel.allSatisfy { samples - $0 <= M.timerDarkMisses }, overFloor = onModel.allSatisfy { $0 <= M.timerDarkMisses }
                let mixed = !onModelAlways && !overFloor
                if mixed { score += scores.mixed }
                let dark = onModelAlways || (mixed && 2 * onModel.reduce(0, +) > samples * onModel.count)
                let timer = Timer(origin: SIMD3(o.x, o.y, z), across: right, toward: back, size: fs, ground: groundBelow, dark: dark)
                if best == nil || score < best!.score { best = (score, timer) }
                if score == attempt * scores.tryStep { return timer }
            } }
        }
        return best?.timer
    }

    /// Per shot, whether FOCUS TIME would block its view, seen from the
    /// shot's camera when it arrives and when it has drifted to its end: the
    /// digits' plane or their shadow meets the site's box (with its tag and
    /// frame number), or the plane reaches past `timerViewRadius` or below
    /// `timerViewBottom`. The spot is chosen for the opening and the overview,
    /// so a close shot may come right up to it; it fades out for such a shot.
    static func timerBlocks(_ layout: MapOperationBriefingLayout, timer: Timer?, wide: MapOperationBriefingCamera, time: String) -> [Bool] {
        guard let timer else { return layout.shots.map { _ in false } }
        let timeline = MapOperationBriefingTimeline(wide: wide, shots: layout.shots.map(\.camera))
        let w = timer.size * timerWidth(time), top = -timer.size * M.timerTop, foot = timer.size * M.timerFoot
        let across = SIMD3(timer.across.x, timer.across.y, 0), toward = SIMD3(timer.toward.x, timer.toward.y, 0)
        let plane = [(0.0, top), (w, top), (w, foot), (0.0, foot)].map { timer.origin + across * $0.0 + toward * $0.1 }
        // The shadow on the ground under the light (`timerShadowOffset`, as `composeTimer` draws it once slid in).
        let offset = timerShadowOffset(drop: timer.origin.z - timer.ground), shadow = plane.map { $0 + offset }
        return layout.shots.indices.map { k in
            [timeline.shots[k], timeline.settled(k)].contains { camera in
                let projection = camera.projection, site = siteBox(layout.shots[k], camera: camera, tile: layout.tile)
                let seen = plane.compactMap(projection.project), shade = shadow.compactMap(projection.project)
                guard seen.count == plane.count else { return true }
                return seen.contains(where: outsideTimerView) || !site.isNull && (meets(seen, site) || shade.count == shadow.count && meets(shade, site))
            }
        }
    }

    /// Whether a convex polygon on screen meets `rect`: no axis (the rect's,
    /// or one across an edge of the polygon) separates them.
    static func meets(_ polygon: [CGPoint], _ rect: CGRect) -> Bool {
        let corners = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        var axes = [CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1)]
        for (i, a) in polygon.enumerated() {
            let b = polygon[(i + 1) % polygon.count]
            axes.append(CGPoint(x: a.y - b.y, y: b.x - a.x))
        }
        return axes.allSatisfy { axis in
            func span(_ points: [CGPoint]) -> ClosedRange<CGFloat> {
                let along = points.map { $0.x * axis.x + $0.y * axis.y }
                return along.min()!...along.max()!
            }
            return span(polygon).overlaps(span(corners))
        }
    }

    // MARK: Task text (the demo's `textLayouts`)

    /// A site's box on screen from `camera`: round it up to `siteHeight` of
    /// its tallest part, widened by `siteMargins` for its tag and frame number.
    static func siteBox(_ site: MapOperationBriefingShot, camera: MapOperationBriefingCamera, tile: MapOperationBriefingTile) -> CGRect {
        let height = max(site.top * M.siteHeight, tile.size * M.siteMinimumHeight)
        var xs: [CGFloat] = [], ys: [CGFloat] = []
        for a in 0..<M.siteSamples {
            let angle = Double(a) / Double(M.siteSamples) * 2 * .pi
            for z in [site.base, site.base + height] {
                guard let p = camera.project(SIMD3(site.centre.x + cos(angle) * site.radius, site.centre.y + sin(angle) * site.radius, z)) else { continue }
                xs.append(p.x); ys.append(p.y)
            }
        }
        guard let left = xs.min(), let right = xs.max(), let top = ys.min(), let bottom = ys.max() else { return .null }
        let margins = M.siteMargins
        return CGRect(x: left - margins.left, y: top - margins.top,
                      width: right - left + margins.left + margins.right, height: bottom - top + margins.top + margins.bottom)
    }

    /// Where a task's text sits, seen from its own shot's camera: candidates
    /// all round the site, lying or standing, aligned away from it; the first
    /// clean ones (inside the view, clear of the site and its tag and of the
    /// `earlier` sites still standing with theirs, not too big, lying text
    /// wholly on the `lit` model, standing text not across its edge) are sorted by
    /// this task's turn (the other kind than the previous task's, so a cramped
    /// site's repeat does not carry on; the first by the operation), a direction at least
    /// 90 degrees from the previous task's, larger type, then the most
    /// different direction and the nearest; with none, the least bad.
    /// Smaller type is tried while both kinds lack a clean spot.
    static func placement(_ shot: MapOperationBriefingShot, k: Int, tile: MapOperationBriefingTile, lit: MapOperationBriefingTileCover, earlier: [MapOperationBriefingShot],
                          previous: Placement?, offset: Int, type: Typesetter, language: String) -> Placement {
        let camera = shot.camera, view = camera.view, projection = camera.projection, r = shot.radius, z0 = shot.base
        let right = SIMD3(Double(view.right.x), Double(view.right.y), 0)
        let flat = SIMD2(Double(view.forward.x), Double(view.forward.y))
        let towardFlat = simd_length(flat) > 0 ? -simd_normalize(flat) : SIMD2(0, 1)
        let toward = SIMD3(towardFlat.x, towardFlat.y, 0)
        func at(_ a: Double, _ b: Double, _ z: Double) -> SIMD3<Double> {
            SIMD3(shot.centre.x, shot.centre.y, z) + right * a + toward * b
        }
        func turned(_ v: SIMD3<Double>, _ angle: Double) -> SIMD3<Double> {
            SIMD3(v.x * cos(angle) - v.y * sin(angle), v.x * sin(angle) + v.y * cos(angle), 0)
        }
        func bounds(_ points: [CGPoint]) -> CGRect {
            let xs = points.map(\.x), ys = points.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        }
        // The site on screen, with room for its tag (right) and frame number
        // (above); the earlier sites stay on screen with their tags.
        let siteBox = Self.siteBox(shot, camera: camera, tile: tile)
        let kept = [siteBox] + earlier.map { Self.siteBox($0, camera: camera, tile: tile) }.filter { !$0.isNull }
        let standFirst = previous.map { !$0.standing } ?? (offset % 2 == 1)
        var best: (score: Double, placement: Placement)?
        var clean: [(attempt: Int, placement: Placement)] = []
        for attempt in 0..<M.textTries where !(clean.contains { $0.placement.standing } && clean.contains { !$0.placement.standing }) {
            let fs = tile.size * M.textSize * pow(M.textShrink, Double(attempt))
            let lines = wrap(shot.text, size: fs, type: type, language: language)
            let w = max(Double(lines.map(\.width).max() ?? 0) * fs, fs * M.textMinimum)
            let count = Double(lines.count), foot = fs * (M.textFoot + (count - 1) * M.textLineHeight)
            for standing in [true, false] { for distance in M.textDistances { for d in 0..<M.textDirections { for twist in M.textTwists {
                let direction = Double(d) * 2 * .pi / Double(M.textDirections), cx = cos(direction), cy = sin(direction)
                if standing && cy > M.textFront { continue }
                let align: Align = cx > M.textAlign ? .left : cx < -M.textAlign ? .right : .centre
                let across = turned(right, twist), down = standing ? SIMD3<Double>(0, 0, -1) : turned(toward, twist)
                let lift = standing ? z0 + fs * M.textLineHeight * count : z0 + M.textLyingLift
                let origin = at(cx * r * distance, cy * r * distance, lift)
                let u0 = align == .left ? 0 : align == .right ? -w : -w / 2
                func point(_ u: Double, _ v: Double) -> CGPoint? { projection.project(origin + across * u + down * v) }
                let box = [point(u0, -fs * M.textTop), point(u0 + w, -fs * M.textTop), point(u0 + w, foot), point(u0, foot)]
                guard box.allSatisfy({ $0 != nil }) else { continue }
                let projected = box.compactMap { $0 }, rect = bounds(projected)
                let out = projected.reduce(0.0) { $0 + max(0, hypot(Double($1.x - M.centre.x), Double($1.y - M.centre.y)) - M.textViewRadius) }
                let overlap = kept.reduce(0.0) { sum, box in
                    let shared = rect.intersection(box)
                    return shared.isNull ? sum : sum + Double(shared.width * shared.height)
                }
                let big = Double(max(0, rect.width - M.textLargest.width) + max(0, rect.height - M.textLargest.height))
                let scores = M.textScores
                let base = out * scores.outside + overlap * scores.overlap + big + Double(attempt) * scores.tryStep + distance * scores.distance
                // Sampled only where it can still be clean or beat the least bad spot.
                let cleanElsewhere = out == 0 && overlap == 0 && big == 0
                guard cleanElsewhere || best == nil || base < best!.score else { continue }
                // Lying text is charcoal: off the model it vanishes into the floor. Standing text inverts what is
                // behind it: across the model's edge (and the wall's gradient) it reads half light, half dark.
                var on = 0, all = 0
                for iu in 0...M.textSamples.across { for iv in 0...M.textSamples.down {
                    guard let p = point(u0 + w * Double(iu) / Double(M.textSamples.across),
                                        -fs * M.textTop + (foot + fs * M.textTop) * Double(iv) / Double(M.textSamples.down)) else { continue }
                    all += 1
                    if lit.covers(p) { on += 1 }
                } }
                let minority = Double(min(on, all - on)) / Double(max(1, all))
                let unreadable = standing ? max(0, minority - M.textStraddle) * Double(all) : Double(all - on)
                let score = base + unreadable * (standing ? scores.straddle : scores.offModel)
                let candidate = Placement(origin: origin, across: across, down: down, align: align, standing: standing, size: fs, lines: lines,
                                          direction: direction, distance: distance, box: rect, site: siteBox)
                if best == nil || score < best!.score { best = (score, candidate) }
                if cleanElsewhere && unreadable == 0 { clean.append((attempt, candidate)) }
            } } } }
        }
        func gap(_ placement: Placement) -> Double {
            guard let previous else { return .pi }
            let turn = (placement.direction - previous.direction + 3 * .pi).truncatingRemainder(dividingBy: 2 * .pi)
            return abs(turn - .pi)
        }
        let ordered = clean.sorted { p, q in
            let pTurn = p.placement.standing == standFirst, qTurn = q.placement.standing == standFirst
            if pTurn != qTurn { return pTurn }
            let pFar = gap(p.placement) >= .pi / 2, qFar = gap(q.placement) >= .pi / 2
            if pFar != qFar { return pFar }
            if p.attempt != q.attempt { return p.attempt < q.attempt }
            if gap(p.placement) != gap(q.placement) { return gap(p.placement) > gap(q.placement) }
            return p.placement.distance < q.placement.distance
        }
        return ordered.first?.placement ?? best!.placement
    }

    /// A long name on two lines: split at the space nearest the middle, or,
    /// for text without spaces (CJK), at the word boundary nearest the middle
    /// that does not start the second line with a particle or an auxiliary
    /// (`wrapParticles`: 北の尾根を / 調査する, never 北の尾根 / を調査する).
    static func wrap(_ text: String, size fs: Double, type: Typesetter, language: String) -> [Run] {
        let whole = type.run(text, .world)
        guard Double(whole.width) * fs >= fs * M.textWrap else { return [whole] }
        let characters = Array(text), middle = Double(characters.count) / 2
        var cuts = characters.indices.filter { $0 > 0 && characters[$0] == " " }
        var dropsSpace = true
        if cuts.isEmpty {
            dropsSpace = false
            let string = text as NSString
            if let tokenizer = CFStringTokenizerCreate(nil, string, CFRange(location: 0, length: string.length), kCFStringTokenizerUnitWordBoundary,
                                                       Locale(identifier: language) as CFLocale) {
                var boundaries: [Int] = []
                while CFStringTokenizerAdvanceToNextToken(tokenizer).rawValue != 0 {
                    let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                    guard range.location > 0, !M.wrapParticles.contains(string.substring(with: NSRange(location: range.location, length: range.length))) else { continue }
                    // UTF-16 offset to a Character index.
                    boundaries.append(string.substring(to: range.location).count)
                }
                cuts = boundaries.filter { $0 > 0 && $0 < characters.count }
            }
        }
        guard let cut = cuts.min(by: { abs(Double($0) - middle) < abs(Double($1) - middle) }) else { return [whole] }
        let first = String(characters[..<cut]), second = String(characters[(dropsSpace ? cut + 1 : cut)...])
        return [type.run(first, .world), type.run(second, .world)]
    }

    // MARK: Composing a frame (render queue)

    /// The frame at `t` with Work Mode's `time` (the session's own digits):
    /// the timeline's camera and reveals, then the title, FOCUS TIME, each
    /// shot's marks and text, the vignette and the scan line.
    func frame(at t: TimeInterval, time: String, timeline: MapOperationBriefingTimeline) -> MapOperationBriefingFrame {
        var frame = timeline.frame(at: t)
        let camera = timeline.camera(at: t)
        frame.vignette = true
        if t >= D.scanDelay && t <= D.scanDelay + D.scan {
            let progress = HUDSourceScalarCurve.ease((t - D.scanDelay) / D.scan, HUDEasing.standard)
            frame.scan = M.scanStart + (Double(MapOperationMetric.demoDisc) - M.scanStart) * progress + M.scanCore / 2
        }
        composeTitle(at: t, into: &frame)
        composeTimer(at: t, time: time, camera: camera, into: &frame)
        for k in sites.indices { composeShot(k, at: t, camera: camera, into: &frame) }
        return frame
    }

    private static func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

    /// A run's glyphs while decoding (characters resolve left to right) or,
    /// with `leaving`, scrambling away from its end; -1 draws nothing.
    func decoded(_ run: Run, since: Double, over duration: Double) -> [Int32] {
        let u = Self.clamp(since / duration), count = run.glyphs.count
        guard u < 1 else { return run.glyphs }
        let shown = Int(u * Double(count)), step = Int32(floor(since / D.decodeStep))
        let pool = self.pool(run)
        return run.glyphs.enumerated().map { i, glyph in
            i < shown || glyph < 0 || pool.isEmpty ? glyph : pool[Int(MapOperationBriefingNoise.hash(Int32(i), step) * Double(pool.count)) % pool.count]
        }
    }
    func scrambled(_ run: Run, leaving e: Double) -> [Int32] {
        let count = run.glyphs.count, keep = Int((1 - e) * Double(count))
        let noise = min(count - keep, Int((Double(count) * M.scrambleShare).rounded(.up))), step = Int32(floor(e * M.scrambleSteps))
        let pool = self.pool(run)
        return run.glyphs.enumerated().map { i, glyph in
            if i < keep { return glyph }
            if i >= keep + noise || pool.isEmpty { return -1 }
            return glyph < 0 ? -1 : pool[Int(MapOperationBriefingNoise.hash(Int32(i - keep), step) * Double(pool.count)) % pool.count]
        }
    }
    private func pool(_ run: Run) -> [Int32] {
        guard let pools = pools[run.face] else { return [] }
        return run.han ? pools.han : pools.latin
    }

    /// Glyph quads for `run` on a plane: `origin` plus `across` per unit of u
    /// and `down` per unit of v (world units, or demo px for screen text);
    /// the line starts at `start` (u), its baseline at `baseline` (v); each
    /// glyph is centred on its character's advance; `stretch` widens u.
    private func quads(_ run: Run, glyphs chosen: [Int32], origin: SIMD3<Double>, across: SIMD3<Double>, down: SIMD3<Double>,
                       start: Double, baseline: Double, size: Double, stretch: Double = 1, colour: UInt32, into out: inout [Shaders.GlyphVertex]) {
        for (i, index) in chosen.enumerated() where index >= 0 && Int(index) < glyphs.count {
            let glyph = glyphs[Int(index)], centre = start + Double(run.centres[i]) * size * stretch
            let pen = centre - Double(glyph.advance) * size * stretch / 2
            let u0 = pen + Double(glyph.quad.x) * size * stretch, u1 = pen + Double(glyph.quad.z) * size * stretch
            let v0 = baseline + Double(glyph.quad.y) * size, v1 = baseline + Double(glyph.quad.w) * size
            func vertex(_ u: Double, _ v: Double, _ s: Float, _ t: Float) -> Shaders.GlyphVertex {
                let p = origin + across * u + down * v
                return Shaders.GlyphVertex(x: Float(p.x), y: Float(p.y), z: Float(p.z), u: s, v: t, colour: colour)
            }
            let a = vertex(u0, v0, glyph.uv.x, glyph.uv.y), b = vertex(u1, v0, glyph.uv.z, glyph.uv.y)
            let c = vertex(u0, v1, glyph.uv.x, glyph.uv.w), d = vertex(u1, v1, glyph.uv.z, glyph.uv.w)
            out += [a, b, c, c, b, d]
        }
    }
    /// A world line over the models (`overlayRuns`), `width` demo px wide,
    /// through the line shader's coverage (smooth however thin).
    private func overlayLine(_ points: [SIMD3<Double>], colour: UInt32, width: Float, pairs: Bool = false, into frame: inout MapOperationBriefingFrame) {
        let first = frame.overlayPoints.count
        for p in points { frame.overlayPoints.append(Shaders.LinePoint(x: Float(p.x), y: Float(p.y), z: Float(p.z), along: 0)) }
        frame.overlayRuns.append(Shaders.LineRun(start: UInt32(first), count: UInt32(points.count), closed: 0, colour: colour, width: width,
                                                 dashOn: 0, dashOff: 0, pairs: pairs ? 1 : 0))
    }
    private func rect(_ r: CGRect, colour: UInt32, into out: inout [Shaders.ShapeVertex]) {
        func vertex(_ x: CGFloat, _ y: CGFloat) -> Shaders.ShapeVertex { Shaders.ShapeVertex(x: Float(x), y: Float(y), colour: colour) }
        out += [vertex(r.minX, r.minY), vertex(r.maxX, r.minY), vertex(r.minX, r.maxY), vertex(r.minX, r.maxY), vertex(r.maxX, r.minY), vertex(r.maxX, r.maxY)]
    }
    private static let screenAcross = SIMD3<Double>(1, 0, 0), screenDown = SIMD3<Double>(0, 1, 0)
    private func screenText(_ run: Run, glyphs chosen: [Int32]? = nil, at point: CGPoint, size: Double, align: Align = .left, colour: UInt32,
                            into out: inout [Shaders.GlyphVertex]) {
        let width = Double(run.width) * size
        let start = Double(point.x) - (align == .left ? 0 : align == .right ? width : width / 2)
        quads(run, glyphs: chosen ?? run.glyphs, origin: SIMD3(0, 0, 0), across: Self.screenAcross, down: Self.screenDown, start: start,
              baseline: Double(point.y), size: size, colour: colour, into: &out)
    }

    /// The title card behind the models, its lines decoding from noise, the
    /// code above; it has faded by the opening's end, before the camera
    /// glides to the first shot (the fit judges it only while the orbit turns).
    private func composeTitle(at t: TimeInterval, into frame: inout MapOperationBriefingFrame) {
        guard Self.titleShows(at: t), !title.isEmpty else { return }
        let alpha = Self.clamp((D.opening - t) / D.titleFade)
        let colour = Shaders.faded(colours.title, by: Float(alpha))
        for (i, line) in title.enumerated() {
            let start = D.titleLineDelay + Double(i) * D.titleLineStep
            guard t >= start else { continue }
            let stretch = line.latin ? M.titleLatinScale : 1, width = Double(line.run.width) * line.size * stretch
            quads(line.run, glyphs: decoded(line.run, since: t - start, over: D.titleDecode), origin: SIMD3(0, 0, 0), across: Self.screenAcross,
                  down: Self.screenDown, start: line.x - width / 2, baseline: line.y, size: line.size, stretch: stretch, colour: colour, into: &frame.titleGlyphs)
        }
        if let code, let first = title.first {
            screenText(code, at: CGPoint(x: M.centre.x, y: CGFloat(first.y - first.size * M.codeLift)), size: M.codeSize, align: .centre,
                       colour: Shaders.faded(colours.code, by: Float(alpha)), into: &frame.titleGlyphs)
        }
    }

    /// How far FOCUS TIME has slid in at `t` (0 before `timerIn`, eased to 1).
    private static func timerSlid(at t: TimeInterval) -> Double {
        HUDSourceScalarCurve.ease(clamp((t - D.timerIn) / D.timerSlide), HUDEasing.standard)
    }

    /// How much a shot FOCUS TIME would block hides it at `t`: 1 through
    /// such a shot, eased with the camera's glide into it and out of it (into
    /// the next shot or the overview), 0 in the opening and the overview.
    func timerBlock(at t: TimeInterval) -> Double {
        let count = timerBlocks.count
        guard count > 0, t > D.opening else { return 0 }
        func blocked(_ k: Int) -> Double { k >= 0 && k < count && timerBlocks[k] ? 1 : 0 }
        let glide = MapOperationBriefingTimeline.glide(at: t, count: count), k = glide.index
        return blocked(k - 1) + (blocked(k) - blocked(k - 1)) * glide.progress
    }

    /// FOCUS TIME's opacity at `t` from `camera`: it fades in as it slides
    /// in, and fades when seen from behind, from below, edge-on, so close it
    /// would block the view, or through a shot whose view it would block
    /// (`timerBlock`).
    func timerAlpha(at t: TimeInterval, camera: MapOperationBriefingCamera) -> Double {
        guard let timer, t > D.timerIn else { return 0 }
        let e = Self.timerSlid(at: t), fs = timer.size
        let across = SIMD3(timer.across.x, timer.across.y, 0), toward = SIMD3(timer.toward.x, timer.toward.y, 0)
        let origin = timer.origin + toward * (1 - e) * fs * M.timerSlide
        guard let o0 = camera.project(origin), let oX = camera.project(origin + across), let oY = camera.project(origin + toward) else { return 0 }
        let ux = Double(oX.x - o0.x), uy = Double(oX.y - o0.y), vx = Double(oY.x - o0.x), vy = Double(oY.y - o0.y)
        let ul = max(hypot(ux, uy), 1e-9), vl = max(hypot(vx, vy), 1e-9)
        let facing = Self.clamp((ux / ul - M.timerFacing.start) / M.timerFacing.span)
        let square = Self.clamp((ux * vy - uy * vx) / (ul * vl) / M.timerEdge)
        let tall = Self.clamp((M.timerTall.start - vl * fs * M.timerTallShare) / M.timerTall.span)
        return e * facing * square * tall * (1 - timerBlock(at: t))
    }

    /// FOCUS TIME: from `timerIn`, big digits slide forward and fade in on
    /// their plane over the terrain, each flickering through numbers before
    /// it settles; the label decodes and its underline grows; the shadow lies
    /// on the ground under the light. Its opacity is `timerAlpha`'s.
    private func composeTimer(at t: TimeInterval, time: String, camera: MapOperationBriefingCamera, into frame: inout MapOperationBriefingFrame) {
        let opacity = timerAlpha(at: t, camera: camera)
        guard let timer, opacity > 0 else { return }
        let ti = t - D.timerIn, e = Self.timerSlid(at: t), fs = timer.size
        let across = SIMD3(timer.across.x, timer.across.y, 0), toward = SIMD3(timer.toward.x, timer.toward.y, 0)
        let origin = timer.origin + toward * (1 - e) * fs * M.timerSlide
        let alpha = Float(opacity), advance = fs * M.timerAdvance
        // Each digit flickers through numbers, then settles.
        var shown: [Int32] = [], centres: [Float] = [], x = 0.0
        for (i, character) in time.enumerated() {
            let width = character == ":" ? advance * M.timerColon : advance, at = ti - Double(i) * D.digitStep
            centres.append(Float((x + width / 2) / fs))
            x += width
            guard at > 0 else { shown.append(-1); continue }
            if at < D.digitFlicker, character != ":" {
                let digit = Int(MapOperationBriefingNoise.hash(Int32(i), Int32(floor(at / D.digitFlickerStep))) * 10) % 10
                shown.append(digits[Character(String(digit))] ?? -1)
            } else {
                shown.append(digits[character] ?? -1)
            }
        }
        let run = Run(face: .digits, glyphs: shown, centres: centres, width: Float(x / fs), han: false)
        // Its shadow on the ground under the light.
        let shadow = origin + Self.timerShadowOffset(drop: (timer.origin.z - timer.ground) * e), strength = Float(Self.timerShadowStrength(timer))
        if strength > 0 {
            quads(run, glyphs: shown, origin: shadow, across: across, down: toward, start: 0, baseline: 0, size: fs,
                  colour: Shaders.faded(timer.dark ? colours.shadowDark : colours.shadowLight, by: alpha * strength), into: &frame.worldGlyphs)
        }
        quads(run, glyphs: shown, origin: origin, across: across, down: toward, start: 0, baseline: 0, size: fs,
              colour: Shaders.faded(timer.dark ? colours.darkDigits : colours.lightDigits, by: alpha), into: &frame.worldGlyphs)
        let labelColour = Shaders.faded(timer.dark ? colours.labelDark : colours.labelLight, by: alpha), labelSize = fs * M.timerLabel.size
        if let label {
            quads(label, glyphs: decoded(label, since: ti, over: D.labelDecode), origin: origin, across: across, down: toward,
                  start: fs * M.timerLabel.inset, baseline: -fs * M.timerLabel.lift, size: labelSize, colour: labelColour, into: &frame.worldGlyphs)
        }
        // The underline: a line along its middle, as thick on screen as its height on the plane.
        let inset = fs * M.timerLabel.inset, length = max(0, (x - 2 * inset) * e), height = fs * M.timerUnderline.height
        let start = origin + across * inset + toward * (fs * M.timerUnderline.top + height / 2), end = start + across * length
        if length > 0, let a = camera.project(start), let b = camera.project(end), let c = camera.project(start + toward * height) {
            let along = SIMD2(Double(b.x - a.x), Double(b.y - a.y)), down = SIMD2(Double(c.x - a.x), Double(c.y - a.y))
            let width = abs(along.x * down.y - along.y * down.x) / max(simd_length(along), .ulpOfOne)
            overlayLine([start, end], colour: labelColour, width: Float(width), into: &frame)
        }
    }

    /// A shot's marks: the glowing marker, the wireframe frame with its
    /// number and micro codes, the numbered tag; and its task text. When the
    /// camera moves on, the text scrambles away and fades, the frame fades,
    /// the marker dims.
    private func composeShot(_ k: Int, at t: TimeInterval, camera: MapOperationBriefingCamera, into frame: inout MapOperationBriefingFrame) {
        let start = D.opening + Double(k) * D.shot + D.markerDelay
        guard t >= start, k < placements.count else { return }
        let end = D.opening + Double(k + 1) * D.shot, leaving = Self.clamp((t - end) / D.textLeave), live = t < end + D.textLeave
        let a = Self.clamp((t - start) / D.markerIn)
        let marker = a * (1 - (1 - Double(P.markerDimmed)) * Self.clamp((t - end) / D.markerDim)), framing = Float(a * (1 - leaving))
        let site = sites[k], base = SIMD3(site.centre.x, site.centre.y, site.base), top = base + SIMD3(0, 0, size * M.markerHeight)
        // The marker: a glowing stick with a white tip.
        overlayLine([base, top], colour: Shaders.faded(colours.glow, by: Float(marker)), width: M.markerGlow, into: &frame)
        overlayLine([base, top], colour: Shaders.faded(colours.stick, by: Float(marker)), width: M.markerStick, into: &frame)
        let tipPoint = camera.project(top)
        if let tip = tipPoint {
            let half = M.markerTip / 2
            rect(CGRect(x: Double(tip.x) - half, y: Double(tip.y) - half, width: M.markerTip, height: M.markerTip),
                 colour: Shaders.faded(colours.tip, by: Float(marker)), into: &frame.shapes)
        }
        if live {
            // The wireframe frame, its number and micro codes over its highest corner.
            let r = site.radius * M.frameReach, height = site.top * M.siteHeight
            let corners = [(-r, -r), (r, -r), (r, r), (-r, r)].map { SIMD2(site.centre.x + $0.0, site.centre.y + $0.1) }
            let low = corners.map { SIMD3($0.x, $0.y, site.base) }, high = corners.map { SIMD3($0.x, $0.y, site.base + height) }
            var edges: [SIMD3<Double>] = []
            for i in 0..<4 {
                let j = (i + 1) % 4
                edges += [low[i], low[j], high[i], high[j], low[i], high[i]]
            }
            overlayLine(edges, colour: Shaders.faded(colours.frame, by: framing), width: M.frameLine, pairs: true, into: &frame)
            let projected = high.compactMap(camera.project)
            if projected.count == 4, let corner = projected.min(by: { $0.y < $1.y }) {
                let number = M.frameNumber, small = M.frameMicro, colour = Shaders.faded(colours.frameText, by: framing)
                screenText(frameNumbers[k], at: CGPoint(x: Double(corner.x) + number.x, y: Double(corner.y) + number.y), size: number.size, colour: colour,
                           into: &frame.screenGlyphs)
                if let micro {
                    screenText(micro.radius, at: CGPoint(x: Double(corner.x) + small.x, y: Double(corner.y) + small.upper), size: small.size, colour: colour,
                               into: &frame.screenGlyphs)
                    screenText(micro.mark, at: CGPoint(x: Double(corner.x) + small.x, y: Double(corner.y) + small.lower), size: small.size, colour: colour,
                               into: &frame.screenGlyphs)
                }
            }
        }
        // The numbered tag beside the marker's tip, on its connector.
        if let tip = tipPoint {
            let tag = M.tag, alpha = Float(marker), short = shorts[k]
            let width = tag.box + (short.map { Double($0.width) * tag.size + tag.text - tag.box + tag.end } ?? 0)
            let plate = CGRect(x: Double(tip.x) + tag.x, y: Double(tip.y) + tag.y, width: width, height: tag.height)
            rect(plate, colour: Shaders.faded(colours.plate, by: alpha), into: &frame.shapes)
            rect(CGRect(x: plate.minX, y: plate.minY, width: tag.box, height: tag.height), colour: Shaders.faded(colours.numberBox, by: alpha), into: &frame.shapes)
            let connector = M.tagConnector, from = SIMD2(Double(tip.x), Double(tip.y)), to = from + SIMD2(connector.x, connector.y)
            let along = simd_normalize(to - from), side = SIMD2(-along.y, along.x) * connector.width / 2
            let quad = [from + side, to + side, from - side, from - side, to + side, to - side]
            let colour = Shaders.faded(colours.connector, by: alpha)
            frame.shapes += quad.map { Shaders.ShapeVertex(x: Float($0.x), y: Float($0.y), colour: colour) }
            screenText(numbers[k], at: CGPoint(x: plate.minX + tag.number, y: plate.minY + tag.baseline), size: tag.size,
                       colour: Shaders.faded(colours.numberText, by: alpha), into: &frame.screenGlyphs)
            if let short {
                screenText(short, at: CGPoint(x: plate.minX + tag.text, y: plate.minY + tag.baseline), size: tag.size,
                           colour: Shaders.faded(colours.shortText, by: alpha), into: &frame.screenGlyphs)
            }
        }
        // The task's text, fixed in the world; standing text inverts what is behind it. No line under it (D87).
        guard live else { return }
        let placement = placements[k], fs = placement.size, since = t - start
        let colour = Shaders.faded(placement.standing ? colours.standing : colours.lying, by: framing)
        for (index, run) in placement.lines.enumerated() {
            let chosen = leaving > 0 ? scrambled(run, leaving: leaving) : decoded(run, since: since - Double(index) * D.textLineStep, over: D.textDecode)
            let width = Double(run.width) * fs
            let start = placement.align == .left ? 0 : placement.align == .right ? -width : -width / 2
            let baseline = Double(index) * fs * M.textLineHeight
            if placement.standing {
                quads(run, glyphs: chosen, origin: placement.origin, across: placement.across, down: placement.down, start: start,
                      baseline: baseline, size: fs, colour: colour, into: &frame.invertedGlyphs)
            } else {
                quads(run, glyphs: chosen, origin: placement.origin, across: placement.across, down: placement.down, start: start,
                      baseline: baseline, size: fs, colour: colour, into: &frame.worldGlyphs)
            }
        }
    }
}

// MARK: Typesetting and the atlas

extension MapOperationBriefingScript {
    /// Lays out runs with CoreText (`HUDText.attributed`, HarmonyOS Sans with
    /// the region's Noto cascade, safe off the main thread) and collects
    /// every glyph they need; `pack` draws them into one R8 atlas.
    final class Typesetter {
        struct Key: Hashable { let character: Character; let face: Face }
        let language: String
        let ems: [Face: CGFloat]
        private var keys: [Key] = []
        private var indices: [Key: Int32] = [:]
        /// The decode pools the runs so far need: per face, Han or Latin (the title, world and label faces decode).
        private(set) var pools: Set<Pool> = []
        struct Pool: Hashable { let face: Face; let han: Bool }

        init(language: String, ems: [Face: CGFloat]) {
            self.language = language
            self.ems = ems
        }

        private func line(_ text: String, _ face: Face) -> CTLine {
            let style = HUDTextStyle(size: ems[face] ?? 1, weight: face.weight, color: HUDColor.white(1))
            return CTLineCreateWithAttributedString(HUDText.attributed([HUDText.Run(text, style)], language: language))
        }

        func index(of character: Character, _ face: Face) -> Int32 {
            let key = Key(character: character, face: face)
            if let found = indices[key] { return found }
            let made = Int32(keys.count)
            keys.append(key)
            indices[key] = made
            return made
        }

        /// `text` in `face`: each character's advance centre and the line's width, in em.
        func run(_ text: String, _ face: Face) -> Run {
            let em = ems[face] ?? 1, characters = Array(text)
            guard !characters.isEmpty else { return Run(face: face, glyphs: [], centres: [], width: 0, han: false) }
            let ctLine = line(text, face), width = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
            var offsets: [CGFloat] = [], utf16 = 0
            for character in characters {
                offsets.append(CTLineGetOffsetForStringIndex(ctLine, utf16, nil))
                utf16 += character.utf16.count
            }
            offsets.append(CGFloat(width))
            let centres = characters.indices.map { Float((offsets[$0] + offsets[$0 + 1]) / 2 / em) }
            let glyphs = characters.map { $0.isWhitespace ? Int32(-1) : index(of: $0, face) }
            let han = MapOperationBriefingScript.isHan(text)
            if face != .digits && face != .light { pools.insert(Pool(face: face, han: han)) }
            return Run(face: face, glyphs: glyphs, centres: centres, width: Float(CGFloat(width) / em), han: han)
        }

        /// Every glyph drawn into a square R8 atlas (shelf-packed, padded so
        /// mip levels never bleed); nil when it would pass `atlasLimit` a side.
        func pack() -> (pixels: [UInt8], side: Int, glyphs: [Glyph])? {
            let pad = CGFloat(M.atlasPad)
            struct Cell { let line: CTLine; let bounds: CGRect; let size: CGSize; let advance: CGFloat; let em: CGFloat }
            let cells = keys.map { key -> Cell in
                let made = line(String(key.character), key.face), em = ems[key.face] ?? 1
                var bounds = CTLineGetBoundsWithOptions(made, .useGlyphPathBounds)
                if bounds.isNull || bounds.isEmpty { bounds = CGRect(x: 0, y: 0, width: 1, height: 1) }
                let size = CGSize(width: (bounds.width + 2 * pad).rounded(.up), height: (bounds.height + 2 * pad).rounded(.up))
                return Cell(line: made, bounds: bounds, size: size, advance: CGFloat(CTLineGetTypographicBounds(made, nil, nil, nil)), em: em)
            }
            let order = cells.indices.sorted { cells[$0].size.height > cells[$1].size.height }
            var side = M.atlasStart
            while side <= M.atlasLimit {
                // Shelves left to right, top to bottom (memory rows, top first).
                var origins = [CGPoint](repeating: .zero, count: cells.count)
                var x: CGFloat = 0, y: CGFloat = 0, shelf: CGFloat = 0, fits = true
                for index in order {
                    let size = cells[index].size
                    if x + size.width > CGFloat(side) { x = 0; y += shelf; shelf = 0 }
                    if y + size.height > CGFloat(side) || size.width > CGFloat(side) { fits = false; break }
                    origins[index] = CGPoint(x: x, y: y)
                    x += size.width; shelf = max(shelf, size.height)
                }
                guard fits else { side *= 2; continue }
                var pixels = [UInt8](repeating: 0, count: side * side)
                let full = CGFloat(side)
                pixels.withUnsafeMutableBytes { bytes in
                    guard let context = CGContext(data: bytes.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
                    context.setFillColor(gray: 1, alpha: 1)
                    for (index, cell) in cells.enumerated() {
                        // Memory rows run top first; Core Graphics' y runs up.
                        let origin = origins[index]
                        context.textPosition = CGPoint(x: origin.x + pad - cell.bounds.minX, y: full - origin.y - pad - cell.bounds.maxY)
                        CTLineDraw(cell.line, context)
                    }
                }
                let glyphs = cells.enumerated().map { index, cell -> Glyph in
                    let origin = origins[index]
                    let uv = SIMD4(Float(origin.x / full), Float(origin.y / full), Float((origin.x + cell.size.width) / full), Float((origin.y + cell.size.height) / full))
                    let left = (cell.bounds.minX - pad) / cell.em, top = -(cell.bounds.maxY + pad) / cell.em
                    let quad = SIMD4(Float(left), Float(top), Float(left + cell.size.width / cell.em), Float(top + cell.size.height / cell.em))
                    return Glyph(uv: uv, quad: quad, advance: Float(cell.advance / cell.em))
                }
                return (pixels, side, glyphs)
            }
            return nil
        }
    }
}
