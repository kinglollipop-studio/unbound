import Foundation
import Testing

@Test func transcriptScrollWritebackStaysInSwiftUIState() throws {
    let package = (0..<3).reduce(URL(filePath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    let chat = try String(contentsOf: package.appending(path: "Sources/OpenCodeKit/OCChat.swift"), encoding: .utf8)

    // The layout engine can write the position back while updating its graph.
    // Don't feed that write through the Observation registrar that the graph is using.
    #expect(chat.contains("@State private var position = ScrollPosition("))
    #expect(chat.contains(".scrollPosition($position)"))
    #expect(!chat.contains(".scrollPosition($viewport.position)"))
}
