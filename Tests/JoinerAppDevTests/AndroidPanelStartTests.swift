import Testing
@testable import JoinerAppDev

/// The Devices panel starts an AVD through emu_boot with headless true and saveSnapshot false.
@Suite struct AndroidPanelStartTests {
    @Test func headlessStartLoadsButNeverSavesTheSnapshot() {
        let a = AVDStart(noSnapshotSave: true, headless: true).arguments(avd: "Mow_Fold", port: 5556)
        #expect(Array(a.prefix(4)) == ["-avd", "Mow_Fold", "-port", "5556"])
        #expect(a.contains("-no-window") && a.contains("-no-audio"))
        #expect(a.contains("-no-snapshot-save"))
        #expect(!a.contains("-no-snapshot-load"))
        #expect(a.contains("-no-boot-anim"))
        // The Mac-friendly defaults stay: 2 GB guest RAM, 2 cores, host GPU.
        #expect(a.contains("-memory") && a.contains("2048") && a.contains("-cores") && a.contains("host"))
    }
}
