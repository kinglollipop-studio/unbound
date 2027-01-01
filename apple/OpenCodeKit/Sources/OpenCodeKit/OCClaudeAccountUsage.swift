import SwiftUI

/// The connected Claude provider shows host-reported accounts, not a local account selector.
struct OCClaudeAccountUsage<Header: View, Footer: View>: View {
    let api: OCAPI
    let directory: String
    let credential: String
    @ViewBuilder let header: (Int?) -> Header
    @ViewBuilder let footer: (Int?) -> Footer

    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @Environment(OCWorkspace.self) private var workspace: OCWorkspace?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var reads = OCClaudeAccountReads()
    @State private var preview = OCClaudeMeterPreview()
    @State private var retry = 0
    @State private var accountNames: AccountNameState?
    @State private var rename: Rename?
    @State private var nameRetry = 0
    @State private var now = Date.now
    @State private var projectNames: (read: ProjectRead, names: [String: [String]])?

    private struct ProjectRead: Equatable {
        let access: OCClaudeAccountReads.Access
        let sessions: [OCSession]
        let ids: Set<String>
        let models: [String: OCModelCatalog]
    }

    private var projectRead: ProjectRead? {
        guard let workspace, workspace.api.scopeID == access.server, workspace.isOnline,
              accountNames?.finished == true, accountNames?.access == access,
              let snapshot = reads.visible(for: access), !snapshot.failed, snapshot.accounts.count > 1,
              !workspace.catalogs.claudeProjectModels.isEmpty, catalogs?.reloading != true else { return nil }
        let models = workspace.catalogs.claudeProjectModels.compactMapValues { $0.credential == credential ? $0.catalog : nil }
        let ids = workspace.catalogs.sidebarProjectIDs
        let sessions = workspace.confirmedClaudeProjectSessions().compactMap { session -> OCSession? in
            guard session.archivedAt == nil, session.belongsInProjects(catalog: ids),
                  let directory = session.directory, models[directory] != nil else { return nil }
            return session
        }
        return ProjectRead(access: access, sessions: sessions, ids: ids, models: models)
    }

    private struct Rename: Identifiable {
        let accountID: String
        let title: String
        let access: OCClaudeAccountReads.Access
        var id: String { accountID }
    }

    private struct NameScope: Equatable {
        let server: UUID
        let directory: String
        let credential: String
        init(_ access: OCClaudeAccountReads.Access) {
            server = access.server
            directory = access.directory
            credential = access.credential
        }
        func matches(_ access: OCClaudeAccountReads.Access) -> Bool {
            server == access.server && directory == access.directory && credential == access.credential
        }
    }

    private struct AccountNameState {
        let scope: NameScope
        var access: OCClaudeAccountReads.Access
        var finished: Bool
        /// False only while the first read is still under way.
        var namesKnown: Bool
        var file: OCFile?
    }

    private var nameFile: OCFile? { accountNames?.file }

    private var access: OCClaudeAccountReads.Access {
        .init(server: api.scopeID, directory: directory, credential: credential,
              revision: catalogs?.revision(.limitsAccess, in: directory))
    }

    private var read: OCClaudeAccountReads.Request? {
        guard phase == .active, !directory.isEmpty, catalogs?.reloading != true else { return nil }
        return .init(access: access, update: catalogs?.revision(.limits, in: directory), retry: retry)
    }

    private var namesRead: OCClaudeAccountReads.Request? {
        guard let read, rename == nil else { return nil }
        return .init(access: read.access, update: catalogs?.revision(.models, in: directory, including: accountNames?.file?.directory),
                     retry: nameRetry)
    }

