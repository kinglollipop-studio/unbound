import Foundation
import Testing
@testable import OpenCodeKit

struct OCReplySpeechTests {
    @Test func readsProseAndLinkLabelsButNotDestinationsCodeOrTables() {
        let markdown = """
        # Results
        - Read the **[release notes](https://example.test/release_(1)?token=secret)**.
        - Open https://example.test/private?token=secret or <https://example.test/other>.

        | Unspoken header |
        | --------------- |
        | Unspoken value |

        ````swift
        let unspoken = "```"
        ````
        > Keep this quote.
        >
        > ~~~
        > quoted code
        > ~~~
        """
        let spoken = OCReplySpeechText.words(markdown)
        #expect(spoken == "Results\nRead the release notes.\nOpen or.\nKeep this quote.")
    }

    @Test func hasNothingToSayForACodeBlockOrRawURL() {
        #expect(OCReplySpeechText.words("    let secret = 1\n\nhttps://example.test?secret=1").isEmpty)
        #expect(OCReplySpeechText.words("[https://example.test](https://example.test/target)").isEmpty)
    }

    @Test func keepsSentencePunctuationAfterRemovingURLs() {
        #expect(OCReplySpeechText.words("Open https://example.test/download?token=hidden.") == "Open.")
        #expect(OCReplySpeechText.words("See <https://example.test/download?token=hidden>, then continue.") ==
                "See, then continue.")
        #expect(OCReplySpeechText.words("Really www.example.test/download?token=hidden?!") == "Really?!")
        #expect(OCReplySpeechText.words("Read [the guide](https://example.test/hidden_(1)?token=hidden).") ==
                "Read the guide.")
    }

    @Test func doesNotReadAnOnlyURLWithPunctuationOrAURLShapedLabel() {
        #expect(OCReplySpeechText.words("https://example.test/hidden?token=hidden.").isEmpty)
        #expect(OCReplySpeechText.words("<https://example.test/hidden?token=hidden>!").isEmpty)
        #expect(OCReplySpeechText.words("[https://example.test/hidden](https://example.test/elsewhere)?").isEmpty)
    }

    @Test func skipsFencesNestedUnderListsAndReadsTheFollowingItem() {
        let markdown = """
        - Review
          - Run these checks:
              ~~~~swift
              let privateText = "~~~"
              ~~~~
          - Then deploy.
        """
        #expect(OCReplySpeechText.words(markdown) == "Review\nRun these checks:\nThen deploy.")
    }

    @Test func skipsAFenceStartingOnTheBulletLine() {
        let markdown = "- ```sh\n  echo private\n  ```\n\nFollowing prose."
        #expect(OCReplySpeechText.words(markdown) == "Following prose.")
    }

    @Test func skipsInlineListFencesInRelatedContainers() {
        let numbered = "10) ~~~~sh\n    echo private\n    ~~~~\n11) Keep the second item."
        let nested = "- Outer\n  + ```sh\n    echo private\n    ```\n  + Keep nested prose."
        let quoted = "> - ```sh\n>   echo private\n>   ```\n>\n> Keep this quote."
        let unclosed = "- ```sh\n  echo private\n\nFollowing prose."
        #expect(OCReplySpeechText.words(numbered) == "Keep the second item.")
        #expect(OCReplySpeechText.words(nested) == "Outer\nKeep nested prose.")
        #expect(OCReplySpeechText.words(quoted) == "Keep this quote.")
        #expect(OCReplySpeechText.words(unclosed) == "Following prose.")
        #expect(OCReplySpeechText.words("- Keep `inline code`.") == "Keep inline code.")
    }

    @Test func readsTheLabelOfAMultilineLinkButNotItsDestinationOrTitle() {
        let markdown = """
        Read the **[release notes](
            https://example.test/private?token=secret
            "This is not a label"
        )** before continuing.

        - Open [the guide](
          <https://example.test/another>
          "Another title"
          ).
        """
        #expect(OCReplySpeechText.words(markdown) == "Read the release notes before continuing.\nOpen the guide.")
    }

    @Test func choosesOnlyTheNewSuccessfulReplyAndReadsItsTextInOrder() {
        var listen = OCLiveReplySpeech()
        _ = listen.accept(event("session.execution.started", sequence: 1), in: "chat")
        _ = listen.accept(event("session.step.started", sequence: 2, message: "interim"), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 3, message: "interim", ordinal: 0, text: "Working"), in: "chat")
        _ = listen.accept(event("session.step.ended", sequence: 4, message: "interim", finish: "tool-calls"), in: "chat")
        _ = listen.accept(event("session.step.started", sequence: 5, message: "answer"), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 6, message: "answer", ordinal: 0, text: "One"), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 7, message: "answer", ordinal: 2, text: "Two"), in: "chat")
        _ = listen.accept(event("session.step.ended", sequence: 8, message: "answer", finish: "stop"), in: "chat")
        let end = event("session.execution.succeeded", sequence: 9)
        #expect(listen.accept(end, in: "chat") == .init(id: "answer", words: "One\nTwo"))
        #expect(listen.accept(end, in: "chat") == nil)
        #expect(listen.accept(event("session.execution.started", sequence: 1), in: "chat") == nil)
        #expect(listen.accept(event("session.step.started", sequence: 5, message: "answer"), in: "chat") == nil)
        #expect(listen.accept(event("session.text.ended", sequence: 6, message: "answer", ordinal: 0, text: "One"), in: "chat") == nil)
        #expect(listen.accept(event("session.step.ended", sequence: 8, message: "answer", finish: "stop"), in: "chat") == nil)
        #expect(listen.accept(end, in: "chat") == nil)
    }

    @Test func doesNotSpeakALiveQuietReplySplitAcrossTextParts() {
        var listen = OCLiveReplySpeech()
        _ = listen.accept(event("session.execution.started", sequence: 1), in: "chat")
        _ = listen.accept(event("session.step.started", sequence: 2, message: "answer"), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 3, message: "answer",
                                ordinal: 0, text: "<quiet>Checked."), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 4, message: "answer",
                                ordinal: 1, text: "Nothing changed.</quiet>"), in: "chat")
        _ = listen.accept(event("session.step.ended", sequence: 5, message: "answer", finish: "stop"), in: "chat")
        #expect(listen.accept(event("session.execution.succeeded", sequence: 6), in: "chat") == nil)
    }

    @Test func aSplitQuietTailIsNotSpokenWithTheAnswer() {
        var listen = OCLiveReplySpeech()
        _ = listen.accept(event("session.execution.started", sequence: 1), in: "chat")
        _ = listen.accept(event("session.step.started", sequence: 2, message: "answer"), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 3, message: "answer",
                                ordinal: 0, text: "The spare key is in the blue drawer.\n\n<qui"), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 4, message: "answer",
                                ordinal: 1, text: "et>No update.</quiet>"), in: "chat")
        _ = listen.accept(event("session.step.ended", sequence: 5, message: "answer", finish: "stop"), in: "chat")
        #expect(listen.accept(event("session.execution.succeeded", sequence: 6), in: "chat")
                 == .init(id: "answer", words: "The spare key is in the blue drawer."))
    }

    @MainActor @Test func usesTheSameQuietPartsAsTheTranscriptWhenListeningToAMessage() throws {
        let quiet = try message("quiet", parts: ["<quiet>Checked.", "Nothing changed.</quiet>"])
        let example = "<quiet>Checked.</quiet>"
        let visible = try message("visible", parts: [example, "Next step."])
        #expect(OCReplySpeech.words(in: quiet).isEmpty)
        #expect(OCReplySpeech.words(in: visible) == OCReplySpeechText.spokenMarkdown(example) + "\nNext step.")
    }

    @Test func doesNotCatchUpAfterLeavingTheChatOrMissingTheStart() {
        let start = event("session.execution.started", sequence: 1)
        let step = event("session.step.started", sequence: 2, message: "answer")
        let text = event("session.text.ended", sequence: 3, message: "answer", ordinal: 0, text: "Old")
        let finish = event("session.step.ended", sequence: 4, message: "answer", finish: "stop")
        let end = event("session.execution.succeeded", sequence: 5)

        var listen = OCLiveReplySpeech()
        _ = listen.accept(start, in: nil)
        _ = listen.accept(step, in: "chat")
        _ = listen.accept(text, in: "chat")
        _ = listen.accept(finish, in: "chat")
        #expect(listen.accept(end, in: "chat") == nil)

        listen = OCLiveReplySpeech()
        _ = listen.accept(start, in: "chat")
        _ = listen.accept(step, in: "chat")
        _ = listen.accept(text, in: "chat")
        _ = listen.accept(finish, in: "chat")
        listen.reset()
        #expect(listen.accept(end, in: "chat") == nil)
    }

    @Test func doesNotSpeakAnInterruptedTurn() {
        var listen = OCLiveReplySpeech()
        _ = listen.accept(event("session.execution.started", sequence: 1), in: "chat")
        _ = listen.accept(event("session.step.started", sequence: 2, message: "answer"), in: "chat")
        _ = listen.accept(event("session.text.ended", sequence: 3, message: "answer", ordinal: 0, text: "Interrupted"), in: "chat")
        _ = listen.accept(event("session.step.ended", sequence: 4, message: "answer", finish: "stop"), in: "chat")
        #expect(listen.accept(event("session.execution.interrupted", sequence: 5), in: "chat") == nil)
        #expect(listen.accept(event("session.execution.succeeded", sequence: 6), in: "chat") == nil)
    }

    @Test func ignoresTextFromAnotherConversation() {
        var listen = OCLiveReplySpeech()
        _ = listen.accept(event("session.execution.started", sequence: 1), in: "chat")
        _ = listen.accept(event("session.step.started", sequence: 2, message: "answer"), in: "chat")
        _ = listen.accept(event("session.text.ended", session: "other", sequence: 3, message: "answer",
                                ordinal: 0, text: "Not your chat"), in: "chat")
        _ = listen.accept(event("session.step.ended", sequence: 4, message: "answer", finish: "stop"), in: "chat")
        #expect(listen.accept(event("session.execution.succeeded", sequence: 5), in: "chat") == nil)
    }

    @MainActor @Test func aLateCompletionCannotDismissTheReplacement() throws {
        let audio = TestSpeech()
        let (store, suite) = try defaults()
        defer { store.removePersistentDomain(forName: suite) }
        let listen = OCReplySpeech(profile: UUID().uuidString, defaults: store, output: audio)
        listen.sceneChanged(active: true, background: false)
        let first = try message("first", text: "Read this.")
        let second = try message("second", text: "Then read this.")

        listen.listen(to: first)
        listen.listen(to: second)
        audio.completions.first?()
        #expect(listen.playing == "second")
        #expect(audio.words == ["Read this.", "Then read this."])
        #expect(audio.stops == 1)
        audio.completions.last?()
        #expect(listen.playing == nil)
    }

    @MainActor @Test func preferencesAreOptInAndStayWithThisServerOnThisDevice() throws {
        let (store, suite) = try defaults()
        defer { store.removePersistentDomain(forName: suite) }
        let audio = TestSpeech()
        let profile = "https://paired.example"
        let listen = OCReplySpeech(profile: profile, defaults: store, output: audio)
        #expect(!listen.automatic)
        #expect(listen.speed == 1)
        #expect(listen.voiceID == nil)

        listen.automatic = true
        listen.speed = 2.25
        listen.voiceID = "test-voice"

        let reopened = OCReplySpeech(profile: profile, defaults: store, output: audio)
        let other = OCReplySpeech(profile: UUID().uuidString, defaults: store, output: audio)
        #expect(reopened.automatic)
        #expect(reopened.effectiveSpeed == 2)
        #expect(reopened.voiceID == "test-voice")
        #expect(!other.automatic)
    }

    @MainActor @Test func pairingAgainAtTheSameOriginKeepsListenPreferences() throws {
        let (store, suite) = try defaults()
        defer { store.removePersistentDomain(forName: suite) }
        let audio = TestSpeech()
        let server = try #require(URL(string: "https://paired.example"))
        let first = try OCAPI(baseURL: server, token: "fixture-original")
        let old = OCReplySpeech(profile: first.baseURL.absoluteString, defaults: store, output: audio)
        old.automatic = true
        old.speed = 1.5
        old.voiceID = "fixture-voice"

        let repaired = try OCAPI(baseURL: server, token: "fixture-replacement")
        #expect(repaired.scopeID != first.scopeID)
        let replacement = OCReplySpeech(profile: repaired.baseURL.absoluteString, defaults: store, output: audio)
        #expect(replacement.automatic)
        #expect(replacement.speed == 1.5)
        #expect(replacement.voiceID == "fixture-voice")
    }

    @MainActor @Test func tracksANewTurnWhileSpeakingAndDoesNotQueueItWhenStillBusy() throws {
        let (store, suite) = try defaults()
        defer { store.removePersistentDomain(forName: suite) }
        let audio = TestSpeech()
        let listen = OCReplySpeech(profile: UUID().uuidString, defaults: store, output: audio)
        listen.automatic = true
        listen.sceneChanged(active: true, background: false)

        listen.listen(to: try message("previous", text: "Previous"))
        let first = turn(from: 1, id: "new", text: "New")
        for frame in first.dropLast() { listen.accept(frame, in: "chat", canStart: true) }
        audio.completions.last?()
        listen.accept(try #require(first.last), in: "chat", canStart: true)
        #expect(audio.words == ["Previous", "New"])

        let second = turn(from: 6, id: "busy", text: "Not queued")
        for frame in second { listen.accept(frame, in: "chat", canStart: true) }
        audio.completions.last?()
        listen.accept(try #require(second.last), in: "chat", canStart: true)
        #expect(audio.words == ["Previous", "New"])
        #expect(listen.playing == nil)
    }

    @MainActor @Test func navigationAndReconnectKeepPlayingButBackgroundStops() throws {
        let (store, suite) = try defaults()
        defer { store.removePersistentDomain(forName: suite) }
        let audio = TestSpeech()
        let listen = OCReplySpeech(profile: UUID().uuidString, defaults: store, output: audio)
        listen.sceneChanged(active: true, background: false)
        listen.listen(to: try message("old", text: "Keep playing"))
        listen.conversationHidden("chat")
        listen.forgetLiveTurn()
        #expect(listen.playing == "old")
        listen.sceneChanged(active: false, background: false)
        #expect(listen.playing == "old")
        listen.sceneChanged(active: false, background: true)
        #expect(listen.playing == nil)
        #expect(audio.stops == 1)
    }

    @MainActor @Test func autoReadingRequiresAContinuouslyVisibleForegroundChat() throws {
        let (store, suite) = try defaults()
        defer { store.removePersistentDomain(forName: suite) }
        let audio = TestSpeech()
        let listen = OCReplySpeech(profile: UUID().uuidString, defaults: store, output: audio)
        listen.automatic = true
        for frame in turn(from: 1, id: "hidden", text: "May not read") {
            listen.accept(frame, in: "chat", canStart: true)
        }
        #expect(audio.words.isEmpty)

        listen.sceneChanged(active: true, background: false)
        let occluded = turn(from: 6, id: "occluded", text: "May not catch up")
        for frame in occluded.dropLast() { listen.accept(frame, in: "chat", canStart: true) }
        listen.conversationHidden("chat")
        listen.accept(try #require(occluded.last), in: "chat", canStart: true)
        #expect(audio.words.isEmpty)

        let interrupted = turn(from: 11, id: "busy", text: "May not take the microphone")
        for frame in interrupted.dropLast() { listen.accept(frame, in: "chat", canStart: true) }
        listen.accept(try #require(interrupted.last), in: "chat", canStart: false)
        listen.accept(try #require(interrupted.last), in: "chat", canStart: true)
        #expect(audio.words.isEmpty)

        let background = turn(from: 16, id: "background", text: "May not read after returning")
        for frame in background.dropLast() { listen.accept(frame, in: "chat", canStart: true) }
        listen.sceneChanged(active: false, background: true)
        listen.sceneChanged(active: true, background: false)
        listen.accept(try #require(background.last), in: "chat", canStart: true)
        #expect(audio.words.isEmpty)
    }

    private func defaults() throws -> (UserDefaults, String) {
        let suite = "listen-tests.\(UUID().uuidString)"
        return (try #require(UserDefaults(suiteName: suite)), suite)
    }

    private func message(_ id: String, text: String) throws -> OCMessage {
        try message(id, parts: [text])
    }

    private func message(_ id: String, parts: [String]) throws -> OCMessage {
        let content: [OCValue] = parts.map { ["type": "text", "text": .string($0)] }
        return try OCMessage(raw: ["id": .string(id), "type": "assistant", "finish": "stop", "content": .array(content)])
    }

    private func event(_ kind: String, session: String = "chat", sequence: Int, message: String? = nil,
                       ordinal: Int? = nil, text: String? = nil, finish: String? = nil) -> OCValue {
        ["type": .string(kind), "durable": ["aggregateID": .string(session), "seq": .number(Decimal(sequence))],
         "data": ["sessionID": .string(session), "assistantMessageID": message.map(OCValue.string) ?? .null,
                  "ordinal": ordinal.map { .number(Decimal($0)) } ?? .null, "text": text.map(OCValue.string) ?? .null,
                  "finish": finish.map(OCValue.string) ?? .null]]
    }

    private func turn(from sequence: Int, id: String, text: String) -> [OCValue] {
        [event("session.execution.started", sequence: sequence),
         event("session.step.started", sequence: sequence + 1, message: id),
         event("session.text.ended", sequence: sequence + 2, message: id, ordinal: 0, text: text),
         event("session.step.ended", sequence: sequence + 3, message: id, finish: "stop"),
         event("session.execution.succeeded", sequence: sequence + 4)]
    }
}

@MainActor private final class TestSpeech: OCReplySpeechOutput {
    var words: [String] = []
    var completions: [@MainActor @Sendable () -> Void] = []
    var stops = 0

    func speak(_ words: String, voiceID: String?, speed: Double, complete: @escaping @MainActor @Sendable () -> Void) {
        self.words.append(words)
        completions.append(complete)
    }

    func stop() { stops += 1 }
}
