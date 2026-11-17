import AppKit
import QuartzCore

/// The country levels' marks besides the coordinate tag (DESIGN §2 items 2
/// and 3, §5): an assignment pin's label plate and the assignment level's
/// operation tags. Both stand in the Terra map's pin plane, in box px (demo
/// px × `MapOperationMetric.demoScale`), and keep the map's dark look in both
/// themes (`HUDTheme.dark` tokens). Their pictures are painted on the maps'
/// paint worker (`TerraSurface` starts the job): a sector's 64 plates built
/// from chips and text layers took 18 ms on the main thread, and 8 tags'
/// pictures 8 ms. Text a worker draws is resolved on the main thread first.

/// A picture beside a mark: the image and its rect in the mark (box px).
struct TerraMarkPicture {
    let image: CGImage
    let rect: CGRect
    var byteCount: Int { TerraWorldImage.bytes(of: image) }
}

/// An assignment pin's label plate (the demo's `asgDotHTML`, CSS `.dot .lb`):
/// its code on a chip in the pin colour, its title and its percent on a
/// near-black plate with a hard shadow down-left, beside the pin.
enum TerraPinPlate {
    /// What a plate shows, in the UI's language (`HUDTextLanguage.tag()`), at a backing scale.
    struct Look: Equatable {
        let code: String
        let title: String
        let percent: Int
        let cleared: Bool
        let language: String
        let scale: CGFloat
    }

    /// Paints the plate (any thread); nil when out of memory.
    static func picture(_ look: Look) -> TerraMarkPicture? {
        typealias P = MapOperationMetric.PinPlate
        let ds = MapOperationMetric.demoScale, dark = HUDTheme.dark
        let size = P.textSize * ds, height = P.height * ds, gap = P.gap * ds
        let codeStyle = HUDTextStyle(size: size, weight: .bold, color: HUDColor.nearBlack)
        let titleStyle = HUDTextStyle(size: size, weight: .medium, color: dark.textOnDark)
        let percentStyle = HUDTextStyle(size: size, weight: .light, color: dark.segmentedText, tabular: true)
        // Recording mode leaves the title out (D25): the code and the percent remain.
        let parts = [(look.code, codeStyle), (look.title, titleStyle), ("\(look.percent)%", percentStyle)].filter { !$0.0.isEmpty }
        let widths = parts.map { HUDText.width($0.0, $0.1, language: look.language) }
        let chip = CGRect(x: P.offset.x * ds, y: P.offset.y * ds, width: widths[0] + 2 * P.codePadding * ds, height: height)
        let plate = CGRect(x: chip.minX, y: chip.minY, width: chip.width + widths.dropFirst().reduce(0) { $0 + gap + $1 } + P.trailing * ds, height: height)
        guard let backed = backing(plate, scale: look.scale) else { return nil }
        let ctx = backed.ctx, rect = backed.rect
        ctx.setFillColor((look.cleared ? WorldMapPinArtwork.green : WorldMapPinArtwork.yellow).cgColor); ctx.fill(chip)
        var x = chip.minX + P.codePadding * ds
        for (index, (text, style)) in parts.enumerated() {
            HUDArtwork.draw(text, style: style, in: CGRect(x: x, y: plate.minY, width: widths[index], height: height), ctx: ctx, language: look.language)
            x += widths[index] + (index == 0 ? P.codePadding * ds + gap : gap)
        }
        return ctx.makeImage().map { TerraMarkPicture(image: $0, rect: rect) }
    }

    /// A new context at `scale` holding `plate` filled near-black with its
    /// hard shadow down-left, and the context's rect (the plate and its
    /// shadow): the pins' plates and the Earth clocks' (`EarthClockPlate`).
    /// Nil when out of memory.
    static func backing(_ plate: CGRect, scale: CGFloat) -> (ctx: CGContext, rect: CGRect)? {
        typealias P = MapOperationMetric.PinPlate
        let ds = MapOperationMetric.demoScale
        let shadow = plate.offsetBy(dx: P.shadow.width * ds, dy: P.shadow.height * ds)
        let rect = plate.union(shadow).integral
        guard let ctx = TerraOutlinePainter.context(for: rect, density: scale) else { return nil }
        ctx.setFillColor(MapOperationPalette.Marks.pinPlateShadow); ctx.fill(shadow)
        // The plate's own colour is translucent: the shadow is cleared under it, as a box shadow.
        ctx.setBlendMode(.clear); ctx.fill(plate); ctx.setBlendMode(.normal)
        ctx.setFillColor(MapOperationPalette.Marks.pinPlate); ctx.fill(plate)
        return (ctx, rect)
    }
}

