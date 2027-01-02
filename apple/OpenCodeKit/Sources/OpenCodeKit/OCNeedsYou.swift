import SwiftUI

/// One question or approval that waits for the owner, from any project.
struct OCNeed: Identifiable, Equatable, Sendable {
    let decision: OCTaskDecision
    let channel: OCSession
    /// The task that asks, when it isn't the project's own chat.
    let task: String?
    let folder: String?
    let since: Date?
    /// Set while only this device says that it waits.
    var pending: OCPendingApproval.State? = nil

    var id: String { decision.id }

    var title: String {
        switch decision.kind {
        case .permission:
            let action = decision.raw["action"].string ?? ""
            return OCMakeRequest(action: action, metadata: decision.raw["metadata"])?.title() ?? OCPermissionAction(action).title
        case .form:
            if let review = OCMockupReview.Question(decision.raw) { return review.words }
            let summary = OCFormData(raw: decision.raw).summary
            return summary.isEmpty ? String(localized: "A question") : summary
        }
    }

    /// Everything open now, the one that has waited longest first.
    static func all(in directory: OCTaskDirectory?, now: Date = .now) -> [OCNeed] {
        guard let directory else { return [] }
        let tasks = Dictionary(directory.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return sorted(directory.decisions.flatMap { id, asks -> [OCNeed] in
            guard let channel = directory.channel(for: id) else { return [] }
            let task = tasks[id]
            let updated = (task?.session ?? channel).updatedAt
            return asks.map { ask in
                OCNeed(decision: ask, channel: channel, task: id == channel.id ? nil : task?.title,
                       folder: task?.session.directory ?? channel.directory,
                       since: asked(ask.requestID, now: now) ?? updated)
            }
        })
    }

    static func sorted(_ needs: [OCNeed]) -> [OCNeed] {
        needs.sorted {
            let lhs = $0.since ?? .distantFuture, rhs = $1.since ?? .distantFuture
            return lhs == rhs ? $0.id < $1.id : lhs < rhs
        }
    }

    @MainActor static func visible(in workspace: OCWorkspace) -> [OCNeed] {
        let listed = workspace.isOnline ? all(in: workspace.taskDirectory).filter {
            $0.decision.kind != .form || workspace.showsMockupQuestion($0.decision.raw, in: $0.decision.sessionID)
        } : []
        let answerable = Set(listed.filter { workspace.canAnswerTaskDecision($0.decision) }.map(\.id))
        // An alert is there before the list is, and can be answered before the list was checked.
        let known = workspace.pendingApprovals.values.compactMap { approval -> OCNeed? in
            guard let decision = OCTaskDecision(sessionID: approval.request.sessionID, kind: .permission, raw: approval.raw),
                  !answerable.contains(decision.id),
                  let channel = workspace.knownRow(approval.request.conversationID), channel.archivedAt == nil else { return nil }
            return OCNeed(decision: decision, channel: channel, task: workspace.askerTitle(approval, in: channel.id), folder: channel.directory,
                          since: asked(decision.requestID), pending: approval.state)
        }
        guard !known.isEmpty else { return listed }
        let replaced = Set(known.map(\.id))
        return sorted(listed.filter { !replaced.contains($0.id) } + known)
    }

    /// OpenCode begins a request's ID with the time it was made: twelve hex digits, of which the last three
    /// count requests within a millisecond. The digits hold about two years, so the latest match counts.
    static func asked(_ requestID: String, now: Date = .now) -> Date? {
        guard let mark = requestID.firstIndex(of: "_") else { return nil }
        let digits = requestID[requestID.index(after: mark)...].prefix(12)
        guard digits.count == 12, digits.allSatisfy(\.isHexDigit), let value = Int64(digits, radix: 16) else { return nil }
        let span: Int64 = 1 << 36
        // The server's clock can be a little ahead.
        let latest = Int64(now.timeIntervalSince1970 * 1000) + 5 * 60_000
        let age = (latest - (value >> 12)) % span
        let date = Date(timeIntervalSince1970: Double(latest - age) / 1000)
        // A made-up ID gives a random time. Nothing real waits for a year.
        return now.timeIntervalSince(date) < 365 * 24 * 60 * 60 ? min(date, now) : nil
    }

    static func count(_ number: Int) -> String {
        number == 1 ? String(localized: "1 needs you") : String(localized: "\(number) need you")
    }

    /// "5 min", "3 hr" or "2 days".
    static func wait(since: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(since))
        guard seconds >= 60 else { return String(localized: "now") }
        return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 1,
                                                          fractionalPart: .hide(rounded: .down)))
    }

    /// The row that opens after an answer: the next one down, or else the first one left.
    static func next(after id: String, in rows: [OCNeed], answered: Set<String>) -> String? {
        let open = rows.filter { !answered.contains($0.id) && $0.id != id }
        guard let place = rows.firstIndex(where: { $0.id == id }) else { return open.first?.id }
        let later = Set(rows[place...].map(\.id))
        return (open.first { later.contains($0.id) } ?? open.first)?.id
    }
}

extension EnvironmentValues {
    /// What the row around a question or approval already says. Its card then leaves out its frame and that title.
    @Entry var ocRowTitle: String?
}

/// The frame of a question or approval. Unfolded in a list, it has none of its own.
struct OCDecisionFrame: ViewModifier {
    @Environment(\.ocRowTitle) private var row

