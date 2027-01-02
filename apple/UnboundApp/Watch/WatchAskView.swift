import SwiftUI
import WatchKit

struct WatchAskView: View {
    let model: WatchModel
    let askID: String
    @Environment(\.dismiss) private var dismiss
    /// Kept while the answer goes out, because the list drops an answered request.
    @State private var shown: WatchAsk?
    @State private var sending = false
    @State private var problem: String?
    /// Set when the request was allowed, but only this once.
    @State private var onlyOnce: String?
    @State private var details = false

    private var ask: WatchAsk? { sending ? shown : model.asks.first { $0.id == askID } }

    var body: some View {
        Group {
            if let onlyOnce {
                WatchNotice(symbol: "checkmark", title: "Allowed once, not always", text: onlyOnce) {
                    Button("Done") { dismiss() }.buttonStyle(WatchButtonStyle())
                }
            } else if model.askLookup(askID) == .checking {
                // An alert's request is verified against the pending list before it can be answered,
                // even when this Watch still remembers it as waiting.
                ProgressView().accessibilityLabel("Loading request")
            } else if model.askLookup(askID) == .otherServer {
                WatchNotice(symbol: "exclamationmark.triangle", title: "Another server",
                            text: model.problem ?? OCApprovalOutcome.otherServer) {
                    Button { Task { await model.connect() } } label: {
                        if model.linking { ProgressView().tint(WatchStyle.onLight).accessibilityLabel("Connecting") } else { Text("Connect again") }
                    }
                    .buttonStyle(WatchButtonStyle(kind: .main))
                    .disabled(model.linking)
                    Button("Done") { dismiss() }.buttonStyle(WatchButtonStyle())
                }
            } else if case .failed(let message)? = model.askLookup(askID) {
                WatchNotice(symbol: "exclamationmark.triangle", title: "Couldn’t open", text: message) {
                    Button("Try again") { model.retryApprovalLookup(askID) }.buttonStyle(WatchButtonStyle(kind: .main))
                    Button("Done") { dismiss() }.buttonStyle(WatchButtonStyle())
                }
            } else if let ask {
                ScrollView { request(ask) }
            } else {
                WatchNotice(symbol: "checkmark", title: "Already answered", text: "Nothing is waiting here.") { EmptyView() }
            }
        }
        .navigationTitle(ask?.chat ?? "Unbound")
        .onDisappear { model.dismissApprovalLookup(askID) }
    }

    private func request(_ ask: WatchAsk) -> some View {
        VStack(spacing: 6) {
            switch ask.kind {
            case .permission: permission(ask)
            case .question:
                WatchQuestion(form: OCFormData(raw: ask.raw)) { values in
                    submit(ask) {
                        try await model.answer(ask, values)
                        return nil
                    }
                }
            }
            if let problem {
                Text(verbatim: problem).font(.footnote).foregroundStyle(WatchStyle.refuseInk).multilineTextAlignment(.center)
            }
        }
        .disabled(sending)
    }

    @ViewBuilder private func permission(_ ask: WatchAsk) -> some View {
        let metadata = ask.raw["metadata"]
        let message = ask.raw["message"].string ?? ""
        let description = metadata["description"].string ?? ""
        // A picture or a video can cost money, so its words, model and length belong here too.
        let making = ["generate_image", "generate_video"].contains(ask.raw["action"].string)
        let input = OCPermissionDetail.input(metadata) + (making ? OCPermissionDetail.other(metadata, resources: []) : [])
        let resources = making ? [] : ask.resources.filter { $0 != "*" }
        let diff = metadata["diff"].string ?? ""
        let long = (input.map(\.value) + resources + [diff]).contains { $0.count > 120 || $0.split(separator: "\n").count > 6 }
        let limit = long && !details ? 6 : nil
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: ask.title).font(.headline)
            if !message.isEmpty { Text(verbatim: message).font(.footnote) }
            if !description.isEmpty, description != message { Text(verbatim: description).font(.footnote) }
            ForEach(input) { row in
                box(limit) {
                    Text(verbatim: row.label).font(.caption2).foregroundStyle(WatchStyle.muted)
                    Text(verbatim: row.value).font(row.isCode ? .footnote.monospaced() : .footnote)
                }
            }
            ForEach(Array((resources + [diff]).enumerated()), id: \.offset) { _, text in
                if !text.isEmpty { box(limit) { Text(verbatim: text).font(.footnote.monospaced()) } }
            }
            if long {
                Button(details ? "Show less" : "Show details") { details.toggle() }
                    .buttonStyle(.plain).font(.footnote.weight(.semibold)).foregroundStyle(WatchStyle.muted)
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        Button("Allow once") { decide(ask, .once) }.buttonStyle(WatchButtonStyle(kind: .main))
        Button("Always allow") { decide(ask, .always) }.buttonStyle(WatchButtonStyle())
        Text(verbatim: ask.alwaysCovers)
            .font(.footnote).foregroundStyle(WatchStyle.muted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 4)
        Button("Don’t allow") { decide(ask, .reject) }.buttonStyle(WatchButtonStyle(kind: .refuse))
    }

