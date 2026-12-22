import AppKit
import UserNotifications
import JoinerProtocol

struct NotificationResponse: Sendable {
    enum Action: Sendable { case allow, deny, option(Int), reply(String), open, dismiss }
    var attentionID: AttentionID
    var sessionID: SessionID?
    var action: Action
    /// Set on a remote build notice: opening it shows that job's log on the Builds page.
    var remoteJobID: String? = nil
}

/// Native notifications with actions: Allow / Deny for permissions, up to three option buttons
/// plus an inline reply for questions, a plain banner for finished agents.
@MainActor
final class NotificationManager: NSObject {
    var onResponse: ((NotificationResponse) -> Void)?
    private var dynamicCategories: [String: UNNotificationCategory] = [:]
    private var dynamicOrder: [String] = []
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil || Bundle.main.bundleURL.pathExtension != "app" ? nil : UNUserNotificationCenter.current()
    }

    private static let permissionCategory = UNNotificationCategory(
        identifier: "permission",
        actions: [
            UNNotificationAction(identifier: "allow", title: "Allow", options: []),
            UNNotificationAction(identifier: "deny", title: "Deny", options: [.destructive]),
        ],
        intentIdentifiers: [], options: [])

    /// Deletes or overwrites something: refuse from the banner, allow only with the command in view.
    private static let destructiveCategory = UNNotificationCategory(
        identifier: "permission.destructive",
        actions: [UNNotificationAction(identifier: "deny", title: "Deny", options: [.destructive])],
        intentIdentifiers: [], options: [])

    /// Errors and items on an agent held by its usage limit: nothing to answer, so Dismiss.
    private static let dismissableCategory = UNNotificationCategory(
        identifier: "dismissable",
        actions: [UNNotificationAction(identifier: "dismiss", title: "Dismiss", options: [])],
        intentIdentifiers: [], options: [])

    private static var fixedCategories: Set<UNNotificationCategory> { [permissionCategory, destructiveCategory, dismissableCategory] }

    /// The "Play a sound" setting, off while JoinerCode is muted (`SoundMute`).
    nonisolated static var playsSound: Bool {
        let d = UserDefaults.standard
        return !d.bool(forKey: SoundMute.defaultsKey) && (d.object(forKey: "notifySound") as? Bool ?? true)
    }

    /// Sets up actions and the delegate; `ask` also asks macOS for permission. Not on a first run: the
    /// prompt would land on top of onboarding, so `OnboardingHost` asks once it is done.
    func requestAuthorization(ask: Bool = true) {
        guard let center else { return }
        center.delegate = self
        center.setNotificationCategories(Self.fixedCategories)
        if ask { center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in } }
    }

    /// The banner's text for a permission: what it does, why, and the command itself.
    nonisolated static func permissionBody(_ a: Attention) -> String {
        let s = AttentionSummary(a)
        let subject: String? = switch s.body {
        case .command(let c): c
        case .file(let path, _): path
        case .text(let t): t
        }
        let parts = [AttentionCard.headline(a, s), a.request?.reason, subject].compactMap { $0 }
        var seen = Set<String>()
        return parts.filter { seen.insert($0).inserted }.joined(separator: "\n")
    }

    func postAttention(_ a: Attention, session: Session?, project: Project?, dismissable: Bool = false) {
        guard let center, UserDefaults.standard.object(forKey: "notifyAttention") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        let place = [project?.name, session?.title].compactMap { $0 }.joined(separator: " · ")
        content.title = place.isEmpty ? "Agent needs you" : place
        // Says which kind of banner this is before the body does; finished agents read "Finished".
        content.subtitle = a.kind == .error ? "Stopped on an error" : place.isEmpty ? "" : "Needs you"
        content.threadIdentifier = session?.id ?? a.sessionID
        content.userInfo = ["attentionID": a.id, "sessionID": a.sessionID]
        if Self.playsSound { content.sound = .default }
        switch a.kind {
        case .permission:
            content.body = Self.permissionBody(a)
            content.categoryIdentifier = a.request?.destructive == true ? "permission.destructive" : "permission"
        case .question:
            content.body = a.title
            content.categoryIdentifier = registerQuestionCategory(a, dismissable: dismissable)
        default:
            content.body = [a.title, a.detail].compactMap { $0 }.joined(separator: ": ")
            if dismissable { content.categoryIdentifier = "dismissable" }
        }
        center.add(UNNotificationRequest(identifier: a.id, content: content, trigger: nil))
    }

    func postDone(session: Session, project: Project?) {
        guard let center, UserDefaults.standard.object(forKey: "notifyDone") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = [project?.name, session.title].compactMap { $0 }.joined(separator: " · ")
        content.subtitle = "Finished"
        // Quiet on purpose: only an agent waiting on you makes a sound.
        content.body = session.lastMessage ?? "Your turn."
        content.threadIdentifier = session.id
        content.userInfo = ["sessionID": session.id]
        center.add(UNNotificationRequest(identifier: "done-\(session.id)", content: content, trigger: nil))
    }

    /// A remote build failed, or a long one finished (see `RemoteJobNotices`). Follows the "notifyDone"
    /// setting; a failure plays the sound.
    func postRemoteJob(_ n: RemoteJobNotice) {
        guard let center, UserDefaults.standard.object(forKey: "notifyDone") as? Bool ?? true else { return }
        let content = UNMutableNotificationContent()
        content.title = n.title
        content.subtitle = n.subtitle
        content.body = n.body
        content.threadIdentifier = "remote-jobs"
        var info: [String: String] = ["remoteJobID": n.jobID]
        if let s = n.sessionID { info["sessionID"] = s }
        content.userInfo = info
        if n.failed, Self.playsSound { content.sound = .default }
        center.add(UNNotificationRequest(identifier: "remote-\(n.jobID)", content: content, trigger: nil))
    }

    func clear(_ attentionID: AttentionID) {
        center?.removeDeliveredNotifications(withIdentifiers: [attentionID])
    }

    /// The label last set; the store changes often and the dock tile is only touched when this moves.
    private var badgeLabel: String??

    func setBadge(_ count: Int) {
        let label = count > 0 ? String(count) : nil
        guard badgeLabel != .some(label), let app = NSApp else { return }
        badgeLabel = .some(label)
        app.dockTile.badgeLabel = label
    }

    /// Action titles are fixed per category, so questions get a category per attention item.
    private func registerQuestionCategory(_ a: Attention, dismissable: Bool) -> String {
        let id = "question.\(a.id)"
        var actions = a.options.prefix(3).enumerated().map { i, o in
            UNNotificationAction(identifier: "opt\(i)", title: o.label, options: [])
        }
        if a.acceptsText || a.options.isEmpty {
            actions.append(UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                                         textInputButtonTitle: "Send", textInputPlaceholder: "Answer"))
        }
        if dismissable { actions.append(UNNotificationAction(identifier: "dismiss", title: "Dismiss", options: [])) }
        dynamicCategories[id] = UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: [], options: [])
        dynamicOrder.append(id)
        if dynamicOrder.count > 30 { dynamicCategories.removeValue(forKey: dynamicOrder.removeFirst()) }
        center?.setNotificationCategories(Set(dynamicCategories.values).union(Self.fixedCategories))
        return id
    }
}

extension NotificationManager: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        NotificationManager.playsSound ? [.banner, .sound, .list] : [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let attentionID = info["attentionID"] as? String ?? ""
        let sessionID = info["sessionID"] as? String
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let id = response.actionIdentifier
        let action: NotificationResponse.Action
        switch id {
        case "allow": action = .allow
        case "deny": action = .deny
        case "reply": action = .reply(text ?? "")
        case "dismiss": action = .dismiss
        case _ where id.hasPrefix("opt"): action = .option(Int(id.dropFirst(3)) ?? 0)
        default: action = .open
        }
        let r = NotificationResponse(attentionID: attentionID, sessionID: sessionID, action: action,
                                     remoteJobID: info["remoteJobID"] as? String)
        await MainActor.run { self.onResponse?(r) }
    }
}
