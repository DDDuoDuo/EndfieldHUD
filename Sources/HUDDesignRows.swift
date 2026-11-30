import AppKit
import QuartzCore

/// The light row plate (spec §2.3): chamfered gradient plate, micro tag, left
/// notch, label (and a value-only sublabel) and a right-hand control cluster.
/// Hover slides it 3 px, brightens it, grows the notch to yellow and sends one
/// sheen across. Nav rows are clickable as a whole and end in a chevron.
/// Dense rows (Map & Operation's operation list) are 30 px tall with a small
/// label, a 2 px notch and no micro tag.
final class HUDRowPlate: HUDControl {
    enum Variant: Equatable {
        case standard, compact, slider, nav(chevron: String), dense
        var height: CGFloat {
            if self == .dense { return HUDMetric.denseRowHeight }
            return self == .standard || isNav ? HUDMetric.rowHeight : HUDMetric.compactRowHeight
        }
        var chamfer: CGFloat { self == .dense ? HUDMetric.denseRowChamfer : HUDMetric.rowChamfer }
        var isNav: Bool { if case .nav = self { return true }; return false }
    }

    let variant: Variant
    private let plate = HUDLayer.plain("row.plate")
    private let brighten = HUDLayer.shape("row.brighten")
    private let sheen = HUDSheen()
    private let notch = HUDLayer.plain("row.notch")
    private let tag = HUDLayer.plain("row.tag")
    private let title = HUDTextLayer(style: HUDType.rowLabel)
    private let sublabel = HUDTextLayer(style: HUDType.rowSublabel)
    private let chevron = HUDTextLayer(style: HUDTextStyle(size: 16, weight: .bold, color: HUDColor.rgb(0x333333)), alignment: .right)
    /// Right-hand controls; the row lays them out right to left.
    let cluster = HUDLayer.plain("row.cluster")
    private var clusterItems: [CALayer] = []
    /// The notch's resting colour (a status: Map & Operation's operation
    /// rows); nil keeps the standard notch.
    var notchTone: CGColor? { didSet { if notchTone != oldValue { hoverChanged() } } }
    private var restingNotch: CGColor { notchTone ?? HUDColor.notch }
    /// The pointer came onto the row or left it (its cluster's controls count
    /// as the row): the Earth clock rows show their × meanwhile.
    var onHoverChange: ((Bool) -> Void)?

    /// - height: overrides the variant's height (App Shortcuts rows are 56).
    init(id: String, title text: String, sublabel detail: String? = nil, variant: Variant = .standard,
         width: CGFloat = HUDMetric.box.width, height customHeight: CGFloat? = nil, env: HUDDesignEnvironment) {
        self.variant = variant
        super.init(id: id, label: text, env: env)
        let height = customHeight ?? variant.height
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let dense = variant == .dense
        HUDMotion.perform {
            [plate, brighten, sheen.layer, notch, tag, title, sublabel, cluster, chevron].forEach(layer.addSublayer)
            applyBounds(bounds)
            brighten.fillColor = HUDColor.white(0.07); brighten.opacity = 0
            notch.backgroundColor = HUDColor.notch
            let notchSize = dense ? HUDMetric.denseRowNotch : CGSize(width: 3, height: 9)
            notch.frame = CGRect(x: 0, y: notchSize.height, width: notchSize.width, height: height - 2 * notchSize.height)
            tag.frame = CGRect(origin: CGPoint(x: 18, y: 4), size: HUDArtwork.microTagSize)
            tag.showArtwork(HUDArtwork.microTag(scale: env.renderScale), scale: env.renderScale)
            tag.isHidden = dense
            if dense {
                title.textStyle = HUDType.denseRowLabel; sublabel.textStyle = HUDType.denseRowSublabel
                sublabel.minimumScale = HUDMetric.denseRowSublabelMinimumScale
            }
            if case .nav(let mark) = variant { chevron.text = mark } else { chevron.isHidden = true }
        }
        self.title.text = text
        sublabel.text = detail ?? ""
        sublabel.isHidden = detail == nil
        layoutContents()
    }

