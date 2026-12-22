import Testing
@testable import JoinerDaemonKit
import JoinerProtocol

/// joinerd lives in its own helper app (`Contents/Helpers/JoinerCode Agents.app`) so macOS files its permissions
/// under one bundle id. These pin the paths that follow from that layout.
struct HelperAppTests {
    @Test func grantPathIsTheHelperApp() {
        let exe = "/Apps/JoinerCode.app/Contents/Helpers/JoinerCode Agents.app/Contents/MacOS/joinerd"
        #expect(DaemonAccess(fullDiskAccess: false, executablePath: exe).grantPath == "/Apps/JoinerCode.app/Contents/Helpers/JoinerCode Agents.app")
        // Older builds and SwiftPM runs: the binary itself.
        #expect(DaemonAccess(fullDiskAccess: false, executablePath: "/Apps/JoinerCode.app/Contents/Helpers/joinerd").grantPath
                == "/Apps/JoinerCode.app/Contents/Helpers/joinerd")
        #expect(DaemonAccess(fullDiskAccess: false, executablePath: "/repo/.build/release/joinerd").grantPath == "/repo/.build/release/joinerd")
    }

    @Test func cliIsFoundBesideTheHelperApp() {
        let c = Daemon.Configuration.cliCandidates(besideDaemon: "/A.app/Contents/Helpers/JoinerCode Agents.app/Contents/MacOS/joinerd")
        #expect(c == ["/A.app/Contents/Helpers/JoinerCode Agents.app/Contents/MacOS/joiner", "/A.app/Contents/Helpers/joiner"])
        #expect(Daemon.Configuration.cliCandidates(besideDaemon: "/A.app/Contents/Helpers/joinerd") == ["/A.app/Contents/Helpers/joiner"])
    }
}