/// An operation tag (the demo's `fillNode`, CSS `.nd`, `hexBadge`): a cap
/// pill in the status colour with its glow, the lead line, and the tag: the
/// band (OPERATION, OVERDUE or LOCKED) over the light plate with the hex
/// badge and the operation's code, one picture painted on the paint worker.
/// The pill is a shared picture per colour. The tag grows on hover, and in
/// the country levels its pill hops.
final class TerraOperationTag {
    /// The theme colour's inks the badge uses, read on the main thread.
    struct Inks: Equatable {
        let primaryButton: [CGColor]
        let yellow: CGColor
        let yellowLow: CGColor
        let plateInk: CGColor

        static var current: Inks {
            Inks(primaryButton: HUDColor.primaryButton, yellow: HUDColor.yellow, yellowLow: HUDColor.yellowLow, plateInk: HUDColor.plateInk)
        }
    }

    /// What the tag shows (`TerraSurface.Tag`), its band's text in the UI's
    /// language, on Aegir's sea or not, at a backing scale.
    struct Look: Equatable {
        let label: String
        let status: MapOperationAssignments.OperationStatus
        let badge: TerraSurface.Tag.Badge
        let band: String
        let language: String
        let inks: Inks
        let sea: Bool
        let scale: CGFloat
    }

    /// Carries the pin plane's transform (`TerraSurface.markTransform`).
    let mark = HUDLayer.plain("terra.tag")
    /// Holds the rest; it pops in when the tag is first shown.
    let body = HUDLayer.plain("terra.tag.body")
    private let pill = HUDLayer.plain("terra.tag.pill")
    private let lead = HUDLayer.shape("terra.tag.lead")
    private let tag = HUDLayer.plain("terra.tag.plate")
    /// The selected tag's corner marks (the demo's `.nd.sel`): the open
    /// operation panel's operation. Made while selected only (at most one
    /// tag is), so the other tags carry no hidden layer for them.
    private var corners: CAShapeLayer?
    private(set) var isSelected = false
    /// The look asked for, and the look of the picture shown.
    private(set) var look: Look?
    private(set) var paintedLook: Look?
    private(set) var isHovered = false
    /// The tag's rect in the mark at rest (box px), for hit-testing; empty until its picture lands.
    private(set) var hitBox: CGRect = .zero
    private static let hopKey = "terra.tag.hop", scaleKey = "terra.tag.scale"

    init() {
        typealias T = MapOperationMetric.Tag
        let ds = MapOperationMetric.demoScale
        HUDMotion.perform {
            lead.path = {
                let path = CGMutablePath()
                path.addLines(between: T.lead.map { CGPoint(x: $0.x * ds, y: $0.y * ds) })
                return path
            }()
            lead.fillColor = nil; lead.lineWidth = T.leadWidth * ds
            tag.position = CGPoint(x: T.origin.x * ds, y: T.origin.y * ds)
            tag.transform = CATransform3DMakeScale(T.restScale, T.restScale, 1)
            [lead, pill, tag].forEach(body.addSublayer)
            mark.addSublayer(body)
        }
    }

    /// Shows or hides the corner marks in place (no repaint).
    func setSelected(_ selected: Bool) {
        guard selected != isSelected else { return }
        isSelected = selected
        layOutCorners()
    }

    /// The marks stand around the tag at rest, top left and bottom right
    /// (`Tag.selection`), once its picture has landed.
    private func layOutCorners() {
        typealias T = MapOperationMetric.Tag
        let ds = MapOperationMetric.demoScale
        HUDMotion.perform {
            guard isSelected, !hitBox.isEmpty else { corners?.removeFromSuperlayer(); corners = nil; return }
            let corners = self.corners ?? {
                let made = HUDLayer.shape("terra.tag.corners")
                // The surface set the scale of the layers made with the tag.
                made.contentsScale = lead.contentsScale
                body.addSublayer(made)
                self.corners = made
                return made
            }()
            let box = CGRect(x: hitBox.minX - T.selectionOutset.width * ds, y: hitBox.minY - T.selectionOutset.height * ds,
                             width: hitBox.width + (T.selectionOutset.width + T.selectionOutset.height) * ds,
                             height: hitBox.height + 2 * T.selectionOutset.height * ds)
            let path = CGMutablePath(), local = CGRect(origin: .zero, size: box.size)
            for corner in [HUDShape.Corners.topLeft, .bottomRight] {
                path.addPath(HUDShape.cornerMark(local, length: T.selectionMark * ds, width: T.selectionWidth * ds, corner: corner))
            }
            corners.frame = box
            corners.path = path
            corners.fillColor = HUDColor.yellow
        }
    }

