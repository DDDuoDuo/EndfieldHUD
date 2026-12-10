import CoreGraphics
import Foundation

/// The brightness of one display: what Brightness on the rim reads, follows
/// and sets. HUDBrightnessController makes every call on its worker, never on
/// the main thread
protocol HUDBrightnessBackend: AnyObject {
    /// From 0 to 1; nil when the display cannot be dimmed or gives no value
    func level(of display: CGDirectDisplayID) -> Double?
    /// True when the display took the level
    @discardableResult func set(_ level: Double, of display: CGDirectDisplayID) -> Bool
    /// macOS's change signal for `display`, passed to
    /// HUDBrightnessController.signalChange(token:) with `observer` as the token
    func register(_ display: CGDirectDisplayID, observer: UnsafeRawPointer) -> Bool
    func unregister(_ display: CGDirectDisplayID, observer: UnsafeRawPointer)
}

/// A display's own brightness through the private DisplayServices framework,
/// which macOS's brightness keys and Control Centre also use. Only these five
/// calls, with the prototypes read from macOS 15.7's DisplayServices: a wrong
/// prototype would crash, so a macOS missing any of them gets no meter. Never
/// DisplayServicesBrightnessChanged (not exported on 15.7), the smooth or typed
/// setters, CoreDisplay (its user brightness does not follow the built-in
/// panel on Apple silicon), IOKit or DDC
final class DisplayServicesBrightness: HUDBrightnessBackend {
    static let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    /// The calls the meter needs: all five or none
    enum Symbol: String, CaseIterable {
        case canChangeBrightness = "DisplayServicesCanChangeBrightness"
        case getBrightness = "DisplayServicesGetBrightness"
        case setBrightness = "DisplayServicesSetBrightness"
        case register = "DisplayServicesRegisterForBrightnessChangeNotifications"
        case unregister = "DisplayServicesUnregisterForBrightnessChangeNotifications"
    }
    private typealias CanChange = @convention(c) (CGDirectDisplayID) -> Bool
    /// 0 when it wrote the level; 1000 when there is none, and the level is then left untouched
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    /// 0 when the display took the level
    private typealias Put = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private typealias Register = @convention(c) (CGDirectDisplayID, UnsafeRawPointer?, CFNotificationCallback) -> Int32
    private typealias Unregister = @convention(c) (CGDirectDisplayID, UnsafeRawPointer?) -> Int32
    private let canChangeBrightness: CanChange
    private let getBrightness: Get
    private let setBrightness: Put
    private let registerChanges: Register
    private let unregisterChanges: Unregister

    /// Nil unless all five calls resolve (another macOS, a missing framework):
    /// the rail then looks as today and takes no presses
    init?(framework: HUDPrivateFramework) {
        guard let canChange = framework.symbol(Symbol.canChangeBrightness.rawValue, CanChange.self),
              let get = framework.symbol(Symbol.getBrightness.rawValue, Get.self),
              let put = framework.symbol(Symbol.setBrightness.rawValue, Put.self),
              let register = framework.symbol(Symbol.register.rawValue, Register.self),
              let unregister = framework.symbol(Symbol.unregister.rawValue, Unregister.self) else { return nil }
        canChangeBrightness = canChange; getBrightness = get; setBrightness = put
        registerChanges = register; unregisterChanges = unregister
    }

    func level(of display: CGDirectDisplayID) -> Double? {
        guard canChangeBrightness(display) else { return nil }
        var value: Float = 0
        // A stale display ID fails and leaves the value untouched, so the status decides
        guard getBrightness(display, &value) == 0, value.isFinite else { return nil }
        return min(1, max(0, Double(value)))
    }

    func set(_ level: Double, of display: CGDirectDisplayID) -> Bool {
        guard level.isFinite, canChangeBrightness(display) else { return false }
        return setBrightness(display, Float(min(1, max(0, level)))) == 0
    }

    func register(_ display: CGDirectDisplayID, observer: UnsafeRawPointer) -> Bool {
        registerChanges(display, observer, Self.changed) == 0
    }

