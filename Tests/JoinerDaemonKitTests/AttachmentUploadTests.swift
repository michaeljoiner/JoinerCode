import Foundation
import Testing
import JoinerProtocol
@testable import JoinerDaemonKit

@Suite struct AttachmentUploadTests {
    @Test func fileNamesKeepAHintAndASafeExtension() {
        let id = "ABCDEF12-3456-7890-ABCD-EF1234567890"
        #expect(Daemon.uploadFileName("IMG 0042.HEIC", id: id) == "phone-IMG-0042-abcdef12.heic")
        #expect(Daemon.uploadFileName("../../etc/passwd", id: id) == "phone-passwd-abcdef12.bin")
        #expect(Daemon.uploadFileName("report.final.pdf", id: id) == "phone-report-final-abcdef12.pdf")
        #expect(Daemon.uploadFileName("", id: id) == "phone-abcdef12.bin")
        #expect(Daemon.uploadFileName("x.sh;rm -rf", id: id).hasSuffix(".bin"))
        #expect(!Daemon.uploadFileName(String(repeating: "a", count: 300) + ".png", id: id).contains("/"))
    }

    @Test func savesIntoTheFolderOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "upl\(UInt32.random(in: 0..<1_000_000))")
        defer { try? FileManager.default.removeItem(at: folder) }
        let bytes = Data("hello".utf8)
        guard case .success(let path) = Daemon.saveUpload(name: "../note.txt", base64: bytes.base64EncodedString(), folder: folder) else {
            Issue.record("upload failed"); return
        }
        #expect(URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL == folder.standardizedFileURL)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
        guard case .failure = Daemon.saveUpload(name: "a.png", base64: "", folder: folder) else { Issue.record("empty accepted"); return }
    }

    @Test func uploadCommandRoundTrips() throws {
        let data = try JoinerWire.encoder.encode(CommandEnvelope(requestID: "r", command: .uploadAttachment(name: "a.png", base64: "AA==")))
        let back = try JoinerWire.decoder.decode(CommandEnvelope.self, from: data)
        guard case .uploadAttachment(let name, let b64) = back.command else { Issue.record("wrong case"); return }
        #expect(name == "a.png" && b64 == "AA==")
    }

    /// The phone opens files it sent; the rest of JoinerCode's own folder stays closed.
    @Test func previewsReachTheAttachmentsFolderOnly() {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
        let support = home + "/Library/Application Support/JoinerCode"
        let roots = [support + "/attachments"]
        #expect(Daemon.previewAllowed(URL(fileURLWithPath: support + "/attachments/phone-report-abcdef12.pdf"), roots: roots))
        #expect(!Daemon.previewAllowed(URL(fileURLWithPath: support + "/attachments/secret-token.txt"), roots: roots))
        #expect(!Daemon.previewAllowed(URL(fileURLWithPath: support + "/state.json"), roots: roots + [support]))
    }
}
