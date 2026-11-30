import Foundation
import ImageIO
import Testing
import JoinerBrowser
import UniformTypeIdentifiers
import JoinerAppDev
import JoinerProtocol
import JoinerSystem
@testable import JoinerIntegration

// MARK: Fakes

final class ToolsFakeRunner: CommandRunner, @unchecked Sendable {
    typealias Handler = @Sendable (CommandSpec) async -> CommandResult
    private let lock = NSLock()
    private var _calls: [CommandSpec] = []
    let handler: Handler
    init(_ handler: @escaping Handler) { self.handler = handler }

    var calls: [CommandSpec] { lock.lock(); defer { lock.unlock() }; return _calls }

    private func record(_ spec: CommandSpec) { lock.lock(); _calls.append(spec); lock.unlock() }

    func run(_ spec: CommandSpec) async throws -> CommandResult {
        record(spec)
        return await handler(spec)
    }
    func start(_ spec: CommandSpec) async throws -> any RunningCommand { throw AppDevError.invalid("start not faked") }
    func stream(_ spec: CommandSpec) -> AsyncThrowingStream<String, Error> { AsyncThrowingStream { $0.finish() } }
}

struct ToolsFakeMonitor: SystemSampling {
    func snapshot() async -> SystemSnapshot {
        SystemSnapshot(memoryTotalBytes: 24 << 30, memoryUsedBytes: 8 << 30, memoryPressure: .normal, swapUsedBytes: 0,
                       cpuUsage: 0.1, loadAverage1m: 1, thermal: .nominal, diskFreeBytes: 200_000_000_000,
                       devices: [], maxDevices: 2, heavyJobs: [], verdict: AdmissionVerdict(level: .go))
    }
}

struct ToolsFakeInspector: ProcessInspecting {
    func runningHeavyProcesses() -> [HeavyProcess] { [] }
    func bootedDevices() async -> [DeviceLease] { [] }
    func isAlive(pid: Int32) -> Bool { true }
}

struct ToolsFakeCreds: ASCCredentialStore {
    var creds: ASCCredentials?
    func load() throws -> ASCCredentials? { creds }
}

struct ToolsFakeHTTP: HTTPClient {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse { throw AppDevError.invalid("no network in tests") }
}

actor Box<T: Sendable> {
    var value: T
    init(_ v: T) { value = v }
    func set(_ v: T) { value = v }
}

let simListJSON = """
{"devicetypes":[],"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-0","name":"iOS 26.0","version":"26.0","isAvailable":true,"supportedDeviceTypes":[]}],
 "devices":{"com.apple.CoreSimulator.SimRuntime.iOS-26-0":[
  {"udid":"AAAA","name":"iPhone A","state":"Booted","isAvailable":true},
  {"udid":"BBBB","name":"iPhone B","state":"Shutdown","isAvailable":true},
  {"udid":"CCCC","name":"iPhone C","state":"Shutdown","isAvailable":true},
  {"udid":"DDDD","name":"Broken","state":"Shutdown","isAvailable":false}]}}
"""