    func unregister(_ display: CGDirectDisplayID, observer: UnsafeRawPointer) {
        _ = unregisterChanges(display, observer)
    }

    /// macOS calls it off the main thread with (no centre, observer, name, no
    /// object, values); only the observer, a subscription's token, is used
    private static let changed: CFNotificationCallback = { _, observer, _, _, _ in
        HUDBrightnessController.signalChange(token: UInt(bitPattern: observer))
    }
}

/// Brightness for diagnostic runs and tests: levels per display, never the
/// system's, so no check ever changes the real brightness
final class HUDBrightnessFixtureBackend: HUDBrightnessBackend {
    /// Where every display starts (the approved render's state A)
    static let initialLevel = 0.6
    var levels: [CGDirectDisplayID: Double] = [:]
    /// Displays that cannot be dimmed
    var undimmable: Set<CGDirectDisplayID> = []
    private(set) var reads: [CGDirectDisplayID] = []
    private(set) var writes: [(level: Double, display: CGDirectDisplayID)] = []
    /// Every registration made, and the ones not yet ended
    private(set) var registrations: [(display: CGDirectDisplayID, observer: UnsafeRawPointer)] = []
    private(set) var liveRegistrations: [(display: CGDirectDisplayID, observer: UnsafeRawPointer)] = []

    func level(of display: CGDirectDisplayID) -> Double? {
        reads.append(display)
        guard !undimmable.contains(display) else { return nil }
        return levels[display] ?? Self.initialLevel
    }

    func set(_ level: Double, of display: CGDirectDisplayID) -> Bool {
        guard level.isFinite, !undimmable.contains(display) else { return false }
        writes.append((level: level, display: display))
        levels[display] = min(1, max(0, level))
        return true
    }

    func register(_ display: CGDirectDisplayID, observer: UnsafeRawPointer) -> Bool {
        registrations.append((display: display, observer: observer))
        liveRegistrations.append((display: display, observer: observer))
        return true
    }

    func unregister(_ display: CGDirectDisplayID, observer: UnsafeRawPointer) {
        liveRegistrations.removeAll { $0.display == display && $0.observer == observer }
    }

    /// The brightness keys, Control Centre or automatic brightness moving
    /// `display` to `level`: its live registrations get macOS's change signal
    func systemChange(_ level: Double, on display: CGDirectDisplayID) {
        levels[display] = level
        for registration in liveRegistrations where registration.display == display {
            HUDBrightnessController.signalChange(token: UInt(bitPattern: registration.observer))
        }
    }
}

/// The level of the HUD's screen for Brightness on the rim. A main-thread
/// facade, as NowPlayingController is: one serial worker makes every backend
/// call in the order main asked for them (register, read, write, unregister).
/// No timer: one read at each open and each screen change, plus macOS's change
/// signal while the HUD is open and a write the display refuses
final class HUDBrightnessController {
    /// From 0 to 1, kept while inactive as the warm value for the next open;
    /// nil: the rail looks as today and takes no presses
    private(set) var level: Double?
    /// The display followed now, or last
    private(set) var display: CGDirectDisplayID?
    private(set) var isActive = false
    /// A press, a drag or a VoiceOver step can set the level
    var canAdjust: Bool { isActive && level != nil }
    private let makeBackend: () -> HUDBrightnessBackend?
    /// Made on the first activation, so the framework loads only once a meter needs it
    private lazy var backend: HUDBrightnessBackend? = makeBackend()
    private let work: (@escaping () -> Void) -> Void
    private let deliver: (@escaping () -> Void) -> Void
    private let mailbox = Mailbox()
    /// Levels set so far; main thread only. A read requested before the
    /// newest set may have run before its write, so its value is dropped
    private var writes = 0
    private var observers: [UUID: () -> Void] = [:]
    private var subscription: Subscription?

    /// Change signals by subscription token. macOS's callback carries only the
    /// token, so the table is shared; main thread only
    private static var signals: [UInt: () -> Void] = [:]
    private static var lastToken: UInt = 0

