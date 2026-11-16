import AppKit

/// The countdown length picker Work Mode introduced, shared with Map &
/// Operation's focus length: the presets and Custom as a yellow segmented
/// control (a press on the selected Custom reopens it), and the field Custom
/// swaps in, which takes minutes, or minutes and seconds (`WorkModeDuration.parse`).
/// The caller keeps the swap between the two and parses the committed text.
enum HUDDurationPicker {
    /// The custom field takes at most this many characters (`999:59` and a spare).
    static let customFieldLength = 7

    /// `presets` then Custom; the segment of `selected`, else Custom, is
    /// selected. A label wider than its column (Custom in Korean on the
    /// map's narrower panel) takes the width it needs.
    static func segments(id: String, label: String, presets: [TimeInterval], selected: TimeInterval, width: CGFloat, env: HUDDesignEnvironment,
                         onPreset: @escaping (Int) -> Void, onCustom: @escaping () -> Void) -> HUDSegmentedControl {
        let options = presets.map { WorkModeCanvas.durationTitle($0) } + [L10n.text("Custom", "自定")]
        let control = HUDSegmentedControl(id: id, label: label, options: options, selectedIndex: presets.firstIndex(of: selected) ?? presets.count,
                                          width: width, yellow: true, fitsLabels: true, env: env)
        control.onChange = { index in if presets.indices.contains(index) { onPreset(index) } else { onCustom() } }
        control.onReselect = { index in if index == presets.count { onCustom() } }
        return control
    }

    static func customField(id: String, label: String, width: CGFloat, height: CGFloat = HUDSegmentedControl.height, env: HUDDesignEnvironment,
                            onCommit: @escaping (String) -> Void, onCancel: @escaping () -> Void) -> HUDDesignTextField {
        var options = HUDDesignTextField.Options()
        options.maximumLength = customFieldLength; options.selectsAllOnBegin = true
        let field = HUDDesignTextField(id: id, label: label, text: "", placeholder: L10n.text("Minutes", "分钟"),
                                       size: CGSize(width: width, height: height), options: options, env: env)
        field.onCommit = onCommit
        field.onCancel = onCancel
        return field
    }
}
