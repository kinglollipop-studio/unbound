import SwiftUI

/// What agents ask about, what they may always do and what they never may.
/// With a project, its own rules come with the ones every project shares, and a new rule goes in the project's file.
struct OCPermissionsPage: View {
    let workspace: OCWorkspace
    let project: OCSession?

    var body: some View {
        OCPermissionList(workspace: workspace, project: project)
            .id(Scope(server: workspace.api.scopeID, session: project?.id, directory: project?.directory))
    }

    private struct Scope: Hashable {
        let server: UUID
        let session: String?
        let directory: String?
    }
}

struct OCPermissionEntry: Identifiable, Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case rules([OCPermissionRule], directory: String?)
        case saved(OCSavedPermission, folders: [String])
        /// OpenCode's own rule, in no file.
        case standard([String])
    }

    let id: String
    let source: Source
    let words: OCPermissionWords
    let effect: OCPermissionEffect
    let place: String?
    /// Projects where this shared denial doesn't hold.
    var undone: [OCUndoneDenial] = []
}

@MainActor @Observable
final class OCPermissionBook {
    private(set) var entries: [OCPermissionEntry]?
    private(set) var issue: String?
    private(set) var busy = false
    /// The places whose rules or saved choices couldn’t be read. Nil when everything was.
    private(set) var unread: [String]?
    private(set) var global: OCFile?
    /// A chat in the shared folder has no file of its own, so its rules apply everywhere.
    private(set) var local: OCFile?
    @ObservationIgnored private var projectFiles: [String: OCFile] = [:]
    @ObservationIgnored private var readID = UUID()

    struct Place: Equatable, Sendable {
        let projectID: String
        let title: String
        /// Where the project’s own rules are kept.
        let folders: [String]
    }

    struct ProjectTarget: Equatable, Sendable {
        let folder: String
        let place: String?
        let projectID: String?
    }

    func adopt(_ file: OCFile) {
        readID = UUID()
        global = file
    }

    func load(_ workspace: OCWorkspace, project: OCSession?) async {
        guard !busy else { return }
        await read(workspace, project: project)
    }

    private func read(_ workspace: OCWorkspace, project: OCSession?) async {
        let ticket = UUID()
        readID = ticket
        let api = workspace.api
        let current = project ?? workspace.thread?.session
        do {
            let config = OCGlobalConfig(api: api)
            let global = try await config.file()
            let places = Self.places(workspace, project: project)
            let targets = Self.projectTargets(project: project, places: places, current: current, globalDirectory: global.directory)
            let directory = current?.directory ?? workspace.home ?? global.directory
            async let loadedFiles = Self.files(targets, config: config, strict: project != nil)
            async let loadedSaved = Self.saved(places, api: api, directory: directory)
            let (ownFiles, saved) = try await (loadedFiles, loadedSaved)
            guard !Task.isCancelled, readID == ticket else { return }
            var rows = try Self.rules(in: global, directory: nil,
                                      place: project == nil ? nil : String(localized: "All projects"))
            var byFolder: [String: OCFile] = [:]
            var missing = saved.filter { $0.1 == nil }.map(\.0.title)
            for (target, file) in ownFiles {
                guard let file else { missing.append(target.place ?? ""); continue }
                byFolder[target.folder] = file
                if project != nil {
                    rows += try Self.rules(in: file, directory: target.folder, place: target.place)
                } else if let added = try? Self.rules(in: file, directory: target.folder, place: target.place) {
                    rows += added
                } else {
                    missing.append(target.place ?? "")
                }
            }
            for (place, list) in saved {
                rows += (list ?? []).sorted { ($0.action, $0.resource) < ($1.action, $1.resource) }.map { row in
                    OCPermissionEntry(id: row.id, source: .saved(row, folders: place.folders), words: .init(action: row.action, resource: row.resource),
                                      effect: .allow, place: project == nil ? place.title : nil)
                }
            }
            if project == nil {
                for index in rows.indices {
                    rows[index].undone = Self.undone(rows[index], in: ownFiles)
                }
            }
            let local = project.flatMap { $0.directory.flatMap { byFolder[$0] } }
            let patterns = try Self.standardPatterns(project == nil ? [global] : [global, local])
            if let first = patterns.first {
                rows.insert(OCPermissionEntry(id: "standard.env", source: .standard(patterns),
                                              words: .init(action: "read", resource: first), effect: .ask, place: nil), at: 0)
            }
            self.global = global
            self.local = local
            projectFiles = byFolder
            unread = missing.isEmpty ? nil : Self.named(missing)
            entries = rows
            issue = nil
        } catch {
            guard !Task.isCancelled, readID == ticket else { return }
            issue = OCServerSelection.explain(error)
        }
    }

