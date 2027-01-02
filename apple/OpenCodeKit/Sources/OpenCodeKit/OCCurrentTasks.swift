import SwiftUI

/// Whether a pop-up is open. On the Mac, the click on its button that closes it also reaches
/// the button, which would open it again.
struct OCPopUp {
    var isShown = false {
        didSet { if oldValue, !isShown { closed = .now } }
    }
    private var closed: ContinuousClock.Instant?

    mutating func toggle() {
        #if os(macOS)
        if !isShown, let closed, ContinuousClock.now - closed < .milliseconds(300) { return }
        #endif
        isShown.toggle()
    }
}

struct OCPopUpChevron: View {
    let isShown: Bool
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(palette.muted)
            .rotationEffect(.degrees(isShown ? 180 : 0))
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: isShown)
            .accessibilityHidden(true)
    }
}

/// What this chat has going on, in a small pill under its name. Under Everything it also shows
/// requests from every project, and says when some projects couldn’t be checked for them.
struct OCTaskPill: View {
    @Environment(\.ocWindowRoom) private var room
    let app: OpenCodeApplication
    let thread: OCThread
    let step: OCStepPosition?
    let wide: Bool
    var hidesButton = false
    var reportsWatchBounds = true
    var presentationChanged: (Bool) -> Void = { _ in }
    @State private var quickView = OCPopUp()
    @State private var showsWidgetNeeds = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type

    private static let verticalPadding: CGFloat = 6
    private static let touchHeight: CGFloat = 44
    private static func titleLines(_ type: DynamicTypeSize) -> Int { type.isAccessibilitySize ? 2 : 1 }
    private var titleLines: Int { Self.titleLines(type) }

    /// Keep the floating pill clear of the first message or Earlier messages button.
    /// This space scrolls away with the history instead of taking room in the viewport.
    struct HistoryClearance: ViewModifier {
        let enabled: Bool
        @Environment(\.dynamicTypeSize) private var type

        static func needed(replyingToTask: Bool, readable: Bool, showsEarlier: Bool, loaded: Bool,
                           messages: [OCMessage]) -> Bool {
            !replyingToTask && (readable || showsEarlier || (loaded && messages.contains(where: OCConversationRows.hasInspection)))
        }

        func body(content: Content) -> some View {
            VStack(spacing: 0) {
                if enabled {
                    Text(verbatim: "0")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(OCTaskPill.titleLines(type), reservesSpace: true)
                        .padding(.vertical, OCTaskPill.verticalPadding)
                        .frame(minHeight: OCTaskPill.touchHeight)
                        .hidden().allowsHitTesting(false).accessibilityHidden(true)
                }
                content
            }
        }
    }

    private var tasks: [OCTaskRecord] {
        guard let workspace = app.workspace, workspace.isOnline else { return [] }
        return OCCurrentTasks.tasks(in: workspace.taskDirectory, channelID: thread.id)
    }

    private var needs: [OCNeed] {
        guard thread.session.appearance.primary, let workspace = app.workspace else { return [] }
        return OCNeed.visible(in: workspace)
    }

    var missesRequests: Bool {
        guard thread.session.appearance.primary, let workspace = app.workspace, workspace.isOnline else { return false }
        return workspace.incompleteDecisionDiscovery
    }

