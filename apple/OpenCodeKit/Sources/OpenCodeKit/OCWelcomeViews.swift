import SwiftUI

#if os(macOS)
/// The first screen on a Mac that has no Unbound workspace yet.
struct OCWelcome: View {
    let selection: OCServerSelection
    let connect: () -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        let hasHelper = selection.hasExecutableMacHelper
        ScrollView {
            VStack(spacing: 28) {
                OCWelcomeTitle("Welcome to Unbound",
                               detail: "A place to talk through work and have it done, on this Mac.",
                               mark: 76, working: selection.loading)
                VStack(spacing: 8) {
                    action(local: hasHelper, primary: true)
                    OCMacMemoryNotice().multilineTextAlignment(.center)
                    action(local: !hasHelper, primary: false)
                }
                .disabled(selection.loading)
                if let error = selection.error {
                    Label(error, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(palette.warn)
                }
            }
            .frame(maxWidth: 440).padding(28).frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
        .background(palette.background.ignoresSafeArea())
    }

    @ViewBuilder private func action(local: Bool, primary: Bool) -> some View {
        let startTitle: LocalizedStringKey = selection.loading ? "Getting ready…" : "Get started"
        let title: LocalizedStringKey = local ? startTitle : "Connect to another computer"
        let id = local ? "welcome.start" : "welcome.connect"
        let perform = local ? start : connect
        if primary {
            Button(action: perform) {
                Text(title).frame(width: 240)
            }
            .ocProminent().buttonBorderShape(.capsule).controlSize(.extraLarge)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier(id)
        } else {
            Button(title, action: perform)
                .buttonStyle(OCWelcomeLinkStyle())
                .accessibilityIdentifier(id)
        }
    }

    private func start() { Task { await selection.startMac() } }
}

struct OCMacMemoryNotice: View {
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Text("Unbound remembers preferences between chats. OpenCode can send recent chat text from your projects to the AI model it uses for daily cleanup. Turn it off in Settings → Server → Advanced → Experiments.")
            .font(.callout).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Signing in to an AI plan, then the first conversation.
struct OCWelcomeSignIn: View {
    let selection: OCServerSelection
    let workspace: OCWorkspace
    /// Leaves this workspace as it is and shows the choice of servers.
    let connect: () -> Void
    @Environment(\.duetPalette) private var palette
    @Environment(\.openURL) private var openURL
    @State private var accounts: OCWelcomeAccounts?
    @State private var showsProviders = false
    @State private var showsLocalModels = false
    @State private var localModel: OCModelOption?
    @State private var localAfterAccount = false
    @State private var starting = false
    @State private var issue: String?
    @State private var keyChecks = OCProviderKeyChecks.shared

    private var auth: OCIntegrationAuth { .init(api: workspace.api, directory: selection.macDirectory) }

