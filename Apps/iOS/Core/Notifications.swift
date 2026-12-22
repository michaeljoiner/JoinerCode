import UIKit
import UserNotifications
import os
import JoinerProtocol
import JoinerRemoteKit

enum NotificationIDs {
    static let permission = "ATTENTION_PERMISSION"
    static let permissionAllowOnly = "ATTENTION_PERMISSION_ALLOW"
    static let permissionDenyOnly = "ATTENTION_PERMISSION_DENY"
    static let permissionOpenOnly = "ATTENTION_PERMISSION_OPEN"
    static let question = "ATTENTION_QUESTION"
    /// A proposal Approve can answer from the notification (starting agents, creating tasks).
    static let proposal = PushContent.proposalCategory
    /// A proposal to read in the app first (shipping a PR, editing an instruction file).
    static let proposalOpen = PushContent.proposalOpenCategory
    static let approve = "APPROVE"
    static let dismiss = "DISMISS"
    static let done = "DONE"
    static let error = "ERROR"
    static let allow = "ALLOW"
    static let deny = "DENY"
    static let open = "OPEN"
    static let answer = "ANSWER"
}

/// A proposal push (an agent spawn or other owner approval), filled in by the notification service
/// extension from the sealed payload.
struct ProposalPayload: Sendable {
    var proposalID: String
    var summary: String
    /// Approve straight from the notification. False: open the app to read it first.
    var oneTap: Bool
    /// The computer it came from, set by the extension from the key that opened it.
    var computerID: String?

    init?(_ info: [AnyHashable: Any], category: String) {
        guard let id = info["proposal"] as? String, !id.isEmpty else { return nil }
        proposalID = id
        computerID = info["computer"] as? String
        summary = (info["summary"] as? String) ?? "A proposal"
        oneTap = category == NotificationIDs.proposal
    }
}

/// What a push carries for the app to act on (filled by the notification service extension later).
struct NotificationPayload: Sendable {
    var attentionID: String
    var version: Int
    var sessionID: String?
    var allowOptionID: String?
    var denyOptionID: String?
    var risk: AttentionRisk?
    var summary: String
    /// The computer it came from, set by the extension from the key that opened it.
    var computerID: String?

    init?(_ info: [AnyHashable: Any]) {
        guard let id = info["attention"] as? String else { return nil }
        attentionID = id
        computerID = info["computer"] as? String
        version = (info["version"] as? Int) ?? Int("\(info["version"] ?? "")") ?? 0
        sessionID = info["session"] as? String
        allowOptionID = info["allow"] as? String
        denyOptionID = info["deny"] as? String
        risk = (info["risk"] as? String).flatMap(AttentionRisk.init(rawValue:))
        // The headline only: what follows a push's first line is the reason and the command.
        summary = (info["summary"] as? String)?.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Agent request"
    }
}

enum Notifications {
    static func registerCategories() {
        let allow = UNNotificationAction(identifier: NotificationIDs.allow, title: "Allow", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: NotificationIDs.deny, title: "Deny", options: [.destructive])
        let open = UNNotificationAction(identifier: NotificationIDs.open, title: "Open", options: [.foreground])
        let approve = UNNotificationAction(identifier: NotificationIDs.approve, title: "Approve", options: [.authenticationRequired])
        let dismiss = UNNotificationAction(identifier: NotificationIDs.dismiss, title: "Dismiss", options: [.authenticationRequired])
        let answer = UNTextInputNotificationAction(identifier: NotificationIDs.answer, title: "Answer", options: [.authenticationRequired],
                                                   textInputButtonTitle: "Send", textInputPlaceholder: "Your answer")
        // The extension picks the permission category by which of Allow and Deny the computer marked.
        let categories: Set<UNNotificationCategory> = [
            UNNotificationCategory(identifier: NotificationIDs.permission, actions: [deny, allow, open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.permissionAllowOnly, actions: [allow, open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.permissionDenyOnly, actions: [deny, open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.permissionOpenOnly, actions: [], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.question, actions: [answer, open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.proposal, actions: [approve, dismiss, open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.proposalOpen, actions: [open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.done, actions: [open], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: NotificationIDs.error, actions: [open], intentIdentifiers: [], options: []),
        ]
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }

    static func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    /// Asks for permission and registers with APNs. Returns whether notifications are allowed.
    @MainActor
    static func requestAndRegister() async -> Bool {
        let granted = (try? await UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        if granted { UIApplication.shared.registerForRemoteNotifications() }
        return granted
    }

    /// A local note after a notification action: what happened, or that the computer could not be reached.
    /// Returns once the system has it, so a background run can end right after.
    static func post(title: String, body: String, id: String = UUID().uuidString) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.interruptionLevel = .passive
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            AppLog.push.error("Posting a local notification failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// Asks iOS for time to finish a short job (answering from the lock screen) if the app goes to the
/// background or was launched there. Call `end()` when done; ending twice is fine.
@MainActor
final class BackgroundAssertion {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init(_ name: String) {
        // The expiration handler runs on the main thread.
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        Notifications.registerCategories()
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in AppModel.shared.pushTokenReceived(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        AppLog.push.error("APNs registration failed: \(error.localizedDescription, privacy: .public)")
    }

    /// Background push from a computer when a request was answered elsewhere: remove its notification so
    /// the lock screen never shows stale Allow buttons. Pushes are collapsed by attention id, which
    /// is also the delivered notification's identifier.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async
        -> UIBackgroundFetchResult {
        guard let id = RemotePush.resolvedAttentionID(userInfo) else { return .noData }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        GlanceStore.patch { $0.resolve(attentionID: id) }
        return .newData
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let content = response.notification.request.content
        let finished = content.categoryIdentifier == NotificationIDs.done || content.categoryIdentifier == NotificationIDs.error
        if content.userInfo["remoteJob"] is String || (finished && content.userInfo["attention"] == nil && content.userInfo["proposal"] == nil) {
            // A remote job's notice (local, or pushed by the computer) or an agent that finished: open the agent.
            let session = content.userInfo["session"] as? String
            let computer = content.userInfo["computer"] as? String
            if let session, action == UNNotificationDefaultActionIdentifier || action == NotificationIDs.open {
                await Self.openAgent(session, on: computer)
            }
            return
        }
        if let proposal = ProposalPayload(content.userInfo, category: content.categoryIdentifier) {
            await Self.handle(action: action, proposal: proposal)
            return
        }
        let payload = NotificationPayload(content.userInfo)
        let text = (response as? UNTextInputNotificationResponse)?.userText
        // Awaited: iOS keeps the app running until this returns, so the answer is sent first.
        await Self.handle(action: action, payload: payload, text: text)
    }

    @MainActor private static func openAgent(_ session: String, on computer: String?) {
        AppModel.shared.openAgent(session, on: computer)
    }

    @MainActor private static func handle(action: String, proposal: ProposalPayload) async {
        await AppModel.shared.handleProposalNotification(action: action, payload: proposal)
    }

    @MainActor private static func handle(action: String, payload: NotificationPayload?, text: String?) async {
        await AppModel.shared.handleNotification(action: action, payload: payload, text: text)
    }
}
