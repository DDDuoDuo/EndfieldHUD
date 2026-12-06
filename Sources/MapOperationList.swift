import AppKit
import QuartzCore

/// The assignment list on the left of the disc (DESIGN §2 item 1; the demo's
/// `#left`, `renderLeft` and `toggleList`): the fold button, ASSIGNMENTS and
/// the count of listed items, the ACTIVE / CLEARED tabs (Q / E cycle them on
/// the wider map) and a window of `HUDListCard`s that scrolls. Page content
/// of the Map module (`WorldMapCanvas` builds it with the Terra page, on the
/// wider map and in a country view, where it lists that country's
/// assignments). Its layers stand in box px under `layer`, which covers the
/// content box from its origin. A tab switch changes the cards in place with
/// the app's sub-page motion (`switchTab`); the fold takes the tabs and
/// their Q / E keycaps away with the cards (`setFolded`).
///
/// Edits change the cards in place (`update`): a card whose look changed is
/// built again alone, the others move. The window builds the cards it shows
/// and `List.buildAhead` windows below as the offset comes near them; the
/// rest are VoiceOver buttons through the canvas (`unbuiltCards`).
final class MapOperationListColumn {
    enum Tab: Int { case active = 0, cleared = 1 }
    /// A card's × button's id: this and the assignment's ID.
    static let deletePrefix = "map.card.delete:"

    /// What a card shows (the demo's `.ac`).
    struct Card: Equatable {
        let id: UUID
        let sector: String
        let title: String
        let meta: String
        let percent: String
        let strip: String
        let status: MapOperationAssignments.Status
        let operations: Int
        let cleared: Int
    }

    /// The listed assignments' cards (the demo's `listItems`), each status worked out once: ACTIVE holds the unfinished assignments of
    /// held sectors, CLEARED the cleared ones; overdue first, then active,
    /// then cleared, each by deadline (the saved order breaks ties); in a
    /// country view only that country's.
    static func cards(progress: MapOperationProgress, tab: Tab, country: String?, today: HUDCalendarDay) -> [Card] {
        var cache = CardCache(today: today)
        return cards(progress: progress, tab: tab, country: country, cache: &cache)
    }

    /// The same, reusing the cards `cache` worked out for unchanged
    /// assignments (on `cache.today`, in the language it was filled in):
    /// a level change or an edit works out only the cards that changed.
    static func cards(progress: MapOperationProgress, tab: Tab, country: String?, cache: inout CardCache) -> [Card] {
        if cache.language != L10n.resolvedLanguage { cache = CardCache(today: cache.today) }
        // Deleted assignments' cards go once the cache holds more than the cap.
        if cache.cards.count > MapOperationRules.maximumAssignments {
            let kept = Set(progress.state.assignments.map(\.id))
            cache.cards = cache.cards.filter { kept.contains($0.key) }
        }
        return listed(progress: progress, tab: tab, country: country, today: cache.today).map { item in
            if let kept = cache.cards[item.assignment.id], kept.assignment == item.assignment { return kept.card }
            let made = card(item.assignment, status: item.status, today: cache.today)
            cache.cards[item.assignment.id] = (item.assignment, made)
            return made
        }
    }

    /// Cards worked out on one day in one language, by assignment.
    struct CardCache {
        let today: HUDCalendarDay
        let language = L10n.resolvedLanguage
        var cards: [UUID: (assignment: MapAssignment, card: Card)] = [:]
        init(today: HUDCalendarDay) { self.today = today }
    }

    private static func listed(progress: MapOperationProgress, tab: Tab, country: String?, today: HUDCalendarDay)
        -> [(assignment: MapAssignment, status: MapOperationAssignments.Status)] {
        func rank(_ status: MapOperationAssignments.Status) -> Int {
            switch status {
            case .overdue: return 0
            case .active: return 1
            case .cleared: return 2
            }
        }
        // By index, so no assignment is copied until the listed ones are.
        let all = progress.state.assignments
        var picked: [(index: Int, status: MapOperationAssignments.Status)] = []
        picked.reserveCapacity(all.count)
        for index in all.indices {
            if let country, all[index].sector != country { continue }
            let status = MapOperationAssignments.status(all[index], today: today)
            switch tab {
            case .active: guard status != .cleared, progress.isHeld(all[index].sector) else { continue }
            case .cleared: guard status == .cleared else { continue }
            }
            picked.append((index, status))
        }
        picked.sort { (rank($0.status), all[$0.index].deadline, $0.index) < (rank($1.status), all[$1.index].deadline, $1.index) }
        return picked.map { (all[$0.index], $0.status) }
    }

    /// The status strip's text (the demo's `fmtLeft`, days only: deadlines
    /// are dates, D2), its day count capped at `List.stripDayCap` to fit the
    /// strip (the panel's deadline bar shows the whole count).
    static func strip(_ status: MapOperationAssignments.Status, deadline: HUDCalendarDay, today: HUDCalendarDay) -> String {
        guard status != .cleared else { return L10n.text("CLEARED", "已完成") }
        return MapOperationFormat.remaining(deadline, today: today, cap: MapOperationMetric.List.stripDayCap,
                                            due: { L10n.text("DUE \($0)", "剩余\($0)") }, late: MapOperationFormat.late)
    }

    private static func card(_ assignment: MapAssignment, status: MapOperationAssignments.Status, today: HUDCalendarDay) -> Card {
        let cleared = assignment.operations.indices.filter { MapOperationAssignments.isCleared(assignment.operations[$0]) }.count
        let counts = HUDFormat.pad2(cleared) + "-" + HUDFormat.pad2(assignment.operations.count)
        return Card(id: assignment.id, sector: assignment.sector, title: assignment.title,
                    meta: MapOperationFormat.joined(assignment.code, L10n.text("\(counts) OPS", "\(counts)作战")),
                    percent: HUDFormat.percent(MapOperationAssignments.progress(assignment)),
                    strip: strip(status, deadline: assignment.deadline, today: today), status: status,
                    operations: assignment.operations.count, cleared: cleared)
    }

