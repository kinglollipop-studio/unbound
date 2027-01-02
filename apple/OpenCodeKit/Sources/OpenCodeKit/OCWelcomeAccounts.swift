#if os(macOS)
import Foundation
import Observation

/// Signs a new Mac workspace in to the AI plans its owner already pays for.
@MainActor @Observable
final class OCWelcomeAccounts {
    enum ChatGPT: Equatable { case signedOut, waiting, signedIn, failed }
    enum Claude: Equatable { case signedOut, missing, outdated, installing, waiting, signedIn, failed, notInstalled }

    private(set) var chatGPT = ChatGPT.signedOut
    private(set) var claude = Claude.signedOut
    /// Another provider the person connected from the full list.
    private(set) var hasOther = false
    /// This server's ChatGPT sign-in needs a step that the short version can't show.
    var needsChatGPTForm = false

    var isReady: Bool { chatGPT == .signedIn || claude == .signedIn || hasOther }
    /// Claude is waiting for a decision of its own, so its button leads.
    var claudeLeads: Bool { [.missing, .outdated, .notInstalled].contains(claude) }

    @ObservationIgnored private let auth: OCIntegrationAuth
    @ObservationIgnored private let tools: OCClaudeCode
    @ObservationIgnored private let pause: Duration
    @ObservationIgnored private let open: (URL) -> Void
    @ObservationIgnored private var chatGPTTask: Task<Void, Never>?
    @ObservationIgnored private var claudeTask: Task<Void, Never>?
    // Count sign-ins as they start and end, so a slower `load` can't undo a newer result.
    @ObservationIgnored private var chatGPTChanges = 0
    @ObservationIgnored private var claudeChanges = 0
    @ObservationIgnored private var loadChanges = 0

    init(auth: OCIntegrationAuth, tools: OCClaudeCode = .onThisMac(), pause: Duration = .milliseconds(500),
         open: @escaping (URL) -> Void) {
        self.auth = auth
        self.tools = tools
        self.pause = pause
        self.open = open
    }

    func load() async {
        loadChanges += 1
        let load = loadChanges
        let changes = (chatGPT: chatGPTChanges, claude: claudeChanges)
        async let openAI = integration("openai")
        async let agent = integration("claude-agent")
        async let list = auth.providers()
        let found = (try? await openAI, try? await agent, try? await list)
        guard !Task.isCancelled else { return }
        // A sign-in that is under way reports its own result.
        if chatGPT != .waiting, chatGPTChanges == changes.chatGPT, let row = found.0 {
            if isConnected(row) { chatGPT = .signedIn } else if chatGPT == .signedIn { chatGPT = .signedOut }
        }
        if claude != .waiting, claude != .installing, claudeChanges == changes.claude, let row = found.1 {
            if isConnected(row) { claude = .signedIn } else if claude == .signedIn { claude = .signedOut }
        }
        if let list = found.2, load == loadChanges {
            hasOther = Self.hasOtherAccount(in: list)
        }
    }

    /// A downloaded model is a choice, not a signed-in account or a reason to
    /// continue with whatever model happens to be the server default.
    static func hasOtherAccount(in providers: [OCProviderEntry]) -> Bool {
        providers.contains { !["openai", "claude-agent"].contains($0.id) &&
            !OCProviderName.isLocal($0.id) && $0.hasReadyConnection }
    }

    // MARK: ChatGPT

    func signInToChatGPT() {
        guard chatGPT != .waiting else { return }
        chatGPT = .waiting
        chatGPTChanges += 1
        chatGPTTask = Task {
            defer { chatGPTChanges += 1 }
            do {
                if try await connectChatGPT() { chatGPT = .signedIn }
                else {
                    chatGPT = .signedOut
                    needsChatGPTForm = true
                }
            } catch { chatGPT = Task.isCancelled ? .signedOut : .failed }
        }
    }

    func cancelChatGPT() { chatGPTTask?.cancel() }

