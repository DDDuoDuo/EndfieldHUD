import AppKit
import QuartzCore

/// A bounds-origin change is a coordinate-frame replacement, not camera motion.
/// Explicit camera starts use the presented coordinate frame, including when a
/// new zoom interrupts an earlier one; a move that keeps a clock already
/// running (`begin`, OEM's Follow zoom) starts from the frame its caller
/// gives. An implicit action would instead read the old, unrebased
/// presentation position after a bounds replacement.
enum WorldMapLayerCoordinates {
    /// An animated camera move's length and pace (Map's moves); a caller
    /// may pass its own length (OEM's Follow glides with its player marker).
    static let moveDuration: TimeInterval = 0.18
    static let moveTiming = CAMediaTimingFunctionName.easeInEaseOut
    /// How far a move is along its path at `progress` (0 to 1) of its length, at its pace.
    static func eased(_ progress: Double) -> Double { HUDSourceScalarCurve.ease(progress, CAMediaTimingFunction(name: moveTiming)) }
    struct Presentation {
        let position: CGPoint
        let bounds: CGRect
        let anchorPoint: CGPoint
        let transform: CGAffineTransform
    }
    static func capture(_ layer: CALayer) -> Presentation { held(layer.presentation() ?? layer) }
    /// The frame the layer holds as set, not as drawn.
    static func held(_ layer: CALayer) -> Presentation {
        Presentation(position: layer.position, bounds: layer.bounds, anchorPoint: layer.anchorPoint, transform: layer.affineTransform())
    }
    static func rebase(_ layer: CALayer, to bounds: CGRect) {
        let current = held(layer)
        layer.position = rebasedPosition(current, bounds: bounds, anchorPoint: layer.anchorPoint)
        layer.bounds = bounds
    }
    /// Sets the layer's frame; with `start`, a move there over `duration`.
    /// `begin` (the layer's time) puts the move on a clock already running,
    /// `start` being where it stood then; 0 starts it as Core Animation
    /// commits it.
    static func apply(_ layer: CALayer, position: CGPoint, transform: CGAffineTransform,
                      from start: Presentation?, duration: TimeInterval = moveDuration, begin: CFTimeInterval = 0) {
        // Pointer updates already run inside a disabled-action transaction.
        // Avoid nesting transactions or rewriting stable scale on every plate.
        let needsTransaction = !CATransaction.disableActions()
        if needsTransaction { CATransaction.begin(); CATransaction.setDisableActions(true) }
        if let keys = layer.animationKeys() {
            for key in keys where key == "position" || key == "transform" || key == "bounds" {
                layer.removeAnimation(forKey: key)
            }
        }
        if layer.position != position { layer.position = position }
        if layer.affineTransform() != transform { layer.setAffineTransform(transform) }
        if needsTransaction { CATransaction.commit() }
        guard let start else { return }
        let previousPosition = rebasedPosition(start, bounds: layer.bounds, anchorPoint: layer.anchorPoint)
        if previousPosition != position {
            let motion = CABasicAnimation(keyPath: "position")
            motion.fromValue = NSValue(point: previousPosition); motion.toValue = NSValue(point: position)
            add(motion, to: layer, duration: duration, begin: begin)
        }
        if start.transform != transform {
            let motion = CABasicAnimation(keyPath: "transform")
            motion.fromValue = NSValue(caTransform3D: CATransform3DMakeAffineTransform(start.transform))
            motion.toValue = NSValue(caTransform3D: CATransform3DMakeAffineTransform(transform))
            add(motion, to: layer, duration: duration, begin: begin)
        }
    }
    private static func rebasedPosition(_ start: Presentation, bounds: CGRect, anchorPoint: CGPoint) -> CGPoint {
        let dx = bounds.minX + bounds.width*anchorPoint.x - start.bounds.minX - start.bounds.width*start.anchorPoint.x
        let dy = bounds.minY + bounds.height*anchorPoint.y - start.bounds.minY - start.bounds.height*start.anchorPoint.y
        return CGPoint(x: start.position.x + dx*start.transform.a + dy*start.transform.c,
                       y: start.position.y + dx*start.transform.b + dy*start.transform.d)
    }
    /// The move `layer` runs (nil: none): when it began, in the layer's time
    /// (0 until Core Animation commits it, which starts it), and its length.
    static func clock(_ layer: CALayer) -> (begin: CFTimeInterval, duration: TimeInterval)? {
        (layer.animation(forKey: "position") ?? layer.animation(forKey: "transform")).map { ($0.beginTime, $0.duration) }
    }
    private static func add(_ animation: CABasicAnimation, to layer: CALayer, duration: TimeInterval, begin: CFTimeInterval) {
        animation.beginTime = begin
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: moveTiming)
        layer.add(animation, forKey: animation.keyPath)
    }
}
