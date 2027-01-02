import SwiftUI
#if os(iOS)
import UIKit
#endif

struct OCChatTopBar: ViewModifier {
    let app: OpenCodeApplication
    let thread: OCThread
    let showMenu: Bool
    let showsTasks: Bool
    var hidesTaskPill = false
    var isVisible = true
    let toggleSidebar: () -> Void
    var questionCoverChanged: (Bool) -> Void = { _ in }
    var headerHeightChanged: (CGFloat) -> Void = { _ in }
    @Environment(\.ocSplitWorkbench) private var split
    @State private var steps: OCStepPosition?
    @State private var headerCoversQuestion = false
    @State private var taskListShown = false

    private struct HeaderBounds: PreferenceKey {
        static var defaultValue: Anchor<CGRect>? { nil }
        static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
            value = nextValue() ?? value
        }
    }

    func body(content: Content) -> some View {
        content
            .safeAreaBar(edge: .top, spacing: 0) {
                OCChatHeader(app: app, thread: thread, showMenu: showMenu, toggleSidebar: toggleSidebar,
                             questionCoverChanged: { headerCoversQuestion = $0 }, sharedSteps: $steps)
                    .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeightChanged($0) }
                    .anchorPreference(key: HeaderBounds.self, value: .bounds) { $0 }
                    .ocWatchBounds(.header, in: thread.id, when: isVisible)
            }
            // The bar only takes hits inside its bounds. Anchor to its bottom,
            // but host the pill in the chat so its button is inside the hit area
            // without adding any height to the scroll view's inset.
            .overlayPreferenceValue(HeaderBounds.self) { bounds in
                if showsTasks, let bounds {
                    GeometryReader { geometry in
                        let header = geometry[bounds]
                        OCTaskPill(app: app, thread: thread, step: steps, wide: split,
                                   hidesButton: hidesTaskPill, reportsWatchBounds: isVisible,
                                   presentationChanged: { taskListShown = $0 })
                            .id(thread.id)
                            .frame(width: header.width)
                            .offset(x: header.minX, y: header.maxY)
                            .allowsHitTesting(isVisible).accessibilityHidden(!isVisible)
                    }
                }
            }
            .onChange(of: headerCoversQuestion || taskListShown, initial: true) { _, covered in
                questionCoverChanged(covered)
            }
            .onDisappear { questionCoverChanged(false) }
    }
}

