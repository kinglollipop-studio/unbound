import SwiftUI
import Observation

struct OCPanelView: View {
    @Environment(\.ocWindowRoom) private var room
    @Environment(\.ocDemo) private var demo
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let panel: OCPanel
    @Environment(\.dismiss) private var dismiss
    private var directory: String { thread?.directory ?? workspace.home ?? "" }
    private var api: OCAPI { workspace.api }
    private var thread: OCThread? { app.panelThread }

    var body: some View {
        Group {
            if let demo, panel == .channel || panel.demoNeeds != nil {
                NavigationStack {
                    Group {
                        if let needs = panel.demoNeeds {
                            OCDemoNeedsServer(title: needs.title, detail: needs.detail, demo: demo)
                        } else { OCDemoProjectPage(app: app, workspace: workspace, demo: demo) }
                    }
                    .toolbar { OCFinishToolbarItem { Button("Done") { dismiss() }.ocCancelKey { dismiss() } } }
                }
            } else {
            switch panel {
            case .settings: OCSettingsHome(app: app, workspace: workspace, initialLink: app.initialSettingsLink)
            case .setupChecklist: OCSettingsHome(app: app, workspace: workspace, firstDay: true)
            case .server: OCServerView(selection:app.server,connecting:app.link).id(app.linkRevision)
            case .connections: OCConnections(api:api,directory:directory)
            case .files: OCFiles(api:api,directory:directory,sessionID:thread?.id,
                                 projectTitle:thread?.session.sidebarTitle)
            case .project, .newChannel:
                OCNewProject(workspace: workspace, project: panel == .project) { created in
                    if workspace.activeID == created { app.releaseReaderChat(in: room) }
                }.id(panel.id)
            #if os(iOS)
            case .notifications:
                NavigationStack {
                    OCNotifications(api: api)
                        .toolbar { OCFinishToolbarItem { Button("Done") { dismiss() } } }
                }
            #endif
            default:
                NavigationStack {
                    panelContent
                        .toolbar {
                            if panel == .channel {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Back", systemImage: "chevron.backward") { dismiss() }
                                        #if os(iOS)
                                        .labelStyle(.iconOnly)
                                        #else
                                        .labelStyle(.titleOnly)
                                        #endif
                                        .accessibilityIdentifier("channel.settings.back")
                                }
                            } else if panel != .schedules {
                                OCFinishToolbarItem {
                                    if panel == .terminal {
                                        // Closing the screen leaves the shell running.
                                        Button("Close", systemImage: "xmark") { dismiss() }
                                            #if os(macOS)
                                            .labelStyle(.titleOnly)
                                            #else
                                            .labelStyle(.iconOnly)
                                            #endif
                                            .accessibilityIdentifier("opencode.terminal.dismiss")
                                            .ocCancelKey { dismiss() }
                                    } else {
                                        Button("Done") { dismiss() }.ocCancelKey { dismiss() }
                                    }
                                }
                            }
                        }
                }
                .environment(\.ocProjectSettingsPanel, panel == .channel || panel == .schedules ? app : nil)
            }
            }
        }
        .modifier(OCDemoMarked())
        .environment(\.ocDecisionApp, app)
        #if os(macOS)
        .frame(minWidth: panel == .settings ? 760 : 580, idealWidth: panel == .settings ? 900 : 830,
               minHeight: 520, idealHeight: panel == .settings ? 760 : 685)
        #endif
    }

    @ViewBuilder private var panelContent: some View {
        if let thread {
            switch panel {
            case .terminal:
                OCTerminal(workspace: workspace, directory: directory, hostName: app.server.name)
                    .navigationTitle("Terminal")
            case .commands:
                OCCommands(api: api, directory: directory, canInsertAgent: thread.composer.canInsertAgent) { item in
                    guard !thread.draftReadFailed, thread.composer.insert(item) else { return }
                    thread.flushDraft()
                    dismiss()
                }.disabled(thread.draftReadFailed).navigationTitle("Commands & skills")
            case .schedules: OCSchedules(api:api,session:thread.session,changed:workspace.reloadTaskSchedules)
            case .search:
                OCFindInProject(workspace: workspace, thread: thread) { app.openSearchResult($0, in: workspace, room: room) }
                    .navigationTitle("Search messages")
            case .changes: OCSessionChanges(api:api,sessionID:thread.id).navigationTitle("Changes")
            default: OCChannelSettings(app:app,workspace:workspace,thread:thread)
            }
        } else {
            ContentUnavailableView("Select a project",systemImage:"folder")
        }
    }
}

