import QuartzCore
import SwiftUI

struct OCTranscriptReplyLink: Equatable {
    let reportID: String
    let child: OCSession
    let title: String
    var grouped: OCGroupedTaskLinks.Anchor? = nil

    static let scheme = "unbound-transcript-task"

    var url: URL? {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "report"
        components.queryItems = [URLQueryItem(name: "id", value: reportID)]
        return components.url
    }
}

/// Link only native child receipts and verified references to this conversation's direct children.
/// A task name or an ID in message text alone is never a link.
struct OCTranscriptChildIndex {
    private let attached: [String: [OCSession]]
    private let reports: [String: OCSession]
    let knownChildIDs: Set<String>
    /// The tasks a reply is about, by the native part that anchors their line.
    private var about: [String: [OCSession]] = [:]
    private var failures: [String: OCTranscriptFailure] = [:]
    private var replies: [String: [OCTranscriptReplyLink]] = [:]
    private(set) var receipts: [String: [String: OCToolCard]] = [:]
    private(set) var linkedParts = Set<String>()

    init(messages: [OCMessage], children: [OCSession], parentID: String, projectID: String? = nil, gaps: Set<String> = []) {
        knownChildIDs = Set(children.filter { $0.id != parentID && $0.parentID == parentID }.map(\.id))
        var available: [String: OCSession] = [:]
        for child in children where child.id != parentID && child.parentID == parentID && child.archivedAt == nil {
            available[child.id] = child
        }
        var grouped: [String: [OCSession]] = [:]
        var updates: [String: OCSession] = [:]
        var started = Set<String>()
        var request: String?
        var announcement: String?
        for message in messages where !available.isEmpty {
            if gaps.contains(message.id) { request = nil; announcement = nil }
            switch message.type {
            case "user":
                request = message.id
                announcement = nil
            // An emoji doesn't end the turn it arrives in.
            case "synthetic" where message.isReaction: break
            case "synthetic":
                request = nil
                announcement = nil
                let source = message.raw["metadata"]
                if source["source"].string == "subagent", let id = source["childID"].string {
                    updates[message.id] = available[id]
                }
            case "idle", "system", "location-switched":
                request = nil
                announcement = nil
            case "assistant":
                for part in message.parts {
                    // Keep the task linked even when its empty pre-tool text will not draw a bubble.
                    if message.words(in: part, keepingEmptyTagAnchor: true) != nil {
                        announcement = part.id
                        continue
                    }
                    guard part.type == "tool", let receipt = OCToolCard.taskReceipt(part.raw),
                          let child = available[receipt.id] else { continue }
                    if receipt.isLaunch {
                        guard started.insert(receipt.id).inserted else { continue }
                    } else {
                        // A follow-up can direct an existing task. It is not a second launch.
                        guard request != nil || announcement != nil else { continue }
                    }
                    // Explanations and tool receipts can share one native message
                    // or arrive in separate assistant messages within this turn.
                    // Link to the last actual bubble before the tool, never infer
                    // a launch from a name in prose.
                    let owner = announcement ?? request ?? message.id
                    if grouped[owner]?.contains(where: { $0.id == receipt.id }) != true {
                        grouped[owner, default: []].append(child)
                        // The linked caption already names this task. Keep the
                        // successful launch receipt on the caption itself.
                        if let tool = part.tool, tool.status == "completed", tool.error == .null {
                            receipts[owner, default: [:]][child.id] = tool
                            linkedParts.insert(part.id)
                        }
                    }
                }
            // OpenCode can shorten the chat in the middle of a turn. The turn goes on, so the links do too.
            default: break
            }
        }
        attached = grouped
        reports = updates
        if !available.isEmpty { placeTasks(messages, gaps: gaps) }
        // One answer may cover several native reports. Keep each receipt
        // individually tappable and connect only a real adjacent answer.
        var answer: OCMessage?
        var adjoiningReports: [OCMessage] = []
        for message in messages.reversed() {
            defer {
                if gaps.contains(message.id) {
                    if let answer, !adjoiningReports.isEmpty { attachReplyLinks(adjoiningReports.reversed(), to: answer) }
                    answer = nil
                    adjoiningReports.removeAll(keepingCapacity: true)
                }
            }
            // Tool-only messages no longer separate a report from its reply.
            // A real task launch, attachment or human turn still breaks the join.
            if message.type == "assistant", !message.hasConversationContent, grouped[message.id] == nil { continue }
            if message.type == "compaction" || message.isReaction { continue }
            if updates[message.id] != nil, answer != nil {
                adjoiningReports.append(message)
            } else {
                if let answer, !adjoiningReports.isEmpty {
                    attachReplyLinks(adjoiningReports.reversed(), to: answer)
                    adjoiningReports.removeAll(keepingCapacity: true)
                }
                let hasProse = message.type == "assistant" && message.parts.first { part in
                    if let tool = part.tool { return !tool.files.isEmpty }
                    return message.words(in: part) != nil
                }?.transcriptText != nil
                answer = hasProse ? message : nil
            }
        }
        if let answer, !adjoiningReports.isEmpty { attachReplyLinks(adjoiningReports.reversed(), to: answer) }
        if let projectID, !available.isEmpty {
            let local = available.filter { $0.value.projectID == projectID }
            for (partID, links) in OCGroupedTaskLinks.place(in: messages, children: children, available: local, parentID: parentID, gaps: gaps) {
                // A structured update names its own tasks. Don't also guess which of its lines a report refers to.
                replies[partID] = links.isEmpty ? nil : links
            }
        }
    }

