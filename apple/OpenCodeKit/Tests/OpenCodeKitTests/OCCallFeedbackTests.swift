import AVFAudio
import Dispatch
import Testing
@testable import OpenCodeKit

struct OCCallFeedbackTests {
    private let start = ContinuousClock.now

    @Test func anAdmissionMakesOneSoundWhenBothSidesAreFreshAndQuiet() {
        var feedback = OCCallFeedback()
        feedback.offer(.received, at: start)
        for time in stride(from: 0, through: 400, by: 100) {
            feedback.observe(.output, quiet: true, at: start + .milliseconds(time))
        }
        #expect(feedback.take(at: start + .milliseconds(400)) == nil)
        quiet(&feedback, from: 500, through: 900)
        #expect(feedback.take(at: start + .milliseconds(900)) == .received)
        #expect(feedback.take(at: start + .milliseconds(910)) == nil)
    }

    @Test(arguments: [-35, -25])
    func steadyRoomNoiseAllowsAdmissionAndWorkingCues(db: Int) {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01], .working: [0.02]])
        let room = roomTone(db: db)
        mixer.offer(.received, at: start)
        mixer.setWorking(true, at: start)
        var played: [Float] = []
        for time in stride(from: 0, through: 8_100, by: 10) {
            let now = start + .milliseconds(time)
            let variation: Float = time % 20 == 0 ? 0.95 : 1.05
            mixer.observeLevel(.input, rms: room * variation, at: now)
            mixer.observeLevel(.output, rms: 0, at: now)
            mixer.render(frames: 1, rate: 24_000, at: now) { _, sample in played.append(sample) }
            if time == 1_000 { #expect(played == [0.01]) }
        }
        #expect(played == [0.01, 0.02])
    }

    @Test func overdueCuesPlayThroughFluctuatingNoiseButWaitForTheVoice() {
        let mixer = OCCallFeedbackMixer(samples: [
            .received: [0.01, 0.011], .finished: [0.02, 0.021], .working: [0.03, 0.031],
        ])
        let levels = [-38, -25, -22, -30].map { roomTone(db: $0) }
        mixer.offer(.received, at: start)
        mixer.setWorking(true, at: start)
        var played: [Float] = []
        for time in stride(from: 0, through: 12_100, by: 10) {
            let now = start + .milliseconds(time)
            let voiceSpeaking = (3_200..<10_100).contains(time)
            if time == 3_300 { mixer.offer(.finished, at: now) }
            mixer.observeLevel(.input, rms: levels[time / 10 % levels.count], at: now)
            mixer.observeLevel(.output, rms: voiceSpeaking ? 0.1 : 0, at: now)
            mixer.render(frames: 1, rate: 24_000, at: now) { _, sample in played.append(sample) }
            if time == 2_990 { #expect(played.isEmpty) }
            if time == 3_020 || time == 10_090 { #expect(played == [0.01, 0.011]) }
            if time == 11_990 { #expect(played == [0.01, 0.011, 0.02, 0.021]) }
        }
        #expect(played == [0.01, 0.011, 0.02, 0.021, 0.03, 0.031])
    }

    @Test(arguments: [OCCallFeedback.Cue.received, .finished])
    func noticeWaitsThroughSpeechInANoisyRoomForTheNextGap(cue: OCCallFeedback.Cue) {
        let mixer = OCCallFeedbackMixer(samples: [cue: [0.01]])
        let room = roomTone(db: -25)
        let speechLevels = [0.056, 0.078, 0.059, 0.092].map { roomTone(db: -25, voiced: $0) }
        var played: [Float] = []
        for time in stride(from: 0, through: 4_500, by: 10) {
            let now = start + .milliseconds(time)
            let speaking = (1_000..<4_000).contains(time)
            mixer.observeLevel(.input, rms: speaking ? speechLevels[time / 10 % 4] : room, at: now)
            mixer.observeLevel(.output, rms: 0, at: now)
            if time == 1_000 { mixer.offer(cue, at: now) }
            if time == 2_500 { mixer.resetAudio(at: now, keepNotice: true) }
            mixer.render(frames: 1, rate: 24_000, at: now) { _, sample in played.append(sample) }
            if speaking { #expect(played.isEmpty) }
        }
        #expect(played == [0.01])
    }

    @Test func aNoticeSurvivesAnIncreaseInSteadyBackgroundNoise() {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01]])
        let softRoom = roomTone(db: -35), louderRoom = roomTone(db: -25)
        var played: [Float] = []
        for time in stride(from: 0, through: 3_500, by: 10) {
            let now = start + .milliseconds(time)
            mixer.observeLevel(.input, rms: time < 1_000 ? softRoom : louderRoom, at: now)
            mixer.observeLevel(.output, rms: 0, at: now)
            if time == 1_000 { mixer.offer(.received, at: now) }
            mixer.render(frames: 1, rate: 24_000, at: now) { _, sample in played.append(sample) }
            if time == 2_000 { #expect(played.isEmpty) }
        }
        #expect(played == [0.01])
    }

    @Test func muteNeedsNoMicrophoneFramesButStillWaitsForTheVoicesPlayback() {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01], .finished: [0.02]])
        mixer.setInputMuted(true)
        mixer.offer(.received, at: start)
        var played: [Float] = []
        for time in stride(from: 0, through: 900, by: 10) {
            let now = start + .milliseconds(time)
            mixer.observeLevel(.output, rms: time < 500 ? 0.1 : 0, at: now)
            if time >= 800 { mixer.observeLevel(.input, rms: 0.2, at: now) }
            mixer.render(frames: 1, rate: 24_000, at: now) { _, sample in played.append(sample) }
            if time < 500 { #expect(played.isEmpty) }
        }
        #expect(played == [0.01])
        mixer.setInputMuted(false)
        mixer.offer(.finished, at: start + .milliseconds(910))
        mixer.observeLevel(.output, rms: 0, at: start + .milliseconds(920))
        mixer.render(frames: 1, rate: 24_000, at: start + .milliseconds(920)) { _, sample in played.append(sample) }
        #expect(played == [0.01])
        for time in stride(from: 930, through: 1_300, by: 10) {
            let now = start + .milliseconds(time)
            mixer.observeLevel(.input, rms: 0, at: now)
            mixer.observeLevel(.output, rms: 0, at: now)
            mixer.render(frames: 1, rate: 24_000, at: now) { _, sample in played.append(sample) }
        }
        #expect(played == [0.01, 0.02])
    }

    @Test(arguments: [true, false])
    func confirmedSpeechDefersTheCueUntilSpeechStopsOrTheCueIsOverdue(stopsEarly: Bool) {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01]])
        var played: [Float] = []
        let expectedAt = stopsEarly ? 1_950 : 4_000
        for time in stride(from: 0, through: 4_100, by: 10) {
            let now = start + .milliseconds(time)
            if time == 1_000 {
                mixer.setCallerSpeaking(true)
                mixer.offer(.received, at: now)
            }
            if stopsEarly && time == 1_600 { mixer.setCallerSpeaking(false) }
            mixer.observeLevel(.input, rms: 0.02, at: now)
            mixer.observe(.output, quiet: true, at: now)
            mixer.render(frames: 1, rate: 24_000, at: now) { _, sample in played.append(sample) }
            if time == expectedAt - 10 { #expect(played.isEmpty) }
            if time == expectedAt { #expect(played == [0.01]) }
        }
        #expect(played == [0.01])
    }

    @Test func aReadyNoticeRemainsPendingUntilPlaybackActuallyBegins() {
        var feedback = OCCallFeedback()
        feedback.offer(.finished, at: start)
        quiet(&feedback, from: 0, through: 400)
        #expect(feedback.nextCue(at: start + .milliseconds(400)) == .finished)
        feedback.observe(.input, quiet: false, at: start + .milliseconds(400))
        #expect(feedback.nextCue(at: start + .milliseconds(400)) == nil)
        quiet(&feedback, from: 500, through: 900)
        #expect(feedback.take(at: start + .milliseconds(900)) == .finished)
        #expect(feedback.take(at: start + .milliseconds(910)) == nil)
    }

    @Test func workingIsSparseAndNeverPlaysThroughSpeech() {
        var feedback = OCCallFeedback()
        feedback.setWorking(true, at: start)
        quiet(&feedback, from: 6500, through: 7000)
        #expect(feedback.take(at: start + .seconds(7)) == nil)
        quiet(&feedback, from: 7100, through: 8000)
        #expect(feedback.take(at: start + .seconds(8)) == .working)

        let callerSpeech = start + .seconds(8) + .milliseconds(10)
        feedback.observe(.input, quiet: false, at: callerSpeech)
        #expect(!feedback.canPlay(at: callerSpeech))
        let assistantSpeech = start + .seconds(24)
        feedback.observe(.input, quiet: true, at: assistantSpeech)
        feedback.observe(.output, quiet: false, at: assistantSpeech)
        #expect(feedback.take(at: assistantSpeech) == nil)

        let quietAgain = assistantSpeech + .milliseconds(500)
        quiet(&feedback, from: 24100, through: 24500)
        #expect(feedback.take(at: quietAgain) == .working)
        #expect(feedback.take(at: quietAgain + .milliseconds(10)) == nil)
        feedback.setWorking(false, at: quietAgain + .milliseconds(10))
        #expect(!feedback.isWorking)
    }

    @Test func staleFramesAndOldNoticesDoNotPlayAfterDisconnecting() {
        var feedback = OCCallFeedback()
        feedback.offer(.finished, at: start)
        quiet(&feedback, from: 0, through: 400)
        #expect(feedback.canPlay(at: start + .milliseconds(400)))
        #expect(!feedback.canPlay(at: start + .milliseconds(601)))
        feedback.resetAudio(at: start + .milliseconds(650))
        quiet(&feedback, from: 700, through: 1100)
        #expect(feedback.take(at: start + .milliseconds(1100)) == nil)
    }

    @Test func theRemainingSamplesAreDiscardedWhenSpeechStarts() {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01, 0.02, 0.03, 0.04]])
        mixer.offer(.received, at: start)
        for time in stride(from: 0, through: 400, by: 100) {
            mixer.observe(.input, quiet: true, at: start + .milliseconds(time))
            mixer.observe(.output, quiet: true, at: start + .milliseconds(time))
        }
        var mixed: [Float] = []
        mixer.render(frames: 2, rate: 24_000, at: start + .milliseconds(400)) { _, sample in mixed.append(sample) }
        #expect(mixed == [0.01, 0.02])
        mixer.observe(.input, quiet: false, at: start + .milliseconds(410))
        mixer.render(frames: 2, rate: 24_000, at: start + .milliseconds(410)) { _, sample in mixed.append(sample) }
        for time in stride(from: 500, through: 1000, by: 100) {
            mixer.observe(.input, quiet: true, at: start + .milliseconds(time))
            mixer.observe(.output, quiet: true, at: start + .milliseconds(time))
        }
        mixer.render(frames: 2, rate: 24_000, at: start + .seconds(1)) { _, sample in mixed.append(sample) }
        #expect(mixed == [0.01, 0.02])
    }

    @Test func speechDuringARenderCannotBeDroppedByTheMixerLock() {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01, 0.02, 0.03, 0.04]])
        mixer.offer(.received, at: start)
        for time in stride(from: 0, through: 400, by: 100) {
            mixer.observe(.input, quiet: true, at: start + .milliseconds(time))
            mixer.observe(.output, quiet: true, at: start + .milliseconds(time))
        }
        var mixed: [Float] = []
        let now = start + .milliseconds(400)
        let heard = DispatchSemaphore(value: 0)
        var signalled = false
        mixer.render(frames: 4, rate: 24_000, at: now) { frame, sample in
            mixed.append(sample)
            if frame == 0 {
                DispatchQueue.global().async {
                    mixer.observe(.output, quiet: false, at: now)
                    heard.signal()
                }
                signalled = heard.wait(timeout: .now() + .seconds(2)) == .success
            }
        }
        #expect(signalled)
        #expect(mixed == [0.01])
    }

    @Test func anOverdueCueCannotPlayUntilTheSafeOutputRouteReturns() {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01, 0.02]])
        mixer.setOutputAllowed(false, at: start)
        mixer.offer(.received, at: start)
        for time in stride(from: 3_000, through: 3_400, by: 100) {
            mixer.observe(.input, quiet: true, at: start + .milliseconds(time))
            mixer.observe(.output, quiet: true, at: start + .milliseconds(time))
        }
        var mixed: [Float] = []
        mixer.render(frames: 4, rate: 24_000, at: start + .milliseconds(3_400)) { _, sample in mixed.append(sample) }
        #expect(mixed.isEmpty)
        mixer.setOutputAllowed(true, at: start + .milliseconds(3_500))
        for time in stride(from: 3_500, through: 4_000, by: 100) {
            let now = start + .milliseconds(time)
            mixer.observe(.output, quiet: true, at: now)
            mixer.render(frames: 4, rate: 24_000, at: now) { _, sample in mixed.append(sample) }
        }
        #expect(mixed == [0.01, 0.02])
    }

    @Test func theNativeSourceRendersTheCueWithoutAnAudioDevice() throws {
        let mixer = OCCallFeedbackMixer(samples: [.received: [0.01, 0.02, 0.03, 0.04]])
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let engine = AVAudioEngine()
        let source = mixer.sourceNode(format: format)
        engine.attach(source)
        try engine.connectNode(source, to: engine.mainMixerNode, format: format)
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 64)
        try engine.start()
        defer { engine.stop() }

        let now = ContinuousClock.now
        for time in stride(from: 400, through: 0, by: -100) {
            mixer.observe(.input, quiet: true, at: now - .milliseconds(time))
            mixer.observe(.output, quiet: true, at: now - .milliseconds(time))
        }
        mixer.offer(.received, at: now)
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        #expect(try engine.renderOffline(64, to: output) == .success)
        let channel = try #require(output.floatChannelData?[0])
        #expect((0..<Int(output.frameLength)).contains { channel[$0] > 0.005 })
    }

    private func quiet(_ feedback: inout OCCallFeedback, from: Int, through: Int) {
        for time in stride(from: from, through: through, by: 100) {
            feedback.observe(.input, quiet: true, at: start + .milliseconds(time))
            feedback.observe(.output, quiet: true, at: start + .milliseconds(time))
        }
    }

    private func roomTone(db: Int, voiced: Double = 0) -> Float {
        let background = pow(10.0, Double(db) / 20.0)
        // 10 ms of deterministic band-limited room noise plus a short voiced tone.
        let energy = (0..<240).reduce(0.0) { sum, i in
            let t = Double(i) / 24_000
            let noise = background * (sin(2 * .pi * 500 * t) + sin(2 * .pi * 1_900 * t))
            let sample = noise + voiced * sin(2 * .pi * 200 * t)
            return sum + sample * sample
        }
        return Float(sqrt(energy / 240))
    }
}
