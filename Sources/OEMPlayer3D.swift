import Foundation
import simd

/// The player on the 3D Map (owner decisions 5 and 13): what a reading does
/// to the arrow, and its pictures as quads in the scene; the way it points
/// is the page's, one for both maps (`heading`, `plane`).
///
/// The arrow lies flat on the player's floor and points the way the player
/// walked between two readings of one level (north, the 2D map's up through
/// the level's transform, before the first move); a jump, a level change or
/// a gap keeps the last way. Its beam stands up from the floor, turned to
/// face the camera, bright at the floor and clear at its top; the halo lies
/// under both. Their sizes are `WorldMapPinMarker.Player`'s, as ground at
/// the view's zoom, so the arrow from straight above matches the 2D marker.
/// Readings and the way are kept in memory only, never cached, logged or
/// put in diagnostics (the `HypergryphMapPosition` rule).
enum OEMScenePlayer {
    /// One reading as the 3D Map takes it: the level it resolved to, the
    /// game position (metres) in that level's frame, whether the player is
    /// online in game and the reads run, and when it came (seconds).
    struct Reading: Equatable {
        let level: String
        let game: SIMD3<Double>
        let online: Bool
        let time: TimeInterval
    }

    /// What a reading does to the arrow drawn for the one before.
    enum Step: Equatable {
        /// A first reading, another level, a jump or a gap: it moves at once.
        case cut
        /// It glides to the new place.
        case glide
        /// It stands: the arrow stays (a glide under way goes on), and the step
        /// draws nothing unless Follow glides the camera back to an arrow left off the middle.
        case still
    }

    /// A move between readings no player walks (OEM's `IA`): farther across
    /// or up or down than a distance plus a speed times the time between.
    static func isJump(from previous: Reading, to next: Reading) -> Bool {
        let rules = OEMRules.Scene.self
        let time = min(max(0, next.time - previous.time), rules.jumpTimeCap), d = next.game - previous.game
        return hypot(d.x, d.z) > max(rules.jumpAcross.distance, rules.jumpAcross.speed * time)
            || abs(d.y) > max(rules.jumpUp.distance, rules.jumpUp.speed * time)
    }

    static func step(from previous: Reading?, to next: Reading) -> Step {
        let rules = OEMRules.Scene.self
        guard let previous, previous.level == next.level, next.time - previous.time <= rules.readingGap, next.time >= previous.time,
              !isJump(from: previous, to: next) else { return .cut }
        let d = next.game - previous.game
        return hypot(d.x, d.z) < rules.stillAcross && abs(d.y) < rules.stillUp ? .still : .glide
    }

    /// The way the arrow points after `next` (a unit step on the game's x
    /// and z): the move from `previous` when it is a walk of at least
    /// `headingMinimumMove`, else `kept`.
    static func heading(from previous: Reading?, to next: Reading, kept: SIMD2<Double>?) -> SIMD2<Double>? {
        guard let previous, step(from: previous, to: next) == .glide else { return kept }
        let d = SIMD2(next.game.x - previous.game.x, next.game.z - previous.game.z), length = simd_length(d)
        return length >= OEMRules.Scene.headingMinimumMove ? d / length : kept
    }

    /// The 2D map's up in a level's game frame (x, z), through its transform.
    static func north(_ transform: OEMGameTransform) -> SIMD2<Double> {
        let a = transform.game(OEMMapPoint(x: 0, z: 0)), b = transform.game(OEMMapPoint(x: 0, z: 1))
        let d = SIMD2(b.x - a.x, b.z - a.z), length = simd_length(d)
        return length > 0 && length.isFinite ? d / length : SIMD2(0, 1)
    }

    /// The way `way` (game x and z) on a region's 2D plane at the game point
    /// `game`, both in OEM's data frame (`OEMGameTransform.game(reading:)`
    /// for a live reading), through the level's transform: the plane step
    /// from that point toward the one a step along it, as a unit step (nil
    /// where it has none).
    static func plane(_ way: SIMD2<Double>, at game: SIMD2<Double>, transform: OEMGameTransform, region: OEMRegion) -> CGVector? {
        let from = region.plane(transform.map(gameX: game.x, gameZ: game.y))
        let to = region.plane(transform.map(gameX: game.x + way.x, gameZ: game.y + way.y))
        let d = CGVector(dx: to.x - from.x, dy: to.y - from.y), length = hypot(d.dx, d.dy)
        return length > 0 && length.isFinite ? CGVector(dx: d.dx / length, dy: d.dy / length) : nil
    }

