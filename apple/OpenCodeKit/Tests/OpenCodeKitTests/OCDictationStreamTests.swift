#if os(iOS) || os(macOS)
import Foundation
import SwiftUI
import Testing
@testable import OpenCodeKit
#if os(iOS)
import UIKit
#endif

/// Someone who talks for minutes, with short and long pauses. One second of speech takes `second`.
@MainActor
final class Talker: OCDictationRecording {
    static let second = Duration.milliseconds(50)
    private static let word = 12_800 // 0.4 seconds of 16-bit samples at 16 kHz

    private let pcm: Data
    private let ends: [Int]
    /// How long ago the microphone was turned on, in seconds of speech. It ticks on the main actor,
    /// so on a busy machine the speaker slows down together with the app.
    private(set) var seconds = 0.0
    private var completion: (@MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void)?
    var words: Int { ends.count }

    init(words: Int) {
        var pcm = Data(), ends: [Int] = []
        func add(_ level: Int16, bytes: Int) {
            [Int16](repeating: level.littleEndian, count: bytes / 2).withUnsafeBytes { pcm.append(contentsOf: $0) }
        }
        for index in 0..<words {
            add(Int16(4_000 + index * 40), bytes: Self.word)
            ends.append(pcm.count)
            // A breath after each sentence, and now and then a long moment to think.
            if index % 12 == 11 { add(10, bytes: index % 96 == 95 ? 20 * 32_000 : 25_600) }
        }
        self.pcm = pcm
        self.ends = ends
    }

    /// The words in a clip, read back from how loud each one is.
    nonisolated static func transcript(of wav: Data) throws -> String {
        let samples = wav.dropFirst(44)
        var words: [Int] = []
        for offset in stride(from: samples.startIndex, to: samples.endIndex - 1, by: 3_200) {
            let level = Int(samples.withUnsafeBytes {
                Int16(littleEndian: $0.loadUnaligned(fromByteOffset: offset - samples.startIndex, as: Int16.self)).magnitude
            })
            guard level >= 4_000 else { continue }
            let word = (level - 4_000) / 40
            if words.last != word { words.append(word) }
        }
        guard !words.isEmpty else { throw OCTranscriptionError.noSpeech }
        return words.map(Self.name).joined(separator: " ")
    }

    nonisolated static func name(_ word: Int) -> String { "word\(word)." }
    static func text(_ count: Int) -> String { (0..<count).map(name).joined(separator: " ") }

    private var heard: Int { min(pcm.count, Int(seconds * 16_000) * 2) }
    var finished: Bool { heard == pcm.count }
    /// How many words were said at least this many seconds ago.
    func said(secondsAgo: Int) -> Int { ends.prefix { $0 <= heard - secondsAgo * 32_000 }.count }

    /// Everything said until now, with a word that was only begun.
    func spoken() throws -> String { try Self.transcript(of: OCVoiceWAV.file(Data(pcm.prefix(heard)))) }

    /// When this many words had been said, in seconds.
    func end(of count: Int) -> Double { count > 0 ? Double(ends[count - 1]) / 32_000 : 0 }

    func start(keeping kept: OCKeptRecording?,
               onCompletion: @escaping @MainActor (Result<OCVoiceRecorder.Recording, Error>) -> Void) async throws {
        completion = onCompletion
        Task { [weak self] in
            while (try? await Task.sleep(for: Self.second / 10)) != nil, let self { seconds += 0.1 }
        }
    }
    func capturedAudio(from offset: Int) async -> Data { pcm.prefix(heard).dropFirst(offset).withUnsafeBytes { Data($0) } }
    func stop() { completion?(.success(.init(pcm: Data(pcm.prefix(heard))))) }
    func cancel() {}
}

@MainActor
struct OCDictationStreamTests {
    private let model = OCModelReference(providerID: "studio-dictation", modelID: "cohere-transcribe-2.0-8bit")
    private let scope = OCDictationControl.Scope(server: UUID(), directory: "/workspace", context: "draft-a")

