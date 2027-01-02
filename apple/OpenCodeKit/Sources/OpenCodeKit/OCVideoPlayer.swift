import AVFoundation
import AVKit
import Combine
import SwiftUI

/// The system video player for a local file, shared by attachments and file previews.
/// AVKit must be linked explicitly by the app and test targets. Without it, SwiftUI's
/// VideoPlayer can abort on macOS while demangling AVPlayerView's superclass.
struct OCVideoPlayerView: View {
    let player: AVPlayer
    var onFailure: (AVPlayerItem) -> Void = { _ in }
    var onPlayingChange: (Bool) -> Void = { _ in }
    var pausesOnDisappear = true
    @Environment(\.ocDecisionApp) private var app

    private var canPlay: Bool { app?.workspace?.canListen != false }

    var body: some View {
        if let item = player.currentItem {
            VideoPlayer(player: player)
                .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                    if status == .failed { onFailure(item) }
                }
                .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                                 object: item).receive(on: DispatchQueue.main)) { _ in
                    onFailure(item)
                }
                .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { status in
                    playbackStatus(status)
                }
                .onChange(of: canPlay) { _, allowed in
                    if !allowed { player.pause() }
                }
                #if os(iOS)
                .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)
                    .receive(on: DispatchQueue.main)) { _ in
                        player.pause()
                    }
                #endif
                .onDisappear {
                    guard pausesOnDisappear else { return }
                    player.pause()
                    OCMediaPlaybackSession.shared.end(player)
                }
        }
    }

    private func playbackStatus(_ status: AVPlayer.TimeControlStatus) {
        onPlayingChange(status == .playing)
        if status == .paused {
            OCMediaPlaybackSession.shared.end(player)
        } else {
            guard canPlay else {
                player.pause()
                return
            }
            let started = OCMediaPlaybackSession.shared.update(owner: player, playing: true) { [weak player] in
                player?.pause()
            }
            if !started { player.pause() }
        }
    }
}
