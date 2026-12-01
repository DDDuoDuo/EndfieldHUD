import AppKit
import QuartzCore

/// The OEM map's filter panel, rebuilt like OEM's website (PLAN.md section
/// 1, D8): over the disc's left and centre (`OEMRules.Panel.frame`), on the
/// point card's plate. One raised card per category of the shown region in
/// OEM's order, each a header (OEM's category icon, its title in OEM's
/// words, an eye that shows or hides the whole card, the yellow caret; the
/// Archives card also opens OEM's Intel Hub) and, when open, a grid of the
/// region's types: icon, name and collected / total. A cell shows or hides
/// its type; hidden cells keep OEM's look (no fill, not dimmed). The pinned
/// footer holds OEM's three map switches in one row (Stack markers, Area
/// borders, Place names: 点位聚合, 地区边界显示, 地区名称显示), each a label
/// over its switch, and under them Hide collected and Share live location.
///
/// The cards scroll with the wheel; only the cell rows in view (plus
/// `OEMRules.Panel.prefetchRows` either side) are built, the rest dropped as
/// they leave, so a card of 50 types costs a few rows. The panel only draws:
/// the canvas owns the state and passes every change back through the callbacks.
final class OEMFilterPanel {
    /// A card: a sub-category of the region, OEM's title and icon, and its
    /// types with points here (Atlos order).
    struct Section: Equatable {
        let sub: String
        let title: String
        let icon: HUDIcon
        let types: [String]
    }

    /// What the panel shows. `message` stands in the grid's place while the
    /// region's points load or could not load.
    struct Model {
        var sections: [Section]
        var message: String?
        var open: Set<String>
        var shown: Set<String>
        var editable: Bool
        /// The map switches.
        var display: OEMDisplay
        var hidesCollected: Bool
        var sharing: Bool
        var canShare: Bool
    }

    /// One card's frames in the scroll content (box px).
    struct Card: Equatable {
        let sub: String
        let frame: CGRect
        let header: CGRect
        /// One per type in the section's order; empty while the card is closed.
        let cells: [CGRect]
    }

    /// The cards stacked down `width`, `HUDMetric.rowGap` apart: a header,
    /// then (open) the cells in `OEMRules.Panel.columns` columns with the
    /// card's padding, column and row gaps all `HUDMetric.rowGap`. Pure.
    static func layout(_ sections: [(sub: String, count: Int)], open: Set<String>, width: CGFloat) -> (cards: [Card], height: CGFloat) {
        let rules = OEMRules.Panel.self, gap = HUDMetric.rowGap, columns = rules.columns
        let cellWidth = max(0, (width - 2 * gap - CGFloat(columns - 1) * gap) / CGFloat(columns))
        var y: CGFloat = 0, cards: [Card] = []
        for section in sections {
            let header = CGRect(x: 0, y: y, width: width, height: rules.headerHeight)
            var cells: [CGRect] = []
            if open.contains(section.sub) {
                for index in 0..<section.count {
                    let row = index / columns, column = index % columns
                    cells.append(CGRect(x: gap + CGFloat(column) * (cellWidth + gap), y: header.maxY + CGFloat(row) * (rules.cellHeight + gap),
                                        width: cellWidth, height: rules.cellHeight))
                }
            }
            let bottom = cells.last.map { $0.maxY + gap } ?? header.maxY
            cards.append(Card(sub: section.sub, frame: CGRect(x: 0, y: y, width: width, height: bottom - y), header: header, cells: cells))
            y = bottom + gap
        }
        return (cards, max(0, y - gap))
    }

    /// The region's cards: OEM's ten categories in OEM's order, then any
    /// category OEM adds later by key (titled from the names table, else its
    /// key; the funnel as its icon). Only categories with types here.
    static func sections(_ content: OEMRegionContent, release: OEMRelease, locale: String) -> [Section] {
        let order = OEMRules.Panel.sectionOrder
        let subs = content.sections.keys.filter { !(content.sections[$0] ?? []).isEmpty }
            .sorted { (order.firstIndex(of: $0) ?? order.count, $0) < (order.firstIndex(of: $1) ?? order.count, $1) }
        return subs.map { Section(sub: $0, title: release.categoryName($0, locale: locale), icon: OEMGlyphs.categoryIcon($0), types: content.sections[$0] ?? []) }
    }

