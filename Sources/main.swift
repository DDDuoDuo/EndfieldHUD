import AppKit
import Metal

// Register the Metal devices on the main thread before the first window.
// Otherwise AppKit registers them on a background queue while creating that
// window, which crashes the NVK driver used on some Hackintoshes (GitHub #31)
_ = MTLCopyAllDevices()

#if HUD_CURSOR_DIAGNOSTICS
// Included only by the opt-in native diagnostic build, never release packaging.
if CommandLine.arguments.contains("--ui-test") && CommandLine.arguments.contains("--cursor-diagnostic") {
    HUDCursorDiagnostics.main()
    exit(0)
}
#endif

let application = NSApplication.shared
let delegate = AppDelegate()
application.delegate = delegate
application.run()
