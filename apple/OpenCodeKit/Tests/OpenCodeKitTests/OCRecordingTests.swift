import AVFoundation
import Foundation
import Testing
@testable import OpenCodeKit

@Suite("Attached recordings")
struct OCRecordingTests {
    private static let second = 32_000

    @Test func readsCompressedStereoAudioAsOneClip() throws {
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try writeAAC(to: url, seconds: 3)
        let reader = try OCRecordingReader(url)
        let clip = try #require(try reader.next())
        #expect(abs(clip.count - 3 * Self.second) < Self.second / 4)
        #expect(clip.contains { $0 != 0 })
        #expect(try reader.next() == nil)
    }

    @Test func cutsLongRecordingsAtAPauseWithoutLosingAudio() throws {
        // Steady sound with a pause between 50 and 51 seconds.
        var pcm = Data(repeating: 0x10, count: 130 * Self.second)
        pcm.replaceSubrange(50 * Self.second..<51 * Self.second, with: Data(count: Self.second))
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try OCVoiceWAV.file(pcm).write(to: url)

        let reader = try OCRecordingReader(url)
        var clips: [Data] = []
        while let clip = try reader.next() { clips.append(clip) }
        let first = try #require(clips.first)
        #expect((50 * Self.second..<51 * Self.second).contains(first.count))
        #expect(clips.allSatisfy { $0.count % 2 == 0 && $0.count <= OCRecordingReader.clipBytes + Self.second })
        #expect(clips.count == 3 && clips.reduce(Data(), +) == pcm)
    }

    @Test func rejectsAFileThatIsNotAudio() throws {
        let url = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not audio".utf8).write(to: url)
        #expect(throws: OCError.self) { try OCRecordingReader(url) }
    }

    @Test(arguments: [("Audio Message.caf", "application/octet-stream", true), ("memo.m4a", "audio/mp4", true),
                      ("notes.txt", "text/plain", false), ("photo.png", "image/png", false)])
    func recognizesRecordings(name: String, mime: String, expected: Bool) {
        #expect(OCComposeFile(name: name, mime: mime, data: Data()).isRecording == expected)
    }

    @Test func opensDraftsSavedBeforeTranscripts() throws {
        let saved = Data(#"{"id":"\#(UUID().uuidString)","name":"memo.m4a","mime":"audio/mp4","data":"AAAA"}"#.utf8)
        let file = try JSONDecoder().decode(OCComposeFile.self, from: saved)
        #expect(file.transcript == nil)
        #expect(try file.inputs().count == 1)
    }

    private func writeAAC(to url: URL, seconds: Int) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
        ])
        let frames = AVAudioFrameCount(44_100 * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try #require(buffer.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<Int(frames) { channels[channel][frame] = sin(Float(frame) * 0.06) / 4 }
        }
        try file.write(from: buffer)
    }
}
