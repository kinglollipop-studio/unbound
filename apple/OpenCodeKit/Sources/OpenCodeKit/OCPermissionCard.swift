import Foundation
import Observation
import SwiftUI

extension OCPermissionAction {
    /// The source as the person knows it.
    var sourceName: String? {
        guard let source else { return nil }
        if source == "imessage" || source == "imessage-send" { return "Messages" }
        return OpenCodeMCPPreset.all.first { $0.id == source }?.title ?? source
    }
}

/// A request and its answers, in the conversation where the person already is.
struct OCPermissionCard: View {
    let workspace: OCWorkspace
    let sessionID: String
    let item: OCValue
    /// Where the answer's receipt appears.
    let place: String
    /// The message the receipt follows.
    var after: String? = nil
    /// The task that asks, when its request is answered from another conversation.
    var asking: String? = nil
    var task: OCTaskRecord? = nil
    /// Set while only this device says that the request waits.
    var pending: OCPendingApproval.State? = nil
    /// Called before the card grows, so the conversation holds its place.
    var reading: () -> Void = {}
    var typing: (Bool) -> Void = { _ in }
    /// Told what the answer was, in a few words.
    var said: (String) -> Void = { _ in }
    let onComplete: () -> Void

    var body: some View {
        let target = OCDecisionTarget(api: workspace.api, sessionID: sessionID, item: item)
        OCPermissionRequestView(workspace: workspace, target: target, item: item, place: place, after: after,
                                asking: asking, task: task, pending: pending, reading: reading, typing: typing, said: said,
                                onComplete: onComplete)
            .id(target)
    }

    /// A few words that name a request.
    static func subject(of item: OCValue) -> String {
        OCPermissionRequestView.subject(OCPermissionAction(item["action"].string ?? ""), OCPermissionRequestView.strings(item["resources"]))
    }
}

private struct OCPermissionRequestView: View {
    private typealias Decision = OCPermissionDecision

