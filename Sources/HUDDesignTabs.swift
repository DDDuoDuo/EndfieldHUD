import AppKit
import QuartzCore

/// The 行动手册 tab bar (spec §2.9): Q / E keycap labels at both ends, a yellow
/// active tab that rises 3 px and opens from the centre, separators hidden
/// around it, an underline below it and an optional orange news diamond.
/// On content that stays dark in either Theme (the OEM map's region tabs,
/// D17) the bar keeps the dark Theme's colours.
final class HUDTabs {
    final class Tab: HUDControl {
        fileprivate weak var bar: HUDTabs?
        fileprivate let index: Int
        fileprivate let fill = HUDLayer.plain("tab.fill")
        fileprivate let hoverFill = HUDLayer.plain("tab.hover")
        fileprivate let text: HUDTextLayer
        fileprivate let glyph: HUDIconLayer?
        fileprivate let iconSize: CGFloat
        fileprivate let underline = HUDLayer.plain("tab.underline")
        fileprivate let dot = HUDLayer.plain("tab.dot")
        var hasNews = false { didSet { HUDMotion.perform { dot.isHidden = !hasNews } } }
        /// The Theme the tab's own colours follow (`HUDTabs.staysOnDark`).
        fileprivate let theme: HUDTheme

        init(id: String, title: String, icon: HUDIcon?, iconSize: CGFloat, index: Int, compact: Bool,
             staysOnDark: Bool = false, env: HUDDesignEnvironment) {
            self.index = index; self.iconSize = iconSize
            theme = HUDColor.isLight && !staysOnDark ? .light : .dark
            text = HUDTextLayer(title, style: HUDType.tab.sized(compact ? 11 : 13).weighted(.medium).colored(theme.tabText), alignment: .left)
            glyph = icon.map { [theme] in HUDIconLayer($0, size: iconSize, color: theme.tabText) }
            if compact { text.textStyle = HUDTextStyle(size: 11, weight: .medium, color: theme.tabText) }
            super.init(id: id, label: title, env: env)
            HUDMotion.perform {
                hoverFill.backgroundColor = HUDColor.foreground(0.06, light: theme.isLight); hoverFill.opacity = 0
                underline.backgroundColor = theme.isLight ? HUDColor.accentInk : HUDColor.yellow; underline.isHidden = true
                dot.backgroundColor = HUDColor.orange; dot.isHidden = true
                dot.bounds = CGRect(x: 0, y: 0, width: 7, height: 7)
                dot.setValue(CGFloat.pi / 4, forKeyPath: "transform.rotation.z")
                [hoverFill, fill, underline].forEach(layer.addSublayer)
                glyph.map(layer.addSublayer)
                layer.addSublayer(text); layer.addSublayer(dot)
            }
        }

        fileprivate func layout(width: CGFloat, active: Bool) {
            let height: CGFloat = active ? 37 : 34
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            HUDMotion.perform {
                layer.bounds = bounds
                fill.frame = bounds; hoverFill.frame = bounds
                fill.showArtwork(active ? HUDArtwork.plate([HUDColor.yellowHigh, HUDColor.yellow, HUDColor.yellow], locations: [0, 0.45, 1],
                                                           size: bounds.size, cut: 0, scale: env.renderScale) : nil, scale: env.renderScale)
                fill.isHidden = !active
                let style = text.textStyle
                text.textStyle = style.weighted(active ? .bold : .medium)
                let textWidth = text.preferredWidth, iconWidth: CGFloat = glyph == nil ? 0 : iconSize + HUDTabs.iconGap
                let start = (width - textWidth - iconWidth) / 2
                glyph?.frame = CGRect(x: start, y: (height - iconSize) / 2, width: iconSize, height: iconSize)
                glyph?.color = active ? HUDColor.nearBlack : theme.tabText
                text.lineFrame = CGRect(x: start + iconWidth, y: (height - style.size) / 2, width: textWidth + 1, height: style.size)
                underline.frame = CGRect(x: width * 0.32, y: height + 3, width: width * 0.36, height: 3)
                underline.isHidden = !active
                dot.position = CGPoint(x: width - 6 - 3.5, y: 6 + 3.5)
            }
            setTarget(bounds)
            env.applyScale(to: text)
            renderHover(active: active, animated: false)
        }