    @ViewBuilder func body(content: Content) -> some View {
        if row == nil {
            content.padding(16).frame(maxWidth: .infinity, alignment: .leading).duetCard(cornerRadius: 22)
        } else {
            content.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Everything that waits for the owner, from every project. Each row unfolds into its answers.
struct OCNeedsYou: View {
    let workspace: OCWorkspace
    let wide: Bool
    /// The chat the list belongs to. Its own questions are already on screen, so they offer no way there.
    let hereID: String
    let openChat: (OCSession) -> Void
    let openMockup: (OCMockupReview.Question, String) -> Void
    @State private var expanded: String?
    /// What was answered while the list is open. It stays in its place until the list closes.
    @State private var answers: [String: Answer] = [:]
    @State private var started = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Answer {
        let need: OCNeed
        let words: String
    }

    private var rows: [OCNeed] {
        OCNeed.sorted(OCNeed.visible(in: workspace).filter { answers[$0.id] == nil } + answers.values.map(\.need))
    }

    var body: some View {
        let rows = self.rows
        VStack(alignment: .leading, spacing: 0) {
            if let notice = workspace.permissionNotice {
                Button { workspace.permissionNotice = nil } label: {
                    Label(notice, systemImage: "xmark").font(.footnote).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 6)
                }
                .buttonStyle(.plain).foregroundStyle(palette.warn)
                .accessibilityHint("Dismisses this message")
                .accessibilityIdentifier("needs.permissionNotice")
            }
            ForEach(rows) { need in
                if need.id != rows.first?.id { Divider() }
                if let answer = answers[need.id] {
                    done(need, words: answer.words)
                } else {
                    row(need)
                    if expanded == need.id { unfolded(need) }
                }
            }
            if workspace.isOnline, workspace.incompleteDecisionDiscovery {
                Text("Some projects couldn’t be checked, so something may be missing here.")
                    .font(.footnote).foregroundStyle(palette.warn)
                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 8)
            } else if rows.isEmpty {
                Text(workspace.isOnline && workspace.checkingRecentDecisions ? "Checking for requests…" : "Nothing needs you")
                    .foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .accessibilityIdentifier("needs.empty")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("needs.list")
        .onAppear {
            guard !started else { return }
            started = true
            // A single question needs no second tap.
            if rows.count == 1 { expanded = rows[0].id }
        }
    }

    private func row(_ need: OCNeed) -> some View {
        let large = type.isAccessibilitySize, open = expanded == need.id
        return HStack(spacing: 12) {
            OCTaskRing(status: .needsYou, size: 21).allowsHitTesting(false)
            VStack(alignment: .leading, spacing: 1) {
                OCDecisionText(need.title).font(.callout.weight(.semibold)).lineLimit(open || large ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: need.channel.sidebarTitle).font(.subheadline).foregroundStyle(palette.muted)
                    .lineLimit(large ? nil : 1).allowsHitTesting(false).accessibilityHidden(true)
                if large { waited(need) }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !large { waited(need) }
        }
        .padding(.vertical, 9)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
        .modifier(OCDecisionTextAction(label: "\(need.title), \(need.channel.sidebarTitle)",
                                       identifier: "needs.row." + need.decision.requestID, disclosure: open) {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { expanded = open ? nil : need.id }
        })
    }

    @ViewBuilder private func waited(_ need: OCNeed) -> some View {
        if let since = need.since {
            TimelineView(.everyMinute) { time in
                let words = OCNeed.wait(since: since, now: max(time.date, .now))
                Text(verbatim: words).font(.subheadline).monospacedDigit().foregroundStyle(palette.muted).fixedSize()
                    .accessibilityLabel(Text("Waiting: \(words)"))
            }
        }
    }

    private func done(_ need: OCNeed, words: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                .frame(width: 21).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                OCDecisionText(need.title).font(.callout.weight(.semibold)).foregroundStyle(palette.muted)
                OCDecisionText(words, verbatim: true).font(.subheadline).foregroundStyle(palette.muted)
            }
            .lineLimit(type.isAccessibilitySize ? nil : 2)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 9)
        .frame(minHeight: 58)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("needs.done." + need.decision.requestID)
    }

    private func unfolded(_ need: OCNeed) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if need.pending != nil || workspace.canAnswerTaskDecision(need.decision) {
                Group {
                    switch need.decision.kind {
                    case .permission:
                        OCPermissionCard(workspace: workspace, sessionID: need.decision.sessionID, item: need.decision.raw,
                                         place: need.channel.id, asking: need.task, pending: need.pending, said: { answered(need, $0) }, onComplete: refresh)
                    case .form:
                        if let review = OCMockupReview.Question(need.decision.raw) {
                            Button("Open mockup", systemImage: "arrow.up.right") { openMockup(review, need.decision.sessionID) }
                                .buttonStyle(.plain)
                                .foregroundStyle(palette.accentInk)
                                .padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
                        } else {
                            OCFormCard(client: workspace.client, sessionID: need.decision.sessionID, item: need.decision.raw,
                                       asking: need.task, folder: need.folder, workspace: workspace,
                                       said: { answered(need, $0) }, onComplete: refresh)
                        }
                    }
                }
                .environment(\.ocRowTitle, need.title)
                .environment(\.ocOpenedParts, nil)
            } else if workspace.taskIssue == nil, !workspace.missesDecisions {
                Text("Checking this request…").font(.footnote).foregroundStyle(palette.muted)
            }
            if need.channel.id != hereID {
                Button { openChat(need.channel) } label: {
                    Text("Open chat").font(.subheadline.weight(.medium)).foregroundStyle(palette.muted)
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("needs.open")
            }
        }
        .padding(.leading, wide && !type.isAccessibilitySize ? 33 : 0)
        .padding(.bottom, 10)
    }

    private func answered(_ need: OCNeed, _ words: String) {
        let rows = self.rows
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
            answers[need.id] = Answer(need: need, words: words)
            expanded = OCNeed.next(after: need.id, in: rows, answered: Set(answers.keys))
        }
    }

    private func refresh() {
        workspace.reloadTasks()
        Task { await workspace.synchronize() }
    }
}
