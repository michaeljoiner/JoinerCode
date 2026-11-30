import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerHarness

/// Maps JoinerHarness status outcomes onto the daemon's own outcome type.
public enum OutcomeMapper {
    public static func daemonOutcome(_ o: JoinerHarness.HookOutcome) -> JoinerDaemonKit.HookOutcome {
        var d = JoinerDaemonKit.HookOutcome(newState: o.newState, attention: o.attention,
                                            resolvesAttention: o.resolvesAttention, lastMessage: o.lastMessage,
                                            heavyCommand: o.heavyCommand, usage: o.usage, conversationID: o.conversationID)
        d.subagents = o.subagents
        return d
    }
}

/// `HookInterpreter` backed by `HookParser`. Status line events carry the account's usage windows.
public struct HarnessHookInterpreter: HookInterpreter {
    public init() {}

    public func interpret(harnessID: HarnessID, event: String, payload: Data, session: Session) -> JoinerDaemonKit.HookOutcome {
        OutcomeMapper.daemonOutcome(HookParser.parse(harnessID: harnessID, event: event, payload: payload, session: session))
    }
}
