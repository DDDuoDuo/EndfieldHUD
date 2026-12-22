import AppKit
import QuartzCore

/// The OEM map's filter panel, rebuilt like OEM's website (PLAN.md section
/// 1, D8): over the disc's left and centre (`OEMRules.Panel.frame`), on the
/// point card's plate. One raised card per category of the shown region in
/// OEM's order, each a header (OEM's category icon, its title in OEM's
/// words, an eye that shows or hides the whole category in every region,
/// lit while every type of the card shows, the yellow caret; the
/// Archives card also opens OEM's Intel Hub) and, when open, a grid of the
/// region's types: icon, name and collected / total. A cell shows or hides
/// its type; hidden cells keep OEM's look (no fill, not dimmed). The pinned
/// footer holds the satellite dropdown beside three switches (Stack markers, Area
/// borders, Place names: 点位聚合, 地区边界显示, 地区名称显示), each a label
/// over its switch, and under them Hide collected and Share live location.
///
/// While the 3D Map is chosen, its own card stands first ("3D Map", OEM's 3D
/// view icon): a cell for the landmarks and one per link kind of the shown
/// level in OEM's legend order, each with its look, showing or hiding it
/// (no count); its eye shows or hides them all, and it never closes. The
/// Area borders switch is greyed there (the 3D Map draws no borders).
///
/// The cards scroll with the wheel; only the cell rows in view (plus
/// `OEMRules.Panel.prefetchRows` either side) are built, the rest dropped as
/// they leave, so a card of 50 types costs a few rows. The panel only draws:
/// the canvas owns the state and passes every change back through the
/// callbacks, and plays Map & Operation's panel moves on it (`enteringRows`).
/// A card opened or closed by hand moves (`reload`).
final class OEMFilterPanel {
    /// A card: a sub-category of the region, OEM's title and icon, and its
    /// types with points here (Atlos order).
    struct Section: Equatable {
        let sub: String
        let title: String
        let icon: HUDIcon
        let types: [String]
        /// Its cells count collected / total (the 3D Map's card does not).
        var counted = true
        /// Cells that switch the view rather than show a layer (the 3D card's Overview): the eye leaves them alone.
        var switches: Set<String> = []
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
        /// The area borders show on the map shown (not on the 3D Map): else their switch is greyed.
        var bordersApply = true
        var hasLighting = false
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
    /// Each card's layers in one group at its frame (its plate, header, eye,
    /// Intel Hub and the cells built), so the card moves as one; and its plate.
    private var groups: [String: CALayer] = [:]
    private var plates: [String: CALayer] = [:]
    /// Each eye's glyph as drawn: eye-off while none of its card's layers shows.
    private var eyesShowingNone: [String: Bool] = [:]
    /// The pinned footer's two rows (the map switches, then Hide collected and Share live location).
    private let footerRows = [HUDLayer.plain("oem.panel.switches"), HUDLayer.plain("oem.panel.toggles")]
    private let message: HUDTextLayer
    /// The map switches, in the footer's order.
    private let stacksSwitch: HUDToggle
    private let bordersSwitch: HUDToggle
    private let namesSwitch: HUDToggle
    let lighting: HUDDropdown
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
        // Size the field for its widest translation, so changing the selection
        // never shifts the switches or truncates the saved value.
        let widest = OEMLighting.allCases.map(\.title).max { HUDText.width($0, rowStyle) < HUDText.width($1, rowStyle) }
        lighting = HUDDropdown(id: "oem.filter.lighting", label: L10n.text("Satellite", "卫星"),
                               value: widest ?? model.display.lighting.title, size: .small, env: env)
        lighting.setValue(model.display.lighting.title)
        let line = HUDLayer.plain("oem.panel.separator")
        // Reserve space for the dropdown, then split the remaining width equally between the switches.
        var rowLayers: [[CALayer]] = [[line], []]
        let switches = [stacksSwitch, bordersSwitch, namesSwitch]
        let width = frame.width - 2 * rules.inset
        let field = max(lighting.layer.bounds.width, ceil(HUDText.width(lighting.label, rowStyle)))
        let column = (width - field) / CGFloat(switches.count) - gap
        for (index, control) in (switches as [HUDControl] + [lighting]).enumerated() {
            let left = rules.inset + CGFloat(index) * (column + gap)
            let label = HUDTextLayer(control.label, style: rowStyle)
            label.minimumScale = HUDMetric.lineFitMinimumScale
            label.lineFrame = CGRect(x: left, y: switchLabelTop, width: control === lighting ? field : column, height: rowStyle.size)
            control.layer.frame.origin = CGPoint(x: left, y: switchTop)
            rowLayers[0] += [label, control.layer]
        }
        // The second row shares the first row's column edges.
        let pairs = [(hidesCollected, stacksSwitch.layer.frame.minX, bordersSwitch.layer.frame.minX),
                     (share, namesSwitch.layer.frame.minX, lighting.layer.frame.maxX - HUDToggle.size.width)]
        for (toggle, left, switchLeft) in pairs {
            let label = HUDTextLayer(toggle.label, style: rowStyle)
            label.minimumScale = HUDMetric.lineFitMinimumScale
            label.lineFrame = CGRect(x: left, y: footerTop + (HUDToggle.size.height - rowStyle.size) / 2,
                                     width: switchLeft - left - gap, height: rowStyle.size)
            toggle.layer.frame.origin = CGPoint(x: switchLeft, y: footerTop)
            rowLayers[1] += [label, toggle.layer]
        }
        HUDMotion.perform {
            layer.frame = frame
            layer.backgroundColor = HUDColor.panel
            layer.borderWidth = 1; layer.borderColor = HUDColor.ringField
            line.frame = CGRect(x: rules.inset, y: switchLabelTop - rules.separator / 2, width: frame.width - 2 * rules.inset, height: 1)
            line.backgroundColor = HUDColor.separator
            area.content.addSublayer(cardsLayer)
            layer.addSublayer(area.layer)
            // Each footer row spans the panel, so its layers keep the panel's coordinates.
            for (row, layers) in zip(footerRows, rowLayers) {
                row.frame = layer.bounds
                layers.forEach(row.addSublayer)
                layer.addSublayer(row)
            }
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

    /// The wheel over the panel scrolls its cards at once, cutting a scroll
    /// glide that still runs (a card's reveal); returns whether they moved.
    @discardableResult func scroll(by delta: CGFloat) -> Bool {
        let before = area.offset
        area.setOffset(before + delta, animated: false, env: env)
        guard area.offset != before else { return false }
        updateRows(notify: true)
        return true
    }

    /// The canvas's state changed in place (a type shown or hidden, a tick,
    /// a map switch, the progress turned read-only, sharing): the built
    /// cells, the eyes and the switches follow; nothing is built.
    func sync(shown: Set<String>, editable: Bool, display: OEMDisplay, hidesCollected hides: Bool, sharing: Bool, canShare: Bool,
              bordersApply: Bool, counts: Bool) {
        model.shown = shown; model.editable = editable; model.display = display
        model.hidesCollected = hides; model.sharing = sharing; model.canShare = canShare; model.bordersApply = bordersApply
        for (key, cell) in cells {
            cell.set(shown: shown.contains(key), collected: counts ? collected(key) : cell.collected, total: cell.total)
            cell.isEnabled = editable
        }
        for section in model.sections { syncEye(section, animated: true) }
        for (toggle, on) in [(stacksSwitch, display.stacks), (bordersSwitch, display.showsBorders), (namesSwitch, display.showsNames), (hidesCollected, hides)] {
            toggle.setOn(on, animated: false); toggle.isEnabled = editable
        }
        bordersSwitch.isEnabled = editable && bordersApply
        lighting.isEnabled = editable && model.hasLighting
        lighting.setValue(display.lighting.title)
        share.setOn(sharing, animated: false); share.isEnabled = canShare
    }

    /// One map switch pressed: the canvas saves the switches (and may refuse, then `sync` puts them back).
    private func setDisplay(_ change: (inout OEMDisplay) -> Void) {
        var next = model.display
        change(&next)
        onSetDisplay?(next)
    }

    /// Icons that landed after the panel was built fill the cells in view.
    func refreshIcons() {
        for (key, cell) in cells where !cell.hasIcon { cell.setIcon(icon(key)) }
    }

    /// Another region, its points landing, or a card opened or closed: the
    /// cards are laid out and built again; the scroll stays at `offset`, or
    /// moves to show `reveal`'s header and its first row of cells (a card
    /// opened near the bottom). `animated` (a card opened or closed by hand)
    /// carries the cards on from where they showed: each glides to its new
    /// place, a plate grows or shrinks from its top and its caret turns, the
    /// opened card's cells fade in one after another, the closed card's fade
    /// out, and the scroll glides.
    func reload(_ next: Model, offset: CGFloat, animated: Bool = false, reveal: String? = nil) {
        let moves = animated && !env.reducesMotion
        let shown = moves ? shownCards : [:]
        // The closed cards' cells stay drawn to fade out (their controls go now).
        let closing = moves ? model.open.subtracting(next.open) : []
        let leaving = cells.filter { key, _ in model.sections.contains { closing.contains($0.sub) && $0.types.contains(key) } }.values
        let kept = leaving.map { cell in (layer: cell.layer, sub: model.sections.first { $0.types.contains(cell.key) }?.sub ?? "") }
        leaving.forEach { cell in cell.clearInteractionState(); cells[cell.key] = nil }
        let opened = moves ? next.open.subtracting(model.open) : []
        model = next
        HUDMotion.perform { message.text = next.message ?? "" }
        build(offset: offset)
        if let reveal, let card = cards.first(where: { $0.sub == reveal }) {
            area.reveal(CGRect(x: 0, y: card.header.minY, width: card.frame.width, height: (card.cells.first?.maxY ?? card.header.maxY) - card.header.minY))
            updateRows(notify: false)
        }
        if moves { carry(shown, opened: opened, leaving: kept) }
        onControlsChanged?()
    }

    /// Where each card showed, as on screen: its group's origin, its plate's
    /// height and its caret's turn.
    private var shownCards: [String: (origin: CGPoint, height: CGFloat, caret: CATransform3D)] {
        var shown: [String: (origin: CGPoint, height: CGFloat, caret: CATransform3D)] = [:]
        for (card, header) in zip(cards, headers) {
            guard let group = groups[card.sub], let plate = plates[card.sub] else { continue }
            shown[card.sub] = ((group.presentation() ?? group).frame.origin, (plate.presentation() ?? plate).bounds.height, header.shownCaret)
        }
        return shown
    }

    /// The cards just built carry on from where they showed (`reload`).
    private func carry(_ shown: [String: (origin: CGPoint, height: CGFloat, caret: CATransform3D)], opened: Set<String>,
                       leaving: [(layer: CALayer, sub: String)]) {
        for (index, card) in cards.enumerated() {
            guard let group = groups[card.sub], let plate = plates[card.sub], let was = shown[card.sub] else { continue }
            if was.origin != card.frame.origin {
                HUDMotion.perform { group.frame.origin = was.origin }
                HUDMotion.glide(group, to: card.frame.origin, env: env)
            }
            if was.height != card.frame.height {
                HUDMotion.perform { plate.bounds.size.height = was.height }
                HUDMotion.animate(plate, "bounds.size.height", to: card.frame.height, duration: HUDDuration.listSlide, timing: HUDEasing.listSlide, env: env)
            }
            if headers.indices.contains(index) { headers[index].turnCaret(from: was.caret) }
        }
        // The scroll glides from where it showed (a reveal, or a shorter list's last offset).
        area.setOffset(area.offset, animated: true, env: env)
        for section in model.sections where opened.contains(section.sub) {
            HUDMotion.stagger(section.types.compactMap { cells[$0]?.layer }, from: .zero, env: env)
        }
        guard !leaving.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setCompletionBlock { HUDMotion.perform { leaving.forEach { $0.layer.removeFromSuperlayer() } } }
        for (layer, sub) in leaving {
            let shownOpacity = (layer.presentation() ?? layer).opacity
            layer.removeAnimation(forKey: "hud.enter")
            HUDMotion.perform { groups[sub]?.addSublayer(layer) }
            HUDMotion.animate(layer, "opacity", to: Float(0), duration: HUDDuration.leave, timing: HUDEasing.ease, env: env, shown: shownOpacity)
        }
        CATransaction.commit()
    }

    /// The layers that come in one after another as the panel opens: the
    /// cards in view, top to bottom, then the footer's rows.
    var enteringRows: [CALayer] {
        cards.filter { $0.frame.intersects(visibleRect) }.compactMap { groups[$0.sub] } + footerRows
    }

    // MARK: Building

    private func build(offset: CGFloat) {
        HUDMotion.perform { cardsLayer.sublayers?.forEach { $0.removeFromSuperlayer() } }
        (headers as [HUDControl] + Array(eyes.values) + (intelHub.map { [$0] } ?? []) + Array(cells.values)).forEach { $0.clearInteractionState() }
        headers = []; eyes = [:]; intelHub = nil; cells = [:]; groups = [:]; plates = [:]; eyesShowingNone = [:]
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
            let group = HUDLayer.plain("oem.panel.card.group"), plate = HUDLayer.plain("oem.panel.card")
            let eye = HUDIconButton(id: "oem.filter.section." + section.sub + ".all", label: "", icon: .eye, env: env)
            let header = OEMSectionHeader(section: section, open: model.open.contains(section.sub), width: card.header.width,
                                          eyeSide: eye.layer.bounds.width, env: env)
            // The header in the group's coordinates.
            let top = CGPoint(x: card.header.minX - card.frame.minX, y: card.header.minY - card.frame.minY)
            // The eye takes its state before it joins the panel, so a card built again shows its look at once
            // (`HUDIconButton.applyStyle`): an eye that is on does not fade in from dark at each rebuild
            eyes[section.sub] = eye
            syncEye(section, animated: false)
            HUDMotion.perform {
                group.frame = card.frame
                // The plate grows and shrinks from its top as the card opens and closes.
                plate.anchorPoint = .zero
                plate.frame = CGRect(origin: .zero, size: card.frame.size)
                plate.backgroundColor = HUDColor.control
                plate.borderWidth = 1; plate.borderColor = HUDColor.ringField
                header.layer.frame.origin = top
                eye.layer.frame.origin = CGPoint(x: top.x + header.eyeOrigin.x, y: top.y + header.eyeOrigin.y)
                [plate, header.layer, eye.layer].forEach(group.addSublayer)
                cardsLayer.addSublayer(group)
            }
            header.onActivate = { [weak self] in self?.onToggleOpen?(section.sub) }
            eye.onActivate = { [weak self, weak eye] in
                guard let self, let eye else { return }
                self.onSetSection?(section.sub, !eye.isOn)
            }
            headers.append(header)
            groups[section.sub] = group; plates[section.sub] = plate
            if section.sub == OEMRules.Panel.intelHubSection {
                // OEM's Intel Hub beside the Archives title; it never opens or closes the card.
                let hub = HUDButton(id: "oem.filter.intel", title: L10n.text("OEM Intel Hub", "收集专题"), icon: .ext, kind: .secondary, size: .small, env: env)
                hub.onActivate = { [weak self] in self?.onOpenIntelHub?() }
                let origin = header.placeAccessory(width: hub.preferredWidth)
                hub.place(at: CGPoint(x: top.x + origin.x, y: top.y + (card.header.height - HUDButton.Size.small.height) / 2))
                HUDMotion.perform { group.addSublayer(hub.layer) }
                intelHub = hub
            }
        }
        updateRows(notify: false)
        env.applyScale(to: cardsLayer)
    }