    let layer = HUDLayer.plain("map.list")
    private let env: HUDDesignEnvironment
    /// The page the column was built into (the canvas drops the column with it).
    private weak var page: HUDDesignPage?
    private let fold: HUDIconButton
    private let tabs: HUDTabs
    private let countText: HUDTextLayer
    private let area: HUDScrollArea
    private let emptyText: HUDTextLayer
    private let windowFrame: CGRect
    /// The open assignment's card shows the corner marks (`selection`).
    private var selected: UUID?
    private var selection: CALayer?
    private let redacted: Bool
    /// The store takes edits: the cards' × buttons are on (`setEditable`).
    private var editable: Bool
    private let emblem: (String) -> CGImage?
    private(set) var cards: [Card] = []
    private var built: [UUID: HUDListCard] = [:]
    /// Built cards another list does not show (a country entered), kept with
    /// the look they were built for, so leaving shows them again instead of
    /// building them anew; a look that changed meanwhile builds afresh. Only
    /// the cards within `parkReach` of the top of the list they left are
    /// kept, and only for one more list change (`parkGeneration`): a card two
    /// lists back, or a deleted assignment's, is let go.
    private var parked: [UUID: (look: Card, card: HUDListCard, generation: Int)] = [:]
    private var parkGeneration = 0
    /// The level changed while a panel hid the column: the next `show` starts at the window's top.
    private var startsAtTop = false
    private(set) var isFolded: Bool
    /// Hidden behind an open panel: no control takes input (DESIGN §5 "Side panels").
    private(set) var isConcealed = false
    /// A card was pressed, its × pressed, hovered (its sector, nil when
    /// left), the fold button pressed, a tab picked (with `HUDTabs`'
    /// direction: +1 forward); and controls were added or removed outside the
    /// page's build (the canvas refreshes its router).
    var onOpen: ((UUID) -> Void)?
    var onDelete: ((UUID) -> Void)?
    var onHover: ((String?) -> Void)?
    var onFold: (() -> Void)?
    var onTab: ((Tab, CGFloat) -> Void)?
    var onControlsChanged: (() -> Void)?

    private static var ds: CGFloat { MapOperationMetric.demoScale }
    private static var pitch: CGFloat { HUDListCard.height + MapOperationMetric.List.cardGap * ds }
    private static var cardX: CGFloat { MapOperationMetric.List.cardInset * ds }
    private static var cardWidth: CGFloat {
        typealias L = MapOperationMetric.List
        return (L.columnWidth - L.cardInset - L.cardTrailing) * ds
    }
    private static var contentTop: CGFloat { MapOperationMetric.List.windowTop * ds }

    /// The header's title (ASSIGNMENTS) and its count. The count and the
    /// corner marks sit on the always-dark map in either Theme (D23): the bright accent
    private static var titleStyle: HUDTextStyle {
        typealias L = MapOperationMetric.List
        return HUDTextStyle(size: L.titleSize * ds, weight: .bold, color: HUDColor.microTagText, tracking: L.titleTracking, uppercase: true)
    }
    private static var countStyle: HUDTextStyle {
        HUDTextStyle(size: MapOperationMetric.List.countSize * ds, weight: .bold, color: HUDColor.yellow, tabular: true)
    }

    /// Lays the header's title and its count out on the header row, after
    /// the fold button's room. Called inside the caller's `HUDMotion.perform`
    private static func placeHeader(title: HUDTextLayer, count: HUDTextLayer) {
        typealias L = MapOperationMetric.List
        let row = L.headerHeight * ds, titleWidth = ceil(title.preferredWidth), leading = row + L.titleGap * ds
        title.lineFrame = CGRect(x: leading, y: (row - L.titleSize * ds) / 2, width: titleWidth + 1, height: L.titleSize * ds)
        count.lineFrame = CGRect(x: leading + titleWidth + L.titleGap * ds, y: (row - L.countSize * ds) / 2,
                                 width: columnFrame.width - leading - titleWidth, height: L.countSize * ds)
    }

    /// The column's left edge and width (box px): the demo's place on the disc.
    static var columnFrame: (x: CGFloat, width: CGFloat) {
        typealias L = MapOperationMetric.List
        return (HUDCentreBackdrop.frame.minX + L.columnX * ds, L.columnWidth * ds)
    }

    /// Builds the column into `page`. Built folded, the tabs are hidden too
    /// and Q / E do nothing; `countryView` drops the empty line's shadow on
    /// the light well (`setCountryView`).
    init(page: HUDDesignPage, env: HUDDesignEnvironment, cards: [Card], tab: Tab, folded: Bool, scrollID: String,
         selected: UUID?, redacted: Bool, editable: Bool, countryView: Bool, emblem: @escaping (String) -> CGImage?) {
        typealias L = MapOperationMetric.List
        self.page = page; self.env = env; self.selected = selected; self.redacted = redacted; self.editable = editable; self.emblem = emblem
        isFolded = folded
        let ds = Self.ds, column = Self.columnFrame, top = HUDMetric.headerHeight + HUDMetric.rowGap
        let row = L.headerHeight * ds
        fold = HUDIconButton(id: "map.list.fold", label: L10n.text("Hide or show the list", "隐藏或显示列表"), icon: folded ? .right : .left,
                             side: row, iconSize: L.foldIcon * ds, env: env)
        let title = HUDTextLayer(L10n.text("ASSIGNMENTS", "作战委托"), style: Self.titleStyle)
        countText = HUDTextLayer(style: Self.countStyle)
        tabs = HUDTabs(id: "map.list.tab", titles: [(L10n.text("ACTIVE", "进行中"), nil), (L10n.text("CLEARED", "已完成"), nil)],
                       selectedIndex: tab.rawValue, width: column.width, compact: true, env: env)
        let tabsTop = top + row + L.headerGap * ds
        windowFrame = CGRect(x: column.x, y: tabsTop + tabs.layer.bounds.height + L.headerGap * ds, width: column.width, height: L.windowHeight * ds)
        area = page.scrollArea(id: scrollID, frame: windowFrame, in: layer)
        let look = Self.emptyLook(countryView: countryView)
        emptyText = HUDTextLayer(L10n.text("NO ASSIGNMENTS", "暂无委托"),
                                 style: HUDTextStyle(size: L.emptySize * ds, weight: .bold, color: look.ink, tracking: L.emptyTracking, uppercase: true))
        emptyText.hardShadow = look.shadow
        let header = HUDLayer.plain("map.list.header")
        let mask = HUDLayer.gradient("map.list.fade")
        HUDMotion.perform {
            layer.frame = CGRect(origin: .zero, size: HUDMetric.box)
            header.frame = CGRect(x: column.x, y: top, width: column.width, height: row)
            fold.layer.frame.origin = .zero
            Self.placeHeader(title: title, count: countText)
            [fold.layer, title, countText].forEach(header.addSublayer)
            tabs.layer.frame.origin = CGPoint(x: column.x, y: tabsTop)
            tabs.layer.opacity = folded ? 0 : 1
            // The window's edges fade (the demo's mask), set once.
            let height = windowFrame.height
            mask.frame = CGRect(origin: .zero, size: windowFrame.size)
            mask.colors = [HUDColor.clear, HUDColor.black(1), HUDColor.black(1), HUDColor.clear]
            mask.locations = [0, NSNumber(value: Double(L.fadeTop * ds / height)), NSNumber(value: Double(1 - L.fadeBottom * ds / height)), 1]
            area.layer.mask = mask
            emptyText.lineFrame = CGRect(x: Self.cardX, y: L.emptyTop * ds, width: Self.cardWidth, height: L.emptySize * ds)
            area.content.addSublayer(emptyText)
            layer.addSublayer(header); layer.addSublayer(tabs.layer)
        }
        fold.onActivate = { [weak self] in self?.onFold?() }
        tabs.onSelect = { [weak self] index, direction in self?.onTab?(Tab(rawValue: index) ?? .active, direction) }
        page.add(fold)
        if !folded {
            page.add(tabs.controls)
            page.tabs = tabs
        }
        page.stagger(header)
        page.stagger(tabs.layer)
        page.stagger(emptyText)
        self.cards = cards
        layOut()
        page.restoreOffset(of: area)
        buildNear()
        for card in shownCards { page.stagger(card.layer) }
        env.applyScale(to: layer)
    }