    var body: some View {
        let snapshot = catalogs?.reloading == true ? nil : reads.visible(for: access)
        let layout = preview.visible(for: read, hasLiveSnapshot: snapshot != nil)
        let count: Int? = snapshot.flatMap { $0.failed || $0.accounts.isEmpty ? nil : $0.accounts.count }
        let projectRead = self.projectRead
        let projects = projectNames?.read == projectRead ? projectNames?.names ?? [:] : [:]
        VStack(alignment: .leading, spacing: 14) {
            header(count).padding(.bottom, 6)
            if let snapshot {
                if snapshot.failed {
                    failure
                } else if !snapshot.accounts.isEmpty {
                    ForEach(snapshot.accounts) { account in
                        meter(account, projects: snapshot.accounts.count > 1 ? projects[account.id] ?? [] : [])
                    }
                } else if let windows = snapshot.plan?.claudeCombinedWindows(now: now), !windows.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(windows) { OCUsageBar(window: $0, now: now) }
                    }
                    .padding(16).duetCard(cornerRadius: 17)
                } else {
                    Text("Usage unavailable").font(.subheadline).foregroundStyle(palette.muted)
                }
            } else if let layout {
                previousLayout(layout)
            } else {
                ProgressView("Checking account usage…").controlSize(.small)
                    .font(.subheadline).foregroundStyle(palette.muted)
                    .accessibilityIdentifier("opencode.claude.usage.loading")
            }
            OCClaudeProviderNotes(showsProjectsHelp: (count ?? 0) > 1, hasConnection: true)
                .padding(.top, 4)
            if snapshot != nil { footer(count) }
        }
        .task(id: read) { [read] in
            if let read { await load(read) }
        }
        .task(id: read?.access) {
            guard read != nil else { return }
            now = .now
            while !Task.isCancelled {
                try? await Task.sleep(for: OCUsagePage.interval)
                if !Task.isCancelled { now = .now }
            }
        }
        .task(id: projectRead) { [projectRead] in
            guard let projectRead else { projectNames = nil; return }
            await Task.yield()
            guard !Task.isCancelled, projectRead == self.projectRead else { return }
            projectNames = (projectRead, OCClaudeProjectUsage.projects(projectRead.sessions, projectIDs: projectRead.ids,
                                                                        catalogs: projectRead.models))
        }
        .task(id: namesRead) { [namesRead] in
            if let namesRead { await loadNames(namesRead) }
        }
        .sheet(item: $rename) { target in
            OCClaudeAccountRenameForm(name: target.title, close: { rename = nil },
                                      refresh: { try await refreshName(target) },
                                      save: { try await saveName($0, target: target) })
        }
    }

    private var failure: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Couldn’t refresh account usage.").font(.headline)
            Button { retry &+= 1; nameRetry &+= 1 } label: {
                Text("Try again").font(.body.weight(.semibold)).foregroundStyle(palette.primaryButtonForeground)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(palette.primaryButtonBackground, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("opencode.claude.usage.retry")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).duetCard(cornerRadius: 17)
    }

    private func previousLayout(_ layout: OCClaudeMeterLayout) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Previous account layout").font(.footnote).foregroundStyle(palette.muted)
            ForEach(layout.slots) { slot in
                VStack(alignment: .leading, spacing: 10) {
                    if let ordinal = slot.id.ordinal {
                        Text("Account \(ordinal)").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    }
                    ForEach(slot.windows, id: \.self) { window in
                        Text(windowTitle(window)).font(.callout).foregroundStyle(palette.muted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16).duetCard(cornerRadius: 17)
            }
        }
        .accessibilityIdentifier("opencode.claude.usage.previousLayout")
    }

    private func windowTitle(_ window: OCClaudeMeterLayout.Window) -> LocalizedStringKey {
        switch window {
        case .fiveHours: "5 hours"
        case .week: "Weekly"
        case .opus: "Weekly, Opus"
        case .sonnet: "Weekly, Sonnet"
        }
    }

    private func meter(_ account: OCPlanUsage.Account, projects: [String]) -> some View {
        let state = accountNames?.scope.matches(access) == true ? accountNames : nil
        let file = state?.file
        let names: OCClaudeAccountNames? = if let file, let configured = try? file.document.value {
            OCClaudeAccountNames(configured)
        } else { nil }
        let title = account.label(using: names, namesKnown: state?.namesKnown ?? false)
        let windows = account.displayWindows(now: now)
        return VStack(alignment: .leading, spacing: 0) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Text(verbatim: title ?? " ")
                    .font(.title3.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(title == nil ? [] : .isHeader)
                    .accessibilityHidden(title == nil)
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                if file != nil, let title, OCClaudeAccountNames.canRename(account.id) {
                    Button("Rename") {
                        rename = Rename(accountID: account.id, title: title, access: access)
                    }
                    .buttonStyle(OCConnectionActionStyle())
                    .accessibilityLabel("Rename \(title)")
                    .accessibilityIdentifier("opencode.claude.rename.\(account.id)")
                }
            }
            if let reached = windows.first(where: { $0.id == "week" && $0.reached })
                ?? windows.first(where: { $0.id == "5h" && $0.reached }) {
                let text: LocalizedStringKey = reached.id == "week" ? "Weekly limit reached" : "5-hour limit reached"
                Label(text, systemImage: "minus.circle")
                    .font(.subheadline.weight(.medium)).foregroundStyle(OCUsageBar.reachedColor(scheme))
            } else if !windows.isEmpty, account.state == .ok || account.state == .near {
                Label("Available", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium)).foregroundStyle(palette.ok)
            }
            VStack(alignment: .leading, spacing: 14) {
                OCAccountUsageWindows(account: account, title: title, now: now, idPrefix: "opencode.claude.usage")
            }
            .padding(.top, 14)
            if !projects.isEmpty {
                let names = projects.formatted(.list(type: .and))
                Divider().overlay(palette.border).padding(.top, 15).padding(.bottom, 12)
                Label {
                    Text(verbatim: names)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "folder").accessibilityHidden(true)
                }
                .font(.subheadline).foregroundStyle(palette.muted)
                .accessibilityLabel("Projects: \(names)")
                .accessibilityIdentifier("opencode.claude.projects.\(account.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 15)
        .duetCard(cornerRadius: 17)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("opencode.claude.account.\(account.id)")
    }

    private func loadNames(_ requested: OCClaudeAccountReads.Request) async {
        let scope = NameScope(requested.access)
        let previous = accountNames?.scope == scope ? accountNames : nil
        accountNames = AccountNameState(scope: scope, access: requested.access, finished: false,
                                        namesKnown: previous?.namesKnown ?? false, file: previous?.file)
        do {
            let file = try await OCGlobalConfig(api: api).file()
            guard !Task.isCancelled, requested == namesRead else { return }
            accountNames = AccountNameState(scope: scope, access: requested.access, finished: true,
                                            namesKnown: true, file: file)
        } catch {
            guard !Task.isCancelled, requested == namesRead else { return }
            accountNames = AccountNameState(scope: scope, access: requested.access, finished: true,
                                            namesKnown: true, file: accountNames?.file)
        }
    }

    private func saveName(_ name: String, target: Rename) async throws {
        try checkNameConnection(target)
        guard let file = nameFile else { throw OCError("Refresh the account settings before saving.", status: 409) }
        defer { nameRetry &+= 1 }
        let saved = try await OCModelClient(api: api).renameClaudeAccount(target.accountID, to: name, file: file)
        if matchesNameConnection(target.access) {
            let current = access
            accountNames = AccountNameState(scope: NameScope(current), access: current, finished: true,
                                            namesKnown: true, file: saved)
            catalogs?.claudeAccountRenamed()
        }
    }

    private func refreshName(_ target: Rename) async throws -> String {
        try checkNameConnection(target)
        let saved = try await OCGlobalConfig(api: api).file()
        let currentName = try OCClaudeAccountNames(saved.document.value).name(for: target.accountID)
        try checkNameConnection(target)
        let current = access
        accountNames = AccountNameState(scope: NameScope(current), access: current, finished: true,
                                        namesKnown: true, file: saved)
        return if let currentName { String(localized: "Current account name: \(currentName)") }
            else { String(localized: "This account doesn’t have a custom name.") }
    }

    private func checkNameConnection(_ target: Rename) throws {
        guard matchesNameConnection(target.access) else {
            throw OCError("The Claude connection changed. Close this editor and reopen Rename to review the current account.")
        }
    }

    private func matchesNameConnection(_ expected: OCClaudeAccountReads.Access) -> Bool {
        // The save itself can refresh the catalog without changing the connection.
        let current = access
        return current.server == expected.server && current.directory == expected.directory
            && current.credential == expected.credential
    }

    private func load(_ requested: OCClaudeAccountReads.Request) async {
        let key = api.settingsCopyKey(surface: "claude-account-meter", directory: requested.access.directory)
        let copies = OCSettingsDisplayCopies.shared
        let (previous, ticket) = await copies.begin(OCClaudeMeterLayout.self, for: key)
        guard !Task.isCancelled, requested == read else {
            if let ticket { await copies.cancel(ticket) }
            return
        }
        // Keep the generic view on the main actor. Only the display copy's
        // typed value crosses from the storage actor.
        preview.receive(previous, requested: requested, current: read)
        let layout = await loadLive(requested)
        guard let ticket else { return }
        guard !Task.isCancelled, requested == read, let layout,
              previous.map({ $0 != layout }) ?? !layout.slots.isEmpty else {
            await copies.cancel(ticket)
            return
        }
        await copies.save(layout, for: key, ticket: ticket)
    }

    private func loadLive(_ requested: OCClaudeAccountReads.Request) async -> OCClaudeMeterLayout? {
        do {
            // Verify a changed route before reading the cached plugin data. The
            // directory page can still be waiting for its own credential refresh.
            if reads.visible(for: requested.access)?.accounts.isEmpty != false {
                let entries = try await OCIntegrationAuth(api: api, directory: requested.access.directory).providers()
                guard !Task.isCancelled, requested == read else { return nil }
                let allowed = entries.contains { $0.claudeMeterCredentialID == requested.access.credential }
                preview.verify(allowed, requested: requested, current: read)
                guard allowed else {
                    reads.finish([], requested: requested, current: read)
                    return OCClaudeMeterLayout(plan: nil, now: .now)
                }
            }
            // The host refreshes its meters. This reads the latest snapshot without asking it to sign in or probe again.
            let limits = try await OCUsageLimitsClient(api: api).limits(directory: requested.access.directory, fresh: false)
            guard !Task.isCancelled, requested == read else { return nil }
            let plan = limits?.plans.first { $0.id == "claude-agent" }
            reads.finish(plan?.accounts ?? [], plan: plan, requested: requested, current: read)
            return OCClaudeMeterLayout(plan: plan, now: .now)
        } catch {
            reads.finish(nil, requested: requested, current: read)
            return nil
        }
    }
}

