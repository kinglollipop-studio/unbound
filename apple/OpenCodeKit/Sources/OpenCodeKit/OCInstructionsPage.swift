import SwiftUI

/// Everything the agents in a project are told, layer by layer.
struct OCInstructionsPage: View {
    let api: OCAPI
    let session: OCSession
    let directory: String
    let isCurrent: @MainActor () -> Bool
    @State private var project: OCInstructionLayer?
    @State private var everywhere: OCInstructionLayer?
    @State private var closed = 0
    @State private var extra: String?
    @State private var checkedExtra = false

    var body: some View {
        OCSettingsScroll(title: String(localized: "Instructions")) {
            Group {
                OCInstructionCard(api: api, title: session.appearance.project == true ? String(localized: "This project") : String(localized: "This channel"), layer: project, project: directory,
                                  empty: String(localized: "Nothing yet. Write what every chat here should know."), onClose: { closed += 1 })
                OCInstructionCard(api: api, title: String(localized: "All projects"), layer: everywhere, project: nil,
                                  edit: String(localized: "Edit for all projects"),
                                  note: String(localized: "New projects get these too, without a copy to keep up to date."), onClose: { closed += 1 })
                OCBuiltInGroup(api: api, directory: directory, note: String(localized: "Provided by this server. You can read them here."))
                if session.parentID == nil {
                    OCSettingsGroup {
                        NavigationLink {
                            OCEntryEditor(api: api, sessionID: session.id, isCurrent: isCurrent).ocEscapeGoesBack()
                                .onDisappear { closed += 1 }
                        } label: {
                            OCSettingsLine(title: String(localized: "This coordinator only"), note: extra,
                                           value: checkedExtra && extra == nil ? String(localized: "None") : nil)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("instructions.coordinator")
                    }
                }
            }
        }
        // A Mac keeps this page alive under an editor, so closing one has to start this again.
        .ocProjectDoneToolbar(disabled: false)
        .task(id: closed) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        async let own = OCInstructionLayer.read(api, project: directory)
        async let all = OCInstructionLayer.read(api, project: nil)
        async let entries = OCCoordinatorEntries(api: api, sessionID: session.id, isCurrent: isCurrent).entries()
        let (mine, everyone) = await (own, all)
        guard !Task.isCancelled else { return }
        project = mine
        everywhere = everyone
        if session.parentID == nil, let entries = try? await entries, !Task.isCancelled {
            extra = entries.first { $0.key == OCCoordinatorEntries.key }?.value.string.flatMap { $0.isEmpty ? nil : String($0.prefix(120)) }
            checkedExtra = true
        }
    }
}

/// The instructions for every project, and what else agents read first.
struct OCMainInstructions: View {
    let api: OCAPI
    let directory: String
    @State private var everywhere: OCInstructionLayer?
    @State private var closed = 0

    var body: some View {
        OCSettingFilesPage(api: api, title: String(localized: "Instructions")) { files, selection in
            OCInstructionCard(api: api, title: String(localized: "All projects"), layer: everywhere, project: nil, onClose: { closed += 1 })
            OCSettingsGroup {
                OCSettingFileRow(key: "commands", title: String(localized: "Slash commands"), files: files, selection: selection)
                OCSettingFileRow(key: "instructions", title: String(localized: "Additional instruction files"), files: files, selection: selection)
            }
            OCBuiltInGroup(api: api, directory: directory,
                           note: String(localized: "A project’s own instructions are in that project’s settings."))
        }
        // A Mac keeps this page alive under the editor, so closing it has to start this again.
        .task(id: closed) {
            let text = await OCInstructionLayer.read(api, project: nil)
            if !Task.isCancelled { everywhere = text }
        }
    }
}

/// One AGENTS.md, or why it can't be read.
enum OCInstructionLayer: Equatable, Sendable {
    case text(String)
    case failed(String)

