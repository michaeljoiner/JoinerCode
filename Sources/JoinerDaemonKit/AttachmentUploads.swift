import Foundation
import JoinerProtocol

// Pictures and files sent from the phone's attach button. Each lands in the attachments folder the
// agents can already read (`AttachmentFolder`), under a name the daemon picks, so a phone can never
// write anywhere else or over another file. Decoding and writing run on a utility queue.

extension Daemon {
    private static let uploadQueue = DispatchQueue(label: "joinerd.uploads", qos: .utility)

    func handleUploadAttachment(_ c: Connection, _ rid: String, name: String, base64: String) {
        // base64 is 4 bytes per 3; refuse an oversized body before decoding it.
        guard base64.utf8.count <= (AttachmentUpload.maxBytes / 3 + 1) * 4 + 4 else {
            reply(c, rid, false, "That file is too big to send. The limit is \(AttachmentUpload.maxBytes >> 20) MB."); return
        }
        let folder = AttachmentFolder.url
        Self.uploadQueue.async { [self] in
            let result = Self.saveUpload(name: name, base64: base64, folder: folder)
            queue.async {
                switch result {
                case .success(let path):
                    self.log("attachment from \(c.kind.rawValue): \((path as NSString).lastPathComponent)")
                    self.reply(c, rid, true, payload: Self.json(AttachmentUpload(path: path)))
                case .failure(let e):
                    self.reply(c, rid, false, e.message)
                }
            }
        }
    }

    struct UploadError: Error { var message: String }

    static func saveUpload(name: String, base64: String, folder: URL) -> Result<String, UploadError> {
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            return .failure(UploadError(message: "The file didn't arrive in one piece. Try again."))
        }
        guard data.count <= AttachmentUpload.maxBytes else {
            return .failure(UploadError(message: "That file is too big to send. The limit is \(AttachmentUpload.maxBytes >> 20) MB."))
        }
        let url = folder.appending(path: uploadFileName(name))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .withoutOverwriting)
            return .success(url.path)
        } catch {
            return .failure(UploadError(message: "Couldn't save the file on the Mac."))
        }
    }

    /// `phone-<readable stem>-<short id>.<ext>`: the stem keeps a hint of the original name for the
    /// agent, letters, digits, dashes and underscores only; the extension is short and alphanumeric.
    static func uploadFileName(_ suggested: String, id: String = UUID().uuidString) -> String {
        let last = (suggested as NSString).lastPathComponent
        let ext = (last as NSString).pathExtension.lowercased()
        let safeExt = ext.count <= 8 && !ext.isEmpty && ext.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) ? ext : "bin"
        let stem = (last as NSString).deletingPathExtension
            .map { ch -> Character in ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_") ? ch : "-" }
        var cleaned = String(stem.prefix(40))
        while cleaned.contains("--") { cleaned = cleaned.replacingOccurrences(of: "--", with: "-") }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let short = String(id.lowercased().filter { $0 != "-" }.prefix(8))
        return "phone-" + (cleaned.isEmpty ? "" : cleaned + "-") + short + "." + safeExt
    }
}
