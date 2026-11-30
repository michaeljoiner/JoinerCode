import SwiftUI
import AppKit
import JoinerProtocol

/// Settings › Harnesses › Xcode tools: whether Apple's headless Xcode MCP server is on. When it is,
/// Claude agents in Apple projects get Xcode's own tools (build, test, previews, Simulator) next to
/// JoinerCode's, and their builds take the shared build slot. Turning it on needs an administrator, so
/// this card shows the commands to run in Terminal instead of running them.
struct XcodeToolsCard: View {
    enum State: Equatable { case checking, unavailable, off, on(running: Bool) }
    @SwiftUI.State private var state = State.checking
    @SwiftUI.State private var copied = false

    /// Projects live here on this Mac; the folder grant covers everything under it.
    private var projectsFolder: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let websites = home + "/Websites"
        return FileManager.default.fileExists(atPath: websites) ? websites : home
    }

    private var commands: String {
        "sudo xcrun mcp-server enable\nsudo xcrun mcp-server allow-folder \(shellQuote(projectsFolder)) --always"
    }

    var body: some View {
        SettingsCard("Xcode tools", footer: footer) {
            SettingsRow(title: title, subtitle: subtitle) {
                Button("Check again") { Task { await check() } }.settingsButton()
            }
            if state == .off {
                VStack(alignment: .leading, spacing: 8) {
                    Text(commands).font(JC.mono(JC.Size.small)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: JC.Radius.row, style: .continuous))
                    Button(copied ? "Copied" : "Copy commands") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(commands, forType: .string)
                        copied = true
                    }
                    .settingsButton()
                }
            }
        }
        .task { await check() }
    }

    private var title: String {
        switch state {
        case .checking: "Checking Xcode"
        case .unavailable: "Needs Xcode 27 or later"
        case .off: "Off"
        case .on(let running): running ? "On, server running" : "On"
        }
    }

    private var subtitle: String {
        switch state {
        case .checking: ""
        case .unavailable: "The selected Xcode has no MCP server. Select Xcode 27 with xcode-select."
        case .off: "Run these in Terminal once, then start new agents."
        case .on: "New Claude agents in iOS and Mac projects get Xcode's tools."
        }
    }

    private var footer: String {
        "Xcode's MCP server lets agents build, test, render previews and drive the Simulator without the Xcode window. "
            + "The first time an agent opens a project, Xcode asks you to allow Claude Code; choose Always Allow. "
            + "Their builds wait for the shared build slot like any other build."
    }

    private func check() async {
        state = .checking
        state = await Task.detached { Self.probe() }.value
    }

    nonisolated static func probe() -> State {
        let dev = (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"))
            ?? "/Applications/Xcode.app/Contents/Developer"
        let exe = dev + "/usr/bin/mcp-server"
        guard FileManager.default.isExecutableFile(atPath: exe) else { return .unavailable }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = ["status"]
        p.environment = ["DEVELOPER_DIR": dev, "PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe; p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return .unavailable }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: killer)
        let out = String(decoding: (try? pipe.fileHandleForReading.readToEnd()) ?? Data(), as: UTF8.self).lowercased()
        p.waitUntilExit()
        killer.cancel()
        let lines = out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let enabled = lines.contains { $0.hasPrefix("permission:") && $0.contains("enabled") && !$0.contains("disabled") }
        guard enabled else { return .off }
        let running = lines.contains { $0.hasPrefix("mcp-server:") && !$0.contains("not running") }
        return .on(running: running)
    }

    private func shellQuote(_ s: String) -> String {
        s.allSatisfy { $0.isLetter || $0.isNumber || "/._-".contains($0) } ? s : "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
