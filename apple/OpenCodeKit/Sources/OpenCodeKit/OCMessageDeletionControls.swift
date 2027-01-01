import SwiftUI

struct OCDeleteMessageButton: View {
    let workspace: OCWorkspace
    let thread: OCThread
    let messageID: String
    let deletesTurn: Bool

    var body: some View {
        deleteButton
            .accessibilityIdentifier("message.delete")
            .accessibilityHint(deletesTurn ? "Deletes this message and the replies in its turn." : "Deletes this reply and its tool activity.")
    }

    private var deleteButton: some View {
        #if os(macOS)
        Button(role: .destructive, action: delete) {
            Label { destructiveTitle } icon: { Image(systemName: "trash") }
        }
        #else
        Button("Delete", systemImage: "trash", role: .destructive, action: delete)
        #endif
    }

    #if os(macOS)
    private var destructiveTitle: Text {
        var title = AttributedString(localized: "Delete")
        // The native Mac menu keeps attributed text but doesn't tint the destructive role.
        // Mix toward the system label color for legibility in either appearance.
        title.foregroundColor = Color(nsColor: .systemRed).mix(with: .primary, by: 0.30, in: .device)
        return Text(title)
    }
    #endif

    private func delete() {
        Task {
            guard workspace.canDeleteMessages(in: thread) else { return }
            await thread.deleteMessage(messageID)
        }
    }
}

extension View {
    @ViewBuilder func messageDeleteMenu(_ action: OCDeleteMessageButton?) -> some View {
        if let action { contextMenu { action } } else { self }
    }
}

struct OCMessageDeletionNotice: View {
    let thread: OCThread
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let deletion = thread.messageDeletions
        if let receipt = deletion.undo {
            HStack(spacing: 8) {
                Label("Message deleted", systemImage: "checkmark.circle")
                    .font(.footnote).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Undo") { Task { await thread.restoreMessage(receipt) } }
                    .buttonStyle(.plain).font(.footnote.weight(.semibold)).foregroundStyle(palette.accentInk)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    .disabled(deletion.writing || !thread.connected)
                    .accessibilityHint(thread.session.parentID == nil
                        ? "You can also restore the message in conversation settings."
                        : "You can also restore the message in Task options.")
                    .accessibilityIdentifier("message.delete.undo")
            }
            .padding(.horizontal, 9)
            .task(id: receipt.revision) { AccessibilityNotification.Announcement(String(localized: "Message deleted. Undo is available.")).post() }
        }
        if let issue = deletion.issue {
            Button { deletion.dismissIssue() } label: {
                Label(issue, systemImage: "xmark").font(.footnote).foregroundStyle(palette.warn)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 9).frame(minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Dismisses this message")
            .task(id: issue) { AccessibilityNotification.Announcement(issue).post() }
        }
    }
}