struct OCChatHeader: View {
    @Environment(\.ocWindowRoom) private var room
    @Environment(\.ocDemo) private var demo
    @Environment(\.ocDemoMarked) private var demoMarked
    let app: OpenCodeApplication
    let thread: OCThread
    let showMenu: Bool
    let toggleSidebar: () -> Void
    var questionCoverChanged: (Bool) -> Void = { _ in }
    var sharedSteps: Binding<OCStepPosition?>? = nil
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.ocSplitWorkbench) private var split
    @Environment(\.ocHasTasksDock) private var hasTasksDock
    @Environment(\.ocCompactChatEditing) private var compactEditing
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var narrow = false
    @State private var availableWidth: CGFloat = 0
    @State private var actionWidth: CGFloat = 0
    @State private var renaming: OCSession?
    @State private var confirmsStop = false
    /// The details that open from a task's name.
    @State private var card = OCPopUp()
    /// Chosen on the card, and opened once that is gone.
    @State private var artifact: OCArtifactItem?
    @State private var localSteps: OCStepPosition?

    private var stepPosition: Binding<OCStepPosition?> { sharedSteps ?? $localSteps }
    private var steps: OCStepPosition? { stepPosition.wrappedValue }

    var showsBack: Bool { app.canGoBack(from: thread, in: room) }

    var task: OCTaskRecord? {
        guard let workspace = app.workspace else { return nil }
        // A task that is sliding away isn't the open one anymore and keeps its title until it is gone.
        let visit = app.visibleThread(in: room) === thread ? app.visibleTaskVisit(in: room)?.item : nil
        guard thread.session.parentID != nil || visit != nil,
              let marker = workspace.taskDirectory?.tasks.first(where: { $0.id == thread.id }) ?? visit else { return nil }
        let work = workspace.taskWork(thread.session).own(of: thread.session)
        let state = thread.loaded && thread.connected
            ? OCTaskStatus(session: thread.session, active: thread.working, hasDecision: thread.waitingForUser, work: work)
            : marker.nativeStatus
        return .init(session: thread.session, channel: marker.channel, status: state, decision: marker.decision,
                     work: work, wait: marker.wait)
    }

    private var tabletChrome: Bool {
        #if os(iOS)
        split && !narrow && !type.isAccessibilitySize && task == nil &&
            thread.session.parentID == nil && UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            bar
            if let demo, !demoMarked { OCDemoStrip(demo: demo).padding(.bottom, 6) }
        }
            // The Demo line has no glass of its own, so the words behind it must not show through.
            .background(palette.background.opacity(demo == nil || demoMarked ? 0.65 : 0.96)
                .mask(LinearGradient(stops:[.init(color:.black,location:0),
                                            .init(color:.black,location:demo == nil || demoMarked ? 0.5 : 0.92),
                                            .init(color:.clear,location:1)],startPoint:.top,endPoint:.bottom))
                .allowsHitTesting(false))
            .foregroundStyle(palette.ink)
            .modifier(OCTaskActions(thread: thread, workspace: app.workspace, renaming: $renaming, confirmsStop: $confirmsStop))
            .background { OCStepWatcher(thread: thread, position: stepPosition) }
            .onChange(of: thread.id) { card.isShown = false }
            .onChange(of: card.isShown || renaming != nil || confirmsStop, initial: true) { _, covered in
                questionCoverChanged(covered)
            }
            .onDisappear { questionCoverChanged(false) }
    }

    private var bar: some View {
        HStack(spacing: narrow ? 5 : 8) {
            if tabletChrome {
                // Leave room for the title before reserving a full matching lane.
                let leadingWidth = max(0, min(actionWidth, (availableWidth - 16 - 208) / 2))
                HStack(spacing: 8) {
                    leadingControl
                }
                .frame(minWidth: leadingWidth, alignment: .leading)

                heading.frame(maxWidth: .infinity)
            } else {
                leadingControl
                if split && !type.isAccessibilitySize {
                    // Give a longer channel name its space before balancing the trailing group.
                    let leading: CGFloat = showMenu || showsBack ? 52 : 0
                    let balance = min(actionWidth, availableWidth - actionWidth - 208)
                    Color.clear.frame(width: max(0, balance - leading - 8), height: 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                    Spacer(minLength: 0)
                } else if !narrow || task != nil {
                    Spacer(minLength: 0)
                }
                if let task { taskHeading(task) }
                else { heading }
                Spacer(minLength: 0)
            }
            actions.fixedSize().layoutPriority(2)
                .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { actionWidth = $0 }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width.rounded() } action: { availableWidth = $0 }
        .padding(.horizontal,narrow ? 10 : 14)
        .onGeometryChange(for:Bool.self) { $0.size.width < 385 } action: { narrow = $0 }
        .padding(.vertical, compactEditing ? 0 : 8)
    }

    @ViewBuilder private var leadingControl: some View {
        if showsBack {
            Button {
                guard app.visibleThread(in: room) === thread else { return }
                if app.visibleTaskVisit(in: room) != nil {
                    app.backFromTask(in: room, split: split)
                } else if thread.session.parentID != nil {
                    Task { await app.returnToParent(of: thread, in: room) }
                }
            } label: {
                Image(systemName: "chevron.backward").font(.body.weight(.medium))
                    .ocIconSize().frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityActivationPoint(.center)
            .accessibilityLabel(app.visibleTaskVisit(in: room)?.fromBoard == true ? "Back to tasks" : "Back to parent conversation")
            .accessibilityIdentifier("chat.parent")
        } else if showMenu {
            Button(action:toggleSidebar) {
                Image(systemName:"line.3.horizontal").font(.system(size:18))
                    .ocIconSize().frame(width:44,height:44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(),in:.circle)
            .accessibilityLabel("Channels and sidebar")
            .accessibilityIdentifier("conversation.sidebar")
        }
    }

    private func toggleCard() {
        thread.flushDraft()
        card.toggle()
    }

    @ViewBuilder private func detailsCard(_ task: OCTaskRecord) -> some View {
        if let workspace = app.workspace {
            NavigationStack {
                OCTaskDetail(workspace: workspace, item: task,
                             initialDecisions: workspace.taskDirectory?.decisions[task.id] ?? [],
                             onClose: { card.isShown = false },
                             onOpenThread: { if !split { app.tab = .chat } },
                             onOpenArtifact: { artifact = $0; card.isShown = false })
            }
            // The card has to be gone before the artifact can cover the window.
            .onDisappear {
                if let artifact { app.open(.artifact(artifact), room: room, from: thread) }
                artifact = nil
            }
            .frame(width: split ? 520 : 350)
            .frame(minHeight: 240, idealHeight: split ? 580 : 520)
            .presentationBackground(palette.background)
            .presentationCompactAdaptation(.popover)
            .environment(\.duetPalette, palette)
        }
    }

    private func taskHeading(_ task: OCTaskRecord) -> some View {
        Button(action: toggleCard) {
            HStack(spacing: 8) {
                VStack(spacing: 1) {
                    Text(verbatim: task.title).font(.headline).lineLimit(1)
                    taskSubtitle(task).font(.caption.weight(.medium)).lineLimit(1)
                }
                .multilineTextAlignment(.center)
                OCPopUpChevron(isShown: card.isShown)
            }
            .modifier(OCHeaderText())
            .padding(.horizontal, narrow ? 10 : 14)
            .padding(.vertical, 4)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 26))
        .accessibilityShowsLargeContentViewer { Text(verbatim: task.title + "\n" + taskValue(task)) }
        .accessibilityIdentifier("chat.task.title")
        .accessibilityLabel(Text(verbatim: task.title))
        .accessibilityValue(taskValue(task))
        .accessibilityHint(card.isShown ? "Hide task details" : "Show task details")
        .popover(isPresented: $card.isShown, arrowEdge: .top) { detailsCard(task) }
    }

    func taskValue(_ task: OCTaskRecord) -> String {
        let state = if task.status == .working, let steps {
            task.status.displayTitle(for: task.session) + ", " + steps.label
        } else {
            task.stateLabel
        }
        return task.project.map { $0 + ", " + state } ?? state
    }

    /// Whose task it is, then the step under way or how the task stands.
    private func taskSubtitle(_ task: OCTaskRecord) -> some View {
        let step = task.status == .working ? steps : nil
        // A long project name is cut short, so that the state stays whole.
        return HStack(spacing: 0) {
            if let project = task.project { Text(verbatim: project) }
            Text(verbatim: (task.project == nil ? "" : " · ") + (step?.label ?? task.stateLabel))
                .monospacedDigit().layoutPriority(1)
        }
        .foregroundStyle(step == nil ? task.status.tint(palette) : palette.info)
    }

    private var status: String? {
        if thread.waitingForUser { return "Needs you" }
        if thread.session.parentID != nil, thread.working, let steps { return steps.label }
        if thread.working { return "Working" }
        // The pill under the header counts a project's tasks.
        if thread.session.parentID != nil, thread.runningChildren > 0 { return "\(thread.runningChildren) running" }
        return nil
    }

    /// What tasks are doing: "1 working, 1 needs you".
    static func counts(_ tasks: [OCTaskRecord]) -> String? {
        let working = tasks.count { $0.status == .working }
        let needsInput = tasks.count { $0.status == .needsYou }
        let waiting = working == 0 ? tasks.count { $0.status == .waiting } : 0
        var parts: [String] = []
        if working > 0 { parts.append(String(localized: "\(working) working")) }
        if waiting > 0 { parts.append(String(localized: "\(waiting) waiting")) }
        if needsInput > 0 { parts.append(needsInput == 1 ? String(localized: "1 needs you") : String(localized: "\(needsInput) need you")) }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    private var heading: some View {
        let row = thread.session
        let style = row.appearance
        let brandOnly = style.primary && status == nil
        return Button {
            thread.flushDraft()
            app.chooseChannelPill(in: thread, split: split, room: room)
        } label: {
            HStack(spacing:8) {
                if style.primary {
                    UnboundEmblemMedallion(size: tabletChrome ? 38 : 32, isWorking: thread.working)
                } else if tabletChrome {
                    ChannelBadge(icon: style.icon, color: style.color, size: 30)
                        .accessibilityHidden(true)
                } else if !narrow || !showMenu {
                    ChannelListGlyph(icon:style.icon,color:style.color,size:19)
                }
                if !style.primary || status != nil {
                    VStack(alignment:.leading,spacing:1) {
                        Text(verbatim:row.sidebarTitle).font(.headline).lineLimit(1)
                        if let status {
                            Text(verbatim:status).font(.caption).lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .foregroundStyle(thread.waitingForUser ? palette.warn : palette.muted)
                        }
                    }
                }
            }
            .modifier(OCHeaderText())
            .padding(.leading, brandOnly ? (tabletChrome ? 9 : 7) : narrow || tabletChrome ? 10 : 14)
            .padding(.trailing, brandOnly ? (tabletChrome ? 9 : 7) : narrow ? 10 : 14)
            .frame(minHeight: tabletChrome && brandOnly ? 56 : 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(),in:.rect(cornerRadius:28))
        .accessibilityShowsLargeContentViewer { Text(verbatim: [row.sidebarTitle, status].compactMap(\.self).joined(separator: "\n")) }
        .accessibilityIdentifier("conversation.project")
        .accessibilityLabel(Text(verbatim:row.sidebarTitle))
        .accessibilityValue(Text(verbatim:status ?? ""))
        .accessibilityHint("Open settings")
    }

    @ViewBuilder private var actions: some View {
        if task != nil {
            HStack(spacing: 0) {
                Menu {
                    Button("Task details", systemImage: "info.circle") { card.isShown = true }
                        .accessibilityIdentifier("chat.task.details")
                    if let choice = thread.messageDeletions.recovery {
                        Button("Restore deleted message", systemImage: "arrow.uturn.backward") {
                            Task { await thread.restoreMessage(choice) }
                        }
                        .disabled(thread.messageDeletions.writing || !thread.connected)
                        .accessibilityIdentifier("chat.task.restoreMessage")
                    }
                    if let task, let workspace = app.workspace, workspace.isOnline {
                        if task.session.parentID != nil, task.isOpen, task.status != .working, task.status != .needsYou {
                            Button("Mark as done", systemImage: "checkmark") {
                                Task {
                                    do { try await workspace.markDone(task.session) }
                                    catch { thread.error = OCServerSelection.explain(error) }
                                }
                            }
                            .accessibilityIdentifier("chat.task.done")
                        }
                        if task.status == .done, task.session.canKeepOpen {
                            Button("Not done yet", systemImage: "arrow.uturn.backward.circle") {
                                Task {
                                    do { try await workspace.keepOpen(task.session) }
                                    catch { thread.error = OCServerSelection.explain(error) }
                                }
                            }
                            .accessibilityIdentifier("chat.task.keepOpen")
                        }
                        Button("Rename", systemImage: "pencil") { renaming = task.session }
                        if task.status == .working {
                            Button("Stop task", systemImage: "stop.circle", role: .destructive) { confirmsStop = true }
                        }
                        Divider()
                    }
                    if showMenu { Button("Show sidebar", systemImage: "sidebar.left", action: toggleSidebar) }
                    Button("Files", systemImage: "folder") { app.present(.files) }
                    Button("Changes", systemImage: "arrow.triangle.branch") { app.present(.changes) }
                    Button("Commands and skills", systemImage: "command") { app.present(.commands) }
                    Button("Connections", systemImage: "square.grid.2x2") { app.present(.connections, room: room) }
                    Button("Settings", systemImage: "gearshape") { app.settings() }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 18)).ocIconSize().frame(width: 44, height: 44).contentShape(Circle())
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                .accessibilityLabel("Task options")
                .accessibilityIdentifier("chat.task.menu")
                // Use the same checklist when the task covers the dock or there is no other header.
                if split ? (app.workspace?.shownOrigin == nil || app.workspace?.shownOrigin === thread) : showsBack && !hasTasksDock {
                    OCTasksButton(app: app)
                }
            }
            .glassEffect(.regular.interactive(), in: .capsule)
        } else if let workspace = app.workspace {
            OCWorkspaceActions(app: app, workspace: workspace, thread: thread, tabletChrome: tabletChrome,
                               showsTaskControl: showsBack && !hasTasksDock)
        }
    }
}

/// The name and the status stay in the header's one row. A long press shows them large.
private struct OCHeaderText: ViewModifier {
    func body(content: Content) -> some View { content.dynamicTypeSize(...DynamicTypeSize.xLarge) }
}

/// What the pill's quick view lists. It reads the messages here, so a streaming reply
/// doesn't lay out the header again while the pop-up is open.
struct OCChatTasks: View {
    @Environment(\.ocWindowRoom) private var room
    let app: OpenCodeApplication
    let thread: OCThread
    let wide: Bool
    /// Something waits in any project, or some couldn’t be checked. Only Everything’s pill says so.
    let needsYou: Bool
    let open: (OCTaskRecord) -> Void
    let openChat: (OCSession) -> Void
    /// The list stays until the pop-up closes, also when its last question is answered.
    @State private var listsNeeds: Bool
    @State private var height: CGFloat?
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    init(app: OpenCodeApplication, thread: OCThread, wide: Bool, needsYou: Bool,
         open: @escaping (OCTaskRecord) -> Void, openChat: @escaping (OCSession) -> Void) {
        self.app = app
        self.thread = thread
        self.wide = wide
        self.needsYou = needsYou
        self.open = open
        self.openChat = openChat
        _listsNeeds = State(initialValue: needsYou)
    }

    var body: some View {
        let directory = app.workspace?.taskDirectory
        let isOnline = app.workspace?.isOnline == true
        let tasks = isOnline ? OCCurrentTasks.tasks(in: directory, channelID: thread.id) : []
        Group {
            if listsNeeds, let workspace = app.workspace, isOnline || !workspace.pendingApprovals.isEmpty {
                needs(workspace, current: tasks.filter { $0.status != .needsYou })
            } else {
                OCCurrentTasks(own: own, tasks: tasks, finished: OCCurrentTasks.finished(in: directory, channelID: thread.id),
                               isOnline: isOnline, wide: wide, models: app.workspace?.taskModels, open: open)
            }
        }
        .onChange(of: needsYou) { _, value in if value { listsNeeds = true } }
    }

    /// What needs you in every project, then Everything's other current tasks.
    private func needs(_ workspace: OCWorkspace, current: [OCTaskRecord]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                OCNeedsYou(workspace: workspace, wide: wide, hereID: thread.id, openChat: openChat) { review, author in
                    let item = review.openingItem(author: author)
                    guard app.workspace === workspace, workspace.showsArtifactDelivery(item.delivery) else { return }
                    thread.flushDraft()
                    dismiss()
                    app.open(.artifact(item), room: room, from: thread)
                }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                let own = self.own
                if own != nil || !current.isEmpty {
                    Divider().padding(.horizontal, 16)
                    OCCurrentTasks(own: own, tasks: current, finished: [], isOnline: workspace.isOnline, wide: wide,
                                   models: workspace.taskModels, open: open)
                }
            }
            .foregroundStyle(palette.ink)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: wide ? 520 : 350)
        #if os(macOS)
        // The pop-up follows the list as rows unfold, up to what fits a small window.
        .frame(height: height.map { min($0, 600) })
        #else
        .frame(idealHeight: height, maxHeight: height)
        #endif
        .background(palette.surface)
        .presentationBackground(palette.surface)
    }

    /// The work this chat is doing itself. The chat on screen knows its newest steps first.
    private var own: OCTaskRecord? {
        guard thread.working, let workspace = app.workspace,
              let steps = OCSessionTodo.latest(thread.rows, boundary: thread.session.raw["revert"]["messageID"].string),
              OCStepPosition(steps) != nil else { return nil }
        var work = workspace.taskWork(thread.session).own(of: thread.session)
        work.steps = steps
        return .init(session: thread.session, channel: thread.session,
                     status: OCTaskStatus(session: thread.session, active: true, hasDecision: thread.waitingForUser),
                     decision: nil, work: work)
    }
}

