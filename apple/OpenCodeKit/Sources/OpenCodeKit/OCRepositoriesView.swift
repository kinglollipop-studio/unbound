import SwiftUI

/// One plain line: an icon, a title, and what it's set to.
private struct OCRepositoryLine<Trailing: View>: View {
    let title: String
    var detail: String?
    var value: String?
    let icon: String
    var opens = false
    var destructive = false
    var progress: Double?
    var bookClose: ContinuousClock.Instant?
    @ViewBuilder var trailing: Trailing
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric private var iconWidth = 24

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let bookClose { OCRepositoryClosingBook(icon: icon, at: bookClose).id(bookClose) }
                else { Image(systemName: icon).foregroundStyle(destructive ? Color.red : palette.ink) }
            }
            .font(.body).frame(width: iconWidth).accessibilityHidden(true)
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 3))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).foregroundStyle(destructive ? Color.red : palette.ink)
                    if let detail { Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted) }
                    if let progress { ProgressView(value: progress).tint(palette.ok).padding(.top, 5).accessibilityHidden(true) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let value { Text(verbatim: value).font(.callout).foregroundStyle(palette.muted) }
            }
            .multilineTextAlignment(.leading)
            trailing
            if opens {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(palette.faint).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

extension OCRepositoryLine where Trailing == EmptyView {
    init(title: String, detail: String? = nil, value: String? = nil, icon: String, opens: Bool = false,
         destructive: Bool = false, progress: Double? = nil, bookClose: ContinuousClock.Instant? = nil) {
        self.init(title: title, detail: detail, value: value, icon: icon, opens: opens, destructive: destructive,
                  progress: progress, bookClose: bookClose) { EmptyView() }
    }
}

private struct OCRepositoryClosingBook: View {
    let icon: String
    @State private var mark: OCQuietMark
    @Environment(\.duetPalette) private var palette

    init(icon: String, at time: ContinuousClock.Instant) {
        self.icon = icon
        _mark = State(initialValue: OCQuietMark(at: time))
    }

    var body: some View {
        Image(systemName: icon).foregroundStyle(palette.ink)
            .ocQuietIcon(mark) { layer, environment in
                OCRepositoryCopyMark.draw(in: layer, ink: palette.ink.resolve(in: environment).cgColor,
                                          paper: palette.surface.resolve(in: environment).cgColor)
            }
    }
}

/// White rows on the page's own background, with an optional heading and note.
private struct OCRepositoryGroup<Content: View>: View {
    var title: String?
    var note: String?
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title {
                Text(verbatim: title).font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                    .padding(.leading, 14).accessibilityAddTraits(.isHeader)
            }
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        if row.id != rows.first?.id { Divider().padding(.leading, 50) }
                        row
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .duetCard(cornerRadius: 18)
            if let note {
                Text(verbatim: note).font(.footnote).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 14)
            }
        }
    }
}

private struct OCRepositoryPage<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.duetPalette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) { content }
                .frame(maxWidth: 650).padding(.horizontal, 18).padding(.vertical, 14).frame(maxWidth: .infinity)
        }
        .background(palette.background)
        .navigationTitle(title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

private struct OCRepositoryIssue: View {
    let text: String
    @Environment(\.duetPalette) private var palette
    var body: some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.circle") }
            .font(.callout).foregroundStyle(palette.warn).fixedSize(horizontal: false, vertical: true)
    }
}

struct OCRepositoryBack: ViewModifier {
    @Binding var busy: Bool
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(busy)
            // Keep Escape on this page while a request is pending.
            .ocOnEscape { Self.leave(unless: busy) { dismiss() } }
    }

    static func leave(unless busy: Bool, perform: () -> Void) {
        if !busy { perform() }
    }
}

extension OCRepository {
    var ownerLine: String { isPrivate ? String(localized: "\(owner), private") : owner }
}

/// Keeps copies current while the page is in front. A page that opens another one stops, so each needs its own.
private struct OCRepositoryUpdates: ViewModifier {
    let project: OCProjectRepositories?
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        let watching = phase == .active && project?.isUnsettled == true
        content.task(id: watching) {
            while watching {
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                await project?.refreshCopies(onlyChecking: true)
            }
        }
    }
}

// MARK: - A project's repositories

