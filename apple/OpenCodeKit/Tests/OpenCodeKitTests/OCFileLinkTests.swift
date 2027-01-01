import Foundation
import Testing
@testable import OpenCodeKit

@MainActor struct OCFileLinkTests {
    private func links(_ markdown: String, files: Bool = true) -> [String] {
        OCTranscriptBlock.styled(markdown, files: files).runs.compactMap(\.link).map { OCFileLink.path(of: $0) ?? $0.absoluteString }
    }

    @Test func repliesKeepLinksToFilesOnlyWhereTheyOpen() {
        #expect(links("See [the plan](docs/plan.md)") == ["docs/plan.md"])
        #expect(links("See [the plan](docs/plan.md)", files: false).isEmpty)
        #expect(links("[Site](https://example.com/a)") == ["https://example.com/a"])
        #expect(links("[Notes](Notes.md:12)") == ["Notes.md:12"])
        #expect(links("[Mail](mailto:sam@example.com) [Run](javascript:alert) [Up](#top) [Folder](docs/)").isEmpty)
    }

    @Test func filesOpenOnlyInsideTheProject() {
        let project = "/home/sam/garden"
        #expect(OCFileLink.inProject("docs/plan.md", directory: project) == "docs/plan.md")
        #expect(OCFileLink.inProject("./docs/plan.md#L10-L20", directory: project) == "docs/plan.md")
        #expect(OCFileLink.inProject("/home/sam/garden/src/app.swift:42:7", directory: project) == "src/app.swift")
        #expect(OCFileLink.inProject("/home/sam/garden-old/app.swift", directory: project) == nil)
        #expect(OCFileLink.inProject("../secrets.txt", directory: project) == nil)
        #expect(OCFileLink.inProject("/etc/hosts", directory: project) == nil)
    }

    @Test(arguments: [
        ("<clips/Synthetic tone.m4a>", "clips/Synthetic tone.m4a"),
        ("<clips/Synthetic Hör #2.m4a>", "clips/Synthetic Hör #2.m4a"),
        ("clips/Synthetic%20H%C3%B6r%20%232.mp3", "clips/Synthetic Hör #2.mp3"),
        ("</fixture/clips/Synthetic Hör #2.wav>", "clips/Synthetic Hör #2.wav"),
        ("/fixture/clips/Synthetic%20H%C3%B6r%20%232.m4a", "clips/Synthetic Hör #2.m4a"),
        ("file:///fixture/clips/Synthetic%20H%C3%B6r%20%232.wav", "clips/Synthetic Hör #2.wav"),
        ("%23Sample.mp3", "#Sample.mp3"),
    ])
    func audioLinkNamesSurviveMarkdownAndProjectResolution(destination: String, expected: String) throws {
        let link = try #require(links("[Listen](\(destination))").first)
        #expect(OCFileLink.inProject(link, directory: "/fixture") == expected)
    }

    @Test func ordinaryAudioInTheMakeFolderStillUsesTheFileReader() {
        #expect(OCArtifactItem(link: "Artifacts/Clip.m4a", directory: "/fixture", title: "Fixture") == nil)
        #expect(OCArtifactItem(link: "Artifacts/Plan.md", directory: "/fixture", title: "Fixture") != nil)
    }

    @Test func headingsQuotesAndTablesKeepTheSameFileLinksAsParagraphs() throws {
        let line = "[Plan](docs/plan.md#L10) [Outside](../secrets.txt) [Run](javascript:alert) [Site](https://example.com)"
        let layout = OCReplyLayout("""
        \(line)

        # \(line)

        > \(line)

        | \(line) |
        | --- |
        | \(line) |
        """)
        func links(_ words: AttributedString) -> [URL] { words.runs.compactMap(\.link) }
        let expected = links(try #require(layout.pieces.first?.words))
        #expect(expected.compactMap(OCFileLink.path(of:)) == ["docs/plan.md#L10", "../secrets.txt"])
        #expect(expected.count == 3)
        #expect(expected.compactMap(OCFileLink.path(of:)).compactMap {
            OCFileLink.inProject($0, directory: "/fixture")
        } == ["docs/plan.md"])
        #expect(layout.pieces.count == 4)
        for piece in layout.pieces.dropFirst().dropLast() {
            let words = try #require(piece.words)
            #expect(links(words) == expected)
        }
        guard case .table(let table)? = layout.pieces.last?.block else {
            Issue.record("Expected a reply table")
            return
        }
        let chat = table.styled(files: true)
        #expect(links(chat.header[0].words) == expected && links(chat.rows[0][0].words) == expected)
        #expect(links(table.styled().rows[0][0].words) == expected.filter { $0.scheme == "https" })
    }
}
