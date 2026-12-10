import AppKit
import QuartzCore

/// Hover and press motion shared by buttons (spec §1.9): ease in and back out
/// over .22 s; the press is a short depth push.
extension HUDControl {
    func applyHoverMotion(lift: CGFloat = 0, hoverScale: CGFloat = 1, pressScale: CGFloat, brighten overlay: CALayer?) {
        let pressed = isPressed && isEnabled, hovered = isHovered && isEnabled
        HUDMotion.animate(layer, "transform.translation.y", to: hovered && !pressed ? -lift : 0,
                          duration: HUDDuration.hover, env: env)
        HUDMotion.animate(layer, "transform.scale", to: pressed ? pressScale : (hovered ? hoverScale : 1),
                          duration: pressed ? HUDDuration.press : HUDDuration.hover, env: env)
        if let overlay {
            HUDMotion.animate(overlay, "opacity", to: hovered ? Float(1) : Float(0), duration: HUDDuration.hover,
                              timing: HUDEasing.ease, env: env)
        }
    }
}

/// Primary (yellow), secondary (dark, bar → ▶), light and danger (red,
/// white text: Map & Operation's DELETE) buttons (spec §2.8). A large button
/// may carry a small `detail` at its bottom right (the next operation's code).
final class HUDButton: HUDControl {
    enum Kind { case primary, secondary, light, danger }
    enum Size {
        case small, regular, large
        var height: CGFloat { self == .small ? 26 : self == .large ? 40 : 32 }
        var padding: CGFloat { self == .small ? 11 : self == .large ? 22 : 16 }
        var fontSize: CGFloat { self == .small ? 10.5 : self == .large ? 13 : 12 }
    }

    private(set) var kind: Kind
    let size: Size
    /// On content that stays dark in either Theme (OEM's map: FILTERS, Follow,
    /// the credit): a secondary button keeps the dark Theme's plate, text and bar
    let staysOnDark: Bool
    var title: String { didSet { if title != oldValue { label = title; layoutContents() } } }
    /// The small second label at the bottom right (`detailSize`, `detailInset` from the corner).
    var detail: String? { didSet { if detail != oldValue { layoutContents() } } }
    static let detailSize: CGFloat = 8.5
    static let detailInset = CGSize(width: 16, height: 6)
    private let detailText: HUDTextLayer
    private let icon: HUDIcon?
    private let plate = HUDLayer.plain("button.plate")
    private let brighten = HUDLayer.shape("button.brighten")
    private let text: HUDTextLayer
    private var iconLayer: HUDIconLayer?
    private let bar = HUDLayer.shape("button.bar")
    private let corner = HUDLayer.plain("button.pixel")

    init(id: String, title: String, icon: HUDIcon? = nil, kind: Kind, size: Size = .regular, staysOnDark: Bool = false,
         env: HUDDesignEnvironment) {
        self.kind = kind; self.size = size; self.title = title; self.icon = icon; self.staysOnDark = staysOnDark
        let color = Self.textColor(kind, staysOnDark: staysOnDark)
        text = HUDTextLayer(title, style: HUDType.button.sized(size.fontSize).colored(color))
        detailText = HUDTextLayer(style: HUDType.button.sized(Self.detailSize).colored(color), alignment: .right)
        super.init(id: id, label: title, env: env)
        layer.addSublayer(plate); layer.addSublayer(brighten)
        brighten.fillColor = HUDColor.white(0.07); brighten.opacity = 0
        if let icon { let glyph = HUDIconLayer(icon, size: 15, color: color); iconLayer = glyph; layer.addSublayer(glyph) }
        layer.addSublayer(text)
        layer.addSublayer(detailText)
        bar.fillColor = staysOnDark ? HUDColor.yellow : HUDColor.accentInk
        corner.backgroundColor = HUDColor.nearBlack
        if kind == .secondary { layer.addSublayer(bar) }
        if kind == .primary { layer.addSublayer(corner) }
        layoutContents()
    }

    private static func textColor(_ kind: Kind, staysOnDark: Bool) -> CGColor {
        kind == .secondary ? (staysOnDark ? HUDTheme.dark.textOnDark : HUDColor.textOnDark)
            : kind == .light ? HUDColor.counterBackground : kind == .danger ? HUDColor.white(1) : HUDColor.nearBlack
    }

