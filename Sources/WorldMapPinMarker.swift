import AppKit
import QuartzCore

/// v1.2.0's map pin, shared by the Earth map (`WorldMapSurface`) and the Terra
/// map's assignment dots and player marker (`TerraSurface`): a dark contrast
/// disc, the pulse ring, the ring and the dot, in v1.2.0's units ×
/// `WorldMapCanvas.unitScale` × `scale`; the player arrow's halo, beam and
/// glyph (`WorldMapPinArtwork`) are added the first time a marker becomes the
/// player. Pin colours are `WorldMapPinArtwork`'s fixed colours.
enum WorldMapPinMarker {
    static let pulseKey = "map.pulse"
    static let pulseName = "map.pin.pulse"
    /// The player arrow's glyph layer: the one part that turns (OEM's arrow
    /// points the way the player walks; the beam and the halo stay upright).
    static let playerGlyphName = "map.pin.player"
    /// The pulse ring's resting opacity: the selected pin's is brighter.
    static let restingPulseOpacity: Float = 0.25
    static let selectedPulseOpacity: Float = 0.65
    /// v1.2.0 hit radius: the player arrow is larger than the round pins.
    static func pinHitRadius(_ style: MapPinStyle) -> CGFloat { (style == .player ? 13 : 9) * WorldMapCanvas.unitScale }
    /// Pins that pulse at once (v1.2.0): the selected one first, then the newest.
    static let pulsingPinLimit = 12

    /// The player arrow's parts in v1.2.0's units (centred on the marker, y
    /// down, × `WorldMapCanvas.unitScale` × the marker's scale), shared by
    /// the 2D maps and OEM's 3D Map: the halo, the narrow vertical beam
    /// (screen-blended over the map) and the glyph's square.
    enum Player {
        static let halo = CGRect(x: -24, y: -26, width: 48, height: 52)
        static let haloOpacity: Float = 0.149
        static let beam = CGRect(x: -3, y: -106, width: 6, height: 102)
        static let beamOpacity: Float = 0.72
        static let beamCompositing = "screenBlendMode"
        static let glyphSide: CGFloat = 24

        /// `rect` in layer points at the scale factor `k`.
        static func scaled(_ rect: CGRect, _ k: CGFloat) -> CGRect {
            CGRect(x: rect.minX * k, y: rect.minY * k, width: rect.width * k, height: rect.height * k)
        }
    }

    /// A marker centred on its position; `name` identifies it in the layer tree.
    static func make(name: String, scale: CGFloat = 1, contentsScale: CGFloat) -> CALayer {
        let k = WorldMapCanvas.unitScale * scale
        func circle(_ name: String, _ r: CGFloat, lineWidth: CGFloat = 0) -> CAShapeLayer {
            let shape = CAShapeLayer(); shape.name = name
            shape.path = CGPath(ellipseIn: CGRect(x: -r * k, y: -r * k, width: 2 * r * k, height: 2 * r * k), transform: nil)
            shape.lineWidth = lineWidth * k; shape.contentsScale = contentsScale
            return shape
        }
        let marker = CALayer()
        marker.name = name
        marker.bounds = CGRect(x: -24 * k, y: -24 * k, width: 48 * k, height: 48 * k)
        let contrast = circle("map.pin.contrast", 5.3)
        contrast.fillColor = CGColor(gray: 0.06, alpha: 0.82)
        let pulse = circle(pulseName, 8, lineWidth: 0.55), ring = circle("map.pin.ring", 4, lineWidth: 1.2)
        pulse.fillColor = nil; ring.fillColor = nil
        [contrast, pulse, ring, circle("map.pin.dot", 1.8)].forEach(marker.addSublayer)
        return marker
    }

