import Foundation
import JoinerProtocol

/// Build Macs: other Macs on the LAN that run builds and tests over SSH when this Mac's build slot is busy.
/// The daemon answers these (JoinerAppDev `BuildHostService`); `joiner remote` is the shell form.
extension ToolCatalog {
    static let buildHosts: [ToolDefinition] = [
        makeTool("build_hosts", "List build Macs", .system,
             "Lists the build Macs (other Macs that run builds and tests over SSH when this Mac's build slot is busy) with their state: reachable, idle or running a job, Xcode version, free disk and memory, power and heat. Results are up to a minute old; refresh checks now.",
             [bool("refresh", "Check every build Mac now instead of using a recent result."),
              str("host", "Only this build Mac.")],
             .readOnlyTool, timeout: 60),
        makeTool("remote_run", "Run on a build Mac", .system,
             "Runs a build or test on a build Mac and waits for it: copies the project's git files to a mirror there, runs the command in the same subfolder (zsh -lc), returns the exit code and last lines of output. One job per build Mac at a time. A file git ignores that the build needs (a prebuilt .xcframework): add its path to .joiner/remote-sync and run again. Archives, signing, uploads, simulators and devices stay on this Mac; Gradle only goes to one with the Android SDK. Shell form with live output: \"$JOINER_CLI\" remote run [--pull PATH] -- '<command>'.",
             [str("command", "Shell command line to run, as you would type it here, such as swift test --filter Foo."),
              strs("argv", "Instead of command: the program and its arguments, run exactly as given."),
              strs("pull", "Paths relative to the project root to copy back to the same paths here after the run, such as build/MyApp.app or an .xcresult."),
              str("host", "Leave out: the fastest free one, moving if another frees up first. Name one only if the job needs that machine."),
              str("cwd", "Folder to run in, inside the project. Default: your working folder."),
              int("timeoutSeconds", "Stop the job after this many seconds. Default 7200, max 14400.")],
             .mutating, timeout: 7300),
        makeTool("remote_sims", "Simulators on other Macs", .system,
             "Lists iOS simulators on the owner's build Macs as <host>/<udid>. Pass that as udid to sim_boot, sim_install, sim_launch, sim_screenshot, ui_tree, ui_tap and the other screen tools to use one there when this Mac has no room.",
             [str("host", "Only this build Mac."), bool("bootedOnly", "Only the ones JoinerCode is running.")],
             .readOnlyTool, timeout: 60),
    ]
}