    /// Requests that hang, like one on a connection that stopped answering, and slow passes over whole passages.
    /// One at a time, because other tests need the main thread too.
    @Test(.serialized, arguments: ["steady", "hanging", "slow passages"])
    func wordsKeepAppearingUntilTheOwnerStops(_ link: String) async throws {
        let talker = Talker(words: 240)
        var draft = "Note:", requests = 0, latest = 0, stalls = 0
        let dictation = OCDictation(control: OCDictationControl(recorder: talker, liveInterval: Talker.second))
        dictation.start(scope: scope, to: .init(text: Binding(get: { draft }, set: { draft = $0 }), save: { true }, send: nil),
                        resolve: { model }, transcribe: { wav, _ in
            requests += 1
            if link == "hanging", requests % 40 == 39 { try await Task.sleep(for: .seconds(55)) }
            if link == "slow passages", wav.count > 40 * 32_000 { try await Task.sleep(for: Talker.second * 20) }
            return try Talker.transcript(of: wav)
        }, stalled: { stalls += 1 })
        await dictation.control.operation?.value
        while !talker.finished {
            let due = talker.said(secondsAgo: 12)
            latest = max(latest, draft.split(separator: " ").count - 1)
            guard latest >= due else {
                Issue.record("Only \(latest) of the \(due) words said by then were shown.")
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        dictation.leave()
        await dictation.settled()
        #expect(dictation.issue == nil)
        if link == "hanging" { #expect(stalls > 0) }
        if talker.finished { #expect(draft == "Note: " + Talker.text(talker.words)) }
    }

    /// A busy server answers after half a second to three seconds and not always in order, however fast the model is.
    /// On a weak link every clip waits for the one before it, so sending more of them only makes it worse.
    @Test(.serialized, arguments: [("busy server", 1.25), ("weak link", 2.5)])
    func newWordsAppearSoon(_ reason: String, within limit: Double) async throws {
        let talker = Talker(words: 160)
        var draft = "Note:", requests = 0, onTheirWay = 0, most = 0, linkFree = ContinuousClock.now
        let dictation = OCDictation(control: OCDictationControl(recorder: talker, liveInterval: Talker.second))
        dictation.start(scope: scope, to: .init(text: Binding(get: { draft }, set: { draft = $0 }), save: { true }, send: nil),
                        resolve: { model }, transcribe: { wav, _ in
            requests += 1
            onTheirWay += 1
            defer { onTheirWay -= 1 }
            most = max(most, onTheirWay)
            if reason == "busy server" {
                try await Task.sleep(for: Talker.second * [2, 3, 0.5][requests % 3])
            } else if wav.count < 40 * 32_000 {
                linkFree = max(linkFree, .now) + Talker.second * 0.4 * (Double(wav.count) / 32_000)
                try await Task.sleep(until: linkFree)
            }
            return try Talker.transcript(of: wav)
        })
        await dictation.control.operation?.value
        var shown = 0, looks = 0.0, behind = 0.0
        while !talker.finished {
            let now = draft.split(separator: " ").count - 1
            #expect(now >= shown, "Words that were shown went away.")
            shown = max(shown, now)
            // How long the first missing word has been missing.
            if talker.said(secondsAgo: 0) > shown { behind += talker.seconds - talker.end(of: shown + 1) }
            looks += 1
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(behind / looks < limit, "Words were \(behind / looks) seconds behind.")
        #expect(most <= 5)
        dictation.leave()
        await dictation.settled()
        #expect(draft == "Note: " + Talker.text(talker.words))
    }

    #if os(iOS)
    private struct Box: View {
        @State var draft: Draft
        let dictation: OCDictation

        var body: some View {
            TextField("Message", text: $draft.text, axis: .vertical).lineLimit(1...8)
                .ocShowsNewestWords(of: dictation)
                .padding()
        }
    }

    @Observable @MainActor final class Draft { var text = "" }

    @Test func theNewestWordsStayInViewUnlessTheOwnerScrollsUp() async throws {
        let draft = Draft(), talker = Talker(words: 160)
        let dictation = OCDictation(control: OCDictationControl(recorder: talker, liveInterval: Talker.second * 4))
        let host = UIHostingController(rootView: Box(draft: draft, dictation: dictation))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        let field = try #require(Self.textView(in: host.view))
        func hidden() -> CGFloat { max(0, field.contentSize.height - field.bounds.height) }

        dictation.start(scope: scope, to: .init(text: Binding(get: { draft.text }, set: { draft.text = $0 }), save: { true }, send: nil),
                        resolve: { model }, transcribe: { wav, _ in try Talker.transcript(of: wav) })
        await dictation.control.operation?.value
        var longest: CGFloat = 0
        while talker.said(secondsAgo: 0) < 120 {
            try await Task.sleep(for: .milliseconds(50))
            for _ in 0..<20 where field.contentOffset.y < hidden() - 1 { try await Task.sleep(for: .milliseconds(10)) }
            try #require(field.contentOffset.y >= hidden() - 1, "The newest words are out of view.")
            longest = max(longest, hidden())
        }
        #expect(longest > 100)

        field.contentOffset.y = 0
        while !talker.finished { try await Task.sleep(for: .milliseconds(50)) }
        dictation.leave()
        await dictation.settled()
        try await Task.sleep(for: .milliseconds(100))
        #expect(draft.text == Talker.text(talker.words))
        #expect(field.contentOffset.y == 0)
    }

    private static func textView(in view: UIView) -> UITextView? {
        if let field = view as? UITextView { return field }
        return view.subviews.lazy.compactMap(textView).first
    }
    #endif
}
#endif