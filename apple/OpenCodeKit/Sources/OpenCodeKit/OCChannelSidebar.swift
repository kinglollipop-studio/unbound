import SwiftUI

/// Finger-sized rows on iPhone and iPad, pointer-sized rows on the Mac.
private enum SidebarSize {
    #if os(macOS)
    static let name = Font.system(size: 14), note = Font.system(size: 12), title = Font.system(size: 12.5)
    static let row: CGFloat = 28, notedRow: CGFloat = 38, titleRow: CGFloat = 28
    static let column: CGFloat = 23, glyph: CGFloat = 19, side: CGFloat = 8, inset: CGFloat = 10, lift: CGFloat = 2
    static let gap: CGFloat = 10, corner: CGFloat = 8, titleGap: CGFloat = 6, step: CGFloat = 23, places: CGFloat = 42
    #else
    static let name = Font.body, note = Font.footnote, title = Font.subheadline
    static let row: CGFloat = 44, notedRow: CGFloat = 48, titleRow: CGFloat = 44
    static let column: CGFloat = 28, glyph: CGFloat = 23, side: CGFloat = 12, inset: CGFloat = 12, lift: CGFloat = 3
    static let gap: CGFloat = 12, corner: CGFloat = 13, titleGap: CGFloat = 2, step: CGFloat = 24, places: CGFloat = 52
    #endif
}