        /// The hover look drawn from the tab's state: the faint fill, the 1 pt
        /// lift and the title in the full foreground colour show only on a
        /// hovered, enabled tab that is not selected; the selected tab keeps
        /// its near-black title on the yellow fill. Layout sets it at once, so
        /// building or selecting a bar adds no hover motion; a pointer
        /// entering or leaving animates it. A value already in place is left
        /// alone, as `HUDMotion.glide` leaves a layer at rest: the selected
        /// tab adds no motion that changes nothing, and a neighbour's fade
        /// still playing at a selection change plays to its end
        private func renderHover(active: Bool, animated: Bool) {
            let on = isHovered && isEnabled && !active, duration = animated ? HUDDuration.hover : 0
            let fillOpacity: Float = on ? 1 : 0, lift: CGFloat = on ? -1 : 0
            // An animation in flight ends at the model value, so a model value already there needs nothing
            if hoverFill.opacity != fillOpacity {
                HUDMotion.animate(hoverFill, "opacity", to: fillOpacity, duration: duration, timing: HUDEasing.ease, env: env)
            }
            if layer.value(forKeyPath: "transform.translation.y") as? CGFloat != lift {
                HUDMotion.animate(layer, "transform.translation.y", to: lift, duration: duration, env: env)
            }
            HUDMotion.perform { text.color = active ? HUDColor.nearBlack : on ? HUDColor.foreground(1, light: theme.isLight) : theme.tabText }
        }

        override func hoverChanged() { renderHover(active: bar?.selectedIndex == index, animated: true) }
        override func activate() { guard isEnabled else { return }; bar?.select(index, notify: true) }
        override var accessibilityRole: HUDAccessibilityItem.Role? { .tab(selected: bar?.selectedIndex == index) }
    }

    /// A tab's glyph left of its title (HUDSegmentedControl's icons match it),
    /// and the gap between the two.
    static let iconSize: CGFloat = 14
    static let iconGap: CGFloat = 7
    /// Room for the Q / E keycaps at each end of the bar.
    private static let keycapInset: CGFloat = 28

    let layer = HUDLayer.plain("tabs")
    let env: HUDDesignEnvironment
    let tabs: [Tab]
    let keycaps: Bool
    private(set) var selectedIndex: Int
    private var separators: [CALayer] = []
    /// (new index, direction): +1 forward (enters from the right), −1 back.
    var onSelect: ((Int, CGFloat) -> Void)?

    /// The bar stands on content that stays dark in either Theme (D17).
    let staysOnDark: Bool
    private var light: Bool { HUDColor.isLight && !staysOnDark }

    init(id: String, titles: [(String, HUDIcon?)], selectedIndex: Int, width: CGFloat, keycaps: Bool = true,
         compact: Bool = false, staysOnDark: Bool = false, iconSize: CGFloat = HUDTabs.iconSize, env: HUDDesignEnvironment) {
        self.env = env; self.keycaps = keycaps; self.selectedIndex = selectedIndex; self.staysOnDark = staysOnDark
        tabs = titles.enumerated().map { Tab(id: id + ":\($0.offset)", title: $0.element.0, icon: $0.element.1, iconSize: iconSize,
                                              index: $0.offset, compact: compact, staysOnDark: staysOnDark, env: env) }
        let theme: HUDTheme = HUDColor.isLight && !staysOnDark ? .light : .dark
        HUDMotion.perform {
            layer.bounds = CGRect(x: 0, y: 0, width: width, height: 34)
            layer.backgroundColor = theme.tabBar
            // A layer's own border draws above its sublayers and would cross the
            // raised active tab; this frame sits beneath the tabs instead.
            let frame = HUDLayer.plain("tabs.frame")
            frame.frame = layer.bounds; frame.borderWidth = 1; frame.borderColor = theme.ringTab
            layer.addSublayer(frame)
            if keycaps {
                for (index, key) in ["Q", "E"].enumerated() {
                    let cell = HUDLayer.plain("tabs.keycap")
                    cell.frame = CGRect(x: index == 0 ? 6.5 : width - 21.5, y: 9.5, width: 15, height: 15)
                    cell.borderWidth = 1; cell.borderColor = HUDColor.tone(0x6A6A6A, light: theme.isLight)
                    let text = HUDTextLayer(key, style: HUDType.tabKeycap(light: theme.isLight), alignment: .center)
                    text.lineFrame = CGRect(x: 0, y: 3, width: 15, height: 9)
                    cell.addSublayer(text); layer.addSublayer(cell)
                }
            }
        }
        for tab in tabs { tab.bar = self; layer.addSublayer(tab.layer) }
        layoutTabs()
        env.applyScale(to: layer)
    }