    let workspace: OCWorkspace
    let target: OCDecisionTarget
    let item: OCValue
    let place: String
    let after: String?
    let asking: String?
    let task: OCTaskRecord?
    let pending: OCPendingApproval.State?
    let reading: () -> Void
    let typing: (Bool) -> Void
    let said: (String) -> Void
    let onComplete: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.ocRowTitle) private var row
    @FocusState private var isNoteFocused: Bool
    @State private var note: String
    @State private var showDetails = false
    @State private var commandPreview = OCPermissionCommandPreview()
    @State private var selection = OCDecisionSelection()
    /// The owner turns this down and can say what should happen instead.
    @State private var declining: Bool
    @State private var known: Set<String>?
    /// The length from Settings, for a video that was asked for without one.
    @State private var videoLength: Int?
    private var slot: OCPermissionSlot { workspace.permissionSlot(sessionID: target.sessionID, requestID: target.requestID) }
    private var submission: OCDecisionSubmission<Decision> { slot.submission }

    init(workspace: OCWorkspace, target: OCDecisionTarget, item: OCValue, place: String, after: String?, asking: String?, task: OCTaskRecord?,
         pending: OCPendingApproval.State?, reading: @escaping () -> Void, typing: @escaping (Bool) -> Void, said: @escaping (String) -> Void, onComplete: @escaping () -> Void) {
        self.workspace = workspace
        self.target = target
        self.item = item
        self.place = place
        self.after = after
        self.asking = asking
        self.task = task
        self.pending = pending
        self.reading = reading
        self.typing = typing
        self.said = said
        self.onComplete = onComplete
        let kept = OCUnsent.value(target, as: String.self) ?? ""
        _note = State(initialValue: kept)
        _declining = State(initialValue: !kept.isEmpty)
    }

    private var actionName: String { Self.nonEmptyString(item["action"]) ?? "" }
    private var action: OCPermissionAction { OCPermissionAction(actionName) }
    private var isCommand: Bool {
        switch actionName.lowercased() {
        case "shell", "bash": true
        default: false
        }
    }
    private var resources: [String] { Self.strings(item["resources"]) }
    private var savePatterns: [String] { Self.strings(item["save"]) }
    /// OpenCode saves nothing for an Always answer without a save pattern.
    private var projectGrant: OCPermissionGrant? {
        guard savePatterns.isEmpty else { return nil }
        return OCPermissionGrant(sessionID: target.sessionID, requestID: target.requestID,
                                 action: actionName, resources: resources)
    }
    private var rulePatterns: [String] { projectGrant?.resources ?? savePatterns }
    private var coversEveryRequest: Bool { rulePatterns.contains("*") }
    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var making: OCMakeRequest? { OCMakeRequest(action: actionName, metadata: item["metadata"]) }
    private var requestMessage: String? { Self.nonEmptyString(item["message"]) }
    private var diffText: String? { Self.nonEmptyString(item["metadata"]["diff"]) }
    private var metadataDescription: String? {
        guard let text = Self.nonEmptyString(item["metadata"]["description"]), text != requestMessage else { return nil }
        return text
    }
    private var project: String? {
        workspace.permissionProjectTitle(for: target.sessionID, task: task)
    }

    var body: some View {
        if !slot.answered {
            VStack(alignment: .leading, spacing: 12) {
                if row == nil || asking != nil || action.sourceName != nil || requestMessage != nil || metadataDescription != nil { header }
                if !target.isValid {
                    problem("This request is missing required details.")
                } else if let error = submission.error {
                    problem(error)
                }
                request
                if pending == .partial { loading }
                detailsButton
                if showDetails { details }
                if declining { decline } else { choices }
            }
            .environment(\.ocDecisionSelection, selection)
            .modifier(OCDecisionPile(behind: 0))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("opencode.permission")
            .ocKeepsInView(open: showDetails || declining)
            .ocKeepsTypingInView(isNoteFocused)
            .onChange(of: isNoteFocused) { _, value in typing(value) }
            .onChange(of: note) { _, _ in OCUnsent.keep(trimmedNote.isEmpty ? nil : note, for: target) }
            .onDisappear {
                if isNoteFocused { typing(false) }
            }
            .task { if projectGrant == nil { known = await savedBefore() } }
            .task {
                guard let making, making.kind == .video, making.seconds == nil, let model = making.model,
                      let directory = workspace.sessions.first(where: { $0.id == target.sessionID })?.directory,
                      let entries = try? await OCGlobalConfig(api: workspace.api).entries(directory: directory) else { return }
                videoLength = OCMediaSettings.length(for: model, in: entries)
            }
        }
    }

    /// Undo may only take back what this answer adds.
    private func savedBefore() async -> Set<String>? {
        guard let session = try? await workspace.client.session(target.sessionID),
              let rows = try? await OCSavedPermissionClient(api: workspace.api, session: session).list() else { return nil }
        return Set(rows.map(\.id))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            if row == nil {
                OCDecisionText(Self.question(making?.title(seconds: videoLength) ?? action.title))
                    .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
            }
            if let asking {
                Text("Asked by \(asking)").font(.subheadline).foregroundStyle(palette.muted)
                    .accessibilityIdentifier("opencode.permission.task")
            }
            if let source = action.sourceName {
                Text("With \(source)").font(.subheadline).foregroundStyle(palette.muted)
            }
            ForEach([requestMessage, metadataDescription].compactMap(\.self), id: \.self) { text in
                OCDecisionText(text).font(.subheadline).padding(.top, 4)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
        .foregroundStyle(palette.ink)
    }

    nonisolated static func question(_ title: String) -> String {
        title.isEmpty || title.last.map { "?!.…".contains($0) } == true ? title : title + "?"
    }

    /// What will happen, always in view. Only very long values wait for the details.
    @ViewBuilder private var request: some View {
        let input = OCPermissionDetail.input(item["metadata"])
        let limit = showDetails ? nil : 12
        let command = isCommand
        if let making {
            box {
                if let model = making.model { value(model.readable) }
                if let prompt = making.prompt { value(prompt).modifier(OCCutText(limit: limit)) }
            }
        }
        if !input.isEmpty {
            box {
                ForEach(input) { row in
                    VStack(alignment: .leading, spacing: 1) {
                        OCDecisionText(row.label, verbatim: true).font(.footnote).foregroundStyle(palette.muted)
                        value(row.value, code: row.isCode)
                            .modifier(OCCutText(limit: limit, reportCut: command && row.id == "input.command"
                                                ? reportCommandCut(.input) : nil))
                    }
                    .accessibilityElement(children: .contain)
                }
            }
        }
        if making == nil, !resources.isEmpty, resources != ["*"] {
            box {
                ForEach(Array(resources.enumerated()), id: \.offset) { index, resource in
                    value(resource, code: true)
                        .modifier(OCCutText(limit: limit, reportCut: command ? reportCommandCut(.resource(index)) : nil))
                }
            }
        }
        if let diffText {
            box {
                if showDetails {
                    ScrollView(.horizontal) { value(diffText, code: true).fixedSize() }
                } else {
                    value(diffText, code: true).modifier(OCCutText(limit: 10))
                }
            }
        }
    }

    /// Nobody can allow what they can't see whole.
    private var loading: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text("Loading the full request. You can allow it then.").fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("opencode.permission.loading")
    }

    private func reportCommandCut(_ part: OCPermissionCommandPreview.Part) -> (Bool) -> Void {
        { shortened in commandPreview.setShortened(shortened, for: part) }
    }

    private var detailsButton: some View {
        let warning = isCommand && commandPreview.showsWarning(detailsOpen: showDetails)
        return Button {
            reading()
            showDetails.toggle()
        } label: {
            if warning {
                commandWarning
            } else {
                HStack(spacing: 5) {
                    Text(showDetails ? "Hide details" : "Details")
                    Image(systemName: showDetails ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                    if pending == .readable {
                        Spacer(minLength: 8)
                        // It shares this row, so the answers stay where they are when it goes.
                        OCApprovalCheck()
                    }
                }
                .font(.subheadline.weight(.medium)).foregroundStyle(palette.muted)
                #if os(iOS)
                .frame(minHeight: 44)
                #else
                .frame(minHeight: 28)
                #endif
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .padding(.vertical, warning ? 0 : -6).padding(.horizontal, warning ? 0 : 4)
        .accessibilityIdentifier("opencode.permission.details")
    }

    private var commandWarning: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle").font(.body).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Part of the command is hidden").font(.footnote.weight(.semibold))
                Text("Show full command and details").font(.subheadline.weight(.medium)).foregroundStyle(palette.ink)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).accessibilityHidden(true)
        }
        .foregroundStyle(palette.warn)
        .padding(.horizontal, 13).padding(.vertical, 8)
        .frame(minHeight: 44)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surface)
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.warn.opacity(0.09)))
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var details: some View {
        ForEach(OCPermissionDetail.other(item["metadata"], resources: resources)
            .filter { making == nil || !["prompt", "duration", "model"].contains($0.id) }) { row in
            detail(OCDecisionText(row.label)) { value(row.value, code: row.isCode) }
        }
        if let project { detail(Text("Project")) { value(project) } }
        if !actionName.isEmpty { detail(Text("Tool")) { value(actionName, code: true) } }
        detail(Text("Always allow covers")) {
            if coversEveryRequest {
                value("Every “\(actionName)” request in this project")
            } else {
                ForEach(rulePatterns, id: \.self) { value($0, code: true) }
            }
            if projectGrant != nil { caption("It’s added to the project’s OpenCode settings file.") }
            if item["metadata"]["required"].bool == true {
                caption("A managed policy requires approval here, so OpenCode may ask again.")
            }
        }
    }

    /// What Always allow lets through, in its own row, so nobody has to open the details to know.
    private var alwaysCovers: String {
        if coversEveryRequest { return String(localized: "Every request like this in this project") }
        guard let first = rulePatterns.first else { return String(localized: "This is saved for the project") }
        let line = first.split(whereSeparator: \.isNewline).first.map(String.init) ?? first
        return rulePatterns.count > 1 ? String(localized: "\(line) and \(rulePatterns.count - 1) more in this project")
            : String(localized: "\(line) in this project")
    }

    private var choices: some View {
        VStack(spacing: 8) {
            OCChoiceRow(title: String(localized: "Allow once"), detail: String(localized: "It asks again next time."),
                        mark: .none, busy: submission.action == .once) { submit(.once) }
                .disabled(pending == .partial).opacity(pending == .partial ? 0.45 : 1)
                .accessibilityIdentifier("opencode.permission.once")
            OCChoiceRow(title: String(localized: "Always allow"), detail: alwaysCovers, verbatimDetail: true,
                        mark: .none, busy: submission.action == .always) { submit(.always) }
                .disabled(actionName.isEmpty || pending == .partial).opacity(pending == .partial ? 0.45 : 1)
                .accessibilityIdentifier("opencode.permission.always")
            OCChoiceRow(title: String(localized: "Don’t allow"), detail: String(localized: "This step is left out. You can say what to do instead."),
                        mark: .none) {
                reading()
                declining = true
            }
            .accessibilityIdentifier("opencode.permission.decline")
        }
        .disabled(submission.isBusy || !target.isValid)
    }

    private var decline: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Say what to do instead", text: $note,
                      prompt: Text("Say what to do instead").foregroundStyle(palette.muted), axis: .vertical)
                .lineLimit(2...6)
                .ocField()
                .focused($isNoteFocused)
                .accessibilityHint("Optional. It’s sent with your answer.")
                .accessibilityIdentifier("opencode.permission.note")
                .ocShiftReturn()
            HStack {
                OCNavButton(title: "Back") {
                    isNoteFocused = false
                    note = ""
                    declining = false
                }
                .accessibilityIdentifier("opencode.permission.back")
                Spacer(minLength: 0)
                OCNavButton(title: "Don’t allow", filled: true, busy: submission.action == .reject) { submit(.reject) }
            .accessibilityIdentifier("opencode.permission.reject")
            }
        }
        .disabled(submission.isBusy || selection.isActive || !target.isValid)
    }

    private func box(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(.horizontal, 14).padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func value(_ text: String, code: Bool = false) -> some View {
        OCDecisionText(text, verbatim: true).font(code ? .footnote.monospaced() : .callout).foregroundStyle(palette.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func detail<Title: View>(_ title: Title, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            title.font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
            content()
        }
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.footnote).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func problem(_ text: String) -> some View {
        Label { OCDecisionText(text) } icon: { Image(systemName: "exclamationmark.triangle") }
            .font(.footnote).foregroundStyle(palette.warn).fixedSize(horizontal: false, vertical: true)
    }

    private func submit(_ decision: Decision) {
        guard !submission.isBusy, !selection.isActive, target.isValid, decision == .reject || pending != .partial,
              !slot.answered else { return }
        isNoteFocused = false
        // OpenCode only passes a note on with a denial.
        let message = decision == .reject && !trimmedNote.isEmpty ? trimmedNote : nil
        let answer = OCPermissionAnswer(
            sessionID: target.sessionID, requestID: target.requestID, decision: decision, action: actionName,
            patterns: savePatterns, grant: decision == .always ? projectGrant : nil, known: known,
            message: message, subject: Self.subject(action, decision == .always ? rulePatterns : resources),
            place: place, after: after
        )
        submission.start(decision) {
            slot.missed = try await !workspace.answer(answer, task: task)
        } onSuccess: {
            OCUnsent.keep(nil as String?, for: target)
            OCTap.light()
            said(slot.missed ? String(localized: "Already answered or cancelled") : decision.answered)
            onComplete()
        }
    }

    /// A few words that name the request once it is gone.
    static func subject(_ action: OCPermissionAction, _ patterns: [String]) -> String {
        guard let first = patterns.first, first != "*",
              let line = first.split(whereSeparator: \.isNewline).first else { return action.title }
        let name = line.hasSuffix(" *") ? String(line.dropLast(2)) : String(line)
        return patterns.count > 1 ? "\(name) and \(patterns.count - 1) more" : name
    }

    static func strings(_ value: OCValue) -> [String] {
        value.array.compactMap(nonEmptyString)
    }

    private static func nonEmptyString(_ value: OCValue) -> String? {
        guard let text = value.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

/// One answer on a card in the conversation. Every answer is as easy to press as the next.
struct OCCardButton: View {
    enum Kind { case main, plain, quiet }

    let title: LocalizedStringKey
    let kind: Kind
    let busy: Bool
    let action: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dynamicTypeSize) private var typeSize

    init(_ title: LocalizedStringKey, _ kind: Kind = .plain, busy: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.kind = kind
        self.busy = busy
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if busy { ProgressView().controlSize(.small).accessibilityLabel("Sending") }
                Text(title).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).minimumScaleFactor(0.85).multilineTextAlignment(.center)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(off ? palette.muted : kind == .main ? palette.primaryButtonForeground : palette.ink)
            .padding(.horizontal, 12).padding(.vertical, 6)
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 44)
            #else
            .frame(maxWidth: .infinity, minHeight: 34)
            #endif
            .background(kind == .quiet ? .clear : kind == .main && !off ? palette.primaryButtonBackground : palette.ink.opacity(0.08), in: Capsule())
            .overlay { if kind == .quiet { Capsule().strokeBorder(palette.border, lineWidth: 1) } }
            .contentShape(Capsule())
        }
        .buttonStyle(OCReadableButtonStyle())
    }

    private var off: Bool { !enabled && !busy }
}