    private func box(_ limit: Int?, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 1, content: content)
            .lineLimit(limit)
            .padding(.horizontal, 11).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WatchStyle.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func decide(_ ask: WatchAsk, _ decision: OCPermissionDecision) {
        submit(ask) { try await model.answer(ask, decision) }
    }

    private func submit(_ ask: WatchAsk, _ send: @escaping @MainActor () async throws -> String?) {
        guard !sending else { return }
        shown = ask
        sending = true
        problem = nil
        Task {
            defer { sending = false; shown = nil }
            do {
                onlyOnce = try await send()
                WKInterfaceDevice.current().play(.success)
                if onlyOnce == nil { dismiss() }
            } catch {
                WKInterfaceDevice.current().play(.failure)
                problem = WatchModel.explain(error)
            }
        }
    }
}

/// A question from OpenCode. A single choice is sent by the tap that makes it.
private struct WatchQuestion: View {
    let form: OCFormData
    let send: ([String: OCValue]) -> Void
    @State private var answers: OCFormAnswers

    init(form: OCFormData, send: @escaping ([String: OCValue]) -> Void) {
        self.form = form
        self.send = send
        _answers = State(initialValue: OCFormAnswers(form: form))
    }

    var body: some View {
        let result = form.evaluate(answers)
        let fields = form.fields.filter { result.activeKeys.contains($0.key) && !$0.hidden }
        let single = fields.count == 1 && fields[0].type != "multiselect"
        VStack(alignment: .leading, spacing: 6) {
            ForEach(fields) { field in
                Text(verbatim: field.title).font(.headline)
                if let description = field.description, !description.isEmpty {
                    Text(verbatim: description).font(.footnote).foregroundStyle(WatchStyle.muted)
                }
                choices(field, single: single)
                if let error = result.errors[field.key] {
                    Text(verbatim: error).font(.footnote).foregroundStyle(WatchStyle.refuseInk)
                        .multilineTextAlignment(.leading)
                }
            }
            if !single || result.hasValidAnswers {
                Button("Send") { send(result.answers) }
                    .buttonStyle(WatchButtonStyle(kind: .main))
                    .disabled(!result.errors.isEmpty)
                    .opacity(result.errors.isEmpty ? 1 : 0.5)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func choices(_ field: OCFormField, single: Bool) -> some View {
        switch field.type {
        case "boolean":
            choice("Yes", chosen: answers.bools[field.key] == true, single: single) { answers.bools[field.key] = true }
            choice("No", chosen: answers.bools[field.key] == false, single: single) { answers.bools[field.key] = false }
        case "multiselect":
            ForEach(field.options) { option in
                let chosen = answers.multi[field.key, default: []].contains(option.value)
                choice(option.label, chosen: chosen, single: false) {
                    if chosen { answers.multi[field.key]?.removeAll { $0 == option.value } }
                    else { answers.multi[field.key, default: []].append(option.value) }
                }
            }
        case "string", "number", "integer":
            ForEach(field.options) { option in
                choice(option.label, chosen: answers.strings[field.key] == option.value, single: single) {
                    answers.usingCustom.remove(field.key)
                    answers.strings[field.key] = option.value
                }
            }
            if field.options.isEmpty || field.custom {
                if field.options.isEmpty || answers.usingCustom.contains(field.key),
                   let text = answers.strings[field.key], !text.isEmpty {
                    Text(verbatim: text).font(.body)
                }
                TextFieldLink(prompt: Text(verbatim: field.prompt)) { Label("Answer", systemImage: "keyboard") } onSubmit: {
                    write($0, to: field, single: single)
                }
                .buttonStyle(WatchButtonStyle())
            }
        default:
            Text("Answer this one on your iPhone.").font(.footnote).foregroundStyle(WatchStyle.muted)
        }
    }

    private func choice(_ title: String, chosen: Bool, single: Bool, choose: @escaping () -> Void) -> some View {
        Button {
            choose()
            if single { sendIfReady() }
        } label: {
            HStack {
                if !single { Image(systemName: chosen ? "checkmark.circle.fill" : "circle").accessibilityHidden(true) }
                Text(verbatim: title)
            }
        }
        .buttonStyle(WatchButtonStyle())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func write(_ text: String, to field: OCFormField, single: Bool) {
        if !field.options.isEmpty { answers.usingCustom.insert(field.key) }
        answers.strings[field.key] = text
        if single { sendIfReady() }
    }

    private func sendIfReady() {
        guard OCWatchQuestionFlow.shouldAutoSend(form, answers: answers) else { return }
        send(form.evaluate(answers).answers)
    }
}
