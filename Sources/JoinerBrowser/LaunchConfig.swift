import Foundation

public struct LaunchConfiguration: Sendable, Equatable {
    public var name: String
    public var runtimeExecutable: String
    public var runtimeArgs: [String]
    public var port: Int
    public var cwd: String
    public var env: [String: String]
    public var autoPort: Bool
    public var url: String?
    public var detected: Bool

    public var displayCommand: String { ([runtimeExecutable] + runtimeArgs).joined(separator: " ") }
}

public enum LaunchConfigLoader {
    /// Removes // and /* */ comments and trailing commas without touching string contents.
    public static func stripJSONC(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        var inString = false
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if c == "\\", i + 1 < chars.count { out.append(chars[i + 1]); i += 2; continue }
                if c == "\"" { inString = false }
                i += 1
                continue
            }
            if c == "\"" { inString = true; out.append(c); i += 1; continue }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" { i += 1 }
                continue
            }
            if c == "/", i + 1 < chars.count, chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count, !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
                continue
            }
            out.append(c)
            i += 1
        }
        // Trailing commas: a comma followed only by whitespace and a closing bracket.
        let o = Array(out)
        var result = ""
        var j = 0
        var inStr = false
        while j < o.count {
            let c = o[j]
            if inStr {
                result.append(c)
                if c == "\\", j + 1 < o.count { result.append(o[j + 1]); j += 2; continue }
                if c == "\"" { inStr = false }
                j += 1
                continue
            }
            if c == "\"" { inStr = true }
            if c == "," {
                var k = j + 1
                while k < o.count, o[k].isWhitespace { k += 1 }
                if k < o.count, o[k] == "}" || o[k] == "]" { j += 1; continue }
            }
            result.append(c)
            j += 1
        }
        return result
    }

    /// Parses `.claude/launch.json` content. `workspace` replaces `${workspaceFolder}`.
    public static func parse(_ text: String, workspace: String) -> [LaunchConfiguration] {
        guard let data = stripJSONC(text).data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = root["configurations"] as? [[String: Any]] else { return [] }
        func sub(_ s: String) -> String { s.replacingOccurrences(of: "${workspaceFolder}", with: workspace) }
        var out: [LaunchConfiguration] = []
        for c in list {
            guard let exe = c["runtimeExecutable"] as? String, !exe.isEmpty else { continue }
            let name = (c["name"] as? String) ?? exe
            let port = (c["port"] as? NSNumber)?.intValue ?? 3000
            let cwd = (c["cwd"] as? String).map(sub) ?? workspace
            var env: [String: String] = [:]
            for (k, v) in (c["env"] as? [String: Any]) ?? [:] {
                if let s = v as? String { env[k] = sub(s) } else if let n = v as? NSNumber { env[k] = "\(n)" }
            }
            out.append(LaunchConfiguration(
                name: name, runtimeExecutable: sub(exe), runtimeArgs: ((c["runtimeArgs"] as? [Any]) ?? []).compactMap { ($0 as? String).map(sub) },
                port: port, cwd: cwd.hasPrefix("/") ? cwd : workspace + "/" + cwd, env: env,
                autoPort: (c["autoPort"] as? Bool) ?? false, url: (c["url"] as? String).map(sub), detected: false))
        }
        return out
    }

    /// Looks at package.json (dev or start script, framework, package manager from the lockfile).
    public static func detect(workspace: String, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                              read: (String) -> Data? = { FileManager.default.contents(atPath: $0) }) -> [LaunchConfiguration] {
        guard let data = read(workspace + "/package.json"),
              let pkg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
        let scripts = pkg["scripts"] as? [String: String] ?? [:]
        let deps = Set(((pkg["dependencies"] as? [String: Any]) ?? [:]).keys).union(((pkg["devDependencies"] as? [String: Any]) ?? [:]).keys)
        guard let script = ["dev", "start"].first(where: { scripts[$0] != nil }), let body = scripts[script] else { return [] }

        func uses(_ tool: String) -> Bool { body.contains(tool) || deps.contains(tool) }
        var port = 3000
        var portFlag = false
        if uses("vite") && !body.contains("next") { port = 5173; portFlag = true }
        else if uses("astro") { port = 4321; portFlag = true }
        else if uses("next") || uses("nuxt") || uses("remix") { port = 3000 }

        let manager: String
        if fileExists(workspace + "/pnpm-lock.yaml") { manager = "pnpm" }
        else if fileExists(workspace + "/yarn.lock") { manager = "yarn" }
        else if fileExists(workspace + "/bun.lockb") || fileExists(workspace + "/bun.lock") { manager = "bun" }
        else { manager = "npm" }
        var args: [String]
        switch manager {
        case "npm": args = ["run", script]
        case "bun": args = ["run", script]
        default: args = [script]
        }
        if portFlag { args += (manager == "yarn" || manager == "pnpm" || manager == "bun") ? ["--port", "\(port)"] : ["--", "--port", "\(port)"] }
        let name = (pkg["name"] as? String) ?? URL(fileURLWithPath: workspace).lastPathComponent
        return [LaunchConfiguration(name: name, runtimeExecutable: manager, runtimeArgs: args, port: port, cwd: workspace,
                                    env: ["PORT": "\(port)"], autoPort: true, url: nil, detected: true)]
    }

    public static func load(workspace: String) -> [LaunchConfiguration] {
        let path = workspace + "/.claude/launch.json"
        if let data = FileManager.default.contents(atPath: path), let text = String(data: data, encoding: .utf8) {
            let configs = parse(text, workspace: workspace)
            if !configs.isEmpty { return configs }
        }
        return detect(workspace: workspace)
    }

    /// First local URL printed by a dev server, for example `Local: http://localhost:5173/`.
    public static func localURL(inLog text: String) -> URL? { localURLs(inLog: text).first }

    /// Every local URL printed by a dev server, in order.
    public static func localURLs(inLog text: String) -> [URL] {
        guard let re = try? NSRegularExpression(pattern: #"https?://(?:localhost|127\.0\.0\.1|\[::1\]|0\.0\.0\.0):\d+[^\s\u001B]*"#) else { return [] }
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            URL(string: ns.substring(with: $0.range).replacingOccurrences(of: "0.0.0.0", with: "localhost"))
        }
    }

    /// The port the server says it listens on: the expected one when the log mentions it (another
    /// service's URL printed first is ignored), else the first local URL's port (the server moved).
    public static func loggedPort(inLog text: String, expected: Int) -> Int? {
        let ports = localURLs(inLog: text).compactMap(\.port)
        if ports.contains(expected) { return expected }
        return ports.first
    }
}
