import SwiftUI

/// OpenCode often returns a separate assistant message for each tool. Group
/// adjacent steps without reordering conversation text, task links or media.
struct OCTranscriptActivity {
    private(set) var messages: [OCMessage] = []
    private(set) var groups: [String: [OCMessagePart]] = [:]
    /// Failed steps followed by a successful step in the same turn.
    private(set) var recovered = Set<String>()

    init(_ rows: [OCMessage], links: OCTranscriptChildIndex, captionsBefore: Set<String> = []) {
        var run: [OCMessagePart] = []
        var turn: [OCToolCard] = []
        func flush() {
            if let first = run.first { groups[first.id] = run }
            run = []
        }
        for message in rows {
            let hasCaption = captionsBefore.contains(message.id)
            if hasCaption { flush() }
            guard message.type == "assistant" else {
                flush()
                if message.type == "user" {
                    recovered.formUnion(OCToolCard.recovered(turn))
                    turn = []
                }
                messages.append(message)
                continue
            }
            var visible = hasCaption
            for part in message.parts {
                if part.transcriptText != nil {
                    flush()
                    visible = true
                } else if let tool = part.tool {
                    turn.append(tool)
                    if links.linkedParts.contains(part.id) {
                        flush()
                    } else {
                        if run.isEmpty { visible = true }
                        run.append(part)
                    }
                    if tool.output.contains(where: { $0["type"] == "file" }) {
                        flush()
                        visible = true
                    }
                } else if part.type == "reasoning", part.text?.isEmpty == false {
                    if run.isEmpty { visible = true }
                    run.append(part)
                }
            }
            if message.retryAttempt != nil || message.raw["error"] != .null || !links[message.id].isEmpty {
                flush()
                visible = true
            }
            if visible { messages.append(message) }
        }
        flush()
        recovered.formUnion(OCToolCard.recovered(turn))
    }
}

extension OCToolCard {
    /// The failed steps that a later one succeeded after, so the work went on.
    /// Takes the steps of one turn, oldest first.
    static func recovered(_ steps: [OCToolCard]) -> Set<String> {
        guard let success = steps.lastIndex(where: { $0.status == "completed" && !$0.activityFailed }) else { return [] }
        return Set(steps[..<success].filter(\.activityFailed).map(\.id))
    }

    var activityFailed: Bool {
        status == "error" || status == "failed" || error != .null ||
            scriptStopped || !inProgress && innerCalls.contains(where: \.failed)
    }

    var inProgress: Bool { status == "running" || status == "streaming" }

    /// Summarize structured failures without putting server output, command
    /// arguments or account information into the main transcript.
    var problem: String? {
        if !activityFailed { return nil }
        return OCActivityProblem.reason(error) ?? scriptProblem
    }
}

enum OCActivityProblem {
    static func reason(_ error: OCValue, provider: String? = nil, locale: Locale = .current,
                       timeZone: TimeZone = .current) -> String? {
        if let plain = providerReason(error, provider: provider, locale: locale, timeZone: timeZone) { return plain }
        switch error["status"].int {
        case 401: return "Sign-in is required."
        case 403: return "Access was denied."
        case 404: return "The requested item couldn’t be found."
        case 408, 504: return "The request timed out."
        case 409: return "The request conflicted with another change."
        case 429: return "The service reached a usage limit."
        case 500, 502, 503: return "The service couldn’t complete the request."
        default: break
        }
        switch error["type"].string?.lowercased() {
        case "permissionrejectederror", "permissiondeniederror", "permission.rejected": return "Permission was declined."
        case "aborted", "abortederror", "aborterror", "interrupted": return "The request was stopped."
        case "timeout", "timeouterror": return "The request timed out."
        case "providerautherror": return "The model provider needs you to sign in again."
        default: return nil
        }
    }
}

