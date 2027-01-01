#if os(macOS)
import AppKit
import Observation
import SwiftUI

struct OCChromeBridgeSection: View {
    @Bindable var workspace: OCWorkspace
    @Environment(\.duetPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    @State private var nameDraft = ""
    @State private var editingName = false
    @State private var shareSession: OCSession?
    @State private var confirmingForget = false
    @State private var showingSetup = false
    @State private var copiedAddress = false
    @State private var chromeURL: URL?
    @State private var launchIssue: String?

    private var bridge: OCChromeClientMCP { workspace.chromeBridge }
    private var extensionURL: URL? { OCChromeClientMCP.extensionURL }
    private let extensionsAddress = "chrome://extensions"

    private var statusText: String {
        let selected = workspace.selected
        return bridge.statusText(online: workspace.isOnline, directory: selected?.archivedAt == nil ? selected?.directory : nil)
    }

    private var readyToShare: Bool {
        guard workspace.isOnline, let row = workspace.selected, row.archivedAt == nil,
              let path = row.directory else { return false }
        return bridge.connectedDirectories.contains(path)
    }

    private var statusTint: Color {
        if bridge.enabled && bridge.extensionConnected && !bridge.connectedDirectories.isEmpty {
            return palette.ok
        }
        return bridge.enabled ? palette.accentInk : palette.muted
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Google Chrome on this Mac")
                .font(.headline)
                .foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: Binding(
                    get: { bridge.enabled },
                    set: { enabled in
                        bridge.setEnabled(enabled)
                        workspace.syncChromeBridge()
                    }
                )) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Label("Chrome Bridge", systemImage: "macwindow.on.rectangle")
                            .font(.body.weight(.medium))
                            .foregroundStyle(palette.ink)
                        Spacer(minLength: 8)
                        Text(verbatim: statusText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(statusTint)
                    }
                }
                .toggleStyle(.switch)
                .accessibilityIdentifier("computer.chrome.toggle")

