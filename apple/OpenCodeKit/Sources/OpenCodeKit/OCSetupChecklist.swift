import AVFoundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// An absent key is a first install, not a prompt to show on every upgrade.
@MainActor @Observable
final class OCSetupChecklistVisit {
    private static let key = "unbound.setupChecklist.profile"
    private static let finished = "finished"
    private let defaults: UserDefaults?
    private var profile: String? {
        didSet { defaults?.set(profile, forKey: Self.key) }
    }

    init(defaults: UserDefaults?, alreadyPaired: Bool) {
        self.defaults = defaults
        let saved = defaults?.string(forKey: Self.key)
        profile = saved ?? (alreadyPaired ? Self.finished : nil)
        if saved == nil, alreadyPaired { defaults?.set(Self.finished, forKey: Self.key) }
    }

    func begin(for profile: String) {
        if self.profile == nil { self.profile = profile }
    }

    func shouldOffer(for profile: String?) -> Bool {
        guard let profile, profile != Self.finished else { return false }
        return self.profile == profile
    }

    func finish(for profile: String?) {
        if shouldOffer(for: profile) { self.profile = Self.finished }
    }
}

struct OCSetupChecklistStatus {
    enum Server { case checking, online, offline }
    enum Provider: Equatable {
        case checking, notConnected, needsSignIn(String), failed, ready(String)
        var ready: Bool {
            switch self {
            case .ready: true
            default: false
            }
        }
    }
    enum Dictation: Equatable {
        case checking, needsMicrophone, microphoneOff, ready, needsModel, needsAppleDownload, unavailable
    }
    enum Notifications: Equatable {
        case checking, ready, notEnabled, notOnMac, needsSecureConnection, denied, paused, unavailable, relayUnavailable
    }

    var server: Server
    var provider: Provider
    var dictation: Dictation
    var notifications: Notifications

    var canSkipOptional: Bool { server == .online && provider.ready }
    var complete: Bool {
        canSkipOptional && dictation == .ready && (notifications == .ready || notifications == .notOnMac)
    }

    static func provider(in entries: [OCProviderEntry]) -> Provider {
        let models = entries.filter(\.isModelAccount)
        if let ready = models.first(where: \.hasReadyConnection) { return .ready(ready.name) }
        if let attention = models.first(where: \.needsAttention) { return .needsSignIn(attention.name) }
        return .notConnected
    }

    /// A failed enable attempt on a server or build without alert delivery
    /// reads as a relay limitation, not as a reason to check Notifications settings.
    static func resolvedNotifications(_ current: Notifications, relayReady: Bool?) -> Notifications {
        guard relayReady == false else { return current }
        switch current {
        case .notEnabled, .unavailable: return .relayUnavailable
        default: return current
        }
    }
}

enum OCSetupChecklistRoute: String, Identifiable {
    case server, providers, dictation, notifications
    var id: Self { self }
}

struct OCSetupChecklist<Destination: View>: View {
    let workspace: OCWorkspace
    let directory: String
    let firstDay: Bool
    let finish: () -> Void
    @ViewBuilder let destination: (OCSetupChecklistRoute) -> Destination

    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 36.0
    @State private var route: OCSetupChecklistRoute?
    @State private var checks = OCSetupChecklistChecks()
    @State private var keyChecks = OCProviderKeyChecks.shared

    private var status: OCSetupChecklistStatus {
        let server: OCSetupChecklistStatus.Server = workspace.isOnline ? .online : workspace.checking ? .checking : .offline
        let provider: OCSetupChecklistStatus.Provider = if server != .online || checks.providers.isLoading { .checking }
            else if let entries = checks.providers.value { OCSetupChecklistStatus.provider(in: entries) }
            else { .failed }
        #if os(iOS)
        let current = OCNotificationSummary.checklistStatus(for: workspace.api)
        let notifications = OCSetupChecklistStatus.resolvedNotifications(current, relayReady: checks.relayReady)
        #else
        let notifications: OCSetupChecklistStatus.Notifications = .notOnMac
        #endif
        return .init(server: server, provider: provider, dictation: checks.dictation, notifications: notifications)
    }