    let layer = HUDLayer.plain("oem.panel.plate")
    /// Every control in its routing order (later on top): the headers, each
    /// followed by its eye (and Intel Hub), the cells built, the footer.
    private(set) var controls: [HUDControl] = []
    private let env: HUDDesignEnvironment
    private let area: HUDScrollArea
    private let names: (String) -> String
    private let totals: (String) -> Int
    private let collected: (String) -> Int
    private let icon: (String) -> CGImage?
    private var model: Model
    private var cards: [Card] = []
    private var headers: [OEMSectionHeader] = []
    private var eyes: [String: HUDIconButton] = [:]
    private var intelHub: HUDButton?
    private var cells: [String: OEMTypeCell] = [:]
    private let cardsLayer = HUDLayer.plain("oem.panel.cards")
    private let message: HUDTextLayer
    /// The map switches, in the footer's order.
    private let stacksSwitch: HUDToggle
    private let bordersSwitch: HUDToggle
    private let namesSwitch: HUDToggle
    private let hidesCollected: HUDToggle
    private let share: HUDToggle

    var onToggleType: ((String) -> Void)?
    var onSetSection: ((String, Bool) -> Void)?
    var onToggleOpen: ((String) -> Void)?
    /// A map switch pressed: the switches as they would be.
    var onSetDisplay: ((OEMDisplay) -> Void)?
    var onHideCollected: ((Bool) -> Void)?
    var onShare: ((Bool) -> Void)?
    var onOpenIntelHub: (() -> Void)?
    /// The built cells changed (a scroll, a card opened): the page routes the new list.
    var onControlsChanged: (() -> Void)?

