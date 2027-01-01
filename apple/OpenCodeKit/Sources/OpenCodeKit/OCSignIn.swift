import Observation
import SwiftUI
#if os(iOS)
import SafariServices
#endif

struct OCSignIn: View {
    /// A provider’s page in Connections. Sign-in for a service still opens over the app.
    var isPage = false
    let api: OCAPI
    let directory: String
    let integrationID: String
    var onChange: (() -> Void)? = nil
    var automatic = false
    var serviceName: String?
    var verifiedLogo: String?
    var endpointHost: String?
    var provider: OCProviderEntry?
    var keyOnly = false

    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @Environment(OCCatalogChanges.self) private var catalogs: OCCatalogChanges?
    @State private var status = OCSignInStatus()
    @State private var claudeSignIn = OCClaudeTerminalSignIn()
    @State private var claudeReadRevision: UUID?
    @State private var method: OCAuthMethod?
    @State private var fields: [String: OCValue] = [:]
    @State private var apiKey = ""
    @State private var attempt: OCOAuthAttempt?
    @State private var response = ""
    @FocusState private var enteringAuthorization: Bool
    @State private var handoff = OCSignInHandoff()
    @State private var didStart = false
    @State private var confirming = false
    @State private var completed = false
    @State private var waiting = false
    @State private var working = false
    @State private var error: String?
    @State private var feedback: String?
    @State private var remove: OCConnection?
    @State private var check = 0
    @State private var viewEpoch = UUID()
    @State private var providerFacts: OCProviderFacts?
    @State private var providerReadFailed = false
    @State private var providerReadID = UUID()
    @State private var keyChecks = OCProviderKeyChecks.shared

    private struct ReadScope: Hashable {
        let server: UUID
        let directory: String
        let integration: String
        let revision: UUID
    }

    private var readScope: ReadScope {
        ReadScope(server: api.scopeID, directory: directory, integration: integrationID, revision: status.refreshID)
    }

    private var integration: OCIntegration? { status.integration }
    private var canReadIntegration: Bool { provider == nil || provider?.integration != nil }
    private var title: String { serviceName ?? integration.map { OCProviderName.title($0.id, reported: $0.name) } ?? provider?.name ?? "Connection" }

    private var currentProvider: OCProviderEntry? {
        provider.map {
            var entry = OCProviderEntry(id: $0.id, name: title, integration: integration ?? $0.integration,
                                        available: providerFacts?.available ?? $0.available)
            if let active = entry.activeKeyConnection {
                let record = keyChecks.record(server: api.pendingTaskScope, integrationID: entry.id,
                                              credentialID: active.id)
                entry.keyCheck = record?.state ?? .unchecked
                entry.keyPrefixNote = record?.prefixNote
            }
            entry.webAddress = providerFacts?.address ?? $0.webAddress ?? entry.webAddress
            return entry
        }
    }

    private var activeKeyCheck: OCKeyCheckState {
        guard currentProvider?.activeKeyConnection != nil else { return .unchecked }
        return currentProvider?.keyCheck ?? .unchecked
    }

    private var canCheckSavedKey: Bool {
        guard method == nil, attempt == nil, currentProvider?.activeKeyConnection != nil else { return false }
        switch activeKeyCheck {
        case .unchecked, .inconclusive, .refused: return true
        default: return false
        }
    }

    private var keyErrorMessage: String? {
        guard method == nil, currentProvider?.activeKeyConnection != nil, activeKeyCheck == .refused else { return nil }
        return "\(title) didn’t accept this key."
    }

    private var keyFeedback: String? {
        guard method == nil, currentProvider?.activeKeyConnection != nil else { return nil }
        switch activeKeyCheck {
        case .checking: return "Checking this key with \(title)…"
        case .accepted: return "\(title) accepted this key."
        case .inconclusive(let issue): return issue.explanation(provider: title)
        case .unchecked, .refused: return nil
        }
    }

    private var draftKeyPrefixNote: String? {
        guard method?.kind == .key else { return nil }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        return providerFacts?.keyPrefixNote(for: key, savedID: integrationID)
    }
    private var providerID: String? {
        guard !automatic, let integration, !integration.isMCP else { return nil }
        return integration.id
    }
    private var claudeOverview: Bool {
        isPage && currentProvider?.id == "claude-agent" && canReadIntegration && !automatic
            && method == nil && attempt == nil && !completed && !working
    }

    private var providerRevision: OCSignInStatus.ProviderRevision? {
        guard let provider else { return nil }
        return OCCatalogRead(scope: catalogs?.revision(.models, in: directory),
                             revision: provider.id == "claude-agent" ? catalogs?.revision(.limitsAccess, in: directory) : nil)
    }

    private var overviewProviderRevision: OCSignInStatus.ProviderRevision? {
        OCSignInStatus.overviewRevision(providerRevision, formOpen: method != nil, browserOpen: attempt != nil,
                                        working: working || (canReadIntegration && status.loading))
    }

    private var auth: OCIntegrationAuth { .init(api: api, directory: directory) }
    private var unfinished: Bool { attempt != nil || working }
    /// A key or a change is on its way to the server, so leaving now would hide how it went.
    private var saving: Bool { working && method?.kind != .oauth }
    private var localOpenCode: Bool {
        #if os(macOS)
        OCIntegrationAuth.isLoopback(api.baseURL.host)
        #else
        false
        #endif
    }