    private struct Subscription {
        let token: UInt
        let display: CGDirectDisplayID
        let coalescer: NowPlayingNotificationCoalescer
        let registration: Registration
    }

    /// Whether a subscription's register job registered; only its own jobs
    /// touch it, on the worker
    private final class Registration {
        var isRegistered = false
    }

    /// What main and the worker share, under one lock: the display generation
    /// (one per display change), whether a read waits, and the newest write
    private final class Mailbox {
        private let lock = NSLock()
        private var current = 0
        private var readWaiting = false
        private var write: (level: Double, display: CGDirectDisplayID, generation: Int)?

        private func locked<T>(_ body: () -> T) -> T {
            lock.lock(); defer { lock.unlock() }
            return body()
        }

        var generation: Int { locked { current } }

        func isCurrent(_ generation: Int) -> Bool { locked { generation == current } }

        /// Another display: a waiting read and the queued write were for the old one
        func changeDisplay() {
            locked {
                current += 1
                readWaiting = false
                write = nil
            }
        }

        /// The generation to read for, or nil when a read already waits
        func requestRead() -> Int? {
            locked {
                if readWaiting { return nil }
                readWaiting = true
                return current
            }
        }

        /// The worker starts a read; false for one made before a display change
        func beginRead(_ generation: Int) -> Bool {
            locked {
                guard generation == current else { return false }
                readWaiting = false
                return true
            }
        }

        /// Keeps only the newest value; true when the slot was empty, so one job is queued for it
        func put(_ level: Double, display: CGDirectDisplayID) -> Bool {
            locked {
                let empty = write == nil
                write = (level: level, display: display, generation: current)
                return empty
            }
        }

        /// The newest write, unless a display change made it stale
        func takeWrite() -> (level: Double, display: CGDirectDisplayID, generation: Int)? {
            locked {
                defer { write = nil }
                guard let pending = write, pending.generation == current else { return nil }
                return pending
            }
        }
    }

    /// No default backend: OverlayController passes a factory that makes
    /// DisplayServicesBrightness, every diagnostic run the fixture
    init(makeBackend: @escaping () -> HUDBrightnessBackend?,
         work: ((@escaping () -> Void) -> Void)? = nil,
         deliver: ((@escaping () -> Void) -> Void)? = nil) {
        self.makeBackend = makeBackend
        let queue = DispatchQueue(label: "EndfieldHUD.Brightness", qos: .userInitiated)
        self.work = work ?? { queue.async(execute: $0) }
        self.deliver = deliver ?? { DispatchQueue.main.async(execute: $0) }
    }

    /// Diagnostic runs and tests: the fixture backend, with work and delivery in line
    static func fixture(backend: HUDBrightnessFixtureBackend = HUDBrightnessFixtureBackend()) -> HUDBrightnessController {
        HUDBrightnessController(makeBackend: { backend }, work: { $0() }, deliver: { $0() })
    }

    deinit { endSubscription() }

    @discardableResult func observe(_ action: @escaping () -> Void) -> UUID {
        let id = UUID(); observers[id] = action; return id
    }

    func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    /// The backend in use, made on first use (the ui-test checks that a diagnostic run uses the fixture)
    var backendForVerification: HUDBrightnessBackend? { backend }

    /// Follows `next`, the HUD's screen: macOS's change signal and one read.
    /// Already following it: nothing, so presenting again never reads, and
    /// false. True when this call started following it. Another display drops
    /// a queued write, so the HUD never changes a screen it has left
    @discardableResult func activate(display next: CGDirectDisplayID?) -> Bool {
        if isActive, next == display { return false }
        if next != display {
            mailbox.changeDisplay()
            display = next
            // Another screen's level is not this one's
            setLevel(nil)
        }
        endSubscription()
        guard let next, let backend else {
            isActive = false
            return false
        }
        isActive = true
        subscribe(to: next, backend)
        queueRead(of: next, backend)
        return true
    }

    /// One read of the followed display (a reopen, a screen change, macOS's
    /// signal); a read already waiting counts
    func refresh() {
        guard isActive, let display, let backend else { return }
        queueRead(of: display, backend)
    }