    /// - names: a type's shown name; totals: its points in the region;
    ///   collected: its points ticked Collected; icon: its icon in memory.
    init(model: Model, offset: CGFloat, names: @escaping (String) -> String, totals: @escaping (String) -> Int,
         collected: @escaping (String) -> Int, icon: @escaping (String) -> CGImage?, env: HUDDesignEnvironment) {
        self.model = model; self.names = names; self.totals = totals; self.collected = collected; self.icon = icon; self.env = env
        let rules = OEMRules.Panel.self, frame = rules.frame, gap = HUDMetric.rowGap, rowStyle = HUDType.dropdownValue
        // The footer from the bottom: Hide collected and Share live location,
        // then the map switches' row (their switches, and their labels over them).
        let footerTop = frame.height - rules.inset - HUDToggle.size.height
        let switchTop = footerTop - gap - HUDToggle.size.height, switchLabelTop = switchTop - gap - rowStyle.size
        area = HUDScrollArea(frame: CGRect(x: rules.inset, y: rules.inset, width: frame.width - 2 * rules.inset,
                                           height: switchLabelTop - rules.separator - rules.inset))
        message = HUDTextLayer(model.message ?? "", style: HUDType.labelCJK.colored(HUDColor.caption), alignment: .center)
        stacksSwitch = HUDToggle(id: "oem.filter.stacks", label: L10n.text("Stack markers", "点位聚合"), isOn: model.display.stacks, env: env)
        bordersSwitch = HUDToggle(id: "oem.filter.borders", label: L10n.text("Area borders", "地区边界显示"), isOn: model.display.showsBorders, env: env)
        namesSwitch = HUDToggle(id: "oem.filter.names", label: L10n.text("Place names", "地区名称显示"), isOn: model.display.showsNames, env: env)
        hidesCollected = HUDToggle(id: "oem.filter.hideCollected", label: L10n.text("Hide collected", "隐藏已收集"), isOn: model.hidesCollected, env: env)
        share = HUDToggle(id: "oem.filter.share", label: L10n.text("Share live location", "共享实时位置"), isOn: model.sharing, env: env)
        let line = HUDLayer.plain("oem.panel.separator")
        var footerLayers: [CALayer] = []
        // The map switches: equal columns, each a label (shrunk a little before it is cut) over its switch.
        let columns = CGFloat(rules.switchColumns), column = (frame.width - 2 * rules.inset - (columns - 1) * gap) / columns
        for (index, toggle) in [stacksSwitch, bordersSwitch, namesSwitch].enumerated() {
            let left = rules.inset + CGFloat(index) * (column + gap)
            let label = HUDTextLayer(toggle.label, style: rowStyle)
            label.minimumScale = HUDMetric.denseRowSublabelMinimumScale
            label.lineFrame = CGRect(x: left, y: switchLabelTop, width: column, height: rowStyle.size)
            toggle.layer.frame.origin = CGPoint(x: left, y: switchTop)
            footerLayers += [label, toggle.layer]
        }
        // Then two halves, each a label and its switch.
        let half = (frame.width - 2 * rules.inset - gap) / 2
        for (index, toggle) in [hidesCollected, share].enumerated() {
            let left = rules.inset + CGFloat(index) * (half + gap)
            let label = HUDTextLayer(toggle.label, style: rowStyle)
            label.lineFrame = CGRect(x: left, y: footerTop + (HUDToggle.size.height - rowStyle.size) / 2,
                                     width: half - HUDToggle.size.width - gap, height: rowStyle.size)
            toggle.layer.frame.origin = CGPoint(x: left + half - HUDToggle.size.width, y: footerTop)
            footerLayers += [label, toggle.layer]
        }
        HUDMotion.perform {
            layer.frame = frame
            layer.backgroundColor = HUDColor.panel
            layer.borderWidth = 1; layer.borderColor = HUDColor.ringField
            line.frame = CGRect(x: rules.inset, y: switchLabelTop - rules.separator / 2, width: frame.width - 2 * rules.inset, height: 1)
            line.backgroundColor = HUDColor.separator
            area.content.addSublayer(cardsLayer)
            [area.layer, line].forEach(layer.addSublayer)
            footerLayers.forEach(layer.addSublayer)
            message.lineFrame = CGRect(x: 0, y: (area.layer.bounds.height - message.textStyle.size) / 2, width: area.layer.bounds.width,
                                       height: message.textStyle.size)
            area.layer.addSublayer(message)
        }
        stacksSwitch.onChange = { [weak self] on in self?.setDisplay { $0.stacks = on } }
        bordersSwitch.onChange = { [weak self] on in self?.setDisplay { $0.showsBorders = on } }
        namesSwitch.onChange = { [weak self] on in self?.setDisplay { $0.showsNames = on } }
        hidesCollected.onChange = { [weak self] on in self?.onHideCollected?(on) }
        share.onChange = { [weak self] on in self?.onShare?(on) }
        build(offset: offset)
        env.applyScale(to: layer)
    }

    var frame: CGRect { layer.frame }
    var offset: CGFloat { area.offset }
    /// The part of the cards in view, in their own coordinates (tests).
    var visibleRect: CGRect { CGRect(x: 0, y: area.offset, width: area.layer.bounds.width, height: area.layer.bounds.height) }
    /// The cells built now, and those still waiting for their icon (tests and the benchmark).
    var builtCellCount: Int { cells.count }
    var cellsWithoutIcon: Int { cells.values.filter { !$0.hasIcon }.count }
    /// A built cell (tests).
    func cell(_ key: String) -> OEMTypeCell? { cells[key] }
    var cardFrames: [Card] { cards }

    /// The wheel over the panel scrolls its cards; returns whether they moved.
    @discardableResult func scroll(by delta: CGFloat) -> Bool {
        guard area.scroll(by: delta) else { return false }
        updateRows(notify: true)
        return true
    }