    /// The count, the empty line and the content's height for `cards`.
    private func layOut() {
        typealias L = MapOperationMetric.List
        HUDMotion.perform {
            countText.text = HUDFormat.pad2(cards.count)
            emptyText.isHidden = !cards.isEmpty || isFolded
        }
        let ds = Self.ds
        area.setContentHeight(cards.isEmpty ? windowFrame.height
                              : Self.contentTop + CGFloat(cards.count) * Self.pitch - L.cardGap * ds + L.windowBottom * ds)
    }

    private func origin(of index: Int) -> CGPoint { CGPoint(x: Self.cardX, y: Self.contentTop + CGFloat(index) * Self.pitch) }

    /// The cards the window shows and, with `ahead`, those `buildAhead`
    /// windows above and below are built; returns whether one was.
    @discardableResult private func buildNear(ahead: Bool = true) -> Bool {
        guard !isFolded, !cards.isEmpty else { return false }
        let around = windowFrame.height * (ahead ? MapOperationMetric.List.buildAhead : 0)
        let range = indices(from: area.offset - around, to: area.offset + windowFrame.height + around)
        var added = false
        for index in range where built[cards[index].id] == nil {
            build(index)
            added = true
        }
        return added
    }

    /// The cards that meet content y `top` to `bottom`.
    private func indices(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        let first = min(cards.count, max(0, Int(floor((top - Self.contentTop) / Self.pitch))))
        let last = min(cards.count, max(first, Int(ceil((bottom - Self.contentTop) / Self.pitch))))
        return first..<last
    }

    /// Lets go of the built cards a window further out than `buildNear`
    /// reaches (a wheel through a long list); returns whether one went.
    private func releaseFar() -> Bool {
        let margin = windowFrame.height * (1 + MapOperationMetric.List.buildAhead)
        let kept = indices(from: area.offset - margin, to: area.offset + windowFrame.height + margin)
        var released = false
        for (index, card) in builtInOrder where !kept.contains(index) {
            HUDMotion.perform { card.layer.removeFromSuperlayer() }
            leave(card)
            built[cards[index].id] = nil
            released = true
        }
        return released
    }

    /// A card built after the page sets its own scales (`HUDListCard` applies
    /// them as it is made); one parked with the same look comes back instead.
    private func build(_ index: Int) {
        let look = cards[index]
        if let kept = parked.removeValue(forKey: look.id), kept.look == look {
            let card = kept.card
            HUDMotion.perform {
                card.layer.frame.origin = origin(of: index)
                if look.id == selected { addSelection(to: card) }
                area.content.addSublayer(card.layer)
            }
            built[look.id] = card
            if !isConcealed { page?.add(card.controls) }
            return
        }
        // The × at the top right deletes the assignment (after the confirm band); off while the store takes no edits.
        let ds = Self.ds
        let spoken = redacted ? L10n.text("Redacted", "已隐藏") : look.title
        let delete = HUDIconButton(id: Self.deletePrefix + look.id.uuidString, label: L10n.text("Delete: ", "删除：") + spoken, icon: .x,
                                   style: .light, side: MapOperationMetric.List.deleteSide * ds, iconSize: MapOperationMetric.List.deleteIcon * ds, env: env)
        delete.isEnabled = editable
        let card = HUDListCard(id: "map.card:" + look.id.uuidString, kind: .text, title: look.title, meta: look.meta, age: look.percent,
                               pinned: false, width: Self.cardWidth, thumbnail: emblem(look.sector), copyTitle: "", redacted: redacted, actions: [delete],
                               typeLabel: (look.strip, MapOperationFormat.tone(look.status)), ageAtBottom: true,
                               segments: (count: look.operations, filled: look.cleared, cellWidth: MapOperationMetric.List.segmentCell * ds,
                                          tone: look.status == .active ? nil
                                            : (high: MapOperationFormat.tone(look.status), low: MapOperationFormat.tone(look.status))),
                               env: env)
        // Recording mode keeps the title from VoiceOver too.
        card.label = spoken
        let id = look.id, sector = look.sector
        card.onActivate = { [weak self] in self?.onOpen?(id) }
        delete.onActivate = { [weak self] in self?.onDelete?(id) }
        card.onHoverChange = { [weak self] hovered in self?.onHover?(hovered ? sector : nil) }
        HUDMotion.perform {
            card.layer.frame.origin = origin(of: index)
            if id == selected { addSelection(to: card) }
            area.content.addSublayer(card.layer)
        }
        built[id] = card
        if !isConcealed { page?.add(card.controls) }
    }

    /// The selected assignment's corner marks (the demo's `.ac.sel`), top left and bottom right.
    private func addSelection(to card: HUDListCard) {
        typealias L = MapOperationMetric.List
        let ds = Self.ds, out = L.selectionOutset * ds, size = L.selectionMark * ds
        let box = card.layer.bounds.insetBy(dx: -out, dy: -out)
        selection?.removeFromSuperlayer()
        let mark = HUDLayer.shape("map.card.selection"), path = CGMutablePath()
        for corner in [HUDShape.Corners.topLeft, .bottomRight] {
            path.addPath(HUDShape.cornerMark(CGRect(origin: .zero, size: box.size), length: size, width: L.selectionWidth * ds, corner: corner))
        }
        mark.frame = box; mark.path = path
        mark.fillColor = HUDColor.yellow
        mark.zPosition = L.selectionDepth
        card.layer.addSublayer(mark)
        env.applyScale(to: mark)
        selection = mark
    }

