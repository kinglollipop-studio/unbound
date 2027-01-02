import Foundation
import Observation
import SwiftUI

/// Where the demo keeps what the app usually saves on the device. Nothing here is the person's own,
/// and all of it goes when the demo closes.
enum OCDemoStorage {
    static let suite = "\(OCBuildProfile.current.storageDirectory).demo"
    static let folder = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)

    static func owns(_ profile: String) -> Bool { OCDemoServer.owns(URL(string: profile)) }

    static var defaults: UserDefaults { UserDefaults(suiteName: suite) ?? .standard }

    /// The saved copies of a demo go to its own folder, whatever they are.
    static func folder(_ usual: URL, for profile: String) -> URL {
        owns(profile) ? folder.appending(component: usual.lastPathComponent) : usual
    }

    static func clear() {
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// The system can end the app while the demo is open. What was left goes at the next start, after the app has opened.
    static func clearLeftovers() {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        clear()
    }
}

extension UserDefaults {
    /// Choices for one server. The demo's stay apart from the person's.
    static func ocProfile(_ profile: String) -> UserDefaults {
        OCDemoStorage.owns(profile) ? OCDemoStorage.defaults : .standard
    }
}

/// One run of the built-in demo: the app's own screens over a server that only exists in memory.
@MainActor @Observable
final class OCDemo: Identifiable {
    enum Way { case exit, connect, again }

    nonisolated let id = UUID()
    /// The app inside the demo. The person's own app stays as it was behind it.
    let app: OpenCodeApplication
    @ObservationIgnored let server: OCDemoServer
    /// The color mode chosen inside the demo. The window around it follows.
    var appearance: Int
    @ObservationIgnored private let leave: (Way) -> Void
    @ObservationIgnored private var pending: Way?
    @ObservationIgnored private var ended = false

    /// Nil only when the address of the demo could not be made, which the app then reports.
    init?(pace: Double = 1, makeStory: OCDemoStory = OCDemoStory(), leave: @escaping (Way) -> Void) {
        OCDemoStorage.clear()
        try? FileManager.default.createDirectory(at: OCDemoStorage.folder, withIntermediateDirectories: true)
        // The demo opens in the person's own colors. What they change there stays there.
        let mine = UserDefaults.standard, demo = OCDemoStorage.defaults
        for key in ["unbound.appearance", "duet.visualTheme"] {
            if let value = mine.object(forKey: key) { demo.set(value, forKey: key) }
        }
        appearance = mine.integer(forKey: "unbound.appearance")
        let server = OCDemoServer(pace: pace, story: makeStory)
        guard let api = try? OCAPI(baseURL: server.baseURL, token: "demo", transport: server.transport) else {
            server.close()
            return nil
        }
        let selection = OCServerSelection(loadToken: { _ in nil }, transport: server.transport, defaults: nil)
        selection.selectServer = { _ in }
        selection.writeToken = { _, _ in }
        selection.removeToken = { _ in }
        selection.learn.finish()
        let app = OpenCodeApplication(server: selection, voiceShortcutLaunch: OCVoiceShortcutLaunch())
        self.server = server
        self.app = app
        self.leave = leave
        selection.resume(api, snapshot: nil)
        app.synchronizeWorkspace(api: api, profile: selection.selectedKey, restoredScope: nil)
        app.tab = .chat
        Task { await selection.confirm(api) }
    }

    /// Leaves once an open sheet has closed, so that no sheet outlives its page.
    func go(_ way: Way) {
        guard !ended else { return }
        if app.sheet == nil { leave(way) } else {
            pending = way
            app.dismissPanel()
        }
    }

    func panelClosed() {
        guard let way = pending else { return }
        pending = nil
        if !ended { leave(way) }
    }

    /// Ends the run and removes everything it saved.
    func end() {
        guard !ended else { return }
        ended = true
        app.synchronizeWorkspace(api: nil, profile: nil, restoredScope: nil)
        OCDraftWriter.finishWrites()
        server.close()
        OCDemoStorage.clear()
    }
}

