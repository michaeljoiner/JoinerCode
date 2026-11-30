import Foundation
import JoinerProtocol
@testable import JoinerHarness

func tempDir(_ name: String = "jh") -> URL {
    let u = FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

func makeSession(harness: String = "claude") -> Session {
    Session(id: "5F1D2C3A-0000-4000-8000-000000000001", projectID: "p1", harnessID: harness, title: "t", cwd: "/tmp/proj")
}

func makeProject() -> Project { Project(id: "p1", name: "Proj", kind: .other, rootPath: "/tmp/proj") }

/// A directory holding fake executables so tests never depend on installed CLIs.
func fakeBin(_ names: [String]) -> String {
    let d = tempDir("bin")
    for n in names {
        let p = d.appending(path: n)
        try? "#!/bin/sh\necho 1.2.3\n".write(to: p, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p.path)
    }
    return d.path
}