/// What a task’s menu asks before it changes the task.
private struct OCTaskActions: ViewModifier {
    let thread: OCThread
    let workspace: OCWorkspace?
    @Binding var renaming: OCSession?
    @Binding var confirmsStop: Bool

    func body(content: Content) -> some View {
        if let workspace {
            content
                .ocRename($renaming, in: workspace) { thread.error = $0 }
                .confirmationDialog("Stop this task?", isPresented: $confirmsStop, titleVisibility: .visible) {
                    Button("Stop task", role: .destructive) {
                        Task {
                            var problem: String?
                            let recover = thread.working
                            do { try await workspace.stopTask(thread.session, recoveringIn: recover ? thread : nil) }
                            catch { problem = OCServerSelection.explain(error) }
                            if !recover || problem != nil { await thread.synchronize() }
                            if let problem { thread.error = problem }
                        }
                    }
                }
        } else {
            content
        }
    }
}

extension EnvironmentValues {
    @Entry var ocSplitWorkbench = false
    @Entry var ocHasTasksDock = false
}

struct OCWorkspaceActions: View {
    @Environment(\.ocWindowRoom) private var sceneRoom
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    var thread: OCThread? = nil
    var tabletChrome = false
    var showsTaskControl = false
    @AppStorage(OCOwnerName.key) private var ownerName = ""
    @Environment(\.duetPalette) private var palette
    @Environment(\.ocSplitWorkbench) private var split

