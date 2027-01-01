import Foundation
import SwiftUI

extension OCTranscriptBlock {
    /// Keep private links only when the rendering surface can handle them.
    static func styled(_ value: String, files: Bool = false, artifacts: Bool = false,
                       settingsLinks: Bool = false, detectBareLinks: Bool = true) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                               failurePolicy: .returnPartiallyParsedIfPossible)
        guard var rich = try? AttributedString(markdown: value, options: options) else { return AttributedString(value) }
        let others = rich.runs.compactMap { run -> (range: Range<AttributedString.Index>, link: URL)? in
            guard let link = run.link, !["http", "https"].contains(link.scheme?.lowercased() ?? ""),
                  !(settingsLinks && OCSettingsLink.isSettingsURL(link)) else { return nil }
            return (run.range, link)
        }
        for other in others {
            rich[other.range].link = files ? OCFileLink.url(for: other.link)
                : artifacts ? OCArtifactViewLink.transcriptURL(for: other.link) : nil
        }
        // What is crossed out no longer holds, so it steps back.
        let struck = rich.runs.filter { $0.inlinePresentationIntent?.contains(.strikethrough) == true }.map(\.range)
        for range in struck { rich[range].swiftUI.foregroundColor = .primary.opacity(0.62) }
        if detectBareLinks { OCTranscriptLinks.addBareLinks(to: &rich, artifacts: files || artifacts) }
        return rich
    }

    static func links(_ reference: OCTranscriptReplyLink, in text: String, alongside others: [OCTranscriptReplyLink]) -> Bool {
        guard let url = reference.url else { return false }
        return linkedProse(parse(text), taskLinks: others + [reference], settingsLinks: true).values.contains { prose in
            prose.runs.contains { $0.link == url }
        }
    }

    static func linkedProse(_ blocks: [Self], taskLinks: [OCTranscriptReplyLink], settingsLinks: Bool = false) -> [Int: AttributedString] {
        guard !taskLinks.isEmpty else { return [:] }
        var pending = taskLinks
        var rendered: [Int: AttributedString] = [:]
        for (index, block) in blocks.enumerated() where !pending.isEmpty {
            guard let value = block.linkable, plainProse(value) else { continue }
            var rich = styled(value, files: true, settingsLinks: settingsLinks)
            let text = String(rich.characters)
            var linked = Set<String>()
            for reference in pending {
                guard let url = reference.url, let range = taskTitle(reference.title, in: text, styled: rich) else { continue }
                rich[range].link = url
                linked.insert(reference.reportID)
            }
            if !linked.isEmpty {
                pending.removeAll { linked.contains($0.reportID) }
                rendered[index] = rich
            }
        }
        return rendered
    }

    static func plainProse(_ text: String) -> Bool {
        !text.split(whereSeparator: \.isNewline).contains { line in
            line.hasPrefix("    ") || line.hasPrefix("\t") || line.trimmingCharacters(in: .whitespaces).hasPrefix(">")
        }
    }

    private static func taskTitle(_ title: String, in text: String,
                                  styled: AttributedString) -> Range<AttributedString.Index>? {
        func word(_ character: Character) -> Bool { character.isLetter || character.isNumber || character == "_" }
        var searchStart = text.startIndex
        while let match = text.range(of: title, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            searchStart = match.upperBound
            let wholeStart = match.lowerBound == text.startIndex || !word(text[text.index(before: match.lowerBound)])
            let wholeEnd = match.upperBound == text.endIndex || !word(text[match.upperBound])
            guard wholeStart, wholeEnd else { continue }
            let start = styled.characters.index(styled.startIndex, offsetBy: text.distance(from: text.startIndex, to: match.lowerBound))
            let end = styled.characters.index(start, offsetBy: text.distance(from: match.lowerBound, to: match.upperBound))
            let range = start..<end
            if styled[range].runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }) {
                return range
            }
        }
        return nil
    }
}

struct OCMessageText: View {
    let text: String
    let verbatim: Bool
    let key: String
    var taskLinks: [OCTranscriptReplyLink] = []
    /// The model is writing this text now.
    var writing = false
    var ink: Color = .primary
    var openTask: ((OCSession) -> Void)? = nil
    /// Drawn out of sight, to find the words under a finger.
    var finding = false
    /// Where to note how far its code and tables are scrolled sideways.
    var sideways: OCSidewaysOffsets? = nil
    var completesLiveText = false
    var lastComposerKeystroke: () -> ContinuousClock.Instant? = { nil }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @Environment(\.ocWindowCovered) private var covered
    @Environment(\.ocOpenChatSettingsLink) private var openSettingsLink
    @State private var frames = OCReplyFrames()
    @State private var parts = OCReadingParts()
    // The reply body follows source changes, not reveal frames.
    @State private var drawing: ActiveDrawing?

