import Foundation
import Testing
@testable import JoinerAppDev

// Audit fix (Nov 10): `$` no longer passes the validators for values that reach `adb shell`, where
// the device shell would expand it.

@Suite struct AuditSafeInputTests {
    @Test func packagesRejectDollar() {
        for ok in ["com.example.app", "com.example.app_dev", "a.b2.c"] { #expect(SafeInput.isValidPackage(ok), "\(ok)") }
        for bad in ["com.x$HOME", "com.x$(reboot)", "$PATH", "com.x${IFS}y", "com.x;id", "com.x y", "", "com/x"] {
            #expect(!SafeInput.isValidPackage(bad), "\(bad)")
        }
    }

    /// Activities are passed to `am start -n` unquoted, so an inner class `Outer$Inner` would reach the
    /// device as `Outer`. It is refused instead of starting the wrong class.
    @Test func activitiesRejectDollarToo() {
        for ok in [".MainActivity", "com.example.app.MainActivity", "com.example.app/.ui.Main"] {
            #expect(SafeInput.isValidActivity(ok), "\(ok)")
        }
        for bad in [".Outer$Inner", ".A$HOME", ".A$(id)", ".A;reboot", ".A B"] { #expect(!SafeInput.isValidActivity(bad), "\(bad)") }
    }

    @Test func adbNeverRunsADollarValue() async {
        let runner = FakeRunner()
        let adb = Adb(runner: runner)
        await #expect(throws: AppDevError.self) { try await adb.forceStop("e", package: "com.x$HOME") }
        await #expect(throws: AppDevError.self) { try await adb.clearData("e", package: "com.x$HOME") }
        await #expect(throws: AppDevError.self) { try await adb.launch("e", package: "com.x", activity: ".Outer$Inner") }
        await #expect(throws: AppDevError.self) { try await adb.openDeepLink("e", url: "app://x", package: "com.x$HOME") }
        #expect(runner.calls.isEmpty)
    }
}
