import Testing
@testable import OpenCodeKit

@MainActor
struct OCCopyFeedbackTests {
    @Test func failureNeverShowsAReceipt() {
        let feedback = OCCopyFeedback()
        feedback.copy("first copy", key: "code", write: { _ in true })
        #expect(feedback.isCopied("code"))
        let task = feedback.copy("fixture", key: "code", write: { _ in false })
        #expect(task == nil)
        #expect(!feedback.isCopied("code"))
    }

    @Test func aSecondCopyRestartsTheReceiptWithoutMarkingOtherCodeBlocks() async {
        let feedback = OCCopyFeedback()
        let first = AsyncStream<Void>.makeStream(), second = AsyncStream<Void>.makeStream()
        var clipboard = ""
        let write: (String) -> Bool = { clipboard = $0; return true }
        let initial = feedback.copy("original", key: "message.1", write: write) {
            for await _ in first.stream { break }
        }
        #expect(clipboard == "original")
        #expect(feedback.isCopied("message.1"))
        let repeated = feedback.copy("updated while streaming", key: "message.1", write: write) {
            for await _ in second.stream { break }
        }
        #expect(clipboard == "updated while streaming")
        first.continuation.finish()
        await initial?.value
        #expect(feedback.isCopied("message.1"))
        #expect(!feedback.isCopied("message.2"))
        second.continuation.finish()
        await repeated?.value
        #expect(!feedback.isCopied("message.1"))
    }

    @Test func theSameTranscriptKeepsTheReceiptWhenAReplyIsRebuilt() throws {
        let transcript = OCOpenedParts()
        let code = "```text\nfixture\n```"
        let growing = try #require(OCReplyLayout(code, writing: true).pieces.first)
        transcript.copyFeedback.copy("fixture", key: "message.\(growing.id)", write: { _ in true })

        let rebuilt = try #require(OCReplyLayout(code + "\n\nMore words have arrived.").pieces.first)
        #expect(transcript.copyFeedback.isCopied("message.\(rebuilt.id)"))
    }
}