    /// How many cards from a list's top a window and the window below it
    /// show (`buildNear` with `ahead`): those a list change parks.
    private var parkReach: Int {
        Int(ceil(windowFrame.height * (1 + MapOperationMetric.List.buildAhead) / Self.pitch)) + 1
    }

    /// The built cards in list order.
    private var builtInOrder: [(index: Int, card: HUDListCard)] {
        cards.enumerated().compactMap { index, look in built[look.id].map { (index, $0) } }
    }

    /// The built cards that meet the window now.
    private var shownCards: [HUDListCard] {
        let range = area.offset...(area.offset + windowFrame.height)
        return builtInOrder.filter { item in
            let y = origin(of: item.index).y
            return range.overlaps(y...(y + HUDListCard.height))
        }.map(\.card)
    }

    /// The listed cards after an edit: a card whose look changed is built
    /// again alone, cards whose place changed move, added and removed ones
    /// are built or dropped (a card of another list is parked); the count
    /// follows. `ahead` builds the window below too (`buildAhead` otherwise).
    func update(_ next: [Card], ahead: Bool = true) {
        guard next != cards else { return }
        let wanted = Dictionary(next.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let reach = parkReach
        var parks = false
        for (index, look) in cards.enumerated() {
            guard let card = built[look.id], wanted[look.id] != look else { continue }
            HUDMotion.perform { card.layer.removeFromSuperlayer() }
            leave(card)
            built[look.id] = nil
            guard wanted[look.id] == nil, index < reach else { continue }
            if !parks { parks = true; parkGeneration += 1 }
            parked[look.id] = (look, card, parkGeneration)
        }
        if parks { parked = parked.filter { $0.value.generation >= parkGeneration - 1 } }
        cards = next
        for (index, card) in builtInOrder where card.layer.frame.origin != origin(of: index) {
            HUDMotion.perform { card.layer.frame.origin = origin(of: index) }
        }
        layOut()
        buildNear(ahead: ahead)
        if isFolded { HUDMotion.perform { built.values.forEach { $0.layer.opacity = 0 } } }
        onControlsChanged?()
    }

    /// The window below the shown cards, built a run-loop turn after a level
    /// change (`show`) so the change's own turn builds only what shows.
    func buildAhead() {
        guard buildNear() else { return }
        onControlsChanged?()
    }

    /// Another level's list in place (a country entered or left, an
    /// assignment opened or closed, without a new page): the cards change as
    /// an edit changes them, from the window's top when the list is another
    /// one, and the corner marks follow the open assignment. Only the cards
    /// the window shows are built (the canvas asks for `buildAhead` next turn).
    func show(_ next: [Card], selected id: UUID?) {
        select(id)
        let fromTop = startsAtTop
        startsAtTop = false
        guard next != cards else { return }
        if fromTop || next.map(\.id) != cards.map(\.id) { area.setOffset(0) }
        update(next, ahead: false)
    }

    /// A level change while a panel hides the column: only the corner marks
    /// move; the cards wait for the column to show again (`show`).
    func showLater(selected id: UUID?) {
        select(id)
        startsAtTop = true
    }

    private func select(_ id: UUID?) {
        guard id != selected else { return }
        selected = id
        HUDMotion.perform {
            selection?.removeFromSuperlayer(); selection = nil
            if let id, let card = built[id] { addSelection(to: card) }
        }
    }

    /// ACTIVE / CLEARED in place, as the app's tab bars switch their pages
    /// (Notes, the sub-page swap): the tabs' fill wipes in (`HUDTabs`), the
    /// shown cards (or the empty line) leave toward the switch's direction
    /// over `HUDDuration.leave`, and the other list's cards come in from the
    /// window's top on the list stagger from the other side once they have
    /// gone (D75). Only the cards the window shows are built (the canvas asks
    /// for `buildAhead` next turn). Under Reduce Motion it changes at once.
    func switchTab(_ tab: Tab, cards next: [Card], direction: CGFloat) {
        tabSwitches += 1
        tabs.select(tab.rawValue, notify: false)
        let offset = HUDShellPosition.subpageOffset(dx: direction)
        let shown = shownCards
        var leaving: [CALayer] = []
        for card in builtInOrder.map(\.card) {
            leave(card)
            if shown.contains(where: { $0 === card }) { leaving.append(card.layer) } else { HUDMotion.perform { card.layer.removeFromSuperlayer() } }
        }
        built = [:]
        selection = nil
        let emptyLeaves = !emptyText.isHidden
        if emptyLeaves { leaving.append(emptyText) }
        playLeave(leaving, toward: offset)
        cards = next
        // The window goes back to its top at once: the cards still leaving
        // move by the old offset so they keep their spot on screen.
        let scrolled = area.offset
        if scrolled != 0 { HUDMotion.perform { for layer in leaving where layer !== emptyText { layer.position.y -= scrolled } } }
        area.setOffset(0)
        layOut()
        // The empty line still leaving stays shown until it has gone (`playLeave`).
        if emptyLeaves, !cards.isEmpty, !env.reducesMotion { HUDMotion.perform { emptyText.isHidden = false } }
        buildNear(ahead: false)
        // The empty line that leaves and comes back enters once its leave has ended (`playLeave`).
        let arriving = cards.isEmpty ? (emptyText.isHidden || emptyLeaves ? [] : [emptyText]) : shownCards.map(\.layer)
        for (step, layer) in arriving.enumerated() {
            HUDMotion.enter(layer, from: offset, delay: HUDDuration.leave + HUDMotion.staggerDelay(step), env: env)
        }
        onControlsChanged?()
    }

    /// The page leave's key, so the HUD's close lets a leave already
    /// playing finish (`HUDMotion.exitKeys`) instead of showing the cards again.
    private static let tabLeaveKey = "hud.page.leave"

    /// Tab switches so far: a leave's end acts only for the latest one.
    private var tabSwitches = 0

    /// The layers a tab switch takes away leave, then go: the cards are
    /// removed, the empty line hidden, or, when the new list is empty too,
    /// it comes in again once it has gone (an entrance that waited during
    /// the leave would hold it transparent from the switch on).
    private func playLeave(_ layers: [CALayer], toward offset: CGPoint) {
        let cards = layers.filter { $0 !== emptyText }
        guard !env.reducesMotion, !layers.isEmpty else {
            HUDMotion.perform { cards.forEach { $0.removeFromSuperlayer() } }
            return
        }
        let switchNumber = tabSwitches
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            HUDMotion.perform { cards.forEach { $0.removeFromSuperlayer() } }
            // A later switch took over the empty line.
            guard let self, switchNumber == self.tabSwitches, layers.contains(where: { $0 === self.emptyText }),
                  self.emptyText.animation(forKey: Self.tabLeaveKey) != nil else { return }
            self.emptyText.removeAnimation(forKey: Self.tabLeaveKey)
            let returns = self.cards.isEmpty && !self.isFolded
            HUDMotion.perform { self.emptyText.isHidden = !returns }
            if returns { HUDMotion.enter(self.emptyText, from: offset, delay: HUDMotion.staggerDelay(0), env: self.env) }
        }
        for layer in layers { HUDMotion.leave(layer, toward: offset, env: env, key: Self.tabLeaveKey) }
        // The cards end transparent in the model while their leave holds them on screen: the shared hover pass skips
        // them, so a card cleared under a still pointer (`leave`) does not light again while it fades out
        HUDMotion.perform { cards.forEach { $0.opacity = 0 } }
        CATransaction.commit()
    }

