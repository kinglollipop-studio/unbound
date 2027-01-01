import SwiftUI

/// A task that ended before it was done, as its report told the conversation.
struct OCTranscriptFailure: Equatable {
    let task: OCSession
    /// Someone ended it. Otherwise it ran into an error.
    let stopped: Bool
}

/// Asks once per connection for the open questions of the tasks on screen.
@MainActor
final class OCTranscriptDecisionReads {
    struct Scan: Equatable, Sendable {
        let epoch: UInt64
        let taskIDs: Set<String>

        init(epoch: UInt64, tasks: [OCSession]) {
            self.epoch = epoch
            taskIDs = Set(tasks.map(\.id))
        }
    }

    private var observed: [String: UInt64] = [:]

    func include(_ scan: Scan, in workspace: OCWorkspace) {
        guard workspace.isOnline, scan.epoch == workspace.taskConnectionEpoch else { return }
        let new = scan.taskIDs.filter { observed[$0] != scan.epoch }
        guard !new.isEmpty else { return }
        for id in new {
            observed[id] = scan.epoch
            // An idle task may already have had a question before this device connected.
            workspace.scannedTaskDecisionOwners[id] = UUID()
        }
        workspace.reloadTasks()
    }
}

extension OCWorkspace {
    /// A disconnected thread clears its active set. Don't let an earlier result look final.
    func transcriptTaskActive(_ id: String, active: Bool, connected: Bool) -> Bool {
        active || (!connected && (isOnline ? self.active : unsettledAtDisconnect).contains(id))
    }

    func transcriptStatus(for task: OCSession, active: Bool, connected: Bool, work: OCTaskWork) -> OCTaskStatus? {
        let running = transcriptTaskActive(task.id, active: active, connected: connected)
        let waiting = waitingTasks.contains { $0.task.id == task.id } || taskDecisionOwners.contains(task.id)
        return OCTaskStatus(session: task, active: running, hasDecision: waiting, work: work)
            .visibleInTranscript(connected: connected)
    }
}

extension OCTaskStatus {
    /// What can still be said about a task. Offline, one that was still going may have moved on since.
    func visibleInTranscript(connected: Bool) -> Self? {
        if connected { return self }
        switch self {
        case .done, .stopped, .failed: return self
        case .idle, .working, .needsYou, .waiting: return nil
        }
    }
}

/// The tasks a reply is about, as one quiet line above its bubble. One task shows its title
/// and opens right away. Several show how many there are and open a short list at the line.
struct OCMessageTasks: View {
    let tasks: [OCSession]
    let partID: String
    let workspace: OCWorkspace
    let reads: OCTranscriptDecisionReads
    let active: Set<String>
    let connected: Bool
    let isVisible: Bool
    let receipt: OCToolCard?
    let inspect: (OCMessagePanel) -> Void
    let open: (OCSession) -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var type
    @State private var choosing = false
    @State private var onScreen = false

    private var single: OCSession? { tasks.count == 1 ? tasks.first : nil }

    private var title: Text {
        if let single { Text(verbatim: single.displayName) } else { Text("\(tasks.count) tasks") }
    }

    private var scan: OCTranscriptDecisionReads.Scan? {
        guard onScreen, isVisible, connected, workspace.isOnline else { return nil }
        return .init(epoch: workspace.taskConnectionEpoch, tasks: tasks)
    }

    var body: some View {
        let request = scan
        Button {
            if let single { open(single) } else { choosing.toggle() }
        } label: {
            HStack(spacing: 7) {
                OCTaskCurve().stroke(palette.muted.opacity(0.6), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    .frame(width: 11, height: 13)
                    .flipsForRightToLeftLayoutDirection(true)
                    .offset(y: 7)
                    .accessibilityHidden(true)
                title.lineLimit(type.isAccessibilitySize ? 2 : 1).multilineTextAlignment(.leading)
                if let single {
                    OCSessionModelMark(session: single, models: workspace.taskModels)
                }
            }
            .font(.footnote).foregroundStyle(palette.muted)
            .padding(.leading, 14).padding(.trailing, 12)
            #if os(iOS)
            .frame(minHeight: 44)
            #else
            .frame(minHeight: 30)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $choosing, arrowEdge: .top) {
            OCMessageTaskList(tasks: tasks, partID: partID, workspace: workspace, active: active, connected: connected) { task in
                choosing = false
                open(task)
            }
            .presentationCompactAdaptation(.popover)
            .environment(\.duetPalette, palette)
        }
        .contextMenu {
            if single != nil, let receipt {
                Button("Launch details", systemImage: "info.circle") { inspect(.receipt(receipt)) }
            }
        }
        .accessibilityHint(single != nil ? "Opens the task" : choosing ? "Hides the tasks" : "Shows the tasks")
        .accessibilityIdentifier("message.tasks.\(partID)")
        .onScrollVisibilityChange(threshold: 0.1) { onScreen = $0 }
        .task(id: request) {
            guard let request, !Task.isCancelled else { return }
            reads.include(request, in: workspace)
        }
    }
}

/// Keep decision discovery active even when linked tasks sit inside a collapsed disclosure.
struct OCTranscriptTaskReading: ViewModifier {
    let tasks: [OCSession]
    let workspace: OCWorkspace
    let reads: OCTranscriptDecisionReads
    let connected: Bool
    let isVisible: Bool
    @State private var onScreen = false