    /// The secondary plate's fill, resting or under the pointer.
    private var secondaryPlate: CGColor {
        let on = isHovered && isEnabled
        if staysOnDark { return on ? HUDTheme.dark.secondaryButtonHover : HUDTheme.dark.secondaryButton }
        return on ? HUDColor.secondaryButtonHover : HUDColor.secondaryButton
    }

    /// Another kind and title in place, laid out once (Map & Operation's
    /// points button: its count, and SURVEY turning NEW SECTOR AVAILABLE and
    /// back), so no button is built and the page's controls stay: the text's
    /// colour, the plate, the bar and the corner pixel follow the kind. The
    /// button keeps its centre; the caller places it.
    func restyle(kind next: Kind, title newTitle: String) {
        if next != kind {
            kind = next
            let color = Self.textColor(next, staysOnDark: staysOnDark)
            HUDMotion.perform {
                text.textStyle = text.textStyle.colored(color)
                detailText.textStyle = detailText.textStyle.colored(color)
                iconLayer?.color = color
                plate.backgroundColor = nil
                if next == .secondary { layer.insertSublayer(bar, above: detailText) } else { bar.removeFromSuperlayer() }
                if next == .primary { layer.insertSublayer(corner, above: detailText) } else { corner.removeFromSuperlayer() }
            }
        }
        // A new title lays the button out (`title`'s observer); the same one is laid out here.
        if title != newTitle { title = newTitle } else { layoutContents() }
    }

    /// The title as drawn.
    var shownTitle: String { text.text }

    var preferredWidth: CGFloat {
        let leading = kind == .secondary ? (size == .small ? 20 : 22) : size.padding
        // An icon-only button has no gap after its icon (flex gap).
        return ceil(leading + (icon == nil ? 0 : 15 + (title.isEmpty ? 0 : 8)) + HUDText.width(title, text.textStyle) + size.padding)
    }

    /// Sizes the button to its content at `origin`; a larger `width` stretches
    /// it (flex: 1) with the icon and title centred.
    func place(at origin: CGPoint, width: CGFloat? = nil) {
        HUDMotion.perform { layer.frame = CGRect(x: origin.x, y: origin.y, width: max(preferredWidth, width ?? 0), height: size.height) }
        layoutContents()
    }

    private func layoutContents() {
        let bounds = CGRect(origin: .zero, size: CGSize(width: max(layer.bounds.width, preferredWidth), height: size.height))
        HUDMotion.perform {
            layer.bounds.size = bounds.size
            plate.frame = bounds; brighten.frame = bounds
            switch kind {
            case .primary:
                plate.showArtwork(HUDArtwork.plate(HUDColor.primaryButton, locations: [0, 0.38, 1], size: bounds.size,
                                                   cut: HUDMetric.buttonChamfer, scale: env.renderScale), scale: env.renderScale)
                brighten.path = HUDShape.chamfer(bounds, cut: HUDMetric.buttonChamfer)
                corner.frame = CGRect(x: bounds.maxX - 6 - 4, y: bounds.maxY - 5 - 4, width: 4, height: 4)
            case .light, .danger:
                plate.showArtwork(HUDArtwork.plate(kind == .light ? HUDColor.lightButton : HUDColor.dangerButton, size: bounds.size,
                                                   cut: HUDMetric.buttonChamfer, scale: env.renderScale), scale: env.renderScale)
                brighten.path = HUDShape.chamfer(bounds, cut: HUDMetric.buttonChamfer)
            case .secondary:
                plate.contents = nil
                plate.backgroundColor = secondaryPlate
                brighten.path = CGPath(rect: bounds, transform: nil)
                bar.frame = CGRect(x: 8, y: (bounds.height - 12) / 2, width: 7, height: 12)
                bar.path = Self.barPath(arrow: isHovered && isEnabled)
            }
            let leading = kind == .secondary ? (size == .small ? 20 : 22) : size.padding
            var x = leading + max(0, (bounds.width - preferredWidth) / 2).rounded()
            if let iconLayer { iconLayer.frame = CGRect(x: x, y: (bounds.height - 15) / 2, width: 15, height: 15); x += 15 + 8 }
            // A title changed in place (`restyle`, Map & Operation's DEPLOY and NEXT) shows here.
            text.text = title
            text.lineFrame = CGRect(x: x, y: (bounds.height - size.fontSize) / 2, width: bounds.width - x - size.padding + 2, height: size.fontSize)
            detailText.text = detail ?? ""
            detailText.isHidden = detail == nil
            detailText.lineFrame = CGRect(x: 0, y: bounds.height - Self.detailInset.height - Self.detailSize,
                                          width: bounds.width - Self.detailInset.width, height: Self.detailSize)
            layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity
        }
        setTarget(bounds, path: kind == .secondary ? nil : HUDShape.chamfer(bounds, cut: HUDMetric.buttonChamfer))
        env.applyScale(to: text)
        env.applyScale(to: detailText)
    }

