import AppKit

/// The map modules' camera input, shared by every map canvas (Map's Terra
/// and Earth): the zoom of a wheel or pinch event, the camera step of a key,
/// and `Hold`, which ends a wheel, pinch or key gesture once input pauses.
/// A canvas keeps its own checks (where the pointer is, a briefing or intro
/// that takes the input) and moves its own camera with these steps. The
/// base canvas already drops the wheel, pinch and module keys during a
/// sub-page swap; a canvas releases its `Hold` at `suspendInput` and when it
/// is deactivated.
enum HUDMapGestures {
    /// Zoom per wheel notch, per zoom button or key step, and the arrow keys' pan (box px).
    static let wheelZoomStep: Double = 1.12
    static let buttonZoomStep: Double = 1.5
    static let keyPanStep: CGFloat = 40
    /// Manhattan distance a press must travel before it pans (spec: > 3 px).
    static let dragThreshold: CGFloat = 3
    /// Wheel, pinch and key steps send no end event: a gesture ends once
    /// input pauses this long (the camera is then committed; on Map, a
    /// wheel gesture that began over the card window stops scrolling it).
    static let pause: TimeInterval = 0.18
    /// A trackpad's ten points count as one wheel notch; one event zooms
    /// at most six notches either way.
    private static let pointsPerNotch: Double = 10
    private static let notchLimit: Double = 6
    /// A wheel step that comes without its event (verification) is in box
    /// px, one notch per line of the host's wheel delta.
    private static let lineDelta: Double = 12
    /// One pinch event zooms by at most ×2 and at least ×0.5.
    private static let pinchLimits: ClosedRange<Double> = 0.5...2

    /// One wheel event's zoom at the pointer (×1.12 per notch), or nil
    /// when it zooms nothing.
    static func wheelFactor(_ event: NSEvent?, delta: CGPoint) -> Double? {
        let notches: Double
        if let event { notches = Double(event.scrollingDeltaY) / (event.hasPreciseScrollingDeltas ? pointsPerNotch : 1) }
        else { notches = Double(-delta.y) / lineDelta }
        guard notches.isFinite, notches != 0 else { return nil }
        return pow(wheelZoomStep, min(notchLimit, max(-notchLimit, notches)))
    }

    /// One pinch event's zoom at the pointer, or nil when it zooms nothing.
    static func pinchFactor(_ magnification: CGFloat) -> Double? {
        let amount = Double(magnification)
        guard amount.isFinite, amount != 0 else { return nil }
        return min(pinchLimits.upperBound, max(pinchLimits.lowerBound, 1 + amount))
    }

    /// The wheel event ends its gesture or its momentum (ended or cancelled).
    static func endsGesture(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        return !event.phase.isDisjoint(with: [.ended, .cancelled]) || !event.momentumPhase.isDisjoint(with: [.ended, .cancelled])
    }

    /// What a key does to the camera.
    enum KeyStep: Equatable {
        /// The camera pans by this offset (box px) and the gesture is held.
        case pan(CGPoint)
        /// The camera zooms by this factor about the map's centre in one committed step.
        case zoom(Double)
    }

    /// The arrows pan by `keyPanStep`; + and − (main row and keypad) zoom
    /// by `buttonZoomStep`. Any other key is the canvas's own.
    static func keyStep(_ keyCode: UInt16) -> KeyStep? {
        switch keyCode {
        case 123: return .pan(CGPoint(x: keyPanStep, y: 0))
        case 124: return .pan(CGPoint(x: -keyPanStep, y: 0))
        case 125: return .pan(CGPoint(x: 0, y: -keyPanStep))
        case 126: return .pan(CGPoint(x: 0, y: keyPanStep))
        case 24, 69: return .zoom(buttonZoomStep)
        case 27, 78: return .zoom(1 / buttonZoomStep)
        default: return nil
        }
    }

    /// A wheel, pinch or key gesture held until input pauses for `pause`:
    /// the camera is then committed (one archive write, final detail). One
    /// bounded task is re-armed instead of allocating one per event, and it
    /// is cancelled by `release` and when the hold goes.
    final class Hold {
        /// A gesture holds the camera.
        private(set) var isHeld = false
        /// The gesture's first step (Map locks the parallax).
        var onBegin: (() -> Void)?
        /// The gesture ended: the camera is committed when `commit` is true,
        /// otherwise left where it is (the canvas's input was taken away).
        var onEnd: ((_ commit: Bool) -> Void)?
        private var deadline: TimeInterval = 0
        private var pending: DispatchWorkItem?

        deinit { pending?.cancel() }

        /// One step of the gesture: it is held until input pauses for `pause` after it.
        func hold() {
            if !isHeld { isHeld = true; onBegin?() }
            deadline = ProcessInfo.processInfo.systemUptime + HUDMapGestures.pause
            scheduleEnd()
        }

        private func scheduleEnd() {
            guard pending == nil, isHeld else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pending = nil
                if ProcessInfo.processInfo.systemUptime < self.deadline { self.scheduleEnd() }
                else { self.release(commit: true) }
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: work)
        }

        /// Ends a held gesture now (`onEnd` follows). Returns whether a gesture was held.
        @discardableResult
        func release(commit: Bool) -> Bool {
            pending?.cancel(); pending = nil
            guard isHeld else { return false }
            isHeld = false
            onEnd?(commit)
            return true
        }
    }
}
