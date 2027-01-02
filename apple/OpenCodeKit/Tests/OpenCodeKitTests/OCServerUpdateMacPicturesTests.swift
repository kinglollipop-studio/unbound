#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

/// Renders the real Mac server-update SwiftUI views with invented fixture data and
/// saves PNGs in light and dark. This is view-level evidence only; it does not run
/// the app, a server, or the update state machine. The Get help screen is omitted
/// because reaching it needs a fragile offscreen accessibility press.
@Suite(.serialized) @MainActor
struct OCServerUpdateMacPicturesTests {
    private static let serverName = "workshop"
    private static let folderVariable = "OC_SERVER_UPDATE_MAC_PICTURES"

    @Test(.timeLimit(.minutes(2)))
    func capturesServerUpdateScreensInLightAndDark() async throws {
        let folder = ProcessInfo.processInfo.environment[Self.folderVariable]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory.appending(path: "server-update-mac-pictures", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let app = NSApplication.shared
        try #require(!app.isActive)
        if app.activationPolicy() != .accessory {
            try #require(app.setActivationPolicy(.accessory))
            app.finishLaunching()
        }
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        try #require(!bounds.isNull)
        let window = NSWindow(contentRect: NSRect(x: bounds.maxX + 4096, y: bounds.maxY + 4096, width: 468, height: 668),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        defer {
            window.contentView = nil
            window.close()
        }

        let release = OCServerUpdateRelease(
            sequence: 5, appVersion: "0.1.0", securityUpdate: false,
            notes: ["Large chats open faster.", "Add-ons reconnect after a restart."],
            opencode: "2.6.8", addons: [:], keyGeneration: 1)
        let tasks = [
            OCServerUpdateTaskRow(id: "fixture-checkout", title: "Test the checkout", detail: "Driftwood"),
            OCServerUpdateTaskRow(id: "fixture-contrast", title: "Check color contrast", detail: "Driftwood"),
        ]

        for dark in [false, true] {
            let theme = dark ? "dark" : "light"
            let scheme: ColorScheme = dark ? .dark : .light
            let palette = DuetPalette.resolved(for: scheme, theme: .unbound)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

            // Detailed, update and terminal sheet phases.
            let phases: [(name: String, phase: OCServerUpdatePhase, installed: String?, message: String?, tasks: [OCServerUpdateTaskRow])] = [
                ("available", .available, "2.6.7", nil, []),
                ("busy", .busy, "2.6.7", nil, tasks),
                ("waiting", .waiting, "2.6.7", nil, tasks),
                ("staging", .staging, "2.6.7", nil, []),
                ("restarting", .restarting, "2.6.7", nil, []),
                ("reconnecting", .reconnecting, "2.6.7", nil, []),
                ("installed", .installed, "2.6.8", nil, []),
                ("rolled-back", .rolledBack, "2.6.7", "The update didn’t start. OpenCode is back on the previous version.", []),
                ("failed", .failed, "2.6.7", nil, []),
            ]
            for entry in phases {
                let sheet = OCServerUpdateSheet(
                    phase: entry.phase, serverName: Self.serverName, installedVersion: entry.installed,
                    release: release,
                    activity: entry.tasks.isEmpty ? [:] : ["sessions": entry.tasks.count],
                    runningTasks: entry.tasks, interruptedTitles: [], message: entry.message,
                    update: {}, cancel: {}, done: {})
                let view = AnyView(
                    sheet
                        .frame(width: 468, height: 668)
                        .background(palette.background)
                        .environment(\.duetPalette, palette)
                        .environment(\.colorScheme, scheme)
                )
                try await capture(view, size: CGSize(width: 468, height: 668), name: "sheet-\(entry.name)-\(theme)",
                                  into: folder, window: window)
            }

            // Chat notice over the palette background at a chat-column width.
            let notice = AnyView(
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    OCServerUpdateNotice(review: {}, dismiss: {})
                    Spacer(minLength: 0)
                }
                .frame(width: 520, height: 64)
                .background(palette.background)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
            )
            try await capture(notice, size: CGSize(width: 520, height: 64), name: "notice-\(theme)",
                              into: folder, window: window)

            // Available and current Settings rows, in the real settings group.
            let availableRow = OCServerUpdateSettingsRow(
                title: "Server update available", version: "2.6.8", icon: "arrow.down.circle", action: {})
            let currentRow = OCServerUpdateSettingsRow(
                title: "Up to date", version: "2.6.8", icon: "checkmark.circle", action: nil)
            for (name, row) in [("settings-available", AnyView(availableRow)), ("settings-current", AnyView(currentRow))] {
                let view = AnyView(
                    VStack(spacing: 0) {
                        OCSettingsGroup { row }
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                    .frame(width: 390, height: 116, alignment: .top)
                    .background(palette.background)
                    .environment(\.duetPalette, palette)
                    .environment(\.colorScheme, scheme)
                )
                try await capture(view, size: CGSize(width: 390, height: 116), name: "\(name)-\(theme)",
                                  into: folder, window: window)
            }
        }

        let pictures = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }
        #expect(pictures.count == 24, "Expected every sheet phase, notice and both Settings rows in light and dark.")
        print("SERVER_UPDATE_MAC_PICTURES_WRITTEN \(folder.path) (\(pictures.count) PNGs)")
    }

    private func capture(_ content: AnyView, size: CGSize, name: String, into folder: URL,
                         window: NSWindow) async throws {
        window.setContentSize(size)
        let host = NSHostingView(rootView: content)
        host.wantsLayer = true
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        window.orderBack(nil)
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(500))
        window.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        #expect(data.count > 1000, "The rendered \(name) PNG should not be empty.")
        try data.write(to: folder.appending(path: name + ".png"), options: .atomic)
    }
}
#endif