    /// The 4 × 12 bar and the ▶ it morphs into share one 4-point topology.
    static func barPath(arrow: Bool) -> CGPath {
        let path = CGMutablePath()
        let points = arrow ? [CGPoint(x: 2, y: 2.4), CGPoint(x: 9, y: 6), CGPoint(x: 9, y: 6), CGPoint(x: 2, y: 9.6)]
                           : [CGPoint(x: 0, y: 0), CGPoint(x: 4, y: 0), CGPoint(x: 4, y: 12), CGPoint(x: 0, y: 12)]
        path.addLines(between: points); path.closeSubpath()
        return path
    }

    override func hoverChanged() {
        applyHoverMotion(lift: 1, pressScale: 0.965, brighten: brighten)
        if kind == .secondary {
            let on = isHovered && isEnabled
            HUDMotion.animate(plate, "backgroundColor", to: secondaryPlate,
                              duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
            HUDMotion.animate(bar, "path", to: Self.barPath(arrow: on), duration: 0.2, timing: HUDEasing.ease, env: env)
        }
    }
    override func pressChanged() { applyHoverMotion(lift: 1, pressScale: 0.965, brighten: brighten) }
    override func enabledChanged() { HUDMotion.perform { layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity }; hoverChanged() }

}

/// Square (or round) icon buttons, the round back button (spec §2.8.5–6).
final class HUDIconButton: HUDControl {
    enum Style { case dark, on, light, back }
    let style: Style
    private let plate = HUDLayer.plain("icon.plate")
    private let glyph: HUDIconLayer
    private let side: CGFloat

    init(id: String, label: String, icon: HUDIcon, style: Style = .dark, round: Bool = false, big: Bool = false,
         side customSide: CGFloat? = nil, iconSize customIconSize: CGFloat? = nil, env: HUDDesignEnvironment) {
        self.style = style
        side = customSide ?? (big ? 44 : 30)
        let iconSize: CGFloat = customIconSize ?? (style == .back ? 14 : (big ? 20 : 15))
        glyph = HUDIconLayer(icon, size: iconSize, color: HUDColor.textOnDark)
        super.init(id: id, label: label, env: env)
        HUDMotion.perform {
            layer.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            plate.frame = layer.bounds
            plate.cornerRadius = style == .back || round ? side / 2 : 0
            plate.borderWidth = style == .back ? (side < 30 ? 1.5 : 2) : (style == .on ? 0 : 1)
            glyph.position = CGPoint(x: side / 2, y: side / 2)
            layer.addSublayer(plate); layer.addSublayer(glyph)
        }
        applyStyle()
        setTarget(layer.bounds, path: plate.cornerRadius > 0 ? CGPath(ellipseIn: layer.bounds, transform: nil) : nil)
    }

    var isOn = false { didSet { if isOn != oldValue { applyStyle() } } }
    /// The round back button on content that stays dark in either Theme
    /// (the Map module's header, D23): the dark Theme's colours.
    var staysOnDark = false { didSet { if staysOnDark != oldValue { applyStyle() } } }

    /// Swaps the glyph in place (Volume's mute button shows `mute` while muted).
    func setIcon(_ icon: HUDIcon) { HUDMotion.perform { glyph.set(icon, size: glyph.bounds.width) } }