    /// The canvas's state changed in place (a type shown or hidden, a tick,
    /// a map switch, the progress turned read-only, sharing): the built
    /// cells, the eyes and the switches follow; nothing is built.
    func sync(shown: Set<String>, editable: Bool, display: OEMDisplay, hidesCollected hides: Bool, sharing: Bool, canShare: Bool, counts: Bool) {
        model.shown = shown; model.editable = editable; model.display = display
        model.hidesCollected = hides; model.sharing = sharing; model.canShare = canShare
        for (key, cell) in cells {
            cell.set(shown: shown.contains(key), collected: counts ? collected(key) : cell.collected, total: cell.total)
            cell.isEnabled = editable
        }
        for section in model.sections { syncEye(section) }
        for (toggle, on) in [(stacksSwitch, display.stacks), (bordersSwitch, display.showsBorders), (namesSwitch, display.showsNames), (hidesCollected, hides)] {
            toggle.setOn(on, animated: false); toggle.isEnabled = editable
        }
        share.setOn(sharing, animated: false); share.isEnabled = canShare
    }

    /// One map switch pressed: the canvas saves the switches (and may refuse, then `sync` puts them back).
    private func setDisplay(_ change: (inout OEMDisplay) -> Void) {
        var next = model.display
        change(&next)
        onSetDisplay?(next)
    }

    /// Scrolls a card's header and its first row of cells into view (a card
    /// opened near the bottom).
    func reveal(_ sub: String) {
        guard let card = cards.first(where: { $0.sub == sub }) else { return }
        let before = area.offset
        area.reveal(CGRect(x: 0, y: card.header.minY, width: card.frame.width, height: (card.cells.first?.maxY ?? card.header.maxY) - card.header.minY))
        if area.offset != before { updateRows(notify: true) }
    }

    /// Icons that landed after the panel was built fill the cells in view.
    func refreshIcons() {
        for (key, cell) in cells where !cell.hasIcon { cell.setIcon(icon(key)) }
    }

    /// Another region, its points landing, or a card opened or closed: the
    /// cards are laid out and built again; the scroll stays at `offset`.
    func reload(_ next: Model, offset: CGFloat) {
        model = next
        HUDMotion.perform { message.text = next.message ?? "" }
        build(offset: offset)
        onControlsChanged?()
    }

    // MARK: Building

    private func build(offset: CGFloat) {
        HUDMotion.perform { cardsLayer.sublayers?.forEach { $0.removeFromSuperlayer() } }
        (headers as [HUDControl] + Array(eyes.values) + (intelHub.map { [$0] } ?? []) + Array(cells.values)).forEach { $0.clearInteractionState() }
        headers = []; eyes = [:]; intelHub = nil; cells = [:]
        let sections = model.message == nil ? model.sections : []
        let counts = sections.map { (sub: $0.sub, count: $0.types.count) }
        var laid = Self.layout(counts, open: model.open, width: area.layer.bounds.width)
        area.setContentHeight(laid.height)
        // The bar takes its strip once the cards overflow: lay them out in the width left.
        if area.maximumOffset > 0 { laid = Self.layout(counts, open: model.open, width: area.contentWidth) }
        cards = laid.cards
        area.setContentHeight(laid.height)
        area.setOffset(offset)
        HUDMotion.perform { message.isHidden = model.message == nil }
        for (section, card) in zip(sections, cards) {
            let plate = HUDLayer.plain("oem.panel.card")
            let eye = HUDIconButton(id: "oem.filter.section." + section.sub + ".all", label: "", icon: .eye, env: env)
            let header = OEMSectionHeader(section: section, open: model.open.contains(section.sub), width: card.header.width,
                                          eyeSide: eye.layer.bounds.width, env: env)
            HUDMotion.perform {
                plate.frame = card.frame
                plate.backgroundColor = HUDColor.control
                plate.borderWidth = 1; plate.borderColor = HUDColor.ringField
                header.layer.frame.origin = card.header.origin
                eye.layer.frame.origin = CGPoint(x: header.eyeOrigin.x, y: card.header.minY + header.eyeOrigin.y)
                [plate, header.layer, eye.layer].forEach(cardsLayer.addSublayer)
            }
            header.onActivate = { [weak self] in self?.onToggleOpen?(section.sub) }
            eye.onActivate = { [weak self, weak eye] in
                guard let self, let eye else { return }
                self.onSetSection?(section.sub, !eye.isOn)
            }
            headers.append(header); eyes[section.sub] = eye
            syncEye(section)
            if section.sub == OEMRules.Panel.intelHubSection {
                // OEM's Intel Hub beside the Archives title; it never opens or closes the card.
                let hub = HUDButton(id: "oem.filter.intel", title: L10n.text("OEM Intel Hub", "收集专题"), icon: .ext, kind: .secondary, size: .small, env: env)
                hub.onActivate = { [weak self] in self?.onOpenIntelHub?() }
                let origin = header.placeAccessory(width: hub.preferredWidth)
                hub.place(at: CGPoint(x: card.header.minX + origin.x, y: card.header.minY + (card.header.height - HUDButton.Size.small.height) / 2))
                HUDMotion.perform { cardsLayer.addSublayer(hub.layer) }
                intelHub = hub
            }
        }
        updateRows(notify: false)
        env.applyScale(to: cardsLayer)
    }

