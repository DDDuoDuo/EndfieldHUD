import AppKit

// The event log still decodes historical module names (including Hotkeys).
// Keep those raw values stable and define the current desktop separately.
extension HUDModule {
    var desktopGroup: HUDModuleGroup { self == .volume ? .left : group }
    var desktopTitle: String { self == .volume ? L10n.text("Audio", "音频") : title }
    static let desktopModules: [HUDModule] = allCases.compactMap { module in
        switch module {
        case .volume: return nil
        case .hotkeys: return .volume
        default: return module
        }
    }
}

/// A saved application is an action with its own identity, never an alias for
/// the Add App module. Module selection remains independent of launch clicks.
enum HUDNavigationTarget: Hashable {
    case module(HUDModule)
    case appShortcut(UUID)

    var module: HUDModule? {
        if case .module(let module) = self { return module }
        return nil
    }
    var group: HUDModuleGroup { module?.desktopGroup ?? .right }
    var identifier: String {
        switch self {
        case .module(let module): return module.rawValue
        case .appShortcut(let id): return "app.\(id.uuidString)"
        }
    }
}

struct HUDAppShortcutPresentation {
    let id: UUID
    let name: String
    let iconPreset: AppShortcutIcon
    let icon: NSImage?
}

/// The authored Watch scene supplies the plates and motion. Desktop actions
/// and labels retain their identities independently of the game's button names.
enum HUDDesktopWatchNavigation {
    struct Entry {
        let sourceName: String
        let target: HUDNavigationTarget
        let title: String
        let shortcut: HUDAppShortcutPresentation?
    }
    static let sourceNames = [
        "CharInfoBtnShadow", "ActivityBtnShadow", "GachaBtnShadow", "PurchaseBtnNode",
        "AdventureBookBtnShadow", "BattlePassShadow", "DomainBtnShadow", "FriendBtn1Shadow",
        "EquipBtnShadow", "CharfomationBtnNode", "WikiBtnShadow", "ValuablesBtnShadow",
        "StarShopBtnShadow", "NarrateBtnShadow", "BackPackBtnShadow", "AchievementBtn2Shadow",
        "GemEnhanceBtnShadow", "MissionBtnShadow", "MapBtnShadow", "SNSBtnShadow",
        "QuestionnaireBtnShadow", "GameToolShadow"
    ]
    /// Default desktop order. Add App remains the final action.
    static let rightModules: [HUDModule] = [
        .notes, .fileShelf,
        .clipboard, .archive,
        .mediaAssembly, .minigame,
        .nowPlaying,
        .projection, .reader,
        .workMode, .calendar,
        .map, .oem,
        .eventLog, .profile,
        .account, .power,
        .addApp
    ]
    static let leftModules = HUDModule.desktopModules.filter { $0.desktopGroup == .left }
    static let fixedModules = leftModules + [.storage, .activityMonitor]

    /// The right-hand modules follow the user's layout (Display > Modules);
    /// hidden ones get no entry, so pointer, accessibility and recycled rows
    /// all skip them. The layout defaults to the one currently applied.
    static func entries(shortcuts: [HUDAppShortcutPresentation],
                        layout: HUDModuleLayout = HUDRuntimeAppearance.configuration.moduleLayout) -> [Entry] {
        var seen: Set<UUID> = []
        let unique = shortcuts.filter { seen.insert($0.id).inserted }
        let byID = Dictionary(uniqueKeysWithValues: unique.map { ($0.id, $0) })
        let layout = layout.resolved(shortcuts: unique.map(\.id))
        let targets = fixedModules.map(HUDNavigationTarget.module) + layout.visibleTargets + [.module(.addApp)]
        return targets.enumerated().map { index, target in
            let shortcut: HUDAppShortcutPresentation?
            if case .appShortcut(let id) = target { shortcut = byID[id] } else { shortcut = nil }
            return Entry(sourceName: sourceName(at: index), target: target,
                         title: target.module?.desktopTitle ?? shortcut?.name ?? "", shortcut: shortcut)
        }
    }
    static func sourceName(at index: Int) -> String {
        index < sourceNames.count ? sourceNames[index] : "DesktopButton_\(index)"
    }
}

/// The right-hand list is keyed by stable navigation identifiers. Module
/// visibility and the HUD's reopening choice apply only to built-in modules.
struct HUDModuleLayout: Equatable {
    /// Keys added after v1.2.0, which shares the defaults domain and ignores them.
    static let orderKey = "hudModuleOrder", hiddenKey = "hudHiddenModules"
    /// The configurable modules in their default desktop order.
    static let configurable = HUDDesktopWatchNavigation.rightModules.filter { $0 != .addApp }
    static func arrangeHelp(draggable: Bool) -> String {
        draggable ? L10n.text("Drag to reorder", "拖动以调整顺序") : L10n.text("Unavailable while arranging", "排列时不可用")
    }
    /// The help is one `arrangeHelp(draggable:)` gives.
    static func isArrangeHelp(_ help: String?) -> Bool { help == arrangeHelp(draggable: true) || help == arrangeHelp(draggable: false) }
    private(set) var targets: [HUDNavigationTarget]
    private(set) var hidden: Set<HUDModule>
    var order: [HUDModule] { targets.compactMap(\.module) }
    var visibleTargets: [HUDNavigationTarget] { targets.filter { !hiddenTarget($0) } }
    private func hiddenTarget(_ target: HUDNavigationTarget) -> Bool {
        target.module.map(hidden.contains) ?? false
    }