struct OCRepositories: View {
    let api: OCAPI
    let directory: String
    let home: String

    // Plain values, so SwiftUI can tell that nothing changed. The list makes its model as it is
    // built, which never compares equal, and redraws itself and the page it opened without end.
    var body: some View {
        OCRepositoryList(api: api, directory: directory, home: home)
            .id(Scope(server: api.scopeID, directory: directory, home: home))
    }

    private struct Scope: Hashable {
        let server: UUID
        let directory: String
        let home: String
    }
}

private struct OCRepositoryList: View {
    @State private var project: OCProjectRepositories
    @State private var adding = false
    @State private var signingIn = false
    @State private var showingRepository = false
    @State private var copyVisibility = CopyVisibility()
    @Environment(\.scenePhase) private var phase
    @Environment(\.duetPalette) private var palette

    private final class CopyVisibility {
        var visible = false
        var covered = false
        var active = false
        var exposed: Bool { visible && !covered && active }
    }

    init(api: OCAPI, directory: String, home: String) {
        _project = State(initialValue: OCProjectRepositories(api: api, directory: directory, home: home))
    }

    var body: some View {
        OCRepositoryPage(title: String(localized: "Repositories")) {
            if let issue = project.issue ?? project.copyStatusIssue ?? project.accountIssue { OCRepositoryIssue(text: issue) }
            OCRepositoryGroup(note: String(localized: """
            Every chat in this project knows about these repositories. Each coding task gets its own copy, \
            so tasks don’t get in each other’s way.
            """)) {
                ForEach(project.rows) { row in
                    OCPageLink {
                        OCRepositoryDetail(project: project, id: row.id)
                            .onAppear { showingRepository = true }
                            .onDisappear { showingRepository = false }
                    } label: { line(row) }
                        .buttonStyle(.plain).accessibilityIdentifier("repositories.row.\(row.id)")
                }
                Button { adding = true } label: { OCRepositoryLine(title: String(localized: "Add repository"), icon: "plus") }
                    .buttonStyle(.plain).disabled(!project.loaded).accessibilityIdentifier("repositories.add")
            }
            OCRepositoryGroup(title: "GitHub", note: String(localized: "This GitHub sign-in is shared by projects on this server.")) { account }
        }
        .onAppear {
            copyVisibility.visible = true
            project.showsCopyFinishing = { [weak visibility = copyVisibility] in visibility?.exposed == true }
        }
        .onChange(of: adding || signingIn || showingRepository, initial: true) { _, covered in copyVisibility.covered = covered }
        .onChange(of: phase, initial: true) { _, phase in copyVisibility.active = phase == .active }
        .refreshable { await reload() }
        .ocProjectDoneToolbar(disabled: project.saving)
        .task(id: phase) { if phase == .active { await reload() } }
        .modifier(OCRepositoryUpdates(project: project))
        .onDisappear {
            copyVisibility.visible = false
            OCProjectRepositories.Revisions.shared.note(server: project.api.scopeID, directory: project.directory)
        }
        .ocHoldsLayout(while: adding || signingIn)
        .sheet(isPresented: $adding, onDismiss: { pickerDismissed() }) {
            OCRepositoryPicker(github: project.github, chosen: Set(project.rows.map(\.id)),
                               accountChanged: { project.replaceAccount($0) },
                               retryCopies: { await project.copyAdded($0) }) { try await project.add($0) }
        }
        .sheet(isPresented: $signingIn) {
            NavigationStack {
                OCGitHubSignIn(github: project.github) {
                    signingIn = false
                    refreshChangedAccount()
                }
            }
            .modifier(OCRepositorySheetSize())
        }
    }

    private func pickerDismissed() {
        Task { await project.checkAccountIfUnknown() }
    }

    private func reload() async {
        async let list: Void = project.load()
        async let account: Void = project.checkAccount()
        _ = await (list, account)
    }

    private func refreshChangedAccount() {
        project.replaceAccount(nil)
        Task { await project.checkAccount() }
    }

