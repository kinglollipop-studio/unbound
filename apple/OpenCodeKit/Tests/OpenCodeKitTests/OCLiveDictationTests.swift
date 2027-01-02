import Foundation
import Testing
@testable import OpenCodeKit

struct OCLiveDictationTests {
    private static let second = 32_000

    private static func audio(_ parts: (seconds: Double, level: Int16)...) -> Data {
        parts.reduce(into: Data()) { data, part in
            for index in 0..<Int(part.seconds * 16_000) {
                let sample = (index.isMultiple(of: 2) ? part.level : -part.level).littleEndian
                withUnsafeBytes(of: sample) { data.append(contentsOf: $0) }
            }
        }
    }

    @Test func waitsForEnoughAudioThenSendsEverythingSinceTheLastPause() {
        let live = OCLiveDictation()
        #expect(live.next(in: Self.audio((0.5, 4_000))) == nil)
        let short = Self.audio((2, 4_000), (0.5, 10), (0.5, 4_000))
        #expect(live.next(in: short) == .init(range: 0..<short.count, kind: .preview))
    }

    @Test func settlesSpeechAtAPauseAndContinuesAfterIt() throws {
        var live = OCLiveDictation()
        let pcm = Self.audio((5, 4_000), (0.6, 10), (2, 4_000))
        let first = try #require(live.next(in: pcm))
        #expect(first.kind == .settled)
        #expect((5 * Self.second..<Self.second * 56 / 10).contains(first.range.upperBound))
        #expect(first.range.upperBound.isMultiple(of: 2))
        let text1 = live.accept("First sentence. ", for: first)
        #expect(text1 == nil)

        let second = try #require(live.next(in: pcm))
        #expect(second == .init(range: first.range.upperBound..<pcm.count, kind: .preview))
        let text2 = live.accept("Second", for: second)
        #expect(text2 == "First sentence. Second")
        let text3 = live.accept("", for: second)
        #expect(text3 == "First sentence.")
    }

    @Test func boundsAClipWithoutAPauseAtItsQuietestMoment() throws {
        let live = OCLiveDictation()
        let steady = Self.audio((10, 4_000), (0.1, 2_000), (4, 4_000))
        #expect(live.next(in: steady)?.kind == .preview)
        let long = Self.audio((10, 4_000), (0.1, 2_000), (5, 4_000))
        #expect(live.next(in: long) == .init(range: 0..<10 * Self.second, kind: .settled))
    }

    @Test func recoveryDoesNotStartAtTheQuietestFrameUnlessItWasAPause() throws {
        var live = OCLiveDictation()
        let pcm = Self.audio((10, 4_000), (0.1, 2_000), (5, 4_000))
        let cut = try #require(live.next(in: pcm))
        #expect(cut.kind == .settled && !cut.endsAtPause)
        _ = live.accept("The call was", for: cut)
        let tail = try #require(live.next(in: pcm, settles: false))

        let accepted = live.acceptPreview("tom", for: tail)
        let preview = try #require(accepted)
        #expect(preview.text == "The call was tom")
        #expect(preview.restart == 0 && preview.settled.isEmpty)
    }

    @Test func aFinishedPassageReplacesItsLiveWordsAndIsNeverSentAgain() throws {
        var live = OCLiveDictation()
        let sentence = Self.audio((9, 4_000), (1, 10))
        let recording = (0..<30).reduce(into: Data()) { data, _ in data.append(sentence) }
        var passages = 0
        while let clip = live.next(in: Data(recording.dropFirst(live.base))), clip.kind != .preview {
            #expect(clip.range.count <= 60 * Self.second)
            if clip.kind == .passage { passages += 1 }
            _ = live.accept(clip.kind == .passage ? "Passage \(passages)." : "live", for: clip)
        }
        #expect(passages >= 4)
        #expect(live.base > 200 * Self.second)
        #expect(live.text.hasPrefix("Passage 1. Passage 2. Passage 3. Passage 4."))

        var last = 0
        while let clip = live.remaining(in: Data(recording.dropFirst(live.base))) {
            #expect(clip.range.count <= 60 * Self.second)
            _ = live.accept("End.", for: clip)
            last += 1
        }
        #expect(last >= 1)
        #expect(live.base == recording.count)
        #expect(!live.text.contains("live"))
    }

