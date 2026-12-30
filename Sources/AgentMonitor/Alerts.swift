import AgentMonitorCore
import UserNotifications

/// Shows macOS notifications, and opens the session when one is clicked.
@MainActor final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    /// Called with a session id, or an empty string for alerts about no one session.
    var onOpen: ((String) -> Void)?
    /// Called with the session whose own window is wanted.
    var onGo: ((String) -> Void)?

    func start() {
        guard !AppModel.isTestRun else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // Neither button answers the agent.
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: "session",
                actions: [
                    UNNotificationAction(identifier: "go", title: "Go to It", options: [.foreground]),
                    UNNotificationAction(identifier: "open", title: "Open Session", options: [.foreground]),
                ], intentIdentifiers: [])
        ])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(_ a: FiredAlert) {
        guard !AppModel.isTestRun else { return }
        let c = UNMutableNotificationContent()
        c.title = a.title
        c.body = a.body
        c.sound = .default
        c.userInfo = ["session": a.session ?? ""]
        if a.session != nil { c.categoryIdentifier = "session" }
        // One notification per subject, so a repeat replaces the last.
        let id = AlertEngine.id(a.kind, a.key)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }

    func clearNeedsYou(_ session: String) {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [AlertEngine.id(.needsYou, session)])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions { [.banner, .sound] }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let id = response.notification.request.content.userInfo["session"] as? String else { return }
        // Closing a notification is not a wish to see it.
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else { return }
        let goes = response.actionIdentifier == "go"
        await MainActor.run { goes ? onGo?(id) : onOpen?(id) }
    }
}