    private func line(_ row: OCProjectRepositories.Row) -> some View {
        let repository = row.repository
        var detail = repository.owner, value = repository.branch, progress: Double?
        switch row.copy {
        case .checking, .ready: break
        case .copying(let done):
            value = nil
            progress = done
            detail = done.map { String(localized: "Copying to the server, \($0.formatted(.percent.precision(.fractionLength(0))))") }
                ?? String(localized: "Copying to the server")
        case .missing(let reason):
            value = nil
            detail = reason ?? String(localized: "Not on the server yet")
        }
        let mark = phase == .active && !adding && !signingIn && !showingRepository ? row.copyFinishedAt : nil
        return OCRepositoryLine(title: repository.name, detail: detail, value: value, icon: "book.closed",
                                opens: true, progress: progress, bookClose: mark)
    }

    @ViewBuilder private var account: some View {
        let title = String(localized: "Account")
        switch project.account {
        case .signedIn(let name):
            OCPageLink { OCGitHubAccount(github: project.github, name: name, signedOut: refreshChangedAccount) } label: {
                OCRepositoryLine(title: title, value: name, icon: "person", opens: true)
            }
            .buttonStyle(.plain)
        case .signedOut:
            Button { signingIn = true } label: {
                OCRepositoryLine(title: title, value: String(localized: "Sign in"), icon: "person", opens: true)
            }
            .buttonStyle(.plain).accessibilityIdentifier("repositories.sign-in")
        case .unavailable:
            OCRepositoryLine(title: title, detail: OCGitHub.missingTool,
                             icon: "person")
        case nil:
            if project.accountIssue == nil {
                OCRepositoryLine(title: title, value: String(localized: "Checking…"), icon: "person")
            } else {
                Button { Task { await project.checkAccount() } } label: {
                    OCRepositoryLine(title: title, value: String(localized: "Try again"), icon: "person")
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct OCRepositoryDetail: View {
    let project: OCProjectRepositories
    let id: String
    @State private var issue: String?
    @State private var removing = false
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    private var row: OCProjectRepositories.Row? { project.rows.first { $0.id == id } }

    var body: some View {
        OCRepositoryPage(title: row?.repository.name ?? String(localized: "Repository")) {
            if let issue { OCRepositoryIssue(text: issue) }
            if let copyStatusIssue = project.copyStatusIssue { OCRepositoryIssue(text: copyStatusIssue) }
            if let row {
                status(row)
                if let page = row.repository.page {
                    OCRepositoryGroup {
                        Button { openURL(page) } label: { OCRepositoryLine(title: String(localized: "Open on GitHub"), icon: "safari") }
                            .buttonStyle(.plain).accessibilityAddTraits(.isLink)
                    }
                }
                OCRepositoryGroup(note: String(localized: """
                Nothing is deleted on GitHub. The server keeps its copy, so work in progress is safe.
                """)) {
                    Button(role: .destructive) { removing = true } label: {
                        OCRepositoryLine(title: String(localized: "Remove repository"), icon: "minus.circle", destructive: true)
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("repository.remove")
                }
            }
        }
        .disabled(busy)
        .modifier(OCRepositoryBack(busy: $busy))
        .modifier(OCRepositoryUpdates(project: project))
        .confirmationDialog("Remove this repository?", isPresented: $removing, titleVisibility: .visible) {
            Button("Remove", role: .destructive, action: remove)
        }
    }

    @ViewBuilder private func status(_ row: OCProjectRepositories.Row) -> some View {
        switch row.copy {
        case .checking:
            if project.copyStatusIssue == nil { ProgressView().frame(maxWidth: .infinity) }
        case .ready(let updated):
            OCRepositoryGroup(note: String(localized: "Tasks fetch the latest version from GitHub before they start.")) {
                OCPageLink { OCRepositoryBranches(project: project, id: row.id) } label: {
                    OCRepositoryLine(title: String(localized: "Start new work from"),
                                     value: row.repository.branch ?? String(localized: "Default branch"),
                                     icon: "arrow.triangle.branch", opens: true)
                }
                .buttonStyle(.plain).accessibilityIdentifier("repository.branch")
                if let updated {
                    OCRepositoryLine(title: String(localized: "Updated from GitHub"),
                                     value: updated.formatted(.relative(presentation: .numeric)), icon: "arrow.clockwise")
                }
            }
        case .copying(let done):
            let current = project.copyStatusIssue == nil
            if current || done != nil {
                OCRepositoryGroup(note: current ? String(localized: "You can leave this page. The copy continues on the server.") : nil) {
                    OCRepositoryLine(title: current ? String(localized: "Copying to the server") : String(localized: "Last known copy progress"),
                                     value: done?.formatted(.percent.precision(.fractionLength(0))),
                                     icon: "arrow.down.circle", progress: current ? done : nil)
                }
            }
        case .missing(let reason):
            OCRepositoryIssue(text: reason ?? String(localized: "This repository isn’t on the server yet."))
            OCRepositoryGroup {
                Button { act { await project.copy(row) } } label: {
                    OCRepositoryLine(title: String(localized: "Copy to the server"), icon: "arrow.down.circle")
                }
                .buttonStyle(.plain).accessibilityIdentifier("repository.copy")
            }
        }
    }

    private func remove() {
        guard let row else { return }
        act {
            try await project.remove(row)
            dismiss()
        }
    }

    private func act(_ work: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do { try await work() } catch { issue = OCServerSelection.explain(error) }
        }
    }
}

private struct OCRepositoryBranches: View {
    let project: OCProjectRepositories
    let id: String
    @State private var branches: [String]?
    @State private var issue: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette

    private var row: OCProjectRepositories.Row? { project.rows.first { $0.id == id } }

    var body: some View {
        OCRepositoryPage(title: String(localized: "Start new work from")) {
            if let issue { OCRepositoryIssue(text: issue) }
            if let row {
                if let branches {
                    if branches.isEmpty {
                        Text("This repository has no branches.").foregroundStyle(palette.muted)
                    } else {
                        OCRepositoryGroup {
                            ForEach(branches, id: \.self) { branch in
                                let chosen = branch == row.repository.branch
                                Button { choose(branch) } label: {
                                    OCRepositoryLine(title: branch, icon: "arrow.triangle.branch") {
                                        if chosen { Image(systemName: "checkmark").foregroundStyle(palette.accentInk) }
                                    }
                                }
                                .buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
                            }
                        }
                    }
                } else if issue == nil { ProgressView().frame(maxWidth: .infinity) }
            }
        }
        .disabled(saving)
        .modifier(OCRepositoryBack(busy: $saving))
        .task {
            guard let row else { return }
            do { branches = try await project.branches(of: row) } catch {
                if !Task.isCancelled { issue = OCServerSelection.explain(error) }
            }
        }
    }

    private func choose(_ branch: String) {
        guard !saving, let row else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await project.startWork(on: branch, in: row)
                dismiss()
            } catch { issue = OCServerSelection.explain(error) }
        }
    }
}

struct OCGitHubAccount: View {
    let github: OCGitHub
    let name: String
    let signedOut: () -> Void
    @State private var asking = false
    @State private var busy = false
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        OCRepositoryPage(title: "GitHub") {
            if let issue { OCRepositoryIssue(text: issue) }
            OCRepositoryGroup(note: String(localized: """
            The sign-in stays on this server. Agents there use it to copy repositories, push branches and open pull requests.
            """)) {
                OCRepositoryLine(title: String(localized: "Signed in as"), value: name, icon: "person")
                Button(role: .destructive) { asking = true } label: {
                    OCRepositoryLine(title: String(localized: "Sign out"), icon: "rectangle.portrait.and.arrow.right", destructive: true)
                }
                .buttonStyle(.plain)
            }
        }
        .disabled(busy)
        .modifier(OCRepositoryBack(busy: $busy))
        .confirmationDialog("Sign out of GitHub on this server?", isPresented: $asking, titleVisibility: .visible) {
            Button("Sign out", role: .destructive, action: signOut)
        } message: {
            Text("Every project on this server loses access until you sign in again. Copies already there stay.")
        }
    }

    private func signOut() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await github.signOut(name)
                signedOut()
                dismiss()
            } catch { issue = OCServerSelection.explain(error) }
        }
    }
}