    /// Another width in place (Map & Operation's rows going into or out of a
    /// branch line): the plate, its hover and sheen shapes, the hit area and
    /// the label follow. The layer keeps its position, so the owner places it again.
    func setWidth(_ width: CGFloat) {
        let bounds = CGRect(x: 0, y: 0, width: width, height: layer.bounds.height)
        guard bounds != layer.bounds else { return }
        HUDMotion.perform { applyBounds(bounds) }
        layoutContents()
    }

    /// The row's size: the plate's artwork, the brighten and sheen shapes, the cluster and the hit area.
    private func applyBounds(_ bounds: CGRect) {
        let cut = variant.chamfer
        layer.bounds = bounds
        plate.frame = bounds
        plate.showArtwork(HUDArtwork.plate(HUDColor.rowPlate, locations: [0, 0.55, 1], size: bounds.size,
                                           cut: cut, highlight: true, scale: env.renderScale), scale: env.renderScale)
        let shape = HUDShape.chamfer(bounds, cut: cut)
        brighten.frame = bounds; brighten.path = shape
        sheen.setShape(shape, bounds: bounds)
        cluster.frame = bounds
        setTarget(bounds, path: shape, container: !variant.isNav)
    }

    func setTitle(_ text: String) { label = text; title.text = text; layoutContents() }
    /// Room left of the label for a leading handle or glyph (Display > Modules).
    var titleInset: CGFloat = 0 { didSet { if titleInset != oldValue { layoutContents() } } }
    func setSublabel(_ text: String?) { sublabel.text = text ?? ""; sublabel.isHidden = text == nil; layoutContents() }
    /// The label's line box in row coordinates (for redaction or tests).
    var titleFrame: CGRect { title.lineFrame }

    /// Controls right-aligned with an 8 px gap, centred on the content box.
    func setCluster(_ layers: [CALayer]) {
        HUDMotion.perform {
            clusterItems.forEach { if $0.superlayer === cluster { $0.removeFromSuperlayer() } }
            clusterItems = layers
            layers.forEach(cluster.addSublayer)
        }
        layoutContents()
    }

    /// The area right of the label column (slider rows fill it).
    var controlArea: CGRect {
        let bounds = layer.bounds, centerY = 10 + (bounds.height - 18) / 2
        let left = variant == .slider ? 18 + HUDMetric.sliderLabelColumn + 14 : 18
        let right = bounds.width - 12 - (variant.isNav ? 22 : 0)
        return CGRect(x: left, y: centerY - 15, width: right - left, height: 30)
    }

    private func layoutContents() {
        if variant == .dense { layoutDense(); return }
        let bounds = layer.bounds
        let contentTop: CGFloat = 10, contentHeight = bounds.height - 18
        HUDMotion.perform {
            let labelHeight = 15.5 * 1.2, subHeight = 11 * 1.2
            let column = 3 + labelHeight + (sublabel.isHidden ? 0 : 1 + subHeight)
            let top = contentTop + (contentHeight - column) / 2 + 3
            let right = variant == .slider ? 18 + HUDMetric.sliderLabelColumn : clusterLeft(in: bounds) - 14
            let left = 18 + titleInset
            title.lineFrame = CGRect(x: left, y: top, width: max(10, right - left), height: labelHeight)
            sublabel.lineFrame = CGRect(x: left, y: top + labelHeight + 1, width: max(10, right - left), height: subHeight)
            if variant.isNav {
                chevron.lineFrame = CGRect(x: bounds.width - 12 - 20, y: contentTop + contentHeight / 2 - 8, width: 20, height: 16)
            }
            var x = bounds.width - 12 - (variant.isNav ? 22 : 0)
            let centerY = contentTop + contentHeight / 2
            for item in clusterItems.reversed() {
                let size = item.bounds.size
                x -= size.width
                item.position = CGPoint(x: x + size.width * item.anchorPoint.x, y: centerY - size.height / 2 + size.height * item.anchorPoint.y)
                x -= 8
            }
        }
        env.applyScale(to: title); env.applyScale(to: sublabel); env.applyScale(to: chevron)
    }