    /// A game direction (x, z) on the scene's x and z (z is mirrored).
    static func scene(_ direction: SIMD2<Double>) -> SIMD2<Float> { SIMD2(Float(direction.x), Float(-direction.y)) }

    /// One picture as a quad in the scene: its top-left corner (w: its
    /// opacity), and the steps to its right and bottom edges (the shaders'
    /// `PlayerQuad`, 48 bytes).
    struct Quad: Equatable {
        var corner: SIMD4<Float>
        var across: SIMD4<Float>
        var along: SIMD4<Float>
    }

    /// The halo, the beam and the arrow of one frame, in 2D's order.
    struct Draw: Equatable {
        let halo: Quad
        let beam: Quad
        let arrow: Quad
    }

    /// The pictures at `anchor` (the scene point on the player's floor),
    /// pointing along `direction` (scene x and z), the halo turned to
    /// `north`, seen by `camera`; `pixels` is device px per box px.
    /// Offline, the whole group shows at `OEMRules.Position.offlineOpacity`.
    static func draw(anchor: SIMD3<Float>, direction: SIMD2<Float>, north: SIMD2<Float>, camera: OEMOrbitCamera, pixels: Float,
                     online: Bool) -> Draw {
        let player = WorldMapPinMarker.Player.self, rules = OEMRules.Scene.self
        // Box px of the pin's units at the player's scale, as ground at the view's zoom.
        let k = Float(WorldMapSurface.unitScale * OEMRules.Position.markerScale) / max(camera.scale, .ulpOfOne)
        let grow = min(rules.arrowGrowCap, max(1, 1 / max(sinf(camera.elevation), .ulpOfOne).squareRoot()))
        let group: Float = online ? 1 : OEMRules.Position.offlineOpacity
        func flat(_ toward: SIMD2<Float>) -> (ahead: SIMD3<Float>, right: SIMD3<Float>) {
            let length = simd_length(toward), unit = length > 0 && length.isFinite ? toward / length : SIMD2<Float>(0, -1)
            // Seen from above, right of the way ahead (the scene's z is the 2D map's down).
            return (SIMD3(unit.x, 0, unit.y), SIMD3(-unit.y, 0, unit.x))
        }
        // The halo, centred and turned north.
        let halo = flat(north), haloSize = SIMD2(Float(player.halo.width), Float(player.halo.height)) * k * grow
        let haloQuad = Quad(corner: SIMD4(anchor - halo.right * haloSize.x / 2 + halo.ahead * haloSize.y / 2, Float(player.haloOpacity) * group),
                            across: SIMD4(halo.right * haloSize.x, 0), along: SIMD4(-halo.ahead * haloSize.y, 0))
        // The beam stands on the floor, turned to the camera, its picture's bright end down.
        let right = camera.view.right, width = max(Float(player.beam.width) * k, rules.beamMinimumWidth / pixels / max(camera.scale, .ulpOfOne))
        let height = Float(player.beam.height) * k
        let beamQuad = Quad(corner: SIMD4(anchor + SIMD3(0, height, 0) - right * width / 2, Float(player.beamOpacity) * group),
                            across: SIMD4(right * width, 0), along: SIMD4(0, -height, 0, 0))
        // The arrow: the image fitted in its square, its own axis on the player's point (`playerGlyphFrame`).
        let arrow = flat(direction), side = Float(player.glyphSide) * k * grow
        let frame = WorldMapPinMarker.playerGlyphFrame(side: CGFloat(side)), image = WorldMapPinArtwork.playerGlyph
        let aspect = image.map { Float($0.width) / Float(max(1, $0.height)) } ?? 1
        let drawn = SIMD2(aspect >= 1 ? side : side * aspect, aspect >= 1 ? side / aspect : side)
        let axis = Float(-frame.minX) - (side - drawn.x) / 2
        let arrowQuad = Quad(corner: SIMD4(anchor - arrow.right * axis + arrow.ahead * drawn.y / 2, group),
                             across: SIMD4(arrow.right * drawn.x, 0), along: SIMD4(-arrow.ahead * drawn.y, 0))
        return Draw(halo: haloQuad, beam: beamQuad, arrow: arrowQuad)
    }

    /// The way `progress` (0 to 1) of the turn from `from` to `to`, the short way round.
    static func turned(_ from: SIMD2<Float>, _ to: SIMD2<Float>, progress: Float) -> SIMD2<Float> {
        let a = atan2(from.y, from.x), turn = remainder(atan2(to.y, to.x) - a, 2 * .pi), angle = a + turn * min(1, max(0, progress))
        return SIMD2(cos(angle), sin(angle))
    }
}