    @Test func liveWordsGoOnWhileAPassageGetsItsBetterPass() throws {
        var live = OCLiveDictation()
        let sentence = Self.audio((9, 4_000), (1, 10))
        let recording = (0..<8).reduce(into: Data()) { data, _ in data.append(sentence) }
        var said = 0, settledEnd = 0
        func settle(until seconds: Int) throws {
            while let clip = live.next(in: recording.prefix(seconds * Self.second), passages: false), clip.kind == .settled {
                said += 1
                settledEnd = clip.range.upperBound
                _ = live.accept("Live \(said).", for: clip)
            }
        }
        try settle(until: 50)
        let passage = try #require(live.next(in: recording))
        #expect(passage.kind == .passage)
        let covered = said

        // The better pass answers after more was said. It replaces only the words it covers.
        try settle(until: 80)
        #expect(said > covered)
        #expect(live.next(in: recording)?.range.count ?? 0 <= 60 * Self.second)
        _ = live.accept("Passage.", for: passage)
        #expect(live.base == passage.range.upperBound)
        #expect(live.text == (["Passage."] + (covered + 1...said).map { "Live \($0)." }).joined(separator: " "))
        // Speech that is settled already isn't sent as live words again.
        let more = Data(recording.dropFirst(live.base)) + Self.audio((2, 4_000))
        #expect(live.next(in: more)?.range.lowerBound == settledEnd - passage.range.upperBound)
        while let clip = live.remaining(in: Data(recording.dropFirst(live.base))) { _ = live.accept("End.", for: clip) }
        #expect(live.base == recording.count)
        #expect(!live.text.contains("Live"))
    }

    @Test func aPreviewThatOutlivesASettledPieceNeitherLosesNorRepeatsWords() throws {
        var live = OCLiveDictation()
        let recording = Self.audio((5, 4_000), (0.6, 10), (2, 4_000))
        let piece = try #require(live.next(in: recording))
        #expect(piece.kind == .settled)
        // While the piece is on its way, newer words are sent together with it.
        let preview = try #require(live.next(in: recording, settles: false))
        #expect(preview == .init(range: 0..<recording.count, kind: .preview))
        _ = live.accept("One two.", for: piece)
        #expect(live.accept("One two three", for: preview) == "One two three")
        let next = try #require(live.next(in: recording))
        #expect(next.kind == .preview && next.range.lowerBound == piece.range.upperBound)
        // A passage that takes over the piece leaves the audio after it where it was.
        _ = live.accept("One, two.", for: .init(range: 0..<piece.range.upperBound, kind: .passage))
        #expect(live.accept("three", for: next) == "One, two. Three")
        #expect(live.accept("One two three", for: preview) == nil)
    }

