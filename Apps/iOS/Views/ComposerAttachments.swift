import SwiftUI
import JoinerRemoteKit
import UIKit
import PhotosUI
import UniformTypeIdentifiers
import JoinerProtocol
import JoinerCore

/// What the phone is about to send with a message: photos and files, uploaded to the Mac as soon as
/// they are picked. The message then carries each file's path on the Mac, as the Mac's own composer does.
@MainActor
@Observable
final class AttachmentComposer {
    struct Item: Identifiable {
        enum State { case uploading, done(String), failed(String) }
        let id = UUID()
        var name: String
        var thumb: UIImage?
        var isImage: Bool
        var state: State = .uploading
        /// Kept until the upload lands, so a failed one can try again.
        var payload: Data?
    }

    private(set) var items: [Item] = []
    /// A problem that has no chip, such as a file that is too big.
    var notice: String?

    var isEmpty: Bool { items.isEmpty }

    var uploading: Bool {
        items.contains { if case .uploading = $0.state { true } else { false } }
    }

    var hasFailed: Bool {
        items.contains { if case .failed = $0.state { true } else { false } }
    }

    /// Paths on the Mac of everything uploaded so far.
    var paths: [String] {
        items.compactMap { if case .done(let p) = $0.state { p } else { nil } }
    }

    /// Something to send, and nothing still on its way or broken.
    var readyToSend: Bool { !paths.isEmpty && !uploading && !hasFailed }

    static let unsupported = "Update JoinerCode on your computer to send attachments."

    func clear() { items = []; notice = nil }

    func remove(_ id: UUID) { items.removeAll { $0.id == id } }

