#if os(iOS)
import SwiftUI
import UIKit

/// The page Unbound shows in the share sheet.
public struct UnboundShareView: View {
    private let providers: [NSItemProvider]
    private let sending: (Bool) -> Void
    private let close: (_ sent: Bool) -> Void
    @State private var share: OCShare
    @Environment(\.colorScheme) private var scheme

    public init(_ providers: [NSItemProvider], sending: @escaping (Bool) -> Void, close: @escaping (_ sent: Bool) -> Void) {
        self.providers = providers
        self.sending = sending
        self.close = close
        _share = State(initialValue: OCShare(api: OCShare.pairedAPI()))
    }

    public var body: some View {
        let palette = DuetPalette.resolved(for: scheme)
        OCShareSheet(share: share) {
            share.cancel()
            close(false)
        }
        .tint(palette.accentInk)
        .environment(\.duetPalette, palette)
        .task { await share.open(providers) }
        .onChange(of: share.sent) { _, sent in if sent { close(true) } }
        .onChange(of: share.sending) { _, active in sending(active) }
    }
}

private enum OCSharePage: Hashable { case chats }

struct OCShareSheet: View {
    @Bindable var share: OCShare
    let cancel: () -> Void
    @Environment(\.duetPalette) private var palette
    @State private var path: [OCSharePage] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if share.paired { form } else {
                    ContentUnavailableView("Open Unbound first", systemImage: "link",
                                           description: Text("Connect the app to OpenCode, then share again."))
                        .background(palette.background)
                }
            }
            .navigationTitle("Unbound").navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: OCSharePage.self) { _ in OCShareChats(share: share, path: $path) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel).tint(palette.ink).disabled(share.sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if share.sending { ProgressView().accessibilityLabel("Sending") } else {
                        Button("Send") { Task { await share.send() } }
                            .ocProminent().disabled(!share.canSend).accessibilityIdentifier("share.send")
                    }
                }
            }
        }
    }

    private var form: some View {
        Form {
            Section {
                if share.loading, share.files.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                if photos.count > 1 { photoRow }
                ForEach(photos.count > 1 ? others : share.files) { file in row(file) }
            } footer: { note }
            .listRowBackground(palette.surface)

            Section {
                TextField("Add a message", text: $share.text,
                          prompt: Text("Add a message").foregroundStyle(palette.faint), axis: .vertical)
                    .lineLimit(1...6).modifier(OCShareShiftReturn()).accessibilityIdentifier("share.message")
            }
            .listRowBackground(palette.surface)

            Section("Send to") {
                ForEach(share.suggestions) { chat in
                    OCShareChatRow(chat: chat, selected: chat.id == share.destination?.id) { share.destination = chat }
                }
                if share.canRetryChats {
                    Button("Try again") { Task { await share.retry() } }
                }
                if share.hasChats {
                    NavigationLink("All chats", value: OCSharePage.chats).foregroundStyle(palette.ink)
                        .accessibilityIdentifier("share.chats")
                }
            }
            .listRowBackground(palette.surface)
        }
        .ocForm().disabled(share.sending)
    }

    private var photos: [OCComposeFile] { share.files.filter { $0.mime.hasPrefix("image/") } }
    private var others: [OCComposeFile] { share.files.filter { !$0.mime.hasPrefix("image/") } }

    @ViewBuilder private var note: some View {
        if let warning = share.warning {
            Text(verbatim: warning).foregroundStyle(palette.warn)
        } else if !share.transcribing.isEmpty {
            Text("Adding a transcript, so any model can read it.")
        } else if share.files.contains(where: { $0.transcript?.isEmpty == false }) {
            Text("Includes a transcript, so any model can read it.")
        }
    }

    private var photoRow: some View {
        label("photo", title: "\(photos.count) photos",
              detail: Int64(photos.reduce(0) { $0 + $1.data.count }).formatted(.byteCount(style: .file)))
    }

    private func row(_ file: OCComposeFile) -> some View {
        HStack {
            label(file.isRecording ? "waveform" : file.mime.hasPrefix("image/") ? "photo" : "doc",
                  title: file.name, detail: share.details[file.id] ?? "")
            Spacer(minLength: 0)
            if share.transcribing.contains(file.id) {
                ProgressView().accessibilityLabel("Transcribing")
            } else if file.isRecording, file.transcript == nil, share.destination != nil, !share.loading {
                Button("Transcribe") {
                    share.issue = nil
                    share.transcribe(file.id)
                }
                .font(.subheadline).buttonStyle(.borderless)
            }
        }
    }

    private func label(_ symbol: String, title: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.title3).ocIconSize().frame(width: 44, height: 44)
                .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle)
                Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted)
            }
        }
        .foregroundStyle(palette.ink)
        .accessibilityElement(children: .combine)
    }
}

private struct OCShareChatRow: View {
    let chat: OCSession
    var detail: String?
    let selected: Bool
    let choose: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Button(action: choose) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: chat.sidebarTitle).fontWeight(selected ? .semibold : .regular)
                    if let detail { Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted) }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").fontWeight(.semibold).accessibilityHidden(true) }
            }
            .foregroundStyle(palette.ink).contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct OCShareChats: View {
    let share: OCShare
    @Binding var path: [OCSharePage]
    @Environment(\.duetPalette) private var palette
    @State private var search = ""

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        List {
            section("Channels", share.channels)
            section("Other sessions", share.otherChats)
            section("Recent tasks", share.tasks)
        }
        .listStyle(.insetGrouped).scrollContentBackground(.hidden).background(palette.background)
        .overlay {
            if !query.isEmpty, (share.channels + share.otherChats + share.tasks).allSatisfy({ !matches($0) }) {
                ContentUnavailableView.search(text: query)
            }
        }
        .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search chats")
        .navigationTitle("Send to").navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func section(_ title: String, _ chats: [OCSession]) -> some View {
        let shown = chats.filter(matches)
        if !shown.isEmpty {
            Section(title) {
                ForEach(shown) { chat in
                    OCShareChatRow(chat: chat, detail: share.parent(of: chat)?.sidebarTitle,
                                   selected: chat.id == share.destination?.id) {
                        share.destination = chat
                        path.removeAll()
                    }
                }
            }
            .listRowBackground(palette.surface)
        }
    }

    private func matches(_ chat: OCSession) -> Bool {
        OCShareSheet.matches(chat, query: search)
    }
}

extension OCShareSheet {
    static func matches(_ chat: OCSession, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || chat.sidebarTitle.localizedStandardContains(trimmed)
    }

    static func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for child in view.subviews {
            if let found = firstResponder(in: child) { return found }
        }
        return nil
    }
}

/// Inserts a newline on Shift+Return without UIApplication.shared, which is unavailable in a share extension.
private struct OCShareShiftReturn: ViewModifier {
    @FocusState private var focused: Bool
    @State private var probe = UIView()
    private static let enter = KeyEquivalent("\u{3}")

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .background(OCShareProbe(view: probe).accessibilityHidden(true))
            .onKeyPress(keys: [.return, Self.enter], phases: [.down, .repeat]) { press in
                guard press.modifiers.intersection([.shift, .command, .option, .control]) == .shift,
                      let root = probe.window,
                      let field = OCShareSheet.firstResponder(in: root) as? UITextView,
                      OCNewLine.insert(in: field) else { return .ignored }
                // iPadOS can end editing on Return even when the key was taken.
                Task { if !focused { focused = true } }
                return .handled
            }
    }
}

private struct OCShareProbe: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView {
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
