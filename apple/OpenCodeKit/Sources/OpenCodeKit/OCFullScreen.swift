import AVFoundation
import AVKit
import SwiftUI

/// What the preview can show edge to edge.
enum OCFullScreenMedia {
    case picture(CGImage, CGSize, label: String)
    case pdf(URL)
    case video(AVPlayer)
}

struct OCFullScreenFrame: View {
    let media: OCFullScreenMedia
    let close: () -> Void
    @Environment(\.duetPalette) private var palette
    @State private var zoomed = false
    @State private var wasPlaying = false
    #if os(macOS)
    @FocusState private var focused: Bool
    #endif

    var body: some View {
        ZStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
        }
        .background(background.ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            Button("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left") { leaveFullScreen() }
                .labelStyle(.iconOnly)
                .font(.title3.weight(.medium))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(Color.black.opacity(0.55), in: .circle)
                .contentShape(.circle)
                .buttonStyle(.plain)
                .padding(.top, 8)
                .padding(.trailing, 12)
                .accessibilityIdentifier("files.preview.fullscreen")
                .help("Exit Full Screen")
        }
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 40).onEnded { drag in
            guard drag.translation.height > 80,
                  abs(drag.translation.height) > abs(drag.translation.width) else { return }
            if case .picture = media, zoomed { return }
            leaveFullScreen()
        })
        .onDisappear { resumeVideoIfNeeded() }
        #if os(iOS)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .ocOnEscape { leaveFullScreen() }
        #else
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(keys: [.escape]) { _ in
            leaveFullScreen()
            return .handled
        }
        #endif
    }

    private func leaveFullScreen() {
        var resume: AVPlayer?
        if case .video(let player) = media,
           player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            wasPlaying = false
            resume = player
        }
        close()
        if let resume { resumePlaying(resume) }
    }

    /// Leaving a native player view can pause its shared AVPlayer; keep the playing state.
    private func resumeVideoIfNeeded() {
        guard case .video(let player) = media else { return }
        if player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            wasPlaying = true
        }
        guard wasPlaying else { return }
        wasPlaying = false
        resumePlaying(player)
    }

    private func resumePlaying(_ player: AVPlayer) {
        Task { @MainActor in
            for _ in 0..<12 {
                try? await Task.sleep(for: .milliseconds(150))
                if player.timeControlStatus == .paused { player.play() }
            }
        }
    }

    private var background: Color {
        switch media {
        case .picture: palette.background
        case .pdf: palette.subtle
        case .video: .black
        }
    }

    @ViewBuilder private var content: some View {
        switch media {
        case .picture(let image, let size, let label):
            OCWholePicture(image: image, size: size, label: label, selected: true,
                           pagingZoomChanged: { zoomed = $0 })
        case .pdf(let url):
            OCPDFPages(url: url)
        case .video(let player):
            OCVideoPlayerView(player: player, pausesOnDisappear: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
                .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
                    wasPlaying = status == .playing || status == .waitingToPlayAtSpecifiedRate
                }
        }
    }
}

extension View {
    /// Opens the media edge to edge. On the Mac it takes over the window's native full-screen space.
    func ocFullScreenMedia(isPresented: Binding<Bool>, media: OCFullScreenMedia?) -> some View {
        modifier(OCFullScreenMediaModifier(isPresented: isPresented, media: media))
    }
}

private struct OCFullScreenMediaModifier: ViewModifier {
    @Binding var isPresented: Bool
    let media: OCFullScreenMedia?
    @Environment(\.duetPalette) private var palette
    @Environment(\.colorScheme) private var scheme
    @Environment(\.ocDecisionApp) private var app

    func body(content: Content) -> some View {
        #if os(iOS)
        content
            .fullScreenCover(isPresented: $isPresented) {
                if let media {
                    OCFullScreenFrame(media: media, close: { isPresented = false })
                        .environment(\.duetPalette, palette)
                        .environment(\.colorScheme, scheme)
                        .environment(\.ocDecisionApp, app)
                        .preferredColorScheme(scheme)
                }
            }
        #else
        content
            .onChange(of: isPresented) { _, show in
                if show, let media {
                    OCFullScreenWindow.start({ close in
                        OCFullScreenFrame(media: media, close: close)
                            .environment(\.duetPalette, palette)
                            .environment(\.colorScheme, scheme)
                            .environment(\.ocDecisionApp, app)
                    }, ended: {
                        if isPresented { isPresented = false }
                    })
                } else if !show {
                    OCFullScreenWindow.stop()
                }
            }
            .onDisappear {
                if isPresented { isPresented = false }
                OCFullScreenWindow.stop()
            }
        #endif
    }
}

#if os(macOS)
/// Fills the screen the app is on, like the slide presenter and other Mac apps.
@MainActor private enum OCFullScreenWindow {
    private static var host: NSHostingView<AnyView>?
    private static var exitObserver: NSObjectProtocol?
    private static var ended: (() -> Void)?

    static func start<Content: View>(_ content: (@escaping () -> Void) -> Content, ended: @escaping () -> Void) {
        stop()
        guard let screen = NSApp.keyWindow?.screen ?? NSScreen.main else { return ended() }
        let view = NSHostingView(rootView: AnyView(content { stop() }))
        (host, self.ended) = (view, ended)
        if view.enterFullScreenMode(screen) {
            view.window?.makeFirstResponder(view)
            if let window = view.window {
                exitObserver = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification,
                                                                      object: window, queue: .main) { _ in
                    Task { @MainActor in stop() }
                }
            }
        } else {
            stop()
        }
    }

    static func stop() {
        guard let view = host else { return }
        let done = ended
        (host, ended) = (nil, nil)
        if let exitObserver { NotificationCenter.default.removeObserver(exitObserver) }
        exitObserver = nil
        if view.isInFullScreenMode { view.exitFullScreenMode() }
        done?()
    }
}
#endif