    /// Each tab's width: the bar less the keycaps, shared equally.
    private static func tabWidth(barWidth: CGFloat, count: Int, keycaps: Bool) -> CGFloat {
        (barWidth - (keycaps ? keycapInset : 0) * 2) / CGFloat(max(1, count))
    }

    /// True when a title with its icon is wider than its tab at the bar's
    /// regular size in the active tab's bold weight, so the bar should use
    /// the compact titles.
    static func needsCompact(_ titles: [(String, HUDIcon?)], width: CGFloat, keycaps: Bool, iconSize: CGFloat) -> Bool {
        let room = tabWidth(barWidth: width, count: titles.count, keycaps: keycaps), style = HUDType.tab.weighted(.bold)
        return titles.contains { HUDText.width($0.0, style) + ($0.1 == nil ? 0 : iconSize + iconGap) > room }
    }

    private func layoutTabs() {
        let inset: CGFloat = keycaps ? Self.keycapInset : 0
        let width = Self.tabWidth(barWidth: layer.bounds.width, count: tabs.count, keycaps: keycaps)
        HUDMotion.perform {
            separators.forEach { $0.removeFromSuperlayer() }; separators = []
            for tab in tabs {
                let active = tab.index == selectedIndex
                tab.layout(width: width, active: active)
                tab.layer.position = CGPoint(x: inset + width * (CGFloat(tab.index) + 0.5), y: active ? 34 / 2 - 1.5 : 17)
                tab.layer.zPosition = active ? 1 : 0
                if tab.index > 0, tab.index != selectedIndex, tab.index - 1 != selectedIndex {
                    let line = HUDLayer.plain("tabs.separator")
                    line.frame = CGRect(x: inset + width * CGFloat(tab.index), y: 10, width: 1, height: 14)
                    line.backgroundColor = HUDColor.tone(0x4A4A4A, light: light)
                    layer.addSublayer(line); separators.append(line)
                }
            }
        }
    }

    func select(_ index: Int, notify: Bool) {
        guard tabs.indices.contains(index), index != selectedIndex else { return }
        let direction: CGFloat = index > selectedIndex ? 1 : -1
        selectedIndex = index
        layoutTabs()
        HUDMotion.wipe(tabs[index].fill, from: .centerX, duration: HUDDuration.tabOn, env: env)
        if notify { onSelect?(index, direction) }
    }

    /// Q = previous, E = next, wrapping around.
    func cycle(_ step: Int) {
        guard !tabs.isEmpty else { return }
        let next = (selectedIndex + step + tabs.count) % tabs.count
        guard next != selectedIndex else { return }
        let direction: CGFloat = step > 0 ? 1 : -1
        selectedIndex = next
        layoutTabs()
        HUDMotion.wipe(tabs[next].fill, from: .centerX, duration: HUDDuration.tabOn, env: env)
        onSelect?(next, direction)
    }

    var controls: [HUDControl] { tabs }
}
