enum DisplayMode: String, CaseIterable {
    case always
    // Keep this saved raw value compatible with earlier releases. The mode now
    // presents both connecting and disconnecting external power.
    case whenChargingStarts
    /// "Don't display" (the Windows "never"): power changes present nothing.
    case never
}

/// The view controller owns the hide deadline; the policy only decides when a
/// new presentation starts. Battery-percentage updates never extend a deadline.
enum DisplayAction: Equatable {
    case hide
    case showPersistent
    case showTransient
    case keepCurrent
}

enum DisplayPolicy {
    /// `metric` is the bar's reading. While no battery reading is in (a Mac
    /// without a battery, or a laptop whose report drops out), Always shows
    /// the bar only for a reading the Mac can still give
    static func action(
        for snapshot: BatterySnapshot,
        previous: BatterySnapshot?,
        mode: DisplayMode,
        metric: HUDChargeMetric
    ) -> DisplayAction {
        guard mode != .never else { return .hide }
        if mode == .always { return snapshot.hasBattery || metric.requiresTelemetry ? .showPersistent : .hide }
        guard snapshot.hasBattery else { return .hide }

        // Starting the app must not manufacture a power-connection event.
        // Use the same baseline when changing display modes.
        // Likewise, recovering after an unavailable battery report establishes
        // a fresh baseline instead of producing a spurious connection popup.
        guard let previous = previous, previous.hasBattery else { return .hide }

        let connectionChanged = previous.isPluggedIn != snapshot.isPluggedIn
        // Negotiation, optimized charging and becoming full can toggle the OS
        // charging diagnostic after connection. Keep that data live without
        // replaying the already-presented connection alert or its deadline.
        return connectionChanged ? .showTransient : .keepCurrent
    }
}

// On system wake, refresh the existing monitor without clearing its last
// snapshot or the controller's previous snapshot. A real AC connection transition
// during sleep is then shown once; an unchanged wake produces no new popup.
