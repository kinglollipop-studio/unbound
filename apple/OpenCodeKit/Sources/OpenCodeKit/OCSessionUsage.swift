import Foundation
import Observation
import SwiftUI

struct OCSessionUsage: View {
    let api: OCAPI
    let session: OCSession

    var body: some View {
        OCSessionUsageForm(api: api, session: session)
            .id(Scope(server: api.scopeID, session: session.id))
    }

    private struct Scope: Hashable {
        let server: UUID
        let session: String
    }
}

private struct OCSessionUsageForm: View {
    let api: OCAPI
    let session: OCSession
    @State private var model: OCSessionUsageState
    @State private var contextVisits = 0
    @Environment(\.duetPalette) private var palette
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?

    init(api: OCAPI, session: OCSession) {
        self.api = api
        self.session = session
        _model = State(initialValue: OCSessionUsageState(api: api, sessionID: session.id))
    }

    private var activeSession: OCSession { model.session ?? session }

    var body: some View {
        let totals = SessionTotals(raw: activeSession.raw)
        Form {
            Section("This conversation") {
                if let cost = totals.cost {
                    LabeledContent("Cost", value: cost.formatted(.currency(code: "USD").precision(.fractionLength(2...4)))).monospacedDigit()
                }
                if let total = totals.total { LabeledContent("Tokens", value: total.formatted()).monospacedDigit() }
                if let label = activeSession.modelLabel { LabeledContent("Model", value: label) }
                if let agent = nonEmpty(activeSession.agent) { LabeledContent("Agent", value: cleanLabel(agent)) }
                if model.totalsAreStale {
                    Label("Showing the last known totals.", systemImage: "exclamationmark.triangle").foregroundStyle(palette.warn)
                    if model.errorMessage == nil {
                        Button("Try again") { Task { await model.load() } }.disabled(model.loading)
                    }
                } else if !totals.hasAny { Text("Nothing used yet").foregroundStyle(palette.muted) }
            }
            Section {
                if model.loading && model.usage == nil { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Checking…").foregroundStyle(palette.muted) } }
                if let message = model.errorMessage {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(palette.warn)
                    Button("Try again") { Task { await model.load() } }.disabled(model.loading)
                }
                if let info = model.usage { fullness(info) }
                else if !model.loading && model.errorMessage == nil { Text("Nothing to show yet").foregroundStyle(palette.muted) }
                if let directory = session.directory {
                    OCPageLink {
                        OCContextWindowList(api: api, directory: directory, forProject: true)
                            .ocEscapeGoesBack()
                            .onDisappear { contextVisits += 1 }
                    } label: { Text("Change the context window") }
                    .accessibilityIdentifier("usage.context")
                }
            } header: { Text("How full it is") } footer: {
                Text("When a conversation is nearly full, OpenCode shortens the earlier messages so that it can continue.")
            }
            if !totals.rows.isEmpty || model.usage != nil {
                Section {
                    DisclosureGroup("Details") {
                        ForEach(totals.rows + (model.usage.map { $0.details + $0.buckets } ?? [])) {
                            LabeledContent($0.title, value: $0.value.formatted()).monospacedDigit()
                        }
                    }
                    .accessibilityIdentifier("usage.details")
                }
            }
        }
        .ocForm().navigationTitle("Chat context")
        .ocProjectDoneToolbar(disabled: false)
        .refreshable { await model.load() }
        // Totals move when a reply ends, and the limit moves when model settings change.
        .task(id: ReloadKey(
            updatedAt: session.updatedAt,
            catalog: session.directory.flatMap { catalogs?.revision(.models, in: $0) },
            contextVisits: contextVisits
        )) { await model.load() }
    }

    private struct ReloadKey: Equatable {
        let updatedAt: Date?
        let catalog: UInt64?
        let contextVisits: Int
    }

    @ViewBuilder private func fullness(_ info: ContextUsage) -> some View {
        let used = info.used
        if let limit = info.contextLimit {
            let percent = (Double(used) / Double(limit)).formatted(.percent.precision(.fractionLength(0...1)))
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: Double(min(used, limit)), total: Double(limit))
                HStack { Text("\(used.formatted()) of \(limit.formatted()) tokens").foregroundStyle(.secondary); Spacer(minLength: 8); Text(percent).fontWeight(.medium) }
                    .font(.footnote).monospacedDigit()
            }
            .accessibilityElement(children: .ignore).accessibilityLabel("How full this conversation is")
            .accessibilityValue("\(percent) used, \(used.formatted()) of \(limit.formatted()) tokens")
        } else {
            LabeledContent("Tokens in use", value: used.formatted()).monospacedDigit()
        }
    }
}