struct OCReloadConfiguration: View {
    let api: OCAPI
    /// Tasks whose question or approval the reload would cancel.
    var waiting: [String] = []
    /// Lines up with the rows of a settings card.
    var isRow = false
    var onReload: () -> Void = {}
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var result: String?
    @State private var confirming = false
    private let title = String(localized: "Reload server settings")
    private let impact = String(localized: "Cancels pending questions and approvals in all chats on this server and stops affected work.")

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                confirming = true
            } label: {
                if isRow {
                    OCSettingsLine(title: catalogs?.reloading == true ? String(localized: "Reloading settings…") : title,
                                   note: String(localized: "\(impact) Confirm before reloading."), indicator: "arrow.clockwise")
                } else if catalogs?.reloading == true { ProgressView("Reloading settings…").controlSize(.small) }
                else { Label(title, systemImage: "arrow.clockwise") }
            }
            .modifier(OCReloadStyle(isRow: isRow))
            .disabled(catalogs?.reloading != false)
            .accessibilityHint(impact)
            .accessibilityIdentifier("opencode.reload")
            .confirmationDialog(title, isPresented: $confirming, titleVisibility: .visible) {
                Button(title, role: .destructive, action: reload).accessibilityIdentifier("opencode.reload.confirm")
                Button("Cancel", role: .cancel) {}
            } message: {
                let names = waiting.formatted(.list(type: .and))
                Text(waiting.isEmpty ? impact : String(localized: "\(impact)\n\nWaiting now: \(names)"))
            }
            if !isRow { Text(impact).font(.footnote).foregroundStyle(.secondary) }
            if let result { Text(result).font(.footnote).padding(.horizontal, isRow ? 16 : 0).padding(.bottom, isRow ? 10 : 0) }
        }
        .padding(.vertical, isRow ? 0 : 3)
    }

    private func reload() {
        guard let catalogs, !catalogs.reloading else { return }
        result = nil
        let stopped = waiting
        Task {
            do {
                try await catalogs.reloadConfiguration(using: api)
                result = stopped.isEmpty ? "OpenCode reloaded the configuration."
                    : "OpenCode reloaded the configuration. Ask \(stopped.formatted(.list(type: .and))) to continue."
                onReload()
            } catch {
                result = "Couldn’t confirm the reload. Check the server before trying again."
            }
        }
    }
}

private struct OCReloadStyle: ViewModifier {
    let isRow: Bool

    func body(content: Content) -> some View {
        if isRow { content.buttonStyle(.plain) } else { content.buttonStyle(.borderless) }
    }
}

private struct OCNewProject: View {
    let workspace:OCWorkspace
    let project: Bool
    let created: (String) -> Void
    @State private var form: Draft
    @State private var attempt: (form: Draft, creation: OCWorkspace.CreationAttempt)?
    @State private var creating = false
    @State private var addingRepositories = false
    @State private var error:String?
    #if os(iOS)
    @State private var discarding = false
    #endif
    @FocusState private var naming: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette

    init(workspace: OCWorkspace, project: Bool, created: @escaping (String) -> Void = { _ in }) {
        self.workspace = workspace
        self.project = project
        self.created = created
        var look = OCSidebarPresentation(icon: project ? "folder" : "sparkles", color: project ? "orange" : "blue")
        look.project = project
        let empty = Draft(style: look)
        self.empty = empty
        _form = State(initialValue: OCUnsent.value(DraftKey(server: workspace.api.scopeID, project: project)) ?? empty)
    }