    /// A local model picked after signing in is a deliberate override; one
    /// picked earlier gives way when an account signs in.
    static func usesLocalModel(_ local: OCModelOption?, chosenAfterAccount: Bool, accountReady: Bool) -> Bool {
        local != nil && (!accountReady || chosenAfterAccount)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                OCWelcomeTitle("Choose your AI",
                               detail: "Use a model on your own computer or sign in to an AI provider.")
                if let accounts {
                    VStack(spacing: 0) {
                        OCChatGPTRow(accounts: accounts)
                        Divider().padding(.leading, 76)
                        OCClaudeRow(accounts: accounts)
                    }
                    .duetCard(cornerRadius: 18)
                    .disabled(starting)
                }
                VStack(spacing: 8) {
                    proceed
                    if let chosen = localModel {
                        HStack(spacing: 0) {
                            Button(String(localized: "Local model: \(chosen.name)")) { showsLocalModels = true }
                                .accessibilityIdentifier("welcome.local-model")
                            Button("Clear") {
                                localModel = nil
                                localAfterAccount = false
                            }
                            .accessibilityIdentifier("welcome.local-model.clear")
                        }
                        .buttonStyle(OCWelcomeLinkStyle()).disabled(starting)
                    } else {
                        Button("Use a local model") { showsLocalModels = true }
                            .buttonStyle(OCWelcomeLinkStyle()).disabled(starting)
                            .accessibilityIdentifier("welcome.local-model")
                    }
                    Button("Use a different provider") { showsProviders = true }
                        .buttonStyle(OCWelcomeLinkStyle()).disabled(starting)
                        .accessibilityIdentifier("welcome.providers")
                    Button("Connect to another computer", action: connect)
                        .buttonStyle(OCWelcomeLinkStyle()).disabled(starting)
                        .accessibilityIdentifier("welcome.connect")
                }
                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle").font(.callout).foregroundStyle(palette.warn)
                }
            }
            // Held at the top, so the title stays put when a row grows.
            .padding(.top, 92)
            .frame(maxWidth: 560).padding(28).frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(palette.background.ignoresSafeArea())
        .task {
            let model = accounts ?? OCWelcomeAccounts(auth: auth) { openURL($0) }
            accounts = model
            await model.load()
        }
        .task { workspace.startEventReader() }
        .onChange(of: keyChecks.revision) { _, _ in reload() }
        .onChange(of: accounts?.isReady) { _, ready in
            if ready == true {
                localModel = nil
                localAfterAccount = false
            }
        }
        .onDisappear {
            accounts?.cancelChatGPT()
            accounts?.cancelClaude()
        }
        .sheet(isPresented: $showsLocalModels, onDismiss: reload) {
            OCLocalModelSetup(models: .init(api: auth.api, directory: auth.directory)) { model in
                localModel = model
                localAfterAccount = accounts?.isReady == true
            }
            .environment(\.duetPalette, palette)
        }
        .sheet(isPresented: $showsProviders, onDismiss: reload) {
            OCWelcomeProviders(auth: auth).environment(\.duetPalette, palette)
        }
        .sheet(isPresented: Binding(get: { accounts?.needsChatGPTForm == true },
                                    set: { accounts?.needsChatGPTForm = $0 }), onDismiss: reload) {
            OCSignIn(api: workspace.api, directory: selection.macDirectory, integrationID: "openai", serviceName: "ChatGPT")
                .environment(\.duetPalette, palette)
        }
    }

    @ViewBuilder private var proceed: some View {
        let button = Button { Task { await finish() } } label: {
            Text(starting ? "Opening…" : "Continue").frame(width: 240)
        }
        .buttonBorderShape(.capsule).controlSize(.extraLarge)
        .disabled(starting || (accounts?.isReady != true && localModel == nil))
        .accessibilityIdentifier("welcome.continue")
        if accounts?.claudeLeads == true { button.buttonStyle(.bordered) } else { button.ocProminent() }
    }

    private func reload() { Task { await accounts?.load() } }

    private func finish() async {
        guard !starting else { return }
        starting = true
        issue = nil
        defer { starting = false }
        do {
            for _ in 0..<50 where !workspace.isOnline { try await Task.sleep(for: .milliseconds(200)) }
            // Someone who left in the middle may already have the conversation.
            if workspace.sessions.isEmpty {
                try await workspace.create(title: "General", appearance: .init(icon: "house", color: "blue"))
            }
            // A signed-in provider wins over a local choice made before it.
            let accountReady = accounts?.isReady == true
            let useLocal = Self.usesLocalModel(localModel, chosenAfterAccount: localAfterAccount, accountReady: accountReady)
            let local = useLocal ? localModel : nil
            if localModel != nil, !useLocal {
                localModel = nil
                localAfterAccount = false
            }
            if let model = local?.reference {
                let roots = workspace.sessions.filter { $0.parentID == nil && $0.archivedAt == nil }
                guard let target = roots.first(where: { $0.appearance.primary }) ?? roots.first else {
                    throw OCError("OpenCode didn’t list a first conversation. Try again.")
                }
                if OCModelReference(native: target.model) != model {
                    let unavailable = String(localized: "Couldn’t use that local model. Check that the model is running, or clear it and choose another.")
                    guard let sessionDirectory = target.directory else { throw OCError(unavailable) }
                    let models = OCLocalModels(api: workspace.api, directory: sessionDirectory)
                    guard try await models.waitFor(model) else { throw OCError(unavailable) }
                    do {
                        let updated = try await OCModelClient(api: workspace.api).setSessionModel(model, session: target)
                        workspace.acceptSession(updated)
                    } catch {
                        throw OCError(unavailable)
                    }
                }
            }
            selection.finishSetup()
        } catch { issue = OCServerSelection.explain(error) }
    }
}

