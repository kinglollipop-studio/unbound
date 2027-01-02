import SwiftUI

extension OCTaskStatus {
    func tint(_ palette: DuetPalette) -> Color {
        switch self {
        case .needsYou, .failed: palette.warn
        case .working: palette.info
        case .done: palette.ok
        case .idle, .waiting, .stopped: palette.muted
        }
    }
}

struct OCTaskGroupHeading: View {
    let title: String
    let count: Int
    let expanded: Bool
    var icon: String?
    var tint: Color?
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 8) {
            if let icon {
                Image(systemName: icon).ocIconSize()
                    .foregroundStyle(tint ?? palette.muted)
                    .frame(width: 20)
                    .accessibilityHidden(true)
            }
            Text("\(title) · \(count)").font(.subheadline.weight(.medium))
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
        }
        .foregroundStyle(palette.muted)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// One task: what it is doing, what it needs, its files and its latest answer.
/// It is a page inside the list of tasks, or a card over the task's own chat.
struct OCTaskDetail: View {
    let workspace: OCWorkspace
    let item: OCTaskRecord
    let initialDecisions: [OCTaskDecision]
    /// Set on a page in the list, which knows the tasks beside this one.
    var pages: OCTaskPages? = nil
    /// Set on the card over the chat, which draws its own header.
    var onClose: (() -> Void)? = nil
    /// Shows the chat after the project was chosen from the menu.
    let onOpenThread: () -> Void
    let onOpenArtifact: (OCArtifactItem) -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    /// A chat or another tab covers this page, which stays as it was behind it.
    @Environment(\.ocOutOfSight) private var outOfSight
    static func canFollow(phase: ScenePhase, online: Bool, outOfSight: Bool) -> Bool {
        !outOfSight && OCWorkspaceTaskReader.canRead(phase: phase, online: online)
    }
    private var follows: Bool {
        Self.canFollow(phase: phase, online: workspace.isOnline, outOfSight: outOfSight)
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var session: OCSession?
    @State private var loadedProgress: (boundary: OCValue, idle: Date?, value: OCTaskProgress)?
    @State private var decisions: [OCTaskDecision]?
    @State private var activity: Bool?
    @State private var issues = ReadIssues()
    @State private var progressIssue: String?
    @State private var problem: String?
    @State private var busy = false
    /// A read in the chat can clear the workspace gate before this page catches up.
    @State private var needsContinuationRead = false
    @State private var revision = 0
    @State private var lastRefresh: RefreshScope?
    @State private var pullRefresh: PullRefresh?
    @State private var files = false
    @State private var stops = false
    @State private var deletes = false
    @State private var renaming: OCSession?
    @State private var openSteps: Set<String> = []
    @State private var artifactShelf = ArtifactShelf()
    @State private var showingMetadata = false
    @State private var showingChanges = false
    @State private var modelLineLoad: ModelLineLoad?

    private struct ProgressScope: Equatable {
        let updated, idle: Date?
        let revert: OCValue
        let active: Bool
        let revision: Int
    }

    private struct RefreshScope: Equatable {
        let request: Int
        let serverRevision: UInt64
        let epoch: UInt64
    }

    private struct ArtifactScope: Equatable {
        let revision: UInt64
        let progress: ProgressScope
    }

    struct ArtifactShelf {
        private(set) var items: [OCArtifactItem] = []
        private(set) var failed = false

        mutating func finish(_ items: [OCArtifactItem]?) {
            if let items, self.items != items { self.items = items }
            failed = items == nil
        }
    }

    struct PullRefresh {
        enum Read: Hashable, CaseIterable { case task, progress, artifacts, decisions }
        let revision: Int
        let completion: AsyncStream<Void>.Continuation
        private(set) var pending = Set(Read.allCases)

        init(revision: Int, completion: AsyncStream<Void>.Continuation) {
            self.revision = revision
            self.completion = completion
        }

        func canReadProgress(revision: Int) -> Bool {
            revision >= self.revision && !pending.contains(.task)
        }

        mutating func finish(_ read: Read, revision: Int) {
            // An earlier snapshot can still be in flight when the gesture asks for a new one.
            if read == .progress, !canReadProgress(revision: revision) { return }
            guard revision >= self.revision, pending.remove(read) != nil, pending.isEmpty else { return }
            completion.finish()
        }
    }

    private var current: OCSession { session ?? item.session }

    private struct ModelLineScope: Equatable {
        let model: OCModelReference?
        let directory: String?
        let revision: UInt64
        let needsClaudeNames: Bool
    }

    private struct ModelLineLoad {
        let scope: ModelLineScope
        let data: OCTaskModelLineData?
    }

    private var modelReference: OCModelReference? { workspace.taskModels.model(for: current) }

    private var modelLineScope: ModelLineScope {
        let directory = current.directory
        let revision = directory.map {
            max(workspace.catalogs.revision(.models, in: $0), workspace.catalogs.revision(.connections, in: $0))
        } ?? 0
        return ModelLineScope(model: modelReference, directory: directory, revision: revision,
                              needsClaudeNames: modelReference?.providerID == "claude-agent")
    }

    private var modelLine: OCTaskModelLine? {
        guard let scope = modelLineScope.model else { return nil }
        let data = modelLineLoad?.scope == modelLineScope ? modelLineLoad?.data : nil
        return OCTaskModelLineResolver.resolve(model: scope, data: data)
    }
    private var progress: OCTaskProgress? {
        guard let loadedProgress, loadedProgress.boundary == current.raw["revert"] else { return nil }
        return loadedProgress.value
    }
    @State private var finish = OCFinishMoment()
    /// The task was read since the app was last away or offline.
    @State private var fresh = false

    private struct FinishSign: Equatable {
        let status: OCTaskStatus
        let running: Bool
        let openSteps: Bool
        let live: Bool
    }

    struct ReadIssues {
        var task: String?
        var decisions: String?
        var notice: String? { task ?? decisions }

        func blocksAction(online: Bool, continuing: Bool) -> Bool {
            !online || task != nil || (!continuing && decisions != nil)
        }
    }

    private var stale: Bool { issues.blocksAction(online: workspace.isOnline, continuing: false) }

    private var work: OCTaskWork {
        var work = workspace.taskWork(current)
        if let progress { work.steps = progress.checklist }
        return work.own(of: current)
    }

    private var isRunning: Bool { work.isRunning(active: activity == true || workspace.active.contains(item.id)) }

    static func blocksRemoval(_ item: OCTaskRecord, activity: Bool?, running: Bool) -> Bool {
        running || (activity == nil && item.status == .working)
    }

    private var blocksRemoval: Bool {
        Self.blocksRemoval(item, activity: activity, running: isRunning)
    }

    /// The task ended, but the steps on screen are from before that.
    private var settling: Bool {
        guard let loadedProgress, progressIssue == nil, workspace.isOnline else { return false }
        return loadedProgress.idle != current.idleAt
    }

    private var wait: OCTaskWait? {
        guard let directory = workspace.taskDirectory else { return item.wait }
        return directory.tasks.first { $0.id == item.id }?.wait
    }

    private func status(_ work: OCTaskWork) -> OCTaskStatus {
        let native = OCTaskStatus(session: current,
                                  active: settling || (activity ?? (item.status == .working && item.work.jobs.isEmpty)),
                                  hasDecision: !(decisions ?? initialDecisions).isEmpty, work: work)
        return OCTaskRecord(session: current, channel: item.channel, status: native,
                            decision: nil, work: work, wait: wait).status
    }

    var body: some View {
        let work = self.work
        let status = self.status(work)
        let progressSession = current
        let scope = ProgressScope(updated: progressSession.updatedAt, idle: progressSession.idleAt, revert: progressSession.raw["revert"],
                                  active: activity == true, revision: revision)
        let readsProgress = pullRefresh?.canReadProgress(revision: revision) ?? true
        let refreshScope = RefreshScope(request: revision, serverRevision: workspace.taskRevision,
                                        epoch: workspace.taskConnectionEpoch)
        VStack(spacing: 0) {
            if let pages {
                OCTaskPageHeader(pages: pages) { taskMenu(status) }
                content(work, status: status)
                    #if os(iOS)
                    .simultaneousGesture(swipe(pages))
                    #endif
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        OCTaskPageFooter { openChat(typing: $0, status: status, work: work) }
                    }
            } else {
                cardHeader(status)
                content(work, status: status)
            }
        }
        .onChange(of: follows) { _, here in
            if !here {
                fresh = false
                lastRefresh = nil
                pullRefresh?.completion.finish()
            }
        }
        .onDisappear {
            lastRefresh = nil
            pullRefresh?.completion.finish()
        }
        .onChange(of: FinishSign(status: status, running: activity == true, openSteps: work.hasOpenSteps,
                                 live: fresh && phase == .active && !stale && progress != nil),
                  initial: true) { _, now in
            finish.see(now.status, running: now.running, openSteps: now.openSteps, live: now.live)
        }
        #if os(iOS)
        .sensoryFeedback(.impact(weight: .light), trigger: finish.count)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .background(palette.background)
        .foregroundStyle(palette.ink)
        .navigationDestination(isPresented: $showingChanges) {
            OCSessionChanges(api: workspace.api, sessionID: item.id).ocEscapeGoesBack()
        }
        .modifier(OCTaskRefresh(active: follows, signal: refreshScope) {
            await refreshTask(refreshScope)
            finishPullRead(.task, revision: refreshScope.request)
        })
        .modifier(OCTaskRefresh(active: follows, signal: refreshScope) {
            await refreshDecisions(epoch: refreshScope.epoch)
            finishPullRead(.decisions, revision: refreshScope.request)
        })
        .task(id: follows && readsProgress ? scope : nil) {
            guard follows, readsProgress else { return }
            repeat {
                do {
                    let idle = progressSession.idleAt
                    let snapshot = try await OCTaskProgress.read(workspace.client, session: progressSession)
                    try Task.checkCancellation()
                    if let observed = snapshot.observedModel {
                        workspace.taskModels.observe(observed, for: progressSession.id)
                    }
                    if progress != snapshot || loadedProgress?.idle != idle { loadedProgress = (scope.revert, idle, snapshot) }
                    progressIssue = nil
                } catch {
                    if !Task.isCancelled { progressIssue = OCServerSelection.explain(error) }
                }
                finishPullRead(.progress, revision: scope.revision)
                guard scope.active else { return }
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
            } while !Task.isCancelled
        }
        .task(id: follows ? workspace.taskModels.catalogRequest(for: current) : nil) {
            guard follows else { return }
            await workspace.taskModels.prepare(for: current)
        }
        .task(id: follows ? modelLineScope : nil) {
            guard follows else { return }
            let currentScope = modelLineScope
            guard currentScope.model != nil, let directory = currentScope.directory, !directory.isEmpty else {
                modelLineLoad = ModelLineLoad(scope: currentScope, data: nil)
                return
            }
            let data = await OCTaskModelDetailsReader.shared.read(
                api: workspace.api, directory: directory, revision: currentScope.revision,
                online: workspace.isOnline, needsClaudeNames: currentScope.needsClaudeNames)
            guard !Task.isCancelled, modelLineScope == currentScope else { return }
            modelLineLoad = ModelLineLoad(scope: currentScope, data: data)
        }
        .task(id: follows && workspace.isOnline ? ArtifactScope(revision: workspace.artifactRevision, progress: scope) : nil) {
            guard follows, workspace.isOnline else { return }
            let items = try? await OCArtifactLibrary(api: workspace.api).publishedItems(sessionID: item.id)
            guard !Task.isCancelled else { return }
            artifactShelf.finish(items)
            finishPullRead(.artifacts, revision: scope.revision)
        }
        .sheet(isPresented: $showingMetadata) {
            NavigationStack {
                metadata
                    .navigationTitle("Task information")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        OCFinishToolbarItem {
                            Button("Done") { showingMetadata = false }.ocCancelKey { showingMetadata = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 340)
            #endif
        }
        .sheet(isPresented: $files) {
            OCFiles(api: workspace.api, directory: current.directory ?? "", sessionID: item.id,
                    projectTitle: current.sidebarTitle)
        }
        #if os(iOS)
        .sensoryFeedback(trigger: status) { before, now in
            before == .working && now == .failed && !stale ? .warning : nil
        }
        #endif
        .ocRename($renaming, in: workspace) { problem = $0 }
        .confirmationDialog("Stop this task?", isPresented: $stops, titleVisibility: .visible) {
            Button("Stop task", role: .destructive) { perform { try await workspace.stopTask(current) } }
        }
        .confirmationDialog("Delete this task?", isPresented: $deletes, titleVisibility: .visible) {
            Button("Delete task", role: .destructive) {
                perform {
                    guard !blocksRemoval else { return }
                    try await workspace.delete(current)
                    leave()
                }
            }
            .disabled(blocksRemoval)
        } message: {
            Text("Its conversation is deleted for good. This can’t be undone.")
        }
    }

    // MARK: Content

    private func content(_ work: OCTaskWork, status: OCTaskStatus) -> some View {
        OCOpeningScrollView {
            VStack(alignment: .leading, spacing: 16) {
                heading(work, status: status)
                if !workspace.isOnline && (issues.notice != nil || progressIssue != nil || artifactShelf.failed) {
                    Label("Offline. Connect to refresh this task.", systemImage: "wifi.slash")
                        .font(.footnote).foregroundStyle(palette.muted)
                }
                if let issue = issues.notice { retry(issue) }
                if let progressIssue { retry(progressIssue) }
                shelf
                OCTaskTimeline(status: status, work: work, fallback: status.displayTitle(for: current),
                               hasNow: showsNow(status, work: work), moment: finish.count) {
                    decisionSection
                } now: {
                    latest(status, work: work)
                }
                nextStep(status)
                if let problem {
                    Text(verbatim: problem).font(.footnote).foregroundStyle(palette.warn)
                        .accessibilityIdentifier("tasks.progress.problem")
                }
            }
            .frame(maxWidth: 700, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, pages == nil ? 2 : 14)
            .padding(.bottom, 20)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await refreshOnPull() }
        .accessibilityIdentifier((pages == nil ? "tasks.detail." : "tasks.progress.") + item.id)
    }

    private func heading(_ work: OCTaskWork, status: OCTaskStatus) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if pages != nil {
                Text(verbatim: title).font(.title2.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("tasks.progress.title")
            }
            if let line = modelLine {
                OCTaskModelDetailLine(line: line)
                    .accessibilityIdentifier(pages == nil ? "tasks.detail.model" : "tasks.progress.model")
            } else {
                // Keep the line's room before the model is known so it cannot move what follows.
                Text(verbatim: "0").font(.subheadline).lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden().accessibilityHidden(true)
                    .accessibilityIdentifier(pages == nil ? "tasks.detail.model" : "tasks.progress.model")
            }
            if let summary = current.summary {
                Text(verbatim: summary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("tasks.progress.summary")
            }
            Group {
                if follows {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        metaLine(work, status: status, now: context.date)
                    }
                } else {
                    metaLine(work, status: status, now: .now)
                }
            }
            .accessibilityIdentifier(pages == nil ? "tasks.detail.status" : "tasks.progress.status")
        }
    }

    private func metaLine(_ work: OCTaskWork, status: OCTaskStatus, now: Date) -> some View {
        meta(work, status: status, now: now)
            .font(.subheadline)
            .contentTransition(.numericText())
            .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: work.finished)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// "Working, step 4 of 5 · Updated 1 min ago · Website"
    private func meta(_ work: OCTaskWork, status: OCTaskStatus, now: Date) -> Text {
        let record = OCTaskRecord(session: current, channel: item.channel, status: status, decision: nil, work: work)
        var line = Text(verbatim: record.stateLabel).foregroundColor(status.tint(palette)).fontWeight(.semibold)
        var rest: [String] = []
        if status == .waiting, let wait { rest.append(wait.label(at: now)) }
        if stale { rest.append(String(localized: "Last known")) }
        if let date = record.changedAt {
            rest.append(now.timeIntervalSince(date) < 60 ? String(localized: "Updated just now")
                : String(localized: "Updated \(date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))"))
        }
        if item.channel.id != current.id { rest.append(item.channel.sidebarTitle) }
        if !rest.isEmpty {
            line = Text("\(line)\(Text(verbatim: " · " + rest.joined(separator: " · ")).foregroundColor(palette.muted))")
        }
        return line
    }

    @ViewBuilder private var shelf: some View {
        if artifactShelf.failed { retry(String(localized: "Couldn’t load artifacts")) }
        let available = workspace.availableArtifacts(artifactShelf.items)
        if !available.isEmpty {
            let library = OCArtifactLibrary(api: workspace.api)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(available) { artifact in
                        Button { onOpenArtifact(artifact) } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                OCArtifactThumbnail(library: library, item: artifact, updated: nil,
                                                    revision: Int(truncatingIfNeeded: workspace.artifactRevision))
                                    .frame(height: 92)
                                    .ocArtifactGrowSource(artifact.growSourceID)
                                Text(verbatim: artifact.title).font(.footnote.weight(.medium)).lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 8)
                            }
                            .frame(width: 158)
                            .background(palette.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 15))
                            .overlay(RoundedRectangle(cornerRadius: 15).strokeBorder(palette.border, lineWidth: 0.7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Artifact \(artifact.title)")
                        .accessibilityIdentifier(artifact.accessibilityID)
                    }
                }
                .padding(.horizontal, 16)
            }
            .ocSidewaysScroll()
            .padding(.horizontal, -16)
            .accessibilityIdentifier("tasks.progress.artifacts")
        }
    }

    @ViewBuilder private var decisionSection: some View {
        let pending = decisions ?? initialDecisions
        if !pending.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(pending) { ask in
                    switch ask.kind {
                    case .permission:
                        OCPermissionCard(workspace: workspace, sessionID: item.id, item: ask.raw, place: receiptPlace,
                                         task: item, onComplete: { decisionComplete(ask) })
                    case .form:
                        OCFormCard(client: workspace.client, sessionID: item.id, item: ask.raw, folder: current.directory, workspace: workspace,
                                   visible: !showingMetadata && !files && !showingChanges && renaming == nil && !stops && !deletes,
                                   onComplete: { decisionComplete(ask) })
                    }
                }
                .disabled(decisions == nil || stale || busy)
            }
        }
        ForEach(workspace.permissionReceipts.filter { $0.place == receiptPlace }) {
            OCPermissionReceiptRow(workspace: workspace, receipt: $0)
        }
        if let notice = workspace.permissionNotice {
            Text(verbatim: notice).font(.footnote).foregroundStyle(palette.warn)
        }
    }

    private var receiptPlace: String { "task." + item.id }

    private func showsTools(_ status: OCTaskStatus, work: OCTaskWork) -> Bool {
        work.planned.isEmpty && status == .working && progress?.recentTools.isEmpty == false
    }

    private func showsNow(_ status: OCTaskStatus, work: OCTaskWork) -> Bool {
        progress?.lastReply != nil || showsTools(status, work: work) || progressIssue == nil && (progress == nil || work.planned.isEmpty)
    }

    /// What the task said last, in full, or what it is doing before it has said anything.
    @ViewBuilder private func latest(_ status: OCTaskStatus, work: OCTaskWork) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsTools(status, work: work), let tools = progress?.recentTools {
                let recovered = OCToolCard.recovered(tools.reversed())
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(tools) { tool in
                        OCStepRow(tool: tool, open: openSteps.contains(tool.id),
                                  recovered: recovered.contains(tool.id), animated: workspace.isOnline) {
                            if openSteps.remove(tool.id) == nil { openSteps.insert(tool.id) }
                        }
                    }
                }
            }
            if let reply = progress?.lastReply {
                VStack(spacing: 0) {
                    if status == .done, finish.count > 0, !work.hasOpenSteps {
                        // Only on the page that saw the task end. Opened later, the page is as plain as before.
                        OCPaintedBanner(scene: .quiet, height: 110)
                            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18))
                            .transition(reduceMotion ? .identity : .opacity)
                    }
                    OCMessageText(text: reply, verbatim: false, key: "task." + item.id)
                        .tint(palette.info)
                        .lineSpacing(3)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
                .background(palette.taskReply, in: RoundedRectangle(cornerRadius: 18))
                .accessibilityIdentifier(pages == nil ? "tasks.detail.reply" : "tasks.progress.reply")
                .ocSettles(finish.count)
            } else if progress == nil {
                if !workspace.isOnline {
                    Label("Offline. Connect to load its progress.", systemImage: "wifi.slash")
                        .font(.footnote).foregroundStyle(palette.muted)
                        .accessibilityIdentifier("tasks.detail.offline")
                } else if progressIssue == nil {
                    ProgressView("Loading progress…").controlSize(.small)
                }
            } else if work.planned.isEmpty, !showsTools(status, work: work) {
                Text("Nothing has been written yet.").font(.callout).foregroundStyle(palette.muted)
                    .accessibilityIdentifier("tasks.detail.empty")
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.45), value: finish.count)
    }

    // MARK: Actions

    /// Only a task has an end to mark. A project's own chat goes on.
    private var isTask: Bool { current.parentID != nil }

    private var blocksContinue: Bool {
        needsContinuationRead || workspace.isContinuingTask(item.id) || workspace.active.contains(item.id)
            || issues.blocksAction(online: workspace.isOnline, continuing: true)
    }

    @ViewBuilder private func nextStep(_ status: OCTaskStatus) -> some View {
        if isTask, status == .stopped || status == .failed {
            action("Continue", icon: "play.fill", id: "tasks.progress.continue", disabled: blocksContinue) {
                perform(continuing: true) {
                    defer { needsContinuationRead = workspace.continuationRead(for: item.id) != nil }
                    try await workspace.continueTask(item.id)
                }
            }
        } else if isTask, status == .done, current.needsReview {
            action("Mark as done", icon: "checkmark", id: "tasks.progress.review", disabled: stale, perform: markDone)
        }
    }

    private func action(_ title: LocalizedStringKey, icon: String, id: String, disabled: Bool,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 8) {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: icon) }
                Text(title)
            }
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 18)
            .frame(minHeight: 46)
            .background(palette.primaryButtonBackground, in: Capsule())
            .foregroundStyle(palette.primaryButtonForeground)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy || disabled)
        .accessibilityIdentifier(id)
    }

    private var title: String { current.parentID == nil ? current.sidebarTitle : current.displayName }

    private func cardHeader(_ status: OCTaskStatus) -> some View {
        HStack(spacing: 0) {
            Text(verbatim: title).font(.title3.weight(.semibold)).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("tasks.detail.title")
            taskMenu(status)
            Button { onClose?() } label: { control("xmark") }
                .buttonStyle(.plain)
                .accessibilityLabel("Close task details")
                .accessibilityIdentifier("tasks.detail.close")
        }
        .padding(.leading, 20).padding(.trailing, 8).padding(.vertical, 6)
        .frame(minHeight: 56)
    }

    private func taskMenu(_ status: OCTaskStatus) -> some View {
        Menu {
            if isTask {
                if status == .done && !current.needsReview {
                    if current.canKeepOpen {
                        Button("Not done yet", systemImage: "arrow.uturn.backward.circle") {
                            perform { try await workspace.keepOpen(current) }
                        }
                        .accessibilityIdentifier("tasks.keepOpen")
                    }
                } else if status != .working && status != .needsYou {
                    Button("Mark as done", systemImage: "checkmark.circle", action: markDone)
                        .accessibilityIdentifier("tasks.markDone")
                }
                Divider()
            }
            Menu("Links and files", systemImage: "link") {
                ForEach(progress?.pulls ?? []) { pull in
                    if let destination = pull.destination {
                        Link(destination: destination) {
                            Label("Pull request \(pull.current(in: workspace.pullRequests).label)", systemImage: "arrow.triangle.pull")
                        }
                        .accessibilityIdentifier("tasks.detail.pr")
                    }
                }
                Button("Files", systemImage: "folder") { files = true }
                Button("Changes", systemImage: "arrow.triangle.branch") { showingChanges = true }
            }
            if item.channel.id != current.id {
                Button("Show in \(item.channel.sidebarTitle)", systemImage: "bubble.left.and.bubble.right", action: openChannel)
                    .accessibilityIdentifier("tasks.detail.channel")
            }
            Button("Rename", systemImage: "pencil") { renaming = current }
            Button("Refresh", systemImage: "arrow.clockwise") { revision += 1 }
            Button("Task information", systemImage: "info.circle") { showingMetadata = true }
            if isRunning {
                Divider()
                Button("Stop task", systemImage: "stop.circle", role: .destructive) { stops = true }
            }
            if isTask {
                Divider()
                Button("Archive", systemImage: "archivebox") {
                    perform {
                        guard !blocksRemoval else { return }
                        try await workspace.update(current, fields: ["archived": .bool(true)])
                        workspace.reloadTasks()
                        leave()
                    }
                }
                .disabled(blocksRemoval)
                Button("Delete", systemImage: "trash", role: .destructive) { deletes = true }
                    .disabled(blocksRemoval)
            }
        } label: { control("ellipsis") }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .disabled(busy || stale)
        .accessibilityLabel("Task options")
        .accessibilityIdentifier(pages == nil ? "tasks.detail.menu" : "tasks.progress.options")
    }

    private func control(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.body.weight(.medium))
            .ocIconSize().frame(width: 44, height: 44)
            .contentShape(Rectangle())
    }

    private func retry(_ text: String) -> some View {
        Button { revision += 1 } label: {
            Label(text, systemImage: "arrow.clockwise")
                .font(.footnote).foregroundStyle(palette.warn)
                .multilineTextAlignment(.leading)
                .frame(minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.plain)
        .disabled(!follows)
    }

    private func refreshOnPull() async {
        guard follows, !Task.isCancelled else { return }
        let (stream, completion) = AsyncStream<Void>.makeStream()
        pullRefresh?.completion.finish()
        revision += 1
        let request = revision
        pullRefresh = PullRefresh(revision: request, completion: completion)
        for await _ in stream {}
        if pullRefresh?.revision == request { pullRefresh = nil }
    }

    private func finishPullRead(_ read: PullRefresh.Read, revision: Int) {
        if !Task.isCancelled { pullRefresh?.finish(read, revision: revision) }
    }

    private func perform(continuing: Bool = false, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy, !(continuing ? blocksContinue : stale) else { return }
        busy = true
        problem = nil
        Task {
            defer {
                busy = false
                if !continuing { revision += 1 }
            }
            do { try await action() } catch { problem = OCServerSelection.explain(error) }
        }
    }

    private func markDone() {
        perform {
            try await workspace.markDone(current)
            pages?.onClose()
        }
    }

    private func leave() {
        pages?.onClose()
        onClose?()
    }

    private func openChannel() {
        leave()
        workspace.closeTask()
        if workspace.activeID != item.channel.id { workspace.select(item.channel) }
        onOpenThread()
    }

    private func openChat(typing: Bool, status: OCTaskStatus, work: OCTaskWork) {
        if typing { workspace.typing = item.id }
        workspace.openTask(OCTaskRecord(session: current, channel: item.channel, status: status,
                                        decision: (decisions ?? initialDecisions).first, work: work), fromBoard: true)
    }

    #if os(iOS)
    /// A quick flick to the task beside this one. Selecting text, wide code and the row of files keep their own drags.
    private func swipe(_ pages: OCTaskPages) -> some Gesture {
        DragGesture(minimumDistance: 20, coordinateSpace: .global)
            .onEnded { value in
                let forward: CGFloat = layoutDirection == .rightToLeft ? 1 : -1
                let across = value.translation.width * forward
                guard abs(value.velocity.width) > 300, OCSidewaysScroll.last < value.time.addingTimeInterval(-0.8),
                      abs(across) > 60, abs(across) > 1.8 * abs(value.translation.height) else { return }
                if across < 0, value.startLocation.x <= 24, layoutDirection == .leftToRight { pages.onClose() }
                else if let next = pages.navigation.neighbor(across > 0 ? 1 : -1) { pages.onSelect(next) }
            }
    }
    #endif

    private var metadata: some View {
        Form {
            Section {
                fact("Project", item.channel.id == current.id ? nil : item.channel.sidebarTitle)
                fact("Agent", current.agent?.capitalized)
                fact("Model", current.modelLabel)
                fact("Started", current.createdAt?.formatted(date: .abbreviated, time: .shortened))
                fact(current.outcome == "interrupted" ? "Stopped" : "Last finished",
                     current.idleAt?.formatted(date: .abbreviated, time: .shortened))
            }
            if let directory = current.directory {
                Section("Project folder") {
                    Text(verbatim: directory).font(.footnote.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .ocForm()
    }

    @ViewBuilder private func fact(_ name: LocalizedStringKey, _ value: String?) -> some View {
        if let value, !value.isEmpty { LabeledContent(name) { Text(verbatim: value) } }
    }

    private func decisionComplete(_ item: OCTaskDecision) {
        decisions?.removeAll { $0.id == item.id }
        revision += 1
        workspace.reloadTasks()
    }

    private func refreshTask(_ scope: RefreshScope) async {
        let readsContinuation = needsContinuationRead
        let automatic = lastRefresh?.request == scope.request && lastRefresh?.epoch == scope.epoch
        lastRefresh = scope
        do {
            let pulling = pullRefresh?.revision == scope.request && pullRefresh?.pending.contains(.task) == true
            let run = try await workspace.readTaskRun(item.id, confirmationRevision: automatic ? scope.serverRevision : nil,
                                                      pulling: pulling)
            guard !Task.isCancelled, scope.epoch == workspace.taskConnectionEpoch else { return }
            if session != run.session { session = run.session }
            if activity != run.active { activity = run.active }
            issues.task = nil
            fresh = true
            if readsContinuation { needsContinuationRead = false }
        } catch {
            if !Task.isCancelled, scope.epoch == workspace.taskConnectionEpoch { issues.task = OCServerSelection.explain(error) }
        }
    }

    private func refreshDecisions(epoch: UInt64) async {
        do {
            let requests = try await OCTaskDecision.read(workspace.client, id: item.id)
            guard !Task.isCancelled, epoch == workspace.taskConnectionEpoch else { return }
            if decisions != requests { decisions = requests }
            issues.decisions = nil
        } catch {
            if !Task.isCancelled, epoch == workspace.taskConnectionEpoch { issues.decisions = OCServerSelection.explain(error) }
        }
    }
}

/// Remembers when something last scrolled sideways, so that drag doesn't also change the page.
@MainActor enum OCSidewaysScroll {
    static var last = Date.distantPast
}

extension View {
    func ocSidewaysScroll() -> some View { modifier(OCSidewaysScrolling()) }
}

/// How far the code and tables of one message are scrolled sideways, by block. A plain object, so scrolling redraws nothing.
@MainActor
final class OCSidewaysOffsets {
    fileprivate(set) var blocks: [Int: CGFloat] = [:]
}

/// The block of a message that something scrolls in.
struct OCSidewaysBlock: Equatable {
    let offsets: OCSidewaysOffsets
    let id: Int

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.offsets === rhs.offsets && lhs.id == rhs.id }
}

extension EnvironmentValues {
    @Entry var ocSidewaysBlock: OCSidewaysBlock?
}

private struct OCSidewaysScrolling: ViewModifier {
    /// Lives as long as the scroll view, so a new one starts at its left edge again.
    @MainActor private final class Place { var x: CGFloat = 0 }
    @State private var place = Place()
    @Environment(\.ocSidewaysBlock) private var block

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in if phase != .idle { OCSidewaysScroll.last = .now } }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.x + $0.contentInsets.leading } action: { _, x in
                place.x = x
                if let block { block.offsets.blocks[block.id] = x }
            }
            .onAppear { if let block { block.offsets.blocks[block.id] = place.x } }
    }
}
