import AVKit
import Combine
import SwiftUI

/// A video file opened in the file reader.
struct OCFileVideoPreview: View {
    let file: OCMediaFile
    @Environment(\.scenePhase) private var phase
    @State private var player: AVPlayer?
    @State private var failed = false

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView("Couldn’t play this video", systemImage: "film",
                                       description: Text("Use File options to save or share the original."))
            } else if let player, let playing = player.currentItem {
                VideoPlayer(player: player)
                    .onReceive(playing.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        if status == .failed { playbackFailed(playing) }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                                     object: playing).receive(on: DispatchQueue.main)) { _ in
                        playbackFailed(playing)
                    }
                    .accessibilityIdentifier("files.video")
            } else {
                ProgressView("Preparing video…")
            }
        }
        .task(id: file.url) { await load() }
        .onDisappear {
            player?.pause()
            player = nil
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { player?.pause() }
        }
    }

    private func playbackFailed(_ item: AVPlayerItem) {
        guard player?.currentItem === item else { return }
        player?.pause()
        player = nil
        failed = true
    }

    private func load() async {
        failed = false
        player?.pause()
        player = nil
        guard let item = await OCMediaPreview.playbackItem(file) else {
            if !Task.isCancelled { failed = true }
            return
        }
        guard !Task.isCancelled else { return }
        player = AVPlayer(playerItem: item)
    }
}
