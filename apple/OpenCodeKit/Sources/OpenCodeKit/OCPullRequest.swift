import Foundation
import Observation

/// Where a pull request stands now. The checks count only while they say something its own state doesn't.
enum OCPullStatus: String, Sendable {
    case draft, open, merged, closed
    case running = "checks running", failed = "checks failed"

    /// GitHub's own answer. Checks that failed also matter on a draft.
    init?(state: String?, draft: Bool, checks: String?) {
        switch (state, checks) {
        case ("MERGED", _): self = .merged
        case ("CLOSED", _): self = .closed
        case ("OPEN", "FAILURE"), ("OPEN", "ERROR"): self = .failed
        case ("OPEN", _) where draft: self = .draft
        case ("OPEN", "PENDING"), ("OPEN", "EXPECTED"): self = .running
        case ("OPEN", _): self = .open
        default: return nil
        }
    }

    var ended: Bool { self == .merged || self == .closed }

    /// How long this answer is good for while someone looks at it.
    var lasts: TimeInterval { ended ? 600 : self == .running ? 15 : 30 }
}

struct OCPullRequest: Hashable, Identifiable, Sendable {
    let owner: String
    let name: String
    let number: Int
    var id: String { "\(owner)/\(name)/\(number)".lowercased() }

    static func == (one: Self, other: Self) -> Bool { one.id == other.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// Only a pull request's own page on github.com.
    init?(_ url: URL) {
        guard let address = URLComponents(url: url, resolvingAgainstBaseURL: false),
              address.scheme?.lowercased() == "https", address.host?.lowercased() == "github.com",
              address.user == nil, address.password == nil, address.port == nil,
              let path = address.percentEncodedPath.wholeMatch(of: /\/([A-Za-z0-9-]+)\/([A-Za-z0-9_.-]+)\/pull\/([0-9]+)\/?/),
              path.2 != ".", path.2 != "..", let number = Int32(path.3), number > 0 else { return nil }
        (owner, name, self.number) = (String(path.1), String(path.2), Int(number))
    }

    /// A part of a reply: ordinary words, or a link to a pull request.
    enum Piece: Equatable {
        case words(AttributedString)
        case link(OCPullRequest, AttributedString)
    }

    /// Splits words at their links to pull requests. Empty when there are none.
    static func pieces(_ words: AttributedString) -> [Piece] {
        var pieces: [Piece] = []
        var start = words.startIndex
        func add(_ request: Self, _ url: URL, _ range: Range<AttributedString.Index>) {
            if start < range.lowerBound { pieces.append(.words(AttributedString(words[start..<range.lowerBound]))) }
            var label = AttributedString(words[range])
            // A bare address says less than the number, and takes a whole line.
            if String(label.characters).contains("://") {
                label = AttributedString("PR \(request.number)", attributes: label.runs.first?.attributes ?? .init())
            }
            label.link = url
            pieces.append(.link(request, label))
            start = range.upperBound
        }
        for (link, range) in words.runs[\.link] {
            if let link {
                if let request = Self(link) { add(request, link, range) }
                continue
            }
            let text = String(words[range].characters)
            guard text.range(of: "github.com/", options: .caseInsensitive) != nil else { continue }
            for match in text.matches(of: /(?i)https:\/\/[^\s<>"\x60]+/) {
                var address = match.0
                while let last = address.last, ".,;:!?)]}".contains(last) { address.removeLast() }
                guard let url = URL(string: String(address)), let request = Self(url) else { continue }
                let lower = words.characters.index(range.lowerBound, offsetBy: text.distance(from: text.startIndex, to: address.startIndex))
                let upper = words.characters.index(lower, offsetBy: address.count)
                guard !words[lower..<upper].runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true }) else { continue }
                add(request, url, lower..<upper)
            }
        }
        guard !pieces.isEmpty else { return [] }
        if start < words.endIndex { pieces.append(.words(AttributedString(words[start...]))) }
        return pieces
    }
}

/// The current status of the pull requests on screen, read together through the server's own `gh`.
/// Nothing is read while none is in view.
@MainActor
@Observable
final class OCPullRequests {
    private(set) var statuses: [OCPullRequest.ID: OCPullStatus] = [:]
    /// What GitHub knows of these. One that is missing can't be opened with the server's account.
    @ObservationIgnored var read: (@MainActor ([OCPullRequest]) async throws -> [OCPullRequest.ID: OCPullStatus])?
    @ObservationIgnored var ready: @MainActor () -> Bool = { true }
    @ObservationIgnored private var watched: [OCPullRequest: Int] = [:]
    @ObservationIgnored private var readAt: [OCPullRequest.ID: Date] = [:]
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var retryAt = Date.distantPast
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var nap: Task<Void, Never>?
    @ObservationIgnored private var stopped = false

