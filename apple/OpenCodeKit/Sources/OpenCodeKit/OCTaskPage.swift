import SwiftUI

/// Where a task stands among the ones in the list, in the order the list shows them.
struct OCTaskProgressNavigation {
    let sections: [OCTaskSection]
    let selectedID: String
    let taskCount: Int

    init(boardSections: [OCTaskSection], selectedID: String) {
        self.selectedID = selectedID
        taskCount = boardSections.reduce(0) { $0 + $1.rows.count }
        // Finished work is left out of navigation unless this task is part of it.
        sections = boardSections.filter { $0.id != "resolved" || $0.rows.contains { $0.id == selectedID } }
    }

    private var entries: [OCTaskSection.Entry] { sections.flatMap(\.entries) }

    var section: OCTaskSection? { sections.first { $0.rows.contains { $0.id == selectedID } } }
    var position: Int? {
        section?.rows.firstIndex { $0.id == selectedID }.map { $0 + 1 }
    }

    func neighbor(_ offset: Int) -> OCTaskSection.Entry? {
        let visible = entries
        guard let index = visible.firstIndex(where: { $0.task.id == selectedID }),
              visible.indices.contains(index + offset) else { return nil }
        return visible[index + offset]
    }

    /// The tasks around this one. More bars than this no longer say where you are.
    func bars(limit: Int = 9) -> [OCTaskSection.Entry] {
        let visible = entries
        guard let index = visible.firstIndex(where: { $0.task.id == selectedID }) else { return [] }
        guard visible.count > limit else { return visible }
        let start = min(max(0, index - limit / 2), visible.count - limit)
        return Array(visible[start..<start + limit])
    }
}

/// A task page inside the list of tasks, with a way to the tasks beside it.
struct OCTaskPages {
    let navigation: OCTaskProgressNavigation
    var projects: [OCSession] = []
    var projectID: String?
    let onClose: () -> Void
    let onSelect: (OCTaskSection.Entry) -> Void
    var onProject: (String?) -> Void = { _ in }
    var taskPageApplication: OpenCodeApplication?
}