                Text("Share one open tab with a conversation, or allow specific sites in the Chrome extension so Unbound can open them in background tabs.")
                    .font(.subheadline)
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)

                if bridge.enabled {
                    Divider().overlay(palette.border)

                    HStack(spacing: 8) {
                        Text("Name in OpenCode")
                            .font(.subheadline)
                            .foregroundStyle(palette.muted)
                        Spacer()
                        if editingName {
                            TextField("Mac name", text: $nameDraft)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 210)
                                .font(.caption.monospaced())
                            Button("Save") {
                                bridge.setServerName(nameDraft)
                                editingName = false
                            }
                            .ocProminent()
                            .controlSize(.small)
                        } else {
                            Text(verbatim: bridge.serverName)
                                .font(.caption.monospaced())
                                .foregroundStyle(palette.ink)
                                .textSelection(.enabled)
                            Button("Edit") {
                                nameDraft = bridge.serverName
                                editingName = true
                            }
                            .buttonStyle(.link)
                            .controlSize(.small)
                        }
                    }

                    if let issue = Self.displayedIssue(chromeIssue: bridge.chrome.issue, bridgeIssue: bridge.lastIssue,
                                                       extensionConnected: bridge.extensionConnected,
                                                       chromeEnabled: bridge.chrome.enabled) {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(palette.warn)
                    }

                    if !bridge.extensionConnected {
                        DisclosureGroup("Set up Unbound for Chrome", isExpanded: $showingSetup) {
                            extensionSetup.padding(.top, 8)
                        }
                    } else {
                        Button("Share Chrome Tab…", systemImage: "plus.rectangle.on.rectangle") {
                            shareSession = workspace.selected
                        }
                        .ocProminent()
                        .disabled(!readyToShare)
                        .accessibilityIdentifier("computer.chrome.share")

                        if !bridge.recentHandoffs.isEmpty {
                            Divider().overlay(palette.border)
                            ForEach(bridge.recentHandoffs) { notice in
                                HStack(alignment: .center, spacing: 8) {
                                    Image(systemName: notice.status == .returned ? "arrow.uturn.left.circle" : "xmark.circle")
                                        .foregroundStyle(notice.status == .returned ? palette.ok : palette.muted)
                                    Text(verbatim: notice.status == .returned
                                         ? "Tab returned (\(notice.origin.isEmpty ? notice.handle : notice.origin))"
                                         : "Tab unlinked (\(notice.origin.isEmpty ? notice.handle : notice.origin))")
                                        .font(.footnote)
                                        .foregroundStyle(palette.ink)
                                    Spacer()
                                    if notice.status == .returned, let thread = workspace.openThread(notice.sessionID) {
                                        Button("Insert prompt") {
                                            guard !thread.draftReadFailed else { return }
                                            thread.composer.appendIdea(notice.promptSnippet)
                                            thread.saveDraft()
                                            bridge.dismissHandoff(notice)
                                        }
                                        .buttonStyle(.link)
                                        .controlSize(.small)
                                        .disabled(thread.draftReadFailed)
                                    }
                                    Button("Dismiss", systemImage: "xmark") {
                                        bridge.dismissHandoff(notice)
                                    }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    if bridge.hasPinnedProfile {
                        Button("Forget Chrome Profile…", role: .destructive) { confirmingForget = true }
                            .buttonStyle(.bordered)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .duetCard(cornerRadius: 18)
        }
        .sheet(item: $shareSession) { session in
            OCChromeTabClaimSheet(workspace: workspace, session: session)
        }
        .confirmationDialog("Forget this Chrome profile?", isPresented: $confirmingForget) {
            Button("Forget profile", role: .destructive) { bridge.forgetChromeProfile() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Unbound will unlink the Chrome profile on this Mac. Your open tabs and sign-ins remain untouched in Chrome.")
        }
        .task { findChrome() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { findChrome() }
        }
    }

    private var extensionSetup: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let url = extensionURL {
                HStack(spacing: 10) {
                    if let chromeURL {
                        Button("Open Chrome") {
                            launchIssue = nil
                            NSWorkspace.shared.openApplication(at: chromeURL, configuration: .init()) { _, error in
                                let failed = error != nil
                                Task { @MainActor in
                                    launchIssue = failed ? "Couldn’t open Chrome. Open it from Applications." : nil
                                }
                            }
                        }
                        .ocProminent()
                        .controlSize(.small)
                    }
                    Button(copiedAddress ? "Copied chrome://extensions" : "Copy Extensions address") {
                        let board = NSPasteboard.general
                        board.clearContents()
                        copiedAddress = board.setString(extensionsAddress, forType: .string)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Text("1. Open `chrome://extensions` and turn on **Developer mode**.")
                    .font(.footnote).foregroundStyle(palette.muted)
                Text("2. Drag the **Unbound Chrome** folder below onto the Extensions page (or click **Load unpacked**).")
                    .font(.footnote).foregroundStyle(palette.muted)
                HStack(spacing: 10) {
                    Label("Unbound Chrome", systemImage: "folder.fill")
                        .font(.footnote.weight(.semibold))
                        .padding(.vertical, 6).padding(.horizontal, 10)
                        .background(palette.subtle, in: RoundedRectangle(cornerRadius: 8))
                        .onDrag { NSItemProvider(object: url as NSURL) }
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                }
                Text("3. Open **Unbound for Chrome** from Chrome’s Extensions menu. Choose **Connect this profile**, or **Try again** if it was already enabled.")
                    .font(.footnote).foregroundStyle(palette.muted)
                if let launchIssue {
                    Text(launchIssue).font(.footnote).foregroundStyle(palette.warn)
                }
            } else {
                Text("Chrome sharing is unavailable in this version of Unbound.")
                    .font(.footnote).foregroundStyle(palette.warn)
            }
        }
    }

    private func findChrome() {
        let found = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome")
        if found != chromeURL { launchIssue = nil }
        chromeURL = found
    }

    /// Prefer Chrome link errors over stale OpenCode socket errors when Chrome is disconnected.
    static func displayedIssue(chromeIssue: String?, bridgeIssue: String?,
                               extensionConnected: Bool, chromeEnabled: Bool) -> String? {
        chromeIssue ?? (extensionConnected || !chromeEnabled ? bridgeIssue : nil)
    }
}

@MainActor @Observable
final class OCChromeTabClaimState {
    private(set) var code = ""
    private(set) var busy = false
    private(set) var error: String?
    private(set) var claimed: OCChromeClientMCP.ClaimedChromeTab?
    @ObservationIgnored private var dismissed = false

    func editCode(_ text: String) {
        guard !busy else { return }
        code = text
    }

    func claim(isCurrentConversation: Bool, directory: String?,
               release: @escaping @MainActor (OCChromeClientMCP.ClaimedChromeTab) async -> Void,
               perform: @escaping @MainActor (String, String) async throws -> OCChromeClientMCP.ClaimedChromeTab) {
        guard !busy, !dismissed, claimed == nil else { return }
        guard isCurrentConversation, let directory else {
            error = "Return to the conversation where you started sharing this tab."
            return
        }
        let submittedCode = code
        busy = true
        error = nil
        Task { [weak self] in
            defer { self?.busy = false }
            guard self?.dismissed == false else { return }
            do {
                let result = try await perform(submittedCode, directory)
                guard let self, !self.dismissed else {
                    await release(result)
                    return
                }
                self.claimed = result
                self.code = ""
            } catch is CancellationError {
                return
            } catch {
                guard let self, !self.dismissed else { return }
                self.error = error.localizedDescription
            }
        }
    }

    func didDismiss() {
        // Cancelling the exchange would close the socket shared by every linked tab.
        dismissed = true
    }
}

private struct OCChromeTabClaimSheet: View {
    let workspace: OCWorkspace
    let session: OCSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.duetPalette) private var palette
    @State private var state = OCChromeTabClaimState()

    private var isCurrentConversation: Bool {
        workspace.activeID == session.id && workspace.selected?.directory == session.directory
    }

    var body: some View {
        NavigationStack {
            Form {
                if let claimed = state.claimed {
                    Section("Tab linked") {
                        Label(claimed.origin, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(palette.ok)
                        if claimed.status == "paused" {
                            Text("Switch to another tab in Chrome to let Unbound use the shared tab.")
                                .font(.footnote)
                                .foregroundStyle(palette.muted)
                        }
                        Button("Insert into conversation draft") {
                            guard isCurrentConversation, let thread = workspace.thread, thread.id == claimed.sessionID,
                                  !thread.draftReadFailed else { return }
                            thread.composer.appendIdea(claimed.promptSnippet)
                            thread.saveDraft()
                            dismiss()
                        }
                        .ocProminent()
                        .disabled(!isCurrentConversation || workspace.thread?.draftReadFailed == true)
                    }
                } else {
                    Section("Share an open Chrome tab") {
                        Text("Open **Unbound for Chrome** on the tab you want to share, click **Share this tab**, and paste the 16-character code here. Keep the code out of chat.")
                            .font(.subheadline)
                            .foregroundStyle(palette.muted)
                        SecureField("16-character share code", text: Binding(
                            get: { state.code },
                            set: { state.editCode($0) }
                        ))
                            .font(.body.monospaced())
                            .autocorrectionDisabled()
                            .disabled(state.busy)
                        if let error = state.error {
                            Text(error).font(.footnote).foregroundStyle(palette.warn)
                        }
                    }
                }
            }
            .ocForm()
            .navigationTitle("Share Chrome Tab")
            .toolbar {
                if state.claimed == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(state.busy ? "Claiming…" : "Claim Tab") { startClaim() }
                            .disabled(state.busy || state.code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                OCFinishToolbarItem {
                    Button("Done") { dismiss() }.ocCancelKey { dismiss() }
                }
            }
        }
        .frame(minWidth: 440, minHeight: 280)
        .onDisappear { state.didDismiss() }
    }

    private func startClaim() {
        let bridge = workspace.chromeBridge
        let sessionID = session.id
        state.claim(isCurrentConversation: isCurrentConversation, directory: session.directory, release: { tab in
            await bridge.releaseSharedTab(tab)
        }) { code, directory in
            try await bridge.claimSharedTab(
                code: code,
                sessionID: sessionID,
                directory: directory
            )
        }
    }
}
#endif