/// The plain style fades a button that can't be used until its word is unreadable. These buttons turn gray by themselves.
struct OCReadableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct OCDecisionTarget: Hashable {
    let server: UUID
    let sessionID: String
    let requestID: String
    let isValid: Bool
    let formSends: OCFormSend.Store

    init(api: OCAPI, sessionID: String, item: OCValue) {
        let supplied = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = item["sessionID"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        server = api.scopeID
        formSends = api.formSends
        self.sessionID = supplied.isEmpty ? owner : supplied
        requestID = item["id"].string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        isValid = !self.sessionID.isEmpty && !requestID.isEmpty && (owner.isEmpty || owner == self.sessionID)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.server == rhs.server && lhs.sessionID == rhs.sessionID && lhs.requestID == rhs.requestID && lhs.isValid == rhs.isValid
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(server)
        hasher.combine(sessionID)
        hasher.combine(requestID)
        hasher.combine(isValid)
    }
}

/// One permission request's state, shared by every card, list, alert and check of that request
/// and kept by the workspace while the card is off screen.
@MainActor @Observable
final class OCPermissionSlot {
    /// Busy while an answer from this device is on its way, from a card or from the alert.
    let submission = OCDecisionSubmission<OCPermissionDecision>()
    /// It was answered anywhere, or cancelled. Nothing brings it back.
    var answered = false
    /// The owner has read how it ended.
    @ObservationIgnored var isTold = false
    /// The request was settled before this device's answer arrived.
    var missed = false
}

/// Shows only when the server takes a moment, so a quick one doesn't make it flash.
private struct OCApprovalCheck: View {
    @State private var late = false

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini).accessibilityHidden(true)
            Text("Checking…").lineLimit(1)
        }
        .fontWeight(.regular)
        .opacity(late ? 1 : 0)
        .accessibilityLabel(Text("Checking if this still waits"))
        .accessibilityHidden(!late)
        .task {
            guard (try? await Task.sleep(for: .milliseconds(700))) != nil else { return }
            late = true
        }
    }
}

