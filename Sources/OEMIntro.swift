import QuartzCore

/// OEM's build under the map intro's cover (`MapIntro`), its counterpart of
/// Terra's (`TerraIntro`): from the cover's build start, the shown view's
/// picture builds from the bottom under the shared scan line, its outlines
/// and names fade in, and its marks enter, at the steps of a run loaded in
/// time (`MapOperationDuration`). The scan line crosses the disc for every
/// view; its height and overrun are Terra's (`MapOperationMetric.Intro`, in
/// Terra's world units) at Terra's overview zoom, so it is Map & Operation's line.
///
/// What builds is the view's (`Targets`): on the 2D Map and Satellite the
/// disc-sized layer around the map's images, borders, routes and points
/// wipes up, the borders, routes and place names fade in, then the points
/// picture and the player marker enter; on the 3D Map its Metal layer wipes
/// up (over the frame the scene draws anyway: no frame is drawn for it) and
/// the player's pulse ring enters with the points; on the Overview its Metal
/// layer wipes up and its areas' names fade in. Every track is finite and
/// keyed `MapIntro.key`; the layers' model values hold the end state.
enum OEMIntro {
    typealias D = MapOperationDuration

    private typealias Layout = MapOperationMetric.Intro

    /// What builds for the shown view.
    struct Targets {
        /// Wiped up from the bottom (their bounds are the disc's).
        var wiped: [CALayer] = []
        /// Faded in with the outlines.
        var outlines: [CALayer] = []
        /// Entering after them, in order.
        var marks: [CALayer] = []
    }

    /// The layers one build animated, held weakly (a view's Metal layer goes
    /// with its frames): ending it strips these and only these, never the
    /// map's layer trees under them.
    final class Build {
        private struct Held { weak var layer: CALayer? }
        private let wiped: [Held], faded: [Held], scan: Held

        fileprivate init(wiped: [CALayer], faded: [CALayer], scan: CALayer) {
            self.wiped = wiped.map { Held(layer: $0) }
            self.faded = faded.map { Held(layer: $0) }
            self.scan = Held(layer: scan)
        }

        /// The build's tracks and wipe masks go, and the scan line hides: the view shows as it is.
        func end() {
            for layer in (wiped + faded + [scan]).compactMap(\.layer) {
                for key in layer.animationKeys() ?? [] where MapIntro.owns(key) { layer.removeAnimation(forKey: key) }
            }
            for layer in wiped.compactMap(\.layer) { HUDMotion.removeWipe(layer, key: MapIntro.key) }
            if let scan = scan.layer { HUDMotion.perform { scan.isHidden = true } }
        }
    }

    /// The build of `targets` from `start` (in the past when the load came
    /// late), with `scan` sweeping up `disc` (both in the disc's space).
    static func play(_ targets: Targets, scan: CAGradientLayer, over disc: CGRect, start: CFTimeInterval, env: HUDDesignEnvironment) -> Build {
        let delay = start - CACurrentMediaTime()
        for layer in targets.wiped {
            HUDMotion.wipe(layer, from: .bottom, duration: D.introBuild, delay: delay + D.introReveal, env: env, key: MapIntro.key)
        }
        let terra = TerraProjection.scale(TerraCamera.overview.zoom)
        MapIntro.sweep(scan, over: disc, height: Layout.scanHeight * terra, overrun: Layout.scanOverrun * terra, start: start)
        for layer in targets.outlines { MapIntro.fadeIn(layer, start: start) }
        for (index, mark) in targets.marks.enumerated() { MapIntro.enterMark(mark, start: start, index: index) }
        return Build(wiped: targets.wiped, faded: targets.outlines + targets.marks, scan: scan)
    }
}
