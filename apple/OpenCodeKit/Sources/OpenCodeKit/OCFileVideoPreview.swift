import AVKit
import Combine
import SwiftUI

/// A video file opened in the file reader.
struct OCFileVideoPreview: View {
    let file: OCMediaFile
    @Binding var player: AVPlayer?
    @Binding var fullscreen: Bool
    @Environment(\.scenePhase) private var phase
    @State private var loadedURL: URL?
    @State private var failed = false
    @State private var playing = false

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView("Couldn’t play this video", systemImage: "film",
                                       description: Text("Use File options to save or share the original."))
                    .accessibilityIdentifier("files.video.failed")
            } else if let player, player.currentItem != nil {
                OCVideoPlayerView(player: player, onFailure: playbackFailed,
                                 onPlayingChange: { playing = $0 }, pausesOnDisappear: !fullscreen)
                    .overlay(alignment: .topLeading) {
                        Text("Video player")
                            .font(.system(size: 1))
                            .foregroundStyle(.clear)
                            .frame(width: 1, height: 1)
                            .accessibilityIdentifier("files.video")
                            .accessibilityValue(Text(playing ? "Playing" : "Paused"))
                            .allowsHitTesting(false)
                    }
            } else {
                ProgressView("Preparing video…")
                    .accessibilityIdentifier("files.video.loading")
            }
        }
        .task(id: file.url) { await load() }
        .onDisappear {
            guard !fullscreen else { return }
            player?.pause()
            player = nil
            loadedURL = nil
            playing = false
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { player?.pause() }
        }
    }

    private func playbackFailed(_ item: AVPlayerItem) {
        guard player?.currentItem === item else { return }
        player?.pause()
        player = nil
        loadedURL = nil
        failed = true
    }

    private func load() async {
        guard loadedURL != file.url || player?.currentItem == nil else { return }
        failed = false
        playing = false
        player?.pause()
        player = nil
        loadedURL = nil
        guard let item = await OCMediaPreview.playbackItem(file) else {
            if !Task.isCancelled { failed = true }
            return
        }
        guard !Task.isCancelled else { return }
        player = AVPlayer(playerItem: item)
        loadedURL = file.url
    }
}
