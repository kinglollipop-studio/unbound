import AVFoundation
import Foundation
import Testing
@testable import OpenCodeKit

@MainActor
final class RecordingAudioSession: OCPlaybackAudioSession {
    var state: OCPlaybackSessionState
    var isActive = false
    var notifications: [Bool] = []
    var categoryWrites: [OCPlaybackSessionState] = []
    var failActivation: Error?

    init(_ state: OCPlaybackSessionState = .ambient) {
        self.state = state
    }

    func setCategory(_ category: OCPlaybackCategory, mode: OCPlaybackMode, options: UInt) throws {
        let next = OCPlaybackSessionState(category: category, mode: mode, options: options)
        categoryWrites.append(next)
        state = next
    }

    func setActive(_ active: Bool, notifyOthers: Bool) throws {
        if active, let error = failActivation {
            failActivation = nil
            throw error
        }
        isActive = active
        if !active { notifications.append(notifyOthers) }
    }
}

private struct ActivationRefused: Error {}

@Test @MainActor func showingVideoAloneLeavesTheSessionAlone() {
    let device = RecordingAudioSession(.ambient)
    let session = OCMediaPlaybackSession(session: device)
    let video = NSObject()

    #expect(session.update(owner: video, playing: false, pause: {}))
    #expect(device.state == .ambient)
    #expect(!device.isActive)
    #expect(device.categoryWrites.isEmpty)
}

@Test @MainActor func playingVideoTakesPlaybackAndPausingOrClosingRestoresIt() {
    let device = RecordingAudioSession(.ambient)
    let session = OCMediaPlaybackSession(session: device)
    let video = NSObject()

    #expect(session.update(owner: video, playing: true, pause: {}))
    #expect(device.state == .playback)
    #expect(device.isActive)

    #expect(session.update(owner: video, playing: false, pause: {}))
    #expect(device.state == .ambient)
    #expect(!device.isActive)
    #expect(device.notifications == [true])

    #expect(session.update(owner: video, playing: true, pause: {}))
    session.end(video)
    #expect(device.state == .ambient)
    #expect(!device.isActive)
    #expect(device.notifications.count == 2)
}

@Test @MainActor func onlyOneVideoOrAudioOwnerPlaysAtATime() throws {
    let device = RecordingAudioSession(.ambient)
    let session = OCMediaPlaybackSession(session: device)
    let first = NSObject()
    let second = NSObject()
    var firstPaused = false

    try session.begin(first) { firstPaused = true }
    try session.begin(second) {}
    #expect(firstPaused)
    #expect(device.state == .playback)
    #expect(device.isActive)

    session.end(first)
    #expect(device.state == .playback)
    #expect(device.isActive)

    session.end(second)
    #expect(device.state == .ambient)
    #expect(!device.isActive)
}

@Test @MainActor func aRunningCallOrDictationKeepsItsSession() {
    for state in [
        OCPlaybackSessionState(category: .playAndRecord, mode: .voiceChat, options: 9),
        OCPlaybackSessionState(category: .record, mode: .default, options: 0)
    ] {
        let device = RecordingAudioSession(state)
        device.isActive = true
        let session = OCMediaPlaybackSession(session: device)
        let video = NSObject()

        #expect(!session.update(owner: video, playing: true, pause: {}))
        #expect(device.state == state)
        #expect(device.isActive)
        #expect(device.categoryWrites.isEmpty)
    }
}

@Test @MainActor func dictationStopsTheActivePlayer() throws {
    let device = RecordingAudioSession(.ambient)
    let session = OCMediaPlaybackSession(session: device)
    let video = NSObject()
    var paused = false

    try session.begin(video) { paused = true }
    session.pauseActive()
    #expect(paused)
    #expect(device.state == .ambient)
    #expect(!device.isActive)
}

@Test @MainActor func refusedActivationRestoresTheEarlierCategory() {
    let device = RecordingAudioSession(.ambient)
    device.failActivation = ActivationRefused()
    let session = OCMediaPlaybackSession(session: device)
    let video = NSObject()

    #expect(!session.update(owner: video, playing: true, pause: {}))
    #expect(device.state == .ambient)
    #expect(!device.isActive)
}

#if os(macOS)
@Test @MainActor func audioPreviewUsesTheSharedSessionAndStartsWithSound() async throws {
    let device = RecordingAudioSession(.ambient)
    let session = OCMediaPlaybackSession(session: device)
    let file = try OCMediaFile(filename: "Tone.wav", bytes: OCVoiceWAV.file(Data(count: 320_000)))
    let playback = OCFileAudioPlayback(session: session)
    await playback.load(file)
    let player = try #require(playback.player)
    #expect(!player.isMuted)
    #expect(device.state == .ambient)

    playback.play()
    #expect(playback.playing)
    #expect(device.state == .playback)
    #expect(device.isActive)

    playback.pause()
    #expect(!playback.playing)
    #expect(device.state == .ambient)
    #expect(!device.isActive)

    playback.play()
    session.pauseActive()
    #expect(!playback.playing)
    #expect(device.state == .ambient)
    #expect(!device.isActive)
    playback.close()
}

@Test @MainActor func aCallKeepsItsSessionWhenAnAudioFileTriesToPlay() async throws {
    let call = OCPlaybackSessionState(category: .playAndRecord, mode: .voiceChat, options: 9)
    let device = RecordingAudioSession(call)
    device.isActive = true
    let session = OCMediaPlaybackSession(session: device)
    let file = try OCMediaFile(filename: "Tone.wav", bytes: OCVoiceWAV.file(Data(count: 320_000)))
    let playback = OCFileAudioPlayback(session: session)
    await playback.load(file)
    playback.play()
    #expect(playback.startFailed)
    #expect(!playback.playing)
    #expect(device.state == call)
    #expect(device.isActive)
    playback.close()
}
#endif
