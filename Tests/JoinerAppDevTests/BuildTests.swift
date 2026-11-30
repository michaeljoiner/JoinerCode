import Foundation
import Testing
@testable import JoinerAppDev

let sampleBuildLog = """
CompileSwiftSources normal arm64 com.apple.xcode.tools.swift.compiler
/Users/me/App/Sources/LoginView.swift:42:17: error: cannot find 'Foo' in scope
        Foo()
        ^~~
/Users/me/App/Sources/LoginView.swift:42:17: error: cannot find 'Foo' in scope
/Users/me/App/Sources/Model.swift:10:9: warning: variable 'x' was never mutated; consider changing to 'let' constant
/Users/me/App/Sources/Model.swift:10:9: note: change 'var' to 'let'
error: Signing for "App" requires a development team. Select a development team in the Signing & Capabilities editor.
ld: symbol(s) not found for architecture arm64
** BUILD FAILED **
"""

let sampleTestLog = """
/Users/me/App/Tests/AppTests.swift:21: error: -[AppTests testLogin] : XCTAssertEqual failed: ("1") is not equal to ("2")
✘ Test saves() recorded an issue at Store.swift:12:5: Expectation failed: (a → 1) == 2
Executed 3 tests, with 1 failures (0 unexpected) in 0.012 (0.014) seconds
Executed 12 tests, with 2 failures (0 unexpected) in 0.5 (0.6) seconds
** TEST FAILED **
"""

@Suite struct XcodeBuildTests {
    @Test func parsesDiagnosticsAndDedupes() {
        let p = XcodeOutputParser.parse(sampleBuildLog)
        let errs = p.diagnostics.filter { $0.severity == .error }
        #expect(errs.count == 3)   // duplicate removed; signing error and ld error have no location
        #expect(errs[0].file == "/Users/me/App/Sources/LoginView.swift" && errs[0].line == 42 && errs[0].column == 17)
        #expect(errs[1].file == nil && errs[1].message.contains("requires a development team"))
        #expect(p.diagnostics.contains { $0.severity == .warning && $0.line == 10 })
        #expect(p.diagnostics.contains { $0.severity == .note })
        #expect(p.buildFailed)
        let s = XcodeOutputParser.summarize(p, exitCode: 65, text: sampleBuildLog)
        #expect(!s.succeeded && s.errorCount == 3 && s.warningCount == 1)
        #expect(s.text.contains("LoginView.swift:42"))
    }

    @Test func parsesTestFailures() {
        let p = XcodeOutputParser.parse(sampleTestLog)
        #expect(p.testsExecuted == 12 && p.testsFailed == 2)
        #expect(p.diagnostics.count == 2)
        #expect(p.diagnostics[0].line == 21 && p.diagnostics[0].column == nil)
        #expect(p.diagnostics[1].file == "Store.swift" && p.diagnostics[1].column == 5)
    }

    @Test func parsesListJSON() throws {
        let j = #"{"project":{"name":"App","schemes":["App","AppTests"],"targets":["App"],"configurations":["Debug","Release"]}}"#
        let s = try XcodeBuild.parseList(Data(j.utf8))
        #expect(s.schemes == ["App", "AppTests"] && !s.isWorkspace && s.configurations.count == 2)
    }

    @Test func parsesDestinations() {
        let t = """
        Available destinations for the "App" scheme:
                { platform:iOS Simulator, arch:arm64, id:ABC-123, OS:27.0, name:iPhone 18 Pro }
                { platform:iOS Simulator, id:dvtdevice-placeholder:iOS, name:Any iOS Simulator Device }
        """
        let d = XcodeBuild.parseDestinations(t)
        #expect(d.count == 2)
        #expect(d[0].id == "ABC-123" && d[0].name == "iPhone 18 Pro" && d[0].os == "27.0" && d[0].isSimulator)
        #expect(d[1].isPlaceholder)
    }

    @Test func buildArgsUseProjectBuildDir() async throws {
        let runner = FakeRunner { _ in CommandResult(out: "** BUILD SUCCEEDED **") }
        let o = XcodeBuild.Options(ref: .project("/p/App.xcodeproj"), scheme: "App", destination: "UDID1")
        let r = try await XcodeBuild(runner: runner).build(o)
        let a = runner.lastArgs
        #expect(a.contains("/p/build/DerivedData") && a.contains("platform=iOS Simulator,id=UDID1") && a.last == "build")
        #expect(r.summary.succeeded)
    }

    @Test func archiveNeedsOptIn() async {
        let o = XcodeBuild.Options(ref: .project("/p/App.xcodeproj"), scheme: "App", destination: "generic/platform=iOS")
        await #expect(throws: (any Error).self) { _ = try await XcodeBuild(runner: FakeRunner()).archive(o, archivePath: "/x", allowArchive: false) }
    }
}