    private struct Draft: Equatable {
        var title = ""
        var path = ""
        var existing = false
        var instructions = ""
        var style: OCSidebarPresentation
        var repositories: [OCRepository] = []
    }
    private struct DraftKey: Hashable {
        let server: UUID
        let project: Bool
    }
    private let empty: Draft
    private var noun: String { project ? "project" : "channel" }

    private func keep(_ draft: Draft?) {
        OCUnsent.keep(draft == empty ? nil : draft, for: DraftKey(server: workspace.api.scopeID, project: project))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    let name = project ? "Project name" : "Channel name"
                    TextField(name, text:$form.title, prompt:Text(name).foregroundStyle(palette.muted))
                        .focused($naming)
                        .ocField().accessibilityIdentifier("project.title")
                        .onAppear { if form.title.isEmpty { naming = true } }
                    NavigationLink { OCChannelDesign(style:$form.style).ocEscapeGoesBack() } label: {
                        Label { Text("Icon") } icon: { ChannelBadge(icon:form.style.icon,color:form.style.color) }
                    }
                }
                if workspace.home != nil {
                    Section {
                        ForEach(form.repositories) { repository in
                            LabeledContent {
                                Button("Remove") { form.repositories.removeAll { $0.id == repository.id } }
                                    .buttonStyle(.borderless).foregroundStyle(palette.muted)
                                    .accessibilityLabel("Remove \(repository.name)")
                            } label: {
                                Text(verbatim: repository.name)
                                Text(verbatim: repository.ownerLine)
                            }
                        }
                        Button("Add repository", systemImage: "plus") { addingRepositories = true }
                            .accessibilityIdentifier("project.repositories.add")
                    } header: {
                        Text("Repositories")
                    } footer: {
                        Text("Optional. You can add or remove them later.")
                    }
                }
                Section {
                    Toggle("Use an existing folder",isOn:$form.existing)
                    if form.existing {
                        TextField("Folder",text:$form.path,prompt:Text("Full path on the server").foregroundStyle(palette.muted))
                            .ocField().autocorrectionDisabled()
                        if let folder = workspace.thread?.directory {
                            Button("Use the open conversation’s folder") { form.path = folder }
                        }
                    }
                } footer: {
                    Text(form.existing ? "The \(noun) works in this folder and follows the instructions already there." :
                            "OpenCode creates a separate folder for this \(noun).")
                }
                if !form.existing {
                    Section("Instructions") {
                        TextField("Instructions",text:$form.instructions,
                                  prompt:Text("Optional. How should Unbound work here?").foregroundStyle(palette.muted),axis:.vertical)
                            .lineLimit(4...12).ocShiftReturn().ocField()
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .ocForm()
            .onChange(of: form) { _, form in
                if attempt?.form != form { attempt = nil }
                if !creating { keep(form) }
            }
            .navigationTitle(project ? "New project" : "New channel")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("Cancel") {
                        // Swiping the page away keeps the text. On the Mac, Escape
                        // presses this button, so it keeps the text there too.
                        #if os(iOS)
                        if form != empty { discarding = true } else { dismiss() }
                        #else
                        dismiss()
                        #endif
                    }
                    .disabled(creating)
                    #if os(iOS)
                    .modifier(OCDiscardQuestion(asking: $discarding) {
                        keep(nil)
                        dismiss()
                    })
                    #endif
                }
                ToolbarItem(placement:.confirmationAction) {
                    if creating { ProgressView() }
                    else { Button("Create") { create() }
                        .disabled(form.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || (form.existing && !form.path.hasPrefix("/")))
                        .accessibilityIdentifier("project.create") }
                }
            }
            .disabled(creating)
            .interactiveDismissDisabled(creating)
            .sheet(isPresented: $addingRepositories) {
                if let home = workspace.home {
                    OCRepositoryPicker(github: OCGitHub(command: OCServerCommand(api: workspace.api, directory: home)),
                                       chosen: Set(form.repositories.map(\.id))) {
                        form.repositories += $0
                        return true
                    }
                }
            }
        }
    }

    private func create() {
        guard !creating else { return }
        creating = true
        let form = form
        Task {
            defer { creating = false }
            do {
                let previous = attempt?.form == form ? attempt?.creation : nil
                let creation = try previous ?? workspace.creationAttempt(folder: form.existing ? form.path : nil)
                attempt = (form, creation)
                try await workspace.create(title: form.title, instructions: form.instructions, appearance: form.style,
                                           repositories: form.repositories, attempt: creation)
                if workspace.activeID == creation.id { created(creation.id) }
                attempt = nil
                keep(nil)
                dismiss()
            } catch { self.error = OCServerSelection.explain(error) }
        }
    }
}

