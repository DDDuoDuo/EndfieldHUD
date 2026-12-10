import CoreGraphics
import Foundation
import simd

/// Display > Volume on the rim and Brightness on the rim: rails of the source
/// ring (MiddleRing01) as meters. The rails' geometry in the ring's own plane
/// (ring space: the ring's local units, y up) is read once from the document;
/// a reading per meter becomes the frame builder's fill, alpha and cut
/// entries and the value cue's place. Headless, so its tests need no window
///
/// Cuts, fractions and the cue are measured about the ring's centre (its
/// local origin), the frame the approved render used. Each rail's own arc is
/// centred 20 to 27 ring units off it, so a radial line through the ring
/// centre leans at most 1.91 degrees from a rail's own normal and shears the
/// cut by at most 0.34 ring units across the 10.2-unit band; the thumb covers it
struct HUDSourceRimMeters {
    enum Kind: CaseIterable { case volume, brightness }
    struct Reading: Equatable {
        /// Whole percent from 0 to 100
        let percent: Double
        /// A muted output: the lit part and the thumb dim
        let dimmed: Bool
    }
    /// The value cue's place on a meter, in ring space
    struct Cue: Equatable {
        /// On the value rail's own centre line, at the value's angle about the ring centre
        let point: SIMD2<Double>
        /// The ring's tangent there, toward the meter's full end
        let along: SIMD2<Double>
        /// Toward the ring centre
        let inward: SIMD2<Double>
        /// The rail the value lies on
        let rail: HUDSourceID
    }
    /// One rail of a meter
    struct Rail {
        let id: HUDSourceID
        /// Its faint copy, the rail's only child, which stays as the track
        let track: HUDSourceID
        /// Rail rect space to ring space: `linear` × p + `translation`
        let linear: simd_double2x2
        let translation: SIMD2<Double>
        /// The art's centre line in ring space, and half the band's width
        let centre: SIMD2<Double>
        let radius: Double
        let halfWidth: Double
        /// Its ends' angles about the ring centre (radians, unwrapped about
        /// the meter's middle) and the meter's fractions there
        let angles: ClosedRange<Double>
        let fractions: ClosedRange<Double>
        /// The rail and track images that are Filled, which a meter fills to the whole rail
        let filled: [HUDSourceID]
    }
    struct Meter {
        /// From the 0 end
        let rails: [Rail]
        /// The angles of the 0 end and of the full end about the ring centre
        /// (radians; `full` unwrapped against `zero`)
        let zero: Double
        let full: Double
        var middle: Double { (zero + full) / 2 }
        func angle(_ fraction: Double) -> Double { zero + fraction * (full - zero) }
        /// +1 where the angle grows toward the full end, -1 where it shrinks
        var turn: Double { full > zero ? 1 : -1 }
    }

    /// The rail art (sprite deco_inring01_1), measured from the shipped PNG in
    /// sprite px, centred on its rect, y up: one circular band about
    /// `artCentre`, its centre line at `artRadius` with `artHalfWidth` on each
    /// side, between the polar angles `artEnds` (degrees). A game-art refresh
    /// needs them measured again (HUDSourceRimMetersTests reads the PNG)
    static let artCentre = SIMD2<Double>(808.83, -474.13)
    static let artRadius = 964.44
    static let artHalfWidth = 9.16
    static let artEnds = 135.654...163.694
    /// Each meter's rails by their game names, from its 0 end
    static let railNames: [Kind: [String]] = [.volume: ["LeftLine01 (6)", "LeftLine01 (5)"], .brightness: ["LeftLine01 (2)"]]
    static let ringPath = "MiddleDecoNode/MiddleRing01"
    /// The frame builder's channels the meters write: a Filled image's
    /// amount, and a graphic's own alpha (never its CanvasGroup's m_Alpha,
    /// which the entrance and exit clips flicker)
    static let fillKey = "m_FillAmount", alphaKey = "m_Color.a"
    /// Half a tick spacing: the stretch under the thumb with no tick, and the
    /// fade past the last listed tick
    private static let halfSpacing = 0.5

    let ringID: HUDSourceID
    /// MiddleRing01's scale in its parent's (MiddleDecoNode's) space
    let ringScale: Double
    let volume: Meter
    let brightness: Meter