    private func applyStyle() {
        let hovered = isHovered && isEnabled
        let (fill, ring, icon): (CGColor, CGColor, CGColor)
        switch (style, isOn) {
        case (.back, _):
            let light = HUDColor.isLight && !staysOnDark
            (fill, ring, icon) = (hovered ? HUDColor.foreground(1, light: light) : HUDColor.clear, HUDColor.tone(0xDDDDDD, light: light),
                                  hovered ? HUDColor.tone(0x111111, light: light) : HUDColor.foreground(1, light: light))
        case (_, true): (fill, ring, icon) = (HUDColor.yellow, HUDColor.clear, HUDColor.nearBlack)
        case (.light, _): (fill, ring, icon) = (HUDColor.lightButton[0], HUDColor.rgb(0xB9BAB5), HUDColor.counterBackground)
        default: (fill, ring, icon) = (HUDColor.iconButton, hovered ? HUDColor.tone(0x888888) : HUDColor.ringIcon, HUDColor.textOnDark)
        }
        // A button not yet in a layer tree (just built, as on a page's rebuild) takes its look at once: nothing shows to fade from
        let duration = layer.superlayer == nil ? 0 : style == .back ? 0.12 : HUDDuration.hover
        HUDMotion.animate(plate, "backgroundColor", to: fill, duration: duration, timing: HUDEasing.ease, env: env)
        HUDMotion.animate(plate, "borderColor", to: style == .on || isOn ? HUDColor.clear : ring, duration: duration, timing: HUDEasing.ease, env: env)
        HUDMotion.perform { glyph.color = icon; layer.opacity = isEnabled ? 1 : HUDMetric.disabledOpacity }
    }

    override func hoverChanged() {
        applyStyle()
        if style != .back { applyHoverMotion(hoverScale: 1.06, pressScale: 0.94, brighten: nil) }
    }
    override func pressChanged() { if style != .back { applyHoverMotion(hoverScale: 1.06, pressScale: 0.94, brighten: nil) } }
    override func enabledChanged() { applyStyle() }

}

/// Confirm-bar pills (spec §2.8.7): line, label, glyph circle.
final class HUDPill: HUDControl {
    enum Kind { case cancel, confirm, danger }
    let kind: Kind
    private let plate = HUDLayer.plain("pill.plate")
    private let outer = HUDLayer.plain("pill.ring")
    private let line = HUDLayer.plain("pill.line")
    private let text: HUDTextLayer
    private let glyphPlate = HUDLayer.plain("pill.glyph")
    private let glyph: HUDIconLayer

    init(id: String, title: String, icon: HUDIcon, kind: Kind, env: HUDDesignEnvironment) {
        self.kind = kind
        // On the confirm band: light theme inverts the neutrals with the band.
        let foreground = kind == .cancel ? HUDColor.tone(0xECECEC) : HUDColor.tone(0x161616)
        text = HUDTextLayer(title, style: HUDType.pill.colored(foreground))
        glyph = HUDIconLayer(icon, size: 14, color: kind == .cancel ? HUDColor.tone(0x2A2A2A) : (kind == .danger ? HUDColor.white(1) : HUDColor.foreground(1)))
        super.init(id: id, label: title, env: env)
        let width = max(150, 16 + 22 + 8 + HUDText.width(title, HUDType.pill) + 10 + 28 + 5)
        let bounds = CGRect(x: 0, y: 0, width: width, height: 38)
        HUDMotion.perform {
            layer.bounds = bounds
            if kind != .cancel {
                outer.frame = bounds.insetBy(dx: -3, dy: -3); outer.cornerRadius = 22
                outer.borderWidth = 1
                outer.borderColor = kind == .danger ? HUDColor.rgb(0xE5383B, 0.9) : HUDColor.tone(0xE2E0E1, 0.9)
                let gap = HUDLayer.plain(); gap.frame = CGRect(x: 1, y: 1, width: outer.bounds.width - 2, height: outer.bounds.height - 2)
                gap.cornerRadius = 21; gap.borderWidth = 2; gap.borderColor = HUDColor.tone(0x1D1D1D)
                outer.addSublayer(gap); layer.addSublayer(outer)
            }
            plate.frame = bounds; plate.cornerRadius = 19
            plate.backgroundColor = kind == .cancel ? HUDColor.tone(0x4A4A4A, 0.9) : HUDColor.tone(0xE2E0E1)
            layer.addSublayer(plate)
            let glyphRect = CGRect(x: bounds.width - 5 - 28, y: 5, width: 28, height: 28)
            glyphPlate.frame = glyphRect; glyphPlate.cornerRadius = 14
            glyphPlate.backgroundColor = kind == .cancel ? HUDColor.tone(HUDColor.lightFaceHex) : (kind == .danger ? HUDColor.red : HUDColor.tone(0x1B1B1B))
            glyph.position = CGPoint(x: 14, y: 14); glyphPlate.addSublayer(glyph)
            let labelWidth = HUDText.width(title, HUDType.pill)
            let labelX = glyphRect.minX - 10 - labelWidth
            text.lineFrame = CGRect(x: labelX, y: 12, width: labelWidth + 2, height: 14)
            line.frame = CGRect(x: 16, y: 18.5, width: max(22, labelX - 8 - 16), height: 1)
            line.backgroundColor = foreground; line.opacity = 0.4
            [line, text, glyphPlate].forEach(layer.addSublayer)
        }
        setTarget(bounds, path: CGPath(roundedRect: bounds, cornerWidth: 19, cornerHeight: 19, transform: nil))
    }

