import SwiftUI
import UniformTypeIdentifiers

/// Asks for a password or code where the conversation stopped for it. The text
/// stays in this field until it is sent, and is never saved or added to the chat.
struct OCSecretCard: View {
    private enum Action { case fill, decline, again }

    let client: OCSecretClient
    let request: OCSecretRequest
    var online = true
    var typing: (Bool) -> Void = { _ in }
    var onComplete: () -> Void

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var phase
    @State private var value = ""
    @State private var visible = false
    @State private var made = false
    @State private var copied = false
    @State private var submission = OCDecisionSubmission<Action>()
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let account = request.account {
                Text(verbatim: account).font(.callout).textSelection(.enabled)
                    .accessibilityIdentifier("secret.account")
            }
            if !request.closed {
                field
                if request.kind == .newPassword { newPassword }
                Text(note).font(.footnote).foregroundStyle(palette.muted)
            }
            if let error = submission.error ?? closedNote {
                Text(verbatim: error).font(.footnote).foregroundStyle(palette.warn)
                    .accessibilityIdentifier("secret.error")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { declineButton; mainButton }
                VStack(spacing: 8) { mainButton; declineButton }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(palette.ink)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .duetCard(cornerRadius: 22)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("secret.card")
        .ocKeepsTypingInView(editing)
        .onChange(of: editing) { _, value in typing(value) }
        .onChange(of: request.closed) { _, closed in if closed { value = "" } }
        .onChange(of: phase) { _, phase in if phase != .active { visible = false } }
        .onDisappear {
            if editing { typing(false) }
            value = ""
            submission.invalidate()
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if !typeSize.isAccessibilitySize {
                Image(systemName: "key").foregroundStyle(palette.muted).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader).accessibilityIdentifier("secret.title")
                if let place = request.kind == .macPassword ? request.service : request.site {
                    Text(verbatim: [place, request.browser].compactMap { $0 }.joined(separator: " · "))
                        .font(.footnote).foregroundStyle(palette.muted)
                        .accessibilityIdentifier("secret.site")
                }
                if !request.reason.isEmpty {
                    Text(verbatim: request.reason).font(.subheadline).padding(.top, 4)
                }
            }
        }
    }

    private var title: LocalizedStringKey {
        switch request.kind {
        case .password: "Sign in to \(request.service)"
        case .newPassword: "Create your \(request.service) account"
        case .code: "Enter the code from \(request.service)"
        case .vaultKey: "Connect 1Password"
        case .macPassword: "Enter your Mac password"
        }
    }

    private var prompt: LocalizedStringKey {
        switch request.kind {
        case .password, .macPassword: "Password"
        case .newPassword: "New password"
        case .code: "Code"
        case .vaultKey: "Service account key"
        }
    }

    private var note: LocalizedStringKey {
        switch request.kind {
        case .password, .code: "Hidden from the chat, but an agent could read it from the page."
        case .newPassword: "Save it in your password app first. It stays out of the chat, but an agent could read it from the page."
        case .vaultKey: "Kept on your server. The model never sees it. Chats can use every login in this vault."
        case .macPassword: "Goes only to this window on \(request.browser ?? "your Mac"). The model never sees it."
        }
    }

    private var closedNote: String? {
        if request.stopped { return "The Mac refused three passwords. Unbound waits a day before it asks again, so macOS doesn’t lock you out." }
        return request.closed ? "This window closed or changed on \(request.browser ?? "your Mac"). Nothing was filled in." : nil
    }

    private var field: some View {
        HStack(spacing: 8) {
            Group {
                if visible || request.kind == .code {
                    TextField(prompt, text: $value)
                } else {
                    SecureField(prompt, text: $value)
                }
            }
            .textFieldStyle(.plain)
            .textContentType(contentType)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif
            .submitLabel(.go)
            .onSubmit(fill)
            .focused($editing)
            .accessibilityIdentifier("secret.value")
            if request.kind != .code {
                Button(visible ? "Hide" : "Show", systemImage: visible ? "eye.slash" : "eye") { visible.toggle() }
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .ocIconSize().foregroundStyle(palette.muted)
                    .frame(width: 44, height: 28).contentShape(Rectangle())
                    .accessibilityIdentifier("secret.show")
            }
        }
        .ocField(needsAttention: submission.error != nil)
        .disabled(submission.isBusy)
    }

    #if os(iOS)
    private var contentType: UITextContentType? {
        switch request.kind {
        // iOS must not offer to save this one.
        case .macPassword: nil
        case .password, .vaultKey: .password
        case .newPassword: .newPassword
        case .code: .oneTimeCode
        }
    }
    #else
    private var contentType: NSTextContentType? {
        switch request.kind {
        case .macPassword: nil
        case .code: .oneTimeCode
        default: .password
        }
    }
    #endif

    private var newPassword: some View {
        HStack(spacing: 16) {
            Button("Make a strong password") {
                value = OCPasswordMaker.make()
                visible = true
                made = true
                copied = false
            }
            .accessibilityIdentifier("secret.make")
            if made {
                Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc", action: copy)
                    .accessibilityIdentifier("secret.copy")
            }
        }
        .font(.subheadline).buttonStyle(.plain).foregroundStyle(palette.accent)
        .frame(minHeight: 28)
        .disabled(submission.isBusy)
    }

    private var declineButton: some View {
        OCCardButton(request.stopped ? "Close" : "Not now", .quiet, busy: submission.action == .decline) {
            submission.start(.decline) { try await client.decline(request) } onSuccess: { onComplete() }
        }
        .disabled(submission.isBusy || !online)
        .accessibilityIdentifier("secret.decline")
    }

    @ViewBuilder private var mainButton: some View {
        if request.stopped {
            EmptyView()
        } else if request.closed {
            OCCardButton("Try again", .main, busy: submission.action == .again) {
                submission.start(.again) { try await client.again(request) } onSuccess: { onComplete() }
            }
            .disabled(submission.isBusy || !online)
            .accessibilityIdentifier("secret.again")
        } else { fillButton }
    }

    private var fillButton: some View {
        OCCardButton(request.kind == .vaultKey ? "Connect" : "Fill in", .main, busy: submission.action == .fill, action: fill)
            .disabled(submission.isBusy || value.isEmpty || !online)
            .accessibilityIdentifier("secret.fill")
    }

    private func fill() {
        guard !value.isEmpty, online else { return }
        let secret = value
        editing = false
        submission.start(.fill) { try await client.answer(request, value: secret) } onSuccess: {
            value = ""
            onComplete()
        }
    }

    #if !os(iOS)
    static func writeLocalPassword(_ value: String, to board: NSPasteboard) -> Bool {
        board.prepareForNewContents(with: .currentHostOnly)
        let item = NSPasteboardItem()
        // Clipboard managers leave out items with this mark.
        guard item.setString(value, forType: .string),
              item.setString("", forType: .init("org.nspasteboard.ConcealedType")),
              board.writeObjects([item]) else { return false }
        return true
    }
    #endif

    /// Copied passwords stay on this device and leave the clipboard after two minutes.
    private func copy() {
        #if os(iOS)
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: value]],
                                      options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
        #else
        let board = NSPasteboard.general
        guard Self.writeLocalPassword(value, to: board) else { return }
        let mine = board.changeCount
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(120))
            if NSPasteboard.general.changeCount == mine { NSPasteboard.general.clearContents() }
        }
        #endif
        copied = true
    }
}
