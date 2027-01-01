import Foundation
import Observation
import SwiftUI

struct OCGoalEditor: View {
    let api: OCAPI
    let sessionID: String
    let directory: String

    var body: some View {
        OCGoalForm(api: api, sessionID: sessionID, directory: directory)
            .id(Scope(server: api.scopeID, sessionID: sessionID, directory: directory))
    }

    private struct Scope: Hashable {
        let server: UUID
        let sessionID: String
        let directory: String
    }
}

private struct OCGoalForm: View {
    @State private var model: OCGoalEditorState
    @State private var confirmClear = false
    @State private var changing = false
    @State private var readRevision: UInt64?
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?

    init(api: OCAPI, sessionID: String, directory: String) {
        _model = State(initialValue: OCGoalEditorState(api: api, sessionID: sessionID, directory: directory))
    }

    private typealias GoalState = OCGoalEditorState.GoalState

    private var serverRead: OCCatalogRead<Bool> {
        OCCatalogRead(scope: phase == .active && !model.isBusy,
                      revision: catalogs?.revision(.goal, for: model.sessionID))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if model.sessionID.isEmpty {
                Text("Open a conversation to set its goal.").font(.callout).foregroundStyle(.secondary)
            } else if !model.loaded && model.busy == .loading {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Loading goal").font(.callout).foregroundStyle(.secondary) }
            } else if model.loaded {
                statusSection
                if showsEditor { editorSection }
            } else {
                Button("Try again") { Task { await model.refresh() } }
            }
            if let errorMessage = model.errorMessage {
                banner(errorMessage, icon: "exclamationmark.triangle.fill", tint: .red)
            }
            else if let noticeMessage = model.noticeMessage { banner(noticeMessage, icon: "checkmark.circle.fill", tint: .green) }
            if model.showsRefresh {
                Button("Refresh") { Task { await model.refresh() } }
                    .disabled(model.isBusy)
            }
            DisclosureGroup("When a goal pauses") {
                Text("A goal pauses after 50 rounds, after 3 rounds without progress, after 30 minutes of waiting, when the server restarts, or when you stop the conversation. Resume it to continue with a fresh limit.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
            }
            .font(.footnote).foregroundStyle(.secondary)
        }
        .ocProjectDoneToolbar(disabled: model.isBusy || model.hasLocalDraft)
        .task {
            readRevision = serverRead.revision
            await model.refresh()
        }
        .onChange(of: serverRead) { _, read in
            if read.scope, read.revision != readRevision {
                Task {
                    guard !model.isBusy else { return }
                    readRevision = read.revision
                    await model.refresh()
                }
            }
        }
        .alert("Clear this goal?", isPresented: $confirmClear) {
            Button("Clear goal", role: .destructive) { Task { await model.apply(.clear) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removing the goal stops automatic follow-up and keeps your conversation history.")
        }
    }

    /// A goal under way shows itself. A new one is typed only when asked for, or when some text is already waiting.
    private var showsEditor: Bool {
        guard let goal = model.goal, goal.status != .complete else { return true }
        return changing || model.hasLocalDraft
    }

    @ViewBuilder private var header: some View {
        // The page is already titled Goal. Show only a goal's state here.
        if model.goal != nil { statusPill }
    }

    private var statusPill: some View {
        let label = model.goal?.status.label ?? "Off"
        let tint = model.goal?.status.tint ?? Color.secondary
        return HStack(spacing: 6) { Circle().fill(tint).frame(width: 8, height: 8); Text(label).font(.caption.weight(.semibold)) }
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background(tint.opacity(0.14), in: Capsule()).foregroundStyle(tint)
            .accessibilityElement(children: .combine).accessibilityLabel("Goal status \(label)")
    }

    @ViewBuilder
    private var statusSection: some View {
        if let goal = model.goal {
            VStack(alignment: .leading, spacing: 10) {
                Text(goal.objective).font(.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { meta(for: goal) }
                    VStack(alignment: .leading, spacing: 4) { meta(for: goal) }
                }.font(.caption).foregroundStyle(.secondary)
                if let reason = goal.reason {
                    Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions(for: goal) }
                    VStack(alignment: .leading, spacing: 8) { actions(for: goal) }
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.secondary.opacity(0.2)) }
        } else {
            Text("Set a goal and OpenCode keeps working on it here, round after round, until it’s done.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func meta(for goal: GoalState) -> some View {
        Text("\(goal.rounds) of \(goal.maxRounds) rounds")
        if goal.status == .active && goal.stalls > 0 { Text("\(goal.stalls) of 3 stalled rounds").foregroundStyle(.orange) }
        if let updated = goal.updatedDate { Text("Updated \(updated.formatted(date: .abbreviated, time: .shortened))") }
    }

    @ViewBuilder
    private func actions(for goal: GoalState) -> some View {
        if goal.status == .active {
            Button { Task { await model.apply(.pause) } } label: { Label("Pause", systemImage: "pause.fill").frame(minHeight: 32) }
                .buttonStyle(.bordered).disabled(model.isBusy)
        } else if goal.status == .paused {
            Button { Task { await model.apply(.resume) } } label: { Label("Resume", systemImage: "play.fill").frame(minHeight: 32) }
                .ocProminent().disabled(model.isBusy)
        }
        if !showsEditor {
            Button { changing = true } label: { Label("Change", systemImage: "pencil").frame(minHeight: 32) }
                .buttonStyle(.bordered).disabled(model.isBusy)
                .accessibilityIdentifier("goal.change")
        }
        Button(role: .destructive) { confirmClear = true } label: { Label("Clear", systemImage: "trash").frame(minHeight: 32) }
            .buttonStyle(.bordered).disabled(model.isBusy)
    }

    private var editorSection: some View {
        let binding = Binding(get: { model.draft }, set: model.editDraft)
        let overLimit = model.effectiveCount > OCGoalEditorState.maxObjective
        // The limit matters only when it is close.
        let count = Text(model.effectiveCount > OCGoalEditorState.maxObjective * 9 / 10
                         ? "\(model.effectiveCount) of \(OCGoalEditorState.maxObjective) characters" : "")
            .font(.caption).foregroundStyle(overLimit ? .red : .secondary)
        let submit = Button {
            Task {
                await model.start()
                if model.errorMessage == nil { changing = false }
            }
        } label: {
            HStack(spacing: 6) {
                if model.busy == .writing { ProgressView().controlSize(.small) }
                Text(model.goal == nil || model.goal?.status == .complete ? "Start goal" : "Replace goal")
            }
            .frame(minHeight: 32)
        }.ocProminent().disabled(!model.canSubmit).accessibilityHint("Starts working on this goal in this conversation")
        let replacing = model.goal.map { $0.status != .complete } == true
        let keep = Button("Keep current goal") {
            model.discardDraft()
            changing = false
        }.buttonStyle(.plain).foregroundStyle(palette.muted).frame(minHeight: 44).disabled(model.isBusy)
        return VStack(alignment: .leading, spacing: 8) {
            Text(model.goal == nil ? "Goal" : "New goal").font(.subheadline.weight(.medium))
            TextField("Goal", text: binding, prompt: Text("What should be finished?").foregroundStyle(palette.muted), axis: .vertical)
                .lineLimit(3...8).ocShiftReturn().ocField(needsAttention: overLimit)
                .disabled(model.isBusy).accessibilityLabel("Goal objective")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { count; Spacer(minLength: 8); if replacing { keep }; submit }
                VStack(alignment: .leading, spacing: 8) { count; submit; if replacing { keep } }
            }
            if let validationMessage = model.validationMessage {
                Text(validationMessage).font(.caption).foregroundStyle(overLimit ? .red : .secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func banner(_ text: String, icon: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

@MainActor @Observable
final class OCGoalEditorState {
    let api: OCAPI
    let sessionID: String
    let directory: String

    private(set) var goal: GoalState?
    private(set) var draft = ""
    private var draftRevision: UUID?
    var hasLocalDraft: Bool { draftRevision != nil }
    var hasUnsentDraft: Bool { hasLocalDraft && !trimmedDraft.isEmpty }
    private(set) var loaded = false
    private(set) var busy: Busy?
    private(set) var errorMessage: String?
    private(set) var noticeMessage: String?

    static let maxObjective = 4_000
    private static let reserved: Set<String> = ["pause", "resume", "clear"]

    init(api: OCAPI, sessionID: String, directory: String) {
        self.api = api
        self.sessionID = sessionID
        self.directory = directory
        if let kept: Draft = OCUnsent.value(draftKey) {
            draft = kept.text
            draftRevision = kept.revision
        }
    }

    private struct DraftKey: Hashable {
        let server: UUID
        let sessionID: String
    }

    private struct Draft {
        let text: String
        let revision: UUID
    }

    private var draftKey: DraftKey { DraftKey(server: api.scopeID, sessionID: sessionID) }

    var isBusy: Bool { busy != nil }
    var showsRefresh: Bool { loaded }
    private var trimmedDraft: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var effectiveDraft: String { Self.normalizedObjective(trimmedDraft) }
    var effectiveCount: Int { effectiveDraft.utf16.count }
    var canSubmit: Bool { loaded && !isBusy && !sessionID.isEmpty && !effectiveDraft.isEmpty && validationMessage == nil }
    var validationMessage: String? {
        if effectiveCount > Self.maxObjective { return "Shorten the goal to \(Self.maxObjective) characters or fewer." }
        if Self.reserved.contains(effectiveDraft.lowercased()) { return "Pause, resume, and clear are control words. Add more detail for the goal." }
        if let goal, goal.status != .complete, !effectiveDraft.isEmpty, effectiveDraft == goal.objective { return "Edit the text to start a different goal." }
        return nil
    }

    func editDraft(_ text: String) {
        draft = text
        draftRevision = text == (goal?.objective ?? "") ? nil : UUID()
        let kept = trimmedDraft.isEmpty ? nil : draftRevision.map { Draft(text: text, revision: $0) }
        OCUnsent.keep(kept, for: draftKey)
    }

    func discardDraft() {
        draft = goal?.objective ?? ""
        draftRevision = nil
        OCUnsent.keep(nil as Draft?, for: draftKey)
    }

    func refresh() async {
        guard busy == nil, !sessionID.isEmpty, !Task.isCancelled else { return }
        busy = .loading
        errorMessage = nil
        defer { busy = nil }
        do {
            let fetched = try await fetchGoal()
            try Task.checkCancellation()
            goal = fetched
            loaded = true
            if !hasLocalDraft { draft = fetched?.objective ?? "" }
        } catch {
            if !Self.isCancelled(error) { errorMessage = error.localizedDescription }
        }
    }

    func start() async {
        await apply(.start(raw: trimmedDraft, expected: effectiveDraft, revision: draftRevision))
    }

    func apply(_ command: Command) async {
        guard busy == nil, !sessionID.isEmpty, !Task.isCancelled else { return }
        switch command {
        case .pause where goal?.status != .active, .resume where goal?.status != .paused,
             .clear where goal == nil, .start where !canSubmit: return
        default: break
        }
        let previous = goal
        busy = .writing
        errorMessage = nil
        noticeMessage = nil
        var sent = false
        defer { busy = nil }
        do {
            try await api.send("POST", "/api/session/" + OCAPI.segment(sessionID) + "/command", body: ["name": "goal", "text": .string(command.text)])
            sent = true
            try Task.checkCancellation()
            let verified = try await fetchGoal()
            try Task.checkCancellation()
            goal = verified
            loaded = true
            reconcile(command, previous: previous, verified: verified)
        } catch {
            guard !Self.isCancelled(error) else { return }
            errorMessage = sent ? "The command was sent, though the latest status could not be loaded. Refresh to check." : error.localizedDescription
            if !sent, let latest = try? await fetchGoal(), !Task.isCancelled {
                goal = latest
                loaded = true
            }
        }
    }

    private func reconcile(_ command: Command, previous: GoalState?, verified: GoalState?) {
        switch command {
        case .clear:
            if verified == nil {
                if !hasUnsentDraft {
                    draft = ""
                    draftRevision = nil
                }
                noticeMessage = "Goal cleared."
            } else {
                errorMessage = "The goal is still set on the server. Try clearing again."
            }
        case .pause:
            switch verified?.status {
            case .paused: noticeMessage = "Goal paused. It stays idle until you resume it."
            case .complete: noticeMessage = "Goal finished before it could pause."
            case nil: noticeMessage = "No goal is active on the server."
            case .active: errorMessage = "The goal is still active on the server. Try pausing again."
            }
        case .resume:
            switch verified?.status {
            case .active: noticeMessage = "Goal resumed with a fresh round limit."
            case .complete: noticeMessage = "Goal finished after resuming."
            case .paused where verified?.updatedAtMs != previous?.updatedAtMs: noticeMessage = "Goal resumed and then paused."
            default: errorMessage = "The goal did not resume on the server. Check the current status."
            }
        case let .start(_, expected, revision):
            guard let verified, verified.objective == expected, verified.id != previous?.id else {
                errorMessage = "The server shows a different goal state. Review the current status above."
                return
            }
            if draftRevision == revision {
                draft = verified.objective
                draftRevision = nil
            }
            if let revision, OCUnsent.value(draftKey, as: Draft.self)?.revision == revision {
                OCUnsent.keep(nil as Draft?, for: draftKey)
            }
            switch verified.status {
            case .active: noticeMessage = "Goal started."
            case .complete: noticeMessage = "Goal completed."
            case .paused: noticeMessage = "Goal started and then paused."
            }
        }
    }

    private func fetchGoal() async throws -> GoalState? {
        let response = try await api.send(
            "POST", "/api/rpc/opencode.goal/get",
            body: ["input": ["sessionID": .string(sessionID)]],
            query: OCAPI.location(directory)
        )
        guard let output = response.object["output"] else { throw OCError("OpenCode returned an unexpected goal response.") }
        if output == .null { return nil }
        guard let parsed = GoalState(value: output) else { throw OCError("OpenCode returned an unreadable goal state.") }
        return parsed
    }

    private static func normalizedObjective(_ raw: String) -> String {
        guard raw.count >= 2, let first = raw.first, let last = raw.last else { return raw }
        let pairs: [Character: Character] = ["\"": "\"", "'": "'", "\u{201C}": "\u{201D}", "\u{2018}": "\u{2019}"]
        guard pairs[first] == last else { return raw }
        return String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isCancelled(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    enum Busy: Equatable { case loading, writing }
    enum Command: Sendable {
        case start(raw: String, expected: String, revision: UUID?), pause, resume, clear
        var text: String {
            switch self { case let .start(raw, _, _): raw; case .pause: "pause"; case .resume: "resume"; case .clear: "clear" }
        }
    }
    enum GoalStatus: String, Sendable {
        case active, paused, complete
        var label: String { switch self { case .active: "Active"; case .paused: "Paused"; case .complete: "Complete" } }
        var tint: Color { switch self { case .active: .blue; case .paused: .orange; case .complete: .green } }
    }
    struct GoalState: Sendable, Equatable {
        let id: String, objective: String, status: GoalStatus, reason: String?
        let rounds: Int, maxRounds: Int, stalls: Int, updatedAtMs: Double?
        var updatedDate: Date? { updatedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) } }

        init?(value: OCValue) {
            guard let id = value["id"].string, !id.isEmpty, let objective = value["objective"].string, !objective.isEmpty,
                  let status = value["status"].string.flatMap(GoalStatus.init) else { return nil }
            self.id = id; self.objective = objective; self.status = status
            let note = value["reason"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.reason = note?.isEmpty == false ? note : nil
            self.rounds = max(0, value["rounds"].int ?? 0)
            self.maxRounds = max(1, value["maxRounds"].int ?? 50)
            self.stalls = max(0, value["stalls"].int ?? 0)
            if case let .number(ms) = value["updatedAt"] {
                let rawMs = NSDecimalNumber(decimal: ms).doubleValue
                self.updatedAtMs = rawMs.isFinite && rawMs > 0 ? rawMs : nil
            } else { self.updatedAtMs = nil }
        }
    }
}
