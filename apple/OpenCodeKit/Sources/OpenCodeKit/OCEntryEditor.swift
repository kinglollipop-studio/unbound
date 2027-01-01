import Foundation
import SwiftUI

struct OCEntryEditor: View {
    let api: OCAPI
    let sessionID: String
    var isCurrent: @MainActor () -> Bool = { true }

    var body: some View {
        OCEntryForm(api: api, sessionID: sessionID, isCurrent: isCurrent)
            .id(Scope(server: api.scopeID, session: sessionID))
    }

    private struct Scope: Hashable {
        let server: UUID
        let session: String
    }
}

@MainActor
struct OCCoordinatorEntries {
    nonisolated static let key = "channel-coordinator"
    static let maxValueBytes = 256 * 1024

    static func encodedSize(_ text: String) -> Int {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return (try? encoder.encode(OCValue.string(text)))?.count ?? text.utf8.count
    }

    struct Entry: Identifiable, Equatable, Sendable {
        let key: String
        let value: OCValue
        var id: String { key }
    }

    let api: OCAPI
    let sessionID: String
    let isCurrent: @MainActor () -> Bool

    private var path: String {
        "/api/experimental/session/" + OCAPI.segment(sessionID) + "/instructions/entries"
    }

    func checkScope() throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }

    func checkMainSession() async throws {
        try checkScope()
        guard !sessionID.isEmpty else { throw OCError("A session identifier is required.") }
        let session = try await OCSessionClient(api: api).session(sessionID)
        try checkScope()
        guard session.raw["parentID"] == .null else {
            throw OCError("Coordinator instructions can be edited from the main conversation.")
        }
    }

    func entries() async throws -> [Entry] {
        try checkScope()
        let response = try await api.get(path)
        try checkScope()
        guard case let .array(items) = response["data"] else {
            throw OCError("OpenCode returned an unexpected entry list.")
        }
        return items.compactMap { item in
            guard let key = item["key"].string, !key.isEmpty else { return nil }
            return Entry(key: key, value: item["value"])
        }.sorted { $0.key < $1.key }
    }

    /// Another device changed the entry since the owner last saw it.
    struct Changed: Error {
        let remote: OCValue?
    }

    /// OpenCode has no conditional write, so this runs last, right before one.
    func expect(_ value: OCValue?) async throws {
        let remote = try await entries().first { $0.key == Self.key }?.value
        guard remote == value else { throw Changed(remote: remote) }
    }

    func put(_ text: String, unchanged: () async throws -> Void = {}) async throws {
        guard Self.encodedSize(text) <= Self.maxValueBytes else {
            throw OCError("Text exceeds the 262,144 byte limit.", status: 413)
        }
        try await checkMainSession()
        try await unchanged()
        try checkScope()
        try await api.send("PUT", path + "/" + Self.key, body: ["value": .string(text)])
        try checkScope()
    }

    func remove(unchanged: () async throws -> Void = {}) async throws {
        try await checkMainSession()
        try await unchanged()
        try checkScope()
        try await api.send("DELETE", path + "/" + Self.key)
        try checkScope()
    }
}

enum OCEntryRefresh: Equatable {
    case replaceDraft
    case preserveDraft
    case conflict(OCValue?)

    init(preserveDraft: Bool, baseline: OCValue?, remote: OCValue?, matchesConflict: Bool = false) {
        if matchesConflict { self = .conflict(remote); return }
        guard preserveDraft else { self = .replaceDraft; return }
        self = remote == baseline ? .preserveDraft : .conflict(remote)
    }
}

struct OCEntryDraft: Equatable {
    struct Key: Hashable {
        let server: UUID
        let sessionID: String
    }

    var text: String
    var baseline: OCValue?

    var canEditText: Bool { baseline == nil || baseline?.string != nil }
    var hasUnsavedChanges: Bool { canEditText && (baseline.map { $0 != .string(text) } ?? !text.isEmpty) }

    @MainActor
    func sync(for key: Key) {
        OCUnsent.keep(hasUnsavedChanges ? self : nil, for: key)
    }

    @MainActor
    mutating func useRemote(_ remote: OCValue?, for key: Key) {
        baseline = remote
        text = remote?.string ?? ""
        sync(for: key)
    }

