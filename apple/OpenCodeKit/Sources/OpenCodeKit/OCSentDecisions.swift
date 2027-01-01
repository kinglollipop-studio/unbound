import SwiftUI

/// What the owner chose on a decision card. OpenCode keeps the questions and answers with the conversation,
/// so the line looks the same on every device and after a restart.
struct OCSentDecisions: Equatable, Identifiable {
    /// The agent's question call.
    let id: String
    let raw: OCValue
    let answers: [String: OCValue]

    init?(form: OCFormData, answers: [String: OCValue], raw: OCValue) {
        guard form.isAgentQuestion, let id = raw["metadata"]["tool"]["id"].string else { return nil }
        self.id = id
        self.raw = raw
        self.answers = answers
    }

    init?(_ part: OCMessagePart) {
        guard part.raw["type"] == "tool", part.raw["name"] == "question", let id = part.raw["id"].string else { return nil }
        let state = part.raw["state"], questions = state["input"]["questions"].array
        guard !questions.isEmpty else { return nil }
        switch state["status"].string {
        case "completed": break
        // Closed by a message, the message says it all.
        case "error" where state["error"]["message"].string == OCSessionClient.skippedQuestion: break
        default: return nil
        }
        var answers: [String: OCValue] = [:]
        let given = state["metadata"]["answers"].array
        let fields = questions.enumerated().map { index, question -> OCValue in
            let several = question["multiple"].bool == true, key = "q\(index)"
            if given.indices.contains(index), let first = given[index].array.first {
                answers[key] = several ? given[index] : first
            }
            let options = question["options"].array.map { option -> OCValue in
                ["value": option["label"], "label": option["label"], "description": option["description"]]
            }
            return ["key": .string(key), "title": question["header"], "description": question["question"],
                    "type": several ? "multiselect" : "string", "options": .array(options), "custom": true]
        }
        self.id = id
        raw = ["metadata": ["kind": "question", "tool": ["id": .string(id)]], "fields": .array(fields)]
        self.answers = answers
    }

    var form: OCFormData { OCFormData(raw: raw) }

    /// The questions that applied, in their order.
    func questions(in form: OCFormData) -> [OCFormField] {
        let active = form.activeKeys(for: answers)
        return form.fields.filter { !$0.hidden && active.contains($0.key) }
    }

    /// One question by itself, to be answered again.
    func single(_ field: OCFormField) -> OCFormData {
        var single = raw
        single["fields"] = .array(raw["fields"].array.filter { $0["key"].string == field.key })
        return OCFormData(raw: single)
    }

    /// What the agent reads when an answer comes later. It names the question, because the card is long gone.
    static func message(_ question: String, answer: String, changes: Bool, task: String?) -> String {
        let place = task.map { " for the task “\($0)”" } ?? ""
        return changes ? "I’m changing my answer to “\(question)”\(place). It’s now: \(answer)"
            : "My answer to “\(question)”\(place): \(answer)"
    }
}

/// A line whose question OpenCode shows elsewhere, or not yet.
struct OCPlacedDecisions: Equatable, Identifiable {
    let decisions: OCSentDecisions
    let sessionID: String
    /// The chat where the owner answered, and the message the line follows there.
    let place: String
    let after: String?
    /// The task that asked, when it isn't that chat's own question.
    let task: String?
    /// Keep the original card's folder even after the worker leaves the task list.
    var folder: String?
    struct Revision: Equatable {
        let messageID: String
        let value: OCValue
    }
    var changes: [String: Revision] = [:]
    var id: String { decisions.id }
    var rowKey: [String] { [sessionID, id] }

    func pictureFolder(in directory: String) -> String? {
        OCDecisionPictures.folder(for: decisions.raw, fallback: folder ?? (sessionID == place ? directory : nil))
    }

    func answer(_ field: String) -> OCValue? { changes[field]?.value ?? decisions.answers[field] }

    private static func revisions(rows: [OCMessage], inbox: [OCQueuedPrompt]) -> [String: [String: Revision]] {
        var result: [String: [String: Revision]] = [:]
        func read(_ id: String, _ raw: OCValue) {
            let metadata = OCMessage.metadata(raw)
            let change = metadata[OCDecisionChange.key]
            guard metadata[OCSessionClient.ownerKey] == true,
                  let question = change["question"].string, let field = change["field"].string else { return }
            let value = change["value"]
            guard value.string != nil || (!value.array.isEmpty && value.array.allSatisfy({ $0.string != nil })) else { return }
            result[question, default: [:]][field] = Revision(messageID: id, value: value)
        }
        for row in rows where row.type == "user" { read(row.id, row.raw) }
        for item in inbox { read(item.id, item.raw) }
        return result
    }

    /// Lines by the visible message they follow. The ones after everything are under nil.
    static func placed(_ local: [Self], chat: String, rows: [OCMessage], shown: Set<String>,
                       inbox: [OCQueuedPrompt] = []) -> [String?: [Self]] {
        let changes = revisions(rows: rows, inbox: inbox)
        var result: [String?: [Self]] = [:]
        var known: Set<String> = []
        var last: String?
        for row in rows {
            if shown.contains(row.id) { last = row.id }
            guard row.type == "assistant" else { continue }
            for part in row.parts {
                guard let decisions = OCSentDecisions(part), known.insert(decisions.id).inserted else { continue }
                // Nothing to hang it on while older messages aren't loaded.
                if let last {
                    result[last, default: []].append(.init(decisions: decisions, sessionID: chat, place: chat,
                                                          after: row.id, task: nil, changes: changes[decisions.id] ?? [:]))
                }
            }
        }
        let ids = rows.map(\.id)
        for var line in local where line.place == chat && (line.sessionID != chat || !known.contains(line.id)) {
            if line.sessionID == chat { line.changes = changes[line.id] ?? [:] }
            guard let after = line.after else { result[nil, default: []].append(line); continue }
            guard let index = ids.lastIndex(of: after) else { continue }
            result[ids[...index].last(where: shown.contains), default: []].append(line)
        }
        return result
    }
}