extension EnvironmentValues {
    /// The demo that this page belongs to, or nothing in the person's own app.
    @Entry var ocDemo: OCDemo?
    /// The same window already shows the Demo mark beside this page.
    @Entry var ocDemoMarked = false
}

/// The workbench of the demo, with the parts of the root that belong to it. Alerts, widgets, the Watch,
/// links and the tutorial stay with the person's own app.
struct OCDemoRoot: View {
    let demo: OCDemo
    let sceneID: UUID

    var body: some View {
        OCDemoWorkbench(demo: demo, sceneID: sceneID)
            .environment(\.ocDemo, demo)
            .defaultAppStorage(OCDemoStorage.defaults)
    }
}

private struct OCDemoWorkbench: View {
    let demo: OCDemo
    let sceneID: UUID
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    @State private var presentation = OCWindowPresentation()
    @AppStorage("duet.visualTheme") private var theme: DuetVisualTheme = .unbound
    @AppStorage("unbound.appearance") private var appearance = 0
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var width
    #endif

    private var app: OpenCodeApplication { demo.app }
    private var forcedScheme: ColorScheme? { appearance == 0 ? nil : appearance == 2 ? .dark : .light }
    private var palette: DuetPalette { .resolved(for: forcedScheme ?? scheme, theme: theme) }
    private var readerID: UInt64? { app.workspace?.eventReaderID(sceneOutsideBackground: phase != .background) }

    private var sheet: Binding<OCPanel?> {
        Binding(get: { Self.covers(app.sheet) ? nil : app.sheet }, set: { value in
            if let value { app.present(value) } else if !Self.covers(app.sheet) { app.dismissPanel() }
        })
    }

    #if os(iOS)
    private var cover: Binding<OCPanel?> {
        Binding(get: { Self.covers(app.sheet) ? app.sheet : nil },
                set: { if $0 == nil, Self.covers(app.sheet) { app.dismissPanel() } })
    }
    private static func covers(_ panel: OCPanel?) -> Bool { panel?.coversPhone == true }
    #else
    private static func covers(_ panel: OCPanel?) -> Bool { false }
    #endif

    var body: some View {
        Group {
            if let workspace = app.workspace {
                OCWorkbench(app: app, workspace: workspace, sceneID: sceneID, presentation: presentation)
                    .environment(\.ocDecisionApp, app)
                    .modifier(OCWorkspaceTaskReader(workspace: workspace))
                    .sheet(item: sheet, onDismiss: closed) { panel in
                        OCPanelView(app: app, workspace: workspace, panel: panel)
                            .environment(\.ocWindowRoom, app.windowRoom(in: sceneID))
                            .id(panel.usesSession ? app.sheetThread?.id ?? workspace.activeID : nil)
                            #if os(iOS)
                            .modifier(OCSettingsSheetSize(wide: panel == .settings))
                            .modifier(OCSheetEdge(floats: width == .regular))
                            #endif
                            .preferredColorScheme(forcedScheme)
                    }
                    #if os(iOS)
                    .fullScreenCover(item: cover, onDismiss: closed) { panel in
                        OCPanelView(app: app, workspace: workspace, panel: panel)
                            .environment(\.ocWindowRoom, app.windowRoom(in: sceneID))
                            .id(panel.usesSession ? workspace.activeID : nil)
                            .preferredColorScheme(forcedScheme)
                    }
                    #endif
                    .environment(workspace.catalogs)
                    .environment(\.ocPullRequests, workspace.pullRequests)
                    .environment(workspace)
                    .modifier(OCNoticesCoveredWindow())
            } else {
                palette.background.ignoresSafeArea()
            }
        }
        .environment(\.ocWindowRoom, app.windowRoom(in: sceneID))
        .tint(palette.accentInk)
        .environment(\.duetPalette, palette)
        .environment(\.colorScheme, forcedScheme ?? scheme)
        .onChange(of: appearance, initial: true) { _, value in demo.appearance = value }
        .onChange(of: phase, initial: true) { _, phase in app.scenePhase(sceneID, phase) }
        .onChange(of: readerID, initial: true) { _, reader in
            if reader != nil { app.workspace?.startEventReader() }
        }
        .onDisappear { app.sceneClosed(sceneID) }
    }

