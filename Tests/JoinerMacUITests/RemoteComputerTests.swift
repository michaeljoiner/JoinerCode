import Testing
import Foundation
@testable import JoinerMacUI

@Suite struct RemoteComputerTests {
    @Test func idsAreShortFileNameSafeAndUnique() {
        #expect(RemoteComputer.makeID(for: "Mac mini", taken: []) == "macmini")
        #expect(RemoteComputer.makeID(for: "Mac mini", taken: ["macmini"]) == "macmini2")
        #expect(RemoteComputer.makeID(for: "Local", taken: []) == "computer")
        #expect(RemoteComputer.makeID(for: "Sam’s MacBook Air 15-inch", taken: []).count <= 16)
    }

    @Test func hostsThatReadAsSSHOptionsAreRefused() {
        var c = RemoteComputer(id: "m", name: "M", hostname: "-oProxyCommand=x")
        #expect(c.problem != nil)
        c.hostname = "mini.local"
        #expect(c.problem == nil)
        c.user = "-l"
        #expect(c.problem != nil)
    }

    @Test func sshComplaintsBecomeActionableLines() {
        #expect(RemoteLink.explain("user@mini: Permission denied (publickey).", exitCode: 255, name: "Mac mini").contains("key"))
        #expect(RemoteLink.explain("ssh: connect to host mini port 22: Connection refused", exitCode: 255, name: "Mac mini").contains("Remote Login"))
        #expect(RemoteLink.explain("ssh: connect to host mini.local port 22: No route to host", exitCode: 255, name: "Mac mini").contains("Local Network"))
    }

    @Test func socketPathFitsTheUnixLimit() {
        let c = RemoteComputer(id: RemoteComputer.makeID(for: "Sam’s MacBook Air 15-inch", taken: []), name: "x", hostname: "h")
        #expect(RemoteLink.socketURL(for: c).path.utf8.count < 104)
    }
}