    /// The dense row: the label (with its sublabel under it, `denseRowLineGap`
    /// apart, when it has one) centred on the full height, `denseRowInset`
    /// in from the left (plus `titleInset`), the cluster as far in from the right.
    private func layoutDense() {
        let bounds = layer.bounds, inset = HUDMetric.denseRowInset
        HUDMotion.perform {
            let labelHeight = HUDType.denseRowLabel.size * HUDType.denseRowLabel.lineHeight
            let subHeight = sublabel.isHidden ? 0 : HUDMetric.denseRowLineGap + HUDType.denseRowSublabel.size * HUDType.denseRowSublabel.lineHeight
            let left = inset + titleInset, right = clusterLeft(in: bounds, trailing: inset) - inset
            let top = (bounds.height - labelHeight - subHeight) / 2
            title.lineFrame = CGRect(x: left, y: top, width: max(10, right - left), height: labelHeight)
            sublabel.lineFrame = CGRect(x: left, y: top + labelHeight + HUDMetric.denseRowLineGap, width: max(10, right - left),
                                        height: HUDType.denseRowSublabel.size * HUDType.denseRowSublabel.lineHeight)
            var x = bounds.width - inset
            for item in clusterItems.reversed() {
                let size = item.bounds.size
                x -= size.width
                item.position = CGPoint(x: x + size.width * item.anchorPoint.x, y: (bounds.height - size.height) / 2 + size.height * item.anchorPoint.y)
                x -= inset
            }
        }
        env.applyScale(to: title); env.applyScale(to: sublabel)
    }

    private func clusterLeft(in bounds: CGRect, trailing: CGFloat) -> CGFloat {
        let widths = clusterItems.map(\.bounds.width)
        return bounds.width - trailing - widths.reduce(0, +) - CGFloat(max(0, widths.count - 1)) * trailing
    }

    private func clusterLeft(in bounds: CGRect) -> CGFloat {
        let widths = clusterItems.map(\.bounds.width)
        let total = widths.reduce(0, +) + CGFloat(max(0, widths.count - 1)) * 8
        return bounds.width - 12 - (variant.isNav ? 22 : 0) - total
    }

