import Combine
import SwiftUI

struct OCArtifacts: View {
    @Environment(\.ocWindowRoom) private var room
    let workspace: OCWorkspace
    var app: OpenCodeApplication? = nil
    let directory: String
    var onOpenChannel: (() -> Void)? = nil
    let onOpenFiles: () -> Void
    @Binding var prompt: String
    @Binding var format: CreationFormat
    let ideaAction: OCThread.ArtifactIdeaAction
    let ideaDraftIssue: String?
    var draftIsUnreadable = false
    var onCreate: (@MainActor () -> Bool)? = nil

    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.scenePhase) private var phase
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.verticalSizeClass) private var heightClass
    private var short: Bool { heightClass == .compact }
    private var showsWorkspaceActions: Bool { widthClass == .regular && !short }
    #else
    private let short = false
    private let showsWorkspaceActions = true
    #endif
    @State private var result = OCArtifactLibrary.Result()
    @State private var fileDates: [OCArtifactItem.Source: Date] = [:]
    @State private var today = Date.now
    @State private var loadedScope: LoadedScope?
    /// The page is built again each time it opens, so its last finished lists are kept here for it to open on.
    private static var lastKnown = OCArtifactListCache<LoadedScope>()
    @State private var channelList = ChannelList()
    // Incremental rows can survive an interruption without replacing the completed listing.
    @State private var preview: (scope: LoadedScope, items: [OCArtifactItem])?
    @State private var reading = false
    @State private var loadID = UUID()
    @State private var reads = OCArtifactReadQueue()
    @State private var pins: Set<String> = []
    @State private var choice: Choice = .open
    @AppStorage("unbound.artifacts.order") private var order: Sort = .recent
    @State private var kind: OCArtifactKind?
    @AppStorage("unbound.artifacts.grid") private var grid = false
    @State private var searching = false
    @State private var query = ""
    @State private var showCreation = true
    #if os(macOS)
    /// The idea box is always in view on a Mac, so a second way to start only covers the list.
    private static let onMac = true
    #else
    private static let onMac = false
    #endif
    @State private var files: OCArtifactWorkspace?
    @State private var edit: OCArtifactEdit?
    @FocusState private var focus: Field?
    @Namespace private var top

    private enum Field { case search, prompt }
    /// What the list covers. It starts with the open channel each time the page opens.
    private enum Choice: Equatable { case open, all, channel(String) }
    private enum Sort: String, CaseIterable { case recent = "Recent", title = "Name" }

    init(workspace: OCWorkspace, app: OpenCodeApplication?, directory: String, onOpenChannel: (() -> Void)?,
         onOpenFiles: @escaping () -> Void, prompt: Binding<String>, format: Binding<CreationFormat>,
         ideaAction: OCThread.ArtifactIdeaAction, ideaDraftIssue: String?, draftIsUnreadable: Bool,
         onCreate: (@MainActor () -> Bool)?) {
        (self.workspace, self.app, self.directory, self.onOpenChannel) = (workspace, app, directory, onOpenChannel)
        (self.onOpenFiles, self._prompt, self._format) = (onOpenFiles, prompt, format)
        (self.ideaAction, self.ideaDraftIssue, self.draftIsUnreadable, self.onCreate) =
            (ideaAction, ideaDraftIssue, draftIsUnreadable, onCreate)
        let server = workspace.api.scopeID
        Self.lastKnown.prepare(server: server, using: { OCArtifactCopy.load(profile: workspace.profile) }) {
            LoadedScope(server: server, directory: $0)
        }
    }

    enum CreationFormat: String, CaseIterable, Identifiable, Codable, Sendable {
        case webPage = "Web page"
        case document = "Document"
        case presentation = "Presentation"
        case spreadsheet = "Spreadsheet"
        case design = "Design"
        case whiteboard = "Whiteboard"
        case motion = "Motion"
        case data = "Data"

        var id: Self { self }
        var symbol: String {
            switch self {
            case .webPage: "globe"
            case .document: "doc.text"
            case .presentation: "rectangle.on.rectangle"
            case .spreadsheet: "tablecells"
            case .design: "paintbrush"
            case .whiteboard: "square.on.square"
            case .motion: "play.rectangle"
            case .data: "curlybraces"
            }
        }

        /// What goes to the chat. How each type is made is up to the agent, which has its own guide for that.
        func request(_ idea: String) -> String {
            let name = switch self {
            case .webPage: "a web page"
            case .document: "a document"
            case .presentation: "a slide deck"
            case .spreadsheet: "a spreadsheet"
            case .design: "a design"
            case .whiteboard: "a whiteboard diagram"
            case .motion: "an animation"
            case .data: "a JSON data file"
            }
            return "Make \(name) as an artifact: \(idea)"
        }
    }

    private struct ReadKey: Hashable {
        let server: UUID
        let directory: String?
        let targets: [OCArtifactWorkspace]
        let activeOwners: Set<String>
        let foreground: Bool
        let online: Bool
        var targetDirectories: [String] { targets.map(\.directory) }
    }

    private struct LoadedScope: Equatable, Sendable {
        let server: UUID
        let directory: String?
        let targets: [String]
        let activeOwners: Set<String>

        init(_ key: ReadKey) {
            server = key.server
            directory = key.directory
            targets = key.targetDirectories.sorted()
            activeOwners = key.activeOwners
        }

        /// A list from before the app was closed. It covers this place, but not a set of channels that is known.
        init(server: UUID, directory: String?) {
            (self.server, self.directory) = (server, directory)
            (targets, activeOwners) = ([], [])
        }

        var place: OCArtifactListCache<Self>.Key { .init(server: server, directory: directory) }
    }

    /// The page asks for its channels many times in one pass, so they are worked out again only once something changed.
    @MainActor private final class ChannelList {
        private var last: (sessions: [OCSession], selected: OCSession?, directory: String, list: [OCArtifactWorkspace])?

        func callAsFunction(_ sessions: [OCSession], _ selected: OCSession?, _ directory: String) -> [OCArtifactWorkspace] {
            if let last, last.directory == directory, last.selected == selected, last.sessions == sessions { return last.list }
            let list = OCArtifactWorkspace.library(sessions: sessions, selected: selected, directory: directory)
            last = (sessions, selected, directory, list)
            return list
        }
    }

    private var library: OCArtifactLibrary { .init(api: workspace.api) }
    /// While a task is open, the page shows the channel the task belongs to.
    private var activeSelection: OCSession? {
        guard let selected = workspace.selected else { return nil }
        let channel = selected.isSidebarRoot ? selected : workspace.sessions.first { $0.id == workspace.selectedChannelID }
        guard let channel, channel.archivedAt == nil, channel.isSidebarRoot else { return nil }
        return channel
    }
    /// An open task can work in a folder of its own, but what it makes belongs to its channel.
    private var channelDirectory: String {
        guard let channel = activeSelection, channel.id != workspace.selected?.id else { return directory }
        return channel.directory ?? directory
    }
    private var hasOtherChannels: Bool { scopes.count > 1 }
    /// The open channel first, then the others for the channel menu.
    private var scopes: [OCArtifactWorkspace] {
        channelList(workspace.sessions, activeSelection, channelDirectory)
    }

    /// Nothing means every channel, which is also where Everything starts.
    private var selectedScope: OCArtifactWorkspace? {
        guard hasOtherChannels else { return scopes.first }
        switch choice {
        case .open: return activeSelection?.appearance.primary == true ? nil : scopes.first
        case .all: return nil
        case .channel(let directory): return scopes.first { $0.directory == directory }
        }
    }

    private var scopeTitle: String { selectedScope?.title ?? "All channels" }
    private var readKey: ReadKey {
        let selected = selectedScope
        let targets = selected.map { [$0] } ?? scopes
        let owners = workspace.sessions.lazy.filter { $0.isSidebarRoot && $0.archivedAt == nil }
        return .init(server: workspace.api.scopeID, directory: selected?.directory,
                     targets: targets, activeOwners: Set(owners.map(\.id)),
                     foreground: phase == .active, online: workspace.isOnline)
    }

    private var libraryWatch: LoadedScope? {
        guard phase == .active, workspace.isOnline, activeSelection != nil, files == nil,
              app?.coversChat(in: room) != true else { return nil }
        return LoadedScope(readKey)
    }

    private var pinPreferenceKey: String { "unbound.artifactPins." + workspace.profile }
    private var warmInk: Color { Color(duetHex: scheme == .dark ? 0xF3A488 : 0x963F26) }
    private var warmFill: Color { Color(duetHex: scheme == .dark ? 0x2B1911 : 0xF9EAE2) }
    private var warmPill: Color { Color(duetHex: scheme == .dark ? 0x4A2619 : 0xF2D5C7) }
    private var createFill: Color { Color(duetHex: scheme == .dark ? 0xC66343 : 0xA94F36) }

    private var canCreate: Bool {
        onCreate != nil && activeSelection != nil
            && (selectedScope == nil || selectedScope?.directory == channelDirectory)
    }

    private func visible(_ items: [OCArtifactItem]) -> [OCArtifactItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return workspace.availableArtifacts(items).filter { item in
            (kind == nil || kind == item.kind)
                && (term.isEmpty || [item.title, item.filename, item.kind.rawValue, item.workspace ?? ""]
                    .contains { $0.localizedStandardContains(term) })
        }.sorted { first, second in
            let firstPinned = pins.contains(first.pinID)
            let secondPinned = pins.contains(second.pinID)
            if firstPinned != secondPinned { return firstPinned }
            let firstDate = updated(first)
            let secondDate = updated(second)
            if order == .recent, firstDate != secondDate {
                return (firstDate ?? .distantPast) > (secondDate ?? .distantPast)
            }
            let compared = first.title.localizedStandardCompare(second.title)
            if compared != .orderedSame { return compared == .orderedAscending }
            if first.workspace != second.workspace { return (first.workspace ?? "") < (second.workspace ?? "") }
            return first.accessibilityID < second.accessibilityID
        }
    }

    private func updated(_ item: OCArtifactItem) -> Date? {
        let server = workspace.api.scopeID
        return item.updated ?? (loadedScope?.server == server ? fileDates[item.id] : nil) ??
            Self.lastKnown.entry(server: server, directory: selectedScope?.directory)?.dates[item.id]
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                if activeSelection == nil {
                    ContentUnavailableView("Select an active project", systemImage: "folder")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    libraryView(compact: geometry.size.width < 600)
                }
            }
            .background(palette.background)
            #if os(macOS)
            .modifier(OCMacPage(title: "Artifacts", heading: AnyView(heading(.leading))) {
                if let onOpenChannel { channelsButton(onOpenChannel) }
            } actions: {
                pageActions
                if let app { OCWorkspaceActions(app: app, workspace: workspace) }
            })
            #else
            .navigationTitle("Artifacts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) { heading(.center) }
                if let onOpenChannel {
                    ToolbarItem(placement: .topBarLeading) { channelsButton(onOpenChannel) }
                }
                ToolbarItemGroup(placement: .primaryAction) { pageActions }
                if showsWorkspaceActions, let app {
                    // These controls draw their own capsule, so keep them out of the toolbar's.
                    ToolbarItem(placement: .primaryAction) { OCWorkspaceActions(app: app, workspace: workspace) }
                        .sharedBackgroundVisibility(.hidden)
                }
            }
            #endif
        }
        .onAppear { restoreLastKnown() }
        .onChange(of: LoadedScope(readKey).place) { restoreLastKnown() }
        .onChange(of: workspace.isOnline) { _, online in
            if !online { restoreLastKnown() }
        }
        .task(id: readKey) { [key = readKey] in
            guard key == readKey, key.foreground, key.online, !Task.isCancelled else { return }
            await reads.run { await load(key) }
        }
        .task(id: libraryWatch) { [watch = libraryWatch] in
            guard let watch else { return }
            // Stock OpenCode 2.6.6 can change publications without sending an event.
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) }
                catch { return }
                let key = readKey
                guard libraryWatch == watch, LoadedScope(key) == watch else { return }
                if !reading { reads.request() }
            }
        }
        .onChange(of: directory) { resetSelection() }
        .onChange(of: workspace.api.scopeID) { resetSelection() }
        .onChange(of: activeSelection == nil) { _, unavailable in
            if unavailable { resetSelection() }
        }
        .onChange(of: readKey.targetDirectories) { _, targets in
            if let files, !targets.contains(files.directory) { self.files = nil }
        }
        .onChange(of: scopes) { _, current in
            if case .channel(let directory) = choice, !current.contains(where: { $0.directory == directory }) { resetSelection() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = .now }
        .onChange(of: phase) { _, next in if next == .active { today = .now } }
        .onChange(of: workspace.artifactRevision) { reads.request() }
        .onChange(of: workspace.active) { previous, current in
            if workspace.isOnline && !previous.isSubset(of: current) { reads.request() }
        }
        .onChange(of: pinPreferenceKey, initial: true) {
            pins = Set(UserDefaults.ocProfile(workspace.profile).stringArray(forKey: pinPreferenceKey) ?? [])
        }
        // The artifact that is open beside the list has a pin of its own.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
            let stored = Set(UserDefaults.ocProfile(workspace.profile).stringArray(forKey: pinPreferenceKey) ?? [])
            if pins != stored { pins = stored }
        }
        .sheet(item: $files) { place in
            OCFiles(api: workspace.api, directory: place.directory,
                    sessionID: channel(in: place.directory)?.id,
                    projectTitle: place.title)
        }
        .modifier(OCArtifactEditing(library: library, edit: $edit) { item, title in changed(item, title) })
        .ocHiddenInAppSwitcher()
    }

    /// Several channels can work in one folder, and each has files shared in its own chat. The open one comes first.
    private func channel(in directory: String) -> OCSession? {
        let channels = workspace.sessions.filter {
            $0.isSidebarChannel && !$0.appearance.primary && $0.archivedAt == nil && $0.directory == directory
        }
        return channels.first { $0.id == workspace.selectedChannelID } ?? channels.first
    }

    private func changed(_ item: OCArtifactItem, _ title: String?) {
        if title == nil {
            workspace.artifactsChanged(deleting: item)
            pins.remove(item.pinID)
            result.items.removeAll { $0.id == item.id }
            if let app, let current = app.windowPresentation(in: room)?.artifact?.item,
               current.id == OCOpened.artifact(item).id {
                app.closeArtifact(in: room)
            }
        }
        refreshArtifacts()
    }

    private func actions(_ item: OCArtifactItem) -> OCArtifactActions {
        OCArtifactActions(workspace: workspace, item: item, arrive: { app?.showPreparedConversation(in: room) })
    }

    private func open(_ item: OCArtifactItem) {
        focus = nil
        app?.open(.artifact(item), room: room, from: workspace.readerChat(in: room?.sceneID) ?? workspace.thread)
    }

    private func libraryView(compact: Bool) -> some View {
        let scope = LoadedScope(readKey)
        let previewItems = preview.flatMap { $0.scope == scope ? $0.items : nil }
        let loaded = loadedScope == scope && previewItems == nil
        let items = visible(previewItems ?? (loaded ? result.items : kept(for: scope)))
        let changed = !grid && !searching && kind == nil && order == .recent ? items.filter { item in
            updated(item).map { Calendar.autoupdatingCurrent.isDate($0, inSameDayAs: today) } == true
        } : []
        let recent = Set(changed.map(\.id))
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    Color.clear.frame(height: 0).id(top).accessibilityHidden(true)
                    if canCreate && showCreation && !searching {
                        creationCard(compact: compact).padding(.bottom, 17)
                    }
                    if !changed.isEmpty { changedToday(changed, compact: compact) }
                    Section {
                        libraryContent(items: items.filter { !recent.contains($0.id) }, hasChanged: !changed.isEmpty,
                                       loaded: loaded, hasPreview: previewItems != nil)
                    } header: {
                        VStack(spacing: 5) {
                            controls
                            if searching { searchField.padding(.bottom, 6) }
                        }
                        .background(palette.background)
                    }
                }
                .frame(maxWidth: 1_120)
                .padding(.horizontal, compact ? 15 : 16)
                .padding(.top, 7)
                .padding(.bottom, canCreate ? 76 : 16)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: searching) { _, _ in proxy.scrollTo(top, anchor: .top) }
            .overlay(alignment: .bottomTrailing) {
                if showsAddButton {
                    Button {
                        create()
                        proxy.scrollTo(top, anchor: .top)
                    } label: {
                        Image(systemName: "plus")
                            .font(.title2.weight(.medium))
                            .foregroundStyle(.white)
                            .ocIconSize().frame(width: 52, height: 52)
                            .background(createFill, in: Circle())
                            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, 16).padding(.bottom, 13)
                    .accessibilityLabel("New artifact")
                    .accessibilityIdentifier("artifacts.create")
                }
            }
            .refreshable { await refreshLibrary() }
        }
    }

    /// On a short screen the round button would sit on the list's own controls.
    private var showsAddButton: Bool {
        canCreate && focus == nil && !short && !(Self.onMac && showCreation && !searching)
    }

    private func create() {
        showCreation = true
        searching = false
        query = ""
        focus = .prompt
    }

    private func resetSelection() {
        choice = .open
        files = nil
    }

    private func refreshLibrary() async {
        guard workspace.isOnline else { return }
        OCDeckCovers.shared.refresh()
        await reads.requestAndWait()
    }

    private func refreshArtifacts() {
        reads.request()
        if workspace.isOnline { OCDeckCovers.shared.refresh() }
    }

    private func browseFiles() {
        if let place = selectedScope, place.directory != directory { files = place }
        else { onOpenFiles() }
    }

    private func pinBinding(_ item: OCArtifactItem) -> Binding<Bool> {
        Binding {
            pins.contains(item.pinID)
        } set: { pinned in
            let key = pinPreferenceKey
            var stored = Set(UserDefaults.ocProfile(workspace.profile).stringArray(forKey: key) ?? [])
            if pinned { stored.insert(item.pinID) } else { stored.remove(item.pinID) }
            UserDefaults.ocProfile(workspace.profile).set(stored.sorted(), forKey: key)
            pins = stored
        }
    }

    private func channelsButton(_ action: @escaping () -> Void) -> some View {
        Button("Show sidebar", systemImage: "line.3.horizontal", action: action)
            .accessibilityIdentifier("artifacts.channels")
    }

    private func creationCard(compact: Bool) -> some View {
        let idea = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(spacing: compact ? 10 : 15) {
            if !short && !textSize.isAccessibilitySize {
                OCArtifactIdeaIllustration(format: format)
                    .frame(width: 72, height: compact ? 68 : 87)
                    .foregroundStyle(warmInk)
                    .accessibilityHidden(true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { formatPicker; promptField; promptAction(idea) }
                VStack(alignment: .leading, spacing: 6) {
                    formatPicker
                    if ideaAction == .send {
                        HStack(spacing: 8) { promptField; promptAction(idea) }
                    } else {
                        promptField
                        promptAction(idea)
                    }
                }
            }
            .disabled(draftIsUnreadable)
            .padding(.horizontal, 6)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 20))
            .padding(.trailing, short || textSize.isAccessibilitySize ? 34 : 0)
            if draftIsUnreadable || !idea.isEmpty, let ideaDraftIssue {
                Text(ideaDraftIssue).font(.footnote).foregroundStyle(warmInk)
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, short ? 5 : compact ? 12 : 16)
        .padding(.bottom, 6)
        .background(warmFill, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(warmInk.opacity(0.14), lineWidth: 0.75))
        .overlay(alignment: .topTrailing) {
            Button {
                focus = nil
                showCreation = false
            } label: {
                Image(systemName: "xmark").font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.muted)
                    .ocIconSize().frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hide creation prompt")
            .accessibilityIdentifier("artifacts.create.hide")
        }
    }

    private var formatPicker: some View {
        Menu {
            Picker("Artifact type", selection: $format) {
                ForEach(CreationFormat.allCases) { format in
                    Label(format.rawValue, systemImage: format.symbol).tag(format)
                }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            Label(format.rawValue, systemImage: format.symbol)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .foregroundStyle(warmInk)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(warmPill, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .buttonStyle(.plain)
        .accessibilityIdentifier("artifacts.create.type")
    }

    private var promptField: some View {
        TextField("Describe your idea", text: $prompt)
            .textFieldStyle(.plain)
            .font(.callout)
            .foregroundStyle(palette.ink)
            .focused($focus, equals: .prompt)
            .frame(minWidth: 72, minHeight: 44)
            .accessibilityIdentifier("artifacts.create.prompt")
            .submitLabel(ideaAction == .send ? .send : .done)
            .onSubmit(stage)
    }

    private func promptAction(_ idea: String) -> some View {
        let blocked = idea.isEmpty || ideaDraftIssue != nil
        return Button(action: stage) {
            if ideaAction == .send {
                Image(systemName: "arrow.up")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(idea.isEmpty ? warmInk : .white)
                    .ocIconSize().frame(width: 28, height: 28)
                    .background(idea.isEmpty ? warmPill : createFill, in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            } else {
                Text("Add to chat draft")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(warmInk)
                    .padding(.horizontal, 9)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .disabled(blocked)
        .opacity(blocked ? 0.52 : 1)
        .accessibilityLabel(ideaAction == .send ? "Send" : "Add to chat draft")
        .accessibilityHint(ideaAction == .send ? "Asks for it in the open conversation." : "Opens Chat so you can send it.")
        .accessibilityIdentifier("artifacts.create.send")
    }

    private func stage() {
        guard canCreate, onCreate?() == true else { return }
        focus = nil
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                sortMenu
                kindMenu
                Spacer(minLength: 0)
                layoutControls
            }
            // One row, whatever the width: the two smaller choices share a button.
            HStack(spacing: 4) {
                Spacer(minLength: 0)
                filterMenu
                layoutControls
            }
        }
    }

    private var filterMenu: some View {
        Menu {
            Picker("Sort", selection: $order) {
                ForEach(Sort.allCases, id: \.self) { sort in Text(sort.rawValue).tag(sort) }
            }
            .pickerStyle(.inline)
            Picker("Type", selection: $kind) {
                Text("All types").tag(nil as OCArtifactKind?)
                ForEach(OCArtifactKind.allCases) { type in Text(type.rawValue).tag(Optional(type)) }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.body.weight(.medium))
                .foregroundStyle(kind == nil ? palette.muted : palette.accentInk)
                .ocIconSize().frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("Sort and filter")
        .accessibilityValue(order.rawValue + ", " + (kind?.rawValue ?? "All types"))
        .accessibilityIdentifier("artifacts.sort")
    }

    @ViewBuilder private var pageActions: some View {
        Button("Project files", systemImage: "folder", action: browseFiles)
            .accessibilityIdentifier("artifacts.files")
            .disabled(activeSelection == nil)
        Button("Refresh", systemImage: "arrow.clockwise", action: refreshArtifacts)
            .accessibilityIdentifier("artifacts.refresh")
            .disabled(activeSelection == nil)
    }

    /// The title with the channel it covers under it. A tap on either changes the channel.
    @ViewBuilder private func heading(_ alignment: HorizontalAlignment) -> some View {
        if activeSelection == nil || scopes.isEmpty {
            titleText
        } else if hasOtherChannels {
            Menu { channelChoices } label: {
                VStack(alignment: alignment, spacing: 1) {
                    titleText
                    HStack(spacing: 4) {
                        scopeName
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(palette.muted)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).menuIndicator(.hidden).labelStyle(.titleAndIcon)
            .accessibilityLabel("Artifacts, " + scopeTitle)
            .accessibilityHint("Choose a channel")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("artifacts.scope")
        } else {
            VStack(alignment: alignment, spacing: 1) {
                titleText
                scopeName.foregroundStyle(palette.muted)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var titleText: some View {
        Text("Artifacts").font(.headline).foregroundStyle(palette.ink).lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }

    private var scopeName: some View {
        HStack(spacing: 4) {
            if let style = selectedScope.flatMap(appearance), !style.primary {
                ChannelListGlyph(icon: style.icon, color: style.color, size: 13).accessibilityHidden(true)
            }
            Text(verbatim: scopeTitle).font(.caption).lineLimit(1)
        }
    }

    private func appearance(_ place: OCArtifactWorkspace) -> OCSidebarPresentation? {
        if place == scopes.first { return activeSelection?.appearance }
        return workspace.sessions.first {
            $0.isSidebarChannel && $0.archivedAt == nil && $0.directory == place.directory
        }?.appearance
    }

    private var channelChoices: some View {
        Picker("Channel", selection: Binding {
            selectedScope?.directory
        } set: { directory in
            choice = directory.map(Choice.channel) ?? .all
        }) {
            Text("All channels").tag(nil as String?)
            ForEach(scopes) { place in
                Text(verbatim: place.title).tag(Optional(place.directory))
            }
        }
        .pickerStyle(.inline).labelsHidden()
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort", selection: $order) {
                ForEach(Sort.allCases, id: \.self) { sort in Text(sort.rawValue).tag(sort) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: { filterLabel(order.rawValue) }
        .buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("Sort, " + order.rawValue)
        .accessibilityIdentifier("artifacts.sort")
    }

    private var kindMenu: some View {
        Menu {
            Picker("Type", selection: $kind) {
                Text("All types").tag(nil as OCArtifactKind?)
                ForEach(OCArtifactKind.allCases) { type in Text(type.rawValue).tag(Optional(type)) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: { filterLabel(kind?.rawValue ?? "All types") }
        .buttonStyle(.plain).menuIndicator(.hidden)
        .accessibilityLabel("Type, " + (kind?.rawValue ?? "All types"))
        .accessibilityIdentifier("artifacts.filter")
    }

    private func filterLabel(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title).lineLimit(1).font(.subheadline.weight(.semibold))
            Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(palette.muted)
        }
        .foregroundStyle(palette.ink)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var layoutControls: some View {
        HStack(spacing: 0) {
            Button {
                searching.toggle()
                focus = searching ? .search : nil
                if !searching { query = "" }
            } label: { control(searching ? "xmark" : "magnifyingglass") }
                .buttonStyle(.plain)
                .accessibilityLabel(searching ? "Close search" : "Search artifacts")
                .accessibilityIdentifier("artifacts.search")
            Button { grid.toggle() } label: { control(grid ? "list.bullet" : "square.grid.2x2") }
                .buttonStyle(.plain)
                .accessibilityLabel(grid ? "List view" : "Grid view")
                .accessibilityIdentifier("artifacts.layout")
            if short && canCreate && !showCreation {
                Button(action: create) { control("plus") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New artifact")
                    .accessibilityIdentifier("artifacts.create")
            }
        }
    }

    private func control(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.body.weight(.medium))
            .foregroundStyle(palette.muted)
            .ocIconSize().frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.muted).accessibilityHidden(true)
            TextField("Search artifacts", text: $query)
                .textFieldStyle(.plain)
                .focused($focus, equals: .search)
                .accessibilityIdentifier("artifacts.search.field")
        }
        .padding(.horizontal, 13).frame(minHeight: 44)
        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 15))
    }

    private func changedToday(_ items: [OCArtifactItem], compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("Changed today").font(.headline).foregroundStyle(palette.ink)
                Text(items.count, format: .number).font(.subheadline).foregroundStyle(palette.faint)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("artifacts.changedToday")
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(items) { item in
                        artifactButton(item, tile: true, changed: true)
                            .frame(width: textSize.isAccessibilitySize ? 220 : compact ? 148 : 198)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .accessibilityIdentifier("artifacts.changedToday.items")
        }
        .padding(.bottom, 4)
    }

    @ViewBuilder private func libraryContent(items: [OCArtifactItem], hasChanged: Bool, loaded: Bool,
                                             hasPreview: Bool) -> some View {
        let failedEmpty = loaded && result.failed && result.items.isEmpty
        if (!loaded || (!workspace.isOnline && failedEmpty)), items.isEmpty, !hasChanged {
            if phase != .active {
                Color.clear.frame(height: 0).accessibilityHidden(true)
            } else if workspace.isOnline {
                ProgressView("Loading artifacts").frame(maxWidth: .infinity).padding(.vertical, 54)
            } else {
                OCPaintedEmpty(scene: .offline, title: String(localized: "Not connected"),
                               detail: String(localized: "Artifacts fill in when OpenCode is back."))
            }
        } else if workspace.isOnline && failedEmpty {
            ContentUnavailableView {
                Label("Couldn’t load artifacts", systemImage: "exclamationmark.triangle")
            } description: {
                Text("OpenCode couldn’t finish reading this library.")
            } actions: {
                Button("Try again", action: refreshArtifacts).buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity)
            .accessibilityIdentifier("artifacts.error")
        } else {
            if !workspace.isOnline {
                Label(hasPreview ? "Offline. Some artifacts haven’t loaded." : "Offline. Showing the last known list.",
                      systemImage: "wifi.slash")
                    .font(.footnote).foregroundStyle(palette.muted)
            } else if loaded && result.failed {
                Button("Some artifacts couldn’t load. Try again.", systemImage: "arrow.clockwise", action: refreshArtifacts)
                    .buttonStyle(.bordered).font(.footnote)
            }
            if loaded, !result.failed, items.isEmpty, !hasChanged {
                if !query.isEmpty || kind != nil {
                    ContentUnavailableView("No matching artifacts", systemImage: "magnifyingglass",
                                           description: Text("Change the search or type filter."))
                } else {
                    ContentUnavailableView {
                        Label("Nothing made yet", systemImage: "square.on.square")
                    } description: {
                        Text("Ask Unbound for a page, document or picture and it appears here.")
                    } actions: {
                        if hasOtherChannels, selectedScope != nil {
                            Button("Show all channels") { choice = .all }.buttonStyle(.bordered)
                                .accessibilityIdentifier("artifacts.empty.all")
                        }
                        Button("Browse project files", action: browseFiles).buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("artifacts.empty")
                }
            } else if grid && !textSize.isAccessibilitySize {
                LazyVGrid(columns: [.init(.adaptive(minimum: 155), spacing: 14, alignment: .top)], spacing: 16) {
                    ForEach(items) { item in artifactButton(item, tile: true) }
                }
            } else {
                ForEach(items) { item in
                    artifactRow(item)
                }
            }
        }
    }

    private func artifactRow(_ item: OCArtifactItem) -> some View {
        HStack(spacing: 0) {
            artifactButton(item, tile: false)
            Menu { itemActions(item) } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.medium))
                    .foregroundStyle(palette.muted)
                    .ocIconSize().frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel("Options for \(displayTitle(item))")
            .accessibilityIdentifier(item.accessibilityID + ".options")
        }
        // Keeps the more button clear of the round add button.
        .padding(.trailing, showsAddButton ? 52 : 0)
        .padding(.vertical, 6)
    }

    private func artifactButton(_ item: OCArtifactItem, tile: Bool, changed: Bool = false) -> some View {
        Button { open(item) } label: {
            if tile {
                VStack(alignment: .leading, spacing: 0) {
                    cover(item).frame(height: changed ? 103 : 110)
                        .ocArtifactGrowSource(item.growSourceID)
                    itemLabel(item, compact: changed)
                        .padding(.horizontal, 9).padding(.vertical, 7)
                }
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 15))
                .clipShape(RoundedRectangle(cornerRadius: 15))
                .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(palette.border.opacity(0.72), lineWidth: 0.7))
                .contentShape(Rectangle())
            } else {
                HStack(spacing: 12) {
                    if !textSize.isAccessibilitySize {
                        thumbnail(item).frame(width: 89, height: 47)
                            .ocArtifactGrowSource(item.growSourceID)
                    }
                    itemLabel(item, compact: false)
                }
                .frame(minHeight: 54)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(pins.contains(item.pinID) ? "Pinned" : "")
        .accessibilityIdentifier(item.accessibilityID)
        .contextMenu { itemActions(item) }
    }

    @ViewBuilder private func itemActions(_ item: OCArtifactItem) -> some View {
        Button("Open", systemImage: "arrow.up.right") { open(item) }
        let pinned = pinBinding(item)
        Button(pinned.wrappedValue ? "Unpin" : "Pin",
               systemImage: pinned.wrappedValue ? "pin.slash" : "pin") { pinned.wrappedValue.toggle() }
        if let link = item.link { ShareLink(item: link) }
        else if item.isWorkspaceFile {
            ShareLink(item: OCArtifactShare(library: library, item: item),
                      preview: SharePreview(displayTitle(item), image: Image(systemName: item.kind.symbol)))
        }
        if let open = actions(item).openChat {
            Button("Open its chat", systemImage: "bubble.left", action: open)
        }
        OCArtifactEditItems(item: item, edit: $edit)
    }

    private func displayTitle(_ item: OCArtifactItem) -> String {
        item.isWorkspaceFile && item.title == (item.filename as NSString).deletingPathExtension ? item.filename : item.title
    }

    private func itemLabel(_ item: OCArtifactItem, compact: Bool) -> some View {
        let date = updated(item)?.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        let type = (item.filename as NSString).pathExtension.uppercased()
        let slides = OCDeckCovers.shared.count(item, server: library.api.scopeID)
        let kind = slides.map { "Slides · \($0)" } ?? (item.isWorkspaceFile && !type.isEmpty ? type : item.kind.rawValue)
        let metadata = compact && slides == nil ? (date ?? kind)
            : [kind, date]
                .compactMap { $0 }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: compact ? 2 : 3) {
            HStack(spacing: 5) {
                if pins.contains(item.pinID) {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(warmInk)
                        .accessibilityHidden(true)
                }
                Text(verbatim: displayTitle(item))
                    .font(.system(compact ? .footnote : .subheadline, design: .serif, weight: .semibold))
                    .foregroundStyle(palette.ink)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            }
            Text(verbatim: metadata)
                .font(compact ? .caption2 : .footnote)
                .foregroundStyle(palette.muted)
                .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            if hasOtherChannels, selectedScope == nil, let name = item.workspace {
                Text(verbatim: name)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.muted)
                    .lineLimit(textSize.isAccessibilitySize ? nil : 1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(palette.subtle, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cover(_ item: OCArtifactItem) -> some View {
        OCArtifactCover(library: library, item: item, channelColor: workspace.channelColor(of: item),
                        updated: updated(item), revision: OCDeckCovers.shared.revision)
    }

    private func thumbnail(_ item: OCArtifactItem) -> some View {
        cover(item)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(palette.border, lineWidth: 0.7))
    }

    private func load(_ key: ReadKey) async {
        guard key == readKey, !Task.isCancelled else { return }
        let id = UUID()
        loadID = id
        reading = true
        defer { if id == loadID { reading = false } }
        let current = LoadedScope(key)
        let shown = kept(for: current)
        let previous = preview.flatMap { $0.scope == current ? $0.items : nil } ?? shown
        guard !key.targetDirectories.isEmpty else {
            if loadedScope != current { fileDates = [:] }
            result = .init()
            loadedScope = current
            preview = nil
            return
        }
        let onItems: (@MainActor @Sendable ([OCArtifactItem]) -> Void)?
        if !shown.isEmpty {
            // A list that is there already changes once, when the new one is complete.
            onItems = nil
        } else {
            onItems = { items in
                guard !Task.isCancelled, id == loadID, key == readKey else { return }
                preview = (scope: current, items: items)
            }
        }
        // With one channel there is no list of all of them, so nothing may be left out here.
        let next = await library.read(scopes: scopes, selected: hasOtherChannels ? selectedScope : nil,
                                      sessions: workspace.sessions + [workspace.selected].compactMap { $0 },
                                      origins: Self.lastKnown.origins, onItems: onItems)
        guard !Task.isCancelled, id == loadID, key == readKey else { return }
        var nextResult = next.retaining(previous)
        nextResult.items = workspace.availableArtifacts(nextResult.items)
        let sources = Set(nextResult.items.map(\.id))
        if loadedScope != current {
            let prior = loadedScope?.server == current.server ? fileDates : [:]
            let kept = Self.lastKnown.entry(server: current.server, directory: current.directory)?.dates ?? [:]
            fileDates = kept.merging(prior) { _, existing in existing }.filter { sources.contains($0.key) }
        }
        result = nextResult
        loadedScope = current
        preview = nil
        // Persist before HEAD date lookups so switching away or going offline still keeps this list.
        keep(current)
        let items = result.items
        let dates = await library.fileModificationDates(items)
        guard !Task.isCancelled, id == loadID, key == readKey else { return }
        fileDates = fileDates.filter { sources.contains($0.key) }.merging(dates) { _, current in current }
        keep(current)
    }

    /// Also on this device, for the next time the app starts.
    private func keep(_ scope: LoadedScope) {
        Self.lastKnown.store(result, dates: fileDates, scope: scope, server: scope.server, directory: scope.directory)
        Self.lastKnown.unsaved(server: scope.server, places: Set(scopes.map(\.directory)))?.save(profile: workspace.profile)
    }

    /// The last list of this place, while a new one is being read. An empty one says nothing about now.
    private func kept(for scope: LoadedScope) -> [OCArtifactItem] {
        let items = loadedScope?.place == scope.place ? result.items
            : Self.lastKnown.entry(server: scope.server, directory: scope.directory)?.result.items ?? []
        guard workspace.isOnline, loadedScope != scope else { return items }
        return items.still(in: Set(scope.targets), of: scope.activeOwners)
    }

    /// Brings back the last finished list for what the page covers now. A connection replaces it as soon as OpenCode answers.
    private func restoreLastKnown() {
        let scope = LoadedScope(readKey)
        guard let last = Self.lastKnown.restore(server: scope.server, directory: scope.directory,
                                                currentServer: loadedScope?.server,
                                                currentDirectory: loadedScope?.directory,
                                                failedEmpty: !workspace.isOnline && result.failed && result.items.isEmpty),
              !workspace.isOnline || !last.result.items.isEmpty else { return }
        (loadedScope, result, fileDates, preview) = (last.scope, last.result, last.dates, nil)
    }
}

/// Keep one read in flight. Changes during that read ask for one trailing read,
/// and only leaving the page or changing its read scope cancels the current one.
@MainActor final class OCArtifactReadQueue {
    private final class Run {
        let events = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var waiting: [AsyncStream<Void>.Continuation] = []
    }

    private var current: Run?

    func run(_ read: () async -> Void) async {
        let run = Run()
        current = run
        defer {
            run.events.continuation.finish()
            for waiter in run.waiting { waiter.finish() }
            if current === run { current = nil }
        }
        run.events.continuation.yield(())
        for await _ in run.events.stream {
            guard current === run, !Task.isCancelled else { return }
            let waiting = run.waiting
            run.waiting.removeAll()
            await read()
            for waiter in waiting { waiter.finish() }
        }
    }

    func request() {
        current?.events.continuation.yield(())
    }

    func requestAndWait() async {
        guard let current else { return }
        let (receipt, waiting) = AsyncStream<Void>.makeStream()
        current.waiting.append(waiting)
        request()
        for await _ in receipt {}
    }
}

/// Keeps the last finished artifact lists per server and folder.
struct OCArtifactListCache<Scope: Equatable & Sendable>: Sendable {
    struct Key: Hashable, Sendable {
        let server: UUID
        let directory: String?
    }

    struct Entry: Sendable {
        let scope: Scope
        let result: OCArtifactLibrary.Result
        let dates: [OCArtifactItem.Source: Date]
    }

    private(set) var entries: [Key: Entry] = [:]
    private(set) var origins = OCArtifactOrigins()
    private var server: UUID?
    private var saved: OCArtifactCopy?

    mutating func prepare(server: UUID, using copy: () -> OCArtifactCopy?, scope: (String?) -> Scope) {
        if opens(server), let saved = copy() { adopt(saved, server: server, scope: scope) }
    }

    /// Whether this is a server's first visit since the app started, so what the device saved for it is still to be read.
    mutating func opens(_ server: UUID) -> Bool {
        guard self.server != server else { return false }
        (self.server, origins, saved) = (server, OCArtifactOrigins(), nil)
        entries = entries.filter { $0.key.server == server }
        return true
    }

    mutating func adopt(_ copy: OCArtifactCopy, server: UUID, scope: (String?) -> Scope) {
        origins.add(copy.origins)
        for list in copy.lists where entry(server: server, directory: list.directory) == nil {
            store(.init(items: list.items), dates: list.dates, scope: scope(list.directory), server: server, directory: list.directory)
        }
        saved = copy
    }

    /// What the device should save now, or nothing if it has that already. Folders without an active channel are left out.
    mutating func unsaved(server: UUID, places: Set<String>) -> OCArtifactCopy? {
        guard self.server == server else { return nil }
        let lists = entries.filter { $0.key.server == server && ($0.key.directory.map(places.contains) ?? true) }
            .map { OCArtifactCopy.List(directory: $0.key.directory, items: $0.value.result.items, dates: $0.value.dates) }
            .sorted { ($0.directory ?? "") < ($1.directory ?? "") }
        let copy = OCArtifactCopy(lists: lists, origins: origins.all)
        guard copy != saved else { return nil }
        saved = copy
        return copy
    }

    mutating func store(_ result: OCArtifactLibrary.Result, dates: [OCArtifactItem.Source: Date],
                        scope: Scope, server: UUID, directory: String?) {
        guard !result.failed || !result.items.isEmpty else { return }
        var stored = result
        // Offline restore never shows the failed-load retry screen.
        stored.failed = false
        entries = entries.filter { $0.key.server == server }
        entries[Key(server: server, directory: directory)] = Entry(scope: scope, result: stored, dates: dates)
    }

    func entry(server: UUID, directory: String?) -> Entry? {
        entries[Key(server: server, directory: directory)]
    }

    func restore(server: UUID, directory: String?, currentServer: UUID?, currentDirectory: String?,
                 failedEmpty: Bool) -> Entry? {
        let sameKey = currentServer == server && currentDirectory == directory
        guard !sameKey || failedEmpty else { return nil }
        return entries[Key(server: server, directory: directory)]
    }
}

private struct OCArtifactIdeaIllustration: View {
    let format: OCArtifacts.CreationFormat

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11).fill(.foreground.opacity(0.065))
            RoundedRectangle(cornerRadius: 11).strokeBorder(.foreground.opacity(0.2), lineWidth: 0.8)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: format.symbol)
                        .font(.system(size: 11, weight: .medium))
                    Capsule().fill(.foreground.opacity(0.45)).frame(width: 23, height: 2)
                }
                Capsule().fill(.foreground.opacity(0.25)).frame(height: 2)
                Capsule().fill(.foreground.opacity(0.18)).frame(width: 34, height: 2)
                Spacer(minLength: 0)
                Capsule().fill(.foreground.opacity(0.6)).frame(width: 29, height: 5)
                RoundedRectangle(cornerRadius: 3).fill(.foreground.opacity(0.35)).frame(height: 16)
            }
            .padding(8)
        }
        .frame(width: 64)
    }
}