    var body: some View {
        let connectionsOpen = app.isPaneOpen(.connections, in: thread, room: sceneRoom)
        HStack(spacing:0) {
            Button { app.present(.connections, in: thread, room: sceneRoom) } label: {
                Image(systemName:"square.grid.2x2").ocIconSize().modifier(OCPanelButton(isOpen: connectionsOpen))
            }
            .accessibilityAddTraits(connectionsOpen ? .isSelected : [])
            .accessibilityLabel("Connections").accessibilityIdentifier("conversation.connections")
            .accessibilityActivationPoint(.center)
            Button { app.settings() } label: {
                Group {
                    if let initials = OCOwnerName.initials(ownerName) {
                        // Only an open panel's button is filled in.
                        Text(verbatim: initials).font(.system(size: 13, weight: .semibold))
                            .frame(width: 32, height: 32)
                            .overlay(Circle().strokeBorder(palette.muted.opacity(0.6), lineWidth: 1))
                    } else {
                        Image(systemName: "person.crop.circle").font(.system(size: 20))
                    }
                }
                .frame(width: 44, height: 44).contentShape(Circle())
            }
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("conversation.settings")
            .accessibilityActivationPoint(.center)
            .accessibilityHint("Touch and hold for shortcuts")
            .contextMenu {
                let channel = thread ?? workspace.boardThread
                Button(channel?.session.settingsTitle ?? "Channel settings", systemImage: "slider.horizontal.3") { app.present(.channel, in: channel) }
                Button("Artifacts",systemImage:"rectangle.on.rectangle") { app.choose(.make, room: sceneRoom) }
                Button("Computer",systemImage:"laptopcomputer") { app.choose(.sessions, room: sceneRoom) }
                Button("Schedules",systemImage:"calendar.badge.clock") { app.present(.schedules, in: thread) }
                Button("Files",systemImage:"folder") { app.present(.files, in: thread) }
                Button("Changes",systemImage:"arrow.triangle.branch") { app.present(.changes, in: thread) }
                Button("Search",systemImage:"magnifyingglass") { app.present(.search, in: thread) }
                Divider()
                Button("New channel",systemImage:"plus") { app.present(.newChannel) }
                Button("Settings",systemImage:"gearshape") { app.settings() }
            }
            if split || showsTaskControl { OCTasksButton(app: app) }
        }
        .font(.system(size:18))
        .buttonStyle(.plain)
        .padding(.horizontal, tabletChrome ? 1 : 3).padding(.vertical, 1)
        .glassEffect(.regular,in:.capsule)
    }
}