    override func hoverChanged() {
        let on = isHovered && isEnabled
        let fill: CGColor = kind == .cancel ? (on ? HUDColor.tone(0x606060, 0.95) : HUDColor.tone(0x4A4A4A, 0.9))
                                            : (on ? HUDColor.foreground(1) : HUDColor.tone(0xE2E0E1))
        HUDMotion.animate(plate, "backgroundColor", to: fill, duration: 0.12, timing: HUDEasing.ease, env: env)
        HUDMotion.animate(line, "opacity", to: Float(on ? 0.75 : 0.4), duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
        HUDMotion.animate(glyphPlate, "transform", to: NSValue(caTransform3D: on
            ? CATransform3DRotate(CATransform3DMakeScale(1.1, 1.1, 1), -8 * .pi / 180, 0, 0, 1) : CATransform3DIdentity),
                          duration: 0.25, env: env)
    }
    override func pressChanged() {
        HUDMotion.animate(layer, "transform.scale", to: isPressed ? 0.97 : 1, duration: HUDDuration.press, timing: HUDEasing.ease, env: env)
    }

}

/// A colour swatch (spec §2.17 `.sws`; Notes, Projection, Settings): a square
/// with a 1 px #111 ring; selected adds a 2 px #111 ring and a 3 px yellow one
/// outside it. Without a colour it is the conic custom-colour circle.
final class HUDSwatch: HUDControl {
    let color: CGColor?
    private let fill: CALayer
    private let ring = HUDLayer.plain("swatch.ring")
    var isSelected = false { didSet { if isSelected != oldValue { render() } } }

    init(id: String, label: String, color: CGColor?, size: CGFloat = 24, env: HUDDesignEnvironment) {
        self.color = color
        if color == nil {
            let wheel = HUDLayer.gradient("swatch.wheel")
            wheel.type = .conic
            wheel.startPoint = CGPoint(x: 0.5, y: 0.5); wheel.endPoint = CGPoint(x: 0.5, y: 0)
            wheel.colors = [0xFF5A5A, 0xFFD84A, 0x7BE37B, 0x4AC6FF, 0xA77BFF, 0xFF5A5A].map { HUDColor.rgb($0) }
            fill = wheel
        } else { fill = HUDLayer.plain("swatch.fill") }
        super.init(id: id, label: label, env: env)
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        HUDMotion.perform {
            layer.bounds = bounds
            fill.frame = bounds; fill.backgroundColor = color
            fill.borderWidth = 1; fill.borderColor = HUDColor.nearBlack
            if color == nil { fill.cornerRadius = size / 2; fill.masksToBounds = true }
            ring.frame = bounds.insetBy(dx: -5, dy: -5); ring.borderWidth = 3; ring.borderColor = HUDColor.yellow
            ring.isHidden = true
            let inner = HUDLayer.plain(); inner.frame = ring.bounds.insetBy(dx: 3, dy: 3)
            inner.borderWidth = 2; inner.borderColor = HUDColor.nearBlack
            ring.addSublayer(inner)
            layer.addSublayer(fill); layer.addSublayer(ring)
        }
        setTarget(bounds)
    }

