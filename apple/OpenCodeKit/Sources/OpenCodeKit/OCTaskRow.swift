import ImageIO
import SwiftUI

/// What each row last showed, so a list that comes back has its full height at once and no row moves under a finger.
@MainActor private enum OCKnownTaskRows {
    static var last: [OCTaskRowReadKey.Scope: OCTaskRowEvidence] = [:]

    static func keep(_ evidence: OCTaskRowEvidence, for scope: OCTaskRowReadKey.Scope) {
        if last.count >= 60, last[scope] == nil { last.removeAll() }
        last[scope] = evidence
    }
}

struct OCTaskRow: View {
    let task: OCTaskRecord
    let showChannel: Bool
    let stale: Bool
    let client: OCSessionClient
    let locations: OCTaskLocationScope?
    let canRead: @MainActor @Sendable (String?) -> Bool
    let showStatus: Bool
    var tabletPanel = false
    var duo = false
    var selected = false
    var unread: Bool
    var taskModels: OCTaskModels? = nil

    @Environment(\.duetPalette) private var palette
    @Environment(\.ocPullRequests) private var pullRequests
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .callout) private var glyphSize = 18.0
    @State private var visible = false
    @State private var loaded: (key: OCTaskRowReadKey, evidence: OCTaskRowEvidence, at: ContinuousClock.Instant)?

    private var readKey: OCTaskRowReadKey {
        .init(server: client.api.scopeID, session: task.session)
    }

    private var evidence: OCTaskRowEvidence? {
        guard task.status != .waiting else { return nil }
        let scope = readKey.scope
        if let loaded, loaded.key.scope == scope { return loaded.evidence }
        return OCKnownTaskRows.last[scope]
    }

    private var statusTitle: String { task.status.displayTitle(for: task.session) }

    private var excerpt: String? {
        task.line(reply: evidence?.reply)
    }

    /// A quiet task says something useful or nothing. Its ring already shows the state.
    private var showsStatusWord: Bool { showStatus && task.status != .idle && task.status != .waiting }

    private var placement: OCTaskRowModelPlacement {
        .place(hasSecondLine: showsStatusWord || excerpt != nil)
    }

    private let glyphSpacing: CGFloat = 11
    private var previewHeight: CGFloat { tabletPanel || duo ? 82 : 66 }
    private var summaryLineLimit: Int? {
        if typeSize.isAccessibilitySize { return nil }
        return (tabletPanel || duo) && showStatus && typeSize <= .large ? 1 : 2
    }

    var body: some View {
        HStack(alignment: .top, spacing: glyphSpacing) {
            OCTaskRing(status: task.status, work: task.work, size: glyphSize, highlighted: selected)
                .overlay { statusMark.allowsHitTesting(false).accessibilityHidden(true) }
                .padding(.top, 3)

            VStack(alignment: .leading, spacing: 3) {
                if placement == .quietLine {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        titleText
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !typeSize.isAccessibilitySize && task.status != .waiting { age }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        titleText
                        OCSessionModelMark(session: task.session, models: taskModels)
                        Spacer(minLength: 0)
                        if !typeSize.isAccessibilitySize && task.status != .waiting { age }
                    }
                }
                if typeSize.isAccessibilitySize && task.status != .waiting { age }
                if placement == .quietLine {
                    OCSessionModelQuietLine(session: task.session, models: taskModels) {
                        summary
                            .font(.footnote)
                            .foregroundStyle(palette.muted)
                            .lineLimit(summaryLineLimit)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if showChannel {
                    Label(task.channel.sidebarTitle, systemImage: task.channel.appearance.icon)
                        .font(.caption2)
                        .foregroundStyle(palette.channelTint(task.channel.appearance.color))
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                }
                if let pulls = evidence?.pulls, !pulls.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) { pullChips(pulls) }
                        VStack(alignment: .leading, spacing: 4) { pullChips(pulls) }
                    }
                    .padding(.top, 2)
                    .ocWatches(visible && !stale ? pulls.compactMap(\.request) : [])
                }
                if let artifact = evidence?.artifact {
                    artifactPreview(artifact)
                        .padding(.top, tabletPanel || duo ? 6 : 3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay(alignment: .topLeading) {
            if tabletPanel || duo, !typeSize.isAccessibilitySize, let artifact = evidence?.artifact,
               artifact.image != nil || artifact.excerpt != nil {
                artifactLeader
            }
        }
        .padding(.horizontal, duo ? 9 : 0)
        .padding(.vertical, tabletPanel || duo ? 10 : 8)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
        // The highlight reaches past the text, so rows stay lined up with the headings.
        .background {
            if selected { RoundedRectangle(cornerRadius: 14).fill(palette.hover).padding(.horizontal, duo ? 0 : -8) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(showsStatusWord ? "" : statusTitle)
        .onScrollVisibilityChange(threshold: 0.2) { visible = $0 }
        .task(id: visible && phase == .active && !stale && task.status != .waiting
              && locations?.mayPreview(readKey.scope.directory) == true ? readKey : nil) {
            guard visible, phase == .active, !stale, task.status != .waiting else { return }
            let key = readKey
            guard key != loaded?.key else { return }
            do {
                try await Task.sleep(for: OCTaskRowReader.wait(before: key, after: loaded?.key, since: loaded?.at,
                                                               working: task.status == .working))
                guard let preview = try await OCTaskRowReader.shared.read(client, key: key, canRead: canRead) else { return }
                try Task.checkCancellation()
                if let observed = preview.observedModel {
                    taskModels?.observe(observed, for: key.scope.sessionID)
                }
                loaded = (key, preview, .now)
                OCKnownTaskRows.keep(preview, for: key.scope)
            } catch {
                // A row can still navigate to the native task when its preview is unavailable.
            }
        }
    }

    @ViewBuilder private var statusMark: some View {
        // The approved marks use a 40-unit ring. Scale them with the row's ring, not the text beside it.
        let scale = glyphSize / 40
        let center = glyphSize / 2
        let tint = task.status.tint(palette)
        let point: (CGFloat, CGFloat) -> CGPoint = { x, y in
            CGPoint(x: center + x * scale, y: center + y * scale)
        }
        switch task.status {
        case .needsYou:
            ZStack {
                Path { path in
                    path.move(to: point(-4.4, -5.2))
                    path.addCurve(to: point(5.3, -5), control1: point(-4.2, -10.7), control2: point(5.3, -10.6))
                    path.addCurve(to: point(0.4, 2.2), control1: point(5.3, -1.2), control2: point(0.4, -1.1))
                }
                .stroke(tint, style: .init(lineWidth: 3.2 * scale, lineCap: .round))
                Circle().fill(tint).frame(width: 4.3 * scale, height: 4.3 * scale)
                    .offset(x: 0.4 * scale, y: 7 * scale)
            }
        case .stopped:
            RoundedRectangle(cornerRadius: 2.4 * scale, style: .circular)
                .fill(tint).frame(width: 12 * scale, height: 12 * scale)
        case .done:
            Path { path in
                path.move(to: point(-7.6, 0.5))
                path.addLine(to: point(-2.3, 5.8))
                path.addLine(to: point(8.3, -5.6))
            }
            .stroke(tint, style: .init(lineWidth: 3.6 * scale, lineCap: .round, lineJoin: .round))
        default:
            EmptyView()
        }
    }

    private var summary: Text {
        let status = Text(statusTitle).foregroundColor(task.status.tint(palette))
        let detail = excerpt ?? ""
        if detail.isEmpty { return status }
        if showsStatusWord { return Text("\(status) · \(Text(verbatim: detail))") }
        return Text(verbatim: detail)
    }

    private var titleText: some View {
        Text(verbatim: task.title)
            .font((tabletPanel ? Font.subheadline : .callout).weight(.medium))
            .foregroundStyle(palette.ink)
            .lineLimit(typeSize.isAccessibilitySize ? nil : duo ? 1 : 2)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var age: some View {
        let date = task.changedAt
        if date != nil || unread {
            HStack(spacing: 4) {
                if unread {
                    Circle().fill(palette.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("Unread reply")
                }
                if let date {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        Text(OCTaskRowAge.label(for: date, now: context.date))
                            .accessibilityLabel(Text(date, format: .relative(presentation: .numeric, unitsStyle: .wide)))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(tabletPanel ? palette.faint : palette.muted)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private var artifactLeader: some View {
        GeometryReader { proxy in
            // The preview is the final item in the row, so its center is half its height from the bottom.
            let midY = proxy.size.height - previewHeight / 2
            let direction: CGFloat = layoutDirection == .rightToLeft ? -1 : 1
            let leading = direction < 0 ? proxy.size.width : 0
            let stem = leading + direction * glyphSize / 2
            let curve = stem + direction * 10
            let preview = leading + direction * (glyphSize + glyphSpacing)
            Path { path in
                path.move(to: CGPoint(x: stem, y: glyphSize + 7))
                path.addLine(to: CGPoint(x: stem, y: midY - 10))
                path.addQuadCurve(to: CGPoint(x: curve, y: midY),
                                  control: CGPoint(x: stem, y: midY))
                path.addLine(to: CGPoint(x: preview, y: midY))
            }
            .stroke(palette.border, style: StrokeStyle(lineWidth: 1, lineCap: .round))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder private func pullChips(_ pulls: [OCTaskRowEvidence.Pull]) -> some View {
        ForEach(pulls) { row in
            let pull = row.current(in: pullRequests)
            Label(pull.label, systemImage: pull.status?.symbol ?? "arrow.triangle.pull")
                .font(.caption2)
                .foregroundStyle(pull.status?.tint(palette) ?? palette.muted)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(palette.subtle, in: Capsule())
                .accessibilityLabel("Pull request \(pull.repository) \(pull.label)")
        }
    }

    @ViewBuilder private func artifactPreview(_ artifact: OCTaskRowEvidence.Artifact) -> some View {
        if typeSize.isAccessibilitySize || (artifact.image == nil && artifact.excerpt == nil) {
            Label(artifact.title, systemImage: artifact.kind.symbol)
                .font(.caption)
                .foregroundStyle(palette.muted)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
        } else {
            Group {
                if let image = artifact.image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if let excerpt = artifact.excerpt {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: artifact.title).font(.system(.caption2, design: .serif, weight: .semibold))
                            .foregroundStyle(Color(duetHex: 0x272420)).lineLimit(2)
                        Text(verbatim: excerpt).font(.system(size: 9))
                            .foregroundStyle(Color(duetHex: 0x635D55)).lineLimit(3)
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color(duetHex: 0xFAF8F4))
                }
            }
            .frame(width: tabletPanel ? 146 : 124, height: previewHeight)
            .clipShape(.rect(cornerRadius: tabletPanel ? 10 : 8))
            .overlay { RoundedRectangle(cornerRadius: tabletPanel ? 10 : 8).strokeBorder(palette.border) }
            .accessibilityElement(children: .ignore)
                .accessibilityLabel("Artifact \(artifact.title)")
        }
    }
}

@MainActor
enum OCTaskRowAge {
    private static let formatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.year, .month, .weekOfMonth, .day, .hour, .minute]
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        return formatter
    }()

    static func label(for date: Date, now: Date) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return String(localized: "Now") }
        return formatter.string(from: date, to: now) ?? ""
    }
}

struct OCTaskRowEvidence: Sendable {
    struct Pull: Identifiable, Sendable, Equatable {
        let repository: String
        let number: String
        let status: OCPullStatus?

        var id: String { repository.lowercased() + "/" + number }
        var destination: URL? { URL(string: "https://github.com/\(repository)/pull/\(number)") }
        var request: OCPullRequest? { destination.flatMap { OCPullRequest($0) } }
        /// What GitHub says now, once it was read. The reply only knows how it was then.
        @MainActor func current(in requests: OCPullRequests?) -> Self {
            Self(repository: repository, number: number, status: requests?.statuses[id] ?? status)
        }
        var label: String { "#" + number + (status.map { " " + $0.rawValue } ?? "") }
    }

    struct Artifact: Sendable {
        let title: String
        let kind: OCArtifactKind
        let excerpt: String?
        let image: CGImage?
    }

    let reply: String?
    let pulls: [Pull]
    let artifact: Artifact?
    var observedModel: OCTaskObservedModel? = nil

    static func decisionExcerpt(_ decision: OCTaskDecision) -> String? {
        switch decision.kind {
        case .permission:
            // A command that names an address or a key stays out of the list.
            return summary(decision.subtitle) ?? OCPermissionAction(decision.raw["action"].string ?? "").title
        case .form:
            return summary(decision.title) ?? String(localized: "Input requested")
        }
    }

    static func summary(_ text: String?, skipping heading: String? = nil) -> String? {
        guard let text else { return nil }
        var fenced = false
        let fence = String(repeating: "\u{60}", count: 3)
        for line in text.prefix(5_000).split(whereSeparator: \.isNewline).prefix(30) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix(fence) || trimmed.hasPrefix("~~~") {
                fenced.toggle()
                continue
            }
            guard !fenced, !line.hasPrefix("    "), !line.hasPrefix("\t"),
                  trimmed.range(
                    of: #"(?i)[a-z][a-z0-9+.-]*://|www\.|(?:api[ _-]?key|access[ _-]?token|refresh[ _-]?token|auth[ _-]?token|password|client[ _-]?secret|verification code|device code|private key|authorization|bearer)[\s:=]|(?:code|state|token|secret)=[^\s]+|\b(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-)[a-z0-9_-]+|[a-z0-9+=_/-]{32,}"#,
                    options: .regularExpression
                  ) == nil else { continue }
            let clean = trimmed.replacingOccurrences(of: #"`[^`]*`"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "#*>- _\u{60}"))
                .split(whereSeparator: { $0.isWhitespace || $0.isASCII && ($0.asciiValue ?? 32) < 32 })
                .joined(separator: " ")
            if !clean.isEmpty && clean != heading { return String(clean.prefix(200)) }
        }
        return nil
    }

    static func artifactExcerpt(_ bytes: Data, kind: OCArtifactKind, skipping title: String) -> String? {
        let limit = kind == .webPage ? OCArtifactLibrary.textThumbnailLimit : 4_096
        guard let preview = OCUTF8Preview.decode(bytes, limit: limit)?.text else { return nil }
        let content = kind == .webPage
            ? preview.replacingOccurrences(of: #"(?is)<(head|style|script)\b.*?</\1>"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?is)<(head|style|script)\b.*$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"<[^>]+>|<[^>]*$"#, with: " ", options: .regularExpression)
            : preview
        return summary(content, skipping: title)
    }

    static func assistant(_ rows: [OCValue]) -> (reply: String?, pulls: [Pull]) {
        let assistants = rows.lazy.filter { $0["type"].string == "assistant" }.prefix(4)
        let prose = assistants.flatMap { row in
            let parts = row["content"].array.map(OCMessagePart.quietSource)
            return OCReplyMarkup.quietParts(parts, streaming: row["finish"] == .null).display.prefix(32).compactMap { $0 }
        }
        let reply = prose.lazy.compactMap { summary($0) }.first

        // Messages arrive newest first, but parts inside one message are chronological.
        let receipts = Array(assistants.flatMap { $0["content"].array.suffix(32).reversed() }.compactMap(pullReceipt))
        let links = prose.prefix(4).flatMap { pullLinks(String($0.prefix(4_000))) }
        var seen: Set<String> = []
        let pulls = (receipts + links).filter { seen.insert($0.id).inserted }.prefix(2)
        return (reply, Array(pulls))
    }

    private static func pullLinks(_ text: String) -> [Pull] {
        let pattern = #"https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([1-9][0-9]{0,9})(?![A-Za-z0-9_-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).prefix(4).compactMap { link in
            guard let repo = Range(link.range(at: 1), in: text), let number = Range(link.range(at: 2), in: text),
                  !text[repo].split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
            return Pull(repository: String(text[repo]), number: String(text[number]), status: nil)
        }
    }

    private static func pullReceipt(_ part: OCValue) -> Pull? {
        guard part["type"].string == "tool", part["state"]["status"].string == "completed",
              let tool = part["name"].string,
              tool.range(of: #"^(?:mcp_+)?github[._:]+(?:get_pull_request|pull_request_read|create_pull_request|update_pull_request|merge_pull_request)$"#,
                         options: .regularExpression) != nil else { return nil }
        for content in part["state"]["content"].array.prefix(3) where content["type"].string == "text" {
            guard let text = content["text"].string, text.utf8.count < 16_384,
                  let result = try? JSONDecoder().decode(OCValue.self, from: Data(text.utf8)),
                  let url = result["html_url"].string, let number = result["number"].int,
                  let pull = pullLinks(url).first,
                  url == "https://github.com/\(pull.repository)/pull/\(pull.number)",
                  pull.number == String(number) else { continue }
            let status: OCPullStatus? = if result["merged"].bool == true { .merged }
            else if result["draft"].bool == true && result["state"].string == "open" { .draft }
            else if result["state"].string == "open" { .open }
            else if result["state"].string == "closed" { .closed }
            else { nil }
            return Pull(repository: pull.repository, number: pull.number, status: status)
        }
        return nil
    }
}

struct OCTaskRowReadKey: Hashable, Sendable {
    struct Scope: Hashable, Sendable {
        let server: UUID
        let sessionID: String
        let directory: String?
        let rewound: Bool
    }

    let scope: Scope
    let updated: Date?
    let idle: Date?

    init(server: UUID, session: OCSession) {
        scope = Scope(server: server, sessionID: session.id, directory: session.directory, rewound: session.raw["revert"] != .null)
        updated = session.updatedAt
        idle = session.idleAt
    }
}

actor OCTaskRowReader {
    static let shared = OCTaskRowReader()

    /// A working task changes every few seconds, and its row already shows its steps. Its reply, pull requests and
    /// document can follow a little later. Anything else only waits long enough to skip rows that scroll by.
    static func wait(before key: OCTaskRowReadKey, after last: OCTaskRowReadKey?, since read: ContinuousClock.Instant?,
                     working: Bool, now: ContinuousClock.Instant = .now) -> Duration {
        let short = Duration.milliseconds(220)
        guard working, let last, let read, last.scope == key.scope, last.idle == key.idle else { return short }
        return max(short, .seconds(60) - (now - read))
    }

    private var activeReads = 0
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []
    private var cache: [(key: OCTaskRowReadKey, value: OCTaskRowEvidence)] = []

    func read(_ client: OCSessionClient, key: OCTaskRowReadKey,
              canRead: @MainActor @Sendable (String?) -> Bool) async throws -> OCTaskRowEvidence? {
        if let cached = cache.first(where: { $0.key == key }) { return cached.value }
        let directory = key.scope.directory
        guard await canRead(directory) else { return nil }
        try await acquire()
        defer { release() }
        if let cached = cache.first(where: { $0.key == key }) { return cached.value }
        // The row may have waited for a slot while its location shut down.
        guard await canRead(directory) else { return nil }
        try Task.checkCancellation()

        let sessionID = key.scope.sessionID
        var rows: [OCValue] = []
        if !key.scope.rewound {
            let response = try await client.api.sessionMedia(
                sessionID, .history, query: ["type": "assistant", "order": "desc", "limit": "4"], waiting: false
            )
            guard case .array(let messages) = response["data"] else {
                throw OCError("OpenCode did not return the task preview.")
            }
            rows = messages.filter { $0["sessionID"].string.map { $0 == sessionID } ?? true }
        }
        try Task.checkCancellation()
        let assistant = OCTaskRowEvidence.assistant(rows)
        let artifact = await readArtifact(client.api, sessionID: sessionID, directory: directory, canRead: canRead)
        try Task.checkCancellation()
        let value = OCTaskRowEvidence(reply: assistant.reply, pulls: assistant.pulls, artifact: artifact,
                                      observedModel: OCTaskObservedModel.latestAssistant(inNewestFirst: rows))
        cache.removeAll(where: { $0.key.scope == key.scope })
        cache.append((key, value))
        if cache.count > 56 { cache.removeFirst() }
        return value
    }

    private func readArtifact(_ api: OCAPI, sessionID: String, directory: String?,
                              canRead: @MainActor @Sendable (String?) -> Bool) async -> OCTaskRowEvidence.Artifact? {
        // A session-scoped query lets OpenCode resolve its native location, including a worktree.
        guard await canRead(directory), !Task.isCancelled,
              let response = try? await api.get(OCArtifactLibrary.publishedPath, query: ["sessionID": sessionID]),
              !Task.isCancelled else { return nil }
        for row in response["data"].array.prefix(4) where row["sessionID"].string == sessionID {
            guard let item = OCArtifactItem(published: row, workspace: nil), let entry = row["entry"].string,
                  let title = OCTaskRowEvidence.summary(item.title) else { continue }
            let suffix = (item.filename as NSString).pathExtension.lowercased()
            var image: CGImage?
            var excerpt: String?
            let raster = ["png", "jpg", "jpeg", "gif", "webp", "heic"].contains(suffix)
            let text = ["md", "markdown", "txt", "html", "htm"].contains(suffix)
            if row["provider"].string == "local", raster || text, await canRead(directory), !Task.isCancelled,
               let bytes = try? await OCArtifactLibrary(api: api).thumbnailBytes(item, path: entry, rasterImage: raster),
               !Task.isCancelled {
                if raster {
                    image = await OCArtifactLibrary.rasterThumbnail(bytes)
                } else {
                    excerpt = OCTaskRowEvidence.artifactExcerpt(bytes, kind: item.kind, skipping: title)
                }
            }
            return .init(title: title, kind: item.kind, excerpt: excerpt, image: image)
        }
        return nil
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if activeReads < 3 {
            activeReads += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiting.isEmpty { activeReads -= 1 }
        else { waiting.removeFirst().continuation.resume() }
    }
}
