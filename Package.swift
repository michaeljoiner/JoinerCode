// swift-tools-version: 6.2
import PackageDescription

// Portable targets (JoinerProtocol, JoinerCore) must build for iOS and watchOS too:
// no AppKit, no Process, no POSIX PTY APIs in them. Everything else is macOS only.
let package = Package(
    name: "JoinerCode",
    platforms: [.macOS("26.0"), .iOS("26.0"), .watchOS("26.0")],
    products: [
        .library(name: "JoinerProtocol", targets: ["JoinerProtocol"]),
        .library(name: "JoinerCore", targets: ["JoinerCore"]),
        .library(name: "JoinerRemoteKit", targets: ["JoinerRemoteKit"]),
        .library(name: "JoinerMacUI", targets: ["JoinerMacUI"]),
        .library(name: "JoinerVoice", targets: ["JoinerVoice"]),
        .executable(name: "joinerd", targets: ["joinerd"]),
        .executable(name: "joiner", targets: ["joiner"]),
    ],
    dependencies: [
        // Ghostty engine: a local copy of libghostty-spm's Swift wrapper over an engine we build from a
        // tagged upstream release (scripts/build-ghosttykit.sh; scripts/update-ghostty.sh moves it).
        .package(path: "Vendor/libghostty-spm"),
    ],
    targets: [
        // Wire types shared by the daemon, the Mac app and every companion app.
        .target(name: "JoinerProtocol"),
        // Client-side state store and transport abstractions. Portable.
        .target(name: "JoinerCore", dependencies: ["JoinerProtocol"]),
        // Secure channel, framing, pairing and RemoteTransport for the iPhone app. Portable.
        .target(name: "JoinerRemoteKit", dependencies: ["JoinerProtocol", "JoinerCore"]),
        // On-device dictation (SpeechAnalyzer) for the Mac and iPhone apps. macOS and iOS only.
        .target(name: "JoinerVoice"),

        // macOS only.
        // Child processes with a process group, group-wide timeout kill and output caps. Everything that
        // shells out goes through this.
        .target(name: "JoinerProcess"),
        .target(name: "JoinerSystem", dependencies: ["JoinerProtocol", "JoinerProcess"]),
        .target(name: "JoinerHarness", dependencies: ["JoinerProtocol", "JoinerProcess"]),
        .target(name: "JoinerAppDev", dependencies: ["JoinerProtocol", "JoinerProcess"]),
        .target(name: "JoinerMCP", dependencies: ["JoinerProtocol"]),
        // v2: git worktrees, diffs, GitHub PR/CI via gh, instruction-file resolver and linter.
        .target(name: "JoinerWorkspace", dependencies: ["JoinerProtocol", "JoinerProcess"]),
        // v2: Chrome DevTools Protocol engine (headless Chrome over a pipe, contexts per agent, screencast).
        .target(name: "JoinerBrowser", dependencies: ["JoinerProtocol"]),
        // Integration wires JoinerSystem/Harness/AppDev/MCP into the daemon later; until then
        // DaemonKit defines its own protocols so every workstream builds independently.
        // GhosttyVt: upstream's signed libghostty-vt, behind the ScreenModel protocol (GhosttyVTScreen.swift).
        .target(name: "JoinerDaemonKit", dependencies: ["JoinerProtocol", "JoinerCore", "JoinerProcess", "GhosttyVt"]),
        .target(
            name: "JoinerTerminal",
            dependencies: [
                "JoinerProtocol",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "GhosttyKit", package: "libghostty-spm"),
            ]
        ),
        .target(
            name: "JoinerMacUI",
            dependencies: ["JoinerProtocol", "JoinerCore", "JoinerTerminal", "JoinerBrowser", "JoinerProcess", "JoinerVoice"]
        ),
        // Debug harness for JoinerTerminal memory measurements. Not a product.
        .executableTarget(name: "JoinerTerminalProbe", dependencies: ["JoinerTerminal", "JoinerProtocol"]),
        // Adapters that wire JoinerSystem/Harness/AppDev/MCP into the daemon's protocols.
        .target(
            name: "JoinerIntegration",
            dependencies: ["JoinerProtocol", "JoinerCore", "JoinerDaemonKit", "JoinerSystem", "JoinerHarness",
                           "JoinerAppDev", "JoinerMCP", "JoinerWorkspace", "JoinerBrowser", "JoinerProcess"]
        ),
        // Remote gateway for paired phones: listener, device table, allow list, push. macOS only.
        .target(
            name: "JoinerGateway",
            dependencies: ["JoinerProtocol", "JoinerCore", "JoinerRemoteKit", "JoinerDaemonKit", "CTailscale"],
            linkerSettings: [
                .linkedFramework("CoreFoundation"), .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"), .linkedLibrary("resolv"),
            ]
        ),
        // Static libtailscale for the Mac daemon's own tailnet node (scripts/build-tailscalekit.sh).
        // libghostty-vt from the ghostty-org/ghostty tip release (scripts/fetch-ghostty-vt.sh; PIN has the commit).
        .binaryTarget(name: "GhosttyVt", path: "Vendor/GhosttyVt/ghostty-vt.xcframework"),
        .binaryTarget(name: "CTailscale", path: "Vendor/CTailscale.xcframework"),
        .executableTarget(name: "joinerd", dependencies: ["JoinerDaemonKit", "JoinerIntegration", "JoinerSystem", "JoinerHarness", "JoinerGateway"]),
        .executableTarget(name: "joiner", dependencies: ["JoinerProtocol", "JoinerCore", "JoinerMCP"]),

        .testTarget(name: "JoinerProtocolTests", dependencies: ["JoinerProtocol", "JoinerCore"]),
        .testTarget(name: "JoinerRemoteKitTests", dependencies: ["JoinerRemoteKit", "JoinerProtocol"]),
        .testTarget(name: "JoinerGatewayTests", dependencies: ["JoinerGateway", "JoinerRemoteKit", "JoinerDaemonKit", "JoinerProtocol", "JoinerCore"]),
        .testTarget(name: "JoinerProcessTests", dependencies: ["JoinerProcess"]),
        .testTarget(name: "JoinerSystemTests", dependencies: ["JoinerSystem"]),
        .testTarget(name: "JoinerHarnessTests", dependencies: ["JoinerHarness"]),
        .testTarget(name: "JoinerAppDevTests", dependencies: ["JoinerAppDev"]),
        .testTarget(name: "JoinerDaemonKitTests", dependencies: ["JoinerDaemonKit"]),
        .testTarget(name: "JoinerMCPTests", dependencies: ["JoinerMCP"]),
        .testTarget(name: "JoinerWorkspaceTests", dependencies: ["JoinerWorkspace"]),
        .testTarget(name: "JoinerBrowserTests", dependencies: ["JoinerBrowser"]),
        .testTarget(name: "JoinerTerminalTests", dependencies: ["JoinerTerminal"]),
        .testTarget(name: "JoinerMacUITests", dependencies: ["JoinerMacUI"]),
        .testTarget(name: "JoinerVoiceTests", dependencies: ["JoinerVoice"]),
        .testTarget(
            name: "JoinerIntegrationTests",
            dependencies: ["JoinerIntegration", "JoinerDaemonKit", "JoinerSystem", "JoinerHarness", "JoinerProtocol", "JoinerCore", "JoinerBrowser"]
        ),
    ]
)