    /// The store took or stopped taking edits (read-only, Archive saving a
    /// cycle): the built and parked cards' × buttons turn on or off in place.
    func setEditable(_ on: Bool) {
        guard on != editable else { return }
        editable = on
        for card in Array(built.values) + parked.values.map(\.card) { card.actions.forEach { $0.isEnabled = on } }
    }

    /// The small emblems landed: the built cards show them in place.
    func refreshEmblems() {
        for look in cards { built[look.id]?.setThumbnail(emblem(look.sector)) }
        for entry in parked.values { entry.card.setThumbnail(emblem(entry.look.sector)) }
    }

    /// Folds the tabs with their Q / E keycaps and then the cards out to the
    /// left one after another, or back in (the demo's `toggleList`; the demo
    /// keeps its tabs, your Phase 6 test folds them too, D76). Folded, the
    /// tabs and cards leave the router at once, while they fade, and Q / E
    /// do nothing (the page has no tabs, as Notes when it folds); the model
    /// values land at once (no timer).
    func setFolded(_ folded: Bool) {
        typealias D = MapOperationDuration
        guard folded != isFolded else { return }
        isFolded = folded
        fold.setIcon(folded ? .right : .left)
        // Parked cards keep the fold they were parked with: they are built afresh.
        parked.removeAll()
        if !folded { buildNear() }
        page?.tabs = folded ? nil : tabs
        if folded {
            for control in tabs.controls { control.clearInteractionState(); page?.remove(control) }
            Self.foldOut(tabs.layer, side: -1, env: env)
        } else {
            if !isConcealed { page?.add(tabs.controls) }
            Self.foldIn(tabs.layer, side: -1, env: env)
        }
        let shown = shownCards
        for card in builtInOrder.map(\.card) {
            // The tabs go first: the shown cards follow one step after them.
            let step = shown.firstIndex { $0 === card }.map { $0 + 1 }
            if folded {
                leave(card)
                guard let step else { _ = Self.dropEntrance(card.layer); HUDMotion.perform { card.layer.opacity = 0 }; continue }
                Self.foldOut(card.layer, side: -1, delay: Double(step) * D.cardOutStep, env: env)
            } else {
                // Cards built just now are in the page already.
                if page?.controls.contains(where: { $0 === card }) == false { page?.add(card.controls) }
                Self.foldIn(card.layer, side: -1, delay: step.map { Double($0) * D.cardInStep }, env: env)
            }
        }
        HUDMotion.perform { emptyText.isHidden = !cards.isEmpty || folded }
        onControlsChanged?()
    }

    /// A layer folding out drops an entrance still playing (a tab switch's
    /// cards, an unfold just before), held where it shows now: otherwise the
    /// entrance takes over again when the shorter fold-out ends, and the
    /// folded card or tabs flash back until it finishes.
    /// Returns where the layer shows (opacity, shift) for the fold-out to start from.
    private static func dropEntrance(_ layer: CALayer) -> (opacity: Any?, shift: Any?) {
        let shown = layer.presentation() ?? layer
        let from = (shown.value(forKeyPath: "opacity"), shown.value(forKeyPath: "transform.translation.x"))
        layer.removeAnimation(forKey: "hud.enter")
        return from
    }

    /// A card folds out toward `side` (−1 the left, the list's way), `delay`
    /// late, from where it shows: it fades over `cardOut` while sliding
    /// `cardOutShift` (the demo's `acOut`). OEM's point card leaves this way too.
    static func foldOut(_ layer: CALayer, side: CGFloat, delay: CFTimeInterval = 0, env: HUDDesignEnvironment) {
        typealias D = MapOperationDuration
        let from = dropEntrance(layer)
        HUDMotion.animate(layer, "opacity", to: Float(0), duration: D.cardOut, delay: delay, env: env, shown: from.opacity)
        HUDMotion.animate(layer, "transform.translation.x", to: side * MapOperationMetric.List.cardOutShift * ds, duration: D.cardOut, delay: delay,
                          env: env, shown: from.shift)
    }

    /// A card stands at rest again; with a `delay` it comes in, that late,
    /// from `cardInShift` toward `side` over `cardIn` (the demo's `.st`).
    /// OEM's point card enters this way too.
    static func foldIn(_ layer: CALayer, side: CGFloat, delay: CFTimeInterval? = 0, env: HUDDesignEnvironment) {
        HUDMotion.perform { layer.opacity = 1; layer.setValue(0, forKeyPath: "transform.translation.x") }
        layer.removeAnimation(forKey: "hud.opacity")
        layer.removeAnimation(forKey: "hud.transform.translation.x")
        guard let delay else { return }
        HUDMotion.enter(layer, from: CGPoint(x: side * MapOperationMetric.List.cardInShift * ds, y: 0), duration: MapOperationDuration.cardIn,
                        delay: delay, env: env)
    }

    /// The column's controls: the fold button, and unfolded the tabs and the built cards with their delete buttons.
    private var allControls: [HUDControl] { [fold] + (isFolded ? [] : tabs.controls + builtInOrder.flatMap(\.card.controls)) }