    @MainActor
    mutating func discard(conflictingRemote: OCValue??, for key: Key) {
        // A conflict can report that the entry was removed.
        useRemote(conflictingRemote ?? baseline, for: key)
    }

    /// Takes the server's answer after saving this text. Returns false when someone else changed it right after,
    /// and keeps the owner's text so they can choose.
    @MainActor
    mutating func saved(readBack: OCValue?, for key: Key) -> Bool {
        let confirmed = readBack == .string(text)
        if confirmed { baseline = readBack }
        sync(for: key)
        return confirmed
    }

    /// Adopts the server's version as the new baseline. Returns true when a save is still needed.
    @MainActor
    mutating func keepMine(against remote: OCValue?, for key: Key) -> Bool {
        baseline = remote
        sync(for: key)
        return hasUnsavedChanges
    }
}

private struct OCEntryForm: View {
    @MainActor
    private final class Lifetime {
        var generation: UUID?
    }

    private enum PendingAction: Equatable { case save, remove }

    private struct ConflictState: Equatable {
        let action: PendingAction
        let remoteValue: OCValue?
    }

    let api: OCAPI
    let sessionID: String
    let isCurrent: @MainActor () -> Bool

    @State private var lifetime = Lifetime()
    @State private var request: Task<Void, Never>?
    @State private var baselineValue: OCValue?
    @State private var draft = ""
    @State private var hasLoaded = false
    @State private var isBusy = false
    @State private var removalValue: OCValue?
    @State private var conflict: ConflictState?
    @State private var notice: String?
    @State private var errorMessage: String?
    @State private var readRevision: UInt64?
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?

    private var currentDraft: OCEntryDraft { OCEntryDraft(text: draft, baseline: baselineValue) }
    private var canEditText: Bool { currentDraft.canEditText }
    private var draftBytes: Int { OCCoordinatorEntries.encodedSize(draft) }
    private var overLimit: Bool { draftBytes > OCCoordinatorEntries.maxValueBytes }
    private var hasUnsavedChanges: Bool { currentDraft.hasUnsavedChanges }
    private var canSave: Bool {
        isCurrent() && hasLoaded && !isBusy && conflict == nil && canEditText && hasUnsavedChanges && !overLimit
    }
    private var canRemove: Bool { isCurrent() && hasLoaded && !isBusy && conflict == nil && baselineValue != nil }
    private var serverRead: OCCatalogRead<Bool> {
        OCCatalogRead(scope: phase == .active && !isBusy && request == nil,
                      revision: catalogs?.revision(.coordinator, for: sessionID))
    }

    private var draftKey: OCEntryDraft.Key { .init(server: api.scopeID, sessionID: sessionID) }

    private func keepDraft() {
        // Resetting the page while it opens must not count as clearing the text.
        guard hasLoaded, lifetime.generation != nil else { return }
        currentDraft.sync(for: draftKey)
    }

