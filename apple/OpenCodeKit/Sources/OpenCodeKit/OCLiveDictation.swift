import Foundation

/// Splits a recording that is still growing into short clips.
/// Cohere Transcribe 2 reads whole clips, so the words since the last pause are
/// transcribed again as they grow. Audio before that pause is settled once, and
/// each finished passage of up to a minute gets one better pass as a whole. No
/// request grows with the length of the recording.
struct OCLiveDictation {
    struct Clip: Equatable {
        enum Kind { case preview, settled, passage }

        /// Bytes in the audio after `base`.
        let range: Range<Int>
        let kind: Kind
        /// Where that audio started in the recording when the clip was cut.
        var base = 0
        /// A quietest-frame fallback bounds a request, but isn't safe to restart at.
        var endsAtPause = false
    }

    struct Preview {
        let text: String
        let settled: String
        let restart: Int
    }

    private struct Piece {
        var words: String
        var end: Int
        let endsAtPause: Bool
    }

    private static let bytesPerSecond = 16_000 * 2
    private static let frameBytes = bytesPerSecond / 10
    static let liveMinimum = bytesPerSecond * 6 / 10
    // Cohere recommends clips of at least four seconds for language detection.
    private static let settleFrames = 40...150
    private static let passageFrames = 450...600
    private static let pauseFrames = 3
    /// Longer audio is settled piece by piece first, for example after the server was away.
    private static let longestPreview = bytesPerSecond * 20

    /// Where the current passage starts in the recording. Earlier audio is done.
    private(set) var base: Int
    private let origin: Int
    private var start = 0
    private var finished: [Piece] = []
    private var settled: [Piece] = []
    /// The live words after the settled ones, as the draft shows them.
    private var shown: [String] = []

    init(from base: Int = 0) {
        self.base = base
        origin = base
    }

    var text: String { (finished + settled).map(\.words).filter { !$0.isEmpty }.joined(separator: " ") }

    /// A flat signal or a single isolated sample is not usable speech.
    static func isSilence(_ pcm: Data) -> Bool {
        pcm.withUnsafeBytes { bytes in
            let count = bytes.count / 2
            guard count >= 2 else { return true }
            func sample(_ index: Int) -> Int16 {
                Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
            }
            let baseline = sample(0) == sample(count - 1) ? sample(0) : sample(count / 2)
            guard let first = (0..<count).first(where: { sample($0) != baseline }) else { return true }
            return (first + 1..<count).allSatisfy { sample($0) == baseline }
        }
    }

