import Foundation
import UserNotifications

@MainActor
enum LoginHealthNotification {
    nonisolated static let categoryID = "ai.jetto.tally.sessionLogin"
    nonisolated static let openActionID = "openSession"
    nonisolated static let sessionKey = "sessionID"

    static var category: UNNotificationCategory {
        UNNotificationCategory(identifier: categoryID,
            actions: [UNNotificationAction(identifier: openActionID,
                                           title: L("Open session"), options: [.foreground])],
            intentIdentifiers: [])
    }

    static func post(_ alert: LoginHealthAlert, label: String) async -> Bool {
        NotificationRouter.shared.refreshCategories()
        let title = L("Session needs sign-in")
        let body = L("A session on this account needs /login. Open that session to sign in again.")
        return await SystemAlert.post(title: label + " · " + title, body: body,
            categoryID: categoryID,
            userInfo: [LoginStatusStore.accountKey: alert.accountID, sessionKey: alert.sessionID])
    }
}