    var body: some View {
        let tasks = self.tasks
        let needs = self.needs
        let missesRequests = self.missesRequests
        let widgetRequest = app.widgetNeedsChannel == thread.id
        let listsNeeds = !needs.isEmpty || missesRequests || showsWidgetNeeds
        let isOnline = app.workspace?.isOnline == true
        let ownStep = isOnline && thread.working ? step : nil
        let ownWorkBeforeWaits = isOnline && thread.working && !tasks.isEmpty && tasks.allSatisfy { $0.status == .waiting }
        let hasPill = listsNeeds || !tasks.isEmpty || ownStep != nil
        // The last task can finish while the quick view is open.
        Group {
            if (!hidesButton && hasPill) || quickView.isShown || widgetRequest {
                let face = HStack(spacing: 8) {
                    if !needs.isEmpty {
                        OCTaskRing(status: .needsYou, size: 18)
                    } else if ownWorkBeforeWaits {
                        OCTaskRing(status: .working, size: 18)
                    } else if let shown = tasks.first(where: { $0.status == .working }) ?? tasks.first {
                        OCTaskRing(status: shown.status, work: shown.work, size: 18)
                    } else if ownStep != nil {
                        OCTaskRing(status: .working, size: 18)
                    }
                    if !isOnline, needs.isEmpty {
                        Text("Offline").foregroundStyle(palette.muted)
                    } else if !needs.isEmpty {
                        Text(verbatim: OCNeed.count(needs.count)).fontWeight(.semibold).lineLimit(titleLines)
                    } else if missesRequests && tasks.isEmpty && ownStep == nil {
                        Text("Some projects weren’t checked").fontWeight(.semibold).lineLimit(1)
                    } else if ownWorkBeforeWaits {
                        Text(verbatim: ownStep?.label ?? String(localized: "Working"))
                            .fontWeight(.semibold).lineLimit(titleLines)
                    } else {
                        words(tasks, ownStep: ownStep)
                    }
                    OCPopUpChevron(isShown: quickView.isShown)
                }
                .font(.subheadline)
                .foregroundStyle(palette.ink)
                .padding(.leading, 9).padding(.trailing, 12).padding(.vertical, Self.verticalPadding)
                .frame(minHeight: 34)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 17))
                .overlay { RoundedRectangle(cornerRadius: 17).strokeBorder(palette.border, lineWidth: 0.7) }
                .shadow(color: .black.opacity(0.1), radius: 6, y: 2)
                .frame(minHeight: Self.touchHeight)
                .contentShape(Rectangle())
                ZStack {
                    if hidesButton {
                        // An open or explicitly requested popover keeps its anchor, not a hidden button.
                        face.hidden().allowsHitTesting(false).accessibilityHidden(true)
                    } else {
                        Button {
                            thread.flushDraft()
                            quickView.toggle()
                        } label: { face }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .combine)
                        .accessibilityHint(listsNeeds ? (quickView.isShown ? "Hide what needs you" : "Show what needs you")
                                           : quickView.isShown ? "Hide the current tasks" : "Show the current tasks")
                        .accessibilityIdentifier("chat.pin")
                        .ocWatchBounds(.working, in: thread.id, when: reportsWatchBounds)
                    }
                }
                .popover(isPresented: $quickView.isShown, arrowEdge: .top) {
                    OCChatTasks(app: app, thread: thread, wide: wide, needsYou: listsNeeds) { task in
                        thread.flushDraft()
                        quickView.isShown = false
                        // Beside the chat, or as a page of the list where there is no room for both.
                        app.releaseReaderChat(in: room)
                        if room?.hasSideRoom == true { app.workspace?.openTask(task, fromBoard: false) }
                        else { app.showTask(task.id, room: room) }
                    } openChat: { channel in
                        thread.flushDraft()
                        quickView.isShown = false
                        app.releaseReaderChat(in: room)
                        app.workspace?.select(channel)
                        app.uncoverChat(in: room)
                        if !wide || app.tab != .tasks { app.tab = .chat }
                    }
                    .presentationCompactAdaptation(.popover)
                    .environment(\.duetPalette, palette)
                }
                .onChange(of: quickView.isShown) { _, shown in
                    if !shown { showsWidgetNeeds = false }
                    presentationChanged(shown)
                }
                .onDisappear { presentationChanged(false) }
                .frame(maxWidth: type.isAccessibilitySize ? .infinity : 320)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
            }
        }
        .onChange(of: widgetRequest, initial: true) { _, requested in
            guard requested else { return }
            showsWidgetNeeds = true
            quickView.isShown = true
            app.widgetNeedsChannel = nil
        }
    }

    @ViewBuilder private func words(_ tasks: [OCTaskRecord], ownStep: OCStepPosition?) -> some View {
        if tasks.count > 1 || tasks.first?.status == .waiting {
            Text(verbatim: OCChatHeader.counts(tasks) ?? "").fontWeight(.semibold).lineLimit(titleLines)
        } else if let task = tasks.first {
            Text(verbatim: task.title).fontWeight(.semibold).lineLimit(titleLines)
            if task.status == .needsYou {
                Text("Needs you").foregroundStyle(palette.warn).fixedSize()
            } else if let step = task.work.position {
                Text("\(step.current) of \(step.total)").monospacedDigit().foregroundStyle(palette.info).fixedSize()
                    .accessibilityLabel(Text(verbatim: step.label))
            }
        } else if let ownStep {
            Text(verbatim: ownStep.label).fontWeight(.semibold).monospacedDigit().lineLimit(titleLines)
        } else {
            Text(thread.session.appearance.primary ? "Nothing needs you" : "Nothing is running").foregroundStyle(palette.muted).lineLimit(titleLines)
        }
    }
}