    init(order: [HUDModule] = configurable, hidden: Set<HUDModule> = []) {
        self.init(targets: order.map(HUDNavigationTarget.module), hidden: hidden)
    }

    init(targets: [HUDNavigationTarget], hidden: Set<HUDModule>) {
        var seen = Set<HUDNavigationTarget>()
        let kept = targets.filter { Self.draggable($0) && seen.insert($0).inserted }
        self.targets = kept + Self.configurable.map(HUDNavigationTarget.module).filter { !seen.contains($0) }
        self.hidden = hidden.intersection(Self.configurable)
        if self.hidden.count == Self.configurable.count, let first = order.first { self.hidden.remove(first) }
    }

    init(defaults: UserDefaults) {
        let targets = (defaults.stringArray(forKey: Self.orderKey) ?? []).compactMap { name -> HUDNavigationTarget? in
            if name.hasPrefix("app."), let id = UUID(uuidString: String(name.dropFirst(4))) { return .appShortcut(id) }
            return HUDModule(rawValue: name).map(HUDNavigationTarget.module)
        }
        let hidden = (defaults.stringArray(forKey: Self.hiddenKey) ?? []).compactMap(HUDModule.init(rawValue:))
        self.init(targets: targets, hidden: Set(hidden))
    }

    /// Resolve against a loaded store only. Missing shortcuts disappear and
    /// new shortcuts keep the store's order until the user moves a tile.
    func resolved(shortcuts: [UUID]) -> Self {
        var result = self
        var remaining = Set(shortcuts)
        result.targets = targets.filter {
            guard case .appShortcut(let id) = $0 else { return true }
            return remaining.remove(id) != nil
        }
        for id in shortcuts where remaining.remove(id) != nil { result.targets.append(.appShortcut(id)) }
        return result
    }

    /// The default layout leaves no keys behind.
    func save(to defaults: UserDefaults) {
        if targets == Self.configurable.map(HUDNavigationTarget.module) { defaults.removeObject(forKey: Self.orderKey) }
        else { defaults.set(targets.map(\.identifier), forKey: Self.orderKey) }
        if hidden.isEmpty { defaults.removeObject(forKey: Self.hiddenKey) }
        else { defaults.set(order.filter(hidden.contains).map(\.rawValue), forKey: Self.hiddenKey) }
    }

    var visible: [HUDModule] { order.filter { !hidden.contains($0) } }
    /// The module to reopen the HUD on: a hidden one is not restored, the
    /// first visible module of the list stands in for it.
    func restorable(_ module: HUDModule) -> HUDModule { hidden.contains(module) ? visible[0] : module }
    var isDefault: Bool { targets == Self.configurable.map(HUDNavigationTarget.module) && hidden.isEmpty }
    func isHidden(_ module: HUDModule) -> Bool { hidden.contains(module) }
    /// False when the change would hide the last visible module.
    func canSetHidden(_ module: HUDModule, _ value: Bool) -> Bool {
        !value || !Self.configurable.contains(module) || hidden.contains(module) || visible.count > 1
    }

    @discardableResult mutating func setHidden(_ module: HUDModule, _ value: Bool) -> Bool {
        guard Self.configurable.contains(module), canSetHidden(module, value) else { return false }
        if value { hidden.insert(module) } else { hidden.remove(module) }
        return true
    }

    @discardableResult mutating func move(_ module: HUDModule, to index: Int) -> Bool {
        moveTarget(.module(module), to: index)
    }

    @discardableResult mutating func moveTarget(_ target: HUDNavigationTarget, to index: Int) -> Bool {
        guard let from = targets.firstIndex(of: target) else { return false }
        let to = min(targets.count - 1, max(0, index))
        guard to != from else { return false }
        targets.remove(at: from)
        targets.insert(target, at: to)
        return true
    }

    static func draggable(_ target: HUDNavigationTarget) -> Bool {
        target.module.map(configurable.contains) ?? true
    }

    /// A tile of the right-hand list: a configurable module, a saved app or Add App.
    static func listsTarget(_ target: HUDNavigationTarget) -> Bool {
        target == .module(.addApp) || draggable(target)
    }

    /// A drop takes the target's slot, or the final visible slot for Add App.
    func arranging(_ item: HUDNavigationTarget, over target: HUDNavigationTarget?) -> HUDModuleLayout? {
        guard targets.contains(item), !hiddenTarget(item), let target, Self.listsTarget(target) else { return nil }
        let destination = target == .module(.addApp) ? visibleTargets.last : target
        guard let other = destination, !hiddenTarget(other), let index = targets.firstIndex(of: other) else { return nil }
        var next = self
        return next.moveTarget(item, to: index) ? next : nil
    }
}