    private func render() { HUDMotion.perform { ring.isHidden = !isSelected } }
    override func hoverChanged() {
        HUDMotion.animate(layer, "transform.scale", to: isHovered && isEnabled ? 1.08 : 1, duration: HUDDuration.hover, env: env)
    }
    override var accessibilityRole: HUDAccessibilityItem.Role? { .tab(selected: isSelected) }
}

/// A drag handle in the grip motif (two columns of three 2 px dots; TODO cards,
/// the Modules list): a drag past 3 px reports its start, each move and the
/// release in the grip's coordinates; a press without a drag activates it.
/// Without a label it stays out of VoiceOver, whose users get the owner's move
/// actions instead.
final class HUDDragGrip: HUDControl {
    enum Phase { case began, moved, ended }
    var onDrag: ((Phase, CGPoint) -> Void)?
    private let dots = HUDLayer.shape("grip.dots")
    private var start: CGPoint?
    private(set) var isDragging = false
    /// How far the pointer travels before a press becomes a drag.
    static let liftDistance: CGFloat = 3
    /// The dots' box: two columns of three 2 px dots, 4 px apart.
    static let dotsSize = CGSize(width: 6, height: 10)

    /// While a dragged row is `offset` points below the top of a list `length`
    /// points tall (negative above it), the signed number of points the list
    /// scrolls toward the pointer: up to 12 within 36 points of an edge or
    /// past it, negative toward the top, 0 elsewhere.
    static func edgeScrollStep(offset: CGFloat, length: CGFloat) -> CGFloat {
        let band: CGFloat = 36, step: CGFloat = 12
        if offset < band { return -min(step, band - offset) }
        if offset > length - band { return min(step, offset - length + band) }
        return 0
    }

    init(id: String, label: String = "", size: CGSize, dotsAt origin: CGPoint, env: HUDDesignEnvironment) {
        super.init(id: id, label: label, env: env)
        let bounds = CGRect(origin: .zero, size: size)
        HUDMotion.perform {
            layer.bounds = bounds
            dots.frame = CGRect(origin: origin, size: Self.dotsSize); dots.path = Self.dots(columns: 2, rows: 3)
            dots.fillColor = HUDColor.bracket
            layer.addSublayer(dots)
        }
        setTarget(bounds)
    }

    /// Another size in place (a row that grew or shrank under it); the dots stay.
    func setSize(_ size: CGSize) {
        let bounds = CGRect(origin: .zero, size: size)
        guard bounds != layer.bounds else { return }
        HUDMotion.perform { layer.bounds = bounds }
        setTarget(bounds)
    }

    /// The grip motif: 2 px squares 4 px apart (the desktop notes' titles use it too).
    static func dots(columns: Int, rows: Int) -> CGPath {
        let path = CGMutablePath()
        for column in 0..<columns { for row in 0..<rows { path.addRect(CGRect(x: CGFloat(column) * 4, y: CGFloat(row) * 4, width: 2, height: 2)) } }
        return path
    }

    override func hoverChanged() {
        HUDMotion.animate(dots, "fillColor", to: isHovered || isDragging ? HUDColor.nearBlack : HUDColor.bracket,
                          duration: HUDDuration.hover, timing: HUDEasing.ease, env: env)
    }

    override func pointerDown(at point: CGPoint) -> Bool {
        guard isEnabled else { return false }
        start = point; isDragging = false
        return true
    }

    override func pointerDragged(to point: CGPoint) {
        guard let start else { return }
        if !isDragging {
            guard hypot(point.x - start.x, point.y - start.y) > Self.liftDistance else { return }
            isDragging = true
            onDrag?(.began, start)
        }
        onDrag?(.moved, point)
    }

    override func pointerUp(at point: CGPoint) {
        defer { start = nil; isDragging = false; hoverChanged() }
        if isDragging { onDrag?(.ended, point) } else if contains(point) { activate() }
    }

    /// The grip is shown and unclipped under `point` (in `root`): its owner's
    /// cursor is the open hand there.
    func isUnderPointer(_ point: CGPoint, in root: CALayer) -> Bool {
        layer.isVisible(in: root) && layer.isUnclipped(point, in: root) && contains(layer.convert(point, from: root))
    }