    /// The lead for `look` at once; the pictures follow from the paint worker (`show`).
    func update(_ look: Look) {
        guard look != self.look else { return }
        self.look = look
        HUDMotion.perform {
            lead.strokeColor = look.status == .locked ? HUDTheme.dark.steel : look.sea ? MapOperationPalette.seaInk : HUDColor.nearBlack
            lead.contentsScale = look.scale
        }
    }

    /// The pictures painted for `look` (still the look asked for).
    func show(_ painted: Painted, for look: Look) {
        guard look == self.look else { return }
        paintedLook = look
        typealias T = MapOperationMetric.Tag
        let ds = MapOperationMetric.demoScale, rect = painted.picture.rect
        HUDMotion.perform {
            tag.bounds = CGRect(origin: .zero, size: rect.size)
            tag.anchorPoint = CGPoint(x: -rect.minX / rect.width, y: (painted.height - rect.minY) / rect.height)
            tag.contentsScale = look.scale
            tag.contents = painted.picture.image
            pill.frame = Self.pillFrame
            pill.contentsScale = look.scale
            pill.contents = painted.pill
        }
        let width = rect.maxX - T.badgeLeft * ds
        hitBox = CGRect(x: T.origin.x * ds + T.badgeLeft * ds * T.restScale, y: T.origin.y * ds - painted.height * T.restScale,
                        width: width * T.restScale, height: painted.height * T.restScale)
        layOutCorners()
    }

    var pictureBytes: Int { TerraWorldImage.bytes(of: tag.contents) }

