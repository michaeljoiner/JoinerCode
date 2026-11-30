import Foundation
import Testing
import JoinerProtocol
@testable import JoinerCore

/// Owner attachment paths in sent messages (lives in JoinerCore; this target is the one that links it).
@Suite struct ReadableAttachmentsTests {
    let dir = "/Users/me/Library/Application Support/JoinerCode/attachments"
    let escapedDir = #"/Users/me/Library/Application\ Support/JoinerCode/attachments"#

    @Test func escapedSpacesAreFoundAndUnescaped() {
        let s = ReadableAttachments.split("is some ui element underneath the dynamic island \(escapedDir)/pasted-1794801720-52C208.png")
        #expect(s.text == "is some ui element underneath the dynamic island")
        #expect(s.paths == ["\(dir)/pasted-1794801720-52C208.png"])
    }

    @Test func quotedAndPlainPathsCount() {
        let quoted = ReadableAttachments.split("look \"\(dir)/a.png\" and '\(dir)/b.jpg'")
        #expect(quoted.text == "look and")
        #expect(quoted.paths == ["\(dir)/a.png", "\(dir)/b.jpg"])
        let plain = ReadableAttachments.split("this one \(dir)/123-Screen Shot.png")
        #expect(plain.text == "this one")
        #expect(plain.paths == ["\(dir)/123-Screen Shot.png"])
    }

    @Test func severalPathsInOrderEachOnce() {
        let text = "three shots \(escapedDir)/p1.png \(escapedDir)/p2.png \(escapedDir)/p3.PNG \(escapedDir)/p1.png"
        let s = ReadableAttachments.split(text)
        #expect(s.text == "three shots")
        #expect(s.paths == ["\(dir)/p1.png", "\(dir)/p2.png", "\(dir)/p3.PNG"])
    }