    private mutating func attachReplyLinks(_ adjoining: ReversedCollection<[OCMessage]>, to answer: OCMessage) {
        let candidates: [OCTranscriptReplyLink] = adjoining.compactMap { report in
            guard let child = reports[report.id], let state = report.raw["metadata"]["state"].string,
                  ["completed", "error", "interrupted"].contains(state) else { return nil }
            let title = child.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return OCTranscriptReplyLink(reportID: report.id, child: child, title: title)
        }
        var owned = Set<String>()
        for candidate in candidates.sorted(by: { $0.title.count > $1.title.count }) {
            // Distinct native tasks can have the same title. Preserve their
            // separate receipt links when the prose cannot pick one.
            guard !owned.contains(candidate.child.id),
                  !candidates.contains(where: {
                      $0.child.id != candidate.child.id && $0.title.caseInsensitiveCompare(candidate.title) == .orderedSame
                  }) else { continue }
            for part in answer.parts {
                guard let text = answer.words(in: part) else { continue }
                // Keep the lasso visible when the title might sit below the
                // bubble's collapsed preview.
                guard Self.canLinkReport(in: text), OCTranscriptBlock.links(candidate, in: text, alongside: replies[part.id] ?? []) else { continue }
                replies[part.id, default: []].append(candidate)
                owned.insert(candidate.child.id)
                break
            }
        }
    }

    /// A readable tail can only link a report immediately before it. Be
    /// conservative about tool-only steps whose task receipts may end the join.
    static func mayLinkReport(beforeTailOf messages: [OCMessage], after boundary: String? = nil) -> Bool {
        if let boundary, messages.last?.id == boundary { return false }
        for message in messages.dropLast().reversed() {
            if (message.type == "assistant" && !message.hasConversationContent) || message.type == "compaction" || message.isReaction {
                if message.id == boundary { break }
                continue
            }
            let metadata = message.raw["metadata"]
            guard message.type == "synthetic", metadata["source"].string == "subagent",
                  metadata["childID"].string != nil else { return false }
            if ["completed", "error", "interrupted"].contains(metadata["state"].string ?? "") { return true }
            if message.id == boundary { break }
        }
        return false
    }

    static func canLinkReport(in text: String) -> Bool {
        text.utf8.count <= 2_400 && text.filter({ $0 == "\n" }).count <= 22
    }

    /// Gives each reply the tasks it is about: what it starts or directs, and what reported since the
    /// last reply the owner could read. Work that no reply follows shows only in the list of tasks.
    private mutating func placeTasks(_ messages: [OCMessage], gaps: Set<String>) {
        var waiting: [OCSession] = []
        func add(_ tasks: [OCSession]) {
            for task in tasks where !waiting.contains(where: { $0.id == task.id }) { waiting.append(task) }
        }
        var latest: [String: String] = [:]
        for message in messages {
            if gaps.contains(message.id) { waiting.removeAll(keepingCapacity: true) }
            switch message.type {
            case "user":
                // The answer to the owner is about what they asked, not about what came in before.
                waiting = attached[message.id] ?? []
            case "synthetic" where !message.isReaction:
                guard let task = reports[message.id] else { continue }
                if let earlier = latest.updateValue(message.id, forKey: task.id) { failures[earlier] = nil }
                let state = message.raw["metadata"]["state"].string
                if state == "error" || state == "interrupted" {
                    // A task that didn't finish has its own line.
                    failures[message.id] = .init(task: task, stopped: state == "interrupted")
                    waiting.removeAll { $0.id == task.id }
                } else {
                    add([task])
                }
            case "assistant":
                // Anchor to the native part independently of which quick
                // actions this device can offer. That part may show only a chip.
                for part in message.parts where message.words(in: part, keepingEmptyTagAnchor: true) != nil {
                    let direct = attached[part.id] ?? []
                    if let text = part.transcriptText, OCReplyMarkup.isEmptyTagPair(text, streaming: message.finish == nil) {
                        // Keep this tool's line, but let unrelated reports wait for a real reply.
                        if !direct.isEmpty {
                            about[part.id] = direct
                            waiting.removeAll { task in direct.contains { $0.id == task.id } }
                        }
                        continue
                    }
                    add(direct)
                    if !waiting.isEmpty { about[part.id] = waiting }
                    waiting = []
                }
                add(attached[message.id] ?? [])
            default: break
            }
        }
    }

    /// Whether a message shows the same tasks and links in both.
    func matches(_ other: Self, for message: OCMessage) -> Bool {
        let id = message.id
        // Either side may be the one that has the first link of the conversation.
        let owners = hasNoLinks && other.hasNoLinks ? [id] : [id] + message.parts.map(\.id)
        return failures[id] == other.failures[id]
            && owners.allSatisfy {
                about[$0] == other.about[$0] && receipts[$0] == other.receipts[$0] && replies[$0] == other.replies[$0]
            }
    }

