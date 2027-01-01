import Foundation

/// How a picture or video that ran in the background ended, from the notice OpenCode leaves in the chat.
struct OCMadeMedia: Equatable, Sendable {
    typealias State = OCMadeMediaNotice.State

    let kind: OCMadeKind
    let state: State
    let jobID: String?
    let paths: [String]
    let problem: String?

    init?(_ message: OCMessage) {
        let notice = message.raw["metadata"]
        guard let made = OCMadeMediaNotice(message) else { return nil }
        let (kind, state) = (made.kind, made.state)
        self.kind = kind
        self.state = state
        jobID = notice["jobID"].string
        let target = notice["path"].string
        let body = Self.body(message.text ?? "")
        switch state {
        case .finished:
            let named = Self.saved(body, kind: kind)
            // A picture's own path has no ending until it is saved, so only a video's can stand in.
            paths = named.isEmpty && kind == .video ? [target].compactMap { $0 } : named
            problem = nil
        case .failed:
            paths = []
            problem = Self.explain(Self.reason(body, target: target))
        case .stopped:
            paths = []
            problem = nil
        }
    }

    /// The files that are in the project, which are the ones the app can show.
    func items(in directory: String, messageID: String) -> [OCMediaItem] {
        paths.enumerated().compactMap { index, path in
            guard let inside = OCReplyPicture(name: "", path: path).path(in: directory) else { return nil }
            return .project(OCProjectPicture(id: "\(messageID).\(index)", name: Self.title(inside), path: inside, directory: directory))
        }
    }