    /// Nil when the document lacks the ring or one of the rails. Read from
    /// local matrices only: the authored root (WatchPanel_PC) has scale 0
    /// until the entrance grows it, so authored world matrices cannot be inverted
    init?(document: HUDSourceWatchDocument) {
        guard let ring = document.scene.nodes.first(where: { $0.path.hasSuffix(Self.ringPath) }),
              let resolved = try? document.scene.resolve(), let inParent = resolved[ring.id]?.localMatrix,
              let volume = Self.meter(.volume, document: document, ringID: ring.id, resolved: resolved),
              let brightness = Self.meter(.brightness, document: document, ringID: ring.id, resolved: resolved)
        else { return nil }
        ringID = ring.id
        ringScale = simd_length(SIMD3(inParent.columns.0.x, inParent.columns.0.y, inParent.columns.0.z))
        self.volume = volume; self.brightness = brightness
    }

    func meter(_ kind: Kind) -> Meter {
        switch kind {
        case .volume: return volume
        case .brightness: return brightness
        }
    }

    /// A whole percent as the meter's share, 0 to 1
    static func share(_ percent: Double) -> Double {
        let range = HUDSlider.Range.percent
        return min(1, max(0, (percent - range.minimum) / (range.maximum - range.minimum)))
    }

    /// A share from 0 to 1 (an output's volume, a screen's brightness, a press
    /// along the meter) as the whole percent the meter shows; `share` undone
    static func percent(share: Double) -> Double {
        let range = HUDSlider.Range.percent
        guard share.isFinite else { return range.minimum }
        return range.clamp(range.minimum + share * (range.maximum - range.minimum))
    }

    /// `angle` moved by whole turns to within half a turn of `middle`
    static func unwrapped(_ angle: Double, around middle: Double) -> Double {
        angle - 2 * .pi * ((angle - middle) / (2 * .pi)).rounded()
    }

    /// A meter from its rails in the authored scene: each rail's rect space
    /// in ring space, its art's centre line and ends there, and the meter's
    /// two ends, the lower (smaller ring y) being 0, so louder and brighter go up
    private static func meter(_ kind: Kind, document: HUDSourceWatchDocument, ringID: HUDSourceID,
                              resolved: [HUDSourceID: HUDSourceResolvedNode]) -> Meter? {
        struct Part {
            let id: HUDSourceID, track: HUDSourceID
            let linear: simd_double2x2, translation: SIMD2<Double>, scale: Double
            let ends: [(angle: Double, point: SIMD2<Double>)]
            let filled: [HUDSourceID]
        }
        var parts: [Part] = []
        for name in railNames[kind] ?? [] {
            guard let node = document.scene.nodes.first(where: { $0.name == name && $0.parentID == ringID }),
                  node.childIDs.count == 1, let track = node.childIDs.first,
                  let local = resolved[node.id]?.localMatrix else { return nil }
            // The rail is the ring's child, so its local matrix is its place in ring space. A rail turns half a
            // turn about an axis in the ring's plane, so its plane is the ring's
            let linear = simd_double2x2(columns: (SIMD2(local.columns.0.x, local.columns.0.y),
                                                  SIMD2(local.columns.1.x, local.columns.1.y)))
            let translation = SIMD2(local.columns.3.x, local.columns.3.y)
            let scale = sqrt(abs(simd_determinant(linear)))
            guard scale.isFinite, scale > 0 else { return nil }
            let ends = [artEnds.lowerBound, artEnds.upperBound].map { degrees -> (angle: Double, point: SIMD2<Double>) in
                let radians = degrees * .pi / 180
                let point = linear * (artCentre + artRadius * SIMD2(cos(radians), sin(radians))) + translation
                return (atan2(point.y, point.x), point)
            }
            let filled = [node.id, track].filter { document.component("UIImage", on: $0)?["m_Type"].float() == 3 }
            parts.append(Part(id: node.id, track: track, linear: linear, translation: translation, scale: scale,
                              ends: ends, filled: filled))
        }
        guard let reference = parts.first?.ends.first?.angle else { return nil }
        let ends = parts.flatMap { part in part.ends.map { (angle: unwrapped($0.angle, around: reference), point: $0.point) } }
        guard let low = ends.min(by: { $0.angle < $1.angle }), let high = ends.max(by: { $0.angle < $1.angle }),
              high.angle > low.angle else { return nil }
        let (zero, full) = low.point.y < high.point.y ? (low.angle, high.angle) : (high.angle, low.angle)
        let middle = (zero + full) / 2
        let rails = parts.map { part -> Rail in
            let angles = part.ends.map { unwrapped($0.angle, around: middle) }
            // The meter's own ends fall exactly on 0 and 1; the clamp keeps a -0 there
            let fractions = angles.map { min(1, max(0, ($0 - zero) / (full - zero))) }
            return Rail(id: part.id, track: part.track, linear: part.linear, translation: part.translation,
                        centre: part.linear * artCentre + part.translation, radius: artRadius * part.scale,
                        halfWidth: artHalfWidth * part.scale, angles: min(angles[0], angles[1])...max(angles[0], angles[1]),
                        fractions: min(fractions[0], fractions[1])...max(fractions[0], fractions[1]), filled: part.filled)
        }
        return Meter(rails: rails, zero: zero, full: full)
    }

