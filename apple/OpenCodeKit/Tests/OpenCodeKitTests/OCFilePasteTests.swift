import Foundation
import Testing
import UniformTypeIdentifiers
@testable import OpenCodeKit

@Suite("Pasted files")
struct OCFilePasteTests {
    // The Messages row is the clipboard that pasted a path instead of the recording.
    @Test(arguments: [
        (["com.apple.m4a-audio", "public.file-url", "public.utf8-plain-text"], "com.apple.m4a-audio"),
        (["public.file-url", "public.utf8-plain-text", "com.adobe.pdf"], "com.adobe.pdf"),
        (["public.png"], "public.png"),
        (["public.utf16-plain-text", "public.file-url", "com.apple.m4a-audio"], "com.apple.m4a-audio"),
        (["public.url", "public.utf8-plain-text", "com.apple.m4a-audio"], "com.apple.m4a-audio"),
        (["public.file-url", "public.plain-text"], "public.plain-text"),
    ])
    func attachesFilesAndPictures(offered: [String], expected: String) {
        #expect(OCPasteContent.fileType(in: offered)?.identifier == expected)
    }

    @Test(arguments: [
        ["public.utf8-plain-text"], ["public.url"], ["public.url", "public.utf8-plain-text"],
        ["public.html", "public.utf8-plain-text"], ["public.rtf", "public.png"], ["public.file-url"],
        ["public.file-url", "public.utf8-plain-text"], [],
    ])
    func leavesTextAndLinksInTheMessage(offered: [String]) {
        #expect(OCPasteContent.fileType(in: offered) == nil)
    }

    @Test func keepsTheRecordingsNameAndType() throws {
        // The system hands MPEG-4 audio over with a video extension.
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("sound".utf8).write(to: url)
        let type = try #require(UTType("com.apple.m4a-audio"))

        let named = try OCAttachmentImport.offered(url, as: type, name: "Feedback.m4a")
        #expect(named.name == "Feedback.m4a" && named.isRecording && !named.mime.hasPrefix("video/"))
        let unnamed = try OCAttachmentImport.offered(url, as: type, name: "MPEG-4 audio")
        #expect(unnamed.name == "MPEG-4 audio.m4a" && unnamed.mime.hasPrefix("audio/"))
        #expect(try OCAttachmentImport.offered(url, as: type, name: "Meeting 1.2").name == "Meeting 1.2.m4a")
        #expect(try OCAttachmentImport.offered(url, as: type).name.hasSuffix(".m4a"))
        #expect(try OCAttachmentImport.offered(url, as: .pdf, name: "Report 1.2").name == "Report 1.2.pdf")
        #expect(try OCAttachmentImport.offered(url, as: .plainText, name: "list.csv").name == "list.csv")
    }
}
