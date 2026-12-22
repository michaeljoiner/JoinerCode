import Foundation
import JoinerProtocol

/// `joiner remote …`: build Macs from the shell. `run` goes through the daemon (`remote_run`), which
/// writes the job's output to two files the CLI follows live; `ls` and `test` ask the daemon
/// (`build_hosts`); `add`, `rm`, `enable` and `disable` edit `build-hosts.json` directly, like Settings.
public enum RemoteCLI {
    public typealias CLIError = SimCLI.CLIError

    public static let usage = """
    usage: joiner remote run [--host NAME] [--pull PATH]... [--timeout SEC] -- <command...>
           joiner remote ls [--refresh]
           joiner remote test [NAME]
           joiner remote add NAME HOST [--user USER] [--key PATH] [--port N] [--root DIR]
           joiner remote rm NAME
           joiner remote enable|disable NAME
           joiner remote move SESSION HOST [--now]
           joiner remote moves
           joiner remote resume|confirm|cancel MOVE
      run: one argument after -- is a shell line ('swift build && swift test');
           several are run exactly as given (swift test --filter Foo).
           Without --host it takes the fastest free computer, and moves if another frees up first.
      move: stops a Claude agent here and copies its project, uncommitted work and conversation to
           HOST. resume opens it there. The agent here is kept; cancel takes the copy back out.
    """

    public enum Action: Sendable, Equatable {
        /// A `remote_run` call; the CLI adds cwd and the output files.
        case run(arguments: [String: JSONValue])
        case list(refresh: Bool)
        case test(host: String?)
        case add(BuildHost)
        case remove(String)
        case setEnabled(String, Bool)
        /// An `agent_move` call. `opens` runs the returned command (an interactive ssh) in this terminal.
        case move(arguments: [String: JSONValue], opens: Bool)
    }

    public static func parse(_ args: [String]) -> Result<Action, CLIError> {
        guard let verb = args.first else { return .failure(CLIError(usage)) }
        let rest = Array(args.dropFirst())
        switch verb {
        case "run": return parseRun(rest)
        case "ls", "list":
            guard rest.allSatisfy({ $0 == "--refresh" }) else { return .failure(CLIError(usage)) }
            return .success(.list(refresh: rest.contains("--refresh")))
        case "test":
            guard rest.count <= 1, !(rest.first ?? "").hasPrefix("-") else { return .failure(CLIError(usage)) }
            return .success(.test(host: rest.first))
        case "add": return parseAdd(rest)
        case "rm", "remove":
            guard rest.count == 1 else { return .failure(CLIError("usage: joiner remote rm NAME")) }
            return .success(.remove(rest[0]))
        case "enable", "disable":
            guard rest.count == 1 else { return .failure(CLIError("usage: joiner remote \(verb) NAME")) }
            return .success(.setEnabled(rest[0], verb == "enable"))
        case "move":
            let words = rest.filter { $0 != "--now" }
            guard words.count == 2, !words.contains(where: { $0.hasPrefix("-") }) else { return .failure(CLIError("usage: joiner remote move SESSION HOST [--now]")) }
            var o: [String: JSONValue] = ["action": .string("move"), "session": .string(words[0]), "host": .string(words[1])]
            if words.count < rest.count { o["now"] = .bool(true) }
            return .success(.move(arguments: o, opens: false))
        case "moves":
            guard rest.isEmpty else { return .failure(CLIError(usage)) }
            return .success(.move(arguments: ["action": .string("list")], opens: false))
        case "resume", "confirm", "cancel":
            guard rest.count == 1, !rest[0].hasPrefix("-") else { return .failure(CLIError("usage: joiner remote \(verb) MOVE")) }
            return .success(.move(arguments: ["action": .string(verb), "move": .string(rest[0])], opens: verb == "resume"))
        default:
            return .failure(CLIError(usage))
        }
    }

    static func parseRun(_ args: [String]) -> Result<Action, CLIError> {
        guard let dash = args.firstIndex(of: "--") else {
            return .failure(CLIError("joiner remote run: put the command after --\n" + usage))
        }
        let command = Array(args[(dash + 1)...])
        guard let first = command.first, !first.isEmpty else { return .failure(CLIError("joiner remote run: no command after --")) }
        var o: [String: JSONValue] = [:]
        var pulls: [JSONValue] = []
        let opts = Array(args[..<dash])
        var i = 0
        while i < opts.count {
            let a = opts[i]
            func value() -> String? { i + 1 < opts.count ? opts[i + 1] : nil }
            switch a {
            case "--host":
                guard let v = value(), !v.hasPrefix("-") else { return .failure(CLIError("--host takes a build Mac name")) }
                o["host"] = .string(v); i += 2
            case "--pull":
                guard let v = value() else { return .failure(CLIError("--pull takes a path")) }
                pulls.append(.string(v)); i += 2
            case "--timeout":
                guard let v = value(), let n = Int(v), n > 0 else { return .failure(CLIError("--timeout takes seconds")) }
                o["timeoutSeconds"] = .double(Double(n)); i += 2
            default:
                return .failure(CLIError("joiner remote run: unknown option \(a)\n" + usage))
            }
        }
        if !pulls.isEmpty { o["pull"] = .array(pulls) }
        if command.count == 1 { o["command"] = .string(first) } else { o["argv"] = .array(command.map(JSONValue.string)) }
        return .success(.run(arguments: o))
    }

    static func parseAdd(_ args: [String]) -> Result<Action, CLIError> {
        let addUsage = "usage: joiner remote add NAME HOST [--user USER] [--key PATH] [--port N] [--root DIR]"
        var positional: [String] = []
        var user: String?, key: String?, port: Int?, root: String?
        var i = 0
        while i < args.count {
            let a = args[i]
            let v: String? = i + 1 < args.count ? args[i + 1] : nil
            switch a {
            case "--user": guard let v else { return .failure(CLIError(addUsage)) }; user = v; i += 2
            case "--key": guard let v else { return .failure(CLIError(addUsage)) }; key = v; i += 2
            case "--root": guard let v else { return .failure(CLIError(addUsage)) }; root = v; i += 2
            case "--port":
                guard let v, let n = Int(v) else { return .failure(CLIError("--port takes a number")) }
                port = n; i += 2
            default:
                guard !a.hasPrefix("-") else { return .failure(CLIError("unknown option \(a)\n" + addUsage)) }
                positional.append(a); i += 1
            }
        }
        guard positional.count == 2 else { return .failure(CLIError(addUsage)) }
        var host = positional[1], parsedUser = user
        // user@host works too.
        if let at = host.firstIndex(of: "@"), parsedUser == nil {
            parsedUser = String(host[..<at]); host = String(host[host.index(after: at)...])
        }
        let h = BuildHost(name: positional[0], hostname: host, user: parsedUser, keyPath: key, port: port, remoteRoot: root)
        if let problem = h.validationProblem { return .failure(CLIError(problem)) }
        return .success(.add(h))
    }

    /// The exit code a `remote_run` result carries (structured `exitCode`, else the "exit N" first line).
    public static func exitCode(structured: JSONValue?, text: String) -> Int32? {
        if let n = structured?["exitCode"]?.doubleValue { return Int32(n) }
        guard text.hasPrefix("exit ") else { return nil }
        return Int32(text.dropFirst(5).prefix { $0.isNumber || $0 == "-" })
    }
}