struct OCGuidance: View {
    let api: OCAPI
    let project: String?

    var body: some View {
        OCGuidanceForm(api: api, project: project).id(Scope(server: api.scopeID, project: project))
    }

    private struct Scope: Hashable {
        let server: UUID
        let project: String?
    }
}

@MainActor @Observable
final class OCGuidanceDocument {
    let api: OCAPI
    let project: String?
    private(set) var file: OCFile?
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            saved = false
            if file != nil { keepDraft(edited ? Draft(text: text, original: editedFrom) : nil) }
        }
    }
    /// Unsaved text came back, and the file has changed since it was typed.
    var changedOnServer: Bool { edited && file.map { $0.original != editedFrom } ?? false }
    private var editedFrom: Data?
    private(set) var loading = false
    private(set) var saving = false
    private(set) var issue: String?
    private(set) var saved = false

    init(api: OCAPI, project: String?) {
        self.api = api
        self.project = project
    }

    private struct DraftKey: Hashable {
        let server: UUID
        let project: String?
    }
    private struct Draft: Equatable {
        let text: String
        let original: Data?
    }
    private var draftKey: DraftKey { DraftKey(server: api.scopeID, project: project) }
    private func keepDraft(_ draft: Draft?) { OCUnsent.keep(draft, for: draftKey) }

    var edited: Bool { file.map { ($0.original ?? Data()) != Data(text.utf8) } ?? false }
    var canSave: Bool { edited && !saving && !loading }

    func discard() {
        guard let file, !saving else { return }
        editedFrom = file.original
        text = String(data: file.original ?? Data(), encoding: .utf8) ?? text
        issue = nil
    }

    func load() async {
        guard file == nil, !loading, !Task.isCancelled else { return }
        loading = true
        issue = nil
        defer { loading = false }
        do {
            let directory: String
            if let project { directory = project }
            else { directory = try await OCGlobalConfig(api: api).globalDirectory() }
            try Task.checkCancellation()
            let result = try await OCFile.read(api: api, directory: directory, name: "AGENTS.md")
            try Task.checkCancellation()
            guard let body = String(data: result.original ?? Data(), encoding: .utf8) else {
                throw OCError("This instruction file is not UTF-8 text.")
            }
            let stored: Draft? = OCUnsent.value(draftKey)
            let draft = stored.flatMap { Data($0.text.utf8) == (result.original ?? Data()) ? nil : $0 }
            if stored != nil && draft == nil { keepDraft(nil) }
            text = body
            editedFrom = draft.map(\.original) ?? result.original
            file = result
            if let draft { text = draft.text }
        } catch {
            if !Self.cancelled(error) { issue = OCServerSelection.explain(error) }
        }
    }

    func save() async {
        guard canSave, let file, !Task.isCancelled else { return }
        let proposed = Data(text.utf8)
        let before = editedFrom
        saving = true
        issue = nil
        defer { saving = false }
        do {
            let updated = try await file.write(proposed, api: api)
            try Task.checkCancellation()
            self.file = updated
            editedFrom = updated.original
            saved = Data(text.utf8) == proposed
            // A reopened editor may have written newer unsaved text while this save was in flight.
            let current: Draft? = OCUnsent.value(draftKey)
            if current == nil || current == Draft(text: text, original: before) {
                keepDraft(edited ? Draft(text: text, original: editedFrom) : nil)
            }
        } catch {
            if !Self.cancelled(error) { issue = OCServerSelection.explain(error) }
        }
    }

    private static func cancelled(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }
}