struct OCClaudeAccountRenameForm: View {
    @State var name: String
    let close: @MainActor () -> Void
    let refresh: @MainActor () async throws -> String
    let save: @MainActor (String) async throws -> Void

    @Environment(\.duetPalette) private var palette
    @FocusState private var editing: Bool
    @State private var progress: LocalizedStringKey?
    @State private var issue: String?
    @State private var currentName: String?
    @State private var recovery = Recovery.edit

    private enum Recovery { case edit, refresh, done }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Rename Claude account").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("This changes its name, not the account your chats use.")
                    .font(.subheadline).foregroundStyle(palette.muted)
                TextField("Name", text: $name).ocField()
                    .focused($editing).submitLabel(.done).onSubmit(submit)
                    .disabled(progress != nil || recovery == .done)
                    .accessibilityIdentifier("opencode.claude.rename.name")
                if let currentName {
                    Text(verbatim: currentName).font(.subheadline).foregroundStyle(palette.muted)
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(palette.warn)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .ignore).accessibilityLabel(issue)
                        .accessibilityIdentifier("opencode.claude.rename.error")
                }
                HStack {
                    if recovery != .done { Button("Cancel", role: .cancel) { close() }.disabled(progress != nil) }
                    Spacer(minLength: 8)
                    if let progress {
                        ProgressView(progress).controlSize(.small)
                    } else if recovery == .done {
                        Button("Done") { close() }.ocProminent()
                    } else if recovery == .refresh {
                        Button("Refresh", action: refreshSettings).ocProminent()
                            .accessibilityIdentifier("opencode.claude.rename.refresh")
                    } else {
                        Button("Save", action: submit).ocProminent()
                            .disabled(OCClaudeAccountNames.validName(name) == nil)
                            .accessibilityIdentifier("opencode.claude.rename.save")
                    }
                }
                .controlSize(.large)
            }
            .padding(24).frame(maxWidth: 460).frame(maxWidth: .infinity)
        }
        .background(palette.background)
        .foregroundStyle(palette.ink)
        .interactiveDismissDisabled(progress != nil)
        .task { editing = true }
        #if os(macOS)
        .frame(minWidth: 365, minHeight: 230, idealHeight: 290)
        #endif
    }

    private func submit() {
        guard progress == nil, recovery == .edit, let title = OCClaudeAccountNames.validName(name) else { return }
        editing = false
        currentName = nil
        issue = nil
        progress = "Saving name…"
        Task {
            defer { progress = nil }
            do {
                try await save(title)
                close()
            } catch {
                if error is OCFileSaveUnconfirmed {
                    recovery = .done
                    announce(String(localized: "OpenCode couldn’t confirm the new name. Check the account before trying again."))
                } else if error is OCConfigurationPending {
                    recovery = .done
                    announce(String(localized: "The account name was saved, but the model picker hasn’t confirmed the new titles. If they don’t appear, use Reload server settings in Settings → Server."))
                } else {
                    if (error as? OCError)?.status == 409 { recovery = .refresh }
                    announce(OCServerSelection.explain(error))
                }
            }
        }
    }

    private func refreshSettings() {
        guard progress == nil, recovery == .refresh else { return }
        editing = false
        progress = "Refreshing settings…"
        Task {
            defer { progress = nil }
            do {
                let name = try await refresh()
                currentName = String(localized: "\(name) Review your draft before saving again.")
                recovery = .edit
                issue = nil
            } catch {
                announce(OCServerSelection.explain(error))
            }
        }
    }

    private func announce(_ message: String) {
        issue = message
        AccessibilityNotification.Announcement(message).post()
    }
}

