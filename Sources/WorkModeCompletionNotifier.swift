import Foundation

/// A banner from macOS when a countdown ends while the HUD is not open or opening: the user's own Work Mode countdown
/// or an Operation's. While the HUD is open or opening its own toast shows instead (Work Mode's Session complete,
/// Operation's SESSION COMPLETE) and nothing is posted. It asks macOS for permission once per run, at the first
/// countdown start (macOS itself prompts only once); denied means no banner. With Work Mode's own macOS Focus starting,
/// on or ending, the banner waits until it is off, or until the Focus controller's warning (20 s for each pending Focus
/// command) says a command is still running, and a waiting banner is dropped when the session leaves completed first
/// (a new start or a reset). One identifier, so a newer completion replaces an older banner. Work Mode and its Focus
/// are watched through their observers and never driven. Main thread only
final class WorkModeCompletionNotifier {
    static let identifier = "EndfieldHUD.WorkMode.complete"
    private struct Notice { let title: String; let body: String }
    private let controller: WorkModeController
    private let focus: WorkModeFocusController?
    private let poster: HUDNoticePosting
    private let hudShowsToast: () -> Bool
    private var last: WorkModeSnapshot
    private var workObserver: UUID?
    private var focusObserver: UUID?
    private var askedPermission = false
    /// The completion waiting for Work Mode's own Focus to end
    private var held: Notice?
    /// Counts completions, so a permission answer that arrives after a newer completion posts nothing
    private var completions = 0

    /// `focus` is nil where the app has no Focus controller (diagnostic runs); `hudShowsToast` says whether the HUD
    /// is open or opening
    init(controller: WorkModeController, focus: WorkModeFocusController?, poster: HUDNoticePosting, hudShowsToast: @escaping () -> Bool) {
        self.controller = controller; self.focus = focus; self.poster = poster; self.hudShowsToast = hudShowsToast
        last = controller.snapshot
        workObserver = controller.observe { [weak self] in self?.workChanged() }
        focusObserver = focus?.observe { [weak self] in self?.postIfFocusEnded() }
    }

    deinit {
        if let workObserver { controller.removeObserver(workObserver) }
        if let focusObserver { focus?.removeObserver(focusObserver) }
    }

    private func workChanged() {
        let value = controller.snapshot, previous = last
        last = value
        if value.phase != .completed { held = nil }
        if !askedPermission, value.kind == .countdown, value.phase == .running,
           [.idle, .stopped, .completed].contains(previous.phase) {
            askedPermission = true
            poster.authorization(request: true) { _ in }
        }
        // The same running-to-completed test as Work Mode's and Operation's own toasts
        guard previous.phase == .running, value.phase == .completed else { return }
        completions += 1
        guard !hudShowsToast() else { return }
        held = Self.notice(for: value)
        postIfFocusEnded()
    }

    /// Posts the waiting notice unless Work Mode's own Focus is still starting, on or ending
    private func postIfFocusEnded() {
        guard let notice = held else { return }
        if let state = focus?.state, [.starting, .enabled, .stopping].contains(state) { return }
        held = nil
        let completion = completions
        poster.authorization(request: false) { [weak self] permission in
            HUDMainRunLoop.perform { [weak self] in
                // A new start, a reset or a newer completion while macOS answered drops it too
                guard let self, permission == .authorized, self.completions == completion, self.last.phase == .completed else { return }
                self.poster.post(identifier: Self.identifier, title: notice.title, body: notice.body)
            }
        }
    }

    private static func notice(for value: WorkModeSnapshot) -> Notice {
        let title = L10n.text("Session complete", "专注结束")
        if let owner = value.owner {
            let code = owner.code
            return Notice(title: title, body: L10n.text("Operation \(code) focus finished", "作战 \(code) 专注已结束"))
        }
        let duration = HUDFormat.clock(seconds: Int(value.duration))
        return Notice(title: title, body: L10n.text("\(duration) countdown finished", "\(duration) 倒计时已结束"))
    }
}