private struct OCChatGPTRow: View {
    let accounts: OCWelcomeAccounts

    var body: some View {
        switch accounts.chatGPT {
        case .signedOut:
            OCAccountRow(service: "openai", name: "ChatGPT", detail: "Opens ChatGPT in your browser") { signIn("Sign in") }
        case .waiting:
            OCAccountRow(service: "openai", name: "ChatGPT", detail: "Finish in your browser") {
                OCAccountProgress("Waiting", cancel: accounts.cancelChatGPT)
            }
        case .signedIn:
            OCAccountRow(service: "openai", name: "ChatGPT", detail: "Ready to use") { OCAccountDone() }
        case .failed:
            OCAccountRow(service: "openai", name: "ChatGPT", detail: "Sign-in didn’t finish") { signIn("Try again") }
        }
    }

    private func signIn(_ title: LocalizedStringKey) -> some View {
        Button(title, action: accounts.signInToChatGPT)
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
            .accessibilityHint("ChatGPT")
            .accessibilityIdentifier("welcome.chatgpt")
    }
}

private struct OCClaudeRow: View {
    let accounts: OCWelcomeAccounts
    @Environment(\.duetPalette) private var palette

    var body: some View {
        switch accounts.claude {
        case .signedOut:
            row("Opens Claude in your browser") { signIn("Sign in") }
        case .waiting:
            row("Finish in your browser") { OCAccountProgress("Waiting", cancel: accounts.cancelClaude) }
        case .installing:
            row("Your browser opens next so you can sign in") { OCAccountProgress("Installing") }
        case .signedIn:
            row("Ready to use") { OCAccountDone() }
        case .failed:
            row("Sign-in didn’t finish") { signIn("Try again") }
        case .missing:
            blocked("Needs Claude Code") {
                Text("Unbound reaches Claude through Claude Code, a free app from Anthropic that isn’t on this Mac yet. Unbound can install it for you.")
                    .font(.callout).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                install("Install and sign in")
            }
        case .outdated:
            blocked("Claude Code on this Mac needs an update") {
                HStack(spacing: 8) { install("Update and sign in"); download }
            }
        case .notInstalled:
            blocked("Claude Code couldn’t be installed. Check your internet connection.") {
                HStack(spacing: 8) { install("Try again"); download }
            }
        }
    }

    private func row(_ detail: LocalizedStringKey, @ViewBuilder action: () -> some View) -> some View {
        OCAccountRow(service: "claude", name: "Claude", detail: detail, action: action)
    }

    private func blocked(_ detail: LocalizedStringKey, @ViewBuilder more: () -> some View) -> some View {
        OCAccountRow(service: "claude", name: "Claude", detail: detail, action: { EmptyView() }, more: more)
    }

    private func signIn(_ title: LocalizedStringKey) -> some View {
        Button(title, action: accounts.signInToClaude)
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
            .accessibilityHint("Claude")
            .accessibilityIdentifier("welcome.claude")
    }

    private func install(_ title: LocalizedStringKey) -> some View {
        Button(title, action: accounts.installClaude)
            .ocProminent().buttonBorderShape(.capsule).controlSize(.large)
            .accessibilityIdentifier("welcome.claude.install")
    }

    private var download: some View {
        Link("Open Anthropic’s download page", destination: OCClaudeCode.downloadPage)
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
    }
}

private struct OCAccountRow<Action: View, More: View>: View {
    let service: String
    let name: String
    let detail: LocalizedStringKey
    let action: Action
    let more: More
    @Environment(\.duetPalette) private var palette

    init(service: String, name: String, detail: LocalizedStringKey, @ViewBuilder action: () -> Action,
         @ViewBuilder more: () -> More) {
        self.service = service
        self.name = name
        self.detail = detail
        self.action = action()
        self.more = more()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                ConnectionLogo(service: service, title: name, size: 44).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: name).font(.headline).foregroundStyle(palette.ink)
                    Text(detail).font(.callout).foregroundStyle(palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                action
            }
            if More.self != EmptyView.self {
                VStack(alignment: .leading, spacing: 12) { more }.padding(.leading, 58)
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 16)
    }
}