    /// The drag-to-reorder hint every grip list shares (TODO cards, App
    /// Shortcut rows, Modules): the closed hand while a row is lifted, the
    /// open hand over a shown grip, otherwise the owner has no cursor.
    static func cursor<Grips: Sequence>(lifted: Bool, grips: Grips, at point: CGPoint?, in root: CALayer) -> NSCursor?
        where Grips.Element == HUDDragGrip {
        if lifted { return .closedHand }
        guard let point else { return nil }
        return grips.contains { $0.isUnderPointer(point, in: root) } ? .openHand : nil
    }

    override func clearInteractionState() {
        if isDragging, let start { onDrag?(.ended, start) }
        start = nil; isDragging = false
        super.clearInteractionState()
    }

    override var accessibilityRole: HUDAccessibilityItem.Role? { label.isEmpty ? nil : .button }
}

extension NSView {
    /// AppKit picks this view's cursor at a window point: a text editor, an
    /// editable or selectable field, or its own cursor-update region. The HUD
    /// shells yield to it instead of setting a pointer there.
    func ownsNativeCursor(atWindowPoint windowPoint: CGPoint) -> Bool {
        if self is NSTextView || (self as? NSTextField).map({ $0.isEditable || $0.isSelectable }) == true { return true }
        return trackingAreas.contains {
            $0.options.contains(.cursorUpdate) && ($0.options.contains(.inVisibleRect) || $0.rect.contains(convert(windowPoint, from: nil)))
        }
    }
}

/// A row lifted by its HUDDragGrip in a scrolling list (the Notes TODO cards,
/// the App Shortcut rows). Lift: the row rises over the others. Drag: it
/// follows the pointer, the list scrolls under it past its edges and the
/// others glide to their new slots. Drop: it settles into its slot and the
/// owner saves `order`. Row `slot` sits at `top + slot * pitch` in the list
/// content; points are in `root`, where the owner converts the grip's points.
/// Everything happens on pointer events; nothing runs between them.
struct HUDListReorder<ID: Hashable> {
    let id: ID
    let top: CGFloat
    let pitch: CGFloat
    private let grab: CGFloat
    private(set) var index: Int
    private(set) var order: [ID]
    /// The horizontal distance dragged (`moveFreely`), and where the row stood across before it.
    private(set) var shift: CGFloat = 0
    private var restX: CGFloat?

    func slotY(_ slot: Int) -> CGFloat { top + CGFloat(slot) * pitch }

    /// The slot a row whose top stands at `y` (list content) is nearest,
    /// within the list: the same for every place the row was grabbed.
    func slot(forTop y: CGFloat) -> Int { min(max(0, Int(((y - top) / pitch).rounded())), order.count - 1) }

    /// The slot the lifted row is nearest after `moveFreely` (its own slot until it moves).
    private(set) var nearestSlot: Int

    /// Where the pointer puts the lifted row's top after `moveFreely`
    /// (list content), before the first and last slots stop the row: past
    /// either end it keeps saying how far the row was taken.
    private(set) var pointerTop: CGFloat

    /// Lifts `id` (nil when it is not in `order`), grabbed at `grabY` in the
    /// list content (converted when the press began).
    init?(lifting id: ID, order: [ID], layer: CALayer, grabY: CGFloat, top: CGFloat, pitch: CGFloat, env: HUDDesignEnvironment) {
        guard let index = order.firstIndex(of: id) else { return nil }
        self.id = id; self.top = top; self.pitch = pitch; self.index = index; self.order = order; nearestSlot = index
        pointerTop = top + CGFloat(index) * pitch
        grab = grabY - pointerTop
        HUDMotion.perform { layer.zPosition = 10 }
        HUDMotion.animate(layer, "transform.scale", to: 1.015, duration: HUDDuration.hover, env: env)
    }

