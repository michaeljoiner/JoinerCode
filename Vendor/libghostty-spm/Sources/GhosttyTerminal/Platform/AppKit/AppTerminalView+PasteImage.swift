//
//  AppTerminalView+PasteImage.swift
//  libghostty-spm
//
//  ⌘V with a picture on the pasteboard. Ghostty's paste binding reads text
//  only, so a picture copied in a browser pasted nothing, and a screenshot
//  copied from its thumbnail pasted the path of a temporary file that macOS
//  deletes moments later (in a folder other programs may not read anyway).
//  Both are staged through `TerminalFileStaging` and paste as that path,
//  like a dropped image.
//

#if !canImport(UIKit) && canImport(AppKit)
    import AppKit
    import UniformTypeIdentifiers

    extension AppTerminalView {
        /// What a paste of `pasteboard` should stage instead of handing Ghostty
        /// text: picture data, or files that only live in a temporary folder.
        enum PasteStaging: Equatable {
            case image(NSPasteboard.PasteboardType)
            case files([URL])
        }

        func pasteStaging(from pasteboard: NSPasteboard) -> PasteStaging? {
            guard drop.acceptsFiles else { return nil }
            let files = (pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true],
            ) as? [URL]) ?? []
            let picture = pasteboard.availableType(from: Self.imageDropTypes)
            if !files.isEmpty {
                guard files.contains(where: Self.isTransient) else { return nil }
                // A screenshot thumbnail carries the picture as well; take that over a file read.
                if files.count == 1, let picture { return .image(picture) }
                return .files(files)
            }
            guard let picture else { return nil }
            // Text wins (an app may add a rendering of copied text); a browser's
            // copied image carries only its address, and the picture wins over that.
            if let string = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !string.isEmpty, !Self.isBareLink(string)
            {
                return nil
            }
            return .image(picture)
        }

        /// Stages and pastes the pasteboard's picture or temporary files.
        /// False when there is nothing of that kind, so the text paste runs.
        func pasteStagedContent(from pasteboard: NSPasteboard = .general) -> Bool {
            switch pasteStaging(from: pasteboard) {
            case let .image(type):
                guard let (data, utType) = Self.encodedImage(in: pasteboard, type: type) else { return false }
                TerminalFileStaging.stage(data: data, name: "pasted", type: utType) { [weak self] path in
                    guard let self, let path else {
                        TerminalDebugLog.log(.input, "paste skipped: the image could not be staged")
                        return
                    }
                    TerminalDebugLog.log(.input, "paste image bytes=\(data.count)")
                    _ = surface?.paste(text: path)
                }
                return true
            case let .files(urls):
                // Read now: the temporary file may be gone by the time a program opens it.
                let copies = urls.map { url in
                    (try? Data(contentsOf: url)).map { (data: $0, url: url) }
                }
                guard copies.allSatisfy({ $0 != nil }) else { return false }
                let gather = StagedPaths(count: copies.count)
                for (i, copy) in copies.enumerated() {
                    guard let copy else { continue }
                    let type = UTType(filenameExtension: copy.url.pathExtension) ?? .data
                    let name = copy.url.deletingPathExtension().lastPathComponent
                    TerminalFileStaging.stage(data: copy.data, name: name, type: type) { [weak self] path in
                        guard let text = gather.fill(i, path), let self else { return }
                        _ = surface?.paste(text: text)
                    }
                }
                return true
            case nil:
                return false
            }
        }

        /// Paths staged one by one, pasted together once the last arrives.
        @MainActor
        final class StagedPaths {
            private var paths: [String?]
            private var remaining: Int
            init(count: Int) { paths = .init(repeating: nil, count: count); remaining = count }

            /// The space-joined paths when this was the last one, else nil.
            func fill(_ i: Int, _ path: String?) -> String? {
                paths[i] = path
                remaining -= 1
                guard remaining == 0 else { return nil }
                let text = paths.compactMap(\.self).joined(separator: " ")
                return text.isEmpty ? nil : text
            }
        }

        /// A file in a folder macOS empties on its own (screenshot thumbnails,
        /// files promised by another app).
        static func isTransient(_ url: URL) -> Bool {
            let path = url.standardizedFileURL.path
            return path.contains("/TemporaryItems/") || path.contains("/NSIRD_")
        }

        static func isBareLink(_ s: String) -> Bool {
            guard !s.contains(where: \.isWhitespace), let url = URL(string: s), let scheme = url.scheme?.lowercased() else {
                return false
            }
            return ["http", "https", "data", "blob", "file"].contains(scheme)
        }
    }
#endif
