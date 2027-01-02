#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import OpenCodeKit

@MainActor
struct OCUnsentPicturesTests {
    @Test func printOfflineStatePictures() throws {
        let app = NSApplication.shared
        if !app.isActive, app.activationPolicy() != .accessory {
            _ = app.setActivationPolicy(.accessory)
            app.finishLaunching()
        }
        let bounds = NSScreen.screens.map(\.frame).reduce(NSRect.null) { $0.union($1) }
        let size = CGSize(width: 393, height: 300)
        for (name, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let palette = DuetPalette.resolved(for: scheme, theme: .unbound)
            let pending = OCOutgoing(id: "msg_offline", text: "Send this when I’m back", files: [])
            let content = AnyView(
                VStack(alignment: .leading, spacing: 12) {
                    Spacer(minLength: 0)
                    OCUnsentMessage(pending: pending, sending: false, slow: false, retrying: true,
                                    problem: "Reconnecting to confirm delivery…",
                                    retry: nil, stop: {}, edit: {}, showsWords: true)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
                .frame(width: size.width, height: size.height, alignment: .bottomLeading)
                .background(palette.background)
                .environment(\.duetPalette, palette)
                .environment(\.colorScheme, scheme)
            )
            let host = NSHostingView(rootView: content)
            host.wantsLayer = true
            host.frame = CGRect(origin: .zero, size: size)
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            if !bounds.isNull {
                window.setFrameOrigin(NSPoint(x: bounds.maxX + 4096, y: bounds.maxY + 4096))
            }
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.contentView = host
            window.orderBack(nil)
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            window.displayIfNeeded()
            host.layoutSubtreeIfNeeded()
            let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            print("OFFLINE_PICTURE_\(name.uppercased())_BEGIN")
            print(png.base64EncodedString())
            print("OFFLINE_PICTURE_\(name.uppercased())_END")
            window.contentView = nil
            window.close()
        }
    }
}
#endif