    private func closed() {
        if let workspace = app.workspace { app.panelClosed(in: workspace.api.scopeID) }
        demo.panelClosed()
    }
}

/// Says that this is the demo, on every page of it, with the way out.
struct OCDemoStrip: View {
    let demo: OCDemo
    @Environment(\.duetPalette) private var palette
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        let layout = size.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0)) : AnyLayout(HStackLayout(spacing: 8))
        layout {
            HStack(spacing: 8) {
                Text("Demo").font(.caption.weight(.semibold)).foregroundStyle(palette.accentInk)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(palette.accentInk.opacity(0.11), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text("Prepared replies").font(.caption).foregroundStyle(palette.muted)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("demo.mark")
            if !size.isAccessibilitySize { Spacer(minLength: 0) }
            Button { demo.go(.exit) } label: {
                Text("Exit demo").font(.footnote.weight(.semibold)).foregroundStyle(palette.accentInk)
                    .frame(minHeight: 32).contentShape(Rectangle().inset(by: -6))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("demo.exit")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Puts the Demo mark above a page that has no chat bar.
struct OCDemoMarked: ViewModifier {
    @Environment(\.ocDemo) private var demo
    @Environment(\.ocDemoMarked) private var marked
    @Environment(\.duetPalette) private var palette
    var isShown = true

    func body(content: Content) -> some View {
        if let demo, isShown, !marked {
            VStack(spacing: 0) {
                OCDemoStrip(demo: demo).padding(.vertical, 6)
                content.environment(\.ocDemoMarked, true).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(palette.background.ignoresSafeArea())
        } else { content }
    }
}

/// What stands in the place of a page that only a server can fill.
struct OCDemoNeedsServer: View {
    let title: String
    let detail: String
    let demo: OCDemo
    @Environment(\.duetPalette) private var palette

    var body: some View {
        OCSettingsScroll(title: title) {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: detail).foregroundStyle(palette.ink)
                Text("This needs a server. The demo doesn’t connect to one.")
                    .font(.subheadline).foregroundStyle(palette.ink)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                    .background(palette.subtle, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .accessibilityIdentifier("demo.needsServer")
                OCLearnPrimaryButton(String(localized: "Exit demo and connect"), identifier: "demo.connect") { demo.go(.connect) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
        }
    }
}

/// The sample project's own page. The full one sets models, schedules and repositories, which need a server.
struct OCDemoProjectPage: View {
    let app: OpenCodeApplication
    let workspace: OCWorkspace
    let demo: OCDemo
    @Environment(\.ocWindowRoom) private var room
    @Environment(\.duetPalette) private var palette
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        OCSettingsScroll(title: OCDemoContent.project) {
            Text("A sample shop built with React and TypeScript. The chat, tasks and files are all examples.")
                .foregroundStyle(palette.ink).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
            OCSettingsGroup(separatorInset: 54) {
                row(String(localized: "Tasks"), icon: "checklist", id: "demo.project.tasks") {
                    dismiss()
                    app.openTasks(room: room)
                }
                row(String(localized: "Artifacts"), icon: "square.on.square", id: "demo.project.make") {
                    dismiss()
                    app.chooseTab(.make)
                }
                NavigationLink {
                    OCSessionChanges(api: workspace.api, sessionID: OCDemoStory.rootID).navigationTitle("File changes")
                } label: { OCSettingsLine(title: String(localized: "File changes"), icon: "plus.forwardslash.minus") }
                    .buttonStyle(.plain).accessibilityIdentifier("demo.project.changes")
                if let session = workspace.sessions.first(where: { $0.id == OCDemoStory.rootID }) {
                    NavigationLink { OCPermissionsPage(workspace: workspace, project: session) } label: {
                        OCSettingsLine(title: String(localized: "Permissions"), icon: "hand.raised")
                    }
                    .buttonStyle(.plain).accessibilityIdentifier("demo.project.permissions")
                }
                row(String(localized: "Start over"), icon: "arrow.clockwise", id: "demo.project.again") { demo.go(.again) }
            }
        }
    }

    private func row(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { OCSettingsLine(title: title, icon: icon) }
            .buttonStyle(.plain).accessibilityIdentifier(id)
    }
}

/// The demo's empty chat: one message to send, or the person's own words.
struct OCDemoOpening: View {
    let ask: (String) -> Void
    @Environment(\.duetPalette) private var palette

    var body: some View {
        VStack(spacing: 22) {
            OCWelcomeTitle("Try a message", detail: "Tap the example or type your own. Nothing leaves this device.", mark: 60)
            Button { ask(OCDemoContent.example) } label: {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Send example").font(.footnote.weight(.semibold)).foregroundStyle(palette.accentInk)
                        Text(verbatim: OCDemoContent.example).foregroundStyle(palette.ink)
                    }
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: "arrow.up").font(.system(size: 17, weight: .semibold)).foregroundStyle(palette.background)
                        .frame(width: 34, height: 34).background(palette.ink, in: Circle())
                }
                .padding(16)
                .duetCard(cornerRadius: 18)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Send example. \(OCDemoContent.example)")
            .accessibilityIdentifier("demo.example")
        }
        .padding(.vertical, 38).frame(maxWidth: .infinity)
    }
}

// MARK: What needs a server

extension OCPanel {
    /// What a page of the demo says instead, or nothing where the page works.
    var demoNeeds: (title: String, detail: String)? {
        switch self {
        #if os(iOS)
        case .notifications: OCSettingsPage.notifications.demoNeeds
        #endif
        case .schedules: (String(localized: "Schedules"), String(localized: "Run a message at a set time, once or on repeat."))
        case .server: OCSettingsPage.server.demoNeeds
        case .project: (String(localized: "New project"), String(localized: "Give work its own folder, instructions and repositories."))
        case .newChannel: (String(localized: "New channel"), String(localized: "Start another conversation with its own tasks."))
        case .terminal: (String(localized: "Terminal"), String(localized: "Run commands on the computer that does the work."))
        case .connections: OCSettingsPage.connections.demoNeeds
        case .files: (String(localized: "Files"), String(localized: "Browse the files of a project on your computer."))
        case .commands: (String(localized: "Commands & skills"), String(localized: "Use the commands and skills set up on your computer."))
        case .settings, .setupChecklist, .channel, .search, .changes: nil
        }
    }
}

extension OCSettingsPage {
    var demoNeeds: (title: String, detail: String)? {
        let detail: String? = switch self {
        case .general, .appearance, .permissions, .help: nil
        case .models: String(localized: "Choose the AI models that answer and do the work.")
        case .voice: String(localized: "Choose how live calls sound.")
        case .dictation: String(localized: "Choose how your voice becomes text.")
        case .usage: String(localized: "See what is left of each AI plan.")
        case .proactive: String(localized: "Get a morning brief and check-ins.")
        case .instructions: String(localized: "Write what every conversation should know.")
        case .connections: String(localized: "Connect accounts and choose which services Unbound can use.")
        case .notifications: String(localized: "Choose which alerts reach this device.")
        case .lostDevice: String(localized: "Disconnect a device you no longer have.")
        case .server: String(localized: "See the computer that does the work and pair other devices.")
        case .setupChecklist: String(localized: "Check what is ready on your computer.")
        case .advanced: String(localized: "Change the server’s own settings.")
        case .project(let route):
            switch route {
            case .channel, .activity, .changes, .permissions: nil
            default: String(localized: "Change how this project works.")
            }
        }
        guard let detail else { return nil }
        return (title.isEmpty ? OCDemoContent.project : title, detail)
    }
}