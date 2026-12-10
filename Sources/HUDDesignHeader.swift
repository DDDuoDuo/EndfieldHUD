import AppKit
import QuartzCore

/// A module's title. English UIs show the English title alone (no other
/// language appears in English); zh, ja and ko show their title with the
/// English subtitle, as the game does (spec §1.1, guide §4); the header drops
/// that subtitle when its actions need the room. A title that
/// reads the same in the UI language (OEM's own name, D10) shows once.
struct HUDModuleTitle: Equatable {
    let english: String
    let simplifiedChinese: String
    /// The UI-language title (L10n of the pair); equal to `english` in English.
    let localized: String

    struct Lines: Equatable {
        let title: String, titleLanguage: String?
        let subtitle: String, subtitleLanguage: String?
    }

    func lines(for language: AppLanguage = L10n.resolvedLanguage) -> Lines {
        let resolved = language == .system ? L10n.resolvedLanguage : language
        guard resolved != .english, resolved != .system, localized != english else {
            return Lines(title: english, titleLanguage: nil, subtitle: "", subtitleLanguage: nil)
        }
        return Lines(title: localized, titleLanguage: HUDTextLanguage.tag(for: resolved), subtitle: english, subtitleLanguage: nil)
    }
}

/// The shared module header (spec §2.1): `// HUD / …` breadcrumb with the mono
/// code and hatch tail, the bilingual title with an optional back button and
/// side actions, and the rule with its yellow lead, tick ladder and counter.
/// 590 × 81 including the bottom margin.
final class HUDModuleHeader {
    let layer = HUDLayer.plain("header")
    let env: HUDDesignEnvironment
    private(set) var back: HUDIconButton?
    private let crumbs = HUDLayer.plain("header.crumbs")
    private let codeText = HUDTextLayer(style: HUDType.breadcrumb)
    private let tail = HUDLayer.plain("header.tail")
    private let titleGroup = HUDLayer.plain("header.title")
    private let title = HUDTextLayer(style: HUDType.moduleTitle)
    private let subtitle = HUDTextLayer(style: HUDType.titleSubtitle)
    private let actions = HUDLayer.plain("header.actions")
    private let rule = HUDLayer.plain("header.rule")
    private let ruleLine = HUDLayer.plain()
    private let lead = HUDLayer.plain()
    private let ladder = HUDLayer.shape()
    private let counterPlate = HUDLayer.plain()
    private let counter = HUDTextLayer(style: HUDType.ruleCounter)
    private var actionControls: [HUDControl] = []
    private var crumbLayers: [HUDTextLayer] = []
    /// The header stands on content that stays dark in either Theme (the
    /// Map module's map, D23): its text, rule, hatch tail and Back keep the
    /// dark Theme's colours. The actions follow Theme, as the module's
    /// other controls do. The crumbs take it with the next path.
    var staysOnDark = false {
        didSet {
            guard staysOnDark != oldValue else { return }
            applyPalette()
            back?.staysOnDark = staysOnDark
        }
    }
    /// The Theme the header's own colours follow (`staysOnDark`).
    private var ink: HUDTheme { HUDColor.isLight && !staysOnDark ? .light : .dark }

    static let width = HUDMetric.box.width

    init(env: HUDDesignEnvironment) {
        self.env = env
        HUDMotion.perform {
            layer.frame = CGRect(x: 0, y: 0, width: Self.width, height: HUDMetric.headerHeight)
            [crumbs, codeText, tail, titleGroup, actions, rule].forEach(layer.addSublayer)
            titleGroup.addSublayer(title); titleGroup.addSublayer(subtitle)
            rule.anchorPoint = CGPoint(x: 0, y: 0.5)
            rule.frame = CGRect(x: 0, y: 60, width: Self.width, height: 9)
            ruleLine.frame = CGRect(x: 0, y: 4, width: Self.width, height: 1)
            lead.frame = CGRect(x: 0, y: 3, width: 56, height: 3)
            ladder.frame = CGRect(x: Self.width - 46 - 90, y: 0, width: 90, height: 9)
            ladder.path = HUDShape.tickLadder(width: 90, height: 9, pitch: 9)
            counterPlate.backgroundColor = HUDColor.counterBackground
            [ruleLine, lead, ladder, counterPlate, counter].forEach(rule.addSublayer)
            tail.frame = CGRect(x: Self.width - 34, y: 3.5, width: 34, height: 7)
            codeText.alignment = .right
        }
        applyPalette()
    }

