import Testing
@testable import JoinerMacUI

/// `LoginItems.restartDaemon` reloads the launchd job when it still runs joinerd from another path
/// (the link older builds had at Contents/Helpers/joinerd), so the daemon always runs from its helper
/// app and macOS keeps one permission row for it.
struct LoginItemsTests {
    @Test func readsTheLoadedProgram() {
        let out = """
        gui/501/com.joinercode.joinerd = {
        \tactive count = 1
        \tpath = /Users/me/Library/LaunchAgents/com.joinercode.joinerd.plist
        \tprogram = /Apps/JoinerCode.app/Contents/Helpers/joinerd
        \targuments = {
        \t\t/Apps/JoinerCode.app/Contents/Helpers/joinerd
        \t}
        }
        """
        #expect(LoginItems.programLine(in: out) == "/Apps/JoinerCode.app/Contents/Helpers/joinerd")
        #expect(LoginItems.programLine(in: "gui/501/x = {\n}") == nil)
    }

    @Test func plistNamesTheGivenDaemon() {
        let p = LoginItems.agentPlist(daemonPath: "/A.app/Contents/Helpers/JoinerCode Agents.app/Contents/MacOS/joinerd", logPath: "/tmp/j.log")
        #expect(p["ProgramArguments"] as? [String] == ["/A.app/Contents/Helpers/JoinerCode Agents.app/Contents/MacOS/joinerd"])
    }
}
