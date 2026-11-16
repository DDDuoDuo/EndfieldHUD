import AppKit
import QuartzCore

/// The open assignment's route in the assignment level (DESIGN §2 item 3,
/// the demo's `drawRoute`): a line from each operation's tag to the one
/// before it (`MapOperationAssignments.predecessor`): solid in the theme
/// colour when both are cleared, solid in the ink when the first one is,
/// dashed in the ink at `Route.openAlpha` otherwise; and a small square at
/// each tag, in the theme colour once it is cleared. The ink is the map's
/// light ink on land and the sea ink on Aegir. Vector paths in world units
/// in the Terra world layer, under the pin plane: the camera's transform
/// scales them with the ground, so a pan or zoom draws nothing again.
final class TerraRoute {
    enum Style: Equatable { case bothCleared, firstCleared, open }

    struct Segment: Equatable {
        /// The operation before (`from`) and the one that follows it (`to`).
        let from: UUID
        let to: UUID
        let start: CGPoint
        let end: CGPoint
        let style: Style
    }

    /// Each tag joined to its predecessor's when both are placed, at the
    /// points `point` gives (the tags' spots, a dragged tag where it is held).
    static func segments(_ tags: [TerraSurface.Tag], at point: (TerraSurface.Tag) -> CGPoint) -> [Segment] {
        let byID = Dictionary(tags.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return tags.compactMap { tag in
            guard let previous = tag.previous.flatMap({ byID[$0] }) else { return nil }
            let first = previous.status == .cleared, second = tag.status == .cleared
            let style: Style = first && second ? .bothCleared : first ? .firstCleared : .open
            return Segment(from: previous.id, to: tag.id, start: point(previous), end: point(tag), style: style)
        }
    }

    let layer = HUDLayer.plain("terra.route")
    private let bothCleared = HUDLayer.shape("terra.route.cleared")
    private let firstCleared = HUDLayer.shape("terra.route.firstCleared")
    private let open = HUDLayer.shape("terra.route.open")
    private let clearedSquares = HUDLayer.shape("terra.route.squares.cleared")
    private let openSquares = HUDLayer.shape("terra.route.squares.open")
    private var lines: [CAShapeLayer] { [bothCleared, firstCleared, open, clearedSquares, openSquares] }
    /// The segments drawn now.
    private(set) var shown: [Segment] = []

    init() {
        typealias R = MapOperationMetric.Route
        HUDMotion.perform {
            layer.anchorPoint = .zero; layer.isHidden = true
            for line in lines {
                line.anchorPoint = .zero
                line.fillColor = nil; line.lineCap = .round
                layer.addSublayer(line)
            }
            bothCleared.lineWidth = R.clearedWidth; firstCleared.lineWidth = R.clearedWidth
            open.lineWidth = R.width; open.lineDashPattern = R.dash
            clearedSquares.lineWidth = 0; openSquares.lineWidth = 0
        }
    }

    /// The theme colour and the ink (land or sea) in place.
    func setColors(accent: CGColor, ink: CGColor) {
        HUDMotion.perform {
            bothCleared.strokeColor = accent; clearedSquares.fillColor = accent
            firstCleared.strokeColor = ink; openSquares.fillColor = ink
            open.strokeColor = ink.copy(alpha: ink.alpha * MapOperationMetric.Route.openAlpha)
        }
    }

    /// The route between `tags` at `point`, or none; `scale` is the backing
    /// scale of a world unit on screen (the paths stay sharp at the camera's zoom).
    func show(_ tags: [TerraSurface.Tag], at point: (TerraSurface.Tag) -> CGPoint, scale: CGFloat) {
        let segments = Self.segments(tags, at: point)
        shown = segments
        let paths = [Style.bothCleared, .firstCleared, .open].map { style -> CGPath in
            let path = CGMutablePath()
            for segment in segments where segment.style == style { path.move(to: segment.start); path.addLine(to: segment.end) }
            return path
        }
        let side = MapOperationMetric.Route.square
        let cleared = CGMutablePath(), others = CGMutablePath()
        for tag in tags {
            let centre = point(tag)
            (tag.status == .cleared ? cleared : others).addRect(CGRect(x: centre.x - side / 2, y: centre.y - side / 2, width: side, height: side))
        }
        HUDMotion.perform {
            layer.isHidden = tags.isEmpty
            bothCleared.path = paths[0]; firstCleared.path = paths[1]; open.path = paths[2]
            clearedSquares.path = cleared; openSquares.path = others
        }
        setScale(scale)
    }

    /// The backing scale for the camera at rest.
    func setScale(_ scale: CGFloat) {
        guard scale.isFinite, scale > 0, scale != bothCleared.contentsScale else { return }
        HUDMotion.perform { lines.forEach { $0.contentsScale = scale } }
    }

    /// The layers a route adds to the map (the layer counts' limits).
    var layerCount: Int { 1 + lines.count }
}