// MARK: - Choosing repositories

struct OCRepositorySheetSize: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.frame(minWidth: 460, idealWidth: 520, minHeight: 520, idealHeight: 620)
        #else
        content
        #endif
    }
}

struct OCRepositoryPicker: View {
    let github: OCGitHub
    /// Already in the project.
    let chosen: Set<String>
    var accountChanged: ((OCGitHub.Account?) -> Void)?
    var retryCopies: (([OCRepository]) async -> Bool)?
    let add: ([OCRepository]) async throws -> Bool

    @State private var selection = Selection()
    @State private var search = Search()
    @State private var loading = false
    @State private var saved = false
    @State private var issue: String?
    @State private var busy = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette

    struct Selection {
        private(set) var account: OCGitHub.Account?
        var all: [OCRepository]?
        var linked: [OCRepository] = []
        var picked: [OCRepository] = []

        var canAdd: Bool {
            guard case .signedIn = account, !picked.isEmpty else { return false }
            return all != nil || picked.allSatisfy { candidate in linked.contains { $0.id == candidate.id } }
        }

        mutating func use(_ current: OCGitHub.Account?) -> Bool {
            guard account != current else { return false }
            account = current
            all = nil
            linked = []
            picked = []
            return true
        }
    }

    struct Search {
        var text = "" {
            didSet { if text != oldValue { revision += 1 } }
        }
        private(set) var revision = 0

