// Written by scripts/update-ghostty.sh and scripts/build-ghosttykit.sh (the latter records the same
// facts in Vendor/libghostty-spm/ENGINE). Edit by hand only together with Package.swift; a test
// checks that this matches what is linked.
enum GhosttyPin {
    /// The libghostty-spm release whose Swift wrapper the app is built against.
    static let packageVersion = "2.2.2026102101"
    /// The upstream Ghostty tag our own engine build came from; empty when the package's prebuilt engine is used.
    static let engineRef = "v1.4.0"
    /// The upstream Ghostty commit of the engine.
    static let engineCommit = "83fb95624b0439ee660c2679b43b38c8b63769cd"
}