    func body(content: Content) -> some View {
        let request: OCTranscriptDecisionReads.Scan? = if !tasks.isEmpty, onScreen, isVisible, connected, workspace.isOnline {
            .init(epoch: workspace.taskConnectionEpoch, tasks: tasks)
        } else { nil }
        content.background {
            if !tasks.isEmpty {
                Color.clear
                    .allowsHitTesting(false).accessibilityHidden(true)
                    .onScrollVisibilityChange(threshold: 0.1) { onScreen = $0 }
                    .task(id: request) {
                        guard let request, !Task.isCancelled else { return }
                        reads.include(request, in: workspace)
                    }
            }
        }
    }
}

private struct OCMessageTaskList: View {
    let tasks: [OCSession]
    let partID: String
    let workspace: OCWorkspace
    let active: Set<String>
    let connected: Bool
    let open: (OCSession) -> Void

    var body: some View {
        let rows = VStack(alignment: .leading, spacing: 0) {
            ForEach(tasks) { task in
                OCMessageTaskRow(task: task, partID: partID, workspace: workspace, active: active,
                                 connected: connected, open: open)
            }
        }
        .padding(6)
        .frame(width: 290)
        ViewThatFits(in: .vertical) {
            rows
            ScrollView { rows }
        }
        #if os(macOS)
        .fixedSize(horizontal: true, vertical: false)
        #endif
    }
}

struct OCMessageTaskRow: View {
    let task: OCSession
    let partID: String
    let workspace: OCWorkspace
    let active: Set<String>
    let connected: Bool
    var receipt: OCToolCard? = nil
    var inspect: ((OCMessagePanel) -> Void)? = nil
    var reading: OCTranscriptTaskReading? = nil
    let open: (OCSession) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let work = workspace.taskWork(task)
        let status = workspace.transcriptStatus(for: task, active: active.contains(task.id), connected: connected, work: work)
        let state = status?.displayTitle(for: task)
        return Button { open(task) } label: {
            HStack(spacing: 10) {
                if status == .done {
                    Image(systemName: "checkmark").font(.footnote.weight(.semibold)).foregroundStyle(palette.muted)
                        .frame(width: 18).accessibilityHidden(true)
                } else {
                    OCTaskRing(status: status ?? .idle, work: connected ? work : OCTaskWork(), size: 18)
                }
                Text(verbatim: task.displayName).font(.callout).foregroundStyle(palette.ink)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                OCSessionModelMark(session: task, models: workspace.taskModels, decorative: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            #if os(iOS)
            .frame(minHeight: 46)
            #else
            .frame(minHeight: 34)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let receipt, let inspect {
                Button("Launch details", systemImage: "info.circle") { inspect(.receipt(receipt)) }
            }
        }
        .accessibilityLabel(Text(verbatim: [task.displayName, workspace.taskModels.maker(for: task)?.spokenName]
            .compactMap { $0 }.joined(separator: ", ")))
        .accessibilityValue(Text(verbatim: [connected ? nil : String(localized: "Offline"), state]
            .compactMap { $0 }.joined(separator: ", ")))
        .accessibilityHint("Opens the task")
        .accessibilityIdentifier("message.task.\(partID).\(task.id)")
        .background {
            if let reading { Color.clear.modifier(reading) }
        }
    }
}

/// A task that didn't finish keeps a line of its own.
struct OCFailedTaskLine: View {
    let failure: OCTranscriptFailure
    let messageID: String
    let details: () -> Void
    let open: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let state = Text(failure.stopped ? "stopped" : "failed").foregroundStyle(palette.muted)
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                Text("\(Text(verbatim: failure.task.displayName).fontWeight(.semibold)) \(state)")
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout).foregroundStyle(palette.warn)
            .padding(.horizontal, 12)
            .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { Button("Task details", systemImage: "info.circle", action: details) }
        .accessibilityHint("Opens the task")
        .accessibilityIdentifier("message.task.failed.\(messageID).\(failure.task.id)")
    }
}

/// Rises from the bubble below and bends toward the words.
private struct OCTaskCurve: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        return path
    }
}