    /// Ring units per screen point where the centre's resting calibration
    /// (`HUDSourceWatchCamera.RestingCenter.pixelsPerUnit`, on the reference
    /// display) gives `centrePixelsPerUnit`: the rim's point-sized tokens
    /// times this keep their size against the rail on every display
    func ringUnitsPerPoint(centrePixelsPerUnit: Double) -> Double { 1 / (centrePixelsPerUnit * ringScale) }

    /// The meter's share at a ring point: its angle about the ring centre,
    /// linear between the meter's ends and held at them past either end
    func fraction(_ kind: Kind, ringPoint p: SIMD2<Double>) -> Double {
        let m = meter(kind)
        let angle = Self.unwrapped(atan2(p.y, p.x), around: m.middle)
        return min(1, max(0, (angle - m.zero) / (m.full - m.zero)))
    }

    /// A screen point on the ring's plane, in ring space, wherever the pointer
    /// is (a drag may leave the rail and the window); `ringWorld` is the
    /// ring's complete world, the camera's world root included
    static func ringPoint(_ screen: CGPoint, camera: HUDSourceCamera, ringWorld: simd_double4x4,
                          viewport: CGRect) -> SIMD2<Double>? {
        camera.pointOnPlane(screen, world: ringWorld, viewport: viewport)
    }

    /// The meter's share under a screen point (press and drag)
    func fraction(_ kind: Kind, screenPoint: CGPoint, camera: HUDSourceCamera, ringWorld: simd_double4x4,
                  viewport: CGRect) -> Double? {
        Self.ringPoint(screenPoint, camera: camera, ringWorld: ringWorld, viewport: viewport).map { fraction(kind, ringPoint: $0) }
    }

    /// The meter whose band holds a ring point: within half the band's width
    /// and `margin` of a rail's own centre line, and within its ends
    /// stretched by `margin` along the arc (ring units)
    func meter(at p: SIMD2<Double>, margin: Double) -> Kind? {
        let distance = simd_length(p)
        guard distance > 0 else { return nil }
        let stretch = margin / distance, angle = atan2(p.y, p.x)
        return Kind.allCases.first { kind in
            let m = meter(kind), around = Self.unwrapped(angle, around: m.middle)
            return m.rails.contains { rail in
                abs(simd_distance(p, rail.centre) - rail.radius) <= rail.halfWidth + margin
                    && around >= rail.angles.lowerBound - stretch && around <= rail.angles.upperBound + stretch
            }
        }
    }

    /// The frame builder's entries for these readings (a kind with no reading
    /// gets none, so its rails look as today): every Filled rail and track of
    /// a live meter filled to its whole length, a rail wholly past the value
    /// at alpha 0 (its own colour, so its track still draws), the rail
    /// holding the value cut there, and the lit rails dimmed while muted
    func overrides(_ readings: [Kind: Reading])
        -> (properties: [HUDSourceID: [String: Double]], cuts: [HUDSourceID: HUDSourceImageGeometry.HalfPlane]) {
        var properties: [HUDSourceID: [String: Double]] = [:]
        var cuts: [HUDSourceID: HUDSourceImageGeometry.HalfPlane] = [:]
        for (kind, reading) in readings {
            let m = meter(kind), value = Self.share(reading.percent)
            for rail in m.rails {
                for id in rail.filled { properties[id, default: [:]][Self.fillKey] = 1 }
                if value <= rail.fractions.lowerBound {
                    properties[rail.id, default: [:]][Self.alphaKey] = 0
                    continue
                }
                if value < rail.fractions.upperBound { cuts[rail.id] = cut(rail, in: m, at: value) }
                if reading.dimmed { properties[rail.id, default: [:]][Self.alphaKey] = Double(HUDMetric.disabledOpacity) }
            }
        }
        return (properties, cuts)
    }