    /// "Pictures/a-lighthouse-at-dusk-779f07.png" is "A lighthouse at dusk".
    static func title(_ path: String) -> String {
        let name = OCPath.name(of: path)
        let stem = name.lastIndex(of: ".").map { String(name[..<$0]) } ?? name
        let words = stem.replacing(/-[0-9a-f]{6}(-\d+)?$/, with: "").replacing("-", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private static func body(_ text: String) -> String {
        guard text.hasPrefix("<background-result"), let start = text.firstIndex(of: "\n") else { return text }
        let rest = text[text.index(after: start)...]
        return String(rest.range(of: "\n</background-result>", options: .backwards).map { rest[..<$0.lowerBound] } ?? rest)
    }

    /// "Saved image: /a.png (xai/model)." or "Saved 2 videos: /a.mp4, /b.mp4."
    private static func saved(_ body: String, kind: OCMadeKind) -> [String] {
        let line = body.prefix { !$0.isNewline }
        guard let start = line.firstRange(of: /Saved (?:image|video|\d+(?: of \d+)? (?:images|videos)): (?=\/)/) else { return [] }
        var list = line[start.upperBound...]
        if kind == .picture {
            guard let model = list.ranges(of: /\ \([^\s()]+\/[^()]+\)(?:\.|;)/).last else { return [] }
            list = list[..<model.lowerBound]
        } else if list.hasSuffix(".") {
            list = list.dropLast()
        }
        // Every path starts at the top of the disk, so a comma inside a name doesn't split it.
        return list.split(separator: /, (?=\/)/).map(String.init)
    }

    private static func reason(_ body: String, target: String?) -> String {
        if let target, let range = body.range(of: "failed for \(target): ") { return String(body[range.upperBound...]) }
        return body.range(of: ": ").map { String(body[$0.upperBound...]) } ?? body
    }

    /// What went wrong in plain words. A provider's own sentence stays when it isn't one of the usual reasons.
    static func explain(_ reason: String) -> String {
        let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        func says(_ words: String...) -> Bool { words.contains { lower.contains($0) } }
        if says("moderation", "content policy", "content_policy", "safety system") {
            return String(localized: "The model turned this request down. Different words may work.")
        }
        if says("insufficient_quota", "usage limit", "usage_limit", "quota", "out of credits", "billing") {
            return String(localized: "This plan has reached its limit.")
        }
        if says("rate limit", "rate_limit", "too many requests") {
            return String(localized: "The provider is busy with too many requests. Try again in a minute.")
        }
        if says("unauthorized", "invalid api key", "authentication") {
            return String(localized: "The sign-in for this model no longer works.")
        }
        if says("timed out", "timeout") { return String(localized: "The provider took too long to answer.") }
        let line = text.prefix { !$0.isNewline }
        guard !line.isEmpty, !line.contains("{") else { return String(localized: "The provider didn’t say why.") }
        return line.count > 180 ? line.prefix(180) + "…" : String(line)
    }

    // MARK: In a conversation

    /// The files made in this conversation, so that an agent looking at one of them doesn't show it twice.
    static func paths(in rows: [OCMessage]) -> Set<String> {
        Set(rows.flatMap { Self($0)?.paths ?? [] })
    }

    /// An agent looks at a picture it just made. That picture is already in the conversation.
    static func onlyLooked(_ tool: OCToolCard, at made: Set<String>) -> Bool {
        guard !made.isEmpty else { return false }
        let calls: [OCValue]
        if tool.name == "read" {
            calls = [tool.input]
        } else if tool.name == "execute" {
            // An execute batch merges every tool's attachments, so non-read calls stay visible.
            let all = tool.raw["state"]["metadata"]["toolCalls"].array
            guard !all.isEmpty, all.allSatisfy({ $0["tool"].string == "read" }) else { return false }
            calls = all.map { $0["input"] }
        } else {
            return false
        }
        let read = calls.compactMap { $0["path"].string }
        return !read.isEmpty && read.count == calls.count && read.allSatisfy { path in
            made.contains(path) || (!path.hasPrefix("/") && made.contains { $0.hasSuffix("/" + path) })
        }
    }

    /// What each reply doesn't need to show, because it was made just before it and stands right above.
    static func alreadyShown(in rows: [OCMessage], directory: String) -> [String: Set<String>] {
        var above: Set<String> = []
        var replies: [String: Set<String>] = [:]
        for row in rows {
            if row.type == "user" { above = [] }
            else if let made = Self(row) {
                above.formUnion(made.paths.compactMap { OCReplyPicture(name: "", path: $0).path(in: directory) })
            } else if row.type == "assistant", !above.isEmpty { replies[row.id] = above }
        }
        return replies
    }

    /// The result that can still be asked for again: the newest one, before anything else was asked.
    static func retryable(in rows: [OCMessage]) -> String? {
        for row in rows.reversed() {
            if row.type == "user" { return nil }
            if let made = Self(row) { return made.state == .finished ? nil : row.id }
        }
        return nil
    }

    /// The model a job used, from the call that started it.
    static func model(of jobID: String?, in rows: [OCMessage]) -> OCModelReference? {
        guard let jobID else { return nil }
        for part in rows.reversed().flatMap(\.parts) where part.type == "tool" {
            let state = part.raw["state"]["metadata"]
            for call in [state] + state["toolCalls"].array.map({ $0["metadata"] }) where call["jobID"].string == jobID {
                return OCModelReference(configured: call["model"])
            }
        }
        return nil
    }
}

/// A picture or video that is being made now.
struct OCMakingJob: Identifiable, Equatable, Sendable {
    let id, sessionID: String
    let kind: OCMadeKind
    let request: String?
    /// How much is done, from 0 to 1, when the provider says so.
    let fraction: Double?
    let secondsLeft: Double?

    init?(_ raw: OCValue) {
        guard let id = raw["id"].string, let sessionID = raw["sessionID"].string, raw["status"].string == "running",
              let kind = raw["kind"].string.flatMap(OCMadeKind.init(rawValue:)) else { return nil }
        self.id = id
        self.sessionID = sessionID
        self.kind = kind
        request = raw["title"].string
        let progress = raw["progress"]
        let total = Self.number(progress["total"]) ?? 1
        fraction = Self.number(progress["progress"]).flatMap { total > 0 ? min(max($0 / total, 0), 1) : nil }
        secondsLeft = Self.number(progress["etaSeconds"]).flatMap { $0 > 0 ? $0 : nil }
    }

    private static func number(_ value: OCValue) -> Double? { value.decimal.map { NSDecimalNumber(decimal: $0).doubleValue } }

    static func read(_ api: OCAPI, sessionID: String) async throws -> [Self] {
        let response = try await api.get("/api/experimental/job", query: ["sessionID": sessionID, "status": "running"])
        return response["data"].array.compactMap(Self.init).filter { $0.sessionID == sessionID }
    }

    /// "48%, about 30 seconds left"
    var line: String {
        let done = fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) }
        let left = secondsLeft.map { seconds in
            // A guess to the second would only look exact.
            let rounded = seconds < 60 ? max(5, (seconds / 5).rounded() * 5) : (seconds / 60).rounded() * 60
            let time = Duration.seconds(rounded).formatted(.units(allowed: [.minutes, .seconds], width: .wide, maximumUnitCount: 1))
            return String(localized: "about \(time) left")
        }
        switch (done, left) {
        case let (done?, left?): return "\(done), \(left)"
        case let (done?, nil): return done
        case let (nil, left?): return left.prefix(1).uppercased() + left.dropFirst()
        case (nil, nil):
            return kind == .video ? String(localized: "Usually takes a few minutes") : String(localized: "Usually takes less than a minute")
        }
    }
}

/// What an agent asks to make, in the words of the permission card.
struct OCMakeRequest: Equatable, Sendable {
    let kind: OCMadeKind
    let prompt: String?
    let model: OCModelReference?
    let seconds: Int?

    init?(action: String, metadata: OCValue) {
        guard let kind = OCMadeKind(tool: action) else { return nil }
        self.kind = kind
        prompt = metadata["prompt"].string
        model = OCModelReference(configured: metadata["model"])
        seconds = kind == .video ? metadata["duration"].int : nil
    }

    func title(seconds configured: Int? = nil) -> String {
        switch kind {
        case .picture: String(localized: "Make a picture?")
        case .video:
            if let seconds = seconds ?? configured { String(localized: "Make a \(seconds) second video?") }
            else { String(localized: "Make a video?") }
        }
    }
}

extension OCModelReference {
    /// "xai/grok-imagine-video-1.5-lite" is "Grok Imagine Video 1.5 Lite", for places without the list of models.
    var readable: String {
        modelID.split(separator: "/").last.map(String.init).map { name in
            name.split(separator: "-").map { word in
                word == "gpt" ? "GPT" : word.prefix(1).uppercased() + word.dropFirst()
            }.joined(separator: " ")
        } ?? modelID
    }

    /// What the owner calls everything from this provider.
    var family: String? {
        switch providerID {
        case "xai": "Grok"
        case "openai": "GPT"
        case "google", "google-vertex": "Gemini"
        default: nil
        }
    }
}
