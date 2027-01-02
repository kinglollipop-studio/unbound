import SwiftUI

/// One artifact text draft. Its microphone can go away before its final words arrive.
@MainActor
final class OCArtifactDraftDictation {
    enum Action { case send }

    let id = UUID()
    let recording: OCDictation
    let commit = OCEditorDictationCommit<Action>()
    private var editor: UUID?

    init(recording: OCDictation = OCDictation()) { self.recording = recording }

    var blocksAction: Bool { commit.kind != nil || recording.control.canRetry }
    var canChangeTarget: Bool {
        if recording.busy { recording.leave(); return false }
        return !blocksAction
    }

    func started(in editor: UUID) { self.editor = editor }

    /// Retries a kept recording from a bar outside the microphone button.
    func retry(workspace: OCWorkspace, settled: @escaping @MainActor () -> Void) {
        guard recording.control.canRetry, !recording.busy, workspace.canDictateEditor(recording) else { return }
        editor = nil
        recording.retry()
        if recording.busy { workspace.dictatingEditor(recording, onSettled: settled) }
    }

    func leave(editor: UUID, cancellingCommit: Bool) {
        guard self.editor == nil || self.editor == editor else { return }
        leave(cancellingCommit: cancellingCommit)
    }

    func leave(cancellingCommit: Bool) {
        if cancellingCommit { commit.cancel() }
        recording.leave()
    }

    func cancel() {
        editor = nil
        commit.cancel()
        recording.cancel()
    }

    func destination(text: Binding<String>, save: @escaping @MainActor () -> Bool = { true }) -> OCDictation.Destination {
        .init(text: text, save: save, send: { [weak self] in
            await self?.commit.perform()
            // Any error belongs to the editor's own Add or Send action, not chat dictation.
            return true
        })
    }
}

extension EnvironmentValues {
    /// A compact visitor panel covers the annotation editor, not the panel's own note.
    @Entry var ocArtifactCommentCovered = false
}

struct OCArtifactMicrophone: View {
    let workspace: OCWorkspace
    let directory: String
    let draft: OCArtifactDraftDictation
    let destination: OCDictation.Destination
    var enabled = true
    var cancellingCommitOnLeave = false
    var isCurrent: @MainActor () -> Bool = { true }
    let retain: @MainActor () -> Void
    let settled: @MainActor () -> Void

    @State private var editor = UUID()
    @Environment(\.isEnabled) private var viewEnabled
    @Environment(\.ocCovered) private var covered
    @Environment(\.ocWindowCovered) private var windowCovered
    @Environment(\.scenePhase) private var phase

    private var reachable: Bool { enabled && viewEnabled && !covered && !windowCovered && phase != .background }
    private var recording: Bool {
        switch draft.recording.control.phase {
        case .checking, .preparing, .recording: true
        case .idle, .finishing, .transcribing: false
        }
    }

    var body: some View {
        if workspace.offersArtifactDictation {
            OCDictationButton(api: workspace.api, directory: directory, dictation: draft.recording,
                              context: "artifact/\(draft.id)", enabled: enabled && reachable && ownsMic,
                              visible: reachable, destination: destination,
                              canStart: { isCurrent() && reachable && ownsMic && !draft.blocksAction },
                              canRetry: { isCurrent() && reachable && ownsMic },
                              tracksEdits: false, onStart: { started() })
                .accessibilityIdentifier("artifacts.comments.dictation")
                .modifier(OCArtifactBackLayer(layer: .dictation, active: reachable && recording) {
                    draft.recording.leave()
                })
                .onChange(of: reachable) { _, reachable in if !reachable { leave() } }
                .onDisappear { leave() }
        }
    }

    private var ownsMic: Bool { workspace.canDictateEditor(draft.recording) }

    private func started() {
        draft.started(in: editor)
        retain()
        workspace.dictatingEditor(draft.recording, onSettled: settled)
    }

    private func leave() {
        draft.leave(editor: editor, cancellingCommit: cancellingCommitOnLeave)
    }
}

extension OCWorkspace {
    var offersArtifactDictation: Bool { !api.isDemo && isOnline && voice?.hasMicrophone != true }

    func artifactDictationDirectory(_ item: OCArtifactItem) -> String? {
        if case let .file(directory, _) = item.source { return directory }
        for id in [item.session, item.presentingChat, item.root].compactMap(\.self) {
            if let directory = sessions.first(where: { $0.id == id })?.directory { return directory }
        }
        return thread?.directory ?? home
    }
}