private extension OCAccountRow where More == EmptyView {
    init(service: String, name: String, detail: LocalizedStringKey, @ViewBuilder action: () -> Action) {
        self.init(service: service, name: name, detail: detail, action: action, more: { EmptyView() })
    }
}

private struct OCAccountDone: View {
    @Environment(\.duetPalette) private var palette

    var body: some View {
        Label("Signed in", systemImage: "checkmark").font(.body.weight(.semibold)).foregroundStyle(palette.ok)
    }
}

private struct OCAccountProgress: View {
    let title: LocalizedStringKey
    var cancel: (@MainActor () -> Void)?
    @Environment(\.duetPalette) private var palette

    init(_ title: LocalizedStringKey, cancel: (@MainActor () -> Void)? = nil) {
        self.title = title
        self.cancel = cancel
    }

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(title).foregroundStyle(palette.muted)
            if let cancel { Button("Cancel", action: cancel).buttonStyle(OCWelcomeLinkStyle()) }
        }
    }
}

/// Every provider OpenCode offers, for people who use neither plan.
private struct OCWelcomeProviders: View {
    let auth: OCIntegrationAuth
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @State private var result: OCInventoryResult<[OCProviderEntry]> = .loading
    @State private var selected: OCProviderEntry?
    @State private var revision = 0
    @State private var keyChecks = OCProviderKeyChecks.shared

    var body: some View {
        NavigationStack {
            ScrollView {
                OCProviders(query: "", installedOnly: false,
                            columns: [GridItem(.flexible(minimum: 0), alignment: .topLeading)],
                            result: result, refresh: { if result.beginRetry() { revision += 1 } }) { selected = $0 }
                    .padding(24)
            }
            .background(palette.background)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 480, idealHeight: 620)
        .sheet(item: $selected, onDismiss: { revision += 1 }) { entry in
            OCSignIn(api: auth.api, directory: auth.directory, integrationID: entry.id,
                     onChange: { revision += 1 }, provider: entry)
                .environment(\.duetPalette, palette)
        }
        .task(id: revision) {
            let ticket = revision
            do {
                let entries = try await auth.providers()
                if !Task.isCancelled, revision == ticket { result = .available(entries) }
            } catch {
                if !Task.isCancelled, revision == ticket { result = .failed }
            }
        }
        .onChange(of: keyChecks.revision) { _, _ in revision += 1 }
    }
}

private struct OCWelcomeLinkStyle: ButtonStyle {
    @Environment(\.duetPalette) private var palette
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold)).foregroundStyle(palette.accentInk)
            .opacity(!enabled ? 0.45 : configuration.isPressed ? 0.6 : 1)
            .padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle())
    }
}
#endif

struct OCWelcomeTitle: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    var mark: CGFloat?
    var working = false
    @Environment(\.duetPalette) private var palette

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey, mark: CGFloat? = nil, working: Bool = false) {
        self.title = title
        self.detail = detail
        self.mark = mark
        self.working = working
    }

    var body: some View {
        VStack(spacing: 10) {
            if let mark { UnboundEmblemMedallion(size: mark, isWorking: working).accessibilityHidden(true) }
            Text(title).font(.largeTitle.weight(.semibold)).tracking(-0.6).foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)
            Text(detail).font(.title3).foregroundStyle(palette.muted)
                // A wide window would leave two words alone on the last line.
                .frame(maxWidth: 640)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The only conversation in a new Mac workspace, before anything is written in it.
struct OCFirstConversation: View {
    static let ideas = [
        String(localized: "Look through my Downloads folder and suggest what to tidy up"),
        String(localized: "Help me plan a project"),
        String(localized: "Show me what you can do on this Mac"),
    ]
    let ask: (String) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(spacing: 22) {
            OCWelcomeTitle("What should we start with?",
                           detail: "Ask for anything. Unbound asks you before it deletes files for good, spends money or sends something as you.",
                           mark: 60)
            VStack(spacing: 8) {
                ForEach(Self.ideas, id: \.self) { idea in
                    Button { ask(idea) } label: {
                        HStack(spacing: 12) {
                            Text(verbatim: idea).multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                                .foregroundStyle(palette.muted)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 44)
                        .duetCard(cornerRadius: 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 38).frame(maxWidth: .infinity)
    }
}
