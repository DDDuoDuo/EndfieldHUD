import Foundation

enum SystemOverlayPhase: String { case closed, opening, open, closing }

/// Serialized transitions; external focus loss may queue a close during deployment.
/// Repeated shortcut strokes during either transition never create a second animation.
struct SystemOverlayState {
    enum Action: Equatable { case none, open(Int), close(Int) }
    private(set) var phase: SystemOverlayPhase = .closed
    private(set) var generation = 0
    private(set) var closeAfterOpening = false
    var isActive: Bool { phase != .closed }

    mutating func toggle() -> Action {
        switch phase {
        case .closed:
            generation += 1
            closeAfterOpening = false
            phase = .opening
            return .open(generation)
        case .open: return requestClose()
        case .opening, .closing: return .none
        }
    }

    mutating func requestClose(interruptOpening: Bool = false) -> Action {
        switch phase {
        case .opening:
            if interruptOpening {
                closeAfterOpening = false
                phase = .closing
                return .close(generation)
            }
            closeAfterOpening = true; return .none
        case .open:
            phase = .closing
            return .close(generation)
        case .closed, .closing: return .none
        }
    }

    mutating func didOpen(_ token: Int) -> Action {
        guard token == generation, phase == .opening else { return .none }
        phase = .open
        if closeAfterOpening { return requestClose() }
        return .none
    }

    @discardableResult mutating func didClose(_ token: Int) -> Bool {
        guard token == generation, phase == .closing else { return false }
        phase = .closed
        closeAfterOpening = false
        return true
    }

    mutating func forceClose() {
        generation += 1
        phase = .closed
        closeAfterOpening = false
    }
}

/// What a start of the app opens, decided near the end of AppDelegate.applicationDidFinishLaunching (a second copy and the
/// verification harnesses leave before it; --preview and the UI-test fixtures run after it): the first run's onboarding,
/// the developer arguments, then System > Open the HUD at launch
struct SystemOverlayLaunch: Equatable {
    enum Target: Equatable { case none, hud, settings }
    var target: Target
    /// Saves "hasLaunched": the first run's onboarding happened, outside a diagnostic run
    var marksLaunched: Bool

    /// Saved while an update restart is under way and read once by the start it leads to, which opens nothing
    static let updateRestartKey = "updateRestartPending"

    /// - firstRun: "hasLaunched" is not saved yet
    /// - opensHUD: System > Open the HUD at launch
    /// - updateRestart: an update restart led to this start
    /// - away: nobody can see the screens (the main display sleeps, or the session is locked or switched out)
    static func decide(arguments: [String], firstRun: Bool, opensHUD: Bool, updateRestart: Bool, away: Bool,
                       diagnostic: Bool) -> SystemOverlayLaunch {
        // The first run, or --settings, unless the macOS 10.15 to 12 login agent (--login) or --no-onboarding started it
        let onboarding = !arguments.contains("--login") && !arguments.contains("--no-onboarding")
            && (firstRun || arguments.contains("--settings"))
        let marks = onboarding && !diagnostic
        if onboarding && arguments.contains("--settings") { return Self(target: .settings, marksLaunched: marks) }
        if onboarding || arguments.contains("--power") { return Self(target: .hud, marksLaunched: marks) }
        // --preview shows the charging effect instead
        let opens = opensHUD && !updateRestart && !away && !diagnostic && !arguments.contains("--preview")
        return Self(target: opens ? .hud : .none, marksLaunched: false)
    }
}
