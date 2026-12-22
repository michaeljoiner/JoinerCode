import Foundation
import CryptoKit
import UserNotifications
import JoinerProtocol
import JoinerRemoteKit

/// Opens the encrypted push payload with the right computer's push key, so Apple only ever sees "An
/// agent needs you". The push names its computer in the clear (`"c"`); a push from an older
/// computer doesn't, and then each stored key is tried. Fills in the real title, body, project thread and category, plus the fields
/// the app needs to act on the notification (attention id and version, option ids, risk). If the
/// payload can't be opened the generic text is delivered unchanged.
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let list = Self.pairedComputers()
        let candidates = list.pushCandidates(computerID: PairedComputerList.pushComputerID(request.content.userInfo))
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent,
              let (computer, push) = candidates.lazy.compactMap({ c in
                  RemotePush.open(request.content.userInfo, pushKey: c.mac.pushKey).map { (c, $0) }
              }).first else {
            contentHandler(request.content)
            return
        }
        let mac = computer.mac
        content.title = push.title
        content.body = push.body
        // With two or more computers, say which one is asking.
        if list.count > 1 { content.subtitle = computer.name }
        content.categoryIdentifier = push.category
        content.sound = computer.notifications ? Self.sound(for: push.category) : nil
        // The next part of a question already announced replaces its text without a second alert.
        let update = (request.content.userInfo["aps"] as? [String: Any])?["interruption-level"] as? String == "passive"
            && push.category.hasPrefix("ATTENTION")
        if update { content.sound = nil }
        if !computer.notifications { content.interruptionLevel = .passive }
        if let thread = push.threadID { content.threadIdentifier = list.count > 1 ? "\(computer.id)/\(thread)" : thread }
        var info = content.userInfo
        info.removeValue(forKey: "e")
        info["computer"] = computer.id
        if let id = push.attentionID { info["attention"] = id }
        if let v = push.attentionVersion { info["version"] = v }
        if let s = push.sessionID { info["session"] = s }
        if let r = push.risk { info["risk"] = r.rawValue }
        if let p = push.proposalID { info["proposal"] = p }
        if push.category == "ATTENTION_PERMISSION" {
            // Only the option ids the computer marked as Allow and Deny. A missing one means no button for
            // it: the person opens the app instead of a guess answering the prompt.
            let picked = Self.answerOptions(request.content.userInfo, pushKey: mac.pushKey, push: push)
            if let allow = picked.allow { info["allow"] = allow }
            if let deny = picked.deny { info["deny"] = deny }
            content.categoryIdentifier = switch (picked.allow != nil, picked.deny != nil) {
            case (true, true): "ATTENTION_PERMISSION"
            case (true, false): "ATTENTION_PERMISSION_ALLOW"
            case (false, true): "ATTENTION_PERMISSION_DENY"
            case (false, false): "ATTENTION_PERMISSION_OPEN"
            }
        }
        info["summary"] = push.body
        content.userInfo = info
        Self.updateWidgets(for: push)
        contentHandler(content)
    }

    override func serviceExtensionTimeWillExpire() {}

    /// Keeps the widgets right while the app isn't running: a needs-you push adds to their count, a
    /// finished or failed one takes the agent off the running list.
    private static func updateWidgets(for push: PushContent) {
        switch push.category {
        case "ATTENTION_PERMISSION", "ATTENTION_QUESTION":
            guard let id = push.attentionID else { return }
            GlanceStore.patch { $0.noteNeedsYou(attentionID: id, sessionID: push.sessionID, title: push.title, line: push.body) }
        case "DONE", "ERROR":
            guard let sid = push.sessionID else { return }
            GlanceStore.patch { $0.noteFinished(sessionID: sid) }
        default:
            break
        }
    }

    /// The tone picked in the app's Settings for this kind of notification (App Group defaults;
    /// the app copied the file into the group's Library/Sounds under a fixed name).
    private static func sound(for category: String) -> UNNotificationSound? {
        let needsYou = category.hasPrefix("ATTENTION") || category.hasPrefix(PushContent.proposalCategory)
        let key = needsYou ? "sound.needsYou" : "sound.finished"
        let choice = UserDefaults(suiteName: GlanceStore.appGroup)?.string(forKey: key) ?? "default"
        switch choice {
        case "none": return nil
        case "default": return .default
        default: return UNNotificationSound(named: UNNotificationSoundName(needsYou ? "jc-needs-you.caf" : "jc-finished.caf"))
        }
    }

    /// The Allow and Deny option ids the Mac put in the payload, never guessed from labels. Read from
    /// the opened JSON so it works whether the Mac sends the ids themselves (`allowOptionID`,
    /// `denyOptionID`) or a `role` per option; roles go through `Attention.allowOption` and
    /// `denyOption`, the same helpers the Mac and the app use. Neither present: both nil.
    private static func answerOptions(_ userInfo: [AnyHashable: Any], pushKey: Data,
                                      push: PushContent) -> (allow: String?, deny: String?) {
        guard let raw = openedJSON(userInfo, pushKey: pushKey) else { return (nil, nil) }
        let known = Set(push.options.map(\.id))
        func id(_ keys: [String]) -> String? {
            keys.lazy.compactMap { raw[$0] as? String }.first { known.contains($0) }
        }
        let allowID = id(["allowOptionID", "allowOption"])
        let denyID = id(["denyOptionID", "denyOption"])
        if allowID != nil || denyID != nil { return (allowID, denyID) }

        var roles: [String: AttentionOptionRole] = [:]
        for o in (raw["options"] as? [[String: Any]]) ?? [] {
            guard let oid = o["id"] as? String, let role = o["role"] as? String else { continue }
            roles[oid] = AttentionOptionRole(rawValue: role) ?? .other
        }
        guard !roles.isEmpty else { return (nil, nil) }
        let attention = Attention(sessionID: push.sessionID ?? "", kind: .permission, title: push.title,
                                  options: push.options.map {
                                      AttentionOption(id: $0.id, label: $0.label, keystrokes: "", role: roles[$0.id])
                                  })
        return (attention.allowOption?.id, attention.denyOption?.id)
    }

    /// The sealed "e" field as JSON (what `RemotePush.open` decodes, with any fields it doesn't know).
    private static func openedJSON(_ userInfo: [AnyHashable: Any], pushKey: Data) -> [String: Any]? {
        guard let b64 = userInfo["e"] as? String, let combined = Data(base64Encoded: b64), pushKey.count == 32,
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: pushKey)) else { return nil }
        return (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any]
    }

    /// The same list the app saves after pairing (App Group container). Before the app's first launch
    /// after an update, this reads the old single record.
    private static func pairedComputers() -> PairedComputerList {
        guard let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: GlanceStore.appGroup)
        else { return PairedComputerList() }
        return PairedComputerStore.load(in: base).list
    }
}