    var body: some View {
        Form {
            if isCurrent() {
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
                if let conflict { conflictSection(conflict) }
                coordinatorSection
            } else {
                Text("Reopen this page from the project’s main chat.")
            }
        }
        .ocForm()
        .navigationTitle("This coordinator only")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .refreshable { if let access = access() { await load(access, resetDraft: false) } }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { begin(save) }.disabled(!canSave)
                    .accessibilityIdentifier("coordinator.save")
            }
        }
        .onChange(of: draft) { keepDraft() }
        .confirmationDialog("Remove these instructions?", item: $removalValue, titleVisibility: .visible) { reviewed in
            removeAction(reviewed)
        } message: { _ in
            Text("This coordinator goes back to the instructions every coordinator gets.")
        }
        .task {
            lifetime.generation = UUID()
            resetState()
            readRevision = serverRead.revision
            if let access = access() { await load(access, resetDraft: true) }
        }
        .onChange(of: serverRead) { _, read in
            if read.scope, read.revision != readRevision {
                begin { access in
                    readRevision = read.revision
                    await load(access, resetDraft: !hasLoaded)
                }
            }
        }
        .onDisappear {
            lifetime.generation = nil
            request?.cancel()
            request = nil
        }
    }

    private var coordinatorSection: some View {
        Section {
            if !hasLoaded, errorMessage == nil { ProgressView("Opening instructions…") }
            if !hasLoaded, errorMessage != nil {
                Button("Try again") { begin { access in await load(access, resetDraft: true) } }.disabled(isBusy)
            }
            if hasLoaded {
                if canEditText {
                    TextEditor(text: $draft)
                        .font(.body)
                        .frame(minHeight: 220).scrollContentBackground(.hidden)
                        .disabled(isBusy)
                        .accessibilityLabel("Coordinator instructions")
                        .accessibilityIdentifier("coordinator.text")
                    // The limit matters only when it is close.
                    if draftBytes > OCCoordinatorEntries.maxValueBytes * 9 / 10 {
                        Text("\(draftBytes.formatted()) of \(OCCoordinatorEntries.maxValueBytes.formatted()) bytes")
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(overLimit ? .red : .secondary)
                    }
                    if overLimit {
                        Text("Text exceeds the 262,144 byte limit.")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    if let saved = baselineValue?.string, hasUnsavedChanges {
                        DisclosureGroup("Saved version") {
                            Text(saved.isEmpty ? "(Empty)" : saved)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                } else if let raw = baselineValue {
                    Text("This entry stores structured data. Remove it before saving plain text.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Text(Self.displayText(for: raw))
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                }
                if let notice {
                    Label(notice, systemImage: "checkmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                }
                if hasUnsavedChanges {
                    Button("Discard changes", role: .destructive) {
                        var next = currentDraft
                        next.discard(conflictingRemote: conflict.map(\.remoteValue), for: draftKey)
                        baselineValue = next.baseline
                        draft = next.text
                        conflict = nil
                        notice = nil
                        errorMessage = nil
                    }
                    .disabled(isBusy)
                }
                if let baselineValue {
                    Button("Remove instructions", role: .destructive) { removalValue = baselineValue }
                        .disabled(!canRemove)
                }
            }
        } footer: {
            Text("Only this project’s coordinator gets this, on top of what every coordinator already knows.")
        }
    }

    private func conflictSection(_ state: ConflictState) -> some View {
        let remoteIsEditable = state.remoteValue == nil || state.remoteValue?.string != nil
        return Section("Changed somewhere else") {
            Text(state.remoteValue == nil
                 ? "These instructions were removed after you started editing."
                 : "These instructions were changed after you started editing.")
                .foregroundStyle(.orange)
            if let remote = state.remoteValue {
                Text(Self.displayText(for: remote))
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
            }
            Button("Use the newer version") {
                var next = currentDraft
                next.useRemote(state.remoteValue, for: draftKey)
                baselineValue = next.baseline
                draft = next.text
                conflict = nil
                notice = "Showing the newer version."
            }
            .disabled(isBusy)
            if state.action == .save && remoteIsEditable {
                Button("Keep mine and save") {
                    var next = currentDraft
                    let needsSave = next.keepMine(against: state.remoteValue, for: draftKey)
                    baselineValue = next.baseline
                    conflict = nil
                    if needsSave {
                        begin(save)
                    } else {
                        notice = "Up to date."
                    }
                }
                .disabled(isBusy || overLimit)
            } else if state.action == .remove, let reviewed = state.remoteValue {
                Button("Remove anyway", role: .destructive) {
                    baselineValue = state.remoteValue
                    conflict = nil
                    keepDraft()
                    beginRemoval(reviewed)
                }
                .disabled(isBusy)
            }
        }
    }

    private func resetState() {
        baselineValue = nil
        draft = ""
        hasLoaded = false
        isBusy = false
        removalValue = nil
        conflict = nil
        notice = nil
        errorMessage = nil
    }

    private func access() -> OCCoordinatorEntries? {
        guard let generation = lifetime.generation, isCurrent() else { return nil }
        return OCCoordinatorEntries(api: api, sessionID: sessionID) {
            lifetime.generation == generation && isCurrent()
        }
    }

    private func begin(_ action: @escaping @MainActor (OCCoordinatorEntries) async -> Void) {
        guard let access = access(), let generation = lifetime.generation, request == nil, !isBusy else { return }
        request = Task {
            defer { if lifetime.generation == generation { request = nil } }
            await action(access)
        }
    }

    private func removeAction(_ reviewed: OCValue) -> some View {
        Button("Remove", role: .destructive) { beginRemoval(reviewed) }
    }

    private func beginRemoval(_ reviewed: OCValue) {
        begin { access in await remove(access, reviewed: reviewed) }
    }

    private func load(_ access: OCCoordinatorEntries, resetDraft: Bool) async {
        guard !isBusy, access.isCurrent() else { return }
        let generation = lifetime.generation
        isBusy = true
        errorMessage = nil
        notice = nil
        defer { if lifetime.generation == generation { isBusy = false } }
        do {
            try await access.checkMainSession()
            let entries = try await access.entries()
            let remote = entries.first { $0.key == OCCoordinatorEntries.key }?.value
            let refresh = OCEntryRefresh(preserveDraft: !resetDraft && hasLoaded && hasUnsavedChanges,
                                         baseline: baselineValue, remote: remote,
                                         matchesConflict: !resetDraft && conflict.map { $0.remoteValue == remote } == true)
            switch refresh {
            case .replaceDraft:
                baselineValue = remote
                draft = remote?.string ?? ""
                conflict = nil
                if resetDraft, let kept: OCEntryDraft = OCUnsent.value(draftKey), remote == nil || remote?.string != nil {
                    // Typed before this page was closed. Restore it against the version it started from.
                    if kept.baseline != remote { conflict = ConflictState(action: .save, remoteValue: remote) }
                    baselineValue = kept.baseline
                    draft = kept.text
                }
                if !resetDraft && hasLoaded { notice = "Up to date." }
            case .conflict(let value):
                conflict = ConflictState(action: conflict?.action ?? .save, remoteValue: value)
            case .preserveDraft:
                conflict = nil
                notice = "Up to date."
            }
            hasLoaded = true
        } catch is CancellationError {
            return
        } catch {
            handle(error, access: access)
        }
    }

    private func save(_ access: OCCoordinatorEntries) async {
        guard canSave, access.isCurrent() else { return }
        let expected = baselineValue
        let newText = draft
        let generation = lifetime.generation
        isBusy = true
        errorMessage = nil
        notice = nil
        conflict = nil
        defer { if lifetime.generation == generation { isBusy = false } }
        do {
            try await access.put(newText) { try await access.expect(expected) }
            let verified = try await access.entries()
            let readBack = verified.first { $0.key == OCCoordinatorEntries.key }?.value
            var saved = OCEntryDraft(text: newText, baseline: expected)
            if saved.saved(readBack: readBack, for: draftKey) {
                baselineValue = saved.baseline
                notice = "Saved."
            } else {
                conflict = ConflictState(action: .save, remoteValue: readBack)
            }
        } catch is CancellationError {
            return
        } catch let changed as OCCoordinatorEntries.Changed {
            conflict = ConflictState(action: .save, remoteValue: changed.remote)
        } catch {
            handle(error, access: access)
        }
    }

    private func remove(_ access: OCCoordinatorEntries, reviewed: OCValue) async {
        guard canRemove, access.isCurrent() else { return }
        let generation = lifetime.generation
        isBusy = true
        errorMessage = nil
        notice = nil
        conflict = nil
        defer { if lifetime.generation == generation { isBusy = false } }
        do {
            try await access.remove { try await access.expect(reviewed) }
            let verified = try await access.entries()
            let readBack = verified.first { $0.key == OCCoordinatorEntries.key }?.value
            baselineValue = readBack
            if readBack == nil {
                draft = ""
                notice = "Removed."
                keepDraft()
            } else {
                if let text = readBack?.string { draft = text }
                keepDraft()
                errorMessage = "OpenCode still has these instructions. Try removing them again."
            }
        } catch is CancellationError {
            return
        } catch let changed as OCCoordinatorEntries.Changed {
            if changed.remote == nil {
                baselineValue = nil
                draft = ""
                notice = "Already removed."
                keepDraft()
            } else {
                conflict = ConflictState(action: .remove, remoteValue: changed.remote)
            }
        } catch {
            handle(error, access: access)
        }
    }

    private func handle(_ error: Error, access: OCCoordinatorEntries) {
        guard access.isCurrent(), !Task.isCancelled else { return }
        if let ocError = error as? OCError, ocError.status == 413 {
            errorMessage = "Text exceeds the 262,144 byte limit."
        } else {
            errorMessage = error.localizedDescription
        }
    }

    private static func displayText(for value: OCValue) -> String {
        if let text = value.string { return text.isEmpty ? "(Empty)" : text }
        return (try? value.json(pretty: true)) ?? ""
    }
}
