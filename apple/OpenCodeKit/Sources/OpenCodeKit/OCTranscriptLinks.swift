import Foundation
import SwiftUI

/// A settings link from a chat. References keep the value comparable without
/// rebuilding a closure for every message on each view update.
struct OCOpenChatSettingsLink: Equatable {
    let app: OpenCodeApplication
    let thread: OCThread
    let isVisible: Bool
    var room: OCWindowRoom? = nil

    static func == (one: Self, other: Self) -> Bool {
        one.app === other.app && one.thread === other.thread && one.isVisible == other.isVisible && one.room == other.room
    }

    @MainActor func open(_ url: URL) -> Bool {
        isVisible && app.openChatSettingsLink(url, from: thread, room: room)
    }
}

extension EnvironmentValues {
    @Entry var ocOpenChatSettingsLink: OCOpenChatSettingsLink?
}

/// In chat and in the cards it contains, a private link uses the paired reader rather than the browser.
struct OCTranscriptLinks: ViewModifier {
    var taskLinks: [OCTranscriptReplyLink] = []
    var openTask: ((OCSession) -> Void)? = nil
    var words: AttributedString? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.ocOpenedParts) private var parts
    @Environment(\.ocArtifactDelivery) private var delivery
    @Environment(\.ocOpenChatSettingsLink) private var openSettingsLink

    func body(content: Content) -> some View {
        content.environment(\.openURL, OpenURLAction { url in
            if OCSettingsLink.isSettingsURL(url) {
                return openSettingsLink?.open(url) == true ? .handled : .discarded
            }
            if parts?.openArtifact?(url, words.flatMap { Self.labels(in: $0)[url] }, delivery) == true { return .handled }
            if url.scheme == OCArtifactViewLink.scheme { return .discarded }
            if let path = OCFileLink.path(of: url) {
                guard let open = parts?.openFile else { return .discarded }
                open(path)
                return .handled
            }
            if let open = parts?.openDrive, open(url) { return .handled }
            guard url.scheme == OCTranscriptReplyLink.scheme else {
                openURL(url)
                return .handled
            }
            guard let openTask, let reference = taskLinks.first(where: { $0.url == url }) else { return .discarded }
            openTask(reference.child)
            return .handled
        })
    }

    nonisolated static func labels(in words: AttributedString) -> [URL: String] {
        var labels: [URL: String] = [:]
        var last: URL?
        for run in words.runs {
            if let link = run.link {
                let label = String(words[run.range].characters)
                if last == link { labels[link, default: ""] += label }
                else if labels[link] == nil { labels[link] = label }
            }
            last = run.link
        }
        return labels
    }

    private nonisolated static let web = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private nonisolated static let artifact = try? NSRegularExpression(
        pattern: #"(?<![\w./:@%+\-])/api/experimental/artifacts/art_[A-Za-z0-9_-]+/view/(?=$|[\s>\])},.;!])"#
    )

    nonisolated static func literal(_ text: String, artifacts: Bool = false) -> AttributedString {
        var words = AttributedString(text)
        addBareLinks(to: &words, artifacts: artifacts)
        return words
    }

    /// Only add attributes: the URL and surrounding words remain exact when copied.
    nonisolated static func addBareLinks(to words: inout AttributedString, artifacts: Bool) {
        let text = String(words.characters)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)

        func link(_ match: NSRange, to url: URL) {
            guard let found = Range(match, in: text), let indices = Range<AttributedString.Index>(found, in: words),
                  words[indices].runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }) else { return }
            words[indices].link = url
        }

        if text.range(of: "://") != nil || text.range(of: "www.", options: .caseInsensitive) != nil {
            for match in web?.matches(in: text, range: range) ?? [] {
                guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                      let found = Range(match.range, in: text),
                      text[found].range(of: #"^(https?://|www\.)"#, options: [.regularExpression, .caseInsensitive]) != nil else { continue }
                link(match.range, to: url)
            }
        }
        if artifacts, text.contains("/api/experimental/artifacts/") {
            for match in artifact?.matches(in: text, range: range) ?? [] {
                guard let found = Range(match.range, in: text), let relative = URL(string: String(text[found])),
                      let url = OCArtifactViewLink.transcriptURL(for: relative) else { continue }
                link(match.range, to: url)
            }
        }
    }
}