    /// A card and its delete button leave the page's controls.
    private func leave(_ card: HUDListCard) {
        for control in card.controls { control.clearInteractionState(); page?.remove(control) }
    }

    /// A panel opened (or closed): the column fades out sliding left and its
    /// controls leave the page at once (they come back with it).
    func setConcealed(_ concealed: Bool, animated: Bool) {
        typealias D = MapOperationDuration
        guard concealed != isConcealed else { return }
        isConcealed = concealed
        for control in allControls {
            if concealed { control.clearInteractionState(); page?.remove(control) }
            else if page?.controls.contains(where: { $0 === control }) == false { page?.add(control) }
        }
        applyOpacity(animated: animated)
        HUDMotion.animate(layer, "transform.translation.x", to: concealed ? -MapOperationMetric.List.hideShift * Self.ds : 0,
                          duration: animated ? D.listSlide : 0, env: env)
        onControlsChanged?()
    }

    /// While a focus session runs the column stays at a quarter and still
    /// takes input (the demo's `body.running #left`).
    private(set) var isDimmed = false

    func setDimmed(_ dimmed: Bool, animated: Bool) {
        guard dimmed != isDimmed else { return }
        isDimmed = dimmed
        // Hidden under a panel it stays at 0; showing again takes the dim (`setConcealed`).
        if !isConcealed { applyOpacity(animated: animated) }
    }

    /// One opacity for both states: hidden behind a panel, dimmed, or shown.
    private func applyOpacity(animated: Bool) {
        let opacity: CGFloat = isConcealed ? 0 : (isDimmed ? MapOperationMetric.Focus.listDim : 1)
        HUDMotion.animate(layer, "opacity", to: Float(opacity), duration: animated ? MapOperationDuration.listFade : 0, timing: HUDEasing.ease, env: env)
    }

    /// The empty line's look. On the wider map, over bright cloud, the list
    /// title's light ink and the LOCATION name's hard shadow (D37; the demo's
    /// muted grey matched the cloud's and only the shadow showed the word); on
    /// the country view's light well the grey without a shadow, as the LOCATION name.
    private static func emptyLook(countryView: Bool) -> (ink: CGColor, shadow: HUDTextLayer.HardShadow?) {
        countryView ? (HUDTheme.dark.muted, nil) : (HUDColor.microTagText, MapOperationLocation.nameShadow)
    }

    /// The country view's look of the empty line or the wider map's, in place.
    func setCountryView(_ on: Bool) {
        let look = Self.emptyLook(countryView: on)
        guard emptyText.hardShadow != look.shadow else { return }
        HUDMotion.perform { emptyText.hardShadow = look.shadow; emptyText.textStyle = emptyText.textStyle.colored(look.ink) }
    }

    /// The empty line's layer (tests read its motion).
    var emptyLineLayerForVerification: CALayer { emptyText }

    /// The empty line's hard shadow (the LOCATION name's on the wider map) and its ink.
    var emptyLineShadow: HUDTextLayer.HardShadow? { emptyText.hardShadow }
    var emptyLineInk: CGColor? { emptyText.textStyle.color }

    /// The empty line's text (box px) while it shows: the names under it
    /// stay (they never fade under anything over the map).
    var emptyLineBoxForVerification: CGRect? {
        guard !isConcealed, !emptyText.isHidden else { return nil }
        let line = emptyText.lineFrame
        return CGRect(x: windowFrame.minX + line.minX, y: windowFrame.minY + line.minY - area.offset, width: ceil(emptyText.preferredWidth), height: line.height)
    }

    /// Over a control of the column: the fold button, the tabs (unfolded) or a shown card. Box px.
    func covers(_ point: CGPoint) -> Bool {
        guard !isConcealed else { return false }
        return fold.layer.convert(fold.layer.bounds, to: layer).contains(point) || !isFolded && tabs.layer.frame.contains(point) || coversCard(point)
    }

    /// Over a card the window shows, worked out from the offset (the cards'
    /// layers sit in the scroll content); the gaps between cards and the
    /// space beside them pass through. Box px.
    func coversCard(_ point: CGPoint) -> Bool {
        guard windowTakes(point) else { return false }
        let y = point.y - windowFrame.minY + area.offset - Self.contentTop
        guard y >= 0 else { return false }
        let index = Int(y / Self.pitch)
        guard index < cards.count, y - CGFloat(index) * Self.pitch <= HUDListCard.height else { return false }
        let x = point.x - windowFrame.minX - Self.cardX
        return x >= 0 && x <= Self.cardWidth
    }

    /// The wheel over the card window scrolls it (false while folded). Box px.
    func windowTakes(_ point: CGPoint) -> Bool { !isFolded && !isConcealed && windowFrame.contains(point) }

    /// Scrolls the window: builds the cards it comes near and lets go of
    /// those it left far behind. Delta in box px, +down.
    func scroll(by delta: CGFloat) {
        guard !isFolded, area.scroll(by: delta) else { return }
        let added = buildNear(), released = releaseFar()
        if added || released { onControlsChanged?() }
    }

    /// The listed cards not built yet, for VoiceOver: each where it stands
    /// in the scrolled content (box px).
    var unbuiltCards: [(id: UUID, title: String, rect: CGRect)] {
        guard !isFolded, !isConcealed else { return [] }
        return cards.enumerated().compactMap { index, look in
            guard built[look.id] == nil else { return nil }
            let at = origin(of: index)
            return (look.id, redacted ? L10n.text("Redacted", "已隐藏") : look.title,
                    CGRect(x: windowFrame.minX + at.x, y: windowFrame.minY + at.y - area.offset, width: Self.cardWidth, height: HUDListCard.height))
        }
    }

    var builtCardCount: Int { built.count }
    /// The ACTIVE / CLEARED tabs with their keycaps (tests).
    var tabsLayer: CALayer { tabs.layer }
    /// The parked cards' layers (detached from the column), for the memory rows.
    var parkedCardLayers: [CALayer] { parked.values.map(\.card.layer) }
    func builtCard(_ id: UUID) -> HUDListCard? { built[id] }
    var scrollOffset: CGFloat { area.offset }
    var cardWindow: CGRect { windowFrame }
}