    private var links: [OCTranscriptReplyLink] { openTask == nil ? [] : taskLinks }
    private var animates: Bool { phase == .active && !covered && !reduceMotion }
    private struct Source: Equatable {
        let text: String
        let links: [OCTranscriptReplyLink]
        let writing: Bool
        let completesLiveText: Bool
        let animates: Bool
        let settingsLinks: Bool
    }
    private struct ActiveDrawing {
        let placed: OCReplyFrames.Drawing
        let writing: Bool
        let animates: Bool
    }

    var body: some View {
        if verbatim {
            OCPlainMessageText(text: text).ocTexts(of: 0, finding: finding).ocReadingPlainText(text, key: key, parts: parts)
        } else {
            let current = drawing
            let settingsLinks = openSettingsLink != nil
            let layout = current?.placed.layout ?? OCReplyLayout.of(text, taskLinks: links, settingsLinks: settingsLinks)
            let animated = animates && (writing || completesLiveText)
            let source = Source(text: text, links: links, writing: writing, completesLiveText: completesLiveText,
                                animates: animates, settingsLinks: settingsLinks)
            OCReadingStack(spacing: 10, parts: parts) {
                ForEach(layout.pieces) { piece in
                    let slot = animated ? current?.placed.slots[piece.id] : nil
                    OCOwnBody {
                        let state = slot?.display ?? .whole
                        if state != .hidden {
                            let frame = state.reveal
                            pieceView(piece, in: layout, words: frame.map { piece.words(at: $0, ink: ink) } ?? piece.words,
                                      count: frame?.visible(of: piece.count, from: piece.start) ?? piece.count)
                        }
                    }
                    .layoutValue(key: OCReadingStack.ID.self, value: "\(key).\(piece.id)")
                }
            }
            .ocReadingText(key, parts: parts)
            .onChange(of: source, initial: true) { _, source in place(source) }
            .task(id: current?.placed.revision) {
                if let current, current.animates { await flow(current) }
            }
        }
    }

    private func place(_ source: Source) {
        if source.writing {
            let layout = OCReplyLayout(source.text, taskLinks: source.links, writing: true, settingsLinks: source.settingsLinks)
            let placed = source.animates
                ? frames.place(layout, reveal: frames.reveal ?? OCReplyReveal(existing: layout.count))
                : frames.suspend(layout)
            drawing = ActiveDrawing(placed: placed, writing: true, animates: source.animates)
            return
        }
        if source.completesLiveText, source.animates, let reveal = frames.reveal {
            let layout = OCReplyLayout.of(source.text, taskLinks: source.links, settingsLinks: source.settingsLinks)
            if reveal.needsFinish(layout.count) {
                drawing = ActiveDrawing(placed: frames.place(layout, reveal: reveal), writing: false, animates: true)
                return
            }
        }
        frames.discard()
        drawing = nil
    }

    private func flow(_ current: ActiveDrawing) async {
        let placed = current.placed, count = placed.layout.count
        guard !Task.isCancelled, frames.isCurrent(placed), let initial = frames.reveal else { return }
        if !current.writing {
            let start = ContinuousClock.now
            while true {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard !Task.isCancelled, frames.isCurrent(placed) else { return }
                let next = initial.finishing(count, after: start.duration(to: .now) / .seconds(1))
                if next.finished(count) { break }
                frames.advance(next, in: placed)
            }
            frames.discard()
            drawing = nil
            return
        }
        while let reveal = frames.reveal, !reveal.finished(count) {
            let now = ContinuousClock.now
            let interval = OCReplyReveal.frameInterval(writing: true, lastKey: lastComposerKeystroke(), now: now)
            let deadline = frames.nextLiveFrame(after: interval, now: now)
            if deadline > now {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            }
            guard !Task.isCancelled, frames.isCurrent(placed) else { return }
            frames.advanceLive(at: .now, in: placed)
        }
    }

    private func pieceView(_ piece: OCReplyLayout.Piece, in layout: OCReplyLayout,
                           words: AttributedString?, count: Int) -> some View {
        show(piece, in: layout, words: words, code: count)
            .environment(\.ocSidewaysBlock, sideways.map { OCSidewaysBlock(offsets: $0, id: piece.id) })
            .ocTexts(of: piece.id, finding: finding)
    }

    private func show(_ piece: OCReplyLayout.Piece, in layout: OCReplyLayout, words: AttributedString?, code: Int) -> some View {
        OCMessageBlock(block: piece.block, words: words, code: code < piece.count ? code : nil,
                       growing: writing && piece.id == layout.pieces.last?.id,
                       key: "\(key).\(piece.id)", taskLinks: links, openTask: openTask)
            .equatable()
            // The lines of a list sit closer together than paragraphs do.
            .padding(.top, piece.continuesList ? -4 : 0)
    }
}

/// The owner's own words, exactly as typed. One very long text view is slow to draw, so a long message is drawn in parts.
struct OCPlainMessageText: View {
    let text: String

    var body: some View {
        let parts = Self.parts(text)
        if parts.count == 1 {
            words(text)
        } else {
            // The same distance as between two lines.
            VStack(alignment: .leading, spacing: 3) {
                ForEach(parts.indices, id: \.self) { words(parts[$0]) }
            }
        }
    }