    func choose(_ effect: OCPermissionEffect, for entry: OCPermissionEntry, in workspace: OCWorkspace, project: OCSession?) async {
        await change(workspace, project: project) {
            switch entry.source {
            case .rules(let rules, let directory):
                try await self.write(directory, api: workspace.api) { document in
                    var bytes = try Self.editRules(rules, to: effect, in: document)
                    if directory != nil, let global = self.global {
                        for rule in rules {
                            bytes = try OCPermissionRule.keepingDenials(of: global.document, after: .init(
                                action: rule.action, resource: rule.resource, effect: effect), in: bytes)
                        }
                    }
                    return bytes
                }
            case .standard(let patterns):
                let current = try Self.standardPatterns(project == nil ? [self.global] : [self.global, self.local])
                let defaults = patterns.filter { current.contains($0) }
                guard !defaults.isEmpty else { return }
                try await self.write(project != nil ? self.local?.directory : nil, api: workspace.api) { document in
                    var edited = document
                    for pattern in defaults {
                        let rule = OCPermissionRule(action: "read", resource: pattern, effect: effect)
                        edited = try OCJSONDocument(OCPermissionRule.adding(rule, to: edited))
                    }
                    return edited.bytes
                }
            case .saved(let row, let folders):
                // OpenCode saves only yeses, so any other answer becomes a rule. The rule goes first, so nothing is allowed in between.
                let config = OCGlobalConfig(api: workspace.api)
                var files: [OCFile] = []
                var gone: OCError?
                for folder in folders {
                    do { files.append(try await config.file(project: folder)) }
                    catch let error as OCError where error.folderMissing { gone = error }
                }
                guard let directory = files.first?.directory else {
                    throw gone ?? OCError("Reconnect to OpenCode, then try again.")
                }
                for file in files {
                    let rule = OCPermissionRule(action: row.action, resource: row.resource, effect: effect)
                    var bytes = try OCPermissionRule.adding(rule, to: file.document)
                    if let global = self.global, file.directory != global.directory {
                        bytes = try OCPermissionRule.keepingDenials(of: global.document, after: rule, in: bytes)
                    }
                    try await file.write(bytes, api: workspace.api)
                }
                try await OCSavedPermissionClient.revoke(row, api: workspace.api, directory: directory)
            }
        }
    }

    func remove(_ entry: OCPermissionEntry, in workspace: OCWorkspace, project: OCSession?) async {
        await change(workspace, project: project) {
            switch entry.source {
            case .rules(let rules, let directory):
                try await self.write(directory, api: workspace.api) { try Self.editRules(rules, to: nil, in: $0) }
            case .saved(let row, _):
                guard let directory = project?.directory ?? workspace.thread?.directory ?? workspace.home else {
                    throw OCError("Reconnect to OpenCode, then try again.")
                }
                try await OCSavedPermissionClient.revoke(row, api: workspace.api, directory: directory)
            case .standard: break
            }
        }
    }

    /// Blocks what is never allowed anywhere in one project too, after its own rule undid it.
    func block(_ entry: OCPermissionEntry, in undone: OCUndoneDenial, workspace: OCWorkspace) async {
        guard case .rules(let denied, directory: nil) = entry.source, entry.effect == .deny else { return }
        await change(workspace, project: nil) {
            for folder in undone.folders {
                try await self.write(folder, api: workspace.api) { document in
                    try denied.reduce(document) { try OCJSONDocument(OCPermissionRule.blocking($1, in: $0)) }.bytes
                }
            }
        }
    }