/// The LOCATION block at the bottom right of the disc (DESIGN §2 item 1;
/// the demo's `#loc` and `renderLoc`): LOCATION, the shown sector's emblem
/// and name, its stat chips and QUICK SWITCH (with two held sectors or
/// more), right-aligned. It shows the open country, else the hovered
/// sector, else the held sector nearest the camera (`sector`). Page content
/// of the Map module; it changes in place (`update`), the name with the
/// module title's wipe. Its text sits on the always-dark map (dark text on
/// the country view's light well), so it uses fixed dark-theme tokens.
final class MapOperationLocation {
    enum Chip: Equatable {
        case surveyed(Int), operations(Int), overdue(Int), locked, cost(Int)

        var title: String {
            switch self {
            case .surveyed(let percent): return L10n.text("SURVEYED", "已勘测") + " \(percent)%"
            case .operations(let count): return L10n.text("OPERATIONS", "作战") + " " + HUDFormat.pad2(count)
            case .overdue(let count): return L10n.text("OVERDUE", "已逾期") + " " + HUDFormat.pad2(count)
            case .locked: return L10n.text("LOCKED", "未解锁")
            case .cost(let points): return L10n.text("COST", "消耗") + " \(points)"
            }
        }

        /// The demo's `.chip.y` (`.t` when surveyed through), `.chip.r` and the plain chip.
        var variant: HUDChip.Variant {
            switch self {
            case .surveyed(let percent): return percent >= 100 ? .custom(fill: HUDColor.green, text: HUDColor.nearBlack) : .yellow
            case .overdue: return .custom(fill: HUDColor.red, text: HUDColor.white(1))
            case .operations, .locked, .cost: return .dark
            }
        }
    }

    struct Look: Equatable {
        let sector: String
        let name: String
        let chips: [Chip]
    }

    /// The demo's `S.nation || S.hover || nearRegion()`.
    static func sector(open: Int?, hovered: Int?, camera: TerraCamera, held: [Int], map: TerraMap) -> Int? {
        open ?? hovered ?? nearest(to: camera.center, held: held, map: map)
    }

    /// The held sector whose centre is nearest `point` (world units; the demo's `nearRegion`).
    static func nearest(to point: CGPoint, held: [Int], map: TerraMap) -> Int? {
        held.min { a, b in
            let p = map.sectors[a].centroid, q = map.sectors[b].centroid
            return hypot(p.x - point.x, p.y - point.y) < hypot(q.x - point.x, q.y - point.y)
        }
    }

    /// The held sector `direction` steps from `current` in the unlock order,
    /// wrapping (the demo's `quickSwitch`); nil with fewer than two held.
    static func next(after current: String?, direction: Int, held: [String]) -> String? {
        guard held.count >= 2 else { return nil }
        let index = current.flatMap(held.firstIndex(of:)) ?? 0
        return held[((index + direction) % held.count + held.count) % held.count]
    }

    /// What the block shows for a sector: a held one's survey, its
    /// assignments and the overdue ones; a locked one's cost. Only a held
    /// sector asks for the day, which builds a calendar
    static func look(sector: Int, progress: MapOperationProgress, today: @autoclosure () -> HUDCalendarDay) -> Look {
        let target = progress.map.sectors[sector]
        // Every sector of the bundled data is named (TerraNames).
        let name = TerraNames.sector(target.id)!
        guard progress.isHeld(index: sector) else { return Look(sector: target.id, name: name, chips: [.locked, .cost(target.cost)]) }
        let day = today()
        let assignments = progress.state.assignments.filter { $0.sector == target.id }
        let overdue = assignments.filter { MapOperationAssignments.status($0, today: day) == .overdue }.count
        var chips: [Chip] = [.surveyed(HUDFormat.percentValue(progress.surveyed(target.id))), .operations(assignments.count)]
        if overdue > 0 { chips.append(.overdue(overdue)) }
        return Look(sector: target.id, name: name, chips: chips)
    }

    let layer = HUDLayer.plain("map.location")
    let quickSwitch: HUDButton?
    private let env: HUDDesignEnvironment
    /// Shown in a country view (dark text on the light well, `setCountryView`).
    private(set) var countryView: Bool
    private let key: HUDTextLayer
    private let nameGroup = HUDLayer.plain("map.location.name")
    private let name: HUDTextLayer
    private let emblemLayer = HUDLayer.plain("map.location.emblem")
    private let chipRow = HUDLayer.plain("map.location.chips")
    private var chips: [HUDChip] = []
    private(set) var look: Look?
    /// The names' widths measured so far and the font region they were
    /// measured in (`HUDTextLanguage.tag`, which the name layer follows):
    /// a hover back to a sector lays its name out without measuring it again
    /// in CoreText. It holds one width per name shown, and another region
    /// starts it again
    private var nameWidths: (language: String?, widths: [String: CGFloat]) = (nil, [:])
    private let right: CGFloat, top: CGFloat
    private weak var page: HUDDesignPage?
    /// Hidden behind an open panel: QUICK SWITCH takes no input.
    private(set) var isConcealed = false
    var onSwitch: (() -> Void)?

    /// In a country view (`countryView`) the text turns dark on the light well and the emblem inverts.
    init(page: HUDDesignPage, env: HUDDesignEnvironment, countryView: Bool, showsSwitch: Bool) {
        typealias L = MapOperationMetric.Location
        self.env = env; self.countryView = countryView; self.page = page
        let ds = MapOperationMetric.demoScale, disc = HUDCentreBackdrop.frame
        right = disc.minX + (MapOperationMetric.demoDisc - L.rightInset) * ds
        top = disc.minY + L.top * ds
        key = HUDTextLayer(L10n.text("LOCATION", "LOCATION"),
                           style: HUDTextStyle(size: L.keySize * ds, weight: .regular, color: HUDTheme.dark.segmentedText,
                                               tracking: L.keyTracking, uppercase: true), alignment: .right)
        name = HUDTextLayer(style: HUDTextStyle(size: L.nameSize * ds, weight: .black, color: HUDTheme.dark.titleText,
                                                tracking: L.nameTracking, uppercase: true))
        quickSwitch = showsSwitch ? HUDButton(id: "map.location.switch", title: L10n.text("QUICK SWITCH", "快速切换"), icon: .play,
                                              kind: .secondary, size: .small, env: env) : nil
        applyCountryView()
        let width = right - HUDCentreBackdrop.centre.x
        HUDMotion.perform {
            layer.frame = CGRect(origin: .zero, size: HUDMetric.box)
            key.lineFrame = CGRect(x: right - width, y: top, width: width, height: L.keySize * ds)
            emblemLayer.contentsGravity = .resizeAspect
            [emblemLayer, name].forEach(nameGroup.addSublayer)
            [key, nameGroup, chipRow].forEach(layer.addSublayer)
        }
        if let quickSwitch {
            quickSwitch.place(at: .zero)
            quickSwitch.onActivate = { [weak self] in self?.onSwitch?() }
            HUDMotion.perform { layer.addSublayer(quickSwitch.layer) }
            page.add(quickSwitch)
        }
        env.applyScale(to: layer)
        page.stagger(layer)
    }

