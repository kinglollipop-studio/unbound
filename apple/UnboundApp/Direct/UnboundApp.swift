import Foundation
import OpenCodeKit
import SwiftUI
#if os(macOS)
import AppKit
#if canImport(Sparkle)
import Sparkle
#endif
#endif

@main
enum UnboundLauncher {
    @MainActor static func main() {
        #if os(macOS)
        if OCChromeNativeHost.handleLaunch() { return }
        if CommandLine.arguments.dropFirst().first == "--mac-tools-restart" {
            Task { @MainActor in
                let result = await OCMacAccess.shared.updateHelperForInstaller()
                FileHandle.standardOutput.write(Data((result.rawValue + "\n").utf8))
                exit(result == .failed ? 1 : 0)
            }
            dispatchMain()
        }
        #endif
        UnboundWindowApp.main()
    }
}

struct UnboundWindowApp: App {
    #if os(iOS)
    @State private var app = OpenCodeApplication(makeVoicePeer: { OCWebRTCPeer() }, microphoneSign: MicrophoneSign())
    @UIApplicationDelegateAdaptor(OCNotificationDelegate.self) private var notificationDelegate
    #endif
    #if os(macOS)
    @NSApplicationDelegateAdaptor(OCMacApplicationDelegate.self) private var lifecycle
    private var app: OpenCodeApplication { lifecycle.application(makeVoicePeer: { OCWebRTCPeer() }) }
    #endif
    #if os(macOS) && canImport(Sparkle)
    private let updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    #endif
    var body: some Scene {
        #if os(macOS)
        Window("Unbound", id:"main") {
            UnboundRoot(app: app)
                .frame(minWidth: 660, minHeight: 520)
                .task { await OCMacAccess.shared.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1160, height:790)
        .commands {
            UnboundCommands(app: app)
            CommandGroup(replacing:.appSettings) {
                Button("Settings…") { app.front.settings() }.keyboardShortcut(",").disabled(!app.front.canOpenSettings)
            }
            #if canImport(Sparkle)
            CommandGroup(after:.appInfo) {
                Button("Check for Updates…") { updates.checkForUpdates(nil) }
            }
            #endif
        }
        #else
        WindowGroup { UnboundRoot(app: app) }
            .commands { UnboundCommands(app: app) }
        #endif
    }
}

/// The same shortcuts on the Mac and on an iPad keyboard.
struct UnboundCommands: Commands {
    @FocusedValue(\.ocNavigationScene) private var scene
    private let root: OpenCodeApplication
    /// The demo's own app while that is open, so the keys never reach the chats behind it.
    private var app: OpenCodeApplication { root.front }

    init(app: OpenCodeApplication) { root = app }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Channel…") { app.newChannel() }.keyboardShortcut("n").disabled(!app.canCreate)
            Button("New Project…") { app.newProject() }.keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!app.canCreate)
        }
        // iOS has its own Show Sidebar on the same shortcut, and stops the app if both exist.
        #if os(iOS)
        CommandGroup(replacing: .sidebar) { viewCommands }
        #else
        CommandGroup(before: .sidebar) {
            viewCommands
            Button("Search This Chat") { app.search() }.keyboardShortcut("f").disabled(!app.canSearchChat(in: scene))
            Divider()
        }
        #endif
        CommandMenu("Go") {
            ForEach(Array(OpenCodeApplication.Place.allCases.enumerated()), id: \.element) { index, place in
                Button(place.rawValue) { app.show(place, in: scene) }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
            Divider()
            Button("Previous Channel") { app.changeChannel(by: -1, in: scene) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("Next Channel") { app.changeChannel(by: 1, in: scene) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
        }
    }

    @ViewBuilder private var viewCommands: some View {
        Button("Show or Hide Sidebar") { app.toggleSidebar() }
            .keyboardShortcut("s", modifiers: [.command, .control]).disabled(!app.canToggleSidebar)
        Button("Terminal") { app.terminal(in: scene) }
            .keyboardShortcut("`", modifiers: .control).disabled(!app.canNavigate)
        #if os(iOS)
        // Command-F is the iPad's own Find, and two owners of one shortcut stop the app.
        Button("Search This Chat") { app.search() }
            .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(!app.canNavigate)
        #endif
    }
}
