#if os(iOS) || os(macOS)
import AVFoundation
import Foundation
import Testing
@testable import OpenCodeKit

struct OCVoiceRecorderTests {
    @Test func writesSignedPCMAndWaveHeader() throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3))
        input.frameLength = 3
        let samples = try #require(input.int16ChannelData?.pointee)
        samples[0] = .min
        samples[1] = 0
        samples[2] = .max

        var recording = OCVoiceWAV()
        let appended = recording.append(input)
        #expect(appended)
        let wave = OCVoiceWAV.file(recording.pcm)
        #expect(wave == Data([
            0x52, 0x49, 0x46, 0x46, 42, 0, 0, 0, 0x57, 0x41, 0x56, 0x45,
            0x66, 0x6D, 0x74, 0x20, 16, 0, 0, 0, 1, 0, 1, 0, 0x80, 0x3E, 0, 0,
            0, 0x7D, 0, 0, 2, 0, 16, 0, 0x64, 0x61, 0x74, 0x61, 6, 0, 0, 0,
            0, 0x80, 0, 0, 0xFF, 0x7F
        ]))
    }

    @Test func resamplesStereoInputAcrossBuffers() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
        input.frameLength = 960
        let channels = try #require(input.floatChannelData)
        for frame in 0..<Int(input.frameLength) {
            channels[0][frame] = 0
            channels[1][frame] = 0.25
        }

        var recording = OCVoiceWAV()
        for _ in 0..<10 {
            let appended = recording.append(input)
            #expect(appended)
        }
        let wave = OCVoiceWAV.file(recording.pcm)
        let dataFrames = (wave.count - 44) / 2
        #expect((3_100...3_200).contains(dataFrames))
        let middleFrameOffset = 44 + (dataFrames / 2) * 2
        let sample = wave.withUnsafeBytes { bytes in
            Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: middleFrameOffset, as: Int16.self))
        }
        #expect(sample > 1_000)
    }

    @Test func longAudioIsClippedAtTheLimit() throws {
        var recording = OCVoiceWAV()
        #expect(recording.pcm.isEmpty)

        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
        let input = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_001))
        input.frameLength = input.frameCapacity
        let samples = try #require(input.int16ChannelData?.pointee)
        samples.initialize(repeating: 1, count: Int(input.frameLength))

        for _ in 0..<(30 * 60 - 1) {
            let appended = recording.append(input)
            #expect(appended)
        }
        #expect(!recording.isFull)
        let clipped = recording.append(input)
        #expect(clipped)
        #expect(recording.isFull)
        let ignored = recording.append(input)
        #expect(ignored)

        let wave = OCVoiceWAV.file(recording.pcm)
        #expect(wave.count == 44 + 30 * 60 * 16_000 * 2)
        let byteCount = wave.withUnsafeBytes { bytes in
            UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 40, as: UInt32.self))
        }
        #expect(Int(byteCount) == wave.count - 44)
    }
}
#endif