    /// The country view's look (dark text without the name's shadow on the
    /// light well) or the wider map's, in place: entering or leaving a
    /// country builds no block.
    func setCountryView(_ on: Bool) {
        guard on != countryView else { return }
        countryView = on
        HUDMotion.perform { applyCountryView() }
    }

    private func applyCountryView() {
        key.color = countryView ? HUDColor.notch : HUDTheme.dark.segmentedText
        name.color = countryView ? HUDColor.nearBlack : HUDTheme.dark.titleText
        name.hardShadow = countryView ? nil : Self.nameShadow
    }

    /// The name's hard shadow on the wider map, which the empty list's line
    /// shares there (D37); none on the country view's light well.
    static var nameShadow: HUDTextLayer.HardShadow {
        typealias L = MapOperationMetric.Location
        let ds = MapOperationMetric.demoScale
        return HUDTextLayer.HardShadow(offset: CGSize(width: L.nameShadow.width * ds, height: L.nameShadow.height * ds),
                                       color: HUDColor.black(L.nameShadowAlpha))
    }

    /// Shows `next` in place; the name wipes in when the sector changed and `animated`.
    func update(_ next: Look, emblem: CGImage?, animated: Bool) {
        typealias L = MapOperationMetric.Location
        guard next != look else { return setEmblem(emblem) }
        // One commit (see HUDModuleContent's swap): a hover's refresh runs in a run-loop turn of its own with no
        // transaction open, where each change below would reach the render server by itself, and a chip whose
        // colours and title both change would be drawn twice
        CATransaction.begin()
        defer { CATransaction.commit() }
        let renamed = next.name != look?.name
        let ds = MapOperationMetric.demoScale
        let nameTop = top + (L.keySize + L.lineGap) * ds, side = L.emblemSide * ds, size = L.nameSize * ds
        HUDMotion.perform {
            name.text = next.name
            let nameWidth = ceil(nameTextWidth()), gap = L.emblemGap * ds
            let groupWidth = side + gap + nameWidth
            nameGroup.frame = CGRect(x: right - groupWidth, y: nameTop, width: groupWidth, height: size)
            emblemLayer.frame = CGRect(x: 0, y: (size - side) / 2, width: side, height: side)
            emblemLayer.contents = emblem
            name.lineFrame = CGRect(x: side + gap, y: 0, width: Self.nameBox(nameWidth), height: size)
        }
        // Each slot's chip changes its colours and title in place; only a
        // longer row builds a chip (scaled as it is built), a shorter one drops its last.
        if chips.count > next.chips.count {
            HUDMotion.perform { chips[next.chips.count...].forEach { $0.layer.removeFromSuperlayer() } }
            chips.removeLast(chips.count - next.chips.count)
        }
        for (index, item) in next.chips.enumerated() {
            guard index < chips.count else {
                let chip = HUDChip(item.title, variant: item.variant, env: env)
                HUDMotion.perform { chipRow.addSublayer(chip.layer) }
                chips.append(chip)
                continue
            }
            if look?.chips[index].variant != item.variant { chips[index].setVariant(item.variant) }
            if look?.chips[index].title != item.title { chips[index].setTitle(item.title) }
        }
        let rowTop = nameTop + size + L.rowGap * ds
        HUDMotion.perform {
            var x = right
            for chip in chips.reversed() {
                x -= chip.layer.bounds.width
                chip.layer.frame.origin = CGPoint(x: x, y: rowTop)
                x -= L.chipGap * ds
            }
            let chipHeight = chips.first?.layer.bounds.height ?? 0
            if let quickSwitch {
                quickSwitch.layer.frame.origin = CGPoint(x: right - quickSwitch.layer.bounds.width, y: rowTop + chipHeight + L.rowGap * ds)
            }
        }
        look = next
        if renamed, animated {
            HUDMotion.wipe(nameGroup, from: .left, duration: HUDDuration.titleWipe, timing: HUDEasing.standard, env: env)
        }
    }

    /// The width of the name the name layer shows: measured once per name
    /// while the font region stays the same (`nameWidths`)
    private func nameTextWidth() -> CGFloat {
        let language = HUDTextLanguage.tag(), text = name.text
        if nameWidths.language != language { nameWidths = (language, [:]) }
        if let known = nameWidths.widths[text] { return known }
        let measured = name.preferredWidth
        nameWidths.widths[text] = measured
        return measured
    }

    /// The name's line box for its text's width: rounded up, plus one, as
    /// the HUD's other line boxes
    private static func nameBox(_ textWidth: CGFloat) -> CGFloat { ceil(textWidth) + 1 }

    /// The emblem landing after the block was built.
    func setEmblem(_ image: CGImage?) {
        guard emblemLayer.contents as AnyObject? !== image as AnyObject? else { return }
        HUDMotion.perform { emblemLayer.contents = image }
    }

    /// A panel opened (or closed): the block fades out sliding right and
    /// QUICK SWITCH leaves the page at once.
    func setConcealed(_ concealed: Bool, animated: Bool) {
        guard concealed != isConcealed else { return }
        isConcealed = concealed
        if let quickSwitch {
            if concealed { quickSwitch.clearInteractionState(); page?.remove(quickSwitch) }
            else if page?.controls.contains(where: { $0 === quickSwitch }) == false { page?.add(quickSwitch) }
        }
        MapOperationPanel.stepAside(layer, concealed, shift: MapOperationMetric.Location.hideShift * MapOperationMetric.demoScale, animated: animated, env: env)
    }

    /// Over QUICK SWITCH (the block's only control). Box px.
    func covers(_ point: CGPoint) -> Bool { !isConcealed && (quickSwitch.map { $0.layer.frame.contains(point) } ?? false) }

    var nameText: String { name.text }
    /// The name's box width and the box its text gets when measured now (tests)
    var nameWidthsForVerification: (box: CGFloat, text: CGFloat) { (name.lineFrame.width, Self.nameBox(name.preferredWidth)) }
    var chipTitles: [String] { look?.chips.map(\.title) ?? [] }
    var shownEmblem: CGImage? { emblemLayer.contents.map { $0 as! CGImage } }
}
