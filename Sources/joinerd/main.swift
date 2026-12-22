import Foundation
import JoinerProtocol
import JoinerDaemonKit
import JoinerSystem
import JoinerHarness
import JoinerIntegration
import JoinerGateway

// joinerd [--foreground] [--socket <path>]
// SIGTERM stops the daemon and leaves its agents running for the next one (TerminalVault.swift); SIGINT (^C,
// `joiner stop-all`) ends the agents too.
// `--socket` moves the socket, state file and harness support dir next to each other (smoke tests).
let argv = CommandLine.arguments
let foreground = argv.contains("--foreground")
func flag(_ name: String) -> String? {
    guard let i = argv.firstIndex(of: name), i + 1 < argv.count else { return nil }
    return argv[i + 1]
}

var configuration = Daemon.Configuration()
configuration.terminalFirst = ProcessInfo.processInfo.environment["JOINER_LEGACY_CHAT"] != "1"
configuration.resumeInterrupted = true
configuration.autoTitle = true
var supportRoot = HarnessPaths.default.supportRoot
if let sock = flag("--socket") {
    let url = URL(fileURLWithPath: sock)
    let dir = url.deletingLastPathComponent()
    configuration.socketURL = url
    configuration.stateURL = dir.appending(path: "state.json")
    supportRoot = dir
}
let logURL = flag("--socket").map { URL(fileURLWithPath: $0).deletingLastPathComponent().appending(path: "joinerd.log") }
    ?? DaemonLogger.defaultLogURL()
let logger = DaemonLogger(fileURL: logURL, mirrorToStderr: foreground)
configuration.logger = logger
if !foreground { DaemonLogger.trimStderrFile(logURL.deletingPathExtension().appendingPathExtension("stderr.log")) }

// Adapters: JoinerHarness (launch, hooks, versions), JoinerSystem (admission control).
let handle = DaemonHandle()
let registry = HarnessRegistry(paths: HarnessPaths(supportRoot: supportRoot))
// The hook fast path's per-session files sit in the session folders the registry writes settings into.
configuration.hookFilesDirectory = registry.paths.sessionsDir
let monitor = ResourceMonitor()
let admission = AdmissionController(monitor: monitor)
let governor = SystemGovernor(admission: admission, monitor: monitor)
let catalog = RegistryHarnessCatalog(registry: registry, daemon: handle)
// Hooks, the status line and the MCP bridge call the daemon's own copy of `joiner`, not the app bundle's,
// so deleting or rebuilding the bundle never leaves sessions with hooks that point at a missing file.
let cliInstaller = JoinerCLIInstaller(source: Daemon.Configuration.defaultCTTYHelper(),
                                      binDir: JoinerCLIInstaller.defaultBinDir(supportRoot: supportRoot))
if let installed = cliInstaller.refresh(log: { logger.log($0) }) { configuration.cttyHelperPath = installed }
if ProcessInfo.processInfo.environment["JOINER_KEEP_TERMINALS"] != "0" { configuration.terminalKeeperPath = configuration.cttyHelperPath }
let launcher = HarnessSessionLauncher(registry: registry, daemon: handle, cliInstaller: cliInstaller,
                                      log: { logger.log($0) })

// Device leases survive a restart, so the restarted daemon still knows which agent booted which device.
let tools: any ToolRouter = ToolRouterFactory.make(admission: admission, monitor: monitor,
                                                   devicesStateURL: supportRoot.appending(path: "devices.json")) { id in
    id.flatMap { handle.sessionDirectory($0) }
}

// Remote gateway for paired phones. Cheap to build; it listens only once a phone is paired or an offer is made.
var gatewayConfig = GatewayConfiguration()
gatewayConfig.daemonSocket = configuration.socketURL
gatewayConfig.log = { logger.log($0) }
if flag("--socket") != nil { gatewayConfig.directory = supportRoot.appending(path: "remote") }
let gateway = Gateway(configuration: gatewayConfig)

// Daemon-level problems (a state file that can't be read) reach the owner as a macOS notification.
configuration.notifyOwner = { title, body in Daemon.postSystemNotification(title: title, body: body) }
// The Mac app closing ends its live device views, so the idle sweep may reclaim those devices again.
configuration.macAppDisconnected = { Task { await admission.clearDeviceViewers() } }

let daemon = Daemon(launcher: launcher, hooks: HarnessHookInterpreter(), governor: governor,
                    tools: tools, harnesses: catalog, workspace: DaemonHandle.makeWorkspace(), browser: BrowserScreencastAdapter(), remote: gateway, configuration: configuration)
handle.bind(daemon)
// Agents read who holds the build slot by name ("kernel (atlas)"), not by session id.
Task { await admission.setSessionNamer { id in daemon.sessionLabel(id) } }
// Build slot grants, waits and run times, so slot throughput can be read from the log.
Task { await admission.setEventLog { logger.log($0) } }
// How long past builds took, per sort of command, so wait estimates survive a restart.
Task { await admission.restoreRunTimes(from: supportRoot.appending(path: "slot-times.json")) }
// When the disk floor holds the queue: stale DerivedData and old phone uploads go first.
Task { await admission.setDiskRelief { await Task.detached(priority: .utility) { DiskRelief.run(attachments: AttachmentFolder.url) }.value } }

do {
    try daemon.start()
} catch DaemonError.alreadyRunning {
    // Another joinerd owns the socket (the app started one before launchd did). A clean exit keeps
    // launchd's KeepAlive from retrying.
    logger.log("joinerd: another daemon is already running, exiting")
    exit(0)
} catch {
    logger.log("joinerd failed to start: \(error)")
    try? FileHandle.standardError.write(contentsOf: Data("joinerd: \(error)\n".utf8))
    exit(1)
}

// Origin approvals for agents' browsers, and dev servers a previous daemon left behind.
handle.startBrowserServices()

Task {
    await gateway.bind { daemon.publishRemote($0) }
    await gateway.start()
}

// Versions now, update checks now and every 24 hours.
catalog.startPeriodicChecks { handle.publishHarnesses($0) }
// A self-updating CLI swapping its binary: mark agents still on the old version right away.
let updateWatcher = HarnessUpdateWatcher(registry: registry) { handle.publishHarnesses($0) }
updateWatcher.start()

var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        // The backstop goes first and off the main queue: stop() runs on this queue, so a stop that
        // hangs would otherwise keep the backstop from ever firing.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { exit(0) }
        Task { await gateway.stop() }
        daemon.stop(endingAgents: sig == SIGINT)
        // Dev servers and headless Chrome are child processes: stop them, but never hang on exit.
        Task { await DaemonShutdown.stopHelpers(); exit(0) }
    }
    src.resume()
    signalSources.append(src)
}
dispatchMain()
