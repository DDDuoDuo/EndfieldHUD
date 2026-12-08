import AppKit

/// Shared by retained module canvases as well as the main shell. This changes
/// only this application's presentation, never macOS accessibility preferences.
enum HUDRuntimeAppearance {
    /// Set by the host on every configuration change; it also applies Theme
    /// and the theme colour to the redesign's colours (`applyPalette`).
    static var configuration = AppConfiguration.defaults {
        didSet { applyPalette() }
    }
    /// Theme resolved: Light, or System while macOS is in light appearance.
    static var prefersLight: Bool {
        switch configuration.theme {
        case .dark: return false
        case .light: return true
        case .system: return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
        }
    }
    /// Hands Theme and the theme colour to `HUDColor`; a change bumps
    /// `HUDColor.paletteGeneration` (the host then calls
    /// `HUDDesignContext.refreshPalette`). Also called when macOS changes
    /// appearance, for System.
    @discardableResult
    static func applyPalette() -> Bool { HUDColor.apply(accentHex: configuration.accentHex, light: prefersLight) }
    private static let fixtureReduceMotion = CommandLine.arguments.contains("--ui-test")
        && CommandLine.arguments.contains("--reduce-motion-smoke-test")
    static var accent: NSColor { configuration.accentColor }
    static var reduceMotion: Bool {
        #if HUD_WATCH_MOTION_PREVIEW
        // Only the separately compiled fixture renderer ignores its CI host's
        // preference. The shipped app continues to respect macOS accessibility.
        return configuration.reduceMotion
        #else
        return fixtureReduceMotion || configuration.reduceMotion || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }
    /// The interval of a frame loop (the minigame, the source shell's
    /// desktop mode, the map's briefing, and the cloud dissolve once it comes),
    /// and its longer interval under Low Power visual mode.
    static let frameInterval: TimeInterval = 1.0 / 60
    static let lowPowerFrameInterval: TimeInterval = 1.0 / 30
    /// The Mac's battery reading that Low Power's On battery follows, taken by `receive`
    static var battery = BatterySnapshot.unavailable
    /// Takes a reading from the battery monitor. On a Mac that has a battery, a reading without one (its report
    /// dropped out) keeps the last reading, as the floating bar does, so On battery keeps its state
    static func receive(_ reading: BatterySnapshot, macHasBattery: Bool) {
        if reading.hasBattery || !macHasBattery { battery = reading }
    }
    /// Low Power visual mode in effect now: On, or On battery while the Mac runs on its battery
    static var lowPower: Bool { configuration.lowPowerVisualMode.isActive(on: battery) }
    /// The frame loop's interval now: the longer one under Low Power visual mode.
    static var currentFrameInterval: TimeInterval { lowPower ? lowPowerFrameInterval : frameInterval }
    static var ambientEnabled: Bool {
        configuration.ambientAnimation && !lowPower
    }
}