    private var hasNoLinks: Bool { about.isEmpty && receipts.isEmpty && replies.isEmpty }

    func showsTasks(for message: OCMessage) -> Bool {
        !about.isEmpty && message.parts.contains { about[$0.id] != nil }
    }

    func taskLinks(in message: OCMessage) -> [OCInternalMessages.TaskLink] {
        message.parts.enumerated().flatMap { offset, part in
            tasks(for: part.id).map { task in
                OCInternalMessages.TaskLink(partID: part.id, offset: offset, task: task, receipt: receipts[part.id]?[task.id])
            }
        }
    }

    struct AssistantPart {
        let words: String?
        let tasks: [OCSession]
        let receipt: OCToolCard?
    }

    func assistantPart(_ part: OCMessagePart, in message: OCMessage) -> AssistantPart {
        let tasks = tasks(for: part.id)
        let receipt = tasks.first.flatMap { receipts[part.id]?[$0.id] }
        return AssistantPart(words: message.words(in: part), tasks: tasks, receipt: receipt)
    }

    func linkedTasks(in messages: [OCMessage]) -> Set<String> {
        var ids = Set<String>()
        for message in messages {
            if let failure = failure(message.id) { ids.insert(failure.task.id) }
            guard message.type == "assistant" else { continue }
            for part in message.parts {
                ids.formUnion(tasks(for: part.id).map(\.id))
                ids.formUnion(replyLinks(for: part.id).map(\.child.id))
            }
        }
        return ids
    }

    subscript(_ messageID: String) -> [OCSession] { attached[messageID] ?? [] }
    func report(_ messageID: String) -> OCSession? { reports[messageID] }
    func tasks(for partID: String) -> [OCSession] { about[partID] ?? [] }
    func failure(_ messageID: String) -> OCTranscriptFailure? { failures[messageID] }
    func replyLinks(for partID: String) -> [OCTranscriptReplyLink] { replies[partID] ?? [] }
}

/// Four small dots that lift in turn. Their fixed view bounds keep the text, the
/// transcript and its scroll anchor still.
struct OCWorkingDots: View {
    var animated: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static let period = 1.2
    nonisolated static let size = CGSize(width: 25, height: 13)

    nonisolated static func lift(index: Int, time: TimeInterval) -> Double {
        let cycle = (time - Double(index) * 0.13).truncatingRemainder(dividingBy: period)
        let progress = cycle < 0 ? cycle + period : cycle
        return progress < 0.50 ? sin(progress * .pi / 0.50) : 0
    }

    nonisolated static func strength(_ lift: Double) -> Double { 0.35 + 0.65 * lift }

    nonisolated static func dot(_ index: Int, lift: Double) -> CGRect {
        let side: CGFloat = 3.3, gap: CGFloat = 3.5
        let row = side * 4 + gap * 3
        return CGRect(x: (size.width - row) / 2 + CGFloat(index) * (side + gap),
                      y: (size.height - side) / 2 + 1.5 - CGFloat(lift) * 4, width: side, height: side)
    }

    var body: some View {
        Group {
            if animated && !reduceMotion {
                OCLiftingDots(tint: palette.muted)
            } else {
                Canvas { context, _ in
                    for index in 0..<4 {
                        context.fill(Path(ellipseIn: Self.dot(index, lift: 0.5)),
                                     with: .color(palette.muted.opacity(Self.strength(0.5))))
                    }
                }
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct OCLiftingDots: OCArtifactRepresentable {
    let tint: Color

    #if os(macOS)
    func makeNSView(context: Context) -> OCLiftingDotsView { OCLiftingDotsView() }
    func updateNSView(_ view: OCLiftingDotsView, context: Context) { update(view, context) }
    #else
    func makeUIView(context: Context) -> OCLiftingDotsView { OCLiftingDotsView() }
    func updateUIView(_ view: OCLiftingDotsView, context: Context) { update(view, context) }
    #endif

    private func update(_ view: OCLiftingDotsView, _ context: Context) {
        view.tint(tint.resolve(in: context.environment).cgColor)
    }
}

private final class OCLiftingDotsView: OCLoopingLayersView {
    private lazy var dots = (0..<4).map { _ in shape() }

    override init() {
        super.init()
        let times = Self.times(period: OCWorkingDots.period)
        let start = canvas.convertTime(CACurrentMediaTime(), from: nil)
        Self.still {
            for (index, dot) in dots.enumerated() {
                let lifts = times.map { OCWorkingDots.lift(index: index, time: $0) }
                let paths = lifts.map { CGPath(ellipseIn: OCWorkingDots.dot(index, lift: $0), transform: nil) }
                dot.play("path", paths, period: OCWorkingDots.period, from: start)
                dot.play(numbers: "opacity", lifts.map { OCWorkingDots.strength($0) }, period: OCWorkingDots.period, from: start)
            }
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func tint(_ color: CGColor) {
        Self.still { dots.forEach { $0.fillColor = color } }
    }
}