    private var methods: [OCAuthMethod] {
        guard let integration else { return [] }
        let methods = integration.signInMethods(browserOnServer: localOpenCode)
        if keyOnly { return methods.filter { $0.kind == .key } }
        guard providerID == "openai" else { return methods }
        let preferred = localOpenCode ? "chatgpt-token-sharing" : "chatgpt-headless"
        return methods.filter { $0.methodID == preferred }
            + methods.filter { $0.methodID != preferred }
    }

    var body: some View {
        Group {
            OCEntryScroll(focusedControl: enteringAuthorization ? "opencode.provider.authorization" : nil) { _ in
                VStack(alignment: .leading, spacing: 18) {
                    if claudeOverview, let currentProvider {
                        claude(currentProvider)
                    } else {
                        standardContent
                    }
                    if integrationID == "claude-agent", !claudeOverview { claudeSignInResult }
                    if let error = error ?? status.pollError ?? status.loadError ?? keyErrorMessage {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.callout).foregroundStyle(palette.warn)
                            .fixedSize(horizontal: false, vertical: true).padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading).duetCard(cornerRadius: 16)
                    }
                    if let feedback = feedback ?? keyFeedback {
                        Text(feedback).font(.footnote).foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if canCheckSavedKey {
                        Button("Check key", systemImage: "arrow.clockwise") { startKeyCheck() }
                            .buttonStyle(OCConnectionActionStyle(fixedWidth: false))
                            .disabled(working)
                            .accessibilityIdentifier("opencode.provider.key.check")
                    }
                    if !claudeOverview, provider != nil, method == nil, attempt == nil {
                        OCProviderDetails(facts: providerFacts, failed: providerReadFailed) {
                            Task { await reloadProvider() }
                        }
                    }
                }
                .foregroundStyle(palette.ink)
                .padding(claudeOverview ? 16 : 20)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(palette.background)
            .navigationTitle(claudeOverview ? "" : automatic || attempt != nil ? "Sign in" : provider == nil ? "Connection" : "Model provider")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if unfinished {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            // On a provider’s page, back to its choices. Over the app, back to where the owner was.
                            if isPage, !automatic, attempt != nil { cancel() } else { dismiss() }
                        }.disabled(saving)
                    }
                } else if !isPage {
                    OCFinishToolbarItem {
                        Button("Done") { dismiss() }.ocCancelKey { if !saving { dismiss() } }.disabled(saving)
                    }
                }
            }
            .navigationBarBackButtonHidden(unfinished)
        }
        .ocStack(unless: isPage)
        .ocEscapeGoesBack(if: isPage, unless: saving) { dismiss() }
        #if os(macOS)
        .frame(minWidth: isPage ? nil : 440, idealWidth: isPage ? nil : 515, minHeight: isPage ? nil : 380, idealHeight: isPage ? nil : 520)
        #else
        .sheet(item: $handoff.page) { page in
            OCSignInBrowser(url: page.url)
                .ignoresSafeArea()
        }
        #endif
        .sheet(isPresented: Binding(get: { claudeSignIn.presented }, set: { if !$0 { claudeSignIn.cancel() } })) {
            OCClaudeLoginTerminalView(signIn: claudeSignIn)
        }
        .interactiveDismissDisabled(working || claudeSignIn.presented)
        .task(id: readScope) { await loadAndStartIfNeeded() }
        .task(id: "\(attempt?.id ?? "")/\(check)") {
            if let attempt { await poll(attempt) }
        }
        .onChange(of: handoff.revision) { _, _ in
            handleBrowserReturn()
        }
        .onChange(of: claudeSignIn.revision) { _, revision in
            providerFacts = nil
            Task {
                await reload()
                if claudeSignIn.revision == revision { claudeReadRevision = revision }
                onChange?()
            }
        }
        .onChange(of: api.scopeID) { _, _ in
            claudeSignIn.cancel()
            claudeSignIn = OCClaudeTerminalSignIn()
            claudeReadRevision = nil
        }
        .onChange(of: overviewProviderRevision) { _, revision in
            guard phase == .active, status.needsProviderRead(revision) else { return }
            let epoch = viewEpoch
            Task {
                // Back can expose a revision that changed while the form was open.
                // A save or the regular credential reload may already have read it.
                guard viewEpoch == epoch, phase == .active,
                      status.needsProviderRead(overviewProviderRevision) else { return }
                await reload()
            }
        }
        .onChange(of: phase) { _, value in
            if value == .active { handleBrowserReturn() }
            if value == .active, attempt != nil { check &+= 1 }
            if value == .active, attempt == nil, !working, !status.loading || !canReadIntegration {
                Task { await reload() }
            }
        }
        .onDisappear {
            // A compact Safari sheet can cover this view entirely.
            guard handoff.page == nil else { return }
            status.invalidate()
            providerReadID = UUID()
            viewEpoch = UUID()
            working = false
            if attempt != nil { cancel() }
        }
        .confirmationDialog("Remove this connection?", isPresented: Binding(
            get: { remove != nil }, set: { if !$0 { remove = nil } }
        ), titleVisibility: .visible, presenting: remove) { target in
            Button("Remove connection", role: .destructive) {
                Task { await editCredential(target, removing: true) }
            }
        } message: { target in
            Text(target.shared
                 ? "This sign-in is shared. Removing it signs out every model provider and connection that uses it."
                 : "OpenCode will remove this saved sign-in.")
        }
    }

    @ViewBuilder private var standardContent: some View {
        if let currentProvider {
            OCProviderHeader(entry: currentProvider, guide: providerFacts?.guide,
                             authenticating: method != nil || attempt != nil)
            if let host = attempt?.url.host, !confirming {
                Text(verbatim: host).font(.subheadline).foregroundStyle(palette.muted)
            }
        } else {
            connectionHeader
        }

        if completed {
            Label("Signed in", systemImage: "checkmark.circle.fill")
                .foregroundStyle(palette.ok).frame(maxWidth: .infinity)
        } else if let attempt {
            browser(attempt)
        } else if working && method?.kind == .oauth && method?.fields.isEmpty == true {
            progress("Opening sign-in…")
        } else if let method {
            configure(method)
        } else if let integration {
            overview(integration)
        } else if !canReadIntegration {
            Text("OpenCode manages this provider through its host or workspace settings.")
                .font(.callout).foregroundStyle(palette.muted)
        } else if status.loading {
            progress("Checking connection…")
        } else {
            action("Try again") { Task { await loadAndStartIfNeeded() } }
        }
    }

    @ViewBuilder private func claude(_ entry: OCProviderEntry) -> some View {
        let connection = entry.integration
        let needsSignIn = connection?.needsSignIn == true || connection?.connections.first?.needsSignIn == true
        let linked = entry.hasReadyConnection || connection?.connections.isEmpty == false
        if let credential = entry.claudeMeterCredentialID {
            OCClaudeAccountUsage(api: api, directory: directory, credential: credential) { count in
                VStack(alignment: .leading, spacing: 12) {
                    claudeHeader(entry, subtitle: count.map { $0 == 1 ? String(localized: "1 account") : String(localized: "\($0) accounts") }
                                 ?? String(localized: "Claude Code"))
                    claudeSignInResult
                }
            } footer: { count in
                if (count ?? 0) <= 1 {
                    replaceClaudeSignIn(connection)
                } else if claudeSignIn.allowsDefaultSignIn {
                    Text(OCClaudeHostAuth.DefaultSignInError.scoped.localizedDescription)
                        .font(.callout).foregroundStyle(palette.muted)
                }
            }
        } else {
            let awaiting = status.loading && !linked && !needsSignIn
            claudeHeader(entry, subtitle: needsSignIn ? String(localized: "Sign-in needed") : linked || awaiting
                         ? String(localized: "Claude Code") : String(localized: "Not connected"))
            claudeSignInResult
            if awaiting {
                progress("Checking connection…")
            } else if (needsSignIn || !linked), claudeSignIn.allowsDefaultSignIn,
                      let method = connection?.methods.first(where: \.isClaudeAgent) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(needsSignIn ? "Sign in to Claude Code" : "Connect Claude Code").font(.headline)
                    Text("Open Claude Code in Terminal, approve the sign-in in your browser, then return here to finish. This replaces any existing Claude Code sign-in on this host.")
                        .font(.subheadline).foregroundStyle(palette.muted)
                    action(LocalizedStringKey(methodName(method)), icon: "terminal") { choose(method) }
                        .accessibilityIdentifier("opencode.claude.connection.sign-in")
                        .disabled(claudeSignIn.working)
                }
                .padding(16).duetCard(cornerRadius: 17)
            } else if linked {
                Text("Usage unavailable").font(.subheadline).foregroundStyle(palette.muted)
            } else if status.loadError != nil {
                action("Try again") { Task { await loadAndStartIfNeeded() } }
            }
            OCClaudeProviderNotes(showsProjectsHelp: false, hasConnection: connection?.connections.contains(where: \.canManage) == true)
            if linked, !needsSignIn { replaceClaudeSignIn(connection) }
        }
    }

    @ViewBuilder private func replaceClaudeSignIn(_ connection: OCIntegration?) -> some View {
        if claudeSignIn.allowsDefaultSignIn, let method = connection?.methods.first(where: \.isClaudeAgent) {
            action(LocalizedStringKey(methodName(method)), icon: "person.crop.circle", primary: false) { choose(method) }
                .accessibilityIdentifier("opencode.claude.connection.sign-in-again")
                .disabled(claudeSignIn.working)
        }
    }

    @ViewBuilder private var claudeSignInResult: some View {
        if claudeSignIn.checkingScope, !claudeSignIn.working {
            progress("Checking Claude accounts…")
        } else if case .failure(let issue) = claudeSignIn.scopeCheck {
            Text(issue.localizedDescription).font(.callout).foregroundStyle(palette.muted)
            if issue == .unconfirmed {
                action("Check Claude accounts again", primary: false) {
                    if claudeSignIn.canRetryVerification {
                        claudeSignIn.retryVerification()
                    } else {
                        Task { await claudeSignIn.checkScope(api: api, directory: directory) }
                    }
                }
                .disabled(claudeSignIn.working)
            }
        }
        if claudeSignIn.working, !claudeSignIn.presented {
            progress("Checking Claude Code…")
        }
        if let verified = claudeSignIn.account {
            VStack(alignment: .leading, spacing: 6) {
                Label(claudeModelsReady ? "Connected" : "Claude Code signed in", systemImage: "checkmark.circle")
                    .font(.headline).foregroundStyle(palette.ok)
                    .accessibilityIdentifier("opencode.claude.sign-in.verified")
                if let email = verified.email {
                    Text(verbatim: email).font(.subheadline).foregroundStyle(palette.muted)
                }
            }
            if claudeModelsReady, claudeOverview {
                OCProviderDetails(facts: providerFacts, failed: providerReadFailed) {
                    Task { await reloadProvider() }
                }
            }
        }
        if let message = claudeSignIn.message {
            Text(verbatim: message).font(.callout).foregroundStyle(palette.muted)
        }
        if claudeSignIn.account != nil, claudeSignIn.linkConfirmed, !claudeModelsReady, !claudeSignIn.working {
            Text("OpenCode hasn’t confirmed that Claude models are ready on this host.")
                .font(.callout).foregroundStyle(palette.muted)
        }
        if claudeSignIn.allowsDefaultSignIn,
           claudeSignIn.canRetryVerification || (claudeSignIn.account != nil && !claudeModelsReady) {
            action("Check sign-in again", primary: false) { claudeSignIn.retryVerification() }
                .disabled(claudeSignIn.working)
        }
        if claudeSignIn.cleanupNeeded(api: api) {
            Text("OpenCode didn’t confirm that the sign-in terminal closed.")
                .font(.callout).foregroundStyle(palette.warn)
            action("Retry closing terminal", primary: false) { claudeSignIn.recover(api: api) }
                .accessibilityIdentifier("opencode.claude.terminal.retry-cleanup")
                .disabled(claudeSignIn.working)
        }
    }

    private var claudeModelsReady: Bool {
        guard claudeSignIn.linkConfirmed, claudeReadRevision == claudeSignIn.revision,
              status.loadError == nil, let integration, !integration.needsSignIn, let active = integration.connections.first,
              active.kind == "external", !active.needsSignIn, let providerFacts else { return false }
        return providerFacts.available && !providerFacts.models.isEmpty
    }

    private func claudeHeader(_ entry: OCProviderEntry, subtitle: String) -> some View {
        HStack(spacing: 12) {
            ConnectionLogo(service: providerFacts?.guide == nil ? nil : entry.id,
                           title: entry.name, size: 46)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: entry.name).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(verbatim: subtitle).font(.subheadline).foregroundStyle(palette.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let integration = entry.integration, let active = integration.connections.first, active.canManage {
                connectionMenu(active, in: integration, allowsSwitch: false)
                    #if os(macOS)
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    #endif
                    .accessibilityLabel("Manage Claude Agent connection")
                    .accessibilityIdentifier("opencode.claude.connection.menu")
            }
        }
    }

    private func connectionMenu(_ connection: OCConnection, in integration: OCIntegration, allowsSwitch: Bool = true) -> some View {
        Menu {
            if allowsSwitch && integration.connections.filter(\.canManage).count > 1 {
                Button("Use this connection", systemImage: "checkmark") {
                    Task { await editCredential(connection, removing: false) }
                }
            }
            Button("Remove connection", systemImage: "trash", role: .destructive) { remove = connection }
        } label: {
            Image(systemName: "ellipsis.circle").font(.title3).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Manage \(connection.label)")
        .disabled(working)
    }

    private var connectionHeader: some View {
        let logo = verifiedLogo ?? (providerID?.lowercased() == "recap" ? nil : providerID)
        return VStack(spacing: 12) {
            ConnectionLogo(service: logo, title: title, size: 62)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if let endpointHost {
                Text(verbatim: endpointHost).font(.subheadline).foregroundStyle(palette.muted)
                    .multilineTextAlignment(.center)
            }
            if let host = attempt?.url.host, host != endpointHost, !confirming {
                Text(verbatim: host).font(.subheadline).foregroundStyle(palette.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private func progress(_ message: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text(message).font(.callout).foregroundStyle(palette.muted)
        }
        .frame(maxWidth: .infinity).padding(.vertical, 14)
    }

    private func action(_ label: LocalizedStringKey, icon: String? = nil,
                        primary: Bool = true, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 8) {
                if let icon { Image(systemName: icon) }
                Text(label).multilineTextAlignment(.center)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(primary ? palette.primaryButtonForeground : palette.ink)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(primary ? palette.primaryButtonBackground : palette.subtle, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).disabled(working)
    }

    @ViewBuilder private func overview(_ integration: OCIntegration) -> some View {
        if !automatic && (integration.needsSignIn || integration.connections.contains(where: \.needsSignIn)) {
            Text("OpenCode reports that this connection needs attention.")
                .font(.callout).foregroundStyle(palette.warn)
        }
        if !integration.connections.isEmpty {
            VStack(spacing: 0) {
                ForEach(integration.connections) { connection in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(connection.label).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                            if connection.needsSignIn {
                                Text("Sign-in needed").font(.caption).foregroundStyle(palette.warn)
                            } else if connection.shared {
                                Text("Shared sign-in").font(.caption).foregroundStyle(palette.muted)
                            }
                        }
                        Spacer(minLength: 6)
                        // OpenCode lists the connection in use first.
                        if integration.connections.count > 1 && connection.id == integration.connections.first?.id {
                            Image(systemName: "checkmark").foregroundStyle(palette.ok)
                                .accessibilityLabel("In use")
                        }
                        if connection.canManage {
                            connectionMenu(connection, in: integration)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    if connection.id != integration.connections.last?.id { Divider().overlay(palette.border) }
                }
            }
            .duetCard(cornerRadius: 14)
        }

        if methods.isEmpty && integration.connections.isEmpty {
            Text("OpenCode doesn’t offer an interactive sign-in for this connection.")
                .font(.callout).foregroundStyle(palette.muted)
        }
        if methods.contains(where: isClaudeAgent) {
            Text("Claude Code must be installed on the computer running OpenCode.")
                .font(.callout).foregroundStyle(palette.muted)
            if provider == nil, let url = URL(string: "https://opencode.ai/docs/providers/#claude-agent") {
                Link("Claude Agent setup", destination: url)
            }
        }
        ForEach(methods.filter { !isClaudeAgent($0) || claudeSignIn.allowsDefaultSignIn }) { item in
            action(LocalizedStringKey(methodName(item)), icon: item.kind == .key ? "key" : "person.badge.key",
                   // A server on the owner's own computer rarely needs a key.
                   primary: item == methods.first && currentProvider?.hasReadyConnection != true
                       && !OCProviderName.isLocal(integration.id)) {
                choose(item)
            }
        }
    }

    private func isClaudeAgent(_ method: OCAuthMethod) -> Bool {
        integrationID == "claude-agent" && method.isClaudeAgent
    }

    private func methodName(_ method: OCAuthMethod) -> String {
        if isClaudeAgent(method) {
            return integration?.connections.contains(where: { $0.kind == "external" }) == true
                ? "Replace Claude Code sign-in" : "Use Claude Code sign-in"
        }
        if providerID == "openai", method.methodID == "chatgpt-headless" { return "Sign in with a device code" }
        // The server's own name for this is "Manually enter API Key".
        if method.kind == .key {
            return currentProvider?.keyRejected == true ? "Use another API key" : "Use an API key"
        }
        return method.name
    }

    @ViewBuilder private func configure(_ method: OCAuthMethod) -> some View {
        if method.kind == .key {
            if method == integration?.directRemoteKey(browserOnServer: localOpenCode) {
                Text("DigitalOcean’s browser sign-in only works on the computer running OpenCode. Use an API key to connect from here.")
                    .font(.callout).foregroundStyle(palette.muted)
            }
            let key = Self.keyInput($apiKey, working: $working)
            HStack(spacing: 8) {
                SecureField("API key", text: key)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
                    .onSubmit { Task { await start(method) } }
                    .accessibilityIdentifier("opencode.provider.key")
                PasteButton(payloadType: String.self) { values in
                    if let text = values.first { key.wrappedValue = text.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
                .labelStyle(.iconOnly).buttonBorderShape(.capsule)
            }
            .disabled(working)
            Text(draftKeyPrefixNote.map { "OpenCode saves this key on its host. " + $0 }
                 ?? "OpenCode saves this key on its host.")
                .font(.footnote)
                .foregroundStyle(draftKeyPrefixNote == nil ? palette.muted : palette.warn)
                .fixedSize(horizontal: false, vertical: true)
        }
        OCAuthFields(fields: method.fields, answers: $fields)
            .disabled(working)
        HStack {
            Button("Back") {
                self.method = nil
                fields = [:]
                apiKey = ""
                error = nil
            }
            .buttonStyle(DuetButtonStyle(.secondary))
            .disabled(working)
            Button(working ? "Connecting…" : method.kind == .key ? "Save API key" : "Continue") {
                Task { await start(method) }
            }
            .buttonStyle(DuetButtonStyle(.primary))
            .disabled(working || (method.kind == .key && apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                      || OCAuthFields.submission(method.fields, answers: fields) == nil)
        }
    }

    static func keyInput(_ key: Binding<String>, working: Binding<Bool>) -> Binding<String> {
        Binding(get: { key.wrappedValue }, set: { if !working.wrappedValue { key.wrappedValue = $0 } })
    }

    @ViewBuilder private func browser(_ attempt: OCOAuthAttempt) -> some View {
        if let notice = attempt.notice {
            Text(notice).font(.footnote).foregroundStyle(palette.muted)
        }
        if confirming || (working && !attempt.needsCode) {
            progress("Finishing sign-in…")
        } else {
            if attempt.needsCode || attempt.deviceCode != nil || !automatic && !attempt.isLoopbackCallback {
                Text(attempt.instructions).font(.callout).foregroundStyle(palette.muted).textSelection(.enabled)
                if let code = attempt.deviceCode {
                    HStack(spacing: 12) {
                        Text(verbatim: code).font(.title2.weight(.semibold).monospaced())
                            .foregroundStyle(palette.ink).textSelection(.enabled)
                            .lineLimit(1).minimumScaleFactor(0.6)
                            .accessibilityLabel("Code").accessibilityValue(code)
                        Spacer(minLength: 0)
                        Button("Copy", systemImage: "doc.on.doc") {
                            copyOCTranscriptText(code)
                            feedback = "Code copied."
                        }
                        .labelStyle(.titleAndIcon).buttonStyle(.plain).font(.subheadline.weight(.medium))
                        .frame(minHeight: 44).contentShape(Rectangle())
                        .accessibilityIdentifier("opencode.provider.code.copy")
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .duetCard(cornerRadius: 14)
                }
            }
            action(attempt.needsCode ? "Open sign-in" : "Continue sign-in", icon: "safari") {
                openBrowser(attempt)
            }
            if attempt.needsCode {
                verification(attempt)
            } else if attempt.allowsRedirect && !attempt.isLoopbackCallback {
                DisclosureGroup("Complete with a browser address") { verification(attempt) }
            }
        }
        if !waiting && status.pollError != nil {
            action("Check again", primary: false) {
                status.pollError = nil
                check &+= 1
            }
        }
    }

    private func loadAndStartIfNeeded() async {
        let epoch = viewEpoch
        guard attempt == nil, !completed else { return }
        await reload()
        guard !didStart, !working, method == nil, !Task.isCancelled, viewEpoch == epoch,
              let integration else { return }
        let item: OCAuthMethod?
        if automatic {
            item = integration.singleSignInMethod
        } else if integration.connections.allSatisfy(\.needsSignIn) {
            item = integration.directRemoteKey(browserOnServer: localOpenCode)
        } else {
            return
        }
        guard let item else { return }
        didStart = true
        choose(item)
    }

    private func openBrowser(_ current: OCOAuthAttempt) {
        guard current.id == attempt?.id, handoff.page == nil, !confirming else { return }
        #if os(iOS)
        if handoff.receiving {
            // Keep the app active while Safari handles the account and its consent page.
            handoff.page = current
            return
        }
        #endif
        openURL(current.url)
    }

    private func beginBrowser(_ current: OCOAuthAttempt) async {
        let scope = OCOAuthSubmissionScope(viewEpoch: viewEpoch, attemptID: current.id)
        if current.isLoopbackCallback && !localOpenCode && current.allowsRedirect {
            do {
                let auth = auth, id = integrationID
                try await handoff.start(current) {
                    Task { try? await auth.cancel(id, attemptID: current.id) }
                }
            } catch {
                if submissionScope == scope { returnFailed() }
                return
            }
            guard submissionScope == scope, !Task.isCancelled else { return }
            openBrowser(current)
        } else if !current.needsCode, current.deviceCode == nil, !current.isLoopbackCallback || localOpenCode, automatic {
            openBrowser(current)
        }
    }

    private func handleBrowserReturn() {
        guard let current = attempt, !confirming, let scope = submissionScope,
              let event = handoff.take(for: current.id, active: phase == .active) else { return }
        switch event {
        case .received(let address):
            confirming = true
            Task { await submit(current, browserAddress: address) }
        case .interrupted:
            // If iOS reclaimed the socket while the user was in an authenticator,
            // resume the same OpenCode attempt without reopening the consent page.
            Task {
                guard scope == submissionScope else { return }
                do { try await handoff.resume(current) }
                catch { if scope == submissionScope { returnFailed() } }
            }
        }
    }

    private func returnFailed(_ reason: String? = nil) {
        cancel()
        error = reason ?? "Couldn’t finish sign-in on this device. Try signing in again."
    }

    private func verification(_ attempt: OCOAuthAttempt) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField(attempt.needsCode ? "Authorization code" : "Browser redirect address", text: $response)
                .textFieldStyle(.roundedBorder)
                .focused($enteringAuthorization)
                .accessibilityIdentifier("opencode.provider.authorization")
                .id("opencode.provider.authorization")
            Button("Finish sign-in") { Task { await submit(attempt) } }
                .buttonStyle(DuetButtonStyle(.secondary))
                .disabled(working || response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func choose(_ item: OCAuthMethod) {
        if isClaudeAgent(item) {
            guard claudeSignIn.allowsDefaultSignIn else { return }
            claudeSignIn.start(api: api, directory: directory)
            return
        }
        method = item
        fields = [:]
        apiKey = ""
        response = ""
        error = nil
        status.pollError = nil
        feedback = nil
        if item.kind == .oauth && item.fields.isEmpty { Task { await start(item) } }
    }

    private func reload() async {
        guard !Task.isCancelled else { return }
        status.beganProviderRead(providerRevision)
        async let facts: Void = reloadProvider()
        async let claudeScope: Void = refreshClaudeScope()
        if canReadIntegration {
            await status.reload(using: auth, integrationID: integrationID)
        }
        _ = await (facts, claudeScope)
    }

    private func refreshClaudeScope() async {
        guard integrationID == "claude-agent" else { return }
        await claudeSignIn.checkScope(api: api, directory: directory)
    }

    private func reloadProvider() async {
        guard let entry = currentProvider ?? (integrationID == "claude-agent"
            ? OCProviderEntry(id: integrationID, name: "Claude Agent", integration: integration, available: false) : nil) else { return }
        let id = UUID()
        providerReadID = id
        providerReadFailed = false
        do {
            let facts = try await OCProviderFacts.read(api: api, directory: directory, entry: entry)
            guard !Task.isCancelled, providerReadID == id else { return }
            providerFacts = facts
        } catch {
            guard !Task.isCancelled, providerReadID == id else { return }
            providerFacts = nil
            providerReadFailed = true
        }
    }

    private func start(_ method: OCAuthMethod) async {
        guard !working, self.method == method,
              !isClaudeAgent(method),
              let answers = OCAuthFields.submission(method.fields, answers: fields) else { return }
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard method.kind != .key || !key.isEmpty else { return }
        working = true
        error = nil
        let epoch = viewEpoch
        let auth = auth
        defer { if viewEpoch == epoch { working = false } }
        do {
            let next = try await auth.connect(integrationID, method: method, key: key, answers: answers,
                                              browserOnServer: localOpenCode)
            guard viewEpoch == epoch else {
                if let next { try? await auth.cancel(integrationID, attemptID: next.id) }
                return
            }
            if let next {
                attempt = next
                await beginBrowser(next)
            } else {
                self.method = nil
                fields = [:]
                apiKey = ""
                feedback = method.kind == .key ? nil : "OpenCode linked the credential source."
                await reload()
                guard viewEpoch == epoch else { return }
                if method.kind == .key {
                    startKeyCheck(key: key, replacing: true)
                }
                onChange?()
            }
        } catch let issue as OCHostBrowserRequired {
            guard viewEpoch == epoch else { return }
            if let keyMethod = methods.first(where: { $0.kind == .key }) {
                choose(keyMethod)
                feedback = "Use an API key for this server. " + issue.localizedDescription
            } else {
                self.method = nil
                self.error = issue.localizedDescription
            }
        } catch {
            guard viewEpoch == epoch else { return }
            self.error = (error as? OCError)?.serverReason ?? OCServerSelection.explain(error)
        }
    }

    @MainActor private func startKeyCheck(key: String? = nil, replacing: Bool = false) {
        // OpenCode may keep or replace the credential id when a key is replaced, so check the active one.
        let active = provider == nil
            ? integration?.connections.first(where: { $0.kind == "key" })
            : currentProvider?.activeKeyConnection
        guard let active else { return }
        let server = api.pendingTaskScope
        if replacing {
            keyChecks.clear(server: server, integrationID: integrationID, credentialID: active.id)
        }
        guard let attempt = keyChecks.begin(server: server, integrationID: integrationID, credentialID: active.id) else { return }
        let checker = OCProviderKeyChecker(api: api, directory: directory, integrationID: integrationID,
                                           credentialID: active.id, providerName: title, key: key, checks: keyChecks)
        Task { @MainActor in
            await checker.run(attempt: attempt)
        }
    }

    private func poll(_ current: OCOAuthAttempt) async {
        waiting = true
        defer { if !Task.isCancelled { waiting = false } }
        var failures = 0
        while attempt?.id == current.id && !Task.isCancelled {
            do {
                let outcome = try await auth.status(integrationID, attemptID: current.id)
                guard !Task.isCancelled, attempt?.id == current.id else { return }
                failures = 0
                status.receivedPollStatus(outcome)
                if outcome == "complete" {
                    completed = automatic
                    error = nil
                    feedback = "Signed in with OpenCode."
                    clearAttempt()
                    onChange?()
                    if automatic { dismiss() }
                    return
                }
                if outcome == "failed" || outcome == "expired" {
                    clearAttempt()
                    error = outcome == "expired" ? "This sign-in expired. Start again."
                        : "The provider didn’t complete sign-in. Check the browser or start again."
                    return
                }
            } catch {
                guard !Task.isCancelled, attempt?.id == current.id else { return }
                failures += 1
                if failures == 3 {
                    status.pollError = "Couldn’t confirm sign-in with OpenCode. Check again."
                    return
                }
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func submit(_ current: OCOAuthAttempt, browserAddress: String? = nil) async {
        guard !working, let scope = submissionScope, scope.attemptID == current.id else { return }
        let input = browserAddress ?? response.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, input.utf8.count <= 16384,
              current.needsCode || current.redirectMatches(input) else {
            error = "Use the full address from this sign-in’s browser window."
            return
        }
        working = true
        error = nil
        defer { if submissionScope == scope { working = false } }
        await scope.resolve({
            try await auth.complete(integrationID, attemptID: current.id, code: input)
        }, current: { submissionScope }) { result in
            switch result {
            case .success:
                response = ""
                check &+= 1
            case .failure(let failure):
                let reason = (failure as? OCError)?.serverReason
                if browserAddress != nil { returnFailed(reason) }
                else { error = reason ?? "OpenCode didn’t accept that sign-in response. Check it and try again." }
            }
        }
    }

    private var submissionScope: OCOAuthSubmissionScope? {
        attempt.map { .init(viewEpoch: viewEpoch, attemptID: $0.id) }
    }

    private func clearAttempt() {
        attempt = nil
        method = nil
        fields = [:]
        response = ""
        handoff.finish()
        confirming = false
        waiting = false
        working = false
    }

    private func cancel() {
        guard let current = attempt else { return }
        let service = auth
        let target = integrationID
        clearAttempt()
        error = nil
        status.pollError = nil
        Task { try? await service.cancel(target, attemptID: current.id) }
    }

    private func editCredential(_ target: OCConnection, removing: Bool) async {
        guard !working else { return }
        let epoch = viewEpoch
        let auth = auth
        working = true
        error = nil
        feedback = nil
        defer { if viewEpoch == epoch { working = false } }
        do {
            let current = try await auth.integration(integrationID)
            guard viewEpoch == epoch else { return }
            guard current.connections.contains(target) else {
                status.show(current)
                error = "This connection changed. Check it before trying again."
                return
            }
            try await auth.changeCredential(target, remove: removing)
            guard viewEpoch == epoch else { return }
            feedback = removing ? "Connection removed." : "OpenCode switched connections."
            await reload()
            guard viewEpoch == epoch else { return }
            onChange?()
        } catch {
            guard viewEpoch == epoch else { return }
            self.error = "OpenCode couldn’t change this connection. Check it and try again."
        }
    }
}

@MainActor
protocol OCSignInReceiver: AnyObject {
    func start(_ attempt: OCOAuthAttempt, onReturn: @escaping @MainActor @Sendable (String) -> Void,
               onFailure: @escaping @MainActor @Sendable () -> Void) async throws
    func cancel()
}

extension OCBrowserReturn: OCSignInReceiver {}

/// The listener never retains the view presenting Safari. A dismissed workspace
/// releases its socket and abandons only its own pending OpenCode sign-in.
@MainActor @Observable
final class OCSignInHandoff {
    enum Event { case received(String), interrupted }
    private(set) var revision = 0
    var page: OCOAuthAttempt?
    @ObservationIgnored private let receiver: any OCSignInReceiver
    @ObservationIgnored private var pending: Event?
    @ObservationIgnored private var attemptID: String?
    @ObservationIgnored private var abandon: (@MainActor @Sendable () -> Void)?
    @ObservationIgnored private var deadline = Date.distantPast
    @ObservationIgnored private var expiration: Task<Void, Never>?
    var receiving: Bool { attemptID != nil }

    init(receiver: any OCSignInReceiver = OCBrowserReturn()) {
        self.receiver = receiver
    }

    isolated deinit {
        expiration?.cancel()
        receiver.cancel()
        abandon?()
    }

    func start(_ attempt: OCOAuthAttempt, abandon: @escaping @MainActor @Sendable () -> Void) async throws {
        self.abandon = abandon
        attemptID = attempt.id
        deadline = min(attempt.expires ?? .distantFuture, Date().addingTimeInterval(300))
        expiration?.cancel()
        expiration = Task { [weak self, deadline] in
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) } catch { return }
            guard let self, attemptID == attempt.id else { return }
            receiver.cancel()
            interrupted()
        }
        try await listen(attempt)
    }

    func resume(_ attempt: OCOAuthAttempt) async throws {
        guard attemptID == attempt.id, deadline > Date() else { throw CancellationError() }
        try await listen(attempt)
    }

    private func listen(_ attempt: OCOAuthAttempt) async throws {
        try await receiver.start(attempt) { [weak self] address in
            guard let self, attemptID == attempt.id else { return }
            guard deadline > Date() else { interrupted(); return }
            expiration?.cancel()
            pending = .received(address)
            page = nil
            revision &+= 1
        } onFailure: { [weak self] in
            guard let self, attemptID == attempt.id else { return }
            interrupted()
        }
    }

    private func interrupted() {
        guard pending == nil else { return }
        pending = .interrupted
        revision &+= 1
    }

    func take(for id: String, active: Bool) -> Event? {
        guard id == attemptID, let pending else { return nil }
        if case .interrupted = pending, !active { return nil }
        self.pending = nil
        return pending
    }

    func finish() {
        receiver.cancel()
        expiration?.cancel()
        expiration = nil
        page = nil
        abandon = nil
        pending = nil
        attemptID = nil
    }
}

struct OCOAuthSubmissionScope: Equatable {
    let viewEpoch: UUID
    let attemptID: String

    @MainActor
    func resolve(_ submit: () async throws -> Void, current: () -> Self?, receive: (Result<Void, any Error>) -> Void) async {
        let result: Result<Void, any Error>
        do {
            try await submit()
            result = .success(())
        } catch {
            result = .failure(error)
        }
        if !Task.isCancelled, current() == self { receive(result) }
    }
}

@MainActor @Observable
final class OCSignInStatus {
    typealias ProviderRevision = OCCatalogRead<UInt64?>

    private(set) var integration: OCIntegration?
    private(set) var loading = true
    private(set) var loadError: String?
    private(set) var refreshID = UUID()
    var pollError: String?

    @ObservationIgnored private var readID = UUID()
    @ObservationIgnored private var lastProviderRead: ProviderRevision?

    static func overviewRevision(_ revision: ProviderRevision?, formOpen: Bool,
                                 browserOpen: Bool, working: Bool) -> ProviderRevision? {
        guard !formOpen, !browserOpen, !working else { return nil }
        return revision
    }

    func needsProviderRead(_ revision: ProviderRevision?) -> Bool {
        revision != nil && revision != lastProviderRead
    }

    func beganProviderRead(_ revision: ProviderRevision?) {
        lastProviderRead = revision
    }

    func reload(using auth: OCIntegrationAuth, integrationID: String) async {
        let id = UUID()
        readID = id
        if integration == nil { loading = true }
        do {
            let current = try await auth.integration(integrationID)
            guard readID == id, !Task.isCancelled else { return }
            show(current)
        } catch {
            guard readID == id, !Task.isCancelled else { return }
            loading = false
            loadError = "Couldn’t load sign-in options from OpenCode."
        }
    }

    func show(_ current: OCIntegration) {
        integration = current
        loading = false
        loadError = nil
    }

    /// The credential reload belongs to the sheet, so ending the attempt can
    /// cancel polling without also cancelling the connection refresh.
    func receivedPollStatus(_ outcome: String) {
        pollError = nil
        guard outcome == "complete" else { return }
        invalidate()
        integration = nil
        loading = true
        loadError = nil
        refreshID = UUID()
    }

    func invalidate() { readID = UUID() }
}

#if os(iOS)
/// Sign-in stays in Safari. The app never reads browser contents or cookies.
private struct OCSignInBrowser: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let browser = SFSafariViewController(url: url)
        browser.dismissButtonStyle = .cancel
        return browser
    }

    func updateUIViewController(_ browser: SFSafariViewController, context: Context) {}
}
#endif