@MainActor @Observable
final class OCSessionUsageState {
    let api: OCAPI
    let sessionID: String
    private(set) var session: OCSession?
    private(set) var usage: ContextUsage?
    private(set) var loading = false
    private(set) var totalsAreStale = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var loadGeneration = 0

    init(api: OCAPI, sessionID: String) {
        self.api = api
        self.sessionID = sessionID
    }

    func load() async {
        guard !Task.isCancelled else { return }
        loadGeneration += 1
        let generation = loadGeneration
        loading = true
        errorMessage = nil
        defer { if loadGeneration == generation { loading = false } }

        async let latest = OCSessionClient(api: api).session(sessionID)
        let fetched: Result<OCValue, any Error>
        do {
            fetched = .success(try await api.get("/api/experimental/session/" + OCAPI.segment(sessionID) + "/context/usage",
                                                 query: ["includeText": "false"]))
        } catch {
            fetched = .failure(error)
        }
        let refreshed: Result<OCSession, any Error>
        do { refreshed = .success(try await latest) }
        catch { refreshed = .failure(error) }
        guard !Task.isCancelled, loadGeneration == generation else { return }

        switch refreshed {
        case .success(let current):
            session = current
            totalsAreStale = false
        case .failure(is CancellationError): break
        case .failure(let error as URLError) where error.code == .cancelled: break
        case .failure: totalsAreStale = true
        }
        switch fetched {
        case .success(let response):
            let data = response["data"]
            if let decoded = ContextUsage(sessionID: sessionID, data: data) {
                usage = decoded
            } else {
                errorMessage = "OpenCode returned an unexpected context usage response."
            }
        case .failure(is CancellationError): break
        case .failure(let error as URLError) where error.code == .cancelled: break
        case .failure(let error):
            errorMessage = (error as? OCError)?.errorDescription ?? "Could not load context usage from OpenCode."
        }
    }
}

struct MetricRow: Identifiable, Sendable { let id, title: String; let value: Int }

private struct SessionTotals: Sendable {
    let cost: Decimal?
    let total: Int?
    let rows: [MetricRow]
    var hasAny: Bool { cost != nil || !rows.isEmpty }

    init(raw: OCValue) {
        if case .number(let n) = raw["cost"], n.isFinite, n >= 0 { cost = n } else { cost = nil }
        let tokens = raw["tokens"]
        let components = [
            ("Input", tokens["input"]), ("Output", tokens["output"]), ("Reasoning", tokens["reasoning"]),
            ("Cache read", tokens["cache"]["read"]), ("Cache write", tokens["cache"]["write"])
        ]
        let breakdown = components.compactMap { title, value in
            nonNeg(value).map { MetricRow(id: title, title: title, value: $0) }
        }
        let sum = breakdown.reduce(Decimal.zero) { $0 + Decimal($1.value) }
        if breakdown.count == components.count, let total = OCValue.number(sum).int {
            self.total = total
        } else {
            total = nil
        }
        rows = breakdown
    }
}

struct ContextUsage: Sendable {
    let used: Int
    let contextLimit: Int?
    let details: [MetricRow]
    let buckets: [MetricRow]

    var summary: String {
        guard let contextLimit else { return String(localized: "\(used.formatted()) tokens") }
        return (Double(used) / Double(contextLimit)).formatted(.percent.precision(.fractionLength(0)))
    }

    init?(sessionID: String, data: OCValue) {
        let window = data["window"]
        guard data["sessionID"].string == sessionID, let measured = nonNeg(window["measured"]),
              let limit = nonNeg(window["limit"]), case let .array(steps) = data["steps"],
              case let .array(categories) = data["buckets"] else { return nil }
        used = measured
        contextLimit = limit == 0 ? nil : limit
        details = [
            ("Shortens at", nonNeg(window["compactionTrigger"])), ("Kept free", nonNeg(window["reserve"])),
            ("Last output", nonNeg(window["lastOutput"])), ("Last reasoning", nonNeg(window["lastReasoning"])),
            ("Steps", steps.count)
        ].compactMap { title, value in value.map { MetricRow(id: title, title: title, value: $0) } }
        buckets = categories.compactMap {
            guard let id = $0["id"].string, let tokens = nonNeg($0["tokens"]) else { return nil }
            return MetricRow(id: "bucket." + id, title: cleanLabel(id), value: tokens)
        }
    }
}

private func nonNeg(_ v: OCValue) -> Int? { v.int.flatMap { $0 >= 0 ? $0 : nil } }
private func nonEmpty(_ s: String?) -> String? { s?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
private func cleanLabel(_ s: String) -> String { let t = s.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ").trimmingCharacters(in: .whitespacesAndNewlines); return t.first.map { $0.uppercased() + String(t.dropFirst()) } ?? "Other" }
extension OCSession {
    var modelLabel: String? { OCModelReference(native: model)?.title }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