    /// Evidence for keeping an empty transcript retryable, not a filter before transcription.
    /// Compare each 20 ms frame with this clip's quiet frames, not an absolute microphone level.
    @concurrent
    static func risesAboveNoiseFloor(_ pcm: Data) async -> Bool {
        let frame = bytesPerSecond / 50
        let powers = pcm.withUnsafeBytes { bytes in
            (0..<(bytes.count / frame)).map { index in
                var power: Int64 = 0
                let start = index * frame
                for offset in stride(from: start, to: start + frame, by: 2) {
                    let sample = Int64(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                    power += sample * sample
                }
                return power
            }
        }
        guard powers.count >= 5, !Task.isCancelled else { return false }
        let floor = max(Int64(frame / 2), powers.sorted()[powers.count / 5])
        var strong = 0
        for (index, power) in powers.enumerated() {
            // Four of the last six frames at least 6 dB above the floor. An isolated click
            // is not evidence, and brief unvoiced gaps don't erase a sustained rise.
            if power > floor * 4 { strong += 1 }
            if index >= 6, powers[index - 6] > floor * 4 { strong -= 1 }
            if strong >= 4 { return true }
        }
        return false
    }

    /// The next clip while recording, from 16 kHz mono 16-bit PCM after `base`.
    /// Leaves out passages, or audio to settle, while one of those is still on its way.
    func next(in audio: Data, passages: Bool = true, settles: Bool = true) -> Clip? {
        if passages, let passage = settledPassage(in: audio) { return passage }
        guard audio.count - start >= Self.liveMinimum else { return nil }
        if settles, let cut = Self.pause(in: audio, from: start, frames: Self.settleFrames) {
            return Clip(range: start..<cut.offset, kind: .settled, base: base, endsAtPause: cut.quiet)
        }
        guard audio.count - start <= Self.longestPreview else { return nil }
        return Clip(range: start..<audio.count, kind: .preview, base: base)
    }

    /// The next clip after recording stops, or nil when everything is transcribed.
    func remaining(in audio: Data) -> Clip? {
        guard !audio.isEmpty else { return nil }
        if let passage = settledPassage(in: audio) { return passage }
        if audio.count <= Self.passageFrames.upperBound * Self.frameBytes {
            return Clip(range: 0..<audio.count, kind: .passage, base: base)
        }
        if start > 0, start <= audio.count { return Clip(range: 0..<start, kind: .passage, base: base) }
        let cut = Self.pause(in: audio, from: 0, frames: Self.passageFrames)?.offset ?? audio.count
        return Clip(range: 0..<cut, kind: .passage, base: base)
    }

    /// Records a finished clip. Returns the live text for a preview. Other clips
    /// return nil, because the audio after them still needs a first pass. Speech
    /// settled while a passage was on its way stays live after it. A preview follows
    /// only the words before its own audio, which may be settled by now.
    mutating func accept(_ transcript: String, for clip: Clip) -> String? {
        let words = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        switch clip.kind {
        case .preview:
            return acceptPreview(words, for: clip)?.text
        case .settled:
            let steady = Self.steady(words, after: shown)
            shown = Array(shown.dropFirst(steady.count))
            start = clip.range.upperBound + clip.base - base
            settled.append(.init(words: steady.joined(separator: " "), end: start, endsAtPause: clip.endsAtPause))
        case .passage:
            let end = clip.range.upperBound
            let covered = settled.prefix { $0.end <= end }
            if words.isEmpty {
                finished += covered.map { .init(words: $0.words, end: base + $0.end, endsAtPause: $0.endsAtPause) }
            } else {
                let pause = covered.last.map { $0.end == end && $0.endsAtPause } ?? false
                finished.append(.init(words: words, end: base + end, endsAtPause: pause))
            }
            settled = settled.dropFirst(covered.count).map {
                .init(words: $0.words, end: $0.end - end, endsAtPause: $0.endsAtPause)
            }
            base += end
            start = max(0, start - end)
        }
        return nil
    }

    mutating func acceptPreview(_ transcript: String, for clip: Clip) -> Preview? {
        let first = clip.range.lowerBound + clip.base - base
        guard first == 0 || settled.contains(where: { $0.end == first }) else { return nil }
        let before = settled.prefix { $0.end <= first }
        let since = settled.dropFirst(before.count).flatMap { Self.split($0.words) }
        let earlier = finished + before.map { Piece(words: $0.words, end: base + $0.end, endsAtPause: $0.endsAtPause) }
        let earlierText = earlier.map(\.words).filter { !$0.isEmpty }
        var steady = Self.steady(transcript, after: since + shown)
        // The first moment after a pause is often heard without its capital.
        if let word = steady.first, word == word.lowercased(), let end = earlierText.last?.last, ".!?".contains(end) {
            steady[0] = word.prefix(1).uppercased() + word.dropFirst()
        }
        shown = Array(steady.dropFirst(since.count))
        // The last settled word was still open too. Later previews start after it and repeat this look.
        if let last = since.last, steady.count >= since.count, Self.bare(steady[since.count - 1]) == Self.bare(last),
           let piece = settled.lastIndex(where: { !$0.words.isEmpty }) {
            settled[piece].words = settled[piece].words.dropLast(last.count) + steady[since.count - 1]
        }
        let text = (earlierText + steady).joined(separator: " ")
        guard let pause = earlier.lastIndex(where: \.endsAtPause) else {
            return .init(text: text, settled: "", restart: origin)
        }
        return .init(text: text, settled: earlier[...pause].map(\.words).filter { !$0.isEmpty }.joined(separator: " "),
                     restart: earlier[pause].end)
    }

    /// Each live clip hears a little more and may punctuate the same words differently. Those words keep
    /// the look they have in the draft until their passage gets its better pass. The last word was cut
    /// off by the end of its clip, so its punctuation can still change.
    private static func steady(_ transcript: String, after shown: [String]) -> [String] {
        var words = split(transcript)
        for (index, word) in shown.enumerated() {
            guard index < words.count, bare(words[index]).lowercased() == bare(word).lowercased() else { break }
            words[index] = index < shown.count - 1 ? word
                : words[index].replacingOccurrences(of: bare(words[index]), with: bare(word))
        }
        return words
    }

    private static func bare(_ word: String) -> String { word.trimmingCharacters(in: CharacterSet(charactersIn: ".,:;!?…")) }

    private static func split(_ words: String) -> [String] { words.split(whereSeparator: \.isWhitespace).map(String.init) }

    private func settledPassage(in audio: Data) -> Clip? {
        guard start <= audio.count, start >= Self.passageFrames.lowerBound * Self.frameBytes else { return nil }
        let end = settled.last { $0.end <= Self.passageFrames.upperBound * Self.frameBytes }?.end ?? start
        return Clip(range: 0..<end, kind: .passage, base: base)
    }

    /// The latest pause within the given length, or the quietest moment once the
    /// audio reaches it.
    private static func pause(in audio: Data, from start: Int, frames: ClosedRange<Int>) -> (offset: Int, quiet: Bool)? {
        let count = min((audio.count - start) / frameBytes, frames.upperBound)
        guard count >= frames.lowerBound + pauseFrames else { return nil }
        let levels = audio.withUnsafeBytes { bytes in
            (0..<count).map { frame in
                let first = start + frame * frameBytes
                return stride(from: first, to: first + frameBytes, by: 2).reduce(0) { total, offset in
                    total + Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)).magnitude)
                }
            }
        }
        let quiet = (levels.max() ?? 0) / 10
        for middle in stride(from: count - 2, through: frames.lowerBound, by: -1)
        where levels[(middle - 1)...(middle + 1)].allSatisfy({ $0 < quiet }) {
            return (start + middle * frameBytes, true)
        }
        guard count == frames.upperBound,
              let quietest = (frames.lowerBound..<count).min(by: { levels[$0] < levels[$1] }) else { return nil }
        return (start + quietest * frameBytes, false)
    }
}