struct OCTaskPageHeader<Actions: View>: View {
    let pages: OCTaskPages
    @ViewBuilder let actions: Actions

    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: pages.onClose) {
                Image(systemName: "chevron.backward")
                    .font(.body.weight(.medium)).ocIconSize()
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Back to tasks")
            .accessibilityIdentifier("tasks.progress.back")
            VStack(spacing: 0) {
                group
                bars
            }
            .frame(maxWidth: .infinity)
            actions
                .glassEffect(.regular.interactive(), in: .circle)
            if let app = pages.taskPageApplication {
                OCTasksButton(app: app)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
        }
        .padding(.horizontal, 13)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    @ViewBuilder private var group: some View {
        let sections = pages.navigation.sections
        Menu {
            Button("All tasks · \(pages.navigation.taskCount)", action: pages.onClose)
                .accessibilityIdentifier("tasks.progress.all")
            Divider()
            ForEach(sections) { section in
                Button {
                    if section.id != pages.navigation.section?.id, let first = section.entries.first { pages.onSelect(first) }
                } label: {
                    if section.id == pages.navigation.section?.id {
                        Label("\(section.title) · \(section.rows.count)", systemImage: "checkmark")
                    } else {
                        Text("\(section.title) · \(section.rows.count)")
                    }
                }
            }
            if pages.projects.count > 1 {
                Divider()
                Picker("Project", selection: Binding(get: { pages.projectID }, set: { pages.onProject($0) })) {
                    Text("All projects").tag(String?.none)
                    ForEach(pages.projects) { Text(verbatim: $0.sidebarTitle).tag(Optional($0.id)) }
                }
                .pickerStyle(.menu)
            }
        } label: {
            HStack(spacing: 5) {
                Text(verbatim: pages.navigation.section?.title ?? String(localized: "Tasks"))
                    .font(.subheadline.weight(.semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).accessibilityHidden(true)
            }
            .frame(minWidth: 44, minHeight: 28)
            .contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
        .accessibilityIdentifier("tasks.progress.position")
    }

    @ViewBuilder private var bars: some View {
        let entries = pages.navigation.bars()
        if entries.count > 1 {
            HStack(spacing: 0) {
                ForEach(entries) { entry in
                    let here = entry.task.id == pages.navigation.selectedID
                    Button { if !here { pages.onSelect(entry) } } label: {
                        Capsule().fill(here ? palette.ink : palette.border)
                            .frame(maxWidth: 22).frame(height: 4)
                            .padding(.horizontal, 3)
                            .frame(height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: entry.task.title))
                    .accessibilityAddTraits(here ? .isSelected : [])
                    .accessibilityIdentifier("tasks.progress.bar." + entry.task.id)
                }
            }
        }
    }
}

/// Takes a reply to the task's own chat, where files, dictation and drafts already work.
struct OCTaskPageFooter: View {
    let onReply: (_ typing: Bool) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        HStack(spacing: 10) {
            Button { onReply(false) } label: {
                Image(systemName: "bubble.left").font(.body.weight(.medium)).ocIconSize()
                    .frame(width: 50, height: 50)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .background(palette.surface, in: Circle())
            .overlay(Circle().strokeBorder(palette.border, lineWidth: 0.7).allowsHitTesting(false))
            .shadow(color: Color.black.opacity(0.06), radius: 14, y: 3)
            .accessibilityLabel("Open the task’s chat")
            .accessibilityIdentifier("tasks.progress.chat")
            Button { onReply(true) } label: {
                Text("Reply to task").foregroundStyle(palette.muted)
                    .padding(.horizontal, 18)
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .background(palette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.7).allowsHitTesting(false))
            .shadow(color: Color.black.opacity(0.06), radius: 14, y: 3)
            .accessibilityIdentifier("tasks.progress.replyField")
        }
        .frame(maxWidth: 700)
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background {
            // The same fade as the chat composer, so text never shows behind the reply field
            // or in the strip above the home indicator.
            VStack(spacing: 0) {
                LinearGradient(colors: [palette.background.opacity(0), palette.background],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: 28)
                palette.background
            }
            .padding(.top, -20)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// A task's state as a ring: it turns while something runs and fills with the steps that are done.
struct OCTaskRing: View {
    let status: OCTaskStatus
    var work = OCTaskWork()
    var size: CGFloat = 20
    /// On a highlighted row the pale track would vanish.
    var highlighted = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func fraction(_ status: OCTaskStatus, _ work: OCTaskWork) -> Double {
        switch status {
        case .done: 1
        case .idle, .waiting: 0
        case .working: 0.32
        default: work.planned.isEmpty ? 0.5 : max(0.12, Double(work.finished) / Double(work.planned.count))
        }
    }

    @ViewBuilder var body: some View {
        if status == .waiting {
            Image(systemName: "clock")
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(palette.muted)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            ring
        }
    }

    private var ring: some View {
        let tint = status.tint(palette)
        let style = StrokeStyle(lineWidth: size * 0.115, lineCap: .round)
        let fraction = Self.fraction(status, work)
        return ZStack {
            Circle().stroke(highlighted ? palette.muted.opacity(0.4) : palette.border, lineWidth: size * 0.115)
            if status == .working && !reduceMotion {
                OCTurningArc(fraction: fraction, tint: tint, lineWidth: size * 0.115)
            } else if fraction > 0 {
                Circle().trim(from: 0, to: fraction).stroke(tint, style: style)
                    .rotationEffect(.degrees(-90))
            }
        }
        .padding(size * 0.06)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// How long the background work of a chat has been going.
struct OCTaskBackgroundLine: View {
    let jobs: [OCTaskJob]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(verbatim: OCTaskJob.runningFor(jobs, now: context.date))
        }
    }
}

/// The steps of a task from top to bottom. What the task needs or last said sits under the step it is on.
struct OCTaskTimeline<Asks: View, Now: View>: View {
    let status: OCTaskStatus
    let work: OCTaskWork
    /// Names the one row of a task that keeps no steps.
    let fallback: String
    let hasNow: Bool
    /// Goes up when the task finishes while its page is open.
    let moment: Int
    /// What waits for the owner. It gets the whole width.
    @ViewBuilder let asks: Asks
    @ViewBuilder let now: Now
    @State private var showsEarlier = false
    @Environment(\.duetPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var marker: CGFloat = 21

    private var steps: [OCSessionTodo] { work.planned }
    private var index: Int { work.current.flatMap { current in steps.firstIndex { $0.id == current.id } } ?? 0 }

    var body: some View {
        let earlier = steps.prefix(index)
        let later = steps.dropFirst(index + 1)
        VStack(alignment: .leading, spacing: 0) {
            if !earlier.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { showsEarlier.toggle() }
                } label: {
                    row(line: true) {
                        Image(systemName: showsEarlier ? "chevron.down" : "chevron.forward").font(.footnote.weight(.semibold))
                    } text: {
                        Text(earlier.count == 1 ? "1 earlier step" : "\(earlier.count) earlier steps").foregroundStyle(palette.muted)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsEarlier ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("tasks.progress.earlier")
                if showsEarlier {
                    ForEach(earlier) { step in
                        simple(step, line: true)
                    }
                }
            }
            row(line: hasNow || !later.isEmpty) {
                if status == .done {
                    // An open step stays open, even when the task has ended.
                    if work.hasOpenSteps { Image(systemName: "circle").font(.system(size: marker * 0.95)) }
                    else { OCDrawnCheck(moment: moment, size: marker, tint: palette.muted) }
                } else {
                    OCTaskRing(status: status, work: work, size: marker)
                }
            } text: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: work.current?.content ?? fallback).font(.body.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("tasks.progress.current")
                    if status == .working, !work.jobs.isEmpty {
                        OCTaskBackgroundLine(jobs: work.jobs).font(.subheadline).foregroundStyle(palette.muted)
                    } else if status == .stopped {
                        Text("Nothing is running").font(.subheadline).foregroundStyle(palette.muted)
                    } else if status == .done, work.hasOpenSteps {
                        Text("Finished, checklist not updated").font(.subheadline).foregroundStyle(palette.muted)
                            .accessibilityIdentifier("tasks.progress.unticked")
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) { asks }
            if hasNow {
                row(line: !later.isEmpty, from: 0) { Color.clear } text: { now }
            }
            ForEach(later) { step in
                simple(step, line: step.id != later.last?.id)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 24))
        .overlay { RoundedRectangle(cornerRadius: 24).strokeBorder(palette.border, lineWidth: 0.7).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tasks.detail.steps")
    }

    private func simple(_ step: OCSessionTodo, line: Bool) -> some View {
        row(line: line) {
            Image(systemName: step.icon).font(.system(size: marker * 0.95, weight: .light))
        } text: {
            Text(verbatim: step.content).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: step.content))
        .accessibilityValue(step.label)
        .accessibilityIdentifier("tasks.progress.step.\(step.id)")
    }

    private func row<Mark: View, Words: View>(line: Bool, from top: CGFloat? = nil, @ViewBuilder mark: () -> Mark,
                                              @ViewBuilder text: () -> Words) -> some View {
        HStack(alignment: .top, spacing: 12) {
            mark().foregroundStyle(palette.muted)
                .frame(width: marker, height: marker)
                .accessibilityHidden(true)
            text().frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 8)
        .background(alignment: .topLeading) {
            if line {
                Rectangle().fill(palette.border).frame(width: 1)
                    .padding(.leading, marker / 2)
                    .padding(.top, top ?? marker + 13)
                    .padding(.bottom, -5)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// At the end of a task's chat: what still runs after its last reply, or that it stopped before it was finished.
struct OCTaskLiveRow: View {
    let workspace: OCWorkspace
    let thread: OCThread
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @State private var busy = false
    @State private var stopping = false
    /// Stays on until the task runs again, which takes this row away.
    @State private var continuing = false
    private var blocksContinue: Bool {
        continuing || workspace.isContinuingTask(thread.id) || workspace.active.contains(thread.id)
    }

    enum Phase: Equatable { case running, stopped }

    static func state(_ session: OCSession, work: OCTaskWork) -> Phase? {
        if !work.jobs.isEmpty { return .running }
        guard session.parentID != nil else { return nil }
        return OCTaskStatus(session: session, active: false, hasDecision: false, work: work) == .stopped ? .stopped : nil
    }

    var body: some View {
        let all = workspace.taskWork(thread.session).own(of: thread.session)
        let work = all.withoutMedia
        // Pictures and videos have cards of their own, with what is done and a Stop for each.
        if let state = Self.state(thread.session, work: all), state == .stopped || !work.jobs.isEmpty {
            HStack(spacing: 11) {
                OCTaskRing(status: state == .running || continuing ? .working : .stopped, work: work, size: 22)
                VStack(alignment: .leading, spacing: 1) {
                    if state == .stopped && continuing {
                        Text("Starting…").font(.callout.weight(.semibold))
                    } else if state == .running {
                        Text(verbatim: work.hasOpenSteps ? work.current?.content ?? "" : String(localized: "Working"))
                            .font(.callout.weight(.semibold))
                        OCTaskBackgroundLine(jobs: work.jobs).font(.footnote).foregroundStyle(palette.muted)
                    } else {
                        Text(verbatim: OCTaskStatus.stopped.displayTitle(for: thread.session)).font(.callout.weight(.semibold))
                        Text(verbatim: work.stoppedNote).font(.footnote).foregroundStyle(palette.muted)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button {
                    if state == .running { stopping = true }
                    else { resume() }
                } label: {
                    Text(state == .running ? "Stop" : "Continue").font(.callout.weight(.semibold))
                        .foregroundStyle(state == .running ? palette.muted : palette.accentInk)
                        .padding(.horizontal, 6).frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy || (state == .stopped && blocksContinue))
                .accessibilityIdentifier(state == .running ? "chat.live.stop" : "chat.live.continue")
            }
            .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 6)
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(palette.border).allowsHitTesting(false) }
            .confirmationDialog("Stop what is running in the background?", isPresented: $stopping, titleVisibility: .visible) {
                Button("Stop", role: .destructive) { perform { try await workspace.stopTask(thread.session, includeMedia: false) } }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat.live")
            .modifier(OCTaskRefresh(active: phase == .active && workspace.isOnline && workspace.continuationRead(for: thread.id) != nil,
                                    signal: workspace.taskConnectionEpoch) {
                _ = await workspace.readContinuation(for: thread.id)?.result
            })
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        busy = true
        Task {
            defer { busy = false }
            do { try await action() } catch { thread.error = OCServerSelection.explain(error) }
        }
    }

    private func resume() {
        guard !blocksContinue else { return }
        continuing = true
        Task {
            do {
                try await workspace.continueTask(thread.id)
                // If the task never begins, the button comes back.
                try? await Task.sleep(for: .seconds(20))
            } catch {
                thread.error = OCServerSelection.explain(error)
            }
            continuing = false
        }
    }
}