    /// - crumbs: after `// HUD` (uppercased); the last is highlighted.
    func configure(crumbs path: [String], code: String, title moduleTitle: HUDModuleTitle, counter value: String,
                   showsBack: Bool, actions controls: [HUDControl] = []) {
        HUDMotion.perform {
            layOutPath(path, showsBack: showsBack)
            codeText.text = code
            let codeWidth = codeText.preferredWidth
            codeText.lineFrame = CGRect(x: Self.width - 34 - 6 - codeWidth - 1, y: 1.75, width: codeWidth + 1, height: 10.5)

            let lines = moduleTitle.lines()
            title.text = lines.title; title.language = lines.titleLanguage
            subtitle.text = lines.subtitle; subtitle.language = lines.subtitleLanguage
            let titleX = Self.titleX(showsBack: showsBack)
            // The English subtitle steps aside when the actions need its room (Shortcuts in Japanese)
            let actionsLeft = controls.reduce(Self.width) { $0 - $1.layer.bounds.width - Self.actionGap }
            if titleX + Self.titleGroupWidth(title.preferredWidth, subtitle.preferredWidth) > actionsLeft { subtitle.text = "" }
            let titleWidth = title.preferredWidth, subtitleWidth = subtitle.preferredWidth
            // Baselines align: both line boxes share the title row's baseline.
            let titleMetrics = HUDText.metrics(HUDType.moduleTitle, language: lines.titleLanguage ?? HUDTextLanguage.tag())
            let subMetrics = HUDText.metrics(HUDType.titleSubtitle, language: lines.subtitleLanguage ?? HUDTextLanguage.tag())
            let baseline = 35 - titleMetrics.height / 2 + titleMetrics.baseline
            titleGroup.frame = CGRect(x: titleX, y: 20, width: Self.titleGroupWidth(titleWidth, subtitleWidth), height: 30)
            title.lineFrame = CGRect(x: 0, y: 15 - titleMetrics.height / 2, width: titleWidth + 1, height: titleMetrics.height)
            subtitle.lineFrame = CGRect(x: titleWidth + 12, y: baseline - 20 - subMetrics.baseline,
                                        width: subtitleWidth + 1, height: subMetrics.height)

            actionControls.forEach { $0.layer.removeFromSuperlayer() }
            actionControls = controls
            var right = Self.width
            for control in controls.reversed() {
                let size = control.layer.bounds.size
                right -= size.width
                control.layer.frame = CGRect(x: right, y: Self.actionMidY - size.height / 2, width: size.width, height: size.height)
                actions.addSublayer(control.layer)
                right -= Self.actionGap
            }
            actions.frame = layer.bounds
        }
        setCounter(value)
        env.applyScale(to: layer)
    }

    /// The actions stand centred on the title row.
    private static let actionMidY: CGFloat = 35
    /// The room between two actions, and between the title and the first action
    private static let actionGap: CGFloat = 8
    /// The title, the gap before its subtitle, the subtitle and its end room
    private static func titleGroupWidth(_ title: CGFloat, _ subtitle: CGFloat) -> CGFloat { title + 12 + subtitle + 4 }

    /// The breadcrumb path and Back in place, for a level that changes
    /// without a new page (the Map module's countries and assignments): the
    /// title moves aside for Back; the code, the counter and the actions stay.
    func setPath(_ path: [String], showsBack: Bool) {
        HUDMotion.perform {
            layOutPath(path, showsBack: showsBack)
            titleGroup.frame.origin.x = Self.titleX(showsBack: showsBack)
        }
        env.applyScale(to: crumbs)
        if let back { env.applyScale(to: back.layer) }
    }

    private static func titleX(showsBack: Bool) -> CGFloat { showsBack ? 40 : 0 }