    override func hoverChanged() {
        let on = isHovered && isEnabled
        HUDMotion.animate(layer, "transform.translation.x", to: on ? 3 : 0, duration: HUDDuration.hover, env: env)
        HUDMotion.animate(brighten, "opacity", to: Float(on ? 1 : 0), duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
        HUDMotion.animate(notch, "backgroundColor", to: on ? HUDColor.yellowLow : restingNotch,
                          duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
        // A dense row's notch grows to half its inset at the top and the bottom.
        let height = layer.bounds.height, inset = HUDMetric.denseRowNotch.height
        let grown = variant == .dense ? (height - inset) / max(1, height - 2 * inset) : (height - 10) / max(1, height - 18)
        HUDMotion.animate(notch, "transform.scale.y", to: on ? grown : 1, duration: HUDDuration.hover, env: env)
        sheen.play(on, env: env)
        onHoverChange?(isHovered)
    }

    /// A static row VoiceOver reads as text with this value (Event Log rows).
    var readout: String?

    override func pointerDown(at point: CGPoint) -> Bool { variant.isNav && isEnabled }
    override var accessibilityRole: HUDAccessibilityItem.Role? {
        if variant.isNav { return .button }
        return readout.map { .text($0) }
    }
}

/// Segmented OFF | ON switch (spec §2.4). The knob slides with SNAP; the label
/// under it turns dark.
final class HUDToggle: HUDControl {
    static let size = CGSize(width: 88, height: 26)
    private(set) var isOn: Bool
    var onChange: ((Bool) -> Void)?
    private let knob = HUDLayer.plain("toggle.knob")
    private let marks = HUDLayer.shape("toggle.marks")
    private var labels: [(grey: HUDTextLayer, dark: HUDTextLayer)] = []

    init(id: String, label: String, isOn: Bool, env: HUDDesignEnvironment) {
        self.isOn = isOn
        super.init(id: id, label: label, env: env)
        let bounds = CGRect(origin: .zero, size: Self.size)
        HUDMotion.perform {
            layer.bounds = bounds
            layer.backgroundColor = HUDColor.toggleTrack
            layer.borderWidth = 1; layer.borderColor = HUDColor.ringToggle
            for (index, word) in ["OFF", "ON"].enumerated() {
                let frame = CGRect(x: CGFloat(index) * 44, y: 8, width: 44, height: 10)
                let grey = HUDTextLayer(word, style: HUDType.toggleLabel, alignment: .center)
                let dark = HUDTextLayer(word, style: HUDType.toggleLabel.colored(HUDColor.nearBlack), alignment: .center)
                grey.lineFrame = frame; dark.lineFrame = frame
                labels.append((grey, dark))
            }
            knob.frame = CGRect(x: 2, y: 2, width: 42, height: 22)
            marks.frame = knob.bounds
            let path = CGMutablePath()
            path.addPath(HUDShape.cornerMark(CGRect(x: -2, y: -2, width: 5, height: 5), length: 5, width: 1, corner: .topLeft))
            path.addPath(HUDShape.cornerMark(CGRect(x: 39, y: -2, width: 5, height: 5), length: 5, width: 1, corner: .topRight))
            marks.path = path; marks.fillColor = HUDColor.nearBlack
            knob.addSublayer(marks)
            labels.forEach { layer.addSublayer($0.grey) }
            layer.addSublayer(knob)
            labels.forEach { layer.addSublayer($0.dark) }
        }
        setTarget(bounds)
        render(animated: false)
    }

    func setOn(_ value: Bool, animated: Bool) {
        guard value != isOn else { return }
        isOn = value
        render(animated: animated)
    }

    private func render(animated: Bool) {
        let knobDuration = animated ? HUDDuration.knob : 0, labelDuration = animated ? HUDDuration.toggleLabel : 0
        HUDMotion.animate(knob, "transform.translation.x", to: isOn ? 42 : 0, duration: knobDuration, timing: HUDEasing.snap, env: env)
        HUDMotion.animate(knob, "backgroundColor", to: isOn ? HUDColor.yellow : HUDColor.knobOff, duration: knobDuration,
                          timing: HUDEasing.ease, env: env)
        for (index, pair) in labels.enumerated() {
            let active = (index == 1) == isOn
            HUDMotion.animate(pair.dark, "opacity", to: Float(active ? 1 : 0), duration: labelDuration, timing: HUDEasing.ease, env: env)
            HUDMotion.animate(pair.grey, "opacity", to: Float(active ? 0 : 1), duration: labelDuration, timing: HUDEasing.ease, env: env)
        }
    }

    override func activate() {
        guard isEnabled else { return }
        setOn(!isOn, animated: true)
        onChange?(isOn)
        onActivate?()
    }
    override func enabledChanged() { HUDMotion.perform { layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity } }
    override var accessibilityRole: HUDAccessibilityItem.Role? { .toggle(isOn) }
}

/// Equal-column segmented control (spec §2.5); `yellow` is Work Mode's
/// variant. With `fitsLabels`, a label wider than its equal column gets the
/// width it needs and the other segments share what is left. A `vertical`
/// control stacks its segments, each `width` wide (the OEM map's floor strip).
/// `icons` puts a glyph left of each label, sized and spaced as HUDTabs' are;
/// `labels` gives VoiceOver other words than the segments show (full names
/// for short ones).
final class HUDSegmentedControl: HUDControl {
    final class Segment: HUDControl {
        fileprivate let text: HUDTextLayer
        fileprivate let glyph: HUDIconLayer?
        fileprivate let bar = HUDLayer.plain("segment.bar")
        fileprivate weak var owner: HUDSegmentedControl?
        fileprivate let index: Int
        init(id: String, title: String, label: String, icon: HUDIcon?, index: Int, env: HUDDesignEnvironment) {
            self.index = index
            text = HUDTextLayer(title, style: HUDType.segmented, alignment: icon == nil ? .center : .left)
            glyph = icon.map { HUDIconLayer($0, size: HUDTabs.iconSize, color: HUDType.segmented.color) }
            super.init(id: id, label: label, env: env)
            HUDMotion.perform {
                layer.borderWidth = 1
                layer.addSublayer(text); glyph.map(layer.addSublayer); layer.addSublayer(bar)
                bar.backgroundColor = HUDColor.nearBlack
            }
        }

        /// The label in `width`, inset at both sides; with a glyph, the two
        /// are centred together as a tab's are.
        fileprivate func layoutLabel(width: CGFloat) {
            let room = width - 2 * HUDSegmentedControl.labelInset
            guard let glyph else {
                text.lineFrame = CGRect(x: HUDSegmentedControl.labelInset, y: 8.75, width: room, height: 12.5)
                return
            }
            let iconWidth = HUDTabs.iconSize + HUDTabs.iconGap
            let textWidth = max(0, min(text.preferredWidth, room - iconWidth))
            let start = (width - iconWidth - textWidth) / 2
            glyph.frame = CGRect(x: start, y: (HUDSegmentedControl.height - HUDTabs.iconSize) / 2, width: HUDTabs.iconSize, height: HUDTabs.iconSize)
            text.lineFrame = CGRect(x: start + iconWidth, y: 8.75, width: textWidth + 1, height: 12.5)
        }
        override func hoverChanged() { owner?.renderSegments(animated: true) }
        override func enabledChanged() { HUDMotion.perform { layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity } }
        override func activate() {
            guard isEnabled, let owner else { return }
            if owner.selectedIndex == index { owner.onReselect?(index) } else { owner.select(index, notify: true) }
        }
        override var accessibilityRole: HUDAccessibilityItem.Role? { .tab(selected: owner?.selectedIndex == index) }
    }

    let segments: [Segment]
    /// The control's height (each segment's too).
    static let height: CGFloat = 30
    /// The gap between segments, and a label's inset at each side.
    static let gap: CGFloat = 4
    static let labelInset: CGFloat = 6
    private(set) var selectedIndex: Int
    let yellow: Bool
    /// On content that stays dark in either Theme (the Map module's header,
    /// D23): the dark Theme's colours, so the selected segment still reads
    /// as the lit one.
    let staysOnDark: Bool
    var onChange: ((Int) -> Void)?
    /// A press on the already selected segment (Work Mode's Custom reopens its editor).
    var onReselect: ((Int) -> Void)?

    init(id: String, label: String, options: [String], icons: [HUDIcon]? = nil, labels: [String]? = nil, selectedIndex: Int,
         width: CGFloat, yellow: Bool = false, fitsLabels: Bool = false, staysOnDark: Bool = false, vertical: Bool = false,
         env: HUDDesignEnvironment) {
        self.selectedIndex = selectedIndex; self.yellow = yellow; self.staysOnDark = staysOnDark
        func icon(_ index: Int) -> HUDIcon? { icons.flatMap { $0.indices.contains(index) ? $0[index] : nil } }
        segments = options.enumerated().map { index, title in
            let spoken = labels.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? title
            return Segment(id: id + ":\(index)", title: title, label: spoken, icon: icon(index), index: index, env: env)
        }
        super.init(id: id, label: label, env: env)
        let widths = vertical ? options.map { _ in width }
            : Self.widths(options, hasIcon: { icon($0) != nil }, width: width, fitsLabels: fitsLabels)
        let count = CGFloat(options.count)
        HUDMotion.perform {
            layer.bounds = CGRect(x: 0, y: 0, width: width, height: vertical ? max(0, count * Self.height + (count - 1) * Self.gap) : Self.height)
            var x: CGFloat = 0, y: CGFloat = 0
            for segment in segments {
                segment.owner = self
                let segmentWidth = widths[segment.index]
                let frame = CGRect(x: x, y: y, width: segmentWidth, height: Self.height)
                if vertical { y += Self.height + Self.gap } else { x += segmentWidth + Self.gap }
                segment.layer.frame = frame
                segment.layoutLabel(width: segmentWidth)
                segment.bar.frame = CGRect(x: 0, y: 0, width: 3, height: Self.height)
                layer.addSublayer(segment.layer)
                segment.setTarget(CGRect(origin: .zero, size: frame.size))
            }
        }
        renderSegments(animated: false)
    }

    /// Each segment's width: equal columns, or with `fitsLabels` the
    /// columns too narrow for their label (and its glyph) widened to it, the
    /// others equal.
    private static func widths(_ options: [String], hasIcon: (Int) -> Bool, width: CGFloat, fitsLabels: Bool) -> [CGFloat] {
        let count = CGFloat(max(1, options.count)), room = width - gap * (count - 1)
        let equal = room / count
        guard fitsLabels else { return options.map { _ in equal } }
        let needs = options.enumerated().map { index, option in
            ceil(HUDText.width(option, HUDType.segmented)) + 2 * labelInset + (hasIcon(index) ? HUDTabs.iconSize + HUDTabs.iconGap : 0)
        }
        let wide = needs.filter { $0 > equal }
        guard !wide.isEmpty, wide.count < options.count else { return options.map { _ in equal } }
        let shared = (room - wide.reduce(0, +)) / CGFloat(options.count - wide.count)
        return needs.map { $0 > equal ? $0 : shared }
    }

    func select(_ index: Int, notify: Bool) {
        guard segments.indices.contains(index), index != selectedIndex else { return }
        selectedIndex = index
        renderSegments(animated: false)
        if notify { onChange?(index) }
    }

    fileprivate func renderSegments(animated: Bool) {
        let light = HUDColor.isLight && !staysOnDark, theme = light ? HUDTheme.light : HUDTheme.dark
        for segment in segments {
            let selected = segment.index == selectedIndex, hovered = segment.isHovered && !selected
            let fill = selected ? (yellow ? HUDColor.yellow : HUDColor.plate) : theme.control
            let ring = selected ? HUDColor.clear : (hovered ? theme.muted : theme.ringField)
            let duration = animated ? HUDDuration.hover : 0
            HUDMotion.animate(segment.layer, "backgroundColor", to: fill, duration: duration, timing: HUDEasing.ease, env: env)
            HUDMotion.animate(segment.layer, "borderColor", to: ring, duration: duration, timing: HUDEasing.ease, env: env)
            HUDMotion.perform {
                segment.text.color = selected ? HUDColor.nearBlack : (hovered ? HUDColor.foreground(1, light: light) : theme.segmentedText)
                segment.glyph?.color = segment.text.color
                segment.bar.isHidden = !selected || yellow
            }
        }
    }

    /// The group itself is not a target; its segments are.
    override var accessibilityRole: HUDAccessibilityItem.Role? { nil }
    override func contains(_ point: CGPoint) -> Bool { false }
}

/// One sheen pass across a hovered plate (spec §1.9): a 105° white band from
/// −110 % to 110 % over .7 s E, clipped to the plate; it snaps back on exit.
/// The clip (a mask) exists only while the band moves.
final class HUDSheen {
    let layer = HUDLayer.plain("sheen")
    private let band = HUDLayer.gradient("sheen.band")
    private var shape: CGPath?

    init(alpha: CGFloat = 0.28) {
        HUDMotion.perform {
            layer.isHidden = true
            band.startPoint = CGPoint(x: 0, y: 0.3); band.endPoint = CGPoint(x: 1, y: 0.7)
            band.colors = [HUDColor.white(0), HUDColor.white(alpha), HUDColor.white(0)]
            band.locations = [0.35, 0.5, 0.65]
            layer.addSublayer(band)
        }
    }

    func setShape(_ path: CGPath, bounds: CGRect) {
        shape = path
        HUDMotion.perform { layer.frame = bounds; band.frame = bounds }
    }

    func play(_ on: Bool, env: HUDDesignEnvironment) {
        band.removeAnimation(forKey: "hud.sheen")
        HUDMotion.perform { layer.isHidden = true; layer.mask = nil }
        guard on, !env.reducesMotion, let shape else { return }
        let mask = HUDLayer.shape()
        HUDMotion.perform {
            mask.frame = layer.bounds; mask.path = shape; mask.fillColor = HUDColor.black(1)
            layer.mask = mask; layer.isHidden = false
        }
        let sweep = CABasicAnimation(keyPath: "transform.translation.x")
        sweep.fromValue = -1.1 * layer.bounds.width; sweep.toValue = 1.1 * layer.bounds.width
        sweep.duration = HUDDuration.sheen; sweep.timingFunction = HUDEasing.standard
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.band.animation(forKey: "hud.sheen") == nil else { return }
            HUDMotion.perform { self.layer.isHidden = true; self.layer.mask = nil }
        }
        band.add(sweep, forKey: "hud.sheen")
        CATransaction.commit()
    }
}