    @Test func pickedImagesAtTheEndCountOutsideTheFolder() {
        // The file picker attaches the file where it is; the composer puts paths last.
        let s = ReadableAttachments.split(#"compare /Users/me/Desktop/Screen\ Shot.png /Users/me/notes.txt"#)
        #expect(s.paths == ["/Users/me/Desktop/Screen Shot.png"])
        #expect(s.text == "compare /Users/me/notes.txt")
        let only = ReadableAttachments.split("/Users/me/Desktop/a.png")
        #expect(only.text.isEmpty)
        #expect(only.paths == ["/Users/me/Desktop/a.png"])
    }

    @Test func otherPathsStayText() {
        for text in ["fix /Users/me/proj/Sources/App.swift please",
                     "the icon at /Users/me/proj/icon.png looks off, can you redo it",
                     "/goal finish the camera",
                     "no paths here"] {
            let s = ReadableAttachments.split(text)
            #expect(s.text == text)
            #expect(s.paths.isEmpty)
        }
    }

    @Test func attachmentInTheMiddleOfASentence() {
        let s = ReadableAttachments.split("see \(escapedDir)/x.png, it's cut off\non the right")
        #expect(s.paths == ["\(dir)/x.png"])
        #expect(s.text == "see, it's cut off\non the right")
    }

    @Test func toolStepReadingAnOwnerPictureLosesItsImages() {
        let image = ReadableImage(id: "i1", mediaType: "image/png", width: 10, height: 20)
        let read = ReadableTurn(id: "t", kind: .tool, text: "Read pasted.png", tool: "Read", images: [image],
                                call: ReadableToolCall(path: "\(dir)/pasted.png"))
        #expect(ReadableAttachments.hidingOwnerImages(read).images == nil)
        let picked = ReadableTurn(id: "t2", kind: .tool, text: "Read a.png", tool: "Read", images: [image],
                                  call: ReadableToolCall(path: "/Users/me/Desktop/a.png"))
        #expect(ReadableAttachments.hidingOwnerImages(picked).images == [image])
        let owner = ReadableTurn(id: "o", kind: .owner, text: "look /Users/me/Desktop/a.png")
        let owned = ReadableAttachments.ownerImages(in: [owner])
        #expect(ReadableAttachments.hidingOwnerImages(picked, owned: owned).images == nil)
        #expect(ReadableAttachments.readImages([owner, picked], owned: owned) == ["/Users/me/Desktop/a.png": image])
    }

    // MARK: Windows

    let win = #"C:\Users\me\AppData\Local\JoinerCode\attachments"#

    @Test func windowsAttachmentPathsAreAttachments() {
        #expect(ReadableAttachments.isAttachment(#"\#(win)\pasted-1.png"#))
        #expect(ReadableAttachments.isAttachment("C:/Users/me/AppData/Local/JoinerCode/attachments/a.png"))
        #expect(ReadableAttachments.isAttachment(#"d:\Data\joinercode\Attachments\a.png"#))
        #expect(ReadableAttachments.isAttachment(#"C:\Users\me\AppData\Local\JoinerCode/attachments\a.png"#))
        #expect(!ReadableAttachments.isAttachment(#"C:\Users\me\Desktop\a.png"#))
        #expect(!ReadableAttachments.isAttachment(#"Users\me\JoinerCode\attachments\a.png"#))
        #expect(!ReadableAttachments.isAttachment(#"CC:\JoinerCode\attachments\a.png"#))
        #expect(!ReadableAttachments.isAttachment(#"C:JoinerCode\attachments\a.png"#))
        #expect(ReadableAttachments.isImage(#"C:\Users\me.x\pic.JPG"#))
        #expect(!ReadableAttachments.isImage(#"C:\Users\me.png\notes"#))
    }

    @Test func windowsPathsInAMessageAreFound() {
        let s = ReadableAttachments.split(#"what is this \#(win)\pasted-1.png"#)
        #expect(s.text == "what is this")
        #expect(s.paths == [#"\#(win)\pasted-1.png"#])
        let fwd = ReadableAttachments.split("see C:/Users/me/AppData/Local/JoinerCode/attachments/b.webp, it's off")
        #expect(fwd.paths == ["C:/Users/me/AppData/Local/JoinerCode/attachments/b.webp"])
        #expect(fwd.text == "see, it's off")
        let quoted = ReadableAttachments.split(#"look "C:\Users\Jane Doe\AppData\Local\JoinerCode\attachments\c.jpg" here"#)
        #expect(quoted.paths == [#"C:\Users\Jane Doe\AppData\Local\JoinerCode\attachments\c.jpg"#])
        #expect(quoted.text == "look here")
    }

    @Test func windowsPathsWithSpacesOrEscapes() {
        let plain = ReadableAttachments.split(#"look C:\Users\Jane Doe\AppData\Local\JoinerCode\attachments\c.png"#)
        #expect(plain.paths == [#"C:\Users\Jane Doe\AppData\Local\JoinerCode\attachments\c.png"#])
        #expect(plain.text == "look")
        let esc = ReadableAttachments.split(ReadableAttachments.escaped(#"C:\Users\Jane Doe\AppData\Local\JoinerCode\attachments\d.png"#))
        #expect(esc.paths == [#"C:\Users\Jane Doe\AppData\Local\JoinerCode\attachments\d.png"#])
        #expect(esc.text == "")
    }

    @Test func windowsTrailingPickedImageAndOtherPathsStayText() {
        let picked = ReadableAttachments.split(#"compare C:\Users\me\Desktop\a.png"#)
        #expect(picked.paths == [#"C:\Users\me\Desktop\a.png"#])
        let mid = ReadableAttachments.split(#"open C:\Users\me\Desktop\a.png and fix it"#)
        #expect(mid.paths.isEmpty)
        let notPath = ReadableAttachments.split("ratio 16:9 and time 10:30")
        #expect(notPath.paths.isEmpty && notPath.text == "ratio 16:9 and time 10:30")
        let folder = ReadableAttachments.split(#"build in C:\src\app now"#)
        #expect(folder.paths.isEmpty)
    }

    @Test func windowsToolStepReadingAnOwnerPictureLosesItsImages() {
        let image = ReadableImage(id: "i1", mediaType: "image/png", width: 10, height: 20)
        let read = ReadableTurn(id: "t", kind: .tool, text: "Read pasted.png", tool: "Read", images: [image],
                                call: ReadableToolCall(path: #"\#(win)\pasted.png"#))
        #expect(ReadableAttachments.hidingOwnerImages(read).images == nil)
        let json = ReadableTurn(id: "t2", kind: .tool, text: "Read", tool: "Read", images: [image],
                                call: ReadableToolCall(input: #"{"file_path":"C:\\Users\\me\\AppData\\Local\\JoinerCode\\attachments\\p.png"}"#))
        #expect(ReadableAttachments.hidingOwnerImages(json).images == nil)
    }

    #if os(macOS)
    @Test func folderMatchesTheApp() {
        #expect(AttachmentFolder.url.path.hasSuffix("/" + ReadableAttachments.folder))
        #expect(ReadableAttachments.isAttachment(AttachmentFolder.url.appending(path: "x.png").path))
    }
    #endif
}
