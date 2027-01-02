import Combine
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Mirrors OpenCode's sessionTodos. A completed write with no valid items
/// clears the list, and a reverted tool call no longer contributes.
struct OCSessionTodo: Identifiable, Equatable, Sendable {
    let id: Int
    let content, status: String

    static func latest(_ messages: [OCMessage], boundary: String?) -> [Self]? {
        let end = boundary.flatMap { key in messages.firstIndex { $0.id == key } } ?? messages.endIndex
        for message in messages[..<end].reversed() where message.type == "assistant" {
            for part in message.parts.reversed() {
                guard let list = written(part) else { continue }
                return steps(list)
            }
        }
        return nil
    }

    /// The list in an event about a step that finished, or about a script that goes on.
    static func announced(_ kind: String, _ data: OCValue) -> [Self]? {
        guard kind == "session.tool.success" || kind == "session.tool.progress" else { return nil }
        if kind == "session.tool.success", case .array(let list) = data["metadata"]["todos"] { return steps(list) }
        return written(in: data["metadata"]).map(steps)
    }

    /// The last list that a script finished writing.
    private static func written(in script: OCValue) -> [OCValue]? {
        script["toolCalls"].array.compactMap(OCInnerCall.init)
            .last { $0.tool == "todowrite" && $0.status == "completed" }?.input["todos"].array
    }

    private static func steps(_ list: [OCValue]) -> [Self] {
        list.enumerated().compactMap { index, item in
            guard let content = item["content"].string, !content.isEmpty else { return nil }
            let status = item["status"].string ?? ""
            return Self(id: index, content: content,
                        status: ["completed", "in_progress", "cancelled"].contains(status) ? status : "pending")
        }
    }

    /// The list a step wrote, on its own or from inside a script. A script
    /// reports its finished writes while it is still running.
    private static func written(_ part: OCMessagePart) -> [OCValue]? {
        guard part.type == "tool" else { return nil }
        let state = part.raw["state"]
        if part.raw["name"].string == "todowrite" {
            return state["status"].string == "completed" ? state["input"]["todos"].array : nil
        }
        guard part.raw["name"].string == "execute" else { return nil }
        return written(in: state["metadata"])
    }

    var icon: String {
        switch status {
        case "completed": "checkmark.circle.fill"
        case "in_progress": "circle.dotted"
        case "cancelled": "minus.circle"
        default: "circle"
        }
    }

    var label: String { status.replacingOccurrences(of:"_",with:" ").capitalized }
}

struct OCTaskBoardFilters: Equatable {
    enum ChannelSelection: Equatable {
        case all
        case channel(String)
    }

    var channelSelection: ChannelSelection? = nil
    var all = true
    var grouping = OCTaskGrouping.status
    var search = false
    var query = ""
    /// The project's plan instead of its tasks. It stays chosen until the owner goes back.
    var plan = false
    let requests: Int

    static func opening(saved: Self?, requests: Int, showsToday: Bool) -> Self {
        saved?.forRequest(requests) ?? Self(all: !showsToday, requests: requests)
    }

    func forRequest(_ requests: Int) -> Self {
        self.requests == requests ? self : Self(grouping: grouping, plan: plan, requests: requests)
    }
}

/// Cuts what slides out at the sides. A page still reaches the top and bottom edges of the screen.
private struct OCSideClip: Shape {
    /// The column with the clock of an iPhone Duo, when nothing else is between it and the page.
    let column: CGFloat
    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX, y: rect.minY - 200, width: rect.width + column, height: rect.height + 400))
    }
}

