import CoreGraphics
import Foundation

/// One of the rim's meters (Display > Volume on the rim, Brightness on the
/// rim): the reading the rails show, and the writes a press, a drag or a
/// VoiceOver step make. Writes are live, as the Volume page's slider is, so a
/// gesture has nothing to undo
protocol HUDRimControl: AnyObject {
    /// nil: the rails look as today and take no presses
    var reading: HUDSourceRimMeters.Reading? { get }
    /// The reading changed: the host redraws the rails and its VoiceOver slider
    var onChange: (() -> Void)? { get set }
    var isDragging: Bool { get }
    /// A press at `fraction` of the meter (0 at its 0 end); false when the meter takes no press
    @discardableResult func begin(at fraction: Double) -> Bool
    func drag(to fraction: Double)
    /// The release: the meter shows the system's value again
    func end()
    /// An interrupted gesture; it ends as a release does
    func cancel()
    /// A VoiceOver step to a whole percent, with no gesture
    func adjust(toPercent value: Double)
    var accessibilityValue: String { get }
}

/// A press or drag on a meter. It belongs to the output or display it began
/// on, and writes once per changed whole percent, as HUDSlider's drag does
struct HUDRimGesture {
    /// The output device or display the gesture began on
    let target: UInt32
    /// The whole percent the gesture shows, the last one written
    private(set) var percent: Double

    init(target: UInt32, percent: Double) {
        self.target = target
        self.percent = percent
    }

    /// The whole percent at `fraction` of the meter, only when it differs from the last one
    mutating func step(to fraction: Double) -> Double? {
        let next = HUDSourceRimMeters.percent(share: fraction)
        guard fraction.isFinite, next != percent else { return nil }
        percent = next
        return next
    }
}

/// Volume on the rim: the default output's level and mute as the rails show
/// them. It reads and writes through the shared AudioDeviceController, so the
/// rim, the Volume page and the volume keys always show one value
final class HUDRimVolume: HUDRimControl {
    private let audio: AudioDeviceLeases
    private var controller: AudioDeviceController { audio.controller }
    private var lease: UUID?
    private var observer: UUID?
    private var gesture: HUDRimGesture?
    /// This gesture's press asked a muted output to unmute
    private var unmuteRequested = false
    private(set) var reading: HUDSourceRimMeters.Reading?
    var onChange: (() -> Void)?
    var isPresented: Bool { lease != nil }
    var isDragging: Bool { gesture != nil }

    init(audio: AudioDeviceLeases) {
        self.audio = audio
    }

    deinit {
        if let observer { controller.removeObserver(observer) }
        if let lease { audio.release(lease) }
    }

    /// Presented, the meter holds a lease on the device watch and follows its
    /// snapshots; presenting again changes nothing. Not presented, the reading
    /// goes and the watch is left to its other holders
    func setPresented(_ presented: Bool) {
        guard presented != isPresented else { return }
        if presented {
            lease = audio.acquire()
            observer = controller.observe { [weak self] in self?.snapshotChanged() }
        } else {
            gesture = nil; unmuteRequested = false
            if let observer { controller.removeObserver(observer); self.observer = nil }
            if let lease { audio.release(lease); self.lease = nil }
        }
        publish()
    }

    /// A press first unmutes a muted output when macOS can (the controller keeps
    /// that ahead of the level writes that follow), then sets the level. An
    /// output that cannot be unmuted takes the level and stays dimmed
    @discardableResult func begin(at fraction: Double) -> Bool {
        let snapshot = controller.snapshot
        guard let current = reading, let output = snapshot.defaultOutputID else { return false }
        gesture = HUDRimGesture(target: output, percent: current.percent)
        unmuteRequested = false
        if snapshot.outputMuted == true, snapshot.canSetOutputMute { unmuteRequested = controller.setOutputMuted(false) }
        write(at: fraction)
        publish()
        return true
    }

    func drag(to fraction: Double) {
        guard gesture != nil else { return }
        write(at: fraction)
        publish()
    }

    func end() { finishGesture() }

    func cancel() { finishGesture() }

    func adjust(toPercent value: Double) {
        guard reading != nil, !isDragging, value.isFinite else { return }
        let snapshot = controller.snapshot
        if snapshot.outputMuted == true, snapshot.canSetOutputMute { controller.setOutputMuted(false) }
        controller.setOutputVolume(HUDSourceRimMeters.share(HUDSlider.Range.percent.clamp(value)))
    }