struct OCActivityDisclosure: View {
    let steps: [OCMessagePart]
    let recovered: Set<String>
    @Binding var expanded: Set<String>
    let animated: Bool
    var tasks: [OCSession] = []
    let api: OCAPI
    var deleteAction: (String) -> OCDeleteMessageButton? = { _ in nil }
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.ocOpenedParts) private var parts

    private var key: String { "activity-" + (steps.first?.id ?? "") }
    private var open: Bool { expanded.contains(key) }
    private var groupDeleteAction: OCDeleteMessageButton? {
        guard let first = steps.first.flatMap({ deleteAction($0.id) }),
              steps.allSatisfy({ deleteAction($0.id)?.messageID == first.messageID }) else { return nil }
        return first
    }

    var body: some View {
        if steps.count == 1, let tool = steps.first?.tool {
            OCStepRow(tool: tool, open: open, recovered: recovered.contains(tool.id), animated: animated, tasks: tasks, api: api) { toggle(key) }
                .padding(.horizontal, 8)
                .messageDeleteMenu(groupDeleteAction)
        } else {
            group
        }
    }

    private var group: some View {
        let tools = steps.compactMap(\.tool)
        let failure = tools.last { $0.activityFailed && !recovered.contains($0.id) }
        let running = tools.last(where: \.inProgress)
        let summary = failure ?? running ?? tools.last
        return VStack(alignment: .leading, spacing: 2) {
            Button { toggle(key) } label: {
                HStack(spacing: 7) {
                    if failure != nil {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(palette.warn)
                    }
                    Text(verbatim: summary?.activityTitle(tasks: tasks) ?? "Thought process")
                        .lineLimit(size.isAccessibilitySize ? nil : 2)
                        .multilineTextAlignment(.leading)
                    if running != nil { OCWorkingDots(animated: animated) }
                    if tools.count > 1 {
                        Text("· \(tools.count) steps").foregroundStyle(palette.muted).fixedSize()
                    }
                    OCDisclosureChevron(open: open)
                }
                .font(.subheadline)
                .foregroundStyle(failure == nil ? palette.muted : palette.ink)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("activity." + (steps.first?.id ?? ""))
            .accessibilityHint(open ? "Hides the steps" : "Shows the steps")
            .messageDeleteMenu(groupDeleteAction)
            if let reason = failure?.problem, !open {
                Text(verbatim: reason).font(.footnote).foregroundStyle(palette.muted)
            }
            if open {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(steps) { step in
                        if let tool = step.tool {
                            OCStepRow(tool: tool, open: expanded.contains(step.id),
                                      recovered: recovered.contains(tool.id), marksContinuation: true, animated: animated, tasks: tasks,
                                      api: api) { toggle(step.id) }
                                .messageDeleteMenu(deleteAction(step.id))
                        } else if let text = step.text {
                            thought(text, id: step.id)
                                .messageDeleteMenu(deleteAction(step.id))
                        }
                    }
                }
                .padding(.leading, 14).padding(.vertical, 4)
                .overlay(alignment: .leading) { Capsule().fill(palette.border).frame(width: 1.5) }
            }
        }
        .padding(.horizontal, 8)
        .ocKeepsInView(open: open)
    }

    @ViewBuilder private func thought(_ text: String, id: String) -> some View {
        let words = Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        Group {
            if steps.count == 1 { words } else {
                DisclosureGroup("Thought process", isExpanded: Binding(
                    get: { expanded.contains(id) },
                    set: { new in if expanded.contains(id) != new { toggle(id) } }
                )) { words }
                .ocKeepsInView(open: expanded.contains(id))
            }
        }
        .foregroundStyle(palette.muted).font(.footnote)
    }

    private func toggle(_ id: String) {
        parts?.willChange?()
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
    }
}

/// A page of facts for a message in the chat. Technical detail stays
/// available for diagnosis and sharing an identifier with support.
struct OCActivityDetail: View {
    let facts: OCActivityFacts
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: facts.icon).font(.title2).foregroundStyle(palette.accentInk)
                        Text(verbatim: facts.title).font(.title3.weight(.semibold))
                        if !facts.summary.isEmpty { Text(verbatim: facts.summary).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                }
                if facts.fields.contains(where: { !$0.1.isEmpty }) {
                    Section { OCActivityValues(entries: facts.fields) }
                }
                if facts.technical.contains(where: { !$0.1.isEmpty }) {
                    Section {
                        DisclosureGroup("Technical details") { OCActivityValues(entries: facts.technical, monospaced: true) }
                    }
                }
            }
            .ocForm()
            .navigationTitle(facts.page)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 440)
        #endif
    }
}