/// The current tasks of a chat, each with its steps one tap away. It opens from the pill under
/// the chat's name on every device, and a larger window shows more of each task.
struct OCCurrentTasks: View {
    /// The steps of the chat itself, while it works through some.
    let own: OCTaskRecord?
    let tasks: [OCTaskRecord]
    let finished: [OCTaskRecord]
    let isOnline: Bool
    let wide: Bool
    let open: (OCTaskRecord) -> Void
    let models: OCTaskModels?
    @State private var expanded: String?
    @Environment(\.duetPalette) private var palette
    @ScaledMetric(relativeTo: .footnote) private var stepMark: CGFloat = 16
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(own: OCTaskRecord?, tasks: [OCTaskRecord], finished: [OCTaskRecord], isOnline: Bool, wide: Bool,
         models: OCTaskModels? = nil, open: @escaping (OCTaskRecord) -> Void) {
        self.own = own
        self.tasks = tasks
        self.finished = finished
        self.isOnline = isOnline
        self.wide = wide
        self.models = models
        self.open = open
        _expanded = State(initialValue: ((own.map { [$0] } ?? []) + tasks).first { $0.work.position != nil }?.id)
    }

    /// The tasks under way, the ones that wait for the owner first.
    static func tasks(in directory: OCTaskDirectory?, channelID: String) -> [OCTaskRecord] {
        let current = directory?.tasks.filter {
            $0.channel.id == channelID && $0.id != channelID
                && ($0.status == .working || $0.status == .needsYou || $0.status == .waiting)
        } ?? []
        return current
    }

    /// The last few tasks that finished today, the newest first.
    static func finished(in directory: OCTaskDirectory?, channelID: String, now: Date = .now,
                         calendar: Calendar = .current) -> [OCTaskRecord] {
        let today = directory?.tasks.filter {
            $0.channel.id == channelID && $0.id != channelID && $0.status == .done
                && $0.resolvedAt.map { calendar.isDate($0, inSameDayAs: now) } == true
        } ?? []
        return Array(today.sorted { ($0.resolvedAt ?? .distantPast) > ($1.resolvedAt ?? .distantPast) }.prefix(3))
    }