    /// The breadcrumb texts and the back button (inside a `HUDMotion.perform`).
    /// The crumb layers are kept: each takes its part's text and style in
    /// place (redrawn only when they changed), and only the tail grows or
    /// shrinks, so a level change redraws just the crumbs that changed.
    private func layOutPath(_ path: [String], showsBack: Bool) {
        var x: CGFloat = 0
        let parts = ["// HUD"] + path.flatMap { ["/", $0] }, language = HUDTextLanguage.tag()
        for (index, part) in parts.enumerated() {
            let current = index == parts.count - 1 && index > 0
            let style = HUDType.breadcrumb.colored(current ? ink.crumbCurrent : ink.steel)
            let text: HUDTextLayer, width: CGFloat
            if index < crumbLayers.count {
                text = crumbLayers[index]
                // A crumb whose text, style and language are unchanged keeps its measured width.
                let unchanged = text.text == part && text.textStyle == style && text.renderedLanguage == language
                text.text = part; text.textStyle = style
                // A kept crumb drawn in another language (the same text, another script's fonts) is drawn again.
                if !text.renderedLanguage.isEmpty, text.renderedLanguage != language { text.setNeedsDisplay() }
                width = unchanged ? text.lineFrame.width - 1 : text.preferredWidth
            } else {
                text = HUDTextLayer(part, style: style)
                crumbs.addSublayer(text); crumbLayers.append(text)
                width = text.preferredWidth
            }
            text.lineFrame = CGRect(x: x, y: 1.75, width: width + 1, height: 10.5)
            x += width + 6
        }
        crumbLayers[parts.count...].forEach { $0.removeFromSuperlayer() }
        crumbLayers.removeSubrange(parts.count...)
        crumbs.frame = CGRect(x: 0, y: 0, width: Self.width, height: 14)
        if showsBack, back == nil {
            let button = HUDIconButton(id: "back", label: L10n.text("Back", "返回"), icon: .back, style: .back, env: env)
            button.staysOnDark = staysOnDark
            back = button; layer.addSublayer(button.layer)
        } else if !showsBack, let button = back { button.layer.removeFromSuperlayer(); back = nil }
        back?.layer.frame = CGRect(x: 0, y: 20, width: 30, height: 30)
    }

    /// Recolours the header after a theme colour or Theme change (the
    /// breadcrumb path is rebuilt by `configure`).
    func applyPalette() {
        let ink = ink
        HUDMotion.perform {
            ruleLine.backgroundColor = HUDColor.foreground(0.22, light: ink.isLight)
            lead.backgroundColor = HUDColor.yellow
            ladder.fillColor = HUDColor.foreground(0.35, light: ink.isLight)
            counter.textStyle = HUDType.ruleCounter
            codeText.textStyle = HUDType.breadcrumb.colored(ink.steel)
            title.textStyle = HUDType.moduleTitle.colored(ink.titleText)
            subtitle.textStyle = HUDType.titleSubtitle.colored(ink.steel)
            tail.showArtwork(HUDArtwork.hatch(.light, size: CGSize(width: 34, height: 7), scale: env.renderScale, light: ink.isLight),
                             scale: env.renderScale)
        }
    }

    /// Live counters (TODO count, volume, pins, export %) change in place.
    func setCounter(_ value: String) {
        HUDMotion.perform {
            counter.text = value
            let width = counter.preferredWidth
            counter.lineFrame = CGRect(x: Self.width - width - 1, y: -1.5, width: width + 1, height: 11)
            counterPlate.frame = CGRect(x: Self.width - width - 6 - 1, y: -2, width: width + 6 + 1, height: 12)
            counter.contentsScale = env.scale(for: counter)
        }
    }

    var controls: [HUDControl] { (back.map { [$0] } ?? []) + actionControls }

    /// Title wipe with fade (.45 s E) and the rule wipe (.42 s E after .05 s);
    /// the breadcrumb, code, hatch tail, Back and the actions fade in with them.
    func playEntrance(delay: CFTimeInterval = 0) {
        HUDMotion.wipe(titleGroup, from: .left, duration: HUDDuration.titleWipe, delay: delay, fadeFrom: 0, env: env)
        HUDMotion.grow(rule, duration: HUDDuration.ruleWipe, delay: HUDDuration.ruleDelay + delay, env: env)
        HUDMotion.stagger(extras, from: .zero, delay: delay, env: env)
    }

    /// The header's layers besides the title and the rule, in reading order.
    var extras: [CALayer] { [crumbs, codeText, tail] + (back.map { [$0.layer] } ?? []) + [actions] }

    var titleTextForTesting: (String, String) { (title.text, subtitle.text) }
    var counterTextForTesting: String { counter.text }
    var crumbTextsForTesting: [String] { crumbLayers.map(\.text) }
}