    func add(_ rule: OCPermissionRule, in workspace: OCWorkspace, project: OCSession?) async -> Bool {
        await change(workspace, project: project) {
            let own = project != nil ? self.local?.directory : nil
            try await self.write(own, api: workspace.api) {
                let bytes = try OCPermissionRule.adding(rule, to: $0)
                guard own != nil, let global = self.global else { return bytes }
                return try OCPermissionRule.keepingDenials(of: global.document, after: rule, in: bytes)
            }
        }
    }

    @discardableResult
    private func change(_ workspace: OCWorkspace, project: OCSession?, _ work: @MainActor () async throws -> Void) async -> Bool {
        guard !busy else { return false }
        busy = true
        readID = UUID()
        issue = nil
        defer { busy = false }
        var problem: String?
        do { try await work() } catch { problem = OCServerSelection.explain(error) }
        await read(workspace, project: project)
        if let problem { issue = problem }
        return problem == nil
    }

    private func write(_ directory: String?, api: OCAPI, _ edit: (OCJSONDocument) throws -> Data) async throws {
        let target = if let directory { projectFiles[directory] } else { global }
        guard let file = target else { throw OCError("Reconnect to OpenCode, then try again.") }
        try await file.write(edit(file.document), api: api)
    }

    // MARK: Reading

    private nonisolated static let secretPatterns = ["*.env", "*.env.*"]

    nonisolated static func editRules(_ rules: [OCPermissionRule], to effect: OCPermissionEffect?, in document: OCJSONDocument) throws -> Data {
        var current = document
        for rule in rules {
            current = try OCJSONDocument(current.changing(rule.raw, to: effect.map { rule.changing($0) }, at: ["permissions"]))
        }
        return current.bytes
    }

    /// Each place once, in the order they were read.
    nonisolated static func named(_ places: [String]) -> [String] {
        var seen: Set<String> = [""]
        return places.filter { seen.insert($0).inserted }
    }

    nonisolated static func projectTargets(project: OCSession?, places: [Place], current: OCSession?,
                                           globalDirectory: String) -> [ProjectTarget] {
        if let project {
            guard let folder = project.directory, folder.hasPrefix("/"), folder != "/", folder != globalDirectory else { return [] }
            return [ProjectTarget(folder: folder, place: nil, projectID: project.projectID)]
        }
        var seen: Set<String> = [globalDirectory]
        var targets: [ProjectTarget] = []
        for place in places {
            for folder in place.folders where seen.insert(folder).inserted {
                targets.append(ProjectTarget(folder: folder, place: place.title, projectID: place.projectID))
            }
        }
        if let current, let folder = current.directory, folder.hasPrefix("/"), folder != "/", seen.insert(folder).inserted {
            targets.append(ProjectTarget(folder: folder, place: current.sidebarTitle, projectID: current.projectID))
        }
        return targets
    }

    private nonisolated static func files(_ targets: [ProjectTarget], config: OCGlobalConfig, strict: Bool) async throws -> [(ProjectTarget, OCFile?)] {
        if strict {
            guard let target = targets.first else { return [] }
            return [(target, try await config.file(project: target.folder))]
        }
        return await files(targets) { try await config.file(project: $0) }
    }

    /// Old chats can still name a folder that is gone from the server. It has no rules, so it is left out.
    nonisolated static func files(_ targets: [ProjectTarget], read: @escaping @Sendable (String) async throws -> OCFile) async -> [(ProjectTarget, OCFile?)] {
        await withTaskGroup(of: (Int, OCFile?, Bool).self) { group in
            for (index, target) in targets.enumerated() {
                let folder = target.folder
                group.addTask {
                    do { return (index, try await read(folder), false) }
                    catch { return (index, nil, (error as? OCError)?.folderMissing == true) }
                }
            }
            var found: [Int: OCFile] = [:]
            var gone = Set<Int>()
            for await (index, file, missing) in group {
                found[index] = file
                if missing { gone.insert(index) }
            }
            return targets.enumerated().filter { !gone.contains($0.offset) }.map { ($0.element, found[$0.offset]) }
        }
    }

