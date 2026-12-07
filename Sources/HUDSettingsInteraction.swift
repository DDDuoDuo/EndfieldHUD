import AppKit
import UniformTypeIdentifiers

/// The native panels Settings opens (theme colour wheel, center logo and pointer imports)
/// and the shortcut-capture bridge. Pointer, keyboard and accessibility
/// routing belong to the shared design canvas (HUDDesignCanvas).
final class HUDSettingsInteraction: NSObject {
    let canvas: HUDSettingsCanvas
    private weak var host: NSView?
    var onLock: (() -> Void)?
    private var active = false
    private var colorPanel: NSColorPanel?
    private var colorCloseObserver: NSObjectProtocol?
    private var imagePanel: NSOpenPanel?
    /// Per kind, bumped by a new import, a preset pick and leaving, so an import still decoding is dropped
    private var importGenerations: [HUDCenterLogoStore.Kind: Int] = [:]
    private static let imageImportQueue = DispatchQueue(label: "EndfieldHUD.image-import", qos: .utility)
    var isInputLocked: Bool { isPresentingPanel }
    var isPresentingPanel: Bool { colorPanel != nil || imagePanel != nil }
    var isCapturingShortcut: Bool { active && canvas.isCapturingShortcut }

    init(canvas: HUDSettingsCanvas, host: NSView) {
        self.canvas = canvas; self.host = host
        super.init()
        canvas.onChooseColor = { [weak self] in self?.chooseColor($0) }
        canvas.onChooseLogo = { [weak self] in self?.chooseImage(.centerLogo) }
        canvas.onLogoSelection = { [weak self] in self?.importGenerations[.centerLogo, default: 0] += 1 }
        canvas.onChoosePointer = { [weak self] in self?.chooseImage(.pointer) }
        canvas.onPointerSelection = { [weak self] in self?.importGenerations[.pointer, default: 0] += 1 }
        canvas.onCaptureChanged = { [weak self] _ in self?.host?.window?.makeFirstResponder(self?.host) }
    }
    deinit {
        if let colorCloseObserver { NotificationCenter.default.removeObserver(colorCloseObserver) }
        if let colorPanel { colorPanel.setTarget(nil); colorPanel.setAction(nil) }
    }
    func setActive(_ value: Bool) {
        guard value != active else { return }
        if value { active = true } else { deactivate() }
    }
    func deactivate() {
        active = false; importGenerations = importGenerations.mapValues { $0 + 1 }
        imagePanel?.cancel(nil); imagePanel = nil
        dismissColorPanel()
    }
    /// The host's capture monitor: the chord is consumed before key equivalents.
    func keyDown(_ event: NSEvent) -> Bool {
        guard active, !isPresentingPanel, canvas.isCapturingShortcut else { return false }
        return canvas.capture(event)
    }

    private func chooseColor(_ initial: NSColor) {
        guard active, colorPanel == nil, let window = host?.window else { return }
        onLock?()
        let panel = NSColorPanel.shared
        colorPanel = panel
        panel.setTarget(nil); panel.setAction(nil)
        panel.color = initial; panel.showsAlpha = false; panel.mode = .wheel; panel.isContinuous = true
        panel.title = L10n.text("Theme color", "主题颜色")
        panel.level = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, window.level.rawValue + 1))
        panel.setTarget(self); panel.setAction(#selector(colorChanged(_:)))
        colorCloseObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: panel, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.clearColorPanelOwnership()
            if self.active { self.host?.window?.makeKeyAndOrderFront(nil); self.host?.window?.makeFirstResponder(self.host) }
        }
        panel.makeKeyAndOrderFront(nil)
    }
    /// The file chooser for the custom center logo or pointer; the picture is
    /// decoded and saved off the main thread, into that kind's own store
    private func chooseImage(_ kind: HUDCenterLogoStore.Kind) {
        guard active, !isPresentingPanel, let window = host?.window else { return }
        onLock?()
        let panel = NSOpenPanel(); imagePanel = panel
        if #available(macOS 11.0, *) { panel.allowedContentTypes = [.image] }
        else { panel.allowedFileTypes = ["public.image"] }
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false; panel.canChooseFiles = true
        panel.title = kind == .pointer ? L10n.text("Pointer", "鼠标指针") : L10n.text("Center logo", "中心标志")
        panel.level = NSWindow.Level(rawValue: window.level.rawValue + 1)
        importGenerations[kind, default: 0] += 1
        let generation = importGenerations[kind], before = canvas.importedChoice(kind)
        let store = kind == .pointer ? HUDCenterLogoStore.pointer : .shared
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, self.imagePanel === panel else { return }
            let url = response == .OK ? panel?.url : nil
            self.imagePanel = nil
            self.host?.window?.makeFirstResponder(self.host)
            guard let url, self.active else { return }
            Self.imageImportQueue.async { [weak self] in
                let result = Result { try store.importImage(from: url, replacing: before.revision) }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.active, self.importGenerations[kind] == generation,
                          self.canvas.importedChoice(kind) == before else { return }
                    switch result {
                    case .success(let revision) where kind == .pointer: self.canvas.setCustomPointer(revision: revision)
                    case .success(let revision): self.canvas.setCustomLogo(revision: revision)
                    case .failure(let error): self.canvas.showImportError(error.localizedDescription)
                    }
                }
            }
        }
    }
    @objc private func colorChanged(_ sender: NSColorPanel) {
        guard active, sender === colorPanel else { return }
        canvas.setCustomColor(sender.color)
    }
    private func dismissColorPanel() {
        guard let panel = colorPanel else { return }
        clearColorPanelOwnership(); panel.orderOut(nil)
    }
    private func clearColorPanelOwnership() {
        colorPanel?.setTarget(nil); colorPanel?.setAction(nil); colorPanel = nil
        if let colorCloseObserver { NotificationCenter.default.removeObserver(colorCloseObserver) }
        colorCloseObserver = nil
    }
}