    /// The lifted row follows `point`; the others reflow when its slot changes.
    mutating func move(to point: CGPoint, list: HUDScrollArea, root: CALayer, layers: (ID) -> CALayer?, env: HUDDesignEnvironment) {
        let local = list.content.convert(point, from: root)
        guard let lifted = layers(id) else { return }
        // Past the list's edges the list scrolls under the row.
        let visible = list.layer.bounds.height, edge = list.layer.convert(point, from: root).y
        if edge < 0 { list.setOffset(max(0, list.offset + edge * 0.5)); list.noteScroll() }
        else if edge > visible { list.setOffset(min(list.maximumOffset, list.offset + (edge - visible) * 0.5)); list.noteScroll() }
        let y = min(max(slotY(0), local.y - grab), slotY(order.count - 1))
        Self.stopGlide(lifted)
        HUDMotion.perform { lifted.position.y = y + lifted.bounds.height / 2 }
        let target = slot(forTop: y)
        guard target != index else { return }
        order.remove(at: index); order.insert(id, at: target); index = target
        for (slot, other) in order.enumerated() where other != id {
            guard let layer = layers(other) else { continue }
            HUDMotion.animate(layer, "position.y", to: slotY(slot) + layer.bounds.height / 2, duration: HUDDuration.listSlide,
                              timing: HUDEasing.listSlide, env: env)
        }
    }

    /// The lifted row follows `point` (in `root`, pressed at `start`)
    /// without reordering `order`; its owner works out the drop from
    /// `nearestSlot` and `shift` and lays the other rows out for it (Map &
    /// Operation's operation rows, whose drop can also make a branch):
    /// across within `horizontal` of where it was lifted, and down the
    /// list's slots. The list never scrolls.
    mutating func moveFreely(to point: CGPoint, from start: CGPoint, horizontal: ClosedRange<CGFloat>, list: CALayer, root: CALayer,
                             layer: CALayer) {
        let local = list.convert(point, from: root)
        if restX == nil { restX = layer.position.x }
        shift = point.x - start.x
        pointerTop = local.y - grab
        let x = restX! + min(max(horizontal.lowerBound, shift), horizontal.upperBound)
        let y = min(max(slotY(0), pointerTop), slotY(order.count - 1))
        Self.stopGlide(layer)
        HUDMotion.perform { layer.position = CGPoint(x: x, y: y + layer.bounds.height / 2) }
        nearestSlot = slot(forTop: y)
    }

    /// A row lifted while it still glides into place (a drop just before)
    /// follows the pointer from the first event, not the glide.
    private static func stopGlide(_ layer: CALayer) {
        for key in ["hud.position", "hud.position.x", "hud.position.y"] { layer.removeAnimation(forKey: key) }
    }

    /// The lifted row settles into its slot (and back across after
    /// `moveFreely`); the owner then saves `order`.
    func drop(_ layer: CALayer?, env: HUDDesignEnvironment) {
        guard let layer else { return }
        HUDMotion.animate(layer, "position.y", to: slotY(index) + layer.bounds.height / 2, duration: HUDDuration.listSlide,
                          timing: HUDEasing.listSlide, env: env)
        if let restX { HUDMotion.animate(layer, "position.x", to: restX, duration: HUDDuration.listSlide, timing: HUDEasing.listSlide, env: env) }
        HUDMotion.animate(layer, "transform.scale", to: 1, duration: HUDDuration.listSlide, timing: HUDEasing.listSlide, env: env)
        HUDMotion.perform { layer.zPosition = 0 }
    }

    /// Every row returns at once to its slot in `saved` (the module was left
    /// mid-drag, or the order could not be saved).
    func cancel(restoring saved: [ID], layers: (ID) -> CALayer?) {
        for (slot, id) in saved.enumerated() {
            guard let layer = layers(id) else { continue }
            HUDMotion.perform {
                layer.position.y = slotY(slot) + layer.bounds.height / 2
                if id == self.id, let restX { layer.position.x = restX }
                layer.zPosition = 0; layer.transform = CATransform3DIdentity
            }
        }
    }

    /// Runs `body` once the dropped row has landed (the owner re-renders so
    /// the page order, which VoiceOver reads, follows the new order).
    static func afterLanding(env: HUDDesignEnvironment, _ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (env.reducesMotion ? 0 : 0.2), execute: body)
    }

    /// A whole grip drag from `start` by `slots` rows (verification).
    static func simulate(from start: CGPoint, slots: Int, pitch: CGFloat, _ drag: (HUDDragGrip.Phase, CGPoint) -> Void) {
        let end = CGPoint(x: start.x, y: start.y + CGFloat(slots) * pitch)
        drag(.began, start); drag(.moved, end); drag(.ended, end)
    }
}