struct OCProjectWork: View {
    let workspace: OCWorkspace
    let thread: OCThread
    let panel: Bool
    let progressSplit: Bool
    /// A task's chat is open on the right half, over the task's page.
    let besideChat: Bool
    /// That chat has the keyboard. The list beside it stays where it is.
    let typesBeside: Bool
    /// Changes each time something asks for this chat's tasks.
    let requests: Int
    let listReturns: Int
    let widgetActivityVisit: UUID?
    private var activityWidget: Bool { widgetActivityVisit != nil }
    let onSettings: () -> Void
    let onClose: () -> Void
    var onOpenThread: () -> Void = {}
    var onOpenConnections: () -> Void = {}
    let onOpenArtifact: (OCArtifactItem) -> Void
    var editorFocused: Binding<Bool> = .constant(false)
    /// A full-width task page can cover the dock and its checklist button.
    let taskPageApplication: OpenCodeApplication?

    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.ocDecisionApp) private var app
    @Environment(\.ocWindowRoom) private var room
    @Environment(\.ocOutOfSight) private var outOfSight
    #if os(macOS)
    @Environment(\.ocMacLasso) private var macLasso
    #endif
    private var directory: OCTaskDirectory? { workspace.taskDirectory }
    private var issue: String? { workspace.taskIssue }
    @State private var revision = 0
    @State private var decisionScanRevision = 0
    @State private var decisionScanIncomplete = false
    @State private var requestedDecisionScan: RequestedDecisionScan?
    @State private var today = Date.now
    @State private var localFilters: OCTaskBoardFilters
    @State private var widgetFilters: OCTaskBoardFilters?
    @State private var scrolledWidgetVisit: UUID?
    var boardFilters: OCTaskBoardFilters {
        get {
            guard activityWidget else { return localFilters }
            return widgetFilters.flatMap { $0.requests == requests ? $0 : nil }
                ?? .init(channelSelection: .all, grouping: .status, requests: requests)
        }
        nonmutating set {
            if activityWidget { widgetFilters = newValue; return }
            localFilters = newValue
            // An outgoing layout can still deliver a text field change after a new request.
            if let saved = thread.taskBoardFilters, saved.requests > newValue.requests { return }
            thread.taskBoardFilters = newValue
        }
    }
    private var filterBinding: Binding<OCTaskBoardFilters> {
        Binding { boardFilters } set: { boardFilters = $0 }
    }
    /// Finished work stays folded until it is asked for.
    @State private var collapsed: Set<String> = ["resolved"]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var schedules: [OCScheduleItem] { workspace.taskSchedules }
    private var scheduleLoad: ScheduleLoad { workspace.taskScheduleLoad }
    @State private var taskPosition = ScrollPosition(edge: .top)
    /// The task whose page is open. The window hides its dock while one is.
    @Binding var page: String?
    @State private var pageDirection = 0
    @State private var progressScrollTarget: String?
    @State private var frames = OCRowFrames()
    @State private var taskMotion = OCTaskBoardMotion()
    /// Where the open page came from and goes back to.
    @State private var grown = OCGrowTransition.Place.edge(of: .zero)
    @State private var fileSession: OCSession?
    @State private var changesSession: OCSession?
    @State private var schedulesSession: OCSession?
    @State private var showingSuggestions = false
    /// The piece of work whose path is open.
    @State private var planned: String?
    @State private var plannedFrom = OCGrowTransition.Place.edge(of: .zero)
    @State private var renaming: OCSession?
    @State private var actionIssue: String?
    @FocusState private var searchFocused: Bool
    @State private var panelComposerFocused = false
    @State private var panelSuggestionEditing = false

    init(workspace: OCWorkspace, thread: OCThread, panel: Bool = false, progressSplit: Bool = false,
         besideChat: Bool = false, typesBeside: Bool = false, page: Binding<String?>,
         requests: Int, listReturns: Int = 0, widgetActivityVisit: UUID? = nil, onSettings: @escaping () -> Void, onClose: @escaping () -> Void,
         onOpenThread: @escaping () -> Void = {}, onOpenConnections: @escaping () -> Void = {},
         onOpenArtifact: @escaping (OCArtifactItem) -> Void,
         editorFocused: Binding<Bool> = .constant(false), taskPageApplication: OpenCodeApplication? = nil) {
        self.workspace = workspace
        self.thread = thread
        self.panel = panel
        self.progressSplit = progressSplit
        self.besideChat = besideChat
        self.typesBeside = typesBeside
        _page = page
        self.requests = requests
        self.listReturns = listReturns
        self.widgetActivityVisit = widgetActivityVisit
        self.onSettings = onSettings
        self.onClose = onClose
        #if os(iOS)
        // The panel opens by itself with today's work. Whoever asks for the tasks gets all of them.
        let showsToday = panel && requests == 0 && UIDevice.current.userInterfaceIdiom == .pad && thread.session.appearance.primary
        #else
        let showsToday = false
        #endif
        let filters = OCTaskBoardFilters.opening(saved: thread.taskBoardFilters, requests: requests, showsToday: showsToday)
        _localFilters = State(initialValue: filters)
        self.onOpenThread = onOpenThread
        self.onOpenConnections = onOpenConnections
        self.onOpenArtifact = onOpenArtifact
        self.editorFocused = editorFocused
        self.taskPageApplication = taskPageApplication
    }

    private var channels: [OCSession] {
        let sections = OCSidebarSections(directory?.channels ?? workspace.sessions.filter { $0.archivedAt == nil })
        return [sections.primary].compactMap { $0 } + sections.channels + sections.others
    }

    private var channelChoices: [OCSession] {
        let roots = channels
        let explicit = roots.filter(\.isSidebarChannel)
        // Never offer dozens of unrelated root sessions as project names.
        // Keep an active stock session or a root with tasks selectable.
        guard !explicit.isEmpty else { return roots }
        let selected = channelID
        let current = currentChannel?.id
        let taskOwners = Set(directory?.tasks.map { $0.channel.id } ?? [])
        let scheduleOwners = Set(schedules.compactMap(\.sessionID))
        return roots.filter {
            $0.isSidebarChannel || $0.id == selected || $0.id == current ||
                taskOwners.contains($0.id) || scheduleOwners.contains($0.id)
        }
    }

    private var currentChannel: OCSession? {
        if let directory { return directory.channel(for: thread.id) }
        return channels.first { $0.id == thread.id }
            ?? (thread.session.parentID == nil && thread.session.archivedAt == nil ? thread.session : nil)
    }

    private var defaultChannelID: String? {
        currentChannel?.appearance.primary == true ? nil : currentChannel?.id
    }

    private var channelID: String? {
        switch boardFilters.channelSelection {
        case .all: return nil
        case .channel(let id): return id
        case nil:
            if currentChannel != nil { return defaultChannelID }
            return thread.session.parentID ?? thread.id
        }
    }

    private var selectedChannel: OCSession? {
        guard let channelID else { return currentChannel }
        return channels.first { $0.id == channelID } ?? (currentChannel?.id == channelID ? currentChannel : nil)
    }

    private var filterLabel: String {
        guard let channelID else { return "All channels" }
        return channels.first { $0.id == channelID }?.sidebarTitle
            ?? (thread.id == channelID ? thread.session.sidebarTitle : "Channel")
    }

    private var searchTerm: String { boardFilters.query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var groupsByChannel: Bool {
        OCTaskSection.groupsByChannel(channelID: channelID, all: boardFilters.all, search: searchTerm)
    }

    private var canRefresh: Bool { OCWorkspaceTaskReader.canRead(phase: phase, online: workspace.isOnline) }

    private var scheduleRead: ScheduleRead? { ScheduleRead(workspace: workspace, enabled: canRefresh) }

    private var tabletPanel: Bool {
        #if os(iOS)
        panel && UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    /// The docked panel ignores a keyboard safe area that no editor in it owns.
    /// A stale inset can otherwise stay inside the panel's NavigationStack after a
    /// keyboard elsewhere, such as pairing, was dismissed and the screen turned.
    private var ignoresPanelKeyboard: Bool {
        tabletPanel && page == nil && !(searchFocused || panelComposerFocused || panelSuggestionEditing ||
                                        changesSession != nil || schedulesSession != nil)
    }

    var body: some View {
        GeometryReader { geometry in
            let task = selectedProgressTask
            let split = progressSplit && (task != nil || besideChat)
            let divider: CGFloat = split ? 1 : 0
            let listWidth = split ? (geometry.size.width - divider) / 2 : geometry.size.width
            HStack(spacing: 0) {
                board
                    .frame(width: listWidth)
                    .clipShape(OCSideClip(column: split ? 0 : geometry.safeAreaInsets.trailing))
                    .accessibilityHidden(task != nil && !split)
                if split {
                    Rectangle().fill(palette.border).frame(width: divider)
                        .accessibilityHidden(true)
                    Group {
                        if let task { taskPages(task) } else { Color.clear }
                    }
                    .frame(width: listWidth)
                    .clipped()
                    .allowsHitTesting(!besideChat)
                    .accessibilityHidden(besideChat)
                    .ocCoversQuestionEditors(besideChat)
                }
            }
            .ocGrowArea(frames)
            #if os(macOS)
            .onAppear { if panel { macLasso?.board = frames } }
            #endif
            .overlay {
                #if os(macOS)
                if !split, let task {
                    taskPages(task)
                        .background(palette.background)
                        .transition(reduceMotion ? .opacity : AnyTransition(OCGrowTransition(place: grown)))
                        .ocOnEscape(!panel && workspace.taskVisit == nil, perform: closeProgress)
                }
                #endif
            }
        }
        .ignoresSafeArea(typesBeside || ignoresPanelKeyboard ? .keyboard : [], edges: .bottom)
        .background((panel ? palette.sidebar : palette.background).ignoresSafeArea())
        .foregroundStyle(palette.ink)
        .ocCoversQuestionEditors(fileSession != nil || changesSession != nil || schedulesSession != nil)
        .sheet(item: $fileSession) { session in
            OCFiles(api: workspace.api, directory: session.directory ?? "", sessionID: session.id,
                    projectTitle: session.sidebarTitle)
        }
        #if os(iOS)
        // A task page on a phone or a full-width iPad is a real navigation page, so the
        // system's back gesture slides the list back under the finger. In the split
        // layout the page stays beside the list it belongs to.
        .navigationDestination(isPresented: Binding(
            get: { page != nil && selectedProgressTask != nil && !progressSplit },
            set: { shown in
                if !shown, page != nil { closeProgress() }
            }
        )) {
            if let task = selectedProgressTask {
                taskPages(task)
                    .background(palette.background.ignoresSafeArea())
                    .ocSystemBackGesture()
                    .ocOnEscape(!panel && workspace.taskVisit == nil, perform: closeProgress)
            }
        }
        #endif
        .navigationDestination(isPresented: Binding(
            get: { changesSession != nil },
            set: { if !$0 { changesSession = nil } }
        )) {
            if let changesSession { OCSessionChanges(api: workspace.api, sessionID: changesSession.id).ocEscapeGoesBack() }
        }
        .navigationDestination(isPresented: Binding(
            get: { schedulesSession != nil },
            set: { if !$0 { schedulesSession = nil } }
        )) {
            if let schedulesSession {
                OCSchedules(api: workspace.api, session: schedulesSession, changed: workspace.reloadTaskSchedules)
                    .onDisappear { revision += 1 }
            }
        }
        .onChange(of: requests, initial: true) { updateFilterRequest($0, $1) }
        .onChange(of: listReturns) { _, _ in
            if boardFilters.plan { boardFilters.plan = false }
        }
        .onChange(of: widgetActivityVisit) { _, _ in widgetFilters = nil }
        .onChange(of: boardFilters.plan) { _, _ in planned = nil }
        .onChange(of: channelID) { _, _ in expandSections() }
        .onChange(of: page != nil && directory != nil && selectedProgressTask == nil) { _, gone in
            if gone, selectedProgressTask == nil { closeProgress() }
        }
        .onChange(of: boardFilters.grouping) { _, _ in expandSections() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in today = .now }
        .onChange(of: phase) { _, phase in if phase == .active { today = .now } }
        .onChange(of: decisionScan, initial: true) { _, scan in
            decisionScanIncomplete = false
            guard let scan else { requestedDecisionScan = nil; return }
            workspace.reloadTasks()
            requestedDecisionScan = RequestedDecisionScan(scan: scan, minimumRevision: workspace.taskRevision)
        }
        .task(id: readyDecisionScan) { [readyDecisionScan] in
            guard !Task.isCancelled else { return }
            guard let request = readyDecisionScan else { return }
            let incomplete = await workspace.discoverBoardDecisions(channelID: request.scan.channelID,
                                                                    epoch: request.scan.epoch, minimumRevision: request.minimumRevision)
            if !Task.isCancelled { decisionScanIncomplete = incomplete == true }
        }
        .onAppear { if scheduleRead != nil { workspace.reloadTaskSchedules() } }
        // A list or schedule refresh requests a new inventory, not a change to known work.
        .onChange(of: revision) { _, _ in
            workspace.reloadTasks()
            workspace.reloadTaskSchedules()
            workspace.taskWaitPlanConfig &+= 1
        }
        .ocRename($renaming, in: workspace) { actionIssue = $0 }
        .alert("Couldn’t change the task", isPresented: Binding(
            get: { actionIssue != nil }, set: { if !$0 { actionIssue = nil } }
        )) { Button("OK") {} } message: { Text(verbatim: actionIssue ?? "") }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action() } catch { actionIssue = OCServerSelection.explain(error) }
        }
    }

    @ViewBuilder private var board: some View {
        let plan = self.plan
        let shown = boardFilters.plan ? plan : nil
        ZStack {
            VStack(spacing: 0) {
                heading(hasPlan: plan != nil)
                if let shown { overview(shown) } else { tasks }
            }
            .accessibilityHidden(shown != nil && planned != nil)
            if let shown, let ledger = shown.ledgers.first(where: { $0.id == planned }) {
                path(ledger, in: shown)
                    .transition(reduceMotion ? .opacity : AnyTransition(OCGrowTransition(place: plannedFrom, radius: 28)))
                    .ocOnEscape(!panel && page == nil && workspace.taskVisit == nil, perform: closePlanned)
            }
        }
        .modifier(OCTaskRefresh(active: planRead != nil, signal: planRead) { [planRead] in
            guard let planRead, !Task.isCancelled else { return }
            await workspace.readPlan(planRead.directory)
        })
    }

    private struct PlanRead: Equatable {
        let directory: String
        let epoch: UInt64
        let changes: UInt64
        /// A task that starts or ends moves its step. Nobody sees that while the tasks are shown.
        let tasks: UInt64
    }

    private var planFolder: String { currentChannel?.directory ?? thread.directory }

    private var plan: OCPlan? { workspace.plans[planFolder] }

    private var planRead: PlanRead? {
        guard canRefresh, !planFolder.isEmpty else { return nil }
        return PlanRead(directory: planFolder, epoch: workspace.taskConnectionEpoch, changes: workspace.planRevision,
                        tasks: boardFilters.plan ? workspace.taskRevision : 0)
    }

    private func hasTask(_ id: String) -> Bool { directory?.tasks.contains { $0.id == id } == true }

    private func openTask(_ id: String) {
        guard let task = directory?.tasks.first(where: { $0.id == id }) else { return }
        // A task of another channel can't open while the list is narrowed to this one.
        if channelID != nil, channelID != task.channel.id { boardFilters.channelSelection = .all }
        show(task)
    }

    private func overview(_ plan: OCPlan) -> some View {
        OCPlanOverview(plan: plan, frames: frames, hasTask: hasTask, onLedger: { ledger in
            plannedFrom = place(of: "plan." + ledger.id)
            withAnimation(slide) { planned = ledger.id }
        }, onTask: openTask)
    }

    private func path(_ ledger: OCPlan.Ledger, in plan: OCPlan) -> some View {
        OCPlanPath(ledger: ledger, colors: OCPlanColors(plan.tints[ledger.id] ?? "gray", palette: palette),
                   hasTask: hasTask, onBack: closePlanned, onTask: openTask) {
            thread.reply(to: .init(plan: ledger))
            if panel { return }
            onClose()
        }
        .id(ledger.id)
    }

    private func closePlanned() {
        withAnimation(slide) { planned = nil }
    }

    private var tasks: some View {
        VStack(spacing: 0) {
            filters
            if boardFilters.search { searchField }
            if tabletPanel {
                taskList
                    .safeAreaBar(edge: .bottom, spacing: 0) { taskComposer }
                    .scrollEdgeEffectStyle(.soft, for: .bottom)
            } else {
                taskList
                taskComposer
            }
        }
    }

    private var visibleTaskRows: OCTaskRows {
        directory?.visibleRows(channelID: channelID, all: boardFilters.all, query: searchTerm,
                               now: today, calendar: .autoupdatingCurrent) ?? OCTaskRows()
    }

    private var taskSections: [OCTaskSection] {
        taskSections(visibleTaskRows)
    }

    private func taskSections(_ rows: OCTaskRows) -> [OCTaskSection] {
        OCTaskSection.groups(rows, mode: boardFilters.grouping, byChannel: groupsByChannel,
                             now: today, calendar: .autoupdatingCurrent)
    }

    private func isExpanded(_ section: OCTaskSection) -> Bool {
        !collapsed.contains(section.id) || !searchTerm.isEmpty
    }

    private var selectedProgressTask: OCTaskRecord? {
        guard let page else { return nil }
        return directory?.tasks.first { $0.id == page && (channelID == nil || channelID == $0.channel.id) }
    }

    private func closeProgress() {
        #if os(macOS)
        guard let closing = page else { return }
        let home = place(of: closing)
        if home == grown || reduceMotion {
            withAnimation(slide) { page = nil }
        } else {
            // The page leaves with the transition it last had, so it has to learn its new place first.
            grown = home
            Task { if page == closing { withAnimation(slide) { page = nil } } }
        }
        #else
        guard page != nil else { return }
        // A pushed page leaves with the navigation stack's own animation.
        withAnimation(slide) { page = nil }
        #endif
        progressScrollTarget = nil
    }

    private var slide: Animation? { reduceMotion ? nil : .snappy(duration: 0.28) }

    /// A Mac keeps its slide.
    private func place(of id: String) -> OCGrowTransition.Place {
        #if os(iOS)
        frames.place(of: id)
        #else
        frames.edge
        #endif
    }

    private func show(_ task: OCTaskRecord, direction: Int = 0) {
        workspace.noteUserNavigation()
        if progressScrollTarget != task.id { progressScrollTarget = nil }
        if page == nil { grown = place(of: task.id) }
        withAnimation(slide) {
            pageDirection = direction
            page = task.id
        }
        // The chat on the right half gives way to the page of the task that was picked.
        if besideChat { workspace.closeTask() }
    }

    private func taskPages(_ task: OCTaskRecord) -> some View {
        let navigation = OCTaskProgressNavigation(boardSections: taskSections, selectedID: task.id)
        let order = navigation.sections.flatMap(\.entries).map(\.task.id)
        let edge: Edge = pageDirection < 0 ? .leading : .trailing
        return ZStack {
            OCTaskDetail(workspace: workspace, item: task,
                         initialDecisions: directory?.decisions[task.id] ?? [],
                         pages: OCTaskPages(
                            navigation: navigation,
                            projects: channelChoices, projectID: channelID,
                            // An action can finish after the owner went on to another task.
                            onClose: {
                                if page == task.id { workspace.noteUserNavigation(); closeProgress() }
                            },
                            onSelect: { entry in
                                let here = order.firstIndex(of: task.id) ?? 0
                                let there = order.firstIndex(of: entry.task.id) ?? 0
                                show(entry.task, direction: there < here ? -1 : 1)
                                progressScrollTarget = entry.task.id
                            },
                            onProject: { id in
                                boardFilters.channelSelection = id.map(OCTaskBoardFilters.ChannelSelection.channel) ?? .all
                            },
                            taskPageApplication: taskPageApplication
                         ), onOpenThread: onOpenThread, onOpenArtifact: onOpenArtifact)
                .id(task.id)
                .transition(reduceMotion ? .opacity
                            : .asymmetric(insertion: .move(edge: edge).combined(with: .opacity), removal: .opacity))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tasks.page")
    }

    private var taskList: some View {
        let rows = visibleTaskRows
        let sections = taskSections(rows)
        let active = OCTaskBoardMotion.activeSections(in: sections, includeDone: !collapsed.contains("resolved"))
        let update = active.map { active in
            let scope = OCTaskBoardMotion.Scope(profile: workspace.profile, thread: thread.id, channel: channelID,
                                               filters: boardFilters, collapsed: collapsed,
                                               day: Calendar.autoupdatingCurrent.startOfDay(for: today),
                                               available: directory != nil && workspace.isOnline && !covered && phase == .active,
                                               reduceMotion: reduceMotion)
            return OCTaskBoardMotion.Update(scope: scope, sections: active)
        }
        let current = update.map { $0.scope == taskMotion.cueScope } ?? false
        let moving = update.map { taskMotion.sections(for: $0) } ?? []
        let rendered = moving + sections.dropFirst(active?.count ?? 0)
        let working = rendered.contains { $0.id == "working" } ? widgetActivityVisit : nil
        let progressTarget = progressScrollTarget.flatMap { id -> OCTaskSection.Entry.ID? in
            guard id == page, let target = OCTaskBoardMoves.scrollTarget(for: id, latest: sections, rendered: rendered),
                  rendered.contains(where: { $0.id == target.section && isExpanded($0) }) else { return nil }
            return target
        }
        return ScrollViewReader { proxy in
            taskScroll(rows, sections: rendered, activeCount: moving.count,
                       tinted: current ? taskMotion.tinted : [], raised: current ? taskMotion.raised : [])
                .onChange(of: update, initial: true) { _, update in
                    guard let update else { taskMotion.reset(); return }
                    taskMotion.update(update, visible: { [frames] in frames.canGlide($0) })
                }
                .onDisappear {
                    taskMotion.scrollPhaseChanged(isScrolling: false)
                    taskMotion.reset()
                    progressScrollTarget = nil
                }
                .task(id: working) {
                    guard let visit = working, scrolledWidgetVisit != visit else { return }
                    scrolledWidgetVisit = visit
                    if active != nil {
                        proxy.scrollTo(BoardItem.ID.heading("working"), anchor: .top)
                    } else {
                        proxy.scrollTo("working", anchor: .top)
                    }
                }
                .onChange(of: progressTarget) { _, target in
                    guard let target else { return }
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        if moving.contains(where: { $0.id == target.section }) {
                            proxy.scrollTo(BoardItem.ID.task(target.session))
                        } else {
                            proxy.scrollTo(target)
                        }
                    }
                    progressScrollTarget = nil
                }
        }
    }

    private func taskScroll(_ rows: OCTaskRows, sections: [OCTaskSection], activeCount: Int,
                            tinted: Set<String>, raised: Set<String>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: tabletPanel ? 6 : 5) {
                // This section owns its sheets. In a lazy stack, a keyboard in a short window
                // unloads it and closes the sheet being used.
                if searchTerm.isEmpty {
                    OCProactiveSectionView(
                        workspace: workspace, channels: channelChoices, selectedChannel: selectedChannel,
                        channelID: channelID, refreshRevision: revision,
                        onStarted: { refreshTasksManually() },
                        onSuggestions: { showingSuggestions = $0 },
                        typing: {
                            if tabletPanel { panelSuggestionEditing = $0 }
                            else if !panel { editorFocused.wrappedValue = $0 }
                        }
                    )
                }
                LazyVStack(alignment: .leading, spacing: tabletPanel ? 6 : 5) {
                    taskRows(rows, sections: sections, activeCount: activeCount, tinted: tinted, raised: raised)
                }
            }
            .frame(maxWidth: 740)
            .padding(.horizontal, progressSplit ? 8 : tabletPanel ? 15 : 16)
            .padding(.bottom, tabletPanel ? 8 : 18)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollPosition($taskPosition)
        .background {
            if activeCount > 0 {
                Color.clear.ocTaskMotionViewport(frames)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        #if os(macOS)
        .background {
            if panel, !covered {
                OCMacLassoFrame {
                    frames.rememberViewport(owner: $0, $1)
                } forget: {
                    frames.forgetViewport(owner: $0)
                }
            }
        }
        #endif
        .onScrollPhaseChange { _, phase in
            taskMotion.scrollPhaseChanged(isScrolling: phase != .idle)
            #if os(macOS)
            if phase != .idle, macLasso?.board === frames { macLasso?.stop() }
            #endif
        }
        .scrollDismissesKeyboard(.interactively)
        .onChange(of: searchTerm) { _, _ in
            taskPosition.scrollTo(edge: .top)
            closeProgressIfFiltered()
        }
        .onChange(of: boardFilters.all) { _, _ in
            taskPosition.scrollTo(edge: .top)
            closeProgressIfFiltered()
        }
        .refreshable { if canRefresh { refreshTasksManually() } }
    }

    /// A task's page or chat is in front of the list.
    private var covered: Bool {
        if outOfSight { return true }
        if panel { return selectedProgressTask != nil }
        return !progressSplit && (selectedProgressTask != nil || workspace.taskVisit != nil)
    }

    @ViewBuilder private var taskComposer: some View {
        // Beside a chat, the chat shows this bar.
        if !panel, !covered, !besideChat {
            OCMicrophoneBar(workspace: workspace, openDraft: {
                if let draft = workspace.spokenDraft, draft.isNewTask {
                    boardFilters.channelSelection = draft.session.id == currentChannel?.id ? nil : .channel(draft.session.id)
                } else if workspace.spokenDraft?.isNewTask == false {
                    onOpenThread()
                }
                page = nil
                workspace.openSpokenDraft()
            }, openVoice: {
                onOpenThread()
                page = nil
                workspace.openVoice()
            }, openConnections: onOpenConnections)
            .padding(.horizontal, 16).padding(.top, 7)
        }
        if let selectedChannel {
            let scope = OCTaskDraftScope(profile: workspace.profile, parentID: selectedChannel.id)
            OCTaskComposer(scope: scope, channel: selectedChannel.sidebarTitle, directory: selectedChannel.directory ?? "",
                           client: workspace.client, start: { try await workspace.start($0) },
                           online: workspace.isOnline, voice: workspace.voice, tabletPanel: tabletPanel, visible: !covered,
                           editorFocused: tabletPanel ? $panelComposerFocused : panel ? .constant(false) : editorFocused,
                           canStartDictation: { !workspace.editorHoldsMicrophone },
                           onDictate: { workspace.dictating(.init(dictation: $0, destination: $1, session: selectedChannel, isNewTask: true)) }) {
                revision += 1
            }
                .id(scope)
        }
    }

    struct ScheduleRead: Equatable {
        let revision: UInt64
        let epoch: UInt64

        @MainActor init?(workspace: OCWorkspace, enabled: Bool) {
            guard enabled else { return nil }
            revision = workspace.taskScheduleRevision
            epoch = workspace.taskConnectionEpoch
        }
    }

    enum ScheduleLoad: Equatable {
        case loading, loaded(ScheduleRead), failed

        func isLoaded(for read: ScheduleRead?) -> Bool {
            guard let read else { return false }
            return self == .loaded(read)
        }
    }

    private struct DecisionScan: Equatable {
        let channelID: String?
        let epoch: UInt64
        let revision: Int
    }

    private struct RequestedDecisionScan: Equatable {
        let scan: DecisionScan
        let minimumRevision: UInt64
    }

    private var decisionScan: DecisionScan? {
        guard phase == .active, workspace.isOnline, !activityWidget else { return nil }
        return DecisionScan(channelID: channelID, epoch: workspace.taskConnectionEpoch, revision: decisionScanRevision)
    }

    private var readyDecisionScan: RequestedDecisionScan? {
        // The shared reader stamps its inventory before it reads individual decisions.
        // Later event refreshes keep this request's identity and do not restart discovery.
        guard let request = requestedDecisionScan, request.scan == decisionScan,
              workspace.taskDirectoryEpoch == request.scan.epoch,
              workspace.taskDirectoryRevision >= request.minimumRevision else { return nil }
        return request
    }

    private func refreshTasksManually() {
        revision += 1
        decisionScanRevision += 1
    }

    private func updateFilterRequest(_ previous: Int, _ current: Int) {
        if activityWidget { collapsed = ["resolved"]; return }
        guard previous != current || thread.taskBoardFilters?.requests != current else { return }
        boardFilters = boardFilters.forRequest(current)
        if previous != current { expandSections() }
    }

    private func expandSections() {
        collapsed = ["resolved"]
        taskPosition.scrollTo(edge: .top)
        closeProgressIfFiltered()
    }

    private func closeProgressIfFiltered() {
        guard let page, !taskSections.contains(where: { section in
            section.rows.contains { $0.id == page }
        }) else { return }
        closeProgress()
    }

    @ViewBuilder private func heading(hasPlan: Bool) -> some View {
        if hasPlan { planHeading } else { taskHeading }
    }

    private var planHeading: some View {
        HStack(spacing: 2) {
            settingsButton
            Spacer(minLength: 4)
            OCPlanSwitch(plan: filterBinding.plan)
            Spacer(minLength: 4)
            closeButton
        }
        .padding(.horizontal, 5).padding(.top, 8).padding(.bottom, 6)
    }

    private var settingsButton: some View {
        Button(action: onSettings) { focusControl("slider.horizontal.3") }
            .buttonStyle(.plain)
            .accessibilityLabel(thread.session.settingsTitle)
            .accessibilityIdentifier("tasks.chat.settings")
    }

    private var closeButton: some View {
        Button(action: onClose) { focusControl("xmark") }
            .buttonStyle(.plain)
            .accessibilityLabel(boardFilters.plan ? "Close plan" : "Close tasks")
            .accessibilityIdentifier("tasks.chat.close")
    }

    private var taskHeading: some View {
        let style = thread.session.appearance
        // The whole project's, whatever the list below is filtered to.
        let waiting = directory?.tasks.count {
            $0.status == .needsYou && (defaultChannelID == nil || $0.channel.id == defaultChannelID)
        } ?? 0
        return HStack(spacing: 2) {
            Group {
                if style.primary { UnboundEmblemMedallion(size: 34, isWorking: thread.working) }
                else { ChannelBadge(icon: style.icon, color: style.color, size: 34) }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: thread.session.sidebarTitle).font(.headline).lineLimit(1)
                Text(waiting == 0 ? "Nothing needs you" : waiting == 1 ? "1 needs you" : "\(waiting) need you")
                    .font(.footnote).foregroundStyle(waiting == 0 ? palette.muted : palette.warn).lineLimit(1)
            }
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("tasks.chat.title")
            settingsButton
            closeButton
        }
        .padding(.leading, 16).padding(.trailing, 5)
        .padding(.top, 8).padding(.bottom, 4)
    }

    private func focusControl(_ icon: String) -> some View {
        Image(systemName: icon).font(tabletPanel ? .subheadline : .body).foregroundStyle(palette.muted)
            .ocIconSize().frame(width: 44, height: 44).contentShape(Rectangle())
    }

    @ViewBuilder private var projectActions: some View {
            if let selectedChannel {
                Button("Schedules in \(selectedChannel.sidebarTitle)", systemImage: "calendar") {
                    schedulesSession = selectedChannel
                }
                Button("Files", systemImage: "folder") { fileSession = selectedChannel }
                    .accessibilityIdentifier("tasks.files")
                Button("Changes", systemImage: "arrow.triangle.branch") { changesSession = selectedChannel }
                .accessibilityIdentifier("tasks.changes")
            }
            let refreshTitle: LocalizedStringKey = workspace.isOnline ? "Refresh tasks" : "Refresh tasks (offline)"
            Button(refreshTitle, systemImage: "arrow.clockwise", action: refreshTasksManually)
                .disabled(!canRefresh)
    }

    @ViewBuilder private var filterControls: some View {
        if channelID == nil && !typeSize.isAccessibilitySize {
            viewSelector
            Spacer(minLength: 3)
            channelMenu
            searchButton
        } else {
            Menu {
                Button("All tasks", systemImage: boardFilters.all && channelID == defaultChannelID ? "checkmark" : "checklist") { showEverything(all: true) }
                    .accessibilityIdentifier("tasks.all")
                Button("Today", systemImage: !boardFilters.all && channelID == defaultChannelID ? "checkmark" : "calendar") { showEverything(all: false) }
                    .accessibilityIdentifier("tasks.today")
                Menu("Channel", systemImage: "number") { channelPicker }
                Divider()
                projectActions
            } label: {
                HStack(spacing: 7) {
                    Text(channelID != defaultChannelID ? filterLabel : boardFilters.all ? "All tasks" : "Today")
                        .font(panel ? (tabletPanel ? Font.headline : .title3).weight(.medium) : .subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .menuIndicator(.hidden).buttonStyle(.plain)
            .accessibilityIdentifier("tasks.scope")
            Spacer(minLength: 2)
            searchButton
            if !groupsByChannel {
                Menu {
                    groupingPicker
                } label: {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(tabletPanel ? .subheadline : .body)
                        .foregroundStyle(palette.muted).ocIconSize().frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .menuIndicator(.hidden).buttonStyle(.plain)
                .accessibilityLabel("Group tasks by " + boardFilters.grouping.rawValue)
                .accessibilityIdentifier("tasks.grouping")
            }
        }
    }

    /// "All tasks" and "Today" also take back a channel chosen before.
    private func showEverything(all everything: Bool) {
        boardFilters.channelSelection = nil
        boardFilters.all = everything
        expandSections()
    }

    private var filters: some View {
        HStack(spacing: 2) { filterControls }
            .padding(.leading, tabletPanel ? 15 : 16)
            .padding(.trailing, 5)
            .zIndex(1)
            .padding(.bottom, tabletPanel ? 1 : 4)
    }

    private var viewSelector: some View {
        HStack(spacing: tabletPanel ? 7 : 14) {
            filterButton("Today", showAll: false)
            filterButton("All", showAll: true)
        }
    }

    private func filterButton(_ title: String, showAll: Bool) -> some View {
        Button {
            if boardFilters.all != showAll { expandSections() }
            boardFilters.all = showAll
        } label: {
            Text(title)
                .font(.title3.weight(boardFilters.all == showAll ? (tabletPanel ? .medium : .semibold) : .regular))
                .foregroundStyle(boardFilters.all == showAll ? palette.ink : palette.muted)
                .lineLimit(1).minimumScaleFactor(0.85)
                .background(alignment: .bottom) {
                    if boardFilters.all == showAll {
                        Capsule().fill(palette.hover).frame(height: tabletPanel ? 4 : 5).offset(y: 1)
                    }
                }
                .frame(minWidth: tabletPanel ? 44 : nil, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(boardFilters.all == showAll ? .isSelected : [])
        .accessibilityIdentifier(showAll ? "tasks.all" : "tasks.today")
    }

    private var channelPicker: some View {
            Picker("Show tasks from", selection: Binding(
                get: { channelID },
                set: { boardFilters.channelSelection = $0.map(OCTaskBoardFilters.ChannelSelection.channel) ?? .all }
            )) {
                Label("All channels", systemImage: "tray.full").tag(String?.none)
                ForEach(channelChoices) { channel in
                    Label(channel.sidebarTitle, systemImage: channel.appearance.primary
                          ? "square.3.layers.3d" : channel.appearance.icon)
                        .tag(Optional(channel.id))
                }
            }
    }

    private var groupingPicker: some View {
        Picker("Group by", selection: filterBinding.grouping) {
            ForEach(OCTaskGrouping.allCases, id: \.self) { mode in
                Text(mode.rawValue).tag(mode).accessibilityIdentifier("tasks.grouping." + mode.rawValue)
            }
        }
        .pickerStyle(.inline)
    }

    private var channelMenu: some View {
        Menu {
            channelPicker
            if boardFilters.all { groupingPicker }
            Divider()
            projectActions
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: filterLabel).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(tabletPanel ? .footnote : .subheadline)
            .foregroundStyle(palette.muted)
            .frame(minWidth: tabletPanel ? 44 : nil, minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("Filter tasks by channel: \(filterLabel)")
        .accessibilityIdentifier("tasks.channel")
    }

    private var searchButton: some View {
        Button {
            boardFilters.search.toggle()
            if !boardFilters.search { searchFocused = false; boardFilters.query = "" }
        } label: {
            Image(systemName: boardFilters.search ? "xmark" : "magnifyingglass")
                .font(tabletPanel ? .subheadline : .body)
                .foregroundStyle(palette.muted)
                .ocIconSize().frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(boardFilters.search ? "Close task search" : "Search tasks")
        .accessibilityIdentifier("tasks.search")
    }

    private var searchField: some View {
        TextField("Search tasks…", text: filterBinding.query)
            .textFieldStyle(.plain)
            .padding(12)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .focused($searchFocused)
            .onAppear { searchFocused = true }
            .onSubmit { searchFocused = false }
            .accessibilityIdentifier("tasks.query")
            .ocOnEscape(page == nil) {
                if boardFilters.query.isEmpty { boardFilters.search = false; searchFocused = false }
                else { boardFilters.query = "" }
            }
    }

    enum OfflineNotice: Equatable {
        case noSnapshot, lastKnown, empty

        init?(online: Bool, directory: OCTaskDirectory?, showsEmptyState: Bool) {
            guard !online else { return nil }
            guard let directory else { self = .noSnapshot; return }
            self = directory.tasks.isEmpty && showsEmptyState ? .empty : .lastKnown
        }
    }

    @ViewBuilder private func taskRows(_ rows: OCTaskRows, sections: [OCTaskSection], activeCount: Int,
                                       tinted: Set<String>, raised: Set<String>) -> some View {
        let includesSchedules = boardFilters.all || !searchTerm.isEmpty
        let statusOrder = boardFilters.grouping == .status && !groupsByChannel
        let history = sections.dropFirst(activeCount).first { $0.id == "resolved" }
        let scheduledRows = directory.flatMap { directory in
            includesSchedules
                ? OCTaskSchedule.rows(schedules, in: directory, channelID: channelID, search: searchTerm)
                : nil
        } ?? []
        let empty = rows.open.isEmpty && rows.resolved.isEmpty && scheduledRows.isEmpty && !rows.hasOlderResolved
        let offlineNotice = OfflineNotice(online: workspace.isOnline, directory: directory,
                                          showsEmptyState: empty && searchTerm.isEmpty && !showingSuggestions)
        let offlineEmpty = offlineNotice == .empty
        if offlineEmpty {
            OCPaintedEmpty(scene: .offline, title: String(localized: "You’re offline"),
                           detail: String(localized: "Reconnect to see the latest tasks."))
                .accessibilityIdentifier("tasks.offline")
        } else if let offlineNotice {
            Label(offlineNotice == .noSnapshot ? String(localized: "Offline. Connect to load tasks.")
                  : String(localized: "Offline. Showing the last known tasks."), systemImage: "wifi.slash")
                .font(.footnote)
                .foregroundStyle(palette.muted)
                .accessibilityIdentifier("tasks.offline")
        } else if let issue {
            Button(action: refreshTasksManually) {
                Label(issue, systemImage: "arrow.clockwise")
                    .font(.footnote)
                    .foregroundStyle(palette.warn)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(!canRefresh)
            .accessibilityIdentifier("tasks.retry")
        } else if decisionScanIncomplete || workspace.missesDecisions {
            Button(action: refreshTasksManually) {
                Label("A task may be waiting for you, but it couldn’t be checked. Try again.", systemImage: "arrow.clockwise")
                    .font(.footnote)
                    .foregroundStyle(palette.warn)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(!canRefresh)
            .accessibilityIdentifier("tasks.decisions.retry")
        }
        if directory == nil {
            if issue == nil && workspace.isOnline { ProgressView("Loading tasks…").frame(maxWidth: .infinity).padding(.vertical, 38) }
        } else if empty && !offlineEmpty {
            if searchTerm.isEmpty {
                if !showingSuggestions {
                    if canRefresh, scheduleLoad == .loading, directory?.tasks.contains(where: { $0.session.parentID != nil }) == true {
                        ProgressView("Checking schedules…").frame(maxWidth: .infinity).padding(.vertical, 38)
                    } else {
                        emptyState
                    }
                }
            } else if issue == nil {
                if scheduleLoad.isLoaded(for: scheduleRead) {
                    emptyState
                } else if canRefresh && scheduleLoad != .failed {
                    ProgressView("Checking schedules…").frame(maxWidth: .infinity).padding(.vertical, 38)
                }
            }
        }
        if activeCount > 0 {
            animatedTasks(sections.prefix(activeCount), tinted: tinted, raised: raised)
        }
        ForEach(sections.dropFirst(activeCount).filter { $0.id != "resolved" }) { group in
            taskSection(group).id(group.id)
        }
        if statusOrder, let history { taskSection(history) }
        if !offlineEmpty && includesSchedules && scheduleLoad == .failed {
            Button { revision += 1 } label: {
                let title: LocalizedStringKey = workspace.isOnline ? "Couldn’t refresh schedules" : "Offline. Connect to refresh schedules."
                Label(title, systemImage: "arrow.clockwise")
                    .font(.footnote).foregroundStyle(palette.warn).frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(!canRefresh)
        }
        OCTaskSchedules(rows: scheduledRows, showChannel: channelID == nil, searching: !searchTerm.isEmpty) {
            schedulesSession = $0
        }
        if !statusOrder, let history { taskSection(history) }
        if rows.hasOlderResolved {
            Button {
                boardFilters.all = true
                expandSections()
                collapsed.remove("resolved")
            } label: {
                Label("View all tasks", systemImage: "clock.arrow.circlepath")
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.subheadline.weight(.medium))
            .accessibilityIdentifier("tasks.viewAll")
        }
    }

    private var emptyState: some View {
        Group {
            if searchTerm.isEmpty {
                OCPaintedEmpty(scene: .quiet, title: boardFilters.all ? String(localized: "No tasks yet") : String(localized: "No tasks for today"),
                               detail: String(localized: "Add a task below or start one from the conversation."))
            } else {
                ContentUnavailableView("No matching tasks", systemImage: "magnifyingglass",
                                       description: Text("Try another search or change the channel filter."))
                    .frame(maxWidth: .infinity)
            }
        }
        .accessibilityIdentifier("tasks.empty")
    }

    /// One lazy collection lets a task keep its identity across the
    /// active headings. All other sections use the original lazy rows.
    private func animatedTasks(_ sections: ArraySlice<OCTaskSection>, tinted: Set<String>, raised: Set<String>) -> some View {
        ForEach(boardItems(sections)) { item in
            Group {
                switch item {
                case .heading(let group, let expanded):
                    taskHeading(group, expanded: expanded)
                case .task(let task, let showChannel, let showStatus):
                    let lifted = raised.contains(task.id)
                    taskRow(task, showChannel: showChannel, showStatus: showStatus)
                        .background {
                            if tinted.contains(task.id) {
                                let shape = RoundedRectangle(cornerRadius: 14)
                                shape.fill(lifted ? (panel ? palette.sidebar : palette.background) : .clear)
                                    .shadow(color: .black.opacity(lifted ? 0.12 : 0), radius: 4, y: 2)
                                    .overlay { shape.fill(palette.accent.opacity(0.12)) }
                                    .padding(.horizontal, progressSplit ? 0 : -8)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
                            }
                        }
                        .zIndex(lifted ? 1 : 0)
                }
            }
            .id(item.id)
        }
    }

    private func taskSection(_ section: OCTaskSection) -> some View {
        let expanded = isExpanded(section)
        return Section {
            if expanded {
                ForEach(section.entries) { entry in
                    taskRow(entry.task, showChannel: channelID == nil && section.channel == nil,
                            showStatus: progressSplit || section.showStatus || entry.task.status == .stopped && !entry.task.isOpen)
                        .id(entry.id)
                }
            }
        } header: {
            taskHeading(section, expanded: expanded)
        }
    }

    private enum BoardItem: Identifiable {
        enum ID: Hashable {
            case heading(String), task(String)
        }

        case heading(OCTaskSection, expanded: Bool)
        case task(OCTaskRecord, showChannel: Bool, showStatus: Bool)

        var id: ID {
            switch self {
            case .heading(let group, _): .heading(group.id)
            case .task(let task, _, _): .task(task.id)
            }
        }
    }

    private func boardItems(_ sections: ArraySlice<OCTaskSection>) -> [BoardItem] {
        var items: [BoardItem] = []
        for section in sections {
            let expanded = isExpanded(section)
            items.append(.heading(section, expanded: expanded))
            if expanded {
                for task in section.rows {
                    items.append(.task(task, showChannel: channelID == nil && section.channel == nil,
                                       showStatus: progressSplit || section.showStatus || task.status == .stopped && !task.isOpen))
                }
            }
        }
        return items
    }

    private func taskHeading(_ section: OCTaskSection, expanded: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                if expanded { collapsed.insert(section.id) } else { collapsed.remove(section.id) }
            }
        } label: {
            OCTaskGroupHeading(title: section.title, count: section.rows.count, expanded: expanded,
                               icon: section.channel?.appearance.icon,
                               tint: section.channel.map { palette.channelTint($0.appearance.color) })
                .imageScale(tabletPanel ? .small : .medium)
        }
        .buttonStyle(.plain)
        .disabled(!searchTerm.isEmpty)
        .accessibilityIdentifier("tasks." + section.id)
    }

    private func taskRow(_ task: OCTaskRecord, showChannel: Bool, showStatus: Bool) -> some View {
        Button {
            searchFocused = false
            editorFocused.wrappedValue = false
            show(task)
        } label: {
            OCTaskRow(task: task, showChannel: showChannel, stale: issue != nil || !workspace.isOnline,
                      client: workspace.client, locations: workspace.taskLocationScope,
                      canRead: { [weak workspace] directory in workspace?.canReadTaskPreview(in: directory) == true },
                      showStatus: showStatus, tabletPanel: tabletPanel, duo: progressSplit, selected: isOpen(task),
                      unread: workspace.isNew(task.session), taskModels: workspace.taskModels)
                .ocGrows(task.id, in: frames)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("tasks.row." + task.id)
        .accessibilityHint("Show the task")
        .accessibilityAddTraits(isOpen(task) ? .isSelected : [])
        .contextMenu {
            Button("Open chat", systemImage: "bubble.left") {
                (app ?? taskPageApplication)?.releaseReaderChat(in: room)
                workspace.openTask(task, fromBoard: true)
            }
                .accessibilityIdentifier("tasks.openChat")
            Button("Files", systemImage: "folder") { fileSession = task.session }
            if workspace.isOnline {
                Divider()
                if task.session.parentID != nil, task.isOpen, task.status != .working, task.status != .needsYou {
                    Button("Mark as done", systemImage: "checkmark") {
                        perform { try await workspace.markDone(task.session) }
                    }
                }
                if task.status == .done, !task.session.needsReview, task.session.canKeepOpen {
                    Button("Not done yet", systemImage: "arrow.uturn.backward.circle") {
                        perform { try await workspace.keepOpen(task.session) }
                    }
                }
                if task.session.isMarkedUnread {
                    Button("Mark as read", systemImage: "envelope.open") {
                        if let write = workspace.clearUnreadMark(task.session) { perform { try await write.value } }
                    }
                } else if !task.session.hasUnseenReply, task.status != .working {
                    Button("Mark as unread", systemImage: "envelope.badge") {
                        let write = workspace.markUnread(task.session)
                        perform { try await write.value }
                    }
                }
                Button("Rename", systemImage: "pencil") { renaming = task.session }
                if task.status == .working {
                    Button("Stop task", systemImage: "stop.circle", role: .destructive) {
                        perform { try await workspace.stopTask(task.session) }
                    }
                }
            }
        }
    }

    /// The task whose page is open.
    private func isOpen(_ task: OCTaskRecord) -> Bool { page == task.id }

}

private struct OCTaskComposer: View {
    let channel: String
    let directory: String
    let parentID: String
    let client: OCSessionClient
    let start: @MainActor (OCTaskLaunch) async throws -> Void
    let online: Bool
    let voice: OCLiveCall?
    let tabletPanel: Bool
    let visible: Bool
    let canStartDictation: @MainActor () -> Bool
    let onDictate: @MainActor (OCDictation, OCDictation.Destination) -> Void
    let onSubmit: () -> Void
    @Binding var editorFocused: Bool
    @State private var state: OCTaskDraftState
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var focused: Bool

    init(scope: OCTaskDraftScope, channel: String, directory: String, client: OCSessionClient,
         start: @escaping @MainActor (OCTaskLaunch) async throws -> Void, online: Bool, voice: OCLiveCall?, tabletPanel: Bool,
         visible: Bool, editorFocused: Binding<Bool>, canStartDictation: @escaping @MainActor () -> Bool,
         onDictate: @escaping @MainActor (OCDictation, OCDictation.Destination) -> Void, onSubmit: @escaping () -> Void) {
        self.channel = channel
        self.directory = directory
        self.parentID = scope.parentID
        self.client = client
        self.start = start
        self.online = online
        self.voice = voice
        self.tabletPanel = tabletPanel
        self.visible = visible
        self.canStartDictation = canStartDictation
        self.onDictate = onDictate
        self.onSubmit = onSubmit
        _editorFocused = editorFocused
        _state = State(initialValue: OCTaskDraftState.open(scope))
    }

    private var dictating: Bool { state.dictation.busy }

    private var canSubmit: Bool {
        state.canLaunch && online && !state.dictation.sending && state.dictation.delivery == nil && !state.dictation.control.stopAfterCapture
            && ((dictating && state.dictation.canSend) || state.draft.pending != nil
                || !state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var dictationDestination: OCDictation.Destination {
        state.dictationDestination(start: start, onSubmit: onSubmit)
    }

    private var canRetryDictation: Bool {
        state.canWriteDraft && canStartDictation() && voice?.hasMicrophone != true
    }

    private func submit() {
        state.dictation.discardQuietTake()
        guard canSubmit else { return }
        focused = false
        if dictating { return state.dictation.send() }
        Task {
            if await state.submit({ try await start($0) }) {
                onSubmit()
            }
        }
    }

    private var submitButton: some View {
        Button(action: submit) {
            Group {
                if state.submitting { ProgressView().controlSize(.small) }
                else {
                    Image(systemName: state.draft.pending == nil ? "arrow.up" : "arrow.clockwise")
                        .font(.body.weight(.semibold))
                }
            }
            .frame(width: 38, height: 38)
            .foregroundStyle(palette.primaryButtonForeground)
            .background(palette.primaryButtonBackground.opacity(canSubmit || state.submitting ? 1 : 0.5), in: Circle())
            .frame(width: tabletPanel ? 44 : 38, height: tabletPanel ? 44 : 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .accessibilityLabel(state.draft.pending == nil ? "Start task" : "Retry task delivery")
        .accessibilityIdentifier("tasks.submit")
    }

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 7) {
            if let issue = state.issue {
                Text(issue).font(.footnote).foregroundStyle(palette.warn)
                    .accessibilityIdentifier("tasks.submitError")
                if !state.ready {
                    Button("Retry opening draft") { state.load() }
                        .font(.footnote.weight(.medium))
                } else if state.saveFailed {
                    Button("Retry saving draft") { state.save() }
                        .font(.footnote.weight(.medium))
                }
            } else if state.draft.pending != nil && !state.submitting {
                Text("Task delivery is unconfirmed. Retry to check the same task.")
                    .font(.footnote).foregroundStyle(palette.warn)
            } else if state.dictation.isSlow || state.dictation.sending {
                OCSlowDictation(sending: state.dictation.sending)
            } else if focused || !state.text.isEmpty {
                Text("Add to \(channel)").font(.footnote).foregroundStyle(palette.muted)
            }
            if state.dictation.control.canRetry, !state.dictation.busy {
                OCDictationKeptBar(dictation: state.dictation, enabled: visible, retryEnabled: canRetryDictation,
                                   idPrefix: "tasks.dictation.kept", retry: {
                    guard visible, canRetryDictation, state.dictation.control.canRetry else { return }
                    state.dictation.retry()
                    if state.dictation.busy { onDictate(state.dictation, dictationDestination) }
                })
            }
            HStack(spacing: 4) {
                TextField("Add a task…", text: $state.text,
                          prompt: Text("Add a task…").foregroundStyle(palette.muted), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(tabletPanel ? .callout : .body)
                    .lineLimit(1...4)
                    .focused($focused)
                    .disabled(!state.canWriteDraft)
                    .frame(minHeight: tabletPanel ? 44 : nil)
                    .accessibilityIdentifier("tasks.composer")
                    .ocShowsNewestWords(of: state.dictation)
                    .onSubmit(submit)
                    .ocShiftReturn()
                    // The multiline field otherwise keeps its old height until edited.
                    .id(typeSize)
                if state.draft.pending == nil {
                    OCDictationButton(api: client.api, directory: directory, dictation: state.dictation, context: parentID,
                                      enabled: visible && voice?.hasMicrophone != true && state.canWriteDraft
                                      && (online || dictating || state.dictation.control.canRetry),
                                      visible: visible, destination: dictationDestination,
                                      canStart: { canStartDictation() }, quietStops: true, onStart: {
                                          onDictate(state.dictation, dictationDestination)
                                      })
                        .accessibilityIdentifier("tasks.dictation")
                        .modifier(OCMutesLiveVoice(call: voice))
                }
                if !state.text.isEmpty || state.draft.pending != nil || dictating { submitButton }
            }
            .padding(.leading, 15)
            .padding(.trailing, tabletPanel ? 3 : 6)
            .padding(.vertical, tabletPanel ? 2 : 5)
            .glassEffect(.regular, in: .capsule)
        }
        .frame(maxWidth: 740)
        .padding(.horizontal, tabletPanel ? 15 : 16)
        .padding(.top, 7)
        .padding(.bottom, 9)
        .frame(maxWidth: .infinity)
        .onChange(of: focused) { _, value in editorFocused = value }
        .onChange(of: editorFocused) { _, value in if !value { focused = false } }
        .onDisappear { if focused { editorFocused = false } }
    }
}

/// Consume native invalidations without interrupting an in-flight read.
/// A burst needs at most one trailing refresh after the current one settles.
struct OCTaskRefresh<Signal: Equatable>: ViewModifier {
    let active: Bool
    let signal: Signal
    let refresh: @MainActor @Sendable () async -> Void
    @State private var pipe: AsyncStream<@MainActor @Sendable () async -> Void>.Continuation?
    @State private var owner: UUID?

    func body(content: Content) -> some View {
        content
            .onChange(of: signal) { _, _ in pipe?.yield(refresh) }
            .task(id: active) {
                guard active else { return }
                let ticket = UUID()
                let (stream, continuation) = AsyncStream<@MainActor @Sendable () async -> Void>.makeStream(
                    bufferingPolicy: .bufferingNewest(1)
                )
                owner = ticket
                pipe = continuation
                defer {
                    continuation.finish()
                    if owner == ticket { pipe = nil; owner = nil }
                }
                continuation.yield(refresh)
                for await read in stream {
                    guard !Task.isCancelled else { return }
                    await read()
                }
            }
    }
}