    private var read: OCSetupChecklistChecks.Read? {
        guard route == nil, phase == .active else { return nil }
        return .init(directory: directory, models: workspace.catalogs.revision(.models, in: directory),
                     connections: workspace.catalogs.revision(.connections, in: directory), online: workspace.isOnline,
                     keyChecks: keyChecks.revision)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header.padding(.bottom, 34)
                section("To start chatting", detail: String(localized: "\(readyCount) of 2 ready")) {
                    serverRow
                    divider
                    providerRow
                }
                .padding(.bottom, 36)
                section("Optional", detail: String(localized: "You can do these later")) {
                    dictationRow
                    divider
                    notificationsRow
                }
                .padding(.bottom, 16)
                if firstDay {
                    action(status.canSkipOptional ? "Skip optional steps" : "Not now", id: "dismiss", tint: palette.muted) {
                        finish()
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, firstDay ? 32 : 16)
            .padding(.bottom, 20)
            .frame(maxWidth: 540)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(palette.background.ignoresSafeArea())
        .ocPage($route) { route in
            destination(route)
                #if os(iOS)
                .toolbar(.visible, for: .navigationBar)
                #endif
        }
        .task(id: read) {
            if let read { await checks.refresh(read, workspace: workspace) }
        }
        .onChange(of: phase) { _, value in
            if value != .active { checks.checkedRead = nil }
        }
        .onChange(of: read != nil && checks.checkedRead == read && status.complete, initial: true) { _, complete in
            if firstDay, complete { finish() }
        }
        #if os(iOS)
        .toolbar(firstDay ? .hidden : .visible, for: .navigationBar)
        #endif
        .ocOnEscape(firstDay && route == nil) { finish() }
    }

    private var readyCount: Int { (status.server == .online ? 1 : 0) + (status.provider.ready ? 1 : 0) }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Unbound").font(.subheadline.weight(.semibold)).foregroundStyle(actionInk)
            Text("Setup checklist").font(.system(size: titleSize, weight: .semibold))
                .tracking(-0.8).foregroundStyle(palette.ink)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("setup.checklist.title")
            Text("See what’s ready and fix what’s missing.").font(.body).foregroundStyle(palette.muted)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func section<Rows: View>(_ title: LocalizedStringKey, detail: String, @ViewBuilder rows: () -> Rows) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
            layout {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: detail).font(.subheadline).foregroundStyle(palette.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0, content: rows)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 20))
                .overlay { RoundedRectangle(cornerRadius: 20).strokeBorder(palette.border).allowsHitTesting(false) }
        }
    }

    private var divider: some View { Divider().overlay(palette.border).accessibilityHidden(true) }
    private var actionInk: Color { palette.theme == .unbound ? palette.accent : palette.accentInk }

    private var serverRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 12) { icon("server.rack"); title("Server") }
                    .frame(maxWidth: .infinity, alignment: .leading)
                if status.server == .online {
                    Button { open(.server) } label: { badge("Connected").frame(minHeight: 44).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Server connected")
                        .accessibilityHint("Opens Server settings")
                        .accessibilityIdentifier("setup.checklist.server")
                } else if status.server == .checking {
                    Text("Checking…").font(.subheadline).foregroundStyle(palette.muted)
                }
            }
            if status.server == .offline {
                Text("Can’t reach your server; check the connection in Server settings.")
                    .font(.subheadline).foregroundStyle(palette.muted)
                action("Check connection", id: "server", tint: actionInk) { open(.server) }
            }
        }
        .padding(16)
    }

    private var providerRow: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                icon("sparkles")
                VStack(alignment: .leading, spacing: 3) {
                    switch status.provider {
                    case .needsSignIn(let name), .ready(let name):
                        title(verbatim: name)
                    case .checking, .notConnected, .failed:
                        title("AI provider")
                    }
                    switch status.provider {
                    case .checking:
                        detail(status.server == .offline ? "Connect to your server to check the AI provider." : "Checking the AI provider…")
                    case .failed:
                        detail("Couldn’t check the AI provider; open the provider list to try again.")
                    case .notConnected, .needsSignIn:
                        Text("Not connected").font(.subheadline).foregroundStyle(palette.channelTint("red"))
                    case .ready:
                        badge("Connected")
                    }
                }
            }
            switch status.provider {
            case .notConnected, .needsSignIn, .failed:
                connectButton
            case .ready:
                action("View AI providers", id: "providers", tint: actionInk) { open(.providers) }
            case .checking: EmptyView()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 12)
    }

    private var connectButton: some View {
        Button { open(.providers) } label: {
            HStack(spacing: 8) {
                Text("Connect an AI provider")
                arrow("arrow.right")
            }
            .font(.body.weight(.semibold)).multilineTextAlignment(.center)
            .padding(.vertical, 12).padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 49)
            .foregroundStyle(palette.primaryButtonForeground)
            .background(palette.primaryButtonBackground, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("setup.checklist.connect")
    }

    private var dictationRow: some View {
        optional("Dictation", icon: "mic") {
            switch status.dictation {
            case .checking: detail("Checking dictation…")
            case .ready: badge("Ready")
            case .needsMicrophone: detail("Try dictation to allow microphone access.")
            case .microphoneOff: detail("Microphone access is off.")
            case .needsModel: detail("Choose a dictation model in Dictation settings.")
            case .needsAppleDownload: detail("Apple dictation needs a download; try it in Dictation settings.")
            case .unavailable: detail("Couldn’t check dictation; open Dictation settings to try again.")
            }
            action(status.dictation == .microphoneOff ? "Open microphone settings" : "Open Dictation settings",
                   id: "dictation", tint: actionInk) {
                if status.dictation == .microphoneOff, let url = OCDictationButton.microphoneSettings { openURL(url) }
                else { open(.dictation) }
            }
        }
    }

    private var notificationsRow: some View {
        optional("Notifications", icon: "bell") {
            switch status.notifications {
            case .checking: detail("Checking notifications…")
            case .ready: badge("Ready")
            case .notEnabled:
                ForEach(OCAlertSetupCopy.notEnabledDetails(pushTopic: OCBuildProfile.current.pushTopic, device: notificationDevice), id: \.self) { text in
                    detail(verbatim: text)
                }
            case .notOnMac: detail(verbatim: OCAlertSetupCopy.notOnMac)
            case .needsSecureConnection: detail("Alerts need a secure server address; see Notifications settings.")
            case .denied: detail("Alerts are off for Unbound; turn them on in Notifications settings.")
            case .paused: detail("Alerts are paused; turn them back on in Notifications settings.")
            case .unavailable: detail("Alerts couldn’t connect; check Notifications settings.")
            case .relayUnavailable:
                ForEach(OCAlertSetupCopy.relayDetails(pushTopic: OCBuildProfile.current.pushTopic), id: \.self) { text in
                    detail(verbatim: text)
                }
            }
            action(status.notifications == .notEnabled ? "Set up alerts" : "Open Notifications settings",
                   id: "notifications", tint: actionInk) { open(.notifications) }
        }
    }

    private func optional<Contents: View>(_ name: LocalizedStringKey, icon symbol: String,
                                          @ViewBuilder contents: () -> Contents) -> some View {
        HStack(alignment: .top, spacing: 12) {
            icon(symbol)
            VStack(alignment: .leading, spacing: 4) {
                title(name)
                contents()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.top, 15)
        .padding(.bottom, 10)
    }

    private func title(_ value: LocalizedStringKey) -> some View {
        Text(value).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
    }

    private func title(verbatim value: String) -> some View {
        Text(verbatim: value).font(.body.weight(.semibold)).foregroundStyle(palette.ink)
    }

    private func detail(_ value: LocalizedStringKey) -> some View {
        Text(value).font(.subheadline).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var notificationDevice: OCAlertSetupCopy.Device {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
        #else
        .mac
        #endif
    }

    private func detail(verbatim value: String) -> some View {
        Text(verbatim: value).font(.subheadline).foregroundStyle(palette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .medium))
            .frame(width: 42, height: 42)
            .foregroundStyle(palette.ink)
            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(true)
    }

    private func arrow(_ symbol: String = "chevron.right") -> some View {
        Image(systemName: symbol).font(.caption.weight(.semibold)).accessibilityHidden(true)
    }

    private func badge(_ value: LocalizedStringKey) -> some View {
        HStack(spacing: 5) {
            arrow("checkmark")
            Text(value).font(.footnote.weight(.semibold))
        }
        .foregroundStyle(palette.ok)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(palette.ok.opacity(0.11), in: Capsule())
    }

    private func action(_ value: LocalizedStringKey, id: String, tint: Color, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 7) { Text(value); if id != "dismiss" { arrow() } }
                .font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                .padding(.vertical, 7)
                .frame(minHeight: 44, alignment: .topLeading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("setup.checklist." + id)
    }

    private func open(_ destination: OCSetupChecklistRoute) {
        checks.checkedRead = nil
        route = destination
    }
}

@MainActor @Observable
private final class OCSetupChecklistChecks {
    struct Read: Equatable {
        let directory: String
        let models: UInt64
        let connections: UInt64
        let online: Bool
        let keyChecks: Int
    }

    var checkedRead: Read?
    private(set) var providers: OCInventoryResult<[OCProviderEntry]> = .loading
    private(set) var dictation: OCSetupChecklistStatus.Dictation = .checking
    #if os(iOS)
    private(set) var relayReady: Bool?
    #endif

    func refresh(_ read: Read, workspace: OCWorkspace) async {
        let api = workspace.api
        async let accounts: Void = readProviders(read, api: api)
        #if os(iOS)
        async let alerts: Void = readRelay(read, api: api)
        #endif
        await readDictation(read, workspace: workspace)
        await accounts
        #if os(iOS)
        await alerts
        #endif
        if !Task.isCancelled { checkedRead = read }
    }

    private func readProviders(_ read: Read, api: OCAPI) async {
        guard read.online, !read.directory.isEmpty else { return }
        do {
            let entries = try await OCIntegrationAuth(api: api, directory: read.directory).providers()
            if !Task.isCancelled { providers = .available(entries) }
        } catch {
            if !Task.isCancelled { providers = .failed }
        }
    }

    #if os(iOS)
    private func readRelay(_ read: Read, api: OCAPI) async {
        guard read.online, api.baseURL.scheme == "https" else { return }
        let info = try? await OCPushClient(api: api).info()
        if !Task.isCancelled { relayReady = info?.topic == Bundle.main.bundleIdentifier && info != nil }
    }
    #endif

    private func readDictation(_ read: Read, workspace: OCWorkspace) async {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted: dictation = .microphoneOff; return
        case .notDetermined: dictation = .needsMicrophone; return
        case .authorized: break
        @unknown default: dictation = .unavailable; return
        }
        guard read.online, !read.directory.isEmpty else { dictation = .checking; return }
        let api = workspace.api
        let store = workspace.voiceSettings ?? .shared
        _ = await store.refresh(api: api)?.value
        guard !Task.isCancelled else { return }
        let result: OCSetupChecklistStatus.Dictation
        do {
            let choice = try store.dictation(api: api)
            if choice == .apple {
                result = try await OCAppleDictation().needsDownload() ? .needsAppleDownload : .ready
            } else {
                let service = OCTranscriptionClient(api: api).dictation(directory: read.directory, preference: .success(choice))
                _ = try await service.resolve()
                result = .ready
            }
        } catch let issue as OCTranscriptionError {
            switch issue {
            case .modelLoading: result = .unavailable
            case .noDictationModel, .multipleModels, .modelUnavailable, .appleLanguageUnavailable, .openAIKeyRequired:
                result = .needsModel
            default: result = .unavailable
            }
        } catch {
            result = .unavailable
        }
        if !Task.isCancelled { dictation = result }
    }
}