/// A card can disappear while the server is still producing a reply.
/// Invalidate the operation before dropping its task to ignore any late receipt.
@MainActor @Observable
final class OCDecisionSubmission<Action> {
    private(set) var action: Action?
    private(set) var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation: UUID?

    init(error: String? = nil) { self.error = error }

    var isBusy: Bool { action != nil }

    @discardableResult
    func start(_ action: Action, operation: @escaping @MainActor () async throws -> Void,
               onFailure: @escaping @MainActor (String) -> Void = { _ in },
               onSuccess: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard !isBusy else { return nil }
        let ticket = UUID()
        generation = ticket
        self.action = action
        error = nil

        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await operation()
                guard let self, self.generation == ticket, !Task.isCancelled else { return }
                self.finish()
                onSuccess()
            } catch {
                guard let self, self.generation == ticket, !Task.isCancelled else { return }
                self.finish()
                self.error = error.localizedDescription
                onFailure(error.localizedDescription)
            }
        }
        self.task = task
        return task
    }

    func invalidate() {
        let pending = task
        finish()
        error = nil
        pending?.cancel()
    }

    private func finish() {
        generation = nil
        task = nil
        action = nil
    }
}

/// Says when a long text is cut, because what the owner allows can be in the rest of it.
private struct OCCutText: ViewModifier {
    let limit: Int?
    var reportCut: ((Bool) -> Void)? = nil
    @State private var shown: CGFloat = 0
    @State private var whole: CGFloat = 0
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            content.lineLimit(limit)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    shown = $0
                    if limit != nil { reportCut?(whole > $0 + 1) }
                }
                .background(alignment: .top) {
                    if limit != nil {
                        content.hidden().accessibilityHidden(true)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                                whole = $0
                                if shown > 0 { reportCut?($0 > shown + 1) }
                            }
                    }
                }
            if reportCut == nil, limit != nil, whole > shown + 1 {
                Text("There’s more. Choose Details to read all of it.").font(.footnote.weight(.medium))
                    .foregroundStyle(palette.warn).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("opencode.permission.cut")
            }
        }
    }
}

/// A shell request can show the command input and several resource previews.
struct OCPermissionCommandPreview {
    enum Part: Hashable { case input, resource(Int) }

    private var shortened: Set<Part> = []

    mutating func setShortened(_ cut: Bool, for part: Part) {
        guard shortened.contains(part) != cut else { return }
        if cut { shortened.insert(part) } else { shortened.remove(part) }
    }

    func showsWarning(detailsOpen: Bool) -> Bool {
        !detailsOpen && !shortened.isEmpty
    }
}
