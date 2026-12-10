import Foundation

/// Shared use of the device watch. AudioDeviceController's start() runs once
/// and its stop() always stops, so Volume, Now Playing and the rim each hold a
/// lease instead of calling them: the watch runs while any lease is held and
/// stops when the last one ends. Main thread only, as the controller is
final class AudioDeviceLeases {
    let controller: AudioDeviceController
    /// Tokens are UUIDs, as the app's observe / removeObserver use, so an ended
    /// holder can never be mistaken for a live one
    private var holders = Set<UUID>()

    init(controller: AudioDeviceController) {
        self.controller = controller
    }

    var isHeld: Bool { !holders.isEmpty }

    /// A new lease; the first one starts the watch, which then runs until
    /// every lease has ended
    func acquire() -> UUID {
        let token = UUID()
        holders.insert(token)
        if holders.count == 1 { controller.start() }
        return token
    }

    /// Ends `token`'s lease; the last one stops the watch. An unknown or
    /// already ended token changes nothing
    func release(_ token: UUID) {
        guard holders.remove(token) != nil, holders.isEmpty else { return }
        controller.stop()
    }
}