        mutating func clear(afterLookupAt submitted: Int) {
            if revision == submitted { text = "" }
        }
    }

    var body: some View {
        NavigationStack {
            if selection.account == .signedOut {
                OCGitHubSignIn(github: github) { useAccount(nil) }
            } else if saved, let retryCopies {
                OCRepositoryPage(title: String(localized: "Repositories added")) {
                    OCRepositoryIssue(text: issue ?? String(localized: "Some copies couldn’t start."))
                    Button(busy ? "Checking…" : "Copy again") {
                        work {
                            guard try await confirmAccount() else { return }
                            if await retryCopies(selection.picked) { dismiss() }
                        }
                    }
                    .buttonStyle(.bordered).disabled(busy)
                }
                .toolbar {
                    OCFinishToolbarItem {
                        Button("Done") { dismiss() }.ocCancelKey { if !busy { dismiss() } }.disabled(busy)
                    }
                }
            } else { list }
        }
        .interactiveDismissDisabled(busy)
        .modifier(OCRepositorySheetSize())
    }

    nonisolated static func matching(_ search: String, linked: [OCRepository], all: [OCRepository]) -> [OCRepository] {
        let linkedIDs = Set(linked.map(\.id))
        let everything = linked + all.filter { !linkedIDs.contains($0.id) }
        let terms = search.split(whereSeparator: \.isWhitespace).map(String.init)
        let link = OCRepository(link: search)
        return everything.filter { row in
            link?.id == row.id || terms.allSatisfy { row.slug.localizedStandardContains($0) }
        }
    }

    /// A link or an owner/name that isn't in the list yet.
    private var typed: OCRepository? {
        guard let typed = OCRepository(link: search.text),
              !selection.linked.contains(where: { $0.id == typed.id }),
              selection.all?.contains(where: { $0.id == typed.id }) != true else { return nil }
        return typed
    }
    private var shown: [OCRepository] {
        Self.matching(search.text, linked: selection.linked, all: selection.all ?? [])
    }

