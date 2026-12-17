import AppKit
import JanitorCore
import UserNotifications

/// The low-disk notification. Clicking it opens the panel.
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private static let lastKey = "lowDiskNotifiedAt"

    /// The notification center needs a bundle; a bare debug binary has none.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : UNUserNotificationCenter.current()
    }

    var lastLowDisk: Date? { UserDefaults.standard.object(forKey: Self.lastKey) as? Date }

    func install() {
        center?.delegate = self
    }

    func postLowDisk(title: String, body: String) {
        guard let center else { return }
        UserDefaults.standard.set(Date(), forKey: Self.lastKey)
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: "low-disk", content: content, trigger: nil))
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { StatusPanel.shared.show() }
            done()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }
}