    /// The eye: on while every layer cell of the card shows (a view switch
    /// counts for none), off while none shows; with no layer cell it does
    /// nothing. `animated` (a press), its plate fades by itself and its glyph
    /// cross-fades between eye and eye-off over `HUDDuration.toggleLabel`.
    private func syncEye(_ section: Section, animated: Bool) {
        guard let eye = eyes[section.sub] else { return }
        let layers = section.types.filter { !section.switches.contains($0) }
        let count = layers.filter(model.shown.contains).count, showsNone = count == 0
        if animated, eyesShowingNone[section.sub] != showsNone { HUDMotion.crossFade(eye.layer, duration: HUDDuration.toggleLabel, env: env) }
        eyesShowingNone[section.sub] = showsNone
        eye.isOn = !layers.isEmpty && count == layers.count
        eye.setIcon(showsNone ? .eyeoff : .eye)
        eye.label = eye.isOn ? L10n.text("Hide all", "全部隐藏") : L10n.text("Show all", "全部显示")
        eye.isEnabled = model.editable && !layers.isEmpty
    }

    /// Builds the cell rows within the view (plus the prefetch rows) and drops the rest.
    private func updateRows(notify: Bool) {
        let rules = OEMRules.Panel.self, pitch = rules.cellHeight + HUDMetric.rowGap
        let reach = CGFloat(rules.prefetchRows) * pitch
        let window = CGRect(x: 0, y: area.offset - reach, width: area.layer.bounds.width, height: area.layer.bounds.height + 2 * reach)
        var wanted: [String: (rect: CGRect, counted: Bool, card: CGRect, sub: String)] = [:]
        for (section, card) in zip(model.message == nil ? model.sections : [], cards) {
            for (key, rect) in zip(section.types, card.cells) where rect.intersects(window) { wanted[key] = (rect, section.counted, card.frame, section.sub) }
        }
        var changed = false
        for (key, cell) in cells where wanted[key] == nil {
            cell.clearInteractionState()
            HUDMotion.perform { cell.layer.removeFromSuperlayer() }
            cells[key] = nil; changed = true
        }
        for (key, item) in wanted where cells[key] == nil {
            let rect = item.rect, total = item.counted ? totals(key) : 0
            let cell = OEMTypeCell(key: key, title: names(key), size: rect.size, icon: icon(key), shown: model.shown.contains(key),
                                   collected: item.counted ? collected(key) : 0, total: total, counted: item.counted, env: env)
            cell.isEnabled = model.editable
            cell.onActivate = { [weak self] in self?.onToggleType?(key) }
            // In its card's group, in the group's coordinates.
            HUDMotion.perform { cell.layer.frame = rect.offsetBy(dx: -item.card.minX, dy: -item.card.minY); groups[item.sub]?.addSublayer(cell.layer) }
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
        next += [stacksSwitch, bordersSwitch, namesSwitch, lighting, hidesCollected, share]
        lighting.isEnabled = model.editable && model.hasLighting
        [stacksSwitch, bordersSwitch, namesSwitch, hidesCollected].forEach { $0.isEnabled = model.editable }
        bordersSwitch.isEnabled = model.editable && model.bordersApply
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
        // Built pointing its way: only a card opened or closed by hand turns it (`turnCaret`).
        HUDDropdown.renderCaret(caret, open: open, hovered: false, animated: false, env: env)
        setTarget(layer.bounds)
    }

    /// The caret's turn as drawn now (the next header's `turnCaret`).
    var shownCaret: CATransform3D { (caret.presentation() ?? caret).transform }

    /// A header built for a card opened or closed by hand: its caret turns
    /// on from the way the last header's showed (`HUDDuration.caret`), so a
    /// quick second press turns it back from where it stands.
    func turnCaret(from shown: CATransform3D) {
        guard !CATransform3DEqualToTransform(shown, caret.transform) else { return }
        HUDMotion.perform { caret.transform = shown }
        HUDDropdown.renderCaret(caret, open: open, hovered: false, env: env)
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
/// yellow; hidden, it keeps OEM's look with no fill, not dimmed. Its fill
/// fades lighter under the pointer, a press gives the HUD's press feedback,
/// and a change (shown or hidden, a new count) fades from the look it had.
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

    /// Its count line and share show (a type's points); off, the name stands alone (the 3D Map's card).
    let counted: Bool

    init(key: String, title: String, size: CGSize, icon: CGImage?, shown: Bool, collected: Int, total: Int, counted: Bool = true,
         env: HUDDesignEnvironment) {
        self.key = key; self.title = title; isShown = shown; self.collected = collected; self.total = total; self.counted = counted
        let rules = OEMRules.Panel.self, gap = HUDMetric.rowGap, side = OEMRules.Layout.cardIcon
        let nameStyle = HUDType.dropdownValue, countStyle = HUDType.readout
        name = HUDTextLayer(title, style: nameStyle)
        count = HUDTextLayer("", style: countStyle)
        super.init(id: "oem.filter.type." + key, label: title, env: env)
        let textX = rules.cellPadding + side + gap, textWidth = max(0, size.width - textX - rules.cellPadding)
        // With no count line, a long name takes a second line (cut only past it).
        let nameLines = counted ? 1 : max(1, HUDText.lines(HUDText.attributed([HUDText.Run(title, nameStyle)], language: HUDTextLanguage.tag()),
                                                         width: textWidth, maximumLines: rules.uncountedNameLines, truncate: true).count)
        let nameHeight = nameLines == 1 ? nameStyle.size : nameStyle.size * nameStyle.lineHeight * CGFloat(nameLines)
        if nameLines > 1 { name.maximumLines = nameLines }
        let block = counted ? nameStyle.size + rules.cellPadding + countStyle.size : nameHeight, top = (size.height - block) / 2
        HUDMotion.perform {
            layer.bounds = CGRect(origin: .zero, size: size)
            fill.frame = layer.bounds
            bar.frame = CGRect(x: 0, y: 0, width: rules.barWidth, height: size.height)
            // The share grows from the left as points are collected.
            progress.anchorPoint = .zero
            progress.frame = CGRect(x: 0, y: 0, width: 0, height: size.height)
            iconLayer.frame = CGRect(x: rules.cellPadding, y: (size.height - side) / 2, width: side, height: side)
            iconLayer.contentsGravity = .resizeAspect
            iconLayer.contents = icon
            // OEM's icons are drawn for its dark map: on the light Theme's cells they sit on the map's dark well.
            iconLayer.backgroundColor = HUDColor.isLight ? WorldMapCanvas.well : nil
            name.lineFrame = CGRect(x: textX, y: top, width: textWidth, height: nameHeight)
            count.lineFrame = CGRect(x: textX, y: top + nameStyle.size + rules.cellPadding, width: textWidth, height: countStyle.size)
            [fill, progress, bar, iconLayer, name, count].forEach(layer.addSublayer)
        }
        render(duration: 0)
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
        render(duration: HUDDuration.toggleLabel)
    }

    /// The grey fill while shown, lighter under the pointer.
    private var fillColor: CGColor {
        isShown ? (isHovered && isEnabled ? HUDColor.secondaryButtonHover : HUDColor.secondaryButton) : HUDColor.clear
    }

    /// The look for the state: at once (`duration` 0, the cell built), else
    /// faded there from what shows, the count's text cross-fading.
    private func render(duration: CFTimeInterval) {
        let rules = OEMRules.Panel.self
        let share = total > 0 ? min(1, CGFloat(collected) / CGFloat(total)) : 0
        label = counted ? title + " " + String(collected) + "/" + String(total) : title
        let countText = counted ? String(collected) + "/" + String(total) : ""
        if duration > 0, count.text != countText { HUDMotion.crossFade(count, duration: duration, env: env) }
        let looks: [(part: CALayer, keyPath: String, value: Any)] = [
            (fill, "backgroundColor", fillColor),
            (bar, "opacity", Float(isShown ? 1 : 0)),
            (bar, "backgroundColor", isComplete ? HUDColor.yellow : HUDColor.textOnDark),
            (progress, "opacity", Float(isShown && share > 0 ? 1 : 0)),
            (progress, "bounds.size.width", layer.bounds.width * (isComplete ? 1 : share)),
            (progress, "backgroundColor", isComplete ? HUDColor.orange.copy(alpha: rules.completeAlpha)! : HUDColor.yellow.copy(alpha: rules.progressAlpha)!)]
        HUDMotion.perform {
            count.text = countText
            count.color = isComplete ? HUDColor.foreground(1) : HUDColor.caption
            // A cell being built has no fade to cancel: its look lands in this one transaction
            if duration <= 0 { looks.forEach { $0.part.setValue($0.value, forKeyPath: $0.keyPath) } }
        }
        guard duration > 0 else { return }
        for look in looks { HUDMotion.animate(look.part, look.keyPath, to: look.value, duration: duration, timing: HUDEasing.ease, env: env) }
    }

    override func hoverChanged() {
        HUDMotion.animate(fill, "backgroundColor", to: fillColor, duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
        applyHoverMotion(lift: 1, pressScale: 0.965, brighten: nil)
    }
    override func pressChanged() { applyHoverMotion(lift: 1, pressScale: 0.965, brighten: nil) }
    override func enabledChanged() { HUDMotion.perform { layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity } }
    override var accessibilityRole: HUDAccessibilityItem.Role? { .toggle(isShown) }
}

extension OEMFilterPanel {
    /// The 3D Map card's cell pictures, `side` box px square at `scale`: a
    /// link kind's line in OEM's colour, width and dash with its end mark;
    /// a bridge's line in the deck's ink (the rainbow bridge's in the deck's
    /// hues); the mechanisms' dashed path; the landmarks' 3D view glyph in
    /// their white. Nil for an unknown item.
    static func layerSwatch(_ item: String, side: CGFloat, scale: CGFloat) -> CGImage? {
        let pixels = Int((side * scale).rounded(.up)), scene = OEMRules.Scene.self
        guard pixels > 0, let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
                                              space: TerraOutlinePainter.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        // Core Graphics' y points up: the line runs from the lower left to the upper right.
        let inset = side * OEMRules.Panel.swatchInset, start = CGPoint(x: inset, y: inset), end = CGPoint(x: side - inset, y: side - inset)
        func line(_ colour: CGColor, _ stroke: OEMRules.Scene.Stroke) {
            ctx.setStrokeColor(colour)
            ctx.setLineWidth(CGFloat(stroke.width))
            ctx.setLineDash(phase: 0, lengths: stroke.dash > 0 ? [CGFloat(stroke.dash), CGFloat(stroke.gap)] : [])
            ctx.strokeLineSegments(between: [start, end])
        }
        if item == OEMRules.Panel.overviewItem {
            // OEM's white model: a see-through white block crossed by its hatch's diagonal bands.
            let block = CGRect(x: inset, y: inset, width: side - 2 * inset, height: side - 2 * inset), white = HUDColor.rgb(scene.landmarkTint)
            ctx.setFillColor(white.copy(alpha: CGFloat(OEMRules.Overview.hullFront)) ?? white)
            ctx.fill(block)
            ctx.clip(to: block)
            ctx.setFillColor(white)
            let stripes = OEMRules.Panel.overviewStripes, band = OEMRules.Overview.hatchBand, period = block.width * 2 / CGFloat(stripes)
            for k in 0..<(stripes + 1) {
                // A band from the upper left down to the lower right (Core Graphics' y points up).
                let start = block.minX + CGFloat(k) * period - block.height, from = CGFloat(band.lowerBound) * period, to = CGFloat(band.upperBound) * period
                ctx.addLines(between: [CGPoint(x: start + from, y: block.maxY), CGPoint(x: start + to, y: block.maxY),
                                       CGPoint(x: start + to + block.height, y: block.minY), CGPoint(x: start + from + block.height, y: block.minY)])
                ctx.fillPath()
            }
        } else if item == OEMRules.Panel.landmarksItem {
            let icon = HUDIcon.oemLayerPreview, box = icon.viewBox, factor = (side - 2 * inset) / max(box.width, box.height)
            ctx.translateBy(x: (side - box.width * factor) / 2, y: (side + box.height * factor) / 2)
            ctx.scaleBy(x: factor, y: -factor)
            ctx.setFillColor(HUDColor.rgb(scene.landmarkTint))
            for part in icon.parts { ctx.addPath(HUDIcon.path(part.svg)); ctx.fillPath() }
        } else if item == scene.mechanismPathsKey {
            line(HUDColor.rgb(scene.mechanismPath), scene.mechanismLine)
        } else if item == OEMLayerLevel.LinkKind.bridge.rawValue {
            line(HUDColor.rgb(scene.bridgeInk), scene.solidLine)
        } else if item == OEMLayerLevel.LinkKind.rainbowBridge.rawValue {
            // The deck shader's hues along the line.
            let hues = (0...2).map { step -> CGColor in
                let t = CGFloat(step) / 3, channel = { (shift: CGFloat) in 0.5 + 0.5 * cos(2 * .pi * (t + shift)) }
                return CGColor(srgbRed: channel(0), green: channel(2.0 / 3), blue: channel(1.0 / 3), alpha: 1)
            }
            guard let gradient = CGGradient(colorsSpace: TerraOutlinePainter.colorSpace, colors: hues as CFArray, locations: nil) else { return nil }
            ctx.setLineWidth(CGFloat(scene.solidLine.width))
            ctx.addLines(between: [start, end])
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
        } else if let style = scene.links[item] {
            line(HUDColor.rgb(style.colour), style.dashed ? scene.dashedLine : scene.solidLine)
            // The end mark at the far end, its side in box px, as the shaders draw it on OEM's 32-unit canvas.
            let mark = OEMRules.Scene.EndMark.self, size = CGFloat(style.end.size), unit = size / CGFloat(mark.canvas)
            let frame = CGRect(x: end.x - size / 2, y: end.y - size / 2, width: size, height: size)
            ctx.setFillColor(HUDColor.rgb(style.colour))
            switch style.end {
            case .triangle:
                let corners = mark.triangleCorners.map { CGPoint(x: frame.minX + CGFloat($0.x) * unit, y: frame.maxY - CGFloat($0.y) * unit) }
                ctx.addLines(between: corners)
                ctx.closePath()
                ctx.fillPath()
            case .circle:
                let radius = CGFloat(mark.circleRadius) * unit
                ctx.fillEllipse(in: CGRect(x: frame.midX - radius, y: frame.midY - radius, width: 2 * radius, height: 2 * radius))
            case .square:
                ctx.fill(frame)
            }
        } else {
            return nil
        }
        return ctx.makeImage()
    }
}
