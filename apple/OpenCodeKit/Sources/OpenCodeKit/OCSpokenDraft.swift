#if os(iOS) || os(macOS)
import SwiftUI

/// The draft the owner last dictated into, and the way back to it.
struct OCSpokenDraft {
    /// How a task's chat was opened, so it opens the same way again.
    struct Visit {
        let origin: OCSession
        let item: OCTaskRecord
        let fromBoard: Bool
    }

    enum State { case listening, finishing, stopped, saved, moveFailed }

    enum Move: Equatable {
        case moving(to: String, id: UUID)
        case saveFailed
        case cleanupFailed(String)
    }

    let dictation: OCDictation
    let destination: OCDictation.Destination
    /// The chat with the draft, or the channel a new task is for.
    let session: OCSession
    var visit: Visit?
    var isNewTask = false
    var move: Move?

    var title: String {
        if isNewTask { return String(localized: "New task in \(session.sidebarTitle)") }
        return visit?.item.title ?? session.sidebarTitle
    }

    /// What to tell the owner while no message box shows this draft.
    @MainActor var state: State? {
        if dictation.onScreen { return nil }
        if dictation.listening { return .listening }
        if dictation.busy || dictation.delivery != nil { return .finishing }
        if dictation.issue != nil || dictation.control.canRetry { return .stopped }
        if case .moving = move { return .finishing }
        if move != nil { return .moveFailed }
        return dictation.arrivedUnseen ? .saved : nil
    }
}

/// Places the bar above a message box, which keeps its identity while the bar comes and goes.
struct OCAbove<Bar: View>: ViewModifier {
    let bar: Bar

    func body(content: Content) -> some View {
        VStack(spacing: 8) {
            bar
            content
        }
    }
}

/// Says where dictated words go while their message box is off screen, with a way to stop.
struct OCSpokenDraftBar: View {
    let workspace: OCWorkspace
    /// The chat below this bar, which can take the words instead.
    var chat: OCThread?
    let open: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        if let draft = workspace.spokenDraft, let state = draft.state,
           draft.isNewTask || draft.session.id != chat?.id || chat?.session.archivedAt != nil {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    words(draft, state)
                    actions(draft, state)
                }
                VStack(alignment: .leading, spacing: 4) {
                    words(draft, state)
                    actions(draft, state)
                }
            }
            .ocBar(id: "dictation.elsewhere")
            .task(id: state) {
                guard state == .saved else { return }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                workspace.forgetSavedSpokenDraft(draft.dictation)
            }
        }
    }

    private func words(_ draft: OCSpokenDraft, _ state: OCSpokenDraft.State) -> some View {
        HStack(spacing: 11) {
            Image(systemName: state == .stopped ? "mic.slash" : "mic")
                .foregroundStyle(state == .listening || state == .stopped || state == .moveFailed ? palette.warn : palette.ink)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(heading(state)).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                // A long title is cut short instead of asking for a second row.
                Text(verbatim: "“\(draft.title)”").font(.footnote).foregroundStyle(palette.muted).lineLimit(1)
                    .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dictation.elsewhere.title")
    }

    private func actions(_ draft: OCSpokenDraft, _ state: OCSpokenDraft.State) -> some View {
        HStack(spacing: 2) {
            if let chat, chat.canAcceptSpokenDraft, state == .listening || state == .saved || state == .moveFailed {
                let title: LocalizedStringKey = if case .cleanupFailed = draft.move { "Try again" } else { "Move here" }
                action(title, id: "move") { workspace.moveSpokenDraft(to: chat) }
            }
            if state == .listening {
                action("Stop", id: "stop", tint: palette.warn) { draft.dictation.leave() }
            } else {
                action("Open", id: "open", perform: open)
            }
        }
    }

    private func heading(_ state: OCSpokenDraft.State) -> LocalizedStringKey {
        switch state {
        case .listening: "Still dictating into"
        case .finishing: "Writing out your words in"
        case .stopped: "Dictation needs you in"
        case .saved: "Your words are saved in"
        case .moveFailed: "Couldn’t move your words from"
        }
    }

    private func action(_ title: LocalizedStringKey, id: String, tint: Color? = nil,
                        perform: @escaping () -> Void) -> some View {
        OCBarAction(title: title, tint: tint, perform: perform)
            .accessibilityIdentifier("dictation.elsewhere." + id)
    }
}

/// A word to tap in a bar above the message box.
struct OCBarAction: View {
    let title: LocalizedStringKey
    var tint: Color?
    let perform: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button(action: perform) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(tint ?? palette.ink)
                .padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain).fixedSize()
    }
}

private struct OCBarFrame: ViewModifier {
    let id: String
    @Environment(\.duetPalette) private var palette

    func body(content: Content) -> some View {
        content
            .padding(.leading, 13).padding(.trailing, 6).padding(.vertical, 5)
            .frame(minHeight: 54)
            // Large text in a short window takes room from what is above, never from the bar.
            .fixedSize(horizontal: false, vertical: true)
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(id)
    }
}

extension View {
    /// The look every bar above a message box shares.
    func ocBar(id: String) -> some View { modifier(OCBarFrame(id: id)) }
}

extension OpenCodeApplication {
    /// Shows the message box the owner dictated into. `split` keeps the tasks beside the chat.
    func openSpokenDraft(split: Bool, room: OCWindowRoom?) {
        guard let workspace, let draft = workspace.spokenDraft else { return }
        workspace.openSpokenDraft()
        if draft.isNewTask {
            taskPage = nil
            openTasks(room: room)
        } else {
            showOpenedChat(split: split, room: room)
        }
    }

    /// Shows the conversation live voice talks with.
    func openVoice(split: Bool, room: OCWindowRoom?, choosing: Bool = true) {
        guard let workspace, workspace.voice != nil else { return }
        workspace.openVoice(choosing: choosing)
        showOpenedChat(split: split, room: room)
    }

    private func showOpenedChat(split: Bool, room: OCWindowRoom?) {
        releaseReaderChat(in: room)
        uncoverChat(in: room)
        if tab != .chat, !(split && tab == .tasks) { tab = .chat }
    }
}
#endif