    private func syncEye(_ section: Section) {
        guard let eye = eyes[section.sub] else { return }
        let count = section.types.filter(model.shown.contains).count
        eye.isOn = count == section.types.count
        eye.setIcon(count == 0 ? .eyeoff : .eye)
        eye.label = eye.isOn ? L10n.text("Hide all", "全部隐藏") : L10n.text("Show all", "全部显示")
        eye.isEnabled = model.editable
    }

    /// Builds the cell rows within the view (plus the prefetch rows) and drops the rest.
    private func updateRows(notify: Bool) {
        let rules = OEMRules.Panel.self, pitch = rules.cellHeight + HUDMetric.rowGap
        let reach = CGFloat(rules.prefetchRows) * pitch
        let window = CGRect(x: 0, y: area.offset - reach, width: area.layer.bounds.width, height: area.layer.bounds.height + 2 * reach)
        var wanted: [String: CGRect] = [:]
        for (section, card) in zip(model.message == nil ? model.sections : [], cards) {
            for (key, rect) in zip(section.types, card.cells) where rect.intersects(window) { wanted[key] = rect }
        }
        var changed = false
        for (key, cell) in cells where wanted[key] == nil {
            cell.clearInteractionState()
            HUDMotion.perform { cell.layer.removeFromSuperlayer() }
            cells[key] = nil; changed = true
        }
        for (key, rect) in wanted where cells[key] == nil {
            let total = totals(key)
            let cell = OEMTypeCell(key: key, title: names(key), size: rect.size, icon: icon(key), shown: model.shown.contains(key),
                                   collected: collected(key), total: total, env: env)
            cell.isEnabled = model.editable
            cell.onActivate = { [weak self] in self?.onToggleType?(key) }
            HUDMotion.perform { cell.layer.frame = rect; cardsLayer.addSublayer(cell.layer) }
            env.applyScale(to: cell.layer)
            cells[key] = cell; changed = true
        }
        // Routing order: each header with its eye (and Intel Hub) above it, the cells, the footer.
        var next: [HUDControl] = []
        for (index, header) in headers.enumerated() {
            next.append(header)
            if model.sections.indices.contains(index), let eye = eyes[model.sections[index].sub] { next.append(eye) }
            if model.sections.indices.contains(index), model.sections[index].sub == OEMRules.Panel.intelHubSection, let intelHub { next.append(intelHub) }
        }
        for (section, _) in zip(model.message == nil ? model.sections : [], cards) {
            next += section.types.compactMap { cells[$0] }
        }
        next += [stacksSwitch, bordersSwitch, namesSwitch, hidesCollected, share]
        [stacksSwitch, bordersSwitch, namesSwitch, hidesCollected].forEach { $0.isEnabled = model.editable }
        share.isEnabled = model.canShare
        controls = next
        if changed, notify { onControlsChanged?() }
    }
}