/// A small line in the owner's own color, where the card was. It unfolds into every answer.
struct OCSentDecisionsRow: View {
    let workspace: OCWorkspace
    let line: OCPlacedDecisions
    let thread: OCThread
    private var pictures: OCDecisionPictures? {
        line.pictureFolder(in: thread.directory).map { OCDecisionPictures(api: workspace.api, directory: $0) }
    }
    /// Called before the line grows, so the conversation holds its place.
    let reading: () -> Void
    let typing: (Bool) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var open = false
    @State private var changing: String?
    @State private var draft = OCFormAnswers(form: OCFormData(raw: .null))
    @State private var page = 0
    @State private var submission = OCDecisionSubmission<String>()
    @FocusState private var editing: String?

    private func answer(_ field: OCFormField) -> OCValue? {
        workspace.decisionAnswer(field.key, on: line)
    }

    var body: some View {
        let form = line.decisions.form, questions = line.decisions.questions(in: form)
        let answered = questions.count { answer($0) != nil }
        VStack(alignment: .trailing, spacing: 8) {
            summary(questions, answered: answered)
            if open {
                if let field = questions.first(where: { $0.key == changing }) {
                    let single = line.decisions.single(field)
                    OCDecisionPager(form: single, answers: $draft, page: $page,
                                    pictures: pictures,
                                    problem: submission.error, busy: submission.isBusy, close: "Cancel", editing: $editing,
                                    send: { send(field, single) }, skip: {
                                        submission.invalidate()
                                        changing = nil
                                    })
                } else {
                    list(questions)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .ocKeepsInView(open: open)
        .ocKeepsTypingInView(editing != nil)
        .onChange(of: editing != nil) { _, value in typing(value) }
        .onDisappear { if editing != nil { typing(false) } }
    }

    private func summary(_ questions: [OCFormField], answered: Int) -> some View {
        let words = Self.words(questions.map { $0.displayAnswer(answer($0)) })
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: answered > 0 ? "checkmark" : "minus").font(.footnote.weight(.bold)).accessibilityHidden(true)
                .allowsHitTesting(false)
            OCDecisionText(words, verbatim: true).fontWeight(.medium)
                .multilineTextAlignment(.leading).lineLimit(3)
            if answered > 0, answered < questions.count {
                Text("\(questions.count - answered) open").foregroundStyle(palette.accentInk)
            }
        }
        .font(.subheadline).foregroundStyle(palette.userBubbleInk)
        .padding(.horizontal, 14).padding(.vertical, 9)
        .frame(minHeight: 44)
        .modifier(OCDecisionTextAction(label: words, selected: open, fill: palette.userBubble, cornerRadius: 18,
                                       identifier: "decisions.sent." + line.id, disclosure: open) {
            guard !submission.isBusy else { return }
            reading()
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                open.toggle()
                if !open {
                    submission.invalidate()
                    changing = nil
                }
            }
        })
        .padding(.leading, 48)
    }

    /// The answer itself for one question, a count for several.
    nonisolated static func words(_ answers: [String?]) -> String {
        let given = answers.compactMap { $0 }
        if answers.count == 1 { return given.first ?? String(localized: "Skipped") }
        guard !given.isEmpty else { return String(localized: "\(answers.count) decisions skipped") }
        return given.count == 1 ? String(localized: "1 decision sent") : String(localized: "\(given.count) decisions sent")
    }

    private func list(_ questions: [OCFormField]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(questions) { field in
                let value = answer(field)
                OCAnswerRow(name: line.decisions.form.headline(for: field), answer: field.displayAnswer(value),
                            preview: OCAnswerRow.preview(field, value),
                            pictures: pictures, change: canChange ? {
                    reading()
                    submission.invalidate()
                    draft = OCFormAnswers(form: line.decisions.single(field))
                    page = 0
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { changing = field.key }
                } : nil)
                .accessibilityIdentifier("decisions.change." + field.key)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .duetCard(cornerRadius: 22)
    }

    private var canChange: Bool {
        workspace.canChangeDecision(line, from: thread.session)
    }

    private func send(_ field: OCFormField, _ single: OCFormData) {
        guard let value = single.evaluate(draft).answers[field.key], let words = field.displayAnswer(value) else { return }
        let text = OCSentDecisions.message(single.headline(for: field), answer: words, changes: answer(field) != nil, task: line.task)
        let change = OCDecisionChange(question: line.id, field: field.key, value: value)
        let workspace = workspace, line = line, thread = thread
        editing = nil
        submission.start(field.key) {
            // Leaving the chat must not take back an answer that is on its way.
            try await Task {
                try await workspace.sendDecisionChange(change, text: text, line: line, from: thread.session)
            }.value
        } onSuccess: {
            changing = nil
            Task { await workspace.synchronize(chat: workspace.openThread(line.sessionID) ?? thread) }
        }
    }
}