    static func emptyMessage(isOnline: Bool, hasCurrentTasks: Bool) -> String? {
        if !isOnline { return String(localized: "Offline") }
        return hasCurrentTasks ? nil : String(localized: "Nothing is running")
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            list
            ScrollView { list }
        }
        .frame(width: wide ? 520 : 350)
        .background(palette.surface)
        .presentationBackground(palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.pin.tasks")
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message = Self.emptyMessage(isOnline: isOnline, hasCurrentTasks: own != nil || !tasks.isEmpty) {
                Text(verbatim: message).foregroundStyle(palette.muted)
                    .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                    .accessibilityIdentifier("chat.pin.empty")
            } else {
                if let own {
                    row(own, title: String(localized: "This chat"))
                    if expanded == own.id { steps(own) }
                }
                ForEach(tasks) { task in
                    row(task, title: task.title)
                    if expanded == task.id { steps(task) }
                }
            }
            if isOnline && wide && !finished.isEmpty { doneToday }
        }
        .foregroundStyle(palette.ink)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var doneToday: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider().padding(.vertical, 6)
            Text("Finished today").font(.subheadline).foregroundStyle(palette.muted)
                .accessibilityAddTraits(.isHeader)
            ForEach(finished) { task in
                Button { open(task) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "checkmark").font(.footnote.weight(.medium)).foregroundStyle(palette.muted)
                            .frame(width: 21).accessibilityHidden(true)
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: task.title).lineLimit(type.isAccessibilitySize ? nil : 1)
                                .multilineTextAlignment(.leading)
                            OCSessionModelMark(session: task.session, models: models)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if let date = task.resolvedAt {
                            Text(date, format: .dateTime.hour().minute()).font(.subheadline).foregroundStyle(palette.muted).fixedSize()
                        }
                    }
                    .font(.callout)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Open task")
                .accessibilityIdentifier("chat.pin.done." + task.id)
            }
        }
    }

    private func row(_ task: OCTaskRecord, title: String) -> some View {
        // In the largest text the count goes under the words, so neither is cut off.
        let large = type.isAccessibilitySize, lines = large ? nil : 2
        return Button {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { expanded = expanded == task.id ? nil : task.id }
        } label: {
            HStack(spacing: 12) {
                OCTaskRing(status: task.status, work: task.work, size: 21)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title).font(.callout.weight(.semibold)).lineLimit(lines)
                    OCSessionModelQuietLine(session: task.session, models: models) {
                        if let line = task.line(reply: nil) {
                            Text(verbatim: task.status == .needsYou ? String(localized: "Needs you: \(line)") : line)
                                .font(.subheadline).lineLimit(lines)
                                .foregroundStyle(task.status == .needsYou ? palette.warn : palette.muted)
                        } else if !task.work.jobs.isEmpty {
                            OCTaskBackgroundLine(jobs: task.work.jobs).font(.subheadline).foregroundStyle(palette.muted)
                        } else {
                            Text(verbatim: task.status.title).font(.subheadline).foregroundStyle(task.status.tint(palette))
                        }
                    }
                    if large { count(task) }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                if !large { count(task) }
            }
            .padding(.vertical, 9)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(expanded == task.id ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("chat.pin.task." + task.id)
    }

    @ViewBuilder private func count(_ task: OCTaskRecord) -> some View {
        if let step = task.work.position {
            Text("\(step.current) of \(step.total)").font(.subheadline).monospacedDigit()
                .foregroundStyle(palette.muted).fixedSize()
                .accessibilityLabel(Text(verbatim: step.label))
        }
    }

    private func steps(_ task: OCTaskRecord) -> some View {
        let current = task.work.position == nil ? nil : task.work.current?.id
        return VStack(alignment: .leading, spacing: 9) {
            if wide, let summary = task.session.summary, summary != task.line(reply: nil) {
                Text(verbatim: summary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(task.work.planned) { step in
                let now = step.id == current
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    // Only the step that runs right now turns. The symbol behind the ring keeps it on the text's line.
                    let turns = now && task.status == .working
                    Image(systemName: step.status == "completed" ? "checkmark" : now ? "circle.inset.filled" : "circle")
                        .font(.footnote.weight(.medium)).foregroundStyle(now ? palette.info : palette.muted)
                        .opacity(turns ? 0 : 1)
                        .overlay { if turns { OCTaskRing(status: .working, work: task.work, size: stepMark) } }
                        .frame(width: 18)
                    Text(verbatim: step.content).fontWeight(now ? .semibold : .regular)
                        .foregroundStyle(now ? palette.ink : palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: step.content))
                .accessibilityValue(step.label)
            }
            if task.id != own?.id {
                Button { open(task) } label: {
                    Text(task.status == .needsYou ? "Answer" : "Open task").fontWeight(.semibold)
                        .padding(.horizontal, 16).frame(minHeight: 36)
                        .background(palette.hover, in: Capsule())
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.pin.open")
            }
        }
        .font(.subheadline)
        .padding(.leading, 33).padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