private struct OCGuidanceForm: View {
    @State private var document: OCGuidanceDocument

    init(api: OCAPI, project: String?) {
        _document = State(initialValue: OCGuidanceDocument(api: api, project: project))
    }

    var body: some View {
        @Bindable var document = document
        Form {
            Section {
                if let file = document.file {
                    TextEditor(text: $document.text).frame(minHeight: 290).font(.body).scrollContentBackground(.hidden)
                        .accessibilityLabel(document.project == nil ? "Global instructions" : "Project instructions")
                        .accessibilityIdentifier("guidance.text")
                    DisclosureGroup("File location") {
                        Text(verbatim: file.directory + "/AGENTS.md").font(.caption.monospaced())
                            .foregroundStyle(.secondary).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.footnote).foregroundStyle(.secondary)
                } else if document.issue == nil {
                    ProgressView("Opening instructions…")
                }
            } footer: {
                Text(document.project == nil ? "Every project on this server follows these instructions." :
                        "Every conversation in this project follows these instructions. Other projects keep their own.")
            }
            if document.edited {
                Section {
                    Button("Discard changes", role: .destructive) { document.discard() }
                        .accessibilityIdentifier("guidance.discard")
                } footer: {
                    Text(document.changedOnServer
                         ? "These instructions changed on the server after you started editing. Saving replaces that newer version."
                         : "Not saved yet. Your changes stay here if you leave this page.")
                }
            }
            if let issue = document.issue { Text(issue).foregroundStyle(.red) }
            if document.saved { Label("Saved", systemImage: "checkmark").foregroundStyle(.green) }
        }
        .ocForm()
        .navigationTitle(document.project == nil ? "Instructions" : "Project instructions")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .disabled(document.saving)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await document.save() } }.disabled(!document.canSave)
            }
        }
        .task { await document.load() }
    }
}

struct OCFindInProject: View {
    let workspace: OCWorkspace
    let thread: OCThread
    let onOpen: @MainActor (OCSession) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(macOS)
    @FocusState private var typing: Bool
    #endif
    @State private var query = ""
    @State private var matches: [Hit] = []
    @State private var searching = false
    @State private var error: String?
    @State private var retryRevision = 0

    private struct SearchKey: Equatable, Sendable {
        let query: String
        let revision: Int
    }

    private struct Hit: Identifiable {
        let message: OCMessage
        let excerpt: OCSearchExcerpt
        var id: String { message.id }
    }

    private var searchKey: SearchKey { SearchKey(query: query, revision: retryRevision) }

    private var conversations: [OCSession] {
        (workspace.sessions + thread.childSessions).filter {
            $0.directory == thread.directory && (query.isEmpty || $0.displayName.localizedStandardContains(query))
        }
    }