    @MainActor static func read(_ api: OCAPI, project: String?) async -> Self {
        do {
            let folder: String
            if let project { folder = project } else { folder = try await OCGlobalConfig(api: api).globalDirectory() }
            let file = try await OCFile.read(api: api, directory: folder, name: "AGENTS.md")
            return .text(String(decoding: file.original ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        } catch { return .failed(OCServerSelection.explain(error)) }
    }
}

/// The start of the instructions, with a way to edit them.
private struct OCInstructionCard: View {
    let api: OCAPI
    let title: String
    let layer: OCInstructionLayer?
    let project: String?
    var edit = String(localized: "Edit")
    var empty = String(localized: "Nothing yet. Write what every chat in every project should know.")
    var note: String?
    let onClose: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCSettingsGroup(title, note: note) {
            VStack(alignment: .leading, spacing: 2) {
                switch layer {
                case .text(let text):
                    Text(verbatim: text.isEmpty ? empty : text)
                        .foregroundStyle(text.isEmpty ? palette.muted : palette.ink)
                        .lineLimit(8).frame(maxWidth: .infinity, alignment: .leading)
                case .failed(let reason): Text(verbatim: reason).foregroundStyle(palette.warn)
                case nil: ProgressView().controlSize(.small).accessibilityLabel("Opening instructions…")
                }
                NavigationLink { OCGuidance(api: api, project: project).ocEscapeGoesBack().onDisappear(perform: onClose) } label: {
                    Text(verbatim: edit).fontWeight(.semibold).foregroundStyle(palette.accentInk)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(project == nil ? "instructions.edit-all" : "instructions.edit")
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)
        }
    }
}

/// What Unbound itself tells coordinators and tasks. It can be read, not changed.
private struct OCBuiltInGroup: View {
    let api: OCAPI
    let directory: String
    let note: String
    @State private var text: OCBuiltInInstructions?
    @State private var checked = false

    var body: some View {
        OCSettingsGroup(String(localized: "Built-in instructions"), note: text == nil ? nil : note) {
            if let text {
                if let base = text.base {
                    row(String(localized: "Every chat"), note: String(localized: "How coordinators and tasks both work"), text: base)
                }
                row(String(localized: "Coordinator"), note: String(localized: "Runs a project and hands out tasks"), text: text.coordinator)
                row(String(localized: "Tasks"), note: String(localized: "Do one job and report back"), text: text.worker)
            } else {
                OCSettingsLine(title: String(localized: "Coordinator and task instructions"),
                               note: checked ? String(localized: "Not available from this server. You can still use your own instructions.") : nil,
                               indicator: nil)
            }
        }
        .task {
            let found = await OCBuiltInInstructions.read(api, directory: directory)
            guard !Task.isCancelled else { return }
            text = found ?? text
            checked = true
        }
    }

    private func row(_ title: String, note: String, text: String) -> some View {
        NavigationLink { OCBuiltInText(title: title, text: text).ocEscapeGoesBack() } label: { OCSettingsLine(title: title, note: note) }
            .buttonStyle(.plain)
    }
}

/// The text our plugin gives every coordinator and task.
struct OCBuiltInInstructions: Equatable, Sendable {
    let coordinator: String
    let worker: String
    /// What comes before both. Older plugins don't have it.
    let base: String?

    init?(_ output: OCValue) {
        guard let coordinator = output["coordinator"].string, let worker = output["worker"].string else { return nil }
        self.coordinator = coordinator
        self.worker = worker
        base = output["base"].string.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Nil when the server's plugin is missing or too old to show it.
    static func read(_ api: OCAPI, directory: String) async -> Self? {
        do { return try await call(api, directory) }
        catch let error as OCError where error.rpcUnavailable {
            // A folder's first request can arrive before its plugins have started.
            _ = try? await api.get("/api/plugin", query: OCAPI.location(directory))
            return try? await call(api, directory)
        } catch { return nil }
    }

    private static func call(_ api: OCAPI, _ directory: String) async throws -> Self? {
        Self(try await api.send("POST", "/api/rpc/unbound.role-selector/getInstructions", body: ["input": [:]],
                                query: OCAPI.location(directory))["output"])
    }
}

private struct OCBuiltInText: View {
    let title: String
    let text: String
    @Environment(\.duetPalette) private var palette

    var body: some View {
        ScrollView {
            OCMessageText(text: text, verbatim: false, key: "instructions." + title, ink: palette.ink)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).ocSettingsColumn()
        }
        .background(palette.background).foregroundStyle(palette.ink)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