    /// Hover grows the tag; in the country levels (`hops`) the pill hops once.
    func setHovered(_ hovered: Bool, hops: Bool, env: HUDDesignEnvironment) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        typealias T = MapOperationMetric.Tag
        let scale = hovered ? T.hoverScale : T.restScale
        HUDMotion.animate(tag, "transform", to: CATransform3DMakeScale(scale, scale, 1), duration: HUDDuration.hover, timing: HUDEasing.ease,
                          env: env, key: Self.scaleKey)
        let duration = MapOperationDuration.resolved(MapOperationDuration.pillHop, reduceMotion: env.reducesMotion)
        guard hovered, hops, duration > 0 else { return }
        let hop = CAKeyframeAnimation(keyPath: "transform.translation.y")
        hop.values = [0, -T.pillHop * MapOperationMetric.demoScale, 0]
        hop.keyTimes = [0, NSNumber(value: T.pillHopPeak), 1]
        hop.duration = duration; hop.timingFunction = HUDEasing.snap
        pill.add(hop, forKey: Self.hopKey)
    }

    /// The demo's `capCol`: the pin yellow while active, red when overdue,
    /// the pin green when cleared, steel while locked.
    static func capColour(_ status: MapOperationAssignments.OperationStatus) -> CGColor {
        switch status {
        case .active: return WorldMapPinArtwork.yellow.cgColor
        case .overdue: return HUDColor.red
        case .cleared: return WorldMapPinArtwork.green.cgColor
        case .locked: return HUDTheme.dark.steel
        }
    }

    private static func colourName(_ status: MapOperationAssignments.OperationStatus) -> String {
        switch status {
        case .active: return "active"
        case .overdue: return "overdue"
        case .cleared: return "cleared"
        case .locked: return "locked"
        }
    }

    /// The pill's layer frame in the mark: the pill with its glow around it.
    private static var pillFrame: CGRect {
        typealias T = MapOperationMetric.Tag
        let ds = MapOperationMetric.demoScale
        return CGRect(x: T.pill.minX * ds, y: T.pill.minY * ds, width: T.pill.width * ds, height: T.pill.height * ds)
            .insetBy(dx: -T.pillGlow * ds, dy: -T.pillGlow * ds)
    }

    /// The pill's picture for a status, shared (`HUDArtwork.image`, any thread).
    private static func pillPicture(_ status: MapOperationAssignments.OperationStatus, scale: CGFloat) -> CGImage? {
        let glow = MapOperationMetric.Tag.pillGlow * MapOperationMetric.demoScale, colour = capColour(status)
        return HUDArtwork.image("terra.tag.pill.\(colourName(status))", size: pillFrame.size, scale: scale) { ctx, size in
            drawPill(in: CGRect(origin: .zero, size: size).insetBy(dx: glow, dy: glow), colour: colour, glow: glow, scale: scale, ctx: ctx)
        }
    }

    /// The pill: its glow outside it only (as a box shadow), then its
    /// gradient across it (light edge, the colour, a dark edge).
    private static func drawPill(in rect: CGRect, colour: CGColor, glow: CGFloat, scale: CGFloat, ctx: CGContext) {
        typealias T = MapOperationMetric.Tag
        let shape = CGPath(roundedRect: rect, cornerWidth: rect.width / 2, cornerHeight: rect.width / 2, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: glow * scale, color: colour)
        ctx.setFillColor(colour); ctx.addPath(shape); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.setBlendMode(.clear); ctx.addPath(shape); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(shape); ctx.clip()
        let colours = [MapOperationPalette.Marks.pillHighlight, colour, colour, MapOperationPalette.Marks.pillShade]
        if let gradient = CGGradient(colorsSpace: TerraOutlinePainter.colorSpace, colors: colours as CFArray, locations: T.pillStops) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.midY), end: CGPoint(x: rect.maxX, y: rect.midY), options: [])
        }
        ctx.restoreGState()
    }

    /// A tag's pictures: the band, plate, badge and code (box px, the tag's
    /// top-left at the origin), the tag's own height (the band over the
    /// plate), and its pill.
    struct Painted {
        let picture: TerraMarkPicture
        let height: CGFloat
        let pill: CGImage?
    }

    /// Paints a tag's pictures (any thread); nil when out of memory.
    static func picture(_ look: Look) -> Painted? {
        typealias T = MapOperationMetric.Tag
        let ds = MapOperationMetric.demoScale, dark = HUDTheme.dark
        let locked = look.status == .locked
        let bandStyle = HUDTextStyle(size: T.bandTextSize * ds, weight: .bold, color: locked ? dark.caption : dark.titleText,
                                     tracking: T.bandTracking, uppercase: true)
        let codeStyle = HUDTextStyle(size: T.codeSize * ds, weight: .medium, color: locked ? dark.secondaryButtonHover : dark.field)
        let codeWidth = HUDText.width(look.label, codeStyle, language: look.language)
        let bandWidth = HUDText.width(look.band, bandStyle, language: look.language)
        let width = ceil(max(T.bandInset * ds + bandWidth, (T.plateInsets.leading + T.plateInsets.trailing) * ds + codeWidth))
        let band = CGRect(x: 0, y: 0, width: width, height: T.bandHeight * ds)
        let plate = CGRect(x: 0, y: band.maxY, width: width, height: T.plateHeight * ds)
        let badge = CGRect(x: T.badgeLeft * ds, y: plate.midY - T.badgeSize.height * ds / 2, width: T.badgeSize.width * ds, height: T.badgeSize.height * ds)
        let shadow = plate.offsetBy(dx: 0, dy: T.shadowDrop * ds).insetBy(dx: -T.shadowBlur * ds, dy: -T.shadowBlur * ds)
        let rect = band.union(plate).union(badge).union(shadow).integral
        guard let ctx = TerraOutlinePainter.context(for: rect, density: look.scale) else { return nil }
        // The plate's soft shadow (offsets and blur are device px, y up).
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -T.shadowDrop * ds * look.scale), blur: T.shadowBlur * ds * look.scale,
                      color: MapOperationPalette.Marks.plateShadow)
        ctx.setFillColor(locked ? dark.caption : dark.titleText); ctx.fill(plate)
        ctx.restoreGState()
        // Its fine dot texture.
        ctx.saveGState()
        ctx.clip(to: plate)
        ctx.setFillColor(MapOperationPalette.Marks.plateDots)
        let pitch = T.dotPitch * ds, radius = T.dotRadius * ds
        var y = plate.minY + pitch / 2
        while y < plate.maxY + radius {
            var x = plate.minX + pitch / 2
            while x < plate.maxX + radius {
                ctx.addEllipse(in: CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
                x += pitch
            }
            y += pitch
        }
        ctx.fillPath()
        ctx.restoreGState()
        ctx.setFillColor(locked ? dark.separator : look.status == .overdue ? HUDColor.red : HUDColor.nearBlack)
        ctx.fill(band)
        HUDArtwork.draw(look.band, style: bandStyle, in: CGRect(x: T.bandInset * ds, y: band.minY, width: bandWidth, height: band.height), ctx: ctx,
                        language: look.language)
        HUDArtwork.draw(look.label, style: codeStyle, in: CGRect(x: T.plateInsets.leading * ds, y: plate.minY, width: codeWidth, height: plate.height),
                        ctx: ctx, language: look.language)
        drawBadge(look.badge, inks: look.inks, in: badge, language: look.language, ctx: ctx)
        guard let image = ctx.makeImage() else { return nil }
        return Painted(picture: TerraMarkPicture(image: image, rect: rect), height: plate.maxY, pill: pillPicture(look.status, scale: look.scale))
    }

    /// The hex badge alone, `side` tall at `scale` (the result popup's picture,
    /// HUDToast): drawn on the main thread at a clear, as small as the toast's box.
    static func badgeImage(_ badge: TerraSurface.Tag.Badge, inks: Inks, side: CGFloat, scale: CGFloat, language: String) -> CGImage? {
        typealias T = MapOperationMetric.Tag
        let rect = CGRect(x: 0, y: 0, width: side * T.badgeBox.width / T.badgeBox.height, height: side)
        guard let ctx = TerraOutlinePainter.context(for: rect, density: scale) else { return nil }
        drawBadge(badge, inks: inks, in: rect, language: language, ctx: ctx)
        return ctx.makeImage()
    }

    /// The hex badge (the demo's `hexBadge`) in `rect`, its box scaled to fit, centred.
    private static func drawBadge(_ badge: TerraSurface.Tag.Badge, inks: Inks, in rect: CGRect, language: String, ctx: CGContext) {
        typealias T = MapOperationMetric.Tag
        guard badge != .none else { return }
        let k = min(rect.width / T.badgeBox.width, rect.height / T.badgeBox.height)
        let origin = CGPoint(x: rect.midX - T.badgeBox.width * k / 2, y: rect.midY - T.badgeBox.height * k / 2)
        func polygon(_ points: [CGPoint]) -> CGPath {
            let path = CGMutablePath()
            path.addLines(between: points.map { CGPoint(x: origin.x + $0.x * k, y: origin.y + $0.y * k) })
            path.closeSubpath()
            return path
        }
        let outline = polygon(T.badgeOutline)
        func stroke(_ path: CGPath, _ colour: CGColor, _ width: CGFloat) {
            ctx.setStrokeColor(colour); ctx.setLineWidth(width * k); ctx.setLineJoin(.miter); ctx.addPath(path); ctx.strokePath()
        }
        func fill(_ path: CGPath, _ colour: CGColor) { ctx.setFillColor(colour); ctx.addPath(path); ctx.fillPath() }
        switch badge {
        case .none:
            return
        case .progress(let share):
            fill(outline, HUDColor.white(1)); stroke(outline, HUDTheme.dark.ringField, T.badgeRing)
            let inner = polygon(T.badgeInner), filled = T.badgeBox.height * k * CGFloat(min(1, max(0, share)))
            ctx.saveGState()
            ctx.clip(to: CGRect(x: origin.x, y: origin.y + T.badgeBox.height * k - filled, width: T.badgeBox.width * k, height: filled))
            fill(inner, inks.yellow); stroke(inner, inks.yellowLow, T.badgeInnerRing)
            ctx.restoreGState()
        case .overdue:
            fill(outline, HUDTheme.mixed(HUDColor.black(1), HUDColor.red, MapOperationPalette.Marks.overdueBadgeTint))
            stroke(outline, HUDColor.red, T.badgeRing)
            let style = HUDTextStyle(size: T.badgeMarkSize * k, weight: .black, color: HUDColor.red)
            let width = HUDText.width("!", style, language: language)
            HUDArtwork.draw("!", style: style, in: CGRect(x: rect.midX - width / 2, y: rect.midY - style.size / 2, width: width, height: style.size),
                            ctx: ctx, language: language)
        case .onTime, .late:
            ctx.saveGState()
            ctx.addPath(outline); ctx.clip()
            if let gradient = CGGradient(colorsSpace: TerraOutlinePainter.colorSpace, colors: inks.primaryButton as CFArray, locations: nil) {
                ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: origin.y), end: CGPoint(x: 0, y: origin.y + T.badgeBox.height * k), options: [])
            }
            ctx.restoreGState()
            stroke(outline, inks.plateInk, T.badgeFineRing)
            guard badge == .onTime else { return }
            for triangle in T.badgeGlyph { fill(polygon(triangle), HUDColor.nearBlack) }
            ctx.setFillColor(HUDColor.nearBlack)
            ctx.fill(CGRect(x: origin.x + T.badgeStem.minX * k, y: origin.y + T.badgeStem.minY * k, width: T.badgeStem.width * k, height: T.badgeStem.height * k))
        }
    }
}