/// Keeps live words in one place in the draft and leaves every other edit alone.
struct OCLiveDraft: Codable, Equatable, Sendable {
    private var before = ""
    private var inserted = ""
    private var after = ""

    var hasText: Bool { !inserted.isEmpty }

    func matches(_ text: String) -> Bool { (before + inserted + after).utf8.elementsEqual(text.utf8) }

    /// Keeps the provisional tail in its own place without treating the settled
    /// words or the owner's surrounding edits as part of the next transcript.
    func replacingTail(after settled: String) -> Self? {
        if settled.isEmpty { return hasText ? self : nil }
        guard inserted.hasPrefix(settled + " ") else { return nil }
        return .init(before: before + settled + " ", inserted: String(inserted.dropFirst(settled.count + 1)), after: after)
    }

    /// Follows edits around the live words. Returns false when the owner changed
    /// the words themselves, including the start of the first or end of the last.
    mutating func follow(_ draft: String) -> Bool {
        guard hasText, !matches(draft) else { return true }
        let edited = Array(draft)
        let previousWords = Self.words(in: Array(before + inserted + after))
        let editedWords = Self.words(in: edited)
        let start = before.count, end = start + inserted.count
        guard let first = previousWords.firstIndex(where: { $0.range.lowerBound == start }),
              let last = previousWords.lastIndex(where: { $0.range.upperBound == end }), first <= last else { return false }
        let original = previousWords.map(\.text), updated = editedWords.map(\.text)
        let span = first..<(last + 1)
        let reverse = (original.count - span.upperBound)..<(original.count - span.lowerBound)
        // The binding supplies two versions, not an edit range. Follow the
        // span's offsets through the edits. Use whole words so matching a
        // letter in the owner's new text can't split a spoken word.
        guard let mapped = Self.following(span, from: original, to: updated),
              let back = Self.following(reverse, from: Array(original.reversed()), to: Array(updated.reversed())),
              mapped == (updated.count - back.upperBound)..<(updated.count - back.lowerBound) else { return false }
        let range = editedWords[mapped.lowerBound].range.lowerBound..<editedWords[mapped.upperBound - 1].range.upperBound
        // Editing spaces inside the span is also an owner correction.
        guard String(edited[range]).utf8.elementsEqual(inserted.utf8) else { return false }
        before = String(edited[..<range.lowerBound])
        after = String(edited[range.upperBound...])
        return true
    }

    private static func words(in text: [Character]) -> [(text: String, range: Range<Int>)] {
        var words: [(String, Range<Int>)] = []
        var index = 0
        while index < text.count {
            if text[index].isWhitespace { index += 1; continue }
            let start = index
            while index < text.count, !text[index].isWhitespace { index += 1 }
            words.append((String(text[start..<index]), start..<index))
        }
        return words
    }

    /// Maps only surviving, contiguous words of the old span into the new draft.
    private static func following(_ span: Range<Int>, from original: [String], to edited: [String]) -> Range<Int>? {
        var start = 0
        while start < min(original.count, edited.count), original[start] == edited[start] { start += 1 }
        if span.upperBound <= start { return span }
        var oldEnd = original.count, newEnd = edited.count
        while oldEnd > start, newEnd > start, original[oldEnd - 1] == edited[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        if span.lowerBound >= oldEnd {
            let shift = newEnd - oldEnd
            return (span.lowerBound + shift)..<(span.upperBound + shift)
        }
        // Two edits may bracket the span. Bound the diff so a wholesale
        // replacement of a long draft doesn't hold up the message box.
        guard (oldEnd - start) + (newEnd - start) <= 2_048 else { return nil }
        let changes = edited[start..<newEnd].difference(from: original[start..<oldEnd])
        var removed = Set<Int>(), added = Set<Int>()
        for change in changes {
            switch change {
            case let .remove(offset, _, _): removed.insert(start + offset)
            case let .insert(offset, _, _): added.insert(start + offset)
            }
        }
        var next = 0
        var lower: Int?
        for index in 0..<span.upperBound {
            if removed.contains(index) {
                if span.contains(index) { return nil }
                continue
            }
            while added.contains(next) { next += 1 }
            if span.contains(index) {
                if lower == nil { lower = next }
                guard next - (lower ?? next) == index - span.lowerBound else { return nil }
            }
            next += 1
        }
        return lower.map { $0..<next }
    }

    /// Returns the updated draft, or nil when the owner edited the live words.
    mutating func apply(_ transcript: String, to draft: String) -> String? {
        guard follow(draft) else { return nil }
        // After an empty update, new words return to the same place.
        if !hasText, draft != before + after {
            before = draft + (draft.last?.isWhitespace == false ? " " : "")
            after = ""
        }
        inserted = transcript
        return before + inserted + after
    }

}