    var accessibilityValue: String {
        guard let reading else { return "" }
        return reading.dimmed ? L10n.text("MUTED", "已静音") : HUDValueFormat.percent.string(reading.percent)
    }

    private func write(at fraction: Double) {
        guard let percent = gesture?.step(to: fraction) else { return }
        controller.setOutputVolume(HUDSourceRimMeters.share(percent))
    }

    private func finishGesture() {
        guard gesture != nil else { return }
        gesture = nil; unmuteRequested = false
        publish()
    }

    /// A gesture ends when its output stops being the default or its level can
    /// no longer be set, as the Volume page's slider does
    private func snapshotChanged() {
        let snapshot = controller.snapshot
        if let gesture, gesture.target != snapshot.defaultOutputID || !snapshot.canSetOutputVolume || snapshot.outputVolume == nil {
            self.gesture = nil; unmuteRequested = false
        }
        publish()
    }

    /// Stored and compared, so a snapshot that changes something else (the app
    /// list, the input device) redraws no rail
    private func publish() {
        let snapshot = controller.snapshot
        var next: HUDSourceRimMeters.Reading?
        if isPresented, snapshot.canSetOutputVolume, let volume = snapshot.outputVolume, snapshot.defaultOutputID != nil {
            let muted = snapshot.outputMuted == true
            if let gesture {
                next = HUDSourceRimMeters.Reading(percent: gesture.percent, dimmed: muted && !unmuteRequested)
            } else {
                next = HUDSourceRimMeters.Reading(percent: HUDSourceRimMeters.percent(share: volume), dimmed: muted)
            }
        }
        guard next != reading else { return }
        reading = next
        onChange?()
    }
}

/// Brightness on the rim: the level of the HUD's own screen, read, followed
/// and written through the shared HUDBrightnessController
final class HUDRimBrightness: HUDRimControl {
    private let controller: HUDBrightnessController
    private var observer: UUID?
    private var gesture: HUDRimGesture?
    private(set) var reading: HUDSourceRimMeters.Reading?
    var onChange: (() -> Void)?
    var isPresented: Bool { observer != nil }
    var isDragging: Bool { gesture != nil }

    init(controller: HUDBrightnessController) {
        self.controller = controller
    }

    deinit {
        if let observer {
            controller.removeObserver(observer)
            controller.deactivate()
        }
    }

    /// Follows the brightness of `display`, the HUD's screen. True when this
    /// call started following it, which reads it once. A gesture on another
    /// display ends first, so a press never reaches a screen the HUD has left
    @discardableResult func present(on display: CGDirectDisplayID?) -> Bool {
        if observer == nil { observer = controller.observe { [weak self] in self?.publish() } }
        if let gesture, gesture.target != display { self.gesture = nil }
        let started = controller.activate(display: display)
        publish()
        return started
    }

    /// One more read of the screen the meter follows (a reopen or a screen change)
    func refresh() { controller.refresh() }

    func dismiss() {
        guard let observer else { return }
        gesture = nil
        controller.removeObserver(observer); self.observer = nil
        controller.deactivate()
        publish()
    }

    @discardableResult func begin(at fraction: Double) -> Bool {
        guard let current = reading, let display = controller.display else { return false }
        gesture = HUDRimGesture(target: display, percent: current.percent)
        write(at: fraction)
        publish()
        return true
    }

    func drag(to fraction: Double) {
        guard gesture != nil else { return }
        write(at: fraction)
        publish()
    }

    func end() { finishGesture() }

    func cancel() { finishGesture() }

    func adjust(toPercent value: Double) {
        guard reading != nil, !isDragging, value.isFinite else { return }
        controller.set(HUDSourceRimMeters.share(HUDSlider.Range.percent.clamp(value)))
    }

    var accessibilityValue: String { reading.map { HUDValueFormat.percent.string($0.percent) } ?? "" }

    private func write(at fraction: Double) {
        guard let percent = gesture?.step(to: fraction) else { return }
        controller.set(HUDSourceRimMeters.share(percent))
    }

    private func finishGesture() {
        guard gesture != nil else { return }
        gesture = nil
        publish()
    }

    /// Nil unless the screen can be dimmed and its level is known; a gesture
    /// cannot outlive the reading
    private func publish() {
        var next: HUDSourceRimMeters.Reading?
        if isPresented, controller.canAdjust, let level = controller.level {
            next = HUDSourceRimMeters.Reading(percent: gesture?.percent ?? HUDSourceRimMeters.percent(share: level), dimmed: false)
        } else {
            gesture = nil
        }
        guard next != reading else { return }
        reading = next
        onChange?()
    }
}