struct OCChannelSidebar: View {
    @Environment(\.ocWindowRoom) private var room
    let app: OpenCodeApplication
    @Bindable var workspace: OCWorkspace
    /// Without the bar under the conversation, the sidebar leads to Artifacts and Computer.
    let showsPlaces: Bool
    let openedTask: () -> Void
    let close: () -> Void
    let choose: (OCSession, _ openingSettings: Bool) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .body) private var scaled: CGFloat = 1
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    #else
    /// The window's buttons sit in this strip. A full-screen window has none.
    @State private var titleBar: CGFloat = 0
    #endif
    @State private var showSearch = false
    @State private var query = ""
    // The iPhone drawer is rebuilt each time it opens, so a folded section is remembered.
    @AppStorage("unbound.sidebar.showsProjects") private var showProjects = true
    @State private var showOthers = false
    @State private var projectCatalog: ProjectCatalog?
    @State private var browseProjects = false
    @State private var createAfterBrowsing = false
    @State private var changing = false
    /// The order the owner just chose, until the server has it.
    @State private var arranging: [String]?
    @State private var problem: String?
    @State private var editing: OCSession?
    @State private var archiving: OCSession?
    @State private var renaming: OCSession?
    @FocusState private var searching: Bool

    private enum RowGroup: Hashable, Sendable { case channels, projects }

    private struct ProjectCatalog {
        let scope: UUID
        let ids: Set<String>
    }

    private struct InventoryRequest: Equatable {
        let scope: UUID
        let isOnline: Bool
        let projects: Set<String>
    }

    private var selectedFill: Color { scheme == .dark ? .white.opacity(0.18) : .black.opacity(0.08) }
    private var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Icons follow the text size until they would crowd the names.
    private var scale: CGFloat { min(scaled, 1.6) }
    private var fold: Animation? { reduceMotion ? nil : .snappy(duration: 0.2) }
    private var selectedID: String? { workspace.showArchived ? workspace.activeID : workspace.selectedChannelID }

    var body: some View {
        let snapshot = workspace.sidebarSessions
        let groups = OCSidebarSections(snapshot ?? [], search: searchTerm)
        let rows = OCSidebarOrder.show(groups.channels, as: arranging)
        let projects = rows.filter(isProject)
        let channels = rows.filter { !isProject($0) }
        let browsing = snapshot != nil && searchTerm.isEmpty && !workspace.showArchived
        let canReorder = browsing && workspace.isOnline && arranging == nil && rows.contains(where: OCSidebarOrder.canArrange)
        let channelOrder = canReorder ? channels : []
        let underMain = browsing && groups.primary != nil
        let searchesTasks = snapshot != nil && !searchTerm.isEmpty && !workspace.showArchived
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if workspace.showArchived {
                    actionRow("Back to channels", icon: "chevron.backward") { showArchive(false) }
                }
                if let primary = groups.primary {
                    row(primary, main: true)
                }
                if !channels.isEmpty {
                    if !underMain { heading("Channels") }
                    ForEach(channels) { row($0, nested: underMain, reorderIn: channelOrder) }
                        .reorderable(collectionID: RowGroup.channels)
                }
                if !projects.isEmpty || browsing {
                    projectSection(projects, canReorder: canReorder)
                }
                if !groups.others.isEmpty {
                    sectionTitle("Other chats", icon: "tray", total: groups.others.count, rows: groups.others, expanded: $showOthers)
                    if showOthers || !searchTerm.isEmpty { ForEach(groups.others) { row($0, nested: true) } }
                }
                let tasks = searchesTasks ? (workspace.taskDirectory?.sidebarMatches(searchTerm) ?? []) : []
                let archivedTasks = workspace.showArchived ? groups.archivedTasks : []
                let taskSearchIssue = searchesTasks ? workspace.taskIssue : nil
                if !tasks.isEmpty || !archivedTasks.isEmpty {
                    heading("Tasks")
                    ForEach(tasks) { taskRow($0) }
                    ForEach(archivedTasks) { row($0) }
                }
                if snapshot == nil {
                    if workspace.error == nil { ProgressView().padding(SidebarSize.inset) }
                } else if let taskSearchIssue {
                    Label(taskSearchIssue, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(palette.warn).padding(SidebarSize.inset)
                } else if groups.primary == nil && groups.channels.isEmpty && groups.others.isEmpty
                            && tasks.isEmpty && archivedTasks.isEmpty && !workspace.checking {
                    Text(!searchTerm.isEmpty ? "No matching conversations" :
                            workspace.showArchived ? "No archived conversations" : "No channels yet")
                        .font(.callout).foregroundStyle(palette.muted).padding(SidebarSize.inset)
                }
                if !workspace.showArchived, snapshot != nil {
                    actionRow("Archived", icon: "archivebox") { showArchive(true) }
                        .accessibilityIdentifier("sidebar.archive.row")
                        .padding(.top, SidebarSize.titleGap)
                }
            }
            .padding(.horizontal, SidebarSize.side).padding(.bottom, 12)
            // Held and moved, a row goes where it is dropped. Held still, it shows its menu.
            .reorderContainer(for: OCSession.self, in: RowGroup.self, isEnabled: canReorder) { change in
                let section = change.destination.collectionID == .projects ? projects : channels
                guard let id = change.sources.first, section.contains(where: { $0.id == id }) else { return }
                if case .before(let next) = change.destination.position { move(id, before: next, in: section) }
                else { move(id, before: nil, in: section) }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .scrollBounceBehavior(.basedOnSize)
        .refreshable {
            async let catalog: Void = readProjects()
            await workspace.refreshSidebar()
            await catalog
        }
        .onChange(of: groups.others.first { $0.id == selectedID }?.id, initial: true) { _, key in
            if key != nil { showOthers = true }
        }
        // A channel opened from somewhere else shows where it lives. A section folded over the open one stays folded.
        .onChange(of: selectedID) { _, key in
            if projects.contains(where: { $0.id == key }) { showProjects = true }
        }
        // The list runs under the buttons and fades there, like the chat's header and message box.
        .safeAreaBar(edge: .top, spacing: 0) { topBar }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            if showsBottomBar { bottomBar }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        // Writing in the conversation must not lift the bar at the bottom.
        .ignoresSafeArea(.keyboard, edges: showSearch ? [] : .bottom)
        .foregroundStyle(palette.ink)
        // Names stop growing before they break inside a word in this narrow list.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        #if os(macOS)
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { titleBar = $0 }
        #endif
        .background {
            // One owner of the shortcut, whichever header is showing.
            Button("Search channels and tasks") { if showSearch { closeSearch() } else { openSearch() } }
                .keyboardShortcut("k", modifiers: .command)
                .buttonStyle(.plain).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
        .background(palette.sidebar.ignoresSafeArea())
        .onChange(of: workspace.showArchived) { previous, current in
            query = Self.searchAfterArchiveChange(query, from: previous, to: current)
        }
        .task(id: InventoryRequest(scope: workspace.api.scopeID, isOnline: workspace.isOnline,
                                   projects: Set(workspace.sessions.filter(\.isSidebarRoot).compactMap(\.projectID)))) {
            if workspace.isOnline { await readProjects() }
        }
        .sheet(isPresented: $browseProjects, onDismiss: {
            if createAfterBrowsing {
                createAfterBrowsing = false
                app.newProject()
            }
        }) { projectBrowser.modifier(OCDemoMarked()).environment(\.ocDemoMarked, false) }
        .sheet(item:$editing) { session in
            NavigationStack {
                OCEditChannelDesign(workspace: workspace, session: session, isSheet: true)
            }
            #if os(macOS)
            .frame(minWidth:460,minHeight:480)
            #endif
        }
        .ocRename($renaming, in: workspace) { problem = $0 }
    }

    @ViewBuilder private var topBar: some View {
        Group {
            if showSearch { searchField } else { controls }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.sidebar.opacity(0.65)
            .mask(LinearGradient(colors: [.black, .black, .clear], startPoint: .top, endPoint: .bottom))
            .allowsHitTesting(false))
    }

    private var showsBottomBar: Bool {
        problem != nil || workspace.error != nil || (showsPlaces && !showSearch && !workspace.showArchived)
    }

    @ViewBuilder private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = problem ?? workspace.error {
                Button {
                    problem = nil
                    Task { await workspace.refresh() }
                } label: {
                    Label(error, systemImage: "arrow.clockwise").font(.footnote).foregroundStyle(palette.warn)
                }
                .padding(14).buttonStyle(.plain)
            }
            if showsPlaces && !showSearch && !workspace.showArchived { places }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            VStack(spacing: 0) {
                LinearGradient(colors: [palette.sidebar.opacity(0), palette.sidebar], startPoint: .top, endPoint: .bottom)
                    .frame(height: 28)
                palette.sidebar
            }
            .padding(.top, -20)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var controls: some View {
        #if os(macOS)
        HStack(spacing: 0) {
            Button(action: close) { toolbarIcon("sidebar.left") }
                .help("Hide sidebar").accessibilityLabel("Hide sidebar").accessibilityIdentifier("sidebar.close")
            Spacer(minLength: 0)
            searchButton.help("Search")
            newMenu.help("New")
            listMenu
        }
        .buttonStyle(.plain)
        .padding(.leading, titleBar > 0 ? 78 : SidebarSize.side).padding(.trailing, SidebarSize.side)
        .frame(height: max(titleBar, 28)).padding(.top, titleBar > 0 ? 0 : 8).padding(.bottom, 10)
        #else
        if widthClass == .compact {
            HStack(spacing: 0) {
                listMenu
                searchButton
                newMenu
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.horizontal, 16).padding(.top, 5).padding(.bottom, 12)
        } else {
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    searchButton
                    newMenu
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .capsule)
                listMenu
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .padding(.horizontal, SidebarSize.side).padding(.top, 5).padding(.bottom, 12)
        }
        #endif
    }

    private var searchButton: some View {
        Button(action: openSearch) { toolbarIcon("magnifyingglass") }
            .accessibilityLabel("Search channels and tasks").accessibilityIdentifier("sidebar.search")
    }

    private var newMenu: some View {
        Menu {
            Button("New channel", systemImage: "number") { app.present(.newChannel) }
                .accessibilityIdentifier("sidebar.new.channel")
            Button("New project", systemImage: "folder") { app.newProject() }
                .accessibilityIdentifier("sidebar.new.project")
        } label: { toolbarIcon("plus") }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("New channel or project").accessibilityIdentifier("sidebar.new")
    }

    private var listMenu: some View {
        #if os(iOS)
        Menu {
            sidebarMenuItems
        } label: { toolbarIcon("line.3.horizontal", round: true) }
            primaryAction: { close() }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Hide sidebar")
            .accessibilityHint("Touch and hold for Settings, Servers and Archived")
            .accessibilityIdentifier("sidebar.close")
        #else
        Menu {
            sidebarMenuItems
        } label: { toolbarIcon("line.3.horizontal", round: true) }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Sidebar menu, \(app.server.name)")
            .accessibilityIdentifier("sidebar.menu")
        #endif
    }

    @ViewBuilder private var sidebarMenuItems: some View {
        Button("Settings", systemImage: "gearshape") { app.settings() }
            .accessibilityIdentifier("sidebar.account")
        Button("Servers", systemImage: "server.rack") { app.present(.server) }
        Divider()
        Button(workspace.showArchived ? "Show channels" : "Archived",
               systemImage: workspace.showArchived ? "arrow.uturn.backward" : "archivebox") {
            showArchive(!workspace.showArchived)
        }
        .accessibilityIdentifier("sidebar.archive")
    }

    private func toolbarIcon(_ symbol: String, round: Bool = false) -> some View {
        #if os(macOS)
        return Image(systemName: symbol).font(.system(size: 14, weight: .medium)).foregroundStyle(palette.muted)
            .frame(width: 32, height: 28).contentShape(Rectangle())
        #else
        let phone = widthClass == .compact
        return Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(palette.ink)
            .ocIconSize().frame(width: phone ? 54 : round ? 44 : 52, height: phone ? 46 : 44).contentShape(Rectangle())
        #endif
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(palette.muted).accessibilityHidden(true)
                TextField("Search channels and tasks", text: $query,
                          prompt: Text("Search channels and tasks").foregroundStyle(palette.muted))
                    .focused($searching).textFieldStyle(.plain)
                    .accessibilityIdentifier("sidebar.filter")
                if !query.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(palette.muted)
                        .frame(minWidth: SidebarSize.titleRow, minHeight: SidebarSize.titleRow).contentShape(Rectangle())
                }
            }
            .padding(.leading, SidebarSize.inset + 3).padding(.trailing, query.isEmpty ? SidebarSize.inset + 3 : 0)
            #if os(macOS)
            .frame(minHeight: 30)
            .background(palette.surface, in: Capsule())
            .overlay { Capsule().strokeBorder(palette.border, lineWidth: 0.75) }
            #else
            .frame(minHeight: 46)
            .glassEffect(.regular, in: .capsule)
            #endif
            Button("Cancel", action: closeSearch)
                .buttonStyle(.plain).frame(minHeight: SidebarSize.titleRow).contentShape(Rectangle())
                .accessibilityIdentifier("sidebar.search.cancel")
        }
        #if os(macOS)
        // Below the window's buttons, so the field keeps the full width.
        .padding(.horizontal, SidebarSize.side).padding(.top, titleBar + 6).padding(.bottom, 10)
        #else
        .padding(.horizontal, 16).padding(.top, 5).padding(.bottom, 12)
        #endif
        .ocOnEscape { if query.isEmpty { closeSearch() } else { query = "" } }
        .onAppear { searching = true }
    }

    private func openSearch() { showSearch = true }

    nonisolated static func searchAfterArchiveChange(_ query: String, from previous: Bool, to current: Bool) -> String {
        previous == current ? query : ""
    }

    private func closeSearch() {
        showSearch = false
        searching = false
        query = ""
    }

    private func taskRow(_ task: OCTaskRecord) -> some View {
        Button {
            open(task)
            closeSearch()
        } label: {
            rowLabel(task.title, selected: workspace.activeID == task.id,
                     note: RowNote(text: task.channel.sidebarTitle + ", " + found(task), urgent: task.status == .needsYou)) {
                if task.status == .working {
                    WorkingRing(size: 17 * scale)
                } else {
                    Image(systemName: task.status == .done ? "checkmark" : task.status.symbol)
                        .font(.system(size: 15 * scale, weight: .medium)).foregroundStyle(palette.muted)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("sidebar.task." + task.id)
    }

    /// "working", "needs input" or "finished yesterday".
    private func found(_ task: OCTaskRecord) -> String {
        if task.status == .done, let date = task.resolvedAt {
            return String(localized: "finished \(date.formatted(.relative(presentation: .named)))")
        }
        return task.status.displayTitle(for: task.session).localizedLowercase
    }

    private func open(_ task: OCTaskRecord) {
        app.releaseReaderChat(in: room)
        workspace.openTask(task, fromBoard: false)
        app.uncoverChat(in: room)
        openedTask()
        if app.tab != .tasks { app.tab = .chat }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(SidebarSize.title).foregroundStyle(palette.muted)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, SidebarSize.inset)
            .frame(minHeight: SidebarSize.titleRow).padding(.top, SidebarSize.titleGap)
    }

    private func waiting(in rows: [OCSession]) -> Int {
        rows.reduce(0) { $0 + workspace.attentionCount(for: $1) }
    }

    /// Pulse on a live request, not because this sidebar was opened or the transcript was read.
    private func arrivals(in rows: [OCSession]) -> Set<String> {
        guard workspace.isOnline else { return [] }
        let channels = Set(rows.filter { $0.archivedAt == nil }.map(\.id))
        return Set(workspace.requestOwners.compactMap { id, hint in
            if channels.contains(hint.sessionID) { return id }
            guard let owner = workspace.taskDirectory?.channel(for: hint.sessionID) else { return nil }
            return channels.contains(owner.id) ? id : nil
        })
    }

    private func sectionTitle(_ title: String, icon: String, total: Int? = nil, rows: [OCSession], expanded: Binding<Bool>) -> some View {
        let searching = !searchTerm.isEmpty
        let open = expanded.wrappedValue || searching
        let count = waiting(in: rows)
        let marked = !open && count > 0
        return Button { withAnimation(fold) { expanded.wrappedValue.toggle() } } label: {
            HStack(spacing: SidebarSize.gap) {
                Image(systemName: icon).font(.system(size: (SidebarSize.glyph - 4) * scale)).foregroundStyle(palette.muted)
                    .frame(width: SidebarSize.column * scale).accessibilityHidden(true)
                Text(title).font(SidebarSize.name.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.6)
                Spacer(minLength: 4)
                HStack(spacing: 0) {
                    OCSidebarNeedsYou(shown: marked, arrivals: arrivals(in: rows))
                    if let total {
                        Text(total, format: .number).monospacedDigit().foregroundStyle(palette.muted)
                            .padding(.leading, marked ? SidebarSize.gap : 0)
                    }
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
                        .rotationEffect(.degrees(open ? 0 : -90)).accessibilityHidden(true)
                        .padding(.leading, marked || total != nil ? SidebarSize.gap : 0)
                }
            }
            .font(SidebarSize.title)
            .padding(.horizontal, SidebarSize.inset).frame(minHeight: SidebarSize.titleRow).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(searching)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue([open ? "Expanded" : "Collapsed", !open && count > 0 ? OCNeed.count(count) : ""]
            .filter { !$0.isEmpty }.joined(separator: ", "))
        .padding(.top, SidebarSize.titleGap)
    }

    @ViewBuilder
    private func projectSection(_ projects: [OCSession], canReorder: Bool) -> some View {
        sectionTitle("Projects", icon: "folder", rows: projects, expanded: $showProjects)
            .accessibilityIdentifier("sidebar.projects")
        if showProjects || !searchTerm.isEmpty {
            // A channel moved here must not keep its old row and menu.
            let order = canReorder ? projects : []
            ForEach(projects) { row($0, project: true, nested: true, reorderIn: order).id("project." + $0.id) }
                .reorderable(collectionID: RowGroup.projects)
            if searchTerm.isEmpty && !workspace.showArchived {
                actionRow("All projects", icon: "ellipsis", nested: true) { browseProjects = true }
                    .accessibilityIdentifier("sidebar.all-projects")
                actionRow("New project", icon: "plus") { app.newProject() }
                    .accessibilityIdentifier("sidebar.new-project")
            }
        }
    }

    /// Artifacts and Computer, side by side while both names fit.
    private var places: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { destination(.make); destination(.sessions) }
            VStack(spacing: 0) { destination(.make); destination(.sessions) }
        }
        .padding(.horizontal, SidebarSize.side).padding(.vertical, 4)
        .frame(minHeight: SidebarSize.places)
        .overlay(alignment: .top) { Rectangle().fill(palette.border).frame(height: 0.65) }
    }

    private func destination(_ tab: DuetTab) -> some View {
        let current = app.tab == tab
        return Button {
            workspace.saveDrafts()
            app.chooseTab(tab)
        } label: {
            HStack(spacing: 9) {
                // The same symbols as the bar under the conversation.
                DuetDockGlyph(tab: tab, selected: false)
                    .font(.system(size: 19)).scaleEffect(scale * SidebarSize.glyph / 25)
                    .frame(width: SidebarSize.glyph * scale).accessibilityHidden(true)
                Text(tab.title).font(SidebarSize.name).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: SidebarSize.row)
            .background(current ? selectedFill : .clear, in: RoundedRectangle(cornerRadius: SidebarSize.corner, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
        .accessibilityIdentifier("sidebar." + tab.rawValue)
    }

    private func actionRow(_ title: String, icon: String, nested: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            rowLabel(title, plain: true, quiet: true, nested: nested) {
                Image(systemName: icon).font(.system(size: (SidebarSize.glyph - 5) * scale)).foregroundStyle(palette.muted)
            }
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private func row(_ item: OCSession, main: Bool = false, project: Bool = false, nested: Bool = false,
                                  reorderIn section: [OCSession] = []) -> some View {
        let style = item.appearance
        // With rows of their own, Artifacts and Computer take the mark from the channel.
        let selected = (!app.tab.isSidebarPlace || !showsPlaces) && selectedID == item.id
        let status = OCSidebarAttention(count: workspace.attentionCount(for: item), unread: workspace.hasUnreadWork(in: item))
        let working = workspace.active.contains(item.id) || hasCurrentTasks(item)
        if item.isSidebarChannel, canMove(item, main: main) {
            OCSidebarPinArrival { landing, didPin in
                channelButton(item, main: main, project: project, nested: nested, section: section, style: style,
                              selected: selected, status: status, working: working, landing: landing, didPin: didPin)
            }
        } else {
            // Pinning an Other chat still moves it into the sidebar. There is
            // no existing project/channel row in that section for the pin to land on.
            channelButton(item, main: main, project: project, nested: nested, section: section, style: style,
                          selected: selected, status: status, working: working, landing: nil, didPin: nil)
        }
    }

    private func channelButton(_ item: OCSession, main: Bool, project: Bool, nested: Bool, section: [OCSession],
                               style: OCSidebarPresentation, selected: Bool, status: OCSidebarAttention, working: Bool,
                               landing: Int?, didPin: (() -> Void)?) -> some View {
        Button { choose(item, false) } label: {
            rowLabel(item.sidebarTitle, nested: nested, selected: selected, pinned: style.pinned,
                     pinLanding: landing,
                     status: status, arrivals: arrivals(in: [item]), active: working) {
                icon(for: item, main: main, tile: project)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim:item.sidebarTitle))
        .accessibilityValue([style.pinned ? "Pinned" : "", status.accessibilityValue(working: working)]
            .filter { !$0.isEmpty }.joined(separator:", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(main ? "sidebar.everything" : "session." + item.id)
        .onAppear { workspace.watchRootUnread(item) }
        #if os(iOS)
        // A lifted row keeps the rounded shape that it has when it is selected. Without a fill, its shadow would show through.
        .background(palette.sidebar, in: RoundedRectangle(cornerRadius: SidebarSize.corner, style: .continuous))
        .contentShape([.contextMenuPreview, .dragPreview], RoundedRectangle(cornerRadius: SidebarSize.corner, style: .continuous))
        #endif
        .contextMenu { rowMenu(item, main: main, project: project, unread: status.unread, didPin: didPin) }
        .accessibilityActions { orderActions(for: item, in: section) }
        // On the row, so the question points at what it is about.
        .confirmationDialog("Archive conversation?", isPresented: Binding(
            get: { archiving?.id == item.id }, set: { if !$0 { archiving = nil } }
        ), titleVisibility: .visible) {
            Button("Archive") { setArchived(true, for: item) }
        } message: {
            Text("\(item.sidebarTitle) moves to Archived. You can restore it from Archived at the bottom of the sidebar.")
        }
    }

    private func canMove(_ item: OCSession, main: Bool) -> Bool {
        !main && item.isSidebarRoot && item.archivedAt == nil
    }

    @ViewBuilder private func orderActions(for item: OCSession, in section: [OCSession]) -> some View {
        if OCSidebarOrder.neighbor(of: item, by: -1, in: section) != nil {
            Button("Move up") { step(item.id, by: -1) }
        }
        if OCSidebarOrder.neighbor(of: item, by: 1, in: section) != nil {
            Button("Move down") { step(item.id, by: 1) }
        }
    }

    private func step(_ id: String, by offset: Int) {
        let rows = OCSidebarSections(workspace.sidebarSessions ?? []).channels
        guard let item = rows.first(where: { $0.id == id }) else { return }
        let project = isProject(item)
        let section = rows.filter { isProject($0) == project }
        guard let neighbor = OCSidebarOrder.neighbor(of: item, by: offset, in: section) else { return }
        let next: String? = offset < 0 ? neighbor.id : section.drop(while: { $0.id != neighbor.id }).dropFirst().first?.id
        move(id, before: next, in: section)
    }

    private func move(_ id: String, before next: String?, in section: [OCSession]) {
        guard workspace.isOnline, arranging == nil, searchTerm.isEmpty, !workspace.showArchived else { return }
        let rows = OCSidebarOrder.moving(id, before: next, in: section)
        let orders = OCSidebarOrder.changes(rows, moved: id)
        guard !orders.isEmpty else { return }
        arranging = rows.map(\.id)
        Task {
            defer { arranging = nil }
            do { try await workspace.arrange(orders) }
            catch { problem = OCServerSelection.explain(error) }
        }
    }

    private func canMarkRead(_ item: OCSession, main: Bool, unread: Bool) -> Bool {
        workspace.canMarkChannelRead(item, main: main)
    }

    private func canMarkUnread(_ item: OCSession, main: Bool, unread: Bool) -> Bool {
        !canMarkRead(item, main: main, unread: unread) && workspace.isOnline && item.archivedAt == nil && !workspace.isNew(item)
    }

    private func pinButton(_ item: OCSession, didPin: (() -> Void)?) -> some View {
        let style = item.appearance
        return Button(style.pinned ? "Unpin" : "Pin to top", systemImage: style.pinned ? "pin.slash" : "pin") {
            let choice = style.togglingPin(among: workspace.sessions.map(\.appearance))
            saveStyle(choice, for: item, didPin: choice.pinned ? didPin : nil)
        }.disabled(changing)
    }

    private func readButton(_ item: OCSession) -> some View {
        Button("Mark as read", systemImage: "envelope.open") {
            Task {
                do { try await workspace.markChannelRead(item) }
                catch { problem = OCServerSelection.explain(error) }
            }
        }
    }

    private func unreadButton(_ item: OCSession) -> some View {
        Button("Mark as unread", systemImage: "envelope.badge") {
            let write = workspace.markUnread(item)
            Task {
                do { try await write.value }
                catch { problem = OCServerSelection.explain(error) }
            }
        }
    }

    @ViewBuilder
    private func icon(for item: OCSession, main: Bool = false, tile: Bool) -> some View {
        let style = item.appearance
        if tile {
            ChannelBadge(icon: style.icon, color: style.color, size: SidebarSize.column * scale)
        } else {
            ChannelListGlyph(icon: main ? "square.3.layers.3d" : style.icon, color: main ? "orange" : style.color,
                             size: SidebarSize.glyph * scale)
        }
    }

    @ViewBuilder
    private func rowMenu(_ item: OCSession, main: Bool, project: Bool, unread: Bool, didPin: (() -> Void)?) -> some View {
        let style = item.appearance
        let movable = canMove(item, main: main)
        let readable = canMarkRead(item, main: main, unread: unread)
        let markable = canMarkUnread(item, main: main, unread: unread)
        if movable { pinButton(item, didPin: didPin) }
        #if os(iOS)
        if OCCompanionFeatures.included, !workspace.api.isDemo, project, workspace.isOnline, OCHomeWidgets.shared.enabled, OCHomeWidgets.mayOpen(item) {
            let chosen = OCHomeWidgets.shared.favoriteID(in: workspace.profile) == item.id
            Button(chosen ? "Remove from Launcher widget" : "Choose for Launcher widget", systemImage: "widget.small") {
                OCHomeWidgets.shared.choose(item, in: workspace)
            }
        }
        #endif
        if readable { readButton(item) }
        if markable { unreadButton(item) }
        if !main && item.archivedAt == nil {
            if movable || readable || markable { Divider() }
            Button("Rename", systemImage: "pencil") { renaming = item }.disabled(changing)
        }
        if movable {
            Button("Name and icon",systemImage:"paintpalette") { editing = item }
            Button(project ? "Move to Channels" : "Move to Projects",
                   systemImage: project ? "number" : "folder") {
                var change = style
                change.project = !project
                saveStyle(change, for: item)
            }.disabled(changing)
        }
        if readable || markable || (!main && item.archivedAt == nil) { Divider() }
        Button(item.settingsTitle, systemImage: "slider.horizontal.3") {
            choose(item, true)
        }
        if !main {
            Divider()
            if item.archivedAt == nil {
                Button("Archive",systemImage:"archivebox",role:.destructive) { archiving = item }.disabled(changing)
            } else {
                Button("Restore",systemImage:"arrow.uturn.backward") {
                    setArchived(false,for:item)
                }.disabled(changing)
            }
        }
    }

    /// The second line of a task found by search. Channels and projects show their names only.
    private struct RowNote {
        let text: String
        var urgent = false
    }

    /// A task under this channel waits for an answer or is at work.
    private func hasCurrentTasks(_ channel: OCSession) -> Bool {
        workspace.taskDirectory?.tasks.contains {
            $0.channel.id == channel.id && $0.id != channel.id && ($0.status == .needsYou || $0.status == .working)
        } ?? false
    }

    private func rowLabel<Icon: View>(
        _ title: String, plain: Bool = false, quiet: Bool = false, nested: Bool = false, selected: Bool = false, note: RowNote? = nil,
        pinned: Bool = false, pinLanding: Int? = nil, status: OCSidebarAttention = .init(count: 0, unread: false),
        arrivals: Set<String> = [], active: Bool = false, @ViewBuilder icon: () -> Icon
    ) -> some View {
        HStack(spacing: 0) {
            icon().frame(width: SidebarSize.column * scale)
                .padding(.trailing, SidebarSize.gap).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 0) {
                    Text(verbatim: title)
                        .font(plain ? SidebarSize.name : SidebarSize.name.weight(.semibold))
                        .foregroundStyle(quiet ? palette.muted : palette.ink)
                        .lineLimit(size.isAccessibilitySize ? nil : size >= .xxLarge ? 2 : 1)
                        .fixedSize(horizontal: false, vertical: true)
                    if pinned || pinLanding != nil {
                        OCSidebarPinGlyph(pinned: pinned, landing: pinLanding)
                            .padding(.leading, pinned ? 6 : 0)
                    }
                }
                if let note {
                    Text(verbatim: note.text).font(SidebarSize.note)
                        .foregroundStyle(note.urgent ? palette.needsYouInk : palette.muted)
                        .lineLimit(size.isAccessibilitySize ? 2 : 1)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            if status.unread {
                Circle().fill(palette.attentionDot).frame(width: 8, height: 8)
                    .padding(.horizontal, 6).padding(.leading, SidebarSize.gap).accessibilityHidden(true)
            } else if active && !status.showsDiamond {
                WorkingRing(size: 15).padding(.horizontal, 2).padding(.leading, SidebarSize.gap)
            }
            OCSidebarNeedsYou(shown: status.showsDiamond, arrivals: arrivals)
                .padding(.leading, status.showsDiamond ? SidebarSize.gap : 0)
        }
        .padding(.leading, nested ? SidebarSize.step : 0)
        .padding(.horizontal, SidebarSize.inset).padding(.vertical, SidebarSize.lift)
        .frame(minHeight: note == nil ? SidebarSize.row : SidebarSize.notedRow)
        .background(alignment: .leading) {
            if nested && !plain {
                Branch().stroke(palette.ink.opacity(0.24), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                    .frame(width: SidebarSize.step / 2)
                    .padding(.leading, SidebarSize.inset + SidebarSize.column / 2 - 1)
                    .accessibilityHidden(true)
            }
        }
        .background(selected ? selectedFill : .clear, in: RoundedRectangle(cornerRadius: SidebarSize.corner, style: .continuous))
        .contentShape(Rectangle())
    }

    private var projectBrowser: some View {
        let projects = OCSidebarSections.projects(in: workspace.sidebarSessions ?? [], catalog: projectIDs)
        return NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if projects.isEmpty {
                        ContentUnavailableView("No projects yet", systemImage: "folder")
                    }
                    ForEach(projects) { item in
                        let status = OCSidebarAttention(count: workspace.attentionCount(for: item), unread: workspace.hasUnreadWork(in: item))
                        Button {
                            browseProjects = false
                            choose(item, false)
                        } label: {
                            rowLabel(item.sidebarTitle, selected: selectedID == item.id,
                                     pinned: item.appearance.pinned, status: status,
                                     arrivals: arrivals(in: [item])) { icon(for: item, tile: true) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: item.sidebarTitle))
                        .accessibilityValue(status.accessibilityValue(working: false))
                        .accessibilityIdentifier("sidebar.project." + item.id)
                        .onAppear { workspace.watchRootUnread(item) }
                    }
                }
                .padding(.horizontal, SidebarSize.side).padding(.vertical, 10)
                .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
            .background(palette.background)
            .navigationTitle("All projects")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { browseProjects = false }
                }
                ToolbarItem(placement: .cancellationAction) {
                    // Escape closes the sheet rather than starting a new project.
                    Button("New project", systemImage: "plus") {
                        createAfterBrowsing = true
                        browseProjects = false
                    }
                    .keyboardShortcut(nil)
                }
            }
            .ocOnEscape { browseProjects = false }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 350)
        #endif
    }

    private func saveStyle(_ style: OCSidebarPresentation, for session: OCSession, didPin: (() -> Void)? = nil) {
        guard !changing else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let confirm: ((OCSession) -> Void)? = didPin.map { land in
                    { if $0.appearance.pinned { land() } }
                }
                try await workspace.style(session, as: style, confirmed: confirm)
                if style.project == true { showProjects = true }
            }
            catch { self.problem = OCServerSelection.explain(error) }
        }
    }

    private var projectIDs: Set<String> {
        projectCatalog.flatMap { $0.scope == workspace.api.scopeID ? $0.ids : nil } ?? []
    }

    private func isProject(_ session: OCSession) -> Bool {
        session.belongsInProjects(catalog: projectIDs)
    }

    private func readProjects() async {
        let api = workspace.api
        guard let response = try? await api.get("/api/project"),
              !Task.isCancelled, case .array(let projects) = response else { return }
        // OpenCode also assigns a project ID to an ordinary directory.
        // A native repository or an explicit project name identifies this section.
        let ids = projects.compactMap { project -> String? in
            let name = project["name"].string?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard project["vcs"].string?.isEmpty == false || name?.isEmpty == false else { return nil }
            return project["id"].string
        }
        projectCatalog = ProjectCatalog(scope: api.scopeID, ids: Set(ids))
        workspace.catalogs.sidebarProjectIDs = Set(ids)
    }

    private func setArchived(_ value:Bool, for session:OCSession) {
        guard !changing else { return }
        changing = true
        Task {
            defer { changing = false }
            do {
                let fresh = try await workspace.client.session(session.id)
                guard fresh.directory == session.directory, !fresh.appearance.primary,
                      fresh.archivedAt == session.archivedAt else {
                    throw OCError("This conversation changed. Refresh to see the latest version.")
                }
                try await workspace.update(fresh,fields:["archived":.bool(value)])
            } catch { problem = OCServerSelection.explain(error) }
        }
    }

    private func showArchive(_ value: Bool) {
        workspace.showArchived = value
        Task { await workspace.refresh() }
    }
}

/// The line from the row above to one that belongs under it.
private struct Branch: Shape {
    func path(in rect: CGRect) -> Path {
        let bend = min(9, rect.width)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY - 13))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY - bend))
        path.addQuadCurve(to: CGPoint(x: rect.minX + bend, y: rect.midY), control: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// An open ring that turns while something works.
private struct WorkingRing: View {
    let size: CGFloat
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if reduceMotion {
                Circle().trim(from: 0, to: 0.75)
                    .stroke(palette.muted, style: StrokeStyle(lineWidth: size * 0.125, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                OCTurningArc(fraction: 0.75, tint: palette.muted, lineWidth: size * 0.125, period: 1.4)
            }
        }
        .frame(width: size * 0.85, height: size * 0.85)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