    nonisolated static func rules(in file: OCFile, directory: String?, place: String?) throws -> [OCPermissionEntry] {
        let active = OCPermissionRule.inForce(try file.document.value["permissions"].array)
        var consumed = Set<Int>()
        var entries: [OCPermissionEntry] = []
        for (index, item) in active.enumerated() where !consumed.contains(index) {
            var group = [item.rule]
            if item.rule.action == "read", let other = secretPartner(for: item.rule.resource),
               let partner = active.indices.dropFirst(index + 1).first(where: {
                   !consumed.contains($0) && active[$0].rule.action == "read"
                       && active[$0].rule.resource == other && active[$0].rule.effect == item.rule.effect
               }) {
                consumed.insert(partner)
                group.append(active[partner].rule)
            }
            let prefix = directory.map { "project.\($0)" } ?? "global"
            entries.append(OCPermissionEntry(id: "\(prefix).\(item.offset)", source: .rules(group, directory: directory),
                                             words: .init(action: item.rule.action, resource: item.rule.resource),
                                             effect: item.rule.effect, place: place))
        }
        return entries
    }

    nonisolated static func undone(_ entry: OCPermissionEntry, in files: [(ProjectTarget, OCFile?)]) -> [OCUndoneDenial] {
        guard case .rules(let denied, directory: nil) = entry.source, entry.effect == .deny else { return [] }
        var found: [OCUndoneDenial] = []
        for (target, file) in files {
            // A file that can't be read is reported with the rest of the list.
            guard let place = target.place, let rows = try? file?.document.value["permissions"].array,
                  let rule = denied.lazy.compactMap({ OCPermissionRule.undoing($0, in: rows)?.rule }).first else { continue }
            if let projectID = target.projectID,
               let index = found.firstIndex(where: { $0.projectID == projectID && $0.rule == rule }) {
                found[index].folders.append(target.folder)
            } else {
                let collides = files.contains { other, _ in
                    other.place == place && other.folder != target.folder
                        && (target.projectID == nil || other.projectID != target.projectID)
                }
                let label = collides ? "\(place) (\(target.folder))" : place
                found.append(OCUndoneDenial(projectID: target.projectID, place: label, folders: [target.folder], rule: rule))
            }
        }
        return found
    }

    private nonisolated static func secretPartner(for resource: String) -> String? {
        switch resource {
        case "*.env": "*.env.*"
        case "*.env.*": "*.env"
        default: nil
        }
    }

    /// OpenCode asks before it reads `.env` files until a rule says otherwise.
    nonisolated static func standardPatterns(_ files: [OCFile?]) throws -> [String] {
        let configured = try files.compactMap { $0 }.flatMap {
            try $0.document.value["permissions"].array.compactMap(OCPermissionRule.init)
        }
        return secretPatterns.filter { pattern in
            !configured.contains { OCWildcard.covers($0.action, "read") && OCWildcard.covers($0.resource, pattern) }
        }
    }