    @Test func shownWordsKeepTheirPunctuationUntilTheirPassageIsDone() throws {
        var live = OCLiveDictation()
        func preview(_ words: String, from start: Int = 0) -> String? {
            live.accept(words, for: .init(range: start * Self.second..<(start + 1) * Self.second, kind: .preview, base: live.base))
        }
        #expect(preview("About the delivery, she said it was.") == "About the delivery, she said it was.")
        // Only the last word was still open. A different word replaces the one that was shown.
        #expect(preview("About the delivery. She said it would arrive.") == "About the delivery, she said it would arrive.")
        #expect(preview("About the delivery: she said it would arrive. At ten, 5% off") == "About the delivery, she said it would arrive. At ten, 5% off")
        #expect(preview("About the delivery. She said it would arrive at ten, 5 off") == "About the delivery, she said it would arrive. At ten, 5 off")
        #expect(preview("About a delivery. She") == "About a delivery. She")
        #expect(preview("About the delivery. She said so. Then we left.") == "About the delivery. She said so. Then we left.")

        // Settling the first part changes nothing on screen either.
        let piece = OCLiveDictation.Clip(range: 0..<5 * Self.second, kind: .settled)
        _ = live.accept("About the delivery: she said so.", for: piece)
        #expect(preview("Then, we left early.", from: 5) == "About the delivery. She said so. Then we left early.")

        // The pass over the whole passage has the last word.
        _ = live.accept("About the delivery: she said so;", for: .init(range: piece.range, kind: .passage))
        #expect(preview("then, we left early today.") == "About the delivery: she said so; Then we left early today.")

        // A clip sent before a piece was settled can still continue it. What that shows stays too.
        _ = live.accept("Then we left early today. She waved.", for: .init(range: 0..<4 * Self.second, kind: .settled, base: live.base))
        #expect(preview("then we left early today, she waved, and") == "About the delivery: she said so; Then we left early today. She waved, and")
        #expect(preview("And we waved back.", from: 4) == "About the delivery: she said so; Then we left early today. She waved, and we waved back.")

        // The first moment after a pause is often heard without its capital.
        _ = live.accept("And we waved back.", for: .init(range: 4 * Self.second..<8 * Self.second, kind: .settled, base: live.base))
        #expect(preview("even when", from: 8)?.hasSuffix("She waved, and we waved back. Even when") == true)
        #expect(preview("Even when it rained.", from: 8)?.hasSuffix("She waved, and we waved back. Even when it rained.") == true)
    }

    @Test func audioFromALongOutageIsSettledBeforeNewWordsAreSent() {
        let live = OCLiveDictation()
        let recording = Self.audio((60, 4_000))
        #expect(live.next(in: recording)?.kind == .settled)
        #expect(live.next(in: recording, settles: false) == nil)
    }

    @Test func anEmptyPassageKeepsItsLiveWords() {
        var live = OCLiveDictation()
        _ = live.accept("Kept.", for: .init(range: 0..<Self.second, kind: .settled))
        _ = live.accept("", for: .init(range: 0..<Self.second, kind: .passage))
        #expect(live.text == "Kept.")
    }

    @Test func shorterOrEmptyAudioNeverReturnsAnOutOfBoundsPassage() {
        var live = OCLiveDictation()
        let clip = OCLiveDictation.Clip(range: 0..<45 * Self.second, kind: .settled)
        _ = live.accept("Settled speech.", for: clip)
        #expect(live.next(in: Data()) == nil)
        let shorter = Self.audio((10, 4_000))
        #expect(live.next(in: shorter) == nil)
        #expect(live.remaining(in: shorter) == .init(range: 0..<shorter.count, kind: .passage))
        let full = Self.audio((45, 4_000))
        #expect(live.next(in: full) == .init(range: 0..<45 * Self.second, kind: .passage))
        #expect(live.remaining(in: full) == .init(range: 0..<45 * Self.second, kind: .passage))

        var longer = OCLiveDictation()
        _ = longer.accept("Long.", for: .init(range: 0..<70 * Self.second, kind: .settled))
        let mid = Self.audio((65, 4_000))
        let next = longer.remaining(in: mid)
        #expect(next != nil && (next?.range.upperBound ?? Int.max) <= mid.count)
    }

    @Test func updatesLiveWordsInPlaceAndKeepsOtherEdits() {
        var draft = OCLiveDraft()
        let text1 = draft.apply("Hello", to: "Plan")
        #expect(text1 == "Plan Hello")
        let text2 = draft.apply("Hello world", to: "Plan Hello")
        #expect(text2 == "Plan Hello world")
        let text3 = draft.apply("Hello, world.", to: "Plan Hello world today")
        #expect(text3 == "Plan Hello, world. today")
        let text4 = draft.apply("Hello, all.", to: "New plan Hello, world.")
        #expect(text4 == "New plan Hello, all.")
        let text5 = draft.apply("Hello again.", to: "New plan Goodbye.")
        #expect(text5 == nil)
        let text6 = draft.apply("Hello again.", to: "New plan Hello, all.")
        #expect(text6 == "New plan Hello again.")
    }

