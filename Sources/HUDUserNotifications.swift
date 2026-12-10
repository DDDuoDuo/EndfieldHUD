import Foundation
import UserNotifications

/// What macOS allows the app's own notifications (Calendar's reminders, the countdown notice)
enum HUDNotificationPermission { case unknown, authorized, denied, unavailable }

/// Asks macOS for notification permission and posts a notice at once
protocol HUDNoticePosting: AnyObject {
    /// With `request`, macOS asks the user once while they have not decided. `completion` may run on any queue
    func authorization(request: Bool, completion: @escaping (HUDNotificationPermission) -> Void)
    /// One banner now with the default sound; a notice with the same identifier replaces the earlier one
    func post(identifier: String, title: String, body: String)
}

/// macOS's notification center, shared by Calendar's reminders and the countdown notice. The updater keeps its own
/// copy (HUDUpdateController, a guarded file) and stays the app's only notification delegate, so a click on any of
/// these notices only brings the app forward
final class HUDNativeNotices: HUDNoticePosting {
    func authorization(request: Bool, completion: @escaping (HUDNotificationPermission) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional: completion(.authorized)
            case .notDetermined where request:
                center.requestAuthorization(options: [.alert, .sound]) { allowed, error in completion(error != nil ? .unavailable : allowed ? .authorized : .denied) }
            case .notDetermined: completion(.unknown)
            default: completion(.denied)
            }
        }
    }
    func post(identifier: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = body; content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }
}

/// Every diagnostic run and test binary: it never contacts macOS's notification center, shows no permission prompt
/// and posts nothing
final class HUDNoopNotices: HUDNoticePosting {
    func authorization(request: Bool, completion: @escaping (HUDNotificationPermission) -> Void) { completion(.unavailable) }
    func post(identifier: String, title: String, body: String) {}
}

enum HUDUserNotifications {
    /// UI tests, smoke tests, renders and test binaries, which must never reach macOS's notification center
    static func isDiagnostic(arguments: [String] = CommandLine.arguments,
                             processName: String = ProcessInfo.processInfo.processName) -> Bool {
        ArchiveStore.isDiagnostic(arguments) || processName.contains("Tests")
    }
    /// The poster of this run: macOS's notification center, or nothing at all in a diagnostic run
    static func poster(arguments: [String] = CommandLine.arguments,
                       processName: String = ProcessInfo.processInfo.processName) -> HUDNoticePosting {
        isDiagnostic(arguments: arguments, processName: processName) ? HUDNoopNotices() : HUDNativeNotices()
    }
}