    /// The message text with the paths after it, escaped the way the Mac's composer writes them.
    func message(_ text: String) -> String {
        let tail = paths.map(ReadableAttachments.escaped).joined(separator: " ")
        return [text, tail].filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: Adding

    func add(photos: [PhotosPickerItem], store: ClientStore?) {
        for photo in photos {
            let id = append(name: "photo.jpg", isImage: true)
            Task {
                let data = try? await photo.loadTransferable(type: Data.self)
                await finishImage(id, data: data, store: store)
            }
        }
    }

    func add(image: UIImage, store: ClientStore?) {
        let id = append(name: "photo.jpg", isImage: true)
        Task { await finishImage(id, data: image.jpegData(compressionQuality: 1), store: store) }
    }

    func add(fileURLs: [URL], store: ClientStore?) {
        for url in fileURLs {
            let name = url.lastPathComponent
            let id = append(name: name, isImage: false)
            Task {
                let loaded = await Task.detached(priority: .userInitiated) { () -> Result<Data, FileProblem> in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > AttachmentUpload.maxBytes {
                        return .failure(.tooBig)
                    }
                    guard let data = try? Data(contentsOf: url) else { return .failure(.unreadable) }
                    return data.count > AttachmentUpload.maxBytes ? .failure(.tooBig) : .success(data)
                }.value
                switch loaded {
                case .success(let data):
                    let thumb = ReadableAttachments.isImage(name) ? Self.thumbnail(data) : nil
                    update(id) { $0.payload = data; $0.thumb = thumb; $0.isImage = thumb != nil }
                    upload(id, store: store)
                case .failure(let problem):
                    fail(id, problem.message(name))
                }
            }
        }
    }

    enum FileProblem: Error {
        case tooBig, unreadable
        func message(_ name: String) -> String {
            switch self {
            case .tooBig: "\(name) is over 12 MB, which is too big to send."
            case .unreadable: "Couldn't read \(name)."
            }
        }
    }

    private func finishImage(_ id: UUID, data: Data?, store: ClientStore?) async {
        guard let data else { fail(id, "Couldn't read that photo."); return }
        let prepared = await Task.detached(priority: .userInitiated) { Self.prepare(photo: data) }.value
        guard let prepared else { fail(id, "Couldn't read that photo."); return }
        guard prepared.data.count <= AttachmentUpload.maxBytes else { fail(id, "That photo is over 12 MB, which is too big to send."); return }
        update(id) { $0.payload = prepared.data; $0.thumb = prepared.thumb }
        upload(id, store: store)
    }

    /// A photo as a JPEG of at most 2048 px on its longest edge (HEIC from the library converts here).
    nonisolated static func prepare(photo data: Data) -> (data: Data, thumb: UIImage?)? {
        guard let image = ReadableImages.downsample(data, maxPixels: 2048),
              let jpeg = image.jpegData(compressionQuality: 0.8) else { return nil }
        return (jpeg, ReadableImages.downsample(jpeg, maxPixels: 160))
    }

    nonisolated static func thumbnail(_ data: Data) -> UIImage? { ReadableImages.downsample(data, maxPixels: 160) }

    // MARK: Uploading

    func retry(_ id: UUID, store: ClientStore?) {
        guard items.contains(where: { $0.id == id && $0.payload != nil }) else { return }
        update(id) { $0.state = .uploading }
        upload(id, store: store)
    }

    private func upload(_ id: UUID, store: ClientStore?) {
        guard let item = items.first(where: { $0.id == id }), let payload = item.payload else { return }
        guard let store else { fail(id, "Not connected to your computer."); return }
        let name = item.name
        Task {
            do {
                let json = try await store.request(
                    .uploadAttachment(name: name, base64: payload.base64EncodedString()), timeout: .seconds(90))
                guard let json,
                      let reply = try? JoinerWire.decoder.decode(AttachmentUpload.self, from: Data(json.utf8)) else {
                    fail(id, Self.unsupported)
                    return
                }
                update(id) { $0.state = .done(reply.path); $0.payload = nil }
            } catch let e as ClientStore.RequestError {
                // A Mac too old to know the command never answers it (it can't read the request id).
                fail(id, e.message.contains("did not answer") ? Self.unsupported : e.message)
            } catch {
                fail(id, "Couldn't send \(name). Try again.")
            }
        }
    }

    // MARK: Items

    private func append(name: String, isImage: Bool) -> UUID {
        let item = Item(name: name, isImage: isImage)
        items.append(item)
        notice = nil
        return item.id
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    private func fail(_ id: UUID, _ message: String) {
        update(id) { $0.state = .failed(message) }
    }
}

/// The pending pictures and files above the message field.
struct AttachmentChips: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var composer: AttachmentComposer

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(composer.items) { item in chip(item) }
                }
                .padding(.top, 10)
            }
            .scrollIndicators(.never)
            if let message = failure {
                Text(message).font(.footnote).foregroundStyle(JC.red)
            }
        }
        .padding(.horizontal, 14)
    }

    private var failure: String? {
        for item in composer.items { if case .failed(let m) = item.state { return m } }
        return composer.notice
    }

    @ViewBuilder
    private func chip(_ item: AttachmentComposer.Item) -> some View {
        let failed: Bool = { if case .failed = item.state { true } else { false } }()
        let uploading: Bool = { if case .uploading = item.state { true } else { false } }()
        ZStack(alignment: .topTrailing) {
            Button {
                if failed { composer.retry(item.id, store: computer?.store) }
            } label: {
                content(item)
                    .frame(height: 52)
                    .background(JC.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        if uploading {
                            ProgressView().controlSize(.small)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(QI.bg.opacity(0.6), in: RoundedRectangle(cornerRadius: QI.Metric.radiusButton, style: .continuous))
                        } else if failed {
                            Image(systemName: "arrow.clockwise").font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(JC.red.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.name)
            .accessibilityHint(failed ? "Tries the upload again" : "")
            Button { composer.remove(item.id) } label: {
                Image(systemName: "xmark.circle.fill").font(.body)
                    .symbolRenderingMode(.palette).foregroundStyle(QI.text, QI.bg.opacity(0.7))
            }
            .offset(x: 6, y: -6)
            .accessibilityLabel("Remove \(item.name)")
        }
        .padding(.trailing, 6)
    }

    @ViewBuilder
    private func content(_ item: AttachmentComposer.Item) -> some View {
        if let thumb = item.thumb {
            Image(uiImage: thumb).resizable().scaledToFill()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            HStack(spacing: 6) {
                Image(systemName: item.isImage ? "photo" : FileChips.icon(item.name))
                Text(item.name).font(.footnote).lineLimit(1).frame(maxWidth: 120, alignment: .leading)
            }
            .foregroundStyle(JC.text)
            .padding(.horizontal, 12)
        }
    }
}

/// The paperclip menu: photo library, camera, files, and a picture from the clipboard.
struct AttachMenuButton: View {
    @Environment(AppModel.self) private var model
    @Environment(Computer.self) private var computer: Computer?
    var composer: AttachmentComposer
    @State private var pickingPhotos = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var takingPhoto = false
    @State private var pickingFiles = false

    var body: some View {
        Menu {
            Button { pickingPhotos = true } label: { Label("Photo library", systemImage: "photo.on.rectangle") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { takingPhoto = true } label: { Label("Take photo", systemImage: "camera") }
            }
            Button { pickingFiles = true } label: { Label("Files", systemImage: "folder") }
            if UIPasteboard.general.hasImages {
                Button {
                    if let image = UIPasteboard.general.image { composer.add(image: image, store: computer?.store) }
                } label: { Label("Paste image", systemImage: "doc.on.clipboard") }
            }
        } label: {
            Image(systemName: "plus")
                .font(.title3)
                .foregroundStyle(JC.text)
                .frame(width: 40, height: 44)
        }
        .accessibilityLabel("Attach")
        .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: 6, matching: .images)
        .onChange(of: photos) {
            guard !photos.isEmpty else { return }
            composer.add(photos: photos, store: computer?.store)
            photos = []
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { composer.add(fileURLs: urls, store: computer?.store) }
        }
        .fullScreenCover(isPresented: $takingPhoto) {
            CameraPicker { image in
                if let image { composer.add(image: image, store: computer?.store) }
            }
            .ignoresSafeArea()
        }
    }
}

private struct CameraPicker: UIViewControllerRepresentable {
    var onPick: (UIImage?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            parent.onPick(info[.originalImage] as? UIImage)
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.dismiss()
        }
    }
}

