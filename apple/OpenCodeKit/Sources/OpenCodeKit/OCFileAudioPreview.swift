import AVFoundation
import Combine
import SwiftUI

/// The transport controls for an audio file opened in the file reader.
struct OCFileAudioPreview: View {
    let file: OCMediaFile
    @Environment(\.ocDecisionApp) private var app
    @Environment(\.scenePhase) private var phase
    @State private var audio = OCFileAudioPlayback()

    private var canPlay: Bool { app?.workspace?.canListen == true }

    var body: some View {
        Group {
            if audio.failed {
                ContentUnavailableView("Couldn’t play this audio file", systemImage: "waveform",
                                       description: Text("Use File options to save or share the original."))
            } else if let item = audio.player?.currentItem {
                controls
                    .onReceive(item.publisher(for: \.status).receive(on: DispatchQueue.main)) { status in
                        if status == .failed { audio.fail() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification,
                                                                     object: item).receive(on: DispatchQueue.main)) { _ in
                        audio.fail()
                    }
                    .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification,
                                                                     object: item).receive(on: DispatchQueue.main)) { _ in
                        audio.ended()
                    }
            } else {
                ProgressView("Preparing audio…")
            }
        }
        .task { await audio.load(file) }
        .onDisappear { audio.close() }
        .onChange(of: canPlay) { _, allowed in if !allowed { audio.pause() } }
        .onChange(of: phase) { _, phase in if phase == .background { audio.pause() } }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)
            .receive(on: DispatchQueue.main)) { _ in
                audio.pause()
            }
        #endif
    }

    private var controls: some View {
        let position = time(audio.position)
        let duration = time(audio.duration)
        return VStack(spacing: 16) {
            Button(audio.playing ? "Pause" : "Play", systemImage: audio.playing ? "pause.fill" : "play.fill") {
                if audio.playing { audio.pause() } else if canPlay { audio.play() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!canPlay)
            .accessibilityIdentifier("files.audio.toggle")
            Slider(value: Binding(get: { audio.position }, set: audio.seek), in: 0...audio.duration) {
                Text("Playback position")
            }
            .accessibilityValue(Text("\(position) of \(duration)"))
            .accessibilityIdentifier("files.audio.seek")
            HStack {
                Text(position)
                    .accessibilityLabel(Text("Elapsed: \(position)"))
                    .accessibilityIdentifier("files.audio.position")
                Spacer()
                Text(duration)
                    .accessibilityLabel(Text("Duration: \(duration)"))
                    .accessibilityIdentifier("files.audio.duration")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            if !canPlay {
                Text("Playback waits while you’re using the microphone.").font(.footnote).foregroundStyle(.secondary)
            } else if audio.startFailed {
                Text("Couldn’t start audio. Try again.").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 420)
        .padding(24)
    }

    private func time(_ seconds: Double) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .minuteSecond))
    }
}

@MainActor @Observable
final class OCFileAudioPlayback {
    private static weak var active: OCFileAudioPlayback?
    private(set) var player: AVPlayer?
    private(set) var position = 0.0
    private(set) var duration = 0.0
    private(set) var playing = false
    private(set) var failed = false
    private(set) var startFailed = false
    private var tick: Any?
    private var pendingSeek: UUID?
    @ObservationIgnored private var statusCancellables: [AnyCancellable] = []
    @ObservationIgnored private var playbackID: UUID?
    @ObservationIgnored private var hasStarted = false
    #if os(iOS)
    private var restoreSession: (() -> Void)?
    #endif

    isolated deinit { close() }

    static func yieldToMicrophone() { active?.pause() }

    func load(_ file: OCMediaFile) async {
        failed = false
        startFailed = false
        guard let item = await OCMediaPreview.playbackItem(file) else {
            if !Task.isCancelled { fail() }
            return
        }
        let duration = try? await item.asset.load(.duration)
        guard !Task.isCancelled else { return }
        guard let seconds = duration?.seconds, seconds.isFinite, seconds > 0 else { return fail() }
        self.duration = seconds
        player = AVPlayer(playerItem: item)
    }

    func play() {
        guard let player, !playing else { return }
        Self.active?.pause()
        #if os(iOS)
        do { try activateSession() } catch { startFailed = true; return }
        #endif
        startFailed = false
        if position >= duration { seek(0) }
        Self.active = self
        playing = true
        hasStarted = false
        let id = UUID()
        playbackID = id
        let statusChanges = player.publisher(for: \.timeControlStatus, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updatePlaybackStatus(playbackID: id, reported: status)
                }
            }
        let rateChanges = player.publisher(for: \.rate, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updatePlaybackStatus(playbackID: id, reported: nil)
                }
            }
        statusCancellables = [statusChanges, rateChanges]
        tick = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 5), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.playing, self.pendingSeek == nil, time.seconds.isFinite else { return }
                self.position = min(max(time.seconds, 0), self.duration)
            }
        }
        player.play()
    }

    func pause() {
        guard playing, let player else { return }
        playing = false
        playbackID = nil
        statusCancellables.forEach { $0.cancel() }
        statusCancellables = []
        if Self.active === self { Self.active = nil }
        player.pause()
        if let tick { player.removeTimeObserver(tick); self.tick = nil }
        if pendingSeek == nil, player.currentTime().seconds.isFinite {
            position = min(max(player.currentTime().seconds, 0), duration)
        }
        #if os(iOS)
        restoreSession?()
        restoreSession = nil
        #endif
    }

    private func updatePlaybackStatus(playbackID id: UUID, reported: AVPlayer.TimeControlStatus?) {
        guard playbackID == id, let player else { return }
        // A reported start counts even if the player has already paused again before this ran.
        if reported == .playing || player.timeControlStatus == .playing {
            hasStarted = true
        }
        if player.timeControlStatus == .paused, hasStarted {
            // AVPlayer can pause on its own, for example when headphones are unplugged.
            // A player waiting to buffer still intends to play.
            pause()
        }
    }

    func seek(_ seconds: Double) {
        guard let player else { return }
        let id = UUID()
        pendingSeek = id
        position = min(max(seconds, 0), duration)
        player.seek(to: CMTime(seconds: position, preferredTimescale: 1_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                if self?.pendingSeek == id { self?.pendingSeek = nil }
            }
        }
    }

    func ended() {
        pause()
        position = duration
    }

    func fail() {
        close()
        failed = true
    }

    func close() {
        pause()
        player?.currentItem?.cancelPendingSeeks()
        pendingSeek = nil
        player = nil
        position = 0
    }

    #if os(iOS)
    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        let category = session.category, mode = session.mode, options = session.categoryOptions
        func restore() {
            // Never take an audio session back from a call or recording that has started.
            guard session.category == .playback, session.mode == .default, session.categoryOptions.isEmpty else { return }
            try? session.setCategory(category, mode: mode, options: options)
        }
        try session.setCategory(.playback, mode: .default)
        do { try session.setActive(true) } catch {
            restore()
            throw error
        }
        restoreSession = {
            guard session.category == .playback, session.mode == .default, session.categoryOptions.isEmpty else { return }
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            restore()
        }
    }
    #endif
}