struct OCClaudeProviderNotes: View {
    let showsProjectsHelp: Bool
    let hasConnection: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsProjectsHelp {
                Note(title: "How to choose by project", text: "Open the project’s settings. Under Models, tap Coordinator and pick a Claude model with the account name in parentheses. If you chose a model in the chat itself, change it there. Other agents can have their own models. A model tied to one account won’t switch to the other at a limit.")
            }
            Note(title: "About this provider", text: hasConnection
                 ? "Claude Agent uses the models available in Claude Code on the computer running OpenCode. The connection menu manages the sign-in for all accounts."
                 : "Claude Agent uses the models available in Claude Code on the computer running OpenCode.")
        }
    }

    private struct Note: View {
        let title: LocalizedStringKey
        let text: LocalizedStringKey
        @Environment(\.duetPalette) private var palette
        @State private var expanded = false

        var body: some View {
            Button { expanded.toggle() } label: {
                HStack(spacing: 12) {
                    Text(title).font(.body.weight(.medium)).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                        .font(.footnote.weight(.semibold)).foregroundStyle(palette.muted).accessibilityHidden(true)
                }
                .padding(.horizontal, 3).frame(minHeight: 50).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            if expanded {
                Text(text).font(.subheadline).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 3).padding(.bottom, 14)
            }
            Divider().overlay(palette.border)
        }
    }
}
