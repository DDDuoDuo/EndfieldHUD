import Metal
import Foundation

/// The app's one Metal device and command queue (FEASIBILITY 2.7): the
/// source shell and the map's briefing draw with the same pair, so the
/// briefing adds no second device, queue or GPU switch. Made once, on first
/// use, under a lock (the launch prewarm may ask first, off the main
/// thread); nil when Metal cannot be used. The first device creation can
/// take tens of milliseconds (the driver loads), so the briefing never asks
/// for it on DEPLOY: it reads its programs' state, which folds "no device"
/// into `failed`.
enum HUDMetalDevice {
    final class Shared {
        let device: MTLDevice
        let queue: MTLCommandQueue
        fileprivate init(device: MTLDevice, queue: MTLCommandQueue) { self.device = device; self.queue = queue }
    }

    private static let lock = NSLock()
    private static var made = false
    private static var value: Shared?

    static var shared: Shared? {
        lock.lock(); defer { lock.unlock() }
        if !made {
            made = true
            if let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() {
                value = Shared(device: device, queue: queue)
            }
        }
        return value
    }
}