    static func style(_ marker: CALayer, as style: MapPinStyle, scale: CGFloat = 1, contentsScale: CGFloat) {
        let player = style == .player, color = WorldMapPinArtwork.color(for: style).cgColor, k = WorldMapCanvas.unitScale * scale
        if player, !(marker.sublayers ?? []).contains(where: { $0.name == playerGlyphName }) {
            let halo = CALayer(); halo.name = "map.pin.playerHalo"
            halo.frame = Player.scaled(Player.halo, k)
            halo.contents = WorldMapPinArtwork.playerHalo; halo.opacity = Player.haloOpacity
            // The original's narrow vertical beam (its material tint applied
            // once in the shared image), screen-blended over the map.
            let beam = CALayer(); beam.name = "map.pin.playerBeam"
            beam.frame = Player.scaled(Player.beam, k)
            beam.contents = WorldMapPinArtwork.playerBeam
            beam.compositingFilter = Player.beamCompositing; beam.opacity = Player.beamOpacity
            let glyph = CALayer(); glyph.name = playerGlyphName
            // Its anchor on the arrow's axis at the marker's centre, so a turn turns it about the player's point.
            let frame = playerGlyphFrame(side: Player.glyphSide * k)
            glyph.anchorPoint = CGPoint(x: -frame.minX / frame.width, y: -frame.minY / frame.height)
            glyph.frame = frame
            glyph.contents = WorldMapPinArtwork.playerGlyph; glyph.contentsGravity = .resizeAspect
            [halo, beam, glyph].forEach { $0.contentsScale = contentsScale }
            marker.insertSublayer(halo, at: 0); marker.addSublayer(beam); marker.addSublayer(glyph)
        }
        for item in marker.sublayers ?? [] {
            switch item.name {
            case "map.pin.contrast", "map.pin.ring": item.isHidden = player
            case "map.pin.dot": item.isHidden = player; (item as? CAShapeLayer)?.fillColor = color
            case pulseName: break
            default: item.isHidden = !player
            }
            if item.name == "map.pin.ring" || item.name == pulseName { (item as? CAShapeLayer)?.strokeColor = color }
        }
    }

    /// The player arrow's square, `side` wide: the image is fitted in it
    /// (aspect kept) and moved so the arrow's own axis, not the image's
    /// middle, stands on the marker's centre line, where the beam is.
    static func playerGlyphFrame(side: CGFloat) -> CGRect {
        let image = WorldMapPinArtwork.playerGlyph
        let aspect = image.map { CGFloat($0.width) / CGFloat(max(1, $0.height)) } ?? 1
        let drawnWidth = aspect >= 1 ? side : side * aspect
        let axis = (side - drawnWidth) / 2 + WorldMapPinArtwork.playerGlyphAxis * drawnWidth
        return CGRect(x: -axis, y: -side / 2, width: side, height: side)
    }

    /// The glyph's turn (radians, about the marker's centre) that points the
    /// arrow, drawn pointing up, along `way` on a plane whose y points down
    /// the screen, as the marker's; nil keeps it up.
    static func playerTurn(toward way: CGVector?) -> CGFloat { way.map { atan2($0.dx, -$0.dy) } ?? 0 }

    /// The pulse ring of a marker: its v1.2.0 loop while pulsing, otherwise at rest.
    static func setPulse(_ marker: CALayer, pulsing: Bool, selected: Bool) {
        guard let ring = marker.sublayers?.first(where: { $0.name == pulseName }) else { return }
        let opacity: Float = pulsing ? 0 : (selected ? selectedPulseOpacity : restingPulseOpacity)
        if ring.opacity != opacity { ring.opacity = opacity }
        if pulsing, ring.animation(forKey: pulseKey) == nil {
            let growth = CABasicAnimation(keyPath: "transform.scale"); growth.fromValue = 0.65; growth.toValue = 2.7
            let fade = CAKeyframeAnimation(keyPath: "opacity"); fade.values = [0.05, 0.65, 0]; fade.keyTimes = [0, 0.12, 1]
            let pulse = CAAnimationGroup(); pulse.animations = [growth, fade]; pulse.duration = 1.7; pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(pulse, forKey: pulseKey)
        } else if !pulsing, ring.animation(forKey: pulseKey) != nil { ring.removeAnimation(forKey: pulseKey) }
    }

    /// Which pins pulse: at most `limit`, the selected first, then the newest
    /// (v1.2.0's order, `pulsingPinLimit`).
    static func pulsing<ID: Hashable>(_ pins: [(id: ID, selected: Bool, created: Date)], limit: Int) -> Set<ID> {
        Set(pins.sorted { ($0.selected ? 1 : 0, $0.created) > ($1.selected ? 1 : 0, $1.created) }.prefix(max(0, limit)).map(\.id))
    }

    /// Pulse loops running under `layer`.
    static func pulseCount(in layer: CALayer) -> Int {
        (layer.animation(forKey: pulseKey) != nil ? 1 : 0) + (layer.sublayers ?? []).reduce(0) { $0 + pulseCount(in: $1) }
    }

    /// The v1.2.0 style change: a short turn-in (callers skip it under Reduce Motion).
    static func playStyleChange(_ marker: CALayer) {
        let turn = CABasicAnimation(keyPath: "transform.rotation.z"); turn.fromValue = -0.12; turn.toValue = 0
        let opacity = CABasicAnimation(keyPath: "opacity"); opacity.fromValue = 0.45; opacity.toValue = 1
        let change = CAAnimationGroup(); change.animations = [turn, opacity]; change.duration = 0.16
        change.timingFunction = CAMediaTimingFunction(name: .easeOut)
        marker.add(change, forKey: "map.style")
    }
}