/// Non-image files an owner message attached (paths inside the attachments folder that
/// `ReadableAttachments.split` leaves as text), found in the text and taken out of it.
enum OwnerFiles {
    static func extract(from text: String) -> (text: String, paths: [String]) {
        guard text.contains("/") else { return (text, []) }
        let chars = Array(text)
        var removed: [Range<Int>] = []
        var paths: [String] = []
        var i = 0
        while i < chars.count {
            guard chars[i] == "/", i == 0 || chars[i - 1].isWhitespace else { i += 1; continue }
            var j = i
            var raw = ""
            while j < chars.count, !chars[j].isWhitespace {
                if chars[j] == "\\", j + 1 < chars.count { j += 1 }
                raw.append(chars[j])
                j += 1
            }
            // Escaped spaces are part of the path, which the loop above already kept together.
            if ReadableAttachments.isAttachment(raw), !ReadableAttachments.isImage(raw) {
                removed.append(i..<j)
                if !paths.contains(raw) { paths.append(raw) }
            }
            i = max(j, i + 1)
        }
        guard !removed.isEmpty else { return (text, []) }
        var out = ""
        var k = 0
        for r in removed {
            out += String(chars[k..<r.lowerBound])
            k = r.upperBound
        }
        out += String(chars[k...])
        return (out.trimmingCharacters(in: .whitespacesAndNewlines), paths)
    }
}

/// A file the owner sent, shown as a chip that opens a preview (the Mac lets a preview read its
/// attachments folder; an older Mac answers with a short error in the sheet).
struct OwnerFileChip: View {
    var sessionID: SessionID
    var path: String
    @State private var open = false

    var body: some View {
        let name = ComputerPath.lastComponent(path)
        Button { open = true } label: {
            Label(name, systemImage: FileChips.icon(path))
                .font(.footnote.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 10).frame(height: 30)
                .background(Capsule().fill(JC.surface))
        }
        .buttonStyle(.plain).foregroundStyle(JC.accent)
        .sheet(isPresented: $open) { FilePreviewView(sessionID: sessionID, path: path) }
        .accessibilityLabel("File \(name)")
        .accessibilityHint("Opens a preview")
    }
}