func makePNG(width: Int, height: Int) -> Data {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

func blocks(_ r: (ok: Bool, contentJSON: String)) -> [[String: Any]] {
    (try? JSONSerialization.jsonObject(with: Data(r.contentJSON.utf8))) as? [[String: Any]] ?? []
}

func text(_ r: (ok: Bool, contentJSON: String)) -> String {
    blocks(r).compactMap { $0["text"] as? String }.joined(separator: "\n")
}

func makeRouter(creds: ASCCredentials? = nil, deviceWait: Duration = .milliseconds(300), waitSlice: Duration = .seconds(95),
                handler: @escaping ToolsFakeRunner.Handler = { _ in CommandResult(out: "") })
    -> (JoinerToolRouter, AdmissionController, ToolsFakeRunner) {
    let admission = AdmissionController(policy: .default, monitor: ToolsFakeMonitor(), inspector: ToolsFakeInspector(),
                                        recheckInterval: .milliseconds(50), deviceCacheSeconds: 0)
    let runner = ToolsFakeRunner(handler)
    let router = JoinerToolRouter(admission: admission, runner: runner, credentials: ToolsFakeCreds(creds: creds),
                                  http: ToolsFakeHTTP(), deviceWaitTimeout: deviceWait, heavyWaitTimeout: .seconds(5), waitSlice: waitSlice)
    return (router, admission, runner)
}

/// Answers simctl list, succeeds on everything else.
let simHandler: ToolsFakeRunner.Handler = { spec in
    if spec.arguments.contains("list") { return CommandResult(out: simListJSON) }
    return CommandResult(out: "")
}

// MARK: Tests

@Suite struct ToolsTests {
    @Test func simListParsesToText() async {
        let (router, _, _) = makeRouter(handler: simHandler)
        let all = await router.call(sessionID: "s", name: "sim_list", argumentsJSON: "{}")
        #expect(all.ok)
        let t = text(all)
        #expect(t.contains("AAAA | iPhone A | iOS 26.0 | Booted"))
        #expect(t.contains("BBBB | iPhone B | iOS 26.0 | Shutdown"))
        #expect(!t.contains("Broken"))
        let booted = text(await router.call(sessionID: "s", name: "sim_list", argumentsJSON: #"{"bootedOnly":true}"#))
        #expect(booted.contains("AAAA"))
        #expect(!booted.contains("BBBB"))
    }

    @Test func simBootRespectsDeviceCap() async {
        let (router, admission, _) = makeRouter(handler: simHandler)
        let a = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        let b = await router.call(sessionID: "s2", name: "sim_boot", argumentsJSON: #"{"udid":"BBBB"}"#)
        #expect(a.ok && b.ok)
        #expect(await admission.leases.count == 2)

        let start = ContinuousClock.now
        let c = await router.call(sessionID: "s3", name: "sim_boot", argumentsJSON: #"{"udid":"CCCC"}"#)
        #expect(!c.ok)
        #expect(text(c).contains("device lease"))
        #expect(ContinuousClock.now - start >= .milliseconds(250))   // it waited before giving up
        #expect(await admission.leases.count == 2)

        let down = await router.call(sessionID: "s1", name: "sim_shutdown", argumentsJSON: #"{"udid":"AAAA"}"#)
        #expect(down.ok)
        let again = await router.call(sessionID: "s3", name: "sim_boot", argumentsJSON: #"{"udid":"CCCC"}"#)
        #expect(again.ok)
    }

    @Test func xcodeBuildAcquiresAndReleasesTicket() async {
        let seen = Box<[HeavyJobTicket]>([])
        let holder = Box<AdmissionController?>(nil)
        let (router, admission, _) = makeRouter { spec in
            if spec.executable == "xcodebuild", let adm = await holder.value {
                await seen.set(await adm.runningTickets)
            }
            return CommandResult(out: "** BUILD SUCCEEDED **")
        }
        await holder.set(admission)
        let r = await router.call(sessionID: "s1", name: "xcode_build",
                                  argumentsJSON: #"{"project":"/tmp/Demo.xcodeproj","scheme":"Demo"}"#)
        #expect(r.ok, Comment(rawValue: text(r)))
        #expect(text(r).contains("BUILD SUCCEEDED"))
        let during = await seen.value
        #expect(during.count == 1)
        #expect(during.first?.kind == .xcodebuild)
        #expect(during.first?.sessionID == "s1")
        #expect(await admission.runningTickets.isEmpty)
    }

    @Test func failedBuildReturnsErrorsAndReleases() async {
        let (router, admission, _) = makeRouter { _ in
            CommandResult(exitCode: 65, out: "/a/B.swift:3:4: error: boom\n/a/C.swift:1:1: warning: meh\n** BUILD FAILED **")
        }
        let r = await router.call(sessionID: "s1", name: "xcode_build",
                                  argumentsJSON: #"{"project":"/tmp/Demo.xcworkspace","scheme":"Demo","maxDiagnostics":1}"#)
        #expect(!r.ok)
        let t = text(r)
        #expect(t.contains("error: /a/B.swift:3:4: boom"))
        #expect(!t.contains("meh"))              // capped at one diagnostic, errors first
        #expect(t.contains("1 more omitted"))
        #expect(await admission.runningTickets.isEmpty)
    }

    @Test func screenshotReturnsImageBlock() async throws {
        let big = makePNG(width: 2000, height: 4000)
        let (router, _, _) = makeRouter { spec in
            if spec.arguments.contains("screenshot") { return CommandResult(exitCode: 0, stdout: big, stderr: Data(), timedOut: false) }
            return CommandResult(out: "")
        }
        let r = await router.call(sessionID: "s", name: "sim_screenshot", argumentsJSON: #"{"udid":"AAAA"}"#)
        #expect(r.ok)
        let bs = blocks(r)
        #expect(bs.first?["type"] as? String == "image")
        #expect(bs.first?["mimeType"] as? String == "image/jpeg")
        let data = try #require(Data(base64Encoded: bs.first?["data"] as? String ?? ""))
        let size = try #require(ImageTools.pixelSize(data))
        #expect(max(size.w, size.h) == 1200)
        #expect(text(r).contains("Downscaled 2000x4000"))

        let full = await router.call(sessionID: "s", name: "sim_screenshot", argumentsJSON: #"{"udid":"AAAA","fullSize":true}"#)
        let fullData = try #require(Data(base64Encoded: blocks(full).first?["data"] as? String ?? ""))
        #expect(ImageTools.pixelSize(fullData)?.h == 4000)
    }

    @Test func smallScreenshotIsNotResized() async {
        let small = makePNG(width: 300, height: 600)
        let (router, _, _) = makeRouter { _ in CommandResult(exitCode: 0, stdout: small, stderr: Data(), timedOut: false) }
        let r = await router.call(sessionID: nil, name: "emu_screenshot", argumentsJSON: #"{"serial":"emulator-5554"}"#)
        #expect(r.ok)
        #expect(blocks(r).first?["type"] as? String == "image")
        #expect(!text(r).contains("Downscaled"))
    }

    @Test func unknownToolAndBadArguments() async {
        let (router, _, _) = makeRouter()
        let u = await router.call(sessionID: nil, name: "does_not_exist", argumentsJSON: "{}")
        #expect(!u.ok)
        #expect(text(u).contains("Unknown tool"))
        let m = await router.call(sessionID: nil, name: "sim_boot", argumentsJSON: "{}")
        #expect(!m.ok)
        #expect(text(m).contains("Missing required argument 'udid'"))
        let t = await router.call(sessionID: nil, name: "sim_boot", argumentsJSON: #"{"udid":5}"#)
        #expect(text(t).contains("must be a string"))
        let bad = await router.call(sessionID: nil, name: "sim_boot", argumentsJSON: "[1]")
        #expect(!bad.ok)
    }

    @Test func ascWithoutKeychainExplains() async {
        let (router, _, _) = makeRouter(creds: nil)
        let r = await router.call(sessionID: nil, name: "asc_apps", argumentsJSON: "{}")
        #expect(!r.ok)
        #expect(text(r).contains("Settings › App Store Connect"))
    }

    @Test func ascListingUpdateNeedsConfirm() async {
        let creds = ASCCredentials(keyID: "K", issuerID: "I", privateKeyPEM: "x")
        let (router, _, _) = makeRouter(creds: creds)
        let r = await router.call(sessionID: nil, name: "asc_listing_update",
                                  argumentsJSON: #"{"appId":"1","locale":"en-US","name":"New","confirm":false}"#)
        #expect(!r.ok)
        #expect(text(r).contains("confirm true"))
    }

    @Test func listingLintRunsLocally() async {
        let (router, _, _) = makeRouter(creds: nil)
        let r = await router.call(sessionID: nil, name: "listing_lint",
                                  argumentsJSON: #"{"appId":"1","name":"A name that is far too long to fit in thirty characters","keywords":"a,b"}"#)
        #expect(r.ok, Comment(rawValue: text(r)))
        #expect(text(r).contains("Publishable"))
    }

    @Test func screenshotPlanIsLocal() async {
        let (router, _, _) = makeRouter()
        let r = await router.call(sessionID: nil, name: "screenshot_plan", argumentsJSON: #"{"platform":"ios"}"#)
        #expect(r.ok)
        #expect(text(r).contains("iphone-6.9"))
    }

    @Test func heavyJobBeginEnd() async throws {
        let (router, admission, _) = makeRouter()
        let b = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"ffmpeg"}"#)
        #expect(b.ok)
        #expect(await admission.runningTickets.count == 1)
        let line = try #require(text(b).split(separator: "\n").first)
        let jobID = String(line.dropFirst("jobId: ".count))
        let e = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(jobID)\"}")
        #expect(e.ok)
        #expect(await admission.runningTickets.isEmpty)
        let twice = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(jobID)\"}")
        #expect(twice.ok)
    }

    @Test func heavyJobBeginReturnsStillQueuedAndKeepsThePlace() async throws {
        let (router, admission, _) = makeRouter(waitSlice: .milliseconds(150))
        let first = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"a"}"#)
        let firstJob = String(try #require(text(first).split(separator: "\n").first).dropFirst("jobId: ".count))
        // A second agent queues; its call returns after one slice with a waitId, still queued.
        let q = await router.call(sessionID: "s2", name: "heavy_job_begin", argumentsJSON: #"{"label":"b","timeoutSeconds":60}"#)
        #expect(q.ok && text(q).hasPrefix("queued: position 1"), "\(text(q))")
        // No further call: a message comes, and no system_status either.
        #expect(text(q).contains("place in line is kept") && text(q).contains("You will get a message")
                && text(q).contains("Do not call heavy_job_begin again") && text(q).contains("not check system_status"))
        #expect(text(first).contains("Call heavy_job_end with this jobId"))
        let waitID = try #require(text(q).split(separator: "\n").last.map { String($0.dropFirst("waitId: ".count)) })
        #expect(await admission.queuedJobCount == 1)
        // Another session cannot continue it: its call joins the line behind, under its own id.
        let other = await router.call(sessionID: "s3", name: "heavy_job_begin", argumentsJSON: #"{"label":"c","waitId":"\#(waitID)"}"#)
        #expect(other.ok && text(other).hasPrefix("queued: position 2") && !text(other).hasSuffix(waitID), "\(text(other))")
        #expect(await admission.queuedJobCount == 2)
        // The holder finishes while the waiter is between calls: the slot is parked, then handed over.
        _ = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(firstJob)\"}")
        try await Task.sleep(for: .milliseconds(200))
        #expect(await admission.parkedJobCount == 1)
        let got = await router.call(sessionID: "s2", name: "heavy_job_begin", argumentsJSON: #"{"label":"b","waitId":"\#(waitID)"}"#)
        #expect(got.ok && text(got).hasPrefix("jobId: "), "\(text(got))")
        #expect(await admission.parkedJobCount == 0)
        #expect(await admission.runningTickets.count == 1)
    }

    @Test func queuedWaitIdCanBeCancelledWithHeavyJobEnd() async throws {
        let (router, admission, _) = makeRouter(waitSlice: .milliseconds(100))
        _ = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"a"}"#)
        let q = await router.call(sessionID: "s2", name: "heavy_job_begin", argumentsJSON: #"{"label":"b","timeoutSeconds":60}"#)
        let waitID = try #require(text(q).split(separator: "\n").last.map { String($0.dropFirst("waitId: ".count)) })
        let e = await router.call(sessionID: "s2", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(waitID)\"}")
        #expect(text(e).hasPrefix("Cancelled"), "\(text(e))")
        #expect(await admission.queuedJobCount == 0)
        // An old waitId is no error: the call joins the line again under a new id.
        let again = await router.call(sessionID: "s2", name: "heavy_job_begin", argumentsJSON: #"{"label":"b","waitId":"\#(waitID)"}"#)
        #expect(again.ok && text(again).hasPrefix("queued:") && !text(again).hasSuffix(waitID), "\(text(again))")
    }

    @Test func waitForResourcesReturnsStillQueuedThenGrants() async throws {
        let (router, admission, _) = makeRouter(waitSlice: .milliseconds(100))
        let held = await router.call(sessionID: "s1", name: "heavy_job_begin", argumentsJSON: #"{"label":"a"}"#)
        let jobID = String(try #require(text(held).split(separator: "\n").first).dropFirst("jobId: ".count))
        let q = await router.call(sessionID: "s2", name: "wait_for_resources", argumentsJSON: #"{"kind":"heavy_job","timeoutSeconds":60}"#)
        #expect(text(q).hasPrefix("queued:"), "\(text(q))")
        let waitID = try #require(text(q).split(separator: "\n").first(where: { $0.hasPrefix("waitId: ") }).map { String($0.dropFirst("waitId: ".count)) })
        _ = await router.call(sessionID: "s1", name: "heavy_job_end", argumentsJSON: "{\"jobId\":\"\(jobID)\"}")
        try await Task.sleep(for: .milliseconds(200))
        let g = await router.call(sessionID: "s2", name: "wait_for_resources", argumentsJSON: #"{"kind":"heavy_job","timeoutSeconds":60,"waitId":"\#(waitID)"}"#)
        #expect(text(g).hasPrefix("granted"), "\(text(g))")
        #expect(await admission.runningTickets.isEmpty)
    }

    @Test func waitForResourcesGrantsWhenFree() async {
        let (router, admission, _) = makeRouter()
        let r = await router.call(sessionID: "s", name: "wait_for_resources", argumentsJSON: #"{"kind":"heavy_job","timeoutSeconds":2}"#)
        #expect(text(r).hasPrefix("granted"))
        let d = await router.call(sessionID: "s", name: "wait_for_resources", argumentsJSON: #"{"kind":"device","timeoutSeconds":2}"#)
        #expect(text(d).hasPrefix("granted"))
        #expect(await admission.runningTickets.isEmpty)
        #expect(await admission.leases.isEmpty)
    }

    @Test func systemStatusIsBriefingOnly() async {
        let (router, _, _) = makeRouter()
        let r = await router.call(sessionID: nil, name: "system_status", argumentsJSON: "{}")
        #expect(r.ok)
        let bs = blocks(r)
        #expect(bs.count == 1)
        #expect((bs[0]["text"] as? String)?.contains("Verdict:") == true)
    }

    @Test func attentionToolsAndAppTools() async {
        let (router, _, _) = makeRouter()
        for name in ["notify_user", "ask_user"] {
            let r = await router.call(sessionID: nil, name: name, argumentsJSON: #"{"title":"x","question":"y"}"#)
            #expect(!r.ok)
            #expect(text(r).contains("not available yet"))
        }
        // With headless Chrome available the daemon runs browser tools itself.
        #expect(router.isAppTool("browser_open") == !BrowserEngine.isAvailable)
        #expect(router.isAppTool("listing_preview"))
        #expect(!router.isAppTool("sim_list"))
    }

    @Test func cancellationStopsWaitingForLease() async {
        let (router, admission, _) = makeRouter(deviceWait: .seconds(30), handler: simHandler)
        _ = await router.call(sessionID: "s1", name: "sim_boot", argumentsJSON: #"{"udid":"AAAA"}"#)
        _ = await router.call(sessionID: "s2", name: "sim_boot", argumentsJSON: #"{"udid":"BBBB"}"#)
        let task = Task { await router.call(sessionID: "s3", name: "sim_boot", argumentsJSON: #"{"udid":"CCCC"}"#) }
        try? await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        task.cancel()
        let r = await task.value
        #expect(!r.ok)
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await admission.leases.count == 2)
    }
}