    var body: some View {
        Group {
            #if os(macOS)
            Form { found }.formStyle(.grouped)
            #else
            List { found }
            #endif
        }
        .scrollContentBackground(.hidden)
        .background(palette.background)
        #if os(macOS)
        // A search field in the window toolbar would sit above this page's title.
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.muted).accessibilityHidden(true)
                TextField("Messages and titles", text: $query,
                          prompt: Text("Messages and titles").foregroundStyle(palette.muted))
                    .textFieldStyle(.plain)
                    .focused($typing)
                    .accessibilityIdentifier("search.messages")
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 40)
            .background(palette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(palette.background)
        }
        .onAppear { typing = true }
        #else
        .searchable(text:$query,prompt:"Messages and titles")
        #endif
        .task(id: searchKey) { [key = searchKey] in await find(key) }
        .onChange(of: workspace.isOnline) { _, online in
            if !query.isEmpty, Self.shouldRetryOnReconnect(online: online, searching: searching, error: error) {
                retrySearch()
            }
        }
    }

    @ViewBuilder private var found: some View {
        Section("Chats in this project") {
            if conversations.isEmpty { Text("No matches").foregroundStyle(.secondary) }
            ForEach(conversations) { session in
                Button { onOpen(session) } label: {
                    Text(session.displayName).frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        if !query.isEmpty {
            Section("Messages in this chat") {
                ForEach(matches) { hit in
                    NavigationLink {
                        OCOwnBody {
                            ScrollView {
                                Text(verbatim: Self.bodyText(hit.message)).textSelection(.enabled).padding(18)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .background(palette.background)
                            .navigationTitle(sender(hit.message))
                        }
                    } label: {
                        VStack(alignment:.leading,spacing:5) {
                            Text(verbatim: sender(hit.message)).font(.caption.weight(.medium)).foregroundStyle(palette.muted)
                            excerpt(hit.excerpt).lineLimit(typeSize.isAccessibilitySize ? nil : 3)
                        }
                    }
                }
                if searching { ProgressView() }
                else if let error {
                    Text(error).foregroundStyle(.secondary)
                    Button("Retry", action: retrySearch)
                } else if matches.isEmpty {
                    Text("No matches").foregroundStyle(.secondary)
                }
            }
        }
    }

    private func excerpt(_ excerpt: OCSearchExcerpt) -> Text {
        var match = AttributedString(excerpt.match)
        match.backgroundColor = palette.highlight
        let marked = Text(match).fontWeight(.semibold).underline(color: palette.warn)
        return Text("\(Text(verbatim: excerpt.before))\(marked)\(Text(verbatim: excerpt.after))")
    }

    private func sender(_ row: OCMessage) -> String {
        guard row.type == "user" else { return "Unbound" }
        let parentID = thread.session.parentID
        let other = OCMessageSender.of(row.raw, text: row.text, parentID: parentID, directions: OCTaskDirections.known[thread.id] ?? [])
        return other?.title(in: workspace.sessions, parentID: parentID) ?? String(localized: "You")
    }

    static func bodyText(_ row: OCMessage) -> String {
        let parts = row.parts.compactMap { row.words(in: $0) }
        return ([row.ownText].compactMap { $0 } + parts + row.files.compactMap(\.name)).joined(separator: "\n")
    }

    static func shouldRetryOnReconnect(online: Bool, searching: Bool, error: String?) -> Bool {
        // The offline request can still be finishing when the connection comes back.
        online && (searching || error != nil)
    }

    private func retrySearch() { retryRevision += 1 }

    private func find(_ key: SearchKey) async {
        guard key == searchKey, !Task.isCancelled else { return }
        let value = key.query
        matches = []
        error = nil
        guard !value.isEmpty else { searching = false; return }
        searching = true
        defer { if key == searchKey, !Task.isCancelled { searching = false } }
        do {
            try await Task.sleep(for:.milliseconds(340))
            var cursor: String?
            var seen = Set<String>()
            var cursors = Set<String>()
            repeat {
                let page = try await thread.client.history(thread.id,cursor:cursor,limit:100)
                try Task.checkCancellation()
                guard key == searchKey else { return }
                matches += page.rows.reversed().compactMap { row in
                    guard row.type == "user" || row.type == "assistant", !seen.contains(row.id) else { return nil }
                    let body = Self.bodyText(row)
                    guard let excerpt = OCSearchExcerpt(body, query: value) else { return nil }
                    seen.insert(row.id)
                    return Hit(message: row, excerpt: excerpt)
                }
                cursor = page.next
                if let cursor, !cursors.insert(cursor).inserted { throw OCError("OpenCode returned a repeated search page.") }
            } while cursor != nil
        } catch {
            if key == searchKey, !Task.isCancelled { self.error = OCServerSelection.explain(error) }
        }
    }
}