/// The checklist in a header, either beside the chat or when a task covers the dock.
struct OCTasksButton: View {
    @Environment(\.ocWindowRoom) private var room
    let app: OpenCodeApplication
    @AppStorage("unbound.tablet.taskPanel") private var remembersTasks = true
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ocSplitWorkbench) private var split

    private var openCount: Int {
        guard let workspace = app.workspace, let thread = workspace.boardThread else { return 0 }
        return workspace.openTaskCount(for: thread.session)
    }

    var body: some View {
        Button {
            app.workspace?.saveDrafts()
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                #if os(iOS)
                let savesPreference = app.widgetActivityVisit == nil
                #endif
                app.toggleTasks(in: room)
                #if os(iOS)
                if savesPreference, split, UIDevice.current.userInterfaceIdiom == .pad { remembersTasks = app.showsTasks(in: room) }
                #endif
            }
        } label: {
            Image(systemName: "checklist").font(.system(size: 18)).ocIconSize()
                .modifier(OCPanelButton(isOpen: app.showsTasks(in: room)))
                .overlay(alignment: .topTrailing) {
                    if openCount > 0 {
                        Text(openCount > 99 ? "99+" : String(openCount)).font(.caption2.monospacedDigit().weight(.semibold))
                            .accessibilityHidden(true)
                            .foregroundStyle(palette.badgeInk).padding(.horizontal, 4)
                            .frame(minWidth: 17, minHeight: 17)
                            .background(palette.countFill, in: Capsule())
                            .ocIconSize()
                            .offset(x: 1, y: -1)
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Tasks")
        .accessibilityHint(app.canReturnToTasks(in: room) ? "Back to tasks" : app.showsTasks(in: room) ? "Hides the task panel" : "Shows the task panel")
        .accessibilityValue(DuetFloatingTabBar.openTaskText(openCount))
        .accessibilityIdentifier("dock.tasks")
        .accessibilityActivationPoint(.center)
        .accessibilityAddTraits(app.showsTasks(in: room) ? .isSelected : [])
    }
}

/// How a header button looks while the panel it opens is on screen.
private struct OCPanelButton: ViewModifier {
    let isOpen: Bool
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content
            .foregroundStyle(isOpen ? palette.background : palette.ink)
            .frame(width: 36, height: 36)
            .background(isOpen ? palette.ink : .clear, in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

struct OCChannelDesign: View {
    @Binding var style: OCSidebarPresentation
    /// Left out where the name is asked for elsewhere.
    var name: Binding<String>?
    /// A task has a name of its own but no icon.
    var showsIcon = true
    @State private var search = ""
    @Environment(\.duetPalette) private var palette

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                if showsIcon {
                    ChannelBadge(icon: style.icon, color: style.color, size: 72).accessibilityHidden(true)
                    colors
                }
                if let name {
                    TextField("Name", text: name, prompt: Text("Name").foregroundStyle(palette.muted))
                        .submitLabel(.done).ocField()
                        .accessibilityIdentifier("channel.design.name")
                }
                if showsIcon {
                    OCSettingsSearchField(prompt: String(localized: "Search for an icon"), query: $search, id: "channel.design.search")
                    icons
                }
            }
            .padding(22).frame(maxWidth: 530)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.background)
        .navigationTitle(!showsIcon ? "Name" : name == nil ? "Icon" : "Name and icon")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var colors: some View {
        // Ten in one row are too small to tap on an iPhone.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) { colorDots(DuetChannelIconCatalog.colors) }
            VStack(spacing: 4) {
                let half = DuetChannelIconCatalog.colors.count / 2
                HStack(spacing: 0) { colorDots(Array(DuetChannelIconCatalog.colors.prefix(half))) }
                HStack(spacing: 0) { colorDots(Array(DuetChannelIconCatalog.colors.dropFirst(half))) }
            }
        }
    }

    private func colorDots(_ colors: [String]) -> some View {
            ForEach(colors, id: \.self) { color in
                let selected = style.color == color
                Button { style.color = color } label: {
                    Circle().fill(palette.channelTint(color)).frame(width: 28, height: 28)
                        .overlay {
                            if selected {
                                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(palette.background)
                            }
                        }
                        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(color.capitalized)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
    }

    @ViewBuilder private var icons: some View {
        let found = DuetChannelIconCatalog.symbols(matching: search)
        if found.isEmpty {
            ContentUnavailableView.search(text: search)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52))], spacing: 12) {
                ForEach(found, id: \.self) { icon in
                    let selected = style.icon == icon
                    Button { style.icon = icon } label: {
                        // A symbol such as the checked box says "selected" by itself.
                        ChannelBadge(icon: icon, color: style.color, size: 42).accessibilityHidden(true)
                            .padding(3)
                            .overlay {
                                if selected {
                                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                                        .strokeBorder(palette.channelTint(style.color), lineWidth: 2)
                                }
                            }
                            .frame(maxWidth: .infinity, minHeight: 48).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(DuetChannelIconCatalog.name(for: icon))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }
}

struct OCEditChannelDesign: View {
    let workspace: OCWorkspace
    let session: OCSession
    private let isSheet: Bool
    private let colorSaved: ((String, String) -> Void)?
    @State private var style: OCSidebarPresentation
    @State private var name: String
    @State private var problem: String?
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    init(workspace: OCWorkspace, session: OCSession, isSheet: Bool = false,
         colorSaved: ((String, String) -> Void)? = nil) {
        self.workspace = workspace
        self.session = session
        self.isSheet = isSheet
        self.colorSaved = colorSaved
        _style = State(initialValue:session.appearance)
        _name = State(initialValue:session.displayName)
    }

    private var title: String { name.trimmingCharacters(in:.whitespacesAndNewlines) }
    private var renamed: Bool { title != session.displayName }
    private var canSave: Bool { !saving && !title.isEmpty && (renamed || style != session.appearance) }

    nonisolated static func hasChanges(name: String, style: OCSidebarPresentation, session: OCSession) -> Bool {
        name != session.displayName || style != session.appearance
    }

    var body: some View {
        OCChannelDesign(style:$style,name:$name,showsIcon:session.isSidebarRoot)
            .safeAreaInset(edge:.bottom) {
                if let problem { Text(problem).font(.footnote).foregroundStyle(.red).padding(12) }
            }
            .disabled(saving)
            .toolbar {
                ToolbarItem(placement:.confirmationAction) {
                    Button("Save", systemImage: "checkmark", action: save)
                    #if os(macOS)
                    .labelStyle(.titleOnly)
                    #else
                    .labelStyle(.iconOnly)
                    #endif
                    .disabled(!canSave)
                    .accessibilityIdentifier("channel.design.save")
                }
            }
            .ocEditingPage(changed: Self.hasChanges(name: name, style: style, session: session), busy: saving, showsCancel: isSheet)
    }

    private func save() {
        guard canSave else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                if renamed { try await workspace.rename(session, to: title) }
                if style != session.appearance { try await workspace.style(session, as: style) }
                if style.color != session.appearance.color { colorSaved?(session.appearance.color, style.color) }
                dismiss()
            } catch { problem = OCServerSelection.explain(error) }
        }
    }
}
