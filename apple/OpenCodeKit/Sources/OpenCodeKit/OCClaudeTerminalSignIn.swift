import Observation
import SwiftUI

@Observable @MainActor
final class OCClaudeTerminalSignIn {
    private(set) var scopeCheck: Result<Void, OCClaudeHostAuth.DefaultSignInError>?
    private(set) var checkingScope = false
    private(set) var presented = false
    private(set) var working = false
    private(set) var session: OCTerminalSession?
    private(set) var account: OCClaudeHostAuth.Account?
    private(set) var linkConfirmed = false
    private(set) var message: String?
    private(set) var canRetryVerification = false
    private(set) var revision = UUID()

    private let terminals = OCProviderLoginTerminals.shared
    @ObservationIgnored private var auth: OCClaudeHostAuth?
    @ObservationIgnored private var attempt: OCProviderLoginTerminals.Attempt?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var scopeRead = UUID()

    var allowsDefaultSignIn: Bool {
        if case .success? = scopeCheck { return true }
        return false
    }

    func checkScope(api: OCAPI, directory: String) async {
        let read = UUID()
        scopeRead = read
        checkingScope = true
        defer { if scopeRead == read { checkingScope = false } }
        do {
            try await OCClaudeHostAuth(api: api, directory: directory).requireDefaultSignIn()
            if !Task.isCancelled, scopeRead == read { scopeCheck = .success(()) }
        } catch {
            if !Task.isCancelled, scopeRead == read {
                scopeCheck = .failure(error as? OCClaudeHostAuth.DefaultSignInError ?? .unconfirmed)
            }
        }
    }

    func cleanupNeeded(api: OCAPI) -> Bool { terminals.cleanupNeeded(for: api) }

    func recover(api: OCAPI) {
        Task { _ = try? await terminals.recover(api: api) }
    }

    func start(api: OCAPI, directory: String) {
        guard !working, !presented else { return }
        let auth = OCClaudeHostAuth(api: api, directory: directory)
        self.auth = auth
        account = nil
        linkConfirmed = false
        canRetryVerification = false
        message = nil
        presented = true
        working = true
        Task { [self] in
            do {
                let attempt = try await terminals.open(api: api, directory: directory) { presented }
                self.attempt = attempt
                working = false
                guard presented else { finish(nil); return }
                let pty = OCPty(api: api, directory: directory)
                let id = attempt.terminalID
                session = OCTerminalSession(pty: pty, running: id, onLoginExit: { [weak self] in self?.finish($0) })
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(OCProviderLoginTerminals.loginSeconds + 3)) } catch { return }
                    let status = try? await pty.status(id)
                    guard !Task.isCancelled, let self, self.attempt?.terminalID == id else { return }
                    self.finish(status ?? .gone)
                }
            } catch {
                if let scopeError = error as? OCClaudeHostAuth.DefaultSignInError {
                    failScope(scopeError)
                } else if presented, !cleanupNeeded(api: api) {
                    message = "Couldn’t open the sign-in terminal on OpenCode."
                }
                presented = false
                working = false
            }
        }
    }

    func cancel() {
        guard presented else { return }
        presented = false
        if attempt != nil { finish(nil) }
        // If the create is still in flight, close that exact terminal when it answers.
    }

    private func finish(_ status: OCPty.Status?) {
        guard let attempt, let auth else { return }
        self.attempt = nil
        deadline?.cancel()
        deadline = nil
        session?.retireLogin()
        session = nil
        presented = false
        working = true
        Task {
            try? await terminals.close(attempt, api: auth.api)
            switch status {
            case .exited(0):
                await verify(auth)
            case .exited(124), .exited(137):
                message = "This sign-in expired. Start again."
            case .exited(127):
                message = "Install Claude Code 2.1.248 or later on the computer running OpenCode, then try again."
            case .exited(125):
                message = "OpenCode couldn’t start a time-limited sign-in terminal on this host."
            case .running:
                message = "Unbound stopped waiting for this sign-in. Check whether Claude Code signed in, or start again."
                canRetryVerification = true
            case .gone, .exited(nil):
                message = "OpenCode couldn’t tell how this sign-in ended. Check Claude Code on the host before trying again."
                canRetryVerification = true
            case nil:
                break
            default:
                message = "Claude Code didn’t finish signing in. Try again."
            }
            working = false
        }
    }

    func retryVerification() {
        guard !working, canRetryVerification || account != nil, let auth else { return }
        working = true
        Task {
            await verify(auth)
            working = false
        }
    }

    private func verify(_ auth: OCClaudeHostAuth) async {
        message = nil
        canRetryVerification = false
        account = nil
        linkConfirmed = false
        do {
            try await auth.requireDefaultSignIn()
            guard let account = try await auth.status() else {
                message = "Claude Code still reports that it is signed out. Try again."
                return
            }
            try await auth.requireDefaultSignIn()
            scopeCheck = .success(())
            self.account = account
            _ = try await auth.ensureExternalLink()
            linkConfirmed = true
            revision = UUID()
        } catch {
            if let scopeError = error as? OCClaudeHostAuth.DefaultSignInError {
                failScope(scopeError)
                canRetryVerification = scopeError == .unconfirmed
                return
            } else if let statusError = error as? OCClaudeHostAuth.StatusError {
                message = statusError.localizedDescription
            } else {
                message = account == nil ? "Couldn’t verify Claude Code sign-in on the host."
                    : "Claude Code signed in, but OpenCode didn’t confirm the model connection."
            }
            canRetryVerification = true
        }
    }

    private func failScope(_ issue: OCClaudeHostAuth.DefaultSignInError) {
        scopeRead = UUID()
        checkingScope = false
        scopeCheck = .failure(issue)
    }
}

/// The shared native terminal, kept in place while Safari is open.
struct OCClaudeLoginTerminalView: View {
    let signIn: OCClaudeTerminalSignIn
    @Environment(\.duetPalette) private var palette
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var fontSize = 15.0
    @State private var viewer = UUID()
    @State private var link: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Sign in to Claude Code")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Cancel") { signIn.cancel() }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("opencode.claude.terminal.cancel")
                }
                Text("Open Claude’s link in the terminal. Copy the code from your browser, then come back, paste it into the prompt, and press Return.")
                    .font(.subheadline).foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.bottom, 14)
            Divider()
            if let session = signIn.session {
                OCTerminalPane(session: session, viewer: viewer, fontSize: fontSize,
                               openLink: { link = $0 }, pinch: { _ in }, copy: { _, _ in },
                               startNew: {}, dismiss: {}, showsShellActions: false)
                if let link {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            if let host = link.host {
                                Text(verbatim: host).font(.footnote).foregroundStyle(palette.muted)
                            }
                            Button("Open sign-in in browser", systemImage: "arrow.up.right.square") {
                                self.link = nil
                                openURL(link)
                            }
                            .buttonStyle(DuetButtonStyle(.primary))
                            .accessibilityIdentifier("opencode.terminal.link.open")
                        }
                        Spacer()
                        Button("Close link", systemImage: "xmark") { self.link = nil }
                            .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                    }
                    .padding(12)
                }
                #if os(iOS)
                OCTerminalKeys(session: session, showsReturn: true)
                #endif
            } else {
                ProgressView("Opening terminal on OpenCode…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.background)
        .foregroundStyle(palette.ink)
        .ocHiddenInAppSwitcher()
        .interactiveDismissDisabled()
        .onDisappear { signIn.cancel() }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 400)
        #endif
    }
}