/// A card's header: OEM's category icon, the title in capitals, and the
/// yellow caret that turns over while the card is open. The whole row opens
/// or closes the card; the eye and the Intel Hub sit over it as their own controls.
final class OEMSectionHeader: HUDControl {
    private let glyph: HUDIconLayer
    private let title: HUDTextLayer
    private let caret: CAShapeLayer
    /// The whole row lightens on hover, as the HUD's tabs do.
    private let hoverFill = HUDLayer.plain("oem.panel.header.hover")
    private let open: Bool
    /// The eye button's top-left corner in the header.
    let eyeOrigin: CGPoint

    init(section: OEMFilterPanel.Section, open: Bool, width: CGFloat, eyeSide: CGFloat, env: HUDDesignEnvironment) {
        self.open = open
        let rules = OEMRules.Panel.self, gap = HUDMetric.rowGap, height = rules.headerHeight
        let caretCentre = CGPoint(x: width - rules.inset - HUDDropdown.caretSize.width / 2, y: height / 2)
        eyeOrigin = CGPoint(x: caretCentre.x - HUDDropdown.caretSize.width / 2 - rules.inset - eyeSide, y: (height - eyeSide) / 2)
        var style = HUDType.tab
        style.uppercase = true
        title = HUDTextLayer(section.title, style: style)
        glyph = HUDIconLayer(section.icon, size: rules.categoryIcon, color: style.color)
        caret = HUDDropdown.caretLayer("oem.panel.caret", size: HUDDropdown.caretSize, position: caretCentre)
        super.init(id: "oem.filter.section." + section.sub, label: section.title, env: env)
        // The icon centres over the cells' icon column; the title starts where the cells' names do.
        let textX = gap + rules.cellPadding + OEMRules.Layout.cardIcon + gap
        HUDMotion.perform {
            layer.bounds = CGRect(x: 0, y: 0, width: width, height: height)
            hoverFill.frame = layer.bounds
            hoverFill.backgroundColor = HUDColor.foreground(0.06); hoverFill.opacity = 0
            glyph.position = CGPoint(x: gap + rules.cellPadding + OEMRules.Layout.cardIcon / 2, y: height / 2)
            title.lineFrame = CGRect(x: textX, y: (height - style.size) / 2, width: max(0, eyeOrigin.x - gap - textX), height: style.size)
            [hoverFill, glyph, title, caret].forEach(layer.addSublayer)
        }
        HUDDropdown.renderCaret(caret, open: open, hovered: false, env: env)
        setTarget(layer.bounds)
    }

    /// Room for a control `width` wide right of the title (the Intel Hub):
    /// the title gives way, and the control's left edge is returned.
    func placeAccessory(width: CGFloat) -> CGPoint {
        let gap = HUDMetric.rowGap, start = title.lineFrame.minX
        let room = max(0, eyeOrigin.x - gap - width - gap - start)
        let titleWidth = min(ceil(title.preferredWidth) + 1, room)
        HUDMotion.perform { title.lineFrame.size.width = titleWidth }
        return CGPoint(x: start + titleWidth + gap, y: 0)
    }

    override func hoverChanged() {
        let on = isHovered && isEnabled
        HUDMotion.animate(hoverFill, "opacity", to: Float(on ? 1 : 0), duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
        HUDDropdown.renderCaret(caret, open: open, hovered: on, env: env)
    }
    override var accessibilityRole: HUDAccessibilityItem.Role? { .toggle(open) }
}

/// One type in a card: its icon, name and collected / total. Shown, it has
/// OEM's grey fill, a light bar down its left edge and the collected share
/// in yellow from the left; complete, the fill turns orange and the bar
/// yellow; hidden, it keeps OEM's look with no fill, not dimmed.
final class OEMTypeCell: HUDControl {
    let key: String
    private(set) var isShown: Bool
    private(set) var collected: Int
    let total: Int
    private let fill = HUDLayer.plain("oem.cell.fill")
    private let progress = HUDLayer.plain("oem.cell.progress")
    private let bar = HUDLayer.plain("oem.cell.bar")
    private let iconLayer = HUDLayer.plain("oem.cell.icon")
    private let name: HUDTextLayer
    private let count: HUDTextLayer
    private let title: String