    /// The radial line through the ring centre at `fraction`'s angle, in the
    /// rail's own rect space, keeping the side toward the meter's 0 end
    private func cut(_ rail: Rail, in m: Meter, at fraction: Double) -> HUDSourceImageGeometry.HalfPlane {
        let angle = m.angle(fraction)
        // In ring space dot(normal, p) >= 0 is the side toward the 0 end
        let normal = m.turn * SIMD2(sin(angle), -cos(angle))
        // dot(normal, linear × p + translation) >= 0, written in rail space
        let local = rail.linear.transpose * normal
        let length = simd_length(local)
        return HUDSourceImageGeometry.HalfPlane(normal: local / length, offset: -simd_dot(normal, rail.translation) / length)
    }

    /// Where the value cue sits for `percent`: on the centre line of the rail
    /// holding the value, where the ring centre's ray at the value's angle meets it
    func cue(_ kind: Kind, percent: Double) -> Cue {
        let m = meter(kind), fraction = Self.share(percent)
        let angle = m.angle(fraction), direction = SIMD2(cos(angle), sin(angle))
        let rail = m.rails.first { fraction <= $0.fractions.upperBound } ?? m.rails[m.rails.endIndex - 1]
        let projection = simd_dot(direction, rail.centre)
        let reach = projection + sqrt(max(0, projection * projection - simd_length_squared(rail.centre) + rail.radius * rail.radius))
        return Cue(point: reach * direction, along: m.turn * SIMD2(-sin(angle), cos(angle)), inward: -direction, rail: rail.id)
    }

    /// The meter's length along its cue line (ring units)
    func arcLength(_ kind: Kind) -> Double {
        let m = meter(kind)
        return abs(m.full - m.zero) * simd_length(cue(kind, percent: HUDSlider.Range.percent.maximum / 2).point)
    }

    /// Fixed tick places along a meter, as its fractions: evenly spaced about
    /// `spacing` ring units apart and never at either end
    func ticks(_ kind: Kind, spacing: Double) -> [Double] {
        guard spacing > 0 else { return [] }
        let count = Int((arcLength(kind) / spacing).rounded())
        guard count > 1 else { return [] }
        return (1..<count).map { Double($0) / Double(count) }
    }

    /// A tick's opacity `distance` spacings from the value: none under the
    /// thumb (within half a spacing), up to the first of
    /// HUDMetric.rimTickOpacity at one spacing, through the rest at each
    /// further spacing, and down to none half a spacing past the last, so
    /// ticks fade rather than pop as the value moves
    static func tickOpacity(_ distance: Double) -> Float {
        let levels = HUDMetric.rimTickOpacity
        guard let first = levels.first, let last = levels.last else { return 0 }
        let d = abs(distance), count = Double(levels.count)
        if d < halfSpacing || d >= count + halfSpacing { return 0 }
        if d < 1 { return first * Float((d - halfSpacing) / halfSpacing) }
        if d >= count { return last * Float((count + halfSpacing - d) / halfSpacing) }
        let index = Int(d), share = Float(d - Double(index))
        return levels[index - 1] + (levels[index] - levels[index - 1]) * share
    }

    /// The meter's band, widened by `margin` beside it and past each end, as a
    /// box in ring space (the cue's plane and the VoiceOver frame)
    func bounds(_ kind: Kind, margin: Double) -> CGRect {
        let range = HUDSlider.Range.percent
        let reach = (meter(kind).rails.map(\.halfWidth).max() ?? 0) + margin
        var low = SIMD2<Double>(repeating: .infinity), high = SIMD2<Double>(repeating: -.infinity)
        for percent in stride(from: range.minimum, through: range.maximum, by: range.step) {
            let c = cue(kind, percent: percent)
            let across = [c.point + reach * c.inward, c.point - reach * c.inward]
            // Past each end by the margin too
            let past = percent == range.minimum ? -margin : (percent == range.maximum ? margin : 0)
            for point in across + across.map({ $0 + past * c.along }) { low = simd_min(low, point); high = simd_max(high, point) }
        }
        return CGRect(x: low.x, y: low.y, width: high.x - low.x, height: high.y - low.y)
    }
}