    /// Ends all reading for good, also one that is under way. Its server is no longer the one in use.
    func stop() {
        stopped = true
        loop?.cancel()
        nap?.cancel()
    }

    /// Keeps these current until the caller is cancelled.
    func watch(_ requests: [OCPullRequest]) async {
        guard !stopped else { return }
        let now = Date.now
        for request in requests {
            watched[request, default: 0] += 1
            // A reply that mentions it often comes right after something changed.
            if let status = statuses[request.id], !status.ended, let last = readAt[request.id], now.timeIntervalSince(last) > 10 {
                readAt[request.id] = nil
            }
        }
        nap?.cancel()
        if loop == nil { loop = Task { await follow() } }
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3_600)) }
        for request in requests {
            let count = (watched[request] ?? 1) - 1
            watched[request] = count > 0 ? count : nil
        }
        if watched.isEmpty { nap?.cancel() }
    }

    private func follow() async {
        while !watched.isEmpty, !stopped {
            // Rows appear one after another. One question covers them all.
            try? await Task.sleep(for: .milliseconds(200))
            // They may have scrolled past, or the server may have changed.
            guard !watched.isEmpty, !stopped else { break }
            let now = Date.now
            guard ready() else { await rest(5); continue }
            guard now >= retryAt else { await rest(retryAt.timeIntervalSince(now)); continue }
            let times = watched.keys.map { ($0, due($0)) }
            let asked = times.filter { $0.1 <= now }.map(\.0).sorted { $0.id < $1.id }.prefix(50)
            guard !asked.isEmpty else {
                if let next = times.map(\.1).min() { await rest(next.timeIntervalSince(now)) }
                continue
            }
            await refresh(Array(asked))
        }
        loop = nil
    }

    private func due(_ request: OCPullRequest) -> Date {
        guard let last = readAt[request.id] else { return .distantPast }
        return last.addingTimeInterval(statuses[request.id]?.lasts ?? 600)
    }

    private func refresh(_ asked: [OCPullRequest]) async {
        guard let read else { retryAt = .distantFuture; return }
        do {
            let found = try await read(asked)
            guard !stopped else { return }
            var next = statuses
            for request in asked {
                next[request.id] = found[request.id]
                readAt[request.id] = .now
            }
            if next != statuses { statuses = next }
            failures = 0
        } catch {
            // The last known status stays. A server without GitHub is asked less and less often.
            failures += 1
            retryAt = Date.now.addingTimeInterval(min(600, 15 * pow(2, Double(failures - 1))))
        }
    }

    private func rest(_ seconds: TimeInterval) async {
        let nap = Task { () -> Void in try? await Task.sleep(for: .seconds(max(0.1, min(seconds, 600)))) }
        self.nap = nap
        await nap.value
    }
}

extension OCGitHub {
    func pullRequests(_ asked: [OCPullRequest]) async throws -> [OCPullRequest.ID: OCPullStatus] {
        // gh fails when one of them can't be opened, but still prints the others.
        let result = try await command.run(
            "gh api graphql --hostname github.com -f query=\(OCServerCommand.quote(Self.query(asked))) 2>/dev/null",
            timeout: .seconds(30), keepsOutput: false)
        return try Self.pullRequests(asked, in: result.output)
    }

    static func query(_ asked: [OCPullRequest]) -> String {
        "query{" + asked.enumerated().map { index, request in
            "p\(index):repository(owner:\"\(request.owner)\",name:\"\(request.name)\")"
                + "{pullRequest(number:\(request.number)){state isDraft statusCheckRollup{state}}}"
        }.joined(separator: " ") + "}"
    }

    static func pullRequests(_ asked: [OCPullRequest], in output: String) throws -> [OCPullRequest.ID: OCPullStatus] {
        guard let data = try? JSONDecoder().decode(OCValue.self, from: Data(output.utf8))["data"], data != .null else {
            throw OCError("The server couldn’t read this from GitHub.")
        }
        var found: [OCPullRequest.ID: OCPullStatus] = [:]
        for (index, request) in asked.enumerated() {
            let row = data["p\(index)"]["pullRequest"]
            found[request.id] = OCPullStatus(state: row["state"].string, draft: row["isDraft"].bool == true,
                                             checks: row["statusCheckRollup"]["state"].string)
        }
        return found
    }
}