    private var list: some View {
        let rows = shown
        let firstID = rows.first?.id
        let typed = self.typed
        let revision = search.revision
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                searchField
                if let issue {
                    OCRepositoryIssue(text: issue)
                }
                if selection.all == nil, !loading { Button("Try again") { Task { await load() } }.buttonStyle(.bordered).disabled(busy) }
                if let typed {
                    Button { find(typed, at: revision) } label: {
                        OCRepositoryLine(title: String(localized: "Find \(typed.slug)"), icon: "magnifyingglass").duetCard(cornerRadius: 18)
                    }
                    .buttonStyle(.plain).disabled(busy || loading)
                }
                if loading, rows.isEmpty {
                    ProgressView("Reading your repositories…").frame(maxWidth: .infinity).padding(.top, 30)
                } else if rows.isEmpty, typed == nil, selection.all != nil {
                    Text(search.text.isEmpty ? "This account has no repositories." : "No repositories match this search.")
                        .foregroundStyle(palette.muted).padding(.leading, 14)
                } else if !rows.isEmpty {
                    if search.text.isEmpty {
                        Text("Recently updated").font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                            .padding(.leading, 14).accessibilityAddTraits(.isHeader)
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { row in
                            if row.id != firstID { Divider().padding(.leading, 50) }
                            choice(row)
                        }
                    }
                    .duetCard(cornerRadius: 18)
                    Text("Copying starts right away. You can keep chatting while it runs.")
                        .font(.footnote).foregroundStyle(palette.muted).padding(.horizontal, 14)
                }
            }
            .frame(maxWidth: 650).padding(.horizontal, 18).padding(.vertical, 14).frame(maxWidth: .infinity)
        }
        .background(palette.background)
        .navigationTitle("Add repositories")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(busy) }
            ToolbarItem(placement: .confirmationAction) {
                if busy { ProgressView() }
                else {
                    Button(selection.picked.isEmpty ? "Add" : "Add \(selection.picked.count)", action: save)
                        .disabled(!selection.canAdd || loading).accessibilityIdentifier("repositories.confirm")
                }
            }
        }
        .task { if selection.all == nil { await load() } }
    }

    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.muted).accessibilityHidden(true)
            TextField("Search repositories", text: $search.text,
                      prompt: Text("Search or paste a GitHub link").foregroundStyle(palette.muted))
                .textFieldStyle(.plain).autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .onSubmit { if let typed { find(typed, at: search.revision) } }
                .accessibilityIdentifier("repositories.search")
            if !search.text.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { search.text = "" }
                    .labelStyle(.iconOnly)
                    #if os(iOS)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
                    #endif
                    .buttonStyle(.plain).foregroundStyle(palette.muted)
            }
        }
        #if os(iOS)
        .padding(.leading, 16).padding(.trailing, search.text.isEmpty ? 16 : 4)
        #else
        .padding(.horizontal, 16)
        #endif
        .frame(minHeight: 46)
        .background(palette.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
    }

    private func choice(_ row: OCRepository) -> some View {
        let there = chosen.contains(row.id)
        let on = there || selection.picked.contains { $0.id == row.id }
        return Button {
            if let index = selection.picked.firstIndex(where: { $0.id == row.id }) {
                selection.picked.remove(at: index)
            } else { selection.picked.append(row) }
        } label: {
            OCRepositoryLine(title: row.name, detail: there ? String(localized: "Already in this project") : row.ownerLine,
                             icon: "book.closed") {
                Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title2)
                    .foregroundStyle(on && !there ? palette.primaryButtonBackground : palette.faint).accessibilityHidden(true)
            }
        }
        .buttonStyle(.plain).disabled(there || busy)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("repositories.choice.\(row.id)")
    }

    private func useAccount(_ account: OCGitHub.Account?) {
        let previous = selection.account
        guard selection.use(account) else { return }
        if previous != nil { search = Search() }
        saved = false
        accountChanged?(account)
    }

    private func readAccount() async throws -> OCGitHub.Account {
        try Task.checkCancellation()
        let account = try await github.account()
        try Task.checkCancellation()
        useAccount(account)
        if account == .unavailable { throw OCError(OCGitHub.missingTool) }
        return account
    }

    private func confirmAccount() async throws -> Bool {
        let previous = selection.account
        return try await readAccount() == previous
    }

    private func load() async {
        guard !loading, !busy, selection.account != .signedOut else { return }
        issue = nil
        loading = true
        defer { loading = false }
        do {
            guard case .signedIn = try await readAccount() else { return }
            let found = try await github.repositories()
            if try await confirmAccount() { selection.all = found }
        }
        catch is OCGitHub.SignedOut { if !Task.isCancelled { useAccount(.signedOut) } }
        catch { if !Task.isCancelled { issue = OCServerSelection.explain(error) } }
    }

    private func find(_ wanted: OCRepository, at revision: Int) {
        work {
            guard try await confirmAccount() else { return }
            let found = try await github.repository(wanted)
            guard try await confirmAccount() else { return }
            // GitHub follows a renamed repository, so this can be one that is already here.
            if !selection.linked.contains(where: { $0.id == found.id }) { selection.linked.insert(found, at: 0) }
            if !chosen.contains(found.id), !selection.picked.contains(where: { $0.id == found.id }) { selection.picked.append(found) }
            search.clear(afterLookupAt: revision)
        }
    }

    private func save() {
        guard selection.canAdd else { return }
        work {
            guard try await confirmAccount() else { return }
            if try await add(selection.picked) { dismiss() } else { saved = true }
        }
    }

    private func work(_ action: @escaping () async throws -> Void) {
        guard !busy, !loading, selection.account != .signedOut else { return }
        let previous = selection.account
        busy = true
        issue = nil
        Task {
            do { try await action() }
            catch is OCGitHub.SignedOut { useAccount(.signedOut) }
            catch { issue = OCServerSelection.explain(error) }
            busy = false
            if selection.account != previous, selection.all == nil, issue == nil { await load() }
        }
    }
}