    init(key: String, title: String, size: CGSize, icon: CGImage?, shown: Bool, collected: Int, total: Int, env: HUDDesignEnvironment) {
        self.key = key; self.title = title; isShown = shown; self.collected = collected; self.total = total
        let rules = OEMRules.Panel.self, gap = HUDMetric.rowGap, side = OEMRules.Layout.cardIcon
        let nameStyle = HUDType.dropdownValue, countStyle = HUDType.readout
        name = HUDTextLayer(title, style: nameStyle)
        count = HUDTextLayer("", style: countStyle)
        super.init(id: "oem.filter.type." + key, label: title, env: env)
        let textX = rules.cellPadding + side + gap, textWidth = max(0, size.width - textX - rules.cellPadding)
        let block = nameStyle.size + rules.cellPadding + countStyle.size, top = (size.height - block) / 2
        HUDMotion.perform {
            layer.bounds = CGRect(origin: .zero, size: size)
            fill.frame = layer.bounds
            bar.frame = CGRect(x: 0, y: 0, width: rules.barWidth, height: size.height)
            iconLayer.frame = CGRect(x: rules.cellPadding, y: (size.height - side) / 2, width: side, height: side)
            iconLayer.contentsGravity = .resizeAspect
            iconLayer.contents = icon
            // OEM's icons are drawn for its dark map: on the light Theme's cells they sit on the map's dark well.
            iconLayer.backgroundColor = HUDColor.isLight ? WorldMapCanvas.well : nil
            name.lineFrame = CGRect(x: textX, y: top, width: textWidth, height: nameStyle.size)
            count.lineFrame = CGRect(x: textX, y: top + nameStyle.size + rules.cellPadding, width: textWidth, height: countStyle.size)
            [fill, progress, bar, iconLayer, name, count].forEach(layer.addSublayer)
        }
        render()
        setTarget(layer.bounds)
    }

    var hasIcon: Bool { iconLayer.contents != nil }
    /// The name's line box in the cell (tests check it ends inside the cell).
    var nameFrame: CGRect { name.lineFrame }
    var isComplete: Bool { total > 0 && collected >= total }

    func setIcon(_ image: CGImage?) { HUDMotion.perform { iconLayer.contents = image } }

    func set(shown: Bool, collected: Int, total: Int) {
        guard shown != isShown || collected != self.collected else { return }
        isShown = shown; self.collected = collected
        render()
    }

    private func render() {
        let rules = OEMRules.Panel.self, hovered = isHovered && isEnabled
        let share = total > 0 ? min(1, CGFloat(collected) / CGFloat(total)) : 0
        label = title + " " + String(collected) + "/" + String(total)
        HUDMotion.perform {
            fill.backgroundColor = isShown ? (hovered ? HUDColor.secondaryButtonHover : HUDColor.secondaryButton) : HUDColor.clear
            bar.isHidden = !isShown
            bar.backgroundColor = isComplete ? HUDColor.yellow : HUDColor.textOnDark
            progress.isHidden = !isShown || share == 0
            progress.frame = CGRect(x: 0, y: 0, width: layer.bounds.width * (isComplete ? 1 : share), height: layer.bounds.height)
            progress.backgroundColor = isComplete ? HUDColor.orange.copy(alpha: rules.completeAlpha) : HUDColor.yellow.copy(alpha: rules.progressAlpha)
            count.text = String(collected) + "/" + String(total)
            count.color = isComplete ? HUDColor.foreground(1) : HUDColor.caption
        }
    }

    override func hoverChanged() { render(); applyHoverMotion(lift: 1, pressScale: 0.965, brighten: nil) }
    override func pressChanged() { applyHoverMotion(lift: 1, pressScale: 0.965, brighten: nil) }
    override func enabledChanged() { HUDMotion.perform { layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity } }
    override var accessibilityRole: HUDAccessibilityItem.Role? { .toggle(isShown) }
}