    /// Stops following the display. The level stays as the warm value, and a
    /// queued write still lands on the display it was made for
    func deactivate() {
        guard isActive else { return }
        isActive = false
        endSubscription()
    }

    /// Sets the level of the followed display; 0 is macOS's own lowest (Control
    /// Centre's left end). It shows at once; the worker writes only the newest,
    /// and a write the display refuses reads the display again
    @discardableResult func set(_ value: Double) -> Bool {
        guard canAdjust, value.isFinite, let display, let backend else { return false }
        let clamped = min(1, max(0, value))
        writes += 1
        setLevel(clamped)
        let mailbox = self.mailbox, deliver = self.deliver
        guard mailbox.put(clamped, display: display) else { return true }
        work { [weak self] in
            guard let write = mailbox.takeWrite(), !backend.set(write.level, of: write.display) else { return }
            deliver { self?.writeRefused(generation: write.generation) }
        }
        return true
    }

    /// macOS's change signal for a subscription, from any thread: only the
    /// token travels to main, where an ended subscription's late signal finds nothing
    static func signalChange(token: UInt) {
        DispatchQueue.main.async { Self.signals[token]?() }
    }

    /// The token and its table entry are made on main before the register job
    /// is queued; a display change after that makes the job stale
    private func subscribe(to display: CGDirectDisplayID, _ backend: HUDBrightnessBackend) {
        let mailbox = self.mailbox
        Self.lastToken += 1
        let token = Self.lastToken, generation = mailbox.generation, registration = Registration()
        let coalescer = NowPlayingNotificationCoalescer(action: { [weak self] in self?.refresh() })
        subscription = Subscription(token: token, display: display, coalescer: coalescer, registration: registration)
        Self.signals[token] = { coalescer.signal() }
        work {
            guard mailbox.isCurrent(generation), let observer = UnsafeRawPointer(bitPattern: token) else { return }
            registration.isRegistered = backend.register(display, observer: observer)
        }
    }

    /// The table entry goes on main at once, so a late signal finds nothing;
    /// the unregister job runs after its own register job (one serial worker)
    /// and ends only a registration that job made
    private func endSubscription() {
        guard let ending = subscription else { return }
        subscription = nil
        Self.signals.removeValue(forKey: ending.token)
        ending.coalescer.cancel()
        guard let backend else { return }
        let registration = ending.registration, token = ending.token, display = ending.display
        work {
            guard registration.isRegistered, let observer = UnsafeRawPointer(bitPattern: token) else { return }
            backend.unregister(display, observer: observer)
            registration.isRegistered = false
        }
    }

    private func queueRead(of display: CGDirectDisplayID, _ backend: HUDBrightnessBackend) {
        let mailbox = self.mailbox, deliver = self.deliver, writes = self.writes
        guard let generation = mailbox.requestRead() else { return }
        work { [weak self] in
            guard mailbox.beginRead(generation) else { return }
            let value = backend.level(of: display)
            deliver { self?.received(value, generation: generation, writes: writes) }
        }
    }

    /// A read requested before the newest set may hold the level from before
    /// its write: the set's own change signal, or its refusal, reads again
    private func received(_ value: Double?, generation: Int, writes: Int) {
        guard mailbox.isCurrent(generation), writes == self.writes else { return }
        setLevel(value)
    }

    /// A refused write sends no change signal: one read shows the display's own
    /// level again, or no level when it can no longer be dimmed
    private func writeRefused(generation: Int) {
        guard mailbox.isCurrent(generation) else { return }
        refresh()
    }

    /// Observers hear only a change of the whole percent the rim draws, so our
    /// own write's echo and drift under half a percent redraw nothing
    private func setLevel(_ value: Double?) {
        let shown = level.map { HUDSourceRimMeters.percent(share: $0) }
        level = value
        guard value.map({ HUDSourceRimMeters.percent(share: $0) }) != shown else { return }
        Array(observers.values).forEach { $0() }
    }
}
