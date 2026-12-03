import AppKit
import QuartzCore

/// The Terra map's build under the map intro's cover (`MapIntro`, DESIGN §2,
/// the demo's `boot`): the relief builds with a wipe from the bottom under the
/// shared scan line, the outlines, the raised blocks and the ground's names
/// fade in, and the marks enter on `HUDMotion.staggerDelay`. Step timings are
/// `MapOperationDuration`'s and sizes `MapOperationMetric.Intro`'s. Every
/// track is a finite Core Animation track under a key `MapIntro.owns` claims;
/// the layers' model values hold the end state.
///
/// The build sizes the relief's wipe, the scan line and the marks from the
/// installed data, so it plays once the data is in, from the cover's build
/// start: when the data arrives after it, its tracks resume in phase.
enum TerraIntro {
    typealias D = MapOperationDuration

    private typealias Layout = MapOperationMetric.Intro

    /// The relief builds from the bottom under a scan line, the outlines,
    /// the raised blocks and the ground's names fade in, then the marks enter
    /// one after another, all from `start` (in the past when the data came late).
    static func playBuild(on surface: TerraSurface, start: CFTimeInterval) {
        let targets = surface.introTargets, env = targets.env
        let delay = start - CACurrentMediaTime()
        HUDMotion.wipe(targets.relief, from: .bottom, duration: D.introBuild, delay: delay + D.introReveal, env: env, key: MapIntro.key)
        MapIntro.sweep(targets.scan, over: targets.world, height: Layout.scanHeight, overrun: Layout.scanOverrun, start: start)
        for layer in targets.overlays { MapIntro.fadeIn(layer, start: start) }
        let base = targets.scan.convertTime(start, from: nil)
        for (index, mark) in targets.marks.enumerated() {
            let enter = CABasicAnimation(keyPath: "opacity")
            enter.fromValue = 0; enter.toValue = mark.opacity
            enter.duration = HUDDuration.entrance; enter.timingFunction = HUDEasing.standard
            enter.beginTime = base + D.introMarks + HUDMotion.staggerDelay(index); enter.fillMode = .backwards
            mark.add(enter, forKey: MapIntro.key)
        }
    }

    /// The outlines have not begun to fade in yet.
    static func overlaysWait(start: CFTimeInterval) -> Bool { CACurrentMediaTime() < start + D.introOutlines }
}