    /// Several chats can belong to one project, and OpenCode saves its choices per project.
    private static func places(_ workspace: OCWorkspace, project: OCSession?) -> [Place] {
        if let project { return project.projectID.map { [Place(projectID: $0, title: project.sidebarTitle, folders: folders([project]))] } ?? [] }
        let roots = workspace.sessions.filter { $0.isSidebarRoot && $0.archivedAt == nil }
        return Dictionary(grouping: roots.filter { $0.projectID != nil }, by: { $0.projectID ?? "" }).map { id, chats in
            let names = chats.map(\.sidebarTitle).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let title = names.count > 2 ? String(localized: "\(names[0]) and \(names.count - 1) more")
                : names.formatted(.list(type: .and))
            return Place(projectID: id, title: title, folders: folders(chats))
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private static func folders(_ chats: [OCSession]) -> [String] {
        Set(chats.compactMap(\.directory)).filter { $0.hasPrefix("/") && $0 != "/" }.sorted()
    }

    /// Nil stands for a project whose choices couldn't be read.
    private static func saved(_ places: [Place], api: OCAPI, directory: String) async -> [(Place, [OCSavedPermission]?)] {
        await withTaskGroup(of: (Int, [OCSavedPermission]?).self) { group in
            for (index, place) in places.enumerated() {
                group.addTask {
                    (index, try? await OCSavedPermissionClient.list(api, directory: directory, projectID: place.projectID))
                }
            }
            var found: [Int: [OCSavedPermission]] = [:]
            for await (index, rows) in group { found[index] = rows }
            return places.enumerated().map { ($1, found[$0]) }
        }
    }
}

private struct OCPermissionList: View {
    let workspace: OCWorkspace
    let project: OCSession?

    @State private var book = OCPermissionBook()
    @State private var adding = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase

    private var noun: String { project?.appearance.project == true ? "project" : "channel" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text(project == nil ? "Unbound has full access by default. Choose a rule to change what it can do."
                     : "Rules for this \(noun) add to the rules for all projects.")
                    .font(.subheadline).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                if let entries = book.entries {
                    lists(entries)
                    OCSettingsGroup {
                        Button { adding = true } label: {
                            Text("Add a rule").foregroundStyle(palette.accentInk)
                                .padding(.horizontal, 16)
                                .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("permissions.add")
                    }
                } else if book.issue == nil {
                    if workspace.isOnline {
                        ProgressView("Loading permissions…").frame(maxWidth: .infinity).padding(.vertical, 24)
                    } else {
                        Label("Offline. Connect to load permissions.", systemImage: "wifi.slash")
                            .font(.subheadline).foregroundStyle(palette.muted).padding(.horizontal, 16)
                    }
                }
                if let issue = book.issue {
                    Label(issue, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(palette.warn)
                        .padding(.horizontal, 16).accessibilityIdentifier("permissions.issue")
                    Button("Try again") { Task { await book.load(workspace, project: project) } }
                        .padding(.horizontal, 16)
                } else if let unread = book.unread {
                    let places = project == nil ? unread : []
                    VStack(alignment: .leading, spacing: 4) {
                        Text(places.isEmpty ? "Some choices couldn’t be read, so this list may be missing a few."
                             : "The choices for \(places.formatted(.list(type: .and))) couldn’t be read, so this list may be missing a few.")
                            .foregroundStyle(palette.warn).fixedSize(horizontal: false, vertical: true)
                        Button("Try again") { Task { await book.load(workspace, project: project) } }
                    }
                    .font(.footnote).padding(.horizontal, 16)
                }
                if project == nil {
                    #if os(macOS)
                    OCMacPermissions()
                    #endif
                    OCPrivacySettings(api: workspace.api, global: book.global, onSave: { book.adopt($0) }) {
                        if workspace.isOnline { Task { await book.load(workspace, project: nil) } }
                    }
                }
            }
            .ocSettingsColumn()
            .disabled(book.busy)
        }
        .background(palette.background)
        .navigationTitle("Permissions")
        .ocProjectDoneToolbar(disabled: book.busy)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: phase == .active && workspace.isOnline) {
            if phase == .active, workspace.isOnline { await book.load(workspace, project: project) }
        }
        .navigationDestination(isPresented: $adding) {
            OCPermissionRulePage(place: book.local == nil ? nil : project?.sidebarTitle) { rule in
                await book.add(rule, in: workspace, project: project) ? nil : book.issue
            }
        }
    }

    @ViewBuilder private func lists(_ entries: [OCPermissionEntry]) -> some View {
        let asks = entries.filter { $0.effect == .ask }
        let allowed = entries.filter { $0.effect == .allow }
        let never = entries.filter { $0.effect == .deny }
        if !asks.isEmpty { group("Ask first", asks) }
        if allowed.isEmpty {
            OCSettingsGroup(String(localized: "Always allow")) {
                Text("Nothing yet. Choosing Always allow on a request adds it here.")
                    .font(.subheadline).foregroundStyle(palette.muted)
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            group("Always allow", allowed, note: project == nil
                  ? "Choosing Always allow on a request adds it here. A few are kept in a project’s own settings."
                  : "Choosing Always allow on a request in this \(noun) adds it here.")
        }
        if !never.isEmpty { group("Never allow", never) }
    }

    private func group(_ title: LocalizedStringResource, _ entries: [OCPermissionEntry],
                       note: LocalizedStringResource? = nil) -> some View {
        OCSettingsGroup(String(localized: title), note: note.map { String(localized: $0) }) {
            ForEach(entries) { entry in
                if entry.undone.isEmpty {
                    row(entry)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        row(entry)
                        ForEach(entry.undone) { notice($0, for: entry) }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
    }

    private func notice(_ undone: OCUndoneDenial, for entry: OCPermissionEntry) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: undone.text).font(.subheadline).foregroundStyle(palette.warn)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                Task { await book.block(entry, in: undone, workspace: workspace) }
            } label: {
                Text("Also block there").font(.subheadline.weight(.medium)).foregroundStyle(palette.accentInk)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(palette.hover, in: .rect(cornerRadius: 16))
                    .padding(.vertical, 4).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Block \(entry.words.title) in \(undone.place) too")
            .accessibilityIdentifier("permissions.block.\(entry.id)")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ entry: OCPermissionEntry) -> some View {
        Menu {
            ForEach(OCPermissionEffect.allCases.filter { $0 != entry.effect }) { effect in
                Button(effect.title) {
                    Task { await book.choose(effect, for: entry, in: workspace, project: project) }
                }
            }
            if case .standard = entry.source {} else {
                Button("Remove", systemImage: "trash", role: .destructive) {
                    Task { await book.remove(entry, in: workspace, project: project) }
                }
            }
        } label: {
            OCSettingsLine(title: entry.words.title,
                           note: [entry.words.detail, entry.place].compactMap { $0 }.joined(separator: "\n"),
                           indicator: "ellipsis")
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityIdentifier("opencode.saved-permission.\(entry.id)")
    }
}

/// Who else can read a chat.
private struct OCPrivacySettings: View {
    let api: OCAPI
    let global: OCFile?
    let onSave: (OCFile) -> Void
    let onClose: () -> Void
    @State private var files: OCSettingFiles
    @State private var selection: OCSettingSelection?

    init(api: OCAPI, global: OCFile?, onSave: @escaping (OCFile) -> Void, onClose: @escaping () -> Void) {
        self.api = api
        self.global = global
        self.onSave = onSave
        self.onClose = onClose
        _files = State(initialValue: OCSettingFiles(api: api, project: nil))
    }

    var body: some View {
        OCSettingsGroup(String(localized: "Sharing")) {
            OCSettingFileRow(key: "share", title: String(localized: "Chat links"),
                             note: String(localized: "Default for creating links to chats"), files: files, selection: $selection)
        }
        .onChange(of: global, initial: true) { _, updated in
            if selection == nil, let updated, files.file != updated { try? files.adopt(updated) }
        }
        .ocPage($selection, onClose: {
            if let global, files.file != global { try? files.adopt(global) }
            onClose()
        }) { selection in
            if let schema = OCSettingsSchema.bundled {
                OCSettingPage(api: api, project: nil, edit: selection.edit, main: selection.main, schema: schema) { saved, _ in
                    try? files.adopt(saved)
                    onSave(saved)
                }
            }
        }
    }
}

struct OCPermissionRuleDraft {
    enum Subject: String, CaseIterable, Identifiable {
        case delete, command, change, read, open, search, outside, agents, other
        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .delete: "Deleting files"
            case .command: "Running a command"
            case .change: "Changing files"
            case .read: "Reading files"
            case .open: "Opening web pages"
            case .search: "Searching the web"
            case .outside: "Working outside the project folder"
            case .agents: "Handing work to agents"
            case .other: "Another tool"
            }
        }

        var action: String {
            switch self {
            case .delete, .command: "shell"
            case .change: "edit"
            case .read: "read"
            case .open: "webfetch"
            case .search: "websearch"
            case .outside: "external_directory"
            case .agents: "subagent"
            case .other: ""
            }
        }

        /// The label, example and help for the ones that can be narrowed.
        var reach: (label: LocalizedStringResource, example: String, help: LocalizedStringResource)? {
            switch self {
            case .command: ("Command", "npm test", "Covers every command that starts this way. Leave it empty for all commands.")
            case .change, .read: ("Which files", "*.md", "Use * for any text. Leave it empty for all files.")
            case .open: ("Which pages", "https://example.com/*", "Use * for any text. Leave it empty for all pages.")
            case .outside: ("Which folder", "/srv/photos/*", "Use * for any text. Leave it empty for all folders.")
            case .delete, .search, .agents, .other: nil
            }
        }
    }

    private var textBySubject: [Subject: String] = [:]

    subscript(subject: Subject) -> String {
        get { textBySubject[subject] ?? "" }
        set { textBySubject[subject] = newValue.isEmpty ? nil : newValue }
    }

    var changed: Bool { !textBySubject.isEmpty }
}

/// Asks for a rule in plain words and writes OpenCode's own.
private struct OCPermissionRulePage: View {
    let place: String?
    /// Returns what went wrong, or nil once the rule is saved.
    let save: @MainActor (OCPermissionRule) async -> String?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @State private var subject = OCPermissionRuleDraft.Subject.delete
    @State private var draft = OCPermissionRuleDraft()
    @State private var effect = OCPermissionEffect.ask
    @State private var saving = false
    @State private var issue: String?

    private var rule: OCPermissionRule? {
        let text = draft[subject].trimmingCharacters(in: .whitespacesAndNewlines)
        let action = subject == .other ? text : subject.action
        let resource = switch subject {
        case .delete: "rm *"
        case .command: text.isEmpty ? "*" : text.hasSuffix("*") ? text : text + " *"
        default: subject.reach == nil || text.isEmpty ? "*" : text
        }
        guard OCSavedPermissionClient.valid(action), OCSavedPermissionClient.valid(resource) else { return nil }
        return OCPermissionRule(action: action, resource: resource, effect: effect)
    }

    var body: some View {
        OCSettingsScroll(title: String(localized: "Add a rule")) {
            OCSettingsGroup(note: help) {
                OCSettingsControl(title: String(localized: "Action")) {
                    Picker("Action", selection: $subject) {
                        ForEach(OCPermissionRuleDraft.Subject.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu)
                    .accessibilityIdentifier("permissions.rule.subject")
                }
                if let reach = subject.reach {
                    field(String(localized: reach.label), example: reach.example, id: "permissions.rule.reach")
                } else if subject == .other {
                    field(String(localized: "Tool"), example: "notion_*", id: "permissions.rule.tool")
                }
            }
            OCSettingsGroup(note: place.map { String(localized: "Applies to \($0).") }
                            ?? String(localized: "Applies to every project on this server.")) {
                ForEach(OCPermissionEffect.allCases) { choice in
                    OCSettingsChoice(title: choice.title, selected: effect == choice) { effect = choice }
                        .accessibilityIdentifier("permissions.rule.effect.\(choice.rawValue)")
                }
            }
            if let issue { OCSettingsProblem(text: issue) }
        }
        .disabled(saving)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add") { add() }.disabled(rule == nil || saving)
                    .accessibilityIdentifier("permissions.rule.save")
            }
        }
        .ocEditingPage(changed: draft.changed, busy: saving)
    }

    private var help: String? {
        if let help = subject.reach?.help { return String(localized: help) }
        return switch subject {
        case .delete: String(localized: "Covers the rm command. An agent can still delete files in other ways, such as from a script.")
        case .other: String(localized: "The tool’s name in OpenCode. A connection’s tools start with its name, so notion_* covers all of Notion.")
        default: nil
        }
    }

    private func field(_ label: String, example: String, id: String) -> some View {
        let current = subject
        let text = Binding(get: { draft[current] }, set: { draft[current] = $0 })
        return VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: label).font(.subheadline).foregroundStyle(palette.muted)
            TextField(label, text: text, prompt: Text(verbatim: example).foregroundStyle(palette.faint))
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .ocField()
                .accessibilityLabel(label)
                .accessibilityIdentifier(id)
        }
        .padding(.horizontal, 16).padding(.vertical, 11)
    }

    private func add() {
        guard let rule, !saving else { return }
        saving = true
        issue = nil
        Task {
            issue = await save(rule)
            saving = false
            if issue == nil { dismiss() }
        }
    }
}