    private func words(_ text: String) -> some View {
        Text(OCTranscriptLinks.literal(text, artifacts: true)).modifier(OCTranscriptLinks())
    }

    nonisolated static let linesInPart = 40

    nonisolated static func parts(_ text: String, lines: Int = linesInPart) -> [String] {
        guard text.utf8.count > 4_000 || text.utf8.count(where: { $0 == 10 }) > lines * 2 else { return [text] }
        let all = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        return stride(from: 0, to: all.count, by: lines).map { start in
            all[start..<min(start + lines, all.count)].joined(separator: "\n")
        }
    }
}

/// One paragraph, heading, list line, table or code sample. A long reply only draws the ones that changed.
private struct OCMessageBlock: View, @MainActor Equatable {
    let block: OCTranscriptBlock
    let words: AttributedString?
    /// How much of the code shows, while it is being written.
    let code: Int?
    /// More of this block can still arrive.
    let growing: Bool
    let key: String
    let taskLinks: [OCTranscriptReplyLink]
    let openTask: ((OCSession) -> Void)?
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocOpenChatSettingsLink) private var openSettingsLink

    static func == (one: Self, other: Self) -> Bool {
        one.block == other.block && one.words == other.words && one.code == other.code
            && one.growing == other.growing && one.key == other.key && one.taskLinks == other.taskLinks
    }

    var body: some View {
        content.modifier(OCTranscriptLinks(taskLinks: taskLinks, openTask: openTask, words: words))
    }

    @ViewBuilder private var content: some View {
        switch block {
        case .prose:
            OCReplyWords(words: words ?? "", growing: growing)
        case .item(let marker, let depth, _):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(verbatim: marker).monospacedDigit().foregroundStyle(palette.muted)
                    .frame(minWidth: 14, alignment: .leading)
                    .accessibilityLabel(marker == "☑" ? "Done" : marker == "☐" ? "Not done" : marker)
                OCReplyWords(words: words ?? "", growing: growing)
            }
            .padding(.leading, CGFloat(depth) * 18)
            .accessibilityElement(children: taskLinks.isEmpty ? .combine : .contain)
        case .quote:
            Text(words ?? "").foregroundStyle(palette.muted)
                .padding(.leading, 13)
                .overlay(alignment: .leading) {
                    Capsule().fill(palette.border).frame(width: 3).accessibilityHidden(true)
                }
        case .table(let table):
            OCTranscriptTableView(table: code.map(table.prefix) ?? table, growing: growing,
                                  files: true, settingsLinks: openSettingsLink != nil)
        case .rule:
            Divider().padding(.vertical, 4).accessibilityHidden(true)
        case .heading(let level, _):
            OCReplyWords(words: words ?? "", growing: growing)
                .font(level == 1 ? .title3.weight(.semibold) : .headline)
                .accessibilityAddTraits(.isHeader)
        case .code(let language, let text):
            let draws = language?.lowercased() == "mermaid"
            if draws, code != nil || growing {
                OCVisualDrawing()
            } else if draws, let visual = OCMermaid(text) {
                OCVisual(visual: visual, source: text, key: key)
            } else {
                OCTranscriptCodeBlock(text: code.map { String(text.prefix($0)) } ?? text, full: text, language: language, key: key)
            }
        case .drawing(let drawing):
            if growing { OCVisualDrawing() } else { OCDrawingPanel(drawing: drawing, key: key) }
        case .pictures(let pictures):
            OCReplyPictures(pictures: pictures, key: key)
        }
    }
}

private struct OCTranscriptCodeBlock: View {
    let text: String
    /// All of it, also while it is still appearing.
    let full: String
    let language: String?
    let key: String
    @Environment(\.duetPalette) private var palette
    @AppStorage("duet.code.fontSize") private var size: Double = 12.5
    @AppStorage("duet.code.fontFamily") private var family = "SF Mono"
    @AppStorage("duet.code.wrapLines") private var wrap = false
    @ScaledMetric(relativeTo: .body) private var scale = 1.0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(verbatim: language ?? "Code").font(.caption.weight(.medium)).lineLimit(1)
                Spacer(minLength: 6)
                OCCopyIconButton(text: full, transcriptKey: key)
                    .accessibilityIdentifier("message.code.copy." + key)
            }
            .frame(minHeight: 40)
            .padding(.leading, 12)
            .foregroundStyle(palette.muted)
            Divider()
            if wrap {
                code.fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView(.horizontal, showsIndicators: true) {
                    code.fixedSize(horizontal: true, vertical: true)
                }
                .ocSidewaysScroll()
            }
        }
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(palette.border, lineWidth: 1))
    }

    private var code: some View {
        Text(verbatim: text)
            .font(CodeTypeface.resolve(family).font(size: (min(max(size, 9.5), 22)) * scale))
            .foregroundStyle(palette.ink)
            .padding(12)
    }
}