// MARK: - Signing in

struct OCGitHubSignIn: View {
    let github: OCGitHub
    let done: () -> Void

    private enum Step: Equatable { case starting, waiting(OCGitHub.Code), failed(String) }
    @State private var step = Step.starting
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.duetPalette) private var palette

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                switch step {
                case .starting: ProgressView("Asking GitHub for a code…").padding(.top, 60)
                case .waiting(let code): waiting(code)
                case .failed(let reason):
                    Text(verbatim: reason).multilineTextAlignment(.center).foregroundStyle(palette.ink).padding(.top, 40)
                    Button("Get a new code") { step = .starting; attempt += 1 }.ocProminent().controlSize(.large)
                }
            }
            .frame(maxWidth: 460).padding(20).frame(maxWidth: .infinity)
        }
        .background(palette.background)
        .navigationTitle("Sign in to GitHub")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        .task(id: attempt) { await signIn() }
    }

    private func waiting(_ code: OCGitHub.Code) -> some View {
        VStack(spacing: 22) {
            VStack(spacing: 8) {
                Text("Enter this code on GitHub").font(.title3.weight(.semibold)).foregroundStyle(palette.ink)
                    .accessibilityAddTraits(.isHeader)
                Text("It lets this server copy your repositories, push branches and open pull requests.")
                    .foregroundStyle(palette.muted)
            }
            HStack(spacing: 14) {
                Text(verbatim: code.value).font(.system(.title, design: .monospaced).weight(.semibold))
                    .foregroundStyle(palette.ink).minimumScaleFactor(0.6).lineLimit(1).textSelection(.enabled)
                    .speechSpellsOutCharacters()
                    .accessibilityIdentifier("github.code")
                OCCopyIconButton(text: code.value, height: 44)
                    .foregroundStyle(palette.ink).background(palette.subtle, in: Circle())
            }
            .padding(.vertical, 22).frame(maxWidth: .infinity).duetCard(cornerRadius: 18)
            Button {
                copyOCTranscriptText(code.value)
                openURL(OCGitHub.Code.page)
            } label: { Text("Copy code and open GitHub").frame(maxWidth: .infinity) }
                .ocProminent().controlSize(.large).accessibilityIdentifier("github.open")
            Text("Waiting for GitHub. This page continues by itself.").font(.subheadline).foregroundStyle(palette.muted)
            Text("You sign in once for this server. The sign-in stays on the server, where your agents can use it. It is never saved in a project.")
                .font(.footnote).foregroundStyle(palette.muted)
        }
        .multilineTextAlignment(.center)
    }

    private func signIn() async {
        var pending: (id: String, deadline: ContinuousClock.Instant)?
        do {
            let started = try await github.startSignIn()
            pending = (started.id, ContinuousClock.now + OCGitHub.codeLifetime)
            var text = "", cursor = 0, current = started
            var lost = 0
            while current.running {
                try await Task.sleep(for: .seconds(1))
                do {
                    // Opening the browser suspends this app, so one missed answer says nothing about the sign-in.
                    current = try await github.command.state(started.id)
                    let page = try await github.command.output(started.id, after: cursor)
                    text += page.text
                    cursor = page.cursor
                    lost = 0
                } catch let error as URLError where error.code != .cancelled && lost < 20 { lost += 1 }
                if let code = OCGitHub.code(in: text), step != .waiting(code) { step = .waiting(code) }
            }
            try Task.checkCancellation()
            guard current.exit == 0 else {
                step = .failed(current.exit == 127 ? OCGitHub.missingTool
                    : String(localized: "The sign-in didn’t finish. The code may have expired."))
                return
            }
            done()
        } catch {
            if let pending {
                let github = github
                Task { await github.stopSignIn(pending.id, until: pending.deadline) }
            }
            if !Task.isCancelled { step = .failed(OCServerSelection.explain(error)) }
        }
    }
}