    @Test(arguments: ["Plan Let’s meeting", "Plan Let’s meet.", "Plan (Let’s meet", "Plan Let’s eat", "PlanLet’s meet", "Plan "])
    func laterSpeechNeverChangesACorrection(correction: String) {
        var draft = OCLiveDraft()
        let shown = draft.apply("Let’s meet", to: "Plan")
        #expect(shown == "Plan Let’s meet")
        var noticed = draft
        let intact = noticed.follow(correction)
        #expect(!intact)
        let updated = draft.apply("Let’s meet at noon", to: correction)
        #expect(updated == nil)
    }

    @Test func dictationContinuesThroughEditsAroundTheLiveWords() {
        var draft = OCLiveDraft()
        let early = draft.follow("Typed before any live words")
        #expect(early)
        _ = draft.apply("Let’s meet", to: "Plan")
        for edit in ["Plan Let’s meet", "New plan Let’s meet", "New plan Let’s meet\n", "New plan Let’s meet\ntoday", "Let’s meet\ntoday"] {
            let intact = draft.follow(edit)
            #expect(intact)
        }
        let updated = draft.apply("Let’s meet at noon", to: "Let’s meet\ntoday")
        #expect(updated == "Let’s meet at noon\ntoday")
    }

    @Test func anEditPressedAgainstTheLiveWordsIsAnOwnerCorrection() {
        var draft = OCLiveDraft()
        _ = draft.apply("Let’s meet", to: "Plan")
        #expect(draft.apply("Let’s meet at noon", to: "Plan Let’s meetx") == nil)
    }

    @Test func simultaneousEditsOnBothSidesPreserveTheSingleLiveSpan() {
        var draft = OCLiveDraft()
        _ = draft.apply("call Dana", to: "Note")
        let finished = draft.apply("call Dana tomorrow", to: "Reminder: call Dana before leaving")
        #expect(finished == "Reminder: call Dana tomorrow before leaving")
    }

    @Test(arguments: ["Check ok now fine", "Check ok"])
    func aCorrectionCannotMoveThePreviewToAnOlderIdenticalWord(_ edit: String) {
        var draft = OCLiveDraft()
        #expect(draft.apply("ok", to: "Check ok now") == "Check ok now ok")
        let unchanged = draft.follow(edit)
        #expect(!unchanged)
        #expect(draft.apply("OK.", to: edit) == nil)
    }

    @Test func editsBeforeAndAfterKeepThePositionOfARepeatedPreview() {
        var draft = OCLiveDraft()
        #expect(draft.apply("ok", to: "Check ok now") == "Check ok now ok")
        #expect(draft.apply("OK.", to: "Please check ok now ok tomorrow") == "Please check ok now OK. tomorrow")
    }

    @Test func deletingTheTypedCopyDoesNotSettleTheLaterDictatedCopy() {
        var draft = OCLiveDraft()
        #expect(draft.apply("ok", to: "Check ok now") == "Check ok now ok")
        #expect(draft.apply("OK.", to: "Check now ok") == "Check now OK.")
    }

    @Test func aCanonicallyEquivalentOwnerEditStillKeepsItsExactSpelling() {
        var draft = OCLiveDraft()
        #expect(draft.apply("café", to: "Go to") == "Go to café")
        #expect(draft.apply("Café.", to: "Go to cafe\u{301}") == nil)
    }

    @Test func wordsReturnToTheirPlaceAfterAnEmptyUpdate() {
        var draft = OCLiveDraft()
        _ = draft.apply("Hello", to: "Plan")
        let cleared = draft.apply("", to: "Plan Hello today")
        #expect(cleared == "Plan  today")
        let returned = draft.apply("Hi", to: "Plan  today")
        #expect(returned == "Plan Hi today")
    }

    @Test func startsInAnEmptyDraftWithoutASpace() {
        var draft = OCLiveDraft()
        let text1 = draft.apply("Hello", to: "")
        #expect(text1 == "Hello")
        let text2 = draft.apply("", to: "Hello")
        #expect(text2 == "")
        let text3 = draft.apply("Hi", to: "")
        #expect(text3 == "Hi")
    }
}
