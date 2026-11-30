import Foundation
import Testing
import JoinerProtocol

@Suite struct BuildHostsFileTests {
    @Test func roundTripsThroughTheFile() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "bhf-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = BuildHostsFile.url(supportRoot: dir)
        #expect(url.lastPathComponent == "build-hosts.json")
        #expect(BuildHostsFile.load(from: url).hosts.isEmpty)   // missing file: empty list

        var f = BuildHostsFile()
        f.upsert(BuildHost(name: "mini", hostname: "Sams-Mac-mini.local", user: "dev"))
        f.upsert(BuildHost(name: "studio", hostname: "192.168.0.20", keyPath: "~/.ssh/other", port: 2222, enabled: false, remoteRoot: "/Volumes/Fast/Builds"))
        try f.write(to: url)
        let back = BuildHostsFile.load(from: url)
        #expect(back == f)
        #expect(back.host(named: "MINI")?.resolvedKeyPath == BuildHost.defaultKeyPath)
        #expect(back.host(named: "mini")?.resolvedRemoteRoot == "~/JoinerBuilds")
        #expect(back.host(named: "studio")?.address == "192.168.0.20:2222")
    }

    @Test func olderOrHandWrittenEntriesDefaultToOn() throws {
        let json = #"{"hosts":[{"name":"mini","hostname":"mini.local"}]}"#
        let f = try JSONDecoder().decode(BuildHostsFile.self, from: Data(json.utf8))
        #expect(f.hosts.first?.enabled == true)
        #expect(f.hosts.first?.user == nil)
    }

    @Test func upsertReplacesByNameAndRemoveReports() {
        var f = BuildHostsFile(hosts: [BuildHost(name: "mini", hostname: "a.local")])
        f.upsert(BuildHost(name: "Mini", hostname: "b.local"))
        #expect(f.hosts.count == 1 && f.hosts[0].hostname == "b.local")
        let first = f.remove(named: "MINI")
        let second = f.remove(named: "mini")
        #expect(first && !second)
    }

    @Test func validation() {
        #expect(BuildHost(name: "mini", hostname: "Sams-Mac-mini.local", user: "sam.lee").validationProblem == nil)
        #expect(BuildHost(name: "mini", hostname: "fe80::1").validationProblem == nil)
        #expect(BuildHost(name: "", hostname: "x").validationProblem != nil)
        #expect(BuildHost(name: "mini", hostname: "x y").validationProblem != nil)
        #expect(BuildHost(name: "mini", hostname: "x", port: 0).validationProblem != nil)
        #expect(BuildHost(name: "mini", hostname: "x", remoteRoot: "relative/dir").validationProblem != nil)
        #expect(BuildHost(name: "mini", hostname: "x", remoteRoot: "~/Builds/$(id)").validationProblem != nil)
        #expect(BuildHost.isValidRemoteRoot("~/JoinerBuilds") && BuildHost.isValidRemoteRoot("/Volumes/SSD/jc-builds"))
    }

    @Test func windowsDriveFolders() {
        #expect(BuildHost.isValidRemoteRoot(#"C:\JoinerBuilds"#, windows: true))
        #expect(BuildHost.isValidRemoteRoot("D:/Builds/jc", windows: true))
        #expect(BuildHost.isValidRemoteRoot(#"C:\Users\me/JoinerBuilds"#, windows: true))
        #expect(BuildHost.isValidRemoteRoot("~/JoinerBuilds", windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\JoinerBuilds"#))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:JoinerBuilds"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\..\Windows"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\Program Files\x"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\a\\b"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"C:\a\$(id)"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"1:\a"#, windows: true))
        #expect(!BuildHost.isValidRemoteRoot(#"\\server\share"#, windows: true))
        #expect(BuildHost(name: "pc", hostname: "studio-pc", remoteRoot: #"C:\JoinerBuilds"#, os: HostInfo.windows).validationProblem == nil)
        #expect(BuildHost(name: "mac", hostname: "x", remoteRoot: #"C:\JoinerBuilds"#, os: HostInfo.mac).validationProblem != nil)
        #expect(BuildHost(name: "new", hostname: "x", remoteRoot: #"C:\JoinerBuilds"#).validationProblem == nil)
        #expect(BuildHost(name: "lin", hostname: "x", remoteRoot: "D:/x", os: HostInfo.linux).validationProblem != nil)
        #expect(BuildHost(name: "pc", hostname: "studio-pc", remoteRoot: "relative", os: HostInfo.windows).validationProblem != nil)
    }

    @Test func healthSummaryAndBlockers() {
        var h = BuildHostHealth(name: "mini", reachable: true, xcodeVersion: "27.1", xcodeBuild: "27A9275", freeDiskBytes: 41 * 1_073_741_824,
                                memoryFreePercent: 63, onACPower: true, thermal: "nominal")
        #expect(h.summary == "idle, Xcode 27.1 (27A9275), 41 GB free, 63% memory free, on AC")
        #expect(h.idle)
        h.busyWith = "swift test"
        #expect(h.healthy && !h.idle)
        h.onACPower = false
        #expect(h.blockers == ["on battery"])
        let down = BuildHostHealth(name: "mini", reachable: false, error: "Remote Login is off")
        #expect(down.summary == "not reachable: Remote Login is off")
        #expect(!down.healthy)
    }
}
