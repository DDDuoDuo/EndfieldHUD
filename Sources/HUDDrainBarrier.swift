import AppKit

/// The main run loop for results of background work and for deadlines, as the
/// controllers that save off the main thread and the quit sequence use it: work
/// and timers run in the common and modal-panel modes. AppKit can enter its
/// termination or modal run loop from a main GCD callback, and that loop cannot
/// re-enter the main dispatch queue.
enum HUDMainRunLoop {
    static func perform(_ block: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.common, .modalPanel], block: block)
    }

    static func add(_ timer: Timer) {
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
    }
}

/// The finite shutdown barrier of a controller that saves off the main thread
/// (`OverlayController.drainDocumentWrites`). Each waiter gets one answer: from
/// `finish` once its owner is idle, or false at its deadline, which stops the
/// wait but never cancels a save. Main thread only.
final class HUDDrainBarrier {
    /// How long a drain waits unless its caller says otherwise, and the longest
    /// wait any caller gets.
    static let defaultSeconds: TimeInterval = 3
    static let maximumSeconds: TimeInterval = 10

    private struct Waiter { let completion: (Bool) -> Void; let deadline: Timer }
    private var waiters: [UUID: Waiter] = [:]

    var isEmpty: Bool { waiters.isEmpty }

    /// `seconds` is kept within 0...`maximumSeconds`; a value that is not
    /// finite waits `defaultSeconds`.
    @discardableResult
    func wait(seconds: TimeInterval, completion: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        let seconds = max(0, min(Self.maximumSeconds, seconds.isFinite ? seconds : Self.defaultSeconds))
        let deadline = Timer(timeInterval: seconds, repeats: false) { [weak self] _ in self?.answer(id, false) }
        waiters[id] = Waiter(completion: completion, deadline: deadline)
        HUDMainRunLoop.add(deadline)
        return id
    }

    /// For a controller whose saves are counted by `group`: this waiter is
    /// answered with `success()` the next time the group is empty.
    func wait(for group: DispatchGroup, notifying queue: DispatchQueue, seconds: TimeInterval,
              success: @escaping () -> Bool, completion: @escaping (Bool) -> Void) {
        let id = wait(seconds: seconds, completion: completion)
        group.notify(queue: queue) { [self] in
            HUDMainRunLoop.perform { [self] in answer(id, success()) }
        }
    }

    /// Answers every waiter with `success`.
    func finish(_ success: Bool) {
        let finished = Array(waiters.values)
        waiters.removeAll()
        for waiter in finished {
            waiter.deadline.invalidate()
            waiter.completion(success)
        }
    }

    private func answer(_ id: UUID, _ success: Bool) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.deadline.invalidate()
        waiter.completion(success)
    }
}