    private func connectChatGPT() async throws -> Bool {
        let row = try await integration("openai")
        if isConnected(row) { return true }
        guard let method = row.methods.first(where: \.isChatGPT), method.fields.isEmpty,
              let attempt = try await auth.connect(row.id, method: method, key: "", answers: [:],
                                                   browserOnServer: true) else { return false }
        var finished = false
        defer {
            if !finished {
                Task { [auth] in try? await auth.cancel(row.id, attemptID: attempt.id) }
            }
        }
        guard !attempt.needsCode else { return false }
        try Task.checkCancellation()
        open(attempt.url)
        let deadline = min(attempt.expires ?? .distantFuture, .now + 900)
        var misses = 0
        while Date.now < deadline {
            try await Task.sleep(for: pause * 4)
            guard let status = try? await auth.status(row.id, attemptID: attempt.id) else {
                try Task.checkCancellation()
                misses += 1
                if misses == 5 { break }
                continue
            }
            misses = 0
            if status == "pending" { continue }
            finished = true
            guard status == "complete" else { break }
            try await waitUntilConnected(row.id)
            return true
        }
        throw OCError("ChatGPT sign-in didn’t finish.")
    }

    // MARK: Claude

    func signInToClaude() { startClaude(installing: false) }
    func installClaude() { startClaude(installing: true) }
    func cancelClaude() { claudeTask?.cancel() }

    private func startClaude(installing: Bool) {
        guard claude != .waiting, claude != .installing else { return }
        claude = installing ? .installing : .waiting
        claudeChanges += 1
        claudeTask = Task {
            defer { claudeChanges += 1 }
            do {
                if installing {
                    do { try await tools.install() } catch {
                        claude = Task.isCancelled ? .missing : .notInstalled
                        return
                    }
                }
                switch try await tools.state() {
                case .missing:
                    claude = installing ? .notInstalled : .missing
                    return
                case .outdated:
                    claude = .outdated
                    return
                case .signedOut:
                    claude = .waiting
                    try await tools.signIn()
                case .ready:
                    claude = .waiting
                }
                try Task.checkCancellation()
                try await linkClaude()
                claude = .signedIn
            } catch { claude = Task.isCancelled ? .signedOut : .failed }
        }
    }

    /// OpenCode accepts the link even when Claude Code is signed out, and
    /// linking twice adds a second account, so a stale link goes first.
    private func linkClaude() async throws {
        let row = try await integration("claude-agent")
        if isConnected(row) { return }
        for old in row.connections { try await auth.changeCredential(old, remove: true) }
        guard let method = row.methods.first(where: \.isClaudeAgent) else {
            throw OCError("This OpenCode can’t use Claude Code.")
        }
        _ = try await auth.connect(row.id, method: method, key: "", answers: [:])
        try await waitUntilConnected(row.id)
    }

    // MARK: OpenCode

    /// Right after OpenCode starts, it doesn't know its providers yet.
    private func integration(_ id: String) async throws -> OCIntegration {
        for _ in 0..<20 {
            do { return try await auth.integration(id) } catch let error as OCError where error.status == 404 {
                try await Task.sleep(for: pause)
            }
        }
        return try await auth.integration(id)
    }

    private func waitUntilConnected(_ id: String) async throws {
        for _ in 0..<20 {
            if isConnected(try await integration(id)) { return }
            try await Task.sleep(for: pause)
        }
        throw OCError("OpenCode didn’t confirm the sign-in.")
    }

    /// A saved key only counts once its check hasn't refused it.
    private func isConnected(_ row: OCIntegration) -> Bool {
        guard !row.needsSignIn, row.connections.contains(where: { !$0.needsSignIn }) else { return false }
        guard let active = row.connections.first, !active.needsSignIn, active.kind == "key" else { return true }
        let record = OCProviderKeyChecks.shared.record(server: auth.api.pendingTaskScope, integrationID: row.id,
                                                       credentialID: active.id)
        if record?.state == .refused { return false }
        return true
    }
}
#endif
